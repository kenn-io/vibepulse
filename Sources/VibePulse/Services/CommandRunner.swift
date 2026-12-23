import Foundation

/// Finds and runs the command-line tools VibePulse reads from.
enum CommandRunner {
  struct Output {
    let status: Int32
    let standardOutput: Data
    let standardError: Data

    var combinedText: String {
      [standardOutput, standardError]
        .map { String(decoding: $0, as: UTF8.self) }
        .filter { !$0.isEmpty }
        .joined(separator: "\n")
    }
  }

  /// Text sent to a tool that exits when its input closes, so the input stays open until the
  /// output so far has the answer.
  struct Request {
    let input: Data
    let isAnswered: @Sendable (Data) -> Bool
  }

  struct TimedOut: Error {}

  static func run(
    _ executable: String,
    arguments: [String],
    request: Request? = nil,
    timeLimitSeconds: Int,
    cancellation: RefreshCancellation?
  ) throws -> Output {
    if cancellation?.isCancelled == true { throw CancellationError() }
    let process = Process()
    process.executableURL = URL(fileURLWithPath: executable)
    process.arguments = arguments
    process.environment = environment()

    let outputPipe = Pipe()
    let errorPipe = Pipe()
    let inputPipe = request.map { _ in Pipe() }
    process.standardOutput = outputPipe
    process.standardError = errorPipe
    process.standardInput = inputPipe ?? FileHandle.nullDevice

    try process.run()

    if let request, let input = inputPipe?.fileHandleForWriting {
      // Writing to a tool that already exited must not end VibePulse with SIGPIPE. Its exit
      // status and output explain the failure.
      _ = fcntl(input.fileDescriptor, F_SETNOSIGPIPE, 1)
      try? input.write(contentsOf: request.input)
    }

    // Drain both pipes concurrently. Reading stdout to EOF before stderr
    // deadlocks once the child writes more than the pipe buffer (~64 KB on
    // macOS) to stderr — agentsview's full-resync progress output after a
    // dataVersion bump exceeds that and would otherwise hang the refresh
    // until the app is relaunched.
    var data = Data()
    var errorData = Data()
    let group = DispatchGroup()
    group.enter()
    DispatchQueue.global(qos: .userInitiated).async {
      let output = outputPipe.fileHandleForReading
      if let request, let input = inputPipe?.fileHandleForWriting {
        while case let chunk = output.availableData, !chunk.isEmpty {
          data.append(chunk)
          if request.isAnswered(data) { break }
        }
        try? input.close()
      }
      data.append(output.readDataToEndOfFile())
      group.leave()
    }
    group.enter()
    DispatchQueue.global(qos: .userInitiated).async {
      errorData = errorPipe.fileHandleForReading.readDataToEndOfFile()
      group.leave()
    }
    group.enter()
    DispatchQueue.global(qos: .userInitiated).async {
      process.waitUntilExit()
      group.leave()
    }

    // Return as soon as the command is stopped, without waiting for a child it left behind
    // to close the pipes.
    let finishedOrStopped = DispatchSemaphore(value: 0)
    group.notify(queue: .global(qos: .userInitiated)) { finishedOrStopped.signal() }
    let stop: () -> Void = {
      terminate(process)
      // A child the tool left behind can still be reading.
      try? inputPipe?.fileHandleForWriting.close()
      finishedOrStopped.signal()
    }
    let wait = { finishedOrStopped.wait(timeout: .now() + .seconds(timeLimitSeconds)) }
    let result = cancellation?.withStopAction(stop, wait) ?? wait()
    if cancellation?.isCancelled == true { throw CancellationError() }
    if result == .timedOut {
      stop()
      throw TimedOut()
    }
    return Output(
      status: process.terminationStatus, standardOutput: data, standardError: errorData)
  }

  private static func terminate(_ process: Process) {
    process.terminate()
    DispatchQueue.global().asyncAfter(deadline: .now() + 5) {
      if process.isRunning { kill(process.processIdentifier, SIGKILL) }
    }
  }

  static func findExecutable(
    _ name: String,
    home: String = FileManager.default.homeDirectoryForCurrentUser.path,
    environment: [String: String] = ProcessInfo.processInfo.environment
  ) -> String? {
    searchPaths(home: home, environment: environment)
      .map { ($0 as NSString).appendingPathComponent(name) }
      .first { FileManager.default.isExecutableFile(atPath: $0) }
  }

  private static func environment() -> [String: String] {
    var environment = ProcessInfo.processInfo.environment
    environment["PATH"] = searchPaths().joined(separator: ":")
    return environment
  }

  // Apps opened from Finder do not get the shell's PATH.
  private static func searchPaths(
    home: String = FileManager.default.homeDirectoryForCurrentUser.path,
    environment: [String: String] = ProcessInfo.processInfo.environment
  ) -> [String] {
    let defaultPaths = [
      "\(home)/.local/share/mise/shims",
      "\(home)/.local/bin",
      "/usr/local/bin",
      "/opt/homebrew/bin",
      "/usr/bin",
      "/bin",
      "/usr/sbin",
      "/sbin",
    ]
    let existing =
      environment["PATH"]?
      .split(separator: ":").map(String.init) ?? []
    var combined: [String] = []
    for path in defaultPaths + existing {
      if !combined.contains(path) {
        combined.append(path)
      }
    }
    return combined
  }
}

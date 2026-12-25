import Foundation
import os

protocol UsageFetching: Sendable {
  func discoverAgents(using context: UsageDateContext) throws -> [UsageAgent]
  // Called concurrently for different agents after discovery. Server labels may also be in flight.
  func fetchDailyTotals(
    for tool: UsageAgent,
    using context: UsageDateContext
  ) throws -> [DailyTotal]
  func fetchMachineLabels(using context: UsageDateContext) throws -> MachineLabels?
}

final class UsageFetcher: UsageFetching, @unchecked Sendable {
  enum FetchError: Error {
    case commandFailed(String)
    case serverFailed(status: Int, reason: String?)
    case notAgentsviewServer
    case invalidOutput
    case commandTimedOut
    case agentsviewNotFound(String?)
    case agentsviewPathIsFolder(String)
    case invalidServerURL(String)
    case insecureServerURL
    case unsupportedTimezone
    case automationFilterUnsupported
  }

  // The first command after an agentsview upgrade can rebuild its whole archive, and stopping
  // it would restart that work on every refresh. The limit only has to end a real hang.
  private static let commandTimeLimitMinutes = 30

  private let commandRunner: (([String]) throws -> Data)?
  private let requestLoader: ((URLRequest) throws -> Data)?
  private var cliMachineLabels: MachineLabels?

  init(
    commandRunner: (([String]) throws -> Data)? = nil,
    requestLoader: ((URLRequest) throws -> Data)? = nil
  ) {
    self.commandRunner = commandRunner
    self.requestLoader = requestLoader
  }

  func discoverAgents(using context: UsageDateContext) throws -> [UsageAgent] {
    try withRetry {
      let data = try fetchUsageData(
        command: UsageAgent.discoveryCommand(using: context),
        agent: nil,
        context: context)
      let agents = try Self.parseDiscoveredAgents(data: data)
      if context.serverURL.isEmpty {
        cliMachineLabels = MachineLabels(
          serverURL: "", labels: (try? Self.parseMachineLabels(data: data)) ?? [:])
      }
      return agents
    }
  }

  func fetchDailyTotals(
    for tool: UsageAgent,
    using context: UsageDateContext
  ) throws -> [DailyTotal] {
    try withRetry {
      let data: Data
      do {
        data = try fetchUsageData(
          command: tool.dailyCommand(using: context),
          agent: tool.rawValue,
          context: context)
      } catch FetchError.commandFailed(let output)
        where Self.isUnsupportedBreakdownError(output)
      {
        data = try executeAgentsviewCommand(
          tool.dailyCommand(using: context).filter { $0 != "--breakdown" },
          context: context)
      }
      let totals = try Self.parseDailyTotals(data: data)
      guard
        totals.allSatisfy({
          DateHelper.normalizedDateKey(from: $0.dateKey, in: context.timeZone) != nil
        })
      else {
        throw FetchError.invalidOutput
      }
      return totals
    }
  }

  // CLI labels arrive with discovery; server labels include machines outside the usage window.
  func fetchMachineLabels(using context: UsageDateContext) throws -> MachineLabels? {
    let serverURL = Self.normalizedServerURL(context.serverURL)
    guard !serverURL.isEmpty else { return cliMachineLabels }

    let data = try serverData(
      url: Self.makeMachinesURL(configuredURL: serverURL), context: context)
    return MachineLabels(
      serverURL: serverURL,
      labels: try Self.parseMachineLabels(data: data))
  }

  private func fetchUsageData(
    command: [String],
    agent: String?,
    context: UsageDateContext
  ) throws -> Data {
    let configuredURL = context.serverURL.trimmingCharacters(in: .whitespacesAndNewlines)
    guard !configuredURL.isEmpty else {
      // The CLI always includes automation, so it cannot answer a filtered request.
      guard context.includeAutomated else { throw FetchError.automationFilterUnsupported }
      return try executeAgentsviewCommand(command, context: context)
    }

    let url = try Self.makeServerURL(
      configuredURL: configuredURL,
      agent: agent,
      context: context)
    return try serverData(url: url, context: context)
  }

  private func serverData(url: URL, context: UsageDateContext) throws -> Data {
    var request = URLRequest(url: url)
    if !context.serverToken.isEmpty {
      let host = url.host?.lowercased() ?? ""
      let octets = host.split(separator: ".", omittingEmptySubsequences: false)
      let isLoopback =
        ["localhost", "::1", "[::1]"].contains(host)
        || (octets.count == 4 && octets.first == "127"
          && octets.allSatisfy { UInt8($0) != nil })
      let scheme = url.scheme?.lowercased()
      guard scheme == "https" || (scheme == "http" && isLoopback) else {
        throw FetchError.insecureServerURL
      }
      request.setValue("Bearer \(context.serverToken)", forHTTPHeaderField: "Authorization")
    }
    let data =
      try requestLoader?(request)
      ?? Self.loadRequest(request, cancellation: context.cancellation)
    // Every route used here answers with a JSON object. A login or proxy page does not.
    guard data.first(where: { !$0.isASCIIWhitespace }) == UInt8(ascii: "{") else {
      throw FetchError.notAgentsviewServer
    }
    return data
  }

  // The shared session's cache saves whole requests to disk, including the server token.
  private static let session: URLSession = {
    let configuration = URLSessionConfiguration.ephemeral
    configuration.urlCache = nil
    return URLSession(configuration: configuration)
  }()

  // Refresh workers use a synchronous fetching contract on background threads.
  private static func loadRequest(
    _ request: URLRequest, cancellation: RefreshCancellation?
  ) throws -> Data {
    if cancellation?.isCancelled == true { throw CancellationError() }
    let result = OSAllocatedUnfairLock<Result<Data, Error>?>(initialState: nil)
    let finished = DispatchSemaphore(value: 0)
    let task = session.dataTask(with: request) { data, response, error in
      let value: Result<Data, Error>
      if let error {
        value = .failure(error)
      } else if let response = response as? HTTPURLResponse,
        !(200..<300).contains(response.statusCode)
      {
        value = .failure(
          FetchError.serverFailed(
            status: response.statusCode, reason: data.flatMap(errorReason(inJSON:))))
      } else if let data {
        value = .success(data)
      } else {
        value = .failure(FetchError.invalidOutput)
      }
      result.withLock { $0 = value }
      finished.signal()
    }
    task.resume()
    let wait = { finished.wait() }
    cancellation?.withStopAction({ task.cancel() }, wait) ?? wait()
    // Not the task's own error, which would be retried.
    if cancellation?.isCancelled == true { throw CancellationError() }
    return try result.withLock { try $0!.get() }
  }

  /// The explanation in an agentsview JSON error, from either its CLI or its server.
  static func errorReason(inJSON data: Data) -> String? {
    guard let body = try? JSONSerialization.jsonObject(with: data) as? [String: Any] else {
      return nil
    }
    // CLI errors carry a category in `error` and the explanation in `message`.
    return ["message", "detail", "error"].lazy
      .compactMap { body[$0] as? String }
      .first { !$0.isEmpty }
  }

  /// Failed commands can print hundreds of progress lines before the error itself, and older
  /// agentsview versions print usage help after it.
  static func commandFailureReason(_ output: String) -> String {
    let lines = output.split(whereSeparator: \.isNewline)
      .map { $0.trimmingCharacters(in: .whitespaces) }
      .filter { !$0.isEmpty }
      .reversed()
    return lines.lazy.compactMap { errorReason(inJSON: Data($0.utf8)) }.first
      ?? lines.first { $0.lowercased().hasPrefix("error:") }
      ?? lines.first ?? "Usage command failed."
  }

  static func normalizedServerURL(_ configuredURL: String) -> String {
    configuredURL
      .trimmingCharacters(in: .whitespacesAndNewlines)
      .trimmingCharacters(in: CharacterSet(charactersIn: "/"))
  }

  static func makeMachinesURL(configuredURL: String) throws -> URL {
    guard let url = URL(string: normalizedServerURL(configuredURL) + "/api/v1/machines") else {
      throw FetchError.invalidServerURL(configuredURL)
    }
    return url
  }

  static func makeServerURL(
    configuredURL: String,
    agent: String?,
    context: UsageDateContext
  ) throws -> URL {
    let baseURL = normalizedServerURL(configuredURL)
    guard
      var components = URLComponents(
        string: baseURL + "/api/v1/usage/summary")
    else {
      throw FetchError.invalidServerURL(configuredURL)
    }

    components.queryItems = [
      URLQueryItem(name: "from", value: context.usageWindowStartKey),
      URLQueryItem(name: "no_default_range", value: "true"),
      URLQueryItem(name: "timezone", value: context.timeZone.identifier),
      URLQueryItem(name: "breakdowns", value: "true"),
      URLQueryItem(name: "include_automated", value: String(context.includeAutomated)),
    ]
    if let agent {
      components.queryItems?.append(URLQueryItem(name: "agent", value: agent))
    }
    guard let url = components.url else {
      throw FetchError.invalidServerURL(configuredURL)
    }
    return url
  }

  private func withRetry<T>(_ operation: () throws -> T) throws -> T {
    let maxAttempts = 3
    let retryDelay: TimeInterval = 0.3

    for attempt in 1...maxAttempts {
      do {
        return try operation()
      } catch FetchError.agentsviewNotFound(let path) {
        throw FetchError.agentsviewNotFound(path)
      } catch FetchError.agentsviewPathIsFolder(let path) {
        throw FetchError.agentsviewPathIsFolder(path)
      } catch FetchError.commandTimedOut {
        throw FetchError.commandTimedOut
      } catch let error as CancellationError {
        throw error
      } catch FetchError.unsupportedTimezone {
        throw FetchError.unsupportedTimezone
      } catch FetchError.automationFilterUnsupported {
        throw FetchError.automationFilterUnsupported
      } catch FetchError.insecureServerURL {
        throw FetchError.insecureServerURL
      } catch {
        if attempt == maxAttempts {
          throw error
        }
        Thread.sleep(forTimeInterval: retryDelay)
      }
    }

    throw FetchError.commandFailed("retry loop exhausted")
  }

  private func executeCommand(_ arguments: [String], context: UsageDateContext) throws -> Data {
    if let commandRunner {
      return try commandRunner(arguments)
    }
    return try runCommand(arguments, context: context)
  }

  private func executeAgentsviewCommand(_ arguments: [String], context: UsageDateContext) throws
    -> Data
  {
    do {
      return try executeCommand(arguments, context: context)
    } catch FetchError.commandFailed(let output)
      where Self.isUnsupportedTimezoneError(output)
    {
      throw FetchError.unsupportedTimezone
    }
  }

  private static func isUnsupportedBreakdownError(_ output: String) -> Bool {
    let message = output.lowercased()
    guard message.contains("--breakdown") else { return false }
    return [
      "unknown flag",
      "unknown option",
      "unrecognized argument",
      "unrecognized option",
      "unexpected argument",
      "flag provided but not defined",
    ].contains { message.contains($0) }
  }

  private static func isUnsupportedTimezoneError(_ output: String) -> Bool {
    let message = output.lowercased()
    let rejectionMarkers = [
      "unknown flag",
      "unknown option",
      "unrecognized argument",
      "unrecognized option",
      "unexpected argument",
      "flag provided but not defined",
    ]
    return message.split(whereSeparator: { $0.isNewline }).contains { line in
      let line = String(line)
      return line.contains("--timezone")
        && rejectionMarkers.contains { line.contains($0) }
    }
  }

  private func runCommand(_ arguments: [String], context: UsageDateContext) throws -> Data {
    if context.cancellation?.isCancelled == true { throw CancellationError() }
    let (executableURL, resolvedArguments) =
      try resolveCommand(arguments: arguments, agentsviewPath: context.agentsviewPath)
    let process = Process()
    process.executableURL = executableURL
    process.arguments = resolvedArguments
    process.environment = buildEnvironment()

    let outputPipe = Pipe()
    let errorPipe = Pipe()
    process.standardOutput = outputPipe
    process.standardError = errorPipe

    try process.run()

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
      data = outputPipe.fileHandleForReading.readDataToEndOfFile()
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
      Self.terminate(process)
      finishedOrStopped.signal()
    }
    let wait = {
      finishedOrStopped.wait(
        timeout: .now() + .seconds(Self.commandTimeLimitMinutes * 60))
    }
    let result = context.cancellation?.withStopAction(stop, wait) ?? wait()
    if context.cancellation?.isCancelled == true { throw CancellationError() }
    if result == .timedOut {
      Self.terminate(process)
      throw FetchError.commandTimedOut
    }

    guard process.terminationStatus == 0 else {
      let output = String(data: data, encoding: .utf8) ?? ""
      let errorOutput = String(data: errorData, encoding: .utf8) ?? ""
      let combined =
        [output, errorOutput].filter { !$0.isEmpty }
        .joined(separator: "\n")
      throw FetchError.commandFailed(combined)
    }

    return data
  }

  private static func terminate(_ process: Process) {
    process.terminate()
    DispatchQueue.global().asyncAfter(deadline: .now() + 5) {
      if process.isRunning { kill(process.processIdentifier, SIGKILL) }
    }
  }

  private func resolveCommand(
    arguments: [String], agentsviewPath: String
  ) throws -> (URL, [String]) {
    guard let first = arguments.first, first == "agentsview" else {
      return (URL(fileURLWithPath: "/usr/bin/env"), arguments)
    }

    let override = agentsviewPath
    if !override.isEmpty {
      // Folders count as executable, so check for one first.
      var isFolder: ObjCBool = false
      if FileManager.default.fileExists(atPath: override, isDirectory: &isFolder),
        isFolder.boolValue
      {
        throw FetchError.agentsviewPathIsFolder(override)
      }
      if FileManager.default.isExecutableFile(atPath: override) {
        return (
          URL(fileURLWithPath: override),
          Array(arguments.dropFirst())
        )
      }
      throw FetchError.agentsviewNotFound(override)
    }

    if let resolved = Self.resolveAgentsviewExecutable() {
      return (
        URL(fileURLWithPath: resolved),
        Array(arguments.dropFirst())
      )
    }

    throw FetchError.agentsviewNotFound(nil)
  }

  static func resolveAgentsviewExecutable(
    home: String = FileManager.default.homeDirectoryForCurrentUser.path,
    environment: [String: String] = ProcessInfo.processInfo.environment
  ) -> String? {
    let paths = buildSearchPaths(home: home, environment: environment)
    for directory in paths {
      let path =
        (directory as NSString).appendingPathComponent("agentsview")
      if FileManager.default.isExecutableFile(atPath: path) {
        return path
      }
    }

    return nil
  }

  private func buildEnvironment() -> [String: String] {
    var environment = ProcessInfo.processInfo.environment
    environment["PATH"] = Self.buildSearchPaths().joined(separator: ":")
    return environment
  }

  private static func buildSearchPaths(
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

  static func parseDiscoveredAgents(data: Data) throws -> [UsageAgent] {
    if let text = String(data: data, encoding: .utf8),
      text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
    {
      throw FetchError.invalidOutput
    }

    guard
      let root = try JSONSerialization.jsonObject(with: data) as? [String: Any],
      let dailyRows = root["daily"] as? [[String: Any]]
    else {
      throw FetchError.invalidOutput
    }

    var costByAgent: [String: Double] = [:]
    for dailyRow in dailyRows {
      guard let breakdowns = dailyRow["agentBreakdowns"] as? [Any] else {
        continue
      }
      for rawBreakdown in breakdowns {
        guard
          let breakdown = rawBreakdown as? [String: Any],
          let rawAgent = breakdown["agent"] as? String,
          !rawAgent.isEmpty,
          let cost = parseNumber(breakdown["cost"])
        else {
          continue
        }
        costByAgent[rawAgent, default: 0] += cost
      }
    }

    return
      costByAgent
      .filter { $0.value > 0 }
      .map { UsageAgent($0.key) }
      .sorted()
  }

  static func parseMachineLabels(data: Data) throws -> [String: String] {
    guard let root = try JSONSerialization.jsonObject(with: data) as? [String: Any] else {
      throw FetchError.invalidOutput
    }
    let labels = root["machine_labels"] as? [String: Any] ?? [:]
    return labels.compactMapValues { $0 as? String }
  }

  static func parseDailyTotals(data: Data) throws -> [DailyTotal] {
    if let text = String(data: data, encoding: .utf8),
      text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
    {
      throw FetchError.invalidOutput
    }
    let json = try JSONSerialization.jsonObject(
      with: data, options: []
    )
    let dailyRows: [Any]

    if let dict = json as? [String: Any] {
      guard let rows = dict["daily"] as? [Any] else {
        throw FetchError.invalidOutput
      }
      dailyRows = rows
    } else if let array = json as? [Any] {
      dailyRows = array
    } else {
      throw FetchError.invalidOutput
    }

    var totals: [DailyTotal] = []
    for rawRow in dailyRows {
      guard
        let row = rawRow as? [String: Any],
        let dateKey = row["date"] as? String,
        !dateKey.isEmpty,
        let cost = parseNumber(row["totalCost"])
      else {
        throw FetchError.invalidOutput
      }
      let modelBreakdowns = try parseModelBreakdowns(row["modelBreakdowns"])
      let machineBreakdowns = try parseMachineBreakdowns(row["machineBreakdowns"])
      totals.append(
        DailyTotal(
          dateKey: dateKey,
          cost: cost,
          modelBreakdowns: modelBreakdowns,
          machineBreakdowns: machineBreakdowns))
    }
    return totals
  }

  private static func parseModelBreakdowns(_ value: Any?) throws -> [DailyModelBreakdown]? {
    guard let value else { return nil }
    guard let rows = value as? [Any] else { throw FetchError.invalidOutput }
    var modelBreakdowns: [DailyModelBreakdown] = []
    for rawRow in rows {
      guard
        let row = rawRow as? [String: Any],
        let modelName = row["modelName"] as? String,
        !modelName.isEmpty,
        let cost = parseNumber(row["cost"])
      else {
        throw FetchError.invalidOutput
      }
      modelBreakdowns.append(DailyModelBreakdown(modelName: modelName, cost: cost))
    }
    return modelBreakdowns
  }

  private static func parseMachineBreakdowns(_ value: Any?) throws -> [DailyMachineBreakdown]? {
    guard let value else { return nil }
    guard let rows = value as? [Any] else { throw FetchError.invalidOutput }
    var breakdowns: [DailyMachineBreakdown] = []
    for rawRow in rows {
      guard
        let row = rawRow as? [String: Any],
        // Usage from an account rather than a machine has an empty name.
        let machineName = row["machineName"] as? String,
        let cost = parseNumber(row["cost"])
      else {
        throw FetchError.invalidOutput
      }
      breakdowns.append(DailyMachineBreakdown(machineName: machineName, cost: cost))
    }
    return breakdowns
  }

  private static func parseNumber(_ value: Any?) -> Double? {
    if let money = value as? [String: Any],
      let microdollars = parseNumber(money["microdollars"])
    {
      return microdollars / 1_000_000
    }
    if let doubleValue = value as? Double {
      return doubleValue.isFinite ? doubleValue : nil
    }
    if let number = value as? NSNumber {
      let parsed = number.doubleValue
      return parsed.isFinite ? parsed : nil
    }
    if let string = value as? String,
      let parsed = Double(string),
      parsed.isFinite
    {
      return parsed
    }
    return nil
  }
}

extension UInt8 {
  fileprivate var isASCIIWhitespace: Bool { [0x20, 0x09, 0x0A, 0x0D].contains(self) }
}

extension UsageFetcher.FetchError: LocalizedError {
  var errorDescription: String? {
    switch self {
    case .commandFailed(let output):
      return UsageFetcher.commandFailureReason(output)
    case .serverFailed(let status, let reason):
      return reason.map { "Server returned HTTP \(status): \($0)" }
        ?? "Server returned HTTP \(status)."
    case .notAgentsviewServer:
      return "The server address doesn't seem to be an AgentsView server."
    case .invalidOutput:
      return "Usage command returned invalid JSON."
    case .agentsviewNotFound(let override):
      if let override {
        return
          "agentsview not found at \(override). "
          + "Update the path in Settings or install agentsview."
      }
      return
        "agentsview not found. "
        + "Install it (https://agentsview.io) "
        + "or set the path in Settings."
    case .agentsviewPathIsFolder(let path):
      return "\(path) is a folder. Set the path to the agentsview program in Settings."
    case .commandTimedOut:
      return
        "agentsview was stopped because it did not finish within "
        + "\(UsageFetcher.commandTimeLimitMinutes) minutes."
    case .invalidServerURL(let url):
      return "Invalid agentsview server URL: \(url)"
    case .insecureServerURL:
      return "Use HTTPS to send a server token to another computer."
    case .unsupportedTimezone:
      return
        "A current agentsview release with --timezone support is required. "
        + "Update agentsview and try again."
    case .automationFilterUnsupported:
      return "The local agentsview CLI cannot exclude automated sessions."
    }
  }
}

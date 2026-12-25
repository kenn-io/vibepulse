import Foundation

/// Asks each provider's own command-line tool what is left of the subscription. The tools use
/// their own logins; VibePulse never reads one. See docs/design/subscription-limits.md.
enum LimitReader {
  enum ReadError: Error {
    case toolNotFound(LimitProvider)
    case timedOut(LimitProvider)
    case failed(String)
    case noLimits(LimitProvider)
    /// Carries the tool's own words, which say how to sign in.
    case signedOut(String)
    case unreadable(LimitProvider)
    /// The tool sent the request to a model instead of answering it, which used up some of the
    /// limit. It must not be asked again.
    case usedTheModel(LimitProvider)
  }

  // Answers take a second or two. The limit only has to end a hang.
  private static let timeLimitSeconds = 60

  static func read(
    _ provider: LimitProvider, cancellation: RefreshCancellation?
  ) throws -> LimitReading {
    let arguments: [String]
    var request: CommandRunner.Request?
    switch provider {
    case .claude:
      // Safe mode skips the user's hooks and plugins. Without a saved session, agentsview has
      // nothing to count.
      arguments = [
        "-p", "/usage", "--output-format", "json", "--safe-mode", "--no-session-persistence",
      ]
    case .codex:
      arguments = ["app-server"]
      request = CommandRunner.Request(
        input: codexRequest, isAnswered: { codexAnswer(in: $0) != nil })
    case .antigravity:
      arguments = ["usage", "--json"]
    }

    guard let executable = CommandRunner.findExecutable(provider.command) else {
      throw ReadError.toolNotFound(provider)
    }
    let output: CommandRunner.Output
    do {
      output = try CommandRunner.run(
        executable, arguments: arguments, request: request, timeLimitSeconds: timeLimitSeconds,
        cancellation: cancellation)
    } catch is CommandRunner.TimedOut {
      throw ReadError.timedOut(provider)
    }
    try checkAnswer(output, from: provider)

    switch provider {
    case .claude:
      return try parseClaudeConfig(Data(contentsOf: claudeConfigURL()))
    case .codex:
      return try parseCodex(output.standardOutput, now: Date())
    case .antigravity:
      return try parseAntigravity(output.standardOutput, now: Date())
    }
  }

  static func checkAnswer(_ output: CommandRunner.Output, from provider: LimitProvider) throws {
    let answered: Bool
    switch provider {
    case .claude:
      let turns = claudeTurns(in: output.standardOutput)
      // Checked first, because a turn that failed was still used.
      if let turns, turns > 0 { throw ReadError.usedTheModel(.claude) }
      answered = turns != nil
    case .codex:
      // Codex can answer and still exit with an error when its input closes.
      if codexAnswer(in: output.standardOutput) != nil { return }
      answered = false
    case .antigravity:
      answered = true
    }
    guard output.status == 0 else {
      let reason = UsageFetcher.commandFailureReason(output.combinedText)
        .replacingOccurrences(of: "error: ", with: "", options: [.caseInsensitive, .anchored])
      // Antigravity gives no error code.
      if reason.localizedCaseInsensitiveContains("sign in") { throw ReadError.signedOut(reason) }
      throw ReadError.failed(reason)
    }
    guard answered else { throw ReadError.unreadable(provider) }
  }

  // MARK: Claude Code

  // `/usage` prints its answer as prose, and prints old numbers without saying so when it
  // cannot reach the server. It also saves what the server sent, with the time, in this file.
  private static func claudeConfigURL() -> URL {
    let folder =
      ProcessInfo.processInfo.environment["CLAUDE_CONFIG_DIR"].flatMap { $0.isEmpty ? nil : $0 }
      ?? FileManager.default.homeDirectoryForCurrentUser.path
    return URL(fileURLWithPath: folder).appendingPathComponent(".claude.json")
  }

  /// Nil when the output is not an answer. With verbose output on, the answer is a list of
  /// messages, and only the result has a turn count.
  private static func claudeTurns(in output: Data) -> Int? {
    struct Message: Decodable {
      let numTurns: Int?
    }
    let messages =
      (try? decoder.decode([Message].self, from: output))
      ?? (try? decoder.decode(Message.self, from: output)).map { [$0] } ?? []
    return messages.compactMap(\.numTurns).max()
  }

  static func parseClaudeConfig(_ data: Data) throws -> LimitReading {
    struct Account: Decodable {
      let accountUuid: String?
    }
    struct Config: Decodable {
      let oauthAccount: Account?
      let cachedUsageUtilization: Cache?
    }
    struct Cache: Decodable {
      let accountUuid: String?
      let fetchedAtMs: Double
      let utilization: Utilization
    }
    struct Utilization: Decodable {
      let limits: [Limit]
    }
    struct Limit: Decodable {
      let kind: String
      let percent: Double
      let percentPrecise: Double?
      let resetsAt: String?
      let scope: Scope?
    }
    struct Scope: Decodable {
      struct Model: Decodable {
        let displayName: String?
      }
      let model: Model?
    }

    let config: Config
    do {
      config = try decoder.decode(Config.self, from: data)
    } catch {
      throw ReadError.unreadable(.claude)
    }
    // Numbers saved for another account do not describe this one.
    guard let account = config.oauthAccount?.accountUuid,
      let cache = config.cachedUsageUtilization, cache.accountUuid == account
    else { throw ReadError.noLimits(.claude) }

    let windows = cache.utilization.limits.map { limit in
      let duration: TimeInterval? =
        limit.kind.hasPrefix("weekly") ? .days(7) : limit.kind == "session" ? .hours(5) : nil
      return LimitWindow(
        name: LimitWindow.name(scope: limit.scope?.model?.displayName, duration: duration),
        usedPercent: limit.percentPrecise ?? limit.percent,
        duration: duration,
        resetsAt: limit.resetsAt.flatMap(date(fromISO8601:)))
    }
    return try reading(
      windows, asOf: Date(timeIntervalSince1970: cache.fetchedAtMs / 1000), provider: .claude)
  }

  // MARK: Codex

  // Reading the limits starts no thread or turn: https://learn.chatgpt.com/docs/app-server
  private static let codexRequest = Data(
    """
    {"id":1,"method":"initialize","params":{"clientInfo":{"name":"vibepulse","version":"1"}}}
    {"method":"initialized"}
    {"id":2,"method":"account/rateLimits/read"}

    """.utf8)

  private struct CodexAnswer: Decodable {
    struct Failure: Decodable {
      /// Codex refuses the request with this code when no ChatGPT account is signed in.
      static let invalidRequest = -32600
      let code: Int?
      let message: String
    }
    struct Result: Decodable {
      let rateLimits: Snapshot?
      let rateLimitsByLimitId: [String: Snapshot]?
    }
    struct Snapshot: Decodable {
      let limitId: String?
      let limitName: String?
      let primary: Window?
      let secondary: Window?
    }
    struct Window: Decodable {
      let usedPercent: Double
      let windowDurationMins: Double?
      let resetsAt: Double?
    }
    let result: Result?
    let error: Failure?
  }

  /// The line that answers the limits request. Codex also prints unrelated notifications, and the
  /// last line can be incomplete while it is still writing.
  private static func codexAnswer(in output: Data) -> Data? {
    struct Message: Decodable {
      let id: Int?
    }
    return output.split(separator: UInt8(ascii: "\n")).first {
      (try? JSONDecoder().decode(Message.self, from: $0))?.id == 2
    }
  }

  static func parseCodex(_ output: Data, now: Date) throws -> LimitReading {
    guard let line = codexAnswer(in: output),
      let answer = try? JSONDecoder().decode(CodexAnswer.self, from: line)
    else { throw ReadError.unreadable(.codex) }
    if let error = answer.error {
      throw error.code == CodexAnswer.Failure.invalidRequest
        ? ReadError.signedOut(error.message) : ReadError.failed(error.message)
    }

    let main = "codex"
    var snapshots = answer.result?.rateLimitsByLimitId ?? [:]
    if snapshots.isEmpty, let only = answer.result?.rateLimits { snapshots = [main: only] }
    let windows =
      snapshots
      .sorted { $0.key == main || ($1.key != main && $0.key < $1.key) }
      .flatMap { id, snapshot in
        [snapshot.primary, snapshot.secondary].compactMap { $0 }.map { window in
          let duration = window.windowDurationMins.map { $0 * 60 }
          return LimitWindow(
            name: LimitWindow.name(
              scope: id == main ? nil : snapshot.limitName ?? id, duration: duration),
            usedPercent: window.usedPercent,
            duration: duration,
            resetsAt: window.resetsAt.map(Date.init(timeIntervalSince1970:)))
        }
      }
    return try reading(windows, asOf: now, provider: .codex)
  }

  // MARK: Antigravity

  static func parseAntigravity(_ output: Data, now: Date) throws -> LimitReading {
    struct Answer: Decodable {
      let response: String?
      let command: Command
    }
    struct Command: Decodable {
      struct Usage: Decodable {
        let groups: [Group]?
      }
      let data: Usage
    }
    struct Group: Decodable {
      let name: String
      let buckets: [Bucket]?
    }
    struct Bucket: Decodable {
      let name: String?
      let window: String?
      let remainingFraction: Double?
      let resetTime: String?
    }

    guard let answer = try? decoder.decode(Answer.self, from: output) else {
      throw ReadError.unreadable(.antigravity)
    }
    let rows = (answer.response ?? "").split(separator: "\n").map {
      $0.split(separator: "\t", omittingEmptySubsequences: false).map(String.init)
    }
    let windows = (answer.command.data.groups ?? []).flatMap { group in
      (group.buckets ?? []).compactMap { bucket -> LimitWindow? in
        // The JSON leaves out a fraction of zero, so an exhausted limit has only its text row:
        // group, bucket, percent left, reset time.
        let printedPercent = rows.first {
          $0.count > 2 && $0[0] == group.name && $0[1] == bucket.name
        }
        .flatMap { $0[2].hasSuffix("%") ? finiteNumber($0[2].dropLast()) : nil }
        guard let left = bucket.remainingFraction.map({ $0 * 100 }) ?? printedPercent else {
          return nil
        }
        let duration = bucket.window.flatMap(antigravityDuration)
        return LimitWindow(
          name: LimitWindow.name(
            scope: group.name.replacingOccurrences(
              of: " models", with: "", options: [.caseInsensitive, .anchored, .backwards]),
            duration: duration),
          usedPercent: 100 - left,
          duration: duration,
          resetsAt: bucket.resetTime.flatMap(date(fromISO8601:)))
      }
    }
    return try reading(windows, asOf: now, provider: .antigravity)
  }

  private static func antigravityDuration(_ window: String) -> TimeInterval? {
    if window == "weekly" { return .days(7) }
    guard window.hasSuffix("h"), let hours = finiteNumber(window.dropLast()) else { return nil }
    return .hours(hours)
  }

  // MARK: Shared

  /// `Double` also accepts the words "nan" and "inf".
  private static func finiteNumber(_ text: Substring) -> Double? {
    Double(text).flatMap { $0.isFinite ? $0 : nil }
  }

  private static var decoder: JSONDecoder {
    let decoder = JSONDecoder()
    decoder.keyDecodingStrategy = .convertFromSnakeCase
    return decoder
  }

  private static func reading(
    _ windows: [LimitWindow], asOf: Date, provider: LimitProvider
  ) throws -> LimitReading {
    guard !windows.isEmpty else { throw ReadError.noLimits(provider) }
    return LimitReading(windows: windows, asOf: asOf)
  }

  private static func date(fromISO8601 text: String) -> Date? {
    let formatter = ISO8601DateFormatter()
    if let date = formatter.date(from: text) { return date }
    formatter.formatOptions.insert(.withFractionalSeconds)
    return formatter.date(from: text)
  }
}

extension TimeInterval {
  static func hours(_ count: Double) -> TimeInterval { count * 3600 }
  static func days(_ count: Double) -> TimeInterval { count * 24 * 3600 }
}

extension LimitReader.ReadError: LocalizedError {
  var errorDescription: String? {
    switch self {
    case .toolNotFound(let provider):
      return "\(provider.command) not found in ~/.local/bin, Homebrew, or mise."
    case .timedOut:
      return "No answer within a minute."
    case .failed(let reason), .signedOut(let reason):
      return reason
    case .noLimits:
      return "No subscription limits. Check that you are signed in with a subscription."
    case .unreadable(let provider):
      return "This version of \(provider.command) reports limits in a format VibePulse can't read."
    case .usedTheModel(let provider):
      return
        "Paused, because this version of \(provider.command) uses some of the limit to check it. "
        + "Update it, then turn \(provider.displayName) off and on in Settings."
    }
  }
}

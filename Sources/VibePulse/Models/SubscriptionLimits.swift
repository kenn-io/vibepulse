import Foundation

/// A coding tool that reports how much of its subscription is left. Not the same thing as a
/// `UsageAgent`: one agent can bill several accounts, so the two are never matched by name.
enum LimitProvider: String, CaseIterable, Identifiable, Sendable {
  case claude
  case codex
  case antigravity

  var id: String { rawValue }

  var displayName: String {
    switch self {
    case .claude: return "Claude Code"
    case .codex: return "Codex"
    case .antigravity: return "Antigravity"
    }
  }

  var command: String {
    switch self {
    case .claude: return "claude"
    case .codex: return "codex"
    case .antigravity: return "agy"
    }
  }
}

struct LimitWindow: Identifiable, Equatable, Sendable {
  let name: String
  let usedPercent: Double
  let duration: TimeInterval?
  let resetsAt: Date?

  var id: String { name }
  var leftPercent: Double { min(max(100 - usedPercent, 0), 100) }

  /// `scope` names the models a limit covers when it does not cover all of them.
  static func name(scope: String? = nil, duration: TimeInterval?) -> String {
    let length: String?
    switch duration.flatMap({ Int(exactly: ($0 / 60).rounded()) }) {
    case nil: length = nil
    case 7 * 24 * 60: length = "Weekly"
    case let minutes? where minutes % (24 * 60) == 0: length = "\(minutes / (24 * 60))-day"
    case let minutes? where minutes % 60 == 0: length = "\(minutes / 60)-hour"
    case let minutes?: length = "\(minutes)-minute"
    }
    guard let scope else { return length ?? "Limit" }
    return [scope, length?.lowercased()].compactMap { $0 }.joined(separator: " ")
  }
}

struct LimitReading: Equatable, Sendable {
  let windows: [LimitWindow]
  /// When the provider reported these numbers, which can be earlier than when they were read.
  let asOf: Date
}

enum LimitForecast: Equatable {
  case usedUp
  case runsOut(Date)
  case lastsUntilReset
  /// The window has reset since the reading, so its numbers no longer apply.
  case resetPassed
}

extension LimitWindow {
  // Early in a window, a few minutes of work would project to running out almost at once.
  private static let minimumElapsedFraction = 0.03

  /// What would be left if the window were used evenly from start to reset. Nil when there is too
  /// little to go on.
  func evenPaceLeftPercent(asOf: Date) -> Double? {
    guard let resetsAt, let duration else { return nil }
    let remaining = resetsAt.timeIntervalSince(asOf)
    guard remaining >= 0, duration - remaining >= duration * Self.minimumElapsedFraction else {
      return nil
    }
    return remaining / duration * 100
  }

  /// Assumes the rest of the window is used at its average speed so far. Nil when there is too
  /// little to go on.
  func forecast(asOf: Date, now: Date) -> LimitForecast? {
    if let resetsAt, resetsAt <= now { return .resetPassed }
    if usedPercent >= 100 { return .usedUp }
    guard let resetsAt, let duration, evenPaceLeftPercent(asOf: asOf) != nil else { return nil }
    let elapsed = duration - resetsAt.timeIntervalSince(asOf)
    guard usedPercent > 0 else { return .lastsUntilReset }
    let runsOutAt = asOf.addingTimeInterval(elapsed * (100 - usedPercent) / usedPercent)
    guard runsOutAt < resetsAt else { return .lastsUntilReset }
    // Only a new reading can tell whether an old estimate came true.
    return runsOutAt > now ? .runsOut(runsOutAt) : nil
  }
}

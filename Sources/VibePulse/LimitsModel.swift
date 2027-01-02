import Foundation

/// Subscription limits, kept apart from spend so that neither can delay or break the other.
@MainActor
final class LimitsModel: ObservableObject {
  typealias Read = @Sendable (LimitProvider, RefreshCancellation) throws -> LimitReading

  @Published private(set) var enabledProviders: Set<LimitProvider>
  /// The last good readings. A failed read keeps the old one unless the account changed.
  @Published private(set) var readings: [LimitProvider: LimitReading] = [:]
  @Published private(set) var errors: [LimitProvider: String] = [:]

  // Every menu open asks for a refresh.
  private static let minimumSecondsBetweenReads: TimeInterval = 60
  private static let enabledKey = "limitProviders"

  private let defaults: UserDefaults
  private let read: Read
  private var inFlight: [LimitProvider: RefreshCancellation] = [:]
  private var lastAttempt: [LimitProvider: Date] = [:]
  // Asking these again would use up some of the limit.
  private var costlyProviders: Set<LimitProvider> = []
  // A check without a usable answer may have been sent to a model, which VibePulse cannot see.
  private static let unansweredReadsBeforePause = 3
  private var unansweredReads: [LimitProvider: Int] = [:]

  init(
    defaults: UserDefaults = .standard,
    read: @escaping Read = { try LimitReader.read($0, cancellation: $1) }
  ) {
    self.defaults = defaults
    self.read = read
    enabledProviders = Set(
      (defaults.stringArray(forKey: Self.enabledKey) ?? []).compactMap(LimitProvider.init))
  }

  func setProvider(_ provider: LimitProvider, enabled: Bool) {
    guard enabled != enabledProviders.contains(provider) else { return }
    if enabled {
      enabledProviders.insert(provider)
      unansweredReads[provider] = nil
    } else {
      enabledProviders.remove(provider)
      inFlight.removeValue(forKey: provider)?.cancel()
      readings[provider] = nil
      errors[provider] = nil
      lastAttempt[provider] = nil
      costlyProviders.remove(provider)
    }
    defaults.set(enabledProviders.map(\.rawValue).sorted(), forKey: Self.enabledKey)
    refresh()
  }

  func refresh(now: Date = Date()) {
    for provider in enabledProviders
    where inFlight[provider] == nil && !costlyProviders.contains(provider) {
      if let last = lastAttempt[provider], last <= now,
        now.timeIntervalSince(last) < Self.minimumSecondsBetweenReads
      {
        continue
      }
      let cancellation = RefreshCancellation()
      inFlight[provider] = cancellation
      lastAttempt[provider] = now
      Task { [weak self, read] in
        let result = await Task.detached(priority: .utility) {
          Result { try read(provider, cancellation) }
        }.value
        self?.finish(provider, cancellation: cancellation, result: result)
      }
    }
  }

  private func finish(
    _ provider: LimitProvider, cancellation: RefreshCancellation,
    result: Result<LimitReading, Error>
  ) {
    // The provider was turned off, and maybe on again, while this ran.
    guard inFlight[provider] === cancellation else { return }
    inFlight[provider] = nil
    let previouslyUnanswered = unansweredReads.removeValue(forKey: provider) ?? 0
    switch result {
    case .success(let reading):
      readings[provider] = reading
      errors[provider] = nil
    case .failure(let error):
      errors[provider] = error.localizedDescription
      switch error {
      case LimitReader.ReadError.usedTheModel: costlyProviders.insert(provider)
      // Codex is asked through an interface that starts no model turn.
      case LimitReader.ReadError.timedOut where provider != .codex,
        LimitReader.ReadError.unreadable where provider != .codex:
        guard previouslyUnanswered + 1 == Self.unansweredReadsBeforePause else {
          unansweredReads[provider] = previouslyUnanswered + 1
          break
        }
        costlyProviders.insert(provider)
        errors[provider] =
          "\(error.localizedDescription) Paused, because each check can use some of the limit. "
          + "To try again, turn \(provider.displayName) off and on in Settings."
      // The account changed or was signed out, so the old numbers may belong to another one.
      case LimitReader.ReadError.noLimits, LimitReader.ReadError.signedOut:
        readings[provider] = nil
      default: break
      }
    }
  }
}

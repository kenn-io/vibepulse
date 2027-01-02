import Foundation

/// Subscription limits, kept apart from spend so that neither can delay or break the other.
@MainActor
final class LimitsModel: ObservableObject {
  typealias Read = @Sendable (LimitProvider, RefreshCancellation) throws -> LimitReading

  @Published private(set) var enabledProviders: Set<LimitProvider>
  /// Vertex AI bills by use and has no limits. VibePulse cannot detect this sign-in, because `agy`
  /// takes it from the shell's environment, and without that it reports the Google account instead.
  @Published private(set) var antigravityUsesVertexAI: Bool
  /// The last good readings. A failed read keeps the old one unless the account changed.
  @Published private(set) var readings: [LimitProvider: LimitReading] = [:]
  @Published private(set) var errors: [LimitProvider: String] = [:]

  // Every menu open asks for a refresh.
  private static let minimumSecondsBetweenReads: TimeInterval = 60
  private static let enabledKey = "limitProviders"
  private static let vertexAIKey = "antigravityUsesVertexAI"

  private let defaults: UserDefaults
  private let read: Read
  private var inFlight: [LimitProvider: RefreshCancellation] = [:]
  private var lastAttempt: [LimitProvider: Date] = [:]
  // Asking these again would use up some of the limit.
  private var costlyProviders: Set<LimitProvider> = []

  init(
    defaults: UserDefaults = .standard,
    read: @escaping Read = { try LimitReader.read($0, cancellation: $1) }
  ) {
    self.defaults = defaults
    self.read = read
    enabledProviders = Set(
      (defaults.stringArray(forKey: Self.enabledKey) ?? []).compactMap(LimitProvider.init))
    antigravityUsesVertexAI = defaults.bool(forKey: Self.vertexAIKey)
  }

  func isBilledByUse(_ provider: LimitProvider) -> Bool {
    provider == .antigravity && antigravityUsesVertexAI
  }

  func setAntigravityUsesVertexAI(_ usesVertexAI: Bool) {
    guard usesVertexAI != antigravityUsesVertexAI else { return }
    antigravityUsesVertexAI = usesVertexAI
    defaults.set(usesVertexAI, forKey: Self.vertexAIKey)
    forget(.antigravity)
    refresh()
  }

  func setProvider(_ provider: LimitProvider, enabled: Bool) {
    guard enabled != enabledProviders.contains(provider) else { return }
    if enabled {
      enabledProviders.insert(provider)
    } else {
      enabledProviders.remove(provider)
      forget(provider)
    }
    defaults.set(enabledProviders.map(\.rawValue).sorted(), forKey: Self.enabledKey)
    refresh()
  }

  private func forget(_ provider: LimitProvider) {
    inFlight.removeValue(forKey: provider)?.cancel()
    readings[provider] = nil
    errors[provider] = nil
    lastAttempt[provider] = nil
    costlyProviders.remove(provider)
  }

  func refresh(now: Date = Date()) {
    for provider in enabledProviders
    where inFlight[provider] == nil && !costlyProviders.contains(provider)
      && !isBilledByUse(provider)
    {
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
    // The provider was turned off or its sign-in changed, and maybe back again, while this ran.
    guard inFlight[provider] === cancellation else { return }
    inFlight[provider] = nil
    switch result {
    case .success(let reading):
      readings[provider] = reading
      errors[provider] = nil
    case .failure(let error):
      errors[provider] = error.localizedDescription
      switch error {
      case LimitReader.ReadError.usedTheModel: costlyProviders.insert(provider)
      // The account changed or was signed out, so the old numbers may belong to another one.
      case LimitReader.ReadError.noLimits, LimitReader.ReadError.signedOut:
        readings[provider] = nil
      default: break
      }
    }
  }
}

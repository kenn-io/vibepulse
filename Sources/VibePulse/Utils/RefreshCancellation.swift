import Foundation

/// Stops the agentsview commands of one refresh once its source settings are out of date.
final class RefreshCancellation: @unchecked Sendable {
  private let lock = NSLock()
  private var cancelled = false
  private var stopActions: [UUID: () -> Void] = [:]

  var isCancelled: Bool { lock.withLock { cancelled } }

  func cancel() {
    let actions = lock.withLock {
      cancelled = true
      defer { stopActions = [:] }
      return Array(stopActions.values)
    }
    for action in actions { action() }
  }

  /// Runs `body`, calling `stop` if the refresh is cancelled before or during it.
  func withStopAction<T>(_ stop: @escaping () -> Void, _ body: () throws -> T) rethrows -> T {
    let id = UUID()
    let alreadyCancelled = lock.withLock {
      if !cancelled { stopActions[id] = stop }
      return cancelled
    }
    if alreadyCancelled { stop() }
    defer { lock.withLock { _ = stopActions.removeValue(forKey: id) } }
    return try body()
  }
}

import Foundation

struct UsageRefreshResult: Sendable {
  let discoveredAgents: [UsageAgent]
  let importErrors: [String]
  let failedAgents: [UsageAgent]
  let machineLabels: MachineLabels?
}

/// Clears the history of an earlier source or timezone from every store, once. The refresh runs it
/// after the new source has answered, so an address that never answers deletes nothing.
final class StoreInvalidation: @unchecked Sendable {
  enum Progress {
    case pending
    case started
    case finished
  }

  private let stores: [UsageStore]
  private let context: UsageDateContext
  private let lock = NSLock()
  private var currentProgress = Progress.pending

  var progress: Progress { lock.withLock { currentProgress } }

  init(stores: [UsageStore], context: UsageDateContext) {
    self.stores = stores
    self.context = context
  }

  func run() throws {
    try lock.withLock {
      guard currentProgress != .finished else { return }
      currentProgress = .started
      for store in stores {
        try store.deleteCurrentDaySamples(using: context)
        try store.deleteRefreshWindowRollups(using: context)
      }
      currentProgress = .finished
    }
  }
}

final class UsageRefreshService: @unchecked Sendable {
  private let fetcher: UsageFetching
  private let store: UsageStore

  init(fetcher: UsageFetching, store: UsageStore) {
    self.fetcher = fetcher
    self.store = store
  }

  /// Imports every discovered agent for the window in `context`, and `yearAgents` for the year.
  func refresh(
    context: UsageDateContext,
    retainedAgents: [UsageAgent] = [],
    yearAgents: Set<UsageAgent> = [],
    invalidation: StoreInvalidation? = nil
  ) throws -> UsageRefreshResult {
    let agents = try fetcher.discoverAgents(using: context).sorted()
    if context.cancellation?.isCancelled == true { throw CancellationError() }
    try invalidation?.run()
    // Agents missing from discovery have no usage in the window, even if another
    // scope's discovery still lists them.
    for agent in Set(store.storedAgents()).union(retainedAgents).subtracting(agents) {
      try store.replaceDailyTotals(tool: agent, totals: [], dateContext: context)
      try store.deleteCurrentDaySamples(for: agent, using: context)
    }
    // CLI labels are already cached by discovery. Server labels refresh independently.
    let machineLabels =
      context.serverURL.isEmpty ? try? fetcher.fetchMachineLabels(using: context) : nil
    let reports = yearAgents.union(agents).sorted().map {
      DailyTotalsFetch(
        fetcher: fetcher, agent: $0,
        context: yearAgents.contains($0) ? context.includingYear() : context)
    }
    let queue = OperationQueue()
    queue.maxConcurrentOperationCount = 2
    queue.addOperations(reports, waitUntilFinished: true)
    var errors: [String] = []
    var failedAgents: [UsageAgent] = []

    // Fetches can finish in any order; imports and errors retain the agent order.
    for report in reports {
      let agent = report.agent
      do {
        let totals = try report.result!.get()
        try store.replaceDailyTotals(
          tool: agent,
          totals: totals,
          dateContext: report.context)
        if let todayTotal = totals.first(where: {
          DateHelper.normalizedDateKey(from: $0.dateKey, in: context.timeZone)
            == context.todayKey
        }) {
          try store.insertSample(
            tool: agent,
            totalCost: todayTotal.cost,
            recordedAt: context.now,
            dateContext: context)
          if let modelBreakdowns = todayTotal.modelBreakdowns {
            try store.insertModelSamplesForRefresh(
              tool: agent,
              modelBreakdowns: modelBreakdowns,
              recordedAt: context.now,
              dateContext: context)
          }
          if let machineBreakdowns = todayTotal.machineBreakdowns {
            try store.insertMachineSamplesForRefresh(
              tool: agent,
              machineBreakdowns: machineBreakdowns,
              recordedAt: context.now,
              dateContext: context)
          }
        } else {
          try store.deleteCurrentDaySamples(for: agent, using: context)
        }
      } catch {
        failedAgents.append(agent)
        errors.append("\(agent.displayName): \(error.localizedDescription)")
      }
    }

    return UsageRefreshResult(
      discoveredAgents: Array(Set(agents + retainedAgents)).sorted(),
      importErrors: errors,
      failedAgents: failedAgents,
      machineLabels: machineLabels)
  }
}

private final class DailyTotalsFetch: Operation, @unchecked Sendable {
  let agent: UsageAgent
  let context: UsageDateContext
  private let fetcher: UsageFetching
  private let lock = NSLock()
  private var fetchedResult: Result<[DailyTotal], Error>?

  // Read only after the queue has finished all operations. This queue is never cancelled.
  var result: Result<[DailyTotal], Error>? {
    lock.withLock { fetchedResult }
  }

  init(fetcher: UsageFetching, agent: UsageAgent, context: UsageDateContext) {
    self.fetcher = fetcher
    self.agent = agent
    self.context = context
  }

  override func main() {
    let result = Result { try fetcher.fetchDailyTotals(for: agent, using: context) }
    lock.withLock { fetchedResult = result }
  }
}

import Foundation
import ServiceManagement

@MainActor
final class AppModel: ObservableObject {
  @Published var menuTotalText: String = Formatters.currencyString(0)
  @Published var cumulativeSeries: [UsageSeriesPoint] = []
  @Published var dailySeries: [UsageSeriesPoint] = []
  @Published var monthlySeries: [UsageSeriesPoint] = []
  @Published var toolTotals: [ToolTotal] = []
  @Published var modelCumulativeSeries: [UsageSeriesPoint] = []
  @Published var modelDailySeries: [UsageSeriesPoint] = []
  @Published var modelMonthlySeries: [UsageSeriesPoint] = []
  @Published var modelTotals: [ToolTotal] = []
  @Published var machineCumulativeSeries: [UsageSeriesPoint] = []
  @Published var machineDailySeries: [UsageSeriesPoint] = []
  @Published var machineMonthlySeries: [UsageSeriesPoint] = []
  @Published var machineTotals: [ToolTotal] = []
  @Published private(set) var chartDateContext = UsageDateContext()
  @Published var lastUpdated: Date?
  @Published var statusMessage: String?
  /// Set for the whole run when a database could not be opened at launch.
  let databaseWarning: String?
  @Published var isRefreshing = false
  @Published var isMaintaining = false
  @Published var chartMode: ChartMode = .today {
    didSet {
      guard chartMode != oldValue else { return }
      if chartMode == .oneYear || oldValue == .oneYear { reloadFromStoreIfTimezoneReady() }
      if chartMode == .oneYear { refreshIfNeeded() }
    }
  }
  @Published var maintenanceMode: MaintenanceMode {
    didSet {
      defaults.set(maintenanceMode.rawValue, forKey: DefaultsKey.maintenanceMode)
      if maintenanceMode == .automatic {
        runMaintenanceIfNeeded()
      }
    }
  }
  @Published var lastMaintenanceAt: Date?
  @Published var maintenanceMessage: String?
  @Published var startAtLogin: Bool {
    didSet {
      setStartAtLogin(enabled: startAtLogin)
    }
  }
  @Published var loginItemMessage: String?
  @Published var agentsviewPath: String {
    didSet {
      defaults.set(
        agentsviewPath, forKey: DefaultsKey.agentsviewPath
      )
      if Self.trimmed(agentsviewPath) != Self.trimmed(oldValue) { sourceConfigurationChanged() }
    }
  }
  @Published var agentsviewServerURL: String {
    didSet {
      defaults.set(
        agentsviewServerURL, forKey: DefaultsKey.agentsviewServerURL
      )
      if UsageFetcher.normalizedServerURL(agentsviewServerURL)
        != UsageFetcher.normalizedServerURL(oldValue)
      {
        loadServerToken()
        sourceConfigurationChanged()
      }
    }
  }
  @Published private(set) var agentsviewServerToken = ""
  @Published private(set) var serverTokenError: String?
  @Published var includeAutomatedSessions: Bool {
    didSet {
      guard includeAutomatedSessions != oldValue else { return }
      defaults.set(includeAutomatedSessions, forKey: DefaultsKey.includeAutomatedSessions)
      reloadFromStoreIfTimezoneReady()
    }
  }
  /// The local CLI always includes automated sessions, whatever was chosen for a server.
  var effectiveIncludeAutomated: Bool {
    agentsviewServerURL.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
      || includeAutomatedSessions
  }
  @Published private(set) var machineLabelSnapshot: MachineLabels?
  @Published private(set) var discoveredAgents: [UsageAgent]
  @Published private(set) var disabledAgentIDs: Set<String>

  @Published var refreshInterval: RefreshInterval {
    didSet {
      defaults.set(refreshInterval.rawValue, forKey: DefaultsKey.refreshInterval)
      scheduleTimer()
    }
  }

  let limits: LimitsModel
  private let defaults: UserDefaults
  private let serverTokens: ServerTokenStoring
  private let agentPreferences: AgentPreferences
  private let settingsWindowController = SettingsWindowController()
  private let welcomeWindowController = WelcomeWindowController()
  private var timer: DispatchSourceTimer?
  private var clockObservers: [NSObjectProtocol] = []
  private var timezoneRefreshState: UsageRefreshTimezoneState
  private var isUpdatingLoginItem = false
  private let combinedStore: UsageStore
  private let nonAutomatedStore: UsageStore
  private var store: UsageStore {
    effectiveIncludeAutomated ? combinedStore : nonAutomatedStore
  }
  private let refreshService: UsageRefreshService
  private let nonAutomatedRefreshService: UsageRefreshService
  private var sourceConfigurationGeneration = 0
  private var lastYearRefresh: UsageDateContext?
  // Agents whose part of the last year import failed. The year view retries only these.
  private var failedYearAgents: Set<UsageAgent> = []
  private var pendingRefresh: (now: Date, refreshHistory: Bool)?
  /// The server token is not part of it, because a new token opens the same archive.
  private struct Source: Equatable {
    let agentsviewPath: String
    let serverURL: String
  }
  /// The source of the stored history. Nil when that is unknown, so the history must be cleared.
  private var storedSource: Source?
  private var sourceNeedsInvalidation = false
  private var sourceEditPause: Task<Void, Never>?
  private let typingPause: @Sendable () async -> Void
  private var refreshCancellation = RefreshCancellation()
  private let fetcher: UsageFetching
  // The source generation whose machine labels are being fetched. A new source does not wait
  // for an old one's request.
  private var machineLabelsInFlight: Int?

  init(
    defaults: UserDefaults = .standard,
    store suppliedStore: UsageStore? = nil,
    nonAutomatedStore suppliedNonAutomatedStore: UsageStore? = nil,
    serverTokens: ServerTokenStoring = KeychainServerTokens(),
    fetcher: UsageFetching = UsageFetcher(),
    typingPause: @escaping @Sendable () async -> Void = {
      try? await Task.sleep(nanoseconds: 1_000_000_000)
    }
  ) {
    self.defaults = defaults
    limits = LimitsModel(defaults: defaults)
    self.typingPause = typingPause
    self.serverTokens = serverTokens
    self.fetcher = fetcher
    sourceNeedsInvalidation = defaults.bool(forKey: DefaultsKey.sourceNeedsInvalidation)
    timezoneRefreshState = UsageRefreshTimezoneState(
      lastSuccessfulTimeZone: defaults.string(forKey: DefaultsKey.lastUsageTimeZone),
      lastInvalidatedTimeZone: defaults.string(forKey: DefaultsKey.lastUsageInvalidatedTimeZone))
    let agentPreferences = AgentPreferences(defaults: defaults)
    agentPreferences.migrateLegacyPreferences()
    self.agentPreferences = agentPreferences
    discoveredAgents = agentPreferences.loadDiscoveredAgents()
    disabledAgentIDs = agentPreferences.loadDisabledAgentIDs()
    let storedInterval = defaults.string(forKey: DefaultsKey.refreshInterval)
    if let storedInterval, let interval = RefreshInterval(rawValue: storedInterval) {
      refreshInterval = interval
    } else if let legacyMinutes = defaults.object(forKey: DefaultsKey.refreshMinutes) as? Double {
      refreshInterval = Self.intervalFromLegacy(minutes: legacyMinutes)
    } else {
      refreshInterval = .fifteenMinutes
    }
    let storedMode = defaults.string(forKey: DefaultsKey.maintenanceMode)
    maintenanceMode = MaintenanceMode(rawValue: storedMode ?? "") ?? .automatic
    if let storedMaintenance = defaults.object(forKey: DefaultsKey.lastMaintenanceAt) as? Double {
      lastMaintenanceAt = Date(timeIntervalSince1970: storedMaintenance)
    }

    agentsviewPath =
      defaults.string(forKey: DefaultsKey.agentsviewPath) ?? ""
    let storedServerURL = defaults.string(forKey: DefaultsKey.agentsviewServerURL) ?? ""
    agentsviewServerURL = storedServerURL
    do {
      agentsviewServerToken = try serverTokens.read(server: storedServerURL)
    } catch {
      serverTokenError = error.localizedDescription
    }
    includeAutomatedSessions =
      defaults.object(forKey: DefaultsKey.includeAutomatedSessions) as? Bool ?? true
    machineLabelSnapshot = defaults.data(forKey: DefaultsKey.machineLabels).flatMap {
      try? JSONDecoder().decode(MachineLabels.self, from: $0)
    }
    startAtLogin = Self.currentLoginItemEnabled()

    if SMAppService.mainApp.status == .requiresApproval {
      loginItemMessage = "Enable VibePulse in System Settings > Login Items."
    }

    // Each database falls back alone, so one unreadable file keeps the other's history.
    var databaseError: Error?
    func openStore(_ open: () throws -> UsageStore) -> UsageStore {
      do {
        return try open()
      } catch {
        databaseError = error
        return try! UsageStore(path: ":memory:")
      }
    }
    combinedStore = openStore { try suppliedStore ?? UsageStore.defaultStore() }
    nonAutomatedStore = openStore {
      try suppliedNonAutomatedStore
        ?? (suppliedStore != nil
          ? UsageStore(path: ":memory:") : UsageStore.defaultStore(includeAutomated: false))
    }
    databaseWarning = databaseError.map {
      "Database unavailable. Running without persistence. \($0.localizedDescription)"
    }
    refreshService = UsageRefreshService(fetcher: fetcher, store: combinedStore)
    nonAutomatedRefreshService = UsageRefreshService(fetcher: fetcher, store: nonAutomatedStore)
    clockObservers = [
      NotificationCenter.default.addObserver(
        forName: .NSSystemTimeZoneDidChange,
        object: nil,
        queue: .main
      ) { [weak self] _ in
        Task { @MainActor [weak self] in
          self?.handleSystemTimeZoneChange()
        }
      },
      // Posted at midnight, or on wake when the Mac slept through it.
      NotificationCenter.default.addObserver(
        forName: .NSCalendarDayChanged,
        object: nil,
        queue: .main
      ) { [weak self] _ in
        Task { @MainActor [weak self] in
          self?.handleCalendarDayChange()
        }
      },
    ]

    storedSource = sourceNeedsInvalidation ? nil : currentSource
    let initialContext = UsageDateContext()
    if !sourceNeedsInvalidation,
      !timezoneRefreshState.shouldInvalidateCurrentDay(
        for: initialContext.timeZone.identifier)
    {
      reloadFromStore(context: initialContext)
    }
    scheduleTimer()
    refreshNow()
    runMaintenanceIfNeeded()
    DispatchQueue.main.async {
      self.showWelcomeIfNeeded()
    }
  }

  deinit {
    timer?.cancel()
    clockObservers.forEach(NotificationCenter.default.removeObserver)
  }

  func refreshIfNeeded(now: Date = Date()) {
    let context = UsageDateContext(now: now)
    if let lastUpdated, statusMessage == nil,
      !needsYearRefresh(context: context), yearAgentsToRetry.isEmpty,
      !timezoneRefreshState.shouldInvalidateCurrentDay(for: context.timeZone.identifier),
      lastUpdated >= context.startOfToday, lastUpdated <= now,
      now.timeIntervalSince(lastUpdated) < Double(refreshInterval.seconds)
    {
      return
    }
    refreshNow(now: now, refreshHistory: false)
  }

  private var yearAgentsToRetry: Set<UsageAgent> {
    chartMode == .oneYear ? failedYearAgents : []
  }

  private func needsYearRefresh(context: UsageDateContext) -> Bool {
    guard chartMode == .oneYear else { return false }
    guard let lastYearRefresh else { return true }
    return lastYearRefresh.todayKey != context.todayKey
      || lastYearRefresh.timeZone.identifier != context.timeZone.identifier
      || lastYearRefresh.now > context.now
  }

  func refreshNow(now: Date = Date(), refreshHistory: Bool = true) {
    limits.refresh()
    // Keep the newest request and any explicit request for history. Repeated menu
    // opens while busy need one follow-up, not one request per open or no request.
    pendingRefresh = (now, refreshHistory || (pendingRefresh?.refreshHistory ?? false))
    guard !isRefreshing else { return }
    isRefreshing = true
    Task {
      while pendingRefresh != nil {
        await waitForSourceEdits()
        guard let request = pendingRefresh else { break }
        pendingRefresh = nil
        await refreshUsage(now: request.now, refreshHistory: request.refreshHistory)
      }
      isRefreshing = false
    }
  }

  private func sourceConfigurationChanged() {
    sourceConfigurationGeneration += 1
    sourceNeedsInvalidation = storedSource != currentSource
    defaults.set(sourceNeedsInvalidation, forKey: DefaultsKey.sourceNeedsInvalidation)
    clearPublishedUsage()
    // An edit that was undone before it took effect gets its history back.
    reloadFromStoreIfTimezoneReady()
    refreshCancellation.cancel()
    sourceEditPause?.cancel()
    sourceEditPause = Task { [typingPause] in await typingPause() }
    refreshNow(refreshHistory: false)
  }

  private var currentSource: Source {
    Source(
      agentsviewPath: Self.trimmed(agentsviewPath),
      serverURL: UsageFetcher.normalizedServerURL(agentsviewServerURL))
  }

  /// Settings change on every keystroke, so a refresh waits until typing pauses.
  private func waitForSourceEdits() async {
    while let pause = sourceEditPause {
      await pause.value
      if sourceEditPause == pause { sourceEditPause = nil }
    }
  }

  private static func trimmed(_ setting: String) -> String {
    setting.trimmingCharacters(in: .whitespacesAndNewlines)
  }

  private func loadServerToken() {
    agentsviewServerToken = ""
    serverTokenError = nil
    do {
      agentsviewServerToken = try serverTokens.read(server: agentsviewServerURL)
    } catch {
      serverTokenError = error.localizedDescription
    }
  }

  func setServerToken(_ token: String) {
    let token = token.trimmingCharacters(in: .whitespacesAndNewlines)
    do {
      try serverTokens.write(token, server: agentsviewServerURL)
      serverTokenError = nil
      if agentsviewServerToken != token {
        agentsviewServerToken = token
        sourceConfigurationChanged()
      }
    } catch {
      serverTokenError = error.localizedDescription
    }
  }

  private func refreshUsage(now: Date, refreshHistory: Bool) async {
    statusMessage = nil
    refreshCancellation = RefreshCancellation()
    let sourceGeneration = sourceConfigurationGeneration
    let includeYear =
      (refreshHistory && chartMode == .oneYear)
      || needsYearRefresh(context: UsageDateContext(now: now))
    let context = UsageDateContext(
      now: now, includesYear: includeYear,
      serverURL: Self.trimmed(agentsviewServerURL),
      serverToken: agentsviewServerToken,
      agentsviewPath: Self.trimmed(agentsviewPath),
      cancellation: refreshCancellation)
    let retainedAgents = !includeYear && lastYearRefresh != nil ? discoveredAgents : []
    let previousAgents = discoveredAgents
    let retriedYearAgents = includeYear ? [] : yearAgentsToRetry
    if includeYear {
      lastYearRefresh = nil
      failedYearAgents = []
    }
    let invalidateCurrentDay = timezoneRefreshState.shouldInvalidateCurrentDay(
      for: context.timeZone.identifier)
    if invalidateCurrentDay { clearPublishedUsage() }

    // A source change invalidates the entire displayed history, including the inactive scope.
    let source = currentSource
    let previousSource = storedSource
    let invalidatesSource = sourceNeedsInvalidation
    var invalidation: StoreInvalidation?
    if invalidatesSource || invalidateCurrentDay {
      invalidation = StoreInvalidation(
        stores: [combinedStore, nonAutomatedStore],
        context: UsageDateContext(
          now: now, timeZone: context.timeZone,
          includesYear: invalidatesSource || context.includesYear))
    }

    refreshMachineLabels(context: context, sourceGeneration: sourceGeneration)
    // Prioritize the visible history, then update the other cache without holding
    // the first result off screen. CLI mode only supports the combined history.
    let scopes =
      context.serverURL.isEmpty ? [true] : [effectiveIncludeAutomated, !effectiveIncludeAutomated]
    var succeeded: [UsageRefreshResult] = []
    var errors: [String] = []
    var failedScopeReason: String?
    var failedAgents: Set<UsageAgent> = []
    for includeAutomated in scopes {
      let service = includeAutomated ? refreshService : nonAutomatedRefreshService
      let scopeContext = UsageDateContext(
        now: context.now, timeZone: context.timeZone, includesYear: context.includesYear,
        includeAutomated: includeAutomated, serverURL: context.serverURL,
        serverToken: context.serverToken,
        agentsviewPath: context.agentsviewPath,
        cancellation: context.cancellation)
      // Unknown while the refresh can be clearing the old history.
      if sourceNeedsInvalidation { storedSource = nil }
      let report = await Task.detached(priority: .userInitiated) { [invalidation] in
        Result {
          try service.refresh(
            context: scopeContext, retainedAgents: retainedAgents,
            yearAgents: retriedYearAgents, invalidation: invalidation)
        }
      }.value
      if invalidatesSource, let invalidation {
        settleSource(
          after: invalidation, from: previousSource, to: source,
          sourceGeneration: sourceGeneration)
      }
      guard refreshContextIsCurrent(context, sourceGeneration: sourceGeneration) else { return }
      switch report {
      case .success(let result):
        succeeded.append(result)
        for error in result.importErrors where !errors.contains(error) { errors.append(error) }
        failedAgents.formUnion(result.failedAgents)
        if let labels = result.machineLabels { publishMachineLabels(labels) }
        // Keep the other scope's agents until its discovery has completed.
        let agents = Array(Set(succeeded.flatMap(\.discoveredAgents) + previousAgents)).sorted()
        let agentsChanged = discoveredAgents != agents
        discoveredAgents = agents
        timezoneRefreshState.completeRefresh(
          for: context.timeZone.identifier, invalidatedCurrentDay: invalidateCurrentDay,
          hasImportErrors: !errors.isEmpty)
        persistTimezoneRefreshState()
        if includeAutomated == effectiveIncludeAutomated || agentsChanged {
          reloadFromStore(context: UsageDateContext())
        }
      case .failure(let error):
        let reason = error.localizedDescription
        if reason == failedScopeReason {
          // Both reports failed for the same reason, such as an unreachable server.
          errors = [reason]
        } else {
          errors.append((includeAutomated ? "" : "Without automated sessions: ") + reason)
        }
        failedScopeReason = reason
      }
    }
    if !succeeded.isEmpty {
      let keptAgents = succeeded.count < scopes.count ? previousAgents : []
      let agents = Array(Set(succeeded.flatMap(\.discoveredAgents) + keptAgents)).sorted()
      let agentsChanged = discoveredAgents != agents
      discoveredAgents = agents
      agentPreferences.saveDiscoveredAgents(discoveredAgents)
      if agentsChanged { reloadFromStore(context: UsageDateContext()) }
    }
    statusMessage = errors.isEmpty ? nil : errors.joined(separator: " | ")
    if errors.isEmpty { lastUpdated = context.now }
    if succeeded.count == scopes.count {
      if context.includesYear {
        lastYearRefresh = context
        failedYearAgents = failedAgents
      } else {
        failedYearAgents.subtract(retriedYearAgents.subtracting(failedAgents))
      }
    }
    if !context.includesYear && needsYearRefresh(context: UsageDateContext()) {
      refreshNow(refreshHistory: false)
    }
  }

  private func settleSource(
    after invalidation: StoreInvalidation, from previous: Source?, to source: Source,
    sourceGeneration: Int
  ) {
    switch invalidation.progress {
    case .pending: storedSource = previous
    case .started: storedSource = nil
    case .finished: storedSource = source
    }
    sourceNeedsInvalidation = storedSource != currentSource
    // A database that could not be opened still holds the old history, for the next launch to clear.
    let missedADatabase = invalidation.progress != .pending && databaseWarning != nil
    defaults.set(
      sourceNeedsInvalidation || missedADatabase, forKey: DefaultsKey.sourceNeedsInvalidation)
    // The old source came back while the other one was being asked.
    if sourceGeneration != sourceConfigurationGeneration { reloadFromStoreIfTimezoneReady() }
  }

  private func refreshContextIsCurrent(
    _ context: UsageDateContext, sourceGeneration: Int
  ) -> Bool {
    let timezoneChanged = UsageDateContext().timeZone.identifier != context.timeZone.identifier
    if timezoneChanged {
      clearPublishedUsage()
      timezoneRefreshState.markTimezoneChange()
    }
    guard !timezoneChanged, sourceGeneration == sourceConfigurationGeneration else {
      if pendingRefresh == nil { refreshNow(refreshHistory: false) }
      return false
    }
    return true
  }

  private func refreshMachineLabels(context: UsageDateContext, sourceGeneration: Int) {
    guard !context.serverURL.isEmpty, machineLabelsInFlight != sourceGeneration else { return }
    machineLabelsInFlight = sourceGeneration
    Task { [weak self, fetcher] in
      let labels = await Task.detached(priority: .utility) {
        try? fetcher.fetchMachineLabels(using: context)
      }.value
      guard let self else { return }
      if self.machineLabelsInFlight == sourceGeneration { self.machineLabelsInFlight = nil }
      guard self.sourceConfigurationGeneration == sourceGeneration, let labels else { return }
      self.publishMachineLabels(labels)
    }
  }

  private func publishMachineLabels(_ labels: MachineLabels) {
    var labels = labels
    // The CLI names only the machines in the requested window, and the year view shows older ones.
    if labels.serverURL.isEmpty, let known = machineLabelSnapshot, known.serverURL.isEmpty {
      labels = MachineLabels(
        serverURL: "", labels: known.labels.merging(labels.labels) { _, new in new })
    }
    machineLabelSnapshot = labels
    defaults.set(try? JSONEncoder().encode(labels), forKey: DefaultsKey.machineLabels)
  }

  private func handleSystemTimeZoneChange() {
    clearPublishedUsage()
    timezoneRefreshState.markTimezoneChange()
    refreshNow()
  }

  private func handleCalendarDayChange() {
    // Show the new day's total even if the refresh below fails.
    reloadFromStoreIfTimezoneReady()
    refreshNow(refreshHistory: false)
  }

  private func persistTimezoneRefreshState() {
    if let lastSuccessfulTimeZone = timezoneRefreshState.lastSuccessfulTimeZone {
      defaults.set(lastSuccessfulTimeZone, forKey: DefaultsKey.lastUsageTimeZone)
    }
    if let lastInvalidatedTimeZone = timezoneRefreshState.lastInvalidatedTimeZone {
      defaults.set(
        lastInvalidatedTimeZone,
        forKey: DefaultsKey.lastUsageInvalidatedTimeZone)
    }
  }

  private func clearPublishedUsage() {
    menuTotalText = Formatters.currencyString(0)
    cumulativeSeries = []
    dailySeries = []
    monthlySeries = []
    toolTotals = []
    modelCumulativeSeries = []
    modelDailySeries = []
    modelMonthlySeries = []
    modelTotals = []
    machineCumulativeSeries = []
    machineDailySeries = []
    machineMonthlySeries = []
    machineTotals = []
    lastUpdated = nil
    lastYearRefresh = nil
    failedYearAgents = []
  }

  private func showWelcomeIfNeeded() {
    if !defaults.bool(forKey: DefaultsKey.welcomeKey) {
      welcomeWindowController.show(model: self) { [self] in
        defaults.set(true, forKey: DefaultsKey.welcomeKey)
      }
    }
  }

  func openSettings() {
    settingsWindowController.show(model: self)
  }

  // The snapshot remembers its server, so labels from a previously configured
  // server are never shown against the current one.
  var machineLabels: [String: String] {
    machineLabelSnapshot?.labels(forConfiguredServerURL: agentsviewServerURL) ?? [:]
  }

  var hasDiscoveryCache: Bool {
    agentPreferences.hasDiscoveryCache
  }

  func isAgentEnabled(_ agent: UsageAgent) -> Bool {
    !disabledAgentIDs.contains(agent.rawValue)
  }

  func setAgent(_ agent: UsageAgent, enabled: Bool) {
    if enabled {
      disabledAgentIDs.remove(agent.rawValue)
    } else {
      disabledAgentIDs.insert(agent.rawValue)
    }
    agentPreferences.saveDisabledAgentIDs(disabledAgentIDs)
    reloadFromStoreIfTimezoneReady()
  }

  private var activeTools: [UsageAgent] {
    AgentPreferences.enabledAgents(
      from: discoveredAgents,
      disabledAgentIDs: disabledAgentIDs)
  }

  private func reloadFromStore(context: UsageDateContext = UsageDateContext()) {
    let tools = activeTools
    let startOfDay = context.startOfToday
    let now = context.now
    var cumulativePoints: [UsageSeriesPoint] = []

    for tool in tools {
      let samples = store.fetchSamples(tool: tool, from: startOfDay, to: now)
      cumulativePoints.append(
        contentsOf: samples.map {
          UsageSeriesPoint(tool: tool, date: $0.recordedAt, cost: $0.totalCost)
        })
    }

    cumulativeSeries = cumulativePoints.sorted { $0.date < $1.date }

    let modelSamples = store.fetchModelSamples(tools: tools, from: startOfDay, to: now)
    modelCumulativeSeries = UsageSeriesAggregation.cumulativeModelSeries(from: modelSamples)
    let machineSamples = store.fetchMachineSamples(tools: tools, from: startOfDay, to: now)
    machineCumulativeSeries = UsageSeriesAggregation.cumulativeMachineSeries(from: machineSamples)

    let displayContext = UsageDateContext(
      now: context.now, timeZone: context.timeZone, includesYear: chartMode == .oneYear)
    chartDateContext = displayContext
    let sinceKey = displayContext.usageWindowStartKey
    let rollups = store.fetchDailyRollups(
      since: sinceKey,
      through: context.todayKey,
      timeZone: context.timeZone)
    var dates = DateKeyCache(timeZone: context.timeZone)
    dailySeries = rollups.compactMap { rollup in
      guard
        tools.contains(rollup.tool),
        let date = dates.date(fromKey: rollup.dateKey)
      else {
        return nil
      }
      return UsageSeriesPoint(tool: rollup.tool, date: date, cost: rollup.totalCost)
    }

    let modelRollups = store.fetchModelDailyRollups(
      since: sinceKey,
      through: context.todayKey,
      tools: tools,
      timeZone: context.timeZone)
    modelDailySeries = aggregateModelDailySeries(
      modelRollups,
      timeZone: context.timeZone)
    let machineRollups = store.fetchMachineDailyRollups(
      since: sinceKey,
      through: context.todayKey,
      tools: tools,
      timeZone: context.timeZone)
    machineDailySeries = UsageSeriesAggregation.dailyMachineSeries(
      from: machineRollups,
      timeZone: context.timeZone)
    if chartMode == .oneYear {
      monthlySeries = UsageSeriesAggregation.monthlySeries(
        from: dailySeries, context: displayContext)
      modelMonthlySeries = UsageSeriesAggregation.monthlySeries(
        from: modelDailySeries, context: displayContext)
      machineMonthlySeries = UsageSeriesAggregation.monthlySeries(
        from: machineDailySeries, context: displayContext)
    }

    var totals: [ToolTotal] = []
    for tool in tools {
      let dailyTotal = store.dailyTotal(for: context.todayKey, tool: tool)
      let totalCost =
        dailyTotal ?? store.latestSample(
          tool: tool,
          from: context.startOfToday,
          to: context.startOfNextDay)?.totalCost ?? 0
      totals.append(ToolTotal(tool: tool, totalCost: totalCost))
    }
    toolTotals = totals
    modelTotals = aggregateModelTotals(modelRollups, todayKey: context.todayKey)
    machineTotals = UsageSeriesAggregation.machineTotals(
      from: machineRollups, dateKey: context.todayKey)
    let combined = totals.reduce(0) { $0 + $1.totalCost }
    menuTotalText = Formatters.currencyString(combined)
  }

  private func reloadFromStoreIfTimezoneReady() {
    let context = UsageDateContext()
    guard !sourceNeedsInvalidation,
      !timezoneRefreshState.shouldDeferStoreReload(for: context.timeZone.identifier)
    else {
      return
    }
    reloadFromStore(context: context)
  }

  private func aggregateModelDailySeries(
    _ rollups: [ModelDailyRollup],
    timeZone: TimeZone
  ) -> [UsageSeriesPoint] {
    var totalsByDateAndModel: [ModelDailyKey: Double] = [:]
    for rollup in rollups {
      let key = ModelDailyKey(dateKey: rollup.dateKey, modelName: rollup.modelName)
      totalsByDateAndModel[key, default: 0] += rollup.totalCost
    }

    var dates = DateKeyCache(timeZone: timeZone)
    return totalsByDateAndModel.compactMap { key, totalCost in
      guard let date = dates.date(fromKey: key.dateKey) else {
        return nil
      }
      return UsageSeriesPoint(series: .model(key.modelName), date: date, cost: totalCost)
    }
    .sorted {
      if $0.date == $1.date {
        return $0.series.sortKey < $1.series.sortKey
      }
      return $0.date < $1.date
    }
  }

  private func aggregateModelTotals(
    _ rollups: [ModelDailyRollup],
    todayKey: String
  ) -> [ToolTotal] {
    var totalsByModel: [String: Double] = [:]
    for rollup in rollups where rollup.dateKey == todayKey {
      totalsByModel[rollup.modelName, default: 0] += rollup.totalCost
    }

    return totalsByModel.map { modelName, totalCost in
      ToolTotal(series: .model(modelName), totalCost: totalCost)
    }
    .sorted { $0.series.sortKey < $1.series.sortKey }
  }

  private struct ModelDailyKey: Hashable {
    let dateKey: String
    let modelName: String
  }

  func runMaintenance(force: Bool = false) {
    guard !isMaintaining else { return }
    guard force || maintenanceMode == .automatic else { return }

    if !force, let lastMaintenanceAt, Date().timeIntervalSince(lastMaintenanceAt) < 60 * 60 * 24 {
      return
    }

    isMaintaining = true
    maintenanceMessage = nil

    DispatchQueue.global(qos: .background).async { [combinedStore, nonAutomatedStore] in
      do {
        let dateUpdated = try [combinedStore, nonAutomatedStore].reduce(0) { total, store in
          total
            + (try store.storedAgents().reduce(0) { count, tool in
              count + (try store.normalizeDailyRollupDates(for: tool))
                + (try store.normalizeModelDailyRollupDates(for: tool))
                + (try store.normalizeMachineDailyRollupDates(for: tool))
            })
        }
        let message =
          "Maintenance complete. Normalized \(dateUpdated) daily totals."
        let now = Date()
        DispatchQueue.main.async {
          self.maintenanceMessage = message
          self.lastMaintenanceAt = now
          self.defaults.set(now.timeIntervalSince1970, forKey: DefaultsKey.lastMaintenanceAt)
          self.reloadFromStoreIfTimezoneReady()
          self.isMaintaining = false
        }
      } catch {
        DispatchQueue.main.async {
          self.maintenanceMessage = "Maintenance failed: \(error.localizedDescription)"
          self.isMaintaining = false
        }
      }
    }
  }

  private func runMaintenanceIfNeeded() {
    runMaintenance(force: false)
  }

  private static func intervalFromLegacy(minutes: Double) -> RefreshInterval {
    switch minutes {
    case ..<10:
      return .fiveMinutes
    case ..<30:
      return .fifteenMinutes
    case ..<120:
      return .oneHour
    case ..<600:
      return .fourHours
    default:
      return .oneDay
    }
  }

  private static func currentLoginItemEnabled() -> Bool {
    switch SMAppService.mainApp.status {
    case .enabled, .requiresApproval:
      return true
    default:
      return false
    }
  }

  private func setStartAtLogin(enabled: Bool) {
    guard !isUpdatingLoginItem else { return }
    isUpdatingLoginItem = true
    defer { isUpdatingLoginItem = false }

    do {
      if enabled {
        try SMAppService.mainApp.register()
      } else {
        try SMAppService.mainApp.unregister()
      }
      if SMAppService.mainApp.status == .requiresApproval {
        loginItemMessage = "Enable VibePulse in System Settings > Login Items."
      } else {
        loginItemMessage = nil
      }
    } catch {
      loginItemMessage = "Login item update failed: \(error.localizedDescription)"
      startAtLogin = Self.currentLoginItemEnabled()
    }
  }

  private func scheduleTimer() {
    timer?.cancel()
    let timer = DispatchSource.makeTimerSource(queue: DispatchQueue.global(qos: .background))
    let intervalSeconds = max(60, refreshInterval.seconds)
    timer.schedule(
      deadline: .now() + .seconds(intervalSeconds), repeating: .seconds(intervalSeconds))
    timer.setEventHandler { [weak self] in
      Task { @MainActor in
        self?.refreshNow(refreshHistory: false)
      }
    }
    timer.resume()
    self.timer = timer
  }

  private enum DefaultsKey {
    static let welcomeKey = "hasSeenWelcome"
    static let refreshMinutes = "refreshMinutes"
    static let includeAutomatedSessions = "includeAutomatedSessions"
    static let refreshInterval = "refreshInterval"
    static let agentsviewPath = "agentsviewPath"
    static let agentsviewServerURL = "agentsviewServerURL"
    static let sourceNeedsInvalidation = "usageSourceNeedsInvalidation"
    static let machineLabels = "machineLabels"
    static let maintenanceMode = "maintenanceMode"
    static let lastMaintenanceAt = "lastMaintenanceAt"
    static let lastUsageTimeZone = "lastUsageTimeZone"
    static let lastUsageInvalidatedTimeZone = "lastUsageInvalidatedTimeZone"
  }
}

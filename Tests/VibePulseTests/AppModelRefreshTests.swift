import Combine
import SwiftUI
import XCTest

@testable import VibePulse

final class AppModelRefreshTests: XCTestCase {
  @MainActor
  func testConditionalRefreshReusesFreshUsageAndManualRefreshStillFetches() async throws {
    let (model, fetcher, store) = try makeModel()
    await finishRefresh(model)
    XCTAssertEqual(fetcher.requestCount, 1)

    model.refreshIfNeeded()
    XCTAssertFalse(model.isRefreshing)
    await finishRefresh(model)
    XCTAssertEqual(fetcher.requestCount, 1)
    XCTAssertEqual(store.dailyTotal(for: UsageDateContext().todayKey, tool: .codex), 1)

    model.refreshNow()
    await finishRefresh(model)
    XCTAssertEqual(fetcher.requestCount, 2)
    XCTAssertEqual(store.dailyTotal(for: UsageDateContext().todayKey, tool: .codex), 2)
  }

  @MainActor
  func testConditionalRefreshRunsAtIntervalBoundaryAndAfterClockMovesBackwards() async throws {
    let (model, fetcher, _) = try makeModel()
    await finishRefresh(model)
    let lastUpdated = try XCTUnwrap(
      Calendar.current.date(from: DateComponents(year: 2026, month: 7, day: 2, hour: 12)))
    model.lastUpdated = lastUpdated

    model.refreshIfNeeded(now: lastUpdated.addingTimeInterval(299))
    await finishRefresh(model)
    XCTAssertEqual(fetcher.requestCount, 1)

    model.refreshIfNeeded(now: lastUpdated.addingTimeInterval(300))
    await finishRefresh(model)
    XCTAssertEqual(fetcher.requestCount, 2)

    model.refreshIfNeeded(now: lastUpdated.addingTimeInterval(-1))
    await finishRefresh(model)
    XCTAssertEqual(fetcher.requestCount, 3)
  }

  @MainActor
  func testOpeningMenuRefreshesUsageBeforeIntervalExpires() async throws {
    let (model, fetcher, store) = try makeModel()
    await finishRefresh(model)
    XCTAssertEqual(model.toolTotals.first?.totalCost, 1)
    let view = NSHostingView(
      rootView: MenuContentView()
        .environmentObject(model)
        .environmentObject(UpdaterController()))
    view.frame = NSRect(x: 0, y: 0, width: 360, height: 480)
    let window = showMenuWindow(containing: view)
    defer { window.close() }
    view.layoutSubtreeIfNeeded()
    await waitForMenuTotal(2, model: model)
    await finishRefresh(model)
    XCTAssertEqual(fetcher.requestCount, 2)
    XCTAssertEqual(store.dailyTotal(for: UsageDateContext().todayKey, tool: .codex), 2)
    XCTAssertEqual(model.toolTotals.first?.totalCost, 2)

    let unrelatedWindow = NSWindow(
      contentRect: .zero, styleMask: [.titled], backing: .buffered, defer: false)
    unrelatedWindow.becomeKey()
    XCTAssertFalse(model.isRefreshing)
    XCTAssertEqual(fetcher.requestCount, 2)

    window.orderOut(nil)
    window.makeKeyAndOrderFront(nil)
    if !window.isKeyWindow { window.becomeKey() }
    await waitForMenuTotal(3, model: model)
    await finishRefresh(model)
    XCTAssertEqual(fetcher.requestCount, 3)
    XCTAssertEqual(model.toolTotals.first?.totalCost, 3)
  }

  @MainActor
  func testSourceChangeBeforeStartupRequestUsesLatestSource() async throws {
    let (model, fetcher, _) = try makeModel()
    model.agentsviewServerURL = "https://example.com"
    await finishRefresh(model)
    XCTAssertNotNil(model.lastUpdated)
    XCTAssertEqual(fetcher.requestCount, 2)

    model.refreshIfNeeded()
    await finishRefresh(model)
    XCTAssertEqual(fetcher.requestCount, 2)
  }

  @MainActor
  func testSourceChangedAndRestoredBeforeStartupCoalescesRequests() async throws {
    for (setting, otherSource) in [
      (\AppModel.agentsviewServerURL, "https://example.com"),
      (\AppModel.agentsviewPath, "/example/agentsview"),
    ] {
      let (model, fetcher, store) = try makeModel()
      let originalSource = model[keyPath: setting]

      // These changes occur before the queued startup request begins.
      model[keyPath: setting] = otherSource
      model[keyPath: setting] = originalSource
      await finishRefresh(model)
      XCTAssertNotNil(model.lastUpdated)

      model.refreshIfNeeded()
      await finishRefresh(model)
      XCTAssertEqual(fetcher.requestCount, 1)
      XCTAssertEqual(store.dailyTotal(for: UsageDateContext().todayKey, tool: .codex), 1)

      model.refreshIfNeeded()
      await finishRefresh(model)
      XCTAssertEqual(fetcher.requestCount, 1)
    }
  }

  @MainActor
  func testConditionalRefreshRunsWhenSourceChanges() async throws {
    let (model, fetcher, _) = try makeModel()
    await finishRefresh(model)
    model.agentsviewServerURL = "https://example.com"
    model.refreshIfNeeded()
    await finishRefresh(model)
    XCTAssertEqual(fetcher.requestCount, 3)

    model.agentsviewPath = "/example/agentsview"
    model.refreshIfNeeded()
    await finishRefresh(model)
    XCTAssertEqual(fetcher.requestCount, 5)
  }

  @MainActor
  func testSourceChangeRefreshesWithoutTheTimerOrMenu() async throws {
    let (model, _, _) = try makeModel()
    await finishRefresh(model)

    model.agentsviewPath = "/example/agentsview"
    XCTAssertTrue(model.toolTotals.isEmpty)
    await waitForMenuTotal(2, model: model)
  }

  @MainActor
  func testRewritingTheSameSourceKeepsTodaysSamples() async throws {
    let (model, fetcher, _) = try makeModel()
    await finishRefresh(model)
    model.agentsviewServerURL = "https://example.com"
    model.agentsviewPath = "/example/agentsview"
    model.refreshNow()
    await finishRefresh(model)
    let requests = fetcher.requestCount

    model.agentsviewServerURL = " https://example.com/ "
    model.agentsviewPath = "/example/agentsview "
    XCTAssertFalse(model.cumulativeSeries.isEmpty)
    model.refreshNow()
    await finishRefresh(model)
    XCTAssertEqual(fetcher.requestCount, requests + 2)
    XCTAssertEqual(model.cumulativeSeries.count, 2)
  }

  @MainActor
  func testUndoingASourceEditWhileTypingKeepsTodaysSamples() async throws {
    for setting in [\AppModel.agentsviewServerURL, \AppModel.agentsviewPath] {
      let (model, _, _) = try makeModel()
      await finishRefresh(model)

      model[keyPath: setting] = "x"
      XCTAssertTrue(model.cumulativeSeries.isEmpty)
      model[keyPath: setting] = ""
      XCTAssertEqual(model.cumulativeSeries.map(\.cost), [1])
      await finishRefresh(model)
      XCTAssertEqual(model.cumulativeSeries.map(\.cost), [1, 2])
    }
  }

  @MainActor
  func testReturningToASourceAfterUsingAnotherClearsTodaysSamples() async throws {
    let (model, _, _) = try makeModel()
    await finishRefresh(model)
    model.agentsviewPath = "/example/agentsview"
    await finishRefresh(model)

    model.agentsviewPath = ""
    XCTAssertTrue(model.cumulativeSeries.isEmpty)
    await finishRefresh(model)
    XCTAssertEqual(model.cumulativeSeries.map(\.cost), [3])
  }

  @MainActor
  func testHistoryOutlastsASourceThatNeverAnswers() async throws {
    let store = try UsageStore(path: ":memory:")
    let fetcher = ScopedUsageFetcher()
    let defaults = try makeDefaults(serverURL: "", includeAutomated: true)
    let model = AppModel(
      defaults: defaults, store: store, serverTokens: MemoryServerTokens(), fetcher: fetcher,
      typingPause: {})
    await finishRefresh(model)

    fetcher.setFailing(true)
    model.agentsviewPath = "/example/mistyped"
    await finishRefresh(model)
    XCTAssertNotNil(model.statusMessage)
    XCTAssertTrue(model.cumulativeSeries.isEmpty)
    XCTAssertEqual(store.dailyTotal(for: UsageDateContext().todayKey, tool: .codex), 100)

    model.agentsviewPath = ""
    XCTAssertEqual(model.cumulativeSeries.map(\.cost), [100])
    XCTAssertEqual(model.menuTotalText, Formatters.currencyString(100))
    await finishRefresh(model)
    XCTAssertFalse(defaults.bool(forKey: "usageSourceNeedsInvalidation"))
  }

  @MainActor
  func testANewTokenKeepsTheHistoryAndANewServerReplacesIt() async throws {
    let context = UsageDateContext()
    let olderKey = DateHelper.dateKey(
      for: context.calendar.date(byAdding: .day, value: -60, to: context.startOfToday)!,
      in: context.timeZone)
    let combined = try UsageStore(path: ":memory:")
    let excluded = try UsageStore(path: ":memory:")
    for store in [combined, excluded] {
      try store.upsertDailyTotals(
        tool: .codex, totals: [DailyTotal(dateKey: olderKey, cost: 3)],
        dateContext: UsageDateContext(includesYear: true))
    }
    let model = AppModel(
      defaults: try makeDefaults(serverURL: "https://example.com", includeAutomated: true),
      store: combined, nonAutomatedStore: excluded, serverTokens: MemoryServerTokens(),
      fetcher: ScopedUsageFetcher(), typingPause: {})
    await finishRefresh(model)

    model.setServerToken("new-token")
    await finishRefresh(model)
    XCTAssertEqual(combined.dailyTotal(for: olderKey, tool: .codex), 3)
    XCTAssertEqual(excluded.dailyTotal(for: olderKey, tool: .codex), 3)

    model.agentsviewServerURL = "https://other.example.com"
    await finishRefresh(model)
    XCTAssertNil(combined.dailyTotal(for: olderKey, tool: .codex))
    XCTAssertNil(excluded.dailyTotal(for: olderKey, tool: .codex))
  }

  @MainActor
  func testARecentRefreshKeepsTheNamesOfOlderMachines() async throws {
    let defaults = try makeDefaults(serverURL: "", includeAutomated: true)
    let model = AppModel(
      defaults: defaults, store: try UsageStore(path: ":memory:"),
      serverTokens: MemoryServerTokens(), fetcher: WindowedLabelsFetcher(), typingPause: {})
    await finishRefresh(model)
    model.chartMode = .oneYear
    await finishRefresh(model)

    model.refreshNow(refreshHistory: false)
    await finishRefresh(model)
    XCTAssertEqual(model.machineLabels, ["old": "Old laptop", "new": "Renamed laptop"])
  }

  @MainActor
  func testChangingThePathStopsAHungCommand() async throws {
    let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
    try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
    defer { try? FileManager.default.removeItem(at: directory) }
    let started = directory.appendingPathComponent("started")
    XCTAssertEqual(mkfifo(started.path, 0o600), 0)
    func makeCommand(_ name: String, _ script: String) throws -> String {
      let url = directory.appendingPathComponent(name)
      try Data("#!/bin/sh\n\(script)\n".utf8).write(to: url)
      try FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: url.path)
      return url.path
    }
    let today = UsageDateContext().todayKey
    let hung = try makeCommand("hung", "echo $$ > '\(started.path)'; exec sleep 1000")
    let working = try makeCommand(
      "working",
      """
      echo '{"daily":[{"date":"\(today)","totalCost":7,\
      "agentBreakdowns":[{"agent":"codex","cost":7}]}]}'
      """)
    let defaults = try makeDefaults(serverURL: "", includeAutomated: true)
    defaults.set(hung, forKey: "agentsviewPath")
    let model = AppModel(
      defaults: defaults, store: try UsageStore(path: ":memory:"),
      serverTokens: MemoryServerTokens(), fetcher: UsageFetcher(), typingPause: {})
    // Reading the pipe returns once the hung command has written its process ID.
    let output = try await Task.detached {
      try FileHandle(forReadingFrom: started).readToEnd()
    }.value
    let processID = try XCTUnwrap(
      output.flatMap { String(data: $0, encoding: .utf8) }
        .flatMap { pid_t($0.trimmingCharacters(in: .whitespacesAndNewlines)) })
    let exited = expectation(description: "hung command exited")
    let exitSource = DispatchSource.makeProcessSource(identifier: processID, eventMask: .exit)
    exitSource.setEventHandler { exited.fulfill() }
    exitSource.resume()

    model.agentsviewPath = working
    await waitForMenuTotal(7, model: model)
    await fulfillment(of: [exited], timeout: 3)
    exitSource.cancel()
    await finishRefresh(model)
    XCTAssertNil(model.statusMessage)
  }

  @MainActor
  func testConditionalRefreshRunsOnNewDayBeforeIntervalExpires() async throws {
    let (model, fetcher, _) = try makeModel()
    await finishRefresh(model)
    let midnight = try XCTUnwrap(
      Calendar.current.date(from: DateComponents(year: 2026, month: 7, day: 2)))
    model.lastUpdated = midnight.addingTimeInterval(-1)

    model.refreshIfNeeded(now: midnight)
    await finishRefresh(model)
    XCTAssertEqual(fetcher.requestCount, 2)
  }

  @MainActor
  func testNewCalendarDayRefreshesWithoutWaitingForTheTimer() async throws {
    let (model, fetcher, _) = try makeModel()
    await finishRefresh(model)

    NotificationCenter.default.post(name: .NSCalendarDayChanged, object: nil)
    await waitForMenuTotal(2, model: model)
    await finishRefresh(model)
    XCTAssertEqual(fetcher.requestCount, 2)
  }

  @MainActor
  func testNewCalendarDayReplacesTheOldTotalEvenIfTheRefreshFails() async throws {
    let store = try UsageStore(path: ":memory:")
    let fetcher = ScopedUsageFetcher()
    let model = AppModel(
      defaults: try makeDefaults(serverURL: "", includeAutomated: true), store: store,
      serverTokens: MemoryServerTokens(), fetcher: fetcher)
    await finishRefresh(model)
    XCTAssertEqual(model.menuTotalText, Formatters.currencyString(100))

    // The displayed 100 now stands for yesterday, and 7 for what is stored for today.
    try store.replaceDailyTotals(
      tool: .codex, totals: [DailyTotal(dateKey: UsageDateContext().todayKey, cost: 7)],
      dateContext: UsageDateContext())
    fetcher.setFailing(true)
    NotificationCenter.default.post(name: .NSCalendarDayChanged, object: nil)
    await waitForMenuTotal(7, model: model)
    await finishRefresh(model)

    XCTAssertNotNil(model.statusMessage)
    XCTAssertEqual(model.menuTotalText, Formatters.currencyString(7))
  }

  @MainActor
  func testConditionalRefreshRunsWhenPreviousRefreshFinishesAfterMidnight() async throws {
    let (model, fetcher, store) = try makeModel()
    await finishRefresh(model)
    model.refreshInterval = .oneDay
    let today = UsageDateContext()

    // Capture yesterday's context, then let the asynchronous refresh finish today.
    model.refreshNow(now: today.startOfToday.addingTimeInterval(-1))
    await finishRefresh(model)
    XCTAssertEqual(fetcher.requestCount, 2)

    model.refreshIfNeeded()
    await finishRefresh(model)
    XCTAssertEqual(fetcher.requestCount, 3)
    XCTAssertEqual(store.dailyTotal(for: today.todayKey, tool: .codex), 3)
    XCTAssertEqual(model.cumulativeSeries.last?.cost, 3)

    model.refreshIfNeeded()
    await finishRefresh(model)
    XCTAssertEqual(fetcher.requestCount, 3)
  }

  @MainActor
  func testConditionalRefreshRetriesAfterFailedManualRefresh() async throws {
    let (model, fetcher, store) = try makeModel()
    await finishRefresh(model)
    fetcher.failNextRequest()
    model.refreshNow()
    await finishRefresh(model)
    XCTAssertNotNil(model.statusMessage)

    model.refreshIfNeeded()
    await finishRefresh(model)
    XCTAssertEqual(fetcher.requestCount, 3)
    XCTAssertNil(model.statusMessage)
    XCTAssertEqual(store.dailyTotal(for: UsageDateContext().todayKey, tool: .codex), 3)
  }

  @MainActor
  func testAutomatedSettingPersistsAndSelectsSeparateHistories() async throws {
    let suite = "VibePulseTests.\(UUID().uuidString)"
    let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
    defer { defaults.removePersistentDomain(forName: suite) }
    defaults.set(true, forKey: "hasSeenWelcome")
    defaults.set("manual", forKey: "maintenanceMode")
    defaults.set("https://example.com", forKey: "agentsviewServerURL")
    let store = try UsageStore(path: ":memory:")
    let excludedStore = try UsageStore(path: ":memory:")
    let model = AppModel(
      defaults: defaults, store: store, nonAutomatedStore: excludedStore,
      serverTokens: MemoryServerTokens(), fetcher: AutomatedUsageFetcher(), typingPause: {})
    await finishRefresh(model)
    XCTAssertTrue(model.includeAutomatedSessions)
    XCTAssertEqual(store.dailyTotal(for: UsageDateContext().todayKey, tool: .codex), 100)

    model.chartMode = .oneYear
    await finishRefresh(model)
    model.includeAutomatedSessions = false
    XCTAssertFalse(model.isRefreshing)
    XCTAssertEqual(defaults.object(forKey: "includeAutomatedSessions") as? Bool, false)
    XCTAssertEqual(excludedStore.dailyTotal(for: UsageDateContext().todayKey, tool: .codex), 10)
    XCTAssertEqual(store.dailyTotal(for: UsageDateContext().todayKey, tool: .codex), 100)
    XCTAssertEqual(model.menuTotalText, Formatters.currencyString(10))
    let oldestDate = DateHelper.dateKey(for: UsageDateContext().yearStart)
    XCTAssertEqual(excludedStore.dailyTotal(for: oldestDate, tool: .codex), 10)

    let reopened = AppModel(
      defaults: defaults, store: store, nonAutomatedStore: excludedStore,
      serverTokens: MemoryServerTokens(), fetcher: AutomatedUsageFetcher(), typingPause: {})
    await finishRefresh(reopened)
    XCTAssertFalse(reopened.includeAutomatedSessions)
    XCTAssertEqual(reopened.menuTotalText, Formatters.currencyString(10))
    reopened.includeAutomatedSessions = true
    XCTAssertFalse(reopened.isRefreshing)
    XCTAssertEqual(reopened.menuTotalText, Formatters.currencyString(100))
    XCTAssertEqual(store.dailyTotal(for: oldestDate, tool: .codex), 100)
  }

  @MainActor
  func testTogglingDuringRefreshPreservesBothSampleHistories() async throws {
    let suite = "VibePulseTests.\(UUID().uuidString)"
    let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
    defer { defaults.removePersistentDomain(forName: suite) }
    defaults.set(true, forKey: "hasSeenWelcome")
    defaults.set("manual", forKey: "maintenanceMode")
    defaults.set("https://example.com", forKey: "agentsviewServerURL")
    defaults.set(false, forKey: "includeAutomatedSessions")
    let combined = try UsageStore(path: ":memory:")
    let excluded = try UsageStore(path: ":memory:")
    let blocked = expectation(description: "combined report blocked")
    let fetcher = BlockingScopeFetcher(blocked: blocked)
    defer { fetcher.resume.signal() }
    let model = AppModel(
      defaults: defaults, store: combined,
      nonAutomatedStore: excluded, serverTokens: MemoryServerTokens(), fetcher: fetcher,
      typingPause: {})
    await finishRefresh(model)
    XCTAssertEqual(model.menuTotalText, Formatters.currencyString(10))

    model.refreshNow()
    await fulfillment(of: [blocked], timeout: 3)
    model.includeAutomatedSessions = true
    XCTAssertEqual(model.menuTotalText, Formatters.currencyString(100))
    model.includeAutomatedSessions = false
    XCTAssertEqual(model.menuTotalText, Formatters.currencyString(20))
    fetcher.resume.signal()
    await finishRefresh(model)

    XCTAssertEqual(model.menuTotalText, Formatters.currencyString(20))
    XCTAssertEqual(model.modelCumulativeSeries.last?.cost, 20)
    XCTAssertEqual(model.machineCumulativeSeries.last?.cost, 20)
    let context = UsageDateContext()
    XCTAssertEqual(
      excluded.fetchModelSamples(
        tools: [.codex], from: context.startOfToday,
        to: context.startOfNextDay
      ).map(\.totalCost), [10, 20])
    XCTAssertEqual(
      combined.fetchModelSamples(
        tools: [.codex], from: context.startOfToday,
        to: context.startOfNextDay
      ).map(\.totalCost), [100, 200])
    XCTAssertEqual(
      excluded.fetchMachineSamples(
        tools: [.codex], from: context.startOfToday,
        to: context.startOfNextDay
      ).map(\.totalCost), [10, 20])
    XCTAssertEqual(
      combined.fetchMachineSamples(
        tools: [.codex], from: context.startOfToday,
        to: context.startOfNextDay
      ).map(\.totalCost), [100, 200])
    model.includeAutomatedSessions = true
    XCTAssertFalse(model.isRefreshing)
    XCTAssertEqual(model.menuTotalText, Formatters.currencyString(200))
  }

  @MainActor
  func testSwitchingFromServerToCLIRefreshesAndClearsInactiveHistory() async throws {
    let defaults = try makeDefaults(serverURL: "https://example.com", includeAutomated: false)
    let combined = try UsageStore(path: ":memory:")
    let excluded = try UsageStore(path: ":memory:")
    let blocked = expectation(description: "combined report blocked")
    let resume = DispatchSemaphore(value: 0)
    defer { resume.signal() }
    let fetcher = ScopedUsageFetcher()
    fetcher.beforeCombinedReport = {
      blocked.fulfill()
      _ = resume.wait(timeout: .now() + 3)
    }
    let model = AppModel(
      defaults: defaults, store: combined, nonAutomatedStore: excluded,
      serverTokens: MemoryServerTokens(), fetcher: fetcher, typingPause: {})

    await fulfillment(of: [blocked], timeout: 3)
    model.agentsviewServerURL = ""
    resume.signal()
    await finishRefresh(model)

    XCTAssertEqual(Set(fetcher.serverURLs), ["https://example.com", ""])
    let today = UsageDateContext().todayKey
    XCTAssertNil(excluded.dailyTotal(for: today, tool: .codex))
    XCTAssertEqual(combined.dailyTotal(for: today, tool: .codex), 100)
    XCTAssertNotNil(model.lastUpdated)
  }

  @MainActor
  func testAgentMissingFromFilteredDiscoveryLosesRecentTotalsOnly() async throws {
    let defaults = try makeDefaults(serverURL: "https://example.com", includeAutomated: false)
    let combined = try UsageStore(path: ":memory:")
    let excluded = try UsageStore(path: ":memory:")
    let bot = UsageAgent("review-bot")
    let context = UsageDateContext()
    let olderKey = DateHelper.dateKey(
      for: context.calendar.date(byAdding: .day, value: -60, to: context.startOfToday)!,
      in: context.timeZone)
    try excluded.upsertDailyTotals(
      tool: bot, totals: [DailyTotal(dateKey: olderKey, cost: 3)],
      dateContext: UsageDateContext(includesYear: true))
    let fetcher = ScopedUsageFetcher(agents: [.codex, bot])
    let model = AppModel(
      defaults: defaults, store: combined, nonAutomatedStore: excluded,
      serverTokens: MemoryServerTokens(), fetcher: fetcher, typingPause: {})
    await finishRefresh(model)
    XCTAssertEqual(model.menuTotalText, Formatters.currencyString(15))

    fetcher.setAgents([.codex], includeAutomated: false)
    model.refreshNow(refreshHistory: false)
    await finishRefresh(model)

    XCTAssertNil(model.statusMessage)
    XCTAssertEqual(model.discoveredAgents, [.codex, bot].sorted())
    XCTAssertEqual(model.menuTotalText, Formatters.currencyString(10))
    XCTAssertNil(excluded.dailyTotal(for: context.todayKey, tool: bot))
    XCTAssertTrue(
      excluded.fetchSamples(tool: bot, from: context.startOfToday, to: Date()).isEmpty)
    XCTAssertEqual(excluded.dailyTotal(for: olderKey, tool: bot), 3)
    model.includeAutomatedSessions = true
    XCTAssertEqual(model.menuTotalText, Formatters.currencyString(150))
  }

  @MainActor
  func testTimezoneChangeInCLIModeInvalidatesBothCaches() async throws {
    let currentZone = UsageDateContext().timeZone.identifier
    let defaults = try makeDefaults(serverURL: "", includeAutomated: false)
    defaults.set(currentZone == "UTC" ? "Asia/Tokyo" : "UTC", forKey: "lastUsageTimeZone")
    let combined = try UsageStore(path: ":memory:")
    let excluded = try UsageStore(path: ":memory:")
    let context = UsageDateContext()
    for store in [combined, excluded] {
      try store.upsertDailyTotals(
        tool: .codex, totals: [DailyTotal(dateKey: context.todayKey, cost: 999)],
        dateContext: context)
      try store.insertSample(
        tool: .codex, totalCost: 999, recordedAt: context.now, dateContext: context)
    }
    let model = AppModel(
      defaults: defaults, store: combined, nonAutomatedStore: excluded,
      serverTokens: MemoryServerTokens(), fetcher: ScopedUsageFetcher(), typingPause: {})
    await finishRefresh(model)

    XCTAssertEqual(combined.dailyTotal(for: context.todayKey, tool: .codex), 100)
    XCTAssertNil(excluded.dailyTotal(for: context.todayKey, tool: .codex))
    XCTAssertTrue(
      excluded.fetchSamples(tool: .codex, from: context.startOfToday, to: Date()).isEmpty)

    model.agentsviewServerURL = "https://example.com"
    model.refreshNow()
    await finishRefresh(model)
    XCTAssertEqual(
      excluded.fetchSamples(tool: .codex, from: context.startOfToday, to: Date())
        .map(\.totalCost), [10])
    XCTAssertEqual(model.menuTotalText, Formatters.currencyString(10))
  }

  @MainActor
  func testOneFailedReportStillPublishesTheOther() async throws {
    for includeAutomated in [true, false] {
      let defaults = try makeDefaults(
        serverURL: "https://example.com", includeAutomated: includeAutomated)
      let fetcher = ScopedUsageFetcher()
      // Fail the report that is not displayed.
      fetcher.setFailing(!includeAutomated)
      let model = AppModel(
        defaults: defaults, store: try UsageStore(path: ":memory:"),
        nonAutomatedStore: try UsageStore(path: ":memory:"), serverTokens: MemoryServerTokens(),
        fetcher: fetcher, typingPause: {})
      await finishRefresh(model)

      XCTAssertEqual(model.discoveredAgents, [.codex])
      XCTAssertEqual(
        model.menuTotalText, Formatters.currencyString(includeAutomated ? 100 : 10))
      XCTAssertNotNil(model.statusMessage)
      XCTAssertNil(model.lastUpdated)

      fetcher.setFailing(nil)
      model.refreshIfNeeded()
      await finishRefresh(model)
      XCTAssertNil(model.statusMessage)
      XCTAssertNotNil(model.lastUpdated)
      model.includeAutomatedSessions.toggle()
      XCTAssertEqual(
        model.menuTotalText, Formatters.currencyString(includeAutomated ? 10 : 100))
    }
  }

  @MainActor
  func testAnUnreachableServerIsReportedOnce() async throws {
    for includeAutomated in [true, false] {
      let model = AppModel(
        defaults: try makeDefaults(
          serverURL: "https://example.com", includeAutomated: includeAutomated),
        store: try UsageStore(path: ":memory:"),
        nonAutomatedStore: try UsageStore(path: ":memory:"), serverTokens: MemoryServerTokens(),
        fetcher: UsageFetcher(requestLoader: { _ in
          throw UsageFetcher.FetchError.serverFailed(status: 502, reason: nil)
        }), typingPause: {})
      await finishRefresh(model)

      XCTAssertEqual(model.statusMessage, "Server returned HTTP 502.")
    }
  }

  @MainActor
  private func makeDefaults(serverURL: String, includeAutomated: Bool) throws -> UserDefaults {
    let suite = "VibePulseTests.\(UUID().uuidString)"
    let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
    addTeardownBlock { defaults.removePersistentDomain(forName: suite) }
    defaults.set(true, forKey: "hasSeenWelcome")
    defaults.set("manual", forKey: "maintenanceMode")
    defaults.set(serverURL, forKey: "agentsviewServerURL")
    defaults.set(includeAutomated, forKey: "includeAutomatedSessions")
    return defaults
  }

  @MainActor
  private func makeModel() throws -> (AppModel, CountingUsageFetcher, UsageStore) {
    let suite = "VibePulseTests.\(UUID().uuidString)"
    let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
    addTeardownBlock { defaults.removePersistentDomain(forName: suite) }
    defaults.set(true, forKey: "hasSeenWelcome")
    defaults.set("manual", forKey: "maintenanceMode")
    defaults.set("5m", forKey: "refreshInterval")
    let store = try UsageStore(path: ":memory:")
    let fetcher = CountingUsageFetcher()
    return (
      AppModel(
        defaults: defaults, store: store, serverTokens: MemoryServerTokens(), fetcher: fetcher,
        typingPause: {}),
      fetcher, store
    )
  }

  @MainActor
  private func finishRefresh(_ model: AppModel) async {
    let finished = expectation(description: "refresh completed")
    let subscription = model.$isRefreshing.filter { !$0 }.first().sink { _ in
      finished.fulfill()
    }
    await fulfillment(of: [finished], timeout: 3)
    withExtendedLifetime(subscription) {}
  }
}

private final class CountingUsageFetcher: UsageFetching, @unchecked Sendable {
  private let lock = NSLock()
  private var requests = 0
  private var shouldFail = false

  var requestCount: Int { lock.withLock { requests } }

  func failNextRequest() {
    lock.withLock { shouldFail = true }
  }

  func discoverAgents(using context: UsageDateContext) throws -> [UsageAgent] { [.codex] }

  func fetchMachineLabels(using context: UsageDateContext) throws -> MachineLabels? { nil }

  func fetchDailyTotals(for tool: UsageAgent, using context: UsageDateContext) throws
    -> [DailyTotal]
  {
    try lock.withLock {
      requests += 1
      if shouldFail {
        shouldFail = false
        throw UsageFetcher.FetchError.invalidOutput
      }
      return [DailyTotal(dateKey: context.todayKey, cost: Double(requests))]
    }
  }
}

/// Names only the machines in the requested window, like the agentsview CLI.
private struct WindowedLabelsFetcher: UsageFetching {
  func discoverAgents(using context: UsageDateContext) throws -> [UsageAgent] { [.codex] }
  func fetchMachineLabels(using context: UsageDateContext) throws -> MachineLabels? {
    MachineLabels(
      serverURL: "",
      labels: context.includesYear
        ? ["old": "Old laptop", "new": "New laptop"] : ["new": "Renamed laptop"])
  }
  func fetchDailyTotals(for tool: UsageAgent, using context: UsageDateContext) throws
    -> [DailyTotal]
  {
    [DailyTotal(dateKey: context.todayKey, cost: 1)]
  }
}

private struct AutomatedUsageFetcher: UsageFetching {
  func discoverAgents(using context: UsageDateContext) throws -> [UsageAgent] { [.codex] }
  func fetchMachineLabels(using context: UsageDateContext) throws -> MachineLabels? { nil }
  func fetchDailyTotals(for tool: UsageAgent, using context: UsageDateContext) throws
    -> [DailyTotal]
  {
    let cost: Double = context.includeAutomated ? 100 : 10
    var rows = [DailyTotal(dateKey: context.todayKey, cost: cost)]
    if context.includesYear {
      rows.append(DailyTotal(dateKey: context.usageWindowStartKey, cost: cost))
    }
    return rows
  }
}

private final class BlockingScopeFetcher: UsageFetching, @unchecked Sendable {
  let resume = DispatchSemaphore(value: 0)
  private let blocked: XCTestExpectation
  private let lock = NSLock()
  private var counts: [Bool: Int] = [:]

  init(blocked: XCTestExpectation) { self.blocked = blocked }
  func discoverAgents(using context: UsageDateContext) throws -> [UsageAgent] { [.codex] }
  func fetchMachineLabels(using context: UsageDateContext) throws -> MachineLabels? { nil }
  func fetchDailyTotals(for tool: UsageAgent, using context: UsageDateContext) throws
    -> [DailyTotal]
  {
    let count = lock.withLock {
      counts[context.includeAutomated, default: 0] += 1
      return counts[context.includeAutomated]!
    }
    if context.includeAutomated && count == 2 {
      blocked.fulfill()
      guard resume.wait(timeout: .now() + 3) == .success else {
        throw UsageFetcher.FetchError.invalidOutput
      }
    }
    let cost = Double(count) * (context.includeAutomated ? 100 : 10)
    return [
      DailyTotal(
        dateKey: context.todayKey, cost: cost,
        modelBreakdowns: [DailyModelBreakdown(modelName: "test-model", cost: cost)],
        machineBreakdowns: [DailyMachineBreakdown(machineName: "test-machine", cost: cost)])
    ]
  }
}

// Reports $10 per agent without automation and $100 with it; a second agent reports half that.
private final class ScopedUsageFetcher: UsageFetching, @unchecked Sendable {
  private let lock = NSLock()
  private var agentsByScope: [Bool: [UsageAgent]]
  private var failingScope: Bool?
  private var requestedServerURLs: [String] = []
  // Runs once, before the first report that includes automation.
  var beforeCombinedReport: (() -> Void)?

  init(agents: [UsageAgent] = [.codex]) {
    agentsByScope = [true: agents, false: agents]
  }

  var serverURLs: [String] { lock.withLock { requestedServerURLs } }

  func setAgents(_ agents: [UsageAgent], includeAutomated: Bool) {
    lock.withLock { agentsByScope[includeAutomated] = agents }
  }

  func setFailing(_ includeAutomated: Bool?) {
    lock.withLock { failingScope = includeAutomated }
  }

  func discoverAgents(using context: UsageDateContext) throws -> [UsageAgent] {
    try lock.withLock {
      requestedServerURLs.append(context.serverURL)
      if failingScope == context.includeAutomated {
        throw UsageFetcher.FetchError.invalidOutput
      }
      return agentsByScope[context.includeAutomated] ?? []
    }
  }

  func fetchMachineLabels(using context: UsageDateContext) throws -> MachineLabels? {
    lock.withLock { requestedServerURLs.append(context.serverURL) }
    return nil
  }

  func fetchDailyTotals(for tool: UsageAgent, using context: UsageDateContext) throws
    -> [DailyTotal]
  {
    let pause: (() -> Void)? = lock.withLock {
      requestedServerURLs.append(context.serverURL)
      guard context.includeAutomated else { return nil }
      defer { beforeCombinedReport = nil }
      return beforeCombinedReport
    }
    pause?()
    let cost = (tool == .codex ? 10.0 : 5.0) * (context.includeAutomated ? 10 : 1)
    return [DailyTotal(dateKey: context.todayKey, cost: cost)]
  }
}

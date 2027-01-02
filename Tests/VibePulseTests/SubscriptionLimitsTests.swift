import Combine
import Foundation
import XCTest
import os

@testable import VibePulse

final class SubscriptionLimitsTests: XCTestCase {
  private let now = Date(timeIntervalSince1970: 1_800_000_000)

  // MARK: Forecast

  func testForecastUsesAverageSpeedSinceTheWindowStarted() {
    // Two days into the week.
    func week(used: Double) -> LimitWindow { window(used: used, resetsIn: .days(5)) }

    XCTAssertEqual(
      week(used: 50).forecast(asOf: now, now: now), .runsOut(now.addingTimeInterval(.days(2))))
    XCTAssertEqual(week(used: 28).forecast(asOf: now, now: now), .lastsUntilReset)
    XCTAssertEqual(week(used: 0).forecast(asOf: now, now: now), .lastsUntilReset)
    XCTAssertEqual(week(used: 100).forecast(asOf: now, now: now), .usedUp)
  }

  func testForecastMeasuresSpeedAtTheReadingNotAtDisplayTime() {
    let halfUsed = window(used: 50, resetsIn: .days(5))
    XCTAssertEqual(
      halfUsed.forecast(asOf: now, now: now.addingTimeInterval(.days(1))),
      .runsOut(now.addingTimeInterval(.days(2))))
    XCTAssertNil(halfUsed.forecast(asOf: now, now: now.addingTimeInterval(.days(3))))
  }

  func testForecastSaysNothingWithoutEnoughToGoOn() {
    let justStarted = window(used: 2, resetsIn: .days(7) - .hours(1))
    XCTAssertNil(justStarted.forecast(asOf: now, now: now))
    let unknownLength = LimitWindow(
      name: "Limit", usedPercent: 50, duration: nil, resetsAt: now.addingTimeInterval(60))
    XCTAssertNil(unknownLength.forecast(asOf: now, now: now))
  }

  func testNumbersFromBeforeAResetAreNotShown() {
    let full = window(used: 100, resetsIn: .hours(1))
    XCTAssertEqual(full.forecast(asOf: now, now: now.addingTimeInterval(.hours(2))), .resetPassed)
  }

  func testTextRoundsDownWithoutHidingWhatIsLeft() {
    XCTAssertEqual(LimitText.left(99.9), "99% left")
    XCTAssertEqual(LimitText.left(0.29 * 100), "29% left")
    XCTAssertEqual(LimitText.left(0.4), "<1% left")
    XCTAssertEqual(LimitText.left(0), "0% left")
    XCTAssertEqual(
      LimitText.countdown(to: now.addingTimeInterval(.days(4) + .hours(16)), now: now), "4d 16h")
    XCTAssertEqual(LimitText.countdown(to: now.addingTimeInterval(109 * 60), now: now), "1h 49m")
  }

  // MARK: Reading answers

  func testCodexLimitsAreFoundAmongNotificationsWithTheMainLimitFirst() throws {
    let output = """
      {"id":1,"result":{"userAgent":"x"}}
      {"method":"account/updated","params":{"planType":"pro"}}
      {"id":2,"result":{"rateLimitsByLimitId":{
      """.replacingOccurrences(of: "\n      ", with: "\n") + """
        "a_side":{"limitId":"a_side","limitName":"Spark","primary":{"usedPercent":1,"windowDurationMins":1440,"resetsAt":null},"secondary":null},\
        "codex":{"limitId":"codex","limitName":null,"primary":{"usedPercent":24,"windowDurationMins":300,"resetsAt":1800003600},"secondary":{"usedPercent":60,"windowDurationMins":10080,"resetsAt":1800086400}}}}}
        """

    let reading = try LimitReader.parseCodex(Data(output.utf8), now: now)

    XCTAssertEqual(reading.asOf, now)
    XCTAssertEqual(
      reading.windows,
      [
        LimitWindow(
          name: "5-hour", usedPercent: 24, duration: 18_000,
          resetsAt: Date(timeIntervalSince1970: 1_800_003_600)),
        LimitWindow(
          name: "Weekly", usedPercent: 60, duration: 604_800,
          resetsAt: Date(timeIntervalSince1970: 1_800_086_400)),
        LimitWindow(name: "Spark 1-day", usedPercent: 1, duration: 86_400, resetsAt: nil),
      ])
  }

  func testAbsurdCodexNumbersDoNotCrash() throws {
    let output =
      #"{"id":2,"result":{"rateLimits":{"primary":{"usedPercent":5,"windowDurationMins":1e20,"resetsAt":1e300}}}}"#
    let window = try XCTUnwrap(LimitReader.parseCodex(Data(output.utf8), now: now).windows.first)

    XCTAssertEqual(window.name, "Limit")
    XCTAssertEqual(LimitText.countdown(to: try XCTUnwrap(window.resetsAt), now: now), "999d")
  }

  func testClaudeAnswerIsRecognizedWithVerboseOutput() {
    let verbose = #"[{"type":"system"},{"type":"result","num_turns":0}]"#
    XCTAssertNoThrow(try LimitReader.checkAnswer(claudeOutput(verbose), from: .claude))
    XCTAssertThrowsError(
      try LimitReader.checkAnswer(claudeOutput("Usage: 5%"), from: .claude)
    ) {
      guard case LimitReader.ReadError.unreadable = $0 else { return XCTFail("\($0)") }
    }
  }

  func testClaudeLimitsKeepTheTimeTheyWereFetched() throws {
    let reading = try LimitReader.parseClaudeConfig(claudeConfig(cachedFor: "me"))

    XCTAssertEqual(reading.asOf, now)
    XCTAssertEqual(
      reading.windows,
      [
        LimitWindow(
          name: "5-hour", usedPercent: 40, duration: 18_000,
          resetsAt: Date(timeIntervalSince1970: 1_800_003_600)),
        LimitWindow(
          name: "Weekly", usedPercent: 14.3, duration: 604_800,
          resetsAt: Date(timeIntervalSince1970: 1_800_086_400)),
        LimitWindow(name: "Opus weekly", usedPercent: 0, duration: 604_800, resetsAt: nil),
      ])
  }

  func testClaudeLimitsSavedForAnotherAccountAreIgnored() {
    XCTAssertThrowsError(try LimitReader.parseClaudeConfig(claudeConfig(cachedFor: "other"))) {
      guard case LimitReader.ReadError.noLimits = $0 else { return XCTFail("\($0)") }
    }
  }

  func testAntigravityExhaustedLimitIsShownFromItsTextRow() throws {
    let output = #"""
      {"response":"Gemini Models\tWeekly\t0%\t2027-01-16T08:00:00Z\nOther\tWeekly\tNaN%\t\n",
       "command":{"data":{"groups":[
        {"name":"Gemini Models","buckets":[
          {"name":"Weekly","window":"weekly","reset_time":"2027-01-16T08:00:00Z"},
          {"name":"Five Hour","window":"5h","remaining_fraction":0.25}]},
        {"name":"Other","buckets":[{"name":"Weekly","window":"weekly"}]}]}}}
      """#

    let reading = try LimitReader.parseAntigravity(Data(output.utf8), now: now)

    XCTAssertEqual(
      reading.windows,
      [
        LimitWindow(
          name: "Gemini weekly", usedPercent: 100, duration: 604_800,
          resetsAt: Date(timeIntervalSince1970: 1_800_086_400)),
        LimitWindow(name: "Gemini 5-hour", usedPercent: 75, duration: 18_000, resetsAt: nil),
      ])
  }

  func testInputStaysOpenUntilTheToolAnswers() throws {
    // Like `codex app-server`: prints other messages first, and stops when its input closes.
    let script = """
      read question
      echo starting
      exec 3<&0
      (cat <&3 > /dev/null; echo closed) &
      sleep 0.2
      echo "answer to $question"
      wait
      """
    let output = try CommandRunner.run(
      "/bin/sh", arguments: ["-c", script],
      request: CommandRunner.Request(
        input: Data("limits\n".utf8),
        isAnswered: { String(decoding: $0, as: UTF8.self).contains("answer") }),
      timeLimitSeconds: 60, cancellation: nil)

    XCTAssertEqual(
      String(decoding: output.standardOutput, as: UTF8.self),
      "starting\nanswer to limits\nclosed\n")
  }

  // MARK: LimitsModel

  @MainActor
  func testNothingIsReadUntilAProviderIsTurnedOn() async throws {
    let tool = FakeLimitTool([.success(reading(used: 10))])
    let defaults = try makeDefaults()
    let model = LimitsModel(defaults: defaults, read: tool.read)
    model.refresh(now: now)
    XCTAssertEqual(tool.asked, [])

    model.setProvider(.codex, enabled: true)
    await settled(model) { $0.readings[.codex] != nil }

    XCTAssertEqual(tool.asked, [.codex])
    XCTAssertEqual(
      LimitsModel(defaults: defaults, read: tool.read).enabledProviders, [.codex])
  }

  @MainActor
  func testAFailedReadKeepsTheLastNumbersAndSaysWhy() async throws {
    let tool = FakeLimitTool([
      .success(reading(used: 10)), .failure(LimitReader.ReadError.failed("offline")),
    ])
    let model = LimitsModel(defaults: try makeDefaults(), read: tool.read)
    model.setProvider(.codex, enabled: true)
    await settled(model) { $0.readings[.codex] != nil }

    model.refresh(now: Date().addingTimeInterval(120))
    await settled(model) { $0.errors[.codex] != nil }

    XCTAssertEqual(model.errors[.codex], "offline")
    XCTAssertEqual(model.readings[.codex], reading(used: 10))
  }

  @MainActor
  func testNumbersAreForgottenWhenTheirAccountIsGone() async throws {
    let signedOutCodex = Data(
      #"{"id":2,"error":{"code":-32600,"message":"authentication required"}}"#.utf8)
    let signedOutAntigravity = CommandRunner.Output(
      status: 1, standardOutput: Data(), standardError: Data("Error: Please sign in".utf8))
    let cases: [(LimitProvider, String, () throws -> Void)] = [
      (
        .codex, "authentication required",
        { _ = try LimitReader.parseCodex(signedOutCodex, now: Date()) }
      ),
      (
        .antigravity, "Please sign in",
        { try LimitReader.checkAnswer(signedOutAntigravity, from: .antigravity) }
      ),
      (
        .claude, "No subscription limits. Check that you are signed in with a subscription.",
        { _ = try LimitReader.parseClaudeConfig(Data("{}".utf8)) }
      ),
    ]
    for (provider, message, answer) in cases {
      let tool = FakeLimitTool([
        .success(reading(used: 10)), Result { try answer() }.map { reading(used: 0) },
      ])
      let model = LimitsModel(defaults: try makeDefaults(), read: tool.read)
      model.setProvider(provider, enabled: true)
      await settled(model) { $0.readings[provider] != nil }

      model.refresh(now: Date().addingTimeInterval(120))
      await settled(model) { $0.errors[provider] != nil }

      XCTAssertNil(model.readings[provider], provider.displayName)
      XCTAssertEqual(model.errors[provider], message)
    }
  }

  @MainActor
  func testAFailingToolIsAskedAtMostOnceAMinute() async throws {
    let tool = FakeLimitTool([])
    let model = LimitsModel(defaults: try makeDefaults(), read: tool.read)
    model.setProvider(.claude, enabled: true)
    await settled(model) { $0.errors[.claude] != nil }

    model.refresh()
    model.setProvider(.codex, enabled: true)
    await settled(model) { $0.errors[.codex] != nil }

    XCTAssertEqual(tool.asked, [.claude, .codex])
  }

  @MainActor
  func testAToolThatSpentATurnIsNotAskedAgain() async throws {
    // A turn that failed was still used.
    let answer = claudeOutput(#"{"num_turns":1,"is_error":true}"#, status: 1)
    let tool = FakeLimitTool([
      Result { try LimitReader.checkAnswer(answer, from: .claude) }.map { reading(used: 0) }
    ])
    let model = LimitsModel(defaults: try makeDefaults(), read: tool.read)
    model.setProvider(.claude, enabled: true)
    await settled(model) { $0.errors[.claude] != nil }

    model.refresh(now: Date().addingTimeInterval(120))
    model.setProvider(.codex, enabled: true)
    await settled(model) { $0.errors[.codex] != nil }

    XCTAssertEqual(tool.asked, [.claude, .codex])
  }

  @MainActor
  func testAToolIsPausedAfterThreeChecksInARowWithoutAnAnswer() async throws {
    let timedOut = LimitReader.ReadError.timedOut(.claude)
    let unreadable = LimitReader.ReadError.unreadable(.claude)
    let tool = FakeLimitTool([
      .failure(timedOut), .failure(unreadable), .success(reading(used: 10)),
      .failure(timedOut), .failure(unreadable), .failure(timedOut),
    ])
    let model = LimitsModel(defaults: try makeDefaults(), read: tool.read)
    model.setProvider(.claude, enabled: true)
    await settled(model) { $0.errors[.claude] == timedOut.localizedDescription }
    var now = Date()
    func ask(until done: @escaping (LimitsModel) -> Bool) async {
      now += 120
      model.refresh(now: now)
      await settled(model, until: done)
    }

    await ask { $0.errors[.claude] == unreadable.localizedDescription }
    // An answer starts the count again.
    await ask { $0.readings[.claude] != nil }
    await ask { $0.errors[.claude] == timedOut.localizedDescription }
    await ask { $0.errors[.claude] == unreadable.localizedDescription }
    await ask { $0.errors[.claude]?.contains("Paused") == true }
    XCTAssertNotNil(model.readings[.claude])

    model.refresh(now: now + 120)
    model.setProvider(.codex, enabled: true)
    await settled(model) { $0.errors[.codex] != nil }
    XCTAssertEqual(tool.asked, Array(repeating: .claude, count: 6) + [.codex])
  }

  @MainActor
  func testTurningAProviderOffAndOnUsesOnlyTheNewAnswer() async throws {
    let firstAsked = expectation(description: "first read started")
    let reads = OSAllocatedUnfairLock(initialState: 0)
    let (old, new) = (reading(used: 10), reading(used: 20))
    let model = LimitsModel(defaults: try makeDefaults()) { _, cancellation in
      let count = reads.withLock {
        $0 += 1
        return $0
      }
      guard count == 1 else { return new }
      let stop = DispatchSemaphore(value: 0)
      cancellation.withStopAction({ stop.signal() }) {
        firstAsked.fulfill()
        stop.wait()
      }
      return old
    }
    var shown: [LimitReading] = []
    let subscription = model.$readings.compactMap { $0[.codex] }.sink { shown.append($0) }
    model.setProvider(.codex, enabled: true)
    await fulfillment(of: [firstAsked], timeout: 3)

    model.setProvider(.codex, enabled: false)
    model.setProvider(.codex, enabled: true)
    await settled(model) { $0.readings[.codex] == new }

    XCTAssertEqual(shown, [new])
    withExtendedLifetime(subscription) {}
  }

  // MARK: Helpers

  private func window(used: Double, resetsIn: TimeInterval) -> LimitWindow {
    LimitWindow(
      name: "Weekly", usedPercent: used, duration: .days(7),
      resetsAt: now.addingTimeInterval(resetsIn))
  }

  private func reading(used: Double) -> LimitReading {
    LimitReading(windows: [window(used: used, resetsIn: .days(1))], asOf: now)
  }

  private func claudeOutput(_ text: String, status: Int32 = 0) -> CommandRunner.Output {
    CommandRunner.Output(status: status, standardOutput: Data(text.utf8), standardError: Data())
  }

  private func claudeConfig(cachedFor account: String) -> Data {
    Data(
      """
      {"oauthAccount":{"accountUuid":"me"},"cachedUsageUtilization":{
        "accountUuid":"\(account)","fetchedAtMs":1800000000000,"utilization":{"five_hour":null,"limits":[
          {"kind":"session","percent":40,"resets_at":"2027-01-15T09:00:00.000000+00:00","scope":null},
          {"kind":"weekly_all","percent":15,"percent_precise":14.3,"resets_at":"2027-01-16T08:00:00+00:00","scope":null},
          {"kind":"weekly_scoped","percent":0,"resets_at":null,"scope":{"model":{"display_name":"Opus"}}}]}}}
      """.utf8)
  }

  private func makeDefaults() throws -> UserDefaults {
    let name = "SubscriptionLimitsTests-\(UUID().uuidString)"
    let defaults = try XCTUnwrap(UserDefaults(suiteName: name))
    addTeardownBlock { defaults.removePersistentDomain(forName: name) }
    return defaults
  }

  @MainActor
  private func settled(_ model: LimitsModel, until done: @escaping (LimitsModel) -> Bool) async {
    let settled = expectation(description: "read finished")
    settled.assertForOverFulfill = false
    // objectWillChange fires before the change; look once it has landed.
    let subscription = model.objectWillChange.receive(on: DispatchQueue.main).sink {
      if done(model) { settled.fulfill() }
    }
    if done(model) { settled.fulfill() }
    await fulfillment(of: [settled], timeout: 3)
    withExtendedLifetime(subscription) {}
  }
}

private final class FakeLimitTool: Sendable {
  private struct State {
    var answers: [Result<LimitReading, Error>]
    var asked: [LimitProvider] = []
  }
  private let state: OSAllocatedUnfairLock<State>

  init(_ answers: [Result<LimitReading, Error>]) {
    state = OSAllocatedUnfairLock(uncheckedState: State(answers: answers))
  }

  var asked: [LimitProvider] { state.withLock { $0.asked } }

  @Sendable func read(_ provider: LimitProvider, _: RefreshCancellation) throws -> LimitReading {
    try state.withLockUnchecked { state in
      state.asked.append(provider)
      return state.answers.isEmpty
        ? .failure(LimitReader.ReadError.noLimits(provider)) : state.answers.removeFirst()
    }.get()
  }
}

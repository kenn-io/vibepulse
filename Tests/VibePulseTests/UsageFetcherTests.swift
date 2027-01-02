import XCTest

@testable import VibePulse

final class UsageFetcherTests: XCTestCase {
  func testFindsMiseShimBeforeStandaloneBinaryWithoutShellPath() throws {
    let home = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
    defer { try? FileManager.default.removeItem(at: home) }
    let shim = home.appendingPathComponent(".local/share/mise/shims/agentsview")
    let standalone = home.appendingPathComponent(".local/bin/agentsview")
    for executable in [shim, standalone] {
      try FileManager.default.createDirectory(
        at: executable.deletingLastPathComponent(), withIntermediateDirectories: true)
      try Data("#!/bin/sh\nexit 0\n".utf8).write(to: executable)
      try FileManager.default.setAttributes(
        [.posixPermissions: 0o755], ofItemAtPath: executable.path)
    }

    let resolved = CommandRunner.findExecutable(
      "agentsview",
      home: home.path, environment: ["PATH": "/usr/bin:/bin"])

    XCTAssertEqual(resolved, shim.path)
  }

  func testCLIUsesExecutableCapturedForEachRefresh() throws {
    let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
    try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
    defer { try? FileManager.default.removeItem(at: directory) }
    var contexts: [UsageDateContext] = []
    for cost in [7, 9] {
      let executable = directory.appendingPathComponent("agentsview-\(cost)")
      let script = """
        #!/bin/sh
        printf '%s\\n' '{"daily":[{"date":"2026-07-17","totalCost":\(cost),"agentBreakdowns":[{"agent":"codex","cost":\(cost)}]}]}'
        """
      try Data(script.utf8).write(to: executable)
      try FileManager.default.setAttributes(
        [.posixPermissions: 0o755], ofItemAtPath: executable.path)
      contexts.append(UsageDateContext(agentsviewPath: executable.path))
    }
    let fetcher = UsageFetcher()
    XCTAssertEqual(try fetcher.discoverAgents(using: contexts[0]), [.codex])
    XCTAssertEqual(try fetcher.discoverAgents(using: contexts[1]), [.codex])
    // A later refresh must not change the executable used by an earlier one.
    XCTAssertEqual(try fetcher.fetchDailyTotals(for: .codex, using: contexts[0]).map(\.cost), [7])
    XCTAssertEqual(try fetcher.fetchDailyTotals(for: .codex, using: contexts[1]).map(\.cost), [9])
  }

  func testFolderAsExecutablePathIsExplained() {
    let folder = FileManager.default.temporaryDirectory.path
    XCTAssertThrowsError(
      try UsageFetcher().discoverAgents(using: UsageDateContext(agentsviewPath: folder))
    ) { error in
      guard case UsageFetcher.FetchError.agentsviewPathIsFolder(folder) = error else {
        return XCTFail("Expected a folder error, got \(error)")
      }
    }
  }

  func testServerURLConstrainsDiscoveryAndAgentRequestsToThirtyDays() throws {
    let now = try XCTUnwrap(
      ISO8601DateFormatter().date(from: "2026-08-10T12:00:00Z"))
    let timeZone = try XCTUnwrap(TimeZone(identifier: "America/New_York"))

    let discoveryURL = try UsageFetcher.makeServerURL(
      configuredURL: "http://127.0.0.1:18080",
      agent: nil,
      context: UsageDateContext(now: now, timeZone: timeZone))
    let agentURL = try UsageFetcher.makeServerURL(
      configuredURL: "http://127.0.0.1:18080",
      agent: "claude",
      context: UsageDateContext(now: now, timeZone: timeZone))

    for url in [discoveryURL, agentURL] {
      let components = URLComponents(
        url: url, resolvingAgainstBaseURL: false)
      let queryItems = try XCTUnwrap(components?.queryItems)
      XCTAssertEqual(queryItems.first { $0.name == "from" }?.value, "2026-07-12")
      XCTAssertEqual(queryItems.first { $0.name == "no_default_range" }?.value, "true")
      XCTAssertEqual(queryItems.first { $0.name == "timezone" }?.value, "America/New_York")
    }
    XCTAssertNil(
      URLComponents(url: discoveryURL, resolvingAgainstBaseURL: false)?.queryItems?
        .first { $0.name == "agent" })
    XCTAssertEqual(
      URLComponents(url: agentURL, resolvingAgainstBaseURL: false)?.queryItems?
        .first { $0.name == "agent" }?.value,
      "claude")
  }

  func testYearRequestsUseTheSameCalendarWindowForCLIAndServer() throws {
    let context = UsageDateContext(
      now: try XCTUnwrap(ISO8601DateFormatter().date(from: "2026-08-10T12:00:00Z")),
      timeZone: TimeZone(identifier: "America/New_York")!, includesYear: true)
    var commands: [[String]] = []
    let fetcher = UsageFetcher(commandRunner: { command in
      commands.append(command)
      return Data(#"{"daily":[],"agents":[]}"#.utf8)
    })
    _ = try fetcher.discoverAgents(using: context)
    _ = try fetcher.fetchDailyTotals(for: .codex, using: context)
    XCTAssertEqual(commands.count, 2)
    for command in commands {
      let since = try XCTUnwrap(command.firstIndex(of: "--since"))
      XCTAssertEqual(command[since + 1], "2025-09-01")
    }

    let url = try UsageFetcher.makeServerURL(
      configuredURL: "https://example.com", agent: "codex", context: context)
    let query = try XCTUnwrap(URLComponents(url: url, resolvingAgainstBaseURL: false)?.queryItems)
    XCTAssertEqual(query.first { $0.name == "from" }?.value, "2025-09-01")
    XCTAssertEqual(query.first { $0.name == "timezone" }?.value, "America/New_York")
  }

  func testServerRequestsRespectAutomatedSessionPreference() throws {
    for include in [true, false] {
      for agent in [nil, "codex"] as [String?] {
        let url = try UsageFetcher.makeServerURL(
          configuredURL: "https://example.com", agent: agent,
          context: UsageDateContext(includeAutomated: include))
        let query = try XCTUnwrap(
          URLComponents(url: url, resolvingAgainstBaseURL: false)?.queryItems)
        XCTAssertEqual(
          query.first { $0.name == "include_automated" }?.value, include ? "true" : "false")
      }
    }
  }

  func testCLIRefusesRequestsThatExcludeAutomation() throws {
    let lock = NSLock()
    var commands: [[String]] = []
    let fetcher = UsageFetcher(commandRunner: { arguments in
      lock.withLock { commands.append(arguments) }
      throw UsageFetcher.FetchError.invalidOutput
    })
    let filtered = UsageDateContext(includeAutomated: false)

    for request in [
      { _ = try fetcher.discoverAgents(using: filtered) },
      { _ = try fetcher.fetchDailyTotals(for: .codex, using: filtered) },
    ] {
      XCTAssertThrowsError(try request()) { error in
        guard case UsageFetcher.FetchError.automationFilterUnsupported = error else {
          return XCTFail("unexpected error: \(error)")
        }
      }
    }
    XCTAssertTrue(lock.withLock { commands.isEmpty })

    XCTAssertThrowsError(try fetcher.discoverAgents(using: UsageDateContext()))
    XCTAssertFalse(lock.withLock { commands.isEmpty })
  }

  func testMachinesURLUsesConfiguredServerBase() throws {
    let url = try UsageFetcher.makeMachinesURL(configuredURL: "http://127.0.0.1:18080/")

    XCTAssertEqual(url.absoluteString, "http://127.0.0.1:18080/api/v1/machines")
  }

  func testParseMachineLabelsMapsStableIDsToLabels() throws {
    let json = """
      {
        "machines": ["installation-a", "installation-b"],
        "machine_labels": {
          "installation-a": "Laptop",
          "installation-b": "Workstation"
        },
        "machine_aliases": {}
      }
      """

    let labels = try UsageFetcher.parseMachineLabels(data: Data(json.utf8))

    XCTAssertEqual(
      labels, ["installation-a": "Laptop", "installation-b": "Workstation"])
  }

  func testParseMachineLabelsTreatsMissingLabelsAsEmpty() throws {
    let json = """
      {"machines": ["installation-a"]}
      """

    XCTAssertEqual(try UsageFetcher.parseMachineLabels(data: Data(json.utf8)), [:])
  }

  func testParseMachineLabelsSkipsNonStringLabels() throws {
    let json = """
      {"machine_labels": {"installation-a": "Laptop", "installation-b": null}}
      """

    XCTAssertEqual(
      try UsageFetcher.parseMachineLabels(data: Data(json.utf8)),
      ["installation-a": "Laptop"])
  }

  func testParseMachineLabelsRejectsNonObjectResponse() {
    XCTAssertThrowsError(try UsageFetcher.parseMachineLabels(data: Data("[]".utf8)))
  }

  func testFetchDailyTotalsRetriesWithoutBreakdownWhenFlagIsUnsupported() throws {
    let json = """
      {
        "daily": [
          {
            "date": "2026-07-20",
            "totalCost": 4.5
          }
        ]
      }
      """
    let data = try XCTUnwrap(json.data(using: .utf8))
    var commands: [[String]] = []
    let fetcher = UsageFetcher(commandRunner: { arguments in
      commands.append(arguments)
      if arguments.contains("--breakdown") {
        throw UsageFetcher.FetchError.commandFailed(
          "Error: unknown flag: --breakdown\nUsage: agentsview usage daily [--timezone <zone>]")
      }
      return data
    })
    let context = UsageDateContext(
      now: Date(timeIntervalSince1970: 1_750_000_000),
      timeZone: TimeZone(identifier: "America/New_York")!)

    let totals = try fetcher.fetchDailyTotals(for: .claude, using: context)

    XCTAssertEqual(totals.map(\.cost), [4.5])
    XCTAssertEqual(commands.count, 2)
    XCTAssertTrue(commands[0].contains("--breakdown"))
    XCTAssertFalse(commands[1].contains("--breakdown"))
    XCTAssertEqual(
      commands[1],
      [
        "agentsview", "usage", "daily", "--format", "json", "--agent", "claude", "--since",
        "2025-05-17", "--timezone", "America/New_York", "--no-sync",
      ])
  }

  func testFetchDailyTotalsRejectsInvalidCalendarDate() throws {
    let json = #"{"daily":[{"date":"2026-02-30","totalCost":4.5}]}"#
    let data = try XCTUnwrap(json.data(using: .utf8))
    let fetcher = UsageFetcher(commandRunner: { _ in data })
    let context = UsageDateContext(
      now: Date(timeIntervalSince1970: 1_750_000_000),
      timeZone: TimeZone(identifier: "America/New_York")!)

    XCTAssertThrowsError(
      try fetcher.fetchDailyTotals(for: .claude, using: context)
    ) { error in
      guard case UsageFetcher.FetchError.invalidOutput = error else {
        return XCTFail("Expected invalid output, got \(error)")
      }
    }
  }

  func testFailuresShowTheReasonInsteadOfTheWholeOutput() {
    let progress = "Data version changed, running full resync...\r10%\r20%\n"
    for (output, expected) in [
      (progress + "Error: database is locked\n", "Error: database is locked"),
      (
        progress + #"{"error":"usage","message":"unknown flag: --since","hint":"run --help"}"#,
        "unknown flag: --since"
      ),
      (
        "Error: unknown flag: --breakdown\nUsage:\n  agentsview usage daily [flags]\n",
        "Error: unknown flag: --breakdown"
      ),
      (
        "mise ERROR agentsview is not a valid shim\n"
          + "mise ERROR Run with --verbose or MISE_VERBOSE=1 for more information\n",
        "mise ERROR agentsview is not a valid shim"
      ),
      ("", "Usage command failed."),
    ] {
      XCTAssertEqual(
        UsageFetcher.FetchError.commandFailed(output).localizedDescription, expected)
    }
    XCTAssertEqual(
      UsageFetcher.errorReason(inJSON: Data(#"{"error":"invalid timezone"}"#.utf8)),
      "invalid timezone")
  }

  func testAnswerFromAnotherServerIsNotReportedAsInvalidUsage() {
    for answer in ["\n<!DOCTYPE html><html></html>", #"{"ok":true}"#] {
      let fetcher = UsageFetcher(requestLoader: { _ in Data(answer.utf8) })

      XCTAssertThrowsError(
        try fetcher.discoverAgents(using: UsageDateContext(serverURL: "https://example.com"))
      ) { error in
        guard case UsageFetcher.FetchError.notAgentsviewServer = error else {
          return XCTFail("Expected an address error, got \(error)")
        }
      }
    }
  }

  func testUnsupportedTimezoneFlagFailsWithoutRetryingAnUnscopedCommand() {
    var commands: [[String]] = []
    let fetcher = UsageFetcher(commandRunner: { arguments in
      commands.append(arguments)
      throw UsageFetcher.FetchError.commandFailed(
        "Error: unknown flag: --timezone")
    })
    let context = UsageDateContext(
      now: Date(timeIntervalSince1970: 1_750_000_000),
      timeZone: TimeZone(identifier: "America/New_York")!)

    XCTAssertThrowsError(
      try fetcher.fetchDailyTotals(for: .claude, using: context)
    ) { error in
      guard case UsageFetcher.FetchError.unsupportedTimezone = error else {
        return XCTFail("Expected an unsupported timezone error, got \(error)")
      }
    }
    XCTAssertEqual(commands.count, 1)
    XCTAssertTrue(commands[0].contains("--timezone"))
  }

  func testParseDailyTotalsIncludesModelBreakdowns() throws {
    let json = """
      {
        "daily": [
          {
            "date": "2026-07-02",
            "totalCost": 12.5,
            "modelBreakdowns": [
              { "modelName": "claude-fable-5", "cost": 10.25 },
              { "modelName": "claude-haiku-4-5-20251001", "cost": 2.25 }
            ]
          }
        ]
      }
      """
    let data = try XCTUnwrap(json.data(using: .utf8))

    let totals = try UsageFetcher.parseDailyTotals(data: data)

    XCTAssertEqual(totals.count, 1)
    XCTAssertEqual(totals[0].dateKey, "2026-07-02")
    XCTAssertEqual(totals[0].cost, 12.5, accuracy: 0.001)
    let modelBreakdowns = try XCTUnwrap(totals[0].modelBreakdowns)
    XCTAssertEqual(
      modelBreakdowns.map(\.modelName),
      [
        "claude-fable-5",
        "claude-haiku-4-5-20251001",
      ])
    XCTAssertEqual(modelBreakdowns.map(\.cost), [10.25, 2.25])
  }

  func testParseDailyTotalsConvertsMicrodollarCostsToDollars() throws {
    let json = """
      {
        "schema_version": 4,
        "daily": [
          {
            "date": "2026-07-29",
            "totalCost": { "microdollars": 20061684 },
            "modelBreakdowns": [
              {
                "modelName": "claude-fable-5",
                "cost": { "microdollars": 18209461 }
              }
            ],
            "machineBreakdowns": [
              {
                "machineName": "host-a",
                "cost": { "microdollars": 20061684 }
              }
            ]
          }
        ]
      }
      """
    let data = try XCTUnwrap(json.data(using: .utf8))

    let totals = try UsageFetcher.parseDailyTotals(data: data)

    XCTAssertEqual(totals.count, 1)
    let total = try XCTUnwrap(totals.first)
    XCTAssertEqual(total.cost, 20.061684, accuracy: 0.000_001)
    XCTAssertEqual(
      try XCTUnwrap(total.modelBreakdowns?.first).cost,
      18.209461,
      accuracy: 0.000_001)
    XCTAssertEqual(
      try XCTUnwrap(total.machineBreakdowns?.first).cost,
      20.061684,
      accuracy: 0.000_001)
  }

  func testParseDailyTotalsDistinguishesUnavailableModelBreakdownsFromExplicitEmpty() throws {
    let json = """
      {
        "daily": [
          {
            "date": "2026-07-02",
            "totalCost": 12.5
          },
          {
            "date": "2026-07-03",
            "totalCost": 7.25,
            "modelBreakdowns": []
          }
        ]
      }
      """
    let data = try XCTUnwrap(json.data(using: .utf8))

    let totals = try UsageFetcher.parseDailyTotals(data: data)

    XCTAssertEqual(totals.count, 2)
    XCTAssertNil(totals[0].modelBreakdowns)
    XCTAssertNotNil(totals[1].modelBreakdowns)
    XCTAssertEqual(totals[1].modelBreakdowns?.count, 0)
  }

  func testParseDailyTotalsRejectsPartiallyMalformedModelBreakdowns() throws {
    let json = """
      {
        "daily": [
          {
            "date": "2026-07-02",
            "totalCost": 12.5,
            "modelBreakdowns": [
              { "modelName": "claude-fable-5", "cost": 10.25 },
              { "modelName": "claude-haiku-4-5-20251001" }
            ]
          }
        ]
      }
      """
    let data = try XCTUnwrap(json.data(using: .utf8))

    XCTAssertThrowsError(
      try UsageFetcher.parseDailyTotals(data: data)
    ) { error in
      guard case UsageFetcher.FetchError.invalidOutput = error else {
        return XCTFail("Expected invalid output, got \(error)")
      }
    }
  }

  func testParseDailyTotalsIncludesValidMachineBreakdowns() throws {
    let json = """
      {
        "daily": [
          {
            "date": "2026-07-16",
            "totalCost": 12.5,
            "machineBreakdowns": [
              { "machineName": "host-a", "cost": 8.25 },
              { "machineName": "host-b", "cost": "3.25" },
              { "machineName": "", "cost": 1 }
            ]
          }
        ]
      }
      """
    let data = try XCTUnwrap(json.data(using: .utf8))

    let totals = try UsageFetcher.parseDailyTotals(data: data)

    let machineBreakdowns = try XCTUnwrap(totals[0].machineBreakdowns)
    XCTAssertEqual(
      machineBreakdowns.map { UsageSeriesKey.machine($0.machineName).displayName },
      ["host-a", "host-b", "No machine"])
    XCTAssertEqual(machineBreakdowns.map(\.cost), [8.25, 3.25, 1])
  }

  func testParseDailyTotalsRejectsPartiallyMalformedMachineBreakdowns() throws {
    let json = """
      {
        "daily": [
          {
            "date": "2026-07-16",
            "totalCost": 12.5,
            "machineBreakdowns": [
              { "machineName": "host-a", "cost": 8.25 },
              { "cost": 1 }
            ]
          }
        ]
      }
      """
    let data = try XCTUnwrap(json.data(using: .utf8))

    XCTAssertThrowsError(
      try UsageFetcher.parseDailyTotals(data: data)
    ) { error in
      guard case UsageFetcher.FetchError.invalidOutput = error else {
        return XCTFail("Expected invalid output, got \(error)")
      }
    }
  }

  func testParseDailyTotalsDistinguishesUnavailableMachineBreakdownsFromExplicitEmpty() throws {
    let json = """
      {
        "daily": [
          {
            "date": "2026-07-16",
            "totalCost": 12.5
          },
          {
            "date": "2026-07-17",
            "totalCost": 4,
            "machineBreakdowns": []
          }
        ]
      }
      """
    let data = try XCTUnwrap(json.data(using: .utf8))

    let totals = try UsageFetcher.parseDailyTotals(data: data)

    XCTAssertNil(totals[0].machineBreakdowns)
    XCTAssertNotNil(totals[1].machineBreakdowns)
    XCTAssertEqual(totals[1].machineBreakdowns?.count, 0)
  }

  func testParseDailyTotalsAddsTheSmallestOfManyNamesUp() throws {
    let long = String(repeating: "x", count: 300)
    var costs = [long: 100.0]
    for number in 1...60 { costs["m\(number)"] = Double(number) }
    let models = costs.map { #"{"modelName":"\#($0.key)","cost":\#($0.value)}"# }
    let machines = costs.map { #"{"machineName":"\#($0.key)","cost":\#($0.value)}"# }
    let json = #"""
      {"daily":[{"date":"2026-07-17","totalCost":1930,
        "modelBreakdowns":[\#(models.joined(separator: ","))],
        "machineBreakdowns":[\#(machines.joined(separator: ","))]}]}
      """#

    let day = try XCTUnwrap(UsageFetcher.parseDailyTotals(data: Data(json.utf8)).first)

    let keptModels = try XCTUnwrap(day.modelBreakdowns)
    let keptMachines = try XCTUnwrap(day.machineBreakdowns)
    let byModel = Dictionary(uniqueKeysWithValues: keptModels.map { ($0.modelName, $0.cost) })
    let byMachine = Dictionary(uniqueKeysWithValues: keptMachines.map { ($0.machineName, $0.cost) })
    for named in [byModel, byMachine] {
      XCTAssertEqual(named.count, 51)
      XCTAssertEqual(named[String(repeating: "x", count: 200)], 100)
      XCTAssertEqual(named["m12"], 12)
      // 1 to 11 are the eleven smallest.
      XCTAssertEqual(named["Other"], 66)
      XCTAssertEqual(named.values.reduce(0, +), 1930)
    }
  }

  func testParseDailyTotalsRejectsAnImpossibleCost() {
    for cost in ["1e300", #""nan""#, #"{"microdollars":1e22}"#] {
      let json = #"{"daily":[{"date":"2026-07-17","totalCost":\#(cost)}]}"#
      XCTAssertThrowsError(try UsageFetcher.parseDailyTotals(data: Data(json.utf8)), cost)
    }
  }

  func testParseDailyTotalsRejectsMalformedMachineBreakdownField() throws {
    let json =
      #"{"daily":[{"date":"2026-07-17","totalCost":7.25,"machineBreakdowns":"malformed"}]}"#
    let data = try XCTUnwrap(json.data(using: .utf8))

    XCTAssertThrowsError(
      try UsageFetcher.parseDailyTotals(data: data)
    ) { error in
      guard case UsageFetcher.FetchError.invalidOutput = error else {
        return XCTFail("Expected invalid output, got \(error)")
      }
    }
  }

  func testParseDailyTotalsRejectsResponseWithMalformedRow() throws {
    let json = """
      {
        "daily": [
          {
            "date": "2026-07-02",
            "totalCost": "NaN",
            "modelBreakdowns": [
              { "modelName": "claude-fable-5", "cost": 10.25 },
              { "modelName": "claude-haiku-4-5-20251001", "cost": "Infinity" }
            ]
          },
          {
            "date": "2026-07-03",
            "totalCost": { "microdollars": "Infinity" }
          },
          {
            "date": "2026-07-04",
            "totalCost": 4.5
          }
        ]
      }
      """
    let data = try XCTUnwrap(json.data(using: .utf8))

    XCTAssertThrowsError(
      try UsageFetcher.parseDailyTotals(data: data)
    ) { error in
      guard case UsageFetcher.FetchError.invalidOutput = error else {
        return XCTFail("Expected invalid output, got \(error)")
      }
    }
  }

  func testParseDailyTotalsRejectsMissingDailyArray() throws {
    let data = try XCTUnwrap(#"{"schema_version":4}"#.data(using: .utf8))

    XCTAssertThrowsError(
      try UsageFetcher.parseDailyTotals(data: data)
    ) { error in
      guard case UsageFetcher.FetchError.invalidOutput = error else {
        return XCTFail("Expected invalid output, got \(error)")
      }
    }
  }

  func testParseDailyTotalsAcceptsEmptyDailyArray() throws {
    let data = try XCTUnwrap(#"{"daily":[]}"#.data(using: .utf8))

    XCTAssertTrue(try UsageFetcher.parseDailyTotals(data: data).isEmpty)
  }

  func testParseDiscoveredAgentsSumsThirtyDayBreakdownsAndDropsZeroCostAgents() throws {
    let json = """
      {
        "schema_version": 4,
        "daily": [
          {
            "date": "2026-07-01",
            "agentBreakdowns": [
              { "agent": "claude", "cost": { "microdollars": 2500000 } },
              { "agent": "zero-agent", "cost": { "microdollars": 0 } }
            ]
          },
          {
            "date": "2026-07-02",
            "agentBreakdowns": [
              { "agent": "claude", "cost": { "microdollars": 1500000 } },
              { "agent": "future-agent", "cost": { "microdollars": 3000000 } }
            ]
          }
        ]
      }
      """

    let agents = try UsageFetcher.parseDiscoveredAgents(
      data: try XCTUnwrap(json.data(using: .utf8)))

    XCTAssertEqual(agents.map(\.rawValue), ["claude", "future-agent"])
  }

  func testParseDiscoveredAgentsReturnsEmptyForValidEmptyReport() throws {
    let data = try XCTUnwrap(#"{"daily":[]}"#.data(using: .utf8))

    XCTAssertEqual(try UsageFetcher.parseDiscoveredAgents(data: data), [])
  }

  func testParseDiscoveredAgentsSkipsNonObjectBreakdownEntriesAndReturnsValidAgents() throws {
    let json = """
      {
        "daily": [
          {
            "date": "2026-08-07",
            "agentBreakdowns": [
              { "agent": "claude", "cost": 5.0 },
              null
            ]
          }
        ]
      }
      """

    let agents = try UsageFetcher.parseDiscoveredAgents(
      data: try XCTUnwrap(json.data(using: .utf8)))

    XCTAssertEqual(agents.map(\.rawValue), ["claude"])
  }

  func testParseDiscoveredAgentsSkipsMalformedBreakdownEntriesAndReturnsValidAgents() throws {
    let json = """
      {
        "daily": [
          {
            "date": "2026-08-07",
            "agentBreakdowns": [
              { "agent": "claude", "cost": 5.0 },
              { "agent": "codex" }
            ]
          }
        ]
      }
      """

    let agents = try UsageFetcher.parseDiscoveredAgents(
      data: try XCTUnwrap(json.data(using: .utf8)))

    XCTAssertEqual(agents.map(\.rawValue), ["claude"])
  }

  func testParseDiscoveredAgentsSkipsDaysMissingAgentBreakdowns() throws {
    let json = """
      {
        "daily": [
          {
            "date": "2026-08-06",
            "agentBreakdowns": [
              { "agent": "claude", "cost": 5.0 }
            ]
          },
          {
            "date": "2026-08-07"
          }
        ]
      }
      """

    let agents = try UsageFetcher.parseDiscoveredAgents(
      data: try XCTUnwrap(json.data(using: .utf8)))

    XCTAssertEqual(agents.map(\.rawValue), ["claude"])
  }

  func testParseDiscoveredAgentsSkipsAllMalformedBreakdownEntriesAndReturnsEmpty() throws {
    let data = try XCTUnwrap(
      #"{"daily":[{"date":"2026-07-02","agentBreakdowns":[{"agent":"future-agent"}]}]}"#
        .data(using: .utf8))

    XCTAssertEqual(try UsageFetcher.parseDiscoveredAgents(data: data), [])
  }
}

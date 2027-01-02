import Combine
import Foundation
import XCTest

@testable import VibePulse

final class ServerAuthenticationTests: XCTestCase {
  @MainActor
  func testChangingServersLoadsTheirOwnTokenAndInvalidatesUsage() async throws {
    let suite = "VibePulseTests.\(UUID().uuidString)"
    let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
    defer { defaults.removePersistentDomain(forName: suite) }
    defaults.set(true, forKey: "hasSeenWelcome")
    defaults.set("manual", forKey: "maintenanceMode")
    defaults.set("https://archive.example.com", forKey: "agentsviewServerURL")
    let tokens = MemoryServerTokens()
    tokens.tokens["https://archive.example.com"] = "stored-token"
    let model = AppModel(
      defaults: defaults, store: try UsageStore(path: ":memory:"), serverTokens: tokens,
      fetcher: UsageFetcher(requestLoader: { _ in Data(#"{"daily":[]}"#.utf8) }), typingPause: {})
    let finished = expectation(description: "initial refresh")
    let subscription = model.$isRefreshing.filter { !$0 }.first().sink { _ in finished.fulfill() }
    await fulfillment(of: [finished], timeout: 3)
    withExtendedLifetime(subscription) {}

    XCTAssertEqual(model.agentsviewServerToken, "stored-token")
    model.setServerToken(" edited-token\n")
    XCTAssertEqual(try tokens.read(server: "https://archive.example.com"), "edited-token")
    XCTAssertTrue(defaults.bool(forKey: "usageSourceNeedsInvalidation"))
    model.agentsviewServerURL = "https://other.example.com"
    XCTAssertEqual(model.agentsviewServerToken, "")
    model.agentsviewServerURL = "https://archive.example.com"
    XCTAssertEqual(model.agentsviewServerToken, "edited-token")
    model.setServerToken("")
    XCTAssertEqual(try tokens.read(server: "https://archive.example.com"), "")

    tokens.readError = NSError(
      domain: "TokenTests", code: 1,
      userInfo: [NSLocalizedDescriptionKey: "Keychain unavailable"])
    model.agentsviewServerURL = "https://other.example.com"
    XCTAssertEqual(model.agentsviewServerToken, "")
    XCTAssertEqual(model.serverTokenError, "Keychain unavailable")
    tokens.writeError = tokens.readError
    model.setServerToken("unsaved-token")
    XCTAssertEqual(model.agentsviewServerToken, "")
    XCTAssertEqual(model.serverTokenError, "Keychain unavailable")
    XCTAssertNil(tokens.tokens["https://other.example.com"])
  }

  func testCancellingARefreshStopsAServerRequestThatHangs() async throws {
    // A listening socket completes the connection, and nothing ever answers the request.
    let listener = socket(AF_INET, SOCK_STREAM, 0)
    defer { close(listener) }
    var address = sockaddr_in()
    address.sin_family = sa_family_t(AF_INET)
    address.sin_addr.s_addr = inet_addr("127.0.0.1")
    var length = socklen_t(MemoryLayout<sockaddr_in>.size)
    let port = withUnsafeMutablePointer(to: &address) { pointer in
      pointer.withMemoryRebound(to: sockaddr.self, capacity: 1) { generic -> UInt16? in
        guard Darwin.bind(listener, generic, length) == 0, listen(listener, 1) == 0,
          getsockname(listener, generic, &length) == 0
        else { return nil }
        return UInt16(bigEndian: pointer.pointee.sin_port)
      }
    }
    let url = "http://127.0.0.1:\(try XCTUnwrap(port))"
    let cancellation = RefreshCancellation()
    let stopped = expectation(description: "request stopped")
    let request = Task.detached {
      defer { stopped.fulfill() }
      return try UsageFetcher().discoverAgents(
        using: UsageDateContext(serverURL: url, cancellation: cancellation))
    }
    let connection = await Task.detached { accept(listener, nil, nil) }.value
    defer { close(connection) }

    cancellation.cancel()
    guard await XCTWaiter.fulfillment(of: [stopped], timeout: 3) == .completed else {
      return XCTFail("The request kept running after its refresh was cancelled")
    }
    guard case .failure(let error) = await request.result else {
      return XCTFail("Expected the request to be cancelled")
    }
    XCTAssertTrue(error is CancellationError, "Unexpected error: \(error)")
  }

  func testServerRequestsDoNotUseTheSharedCache() throws {
    // The shared cache holds a fresh answer, and nothing listens on this port. Only a request
    // that uses that cache can succeed.
    let server = "http://127.0.0.1:1"
    let url = try UsageFetcher.makeMachinesURL(configuredURL: server)
    let response = try XCTUnwrap(
      HTTPURLResponse(
        url: url, statusCode: 200, httpVersion: "HTTP/1.1",
        headerFields: ["Cache-Control": "max-age=3600"]))
    let request = URLRequest(url: url)
    URLCache.shared.storeCachedResponse(
      CachedURLResponse(response: response, data: Data(#"{"machine_labels":{}}"#.utf8)),
      for: request)
    defer { URLCache.shared.removeCachedResponse(for: request) }
    XCTAssertNotNil(URLCache.shared.cachedResponse(for: request))

    XCTAssertThrowsError(
      try UsageFetcher().fetchMachineLabels(using: UsageDateContext(serverURL: server)))
  }

  func testARequestWithATokenIsNotRedirectedToAnotherServer() throws {
    func redirect(
      from: String, to: String, token: String?
    ) throws -> URL? {
      var request = URLRequest(url: try XCTUnwrap(URL(string: from)))
      request.setValue(token, forHTTPHeaderField: "Authorization")
      let response = try XCTUnwrap(
        HTTPURLResponse(
          url: XCTUnwrap(request.url), statusCode: 302, httpVersion: nil, headerFields: nil))
      var followed: URL?
      // The task is never started.
      ServerRedirectPolicy().urlSession(
        .shared, task: URLSession.shared.dataTask(with: request),
        willPerformHTTPRedirection: response,
        newRequest: URLRequest(url: try XCTUnwrap(URL(string: to)))
      ) { followed = $0?.url }
      return followed
    }

    let server = "https://archive.example.com/api"
    for other in [
      "https://login.example.com/api", "http://archive.example.com/api",
      "https://archive.example.com:8443/api",
    ] {
      XCTAssertNil(try redirect(from: server, to: other, token: "Bearer test-token"), other)
      XCTAssertEqual(
        try redirect(from: server, to: other, token: nil)?.absoluteString, other)
    }
    let sameServer = "https://archive.example.com:443/moved"
    XCTAssertEqual(
      try redirect(from: server, to: sameServer, token: "Bearer test-token")?.absoluteString,
      sameServer)
  }

  func testUsageAndMachineRequestsCarryTheCapturedToken() throws {
    var requests: [URLRequest] = []
    let fetcher = UsageFetcher(requestLoader: { request in
      requests.append(request)
      if request.url!.path == "/api/v1/machines" {
        return Data(#"{"machines":[],"machine_labels":{}}"#.utf8)
      }
      return Data(
        #"{"daily":[{"date":"2026-08-10","totalCost":7,"agentBreakdowns":[{"agent":"codex","cost":7}]}]}"#
          .utf8)
    })
    let context = UsageDateContext(
      serverURL: "https://archive.example.com", serverToken: "test-server-token")
    XCTAssertEqual(try fetcher.discoverAgents(using: context), [.codex])
    XCTAssertEqual(try fetcher.fetchDailyTotals(for: .codex, using: context).map(\.cost), [7])
    _ = try fetcher.fetchMachineLabels(using: context)
    XCTAssertEqual(
      requests.map { $0.value(forHTTPHeaderField: "Authorization") },
      [
        "Bearer test-server-token", "Bearer test-server-token", "Bearer test-server-token",
      ])
    XCTAssertEqual(
      requests.map { $0.url!.path },
      [
        "/api/v1/usage/summary", "/api/v1/usage/summary", "/api/v1/machines",
      ])
  }

  func testAnonymousServerRequestsHaveNoAuthorizationHeader() throws {
    let fetcher = UsageFetcher(requestLoader: { request in
      XCTAssertNil(request.value(forHTTPHeaderField: "Authorization"))
      return Data(#"{"daily":[]}"#.utf8)
    })
    for serverURL in ["https://archive.example.com", "http://192.0.2.10:8080"] {
      XCTAssertEqual(
        try fetcher.discoverAgents(using: UsageDateContext(serverURL: serverURL)), [])
    }
  }

  func testAuthenticatedRemoteHTTPIsRejectedBeforeAnyRequest() throws {
    var requestCount = 0
    let fetcher = UsageFetcher(requestLoader: { _ in
      requestCount += 1
      return Data(#"{"daily":[],"machine_labels":{}}"#.utf8)
    })
    for serverURL in [
      "http://192.0.2.10:8080", "http://archive.example.com",
      "http://localhost.example.com", "http://127.0.0.1.example.com",
      "http://[2001:db8::1]:8080",
    ] {
      let context = UsageDateContext(serverURL: serverURL, serverToken: "test-server-token")
      XCTAssertThrowsError(try fetcher.discoverAgents(using: context), serverURL) { error in
        XCTAssertEqual(
          error.localizedDescription,
          "Use HTTPS to send a server token to another computer.")
      }
      XCTAssertThrowsError(try fetcher.fetchDailyTotals(for: .codex, using: context), serverURL)
      XCTAssertThrowsError(try fetcher.fetchMachineLabels(using: context), serverURL)
    }
    XCTAssertEqual(requestCount, 0)
  }

  func testAuthenticatedLoopbackHTTPStillSendsTheToken() throws {
    var requests: [URLRequest] = []
    let fetcher = UsageFetcher(requestLoader: { request in
      requests.append(request)
      return Data(#"{"daily":[],"machine_labels":{}}"#.utf8)
    })
    for serverURL in [
      "http://localhost:8080", "http://127.0.0.1:8080", "http://127.0.0.2:8080",
      "http://[::1]:8080",
    ] {
      let context = UsageDateContext(serverURL: serverURL, serverToken: "test-server-token")
      XCTAssertEqual(try fetcher.discoverAgents(using: context), [])
      XCTAssertTrue(try fetcher.fetchDailyTotals(for: .codex, using: context).isEmpty)
      _ = try fetcher.fetchMachineLabels(using: context)
    }
    XCTAssertEqual(requests.count, 12)
    XCTAssertTrue(
      requests.allSatisfy {
        $0.value(forHTTPHeaderField: "Authorization") == "Bearer test-server-token"
      })
  }
}

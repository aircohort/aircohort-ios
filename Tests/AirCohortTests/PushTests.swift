import Foundation
import Testing

@testable import AirCohort

/// Answers the three push routes and records their requests.
private final class PushServer: @unchecked Sendable {
  private let lock = NSLock()
  private var recorded: [URLRequest] = []
  private var overrides: [String: FakeTransport.Reply] = [:]
  private var handles = 0

  init(_ transport: FakeTransport) {
    transport.route = { [self] in reply($0) }
  }

  func answer(_ route: String, _ reply: FakeTransport.Reply?) {
    lock.lock()
    overrides[route] = reply
    lock.unlock()
  }

  private func reply(_ request: URLRequest) -> FakeTransport.Reply? {
    lock.lock()
    defer { lock.unlock() }
    let route = request.url?.lastPathComponent ?? ""
    guard route != "batches" else { return nil }
    recorded.append(request)
    if let reply = overrides[route] { return reply }
    switch route {
    case "enroll": return .status(201, body: #"{"enrollmentToken":"enr"}"#)
    case "devices":
      handles += 1
      return .status(201, body: #"{"registrationHandle":"handle-\#(handles)"}"#)
    default: return .status(204, body: "")
    }
  }

  /// The requests since the last call.
  func take() -> [URLRequest] {
    lock.lock()
    defer {
      recorded = []
      lock.unlock()
    }
    return recorded
  }
}

private func routes(_ requests: [URLRequest]) -> [String] { requests.map { $0.url?.lastPathComponent ?? "" } }

private func body(_ request: URLRequest) -> [String: JSONValue] {
  request.httpBody.flatMap { try? JSONDecoder().decode([String: JSONValue].self, from: $0) } ?? [:]
}

@Suite struct PushTests {
  private let first = Data([0x0A, 0xFF])
  private let second = Data([0x0B])

  @Test func registerEnrollsWithTheClientKeyAndSendsTheToken() async throws {
    let harness = Harness()
    let server = PushServer(harness.transport)
    let client = harness.client()
    #expect(await client.push.register(deviceToken: first) == .registered)
    let requests = server.take()
    try #require(requests.count == 2)
    #expect(requests[0].url?.absoluteString == "https://api.example.test/v1/client/push/enroll")
    #expect(requests[0].value(forHTTPHeaderField: "Authorization") == "Bearer ak_pub_testkey")
    #expect(requests[0].value(forHTTPHeaderField: "X-AirCohort-App-Id") == "com.example.app")
    let installationId = try #require(client.installationId)
    let enroll: [String: JSONValue] = [
      "channel": "push",
      "installationId": .string(installationId),
      "scope": ["appId": "com.example.app", "platform": "ios", "environment": "production"],
    ]
    #expect(body(requests[0]) == enroll)
    #expect(requests[1].url?.absoluteString == "https://api.example.test/v1/channels/push/devices")
    #expect(requests[1].value(forHTTPHeaderField: "Authorization") == nil)
    let device: [String: JSONValue] = [
      "enrollmentToken": "enr", "token": "0aff", "tokenType": "apns", "installationId": .string(installationId),
    ]
    #expect(body(requests[1]) == device)
  }

  @Test func sameTokenSendsNothingAlsoAfterRelaunchAndNewTokenRegistersAgain() async {
    let harness = Harness()
    let server = PushServer(harness.transport)
    let launched = harness.client()
    #expect(await launched.push.register(deviceToken: first) == .registered)
    _ = server.take()
    let relaunched = harness.client()
    #expect(await relaunched.push.register(deviceToken: first) == .registered)
    #expect(server.take().isEmpty)
    #expect(await relaunched.push.register(deviceToken: second) == .registered)
    #expect(routes(server.take()) == ["enroll", "devices"])
  }

  @Test func identifyRegistersAgainForTheProvenExternalId() async throws {
    let harness = Harness()
    let server = PushServer(harness.transport)
    let client = harness.client()
    _ = await client.push.register(deviceToken: first)
    _ = server.take()
    client.identify("cust-1", identityToken: "proof")
    await client.registrar.idle()
    let requests = server.take()
    #expect(routes(requests) == ["enroll", "devices"])
    let request = try #require(requests.first)
    let enroll = body(request)
    #expect(enroll.string("externalId") == "cust-1")
    #expect(enroll.string("identityToken") == "proof")
    client.identify("cust-1", identityToken: "proof-2")
    await client.registrar.idle()
    #expect(server.take().isEmpty)
  }

  @Test func identifyWithoutTokenKeepsTheInstallationRegistration() async {
    let harness = Harness()
    let server = PushServer(harness.transport)
    let client = harness.client()
    _ = await client.push.register(deviceToken: first)
    _ = server.take()
    client.identify("cust-1")
    await client.registrar.idle()
    await client.flush()
    #expect(server.take().isEmpty)
  }

  @Test func identifyWithoutTokenBindsWithTheProviderToken() async throws {
    let harness = Harness()
    let server = PushServer(harness.transport)
    let client = harness.client(provider: { _ in "proof" })
    _ = await client.push.register(deviceToken: first)
    _ = server.take()
    client.identify("cust-1")
    await client.registrar.idle()
    let requests = server.take()
    #expect(routes(requests) == ["enroll", "devices"])
    let request = try #require(requests.first)
    #expect(body(request).string("externalId") == "cust-1")
    #expect(body(request).string("identityToken") == "proof")
    client.identify("cust-1")
    await client.registrar.idle()
    #expect(server.take().isEmpty)
  }

  @Test func providerWithoutTokenIsAskedOnceUntilIdentifyGivesOne() async throws {
    let harness = Harness()
    let server = PushServer(harness.transport)
    let client = harness.client(provider: { _ in nil })
    _ = await client.push.register(deviceToken: first)
    client.identify("cust-1")
    await client.registrar.idle()
    _ = server.take()
    client.identify("cust-1")
    await client.registrar.idle()
    #expect(server.take().isEmpty)
    client.identify("cust-1", identityToken: "proof")
    await client.registrar.idle()
    let request = try #require(server.take().first)
    #expect(body(request).string("externalId") == "cust-1")
  }

  @Test func refusedIdentityTokenFallsBackToTheInstallation() async throws {
    let harness = Harness()
    let server = PushServer(harness.transport)
    let route = harness.transport.route
    harness.transport.route = { request in
      let reply = route?(request)
      guard request.url?.lastPathComponent == "enroll", body(request).string("identityToken") != nil else { return reply }
      return .status(401, body: #"{"error":"identity_token_invalid"}"#)
    }
    let client = harness.client(provider: { _ in "bad-1" })
    client.identify("cust-1", identityToken: "bad-0")
    #expect(await client.push.register(deviceToken: first) == .registered)
    let requests = server.take()
    #expect(routes(requests) == ["enroll", "enroll", "enroll", "devices"])
    let proofs = requests.map { body($0).string("identityToken") }
    #expect(proofs == ["bad-0", "bad-1", nil, nil])
    #expect(body(requests[2]).string("externalId") == nil)
  }

  @Test func resetRemovesTheRegistrationAndTheNextIdentifyRegistersAgain() async throws {
    let harness = Harness()
    let server = PushServer(harness.transport)
    let client = harness.client()
    _ = await client.push.register(deviceToken: first)
    _ = server.take()
    client.reset()
    await client.registrar.idle()
    let removal = try #require(server.take().first)
    #expect(removal.url?.path == "/v1/channels/push/registrations/remove")
    #expect(body(removal).string("registrationHandle") == "handle-1")
    #expect(body(removal).string("reason") == "logout")
    await client.flush()
    #expect(server.take().isEmpty)
    client.identify("cust-2", identityToken: "proof")
    await client.registrar.idle()
    let requests = server.take()
    #expect(routes(requests) == ["enroll", "devices"])
    let device = try #require(requests.last)
    #expect(body(device).string("installationId") == client.installationId)
  }

  @Test func offlineResetRemovesAfterRelaunch() async throws {
    let harness = Harness()
    let server = PushServer(harness.transport)
    let client = harness.client()
    _ = await client.push.register(deviceToken: first)
    server.answer("remove", .networkError)
    client.reset()
    await client.registrar.idle()
    await client.flush()
    _ = server.take()
    server.answer("remove", nil)
    let relaunched = harness.client()
    await relaunched.flush()
    let requests = server.take()
    #expect(routes(requests) == ["remove"])
    let removal = try #require(requests.first)
    #expect(body(removal).string("registrationHandle") == "handle-1")
    #expect(body(removal).string("reason") == "logout")
    #expect(harness.pushStore.load() == nil)
  }

  @Test func failedRegistrationRetriesAfterRetryAfter() async {
    let harness = Harness()
    let server = PushServer(harness.transport)
    let client = harness.client()
    server.answer("enroll", .status(429, body: #"{"error":"rate_limited"}"#, headers: ["retry-after": "600"]))
    #expect(await client.push.register(deviceToken: first) == .failed)
    server.answer("enroll", nil)
    _ = server.take()
    harness.clock.advance(590)
    await client.flush()
    #expect(server.take().isEmpty)
    harness.clock.advance(20)
    await client.flush()
    #expect(routes(server.take()) == ["enroll", "devices"])
  }

  @Test func refusedAppAnswersNotAvailableAndStopsUntilTheNextCall() async {
    let harness = Harness()
    let server = PushServer(harness.transport)
    let client = harness.client()
    server.answer("enroll", .status(422, body: #"{"error":"unknown_scope"}"#))
    #expect(await client.push.register(deviceToken: first) == .notAvailable)
    server.answer("enroll", nil)
    _ = server.take()
    harness.clock.advance(3600)
    await client.flush()
    #expect(server.take().isEmpty)
    #expect(await client.push.register(deviceToken: first) == .registered)
  }

  @Test func unregisterRemovesAndForgetsTheToken() async throws {
    let harness = Harness()
    let server = PushServer(harness.transport)
    let client = harness.client()
    _ = await client.push.register(deviceToken: first)
    _ = server.take()
    #expect(await client.push.unregister() == .unregistered)
    let removal = try #require(server.take().first)
    #expect(body(removal).string("reason") == "permission_revoked")
    client.identify("cust-1", identityToken: "proof")
    await client.registrar.idle()
    #expect(server.take().isEmpty)
    #expect(harness.pushStore.load() == nil)
  }

  @Test func deniedMintsNothingAndKeepsTheHandleForRemoval() async {
    let harness = Harness()
    let server = PushServer(harness.transport)
    let client = harness.client()
    _ = await client.push.register(deviceToken: first)
    _ = server.take()
    client.setTrackingConsent(.denied)
    #expect(await client.push.register(deviceToken: second) == .trackingConsentDenied)
    await client.flush()
    #expect(server.take().isEmpty)
    let kept = harness.pushStore.load().flatMap { try? JSONDecoder().decode([String: JSONValue].self, from: $0) }
    #expect(kept == ["registration": ["handle": "handle-1"], "removals": []])
    let relaunched = harness.client()
    #expect(await relaunched.push.unregister() == .unregistered)
    #expect(routes(server.take()) == ["remove"])
  }

  @Test func grantAfterDeniedWaitsForATokenThenReplacesTheRegistration() async throws {
    let harness = Harness()
    let server = PushServer(harness.transport)
    let client = harness.client()
    _ = await client.push.register(deviceToken: first)
    client.setTrackingConsent(.denied)
    await client.registrar.idle()
    let relaunched = harness.client()
    _ = server.take()
    relaunched.setTrackingConsent(.granted)
    await relaunched.flush()
    #expect(server.take().isEmpty)
    #expect(await relaunched.push.register(deviceToken: first) == .registered)
    let requests = server.take()
    #expect(routes(requests) == ["remove", "enroll", "devices"])
    let removal = try #require(requests.first)
    #expect(body(removal).string("registrationHandle") == "handle-1")
  }

  @Test func pendingRegistersWhenConsentIsGranted() async {
    let harness = Harness()
    let server = PushServer(harness.transport)
    let client = harness.client(consent: .pending)
    #expect(await client.push.register(deviceToken: first) == .trackingConsentPending)
    #expect(server.take().isEmpty)
    client.setTrackingConsent(.granted)
    await client.flush()
    #expect(routes(server.take()) == ["enroll", "devices"])
  }

  @Test func environmentComesFromTheProvisioningProfile() {
    func profile(_ value: String) -> Data {
      Data([0x30, 0x82]) + Data("""
      <?xml version="1.0" encoding="UTF-8"?><plist version="1.0"><dict><key>Entitlements</key>\
      <dict><key>aps-environment</key><string>\(value)</string></dict></dict></plist>
      """.utf8) + Data([0x00])
    }
    #expect(PushEnvironment.ofProfile(profile("development")) == .sandbox)
    #expect(PushEnvironment.ofProfile(profile("production")) == .production)
    #expect(PushEnvironment.ofProfile(Data()) == .production)
  }
}

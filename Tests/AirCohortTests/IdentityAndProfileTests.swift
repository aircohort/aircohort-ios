import Foundation
import Testing

@testable import AirCohort

final class TokenSource: @unchecked Sendable {
  private let lock = NSLock()
  private var tokens: [String?]
  private(set) var calls: [String] = []

  init(_ tokens: [String?]) { self.tokens = tokens }

  var provider: IdentityTokenProvider {
    { [self] externalId in next(externalId) }
  }

  private func next(_ externalId: String) -> String? {
    lock.lock()
    defer { lock.unlock() }
    calls.append(externalId)
    return tokens.isEmpty ? nil : tokens.removeFirst()
  }

  var callCount: Int {
    lock.lock()
    defer { lock.unlock() }
    return calls.count
  }
}

@Suite struct IdentityAndProfileTests {
  // Identify sends an identity_link under the external ID with the token.
  @Test func identifySendsIdentityLink() async throws {
    let harness = Harness()
    let client = harness.client()
    let installationId = try #require(client.installationId)
    client.track("anonymous")
    client.identify("cust-42", identityToken: "tok-1")
    client.track("known")
    await client.flush()
    let bodies = harness.transport.bodies
    #expect(bodies.count == 2)
    #expect(bodies[0]["externalId"] == nil)
    #expect(bodies[0].records().map { $0.string("name") } == ["anonymous"])
    #expect(bodies[1].string("externalId") == "cust-42")
    #expect(bodies[1].string("identityToken") == "tok-1")
    #expect(bodies[1].string("installationId") == installationId)
    let link = try #require(bodies[1].records().first)
    #expect(link.string("kind") == "identity_link")
    // The strict server record schema refuses any other key; the batch names the installation.
    #expect(Set(link.keys) == ["eventId", "kind", "occurredAt", "sequence"])
    #expect(bodies[1].records().last?.string("name") == "known")
  }

  @Test func identifyAgainWithSameIdDoesNotRelink() {
    let harness = Harness()
    let client = harness.client()
    client.identify("cust-1", identityToken: "t")
    client.identify("cust-1", identityToken: "t2")
    #expect(client.queuedRecords.filter { $0.kind == "identity_link" }.count == 1)
  }

  // Expired token → ask the provider, resend the same event IDs with the new token.
  @Test func expiredTokenAsksProviderAndResendsSameIds() async throws {
    let harness = Harness()
    let source = TokenSource(["fresh"])
    harness.transport.enqueue(.status(401, body: #"{"error":"identity_token_expired"}"#))
    let client = harness.client(provider: source.provider)
    client.identify("cust-42", identityToken: "stale")
    client.track("x")
    await client.flush()
    let bodies = harness.transport.bodies
    #expect(bodies.count == 2)
    #expect(bodies[0].string("identityToken") == "stale")
    #expect(bodies[1].string("identityToken") == "fresh")
    #expect(bodies[0].records().map { $0.string("eventId") } == bodies[1].records().map { $0.string("eventId") })
    #expect(source.calls == ["cust-42"])
  }

  // With no token after 3 tries, resend without externalId.
  @Test func noTokenAfterThreeTriesStripsExternalId() async throws {
    let harness = Harness()
    let source = TokenSource(["t1", "t2", "t3"])
    let invalid = FakeTransport.Reply.status(401, body: #"{"error":"identity_token_invalid"}"#)
    harness.transport.enqueue(invalid, invalid, invalid, invalid)
    let client = harness.client(provider: source.provider)
    client.identify("cust-42", identityToken: "t0")
    client.track("x")
    await client.flush()
    let bodies = harness.transport.bodies
    #expect(source.callCount == 3)
    #expect(bodies.count == 5)
    let last = try #require(bodies.last)
    #expect(last["externalId"] == nil)
    #expect(last["identityToken"] == nil)
    #expect(last.records().map { $0.string("name") } == ["x"], "the unprovable identity link is dropped")
    #expect(client.queuedRecords.isEmpty)
  }

  @Test func providerReturningNilStripsImmediately() async throws {
    let harness = Harness()
    harness.transport.enqueue(.status(401, body: #"{"error":"identity_token_expired"}"#))
    let client = harness.client(provider: TokenSource([]).provider)
    client.identify("cust-42", identityToken: "t0")
    client.track("x")
    await client.flush()
    #expect(harness.transport.bodies.count == 2)
    #expect(harness.transport.bodies.last?["externalId"] == nil)
  }

  // Reset creates a new installation; later records do not carry the earlier identity.
  @Test func resetStartsNewInstallation() async throws {
    let harness = Harness()
    let client = harness.client()
    client.setGlobalProperties(["plan": "pro"])
    client.identify("cust-42", identityToken: "t")
    client.track("before")
    let before = try #require(client.installationId)
    client.reset()
    let after = try #require(client.installationId)
    #expect(before != after)
    client.track("after")
    await client.flush()
    let last = try #require(harness.transport.bodies.last)
    #expect(last.string("installationId") == after)
    #expect(last["externalId"] == nil)
    #expect(last.records().map { $0.string("name") } == ["after"])
    #expect(last.records().first?.object("properties") == [:], "global properties end at reset")
    #expect(last.records().first?.int("sequence") == 1)
    let earlier = harness.transport.bodies.dropLast().last
    #expect(earlier?.string("installationId") == before)
    #expect(earlier?.string("externalId") == "cust-42")
    #expect(harness.client().installationId == after)
  }

  // Records queued before reset keep the identity token of their external ID.
  @Test func resetKeepsTokenForQueuedRecords() async throws {
    let harness = Harness()
    // identify() starts a background flush. A 503 on the first send keeps the cust-42 records
    // queued, so at least one cust-42 send happens after reset() whatever the scheduling.
    harness.transport.enqueue(.status(503))
    let client = harness.client()
    client.identify("cust-42", identityToken: "tok")
    client.track("before")
    client.reset()
    client.track("after")
    await client.flush()
    harness.clock.advance(400)
    await client.flush()
    let bodies = harness.transport.bodies
    let identified = bodies.filter { $0.string("externalId") == "cust-42" }
    #expect(identified.count >= 2)
    #expect(identified.allSatisfy { $0.string("identityToken") == "tok" })
    #expect(client.queuedRecords.isEmpty)
    #expect(bodies.last?["identityToken"] == nil)
  }

  @Test func profileOperationsWireFormat() async throws {
    let harness = Harness()
    let client = harness.client()
    client.setProfile(["name": "Ada"])
    client.setProfile(["firstSeen": "2026-12-06"], operation: .setOnce)
    client.setProfile(["visits": 1], operation: .increment)
    client.setProfile(["tags": ["a"]], operation: .union)
    client.unsetProfile(["nickname"])
    await client.flush()
    let records = try #require(harness.transport.bodies.first).records()
    #expect(records.map { $0.string("kind") } == Array(repeating: "profile", count: 5))
    #expect(records.map { $0.string("profileOperation") } == ["set", "set_once", "increment", "union", "unset"])
    #expect(records[4].object("properties") == ["nickname": true])
    #expect(records.compactMap { $0.int("sequence") } == [1, 2, 3, 4, 5])
  }

  @Test func globalPropertiesMergeIntoEvents() async throws {
    let harness = Harness()
    let client = harness.client()
    client.setGlobalProperties(["plan": "pro", "tier": 1])
    client.track("a", properties: ["tier": 2])
    client.setGlobalProperties(["plan": nil])
    client.screen("Home")
    await client.flush()
    let records = try #require(harness.transport.bodies.first).records()
    #expect(records[0].object("properties") == ["plan": "pro", "tier": 2])
    #expect(records[1].string("name") == "ac_screen_view")
    #expect(records[1].object("screen") == ["name": "Home"])
    #expect(records[1].object("properties") == ["tier": 1])
  }
}

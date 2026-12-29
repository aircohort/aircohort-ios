import Foundation
import Testing

@testable import AirCohort

@Suite struct RetryTests {
  @Test func backoffIsFullJitterDoublingToFiveMinutes() {
    let upper: (ClosedRange<Double>) -> Double = { $0.upperBound }
    #expect(Backoff.delay(attempt: 0, retryAfter: nil, random: upper) == 1)
    #expect(Backoff.delay(attempt: 1, retryAfter: nil, random: upper) == 2)
    #expect(Backoff.delay(attempt: 4, retryAfter: nil, random: upper) == 16)
    #expect(Backoff.delay(attempt: 9, retryAfter: nil, random: upper) == 300)
    #expect(Backoff.delay(attempt: 50, retryAfter: nil, random: upper) == 300)
    var ranges: [ClosedRange<Double>] = []
    _ = Backoff.delay(attempt: 3, retryAfter: nil) { ranges.append($0); return $0.lowerBound }
    #expect(ranges == [0 ... 8])
    #expect(Backoff.delay(attempt: 0, retryAfter: 30, random: upper) == 30)
    #expect(Backoff.delay(attempt: 9, retryAfter: 30, random: upper) == 300)
  }

  @Test func classification() {
    let now = Date()
    func classify(_ status: Int, _ body: String = "{}", _ headers: [String: String] = [:]) -> SendOutcome {
      SendOutcome.classify(status: status, body: Data(body.utf8), headers: headers, now: now)
    }
    #expect(classify(202) == .success)
    #expect(classify(408) == .retry(retryAfter: nil))
    #expect(classify(429, "{}", ["retry-after": "12"]) == .retry(retryAfter: 12))
    #expect(classify(503) == .retry(retryAfter: nil))
    #expect(classify(413) == .split)
    #expect(classify(400) == .drop)
    #expect(classify(401, #"{"error":"identity_token_expired"}"#) == .identityToken)
    #expect(classify(401, #"{"error":"identity_token_invalid"}"#) == .identityToken)
    #expect(classify(401, #"{"error":"unauthorized"}"#) == .pause)
    #expect(classify(403, #"{"error":"origin_not_allowed"}"#) == .pause)
  }

  // A 503 then 202 resends the same batch after backoff, with the same event IDs.
  @Test func retryResendsSameEventIdsAfterBackoff() async throws {
    let harness = Harness()
    harness.transport.enqueue(.status(503), .networkError, .status(429, headers: ["retry-after": "30"]))
    let client = harness.client()
    client.track("a")
    client.track("b")
    let start = harness.clock.now

    await client.flush()
    #expect(client.nextAttemptAt == start.addingTimeInterval(1))
    await client.flush()
    #expect(harness.transport.sentRequests.count == 1, "no send before the backoff ends")

    harness.clock.advance(1)
    await client.flush()
    #expect(client.nextAttemptAt == start.addingTimeInterval(1 + 2))

    harness.clock.advance(2)
    await client.flush()
    #expect(client.nextAttemptAt == start.addingTimeInterval(3 + 30), "Retry-After overrides a smaller backoff")

    harness.clock.advance(30)
    await client.flush()
    let bodies = harness.transport.bodies
    #expect(bodies.count == 4)
    let ids = bodies.map { $0.records().compactMap { $0.string("eventId") } }
    #expect(Set(ids).count == 1)
    let times = bodies.map { $0.records().compactMap { $0.string("occurredAt") } }
    #expect(Set(times).count == 1)
    #expect(client.queuedRecords.isEmpty)
    #expect(client.nextAttemptAt == nil)
  }

  @Test func payloadTooLargeSplitsInHalf() async {
    let harness = Harness()
    harness.transport.enqueue(.status(413))
    let client = harness.client()
    for index in 0 ..< 10 { client.track("e\(index)") }
    await client.flush()
    #expect(harness.transport.bodies.map { $0.records().count } == [10, 5, 5])
    #expect(client.queuedRecords.isEmpty)
  }

  @Test func badRequestDropsBatchAndCounts() async {
    let harness = Harness()
    harness.transport.enqueue(.status(400, body: #"{"error":"invalid_request"}"#))
    let client = harness.client()
    client.track("a")
    client.track("b")
    await client.flush()
    #expect(client.queuedRecords.isEmpty)
    #expect(client.diagnostics.droppedInvalid == 2)
    #expect(harness.transport.sentRequests.count == 1)
  }

  @Test(arguments: [401, 403])
  func unauthorizedPausesForAnHourAndKeepsQueue(status: Int) async {
    let harness = Harness()
    harness.transport.enqueue(.status(status, body: #"{"error":"unauthorized"}"#))
    let client = harness.client()
    client.track("a")
    await client.flush()
    #expect(client.pausedUntil == harness.clock.now.addingTimeInterval(3600))
    harness.clock.advance(3599)
    await client.flush()
    #expect(harness.transport.sentRequests.count == 1)
    #expect(client.queuedRecords.count == 1)
    harness.clock.advance(1)
    await client.flush()
    #expect(harness.transport.sentRequests.count == 2)
    #expect(client.queuedRecords.isEmpty)
  }

  // Server alignment: the batch route accepts only `event` for now; profile and identity-link rows
  // get a row-level `unsupported_kind` in a 202. The batch leaves the queue once; its events are
  // neither dropped unsent nor resent.
  @Test func rowLevelRejectionDoesNotDropOrResendEvents() async throws {
    let harness = Harness()
    harness.transport.enqueue(.status(202, body: #"{"version":1,"accepted":1,"duplicate":0,"rejected":2,"quarantined":0,"results":[{"outcome":"rejected","code":"unsupported_kind"}]}"#))
    let client = harness.client()
    client.identify("cust-42", identityToken: "tok")
    client.setProfile(["name": "Ada"])
    client.track("event")
    await client.flush()
    await client.flush()
    let bodies = harness.transport.bodies
    #expect(bodies.count == 1)
    #expect(bodies.first?.records().map { $0.string("kind") } == ["identity_link", "profile", "event"])
    #expect(client.queuedRecords.isEmpty)
    #expect(client.diagnostics.droppedInvalid == 0)
  }

  @Test func rowOutcomesAllRemoveRecords() async {
    let harness = Harness()
    harness.transport.enqueue(.status(202, body: #"{"version":1,"accepted":1,"duplicate":1,"rejected":1,"quarantined":1,"results":[]}"#))
    let client = harness.client()
    for _ in 0 ..< 4 { client.track("x") }
    await client.flush()
    #expect(client.queuedRecords.isEmpty)
  }
}

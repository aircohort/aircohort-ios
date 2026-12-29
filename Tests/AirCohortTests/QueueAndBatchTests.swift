import Foundation
import Testing

@testable import AirCohort

@Suite struct QueueAndBatchTests {
  // Records survive termination and send on the next launch with their original IDs.
  @Test func queuePersistsAcrossRelaunch() async throws {
    let harness = Harness()
    harness.transport.defaultReply = .networkError
    var first: AirCohort? = harness.client()
    first?.track("viewed_item", properties: ["sku": "A1"])
    first?.track("added_to_cart")
    await first?.flush()
    let queued = try #require(first?.queuedRecords)
    let installationId = first?.installationId
    #expect(queued.count == 2)
    first = nil

    harness.transport.defaultReply = .status(202)
    let second = harness.client()
    #expect(second.installationId == installationId)
    #expect(second.queuedRecords.map(\.eventId) == queued.map(\.eventId))
    await second.flush()
    let body = try #require(harness.transport.bodies.last)
    #expect(body.records().map { $0.string("eventId") } == queued.map(\.eventId))
    #expect(body.records().map { $0.string("occurredAt") } == queued.map { $0.record.string("occurredAt") })
    #expect(second.queuedRecords.isEmpty)
  }

  @Test func tornLastLineIsSkippedOnLoad() throws {
    let harness = Harness()
    let client = harness.client()
    client.track("one")
    let file = try #require(FileManager.default.enumerator(at: harness.directory, includingPropertiesForKeys: nil)?
      .compactMap { $0 as? URL }.first { $0.lastPathComponent == "queue.jsonl" })
    let handle = try FileHandle(forWritingTo: file)
    try handle.seekToEnd()
    try handle.write(contentsOf: Data(#"{"record":{"eventId":"#.utf8))
    try handle.close()
    #expect(harness.client().queuedRecords.count == 1)
  }

  @Test func batchesHoldAtMost100Records() async {
    let harness = Harness()
    let client = harness.client()
    for index in 0 ..< 250 { client.track("e\(index)") }
    await client.flush()
    #expect(harness.transport.bodies.map { $0.records().count } == [100, 100, 50])
  }

  @Test func bodiesStayWithin60KiB() async throws {
    let harness = Harness()
    let client = harness.client()
    let filler = String(repeating: "x", count: 7_000)
    for _ in 0 ..< 20 { client.track("big", properties: ["text": .string(filler)]) }
    await client.flush()
    let requests = harness.transport.sentRequests
    #expect(requests.count > 1)
    for request in requests { #expect(try #require(request.httpBody).count <= 60 * 1024) }
    #expect(harness.transport.bodies.reduce(0) { $0 + $1.records().count } == 20)
  }

  @Test func recordOver8KiBIsDroppedAndCounted() {
    let harness = Harness()
    let client = harness.client()
    client.track("huge", properties: ["text": .string(String(repeating: "y", count: 9_000))])
    #expect(client.queuedRecords.isEmpty)
    #expect(client.diagnostics.droppedOversize == 1)
  }

  // Section 11.1: cap 1,000 records; overflow drops the oldest (down to 900) and reports droppedQueueFull.
  @Test func queueOverflowDropsOldest() async throws {
    let harness = Harness()
    let client = harness.client()
    for index in 0 ..< 1_005 { client.track("e\(index)") }
    let queued = client.queuedRecords
    #expect(queued.count == 904)
    #expect(queued.first?.record.string("name") == "e101")
    await client.flush()
    let body = try #require(harness.transport.bodies.first)
    #expect(body.object("diagnostics")?.int("droppedQueueFull") == 101)
    #expect(harness.transport.bodies.last?.object("diagnostics")?.int("droppedQueueFull") == 0)
  }

  // At the cap, enqueue must not rewrite the whole file each time (track budget ≤ 1 ms).
  @Test func queueAtCapRewritesRarely() {
    let harness = Harness()
    let client = harness.client()
    for index in 0 ..< 1_000 { client.track("e\(index)") }
    let before = client.queueRewriteCount
    for index in 0 ..< 500 { client.track("x\(index)") }
    #expect(client.queueRewriteCount - before <= 10)
    #expect(client.queuedRecords.count <= 1_000)
    #expect(client.queuedRecords.last?.record.string("name") == "x499")
  }

  @Test func recordsOlderThan7DaysAreDropped() async throws {
    let harness = Harness()
    let client = harness.client()
    client.track("old")
    harness.clock.advance(7 * 24 * 3600 + 1)
    client.track("fresh")
    await client.flush()
    let body = try #require(harness.transport.bodies.first)
    #expect(body.records().map { $0.string("name") } == ["fresh"])
    #expect(body.object("diagnostics")?.int("droppedExpired") == 1)
  }

  @Test func contextHeadersAndRecordFields() async throws {
    let harness = Harness()
    let client = harness.client()
    client.track("opened", properties: ["n": 1])
    await client.flush()
    let request = try #require(harness.transport.sentRequests.first)
    #expect(request.url?.absoluteString == "https://api.example.test/v1/client/batches")
    #expect(request.httpMethod == "POST")
    #expect(request.value(forHTTPHeaderField: "Authorization") == "Bearer ak_pub_testkey")
    #expect(request.value(forHTTPHeaderField: "X-AirCohort-App-Id") == "com.example.app")
    #expect(request.value(forHTTPHeaderField: "Content-Type") == "application/json")
    let body = try #require(harness.transport.bodies.first)
    #expect(body.int("version") == 1)
    #expect(body.string("installationId") == client.installationId)
    #expect(body["externalId"] == nil)
    let context = try #require(body.object("context"))
    #expect(context.object("sdk") == ["name": "ios", "version": .string(AirCohort.sdkVersion)])
    #expect(context.object("app") == ["version": "2.3.0", "build": "45", "id": "com.example.app"])
    #expect(context.object("os") == ["name": "iOS", "version": "18.1"])
    #expect(context.object("device") == ["type": "mobile", "model": "iPhone16,1", "manufacturer": "Apple"])
    #expect(context.string("locale") == "en-GB")
    #expect(context.string("timezone") == "Europe/London")
    #expect(context["geo"] == nil)
    let record = try #require(body.records().first)
    #expect(record.string("kind") == "event")
    #expect(record.string("name") == "opened")
    #expect(record.int("sequence") == 1)
    #expect(record.object("properties") == ["n": 1])
    #expect(UUID(uuidString: record.string("eventId") ?? "") != nil)
    #expect(record.string("occurredAt") == "2026-11-30T00:53:20.000Z")
  }

  @Test func bcp47Locales() {
    #expect(ContextBuilder.locale(Locale(identifier: "pt_BR")) == "pt-BR")
    #expect(ContextBuilder.locale(Locale(identifier: "fr")) == "fr")
    #expect(ContextBuilder.locale(Locale(identifier: "ja_JP@calendar=japanese")) == "ja-JP")
  }

  @Test func serverKeyIsRefused() async {
    let harness = Harness()
    let client = harness.client(key: "ak_live_secret")
    client.track("x")
    await client.flush()
    #expect(client.queuedRecords.isEmpty)
    #expect(harness.transport.sentRequests.isEmpty)
  }

  // The server's record `name` is 1–120 characters (JavaScript length, UTF-16 units).
  @Test func eventNamesFollowTheServerLimit() throws {
    let harness = Harness()
    let client = harness.client()
    client.track(String(repeating: "a", count: 120))
    client.track(String(repeating: "b", count: 121))
    client.track(String(repeating: "😀", count: 61))
    #expect(client.queuedRecords.map { $0.record.string("name") } == [String(repeating: "a", count: 120)])
    final class Box: @unchecked Sendable { var context: ExtensionContext? }
    let box = Box()
    struct Capturing: AirCohortExtension {
      let name = "ondevice"
      let version = "1"
      let box: Box
      func setup(_ context: ExtensionContext) throws { box.context = context }
    }
    try client.use(Capturing(box: box))
    let context = try #require(box.context)
    let prefix = "ac_ext_ondevice_"
    try context.track(prefix + String(repeating: "c", count: 120 - prefix.count))
    #expect(throws: ExtensionError.eventNameNotAllowed) {
      try context.track(prefix + String(repeating: "d", count: 121 - prefix.count))
    }
  }

  @Test func reservedNamesAreRefused() {
    let harness = Harness()
    let client = harness.client()
    client.track("ac_custom")
    client.track("")
    #expect(client.queuedRecords.isEmpty)
  }

  @Test func concurrentTrackIsThreadSafe() async {
    let harness = Harness()
    let client = harness.client()
    await withTaskGroup(of: Void.self) { group in
      for worker in 0 ..< 8 {
        group.addTask { for index in 0 ..< 100 { client.track("w\(worker)_\(index)") } }
      }
    }
    let queued = client.queuedRecords
    #expect(queued.count == 800)
    #expect(Set(queued.compactMap(\.eventId)).count == 800)
    #expect(queued.compactMap { $0.record.int("sequence") } == Array(1 ... 800))
    #expect(harness.client().queuedRecords.count == 800)
  }

  @Test func remoteConfigApplies() async {
    let harness = Harness()
    harness.transport.enqueue(.status(202, body: #"{"config":{"version":2,"disabled":true}}"#))
    let client = harness.client()
    client.track("a")
    await client.flush()
    client.track("b")
    #expect(client.queuedRecords.isEmpty)
  }
}

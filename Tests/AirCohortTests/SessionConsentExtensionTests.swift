import Foundation
import Testing

@testable import AirCohort

final class HookRecorder: @unchecked Sendable {
  private let lock = NSLock()
  private var events: [String] = []

  func add(_ event: String) {
    lock.lock()
    events.append(event)
    lock.unlock()
  }

  var all: [String] {
    lock.lock()
    defer { lock.unlock() }
    return events
  }
}

struct TestExtension: AirCohortExtension {
  let name: String
  let version = "1"
  let recorder: HookRecorder
  var throwing = false

  func setup(_ context: ExtensionContext) throws {
    for hook in ExtensionHook.allCases {
      context.on(hook) { payload in
        recorder.add(hook.rawValue + (payload.string("name").map { ":\($0)" } ?? ""))
        if throwing { throw ExtensionError.notAvailable }
      }
    }
    context.onResponse { _ in recorder.add("response") }
  }
}

@Suite struct SessionTests {
  // 5 minutes in background ends the session.
  @Test func fiveMinutesInBackgroundEndsSession() async throws {
    let harness = Harness()
    let client = harness.client(captureSessions: true)
    client.track("a")
    let first = try #require(client.currentSessionId)
    let lastActivity = harness.clock.now

    client.applicationDidEnterBackground()
    harness.clock.advance(299)
    client.applicationWillEnterForeground()
    client.track("b")
    #expect(client.currentSessionId == first, "under 5 minutes keeps the session")

    let secondActivity = harness.clock.now
    client.applicationDidEnterBackground()
    harness.clock.advance(300)
    client.applicationWillEnterForeground()
    #expect(client.currentSessionId == nil)
    client.track("c")
    let second = try #require(client.currentSessionId)
    #expect(second != first)

    let names = client.queuedRecords.map { $0.record.string("name") }
    #expect(names == ["ac_session_start", "a", "b", "ac_session_end", "ac_session_start", "c"])
    let end = try #require(client.queuedRecords.first { $0.record.string("name") == "ac_session_end" }?.record)
    #expect(end.string("sessionId") == first)
    #expect(end.string("occurredAt") == Timestamp.string(secondActivity))
    #expect(end.object("properties") == ["durationMs": .int(Int((secondActivity.timeIntervalSince(lastActivity)) * 1000)), "recordCount": 3])
    #expect(client.queuedRecords.filter { $0.record.string("sessionId") == first }.count == 4)
  }

  @Test func recordInBackgroundAfterTimeoutStartsNewSession() throws {
    let harness = Harness()
    let client = harness.client(captureSessions: true)
    client.track("a")
    let first = try #require(client.currentSessionId)
    client.applicationDidEnterBackground()
    harness.clock.advance(301)
    client.track("background_fetch")
    client.track("background_fetch")
    #expect(client.currentSessionId != first)
    #expect(client.queuedRecords.filter { $0.record.string("name") == "ac_session_start" }.count == 2)
  }

  // A terminated app reports ac_session_end at the next start with occurredAt = last activity.
  @Test func terminatedSessionEndsAtNextLaunch() throws {
    let harness = Harness()
    var client: AirCohort? = harness.client(captureSessions: true)
    client?.track("a")
    let first = try #require(client?.currentSessionId)
    let lastActivity = harness.clock.now
    client = nil
    harness.clock.advance(3600)
    let relaunched = harness.client(captureSessions: true)
    relaunched.track("b")
    let names = relaunched.queuedRecords.map { $0.record.string("name") }
    #expect(names == ["ac_session_start", "a", "ac_session_end", "ac_session_start", "b"])
    let end = relaunched.queuedRecords[2].record
    #expect(end.string("sessionId") == first)
    #expect(end.string("occurredAt") == Timestamp.string(lastActivity))
  }

  @Test func remoteSessionTimeoutApplies() async throws {
    let harness = Harness()
    harness.transport.enqueue(.status(202, body: #"{"config":{"version":3,"sessionTimeoutMinutes":1}}"#))
    let client = harness.client(captureSessions: true)
    client.track("a")
    await client.flush()
    let first = try #require(client.currentSessionId)
    client.applicationDidEnterBackground()
    harness.clock.advance(60)
    client.applicationWillEnterForeground()
    client.track("b")
    #expect(client.currentSessionId != first)
  }
}

@Suite struct ConsentTests {
  @Test func pendingKeepsMemoryOnlyAndSendsNothing() async throws {
    let harness = Harness()
    let client = harness.client(consent: .pending)
    for index in 0 ..< 105 { client.track("e\(index)") }
    await client.flush()
    #expect(harness.transport.sentRequests.isEmpty)
    #expect(client.queuedRecords.count == 100)
    #expect(client.diagnostics.droppedQueueFull == 5)
    #expect(!FileManager.default.fileExists(atPath: harness.directory.path), "no queue file while pending")
    #expect(!harness.defaults.dictionaryRepresentation().keys.contains { $0.hasPrefix("aircohort.") })

    client.setTrackingConsent(.granted)
    await client.flush()
    #expect(harness.transport.bodies.reduce(0) { $0 + $1.records().count } == 100)
    #expect(client.queuedRecords.isEmpty)
  }

  // Consent `pending` during an in-flight batch must not delete unsent consented records.
  @Test func pendingDuringInFlightBatchKeepsUnsentRecords() async {
    let harness = Harness()
    let client = harness.client()
    for index in 0 ..< 150 { client.track("e\(index)") }
    harness.transport.onSend = { index in if index == 0 { client.setTrackingConsent(.pending) } }
    await client.flush()
    #expect(harness.transport.sentRequests.count == 1)
    harness.transport.onSend = nil
    client.setTrackingConsent(.granted)
    #expect(client.queuedRecords.count == 50)
    await client.flush()
    #expect(harness.transport.bodies.reduce(0) { $0 + $1.records().count } == 150)
    #expect(client.queuedRecords.isEmpty)
  }

  // Denied during an in-flight batch: the completing batch must not write the queue back.
  @Test func deniedDuringInFlightBatchLeavesNothingStored() async {
    let harness = Harness()
    let client = harness.client()
    for index in 0 ..< 150 { client.track("e\(index)") }
    harness.transport.onSend = { index in if index == 0 { client.setTrackingConsent(.denied) } }
    await client.flush()
    #expect(harness.transport.sentRequests.count == 1)
    #expect(client.queuedRecords.isEmpty)
    #expect(harness.client().queuedRecords.isEmpty)
  }

  @Test func pendingRecordsAreLostOnRelaunch() {
    let harness = Harness()
    var client: AirCohort? = harness.client(consent: .pending)
    client?.track("a")
    client = nil
    #expect(harness.client(consent: .pending).queuedRecords.isEmpty)
  }

  @Test func deniedPurgesStopsAndSurvivesRelaunch() async throws {
    let harness = Harness()
    let client = harness.client(captureSessions: true)
    client.identify("cust-42", identityToken: "t")
    client.setGlobalProperties(["plan": "pro"])
    client.track("a")
    #expect(!client.queuedRecords.isEmpty)

    client.setTrackingConsent(.denied)
    #expect(client.queuedRecords.isEmpty)
    #expect(client.installationId == nil)
    client.track("b")
    client.screen("Home")
    client.setProfile(["name": "Ada"])
    client.identify("cust-43")
    await client.flush()
    #expect(harness.transport.sentRequests.isEmpty)
    #expect(client.queuedRecords.isEmpty)

    let queueFiles = FileManager.default.enumerator(at: harness.directory, includingPropertiesForKeys: nil)?
      .compactMap { $0 as? URL }.filter { $0.lastPathComponent == "queue.jsonl" } ?? []
    #expect(queueFiles.isEmpty, "queue purged")
    let stored = harness.defaults.dictionaryRepresentation().filter { $0.key.hasPrefix("aircohort.") }
    #expect(stored.count == 1, "only the opt-out flag is stored")
    #expect(stored.values.first as? String == "denied")

    let relaunched = harness.client(consent: .granted)
    #expect(relaunched.trackingConsent == .denied, "a stored choice wins over the init default")
    relaunched.track("c")
    await relaunched.flush()
    #expect(harness.transport.sentRequests.isEmpty)
  }

  @Test func grantedAfterDeniedStartsFreshInstallation() async throws {
    let harness = Harness()
    let client = harness.client()
    let original = client.installationId
    client.setTrackingConsent(.denied)
    client.setTrackingConsent(.granted)
    #expect(client.installationId != original)
    client.track("x")
    await client.flush()
    #expect(harness.transport.bodies.count == 1)
  }
}

@Suite struct ExtensionTests {
  @Test func nameRulesAndDuplicates() throws {
    let harness = Harness()
    let client = harness.client()
    let recorder = HookRecorder()
    #expect(throws: ExtensionError.invalidName) { try client.use(TestExtension(name: "On-Device", recorder: recorder)) }
    #expect(throws: ExtensionError.invalidName) { try client.use(TestExtension(name: "a", recorder: recorder)) }
    try client.use(TestExtension(name: "ondevice", recorder: recorder))
    #expect(throws: ExtensionError.alreadyRegistered) { try client.use(TestExtension(name: "ondevice", recorder: recorder)) }
  }

  @Test func hooksStateTrackAndResponses() async throws {
    let harness = Harness()
    harness.transport.enqueue(.status(202, body: #"{"ext":{"ondevice":{"messages":[]}}}"#))
    let client = harness.client()
    let recorder = HookRecorder()
    final class Box: @unchecked Sendable { var context: ExtensionContext? }
    let box = Box()
    struct Capturing: AirCohortExtension {
      let name = "ondevice"
      let version = "1"
      let box: Box
      let recorder: HookRecorder
      func setup(_ context: ExtensionContext) throws {
        box.context = context
        try TestExtension(name: name, recorder: recorder).setup(context)
      }
    }
    try client.use(Capturing(box: box, recorder: recorder))
    let context = try #require(box.context)
    client.screen("Home")
    client.identify("cust-42", identityToken: "t")
    #expect(throws: ExtensionError.eventNameNotAllowed) { try context.track("ac_ext_other_x") }
    #expect(throws: ExtensionError.eventNameNotAllowed) { try context.track("custom") }
    try context.track("ac_ext_ondevice_shown", properties: ["id": "m1"])
    let state = context.state()
    #expect(state.identified)
    #expect(state.trackingConsent == .granted)
    #expect(state.installationId == client.installationId)
    await #expect(throws: ExtensionError.notAvailable) { _ = try await context.request("/v1/client/inbox", body: [:]) }
    await client.flush()
    let events = recorder.all
    #expect(events.contains("screenView:Home"))
    #expect(events.contains("identityChange"))
    #expect(events.filter { $0.hasPrefix("record") } == ["record:ac_screen_view", "record", "record:ac_ext_ondevice_shown"])
    #expect(events.contains("response"))
    #expect(harness.transport.bodies.last?.records().last?.string("name") == "ac_ext_ondevice_shown")
  }

  @Test func storeIsClearedOnResetAndClosedWhenNotGranted() throws {
    let harness = Harness()
    let client = harness.client()
    final class Box: @unchecked Sendable { var context: ExtensionContext? }
    let box = Box()
    struct Capturing: AirCohortExtension {
      let name = "ondevice"
      let version = "1"
      let box: Box
      func setup(_ context: ExtensionContext) throws { box.context = context }
    }
    try client.use(Capturing(box: box))
    let store = try #require(box.context?.store)
    store.set("seen", ["m1"])
    #expect(store.get("seen") == ["m1"])
    client.reset()
    #expect(store.get("seen") == nil)
    client.setTrackingConsent(.pending)
    store.set("seen", ["m2"])
    #expect(store.get("seen") == nil)
  }

  // Extension hooks and their isolation.
  @Test func throwingExtensionIsCountedAndDeniedReceivesNothing() async {
    let harness = Harness()
    let client = harness.client()
    let recorder = HookRecorder()
    try? client.use(TestExtension(name: "broken", recorder: recorder, throwing: true))
    client.track("a")
    #expect(client.queuedRecords.count == 1)
    #expect(client.diagnostics.extensionErrors == 1)
    client.setTrackingConsent(.pending)
    let before = recorder.all.count
    client.track("b")
    #expect(recorder.all.count == before)
  }
}

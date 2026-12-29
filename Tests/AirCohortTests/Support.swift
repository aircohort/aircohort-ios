import Foundation

@testable import AirCohort

final class ManualClock: @unchecked Sendable {
  private let lock = NSLock()
  private var current: Date

  init(_ start: Date = Date(timeIntervalSince1970: 1_796_000_000)) { current = start }

  var now: Date {
    lock.lock()
    defer { lock.unlock() }
    return current
  }

  func advance(_ seconds: TimeInterval) {
    lock.lock()
    current = current.addingTimeInterval(seconds)
    lock.unlock()
  }
}

/// Scripted fake API. Each request takes the next scripted response; then the default.
final class FakeTransport: HTTPTransport, @unchecked Sendable {
  enum Reply {
    case status(Int, body: String = "{}", headers: [String: String] = [:])
    case networkError
  }

  private let lock = NSLock()
  private var script: [Reply] = []
  private(set) var requests: [URLRequest] = []
  var defaultReply: Reply = .status(202, body: #"{"version":1,"accepted":0,"duplicate":0,"rejected":0,"quarantined":0,"results":[]}"#)

  func enqueue(_ replies: Reply...) {
    lock.lock()
    script.append(contentsOf: replies)
    lock.unlock()
  }

  var sentRequests: [URLRequest] {
    lock.lock()
    defer { lock.unlock() }
    return requests
  }

  /// Decoded bodies of every request.
  var bodies: [[String: JSONValue]] {
    sentRequests.compactMap { $0.httpBody.flatMap { try? JSONDecoder().decode([String: JSONValue].self, from: $0) } }
  }

  /// Answers a request before the script; nil falls through to it.
  var route: (@Sendable (URLRequest) -> Reply?)?

  /// Runs during a send, before the reply returns; receives the zero-based request index.
  var onSend: (@Sendable (Int) -> Void)?

  private func next(_ request: URLRequest) -> (Reply, Int) {
    lock.lock()
    defer { lock.unlock() }
    requests.append(request)
    if let reply = route?(request) { return (reply, requests.count - 1) }
    return (script.isEmpty ? defaultReply : script.removeFirst(), requests.count - 1)
  }

  func send(_ request: URLRequest) async throws -> HTTPResponse {
    let (reply, index) = next(request)
    onSend?(index)
    switch reply {
    case .networkError: throw URLError(.notConnectedToInternet)
    case let .status(status, body, headers): return HTTPResponse(status: status, headers: headers, body: Data(body.utf8))
    }
  }
}

final class MemoryPushStore: PushStore, @unchecked Sendable {
  private let lock = NSLock()
  private var data: Data?

  func load() -> Data? {
    lock.lock()
    defer { lock.unlock() }
    return data
  }

  func save(_ data: Data?) {
    lock.lock()
    self.data = data
    lock.unlock()
  }
}

struct Harness {
  let clock = ManualClock()
  let transport = FakeTransport()
  let pushStore = MemoryPushStore()
  let directory: URL
  let suiteName: String
  let defaults: UserDefaults
  var randomValue: @Sendable (ClosedRange<Double>) -> Double = { $0.upperBound }

  init() {
    directory = FileManager.default.temporaryDirectory.appendingPathComponent("aircohort-tests-\(UUID().uuidString)")
    suiteName = "aircohort-tests-\(UUID().uuidString)"
    defaults = UserDefaults(suiteName: suiteName)!
  }

  func environment() -> Environment {
    let clock = self.clock
    let pushStore = self.pushStore
    return Environment(
      now: { clock.now },
      random: randomValue,
      transport: transport,
      defaults: UserDefaults.Box(defaults),
      storageDirectory: directory,
      app: AppInfo(bundleId: "com.example.app", version: "2.3.0", build: "45"),
      device: DeviceInfo(osName: "iOS", osVersion: "18.1", type: "mobile", model: "iPhone16,1"),
      locale: Locale(identifier: "en_GB"),
      timeZone: TimeZone(identifier: "Europe/London")!,
      automaticFlush: false,
      pushEnvironment: .production,
      pushStore: { _ in pushStore }
    )
  }

  func client(
    consent: TrackingConsent? = nil,
    captureSessions: Bool = false,
    provider: IdentityTokenProvider? = nil,
    key: String = "ak_pub_testkey"
  ) -> AirCohort {
    AirCohort(
      configuration: Configuration(
        clientKey: key,
        endpoint: URL(string: "https://api.example.test")!,
        trackingConsent: consent,
        identityTokenProvider: provider,
        captureSessions: captureSessions
      ),
      environment: environment()
    )
  }
}

extension Dictionary where Key == String, Value == JSONValue {
  func string(_ key: String) -> String? {
    if case let .string(value)? = self[key] { return value }
    return nil
  }

  func int(_ key: String) -> Int? {
    if case let .int(value)? = self[key] { return value }
    return nil
  }

  func object(_ key: String) -> [String: JSONValue]? {
    if case let .object(value)? = self[key] { return value }
    return nil
  }

  func records() -> [[String: JSONValue]] {
    guard case let .array(values)? = self["records"] else { return [] }
    return values.compactMap { if case let .object(object) = $0 { return object } else { return nil } }
  }
}

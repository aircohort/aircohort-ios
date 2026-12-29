import Foundation
import Security

/// Keeps the registration handle across launches.
protocol PushStore: Sendable {
  func load() -> Data?
  func save(_ data: Data?)
}

/// The keychain item stays on this device, and it stays when the user deletes the app,
/// so the next install can remove the registration of the earlier one.
struct KeychainPushStore: PushStore {
  let service: String

  private var item: [CFString: Any] {
    [kSecClass: kSecClassGenericPassword, kSecAttrService: service, kSecAttrAccount: "push"]
  }

  func load() -> Data? {
    var query = item
    query[kSecReturnData] = true
    query[kSecMatchLimit] = kSecMatchLimitOne
    var result: CFTypeRef?
    guard SecItemCopyMatching(query as CFDictionary, &result) == errSecSuccess else { return nil }
    return result as? Data
  }

  func save(_ data: Data?) {
    guard let data else {
      SecItemDelete(item as CFDictionary)
      return
    }
    let values: [CFString: Any] = [
      kSecValueData: data,
      kSecAttrAccessible: kSecAttrAccessibleAfterFirstUnlockThisDeviceOnly,
    ]
    if SecItemUpdate(item as CFDictionary, values as CFDictionary) == errSecItemNotFound {
      SecItemAdd(item.merging(values) { $1 } as CFDictionary, nil)
    }
  }
}

/// Who a push registration belongs to, read from the client in one step.
struct PushSubject: Sendable {
  var consent: TrackingConsent
  /// False for a refused key and while the server disables the SDK.
  var enabled: Bool
  var installationId: String
  var externalId: String?
  var identityToken: String?
}

/// Push registration: enroll with the client key, register the
/// APNs token, keep the handle, and remove the registration at reset. Operations run one at a time.
final class PushRegistrar: @unchecked Sendable {
  /// Only the handle stays after a tracking denial.
  private struct Registration: Codable {
    var handle: String
    var token: String?
    var installationId: String?
    var externalId: String?
    var environment: PushEnvironment?
  }

  private struct Removal: Codable {
    var handle: String
    var reason: String
  }

  private struct Stored: Codable {
    var registration: Registration?
    var removals: [Removal] = []
  }

  private struct Enrollment {
    var token: String
    var externalId: String?
  }

  private enum Answer {
    case ok(Data)
    case identityRefused
    /// The server refused the request for good.
    case refused
    case retry(after: TimeInterval?)
  }

  weak var client: AirCohort?

  private let configuration: Configuration
  private let environment: Environment
  private let pushEnvironment: PushEnvironment
  private let logger: SDKLogger
  private let store: any PushStore
  private let lock = Lock()
  private var stored: Stored
  private var token: String?
  /// After a reset the token waits for the next identify or register call.
  private var parked = false
  /// The server refused this app or its configuration. A retry waits for the next call or launch.
  private var refused = false
  /// The external ID that this process run could not prove: no token, or the server refused it.
  private var unproven: String?
  private var attempt = 0
  private var nextAttemptAt: Date?
  private var tail: Task<PushRegistrationResult, Never>?

  init(configuration: Configuration, environment: Environment, store: any PushStore, logger: SDKLogger) {
    self.configuration = configuration
    self.environment = environment
    self.store = store
    self.logger = logger
    pushEnvironment = configuration.pushEnvironment ?? environment.pushEnvironment
    stored = store.load().flatMap { JSON.decode(Stored.self, from: $0) } ?? Stored()
    token = stored.registration?.token
  }

  // MARK: - Calls

  func register(_ value: String) async -> PushRegistrationResult {
    lock.sync {
      token = value
      resumeLocked()
    }
    let result = await enqueue { [self] in await sync() }.value
    logger.debug("push.register: \(result)")
    return result
  }

  func unregister() async -> PushRegistrationResult {
    lock.sync { token = nil }
    let result = await enqueue { [self] in
      retire("permission_revoked")
      return await drain() ? .unregistered : .failed
    }.value
    logger.debug("push.unregister: \(result)")
    return result
  }

  /// Runs after the client changed its installation ID.
  func reset() {
    lock.sync { parked = token != nil }
    retire("logout")
    enqueue { [self] in await drain() ? .unregistered : .failed }
  }

  /// Keeps only what a removal needs. A registration that runs now is reduced when it ends.
  func trackingDenied() {
    reduce()
    enqueue { [self] in
      if client?.pushSubject().consent == .denied { reduce() }
      return .unregistered
    }
  }

  func identified(proofGiven: Bool) {
    lock.sync {
      if proofGiven { unproven = nil }
      resumeLocked()
    }
    enqueue { [self] in await runDue() }
  }

  /// Does the waiting work, unless a backoff runs.
  func runPending() async {
    guard hasWork() else { return }
    _ = await enqueue { [self] in await runDue() }.value
  }

  /// Waits for the queued operations. Tests use it.
  func idle() async {
    _ = await lock.sync { tail }?.value
  }

  // MARK: - Work

  @discardableResult
  private func enqueue(
    _ operation: @escaping @Sendable () async -> PushRegistrationResult
  ) -> Task<PushRegistrationResult, Never> {
    lock.sync {
      let previous = tail
      let task = Task<PushRegistrationResult, Never> {
        _ = await previous?.value
        return await operation()
      }
      tail = task
      return task
    }
  }

  private func runDue() async -> PushRegistrationResult {
    guard hasWork() else { return .unregistered }
    guard let subject = client?.pushSubject(), isDue(subject) else { return await drain() ? .unregistered : .failed }
    return await sync()
  }

  private func hasWork() -> Bool {
    guard let subject = client?.pushSubject() else { return false }
    let now = environment.now()
    let waits = lock.sync { nextAttemptAt.map { now < $0 } ?? false }
    guard !waits else { return false }
    return lock.sync { !stored.removals.isEmpty } || isDue(subject)
  }

  private func isDue(_ subject: PushSubject) -> Bool {
    guard subject.consent == .granted, subject.enabled else { return false }
    return lock.sync {
      // A registration that finished during a reset belongs to the earlier installation.
      if let installationId = stored.registration?.installationId, installationId != subject.installationId { return true }
      return token != nil && !parked && !refused && !isCurrentLocked(subject)
    }
  }

  private func isCurrentLocked(_ subject: PushSubject) -> Bool {
    guard let registration = stored.registration,
      registration.token == token,
      registration.installationId == subject.installationId,
      registration.environment == pushEnvironment
    else { return false }
    if registration.externalId == subject.externalId { return true }
    // Without a usable identity token the server binds the installation, so a new mint could change nothing.
    let provable = subject.identityToken != nil || configuration.identityTokenProvider != nil
    return registration.externalId == nil && (!provable || subject.externalId == unproven)
  }

  private func resumeLocked() {
    parked = false
    refused = false
  }

  private func reduce() {
    lock.sync {
      guard let registration = stored.registration else { return }
      stored.registration = Registration(handle: registration.handle)
      persistLocked()
    }
  }

  private func retire(_ reason: String) {
    lock.sync {
      guard let registration = stored.registration else { return }
      stored.removals.append(Removal(handle: registration.handle, reason: reason))
      stored.registration = nil
      persistLocked()
    }
  }

  private func persistLocked() {
    let empty = stored.registration == nil && stored.removals.isEmpty
    store.save(empty ? nil : JSON.data(stored))
  }

  private func sync() async -> PushRegistrationResult {
    guard let client else { return .notAvailable }
    let subject = client.pushSubject()
    switch subject.consent {
    case .denied: return .trackingConsentDenied
    case .pending: return .trackingConsentPending
    case .granted: break
    }
    guard subject.enabled, let appId = environment.app.bundleId else { return .notAvailable }
    let moved = lock.sync { stored.registration.map { $0.installationId != subject.installationId } ?? false }
    if moved { retire("logout") }
    guard await drain() else { return .failed }
    let (waiting, current) = lock.sync { (parked ? nil : token, isCurrentLocked(subject)) }
    guard let value = waiting else { return .unregistered }
    if current { return .registered }

    let enrollment: Enrollment
    switch await enroll(subject, appId: appId, client: client) {
    case let .success(minted): enrollment = minted
    case let .failure(failure): return failure.result
    }
    let answer = await post("v1/channels/push/devices", [
      "enrollmentToken": .string(enrollment.token),
      "token": .string(value),
      "tokenType": "apns",
      "installationId": .string(subject.installationId),
    ])
    guard case let .ok(body) = answer else { return failed(answer) }
    struct Registered: Decodable { var registrationHandle: String }
    guard let registered = JSON.decode(Registered.self, from: body) else { return failed(.retry(after: nil)) }
    lock.sync {
      stored.registration = Registration(
        handle: registered.registrationHandle, token: value, installationId: subject.installationId,
        externalId: enrollment.externalId, environment: pushEnvironment
      )
      attempt = 0
      nextAttemptAt = nil
      persistLocked()
    }
    return .registered
  }

  private struct Failure: Error { var result: PushRegistrationResult }

  private func enroll(
    _ subject: PushSubject, appId: String, client: AirCohort
  ) async -> Result<Enrollment, Failure> {
    let refusedId = lock.sync { unproven }
    var proof: String?
    if let externalId = subject.externalId, externalId != refusedId {
      if let known = subject.identityToken { proof = known } else { proof = await client.freshIdentityToken(externalId) }
      if proof == nil { lock.sync { unproven = externalId } }
    }
    var retried = false
    while true {
      var body: [String: JSONValue] = [
        "channel": "push",
        "installationId": .string(subject.installationId),
        "scope": [
          "appId": .string(appId), "platform": "ios", "environment": .string(pushEnvironment.rawValue),
        ],
      ]
      if let externalId = subject.externalId, let proof {
        body["externalId"] = .string(externalId)
        body["identityToken"] = .string(proof)
      }
      let answer = await post("v1/client/push/enroll", body, withClientKey: true)
      switch answer {
      case let .ok(data):
        struct Minted: Decodable { var enrollmentToken: String }
        guard let minted = JSON.decode(Minted.self, from: data) else {
          return .failure(Failure(result: failed(.retry(after: nil))))
        }
        return .success(Enrollment(token: minted.enrollmentToken, externalId: proof == nil ? nil : subject.externalId))
      case .identityRefused:
        guard let externalId = subject.externalId, proof != nil else {
          return .failure(Failure(result: failed(.refused)))
        }
        // One fresh token, then the installation subject.
        client.forgetIdentityToken(externalId)
        if retried { proof = nil } else { proof = await client.freshIdentityToken(externalId) }
        retried = true
        if proof == nil { lock.sync { unproven = externalId } }
      case .refused, .retry:
        return .failure(Failure(result: failed(answer)))
      }
    }
  }

  /// Posts the waiting removals. Returns false while the server has not answered one.
  private func drain() async -> Bool {
    while let removal = lock.sync({ stored.removals.first }) {
      let answer = await post("v1/channels/push/registrations/remove", [
        "registrationHandle": .string(removal.handle), "reason": .string(removal.reason),
      ])
      if case .retry = answer {
        _ = failed(answer)
        return false
      }
      lock.sync {
        stored.removals.removeAll { $0.handle == removal.handle }
        persistLocked()
      }
    }
    return true
  }

  private func failed(_ answer: Answer) -> PushRegistrationResult {
    lock.sync {
      guard case let .retry(retryAfter) = answer else {
        refused = true
        return .notAvailable
      }
      let delay = Backoff.delay(attempt: attempt, retryAfter: retryAfter, random: environment.random)
      attempt += 1
      nextAttemptAt = environment.now().addingTimeInterval(delay)
      return .failed
    }
  }

  private func post(_ path: String, _ body: [String: JSONValue], withClientKey: Bool = false) async -> Answer {
    var request = URLRequest(url: configuration.endpoint.appendingPathComponent(path))
    request.httpMethod = "POST"
    request.httpBody = JSON.data(body)
    request.setValue("application/json", forHTTPHeaderField: "Content-Type")
    if withClientKey {
      request.setValue("Bearer \(configuration.clientKey)", forHTTPHeaderField: "Authorization")
      if let appId = environment.app.bundleId { request.setValue(appId, forHTTPHeaderField: "X-AirCohort-App-Id") }
    }
    guard let response = try? await environment.transport.send(request) else { return .retry(after: nil) }
    switch SendOutcome.classify(
      status: response.status, body: response.body, headers: response.headers, now: environment.now()
    ) {
    case .success: return .ok(response.body)
    case .identityToken: return .identityRefused
    case .drop, .pause, .split: return .refused
    case let .retry(retryAfter):
      let permanent = (402 ..< 500).contains(response.status) && response.status != 408 && response.status != 429
      return permanent ? .refused : .retry(after: retryAfter)
    }
  }
}

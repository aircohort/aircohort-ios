import CryptoKit
import Foundation

/// AirCohort client SDK for iOS.
///
/// Capture calls are synchronous and thread-safe; they record under a lock and return.
/// Network work runs on Swift concurrency tasks.
public final class AirCohort: @unchecked Sendable {
  public static let sdkVersion = "0.1.0"

  private static let sharedLock = Lock()
  nonisolated(unsafe) private static var sharedInstance: AirCohort?

  /// The instance created by `initialize`, if any.
  public static var shared: AirCohort? { sharedLock.sync { sharedInstance } }

  /// Creates the shared instance once. Later calls return the first instance.
  @discardableResult
  public static func initialize(_ configuration: Configuration) -> AirCohort {
    sharedLock.sync {
      if let existing = sharedInstance { return existing }
      let client = AirCohort(configuration: configuration, environment: .live())
      sharedInstance = client
      return client
    }
  }

  /// Push registration. See `AirCohortPush`.
  public var push: AirCohortPush { AirCohortPush(client: self) }

  let configuration: Configuration
  let environment: Environment
  let logger: SDKLogger
  private let lock = Lock()
  private var state: State
  private let store: KeyValueStore
  private let queueFile: FileQueue
  private let keyAccepted: Bool
  let registrar: PushRegistrar
  private var flushTask: Task<Void, Never>?
  private var timerTask: Task<Void, Never>?
  private var extensions: [ExtensionContext] = []
  private var lifecycle: AnyObject?

  struct SessionState: Codable, Equatable {
    var id: String
    var startedAt: Date
    var lastActivity: Date
    var recordCount: Int
  }

  struct Diagnostics: Equatable {
    var droppedQueueFull = 0
    var droppedExpired = 0
    /// Local counters; the wire diagnostics object names only the two counters above.
    var droppedInvalid = 0
    var droppedOversize = 0
    var extensionErrors = 0
  }

  private struct State {
    var consent: TrackingConsent
    var installationId: String
    var externalId: String?
    var linkProven = false
    var tokens: [String: String] = [:]
    var sequence = 0
    var globals: [String: JSONValue] = [:]
    var session: SessionState?
    var staleSession: SessionState?
    var backgroundedAt: Date?
    /// Disk-backed queue, used while consent is `granted`.
    var queue: [QueueItem] = []
    /// Memory-only buffer, used while consent is `pending`.
    var buffer: [QueueItem] = []
    var diagnostics = Diagnostics()
    var attempt = 0
    var nextAttemptAt: Date?
    var pausedUntil: Date?
    var splitLimit = Limits.batchRecords
    var tokenAttempts: [String: Int] = [:]
    var remoteDisabled = false
    var sessionTimeout = Limits.mobileSessionTimeout
    var flushInterval: TimeInterval
  }

  private enum Effect {
    case hook(ExtensionHook, [String: JSONValue])
    case flush
  }

  private enum Keys {
    static let consent = "consent"
    static let installationId = "installationId"
    static let sequence = "sequence"
    static let externalId = "externalId"
    static let linkProven = "linkProven"
    static let globals = "globals"
    static let session = "session"
  }

  init(configuration: Configuration, environment: Environment) {
    self.configuration = configuration
    self.environment = environment
    logger = SDKLogger(enabled: configuration.debugLogging)
    let namespace = SHA256.hash(data: Data(configuration.clientKey.utf8))
      .prefix(8).map { String(format: "%02x", $0) }.joined()
    store = KeyValueStore(defaults: environment.defaults.value, namespace: namespace)
    queueFile = FileQueue(directory: environment.storageDirectory.appendingPathComponent(namespace, isDirectory: true))
    keyAccepted = configuration.clientKey.hasPrefix("ak_pub_")
    registrar = PushRegistrar(
      configuration: configuration, environment: environment, store: environment.pushStore(namespace), logger: logger
    )

    let consent = TrackingConsent(rawValue: store.string(Keys.consent) ?? "")
      ?? configuration.trackingConsent ?? .granted
    state = State(consent: consent, installationId: Self.newId(), flushInterval: max(1, configuration.flushInterval))

    if !keyAccepted {
      logger.error("AirCohort refuses a key that is not a public client key (ak_pub_). Nothing is sent.")
    }
    switch consent {
    case .denied:
      queueFile.purge()
      store.removeAll(except: [Keys.consent])
    case .granted, .pending:
      if let id = store.string(Keys.installationId) { state.installationId = id }
      state.sequence = store.integer(Keys.sequence)
      state.externalId = store.string(Keys.externalId)
      state.linkProven = store.integer(Keys.linkProven) == 1
      if let data = store.data(Keys.globals), let globals = JSON.decode([String: JSONValue].self, from: data) {
        state.globals = globals
      }
      if let data = store.data(Keys.session) { state.staleSession = JSON.decode(SessionState.self, from: data) }
      // Records consented earlier stay on disk and in memory; only `granted` sends or writes them.
      state.queue = queueFile.load()
      if consent == .granted { persistIdentityLocked() }
    }

    registrar.client = self
    if consent == .denied { registrar.trackingDenied() }

    if environment.automaticFlush {
      startTimer()
      lifecycle = LifecycleObserver.install(client: self)
      if configuration.automaticScreenViews { AutomaticScreenViews.install(client: self) }
    }
  }

  deinit {
    timerTask?.cancel()
  }

  // MARK: - Public call surface

  /// Records an event. Names starting with `ac_` are reserved and refused.
  public func track(_ name: String, properties: [String: JSONValue] = [:]) {
    guard (1 ... Limits.eventNameUnits).contains(name.utf16.count) else { return logger.debug("track refused: invalid name") }
    guard !name.hasPrefix("ac_") else { return logger.debug("track refused: reserved name \(name)") }
    record { state in
      var merged = state.globals
      merged.merge(properties) { _, new in new }
      return ["kind": "event", "name": .string(name), "properties": .object(merged)]
    }
  }

  /// Records a screen view (`ac_screen_view` with `screen.name`).
  public func screen(_ name: String, properties: [String: JSONValue] = [:]) {
    let screenName = String(name.prefix(120))
    guard !screenName.isEmpty else { return }
    record(hook: (.screenView, ["name": .string(screenName)])) { state in
      var merged = state.globals
      merged.merge(properties) { _, new in new }
      return [
        "kind": "event", "name": "ac_screen_view",
        "screen": ["name": .string(screenName)],
        "properties": .object(merged),
      ]
    }
  }

  /// Links this installation to an external ID. Pass an identity token from your backend to prove it;
  /// without one the link is proven only by an earlier server-key link, otherwise it is quarantined.
  public func identify(_ externalId: String, identityToken: String? = nil) {
    guard (1 ... 320).contains(externalId.count) else { return logger.debug("identify refused: invalid external ID") }
    let (consent, changed) = lock.sync { (state.consent, state.externalId != externalId) }
    guard consent != .denied else { return logger.debug("identify ignored: tracking consent denied") }
    startFlush()
    if changed { dispatch([.hook(.identityChange, ["identified": true])]) }
    let effects: [Effect] = lock.sync {
      var effects: [Effect] = []
      let proofAdded = identityToken != nil && !state.linkProven
      if let identityToken { state.tokens[externalId] = identityToken }
      guard changed || proofAdded else { return effects }
      state.externalId = externalId
      state.linkProven = identityToken != nil
      state.tokenAttempts[externalId] = 0
      persistIdentityLocked()
      // The server takes the installation from the batch and refuses unknown record fields.
      captureLocked(["kind": "identity_link"], effects: &effects)
      return effects
    }
    if changed { clearExtensionStores() }
    dispatch(effects)
    registrar.identified(proofGiven: identityToken != nil)
  }

  /// Sends queued records, removes the push registration, and starts a new installation.
  public func reset() {
    dispatch([.hook(.identityChange, ["identified": false])])
    let effects: [Effect] = lock.sync {
      var effects: [Effect] = []
      if let session = state.session { endSessionLocked(session, effects: &effects) }
      state.installationId = Self.newId()
      state.externalId = nil
      state.linkProven = false
      // Queued records of the earlier external ID still send with its token.
      pruneTokensLocked()
      state.tokenAttempts = [:]
      state.globals = [:]
      state.sequence = 0
      state.session = nil
      state.staleSession = nil
      persistIdentityLocked()
      return effects
    }
    clearExtensionStores()
    dispatch(effects)
    registrar.reset()
    startFlush()
  }

  /// Applies a profile operation to the current subject.
  /// For `unset`, prefer `unsetProfile(_:)`; it sends `{name: true}` for each name.
  public func setProfile(_ properties: [String: JSONValue], operation: ProfileOperation = .set) {
    guard !properties.isEmpty else { return }
    record { _ in
      ["kind": "profile", "profileOperation": .string(operation.rawValue), "properties": .object(properties)]
    }
  }

  /// Removes profile properties (`unset`).
  public func unsetProfile(_ names: [String]) {
    setProfile(Dictionary(names.map { ($0, JSONValue.bool(true)) }, uniquingKeysWith: { first, _ in first }), operation: .unset)
  }

  /// Adds properties to every later event until `reset()`. A `.null` value removes that global property.
  public func setGlobalProperties(_ properties: [String: JSONValue]) {
    lock.sync {
      guard state.consent != .denied else { return }
      for (key, value) in properties {
        if value == .null { state.globals[key] = nil } else { state.globals[key] = value }
      }
      if state.consent == .granted { store.set(JSON.data(state.globals), Keys.globals) }
    }
  }

  /// The current tracking consent.
  public var trackingConsent: TrackingConsent { lock.sync { state.consent } }

  /// Sets tracking consent. `granted` and `denied` persist; `pending` keeps everything in memory.
  public func setTrackingConsent(_ consent: TrackingConsent) {
    let changed: Bool = lock.sync {
      guard state.consent != consent else { return false }
      state.consent = consent
      switch consent {
      case .granted:
        store.set(TrackingConsent.granted.rawValue, Keys.consent)
        let moved = state.buffer
        state.buffer = []
        state.queue.append(contentsOf: moved)
        queueFile.append(moved)
        enforceQueueCapLocked()
        persistIdentityLocked()
      case .pending:
        // The queue stays as it is: prepareBatch sends nothing while pending, and an in-flight
        // batch that completes must remove only its own records from the file.
        store.set(nil, Keys.consent)
      case .denied:
        queueFile.purge()
        store.removeAll(except: [])
        store.set(TrackingConsent.denied.rawValue, Keys.consent)
        state.queue = []
        state.buffer = []
        state.installationId = Self.newId()
        state.externalId = nil
        state.linkProven = false
        state.tokens = [:]
        state.globals = [:]
        state.sequence = 0
        state.session = nil
        state.staleSession = nil
        state.backgroundedAt = nil
      }
      return true
    }
    guard changed else { return }
    if consent == .denied {
      clearExtensionStores()
      registrar.trackingDenied()
    }
    dispatch([.hook(.consentChange, ["trackingConsent": .string(consent.rawValue)])])
    if consent == .granted { startFlush() }
  }

  /// The installation ID, for example to send to your backend for a server-key identity link.
  /// Nil while tracking consent is `denied`.
  public var installationId: String? {
    lock.sync { state.consent == .denied ? nil : state.installationId }
  }

  /// Sends queued records now, within backoff and pause rules.
  public func flush() async {
    await startFlush().value
  }

  /// Registers an extension.
  public func use(_ extension: any AirCohortExtension) throws {
    let name = `extension`.name
    guard name.range(of: "^[a-z][a-z0-9]{1,30}$", options: .regularExpression) != nil else {
      throw ExtensionError.invalidName
    }
    let context: ExtensionContext = try lock.sync {
      guard !extensions.contains(where: { $0.name == name }) else { throw ExtensionError.alreadyRegistered }
      let context = ExtensionContext(name: name, client: self)
      extensions.append(context)
      return context
    }
    do {
      try `extension`.setup(context)
    } catch {
      lock.sync { state.diagnostics.diagnosticsAddExtensionError() }
    }
  }

  // MARK: - Lifecycle

  func applicationDidEnterBackground() {
    lock.sync { state.backgroundedAt = environment.now() }
    startFlush()
  }

  func applicationWillEnterForeground() {
    let effects: [Effect] = lock.sync {
      var effects: [Effect] = []
      if let backgroundedAt = state.backgroundedAt, let session = state.session,
        environment.now().timeIntervalSince(backgroundedAt) >= state.sessionTimeout
      {
        endSessionLocked(session, effects: &effects)
      }
      state.backgroundedAt = nil
      effects.append(.hook(.foreground, [:]))
      return effects
    }
    dispatch(effects)
  }

  // MARK: - Capture

  private func record(
    hook: (ExtensionHook, [String: JSONValue])? = nil,
    _ build: (State) -> [String: JSONValue]
  ) {
    let effects: [Effect] = lock.sync {
      var effects: [Effect] = []
      guard state.consent != .denied else { return effects }
      if captureLocked(build(state), effects: &effects), let hook { effects.append(.hook(hook.0, hook.1)) }
      return effects
    }
    dispatch(effects)
  }

  @discardableResult
  private func captureLocked(_ fields: [String: JSONValue], effects: inout [Effect]) -> Bool {
    guard keyAccepted, state.consent != .denied, !state.remoteDisabled else { return false }
    let now = environment.now()
    if configuration.captureSessions { ensureSessionLocked(now: now, effects: &effects) }
    var fields = fields
    if let session = state.session { fields["sessionId"] = .string(session.id) }
    guard enqueueLocked(fields, occurredAt: now, effects: &effects) else { return false }
    if var session = state.session {
      session.lastActivity = now
      session.recordCount += 1
      state.session = session
      persistSessionLocked()
    }
    return true
  }

  private func ensureSessionLocked(now: Date, effects: inout [Effect]) {
    if let stale = state.staleSession {
      state.staleSession = nil
      endSessionLocked(stale, effects: &effects)
    }
    if let session = state.session, let backgroundedAt = state.backgroundedAt,
      now.timeIntervalSince(backgroundedAt) >= state.sessionTimeout
    {
      endSessionLocked(session, effects: &effects)
    }
    guard state.session == nil else { return }
    let session = SessionState(id: Self.newId(), startedAt: now, lastActivity: now, recordCount: 1)
    if state.backgroundedAt != nil { state.backgroundedAt = now }
    enqueueLocked(
      ["kind": "event", "name": "ac_session_start", "sessionId": .string(session.id)],
      occurredAt: now, effects: &effects
    )
    state.session = session
    persistSessionLocked()
    effects.append(.hook(.sessionStart, ["sessionId": .string(session.id)]))
  }

  /// `ac_session_end` takes `occurredAt` = last activity, so a session closed by termination
  /// is reported at the next start with its true end time.
  private func endSessionLocked(_ session: SessionState, effects: inout [Effect]) {
    let durationMs = max(0, Int((session.lastActivity.timeIntervalSince(session.startedAt) * 1000).rounded()))
    enqueueLocked(
      [
        "kind": "event", "name": "ac_session_end", "sessionId": .string(session.id),
        "properties": ["durationMs": .int(durationMs), "recordCount": .int(session.recordCount)],
      ],
      occurredAt: session.lastActivity, effects: &effects
    )
    if state.session?.id == session.id { state.session = nil }
    persistSessionLocked()
    effects.append(.hook(.sessionEnd, ["sessionId": .string(session.id), "durationMs": .int(durationMs)]))
  }

  @discardableResult
  private func enqueueLocked(_ fields: [String: JSONValue], occurredAt: Date, effects: inout [Effect]) -> Bool {
    var record = fields
    record["eventId"] = .string(Self.newId())
    record["occurredAt"] = .string(Timestamp.string(occurredAt))
    state.sequence += 1
    record["sequence"] = .int(state.sequence)
    let item = QueueItem(
      record: record, installationId: state.installationId, externalId: state.externalId,
      capturedAt: occurredAt.timeIntervalSince1970
    )
    guard item.bytes <= Limits.recordBytes else {
      state.diagnostics.droppedOversize += 1
      logger.debug("record dropped: over 8 KiB")
      return false
    }
    switch state.consent {
    case .granted:
      state.queue.append(item)
      queueFile.append([item])
      enforceQueueCapLocked()
      store.set(state.sequence, Keys.sequence)
      if environment.automaticFlush, state.queue.count >= Limits.flushAtRecords { effects.append(.flush) }
    case .pending:
      state.buffer.append(item)
      if state.buffer.count > Limits.pendingRecords {
        state.buffer.removeFirst()
        state.diagnostics.droppedQueueFull += 1
      }
    case .denied:
      return false
    }
    effects.append(.hook(.record, record))
    return true
  }

  /// Over the cap, drops the oldest records down to 90% of it. The headroom keeps the full-file
  /// rewrite to about one per 100 enqueues at the cap instead of one per enqueue on the caller's thread.
  private func enforceQueueCapLocked() {
    var total = state.queue.reduce(0) { $0 + $1.bytes }
    guard state.queue.count > Limits.queueRecords || total > Limits.queueBytes else { return }
    let recordTarget = Limits.queueRecords * 9 / 10
    let byteTarget = Limits.queueBytes * 9 / 10
    var dropped = 0
    while dropped < state.queue.count, state.queue.count - dropped > recordTarget || total > byteTarget {
      total -= state.queue[dropped].bytes
      dropped += 1
    }
    state.queue.removeFirst(dropped)
    state.diagnostics.droppedQueueFull += dropped
    queueFile.replaceAll(state.queue)
  }

  private func persistIdentityLocked() {
    guard state.consent == .granted else { return }
    store.set(state.installationId, Keys.installationId)
    store.set(state.sequence, Keys.sequence)
    store.set(state.externalId, Keys.externalId)
    store.set(state.linkProven ? 1 : nil, Keys.linkProven)
    store.set(state.globals.isEmpty ? nil : JSON.data(state.globals), Keys.globals)
    persistSessionLocked()
  }

  private func persistSessionLocked() {
    guard state.consent == .granted else { return }
    store.set(state.session.flatMap { JSON.data($0) }, Keys.session)
  }

  // MARK: - Flush

  struct Batch {
    var request: URLRequest
    var eventIds: Set<String>
    var externalId: String?
    var diagnostics: (queueFull: Int, expired: Int)
  }

  @discardableResult
  private func startFlush() -> Task<Void, Never> {
    lock.sync {
      if let flushTask { return flushTask }
      let task = Task { [weak self] in
        guard let self else { return }
        await self.runFlush()
        self.lock.sync { self.flushTask = nil }
      }
      flushTask = task
      return task
    }
  }

  private func runFlush() async {
    await sendBatches()
    await registrar.runPending()
  }

  private func sendBatches() async {
    while let batch = prepareBatch() {
      let response = try? await environment.transport.send(batch.request)
      let outcome = response.map {
        SendOutcome.classify(status: $0.status, body: $0.body, headers: $0.headers, now: environment.now())
      } ?? .retry(retryAfter: nil)
      logger.debug("batch outcome: \(outcome) (\(batch.eventIds.count) records)")
      guard await handle(outcome, batch: batch, response: response) else { return }
    }
  }

  func prepareBatch() -> Batch? {
    lock.sync {
      guard keyAccepted, state.consent == .granted, !state.remoteDisabled else { return nil }
      let now = environment.now()
      if let pausedUntil = state.pausedUntil, now < pausedUntil { return nil }
      if let nextAttemptAt = state.nextAttemptAt, now < nextAttemptAt { return nil }
      dropExpiredLocked(now: now)
      guard let first = state.queue.first else { return nil }

      let externalId = first.externalId
      var body: [String: JSONValue] = [
        "version": 1,
        "sentAt": .string(Timestamp.string(now)),
        "installationId": .string(first.installationId),
        "context": ContextBuilder.context(environment: environment),
        "diagnostics": [
          "droppedQueueFull": .int(state.diagnostics.droppedQueueFull),
          "droppedExpired": .int(state.diagnostics.droppedExpired),
        ],
        "records": [],
      ]
      if let externalId {
        body["externalId"] = .string(externalId)
        if let token = state.tokens[externalId] { body["identityToken"] = .string(token) }
      }
      let envelopeBytes = JSON.data(body)?.count ?? 0
      let limit = min(Limits.batchRecords, state.splitLimit)
      var items: [QueueItem] = []
      var bytes = envelopeBytes
      for item in state.queue {
        guard item.installationId == first.installationId, item.externalId == externalId, items.count < limit else { break }
        let added = item.bytes + (items.isEmpty ? 0 : 1)
        guard bytes + added <= Limits.bodyBytes || items.isEmpty else { break }
        bytes += added
        items.append(item)
      }
      var data: Data
      repeat {
        body["records"] = .array(items.map { .object($0.record) })
        data = JSON.data(body) ?? Data()
        if data.count > Limits.bodyBytes, items.count > 1 { items.removeLast() } else { break }
      } while true

      var request = URLRequest(url: configuration.endpoint.appendingPathComponent("v1/client/batches"))
      request.httpMethod = "POST"
      request.httpBody = data
      request.setValue("Bearer \(configuration.clientKey)", forHTTPHeaderField: "Authorization")
      request.setValue("application/json", forHTTPHeaderField: "Content-Type")
      if let appId = environment.app.bundleId { request.setValue(appId, forHTTPHeaderField: "X-AirCohort-App-Id") }
      return Batch(
        request: request,
        eventIds: Set(items.compactMap(\.eventId)),
        externalId: externalId,
        diagnostics: (state.diagnostics.droppedQueueFull, state.diagnostics.droppedExpired)
      )
    }
  }

  private func dropExpiredLocked(now: Date) {
    let cutoff = now.timeIntervalSince1970 - Limits.recordMaxAge
    let before = state.queue.count
    state.queue.removeAll { $0.capturedAt < cutoff }
    let dropped = before - state.queue.count
    guard dropped > 0 else { return }
    state.diagnostics.droppedExpired += dropped
    queueFile.replaceAll(state.queue)
  }

  private func removeLocked(_ eventIds: Set<String>) {
    state.queue.removeAll { $0.eventId.map(eventIds.contains) ?? false }
    queueFile.replaceAll(state.queue)
    pruneTokensLocked()
  }

  /// Keeps a token while it is the current identity's or any queued record names its external ID.
  private func pruneTokensLocked() {
    let referenced = Set((state.queue + state.buffer).compactMap(\.externalId))
    state.tokens = state.tokens.filter { $0.key == state.externalId || referenced.contains($0.key) }
  }

  /// Returns true when the flush loop continues with the next batch.
  private func handle(_ outcome: SendOutcome, batch: Batch, response: HTTPResponse?) async -> Bool {
    switch outcome {
    case .success:
      let ext: [String: JSONValue] = lock.sync {
        removeLocked(batch.eventIds)
        state.attempt = 0
        state.nextAttemptAt = nil
        state.pausedUntil = nil
        state.splitLimit = Limits.batchRecords
        if let externalId = batch.externalId { state.tokenAttempts[externalId] = 0 }
        state.diagnostics.droppedQueueFull = max(0, state.diagnostics.droppedQueueFull - batch.diagnostics.queueFull)
        state.diagnostics.droppedExpired = max(0, state.diagnostics.droppedExpired - batch.diagnostics.expired)
        let body = response.flatMap { JSON.decode([String: JSONValue].self, from: $0.body) } ?? [:]
        if case let .object(config)? = body["config"] { applyConfigLocked(config) }
        if case let .object(ext)? = body["ext"] { return ext }
        return [:]
      }
      deliverExtensionResponses(ext)
      return true
    case let .retry(retryAfter):
      let delay: TimeInterval = lock.sync {
        let delay = Backoff.delay(attempt: state.attempt, retryAfter: retryAfter, random: environment.random)
        state.attempt += 1
        state.nextAttemptAt = environment.now().addingTimeInterval(delay)
        return delay
      }
      scheduleWake(after: delay)
      return false
    case .split:
      lock.sync {
        if batch.eventIds.count <= 1 {
          removeLocked(batch.eventIds)
          state.diagnostics.droppedInvalid += batch.eventIds.count
        } else {
          state.splitLimit = max(1, batch.eventIds.count / 2)
        }
      }
      return true
    case .drop:
      lock.sync {
        removeLocked(batch.eventIds)
        state.diagnostics.droppedInvalid += batch.eventIds.count
      }
      return true
    case .pause:
      lock.sync { state.pausedUntil = environment.now().addingTimeInterval(Limits.pauseInterval) }
      scheduleWake(after: Limits.pauseInterval)
      return false
    case .identityToken:
      guard let externalId = batch.externalId else {
        lock.sync { state.pausedUntil = environment.now().addingTimeInterval(Limits.pauseInterval) }
        return false
      }
      let attempts: Int = lock.sync {
        state.tokens[externalId] = nil
        state.tokenAttempts[externalId, default: 0] += 1
        return state.tokenAttempts[externalId] ?? 0
      }
      var token: String?
      if attempts <= Limits.identityTokenAttempts, let provider = configuration.identityTokenProvider {
        token = await provider(externalId)
      }
      lock.sync {
        if let token, !token.isEmpty {
          state.tokens[externalId] = token
        } else {
          stripExternalIdLocked(externalId)
        }
      }
      return true
    }
  }

  /// No token: resend without `externalId`. Identity links need the external ID, so they are dropped.
  private func stripExternalIdLocked(_ externalId: String) {
    state.queue.removeAll { $0.externalId == externalId && $0.kind == "identity_link" }
    for index in state.queue.indices where state.queue[index].externalId == externalId {
      state.queue[index].externalId = nil
    }
    state.tokenAttempts[externalId] = 0
    queueFile.replaceAll(state.queue)
    pruneTokensLocked()
  }

  private func applyConfigLocked(_ config: [String: JSONValue]) {
    if case let .bool(disabled)? = config["disabled"] { state.remoteDisabled = disabled }
    if let minutes = config["sessionTimeoutMinutes"].flatMap(Self.number) {
      state.sessionTimeout = min(120, max(1, minutes)) * 60
    }
    if let milliseconds = config["flushIntervalMs"].flatMap(Self.number), milliseconds > 0 {
      state.flushInterval = max(1, milliseconds / 1000)
    }
  }

  private static func number(_ value: JSONValue) -> Double? {
    switch value {
    case let .int(value): return Double(value)
    case let .number(value): return value
    default: return nil
    }
  }

  private func scheduleWake(after delay: TimeInterval) {
    guard environment.automaticFlush else { return }
    Task { [weak self] in
      try? await Task.sleep(nanoseconds: UInt64(max(0, delay) * 1_000_000_000))
      self?.startFlush()
    }
  }

  private func startTimer() {
    timerTask = Task { [weak self] in
      while !Task.isCancelled {
        let interval = self?.lock.sync { self?.state.flushInterval } ?? 5
        try? await Task.sleep(nanoseconds: UInt64(interval * 1_000_000_000))
        guard let self, !Task.isCancelled else { return }
        self.startFlush()
      }
    }
  }

  // MARK: - Push

  func pushSubject() -> PushSubject {
    lock.sync {
      PushSubject(
        consent: state.consent,
        enabled: keyAccepted && !state.remoteDisabled,
        installationId: state.installationId,
        externalId: state.externalId,
        identityToken: state.externalId.flatMap { state.tokens[$0] }
      )
    }
  }

  /// Asks the app for a new identity token and keeps it while the identity stays the same.
  func freshIdentityToken(_ externalId: String) async -> String? {
    guard let token = await configuration.identityTokenProvider?(externalId), !token.isEmpty else { return nil }
    lock.sync {
      guard state.externalId == externalId else { return }
      state.tokens[externalId] = token
    }
    return token
  }

  func forgetIdentityToken(_ externalId: String) {
    lock.sync { state.tokens[externalId] = nil }
  }

  // MARK: - Extensions

  private func dispatch(_ effects: [Effect]) {
    guard !effects.isEmpty else { return }
    let (granted, contexts) = lock.sync { (state.consent == .granted, extensions) }
    for effect in effects {
      switch effect {
      case .flush:
        startFlush()
      case let .hook(hook, payload):
        guard granted else { continue }
        for context in contexts {
          let failures = context.emit(hook, payload)
          if failures > 0 { lock.sync { state.diagnostics.extensionErrors += failures } }
        }
      }
    }
  }

  private func deliverExtensionResponses(_ ext: [String: JSONValue]) {
    guard !ext.isEmpty else { return }
    let (granted, contexts) = lock.sync { (state.consent == .granted, extensions) }
    guard granted else { return }
    for context in contexts {
      guard let payload = ext[context.name] else { continue }
      let failures = context.deliverResponse(payload)
      if failures > 0 { lock.sync { state.diagnostics.extensionErrors += failures } }
    }
  }

  private func clearExtensionStores() {
    store.removeAll(withPrefix: "ext.")
  }

  func extensionState(clientAppId: String? = nil) -> ExtensionState {
    lock.sync {
      ExtensionState(
        installationId: state.consent == .denied ? nil : state.installationId,
        identified: state.externalId != nil,
        trackingConsent: state.consent,
        sessionId: state.session?.id,
        clientAppId: clientAppId
      )
    }
  }

  func extensionTrack(_ name: String, properties: [String: JSONValue]) {
    record { _ in ["kind": "event", "name": .string(name), "properties": .object(properties)] }
  }

  func extensionStoreKey(_ extensionName: String, _ key: String) -> String? {
    lock.sync {
      guard state.consent == .granted else { return nil }
      let subject = state.externalId.map { "x:\($0)" } ?? "i:\(state.installationId)"
      let digest = SHA256.hash(data: Data(subject.utf8)).prefix(8).map { String(format: "%02x", $0) }.joined()
      return "ext.\(extensionName).\(digest).\(key)"
    }
  }

  var keyValueStore: KeyValueStore { store }

  // MARK: - Test inspection

  var diagnostics: Diagnostics { lock.sync { state.diagnostics } }
  var queuedRecords: [QueueItem] { lock.sync { state.consent == .pending ? state.buffer : state.queue } }
  var nextAttemptAt: Date? { lock.sync { state.nextAttemptAt } }
  var pausedUntil: Date? { lock.sync { state.pausedUntil } }
  var currentSessionId: String? { lock.sync { state.session?.id } }
  var queueRewriteCount: Int { lock.sync { queueFile.rewriteCount } }

  static func newId() -> String { UUID().uuidString.lowercased() }
}

extension AirCohort.Diagnostics {
  mutating func diagnosticsAddExtensionError() { extensionErrors += 1 }
}

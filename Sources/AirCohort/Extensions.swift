import Foundation

/// Extension hooks. `pageView` is web only.
public enum ExtensionHook: String, Sendable, CaseIterable {
  case record, sessionStart, sessionEnd, identityChange, consentChange, screenView, foreground
}

public enum ExtensionError: Error, Equatable {
  /// The name does not match `^[a-z][a-z0-9]{1,30}$`.
  case invalidName
  case alreadyRegistered
  /// The event name is outside `ac_ext_<name>_*`.
  case eventNameNotAllowed
  /// Extension requests need the client session route and the extension registry; not available yet.
  case notAvailable
}

/// State visible to an extension. Never carries the external ID, identity token, client key, or client session.
public struct ExtensionState: Sendable, Equatable {
  public var installationId: String?
  public var identified: Bool
  public var trackingConsent: TrackingConsent
  public var sessionId: String?
  /// The registry ID of the client app. Nil until the API reports it.
  public var clientAppId: String?
}

public protocol AirCohortExtension: Sendable {
  var name: String { get }
  var version: String { get }
  func setup(_ context: ExtensionContext) throws
}

public typealias ExtensionHookHandler = @Sendable (_ payload: [String: JSONValue]) throws -> Void

/// The core's interface for one extension. Handler errors are caught and counted; they never stop the core.
public final class ExtensionContext: @unchecked Sendable {
  public let name: String
  private weak var client: AirCohort?
  private let lock = Lock()
  private var handlers: [ExtensionHook: [ExtensionHookHandler]] = [:]
  private var responseHandlers: [ExtensionHookHandler] = []

  init(name: String, client: AirCohort) {
    self.name = name
    self.client = client
  }

  /// Hooks receive read-only copies, and nothing while tracking consent is not `granted`.
  public func on(_ hook: ExtensionHook, _ handler: @escaping ExtensionHookHandler) {
    lock.sync { handlers[hook, default: []].append(handler) }
  }

  /// Receives `ext.<name>` from batch responses.
  public func onResponse(_ handler: @escaping ExtensionHookHandler) {
    lock.sync { responseHandlers.append(handler) }
  }

  public func state() -> ExtensionState {
    client?.extensionState() ?? ExtensionState(installationId: nil, identified: false, trackingConsent: .denied)
  }

  /// Tracks `ac_ext_<name>_*` events only. The records join the core queue.
  public func track(_ eventName: String, properties: [String: JSONValue] = [:]) throws {
    let prefix = "ac_ext_\(name)_"
    guard eventName.hasPrefix(prefix), eventName.count > prefix.count,
      eventName.utf16.count <= Limits.eventNameUnits
    else {
      throw ExtensionError.eventNameNotAllowed
    }
    client?.extensionTrack(eventName, properties: properties)
  }

  /// Calls a registered extension route with the client session credential.
  /// Fails closed until the client session route and the extension registry are available.
  public func request(_ path: String, body: JSONValue) async throws -> JSONValue {
    throw ExtensionError.notAvailable
  }

  /// Key-value area namespaced by client key, subject, and extension.
  /// Cleared on `reset()` and on a subject change, after `identityChange` handlers return.
  /// Reads return nil and writes do nothing while tracking consent is not `granted`.
  public var store: ExtensionStore { ExtensionStore(context: self) }

  func storeKey(_ key: String) -> String? { client?.extensionStoreKey(name, key) }
  var keyValueStore: KeyValueStore? { client?.keyValueStore }

  func emit(_ hook: ExtensionHook, _ payload: [String: JSONValue]) -> Int {
    let list = lock.sync { handlers[hook] ?? [] }
    return run(list, payload)
  }

  func deliverResponse(_ payload: JSONValue) -> Int {
    let list = lock.sync { responseHandlers }
    if case let .object(object) = payload { return run(list, object) }
    return run(list, ["value": payload])
  }

  private func run(_ list: [ExtensionHookHandler], _ payload: [String: JSONValue]) -> Int {
    var failures = 0
    for handler in list {
      do { try handler(payload) } catch { failures += 1 }
    }
    return failures
  }
}

public struct ExtensionStore: Sendable {
  let context: ExtensionContext

  public func get(_ key: String) -> JSONValue? {
    guard let full = context.storeKey(key), let data = context.keyValueStore?.data(full) else { return nil }
    return JSON.decode(JSONValue.self, from: data)
  }

  public func set(_ key: String, _ value: JSONValue?) {
    guard let full = context.storeKey(key), let store = context.keyValueStore else { return }
    store.set(value.flatMap { JSON.data($0) }, full)
  }
}

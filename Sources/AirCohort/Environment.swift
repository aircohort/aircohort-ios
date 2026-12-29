import Foundation
import os

struct HTTPResponse: Sendable {
  var status: Int
  var headers: [String: String]
  var body: Data
}

protocol HTTPTransport: Sendable {
  func send(_ request: URLRequest) async throws -> HTTPResponse
}

struct URLSessionTransport: HTTPTransport {
  let session: URLSession

  init() {
    let configuration = URLSessionConfiguration.ephemeral
    configuration.httpCookieStorage = nil
    configuration.urlCache = nil
    configuration.timeoutIntervalForRequest = 30
    session = URLSession(configuration: configuration)
  }

  func send(_ request: URLRequest) async throws -> HTTPResponse {
    let (data, response) = try await session.data(for: request)
    guard let http = response as? HTTPURLResponse else { throw URLError(.badServerResponse) }
    var headers: [String: String] = [:]
    for (key, value) in http.allHeaderFields {
      if let key = key as? String, let value = value as? String { headers[key.lowercased()] = value }
    }
    return HTTPResponse(status: http.statusCode, headers: headers, body: data)
  }
}

/// Thread-safe wrapper; `UserDefaults` is documented thread-safe.
final class KeyValueStore: @unchecked Sendable {
  private let defaults: UserDefaults
  private let prefix: String

  init(defaults: UserDefaults, namespace: String) {
    self.defaults = defaults
    prefix = "aircohort.\(namespace)."
  }

  func string(_ key: String) -> String? { defaults.string(forKey: prefix + key) }
  func integer(_ key: String) -> Int { defaults.integer(forKey: prefix + key) }
  func data(_ key: String) -> Data? { defaults.data(forKey: prefix + key) }
  func set(_ value: Any?, _ key: String) {
    if let value { defaults.set(value, forKey: prefix + key) } else { defaults.removeObject(forKey: prefix + key) }
  }

  func removeAll(except kept: Set<String> = []) {
    for key in defaults.dictionaryRepresentation().keys where key.hasPrefix(prefix) {
      if !kept.contains(String(key.dropFirst(prefix.count))) { defaults.removeObject(forKey: key) }
    }
  }

  func removeAll(withPrefix sub: String) {
    for key in defaults.dictionaryRepresentation().keys where key.hasPrefix(prefix + sub) {
      defaults.removeObject(forKey: key)
    }
  }
}

struct AppInfo: Sendable {
  var bundleId: String?
  var version: String?
  var build: String?

  static func current(_ bundle: Bundle = .main) -> AppInfo {
    AppInfo(
      bundleId: bundle.bundleIdentifier,
      version: bundle.object(forInfoDictionaryKey: "CFBundleShortVersionString") as? String,
      build: bundle.object(forInfoDictionaryKey: "CFBundleVersion") as? String
    )
  }
}

struct DeviceInfo: Sendable {
  var osName: String
  var osVersion: String
  var type: String
  var model: String

  static func current() -> DeviceInfo {
    let version = ProcessInfo.processInfo.operatingSystemVersion
    var osVersion = "\(version.majorVersion).\(version.minorVersion)"
    if version.patchVersion > 0 { osVersion += ".\(version.patchVersion)" }
    let model = ProcessInfo.processInfo.environment["SIMULATOR_MODEL_IDENTIFIER"] ?? machine()
    #if os(iOS)
      let isPad = model.hasPrefix("iPad")
      return DeviceInfo(osName: isPad ? "iPadOS" : "iOS", osVersion: osVersion, type: isPad ? "tablet" : "mobile", model: model)
    #elseif os(tvOS)
      return DeviceInfo(osName: "tvOS", osVersion: osVersion, type: "tv", model: model)
    #elseif os(macOS)
      return DeviceInfo(osName: "macOS", osVersion: osVersion, type: "desktop", model: model)
    #else
      return DeviceInfo(osName: "unknown", osVersion: osVersion, type: "unknown", model: model)
    #endif
  }

  private static func machine() -> String {
    var info = utsname()
    uname(&info)
    return withUnsafeBytes(of: &info.machine) { buffer in
      String(decoding: buffer.prefix(while: { $0 != 0 }), as: UTF8.self)
    }
  }
}

struct Environment: Sendable {
  var now: @Sendable () -> Date
  /// Returns a uniformly distributed value in the range; used for full jitter.
  var random: @Sendable (ClosedRange<Double>) -> Double
  var transport: any HTTPTransport
  var defaults: UserDefaults.Box
  var storageDirectory: URL
  var app: AppInfo
  var device: DeviceInfo
  var locale: Locale
  var timeZone: TimeZone
  /// Timers, count-triggered flushes, and app lifecycle observers. Tests turn this off.
  var automaticFlush: Bool
  var pushEnvironment: PushEnvironment
  /// Makes the registration store of one client key namespace.
  var pushStore: @Sendable (String) -> any PushStore

  static func live() -> Environment {
    let base = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask).first
      ?? FileManager.default.temporaryDirectory
    return Environment(
      now: { Date() },
      random: { Double.random(in: $0) },
      transport: URLSessionTransport(),
      defaults: UserDefaults.Box(.standard),
      storageDirectory: base.appendingPathComponent("AirCohort", isDirectory: true),
      app: .current(),
      device: .current(),
      locale: .current,
      timeZone: .current,
      automaticFlush: true,
      pushEnvironment: .current(),
      pushStore: { KeychainPushStore(service: "aircohort.\($0)") }
    )
  }
}

extension UserDefaults {
  /// `UserDefaults` is thread-safe; the box states that to the compiler.
  struct Box: @unchecked Sendable {
    let value: UserDefaults
    init(_ value: UserDefaults) { self.value = value }
  }
}

struct SDKLogger: Sendable {
  let enabled: Bool
  private static let logger = Logger(subsystem: "AirCohort", category: "sdk")

  /// Pass names and outcome codes only, never property values or identifiers.
  func debug(_ message: String) {
    guard enabled else { return }
    Self.logger.debug("\(message, privacy: .public)")
  }

  func error(_ message: String) {
    Self.logger.error("\(message, privacy: .public)")
  }
}

final class Lock: @unchecked Sendable {
  private let lock = NSLock()
  func sync<T>(_ body: () throws -> T) rethrows -> T {
    lock.lock()
    defer { lock.unlock() }
    return try body()
  }
}

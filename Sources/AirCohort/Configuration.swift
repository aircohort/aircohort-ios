import Foundation

/// The end user's permission for analytics capture. It is not messaging consent.
public enum TrackingConsent: String, Sendable, Codable, CaseIterable {
  /// Capture, store in the file queue, and send.
  case granted
  /// Capture up to 100 records in memory. Store and send nothing.
  case pending
  /// Capture nothing. Store only the opt-out flag. Send nothing.
  case denied
}

/// Profile operations.
public enum ProfileOperation: String, Sendable, CaseIterable {
  case set
  case setOnce = "set_once"
  case unset
  case increment
  case append
  case union
  case remove
}

/// Result of a push registration call.
public enum PushRegistrationResult: Sendable, Equatable {
  /// The server accepted the token.
  case registered
  /// The installation has no push registration.
  case unregistered
  /// The server refused this app. Check the client key, the bundle ID, the environment, and the push
  /// connection. The SDK tries again at the next call and at the next launch.
  case notAvailable
  /// Tracking consent is `denied`. The SDK registers the token when consent is granted.
  case trackingConsentDenied
  /// Tracking consent is `pending`. The SDK registers the token when consent is granted.
  case trackingConsentPending
  /// The network or the server failed. The SDK tries again.
  case failed
}

/// Returns a fresh identity token for the external ID, or nil when the app has none.
public typealias IdentityTokenProvider = @Sendable (_ externalId: String) async -> String?

public struct Configuration: Sendable {
  /// A public client key (`ak_pub_…`). Any other key type is refused and nothing is sent.
  public var clientKey: String
  /// API origin, for example `https://api.example.com`. The SDK posts to `/v1/client/batches`.
  public var endpoint: URL
  /// Default tracking consent. A consent the app set earlier with `setTrackingConsent` wins.
  /// Without either, the default is `granted`.
  public var trackingConsent: TrackingConsent?
  /// Asked for a new token when the API answers `identity_token_*` (at most 3 times).
  public var identityTokenProvider: IdentityTokenProvider?
  /// Opt-in automatic screen views from UIKit `viewDidAppear`. Explicit `screen` calls are the default.
  public var automaticScreenViews: Bool
  /// Automatic `ac_session_start` and `ac_session_end` records.
  public var captureSessions: Bool
  /// Periodic flush interval in seconds.
  public var flushInterval: TimeInterval
  /// Logs record names and outcomes, never property values.
  public var debugLogging: Bool
  /// The APNs environment. Nil reads it from the build: sandbox for simulator and development builds.
  public var pushEnvironment: PushEnvironment?

  public init(
    clientKey: String,
    endpoint: URL,
    trackingConsent: TrackingConsent? = nil,
    identityTokenProvider: IdentityTokenProvider? = nil,
    automaticScreenViews: Bool = false,
    captureSessions: Bool = true,
    flushInterval: TimeInterval = 5,
    debugLogging: Bool = false,
    pushEnvironment: PushEnvironment? = nil
  ) {
    self.clientKey = clientKey
    self.endpoint = endpoint
    self.trackingConsent = trackingConsent
    self.identityTokenProvider = identityTokenProvider
    self.automaticScreenViews = automaticScreenViews
    self.captureSessions = captureSessions
    self.flushInterval = flushInterval
    self.debugLogging = debugLogging
    self.pushEnvironment = pushEnvironment
  }
}

/// Runtime limits.
enum Limits {
  static let recordBytes = 8 * 1024
  /// Server record `name` limit (`clientRecordSchema`): 1–120 JavaScript characters, UTF-16 units.
  static let eventNameUnits = 120
  static let bodyBytes = 60 * 1024
  static let batchRecords = 100
  static let flushAtRecords = 20
  static let queueRecords = 1_000
  static let queueBytes = 1024 * 1024
  static let pendingRecords = 100
  static let recordMaxAge: TimeInterval = 7 * 24 * 3600
  static let backoffBase: TimeInterval = 1
  static let backoffCap: TimeInterval = 300
  static let pauseInterval: TimeInterval = 3600
  static let identityTokenAttempts = 3
  static let mobileSessionTimeout: TimeInterval = 5 * 60
}

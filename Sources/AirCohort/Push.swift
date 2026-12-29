import Foundation

/// Push registration.
///
/// The SDK sends nothing when the token and the identity did not change. It registers again when
/// `identify` changes the proven external ID, and tries again after a failure.
public struct AirCohortPush: Sendable {
  private weak var client: AirCohort?

  init(client: AirCohort) {
    self.client = client
  }

  /// Registers the APNs device token from `application(_:didRegisterForRemoteNotificationsWithDeviceToken:)`.
  /// Call `registerForRemoteNotifications()` at each launch, so that the SDK learns a new token.
  public func register(deviceToken: Data) async -> PushRegistrationResult {
    guard let client else { return .notAvailable }
    return await client.registrar.register(deviceToken.map { String(format: "%02x", $0) }.joined())
  }

  /// Removes this installation's push registration and forgets the token.
  /// It works in every tracking consent state.
  public func unregister() async -> PushRegistrationResult {
    guard let client else { return .notAvailable }
    return await client.registrar.unregister()
  }
}

/// The APNs environment of a device token. A push connection serves one environment.
public enum PushEnvironment: String, Sendable, Codable {
  case sandbox
  case production

  /// Simulator and development builds get sandbox tokens. TestFlight and App Store builds get production tokens.
  static func current(_ bundle: Bundle = .main) -> PushEnvironment {
    #if targetEnvironment(simulator)
      return .sandbox
    #else
      guard let url = bundle.url(forResource: "embedded", withExtension: "mobileprovision"),
        let profile = try? Data(contentsOf: url)
      else { return .production }
      return ofProfile(profile)
    #endif
  }

  /// A provisioning profile is a signed container around one XML property list.
  static func ofProfile(_ profile: Data) -> PushEnvironment {
    guard let start = profile.range(of: Data("<plist".utf8)),
      let end = profile.range(of: Data("</plist>".utf8), in: start.lowerBound ..< profile.endIndex),
      let plist = try? PropertyListSerialization.propertyList(
        from: profile.subdata(in: start.lowerBound ..< end.upperBound), format: nil
      ) as? [String: Any],
      let entitlements = plist["Entitlements"] as? [String: Any]
    else { return .production }
    return entitlements["aps-environment"] as? String == "development" ? .sandbox : .production
  }
}

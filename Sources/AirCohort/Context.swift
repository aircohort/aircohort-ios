import Foundation

enum ContextBuilder {
  /// The closed context object, mobile fields only.
  /// Every field obeys the strict server context schema: one invalid value answers 400 for the
  /// whole batch, and the SDK drops 400 batches. A value that cannot be made valid is omitted.
  static func context(environment: Environment) -> JSONValue {
    var app: [String: JSONValue] = [:]
    if let version = text(environment.app.version, max: 40) { app["version"] = .string(version) }
    if let build = text(environment.app.build, max: 40) { app["build"] = .string(build) }
    if let id = text(environment.app.bundleId, max: 255) { app["id"] = .string(id) }
    var os: [String: JSONValue] = ["name": .string(text(environment.device.osName, max: 40) ?? "unknown")]
    if let version = text(environment.device.osVersion, max: 40) { os["version"] = .string(version) }
    var device: [String: JSONValue] = ["type": .string(environment.device.type), "manufacturer": "Apple"]
    if let model = text(environment.device.model, max: 80) { device["model"] = .string(model) }
    var context: [String: JSONValue] = [
      "sdk": ["name": "ios", "version": .string(AirCohort.sdkVersion)],
      "os": .object(os),
      "device": .object(device),
    ]
    if !app.isEmpty { context["app"] = .object(app) }
    if let locale = locale(environment.locale) { context["locale"] = .string(locale) }
    if let timezone = timezone(environment.timeZone) { context["timezone"] = .string(timezone) }
    return .object(context)
  }

  /// Trims whitespace; nil when empty. Truncates to `max` UTF-16 units (the server counts
  /// JavaScript string length) without splitting a character.
  static func text(_ value: String?, max: Int) -> String? {
    guard let trimmed = value?.trimmingCharacters(in: .whitespacesAndNewlines), !trimmed.isEmpty else { return nil }
    guard trimmed.utf16.count > max else { return trimmed }
    var result = ""
    var units = 0
    for character in trimmed {
      let width = character.utf16.count
      guard units + width <= max else { break }
      result.append(character)
      units += width
    }
    return result.isEmpty ? nil : result
  }

  /// BCP 47 tag from the locale identifier, for example `en_GB` → `en-GB`.
  /// Drops `@` keywords and `.` encodings, keeps leading subtags that match the server pattern
  /// `^[A-Z]{2,3}(-[A-Z0-9]{1,8})*$` within 35 characters, and returns nil when none match.
  static func locale(_ locale: Locale) -> String? {
    var base = Substring(locale.identifier)
    if let cut = base.firstIndex(where: { $0 == "@" || $0 == "." }) { base = base[..<cut] }
    let subtags = base.split(whereSeparator: { $0 == "_" || $0 == "-" })
    guard let language = subtags.first, (2 ... 3).contains(language.count), language.allSatisfy(\.isASCIILetter) else {
      return nil
    }
    var tag = String(language)
    for subtag in subtags.dropFirst() {
      guard (1 ... 8).contains(subtag.count), subtag.allSatisfy(\.isASCIIAlphanumeric), tag.count + 1 + subtag.count <= 35 else { break }
      tag += "-" + subtag
    }
    return tag
  }

  /// IANA name within 64 characters matching `^[\w+\-/]+$`; nil otherwise.
  static func timezone(_ timeZone: TimeZone) -> String? {
    let name = timeZone.identifier
    guard (1 ... 64).contains(name.utf16.count), name.allSatisfy({ $0.isASCIIAlphanumeric || "_+-/".contains($0) }) else {
      return nil
    }
    return name
  }
}

private extension Character {
  var isASCIIAlphanumeric: Bool { isASCII && (isLetter || isNumber) }
  var isASCIILetter: Bool { isASCII && isLetter }
}

enum Timestamp {
  nonisolated(unsafe) private static let formatter: ISO8601DateFormatter = {
    let formatter = ISO8601DateFormatter()
    formatter.formatOptions = [.withInternetDateTime, .withFractionalSeconds]
    formatter.timeZone = TimeZone(identifier: "UTC")
    return formatter
  }()

  /// `ISO8601DateFormatter` is thread-safe.
  static func string(_ date: Date) -> String { formatter.string(from: date) }
}

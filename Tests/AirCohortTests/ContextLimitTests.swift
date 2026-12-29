import Foundation
import Testing

@testable import AirCohort

/// Mirrors the strict server context schema (`ingestionContextInputSchema`): text is 1…max UTF-16 units.
private func valid(_ value: JSONValue?, max: Int, pattern: String? = nil) -> Bool {
  guard let value else { return true }
  guard case let .string(text) = value, (1 ... max).contains(text.utf16.count) else { return false }
  guard let pattern else { return true }
  return text.range(of: pattern, options: [.regularExpression, .caseInsensitive]) != nil
}

private func contextIsValid(_ context: [String: JSONValue]) -> Bool {
  let app = context.object("app") ?? [:]
  let os = context.object("os") ?? [:]
  let device = context.object("device") ?? [:]
  let sdk = context.object("sdk") ?? [:]
  return valid(sdk["name"], max: 40) && valid(sdk["version"], max: 40)
    && valid(app["version"], max: 40) && valid(app["build"], max: 40) && valid(app["id"], max: 255)
    && valid(os["name"], max: 40) && valid(os["version"], max: 40)
    && valid(device["model"], max: 80) && valid(device["manufacturer"], max: 80)
    && valid(context["locale"], max: 35, pattern: "^[A-Z]{2,3}(-[A-Z0-9]{1,8})*$")
    && valid(context["timezone"], max: 64, pattern: "^[A-Za-z0-9_+\\-/]+$")
}

@Suite struct ContextLimitTests {
  // A single out-of-range context value makes the server answer 400 for every batch, which drops them.
  @Test func outOfRangePlatformValuesAreClampedOrOmitted() throws {
    var environment = Harness().environment()
    environment.app = AppInfo(bundleId: "com.example.app", version: String(repeating: "9", count: 50), build: "")
    environment.device = DeviceInfo(osName: "iOS", osVersion: "18.1", type: "mobile", model: String(repeating: "M", count: 90))
    environment.locale = Locale(identifier: "de_DE.UTF-8")
    let context = try #require({ () -> [String: JSONValue]? in
      if case let .object(object) = ContextBuilder.context(environment: environment) { return object }
      return nil
    }())
    #expect(contextIsValid(context))
    #expect(context.object("app")?.string("version")?.utf16.count == 40)
    #expect(context.object("app")?["build"] == nil)
    #expect(context.object("device")?.string("model")?.utf16.count == 80)
  }

  @Test func truncationCountsUTF16AndKeepsWholeCharacters() {
    #expect(ContextBuilder.text(String(repeating: "😀", count: 30), max: 40) == String(repeating: "😀", count: 20))
    #expect(ContextBuilder.text("", max: 40) == nil)
    #expect(ContextBuilder.text("  ", max: 40) == nil)
  }

  @Test(arguments: ["en_GB", "pt_BR", "ja_JP@calendar=japanese", "zh_Hans_CN", "en_US_POSIX", "es_419", "de_DE.UTF-8", "", "en-u-ca-gregory"])
  func localeIsValidOrAbsent(identifier: String) {
    let tag = ContextBuilder.locale(Locale(identifier: identifier))
    #expect(valid(tag.map(JSONValue.string), max: 35, pattern: "^[A-Z]{2,3}(-[A-Z0-9]{1,8})*$"))
  }

  @Test func defaultContextStaysValid() throws {
    let environment = Harness().environment()
    guard case let .object(context) = ContextBuilder.context(environment: environment) else { Issue.record(); return }
    #expect(contextIsValid(context))
    #expect(context.string("locale") == "en-GB")
    #expect(context.string("timezone") == "Europe/London")
  }
}

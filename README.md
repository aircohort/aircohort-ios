# AirCohort iOS SDK

Swift package `AirCohort`. iOS 15+; macOS 12+ for the core. No third-party dependencies.
iOS 15 is also the minimum of the Firebase iOS SDK 13 and the Flutter 3.50 app template; React Native 0.88 needs 15.1 (checked 2026-12-28).
Guide: [iOS SDK](https://docs.aircohort.com/developers/sdk-ios).

## Install

Add the package with Swift Package Manager.

```swift
dependencies: [
  .package(url: "https://github.com/aircohort/aircohort-ios.git", from: "0.1.0"),
],
targets: [
  .target(name: "App", dependencies: [.product(name: "AirCohort", package: "aircohort-ios")]),
]
```

In Xcode, use File > Add Package Dependencies, enter `https://github.com/aircohort/aircohort-ios`, and select the `AirCohort` product.

## Initialize

Call `initialize` once, early in `application(_:didFinishLaunchingWithOptions:)` or the SwiftUI `App` initializer.

```swift
import AirCohort

let aircohort = AirCohort.initialize(Configuration(
  clientKey: "ak_pub_…",                       // public client key of an iOS client app
  endpoint: URL(string: "https://api.example.com")!,
  trackingConsent: .pending,                   // optional; default .granted
  identityTokenProvider: { externalId in await Backend.identityToken(for: externalId) }
))
```

- Use only an `ak_pub_` client key. The SDK refuses any other key and sends nothing. Never put a server key in an app.
- Register the app's bundle identifier as an allowed app ID of the client app. The SDK sends it as `X-AirCohort-App-Id`.
- `AirCohort.shared` returns the instance after `initialize`.

| Option | Default | Effect |
|---|---|---|
| `trackingConsent` | `.granted` | Default consent. A choice set earlier with `setTrackingConsent` wins. |
| `identityTokenProvider` | nil | Asked for a new token when the API rejects a token; at most 3 times. |
| `automaticScreenViews` | `false` | Records `ac_screen_view` from UIKit `viewDidAppear`. |
| `captureSessions` | `true` | Records `ac_session_start` and `ac_session_end`. |
| `flushInterval` | 5 s | Periodic flush. |
| `debugLogging` | `false` | Logs names and outcomes, never property values. |
| `pushEnvironment` | from the build | `.sandbox` or `.production`. See [Push](#push). |

## Calls

```swift
aircohort.track("added_to_cart", properties: ["sku": "A1", "price": 12.5])
aircohort.screen("Checkout")

aircohort.identify("cust-42", identityToken: tokenFromYourBackend)
aircohort.reset()                              // on logout

aircohort.setProfile(["name": "Ada"])                          // set
aircohort.setProfile(["firstSeen": "2026-12-06"], operation: .setOnce)
aircohort.setProfile(["visits": 1], operation: .increment)
aircohort.setProfile(["tags": ["beta"]], operation: .union)    // also .append, .remove
aircohort.unsetProfile(["nickname"])

aircohort.setGlobalProperties(["plan": "pro"]) // .null removes a key
aircohort.setTrackingConsent(.granted)         // .pending, .denied

await aircohort.flush()
try aircohort.use(MyExtension())
```

- `track` refuses names that start with `ac_`. Those names are reserved.
- `identify` with an identity token proves the external ID. Your backend signs the token (HS256 JWS, `aud` `aircohort`, lifetime ≤ 24 hours).
- Without a token, `identify` is proven only when your backend sent an identity link with its server key. Send `aircohort.installationId` to your backend for that link.
- Unproven links go to quarantine. Records then stay on the installation.
- The batch route `POST /v1/client/batches` accepts event records, profile records (`setProfile`) and identity links (`identify`). An identity link needs a valid identity token; without one the row is quarantined with `identity_unproven`. Your backend can link the installation with a server key instead. A profile record with `email` or `phone` needs a proven external ID; without one the row is rejected with `identity_required`. A refused row never blocks the other rows of the same batch. The SDK removes refused rows.
- `email` and `phone` profile properties need a proven external ID. Consent, suppression, reachability, and identity properties are not writable.
- `reset()` flushes, removes the push registration, ends the session, clears global properties and extension stores, and creates a new installation ID.

## Runtime behavior

| Area | Behavior |
|---|---|
| Queue | File in Application Support, excluded from backup. Survives termination. Cap 1,000 records or 1 MiB; the oldest records drop first. Records older than 7 days drop. |
| Batches | ≤ 100 records, body ≤ 60 KiB, record ≤ 8 KiB. Flush at 20 records, every 5 s, on app background, and before `identify` and `reset`. |
| Retry | Network, 408, 429, 5xx: backoff 1 s × 2ⁿ with full jitter, cap 5 min; `Retry-After` wins when larger. 413: half batch. 400: drop. 401 or 403: pause for 1 hour. A retry keeps the event IDs. |
| Sessions | 5 minutes in background ends the session. A session ended by termination reports at the next start. |
| Consent | `pending`: ≤ 100 records in memory, nothing stored or sent. `denied`: queue purged, only the opt-out flag and the push registration handle stored, nothing sent except a push removal. |
| Context | SDK, app version, build and bundle ID, OS, device type, model and manufacturer, locale, timezone. No geography is added: the server drops any the client sends. |

## Push

Before you start, connect an APNs provider for this app in AirCohort. The bundle ID and the environment of the push connection must match the build.

Ask for the notification permission in your app, then call `registerForRemoteNotifications()` at each launch. Give the device token to the SDK:

```swift
func application(_ application: UIApplication, didRegisterForRemoteNotificationsWithDeviceToken deviceToken: Data) {
  Task { _ = await AirCohort.shared?.push.register(deviceToken: deviceToken) }
}
```

| Result | Meaning |
|---|---|
| `.registered` | The server accepted the token. |
| `.unregistered` | The installation has no push registration. |
| `.notAvailable` | The server refused this app. Check the client key, the bundle ID, the environment, and the push connection. The SDK tries again at the next call and at the next launch. |
| `.trackingConsentDenied`, `.trackingConsentPending` | Tracking consent is not `.granted`. The SDK registers the token when consent is granted. |
| `.failed` | The network or the server failed. The SDK tries again. |

- The SDK sends nothing when the token and the identity did not change.
- With a valid identity token, the SDK binds the device to the external ID; otherwise to the installation. `identify` registers the device again when that changes.
- `reset()` removes the registration at the server. The SDK keeps the token in memory and registers it again at the next `identify` or `push.register`.
- `push.unregister()` removes the registration and forgets the token. Call it when the user turns push off in your app.
- The registration handle is in the keychain of this device. A removal that could not reach the server is stored there and sent later. `denied` keeps the handle, because only the handle can remove the registration, and deletes the device token and the IDs. When the user grants consent again, `push.register` replaces the registration.
- `pushEnvironment` in `Configuration` overrides the environment. By default, simulator and development builds use `.sandbox`; TestFlight and App Store builds use `.production`.

For delivery receipts, add a Notification Service Extension target.
Copy the extension code from the [Push guide](https://docs.aircohort.com/developers/push) into it.
The APNs payload sets `mutable-content: 1`; the extension reports `received` and `displayed`, and the app's tap handler reports `clicked`.

## Extensions

An extension conforms to `AirCohortExtension` and receives an `ExtensionContext`:
hooks (`record`, `sessionStart`, `sessionEnd`, `identityChange`, `consentChange`, `screenView`, `foreground`), `state()`, `track` for `ac_ext_<name>_*` names, a namespaced `store`, and `onResponse`.
Hooks receive nothing while consent is not `granted`. `request` fails with `.notAvailable` in this version.

## Develop

```sh
swift build
swift test
xcodebuild build -scheme AirCohort -destination 'generic/platform=iOS Simulator'
```

With only the Command Line Tools installed, Swift Testing needs explicit search paths:

```sh
F=/Library/Developer/CommandLineTools/Library/Developer/Frameworks
L=/Library/Developer/CommandLineTools/Library/Developer/usr/lib
swift test -Xswiftc -F$F -Xlinker -F$F -Xlinker -rpath -Xlinker $F -Xlinker -rpath -Xlinker $L
```

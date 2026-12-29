import Foundation

#if canImport(UIKit) && !os(watchOS)
  import ObjectiveC
  import UIKit

  /// Flushes on app background and ends the session after the background timeout.
  final class LifecycleObserver: @unchecked Sendable {
    private var tokens: [NSObjectProtocol] = []

    static func install(client: AirCohort) -> AnyObject {
      let observer = LifecycleObserver()
      let center = NotificationCenter.default
      // Raw names avoid main-actor-isolated UIApplication statics in nonisolated code.
      observer.tokens.append(center.addObserver(
        forName: Notification.Name("UIApplicationDidEnterBackgroundNotification"), object: nil, queue: .main
      ) { [weak client] _ in
        guard let client else { return }
        MainActor.assumeIsolated {
          let box = BackgroundTaskBox()
          box.id = UIApplication.shared.beginBackgroundTask(withName: "AirCohort.flush") {
            MainActor.assumeIsolated {
              UIApplication.shared.endBackgroundTask(box.id)
              box.id = .invalid
            }
          }
          client.applicationDidEnterBackground()
          Task { @MainActor in
            await client.flush()
            if box.id != .invalid {
              UIApplication.shared.endBackgroundTask(box.id)
              box.id = .invalid
            }
          }
        }
      })
      observer.tokens.append(center.addObserver(
        forName: Notification.Name("UIApplicationWillEnterForegroundNotification"), object: nil, queue: .main
      ) { [weak client] _ in
        client?.applicationWillEnterForeground()
      })
      return observer
    }

    deinit {
      for token in tokens { NotificationCenter.default.removeObserver(token) }
    }
  }

  @MainActor private final class BackgroundTaskBox {
    var id: UIBackgroundTaskIdentifier = .invalid
  }

  /// Opt-in automatic screen views from `UIViewController.viewDidAppear(_:)`.
  enum AutomaticScreenViews {
    static func install(client: AirCohort) {
      Task { @MainActor [weak client] in
        guard let client else { return }
        Swizzler.install { [weak client] name in client?.screen(name) }
      }
    }

    @MainActor private enum Swizzler {
      static var installed = false
      static var handler: (@MainActor (String) -> Void)?

      static func install(_ handler: @escaping @MainActor (String) -> Void) {
        Self.handler = handler
        guard !installed else { return }
        installed = true
        let selector = #selector(UIViewController.viewDidAppear(_:))
        guard let method = class_getInstanceMethod(UIViewController.self, selector) else { return }
        typealias Original = @convention(c) (UIViewController, Selector, Bool) -> Void
        let original = unsafeBitCast(method_getImplementation(method), to: Original.self)
        let replacement: @convention(block) (UIViewController, Bool) -> Void = { controller, animated in
          original(controller, selector, animated)
          MainActor.assumeIsolated { Swizzler.report(controller) }
        }
        method_setImplementation(method, imp_implementationWithBlock(replacement))
      }

      static func report(_ controller: UIViewController) {
        // Containers and system controllers are not screens.
        if controller is UINavigationController || controller is UITabBarController
          || controller is UISplitViewController || controller is UIPageViewController
        {
          return
        }
        let name = String(describing: type(of: controller))
        guard !name.hasPrefix("UI"), !name.hasPrefix("_") else { return }
        handler?(name)
      }
    }
  }
#else
  enum LifecycleObserver {
    static func install(client: AirCohort) -> AnyObject? { nil }
  }

  enum AutomaticScreenViews {
    static func install(client: AirCohort) {}
  }
#endif

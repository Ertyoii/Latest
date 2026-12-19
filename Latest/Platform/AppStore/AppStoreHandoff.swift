// Copyright © 2026 Max Langer and ertyoii. Licensed under GPL-3.0; see LICENSE.md.

import AppKit
import ApplicationServices
import CoreServices
import Observation

extension AppStoreUpdateButton {
  init?(entry: AppStoreEntry, updateTitle: String = NSLocalizedString("UpdateAction", comment: ""))
  {
    self.init(
      name: entry.storeName, developer: entry.developerName, version: entry.versionNumber,
      updateTitle: updateTitle)
  }
}

/// Apple owns authentication, progress, cancellation and installation. A press never marks
/// the app installed. Latest's next discovery of the changed bundle replaces this notice.
@MainActor
@Observable
final class AppStoreHandoff {
  static let shared = AppStoreHandoff()

  enum Result: Sendable {
    case verified
    case accessRequired
    case running
    case manual
    case sent
    case uncertain

    var attempted: Bool { self == .sent || self == .uncertain }
  }

  struct Notice {
    let app: App.Bundle
    let version: String
    let pageURL: URL
    let result: Result?

    var message: String {
      switch result {
      case nil: String(localized: "Checking the App Store…")
      case .verified: String(localized: "Update button verified. No action taken.")
      case .accessRequired: String(localized: "Allow App Store access in Latest settings")
      case .running: String(localized: "Quit the app before updating")
      case .manual: String(localized: "Couldn’t verify the Update button")
      case .sent: String(localized: "Update requested in the App Store")
      case .uncertain: String(localized: "Check update status in the App Store")
      }
    }
  }

  private nonisolated static let storeID = "com.apple.AppStore"
  private nonisolated static let storeURL = URL(
    filePath: "/System/Applications/App Store.app", directoryHint: .isDirectory)
  private var notices = [App.Bundle.Identifier: Notice]()
  @ObservationIgnored private var inFlight: (id: UInt64, task: Task<Result, Never>)?
  @ObservationIgnored private var attempts = [UInt64: [String: Result]]()
  typealias Request = (
    App.Bundle, AppStoreEntry, AppStoreUpdateButton, AppStoreUpdateButton.Intent
  ) async -> Result
  private let request: Request

  init(request: @escaping Request = AppStoreHandoff.requestUpdate) {
    self.request = request
  }

  func notice(for app: App.Bundle, version: String?) -> Notice? {
    guard let notice = notices[app.identifier], notice.version == version,
      notice.app.matchesMetadata(of: app)
    else { return nil }
    return notice
  }

  // Use the SDK keys' string values so this also builds with earlier Xcode 27 SDKs.
  // Older macOS versions only support a system-wide grant, which we never request.
  nonisolated static func accessOptions(prompt: Bool) -> [String: Any]? {
    guard #available(macOS 27.3, *) else { return nil }
    return [
      "AXTrustedCheckOptionTargetBundleIdentifier": storeID,
      "AXTrustedCheckOptionPrompt": prompt,
    ]
  }

  nonisolated static var hasAccess: Bool {
    guard let options = accessOptions(prompt: false) else { return false }
    return AXIsProcessTrustedWithOptions(options as CFDictionary)
  }

  static func requestAccess() {
    guard let options = accessOptions(prompt: true) else { return }
    _ = AXIsProcessTrustedWithOptions(options as CFDictionary)
  }

  static func backgroundConfiguration() -> NSWorkspace.OpenConfiguration {
    let configuration = NSWorkspace.OpenConfiguration()
    configuration.activates = false
    configuration.allowsRunningApplicationSubstitution = false
    configuration.addsToRecentItems = false
    configuration.promptsUserIfNeeded = false
    return configuration
  }

  func start(app: App.Bundle, entry: AppStoreEntry, intent: AppStoreUpdateButton.Intent) async {
    let id = entry.appStoreIdentifier
    guard !Task.isCancelled, inFlight?.id != id, app.source == .appStore,
      AppStoreUpdateChecker.lookupBundleIdentifiers(for: app.bundleIdentifier).contains(
        entry.bundleIdentifier)
    else { return }
    func show(_ result: Result?) {
      notices[app.identifier] = Notice(
        app: app, version: entry.versionNumber, pageURL: entry.pageURL, result: result)
    }
    if let inFlight {
      // Never race two navigations in the same App Store window.
      inFlight.task.cancel()
      show(.manual)
      return
    }
    if let previous = attempts[id]?[entry.versionNumber] {
      show(previous)
      return
    }
    guard ProcessInfo.processInfo.isOperatingSystemAtLeast(entry.minimumOSVersion),
      app.version.comparisonForUpdate(
        to: Version(versionNumber: entry.versionNumber, buildNumber: nil)) == .older,
      let button = AppStoreUpdateButton(entry: entry)
    else {
      show(.manual)
      return
    }
    show(nil)
    let task = Task { await request(app, entry, button, intent) }
    inFlight = (id, task)
    // Even a brief switch away from Latest invalidates the pending press.
    let observer = NotificationCenter.default.addObserver(
      forName: NSApplication.didResignActiveNotification, object: NSApp, queue: nil
    ) { _ in task.cancel() }
    defer {
      NotificationCenter.default.removeObserver(observer)
      inFlight = nil
    }
    let result = await withTaskCancellationHandler {
      await task.value
    } onCancel: {
      task.cancel()
    }
    if result.attempted {
      // AX can time out after the App Store has already accepted the press.
      attempts[id, default: [:]][entry.versionNumber] = result
    }
    show(result)
  }

  private static func requestUpdate(
    app: App.Bundle, entry: AppStoreEntry, button: AppStoreUpdateButton,
    intent: AppStoreUpdateButton.Intent
  ) async -> Result {
    guard hasAccess else { return .accessRequired }
    guard
      NSRunningApplication.runningApplications(withBundleIdentifier: app.bundleIdentifier).isEmpty
    else { return .running }
    let id = entry.appStoreIdentifier
    guard NSApp.isActive, mayProceed, await isEligible(app: app, id: id),
      await canNavigateStore(), NSApp.isActive, mayProceed
    else { return .manual }
    let deadline = ContinuousClock.now + .seconds(6)
    guard
      let store = try? await NSWorkspace.shared.open(
        [entry.pageURL], withApplicationAt: storeURL, configuration: backgroundConfiguration()),
      store.bundleIdentifier == storeID, store.bundleURL?.path == storeURL.path,
      !store.isTerminated, !store.isActive, !store.isHidden, NSApp.isActive, mayProceed
    else { return .manual }
    guard
      let outcome = await button.perform(
        intent, pid: store.processIdentifier, until: deadline,
        isAllowed: { mayProceed && !store.isActive && !store.isHidden && !store.isTerminated },
        validateInstallation: { await isEligible(app: app, id: id) })
    else { return .manual }
    switch outcome {
    case .verified: return .verified
    case .pressed(let status): return status == .success ? .sent : .uncertain
    }
  }

  private nonisolated static var mayProceed: Bool {
    !Task.isCancelled && AppStoreUpdateSettings.installer() == .assistedAppStore && hasAccess
      && NSWorkspace.shared.frontmostApplication?.processIdentifier == getpid()
  }

  /// Avoid navigating an existing window that the user has hidden, minimized or left in a dialog.
  @concurrent
  private static func canNavigateStore() async -> Bool {
    let stores = NSRunningApplication.runningApplications(withBundleIdentifier: storeID)
    guard let store = stores.first else { return true }
    guard stores.count == 1, store.bundleURL?.path == storeURL.path,
      !store.isActive, !store.isHidden, !store.isTerminated
    else { return false }
    return AppStoreElement(AXUIElementCreateApplication(store.processIdentifier)).canNavigate
  }

  @concurrent
  private static func isEligible(app: App.Bundle, id: UInt64) async -> Bool {
    guard let installed = BundleCollector.collectBundle(at: app.fileURL),
      installed.matchesMetadata(of: app),
      AppStoreReceipt.find(inContentsAt: app.fileURL.path + "/Contents") == .standard,
      let metadata = MDItemCreateWithURL(nil, app.fileURL as CFURL),
      let installedID = MDItemCopyAttribute(metadata, "kMDItemAppStoreAdamID" as CFString)
        as? NSNumber,
      installedID.uint64Value == id,
      NSRunningApplication.runningApplications(withBundleIdentifier: app.bundleIdentifier).isEmpty
    else { return false }
    let copies = NSWorkspace.shared.urlsForApplications(withBundleIdentifier: app.bundleIdentifier)
    return copies.count == 1
      && copies[0].standardizedFileURL.path == app.fileURL.standardizedFileURL.path
  }
}

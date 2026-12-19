//
//  ApplicationWorkspace.swift
//  Latest
//
//  Copyright © 2026 Max Langer. All rights reserved.
//
//  Fork contributions © 2026 ertyoii. First committed in this fork 2026-08-29.
//  Licensed under GPL-3.0; see LICENSE.md.

import AppKit
import Combine

/// Discovery runs off the main actor and only needs file URLs, not live app objects.
struct ApplicationLocations {
  let candidates: [URL]

  init(running: [URL], registered: @autoclosure () -> [URL]) {
    candidates = running.isEmpty ? registered() : running
  }

  static func lookup(_ identifier: String) -> Self {
    Self(
      running: NSRunningApplication.runningApplications(withBundleIdentifier: identifier)
        .compactMap(\.bundleURL),
      registered: NSWorkspace.shared.urlsForApplications(withBundleIdentifier: identifier))
  }

  static func observeLaunch(of identifier: String, perform: @escaping @Sendable () -> Void)
    -> AnyCancellable
  {
    NSWorkspace.shared.notificationCenter.publisher(
      for: NSWorkspace.didLaunchApplicationNotification
    )
    .sink { notification in
      let app = notification.userInfo?[NSWorkspace.applicationUserInfoKey] as? NSRunningApplication
      if app?.bundleIdentifier == identifier { perform() }
    }
  }
}

/// Narrow boundary for process-wide macOS actions initiated by app features.
/// Domain values and view models describe the intent; AppKit performs it here.
@MainActor
protocol ApplicationWorkspace: AnyObject {
  func openApplication(at url: URL)
  func revealInFinder(_ urls: [URL])
  func open(_ url: URL)
  func setDockBadge(_ label: String?)
}

@MainActor
final class MacApplicationWorkspace: ApplicationWorkspace {
  static let shared = MacApplicationWorkspace()

  private let workspace: NSWorkspace
  private let application: NSApplication

  init(
    workspace: NSWorkspace = .shared,
    application: NSApplication = .shared
  ) {
    self.workspace = workspace
    self.application = application
  }

  func openApplication(at url: URL) {
    workspace.openApplication(
      at: url,
      configuration: NSWorkspace.OpenConfiguration(),
      completionHandler: nil
    )
  }

  func revealInFinder(_ urls: [URL]) {
    workspace.activateFileViewerSelecting(urls)
  }

  func open(_ url: URL) {
    workspace.open(url)
  }

  func setDockBadge(_ label: String?) {
    application.dockTile.badgeLabel = label
  }
}

extension App.Update.Action {
  static func openApplication(named name: String) -> Self {
    .external(label: name) { app in
      Task { @MainActor in MacApplicationWorkspace.shared.openApplication(at: app.fileURL) }
    }
  }

  static func openURL(_ url: URL, label: String) -> Self {
    .external(label: label) { _ in
      Task { @MainActor in MacApplicationWorkspace.shared.open(url) }
    }
  }
}

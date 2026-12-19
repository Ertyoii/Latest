//
//  HomebrewUpdateChecker.swift
//  Latest
//
//  Created by Max Langer on 12.03.22.
//  Copyright © 2022 Max Langer. All rights reserved.
//

import Foundation

/// Handles direct vendor feeds and shared Homebrew catalog lookups.
struct HomebrewUpdateChecker: Sendable {

  private let bundle: App.Bundle
  private let repository: UpdateRepository?

  init(with bundle: App.Bundle, repository: UpdateRepository?) {
    self.bundle = bundle
    self.repository = repository
  }

  private enum DirectFeed: String {
    case obsidian = "md.obsidian"
    case delta = "com.zed-industries.delta"
    case acrobat = "com.adobe.Acrobat.Pro"
  }

  /// These vendor feeds perform their own requests. All other lookups share
  /// one Homebrew index, regardless of the number of installed applications.
  static func usesCatalog(for bundle: App.Bundle) -> Bool {
    bundle.source == .none && DirectFeed(rawValue: bundle.bundleIdentifier) == nil
  }

  func check() async throws -> App.Update {
    try Task.checkCancellation()
    switch DirectFeed(rawValue: bundle.bundleIdentifier) {
    case .acrobat:
      return try await AcrobatUpdate.check(bundle)
    case .obsidian:
      return try await ObsidianUpdate.check(bundle)
    case .delta:
      let source = AppDownloadSource.delta
      let release = try await source.release()
      try Task.checkCancellation()
      return App.Update(
        app: bundle, remoteVersion: release.version, minimumOSVersion: nil,
        source: .directDownload, date: nil,
        releaseNotes: .changelog(
          urls: [URL(string: "https://delta.dev/docs/whats-in-the-latest")!],
          versionPrefix: release.version.versionNumber, allowsLatestFallback: true,
          fallbackHTML: nil),
        updateAction: .builtIn { app in
          UpdateQueue.shared.addOperation(AppDownloadUpdateOperation(app: app, source: source))
        })
    case nil: break
    }
    guard let repository else {
      throw LatestError.updateInfoUnavailable
    }

    let match = await repository.entry(for: bundle)
    try Task.checkCancellation()
    guard let entry = match else { throw LatestError.updateInfoUnavailable }
    let version = entry.version
    let releaseNotes =
      ReleaseNotesSourceCatalog.releaseNotes(
        for: bundle,
        remoteVersion: version,
        allowNameFallback: false
      ) ?? entry.releaseNotes
    let source: App.Source
    let action: App.Update.Action
    if entry.token == "discord",
      let staged = StagedAppUpdate.available(for: bundle, vendor: .discord, version: version),
      staged.vendor.validates(staged.payload)
    {
      source = staged.source
      action = staged.action
    } else if let product = VendorPackage(rawValue: bundle.bundleIdentifier),
      entry.token == product.token, let number = version.versionNumber,
      VendorApplication.numericVersion(number, parts: 4) != nil, product.canInstall(bundle)
    {
      source = .vendorPackage
      action = product.action(version: number)
    } else if let installer = GuidedInstaller(rawValue: entry.token),
      let number = version.versionNumber, installer.supports(bundle, release: number)
    {
      source = .guidedInstaller
      action = installer.action(number: number)
    } else if let cask = StandaloneCask(rawValue: entry.token), cask.supports(bundle),
      let number = version.versionNumber,
      case .managed(let prefix, _) = cask.ownership(of: bundle)
    {
      source = .managedCask
      action = .builtIn { app in
        UpdateQueue.shared.addOperation(
          ManagedCaskUpdateOperation(app: app, cask: cask, prefix: prefix, number: number))
      }
    } else if let downloadSource = AppDownloadSource.homebrewSource(for: bundle, token: entry.token)
    {
      source = .directDownload
      let expected = StandaloneCask(rawValue: entry.token) == nil ? nil : version.versionNumber
      action = .builtIn { app in
        UpdateQueue.shared.addOperation(
          AppDownloadUpdateOperation(app: app, source: downloadSource, version: expected))
      }
    } else {
      source =
        entry.token == "discord" && StagedAppUpdate.supportsDiscord(bundle)
        ? .vendorDownload : .homebrew
      action = Self.vendorAction(for: bundle, token: entry.token)
    }
    return App.Update(
      app: bundle,
      remoteVersion: version,
      minimumOSVersion: entry.minimumOSVersion,
      source: source,
      date: nil,
      releaseNotes: releaseNotes,
      updateAction: action
    )
  }

  static func vendorAction(for bundle: App.Bundle, token: String) -> App.Update.Action {
    if token == "send-to-kindle", bundle.bundleIdentifier == "com.amazon.SendToKindle" {
      return .external(label: "Amazon") { _ in
        Task { @MainActor in
          MacApplicationWorkspace.shared.open(
            URL(string: "https://www.amazon.com/sendtokindle/mac")!)
        }
      }
    }
    return .external(label: bundle.name) { app in
      Task { @MainActor in MacApplicationWorkspace.shared.openApplication(at: app.fileURL) }
    }
  }
}

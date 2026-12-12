//
//  SparkleUpdateChecker.swift
//  Latest
//
//  Created by Max Langer on 03.10.19.
//  Copyright © 2019 Max Langer. All rights reserved.
//

import Foundation
import Sparkle

/// Sparkle owns the check on the main actor. Only immutable feed fields
/// cross to the background task for version and release-note processing.
@MainActor
final class SparkleUpdateChecker: NSObject {
  struct Release: Sendable {
    let displayVersion: String
    let build: String
    let minimumSystemVersion: String?
    let date: Date?
    let description: String?
    let releaseNotesURL: URL?
    let informationURL: URL?
  }

  private let url: URL?
  private var continuation: CheckedContinuation<Release, Error>?
  private var started = false
  private var cancelCheck: (() -> Void)?
  private var updater: SPUUpdater?

  init(feedURL: URL?) {
    self.url = feedURL
  }

  @concurrent
  static func check(_ app: App.Bundle) async throws -> App.Update {
    try Task.checkCancellation()
    guard let bundle = Bundle(url: app.fileURL) else { throw LatestError.updateInfoUnavailable }
    let feed = SparkleFeed.feedURL(from: bundle)
    let release = try await SparkleUpdateChecker(feedURL: feed).fetch(for: bundle)
    try Task.checkCancellation()
    return update(for: app, release: release, feed: feed)
  }

  nonisolated static func update(for app: App.Bundle, release: Release, feed: URL?) -> App.Update {
    let version = Version(versionNumber: release.displayVersion, buildNumber: release.build)
    let minimumOSVersion = release.minimumSystemVersion.flatMap {
      try? OperatingSystemVersion(string: $0)
    }
    var releaseNotes: App.Update.ReleaseNotes?
    if let description = release.description,
      ReleaseNotesMarkup.isUsefulReleaseNotesText(
        description, relevantVersion: version.versionNumber)
    {
      releaseNotes = .html(string: description)
    } else if let url = release.releaseNotesURL
      ?? release.description.flatMap({
        ReleaseNotesMarkup.firstReleaseNotesURL(in: $0, baseURL: feed)
      })
    {
      releaseNotes =
        ReleaseNotesSourceCatalog.releaseNotes(
          forSparkleReleaseNotesURL: url, bundle: app, remoteVersion: version
        ) ?? .url(url: url)
    }
    if releaseNotes == nil {
      releaseNotes = ReleaseNotesSourceCatalog.releaseNotes(for: app, remoteVersion: version)
    }
    let action: App.Update.Action
    if let url = release.informationURL {
      // A publisher can list a paid upgrade or other informational release
      // without offering an installable enclosure. Exclude it from Update All.
      if url.isHTTPSWithoutCredentials, let host = url.host {
        action = .external(label: host) { _ in
          Task { @MainActor in MacApplicationWorkspace.shared.open(url) }
        }
      } else {
        action = .external(label: app.name) { app in
          Task { @MainActor in MacApplicationWorkspace.shared.openApplication(at: app.fileURL) }
        }
      }
    } else {
      action = .builtIn { app in
        UpdateQueue.shared.addOperation(SparkleUpdateOperation(appIdentifier: app.identifier))
      }
    }
    return App.Update(
      app: app, remoteVersion: version, minimumOSVersion: minimumOSVersion,
      source: .sparkle, date: release.date, releaseNotes: releaseNotes, updateAction: action)
  }

  private func fetch(for bundle: Bundle) async throws -> Release {
    defer { updater = nil }
    return try await readRelease {
      let updater = SPUUpdater(
        hostBundle: bundle, applicationBundle: bundle, userDriver: self, delegate: self)
      try updater.start()
      self.updater = updater
      updater.checkForUpdates()
    }
  }

  func readRelease(timeout: Duration = .seconds(10), start: () throws -> Void) async throws
    -> Release
  {
    try Task.checkCancellation()
    guard !started else { throw LatestError.updateInfoUnavailable }
    started = true
    let deadline = Task { [weak self] in
      try await Task.sleep(for: timeout)
      self?.cancel(with: URLError(.timedOut))
    }
    defer { deadline.cancel() }
    return try await withTaskCancellationHandler {
      try await withCheckedThrowingContinuation { continuation in
        self.continuation = continuation
        do {
          try Task.checkCancellation()
          try start()
        } catch {
          complete(.failure(error))
        }
      }
    } onCancel: {
      Task { @MainActor [weak self] in self?.cancel(with: CancellationError()) }
    }
  }

  private func cancel(with error: Error) {
    // Sparkle can call back synchronously. Retire the continuation first.
    let cancellation = cancelCheck
    complete(.failure(error))
    cancellation?()
  }

  private func complete(_ result: Result<Release, Error>) {
    guard let continuation else { return }
    self.continuation = nil
    cancelCheck = nil
    continuation.resume(with: result)
  }
}

extension SparkleUpdateChecker.Release {
  fileprivate init(_ item: SUAppcastItem) {
    displayVersion = item.displayVersionString
    build = item.versionString
    minimumSystemVersion = item.minimumSystemVersion
    date = item.date
    // Surge publishes its changelog in a custom appcast element.
    description =
      item.itemDescription ?? item.propertiesDictionary["markdownDescription"] as? String
    releaseNotesURL = item.releaseNotesURL ?? item.fullReleaseNotesURL
    informationURL = item.isInformationOnlyUpdate ? item.infoURL : nil
  }
}

extension SparkleUpdateChecker: SPUUserDriver {
  func show(
    _ request: SPUUpdatePermissionRequest, reply: @escaping (SUUpdatePermissionResponse) -> Void
  ) {
    reply(.init(automaticUpdateChecks: false, sendSystemProfile: false))
  }

  func showUpdateFound(
    with appcastItem: SUAppcastItem, state: SPUUserUpdateState,
    reply: @escaping (SPUUserUpdateChoice) -> Void
  ) {
    complete(.success(Release(appcastItem)))
    // This is an information check. Never start a download or skip a version.
    reply(.dismiss)
  }

  func showUpdateNotFoundWithError(_ error: Error, acknowledgement: @escaping () -> Void) {
    let nsError = error as NSError
    if nsError.domain == SUSparkleErrorDomain,
      nsError.code == SUError.noUpdateError.rawValue,
      let appcastItem = nsError.userInfo[SPULatestAppcastItemFoundKey] as? SUAppcastItem
    {
      complete(.success(Release(appcastItem)))
    } else {
      complete(.failure(error))
    }
    acknowledgement()
  }

  func showUpdaterError(_ error: Error, acknowledgement: @escaping () -> Void) {
    complete(.failure(error))
    acknowledgement()
  }

  func showUpdateInstalledAndRelaunched(_ relaunched: Bool, acknowledgement: @escaping () -> Void) {
    acknowledgement()
    complete(.failure(LatestError.updateInfoUnavailable))
  }

  func showUserInitiatedUpdateCheck(cancellation: @escaping () -> Void) {
    guard continuation != nil else {
      cancellation()
      return
    }
    cancelCheck = cancellation
  }
  func showUpdateReleaseNotes(with downloadData: SPUDownloadData) {}
  func showUpdateReleaseNotesFailedToDownloadWithError(_ error: Error) {}
  func showUpdateInFocus() {}
  func showDownloadInitiated(cancellation: @escaping () -> Void) {
    complete(.failure(LatestError.updateInfoUnavailable))
    cancellation()
  }
  func showDownloadDidReceiveExpectedContentLength(_ expectedContentLength: UInt64) {}
  func showDownloadDidReceiveData(ofLength length: UInt64) {}
  func showDownloadDidStartExtractingUpdate() {}
  func showExtractionReceivedProgress(_ progress: Double) {}
  func showReady(toInstallAndRelaunch reply: @escaping (SPUUserUpdateChoice) -> Void) {
    reply(.dismiss)
  }
  func showInstallingUpdate(
    withApplicationTerminated applicationTerminated: Bool,
    retryTerminatingApplication: @escaping () -> Void
  ) {}
  // Sparkle calls this SPUUserDriver requirement through its protocol.
  // swiftlint:disable:next unused_declaration
  func showCanCheck(forUpdates canCheckForUpdates: Bool) {}
  func dismissUserInitiatedUpdateCheck() {}
  func showSendingTerminationSignal() {}
  func dismissUpdateInstallation() {}
}

extension SparkleUpdateChecker: SPUUpdaterDelegate {
  // The detail pane requests notes on selection and owns their cache.
  func updater(_ updater: SPUUpdater, shouldDownloadReleaseNotesForUpdate update: SUAppcastItem)
    -> Bool
  {
    false
  }

  func feedURLString(for updater: SPUUpdater) -> String? {
    url?.absoluteString
  }
}

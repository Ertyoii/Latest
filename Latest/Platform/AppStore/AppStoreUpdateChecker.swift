//
//  AppStoreUpdateChecker.swift
//  Latest
//
//  Created by Max Langer on 03.10.19.
//  Copyright © 2019 Max Langer. All rights reserved.
//

import AppKit
import Darwin

private let malformedURLError = NSError(domain: NSURLErrorDomain, code: NSURLErrorUnsupportedURL)

private struct AppStoreLookupCacheKey: Hashable {
  let bundleIdentifier: String
  let countryCode: String
  let entityType: String
}

private enum AppStoreLookupCacheValue {
  case entry(AppStoreEntry)
  case unavailable

  var result: Result<AppStoreEntry, Error> {
    switch self {
    case .entry(let entry):
      return .success(entry)
    case .unavailable:
      return .failure(LatestError.updateInfoUnavailable)
    }
  }
}

private actor AppStoreLookupCache {
  static let shared = AppStoreLookupCache()

  private struct InFlightLookup {
    let id: UUID
    let task: Task<AppStoreEntry, Error>
  }

  private var values = ExpiringCache<AppStoreLookupCacheKey, AppStoreLookupCacheValue>(
    countLimit: 512, costLimit: 8 * 1_024 * 1_024)
  private var inFlightTasks = [AppStoreLookupCacheKey: InFlightLookup]()
  private var generation = 0
  func removeAll() {
    generation &+= 1
    values.removeAll()
    inFlightTasks.values.forEach { $0.task.cancel() }
    inFlightTasks.removeAll(keepingCapacity: true)
  }

  func entry(
    for key: AppStoreLookupCacheKey, loader: @escaping @Sendable () async throws -> AppStoreEntry
  ) async throws -> AppStoreEntry {
    try Task.checkCancellation()
    if let value = values.value(for: key) {
      return try value.result.get()
    }

    if let lookup = inFlightTasks[key] {
      return try await lookup.task.valueUnlessCancelled()
    }

    let taskID = UUID()
    let taskGeneration = generation
    let task = Task {
      defer { removeInFlightLookup(for: key, matching: taskID) }
      do {
        let entry = try await loader()
        try Task.checkCancellation()
        if taskGeneration == generation {
          values.store(.entry(entry), for: key, lifetime: .seconds(15 * 60), cost: entry.cacheCost)
        }
        return entry
      } catch let error as LatestError {
        if taskGeneration == generation, case .updateInfoUnavailable = error {
          values.store(.unavailable, for: key, lifetime: .seconds(2 * 60))
        }
        throw error
      }
    }
    inFlightTasks[key] = InFlightLookup(id: taskID, task: task)
    return try await task.valueUnlessCancelled()
  }

  private func removeInFlightLookup(for key: AppStoreLookupCacheKey, matching taskID: UUID) {
    guard inFlightTasks[key]?.id == taskID else { return }
    inFlightTasks[key] = nil
  }

}

private struct AppStoreLookupClient: Sendable {
  private static let endpoint = URL(string: "https://itunes.apple.com/lookup")
  private let cache = AppStoreLookupCache.shared
  private let session: URLSession

  init(session: URLSession) {
    self.session = session
  }

  func lookup(bundleIdentifiers: [String], entityTypes: [String]) async throws -> AppStoreEntry {
    var lastError: Error = LatestError.updateInfoUnavailable
    for bundleIdentifier in bundleIdentifiers {
      for entityType in entityTypes {
        try Task.checkCancellation()
        do {
          return try await lookup(bundleIdentifier: bundleIdentifier, entityType: entityType)
        } catch  where error is CancellationError || error is URLError {
          // Changing the lookup entity or identifier cannot repair a failed connection.
          throw error
        } catch {
          lastError = error
        }
      }
    }

    throw lastError
  }

  private func lookup(bundleIdentifier: String, entityType: String) async throws -> AppStoreEntry {
    let countryCode = Locale.current.region?.identifier ?? "US"
    let cacheKey = AppStoreLookupCacheKey(
      bundleIdentifier: bundleIdentifier, countryCode: countryCode, entityType: entityType)

    return try await cache.entry(for: cacheKey) {
      guard let endpoint = Self.endpoint else {
        throw malformedURLError
      }

      var components = URLComponents(url: endpoint, resolvingAgainstBaseURL: false)
      components?.queryItems = [
        URLQueryItem(name: "limit", value: "1"),
        URLQueryItem(name: "entity", value: entityType),
        URLQueryItem(name: "country", value: countryCode),
        URLQueryItem(name: "bundleId", value: bundleIdentifier),
        // Apple's CDN can retain an older release at the canonical lookup URL.
        // Keep coalescing in our actor cache, but give each HTTP lookup a fresh URL.
        URLQueryItem(name: "t", value: UUID().uuidString),
      ]
      guard let url = components?.url else {
        throw malformedURLError
      }

      let request = URLRequest(
        url: url, cachePolicy: .reloadIgnoringLocalCacheData, timeoutInterval: 20)
      let (data, response) = try await self.session.data(
        for: request, maximumResponseSize: 4 * 1024 * 1024)
      guard let http = response as? HTTPURLResponse, http.url?.isHTTPSWithoutCredentials == true
      else {
        throw URLError(.badServerResponse)
      }
      if http.statusCode == 404 { throw LatestError.updateInfoUnavailable }
      guard http.statusCode == 200 else {
        throw URLError(.badServerResponse)
      }
      guard let entry = try JSONDecoder().decode(EntryList.self, from: data).results.first else {
        throw LatestError.updateInfoUnavailable
      }
      guard
        AppStoreUpdateChecker.lookupBundleIdentifiers(for: bundleIdentifier)
          .contains(entry.bundleIdentifier)
      else { throw URLError(.badServerResponse) }
      return entry
    }
  }
}

struct AppStoreUpdateChecker: Sendable {
  static func invalidateLookupCache() async {
    await AppStoreLookupCache.shared.removeAll()
  }

  // MARK: - Update Check

  typealias Handoff = @Sendable (App.Bundle, AppStoreEntry, AppStoreUpdateButton.Intent) -> Void

  init(
    with app: App.Bundle, session: URLSession = .shared,
    installer: @escaping @Sendable () -> AppStoreUpdateSettings.Installer = {
      AppStoreUpdateSettings.installer()
    },
    handoff: @escaping Handoff = { app, entry, intent in
      Task { @MainActor in
        await AppStoreHandoff.shared.start(app: app, entry: entry, intent: intent)
      }
    }
  ) {
    self.handoff = handoff
    self.installer = installer
    self.app = app
    self.lookupClient = AppStoreLookupClient(session: session)
  }

  private let lookupClient: AppStoreLookupClient
  private let installer: @Sendable () -> AppStoreUpdateSettings.Installer
  private let handoff: Handoff

  /// The bundle to be checked for updates.
  private let app: App.Bundle

  func check() async throws -> App.Update {
    guard !app.bundleIdentifier.contains("com.apple.InstallAssistant") else {
      throw LatestError.updateInfoUnavailable
    }
    try Task.checkCancellation()
    // Use a single receipt snapshot for both lookup and update capability.
    let wrapped = Self.isIOSAppBundle(at: app.fileURL)
    let entry = try await lookupClient.lookup(
      bundleIdentifiers: Self.lookupBundleIdentifiers(for: app.bundleIdentifier),
      entityTypes: Self.lookupEntityTypes(isIOSAppBundle: wrapped))
    try Task.checkCancellation()
    return update(from: entry, wrapped: wrapped)
  }

  // MARK: - Bundle Operations

  /// Returns whether the app at the given URL is an iOS app wrapped to run on macOS.
  static func isIOSAppBundle(at url: URL) -> Bool {
    guard url.pathExtension.lowercased() == "app",
      case .wrapped = AppStoreReceipt.find(inContentsAt: url.path + "/Contents")
    else { return false }
    return true
  }

  /// Returns the App Store lookup entities to try, in priority order.
  static func lookupEntityTypes(isIOSAppBundle: Bool) -> [String] {
    // Wrapped iOS apps never resolve as native desktop software, so skip the guaranteed miss.
    if isIOSAppBundle {
      return ["macSoftware"]
    }

    return ["desktopSoftware", "macSoftware"]
  }

  static func lookupBundleIdentifiers(for bundleIdentifier: String) -> [String] {
    [bundleIdentifier] + (appStoreBundleIdentifierAliases[bundleIdentifier] ?? [])
  }

  private static let appStoreBundleIdentifierAliases: [String: [String]] = [
    "com.apple.iWork.Keynote": ["com.apple.Keynote"],
    "com.apple.iWork.Numbers": ["com.apple.Numbers"],
    "com.apple.iWork.Pages": ["com.apple.Pages"],
  ]

}

enum AppStoreReceipt: Equatable, Sendable {
  case standard
  case wrapped(URL)

  /// Check the standard receipt first, including during a wrapped-to-native upgrade.
  /// The common native path needs no URLs and no recursive walk.
  static func find(inContentsAt path: String, previous: Self? = nil) -> Self? {
    if access(path + "/_MASReceipt/receipt", F_OK) == 0 { return .standard }

    let wrapper = path + "/Wrapper"
    guard access(wrapper, F_OK) == 0 else { return nil }
    if case .wrapped(let receipt) = previous, receipt.path.hasPrefix(wrapper + "/"),
      access(receipt.path, F_OK) == 0
    {
      return previous
    }

    guard
      let files = FileManager.default.enumerator(
        at: URL(filePath: wrapper, directoryHint: .isDirectory),
        includingPropertiesForKeys: [], options: [.skipsHiddenFiles])
    else { return nil }
    for case let url as URL in files where url.lastPathComponent == "receipt" {
      if url.deletingLastPathComponent().lastPathComponent == "_MASReceipt" {
        return .wrapped(url)
      }
    }
    return nil
  }
}

extension AppStoreUpdateChecker {

  /// Returns a proper update object from the given app store entry.
  private func update(from entry: AppStoreEntry, wrapped: Bool) -> App.Update {
    let version = Version(versionNumber: entry.versionNumber, buildNumber: nil)
    let action: App.Update.Action =
      if wrapped {
        // iOS Apps: Open App Store page where the user can update manually. The update operation does not work for them.
        .external(
          label: NSLocalizedString(
            "AppStoreSource", comment: "The source name of apps loaded from the App Store."),
          block: { _ in
            Self.openAppStorePage(for: entry)
          })
      } else {
        // Read the user's choice when they click, even if the check ran earlier.
        .builtIn(
          preview: { [handoff] app in handoff(app, entry, .inspect) },
          block: { [installer, handoff] app in
            switch installer() {
            case .latest:
              AppStoreUpdater.enqueueUpdate(
                for: app, appStoreIdentifier: entry.appStoreIdentifier, pageURL: entry.pageURL,
                targetVersion: entry.versionNumber)
            case .appStore:
              Self.openAppStorePage(for: entry)
            case .assistedAppStore:
              handoff(app, entry, .update)
            }
          })
      }

    return App.Update(
      app: self.app, remoteVersion: version, minimumOSVersion: entry.minimumOSVersion,
      source: .appStore, date: entry.date, releaseNotes: entry.releaseNotes, updateAction: action)
  }

  private static func openAppStorePage(for entry: AppStoreEntry) {
    Task { @MainActor in NSWorkspace.shared.open(entry.pageURL) }
  }

}

// MARK: - Decoding

/// Object containing a list of App Store entries.
private struct EntryList: Decodable {

  /// The list of entries found while fetching information from the app store.
  let results: [AppStoreEntry]

}

/// Object representing a single entry in fetched information from the app store.
struct AppStoreEntry: Decodable, Sendable {

  let bundleIdentifier: String
  let storeName: String?
  let developerName: String?

  /// The version number of the entry.
  let versionNumber: String

  /// The release notes associated with the entry.
  let releaseNotesContent: String?

  /// The release date of the entry.
  let date: Date?

  /// The link to the app store page.
  let pageURL: URL

  /// The identifier for this app in the App Store context.
  let appStoreIdentifier: UInt64

  /// The minimum OS version required to run this update.
  let minimumOSVersion: OperatingSystemVersion

  // MARK: - Decoding

  enum CodingKeys: String, CodingKey {
    case bundleIdentifier = "bundleId"
    case storeName = "trackName"
    case developerName = "artistName"
    case versionNumber = "version"
    case releaseNotes = "releaseNotes"
    case date = "currentVersionReleaseDate"
    case pageURL = "trackViewUrl"
    case appStoreIdentifier = "trackId"
    case minimumOSVersion = "minimumOsVersion"
  }

  init(from decoder: Decoder) throws {
    let container = try decoder.container(keyedBy: CodingKeys.self)

    self.bundleIdentifier = try container.decode(String.self, forKey: .bundleIdentifier)
    self.storeName = try? container.decode(String.self, forKey: .storeName)
    self.developerName = try? container.decode(String.self, forKey: .developerName)
    self.versionNumber = try container.decode(String.self, forKey: .versionNumber)

    let releaseNotes = try container.decodeIfPresent(String.self, forKey: .releaseNotes)
    if let releaseNotes, releaseNotes.utf8.contains(UInt8(ascii: "<")) {
      self.releaseNotesContent = releaseNotes.replacingOccurrences(
        of: #"(?i)<br\s*/?>"#, with: "\n", options: .regularExpression)
    } else {
      self.releaseNotesContent = releaseNotes
    }
    self.date = try container.decodeIfPresent(String.self, forKey: .date)
      .flatMap { try? Date($0, strategy: .iso8601) }

    self.appStoreIdentifier = try container.decode(UInt64.self, forKey: .appStoreIdentifier)
    let pageURL = try container.decode(String.self, forKey: .pageURL)
    guard appStoreIdentifier > 0,
      var components = URLComponents(string: pageURL), let url = components.url,
      url.isHTTPSWithoutCredentials, components.port == nil,
      let host = components.host?.lowercased(),
      host == "apps.apple.com" || host == "itunes.apple.com",
      url.lastPathComponent == "id\(appStoreIdentifier)"
    else { throw URLError(.badServerResponse) }
    components.scheme = "macappstore"
    guard let storeURL = components.url else { throw URLError(.badServerResponse) }
    self.pageURL = storeURL

    let osVersionString = try container.decode(String.self, forKey: .minimumOSVersion)
    self.minimumOSVersion = try OperatingSystemVersion(string: osVersionString)
  }

  // MARK: - Utilities

  // The release notes object derived from fetched texts.
  var releaseNotes: App.Update.ReleaseNotes? {
    if let releaseNotesContent = releaseNotesContent {
      return .html(string: releaseNotesContent)
    }

    return nil
  }

  var cacheCost: Int {
    bundleIdentifier.utf8.count + versionNumber.utf8.count + pageURL.absoluteString.utf8.count
      + (releaseNotesContent?.utf8.count ?? 0) + (storeName?.utf8.count ?? 0)
      + (developerName?.utf8.count ?? 0)
  }

}

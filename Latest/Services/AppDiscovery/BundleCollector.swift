//
//  BundleCollector.swift
//  Latest
//
//  Created by Max Langer on 07.03.24.
//  Copyright © 2024 Max Langer. All rights reserved.
//

import Foundation
import Synchronization
import UniformTypeIdentifiers

/// Gathers apps at a given URL.
enum BundleCollector {
  private static let collectionCoordinator = BundleCollectionCoordinator { url in
    Self.collectBundlesUncoordinated(at: url)
  }

  /// Excluded subfolders that won't be checked.
  private static let excludedSubfolders = Set(["Setapp"])

  /// Set of bundles that should not be included in Latest.
  private static let excludedBundleIdentifiers = Set([
    // Safari Web Apps
    "com.apple.Safari.WebApp"
  ])

  private static let appExtension = UTType.applicationBundle.preferredFilenameExtension

  private static let packageExtensionsToSkip = Set([
    "app", "appex", "bundle", "framework", "kext", "mdimporter", "plugin", "prefpane",
    "qlgenerator", "xpc",
  ])

  private static let metadataCache = BundleMetadataCache()

  /// Returns a list of application bundles at the given URL.
  static func collectBundles(at url: URL) -> [App.Bundle] {
    collectionCoordinator.collectBundles(at: url)
  }

  static func invalidateCollection(at url: URL) {
    collectionCoordinator.invalidateCollection(at: url)
  }

  private static func collectBundlesUncoordinated(at url: URL) -> [App.Bundle] {
    guard !isInExcludedSubfolder(url) else { return [] }
    let rootPath = url.resolvingSymlinksInPath().standardizedFileURL.path
    guard !isSystemPath(rootPath) else { return [] }

    let enumerator = FileManager.default.enumerator(
      at: url,
      includingPropertiesForKeys: [.isSymbolicLinkKey],
      options: [.skipsHiddenFiles]
    )

    var candidates = [URL]()
    while let bundleURL = enumerator?.nextObject() as? URL {
      guard !isExcludedSubfolder(bundleURL) else {
        enumerator?.skipDescendants()
        continue
      }

      let pathExtension = bundleURL.pathExtension.lowercased()
      if pathExtension == appExtension {
        enumerator?.skipDescendants()
        candidates.append(bundleURL)
        continue
      }

      if packageExtensionsToSkip.contains(pathExtension) {
        enumerator?.skipDescendants()
      }
    }

    let bundles = load(candidates, below: url, checkAllPaths: rootPath == "/")
    metadataCache.pruneEntries(below: url, keeping: bundles)
    return bundles
  }

  private static func load(_ candidates: [URL], below root: URL, checkAllPaths: Bool) -> [App
    .Bundle]
  {
    @Sendable func read(_ url: URL) -> App.Bundle? {
      // FileManager never descends into directory symlinks. Resolve individual
      // links, unknown file kinds and walks from / before accepting an app.
      let isLink = try? url.resourceValues(forKeys: [.isSymbolicLinkKey]).isSymbolicLink
      if (checkAllPaths || isLink != false) && !shouldIncludeApplication(at: url) { return nil }
      // /var may be enumerated as /private/var. Use the same identity as
      // direct post-install lookups and the saved inventory.
      return cachedBundle(forAppAt: url.standardizedFileURL)
    }

    // Keep small directories and remote volumes serial. Read contiguous
    // batches on local disks and restore enumeration order before publishing.
    let workers = min(6, ProcessInfo.processInfo.activeProcessorCount, candidates.count / 32)
    guard workers > 1,
      (try? root.resourceValues(forKeys: [.volumeIsLocalKey]))?.volumeIsLocal == true
    else { return candidates.compactMap(read) }
    let batches = Mutex(Array(repeating: [App.Bundle](), count: workers))
    DispatchQueue.concurrentPerform(iterations: workers) { index in
      let start = index * candidates.count / workers
      let end = (index + 1) * candidates.count / workers
      let batch = autoreleasepool { candidates[start..<end].compactMap(read) }
      batches.withLock { $0[index] = batch }
    }
    return batches.withLock { $0.flatMap { $0 } }
  }

  /// Returns a recently collected app count without walking the directory again.
  static func cachedBundleCount(at url: URL) -> Int? {
    collectionCoordinator.cachedBundleCount(at: url)
  }

  /// Returns a single application bundle at the given URL.
  static func collectBundle(at url: URL) -> App.Bundle? {
    guard url.pathExtension.lowercased() == appExtension, shouldIncludeApplication(at: url) else {
      return nil
    }
    return cachedBundle(forAppAt: url.standardizedFileURL)
  }

  // MARK: - Utilities

  private static func isExcludedSubfolder(_ url: URL) -> Bool {
    return excludedSubfolders.contains(url.lastPathComponent)
  }

  private static func isInExcludedSubfolder(_ url: URL) -> Bool {
    return url.pathComponents.contains { excludedSubfolders.contains($0) }
  }

  private static func cachedBundle(forAppAt url: URL) -> App.Bundle? {
    let bundle = metadataCache.bundle(forAppAt: url) { signature in
      Self.bundle(forAppAt: url, signature: signature)
    }
    // Payload updates can happen outside the bundle, so resolve them after the plist cache.
    return bundle.map { InstalledAppVersion.resolve(for: $0) }
  }

  /// Built-in macOS apps are serviced by system updates and must not enter the
  /// third-party application library, even if `/System` is added as a custom
  /// search location.
  static func shouldIncludeApplication(at url: URL) -> Bool {
    !isSystemPath(url.resolvingSymlinksInPath().standardizedFileURL.path)
  }

  private static func isSystemPath(_ path: String) -> Bool {
    path == "/System" || path.hasPrefix("/System/")
  }

  /// Returns a bundle representation for the app at the given url, without Spotlight Metadata.
  private static func bundle(forAppAt url: URL, signature: BundleFileSignature) -> App.Bundle? {
    guard let infoDictionary = Bundle.infoDictionary(forAppAt: url),
      let identifier = infoDictionary.bundleIdentifier,
      let appName = infoDictionary.bundleName
    else {
      return nil
    }

    // Skip bundles which are explicitly excluded
    guard !isExcludedBundleIdentifier(identifier) else {
      return nil
    }

    // Build version. Skip bundle if no version is provided.
    let version = Version(
      versionNumber: infoDictionary.versionNumber.flatMap {
        VersionParser.parse(versionNumber: $0)
      },
      buildNumber: infoDictionary.bundleVersion.flatMap { VersionParser.parse(buildNumber: $0) }
    )
    guard !version.isEmpty else {
      return nil
    }

    let source: App.Source
    if signature.receipt != nil {
      source = .appStore
    } else if SparkleFeed.feedURL(
      from: infoDictionary, bundleIdentifier: identifier, bundleURL: url) != nil
    {
      source = .sparkle
    } else if identifier == "com.max-langer.Latest.dev" {
      source = .localBuild
    } else {
      source = .none
    }

    // Create bundle
    return App.Bundle(
      version: version,
      name: appName,
      bundleIdentifier: identifier,
      fileURL: url,
      source: source,
      modificationDate: signature.bundleModificationDate
    )
  }

  private static func isExcludedBundleIdentifier(_ identifier: String) -> Bool {
    excludedBundleIdentifiers.contains { identifier.contains($0) }
  }

}

/// Coalesces simultaneous walks of the same directory across app discovery and Settings.
final class BundleCollectionCoordinator: @unchecked Sendable {
  typealias Collector = @Sendable (URL) -> [App.Bundle]

  /// The dictionary owns only in-flight walks. Waiters hold the exact walk
  /// they joined, even if a new walk finishes before they reacquire the lock.
  private final class Slot {
    var invalidated = false
    var result: [App.Bundle]?
  }

  private let condition = NSCondition()
  private var slots = [URL: Slot]()
  private var counts = ExpiringCache<URL, Int>(countLimit: 64)
  private let collector: Collector
  private let waiterDidJoin: @Sendable () -> Void

  init(
    collector: @escaping Collector,
    waiterDidJoin: @escaping @Sendable () -> Void = {}
  ) {
    self.collector = collector
    self.waiterDidJoin = waiterDidJoin
  }

  func cachedBundleCount(at url: URL) -> Int? {
    let key = url.standardizedFileURL
    return condition.withLock { counts.value(for: key) }
  }

  // A post-install read must not join a Settings scan started before the receipt was written.
  func invalidateCollection(at url: URL) {
    let key = url.standardizedFileURL
    condition.lock()
    slots[key]?.invalidated = true
    counts.remove(key)
    condition.unlock()
  }

  func collectBundles(at url: URL) -> [App.Bundle] {
    let key = url.standardizedFileURL
    condition.lock()
    while let current = slots[key] {
      let needsNewScan = current.invalidated
      waiterDidJoin()
      while current.result == nil { condition.wait() }
      if !needsNewScan, let result = current.result {
        condition.unlock()
        return result
      }
    }
    let slot = Slot()
    slots[key] = slot
    condition.unlock()

    let bundles = collector(key)

    condition.lock()
    if !slot.invalidated { counts.store(bundles.count, for: key, lifetime: .seconds(60)) }
    slot.result = bundles
    slots[key] = nil
    condition.broadcast()
    condition.unlock()
    return bundles
  }
}

private final class BundleMetadataCache: Sendable {
  private struct Entry: Sendable {
    let signature: BundleFileSignature
    let bundle: App.Bundle
  }

  private let entries = Mutex([URL: Entry]())

  func bundle(forAppAt key: URL, loader: (BundleFileSignature) -> App.Bundle?) -> App.Bundle? {
    let cached = entries.withLock { $0[key] }
    guard
      let signature = BundleFileSignature(appURL: key, previousReceipt: cached?.signature.receipt)
    else {
      if cached != nil { entries.withLock { $0[key] = nil } }
      return nil
    }
    if let cached, cached.signature == signature { return cached.bundle }
    guard let bundle = loader(signature) else {
      if cached != nil { entries.withLock { $0[key] = nil } }
      return nil
    }

    entries.withLock { entries in
      entries[key] = Entry(signature: signature, bundle: bundle)
    }
    return bundle
  }

  func pruneEntries(below rootURL: URL, keeping bundles: [App.Bundle]) {
    let rootPath = rootURL.path
    let descendantPrefix = rootPath.hasSuffix("/") ? rootPath : rootPath + "/"
    let retainedURLs = Set(bundles.lazy.map(\.fileURL))

    entries.withLock { entries in
      let removed = entries.keys.filter { url in
        guard !retainedURLs.contains(url) else { return false }
        let path = url.path
        return path == rootPath || path.hasPrefix(descendantPrefix)
      }
      for url in removed { entries[url] = nil }
    }
  }
}

private struct BundleFileSignature: Equatable, Sendable {
  let resources: FileSystemItemSignature?
  let infoPlist: FileSystemItemSignature
  let receipt: AppStoreReceipt?
  let codeSignature: FileSystemItemSignature?

  /// Reuses the metadata already read for cache invalidation instead of
  /// issuing a second set of `stat` calls when constructing `App.Bundle`.
  var bundleModificationDate: Date {
    max(
      infoPlist.modificationDate, resources?.modificationDate ?? .distantPast,
      codeSignature?.modificationDate ?? .distantPast)
  }

  init?(appURL: URL, previousReceipt: AppStoreReceipt?) {
    let contents = appURL.path + "/Contents"
    guard let infoPlist = FileSystemItemSignature(path: contents + "/Info.plist") else {
      return nil
    }

    self.resources = FileSystemItemSignature(path: contents + "/Resources")
    self.infoPlist = infoPlist
    self.receipt = AppStoreReceipt.find(inContentsAt: contents, previous: previousReceipt)
    self.codeSignature = FileSystemItemSignature(path: contents + "/_CodeSignature/CodeResources")
  }
}

extension Bundle {

  /// Returns the bundle info dictionary which is guaranteed to be current.
  static func infoDictionary(forAppAt url: URL) -> [String: Any]? {
    let infoPlistURL = url.appendingPathComponent("Contents/Info.plist", isDirectory: false)
    guard
      let data = BoundedFile.read(
        infoPlistURL, maximumSize: 16 * 1_024 * 1_024, followSymlinks: true)
    else {
      return nil
    }

    return (try? PropertyListSerialization.propertyList(from: data, options: [], format: nil))
      as? [String: Any]
  }

}

extension Dictionary where Key == String, Value == Any {

  /// Returns the bundle identifier when working without Spotlight.
  fileprivate var bundleIdentifier: String? {
    return self["CFBundleIdentifier"] as? String
  }

  /// Returns the bundle name when working without Spotlight.
  fileprivate var bundleName: String? {
    return self["CFBundleName"] as? String
      ?? self["CFBundleDisplayName"] as? String
      ?? self["CFBundleExecutable"] as? String
  }

  /// Returns the short version string when working without Spotlight.
  fileprivate var versionNumber: String? {
    return self["CFBundleShortVersionString"] as? String
  }

  /// Returns the bundle version when working without Spotlight.
  fileprivate var bundleVersion: String? {
    return self["CFBundleVersion"] as? String
  }
}

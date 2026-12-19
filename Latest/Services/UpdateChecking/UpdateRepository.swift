//
//  UpdateRepository.swift
//  Latest
//
//  Created by Max Langer on 01.10.23.
//  Copyright © 2023 Max Langer. All rights reserved.
//

import Foundation
import OSLog
import Synchronization

/// User defaults key for storing the last cache update date.
private let UpdateDateKey = "UpdateDateKey"

private let updateRepositoryLogger = Logger(
  subsystem: Bundle.main.bundleIdentifier ?? "com.max-langer.Latest",
  category: "Repository"
)
private let updateRepositorySignposter = OSSignposter(
  subsystem: Bundle.main.bundleIdentifier ?? "com.max-langer.Latest",
  category: "RepositoryPerformance"
)

/// A storage that fetches update information from an online source.
///
/// Can be asked for update version information for a given application bundle.
final class UpdateRepository: Sendable {
  private static let locallyExcludedBundleIdentifiers: Set<String> = [
    // OpenAI's Codex desktop app was renamed to ChatGPT but remains a separate
    // product from the consumer ChatGPT cask. Name-only matching would assign
    // com.openai.codex the unrelated chatgpt Homebrew version.
    "com.openai.codex",
    "com.max-langer.Latest.dev",
    "com.amazon.SendToKindleUninstaller",
    "com.amazon.UsbFileManager",
    "com.logi.pluginservice",
  ]

  private static let reusableRepositories = UpdateRepositoryReuseCache()

  struct Catalog: Sendable {
    fileprivate let matcher: EntryMatcher
    let expiresAt: Date

    init(entries: [Entry], unsupportedBundleIdentifiers: Set<String>, expiresAt: Date) {
      matcher = EntryMatcher(
        entries: entries, unsupportedBundleIdentifiers: unsupportedBundleIdentifiers)
      self.expiresAt = expiresAt
    }
  }

  typealias Loader = @Sendable () async -> Catalog

  private enum State: Sendable {
    case loading(Task<Catalog, Error>)
    case ready(Catalog)
  }

  private let state = Mutex<State?>(nil)

  fileprivate init(load: @escaping Loader) {
    state.withLock { state in
      state = .loading(
        Task { [weak self] in
          let catalog = await load()
          self?.state.withLock { $0 = .ready(catalog) }
          return catalog
        })
    }
  }

  static func newRepository() -> UpdateRepository {
    reusableRepositories.repository()
  }

  fileprivate func canReuse(at date: Date) -> Bool {
    state.withLock {
      if case .ready(let catalog) = $0 { return date < catalog.expiresAt }
      return true
    }
  }

  /// Cancelling a reader must not cancel the shared load. Once ready, lookups
  /// use an immutable index without suspending or running inside the mutex.
  func entry(for bundle: App.Bundle) async -> Entry? {
    guard !Task.isCancelled else { return nil }
    switch state.withLock({ $0 }) {
    case .ready(let catalog):
      return catalog.matcher.entry(for: bundle)
    case .loading(let task):
      let loaded = try? await task.valueUnlessCancelled()
      return loaded?.matcher.entry(for: bundle)
    case nil:
      return nil
    }
  }

  static func preferredEntry(from possibleEntries: [Entry], for bundleIdentifier: String) -> Entry?
  {
    EntryMatcher.preferredEntry(from: possibleEntries, for: bundleIdentifier)
  }

  static func isLocallyExcludedFromHomebrewMatching(_ bundleIdentifier: String) -> Bool {
    locallyExcludedBundleIdentifiers.contains(bundleIdentifier)
  }

  // MARK: - Cache Handling

  @concurrent
  fileprivate static func load() async -> Catalog {
    let source = RepositoryDataSource()
    async let exclusions = source.load(.unsupportedApps) { data in
      try? PropertyListDecoder().decode([String].self, from: data)
    }
    let repository = await source.load(.repository) { data in
      autoreleasepool { parse(data) }
    }
    let unsupported = await exclusions
    return Catalog(
      entries: repository?.value ?? [], unsupportedBundleIdentifiers: Set(unsupported?.value ?? []),
      expiresAt: min(repository?.expiresAt ?? .distantPast, unsupported?.expiresAt ?? .distantPast))
  }

  static func parse(
    _ repositoryData: Data,
    compactCache: UpdateRepositoryCompactIndexCache = .init(
      cacheURL: RemoteURL.repository.compactIndexCacheURL)
  ) -> [Entry]? {
    let signpostID = updateRepositorySignposter.makeSignpostID()
    let interval = updateRepositorySignposter.beginInterval(
      "Decode Repository Catalog", id: signpostID)
    let start = DispatchTime.now().uptimeNanoseconds
    defer {
      updateRepositorySignposter.endInterval("Decode Repository Catalog", interval)
    }

    do {
      let sourceEntryCount: Int
      let appEntries: [Entry]
      let usedCompactIndex: Bool
      if let compactIndex = compactCache.load(matching: repositoryData) {
        sourceEntryCount = compactIndex.sourceEntryCount
        appEntries = compactIndex.entries
        usedCompactIndex = true
      } else {
        let entries = try decodeCatalog(repositoryData)
        sourceEntryCount = entries.count
        appEntries = entries.filter { !$0.names.isEmpty }
        usedCompactIndex = false
      }
      // A complete Homebrew export always includes applications. Keep the
      // previous catalog if the endpoint returns [] or an incompatible schema.
      guard !appEntries.isEmpty else { return nil }
      if !usedCompactIndex {
        compactCache.scheduleStore(
          sourceData: repositoryData, sourceEntryCount: sourceEntryCount, entries: appEntries)
      }
      let duration = Double(DispatchTime.now().uptimeNanoseconds - start) / 1_000_000
      updateRepositoryLogger.info(
        "Loaded \(sourceEntryCount, privacy: .public) casks and indexed \(appEntries.count, privacy: .public) app entries in \(duration, privacy: .public) ms compact=\(usedCompactIndex, privacy: .public)"
      )
      return appEntries
    } catch {
      updateRepositoryLogger.error(
        "Failed to decode repository catalog: \(error.localizedDescription, privacy: .public)")
      return nil
    }
  }

  /// Homebrew publishes one cask per line. Split only at record separators
  /// and let Foundation validate every slice, including the original array
  /// delimiters. A different layout or a nested separator falls back to one
  /// ordinary decode, never to a partial set of entries.
  static func decodeCatalog(_ data: Data) throws -> [Entry] {
    guard data.count >= 1_024 * 1_024, let ranges = catalogBatches(data) else {
      return try JSONDecoder().decode([Entry].self, from: data)
    }

    // Smaller slices bound the lifetime of the decoder's temporary storage,
    // including when we use a single worker in Low Power Mode.
    let system = ProcessInfo.processInfo
    let thermalState = system.thermalState
    let constrained =
      system.isLowPowerModeEnabled || thermalState == .serious
      || thermalState == .critical
    let workers = constrained ? 1 : min(6, system.activeProcessorCount, ranges.count)
    let batches = Mutex([[Entry]?](repeating: nil, count: ranges.count))
    DispatchQueue.concurrentPerform(iterations: workers) { worker in
      let decoder = JSONDecoder()
      for index in stride(from: worker, to: ranges.count, by: workers) {
        let entries = autoreleasepool { () -> [Entry]? in
          var section = data.subdata(in: ranges[index])
          if index > 0 { section[0] = UInt8(ascii: "[") }
          if index + 1 < ranges.count { section[section.count - 1] = UInt8(ascii: "]") }
          return try? decoder.decode([Entry].self, from: section)
        }
        guard let entries else { return }
        batches.withLock { $0[index] = entries }
      }
    }
    let decoded = batches.withLock { $0.compactMap { $0 } }
    guard decoded.count == ranges.count else {
      return try JSONDecoder().decode([Entry].self, from: data)
    }
    return decoded.flatMap { $0 }
  }

  private static func catalogBatches(_ data: Data) -> [Range<Int>]? {
    let separator = Data("},\n  {".utf8)
    let targetSize = 128 * 1_024
    var start = data.startIndex
    var ranges = [Range<Int>]()
    // A single cask can be much larger than the target. Keep it intact.
    while data.endIndex - start > targetSize,
      let next = data.range(of: separator, in: (start + targetSize)..<data.endIndex)
    {
      // The comma is the final byte in one slice and the first in the next.
      let comma = next.lowerBound + 1
      ranges.append(start..<(comma + 1))
      start = comma
    }
    guard !ranges.isEmpty else { return nil }
    ranges.append(start..<data.endIndex)
    return ranges
  }

  // MARK: - Repository URL

  enum RemoteURL: String, Sendable {

    /// The URL update information is being fetched from.
    case repository = "RepositoryCache"

    case unsupportedApps = "UnsupportedApps"

    /// The actual remote URL the information can be fetched from.
    var url: URL? {
      let urlString =
        switch self {
        case .repository:
          "https://formulae.brew.sh/api/cask.json"
        case .unsupportedApps:
          "https://raw.githubusercontent.com/mangerlahn/Latest/main/Latest/Resources/ExcludedAppIdentifiers.plist"
        }

      return URL(string: urlString)
    }

    // The full Homebrew export is much larger than the exclusions list.
    var maximumResponseSize: Int {
      switch self {
      case .repository: 128 * 1_024 * 1_024
      case .unsupportedApps: 2 * 1_024 * 1_024
      }
    }

    /// The URL where the cached data will be stored.
    var cacheURL: URL? {
      let name = rawValue
      let pathExtension =
        switch self {
        case .repository:
          "json"
        case .unsupportedApps:
          "plist"
        }

      return FileManager.default.urls(for: .cachesDirectory, in: .userDomainMask).first?
        .appendingPathComponent(Bundle.main.bundleIdentifier ?? "com.max-langer.Latest")
        .appendingPathComponent(name).appendingPathExtension(pathExtension)
    }

    var compactIndexCacheURL: URL? {
      guard self == .repository else { return nil }
      return cacheURL?
        .deletingLastPathComponent()
        .appendingPathComponent("RepositoryCompactIndex", isDirectory: false)
        .appendingPathExtension("plist")
    }

    /// Possible fallback data within the binary if the remote content could not be fetched.
    var fallbackData: Data? {
      switch self {
      case .repository:
        return nil
      case .unsupportedApps:
        guard
          let fallbackURL = Bundle.main.url(
            forResource: "ExcludedAppIdentifiers", withExtension: "plist")
        else {
          return nil
        }

        return try? Data(contentsOf: fallbackURL)
      }
    }

    /// The user defaults key used for storing the cache access information.
    var userDefaultsKey: String {
      rawValue + UpdateDateKey
    }
  }
}

final class UpdateRepositoryReuseCache: Sendable {
  private let cached = Mutex<UpdateRepository?>(nil)
  private let load: UpdateRepository.Loader

  init(load: @escaping UpdateRepository.Loader = UpdateRepository.load) {
    self.load = load
  }

  func repository(at date: Date = Date()) -> UpdateRepository {
    cached.withLock { current in
      if let current, current.canReuse(at: date) { return current }
      let repository = UpdateRepository(load: load)
      current = repository
      return repository
    }
  }
}

private struct EntryMatcher: Sendable {
  private let entriesByName: [String: [UpdateRepository.Entry]]
  private let unsupportedBundleIdentifiers: Set<String>

  init(entries: [UpdateRepository.Entry], unsupportedBundleIdentifiers: Set<String>) {
    self.entriesByName = Self.entriesByName(entries)
    self.unsupportedBundleIdentifiers = unsupportedBundleIdentifiers
  }

  func entry(for bundle: App.Bundle) -> UpdateRepository.Entry? {
    // Don't return an entry for unsupported apps.
    guard !UpdateRepository.isLocallyExcludedFromHomebrewMatching(bundle.bundleIdentifier),
      !unsupportedBundleIdentifiers.contains(bundle.bundleIdentifier)
    else { return nil }

    let name = bundle.fileURL.lastPathComponent.lowercased()
    if name == "samsungmagician.app", bundle.bundleIdentifier == VendorApplication.magician.rawValue
    {
      return entriesByName["samsung magician software.app"]?.first {
        $0.token == "samsung-magician"
      }
    }
    guard let entries = entriesByName[name] else { return nil }
    if name == "blender.app", bundle.bundleIdentifier == VendorApplication.blender.rawValue,
      let track = StandaloneCask.blenderTrack(bundle.version.versionNumber)
    {
      return entries.first {
        ($0.token == "blender@lts" || $0.token == "blender")
          && StandaloneCask.blenderTrack($0.version.versionNumber) == track
      }
    }
    return Self.preferredEntry(from: entries, for: bundle.bundleIdentifier)
  }

  /// Only a unique shortest stable token can break a tie. A single match
  /// remains usable even if the app is on a prerelease channel.
  private struct Candidates {
    var count = 0
    var first: UpdateRepository.Entry?
    var shortest: UpdateRepository.Entry?
    var shortestLength = Int.max

    mutating func add(_ entry: UpdateRepository.Entry) {
      count += 1
      if count == 1 { first = entry }
      guard entry.isStableRelease else { return }
      let length = entry.token.count
      if length < shortestLength {
        shortestLength = length
        shortest = entry
      } else if length == shortestLength {
        shortest = nil
      }
    }

    var preferred: UpdateRepository.Entry? { count == 1 ? first : shortest }
  }

  static func preferredEntry(
    from entries: [UpdateRepository.Entry], for bundleIdentifier: String
  ) -> UpdateRepository.Entry? {
    if entries.count == 1, let entry = entries.first {
      guard
        !entry.requiresBundleIdentifierMatch || entry.bundleIdentifiers.contains(bundleIdentifier)
      else { return nil }
      return entry
    }

    var exact = Candidates()
    var nameOnly = Candidates()
    for entry in entries {
      if entry.bundleIdentifiers.contains(bundleIdentifier) {
        exact.add(entry)
      } else if !entry.requiresBundleIdentifierMatch, exact.count == 0 {
        nameOnly.add(entry)
      }
    }
    return exact.count > 0 ? exact.preferred : nameOnly.preferred
  }

  private static func entriesByName(_ entries: [UpdateRepository.Entry]) -> [String:
    [UpdateRepository.Entry]]
  {
    entries.reduce(into: [String: [UpdateRepository.Entry]](minimumCapacity: entries.count)) {
      entriesByName, entry in
      for name in entry.names {
        entriesByName[name.lowercased(), default: []].append(entry)
      }
    }
  }

}

struct RepositoryDataSource: Sendable {
  struct Response<Value: Sendable>: Sendable {
    let value: Value
    let expiresAt: Date
  }

  private let fetch: @Sendable (URLRequest, Int) async throws -> (Data, URLResponse)

  init(
    fetch: @escaping @Sendable (URLRequest, Int) async throws -> (Data, URLResponse) = {
      try await URLSession.shared.data(for: $0, maximumResponseSize: $1)
    }
  ) {
    self.fetch = fetch
  }

  /// Decode before promoting a response. Even a truncated JSON array starts
  /// with "[", and a corrupt local file cannot satisfy a 304 response.
  func load<Value: Sendable>(
    _ urlType: UpdateRepository.RemoteURL, cache: UpdateRepositoryCache? = nil,
    decode: @Sendable (Data) -> Value?
  ) async -> Response<Value>? {
    let cache =
      cache
      ?? UpdateRepositoryCache(
        cacheURL: urlType.cacheURL, userDefaultsKey: urlType.userDefaultsKey)
    var cached = cache.cachedData(allowExpired: true, maximumSize: urlType.maximumResponseSize)
    let expiration = cache.expirationDate
    if let data = cached, expiration > Date() {
      if let value = decode(data) {
        return Response(value: value, expiresAt: expiration)
      }
      cache.invalidate()
      cached = nil
    }

    guard let url = urlType.url else { return nil }
    while !Task.isCancelled {
      let request = cache.refreshRequest(for: url, staleData: cached)
      let fetched = try? await fetch(request, urlType.maximumResponseSize)
      let response = fetched?.1 as? HTTPURLResponse
      if let response, response.statusCode == 200, response.url?.isHTTPSWithoutCredentials == true,
        let data = fetched?.0, let value = decode(data)
      {
        let expiration = cache.store(data, response: response)
        return Response(value: value, expiresAt: expiration)
      }

      guard let data = cached else { break }
      if let value = decode(data) {
        if let response, response.statusCode == 304, response.url?.isHTTPSWithoutCredentials == true
        {
          cache.markFresh(response: response)
          return Response(value: value, expiresAt: cache.expirationDate)
        }
        // Use stale results for this scan and retry on the next request.
        return Response(value: value, expiresAt: .distantPast)
      }

      cache.invalidate()
      guard response?.statusCode == 304 else { break }
      // Retry once, without validators, if the server accepted a broken copy.
      cached = nil
    }
    return urlType.fallbackData.flatMap(decode).map {
      Response(value: $0, expiresAt: .distantPast)
    }
  }
}

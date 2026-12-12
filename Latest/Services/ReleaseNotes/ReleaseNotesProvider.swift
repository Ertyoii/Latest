//
//  ReleaseNotesProvider.swift
//  Latest
//
//  Created by Max Langer on 04.03.22.
//  Copyright © 2022 Max Langer. All rights reserved.
//
//  Fork contributions © 2026 ertyoii. First committed in this fork 2026-08-29.
//  Licensed under GPL-3.0; see LICENSE.md.

import Foundation
import OSLog

let releaseNotesLogger = Logger(
  subsystem: Bundle.main.bundleIdentifier ?? "com.max-langer.Latest",
  category: "ReleaseNotes"
)
let releaseNotesSignposter = OSSignposter(
  subsystem: Bundle.main.bundleIdentifier ?? "com.max-langer.Latest",
  category: "ReleaseNotesPerformance"
)

private let sharedReleaseNotesPersistentCache = ReleaseNotesPersistentCache()

/// Handles release notes conversion and loading.
///
/// The object provides release notes in a uniform representation and caches remote contents for faster access.
@MainActor
class ReleaseNotesProvider {

  /// The return value, containing either the desired release notes, or an error if unavailable.
  typealias ReleaseNotes = Result<ReleaseNotesContent, Error>
  typealias Completion = @MainActor (ReleaseNotes) -> Void
  typealias ResolvedCompletion = @MainActor (Result<ResolvedReleaseNotes, Error>) -> Void

  /// Initializes the provider.
  init(
    persistentCache: ReleaseNotesPersistentCache = sharedReleaseNotesPersistentCache,
    remote: ReleaseNotesRemote = .shared
  ) {
    self.remote = remote
    self.persistentCache = persistentCache
    let cache = NSCache<ReleaseNotesCacheKey, ResolvedReleaseNotesBox>()
    cache.countLimit = 128
    cache.totalCostLimit = 16 * 1_024 * 1_024
    self.cache = cache
  }

  private let pipeline = ReleaseNotesPipeline()
  private let remote: ReleaseNotesRemote
  private let persistentCache: ReleaseNotesPersistentCache

  /// Tracks the currently requested release notes operation.
  private var currentRequestID = UUID()

  /// Tracks URLSession-backed release note work so stale requests can be cancelled.
  private var currentReleaseNotesTask: Task<Void, Never>?

  /// Provides release notes for the given app.
  func releaseNotes(
    for app: App, cacheKey: ReleaseNotesCacheKey? = nil, with completion: @escaping Completion
  ) {
    resolvedReleaseNotes(for: app, cacheKey: cacheKey) { result in
      completion(result.map(\.content))
    }
  }

  func cancel() {
    currentRequestID = UUID()
    currentReleaseNotesTask?.cancel()
    currentReleaseNotesTask = nil
    webContentLoader?.cancel()
  }

  /// Provides the same UI content together with the source that actually won
  /// fallback selection and its resulting quality.
  func resolvedReleaseNotes(
    for app: App, cacheKey: ReleaseNotesCacheKey? = nil,
    with completion: @escaping ResolvedCompletion
  ) {
    cancel()
    let requestID = currentRequestID
    if let notes = Self.bundledReleaseNotes(for: app) {
      completion(
        .success(
          ResolvedReleaseNotes(
            content: ReleaseNotesContent(string: notes), quality: .genuine,
            provenance: .bundledFallback
          )))
      return
    }
    let cacheKey = cacheKey ?? ReleaseNotesCacheKey(app: app)
    // A new scan can change the source on disk without changing the version or path.
    if let hit = cache.object(forKey: cacheKey), hit.app === app {
      completion(.success(hit.value))
      return
    }

    currentReleaseNotesTask = Task { [weak self] in
      guard !Task.isCancelled else { return }
      let catalog = await ReleaseNotesSourceCatalog.releaseNotes(for: app)
      guard let self, !Task.isCancelled, self.isCurrentRequest(requestID) else { return }
      // A self-updated payload can be newer than the remote installer metadata.
      let localIsNewer =
        app.remoteVersion.map {
          app.version.comparisonForUpdate(to: $0) == .newer
        } ?? false
      guard let primary = localIsNewer ? catalog : (app.releaseNotes ?? catalog) else {
        completion(.failure(LatestError.releaseNotesUnavailable))
        return
      }

      let diskKey = cacheKey.persistentIdentifier(catalog: catalog)
      let payload = await self.persistentCache.payload(forKey: diskKey)
      guard !Task.isCancelled, self.isCurrentRequest(requestID) else { return }
      if let payload,
        let resolved = ReleaseNotesPersistentCache.resolvedReleaseNotes(from: payload),
        resolved.quality == .genuine, !resolved.content.isBlank
      {
        self.cache.setObject(
          ResolvedReleaseNotesBox(resolved, for: app), forKey: cacheKey,
          cost: resolved.content.length * 2)
        completion(.success(resolved))
        return
      }

      self.loadReleaseNotes(primary, fallback: catalog, for: app) { result in
        guard self.isCurrentRequest(requestID) else { return }
        // Retry degraded fallbacks when their source recovers.
        if case .success(let resolved) = result, resolved.quality == .genuine {
          self.cache.setObject(
            ResolvedReleaseNotesBox(resolved, for: app), forKey: cacheKey,
            cost: resolved.content.length * 2)
          let payload = ReleaseNotesPersistentCache.payload(from: resolved)
          Task { await self.persistentCache.store(payload, forKey: diskKey) }
        }
        completion(result)
      }
    }
  }

  // MARK: - Release Notes Handling

  /// Only verified, genuine notes are cached.
  private let cache: NSCache<ReleaseNotesCacheKey, ResolvedReleaseNotesBox>

  /// Object loading HTML content for any given URL.
  private var webContentLoader: WebContentLoader?

  private var activeWebContentLoader: WebContentLoader {
    if let webContentLoader {
      return webContentLoader
    }

    let webContentLoader = WebContentLoader()
    self.webContentLoader = webContentLoader
    return webContentLoader
  }

  private func loadReleaseNotes(
    _ primary: App.Update.ReleaseNotes, fallback: App.Update.ReleaseNotes?, for app: App,
    with completion: @escaping ResolvedCompletion
  ) {
    let requestID = currentRequestID
    loadReleaseNotes(primary, for: app) { result in
      guard self.isCurrentRequest(requestID) else { return }
      let validated = Self.validated(result)
      if case .success(let notes) = validated, notes.quality == .genuine {
        completion(validated)
        return
      }
      guard let fallback, fallback.cacheIdentifier != primary.cacheIdentifier else {
        completion(validated)
        return
      }
      self.loadReleaseNotes(fallback, for: app) { fallback in
        guard self.isCurrentRequest(requestID) else { return }
        if case .success(let notes) = Self.validated(fallback),
          notes.quality > ((try? validated.get().quality) ?? .rejected)
        {
          completion(.success(notes))
        } else {
          completion(validated)
        }
      }
    }
  }

  private func loadReleaseNotes(
    _ releaseNotes: App.Update.ReleaseNotes, for app: App,
    with completion: @escaping ResolvedCompletion
  ) {
    let requestID = currentRequestID
    let relevantVersion = app.releaseNotesVersion.versionNumber
    switch releaseNotes {
    case .html(let html), .genericMetadata(let html):
      currentReleaseNotesTask = Task { [weak self] in
        guard let self else { return }
        let releaseNotes = await self.pipeline.resolve(
          ReleaseNotesCandidate(
            markup: html,
            baseURL: nil,
            provenance: app.source == .appStore ? .appStore : releaseNotes.provenance,
            qualityHint: releaseNotes.qualityHint
          ),
          for: ReleaseNotesContext(
            bundleIdentifier: app.bundleIdentifier,
            remoteVersion: relevantVersion ?? app.releaseNotesVersion.buildNumber)
        )
        guard !Task.isCancelled, self.isCurrentRequest(requestID) else { return }
        completion(releaseNotes)
      }
    case .url(let url):
      self.releaseNotes(
        from: url,
        context: ReleaseNotesContext(
          bundleIdentifier: app.bundleIdentifier, remoteVersion: relevantVersion),
        requestID: requestID,
        with: completion)
    case .githubRelease(let apiURL, let fallbackHTML):
      currentReleaseNotesTask = Task { [weak self] in
        guard let self else { return }
        let releaseNotes = await self.remote.githubReleaseNotes(
          from: apiURL, relevantVersion: relevantVersion ?? app.releaseNotesVersion.buildNumber,
          fallbackHTML: fallbackHTML)
        guard !Task.isCancelled, self.isCurrentRequest(requestID) else { return }
        completion(releaseNotes)
      }
    case .changelog(let urls, let versionPrefix, let allowsLatestFallback, let fallbackHTML):
      self.changelogReleaseNotes(
        from: urls, versionPrefix: versionPrefix ?? relevantVersion,
        allowsLatestFallback: allowsLatestFallback, fallbackHTML: fallbackHTML,
        requestID: requestID,
        with: { result in
          let broadVersion =
            versionPrefix.map {
              !ReleaseNotesMarkup.versionCandidates(from: relevantVersion)
                .contains($0)
            } ?? false
          completion(
            result.map { resolved in
              ResolvedReleaseNotes(
                content: resolved.content,
                quality: allowsLatestFallback || broadVersion
                  ? min(resolved.quality, .degraded) : resolved.quality,
                provenance: resolved.provenance)
            })
        })
    }
  }

  private func isCurrentRequest(_ requestID: UUID) -> Bool {
    requestID == currentRequestID
  }

  private nonisolated static func validated(
    _ releaseNotes: Result<ResolvedReleaseNotes, Error>
  ) -> Result<ResolvedReleaseNotes, Error> {
    switch releaseNotes {
    case .success(let resolved) where resolved.content.isBlank:
      return .failure(LatestError.releaseNotesUnavailable)
    default:
      return releaseNotes
    }
  }

  /// Fetches release notes from the given URL.
  private func releaseNotes(
    from url: URL, context: ReleaseNotesContext, requestID: UUID,
    with completion: @escaping ResolvedCompletion
  ) {
    currentReleaseNotesTask = Task { [weak self] in
      guard let self else { return }

      do {
        let html = try await self.remote.fetchHTML(from: url)
        guard !Task.isCancelled, self.isCurrentRequest(requestID) else { return }
        let releaseNotes = await self.pipeline.resolve(
          ReleaseNotesCandidate(markup: html, baseURL: url, provenance: .remoteURL),
          for: context
        )
        guard !Task.isCancelled, self.isCurrentRequest(requestID) else { return }
        completion(releaseNotes)
        return
      } catch FetchHTMLError.unusableText {
        guard !Task.isCancelled, self.isCurrentRequest(requestID) else { return }
        releaseNotesLogger.info(
          "Rejected non-text release notes response from \(url.host ?? "unknown", privacy: .public)"
        )
        completion(.failure(LatestError.releaseNotesUnavailable))
        return
      } catch {
        guard !Task.isCancelled, self.isCurrentRequest(requestID) else { return }
        releaseNotesLogger.info(
          "Falling back to WebKit release notes loader for \(url.host ?? "unknown", privacy: .public)"
        )
        self.webReleaseNotes(
          from: url, relevantVersion: context.remoteVersion, requestID: requestID, with: completion)
      }
    }
  }

  private func webReleaseNotes(
    from url: URL, relevantVersion: String?, requestID: UUID,
    with completion: @escaping ResolvedCompletion
  ) {
    activeWebContentLoader.load(from: url) { [weak self] result in
      guard let self else { return }
      guard self.isCurrentRequest(requestID) else { return }

      switch result {
      case .success(let html):
        self.currentReleaseNotesTask?.cancel()
        self.currentReleaseNotesTask = Task { [weak self] in
          guard let self else { return }
          let releaseNotes = await ReleaseNotesMarkup.attributedStringByPreparingOffMain(
            from: html,
            baseURL: url,
            relevantVersion: relevantVersion
          )
          guard !Task.isCancelled, self.isCurrentRequest(requestID) else { return }
          self.webContentLoader?.cancel()
          completion(
            releaseNotes.map {
              ResolvedReleaseNotes(content: $0, quality: .genuine, provenance: .webKit)
            })
        }
      case .failure(let error):
        completion(.failure(error))
      }
    }
  }

  private func changelogReleaseNotes(
    from urls: [URL], versionPrefix: String?, allowsLatestFallback: Bool, fallbackHTML: String?,
    requestID: UUID, with completion: @escaping ResolvedCompletion
  ) {
    currentReleaseNotesTask = Task { [weak self] in
      guard let self else { return }

      if let content = await self.remote.fetchChangelogContent(
        from: urls, versionPrefix: versionPrefix, allowsLatestFallback: allowsLatestFallback)
      {
        guard !Task.isCancelled, self.isCurrentRequest(requestID) else { return }
        let releaseNotes = await ReleaseNotesMarkup.attributedStringByPreparingOffMain(
          from: content.text,
          baseURL: content.baseURL,
          relevantVersion: nil
        )
        guard !Task.isCancelled, self.isCurrentRequest(requestID) else { return }
        completion(
          releaseNotes.map {
            ResolvedReleaseNotes(content: $0, quality: .genuine, provenance: .changelog)
          })
        return
      }

      guard !Task.isCancelled, self.isCurrentRequest(requestID) else { return }

      if let fallbackHTML {
        releaseNotesLogger.info(
          "Using fallback release notes HTML after direct changelog fetch failed")
        let releaseNotes = await ReleaseNotesMarkup.attributedStringByPreparingOffMain(
          from: fallbackHTML,
          baseURL: nil,
          relevantVersion: versionPrefix
        )
        guard !Task.isCancelled, self.isCurrentRequest(requestID) else { return }
        completion(
          releaseNotes.map {
            ResolvedReleaseNotes(content: $0, quality: .degraded, provenance: .bundledFallback)
          })
        return
      }

      releaseNotesLogger.info(
        "Falling back to WebKit changelog loader after direct changelog fetch failed")
      self.webChangelogReleaseNotes(
        from: urls, versionPrefix: versionPrefix, allowsLatestFallback: allowsLatestFallback,
        requestID: requestID, with: completion)
    }
  }

  private func webChangelogReleaseNotes(
    from urls: [URL], versionPrefix: String?, allowsLatestFallback: Bool, requestID: UUID,
    with completion: @escaping ResolvedCompletion
  ) {
    var seen = Set<URL>()
    var remainingURLs = urls.filter { ReleaseNotesFetcher.permits($0) && seen.insert($0).inserted }
      .makeIterator()
    var activeAttemptID = UUID()
    var didComplete = false

    func finish(_ releaseNotes: Result<ResolvedReleaseNotes, Error>) {
      guard !didComplete else { return }
      didComplete = true
      self.webContentLoader?.cancel()
      completion(releaseNotes)
    }

    func loadNext() {
      guard let url = remainingURLs.next() else {
        finish(.failure(LatestError.releaseNotesUnavailable))
        return
      }

      let attemptID = UUID()
      activeAttemptID = attemptID

      activeWebContentLoader.load(
        from: url,
        extractContent: { @concurrent html in
          guard !Task.isCancelled else { return nil }
          return ReleaseNotesMarkup.relevantChangelogText(
            fromHTML: html, version: versionPrefix, pageURL: url,
            allowFirstSectionFallback: allowsLatestFallback)
        }
      ) { [self] result in
        guard self.isCurrentRequest(requestID), activeAttemptID == attemptID, !didComplete else {
          return
        }

        switch result {
        case .success(let text):
          self.currentReleaseNotesTask?.cancel()
          self.currentReleaseNotesTask = Task { [weak self] in
            guard let self else { return }
            let releaseNotes = await ReleaseNotesMarkup.attributedStringByPreparingOffMain(
              from: text, baseURL: url, relevantVersion: nil)
            guard !Task.isCancelled,
              self.isCurrentRequest(requestID),
              activeAttemptID == attemptID,
              !didComplete
            else { return }
            if case .success(let content) = releaseNotes {
              finish(
                .success(
                  ResolvedReleaseNotes(content: content, quality: .genuine, provenance: .webKit)))
            } else {
              loadNext()
            }
          }
        case .failure:
          self.currentReleaseNotesTask?.cancel()
          loadNext()
        }
      }
    }

    loadNext()
  }

}

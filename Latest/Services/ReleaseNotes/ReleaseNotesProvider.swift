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

/// One selection owns one task, including network, WebKit and catalog fallback.
@MainActor
final class ReleaseNotesProvider {
  typealias ReleaseNotes = Result<ReleaseNotesContent, Error>
  typealias Completion = @MainActor (ReleaseNotes) -> Void
  typealias ResolvedCompletion = @MainActor (Result<ResolvedReleaseNotes, Error>) -> Void

  private let pipeline: ReleaseNotesPipeline
  private let persistentCache: ReleaseNotesPersistentCache
  private let cache = NSCache<ReleaseNotesCacheKey, ResolvedReleaseNotesBox>()
  private var request: Task<Void, Never>?

  init(
    persistentCache: ReleaseNotesPersistentCache = sharedReleaseNotesPersistentCache,
    remote: ReleaseNotesRemote = .shared
  ) {
    pipeline = ReleaseNotesPipeline(remote: remote)
    self.persistentCache = persistentCache
    cache.countLimit = 128
    cache.totalCostLimit = 16 * 1_024 * 1_024
  }

  deinit { request?.cancel() }

  func cancel() {
    request?.cancel()
    request = nil
  }

  func releaseNotes(
    for app: App, cacheKey: ReleaseNotesCacheKey? = nil, with completion: @escaping Completion
  ) {
    resolvedReleaseNotes(for: app, cacheKey: cacheKey) { completion($0.map(\.content)) }
  }

  func resolvedReleaseNotes(
    for app: App, cacheKey: ReleaseNotesCacheKey? = nil,
    with completion: @escaping ResolvedCompletion
  ) {
    cancel()
    if let notes = Self.bundledReleaseNotes(for: app) {
      completion(
        .success(
          ResolvedReleaseNotes(
            content: ReleaseNotesContent(string: notes), quality: .genuine,
            provenance: .bundledFallback)))
      return
    }

    let key = cacheKey ?? ReleaseNotesCacheKey(app: app)
    // Rediscovery can change a source on disk without changing the version or path.
    if let hit = cache.object(forKey: key), hit.app === app {
      completion(.success(hit.value))
      return
    }

    request = Task { [pipeline, persistentCache, cache] in
      let catalog = await ReleaseNotesSourceCatalog.releaseNotes(for: app)
      guard !Task.isCancelled else { return }
      // A self-updated payload can be newer than its installer metadata.
      let localIsNewer = app.remoteVersion.map { app.version.comparisonForUpdate(to: $0) == .newer }
      guard let primary = (localIsNewer == true ? nil : app.releaseNotes) ?? catalog else {
        completion(.failure(LatestError.releaseNotesUnavailable))
        return
      }

      let diskKey = key.persistentIdentifier(catalog: catalog)
      let payload = await persistentCache.payload(forKey: diskKey)
      guard !Task.isCancelled else { return }
      let result: Result<ResolvedReleaseNotes, Error>
      if let payload, let hit = ReleaseNotesPersistentCache.resolvedReleaseNotes(from: payload),
        hit.quality == .genuine, !hit.content.isBlank
      {
        result = .success(hit)
      } else {
        result = await pipeline.resolve(primary, fallback: catalog, for: app)
        guard !Task.isCancelled else { return }
        if case .success(let notes) = result, notes.quality == .genuine {
          let payload = ReleaseNotesPersistentCache.payload(from: notes)
          Task { await persistentCache.store(payload, forKey: diskKey) }
        }
      }

      // Retry approximate matches and metadata when the primary source recovers.
      if case .success(let notes) = result, notes.quality == .genuine {
        cache.setObject(
          ResolvedReleaseNotesBox(notes, for: app), forKey: key,
          cost: notes.content.length * 2)
      }
      completion(result)
    }
  }
}

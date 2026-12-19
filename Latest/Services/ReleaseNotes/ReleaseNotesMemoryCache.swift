//
//  ReleaseNotesMemoryCache.swift
//  Latest
//
//  Structural split from the original implementation.
//
//  Fork contributions © 2026 ertyoii. First committed in this fork 2026-08-29.
//  Licensed under GPL-3.0; see LICENSE.md.

import Foundation

/// Readers can stop waiting independently. The shared request still fills the cache.
actor ReleaseNotesResponseCache<Value: Sendable> {
  private var entries = ExpiringCache<URL, Result<Value, FetchHTMLError>>(
    countLimit: 128, costLimit: 8 * 1_024 * 1_024)
  private var requests = [URL: Task<Value, Error>]()
  private let lifetime: Duration
  private let failureLifetime: Duration?
  private let cost: @Sendable (Value) -> Int

  init() where Value == String {
    lifetime = .seconds(30 * 60)
    failureLifetime = .seconds(5 * 60)
    cost = { $0.utf8.count }
  }

  init() where Value == Data {
    lifetime = .seconds(15 * 60)
    failureLifetime = nil
    cost = { $0.count }
  }

  func value(for url: URL, loader: @escaping @Sendable () async throws -> Value) async throws
    -> Value
  {
    try Task.checkCancellation()
    if let hit = entries.value(for: url) { return try hit.get() }
    if let task = requests[url] { return try await task.valueUnlessCancelled() }

    let task = Task {
      defer { requests[url] = nil }
      do {
        let value = try await loader()
        entries.store(.success(value), for: url, lifetime: lifetime, cost: cost(value))
        return value
      } catch {
        if let failureLifetime, !(error is CancellationError),
          (error as? URLError)?.code != .cancelled
        {
          let failure = error as? FetchHTMLError ?? .fetchFailed
          entries.store(.failure(failure), for: url, lifetime: failureLifetime)
        }
        throw error
      }
    }
    requests[url] = task
    return try await task.valueUnlessCancelled()
  }
}

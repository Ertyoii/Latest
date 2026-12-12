//
//  ReleaseNotesMemoryCache.swift
//  Latest
//
//  Structural split from the original implementation.
//
//  Fork contributions © 2026 ertyoii. First committed in this fork 2026-08-29.
//  Licensed under GPL-3.0; see LICENSE.md.

import Foundation

actor ReleaseNotesGitHubCache {
  private var entries = ExpiringCache<URL, Data>(countLimit: 128, costLimit: 8 * 1_024 * 1_024)
  private var inFlightTasks = [URL: Task<Data, Error>]()

  func data(for url: URL, loader: @escaping @Sendable () async throws -> Data) async throws -> Data
  {
    try Task.checkCancellation()
    if let hit = entries.value(for: url) { return hit }
    if let task = inFlightTasks[url] {
      return try await task.valueUnlessCancelled()
    }

    let task = Task {
      defer { inFlightTasks[url] = nil }
      let data = try await loader()
      entries.store(data, for: url, lifetime: .seconds(15 * 60), cost: data.count)
      return data
    }
    inFlightTasks[url] = task
    return try await task.valueUnlessCancelled()
  }

}

actor ReleaseNotesHTMLCache {
  private var entries = ExpiringCache<URL, Result<String, FetchHTMLError>>(
    countLimit: 128, costLimit: 8 * 1_024 * 1_024)
  private var inFlightTasks = [URL: Task<String, Error>]()
  private let failedResponseLifetime = Duration.seconds(5 * 60)

  func html(for url: URL, loader: @escaping @Sendable () async throws -> String) async throws
    -> String
  {
    try Task.checkCancellation()
    if let hit = entries.value(for: url) { return try hit.get() }
    if let task = inFlightTasks[url] {
      return try await task.valueUnlessCancelled()
    }

    let task = Task {
      defer { inFlightTasks[url] = nil }
      do {
        let html = try await loader()
        entries.store(.success(html), for: url, lifetime: .seconds(30 * 60), cost: html.utf8.count)
        return html
      } catch  where error is CancellationError || (error as? URLError)?.code == .cancelled {
        // Cancellation says nothing about the resource; a later request must be able to retry.
        throw error
      } catch FetchHTMLError.unusableText {
        entries.store(.failure(.unusableText), for: url, lifetime: failedResponseLifetime)
        throw FetchHTMLError.unusableText
      } catch {
        entries.store(.failure(.fetchFailed), for: url, lifetime: failedResponseLifetime)
        throw error
      }
    }
    inFlightTasks[url] = task
    return try await task.valueUnlessCancelled()
  }

}

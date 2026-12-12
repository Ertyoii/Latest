//
//  IconCache.swift
//  Latest
//
//  Created by Max Langer on 12.08.18.
//  Copyright © 2018 Max Langer. All rights reserved.
//

import AppKit
import UniformTypeIdentifiers

@MainActor
final class IconCache {
  static let shared = IconCache()

  struct Key: Hashable, Sendable {
    let url: URL
    let identifier: String
    let modificationDate: Date
    let version: Version

    init(_ app: App) {
      url = app.fileURL
      identifier = app.bundleIdentifier
      modificationDate = app.bundle.modificationDate
      version = app.version
    }
  }

  @MainActor
  final class Icon {
    let key: Key
    let image: NSImage

    init(key: Key, image: NSImage) {
      self.key = key
      self.image = image
    }
  }

  @MainActor
  private final class Request {
    let key: Key
    let task: Task<Icon?, Never>
    var readers = 0

    init(key: Key, task: Task<Icon?, Never>) {
      self.key = key
      self.task = task
    }
  }

  private let cache = NSCache<NSURL, Icon>()
  private let read: @MainActor (URL) async -> NSImage?
  private var pending = [URL: Request]()
  private(set) lazy var placeholder = NSWorkspace.shared.icon(for: .applicationBundle)

  private convenience init() {
    let reader = IconReader()
    self.init { @MainActor url in await reader.read(at: url) }
  }

  init(read: @escaping @MainActor (URL) async -> NSImage?) {
    self.read = read
    cache.countLimit = 256
    cache.totalCostLimit = 64 * 1_024 * 1_024
  }

  func cachedIcon(for key: Key) -> Icon? {
    guard let icon = cache.object(forKey: key.url as NSURL), icon.key == key else { return nil }
    return icon
  }

  /// A visible row and the header often request one file in the same frame.
  /// A reader leaving the screen must not cancel another reader's request.
  func icon(for key: Key) async -> Icon? {
    guard !Task.isCancelled else { return nil }
    if let cached = cachedIcon(for: key) { return cached }
    let request: Request
    if let existing = pending[key.url], existing.key == key {
      request = existing
    } else {
      pending[key.url]?.task.cancel()
      let task = Task { [weak self, read] () -> Icon? in
        guard !Task.isCancelled else { return nil }
        let image = await read(key.url)
        guard !Task.isCancelled, let self else { return nil }
        self.pending[key.url] = nil
        guard let image else { return nil }
        let size = image.size
        let cost = size.width * size.height * 4
        guard size.width > 0, size.height > 0, cost.isFinite else { return nil }
        let icon = Icon(key: key, image: image)
        if cost <= CGFloat(self.cache.totalCostLimit) {
          self.cache.setObject(icon, forKey: key.url as NSURL, cost: max(1, Int(cost)))
        }
        return icon
      }
      request = Request(key: key, task: task)
      pending[key.url] = request
    }

    request.readers += 1
    return await withTaskCancellationHandler {
      let result = await request.task.value
      return Task.isCancelled ? nil : result
    } onCancel: {
      Task { @MainActor [weak self] in
        guard let self, self.pending[key.url] === request else { return }
        request.readers -= 1
        if request.readers == 0 {
          request.task.cancel()
          self.pending[key.url] = nil
        }
      }
    }
  }
}

/// Waiting for an icon on a slow volume must not hold up the first frame or input.
private actor IconReader {
  func read(at url: URL) -> sending NSImage? {
    guard !Task.isCancelled else { return nil }
    let path = url.path
    guard FileManager.default.fileExists(atPath: path), !Task.isCancelled else { return nil }
    return NSWorkspace.shared.icon(forFile: path)
  }
}

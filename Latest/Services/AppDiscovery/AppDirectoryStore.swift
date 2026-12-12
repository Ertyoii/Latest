//
//  AppDirectoryStore.swift
//  Latest
//
//  Created by Max Langer on 05.07.24.
//  Copyright © 2024 Max Langer. All rights reserved.
//

import Foundation

typealias AppDirectoryUpdateHandler = @MainActor @Sendable () -> Void

protocol AppDirectoryStoring: AnyObject {
  var URLs: [URL] { get }
  func add(_ urls: [URL])
  func remove(_ url: URL)
  func canRemove(_ url: URL) -> Bool
}

/// Object that takes care of storing and observing application directories.
final class AppDirectoryStore: AppDirectoryStoring {

  private let defaults: UserDefaults
  private let observer: NSKeyValueObservation

  init(userDefaults: UserDefaults = .standard, updateHandler: @escaping AppDirectoryUpdateHandler) {
    defaults = userDefaults
    observer = userDefaults.observe(\.directoryPaths) { _, _ in
      Task { @MainActor in updateHandler() }
    }
  }

  var URLs: [URL] {
    let urls = Self.defaultURLs
    guard let paths = defaults.directoryPaths, !paths.isEmpty else { return urls }
    var known = Set(urls)
    return urls
      + paths.compactMap { path in
        let url = Self.directory(path)
        return known.insert(url).inserted ? url : nil
      }
  }

  private static let defaultURLs: [URL] = {
    let fileManager = FileManager.default
    return [FileManager.SearchPathDomainMask.localDomainMask, .userDomainMask]
      .flatMap { fileManager.urls(for: .applicationDirectory, in: $0) }
      .filter { fileManager.fileExists(atPath: $0.path) }
      .map { directory($0.path) }
  }()

  private static func directory(_ path: String) -> URL {
    URL(filePath: path, directoryHint: .isDirectory).standardizedFileURL
  }

  /// A single preference write starts one discovery pass for the whole selection.
  func add(_ urls: [URL]) {
    guard !urls.isEmpty else { return }
    var paths = defaults.directoryPaths ?? []
    var known = Set(Self.defaultURLs)
    known.formUnion(paths.lazy.map(Self.directory))
    let originalCount = paths.count
    for url in urls where url.isFileURL {
      let directory = Self.directory(url.path)
      if known.insert(directory).inserted { paths.append(directory.path) }
    }
    guard paths.count != originalCount else { return }
    defaults.set(paths, forKey: #keyPath(UserDefaults.directoryPaths))
  }

  func remove(_ url: URL) {
    guard url.isFileURL, let paths = defaults.directoryPaths else { return }
    let directory = Self.directory(url.path)
    guard !Self.defaultURLs.contains(directory) else { return }
    let remaining = paths.filter { Self.directory($0) != directory }
    guard paths.count != remaining.count else { return }
    defaults.set(remaining, forKey: #keyPath(UserDefaults.directoryPaths))
  }

  func canRemove(_ url: URL) -> Bool {
    guard url.isFileURL else { return false }
    let directory = Self.directory(url.path)
    return !Self.defaultURLs.contains(directory)
      && defaults.directoryPaths?.contains { Self.directory($0) == directory } == true
  }
}

extension UserDefaults {
  @objc fileprivate dynamic var directoryPaths: [String]? {
    stringArray(forKey: #keyPath(UserDefaults.directoryPaths))
  }
}

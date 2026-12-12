//
//  SettingsViewModel.swift
//  Latest
//
//  Created by ertyoii on 03.06.26.
//  Copyright © 2026 Max Langer. All rights reserved.
//
//  Fork contributions © 2026 ertyoii. First committed in this fork 2026-06-04.
//  Licensed under GPL-3.0; see LICENSE.md.

import Foundation
import Observation

@MainActor
@Observable
final class SettingsViewModel {
  typealias DirectoryStoreFactory = (@escaping AppDirectoryUpdateHandler) -> any AppDirectoryStoring

  enum Tab: CaseIterable, Hashable {
    case general
    case locations

    var title: String {
      switch self {
      case .general:
        return "General"
      case .locations:
        return "Locations"
      }
    }

  }

  var selectedTab: Tab = .general {
    didSet {
      if selectedTab == .locations && oldValue != .locations { refreshDirectories() }
    }
  }
  private(set) var directoryURLs: [URL] = []
  var selectedDirectory: URL?

  private let settings: any AppListSettingsProviding
  private let directoryStoreFactory: DirectoryStoreFactory
  @ObservationIgnored private lazy var directoryStore = directoryStoreFactory { [weak self] in
    self?.refreshDirectories()
  }

  init(
    settings: any AppListSettingsProviding = AppListSettings.shared,
    directoryStoreFactory: @escaping DirectoryStoreFactory = {
      AppDirectoryStore(updateHandler: $0)
    }
  ) {
    self.settings = settings
    self.directoryStoreFactory = directoryStoreFactory
  }

  var includeAppsWithLimitedSupport: Bool {
    get {
      access(keyPath: \.includeAppsWithLimitedSupport)
      return settings.includeAppsWithLimitedSupport
    }
    set {
      guard settings.includeAppsWithLimitedSupport != newValue else { return }
      withMutation(keyPath: \.includeAppsWithLimitedSupport) {
        settings.includeAppsWithLimitedSupport = newValue
      }
    }

  }

  var includeUnsupportedApps: Bool {
    get {
      access(keyPath: \.includeUnsupportedApps)
      return settings.includeUnsupportedApps
    }
    set {
      guard settings.includeUnsupportedApps != newValue else { return }
      withMutation(keyPath: \.includeUnsupportedApps) {
        settings.includeUnsupportedApps = newValue
      }
    }
  }

  func canRemove(_ url: URL?) -> Bool {
    guard let url else { return false }
    return directoryStore.canRemove(url)
  }

  func addDirectories(_ urls: [URL]) {
    directoryStore.add(urls)
    refreshDirectories()
  }

  func removeSelectedDirectory() {
    guard let selectedDirectory, directoryStore.canRemove(selectedDirectory) else { return }
    directoryStore.remove(selectedDirectory)
    self.selectedDirectory = nil
    refreshDirectories()
  }

  /// Refreshes locations and clears selection when its directory was removed.
  func refreshDirectories() {
    MigrationTelemetry.shared.measureSettingsRefresh {
      let urls = directoryStore.URLs
      if urls != directoryURLs { directoryURLs = urls }
      if let selectedDirectory, !directoryURLs.contains(selectedDirectory) {
        self.selectedDirectory = nil
      }
    }
  }
}

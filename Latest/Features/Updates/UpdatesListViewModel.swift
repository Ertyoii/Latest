//
//  UpdatesListViewModel.swift
//  Latest
//
//  Created by ertyoii on 31.05.26.
//  Copyright © 2026 Max Langer. All rights reserved.
//
//  Fork contributions © 2026 ertyoii. First committed in this fork 2026-06-04.
//  Licensed under GPL-3.0; see LICENSE.md.

import Foundation
import Observation

@MainActor
@Observable
final class UpdatesListViewModel {
  /// Keep the query and visible rows independently observable. A keystroke
  /// that leaves all rows in place only changes the search field.
  private(set) var snapshot: AppListSnapshot
  private(set) var visibleRows: AppListSnapshot.Rows
  private(set) var searchQuery = ""
  private var counts: AvailableUpdateCounts
  @ObservationIgnored private var badgeCount: Int?
  var hasUpdatesAvailable: Bool { counts.bulk > 0 }

  // App equality omits remote metadata. Compare identity when changing selection.
  private struct Selection {
    let app: App?
    var keyboard: Bool
  }
  private var selection = Selection(app: nil, keyboard: false)
  var selectedApp: App? {
    get { selection.app }
    set { setSelection(newValue, keyboard: false) }
  }
  var isKeyboardSelection: Bool { selection.keyboard }

  private func setSelection(_ app: App?, keyboard: Bool) {
    guard app !== selection.app || keyboard != selection.keyboard else { return }
    selection = Selection(app: app, keyboard: keyboard)
  }

  struct ListPreferences: Equatable {
    let sortOrder: AppListSettings.SortOptions
    let showInstalled: Bool
    let showIgnored: Bool
    let includeUnsupported: Bool
    let includeLimited: Bool

    @MainActor
    init(_ settings: any AppListSettingsProviding) {
      sortOrder = settings.sortOrder
      showInstalled = settings.showInstalledUpdates
      showIgnored = settings.showIgnoredUpdates
      includeUnsupported = settings.includeUnsupportedApps
      includeLimited = settings.includeAppsWithLimitedSupport
    }
  }

  private(set) var preferences: ListPreferences
  @ObservationIgnored private var observationTasks = [Task<Void, Never>]()
  private let settings: any AppListSettingsProviding
  private let appProvider: any AppProviding
  private let workspace: any ApplicationWorkspace
  let updating: any AppUpdating

  init(
    snapshot: AppListSnapshot? = nil,
    settings: any AppListSettingsProviding = AppListSettings.shared,
    appProvider: any AppProviding = UpdateCheckCoordinator.shared.appProvider,
    workspace: any ApplicationWorkspace = MacApplicationWorkspace.shared,
    updating: any AppUpdating = AppUpdateService.shared
  ) {
    self.settings = settings
    self.preferences = ListPreferences(settings)
    self.appProvider = appProvider
    self.workspace = workspace
    self.updating = updating
    let initial =
      snapshot
      ?? AppListSnapshot(
        withApps: [],
        filterQuery: nil,
        settings: settings
      )
    self.snapshot = initial
    self.visibleRows = initial.rows
    self.searchQuery = initial.filterQuery ?? ""
    self.counts = appProvider.updateCounts
    updateDockBadge()
  }

  func startObserving() {
    guard observationTasks.isEmpty else { return }
    let settings = settings
    let appProvider = appProvider

    observationTasks = [
      Task { [weak self] in
        for await _ in settings.updates() {
          guard !Task.isCancelled, let self else { break }
          let preferences = ListPreferences(settings)
          guard preferences != self.preferences else { continue }
          self.preferences = preferences
          self.refreshSnapshot()
        }
      },
      Task { [weak self] in
        for await update in appProvider.updates() {
          guard !Task.isCancelled, let self else { break }
          self.replaceSnapshot(
            with: AppListSnapshot(
              withApps: update.apps,
              filterQuery: self.normalizedSearchQuery,
              settings: self.settings,
              checkingGeneration: update.checkingGeneration
            ))
          self.maintainSelectionAfterSnapshotChange()
          self.counts = AvailableUpdateCounts(update.apps)
          self.updateDockBadge()
        }
      },
    ]
  }

  func stopObserving() {
    observationTasks.forEach { $0.cancel() }
    observationTasks.removeAll()
  }

  func setSearchQuery(_ query: String) {
    guard query != searchQuery else { return }
    searchQuery = query
    let filteredSnapshot = MigrationTelemetry.shared.measureFilter(rowCount: snapshot.entries.count)
    {
      snapshot.refiltered(with: normalizedSearchQuery)
    }
    replaceSnapshot(with: filteredSnapshot)
    maintainSelectionAfterSnapshotChange()
  }

  func select(_ app: App?, isKeyboardSelection: Bool = false) {
    guard app?.identifier != selectedApp?.identifier else {
      // A click confirms a row reached by keyboard, even when the clicked
      // view still carries an older object for that installation.
      if self.isKeyboardSelection && !isKeyboardSelection {
        setSelection(selectedApp, keyboard: false)
      }
      return
    }
    if let app, app !== selectedApp {
      MigrationTelemetry.shared.selectionStarted(appName: app.name)
    }
    setSelection(app, keyboard: isKeyboardSelection)
  }

  func update(_ app: App) {
    updating.update(app)
  }

  func open(_ app: App) {
    workspace.openApplication(at: app.fileURL)
  }

  func revealInFinder(_ app: App) {
    workspace.revealInFinder([app.fileURL])
  }

  func setIgnored(_ ignored: Bool, for app: App) {
    appProvider.setIgnoredState(ignored, for: app)
  }

  var showsSupportStatus: Bool {
    preferences.includeLimited || preferences.includeUnsupported
  }

  private var normalizedSearchQuery: String? {
    searchQuery.isEmpty ? nil : searchQuery
  }

  private func refreshSnapshot() {
    replaceSnapshot(with: snapshot.updated(with: normalizedSearchQuery))
    maintainSelectionAfterSnapshotChange()
    updateDockBadge()
  }

  private func replaceSnapshot(with snapshot: AppListSnapshot) {
    self.snapshot = snapshot
    if visibleRows !== snapshot.rows { visibleRows = snapshot.rows }
    MigrationTelemetry.shared.snapshotCommitted(
      rowCount: snapshot.entries.count,
      appCount: snapshot.apps.count
    )
  }

  private func maintainSelectionAfterSnapshotChange() {
    if let selectedApp, let parent = snapshot.parent(of: selectedApp),
      snapshot.firstIndex(of: parent) != nil
    {
      setSelection(parent, keyboard: isKeyboardSelection)
      return
    }
    if let selectedApp,
      snapshot.firstIndex(of: selectedApp) != nil
    {
      let refreshedApp = snapshot.app(withIdentifier: selectedApp.identifier)
      if refreshedApp !== selectedApp {
        setSelection(refreshedApp, keyboard: isKeyboardSelection)
      }
      return
    }

    selectedApp = snapshot.sections.first?.apps.first
  }

  private func updateDockBadge() {
    let count = preferences.includeLimited ? counts.total : counts.builtIn
    guard count != badgeCount else { return }
    badgeCount = count
    workspace.setDockBadge(count == 0 ? nil : count.formatted(.number.grouping(.never)))
  }
}

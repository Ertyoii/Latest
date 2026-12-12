//
//  AppDependencyBoundaryTest.swift
//  Latest Tests
//
//  Copyright © 2026 Max Langer. All rights reserved.
//
//  Fork contributions © 2026 ertyoii. First committed in this fork 2026-08-29.
//  Licensed under GPL-3.0; see LICENSE.md.

import Observation
import Synchronization
import XCTest

@testable import Latest

@MainActor
final class AppDependencyBoundaryTest: XCTestCase {
  func testBulkExternalAppStoreUpdatesOpenStoreOnceWithoutPreparingHelper() {
    let apps = ["Wrapped One", "Wrapped Two"].map {
      makeTestApp(
        name: $0, version: "1", remoteVersion: "2",
        updateAction: .external(label: "App Store") { _ in })
    }
    let (service, _, workspace, updating) = bulkService(apps: apps)
    service.updateAll()
    XCTAssertEqual(
      workspace.openedURLs.map(\.absoluteString), ["macappstore://apps.apple.com/updates"])
    XCTAssertTrue(updating.updatedNames.isEmpty)
  }

  func testBulkManualPreferenceAppliesToPreviouslyCheckedNativeApps() {
    let app = makeTestApp(name: "Native", version: "1", remoteVersion: "2")
    let (service, store, workspace, updating) = bulkService(apps: [app])
    store.alwaysUsesManualUpdates = true
    service.updateAll()
    XCTAssertEqual(workspace.openedURLs.count, 1)
    XCTAssertTrue(updating.updatedNames.isEmpty)
    store.alwaysUsesManualUpdates = false
    service.updateAll()
    XCTAssertEqual(updating.updatedNames, ["Native"])
    XCTAssertEqual(
      workspace.openedURLs.count, 1,
      "Enabling native updates needs no additional store launch or rescan")
  }

  func testBulkMixedAppStoreActionsEnqueueOnlyNativeUpdates() {
    let native = makeTestApp(name: "Native", version: "1", remoteVersion: "2")
    let wrapped = makeTestApp(
      name: "Wrapped", version: "1", remoteVersion: "2",
      updateAction: .external(label: "App Store") { _ in })
    let (service, _, workspace, updating) = bulkService(apps: [native, wrapped])
    service.updateAll()
    XCTAssertEqual(workspace.openedURLs.count, 1)
    XCTAssertEqual(updating.updatedNames, ["Native"])
    service.updateAll()
    XCTAssertEqual(updating.updatedNames, ["Native"])
  }

  private func bulkService(apps: [App]) -> (
    UpdateCheckingService, StubAppStoreService, StubApplicationWorkspace, BulkUpdating
  ) {
    let store = StubAppStoreService()
    let workspace = StubApplicationWorkspace()
    let updating = BulkUpdating()
    let service = UpdateCheckingService(
      coordinator: StubCheckCoordinator(apps: apps), appStoreUpdateService: store,
      workspace: workspace, updating: updating)
    return (service, store, workspace, updating)
  }

  func testUpdatesListViewModelDoesNotRebuildSnapshotForDuplicateSearchAction() throws {
    let viewModel = UpdatesListViewModel(settings: try isolatedAppListSettings(for: self))

    viewModel.setSearchQuery("latest")
    XCTAssertEqual(viewModel.snapshot.filterQuery, "latest")
    withObservationTracking {
      _ = viewModel.snapshot
    } onChange: {
      XCTFail("Repeating the query must leave the snapshot alone")
    }
    viewModel.setSearchQuery("latest")
  }

  func testTypingOnlyInvalidatesRowsWhenTheVisibleAppsChange() throws {
    let settings = try isolatedAppListSettings(for: self)
    let apps = ["Editor One", "Editor Two"].map { makeTestApp(name: $0, version: "1") }
    let model = UpdatesListViewModel(
      snapshot: AppListSnapshot(withApps: apps, filterQuery: nil, settings: settings),
      settings: settings, appProvider: StubAppProvider(apps: apps),
      workspace: StubApplicationWorkspace())
    model.select(apps[0])
    let changes = Mutex(0)
    let initial = withObservationTracking {
      model.visibleRows
    } onChange: {
      changes.withLock { $0 += 1 }
    }
    withObservationTracking {
      _ = model.selectedApp
      _ = model.hasUpdatesAvailable
      _ = model.showsSupportStatus
    } onChange: {
      XCTFail("Typing with the current selection intact must not invalidate details or commands")
    }
    for query in ["E", "Ed", "Editor"] {
      model.setSearchQuery(query)
      XCTAssertEqual(model.searchQuery, query)
      XCTAssertTrue(model.visibleRows === initial)
      XCTAssertEqual(changes.withLock { $0 }, 0)
    }
    model.setSearchQuery("Editor One")
    XCTAssertEqual(changes.withLock { $0 }, 1)
    XCTAssertEqual(model.visibleRows.sections.first?.apps.map(\.name), ["Editor One"])
    model.setSearchQuery("")
    XCTAssertEqual(
      model.visibleRows.sections.first?.apps.map(\.name), ["Editor One", "Editor Two"])
  }

  func testSidebarGeometryIncludesHeaderGapsAfterFiltering() throws {
    let settings = try isolatedAppListSettings(for: self)
    settings.showIgnoredUpdates = true
    let apps = [
      makeTestApp(name: "One", version: "1", remoteVersion: "2"),
      makeTestApp(name: "Other", version: "1"),
      makeTestApp(name: "Ignored", version: "1").with(ignoredState: true),
      makeTestApp(name: "Two", version: "1", remoteVersion: "2"),
    ]
    let source = AppListSnapshot(withApps: apps, filterQuery: nil, settings: settings)
    XCTAssertEqual(source.sections.count, 3)
    for query in ["", "One", "Other", "o", "missing"] {
      let snapshot = source.refiltered(with: query)
      let layout = SidebarLayout(sections: snapshot.sections)
      var y: CGFloat = 0
      for (index, entry) in snapshot.entries.enumerated() {
        if case .section = entry {
          y += VisualMetrics.sectionHeaderHeight + VisualMetrics.sectionHeaderSpacing
        } else {
          let frame = layout.frame(forAppAt: index)
          XCTAssertEqual(frame.minY, y)
          XCTAssertEqual(frame.height, VisualMetrics.appRowHeight)
          y += VisualMetrics.appRowHeight
        }
      }
      XCTAssertEqual(layout.contentHeight, y)
    }
  }

  func testRefreshingOneRowDoesNotInvalidateItsSelectionOrAnUnchangedRow() {
    let app = makeTestApp(name: "Editor", version: "1", remoteVersion: "2")
    let updated = makeTestApp(name: "Editor", version: "1", remoteVersion: "3")
    let changed = UpdateRowState(app: app)
    let other = UpdateRowState(app: makeTestApp(name: "Other", version: "1"))
    changed.style = .active
    withObservationTracking {
      _ = other.app
      _ = changed.style
    } onChange: {
      XCTFail("Unchanged row or selection was invalidated")
    }
    let publications = Mutex(0)
    withObservationTracking {
      _ = changed.app
    } onChange: {
      publications.withLock { $0 += 1 }
    }
    changed.refresh(with: app)
    other.refresh(with: other.app)
    XCTAssertEqual(publications.withLock { $0 }, 0)
    changed.refresh(with: updated)
    XCTAssertEqual(publications.withLock { $0 }, 1)
    XCTAssertTrue(changed.app === updated)
    XCTAssertTrue(changed.isSelected)
  }

  func testDockAndCommandsUseUnfilteredCountsAndSkipRepeatingTheSameBadge() async throws {
    let (settings, defaults, suite) = try makeSettings()
    defer { defaults.removePersistentDomain(forName: suite) }
    let store = AppDataStore(userDefaults: defaults)
    let workspace = StubApplicationWorkspace()
    let external = makeApp(source: .sparkle).bundle
    let native = makeTestApp(name: "Native", version: "1").bundle
    func publish(_ bundle: App.Bundle, action: App.Update.Action) {
      let update = App.Update(
        app: bundle, remoteVersion: Version(versionNumber: "2", buildNumber: nil),
        minimumOSVersion: nil, source: bundle.source, date: nil, releaseNotes: nil,
        updateAction: action)
      _ = store.set(.success(update), for: bundle)
      store.publishCurrentApps()
    }
    publish(external, action: .external(label: "Website") { _ in })
    let model = UpdatesListViewModel(settings: settings, appProvider: store, workspace: workspace)
    model.startObserving()
    defer { model.stopObserving() }
    func waitFor(_ ready: () -> Bool) async throws {
      let deadline = ContinuousClock.now + .seconds(2)
      while !ready(), ContinuousClock.now < deadline { try await Task.sleep(for: .milliseconds(5)) }
      XCTAssertTrue(ready())
    }
    try await waitFor { model.snapshot.apps.count == 1 }
    XCTAssertFalse(model.hasUpdatesAvailable)
    model.setSearchQuery("No such app")
    XCTAssertTrue(model.visibleRows.entries.isEmpty)
    publish(native, action: .builtIn { _ in })
    try await waitFor { model.hasUpdatesAvailable }
    XCTAssertEqual(workspace.badgeLabels, ["1", "2"])
    settings.includeAppsWithLimitedSupport = false
    try await waitFor { !model.preferences.includeLimited }
    settings.sortOrder = .name
    try await waitFor { model.preferences.sortOrder == .name }
    XCTAssertEqual(workspace.badgeLabels, ["1", "2", "1"])
    _ = store.set(nil, for: native)
    store.publishCurrentApps()
    try await waitFor { !model.hasUpdatesAvailable }
    XCTAssertEqual(workspace.badgeLabels, ["1", "2", "1", nil])
  }

  func testSnapshotUsesInjectedSettingsInsteadOfGlobalPreferences() throws {
    let (settings, defaults, suiteName) = try makeSettings()
    defer { defaults.removePersistentDomain(forName: suiteName) }
    settings.includeUnsupportedApps = false

    let app = makeApp(source: .none)
    let hidden = AppListSnapshot(
      withApps: [app],
      filterQuery: nil,
      settings: settings
    )
    XCTAssertTrue(hidden.apps.isEmpty == false)
    XCTAssertTrue(hidden.sections.isEmpty)

    settings.includeUnsupportedApps = true
    let visible = hidden.updated(with: nil)
    XCTAssertEqual(visible.sections.flatMap(\.apps), [app])
  }

  func testUpdatesViewModelRoutesWorkspaceAndStoreActionsThroughInjectedBoundaries() throws {
    let (settings, defaults, suiteName) = try makeSettings()
    defer { defaults.removePersistentDomain(forName: suiteName) }
    let app = makeApp(source: .sparkle)
    let provider = StubAppProvider(apps: [app])
    let workspace = StubApplicationWorkspace()
    let viewModel = UpdatesListViewModel(
      snapshot: AppListSnapshot(withApps: [app], filterQuery: nil, settings: settings),
      settings: settings,
      appProvider: provider,
      workspace: workspace
    )

    viewModel.open(app)
    viewModel.revealInFinder(app)
    viewModel.setIgnored(true, for: app)

    XCTAssertEqual(workspace.openedApplicationURLs, [app.fileURL])
    XCTAssertEqual(workspace.revealedURLs, [[app.fileURL]])
    XCTAssertEqual(provider.ignoredChanges.count, 1)
    XCTAssertEqual(provider.ignoredChanges.first?.ignored, true)
    XCTAssertEqual(provider.ignoredChanges.first?.app, app)
  }

  func testSelectedAppUsesFreshObjectAfterProviderRefresh() throws {
    let (settings, defaults, suiteName) = try makeSettings()
    defer { defaults.removePersistentDomain(forName: suiteName) }
    settings.showInstalledUpdates = true
    let original = makeApp(source: .sparkle)
    let refreshed = original.with(ignoredState: true)
    settings.showIgnoredUpdates = true
    let viewModel = UpdatesListViewModel(
      snapshot: AppListSnapshot(withApps: [original], filterQuery: nil, settings: settings),
      settings: settings,
      appProvider: StubAppProvider(apps: [refreshed]),
      workspace: StubApplicationWorkspace()
    )
    viewModel.select(original)
    let selectionRefreshed = expectation(description: "Selected app refreshed")
    let observedSelection = withObservationTracking {
      viewModel.selectedApp
    } onChange: {
      selectionRefreshed.fulfill()
    }
    XCTAssertTrue(observedSelection === original)
    viewModel.startObserving()
    defer {
      viewModel.stopObserving()
    }
    wait(for: [selectionRefreshed], timeout: 2)
    XCTAssertTrue(viewModel.selectedApp === refreshed)
  }

  func testCommandsUseInjectedPreferencesAndWorkspace() throws {
    let (settings, defaults, suiteName) = try makeSettings()
    defer { defaults.removePersistentDomain(forName: suiteName) }
    let workspace = StubApplicationWorkspace()
    let checking = StubUpdateCheckingCommands()
    let commands = AppCommands(
      updateCheckingService: checking,
      updatesListViewModel: UpdatesListViewModel(
        settings: settings,
        appProvider: StubAppProvider(apps: []),
        workspace: workspace
      ),
      searchFocusController: SearchFocusController(),
      settings: settings,
      workspace: workspace
    )

    commands.reload()
    commands.changeSortOrder(.name)
    commands.showInstalledUpdates.toggle()
    commands.visitWebsite()

    XCTAssertEqual(checking.checkCount, 1)
    XCTAssertEqual(settings.sortOrder, .name)
    XCTAssertFalse(settings.showInstalledUpdates)
    XCTAssertEqual(
      workspace.openedURLs.map(\.absoluteString), ["https://github.com/Ertyoii/Latest"])
  }

  func testAppUpdateActionOpensForkReleases() {
    let workspace = StubApplicationWorkspace()
    let controller = AppUpdateController(workspace: workspace)

    controller.checkForAppUpdates()

    XCTAssertEqual(
      workspace.openedURLs.map(\.absoluteString), ["https://github.com/Ertyoii/Latest/releases"])
    XCTAssertNil(Bundle.main.object(forInfoDictionaryKey: "SUFeedURL"))
  }

  private func makeSettings() throws -> (AppListSettings, UserDefaults, String) {
    let suiteName = "AppDependencyBoundaryTest.\(UUID().uuidString)"
    let defaults = try XCTUnwrap(UserDefaults(suiteName: suiteName))
    defaults.removePersistentDomain(forName: suiteName)
    return (AppListSettings(userDefaults: defaults), defaults, suiteName)
  }

  private func makeApp(source: App.Source) -> App {
    let bundle = App.Bundle(
      version: Version(versionNumber: "1.0", buildNumber: "1"),
      name: "Fixture",
      bundleIdentifier: "com.example.fixture",
      fileURL: URL(fileURLWithPath: "/Applications/Fixture.app", isDirectory: true),
      source: source,
      modificationDate: .distantPast
    )
    return App(bundle: bundle, update: nil, isIgnored: false)
  }
}

private final class StubAppProvider: AppProviding {
  struct IgnoredChange {
    let ignored: Bool
    let app: App
  }

  let apps: [App]
  private(set) var ignoredChanges = [IgnoredChange]()

  init(apps: [App]) {
    self.apps = apps
  }

  var updateCounts: AvailableUpdateCounts { AvailableUpdateCounts(apps) }

  var updatableApps: [App] {
    apps.filter { $0.updateAvailable && $0.usesBuiltInUpdater && !$0.isIgnored }
  }

  @MainActor
  func updates() -> AsyncStream<AppListUpdate> {
    AsyncStream { continuation in
      continuation.yield(AppListUpdate(apps: apps, checkingGeneration: nil))
      continuation.finish()
    }
  }

  func setIgnoredState(_ ignored: Bool, for app: App) {
    ignoredChanges.append(IgnoredChange(ignored: ignored, app: app))
  }
}

@MainActor
final class StubApplicationWorkspace: ApplicationWorkspace {
  private(set) var openedApplicationURLs = [URL]()
  private(set) var revealedURLs = [[URL]]()
  private(set) var openedURLs = [URL]()
  private(set) var badgeLabels = [String?]()

  func openApplication(at url: URL) {
    openedApplicationURLs.append(url)
  }

  func revealInFinder(_ urls: [URL]) {
    revealedURLs.append(urls)
  }

  func open(_ url: URL) {
    openedURLs.append(url)
  }

  func setDockBadge(_ label: String?) {
    badgeLabels.append(label)
  }
}

@MainActor
private final class StubUpdateCheckingCommands: UpdateCheckingCommandHandling {
  private(set) var checkCount = 0
  func checkForUpdates() { checkCount += 1 }
  func updateAll() {}
}

private final class StubCheckCoordinator: UpdateCheckCoordinating {
  let appProvider: any AppProviding
  @MainActor var progressDelegate: (any UpdateCheckProgressReporting)?
  init(apps: [App]) { appProvider = StubAppProvider(apps: apps) }
  @MainActor func run(hardRefresh: Bool) {}
}

@MainActor
private final class StubAppStoreService: AppStoreUpdateServicing {
  var alwaysUsesManualUpdates = false
}

private final class BulkUpdating: AppUpdating {
  private let names = Mutex<[String]>([])
  var updatedNames: [String] { names.withLock { $0 } }
  func isUpdating(_ app: App) -> Bool { names.withLock { $0.contains(app.name) } }
  func update(_ app: App, isBulkUpdate: Bool) { names.withLock { $0.append(app.name) } }
  func cancel(_ app: App) {}
  @MainActor func retryTermination(_ app: App) {}
  func state(for identifier: App.Bundle.Identifier) -> UpdateProgressState { .none }
  @MainActor func states(for identifier: App.Bundle.Identifier) -> AsyncStream<UpdateProgressState>
  { AsyncStream { $0.finish() } }
  @MainActor func stateChanges(for identifier: App.Bundle.Identifier) -> UpdateStateFeed {
    (.none, states(for: identifier))
  }
}

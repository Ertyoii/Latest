// Fork contributions © 2026 ertyoii. Licensed under GPL-3.0; see LICENSE.md.

import AppKit
import SwiftUI
import XCTest

@testable import Latest

final class LocationsTableTest: XCTestCase {
  @MainActor
  func testAddingFoldersStartsOneDiscoveryAndSkipsAliasesAndNoOps() async throws {
    let suite = "LatestTests.Locations.\(UUID().uuidString)"
    let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
    defer { defaults.removePersistentDomain(forName: suite) }
    var discoveries = 0
    let discovery = AppDirectoryStore(userDefaults: defaults) { discoveries += 1 }
    var createdSettingsStore = false
    let model = SettingsViewModel(
      settings: AppListSettings(userDefaults: defaults),
      directoryStoreFactory: { handler in
        createdSettingsStore = true
        return AppDirectoryStore(userDefaults: defaults, updateHandler: handler)
      })
    XCTAssertFalse(createdSettingsStore)
    model.selectedTab = .locations
    XCTAssertTrue(createdSettingsStore)
    let initial = discovery.URLs
    XCTAssertEqual(model.directoryURLs, initial)
    let primary = try XCTUnwrap(initial.first)
    let first = URL(filePath: "/Volumes/A", directoryHint: .isDirectory)
    let second = URL(filePath: "/Volumes/B", directoryHint: .isDirectory)
    let alias = URL(filePath: "/Volumes/Other/../A", directoryHint: .notDirectory)
    model.addDirectories([first, alias, primary, second, first])
    XCTAssertEqual(model.directoryURLs, initial + [first, second])
    XCTAssertEqual(defaults.stringArray(forKey: "directoryPaths"), [first.path, second.path])
    XCTAssertFalse(model.canRemove(primary))
    XCTAssertTrue(model.canRemove(alias))
    model.addDirectories([primary, second, alias])
    discovery.remove(primary)
    discovery.remove(URL(filePath: "/Volumes/Missing", directoryHint: .isDirectory))
    try await waitUntil { discoveries > 0 }
    XCTAssertEqual(discoveries, 1)

    model.selectedDirectory = first
    discovery.remove(alias)
    try await waitUntil { model.selectedDirectory == nil && discoveries > 1 }
    XCTAssertEqual(discoveries, 2)
    XCTAssertEqual(model.directoryURLs, initial + [second])
    model.selectedDirectory = second
    model.removeSelectedDirectory()
    XCTAssertEqual(discovery.URLs, initial)
    XCTAssertNil(model.selectedDirectory)
  }

  @MainActor
  func testRemovingFolderAlsoRemovesLegacyAliasesButPreservesOtherPaths() throws {
    let suite = "LatestTests.Locations.\(UUID().uuidString)"
    let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
    defer { defaults.removePersistentDomain(forName: suite) }
    let store = AppDirectoryStore(userDefaults: defaults) {}
    let initial = store.URLs
    let first = URL(filePath: "/Volumes/A", directoryHint: .isDirectory)
    let second = URL(filePath: "/Volumes/B", directoryHint: .isDirectory)
    defaults.set(["/Volumes/A/", "/Volumes/../Volumes/B", "/Volumes/A"], forKey: "directoryPaths")
    XCTAssertEqual(store.URLs, initial + [first, second])
    store.remove(first)
    XCTAssertEqual(store.URLs, initial + [second])
    XCTAssertEqual(defaults.stringArray(forKey: "directoryPaths"), ["/Volumes/../Volumes/B"])
  }

  @MainActor
  private func waitUntil(_ condition: () -> Bool) async throws {
    let deadline = ContinuousClock.now + .seconds(2)
    while !condition(), ContinuousClock.now < deadline {
      try await Task.sleep(for: .milliseconds(5))
    }
    XCTAssertTrue(condition())
  }

  @MainActor
  func testNativeLocationsTableOwnsSelectionAndRowSemantics() throws {
    let applicationsURL = URL(fileURLWithPath: "/Applications", isDirectory: true)
    let unavailableURL = URL(fileURLWithPath: "/Volumes/Unavailable Apps", isDirectory: true)
    let selection = SelectionBox()
    let view = DirectoryLocationsTable(
      urls: [applicationsURL, unavailableURL],
      selection: Binding(
        get: { selection.url },
        set: { selection.url = $0 }
      ),
      loadDetails: { url in
        DirectoryLocationDetails(
          isReachable: url == applicationsURL,
          appCount: url == applicationsURL ? 38 : 0
        )
      }
    )
    let hostingView = NSHostingView(rootView: view)
    hostingView.frame = NSRect(x: 0, y: 0, width: 400, height: 200)
    let window = NSWindow(
      contentRect: hostingView.bounds,
      styleMask: [.titled],
      backing: .buffered,
      defer: false
    )
    window.isReleasedWhenClosed = false
    window.contentView = hostingView
    defer { window.close() }
    window.layoutIfNeeded()
    hostingView.layoutSubtreeIfNeeded()
    RunLoop.main.run(until: Date(timeIntervalSinceNow: 0.1))

    let tableView = try XCTUnwrap(hostingView.descendant(of: NSTableView.self))
    XCTAssertEqual(tableView.numberOfRows, 2)
    tableView.selectRowIndexes(IndexSet(integer: 1), byExtendingSelection: false)
    RunLoop.main.run(until: Date(timeIntervalSinceNow: 0.05))
    XCTAssertEqual(selection.url, unavailableURL)

    XCTAssertEqual(
      DirectoryLocationPresentation.accessibilityLabel(
        for: applicationsURL,
        details: DirectoryLocationDetails(isReachable: true, appCount: 38)
      ),
      "/Applications, 38 applications"
    )
    XCTAssertEqual(
      DirectoryLocationPresentation.accessibilityLabel(
        for: unavailableURL,
        details: DirectoryLocationDetails(isReachable: false, appCount: 0)
      ),
      "/Volumes/Unavailable Apps, unavailable, 0 applications"
    )
  }
}

@MainActor
private final class SelectionBox {
  var url: URL?
}

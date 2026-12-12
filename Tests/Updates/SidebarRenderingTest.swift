// Fork contributions © 2026 ertyoii. Licensed under GPL-3.0; see LICENSE.md.

import AppKit
import XCTest

import class SwiftUI.NSHostingView

@testable import Latest

// Exercise the shipping sidebar without opening a window or taking focus.
final class SidebarRenderingTest: XCTestCase {
  @MainActor
  func testUnchangedInstalledVersionRefreshesMountedSidebarMetadata() async throws {
    let settings = try isolatedAppListSettings(for: self)
    let suite = "OffscreenRows.\(UUID().uuidString)"
    let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
    defer { defaults.removePersistentDomain(forName: suite) }
    let store = AppDataStore(userDefaults: defaults)
    let installed = makeTestApp(name: "Chrome", version: "154.0.8037.98")
    _ = store.set(appBundle: installed.bundle)
    let model = UpdatesListViewModel(
      snapshot: AppListSnapshot(withApps: store.apps, filterQuery: nil, settings: settings),
      settings: settings, appProvider: store)
    model.startObserving()
    defer { model.stopObserving() }
    let host = NSHostingView(
      rootView: UpdatesSidebarView(
        viewModel: model, searchFocusController: SearchFocusController()))
    let window = offscreenTestWindow(host, width: 308, height: 300)
    defer { window.close() }
    let fixture = try SidebarInputFixture(window: window, model: model)
    func paint() throws {
      host.layoutSubtreeIfNeeded()
      let bitmap = try XCTUnwrap(host.bitmapImageRepForCachingDisplay(in: host.bounds))
      host.cacheDisplay(in: host.bounds, to: bitmap)
    }
    try paint()
    try await Task.sleep(for: .milliseconds(150))
    model.select(installed)
    let identifier = "updates.app.\(installed.identifier)"
    XCTAssertTrue(
      fixture.accessibilityElements().contains { $0.accessibilityIdentifier() == identifier })
    for (index, version) in ["155.0.8059.40", "155.0.8059.41", "155.0.8059.42"].enumerated() {
      let hidden = index == 2
      if hidden {
        model.setSearchQuery("No matching app")
        try paint()
        XCTAssertNil(model.selectedApp)
      }
      let update = App.Update(
        app: installed.bundle, remoteVersion: Version(versionNumber: version, buildNumber: nil),
        minimumOSVersion: nil, source: .appStore, date: installed.updateDate,
        releaseNotes: installed.releaseNotes, updateAction: .builtIn { _ in })
      let refreshed = store.set(.success(update), for: installed.bundle)
      let deadline = ContinuousClock.now + .seconds(2)
      if hidden {
        while model.snapshot.app(withIdentifier: installed.identifier) !== refreshed,
          ContinuousClock.now < deadline
        {
          try await Task.sleep(for: .milliseconds(10))
        }
        try paint()
        XCTAssertTrue(model.visibleRows.entries.isEmpty)
        model.setSearchQuery("")
      }
      var label: String?
      repeat {
        try await Task.sleep(for: .milliseconds(10))
        try paint()
        label = fixture.accessibilityElements().first {
          $0.accessibilityIdentifier() == identifier
        }?.accessibilityLabel()
      } while label?.contains(version) != true && ContinuousClock.now < deadline
      XCTAssertTrue(model.selectedApp === refreshed)
      XCTAssertTrue(
        label?.contains(version) == true, "Shipping sidebar label: \(label ?? "missing")")
    }

    let rows = model.visibleRows
    for shouldShow in [true, false, true] {
      settings.includeAppsWithLimitedSupport = shouldShow
      settings.includeUnsupportedApps = shouldShow
      let deadline = ContinuousClock.now + .seconds(2)
      var visible = false
      repeat {
        try await Task.sleep(for: .milliseconds(10))
        try paint()
        visible = fixture.accessibilityElements().contains {
          $0.accessibilityLabel() == installed.localizedSupportStatus
        }
      } while visible != shouldShow && ContinuousClock.now < deadline
      XCTAssertEqual(visible, shouldShow)
      XCTAssertTrue(model.visibleRows === rows)
    }
  }

  @MainActor
  func testSelectedSupportStatusSettlesWithoutChangingAppOrInstalledVersion() async throws {
    let settings = try isolatedAppListSettings(for: self)
    let suite = "SupportStatus.\(UUID().uuidString)"
    let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
    defer { defaults.removePersistentDomain(forName: suite) }
    let store = AppDataStore(userDefaults: defaults)
    let bundle = App.Bundle(
      version: Version(versionNumber: "1", buildNumber: nil), name: "Pending support",
      bundleIdentifier: "test.pending.support",
      fileURL: URL(fileURLWithPath: "/tmp/Pending-Support.app"), source: .none)
    let model = UpdatesListViewModel(settings: settings, appProvider: store)
    model.startObserving()
    defer { model.stopObserving() }
    let environment = AppEnvironment(settings: settings, updatesListViewModel: model)
    let host = NSHostingView(rootView: LatestRootView(environment: environment))
    let window = offscreenTestWindow(host, width: 900, height: 600)
    defer { window.close() }

    let results: [Result<Latest.App.Update, Error>] = [
      .success(
        App.Update(
          app: bundle, remoteVersion: bundle.version, minimumOSVersion: nil, source: .appStore,
          date: nil, releaseNotes: .html(string: "<p>Current release notes</p>"),
          updateAction: .builtIn { _ in })),
      .failure(LatestError.updateInfoUnavailable),
    ]
    func waitForSupportButton(for app: App, enabled: Bool) async throws {
      let deadline = ContinuousClock.now + .seconds(3)
      repeat {
        try await Task.sleep(for: .milliseconds(10))
        host.layoutSubtreeIfNeeded()
        let elements = SidebarAccessibilityElement.elements(in: window)
        if model.selectedApp === app,
          let header = elements.first(where: {
            $0.accessibilityIdentifier() == "release-notes.header"
          }),
          elements.contains(where: {
            $0.accessibilityFrame().intersects(header.accessibilityFrame())
              && $0.accessibilityLabel() == app.localizedSupportStatus
              && $0.accessibilityEnabled() == enabled
          })
        {
          return
        }
      } while ContinuousClock.now < deadline
      XCTFail(
        "Expected the selected header to show \(app.localizedSupportStatus), enabled=\(enabled)")
    }

    for result in results {
      store.beginUpdateCheck(generation: 1)
      let pending = store.set(nil, for: bundle)
      try await waitForSupportButton(for: pending, enabled: false)
      let resolved = try XCTUnwrap(store.accept(result, for: bundle))
      store.finishUpdateCheck(generation: 1)
      try await waitForSupportButton(for: resolved, enabled: true)
      XCTAssertEqual(pending, resolved, "Installed app identity and version stay unchanged")
      XCTAssertNil(model.snapshot.checkingGeneration)
    }
  }
}

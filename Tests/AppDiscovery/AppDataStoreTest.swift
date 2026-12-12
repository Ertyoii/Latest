//
//  AppDataStoreTest.swift
//  Latest Tests
//
//  Created by ertyoii on 19.05.26.
//  Copyright © 2026 Max Langer. All rights reserved.
//
//  Fork contributions © 2026 ertyoii. First committed in this fork 2026-05-20.
//  Licensed under GPL-3.0; see LICENSE.md.

import Synchronization
import XCTest

@testable import Latest

final class AppDataStoreTest: XCTestCase {
  @MainActor
  func testUpdateStreamYieldsInitialAndSubsequentState() async {
    let store = AppDataStore()
    var iterator = store.updates().makeAsyncIterator()

    let initialApps = await iterator.next()
    XCTAssertEqual(initialApps?.apps.count, 0)

    let appURL = URL(
      fileURLWithPath: "/Applications/Stream-\(UUID().uuidString).app", isDirectory: true)
    let bundle = makeBundle(versionNumber: "1.0", at: appURL)
    _ = store.set(appBundle: bundle)

    let updatedApps = await iterator.next()

    XCTAssertEqual(updatedApps?.apps.map(\.identifier), [bundle.identifier])
  }

  @MainActor
  func testIgnoreDuringProviderBurstPublishesTheLatestResultInOneSnapshot() async throws {
    let suite = "PendingIgnore.\(UUID().uuidString)"
    let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
    defer { defaults.removePersistentDomain(forName: suite) }
    let store = AppDataStore(userDefaults: defaults)
    let bundle = makeBundle(versionNumber: "1", at: URL(fileURLWithPath: "/tmp/Click.app"))
    var stream = store.updates().makeAsyncIterator()
    _ = await stream.next()
    store.set(appBundles: [bundle], checkingGeneration: 1)
    _ = await stream.next()
    let first = try XCTUnwrap(store.accept(.failure(URLError(.timedOut)), for: bundle))
    let initial = await stream.next()
    XCTAssertTrue(initial?.apps.first === first)

    let newest = makeUpdate(
      for: bundle, remoteVersion: Version(versionNumber: "2", buildNumber: nil))
    _ = store.accept(.success(newest), for: bundle)
    store.setIgnoredState(true, for: first)
    let combined = await stream.next()
    XCTAssertEqual(combined?.checkingGeneration, 1)
    XCTAssertTrue(combined?.apps.first?.isIgnored == true)
    XCTAssertEqual(combined?.apps.first?.remoteVersion?.versionNumber, "2")
    XCTAssertNil(combined?.apps.first?.error)
    store.finishUpdateCheck(generation: 1)
    let final = await stream.next()
    XCTAssertNil(final?.checkingGeneration)
    XCTAssertTrue(final?.apps.first === combined?.apps.first)
  }

  @MainActor
  func testScanCompletionConsumesPendingPublicationWithoutDroppingLaterChanges() async throws {
    let store = AppDataStore()
    let url = URL(fileURLWithPath: "/tmp/Completion.app")
    let bundle = makeBundle(versionNumber: "1", at: url)
    var iterator = store.updates().makeAsyncIterator()
    _ = await iterator.next()
    store.set(appBundles: [bundle], checkingGeneration: 1)
    let discovery = await iterator.next()
    XCTAssertEqual(discovery?.checkingGeneration, 1)

    _ = store.accept(.failure(URLError(.notConnectedToInternet)), for: bundle)
    store.finishUpdateCheck(generation: 1)
    let finished = await iterator.next()
    XCTAssertNil(finished?.checkingGeneration)
    XCTAssertNotNil(finished?.apps.first?.error)

    // Give a redundant throttle tick time to enter the single-element stream buffer.
    try await Task.sleep(for: .milliseconds(300))
    let replacement = store.set(appBundle: makeBundle(versionNumber: "2", at: url))
    let next = await iterator.next()
    XCTAssertTrue(next?.apps.first === replacement)
  }

  @MainActor
  func testPendingSubscribersSeeCurrentResultsIgnoreStateAndReplacementGeneration() async throws {
    let suite = "PendingDiscovery.\(UUID().uuidString)"
    let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
    defer { defaults.removePersistentDomain(forName: suite) }
    let store = AppDataStore(userDefaults: defaults)
    let first = makeBundle(versionNumber: "1", at: URL(fileURLWithPath: "/tmp/First.app"))
    let second = makeBundle(versionNumber: "1", at: URL(fileURLWithPath: "/tmp/Second.app"))
    store.set(appBundles: [first, second], checkingGeneration: 1)
    let result = try XCTUnwrap(
      store.accept(
        .success(
          makeUpdate(for: first, remoteVersion: Version(versionNumber: "2", buildNumber: nil))),
        for: first))
    store.setIgnoredState(true, for: result)
    var iterator = store.updates().makeAsyncIterator()
    let current = await iterator.next()
    XCTAssertEqual(current?.checkingGeneration, 1)
    XCTAssertEqual(current?.apps.count, 2)
    XCTAssertTrue(
      current?.apps.first(where: { $0.identifier == first.identifier })?.isIgnored == true)
    XCTAssertEqual(
      current?.apps.first(where: { $0.identifier == first.identifier })?.remoteVersion?
        .versionNumber, "2")
    XCTAssertNil(current?.apps.first(where: { $0.identifier == second.identifier })?.remoteVersion)
    store.set(appBundles: [second], checkingGeneration: 2)
    store.finishUpdateCheck(generation: 1)
    var replacementIterator = store.updates().makeAsyncIterator()
    let replacement = await replacementIterator.next()
    XCTAssertEqual(
      replacement?.checkingGeneration, 2, "Obsolete completion cannot settle a replacement scan")
    XCTAssertEqual(replacement?.apps.map(\.identifier), [second.identifier])
    XCTAssertNil(store.accept(.failure(URLError(.timedOut)), for: first))
    store.setIgnoredState(false, for: result)
    XCTAssertEqual(
      store.apps.map(\.identifier), [second.identifier],
      "An old visible row cannot restore a removed app")
    store.finishUpdateCheck(generation: 2)
    var finalIterator = store.updates().makeAsyncIterator()
    let final = await finalIterator.next()
    XCTAssertNil(final?.checkingGeneration)
    XCTAssertEqual(final?.apps.map(\.identifier), [second.identifier])
  }

  func testReplacementAtSamePathDoesNotInheritAnotherProductOrSourcesUpdate() throws {
    let suite = "AppIdentity.\(UUID())"
    let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
    defer { defaults.removePersistentDomain(forName: suite) }
    let url = URL(fileURLWithPath: "/tmp/Replaced.app")
    for bulk in [false, true] {
      for changesIdentifier in [false, true] {
        let store = AppDataStore(userDefaults: defaults)
        let original = App.Bundle(
          version: Version(versionNumber: "1", buildNumber: nil), name: "Original",
          bundleIdentifier: "test.original", fileURL: url, source: .sparkle)
        let app = store.set(
          .success(
            makeUpdate(for: original, remoteVersion: Version(versionNumber: "9", buildNumber: nil))),
          for: original)
        store.setIgnoredState(true, for: app)
        let replacement = App.Bundle(
          version: original.version, name: "Replacement",
          bundleIdentifier: changesIdentifier ? "test.replacement" : original.bundleIdentifier,
          fileURL: url, source: changesIdentifier ? .sparkle : .appStore)
        if bulk {
          store.set(appBundles: [replacement])
        } else {
          _ = store.set(appBundle: replacement)
        }
        let current = try XCTUnwrap(store.apps.first)
        XCTAssertNil(current.remoteVersion)
        XCTAssertNil(current.updateAction)
        XCTAssertEqual(current.source, replacement.source)
        XCTAssertEqual(current.isIgnored, !changesIdentifier)
      }
    }
  }

  func testSingleBundleRefreshPreservesUpdateState() {
    let store = AppDataStore()
    let appURL = URL(
      fileURLWithPath: "/Applications/Indexed-\(UUID().uuidString).app", isDirectory: true)
    let initialBundle = makeBundle(versionNumber: "1.0", at: appURL)
    let remoteVersion = Version(versionNumber: "2.0", buildNumber: nil)

    store.set(appBundles: [initialBundle])
    _ = store.set(
      .success(makeUpdate(for: initialBundle, remoteVersion: remoteVersion)), for: initialBundle)

    let refreshedBundle = makeBundle(versionNumber: "1.1", at: appURL)
    let refreshedApp = store.set(appBundle: refreshedBundle)

    XCTAssertEqual(refreshedApp.version.versionNumber, "1.1")
    XCTAssertEqual(refreshedApp.remoteVersion, remoteVersion)
  }

  @MainActor
  func testOfflinePostInstallRecheckPreservesConfirmedStoreRelease() {
    let store = AppDataStore()
    let fixture = makeTestApp(name: "Store recheck", version: "1", remoteVersion: "2")
    let release = App.Update(
      app: fixture.bundle, remoteVersion: Version(versionNumber: "2", buildNumber: nil),
      minimumOSVersion: nil, source: .appStore, date: nil,
      releaseNotes: .html(string: "Notes for two"),
      updateAction: .builtIn { _ in })
    _ = store.set(.success(release), for: fixture.bundle)
    let installed = makeTestApp(name: fixture.name, version: "2").bundle
    let rebased = store.set(appBundle: installed)
    let offline = Result<App.Update, Error>.failure(URLError(.notConnectedToInternet))
    XCTAssertNil(store.accept(offline, for: installed, afterInstall: true))
    XCTAssertTrue(store.app(at: installed.identifier) === rebased)
    XCTAssertNotNil(store.accept(offline, for: installed)?.error)
  }

  func testSingleBundleRefreshClearsAvailableStateWhenInstalledVersionCatchesUp() {
    let store = AppDataStore()
    let appURL = URL(
      fileURLWithPath: "/Applications/Updated-\(UUID().uuidString).app", isDirectory: true)
    let initialBundle = makeBundle(versionNumber: "1.0", at: appURL)
    let remoteVersion = Version(versionNumber: "2.0", buildNumber: nil)

    store.set(appBundles: [initialBundle])
    let availableApp = store.set(
      .success(makeUpdate(for: initialBundle, remoteVersion: remoteVersion)),
      for: initialBundle
    )
    XCTAssertTrue(availableApp.updateAvailable)

    let installedBundle = makeBundle(versionNumber: "2.0", at: appURL)
    let installedApp = store.set(appBundle: installedBundle)

    XCTAssertEqual(installedApp.version, remoteVersion)
    XCTAssertEqual(installedApp.remoteVersion, remoteVersion)
    XCTAssertFalse(installedApp.updateAvailable)
  }

  func testIgnoredIdentifiersAreCachedAndPersistedWithAppState() throws {
    let suiteName = "AppDataStoreTest.\(UUID().uuidString)"
    let userDefaults = try XCTUnwrap(UserDefaults(suiteName: suiteName))
    defer { userDefaults.removePersistentDomain(forName: suiteName) }

    let store = AppDataStore(userDefaults: userDefaults)
    let appURL = URL(
      fileURLWithPath: "/Applications/Ignored-\(UUID().uuidString).app", isDirectory: true)
    let initialBundle = makeBundle(versionNumber: "1.0", at: appURL)
    let app = store.set(appBundle: initialBundle)

    store.setIgnoredState(true, for: app)

    let refreshedBundle = makeBundle(versionNumber: "1.1", at: appURL)
    XCTAssertTrue(store.set(appBundle: refreshedBundle).isIgnored)
    XCTAssertEqual(
      Set(userDefaults.stringArray(forKey: "IgnoredAppsKey") ?? []),
      Set([initialBundle.bundleIdentifier])
    )
    let replacement = App.Bundle(
      version: refreshedBundle.version, name: "Replacement",
      bundleIdentifier: "test.replacement", fileURL: appURL, source: .sparkle)
    XCTAssertFalse(store.set(nil, for: replacement).isIgnored)
  }

  func testDefaultsObserverCanReadTheChangedRowAndIgnoreAnotherCopyDuringSave() throws {
    let suite = "Latest.IgnoreObserver.\(UUID())"
    let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
    defer { defaults.removePersistentDomain(forName: suite) }
    let store = AppDataStore(userDefaults: defaults)
    let first = store.set(
      appBundle: makeBundle(versionNumber: "1", at: URL(filePath: "/tmp/First.app")))
    let second = store.set(
      appBundle: makeBundle(versionNumber: "1", at: URL(filePath: "/tmp/Second.app")))
    let observer = NotificationCenter.default.addObserver(
      forName: UserDefaults.didChangeNotification, object: defaults, queue: nil
    ) { _ in
      XCTAssertTrue(store.app(at: first.identifier)?.isIgnored == true)
      store.setIgnoredState(true, for: second)
    }
    defer { NotificationCenter.default.removeObserver(observer) }

    store.setIgnoredState(true, for: first)

    XCTAssertTrue(store.apps.allSatisfy(\.isIgnored))
    XCTAssertEqual(
      Set(defaults.stringArray(forKey: "IgnoredAppsKey") ?? []),
      [first.bundleIdentifier, second.bundleIdentifier])
  }

  func testConcurrentIgnoreChangesPersistTheCompleteSet() throws {
    let suite = "Latest.IgnoreConcurrent.\(UUID())"
    let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
    defer { defaults.removePersistentDomain(forName: suite) }
    let store = AppDataStore(userDefaults: defaults)
    let apps = (0..<50).map { index in
      store.set(
        appBundle: makeBundle(versionNumber: "1", at: URL(filePath: "/tmp/Concurrent\(index).app")))
    }
    DispatchQueue.concurrentPerform(iterations: apps.count) { index in
      store.setIgnoredState(true, for: apps[index])
    }
    XCTAssertTrue(store.apps.allSatisfy(\.isIgnored))
    XCTAssertEqual(
      Set(defaults.stringArray(forKey: "IgnoredAppsKey") ?? []), Set(apps.map(\.bundleIdentifier)))
  }

  func testBulkRefreshReplacesVersionsAndRemovesMissingApps() {
    let store = AppDataStore()
    let root = URL(fileURLWithPath: "/Applications/Store-\(UUID().uuidString)")
    let original = makeBundle(versionNumber: "1.0", at: root.appendingPathComponent("A.app"))
    let removed = makeBundle(versionNumber: "1.0", at: root.appendingPathComponent("B.app"))
    store.set(appBundles: [original, removed])
    XCTAssertEqual(Set(store.apps.map(\.identifier)), [original.identifier, removed.identifier])
    store.set(appBundles: [original, removed])
    XCTAssertEqual(store.apps.count, 2)

    let refreshed = makeBundle(versionNumber: "2.0", at: original.fileURL)
    store.set(appBundles: [refreshed])
    XCTAssertEqual(store.apps.map(\.version), [refreshed.version])
    XCTAssertEqual(store.apps.map(\.identifier), [original.identifier])
    store.set(appBundles: [])
    XCTAssertTrue(store.apps.isEmpty)
  }

  func testIgnoringStaleAppPreservesLatestBundleAndUpdate() throws {
    let suiteName = "AppDataStoreTest.\(UUID().uuidString)"
    let defaults = try XCTUnwrap(UserDefaults(suiteName: suiteName))
    defer { defaults.removePersistentDomain(forName: suiteName) }
    let store = AppDataStore(userDefaults: defaults)
    let url = URL(fileURLWithPath: "/Applications/Stale.app")
    let original = store.set(appBundle: makeBundle(versionNumber: "1.0", at: url))
    let latestBundle = makeBundle(versionNumber: "2.0", at: url)
    let remoteVersion = Version(versionNumber: "3.0", buildNumber: nil)
    _ = store.set(
      .success(makeUpdate(for: latestBundle, remoteVersion: remoteVersion)), for: latestBundle)

    store.setIgnoredState(true, for: original)

    let current = try XCTUnwrap(store.apps.first)
    XCTAssertEqual(store.apps.count, 1)
    XCTAssertEqual(current.version, latestBundle.version)
    XCTAssertEqual(current.remoteVersion, remoteVersion)
    XCTAssertTrue(current.isIgnored)
  }

  func testIgnoreAppliesToEveryInstalledCopyWithoutRestoringRemovedApps() throws {
    let suiteName = "AppDataStoreTest.\(UUID().uuidString)"
    let defaults = try XCTUnwrap(UserDefaults(suiteName: suiteName))
    defer { defaults.removePersistentDomain(forName: suiteName) }
    let store = AppDataStore(userDefaults: defaults)
    let bundles = ["First", "Second"].map { name in
      App.Bundle(
        version: Version(versionNumber: "1", buildNumber: nil), name: name,
        bundleIdentifier: "test.shared.identifier",
        fileURL: URL(fileURLWithPath: "/tmp/\(name).app"), source: .sparkle)
    }
    store.set(appBundles: Set(bundles))
    for bundle in bundles {
      _ = store.set(
        .success(
          App.Update(
            app: bundle, remoteVersion: Version(versionNumber: "2", buildNumber: nil),
            minimumOSVersion: nil, source: .sparkle, date: nil, releaseNotes: nil,
            updateAction: .builtIn { _ in })), for: bundle)
    }
    let stale = try XCTUnwrap(store.apps.first { $0.identifier == bundles[0].identifier })
    store.setIgnoredState(true, for: stale)
    XCTAssertTrue(store.apps.allSatisfy(\.isIgnored))
    XCTAssertTrue(store.updatableApps.isEmpty)
    XCTAssertEqual(store.updateCounts.builtIn, 0)
    let sibling = try XCTUnwrap(store.apps.first { $0.identifier == bundles[1].identifier })
    store.setIgnoredState(true, for: sibling)
    XCTAssertTrue(store.app(at: sibling.identifier) === sibling)
    store.setIgnoredState(false, for: stale)
    XCTAssertTrue(store.apps.allSatisfy { !$0.isIgnored })
    XCTAssertEqual(store.updatableApps.count, 2)
    XCTAssertEqual(store.updateCounts.builtIn, 2)

    store.set(appBundles: [bundles[1]], checkingGeneration: 1)
    // The visible settled row may outlive its entry in the current discovery set.
    store.setIgnoredState(true, for: stale)
    XCTAssertEqual(store.apps.map(\.identifier), [bundles[1].identifier])
    XCTAssertTrue(store.apps.allSatisfy(\.isIgnored))
    XCTAssertEqual(defaults.stringArray(forKey: "IgnoredAppsKey"), ["test.shared.identifier"])
  }

  private func makeBundle(versionNumber: String, at url: URL) -> App.Bundle {
    App.Bundle(
      version: Version(versionNumber: versionNumber, buildNumber: nil),
      name: "Indexed",
      bundleIdentifier: "com.example.indexed.\(url.deletingPathExtension().lastPathComponent)",
      fileURL: url,
      source: .sparkle
    )
  }

  private func makeUpdate(for bundle: App.Bundle, remoteVersion: Version) -> App.Update {
    App.Update(
      app: bundle,
      remoteVersion: remoteVersion,
      minimumOSVersion: nil,
      source: .sparkle,
      date: nil,
      releaseNotes: nil,
      updateAction: .external(label: "Test") { _ in }
    )
  }

}

final class AppDirectoryTest: XCTestCase {
  func testDirectoryWriteBurstPublishesTheLastChangeWithoutWalkingForEachEvent() async throws {
    let directoryURL = FileManager.default.temporaryDirectory.appending(
      component: UUID().uuidString, directoryHint: .isDirectory)
    try FileManager.default.createDirectory(at: directoryURL, withIntermediateDirectories: true)
    defer { try? FileManager.default.removeItem(at: directoryURL) }

    let scans = Mutex([Int]())
    let ready = expectation(description: "Directory is being observed")
    let complete = expectation(description: "Collected the final write")
    complete.assertForOverFulfill = false
    let fileCount = 20
    let directory = AppDirectory(
      url: directoryURL, notifyOnInitialCollection: false,
      initialCollectionCompletion: { ready.fulfill() },
      bundleCollector: { url in
        let files = try? FileManager.default.contentsOfDirectory(atPath: url.path)
        scans.withLock { $0.append(files?.count ?? -1) }
        return []
      },
      updateHandler: {
        if scans.withLock({ $0.last == fileCount }) { complete.fulfill() }
      })
    defer { withExtendedLifetime(directory) {} }
    await fulfillment(of: [ready], timeout: 2)
    for index in 0..<fileCount {
      try Data().write(to: directoryURL.appending(component: "staged-\(index)"))
      // Let the filesystem deliver individual write events between files.
      try await Task.sleep(for: .milliseconds(2))
    }
    await fulfillment(of: [complete], timeout: 3)
    let counts = scans.withLock { $0 }
    XCTAssertEqual(counts.first, 0)
    XCTAssertEqual(counts.last, fileCount)
    XCTAssertLessThan(counts.count, fileCount / 2)
  }

  func testMissingLocationBecomesLiveAndReattachesAfterRename() throws {
    let fs = FileManager.default
    let root = fs.temporaryDirectory.appending(
      component: UUID().uuidString, directoryHint: .isDirectory)
    try fs.createDirectory(at: root, withIntermediateDirectories: true)
    defer { try? fs.removeItem(at: root) }
    let source = root.appending(component: "Staging", directoryHint: .isDirectory)
    let volume = root.appending(component: "Volume", directoryHint: .isDirectory)
    let location = volume.appending(component: "Apps", directoryHint: .isDirectory)
    try writeAppBundle(at: source.appending(path: "Apps/Editor.app"), versionNumber: "1.0")
    let replacement = root.appending(component: "Replacement", directoryHint: .isDirectory)
    try writeAppBundle(at: replacement.appending(component: "Editor.app"), versionNumber: "2.0")

    let changed = DispatchSemaphore(value: 0)
    let directory = AppDirectory(url: location) { changed.signal() }
    XCTAssertEqual(changed.wait(timeout: .now() + 2), .success)
    XCTAssertTrue(directory.bundles.isEmpty)

    func observed(_ expected: String?) -> Bool {
      let deadline = DispatchTime.now() + 3
      while directory.bundles.first?.version.versionNumber != expected {
        guard changed.wait(timeout: deadline) == .success else { return false }
      }
      return true
    }
    try fs.moveItem(at: source, to: volume)
    guard observed("1.0") else { return XCTFail("Did not discover the newly available folder") }
    try fs.moveItem(at: location, to: source)
    guard observed(nil) else { return XCTFail("Kept apps from the renamed folder") }
    try fs.moveItem(at: replacement, to: location)
    XCTAssertTrue(observed("2.0"), "Did not reattach to the original location")
  }

  func testProcessWideCollectionCoordinatorCoalescesSameDirectory() {
    let collectionStarted = DispatchSemaphore(value: 0)
    let allowCollectionToFinish = DispatchSemaphore(value: 0)
    let waiterJoined = DispatchSemaphore(value: 0)
    let invocationCount = Mutex(0)
    let coordinator = BundleCollectionCoordinator(
      collector: { _ in
        invocationCount.withLock { $0 += 1 }
        collectionStarted.signal()
        allowCollectionToFinish.wait()
        return []
      },
      waiterDidJoin: {
        waiterJoined.signal()
      }
    )
    let directoryURL = FileManager.default.temporaryDirectory
      .appendingPathComponent(UUID().uuidString, isDirectory: true)
    let callersFinished = expectation(description: "Coalesced callers finished")
    callersFinished.expectedFulfillmentCount = 2

    DispatchQueue.global(qos: .userInitiated).async {
      _ = coordinator.collectBundles(at: directoryURL)
      callersFinished.fulfill()
    }

    XCTAssertEqual(collectionStarted.wait(timeout: .now() + 1), .success)
    DispatchQueue.global(qos: .userInitiated).async {
      _ = coordinator.collectBundles(at: directoryURL)
      callersFinished.fulfill()
    }
    XCTAssertEqual(waiterJoined.wait(timeout: .now() + 1), .success)
    allowCollectionToFinish.signal()
    wait(for: [callersFinished], timeout: 2)
    XCTAssertEqual(invocationCount.withLock { $0 }, 1)
  }

  func testPostInstallCollectionCannotReuseAnInFlightSettingsScan() {
    let started = DispatchSemaphore(value: 0)
    let waiting = DispatchSemaphore(value: 0)
    let finishOldScan = DispatchSemaphore(value: 0)
    let invocations = Mutex(0)
    let coordinator = BundleCollectionCoordinator(
      collector: { _ in
        let first = invocations.withLock {
          $0 += 1
          return $0 == 1
        }
        if first {
          started.signal()
          _ = finishOldScan.wait(timeout: .now() + 3)
        }
        return []
      }, waiterDidJoin: { waiting.signal() })
    let directory = FileManager.default.temporaryDirectory
    let finished = expectation(description: "Both directory snapshots are available")
    finished.expectedFulfillmentCount = 2
    DispatchQueue.global().async {
      _ = coordinator.collectBundles(at: directory)
      finished.fulfill()
    }
    XCTAssertEqual(started.wait(timeout: .now() + 1), .success)
    coordinator.invalidateCollection(at: directory)
    DispatchQueue.global().async {
      _ = coordinator.collectBundles(at: directory)
      finished.fulfill()
    }
    XCTAssertEqual(waiting.wait(timeout: .now() + 1), .success)
    finishOldScan.signal()
    wait(for: [finished], timeout: 2)
    XCTAssertEqual(invocations.withLock { $0 }, 2)
  }

  func testSettingsReadsTheCurrentScanAndClearsCountsAfterUnmount() async throws {
    let directory = FileManager.default.temporaryDirectory.appending(component: UUID().uuidString)
    try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
    defer { try? FileManager.default.removeItem(at: directory) }
    try writeAppBundle(at: directory.appending(component: "First.app"), versionNumber: "1.0")
    let first = await DirectoryLocationDetails.load(for: directory)
    XCTAssertEqual(first, DirectoryLocationDetails(isReachable: true, appCount: 1))
    BundleCollector.invalidateCollection(at: directory)
    XCTAssertNil(BundleCollector.cachedBundleCount(at: directory))
    try writeAppBundle(at: directory.appending(component: "Second.app"), versionNumber: "1.0")
    XCTAssertEqual(BundleCollector.collectBundles(at: directory).count, 2)
    let updated = await DirectoryLocationDetails.load(for: directory)
    XCTAssertEqual(updated, DirectoryLocationDetails(isReachable: true, appCount: 2))
    try FileManager.default.removeItem(at: directory)
    let unavailable = await DirectoryLocationDetails.load(for: directory)
    XCTAssertEqual(unavailable, DirectoryLocationDetails(isReachable: false, appCount: 0))
  }

  func testRefreshRecollectsBundleVersionFromDisk() throws {
    let directoryURL = FileManager.default.temporaryDirectory
      .appendingPathComponent(UUID().uuidString, isDirectory: true)
    try FileManager.default.createDirectory(at: directoryURL, withIntermediateDirectories: true)
    defer { try? FileManager.default.removeItem(at: directoryURL) }

    let appURL = directoryURL.appendingPathComponent("Refreshable.app", isDirectory: true)
    try writeAppBundle(at: appURL, versionNumber: "1.0")

    let initialCollection = expectation(description: "Initial collection")
    let directory = AppDirectory(url: directoryURL) {
      initialCollection.fulfill()
    }
    wait(for: [initialCollection], timeout: 2)

    XCTAssertEqual(directory.bundles.first?.version.versionNumber, "1.0")
    XCTAssertEqual(BundleCollector.cachedBundleCount(at: directoryURL), 1)

    try writeAppBundle(at: appURL, versionNumber: "1.1")

    let refreshedCollection = expectation(description: "Refreshed collection")
    directory.refresh {
      refreshedCollection.fulfill()
    }
    wait(for: [refreshedCollection], timeout: 2)

    XCTAssertEqual(directory.bundles.first?.version.versionNumber, "1.1")
  }

  func testInitialCollectionCanCompleteWithoutCallingUpdateHandler() throws {
    let directoryURL = FileManager.default.temporaryDirectory
      .appendingPathComponent(UUID().uuidString, isDirectory: true)
    try FileManager.default.createDirectory(at: directoryURL, withIntermediateDirectories: true)
    defer { try? FileManager.default.removeItem(at: directoryURL) }

    try writeAppBundle(
      at: directoryURL.appendingPathComponent("Initial.app", isDirectory: true),
      versionNumber: "1.0")

    let initialCollection = expectation(description: "Initial collection")
    let updateCalls = Mutex(0)

    let directory = AppDirectory(
      url: directoryURL,
      notifyOnInitialCollection: false,
      initialCollectionCompletion: {
        initialCollection.fulfill()
      }
    ) {
      updateCalls.withLock { $0 += 1 }
    }

    wait(for: [initialCollection], timeout: 1)
    XCTAssertEqual(updateCalls.withLock { $0 }, 0)

    XCTAssertEqual(directory.bundles.first?.version.versionNumber, "1.0")
  }

  func testRefreshBurstCoalescesIntoSingleTrailingCollection() throws {
    let directoryURL = FileManager.default.temporaryDirectory
      .appendingPathComponent(UUID().uuidString, isDirectory: true)
    try FileManager.default.createDirectory(at: directoryURL, withIntermediateDirectories: true)
    defer { try? FileManager.default.removeItem(at: directoryURL) }

    let probe = AppDirectoryCollectionProbe()
    let directory = AppDirectory(
      url: directoryURL,
      notifyOnInitialCollection: false,
      bundleCollector: { probe.collect(at: $0) },
      updateHandler: {}
    )

    XCTAssertEqual(probe.firstCollectionStarted.wait(timeout: .now() + 1), .success)

    let refreshesCompleted = expectation(description: "Coalesced refreshes completed")
    refreshesCompleted.expectedFulfillmentCount = 10
    for _ in 0..<10 {
      directory.refresh {
        refreshesCompleted.fulfill()
      }
    }

    probe.allowFirstCollectionToFinish.signal()
    wait(for: [refreshesCompleted], timeout: 2)

    XCTAssertEqual(probe.invocationCount, 2)
    withExtendedLifetime(directory) {}
  }

  private func writeAppBundle(at url: URL, versionNumber: String) throws {
    let contentsURL = url.appendingPathComponent("Contents", isDirectory: true)
    try FileManager.default.createDirectory(at: contentsURL, withIntermediateDirectories: true)

    let information: [String: Any] = [
      "CFBundleIdentifier": "com.example.refreshable",
      "CFBundleName": "Refreshable",
      "CFBundleShortVersionString": versionNumber,
      "CFBundleVersion": "1",
      "SUFeedURL": "https://example.com/appcast.xml",
    ]
    let data = try PropertyListSerialization.data(
      fromPropertyList: information, format: .xml, options: 0)
    try data.write(to: contentsURL.appendingPathComponent("Info.plist"), options: .atomic)
  }

}

private final class AppDirectoryCollectionProbe: Sendable {
  let firstCollectionStarted = DispatchSemaphore(value: 0)
  let allowFirstCollectionToFinish = DispatchSemaphore(value: 0)

  private let invocationCountStorage = Mutex(0)

  var invocationCount: Int {
    invocationCountStorage.withLock { $0 }
  }

  func collect(at url: URL) -> [App.Bundle] {
    let invocation = invocationCountStorage.withLock { invocationCount in
      invocationCount += 1
      return invocationCount
    }

    if invocation == 1 {
      firstCollectionStarted.signal()
      allowFirstCollectionToFinish.wait()
    }

    return []
  }
}

extension AppDataStoreTest {
  func testConcurrentSnapshotsAndMutationsPreserveEveryApp() {
    let store = AppDataStore()
    let bundles = (0..<200).map { index in
      makeBundle(versionNumber: "1.0", at: URL(fileURLWithPath: "/tmp/Concurrent-\(index).app"))
    }
    DispatchQueue.concurrentPerform(iterations: bundles.count) { index in
      _ = store.set(appBundle: bundles[index])
      _ = store.apps
      _ = store.updatableApps
    }
    XCTAssertEqual(Set(store.apps.map(\.identifier)), Set(bundles.map(\.identifier)))
  }

  func testExternalUpdateCountsForTheBadgeButNotUpdateAll() {
    let store = AppDataStore()
    let bundle = makeBundle(versionNumber: "1.0", at: URL(fileURLWithPath: "/tmp/Reentrant.app"))
    _ = store.set(
      .success(
        makeUpdate(for: bundle, remoteVersion: Version(versionNumber: "2.0", buildNumber: nil))),
      for: bundle)
    let counts = store.updateCounts
    XCTAssertEqual(counts.total, 1)
    XCTAssertEqual(counts.builtIn, 0)
    XCTAssertTrue(store.updatableApps.isEmpty)
  }
}

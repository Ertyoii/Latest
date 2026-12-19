//
//  BundleCollectorTest.swift
//  Latest Tests
//
//  Structural split from the original implementation.
//
//  Fork contributions © 2026 ertyoii. First committed in this fork 2026-08-29.
//  Licensed under GPL-3.0; see LICENSE.md.

import Synchronization
import XCTest

@testable import Latest

final class BundleCollectorTest: XCTestCase {
  func testRepeatedScansSkipOnlyUnchangedIntactInventoryFiles() throws {
    let root = try makeTemporaryDirectory()
    let cache = AppInventoryCache(
      url: try makeTemporaryDirectory().appending(component: "apps.plist"))
    let store = LibraryDirectoryStore(urls: [root])
    let version = Mutex("1")
    let library = AppLibrary(
      directoryStoreFactory: { _ in store }, cache: cache,
      bundleCollector: { url in
        [
          App.Bundle(
            version: Version(versionNumber: version.withLock { $0 }, buildNumber: nil),
            name: "Test", bundleIdentifier: "com.test",
            fileURL: url.appending(component: "Test.app"),
            source: .none, modificationDate: .distantPast)
        ]
      }, handler: { _ in })
    func scan() throws -> FileSystemItemSignature {
      let finished = expectation(description: "Live check notified")
      library.reload { apps in
        XCTAssertEqual(apps.first?.version.versionNumber, version.withLock { $0 })
        finished.fulfill()
      }
      wait(for: [finished], timeout: 2)
      // Synchronize with the write that follows publication on the state queue.
      XCTAssertEqual(library.bundles.count, 1)
      XCTAssertEqual(
        cache.load(for: [root])[root]?.first?.version.versionNumber, version.withLock { $0 })
      return try XCTUnwrap(FileSystemItemSignature(url: cache.url))
    }
    let first = try scan()
    XCTAssertEqual(try scan(), first)
    version.withLock { $0 = "2" }
    XCTAssertNotEqual(try scan(), first)
    try Data("damaged".utf8).write(to: cache.url)
    _ = try scan()
    try FileManager.default.removeItem(at: cache.url)
    _ = try scan()
  }

  func testCachedAndNewlyScannedAppsArePublishedWhileAnotherFolderIsBlocked() throws {
    let slow = try makeTemporaryDirectory()
    let fast = slow.appending(component: "Fast", directoryHint: .isDirectory)
    try FileManager.default.createDirectory(at: fast, withIntermediateDirectories: false)
    let removed = try makeTemporaryDirectory()
    let unconfigured = try makeTemporaryDirectory()
    let cache = AppInventoryCache(
      url: try makeTemporaryDirectory().appending(component: "apps.plist"))
    func bundle(_ name: String, in root: URL) -> App.Bundle {
      App.Bundle(
        version: Version(versionNumber: "2", buildNumber: "3"), name: name,
        bundleIdentifier: "test." + name, fileURL: root.appendingPathComponent(name + ".app"),
        source: .sparkle, modificationDate: .now)
    }
    let old = bundle("Old", in: fast)
    let new = bundle("New", in: fast)
    let offline = bundle("Offline", in: slow)
    let removable = bundle("Removed", in: removed)
    let oldCopy = App.Bundle(
      version: Version(versionNumber: "1", buildNumber: nil), name: new.name,
      bundleIdentifier: new.bundleIdentifier, fileURL: new.fileURL,
      source: new.source, modificationDate: .distantPast)
    cache.store([
      fast: [old], slow: [offline, old, oldCopy], removed: [removable],
      unconfigured: [bundle("Unconfigured", in: unconfigured)],
    ])
    let store = LibraryDirectoryStore(urls: [slow, fast, removed])
    let cached = expectation(description: "Preview contains only configured locations")
    let partial = expectation(description: "Fast directory replaced its cached rows")
    let removedFromPreview = expectation(description: "Removal was shown before slow scan finished")
    let complete = expectation(description: "Empty slow directory reconciled")
    let releaseSlow = DispatchSemaphore(value: 0)
    let releaseRemoved = DispatchSemaphore(value: 0)
    defer { releaseRemoved.signal() }
    let library = AppLibrary(
      directoryStoreFactory: { _ in store }, cache: cache,
      bundleCollector: { url in
        if url == fast { return [new] }
        let release = url == slow ? releaseSlow : releaseRemoved
        _ = release.wait(timeout: .now() + 8)
        return url == removed ? [removable] : []
      },
      previewHandler: { apps in
        let names = Set(apps.map(\.name))
        if names == ["Old", "New", "Offline", "Removed"] {
          XCTAssertTrue(apps.contains { $0.matchesMetadata(of: old) })
          cached.fulfill()
        } else if names == ["New", "Offline", "Removed"] {
          XCTAssertEqual(apps.count, 3)
          XCTAssertTrue(apps.contains { $0.matchesMetadata(of: new) })
          partial.fulfill()
        } else {
          XCTAssertEqual(names, ["New", "Offline"])
          removedFromPreview.fulfill()
        }
      }
    ) { apps in
      XCTAssertEqual(apps.map(\.identifier), [new.identifier])
      complete.fulfill()
    }
    library.startQuery()
    wait(for: [cached, partial], timeout: 2, enforceOrder: true)
    store.remove(removed)
    library.startQuery()
    wait(for: [removedFromPreview], timeout: 2)
    releaseSlow.signal()
    wait(for: [complete], timeout: 2)
    XCTAssertEqual(library.bundles.map(\.identifier), [new.identifier])
    XCTAssertEqual(
      cache.load(for: store.URLs).values.flatMap { $0 }.map(\.identifier), [new.identifier])
    try Data("broken".utf8).write(to: cache.url)
    XCTAssertTrue(cache.load(for: store.URLs).isEmpty)
  }

  func testStoreInstallPublishesOnlyConfirmedVersionsAcrossDirectoryEvents() throws {
    let directory = try makeTemporaryDirectory()
    let redirectedDirectory = try makeTemporaryDirectory()
    var info = [
      "CFBundleName": "Store app", "CFBundleIdentifier": "test.store",
      "CFBundleShortVersionString": "1",
    ]
    let namedURL = try makeAppBundle(named: "Store app", in: directory, info: info)
    let url = directory.appendingPathComponent("Renamed.APP", isDirectory: true)
    try FileManager.default.moveItem(at: namedURL, to: url)
    let otherCopy = try makeAppBundle(named: "Second copy", in: directory, info: info)
    let otherReceipt = otherCopy.appending(
      path: "Contents/_MASReceipt/receipt", directoryHint: .notDirectory)
    try FileManager.default.createDirectory(
      at: otherReceipt.deletingLastPathComponent(), withIntermediateDirectories: true)
    try Data([1]).write(to: otherReceipt)
    let receipt = url.appending(path: "Contents/_MASReceipt/receipt", directoryHint: .notDirectory)
    try FileManager.default.createDirectory(
      at: receipt.deletingLastPathComponent(), withIntermediateDirectories: true)
    try Data([1]).write(to: receipt)
    let final = expectation(description: "Fresh directory read with installed receipt")
    final.assertForOverFulfill = false
    let library = AppLibrary(directoryStoreFactory: { _ in
      LibraryDirectoryStore(urls: [directory, redirectedDirectory])
    }) { apps in
      if apps.contains(where: {
        $0.fileURL.lastPathComponent == url.lastPathComponent && $0.source == .appStore
          && $0.version.versionNumber == "2"
      })
        && apps.contains(where: {
          $0.fileURL.lastPathComponent == "New Store copy.app" && $0.source == .appStore
        })
      {
        final.fulfill()
      }
    }
    func reload() -> [App.Bundle] {
      let loaded = expectation(description: "Read observed directory")
      let snapshot = Mutex([App.Bundle]())
      library.reload { apps in
        snapshot.withLock { $0 = apps }
        loaded.fulfill()
      }
      wait(for: [loaded], timeout: 3)
      return snapshot.withLock { $0 }
    }
    let original = try XCTUnwrap(
      reload().first { $0.fileURL.lastPathComponent == url.lastPathComponent })
    XCTAssertEqual(original.version.versionNumber, "1")
    XCTAssertEqual(original.source, .appStore)
    library.beginReplacing(original)
    try FileManager.default.removeItem(at: receipt)
    try FileManager.default.removeItem(at: otherReceipt)
    info["CFBundleShortVersionString"] = "2"
    try writeInfoPlist(forAppAt: url, info: info)
    _ = try makeAppBundle(
      named: "Other", in: directory,
      info: [
        "CFBundleName": "Other", "CFBundleIdentifier": "test.other",
        "CFBundleShortVersionString": "1",
      ])
    XCTAssertEqual(BundleCollector.collectBundle(at: url)?.source, App.Source.none)
    let redirected = try makeAppBundle(named: "New Store copy", in: redirectedDirectory, info: info)
    let partial = reload()
    XCTAssertEqual(
      partial.first { $0.fileURL.lastPathComponent == otherCopy.lastPathComponent }?.source,
      .appStore)
    XCTAssertEqual(partial.count, 3, "Other changes in the same folder still publish")
    XCTAssertTrue(
      partial.first { $0.identifier == original.identifier }?.matchesMetadata(of: original) == true)

    let redirectedReceipt = redirected.appending(
      path: "Contents/_MASReceipt/receipt", directoryHint: .notDirectory)
    try FileManager.default.createDirectory(
      at: redirectedReceipt.deletingLastPathComponent(), withIntermediateDirectories: true)
    try Data([2]).write(to: redirectedReceipt)
    try Data([2]).write(to: otherReceipt)
    try Data([2]).write(to: receipt)
    let installed = try XCTUnwrap(BundleCollector.collectBundle(at: original.identifier))
    library.finishReplacing(at: original.identifier, with: installed, registeredURL: redirected) {
      app in
      XCTAssertEqual(app.source, .appStore)
      XCTAssertEqual(app.version.versionNumber, "2")
    }
    // Even a directory snapshot taken before the receipt write uses the confirmed result.
    XCTAssertTrue(
      library.bundles.first { $0.identifier == original.identifier }?.matchesMetadata(of: installed)
        == true)
    wait(for: [final], timeout: 3)
    XCTAssertTrue(
      library.bundles.contains {
        $0.fileURL.lastPathComponent == redirected.lastPathComponent && $0.source == .appStore
      })
    try FileManager.default.removeItem(at: receipt)
    XCTAssertEqual(
      reload().first { $0.identifier == original.identifier }?.source, App.Source.none,
      "A subsequent genuine change of distribution channel must remain discoverable")
  }

  func testRemovingAnObservedDirectoryPublishesTheRemainingApps() async throws {
    let first = try makeTemporaryDirectory()
    let second = try makeTemporaryDirectory()
    for (name, directory) in [("First", first), ("Second", second)] {
      _ = try makeAppBundle(
        named: name, in: directory,
        info: [
          "CFBundleName": name, "CFBundleIdentifier": "test.directory." + name,
          "CFBundleShortVersionString": "1.0",
        ])
    }
    let store = LibraryDirectoryStore(urls: [first, second])
    let initial = expectation(description: "Both directories published")
    let removed = expectation(description: "Removed directory no longer published")
    initial.assertForOverFulfill = false
    removed.assertForOverFulfill = false
    let library = AppLibrary(directoryStoreFactory: { _ in store }) { apps in
      let names = Set(apps.map(\.name))
      if names == ["First", "Second"] { initial.fulfill() }
      if names == ["First"] { removed.fulfill() }
    }
    library.startQuery()
    await fulfillment(of: [initial], timeout: 3)
    store.remove(second)
    library.startQuery()
    await fulfillment(of: [removed], timeout: 3)
    XCTAssertEqual(library.bundles.map(\.name), ["First"])
  }

  func testDeltaUsesMainApplicationVersionAndRefreshesInPlace() throws {
    let directory = try makeTemporaryDirectory()
    let appURL = try makeAppBundle(
      named: "Delta", in: directory,
      info: [
        "CFBundleName": "Delta", "CFBundleIdentifier": "com.zed-industries.delta",
        "CFBundleShortVersionString": "0.1.0", "CFBundleVersion": "0.1.0",
      ])
    let executable = appURL.appendingPathComponent("Contents/MacOS/delta-app")
    try FileManager.default.createDirectory(
      at: executable.deletingLastPathComponent(), withIntermediateDirectories: true)
    // The bundled CLI can lag behind the application and must never supply its version.
    try Data("delta 0.17.0".utf8).write(
      to: executable.deletingLastPathComponent().appendingPathComponent("delta"))
    let commit = "46d3f30ef08b184463af73f6247c295d95481f16"
    let cases = [
      ("\0delta_version0.18.0zed_username\0", "0.18.0"),
      ("\0delta_version0.18.2zed_username\0", "0.18.2"),
      // Current Rust builds concatenate the application version and source commit.
      (
        "\0png-0.18.1/src/encoder.rs\0delta_versiontenant_urlzed_username\0"
          + "0.19.1" + commit + "could not build HTTP client\0", "0.19.1"
      ),
      ("\0delta_versiontenant_urlzed_username\00.19.1\0", "0.1.0"),
      (
        "\00.19.1" + commit + "could not build HTTP client\0"
          + "0.19.0" + commit + "could not build HTTP client\0", "0.1.0"
      ),
      ("\00.19.1not-a-source-commitcould not build HTTP client\0", "0.1.0"),
      ("not version metadata", "0.1.0"),
    ]
    for (index, testCase) in cases.enumerated() {
      try Data(testCase.0.utf8).write(to: executable)
      try FileManager.default.setAttributes(
        [.modificationDate: Date(timeIntervalSince1970: TimeInterval(index + 1))],
        ofItemAtPath: executable.path)
      XCTAssertEqual(
        BundleCollector.collectBundle(at: appURL)?.version.versionNumber, testCase.1,
        "Installed metadata case \(index)")
    }
    for version in ["0.20.0", "0.20.1"] {
      try Data("delta_version\(version)zed_username".utf8).write(to: executable, options: .atomic)
      try setModificationDate(Date(timeIntervalSince1970: 7), for: executable)
      XCTAssertEqual(BundleCollector.collectBundle(at: appURL)?.version.versionNumber, version)
    }
  }

  func testDeltaReadsSplitVersionMarkersAndRejectsAmbiguousDiagnosticsAcrossChunks() throws {
    let directory = try makeTemporaryDirectory()
    let appURL = try makeAppBundle(
      named: "Delta", in: directory,
      info: [
        "CFBundleName": "Delta", "CFBundleIdentifier": "com.zed-industries.delta",
        "CFBundleShortVersionString": "0.1.0", "CFBundleVersion": "1",
      ])
    let executable = appURL.appending(path: "Contents/MacOS/delta-app")
    try FileManager.default.createDirectory(
      at: executable.deletingLastPathComponent(), withIntermediateDirectories: true)
    let chunk = 512 * 1_024
    let commit = String(repeating: "7ae4", count: 10)
    let first = "0.21.2" + commit + "could not build HTTP client"
    let second = "0.21.3" + commit + "could not build HTTP client"
    let explicit = "delta_version0.21.4zed_username"
    func version(_ data: Data) throws -> String? {
      try data.write(to: executable, options: .atomic)
      return BundleCollector.collectBundle(at: appURL)?.version.versionNumber
    }
    for split in [1, 5, 18, 27] {
      let padding = Data(repeating: 0, count: chunk - split)
      XCTAssertEqual(try version(padding + Data(first.utf8)), "0.21.2")
      XCTAssertEqual(try version(padding + Data(explicit.utf8)), "0.21.4")
    }
    let gap = Data(repeating: 0, count: chunk)
    let conflicting = Data(first.utf8) + gap + Data(second.utf8)
    XCTAssertEqual(try version(conflicting), "0.1.0")
    XCTAssertEqual(try version(conflicting + gap + Data(explicit.utf8)), "0.21.4")
    XCTAssertEqual(try version(Data((first + "\0").utf8) + gap + Data(first.utf8)), "0.21.2")
  }

  func testWrappedReceiptChangesInvalidateAnOtherwiseUnchangedBundle() throws {
    let app = try makeAppBundle(
      named: "Wrapped", in: makeTemporaryDirectory(),
      info: [
        "CFBundleIdentifier": "com.example.wrapped", "CFBundleShortVersionString": "1",
        "CFBundleName": "Wrapped",
      ])
    let receipt = app.appendingPathComponent("Contents/Wrapper/Inner.app/_MASReceipt/receipt")
    try FileManager.default.createDirectory(
      at: receipt.deletingLastPathComponent(), withIntermediateDirectories: true)
    XCTAssertEqual(BundleCollector.collectBundle(at: app)?.source, App.Source.none)
    try Data([1]).write(to: receipt)
    let store = try XCTUnwrap(BundleCollector.collectBundle(at: app))
    XCTAssertEqual(store.source, .appStore)
    XCTAssertTrue(BundleCollector.collectBundle(at: app) === store)
    try FileManager.default.removeItem(at: receipt)
    XCTAssertEqual(BundleCollector.collectBundle(at: app)?.source, App.Source.none)
  }

  func testDiscordUsesRunningHostForUpdateChecksAndKeepsLauncherIdentity() throws {
    let root = try makeTemporaryDirectory()
    let launcher = try makeDiscordLauncher(in: root)
    let active = try makeDiscordHost("0.0.428", in: root)
    let other = try makeDiscordHost("0.0.429", in: root)
    let resolved = InstalledAppVersion.resolve(for: launcher, applicationSupport: root) { id in
      XCTAssertEqual(id, "com.hnc.Discord")
      return ApplicationLocations(running: [active], registered: [other, active])
    }
    XCTAssertEqual(resolved.version.versionNumber, "0.0.428")
    XCTAssertNil(resolved.version.buildNumber)
    XCTAssertEqual(resolved.fileURL, launcher.fileURL)
    XCTAssertEqual(resolved.source, launcher.source)
    XCTAssertGreaterThan(resolved.modificationDate, launcher.modificationDate)

    func offer(_ version: String) -> App.Update {
      App.Update(
        app: launcher, remoteVersion: Version(versionNumber: version, buildNumber: nil),
        minimumOSVersion: nil, source: .homebrew, date: nil, releaseNotes: nil,
        updateAction: .external(label: "Discord", block: { _ in }))
    }
    let suite = "BundleCollectorTest.\(UUID().uuidString)"
    let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
    defer { defaults.removePersistentDomain(forName: suite) }
    let store = AppDataStore(userDefaults: defaults)
    _ = store.set(.success(offer("0.0.428")), for: launcher)
    XCTAssertEqual(store.updateCounts.total, 1)
    let current = store.set(appBundle: resolved)
    XCTAssertEqual(store.updateCounts.total, 0)
    XCTAssertFalse(current.updateAvailable)
    XCTAssertTrue(offer("0.0.429").sanitized(for: resolved).updateAvailable)
  }

  func testClosedDiscordRequiresOneIntactRegisteredHostInItsOwnSupportDirectory() throws {
    let root = try makeTemporaryDirectory()
    let launcher = try makeDiscordLauncher(in: root)
    let host = try makeDiscordHost("0.0.428", in: root)
    let older = try makeDiscordHost("0.0.426", in: root)
    let other = try makeDiscordHost("0.0.429", in: makeTemporaryDirectory())
    func resolve(_ registered: [URL]) -> App.Bundle {
      InstalledAppVersion.resolve(for: launcher, applicationSupport: root) { _ in
        ApplicationLocations(running: [], registered: registered)
      }
    }
    XCTAssertTrue(resolve([other, older]) === launcher)
    XCTAssertTrue(resolve([host, older]) === launcher)
    XCTAssertEqual(resolve([launcher.fileURL, host, other]).version.versionNumber, "0.0.428")
    let executable = host.appending(path: "Contents/MacOS/Discord")
    try FileManager.default.removeItem(at: executable)
    XCTAssertTrue(resolve([host]) === launcher)
    try makeDiscordExecutable(in: host)
    try writeInfoPlist(forAppAt: host, info: discordInfo("0.0.430"))
    XCTAssertTrue(resolve([host]) === launcher)
    var wrongApp = discordInfo("0.0.428")
    wrongApp["CFBundleIdentifier"] = "com.hnc.DiscordCanary"
    try writeInfoPlist(forAppAt: host, info: wrongApp)
    XCTAssertTrue(resolve([host]) === launcher)
    try writeInfoPlist(forAppAt: host, info: discordInfo("0.0.428"))
    try FileManager.default.removeItem(
      at: launcher.fileURL.appending(path: "Contents/Resources/launcher.conf"))
    XCTAssertTrue(resolve([host]) === launcher)
  }

  func testDiscordLaunchRefreshesOnlyItsLauncherEvenDuringInitialDiscovery() throws {
    let root = try makeTemporaryDirectory()
    let launcher = try makeDiscordLauncher(in: root)
    let host = try makeDiscordHost("0.0.428", in: root)
    let other = App.Bundle(
      version: Version(versionNumber: "1", buildNumber: nil), name: "Other",
      bundleIdentifier: "test.other", fileURL: root.appending(path: "Other.app"), source: .none)
    let started = expectation(description: "Initial collection has old version")
    let resume = DispatchSemaphore(value: 0)
    let changed = expectation(description: "New host published")
    let directory = AppDirectory(
      url: root, notifyOnInitialCollection: false,
      bundleCollector: { _ in
        started.fulfill()
        _ = resume.wait(timeout: .now() + 2)
        return [launcher, other]
      }, updateHandler: { changed.fulfill() })
    wait(for: [started], timeout: 2)
    directory.refreshApplications(withIdentifier: "com.hnc.Discord") { url in
      XCTAssertEqual(url, launcher.fileURL)
      return InstalledAppVersion.resolve(for: launcher, applicationSupport: root) { _ in
        ApplicationLocations(running: [host], registered: [])
      }
    }
    resume.signal()
    wait(for: [changed], timeout: 2)
    XCTAssertEqual(directory.bundles.map(\.version.versionNumber), ["0.0.428", "1"])
    XCTAssertTrue(directory.bundles.last === other)
  }

  func testObsidianUsesValidatedNewerPayloadAndDoesNotReuseInstallerBuildNumber() throws {
    let directory = try makeTemporaryDirectory()
    let updates = directory.appendingPathComponent("obsidian")
    try FileManager.default.createDirectory(at: updates, withIntermediateDirectories: true)
    let app = App.Bundle(
      version: Version(versionNumber: "1.13.7", buildNumber: "1.13.7"), name: "Obsidian",
      bundleIdentifier: "md.obsidian", fileURL: directory.appendingPathComponent("Obsidian.app"),
      source: .none)
    func writeArchive(filename: String, version: String) throws {
      let package = try JSONSerialization.data(withJSONObject: [
        "name": "obsidian-dev", "version": version,
      ])
      let header = try JSONSerialization.data(withJSONObject: [
        "files": [
          "main.js": ["size": 0, "offset": "0"],
          "package.json": ["size": package.count, "offset": "0"],
        ]
      ])
      var archive = Data()
      for value in [4, header.count + 8, header.count + 4, header.count] {
        var number = UInt32(value).littleEndian
        archive.append(Data(bytes: &number, count: 4))
      }
      archive.append(header)
      archive.append(package)
      try archive.write(to: updates.appendingPathComponent(filename))
    }
    try writeArchive(filename: "obsidian-1.14.4.asar", version: "1.14.4")
    let running = VendorProcess(
      pid: 24, url: app.fileURL, launched: Date(timeIntervalSince1970: 1_700_000_000))
    let log = updates.appending(path: "obsidian.log")
    let main = app.fileURL.appending(path: "Contents/Resources/obsidian.asar")
    try Data("2023-11-14 22:13:21 Loaded main app package \(main.path)\n".utf8).write(to: log)
    XCTAssertNil(
      InstalledAppVersion.obsidianPayload(
        for: app, applicationSupport: directory, runningSince: running.launched))
    let targetVersion = Version(versionNumber: "1.14.4", buildNumber: nil)
    let staged = StagedAppUpdate.available(
      for: app, vendor: .obsidian, version: targetVersion, support: directory,
      running: { _ in running })
    XCTAssertNotNil(staged)
    let latest = updates.appending(path: "obsidian-1.14.4.asar")
    try Data("2023-11-14 22:13:22 Loaded updated app \(latest.path)\n".utf8).write(to: log)
    XCTAssertEqual(
      ObsidianRuntime.loaded(since: running.launched, directory: updates, app: app.fileURL),
      latest.path)
    XCTAssertNil(
      StagedAppUpdate.available(
        for: app, vendor: .obsidian, version: targetVersion, support: directory,
        running: { _ in running }))
    XCTAssertEqual(
      InstalledAppVersion.obsidianPayload(
        for: app, applicationSupport: directory, runningSince: running.launched)?.0, "1.14.4")
    XCTAssertNil(ObsidianRuntime.loaded(since: Date(), directory: updates, app: app.fileURL))
    let link = updates.appending(component: "external.asar")
    try FileManager.default.createSymbolicLink(
      at: link,
      withDestinationURL: updates.appending(component: "obsidian-1.14.4.asar"))
    XCTAssertNil(InstalledAppVersion.asarVersion(at: link))
    // A higher filename alone is not evidence of an installed application version.
    try writeArchive(filename: "obsidian-9.0.0.asar", version: "1.14.4")
    try Data("truncated download".utf8).write(
      to: updates.appendingPathComponent("obsidian-8.0.0.asar"))
    let resolved = InstalledAppVersion.resolve(for: app, applicationSupport: directory)
    XCTAssertEqual(resolved.version.versionNumber, "1.14.4")
    XCTAssertNil(resolved.version.buildNumber)
    let update = App.Update(
      app: resolved, remoteVersion: Version(versionNumber: "1.13.7", buildNumber: "1.13.7"),
      minimumOSVersion: nil, source: .homebrew, date: nil, releaseNotes: nil,
      updateAction: .external(label: "Obsidian", block: { _ in }))
    XCTAssertFalse(update.updateAvailable, "An older installer must not replace a newer payload.")
    try FileManager.default.removeItem(at: updates.appendingPathComponent("obsidian-1.14.4.asar"))
    XCTAssertEqual(
      InstalledAppVersion.resolve(for: app, applicationSupport: directory).version.versionNumber,
      "1.13.7")
  }

  func testObsidianArchiveRequiresBoundedPackageAndMainRecordsOnARegularFile() throws {
    let directory = try makeTemporaryDirectory()
    let pipe = directory.appending(component: "pipe.asar")
    XCTAssertEqual(mkfifo(pipe.path, 0o600), 0)
    XCTAssertNil(InstalledAppVersion.asarVersion(at: pipe))
    XCTAssertNil(InstalledAppVersion.asarVersion(at: directory))
    let archive = directory.appending(component: "test.asar")
    let package = Data(#"{"name":"obsidian-dev","version":"1.7.0"}"#.utf8)
    func version(mainSize: Int = 3, offset: String = "3", truncate: Bool = false) throws -> String?
    {
      let header = try JSONSerialization.data(withJSONObject: [
        "files": [
          "main.js": ["size": mainSize, "offset": "0"],
          "package.json": ["size": package.count, "offset": offset],
        ]
      ])
      var data = Data()
      for value in [4, header.count + 8, header.count + 4, header.count] {
        var number = UInt32(value).littleEndian
        data.append(Data(bytes: &number, count: 4))
      }
      data.append(header)
      data.append(contentsOf: "app".utf8)
      data.append(package)
      if truncate { data.removeLast() }
      try data.write(to: archive)
      return InstalledAppVersion.asarVersion(at: archive)
    }
    XCTAssertEqual(try version(), "1.7.0")
    XCTAssertNil(try version(truncate: true))
    for offset in ["-1", "4", String(Int.max), String(UInt64.max)] {
      XCTAssertNil(try version(offset: offset))
    }
    XCTAssertNil(try version(mainSize: -1))
    XCTAssertNil(try version(mainSize: Int.max))
  }

  func testRenamedCodexBundleUsesCatalogedSparkleSource() throws {
    let directory = try makeTemporaryDirectory()
    let appURL = try makeAppBundle(
      named: "ChatGPT",
      in: directory,
      info: [
        "CFBundleName": "ChatGPT",
        "CFBundleExecutable": "ChatGPT",
        "CFBundleIdentifier": "com.openai.codex",
        "CFBundleShortVersionString": "26.707.51957",
        "CFBundleVersion": "5175",
      ]
    )

    let bundle = try XCTUnwrap(BundleCollector.collectBundle(at: appURL))

    XCTAssertEqual(bundle.source, .sparkle)
  }

  func testCollectsAppUsingDisplayNameWhenBundleNameIsMissing() throws {
    let directory = try makeTemporaryDirectory()
    let appURL = try makeAppBundle(
      named: "Display Name Only",
      in: directory,
      info: [
        "CFBundleDisplayName": "Display Name Only",
        "CFBundleExecutable": "Display Name Only",
        "CFBundleIdentifier": "com.example.display-name-only",
        "CFBundleShortVersionString": "1.2.3",
        "CFBundleVersion": "123",
      ]
    )

    let bundle = try XCTUnwrap(BundleCollector.collectBundle(at: appURL))

    XCTAssertEqual(bundle.name, "Display Name Only")
  }

  func testCollectsAppUsingBuildVersionWhenShortVersionIsMissing() throws {
    let directory = try makeTemporaryDirectory()
    let appURL = try makeAppBundle(
      named: "Build Version Only",
      in: directory,
      info: [
        "CFBundleName": "Build Version Only",
        "CFBundleExecutable": "Build Version Only",
        "CFBundleIdentifier": "com.example.build-version-only",
        "CFBundleVersion": "456",
      ]
    )

    let bundle = try XCTUnwrap(BundleCollector.collectBundle(at: appURL))

    XCTAssertEqual(bundle.version.buildNumber, "456")
    XCTAssertNil(bundle.version.versionNumber)
  }

  func testBundleModificationDateUsesContentsWhenPackageRootHasArchiveTimestamp() throws {
    let directory = try makeTemporaryDirectory()
    let appURL = try makeAppBundle(
      named: "Archive Timestamp",
      in: directory,
      info: [
        "CFBundleName": "Archive Timestamp",
        "CFBundleExecutable": "Archive Timestamp",
        "CFBundleIdentifier": "com.example.archive-timestamp",
        "CFBundleVersion": "1",
      ]
    )
    let contentsURL = appURL.appendingPathComponent("Contents", isDirectory: true)
    let infoPlistURL = contentsURL.appendingPathComponent("Info.plist", isDirectory: false)
    let archiveTimestamp = Date(timeIntervalSince1970: 315_504_000)
    let contentsTimestamp = Date(timeIntervalSince1970: 1_778_179_586)

    try setModificationDate(archiveTimestamp, for: appURL)
    try setModificationDate(contentsTimestamp, for: contentsURL)
    try setModificationDate(contentsTimestamp, for: infoPlistURL)

    let bundle = try XCTUnwrap(BundleCollector.collectBundle(at: appURL))

    XCTAssertEqual(bundle.modificationDate, contentsTimestamp)
  }

  func testCollectingUpdatedBundleReadsCurrentInfoPlistVersions() throws {
    let directory = try makeTemporaryDirectory()
    let appURL = try makeAppBundle(
      named: "Updated In Place",
      in: directory,
      info: [
        "CFBundleName": "Updated In Place",
        "CFBundleExecutable": "Updated In Place",
        "CFBundleIdentifier": "com.example.updated-in-place",
        "CFBundleShortVersionString": "1.2.3",
        "CFBundleVersion": "123",
      ]
    )

    let oldBundle = try XCTUnwrap(BundleCollector.collectBundle(at: appURL))
    XCTAssertEqual(oldBundle.version.versionNumber, "1.2.3")
    XCTAssertEqual(oldBundle.version.buildNumber, "123")

    try writeInfoPlist(
      forAppAt: appURL,
      info: [
        "CFBundleName": "Updated In Place",
        "CFBundleExecutable": "Updated In Place",
        "CFBundleIdentifier": "com.example.updated-in-place",
        "CFBundleShortVersionString": "1.2.5",
        "CFBundleVersion": "125",
      ]
    )

    let updatedBundle = try XCTUnwrap(BundleCollector.collectBundle(at: appURL))
    XCTAssertEqual(updatedBundle.version.versionNumber, "1.2.5")
    XCTAssertEqual(updatedBundle.version.buildNumber, "125")
  }

  func testCollectingBundleReadsLinkedMetadataAndSkipsNonRegularFiles() throws {
    let directory = try makeTemporaryDirectory()
    let app = try makeAppBundle(
      named: "Linked", in: directory,
      info: [
        "CFBundleIdentifier": "com.example.linked", "CFBundleName": "Linked",
        "CFBundleShortVersionString": "2",
      ])
    let metadata = app.appending(path: "Contents/Info.plist", directoryHint: .notDirectory)
    let target = directory.appending(component: "linked.plist", directoryHint: .notDirectory)
    try FileManager.default.moveItem(at: metadata, to: target)
    try FileManager.default.createSymbolicLink(at: metadata, withDestinationURL: target)
    XCTAssertEqual(BundleCollector.collectBundle(at: app)?.name, "Linked")
    try FileManager.default.removeItem(at: target)
    XCTAssertEqual(mkfifo(target.path, 0o600), 0)
    XCTAssertNil(BundleCollector.collectBundle(at: app))
  }

  func testCollectingUnchangedBundleReusesCachedMetadata() throws {
    let directory = try makeTemporaryDirectory()
    let appURL = try makeAppBundle(
      named: "Cached In Place",
      in: directory,
      info: [
        "CFBundleName": "Cached In Place",
        "CFBundleExecutable": "Cached In Place",
        "CFBundleIdentifier": "com.example.cached-in-place",
        "CFBundleShortVersionString": "1.2.3",
        "CFBundleVersion": "123",
      ]
    )

    let firstBundle = try XCTUnwrap(BundleCollector.collectBundle(at: appURL))
    let secondBundle = try XCTUnwrap(BundleCollector.collectBundle(at: appURL))

    XCTAssertTrue(firstBundle === secondBundle)
  }

  func testReplacedPlistWithUnchangedLengthAndDateInvalidatesMetadata() throws {
    var info = [
      "CFBundleName": "Replaced", "CFBundleIdentifier": "com.test.replaced",
      "CFBundleShortVersionString": "1.0",
    ]
    let url = try makeAppBundle(named: "Replaced", in: makeTemporaryDirectory(), info: info)
    let plist = url.appending(path: "Contents/Info.plist")
    let fixedDate = Date(timeIntervalSince1970: 1_600_000_000)
    try setModificationDate(fixedDate, for: plist)
    XCTAssertEqual(BundleCollector.collectBundle(at: url)?.version.versionNumber, "1.0")
    info["CFBundleShortVersionString"] = "2.0"
    let data = try PropertyListSerialization.data(fromPropertyList: info, format: .xml, options: 0)
    try data.write(to: plist, options: .atomic)
    try setModificationDate(fixedDate, for: plist)
    XCTAssertEqual(BundleCollector.collectBundle(at: url)?.version.versionNumber, "2.0")
  }

  func testCollectingBundleWithUpdatedModificationDateRefreshesCachedMetadata() throws {
    let directory = try makeTemporaryDirectory()
    let appURL = try makeAppBundle(
      named: "Updated Metadata",
      in: directory,
      info: [
        "CFBundleName": "Updated Metadata",
        "CFBundleExecutable": "Updated Metadata",
        "CFBundleIdentifier": "com.example.updated-metadata",
        "CFBundleShortVersionString": "1.2.3",
        "CFBundleVersion": "123",
      ]
    )

    let firstBundle = try XCTUnwrap(BundleCollector.collectBundle(at: appURL))
    let resourcesURL = appURL.appendingPathComponent("Contents/Resources", isDirectory: true)
    let newerTimestamp = Date(
      timeIntervalSince1970: floor(firstBundle.modificationDate.timeIntervalSince1970) + 60)
    try FileManager.default.createDirectory(at: resourcesURL, withIntermediateDirectories: true)
    try setModificationDate(newerTimestamp, for: resourcesURL)

    let updatedBundle = try XCTUnwrap(BundleCollector.collectBundle(at: appURL))

    XCTAssertFalse(firstBundle === updatedBundle)
    XCTAssertEqual(
      updatedBundle.modificationDate.timeIntervalSince1970, newerTimestamp.timeIntervalSince1970,
      accuracy: 0.001)
  }

  func testCollectBundlesSkipsAppsInsideExcludedSubfolders() throws {
    let directory = try makeTemporaryDirectory()
    let excludedDirectory = directory.appendingPathComponent("Setapp", isDirectory: true)

    _ = try makeAppBundle(
      named: "Excluded App",
      in: excludedDirectory,
      info: [
        "CFBundleName": "Excluded App",
        "CFBundleExecutable": "Excluded App",
        "CFBundleIdentifier": "com.example.excluded-app",
        "CFBundleShortVersionString": "1.0",
        "CFBundleVersion": "100",
      ]
    )
    _ = try makeAppBundle(
      named: "Visible App",
      in: directory,
      info: [
        "CFBundleName": "Visible App",
        "CFBundleExecutable": "Visible App",
        "CFBundleIdentifier": "com.example.visible-app",
        "CFBundleShortVersionString": "1.0",
        "CFBundleVersion": "100",
      ]
    )

    let bundles = BundleCollector.collectBundles(at: directory)

    XCTAssertEqual(Set(bundles.map(\.name)), ["Visible App"])
  }

  func testWalkAndDirectLookupsShareMetadataAndRecheckSymlinks() throws {
    let root = try makeTemporaryDirectory()
    let other = try makeTemporaryDirectory()
    let info = [
      "CFBundleIdentifier": "com.example.alias", "CFBundleShortVersionString": "1",
      "CFBundleName": "Shared",
    ]
    let local = try makeAppBundle(named: "Café 你好 #% 🚀", in: root, info: info)
    let target = try makeAppBundle(named: "Target", in: other, info: info)
    let link = root.appending(path: "Alias.app", directoryHint: .notDirectory)
    let manager = FileManager.default
    try manager.createSymbolicLink(at: link, withDestinationURL: target)
    try manager.createSymbolicLink(
      at: root.appending(component: "DirectoryLink"), withDestinationURL: other)
    let first = BundleCollector.collectBundles(at: root)
    XCTAssertEqual(Set(first.map(\.fileURL.path)), [local.path, link.path])
    for bundle in first {
      XCTAssertTrue(BundleCollector.collectBundle(at: bundle.fileURL) === bundle)
    }

    try manager.removeItem(at: link)
    let systemApp = URL(
      fileURLWithPath: "/System/Library/CoreServices/Finder.app", isDirectory: true)
    try manager.createSymbolicLink(at: link, withDestinationURL: systemApp)
    XCTAssertNil(BundleCollector.collectBundle(at: link))
    XCTAssertEqual(BundleCollector.collectBundles(at: root).map(\.fileURL.path), [local.path])
    let receipt = local.appending(
      path: "Contents/_MASReceipt/receipt", directoryHint: .notDirectory)
    try manager.createDirectory(
      at: receipt.deletingLastPathComponent(), withIntermediateDirectories: true)
    try Data([1]).write(to: receipt)
    XCTAssertEqual(BundleCollector.collectBundles(at: root).first?.source, .appStore)
    try manager.removeItem(at: receipt)
    XCTAssertEqual(BundleCollector.collectBundles(at: root).first?.source, App.Source.none)
  }

  func testLargeDirectoryKeepsDiscoveryOrderMetadataAndExclusionsAcrossScans() throws {
    let root = try makeTemporaryDirectory()
    let info = [
      "CFBundleName": "Fixture", "CFBundleIdentifier": "test.large",
      "CFBundleShortVersionString": "1",
    ]
    var apps = [URL]()
    for index in 0..<193 {
      apps.append(try makeAppBundle(named: "Fixture \(index) – 中文", in: root, info: info))
    }
    let manager = FileManager.default
    let listed = try XCTUnwrap(
      manager.enumerator(
        at: root, includingPropertiesForKeys: [.isSymbolicLinkKey], options: [.skipsHiddenFiles]))
    var ordered = [URL]()
    for case let url as URL in listed where url.pathExtension == "app" {
      ordered.append(url.standardizedFileURL)
      listed.skipDescendants()
    }
    XCTAssertEqual(ordered.count, apps.count)
    let first = BundleCollector.collectBundles(at: root)
    XCTAssertEqual(first.map(\.fileURL), ordered)

    let changed = apps[97]
    var revised = info
    revised["CFBundleShortVersionString"] = "2"
    try writeInfoPlist(forAppAt: changed, info: revised)
    try manager.removeItem(at: apps[7])
    _ = try makeAppBundle(named: "Internal", in: apps[9], info: info)
    _ = try makeAppBundle(named: "Hidden", in: root.appending(component: ".private"), info: info)
    _ = try makeAppBundle(
      named: "Extension", in: root.appending(component: "Foo.appex"), info: info)
    try manager.createSymbolicLink(
      at: root.appending(component: "Excluded.app"),
      withDestinationURL: URL(filePath: "/System/Library/CoreServices/Finder.app"))
    let second = BundleCollector.collectBundles(at: root)
    XCTAssertEqual(Set(second.map(\.fileURL)), Set(ordered).subtracting([apps[7]]))
    XCTAssertEqual(second.count, apps.count - 1)
    XCTAssertEqual(second.first { $0.fileURL == changed }?.version.versionNumber, "2")
    XCTAssertTrue(second.allSatisfy { BundleCollector.collectBundle(at: $0.fileURL) === $0 })
  }

  func testSystemApplicationsAreExcludedFromDiscovery() {
    XCTAssertFalse(
      BundleCollector.shouldIncludeApplication(
        at: URL(fileURLWithPath: "/System/Applications/Notes.app", isDirectory: true)
      ))
    XCTAssertFalse(
      BundleCollector.shouldIncludeApplication(
        at: URL(fileURLWithPath: "/System/Library/CoreServices/Finder.app", isDirectory: true)
      ))
    XCTAssertTrue(
      BundleCollector.shouldIncludeApplication(
        at: URL(fileURLWithPath: "/Applications/Third Party.app", isDirectory: true)
      ))
  }

}

private final class LibraryDirectoryStore: AppDirectoryStoring, Sendable {
  private let urls: Mutex<[URL]>
  init(urls: [URL]) { self.urls = Mutex(urls) }
  var URLs: [URL] { urls.withLock { $0 } }
  func add(_ additions: [URL]) { urls.withLock { $0.append(contentsOf: additions) } }
  func remove(_ url: URL) { urls.withLock { $0.removeAll { $0 == url } } }
  func canRemove(_ url: URL) -> Bool { true }
}

extension BundleCollectorTest {
  private func discordInfo(_ version: String) -> [String: String] {
    [
      "CFBundleIdentifier": "com.hnc.Discord", "CFBundleName": "Discord",
      "CFBundleExecutable": "Discord", "CFBundleShortVersionString": version,
      "CFBundleVersion": version,
    ]
  }

  private func makeDiscordLauncher(in root: URL) throws -> App.Bundle {
    let url = try makeAppBundle(named: "Discord", in: root, info: discordInfo("0.0.427"))
    let config = url.appending(path: "Contents/Resources/launcher.conf")
    try FileManager.default.createDirectory(
      at: config.deletingLastPathComponent(), withIntermediateDirectories: true)
    try Data("channel = \"stable\"".utf8).write(to: config)
    return App.Bundle(
      version: Version(versionNumber: "0.0.427", buildNumber: "0.0.427"), name: "Discord",
      bundleIdentifier: "com.hnc.Discord", fileURL: url, source: .none,
      modificationDate: .distantPast)
  }

  private func makeDiscordHost(_ version: String, in root: URL) throws -> URL {
    let app = try makeAppBundle(
      named: "Discord",
      in: root.appending(path: "discord/app-\(version)", directoryHint: .isDirectory),
      info: discordInfo(version))
    try makeDiscordExecutable(in: app)
    return app
  }

  private func makeDiscordExecutable(in app: URL) throws {
    let file = app.appending(path: "Contents/MacOS/Discord")
    try FileManager.default.createDirectory(
      at: file.deletingLastPathComponent(), withIntermediateDirectories: true)
    try Data([1]).write(to: file)
    try FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: file.path)
  }

  private func makeTemporaryDirectory() throws -> URL {
    let directory = FileManager.default.temporaryDirectory.appendingPathComponent(
      UUID().uuidString, isDirectory: true)
    try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
    addTeardownBlock {
      try? FileManager.default.removeItem(at: directory)
    }
    return directory
  }

  private func makeAppBundle(named name: String, in directory: URL, info: [String: String]) throws
    -> URL
  {
    let appURL = directory.appendingPathComponent("\(name).app", isDirectory: true)
    let contentsURL = appURL.appendingPathComponent("Contents", isDirectory: true)

    try FileManager.default.createDirectory(at: contentsURL, withIntermediateDirectories: true)
    try writeInfoPlist(forAppAt: appURL, info: info)

    return appURL
  }

  private func writeInfoPlist(forAppAt appURL: URL, info: [String: String]) throws {
    let plistURL = appURL.appendingPathComponent("Contents/Info.plist", isDirectory: false)
    let data = try PropertyListSerialization.data(fromPropertyList: info, format: .xml, options: 0)
    try data.write(to: plistURL)
  }

  private func setModificationDate(_ date: Date, for url: URL) throws {
    try FileManager.default.setAttributes([.modificationDate: date], ofItemAtPath: url.path)
  }

}

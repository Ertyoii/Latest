import Foundation
import Synchronization
import XCTest

@testable import Latest

final class VendorUpdateTest: XCTestCase {
  private func folder() throws -> URL {
    let url = FileManager.default.temporaryDirectory.appending(
      path: UUID().uuidString, directoryHint: .isDirectory)
    try FileManager.default.createDirectory(at: url, withIntermediateDirectories: true)
    addTeardownBlock { try? FileManager.default.removeItem(at: url) }
    return url
  }

  private func application(
    _ vendor: VendorApplication, _ url: URL, _ number: String
  ) -> App.Bundle {
    App.Bundle(
      version: Version(versionNumber: number, buildNumber: nil),
      name: url.deletingPathExtension().lastPathComponent,
      bundleIdentifier: vendor.rawValue, fileURL: url, source: .none)
  }

  func testStandaloneReleasesRequireProductHashAndChannel() throws {
    let root = try folder()
    for cask: StandaloneCask in [.blender, .notion, .tldraw, .blenderLTS] {
      let app = application(
        cask.vendor, root.appending(path: cask.appName), cask == .blenderLTS ? "5.2.0" : "5.3.0")
      XCTAssertTrue(cask.supports(app))
      XCTAssertFalse(cask.supports(application(.discord, app.fileURL, "5.3.0")))
      XCTAssertFalse(
        cask.supports(application(cask.vendor, root.appending(path: "Copy.app"), "5.3.0")))
      XCTAssertFalse(cask.supports(application(cask.vendor, app.fileURL, "5.3.0-beta")))
      let address =
        switch cask {
        case .blender, .blenderLTS:
          "https://download.blender.org/release/Blender5.3/blender-5.3.1-macos-arm64.dmg"
        case .notion: "https://desktop-release.notion-static.com/Notion-5.3.1-arm64.dmg"
        case .tldraw:
          "https://github.com/tldraw/tldraw-office/releases/download/v5.3.1/tldraw-office-mac-universal.dmg"
        }
      var metadata: [String: Any] = [
        "version": "5.3.1", "url": address, "token": cask.rawValue,
        "sha256": String(repeating: "5", count: 64), "artifacts": [["app": [cask.appName]]],
      ]
      func release() throws -> AppDownloadRelease {
        try AppDownloadRelease(
          data: JSONSerialization.data(withJSONObject: metadata), source: .homebrew(cask.rawValue))
      }
      XCTAssertEqual(try cask.acceptsRelease(release(), replacing: app), cask != .blenderLTS)
      metadata["url"] = "https://example.org/other.dmg"
      XCTAssertThrowsError(try release())
      metadata["url"] = address
      metadata["sha256"] = "no_check"
      XCTAssertThrowsError(try release())
      metadata["sha256"] = String(repeating: "5", count: 64)
      metadata["token"] = "other"
      XCTAssertThrowsError(try release())
      metadata["token"] = cask.rawValue
      metadata["artifacts"] = [["app": ["Other.app"]]]
      XCTAssertThrowsError(try release())
    }
    let blender = application(.blender, root.appending(path: "Blender.app"), "5.3.0")
    try FileManager.default.createDirectory(
      at: blender.fileURL.appending(path: "Contents/Resources/portable"),
      withIntermediateDirectories: true)
    XCTAssertFalse(StandaloneCask.blender.supports(blender))
    XCTAssertFalse(StandaloneCask.blender.supports(application(.blender, blender.fileURL, "4.5.2")))
  }

  func testOnlyMatchingHomebrewReceiptAndLinkCanDelegate() throws {
    let root = try folder()
    let cask = StandaloneCask.tldraw
    let app = application(.tldraw, root.appending(path: cask.appName), "1.27.0")
    let manager = FileManager.default
    func ownership() -> StandaloneCask.Ownership { cask.ownership(of: app, prefixes: [root]) }
    XCTAssertEqual(ownership(), .standalone)
    let directory = root.appending(path: "Caskroom/tldraw")
    for folder in [
      app.fileURL, directory.appending(path: ".metadata"), directory.appending(path: "1.27.0"),
      root.appending(path: "bin"),
    ] {
      try manager.createDirectory(at: folder, withIntermediateDirectories: true)
    }
    XCTAssertEqual(ownership(), .uncertain)
    let receipt = directory.appending(path: ".metadata/INSTALL_RECEIPT.json")
    func write(tap: String = "homebrew/cask", version: String = "1.27.0") throws {
      try JSONSerialization.data(withJSONObject: ["source": ["tap": tap, "version": version]])
        .write(to: receipt)
    }
    try write()
    try manager.createSymbolicLink(
      at: directory.appending(path: "1.27.0/\(cask.appName)"), withDestinationURL: app.fileURL)
    XCTAssertEqual(ownership(), .uncertain)
    try manager.createSymbolicLink(
      at: root.appending(path: "bin/brew"), withDestinationURL: URL(filePath: "/usr/bin/true"))
    XCTAssertEqual(ownership(), .managed(prefix: root, version: "1.27.0"))
    XCTAssertEqual(
      cask.ownership(of: application(.tldraw, app.fileURL, "1.28.0"), prefixes: [root]), .uncertain)
    let copy = application(.tldraw, root.appending(path: "Other/\(cask.appName)"), "1.27.0")
    XCTAssertEqual(cask.ownership(of: copy, prefixes: [root]), .standalone)
    try write(tap: "other/cask")
    XCTAssertEqual(ownership(), .uncertain)
    try write(version: "../malicious")
    XCTAssertEqual(ownership(), .uncertain)
  }
}

extension VendorUpdateTest {
  func testIndividualUpdatesStayVisibleButNeverRunInBulk() {
    let calls = Mutex(0)
    let bundle = application(.discord, URL(filePath: "/Applications/Discord.app"), "0.0.428")
    for source: App.Source in [.launch, .restart, .vendorPackage] {
      let update = App.Update(
        app: bundle, remoteVersion: Version(versionNumber: "0.0.429", buildNumber: nil),
        minimumOSVersion: nil, source: source, date: nil, releaseNotes: nil,
        updateAction: .individual { _ in calls.withLock { $0 += 1 } })
      let app = App(bundle: bundle, update: .success(update), isIgnored: false)
      XCTAssertEqual(app.source.supportState, .full)
      XCTAssertTrue(app.usesBuiltInUpdater)
      XCTAssertFalse(app.allowsBulkUpdate)
      let counts = AvailableUpdateCounts([app])
      XCTAssertEqual(counts.total, 1)
      XCTAssertEqual(counts.inApp, 1)
      XCTAssertEqual(counts.bulk, 0)
      update.updateAction.perform(with: bundle, isBulkUpdate: true)
      XCTAssertEqual(calls.withLock { $0 }, 0)
      update.updateAction.perform(with: bundle, isBulkUpdate: false)
      XCTAssertEqual(calls.withLock { $0 }, 1)
      calls.withLock { $0 = 0 }
    }
  }

  @MainActor
  func testFailedGuidedInstallSurvivesReselectionOnlyForTheSameUpdate() async throws {
    let workspace = StubApplicationWorkspace()
    let queue = UpdateQueue()
    let service = AppUpdateService(queue: queue)
    let url = try folder().appending(path: "Invalid.app")
    let original = application(.logi, url, "3.0.1")
    func model(_ local: String, target: String = "3.0.2", source: App.Source = .guidedInstaller)
      -> UpdateActionViewModel
    {
      let app = application(.logi, url, local)
      let update = App.Update(
        app: app, remoteVersion: Version(versionNumber: target, buildNumber: nil),
        minimumOSVersion: nil, source: source, date: nil, releaseNotes: nil,
        updateAction: .external(label: "Installer") { _ in XCTFail("Unexpected installer launch") })
      return UpdateActionViewModel(
        app: App(bundle: app, update: .success(update), isIgnored: false),
        workspace: workspace, updating: service)
    }
    // An unsupported path fails locally before the first network request.
    let operation = GuidedInstallerOperation(app: original, provider: .logi, number: "3.0.2")
    queue.addOperation(operation)
    try await waitForHelper { operation.isFinished && queue.operationCount == 0 }
    let first = model("3.0.1")
    XCTAssertEqual(
      first.presentation, .failed(AppDownloadError.identityMismatch.localizedDescription))
    first.performAction()
    XCTAssertTrue(first.isPresentingError)
    first.openVendorPage()
    XCTAssertEqual(workspace.openedURLs.first?.host(), "www.logitech.com")
    XCTAssertTrue(workspace.openedApplicationURLs.isEmpty)
    XCTAssertEqual(model("3.0.1", target: "3.0.3").presentation, .update)
    XCTAssertEqual(model("3.0.1", source: .homebrew).presentation, .update)
    XCTAssertEqual(model("3.0.0").presentation, .update)
    XCTAssertEqual(model("3.0.2").presentation, .open)
    let retry = UpdateOperation(appIdentifier: original.identifier)
    queue.addOperation(retry)
    try await waitForHelper { retry.isExecuting }
    retry.finish()
    try await waitForHelper { queue.operationCount == 0 }
    XCTAssertEqual(model("3.0.1").presentation, .update)
  }

  @MainActor
  func testFailedVendorUpdateOffersOnlyTheMatchingWebsiteWithoutRetrying() {
    let workspace = StubApplicationWorkspace()
    let service = AppUpdateService(queue: UpdateQueue())
    let calls = Mutex(0)
    func model(_ vendor: VendorApplication, _ source: App.Source, target: String = "2.0.0")
      -> UpdateActionViewModel
    {
      let bundle = application(vendor, URL(filePath: "/Applications/Fixture.app"), "1.0.0")
      let update = App.Update(
        app: bundle, remoteVersion: Version(versionNumber: target, buildNumber: nil),
        minimumOSVersion: nil, source: source, date: nil, releaseNotes: nil,
        updateAction: .individual { _ in calls.withLock { $0 += 1 } })
      let app = App(bundle: bundle, update: .success(update), isIgnored: false)
      return UpdateActionViewModel(app: app, workspace: workspace, updating: service)
    }
    for product in VendorPackage.allCases {
      model(product.vendor, .vendorPackage).openVendorPage()
    }
    XCTAssertEqual(workspace.openedURLs, VendorPackage.allCases.map(\.fallbackPage))
    model(.discord, .restart).openVendorPage()
    model(.logi, .guidedInstaller).openVendorPage()
    XCTAssertEqual(workspace.openedURLs.suffix(2).map(\.host), ["discord.com", "www.logitech.com"])
    model(.discord, .vendorPackage).openVendorPage()
    model(.zoom, .vendorPackage, target: "1.0.0").openVendorPage()
    model(.zoom, .appStore).openVendorPage()
    XCTAssertEqual(workspace.openedURLs.count, VendorPackage.allCases.count + 2)
    XCTAssertTrue(workspace.openedApplicationURLs.isEmpty)
    XCTAssertEqual(calls.withLock { $0 }, 0)
  }

  @MainActor
  func testDiscordStaysSupportedWhileWaitingForDownloadAndAfterUpdating() async throws {
    let launcher = try folder().appending(path: "Discord.app")
    let config = launcher.appending(path: "Contents/Resources/launcher.conf")
    try FileManager.default.createDirectory(
      at: config.deletingLastPathComponent(), withIntermediateDirectories: true)
    try Data(#"channel = "stable""#.utf8).write(to: config)
    let record = Data(
      #"""
      {"token":"discord","version":"999.0.1","artifacts":[{"app":["Discord.app"]}],"depends_on":{}}
      """#.utf8)
    let entry = try JSONDecoder().decode(UpdateRepository.Entry.self, from: record)
    let repository = UpdateRepositoryReuseCache {
      .init(entries: [entry], unsupportedBundleIdentifiers: [], expiresAt: .distantFuture)
    }.repository()
    let settings = try isolatedAppListSettings(for: self)
    settings.includeAppsWithLimitedSupport = false
    func check(_ version: String) async throws -> App {
      let bundle = application(.discord, launcher, version)
      let update = try await HomebrewUpdateChecker(with: bundle, repository: repository).check()
      return App(bundle: bundle, update: .success(update), isIgnored: false)
    }
    for number in ["999.0.0", "999.0.1", "999.0.2"] {
      let app = try await check(number)
      let hasUpdate = number == "999.0.0"
      XCTAssertEqual(app.source, .vendorDownload)
      XCTAssertEqual(app.source.supportState, .full)
      XCTAssertEqual(app.localizedSupportStatus, App.Source.SupportState.full.label)
      XCTAssertEqual(app.updateAvailable, hasUpdate)
      XCTAssertEqual(
        UpdateActionPresentation.make(for: app, progressState: .none), hasUpdate ? .update : .open)
      XCTAssertTrue(app.opensExternalUpdater)
      XCTAssertFalse(app.usesBuiltInUpdater)
      XCTAssertFalse(app.allowsBulkUpdate)
      let snapshot = AppListSnapshot(withApps: [app], filterQuery: nil, settings: settings)
      XCTAssertEqual(snapshot.sections.flatMap(\.apps), [app])
      XCTAssertEqual(AvailableUpdateCounts([app]).inApp, hasUpdate ? 1 : 0)
      XCTAssertEqual(AvailableUpdateCounts([app]).bulk, 0)
    }
    try Data(#"channel = "canary""#.utf8).write(to: config)
    let unsupported = try await check("999.0.0")
    XCTAssertEqual(unsupported.source.supportState, .limited)
    XCTAssertEqual(AvailableUpdateCounts([unsupported]).inApp, 0)
    XCTAssertEqual(App.Source.guidedInstaller.supportState, .limited)
  }

  func testDiscordRequiresAClosedAppOrOneStableHostAndExactStagedVersion() throws {
    let root = try folder()
    let manager = FileManager.default
    let launcher = root.appending(path: "Discord.app")
    let app = application(.discord, launcher, "0.0.428")
    let config = launcher.appending(path: "Contents/Resources/launcher.conf")
    try manager.createDirectory(
      at: config.deletingLastPathComponent(), withIntermediateDirectories: true)
    try Data(#"channel = "stable""#.utf8).write(to: config)
    func host(_ number: String, channel: String = "stable") throws -> URL {
      let url = root.appending(path: "discord/app-\(number)/Discord.app")
      let executable = url.appending(path: "Contents/MacOS/Discord")
      let build = url.appending(path: "Contents/Resources/build_info.json")
      for path in [executable, build] {
        try manager.createDirectory(
          at: path.deletingLastPathComponent(), withIntermediateDirectories: true)
      }
      let plist = try PropertyListEncoder().encode([
        "CFBundleIdentifier": app.bundleIdentifier, "CFBundleShortVersionString": number,
        "CFBundleExecutable": "Discord",
      ])
      try plist.write(to: url.appending(path: "Contents/Info.plist"))
      try JSONEncoder().encode(["version": number, "releaseChannel": channel]).write(to: build)
      try Data("fixture".utf8).write(to: executable)
      try manager.setAttributes([.posixPermissions: 0o700], ofItemAtPath: executable.path)
      return url
    }
    let running = VendorProcess(pid: 42, url: try host("0.0.428"), launched: Date())
    func find(_ version: String = "0.0.429", process: VendorProcess? = nil) -> StagedAppUpdate? {
      StagedAppUpdate.available(
        for: app, vendor: .discord, version: Version(versionNumber: version, buildNumber: nil),
        support: root, running: { _ in process }, closed: { _ in process == nil })
    }
    XCTAssertNil(find(process: running))
    _ = try host("0.0.429", channel: "canary")
    XCTAssertNil(find(process: running))
    let target = try host("0.0.429")
    XCTAssertEqual(find()?.source, .launch)
    XCTAssertNil(
      StagedAppUpdate.available(
        for: app, vendor: .discord, version: Version(versionNumber: "0.0.429", buildNumber: nil),
        support: root, running: { _ in nil }, closed: { _ in false }))
    XCTAssertNil(find("../0.0.429", process: running))
    XCTAssertNil(find("0.0.428", process: running))
    XCTAssertNil(find("0.0.430", process: running))
    let update = try XCTUnwrap(find(process: running))
    XCTAssertEqual(update.payload.path, target.path)
    XCTAssertFalse(update.activated(by: running, app: launcher))
    XCTAssertFalse(
      update.activated(
        by: VendorProcess(pid: 51, url: target, launched: Date().addingTimeInterval(5)),
        app: launcher), "An unsigned fixture cannot pass activation")
    try manager.removeItem(at: target.appending(path: "Contents/MacOS/Discord"))
    XCTAssertNil(find(process: running))
    try Data(#"channel = "canary""#.utf8).write(to: config)
    _ = try host("0.0.429")
    XCTAssertNil(find(process: running))
  }

  func testAcrobatAcceptsOnlyRegisteredContinuousTrackAndNumericText() throws {
    let root = try folder()
    let app = root.appending(path: "Adobe Acrobat.app")
    let bundle = App.Bundle(
      version: Version(versionNumber: "26.003.22209", buildNumber: nil),
      name: "Acrobat", bundleIdentifier: "com.adobe.Acrobat.Pro", fileURL: app, source: .none)
    let registration = root.appending(path: "registration.plist")
    try FileManager.default.createDirectory(
      at: app.appending(path: "Contents"), withIntermediateDirectories: true)
    let info = app.appending(path: "Contents/Info.plist")
    try PropertyListEncoder().encode(["TrackName": "DC"]).write(to: info)
    func write(
      base: String = "https://armmf.adobe.com", path: String = "acrobatSCA", product: String? = nil
    ) throws {
      let data = try PropertyListSerialization.data(
        fromPropertyList: [
          "ProductRoot": product ?? app.path,
          "VersionFileURL": [
            "httpsURLBase": base, "URL": "arm-manifests/mac/AcrobatDC/\(path)/current_version.txt",
          ],
        ] as [String: Any],
        format: .binary, options: 0)
      try data.write(to: registration)
    }
    try write()
    XCTAssertFalse(HomebrewUpdateChecker.usesCatalog(for: bundle))
    XCTAssertEqual(
      AcrobatUpdate.endpoint(for: bundle, registration: registration)?.absoluteString,
      "https://armmf.adobe.com/arm-manifests/mac/AcrobatDC/acrobatSCA/current_version.txt")
    let result = try AcrobatUpdate.update(for: bundle, data: Data("26.003.22210\r\n".utf8))
    XCTAssertTrue(result.updateAvailable)
    XCTAssertFalse(result.usesBuiltInUpdater)
    for text in ["", "26.003", "26.003.1/../../", "1.2.3\n1.2.4", "<html>error</html>"] {
      XCTAssertThrowsError(try AcrobatUpdate.update(for: bundle, data: Data(text.utf8)))
    }
    try write(base: "https://example.invalid")
    XCTAssertNil(AcrobatUpdate.endpoint(for: bundle, registration: registration))
    try write(path: "reader")
    XCTAssertNil(AcrobatUpdate.endpoint(for: bundle, registration: registration))
    try write(product: "/Applications/Other.app")
    XCTAssertNil(AcrobatUpdate.endpoint(for: bundle, registration: registration))
    try write()
    try PropertyListEncoder().encode(["TrackName": "Classic"]).write(to: info)
    XCTAssertNil(AcrobatUpdate.endpoint(for: bundle, registration: registration))
  }

  func testExpressVPNBuildMustMatchTheInstalledRelease() {
    XCTAssertEqual(
      InstalledAppVersion.expressVersion(Data("14.4.0+17595\nExpressVPN".utf8), display: "14.4.0"),
      "14.4.0.17595")
    for invalid in ["14.4.0", "14.4.0+1+2", "14.4.1+123", "14.4.0+beta"] {
      XCTAssertNil(InstalledAppVersion.expressVersion(Data(invalid.utf8), display: "14.4.0"))
    }
  }
}

extension VendorUpdateTest {
  /// Opt-in, read-only preflight. Exercise the real catalog matcher, installed
  /// identities and downloaded files without invoking an update or launching an app.
  @MainActor
  func testLocalVendorPreflight() async throws {
    guard let path = ProcessInfo.processInfo.environment["LATEST_VENDOR_PREFLIGHT"] else {
      throw XCTSkip(
        "Set LATEST_VENDOR_PREFLIGHT to the directory of local cask records and archives.")
    }
    let directory = URL(filePath: path, directoryHint: .isDirectory)
    let work = try folder()
    let inventory = try await Task.detached {
      func record(_ token: String) throws -> Data {
        try Data(contentsOf: directory.appending(path: token + ".json"))
      }
      func includes(_ file: String) -> Bool {
        FileManager.default.fileExists(atPath: directory.appending(path: file).path)
      }
      func installed(_ name: String) -> App.Bundle? {
        BundleCollector.collectBundle(
          at: URL(filePath: "/Applications/" + name, directoryHint: .isDirectory))
      }
      var inventory = [App]()
      if includes("obsidian-release.json") {
        let bundle = try XCTUnwrap(installed("Obsidian.app"))
        let early = ObsidianUpdate.includesEarlyAccess(
          settingsURL: URL.applicationSupportDirectory.appending(path: "obsidian/obsidian.json"))
        let release = try ObsidianUpdate.release(
          from: record("obsidian-release"), includesEarlyAccess: early)
        let result = try ObsidianUpdate.update(for: bundle, release: release)
        if release.isEarlyAccess {
          let compatible = try ObsidianUpdate.installerIsCompatible(bundle, with: release)
          XCTAssertEqual(result.source.supportState, compatible ? .full : .limited)
        }
        XCTAssertTrue(VendorApplication.obsidian.validates(bundle.fileURL))
        inventory.append(App(bundle: bundle, update: .success(result), isIgnored: false))
        print(
          "Vendor preflight obsidian", bundle.version.versionNumber ?? "-", release.latestVersion,
          result.source.rawValue)
      }
      if includes("acrobat-current.txt") {
        let patch = VendorPackage.acrobat
        let acrobat = try XCTUnwrap(BundleCollector.collectBundle(at: patch.appURL))
        XCTAssertEqual(
          AcrobatUpdate.endpoint(for: acrobat)?.lastPathComponent, "current_version.txt")
        let acrobatResult = try AcrobatUpdate.update(
          for: acrobat, data: Data(contentsOf: directory.appending(path: "acrobat-current.txt")))
        let version = try XCTUnwrap(acrobatResult.remoteVersion.versionNumber)
        XCTAssertEqual(patch.installedVersion(verifySignature: true), acrobat.version.versionNumber)
        XCTAssertEqual(acrobatResult.source, .vendorPackage)
        let package = work.appending(path: "Acrobat.pkg")
        let image = work.appending(path: "acrobat-mount")
        try FileManager.default.createDirectory(at: image, withIntermediateDirectories: false)
        try await AppDownloadUpdateOperation.stageItem(
          from: directory.appending(path: "AcrobatSCA.dmg"), path: patch.packageName(for: version),
          extracted: image, to: package)
        try patch.verifyPackage(at: package, expected: version, workingDirectory: work)
        inventory.append(App(bundle: acrobat, update: .success(acrobatResult), isIgnored: false))
        print("Vendor preflight Acrobat SCA", version, acrobatResult.source.rawValue)
      }
      let choices: [(String, String)] = [
        ("blender", "Blender.app"), ("notion", "Notion.app"), ("tldraw", "tldraw office.app"),
        ("zoom", "zoom.us.app"), ("garmin-express", "Garmin Express.app"),
        ("discord", "Discord.app"), ("send-to-kindle", "Send to Kindle/Send to Kindle.app"),
        ("logi-options+", "logioptionsplus.app"), ("expressvpn", "ExpressVPN.app"),
        ("samsung-magician", "SamsungMagician.app"),
      ]
      let cases = choices.filter { includes($0.0 + ".json") }
      XCTAssertFalse(cases.isEmpty && inventory.isEmpty, "No vendor records found")
      let records: [UpdateRepository.Entry]
      let exclusions: Set<String>
      if includes("RepositoryCache.json") {
        records = try XCTUnwrap(
          UpdateRepository.parse(
            record("RepositoryCache"), compactCache: .init(cacheURL: nil)))
        exclusions = try Set(
          PropertyListDecoder().decode(
            [String].self,
            from: Data(contentsOf: directory.appending(path: "UnsupportedApps.plist"))))
        print(
          "Vendor preflight catalog", records.count, "indexed entries,", exclusions.count,
          "exclusions")
      } else {
        records = try cases.map {
          try JSONDecoder().decode(UpdateRepository.Entry.self, from: record($0.0))
        }
        exclusions = []
      }
      let repository = UpdateRepositoryReuseCache {
        .init(entries: records, unsupportedBundleIdentifiers: exclusions, expiresAt: .distantFuture)
      }.repository()
      for (token, name) in cases {
        let app = try XCTUnwrap(installed(name), name)
        let match = await repository.entry(for: app)
        XCTAssertEqual(match?.token, token, name)
        guard let match else { continue }
        let result = try await HomebrewUpdateChecker(with: app, repository: repository).check()
        inventory.append(App(bundle: app, update: .success(result), isIgnored: false))
        print(
          "Vendor preflight", token, app.version.versionNumber ?? "-",
          match.version.versionNumber ?? "-", result.source.rawValue)
        if let cask = StandaloneCask(rawValue: token) {
          XCTAssertTrue([.directDownload, .managedCask].contains(result.source))
          let release = try AppDownloadRelease(data: record(token), source: .homebrew(token))
          XCTAssertEqual(match.version.versionNumber, release.version.versionNumber)
          XCTAssertTrue(cask.acceptsRelease(release, replacing: app))
          let archiveName = ["blender": "Blender", "notion": "Notion", "tldraw": "tldraw"][token]!
          let archive = directory.appending(path: archiveName + ".dmg")
          try AppDownloadUpdateOperation.verifyChecksum(
            of: archive, expected: XCTUnwrap(release.sha256))
          let candidate = work.appending(path: cask.appName)
          let mount = work.appending(path: "mount-" + token)
          try FileManager.default.createDirectory(at: mount, withIntermediateDirectories: false)
          try await AppDownloadUpdateOperation.stageItem(
            from: archive, path: cask.appName, extracted: mount, to: candidate)
          let simulatedOlder = App.Bundle(
            version: Version(versionNumber: "0.0.1", buildNumber: nil),
            name: app.name, bundleIdentifier: app.bundleIdentifier, fileURL: app.fileURL,
            source: .none)
          try AppDownloadUpdateOperation.validate(
            candidate: candidate, replacing: simulatedOlder, expectedVersion: release.version)
          XCTAssertTrue(cask.vendor.validates(candidate), name)
        } else if let product = VendorPackage(rawValue: app.bundleIdentifier) {
          let number = try XCTUnwrap(match.version.versionNumber)
          let release = try VendorPackageRelease(
            data: record(token), product: product, number: number)
          let archive = directory.appending(path: product == .zoom ? "Zoom.pkg" : "Garmin.dmg")
          if let digest = release.sha256 {
            try AppDownloadUpdateOperation.verifyChecksum(
              of: archive, expected: digest)
          }
          let package: URL
          if product == .zoom {
            package = archive
          } else {
            package = work.appending(path: "Garmin.pkg")
            let mount = work.appending(path: "garmin-mount")
            try FileManager.default.createDirectory(at: mount, withIntermediateDirectories: false)
            try await AppDownloadUpdateOperation.stageItem(
              from: archive, path: product.packageName(for: number), extracted: mount, to: package)
          }
          try product.verifyPackage(at: package, expected: number, workingDirectory: work)
          XCTAssertEqual(product.installedVersion(verifySignature: true), app.version.versionNumber)
          XCTAssertEqual(result.source, .vendorPackage)
        } else if let installer = GuidedInstaller(rawValue: token) {
          let number = try XCTUnwrap(match.version.versionNumber)
          let release = try installer.downloadRecord(data: record(token), number: number)
          let file =
            switch installer {
            case .expressVPN: "ExpressVPN.zip"
            case .logi: "Logi.zip"
            case .magician: "Samsung.pkg"
            }
          let stage = work.appending(path: file + "-stage")
          try FileManager.default.createDirectory(at: stage, withIntermediateDirectories: false)
          let candidate = try await installer.prepare(
            archive: directory.appending(path: file), work: stage, number: number,
            hash: release.hash)
          try installer.revalidate(candidate, hash: release.hash)
          XCTAssertTrue(installer.validatesInstalledApp(app))
          XCTAssertEqual(result.source, .guidedInstaller)
        } else if token == "discord", result.usesBuiltInUpdater {
          let update = try XCTUnwrap(
            StagedAppUpdate.available(for: app, vendor: .discord, version: match.version))
          try update.verifyBeforeRestart(app)
          XCTAssertEqual(result.source, update.source)
        } else {
          XCTAssertEqual(result.source, token == "discord" ? .vendorDownload : .homebrew)
          XCTAssertFalse(result.usesBuiltInUpdater)
        }
      }
      if let local = installed("Latest Dev.app"),
        local.bundleIdentifier == "com.max-langer.Latest.dev"
      {
        XCTAssertEqual(local.source, .localBuild)
        inventory.append(App(bundle: local, update: nil, isIgnored: false))
        print("Vendor preflight Latest Dev", local.source.rawValue)
      }
      for (token, relative) in [
        ("send-to-kindle", "Send to Kindle/Uninstall Send to Kindle.app"),
        ("send-to-kindle", "Send to Kindle/USB File Manager.app"),
        ("logi-options+", "Utilities/LogiPluginService.app"),
      ] where includes(token + ".json") {
        guard let child = installed(relative) else { continue }
        let entry = await repository.entry(for: child)
        XCTAssertNil(entry)
        inventory.append(App(bundle: child, update: nil, isIgnored: false))
      }
      return inventory
    }.value
    let snapshot = AppListSnapshot(
      withApps: inventory, filterQuery: nil, settings: try isolatedAppListSettings(for: self))
    for app in inventory where app.source == .none {
      let parent = try XCTUnwrap(snapshot.parent(of: app))
      let expected =
        app.bundleIdentifier == "com.logi.pluginservice"
        ? "com.logi.optionsplus" : "com.amazon.SendToKindle"
      XCTAssertEqual(parent.bundleIdentifier, expected)
      XCTAssertTrue(snapshot.components(of: parent).contains(app))
      XCTAssertTrue(snapshot.refiltered(with: app.name).sections.flatMap(\.apps).contains(parent))
      print(
        "Vendor preflight", app.name, app.version.versionNumber ?? "-", "component of", parent.name)
    }
    print(
      "Vendor preflight inventory", inventory.count, "entries,",
      snapshot.sections.flatMap(\.apps).count, "top-level")
  }
}

extension VendorUpdateTest {
  func testHelperRejectsAChangedBaseAndRequiresSignedPostInstallEvidence() throws {
    for product in VendorPackage.allCases {
      let versions =
        product == .acrobat
        ? ("26.003.22208", "26.003.22209", "26.003.22210")
        : ("7.2.5.90000", "7.2.5.90001", "7.2.5.90002")
      let (base, intermediate, target) = versions
      var installed: String?
      var calls = 0
      func run(_ result: String?, from: String, to: String) throws {
        try product.applyUpgrade(from: from, to: to, readSignedVersion: { installed }) {
          calls += 1
          installed = result
        }
      }
      for value in [nil, intermediate, target] {
        installed = value
        XCTAssertThrowsError(try run(target, from: base, to: target))
      }
      installed = target
      XCTAssertThrowsError(try run(base, from: target, to: base))
      XCTAssertThrowsError(try run(target, from: target, to: target))
      XCTAssertEqual(calls, 0)
      for value in [nil, intermediate, base] {
        installed = base
        XCTAssertThrowsError(try run(value, from: base, to: target))
      }
      XCTAssertEqual(calls, 3)
      installed = base
      XCTAssertNoThrow(try run(target, from: base, to: target))
      XCTAssertEqual(calls, 4)
      XCTAssertEqual(installed, target)
    }
  }

  func testPackageAllowlistSignerAndInstalledVersions() throws {
    let zoom = VendorPackage.zoom
    XCTAssertNil(VendorPackage(rawValue: "com.example.Installer"))
    for item in VendorPackage.allCases {
      let leaf = "Developer ID Installer: Vendor (\(item.vendor.team))"
      let assessment = "source=Notarized Developer ID\norigin=" + leaf
      let chain = "   Certificate Chain:\n    1. \(leaf)\n    2. Apple Root CA"
      XCTAssertTrue(
        VendorPackage.acceptsSigner(item.vendor, assessment: assessment, signature: chain))
      XCTAssertFalse(
        VendorPackage.acceptsSigner(
          item.vendor, assessment: "source=Developer ID\norigin=" + leaf, signature: chain))
      XCTAssertFalse(
        VendorPackage.acceptsSigner(
          item.vendor,
          assessment: assessment,
          signature: chain.replacingOccurrences(of: "Installer", with: "Application")))
      XCTAssertFalse(
        VendorPackage.acceptsSigner(
          item.vendor,
          assessment: assessment,
          signature:
            "1. \(leaf)\nCertificate Chain:\n1. Developer ID Installer: Other (OTHER)\n2. \(leaf)"))
      XCTAssertFalse(
        VendorPackage.acceptsSigner(
          item.vendor, assessment: assessment, signature: "Certificate Chain:\n1. \(leaf)extra")
      )
    }
    XCTAssertTrue(VendorPackage.zoom.isUpgrade(from: "7.2.5.9099", to: "7.2.5.9100"))
    for target in [
      "7.2.5.9099", "7.2.5.9011", "7.2.5", "7.2.5.9100\n", "7.2.5.1/../../", "8.0.1..0", "8.0.1.0a",
      "8.0.-1.0",
    ] {
      XCTAssertFalse(VendorPackage.zoom.isUpgrade(from: "7.2.5.9099", to: target), target)
    }
    var plist: [String: Any] = [
      "CFBundleIdentifier": zoom.rawValue, "CFBundleVersion": "7.2.5.90525",
      "CFBundleShortVersionString": "7.2.5 (90525)",
    ]
    XCTAssertEqual(zoom.version(from: plist), "7.2.5.90525")
    plist["ZITPackage"] = true
    XCTAssertNil(zoom.version(from: plist))
    XCTAssertNil(VendorPackage.garmin.version(from: plist))
    XCTAssertEqual(
      VendorPackage.garmin.version(from: [
        "CFBundleIdentifier": VendorPackage.garmin.rawValue,
        "CFBundleShortVersionString": "8.0.1.0", "CFBundleVersion": "0",
      ]), "8.0.1.0")
  }

  func testPackageMetadataRejectsOtherProductsLocationsAndPayloads() throws {
    for item in VendorPackage.allCases {
      guard let layout = item.singleComponent else { continue }
      let number = item == .zoom ? "7.2.5.90525" : "8.0.1.0"
      let receipt = item == .zoom ? number : "0"
      func manifest(_ prefix: String) -> String {
        #"<bundle id="com.garmin.renu.service" path="\#(prefix)\#(VendorPackage.garminServicePath)" CFBundleShortVersionString="\#(number)"/>"#
      }
      let itemRef =
        #"<pkg-ref id="\#(layout.packageID)" version="\#(receipt)">#\#(layout.component)</pkg-ref>"#
      let product = item == .zoom ? #"<product version="\#(number)"/>"# : manifest("")
      let xml = "<installer-gui-script>\(itemRef)\(product)</installer-gui-script>"
      let info =
        #"<pkg-info identifier="\#(layout.packageID)" install-location="\#(layout.location)" relocatable="false" version="\#(receipt)">\#(item == .garmin ? manifest("./") : "")</pkg-info>"#
      func validate(_ d: String, _ i: String, expected: String? = nil) throws {
        try item.verifyMetadata(
          distribution: Data(d.utf8), info: Data(i.utf8), expected: expected ?? number)
      }
      XCTAssertNoThrow(try validate(xml, info))
      XCTAssertThrowsError(try validate(xml, info, expected: "10.0.0.0"))
      XCTAssertThrowsError(
        try validate(xml, info.replacingOccurrences(of: layout.location, with: "/tmp")))
      XCTAssertThrowsError(try validate(xml, info.replacingOccurrences(of: "false", with: "true")))
      XCTAssertThrowsError(
        try validate(xml, info.replacingOccurrences(of: layout.packageID, with: "other")))
      XCTAssertThrowsError(
        try validate(xml.replacingOccurrences(of: itemRef, with: itemRef + itemRef), info))
      XCTAssertThrowsError(
        try validate(xml.replacingOccurrences(of: layout.component, with: "another.pkg"), info))
      XCTAssertThrowsError(
        try validate(xml.replacingOccurrences(of: layout.packageID, with: "other"), info))
      XCTAssertThrowsError(try validate("<!DOCTYPE untrusted>" + xml, info))
    }
  }

  func testPackageRecordRequiresPinnedURLAndZoomDigest() throws {
    for product in VendorPackage.allCases where product != .acrobat {
      let number = "7.2.5.90525"
      let address =
        product == .zoom
        ? "https://cdn.zoom.us/prod/\(number)/arm64/zoomusInstallerFull.pkg"
        : "https://download.garmin.com/omt/express/GarminExpress.dmg"
      let hash = String(repeating: "e", count: 64)
      var record: [String: Any] = [
        "url": address, "sha256": hash, "token": product.token, "version": number,
        "artifacts": [["pkg": [product.packageName(for: number)]]],
      ]
      func release() throws -> VendorPackageRelease {
        try VendorPackageRelease(
          data: JSONSerialization.data(withJSONObject: record), product: product, number: number,
          platform: "arm64_golden_gate")
      }
      XCTAssertEqual(try release().sha256, hash)
      record["sha256"] = "no_check"
      if product == .zoom {
        XCTAssertThrowsError(try release())
      } else {
        XCTAssertNil(try release().sha256)
      }
      record["sha256"] = hash
      record["url"] = address + "?mirror=another"
      XCTAssertThrowsError(try release())
      record["url"] = address
      record["version"] = "7.2.5.90526"
      XCTAssertThrowsError(try release())
      record["version"] = number
      record["artifacts"] = [
        ["pkg": [product.packageName(for: number)]], ["installer": ["script"]],
      ]
      XCTAssertThrowsError(try release())
    }
  }

  func testVendorDigestCopiesOnlyRegularFileRegardlessOfSharedOffset() throws {
    let root = try folder()
    let url = root.appending(path: "payload")
    let dest = root.appending(path: "copy")
    let contents = Data(repeating: 0x12, count: 1024 * 1024 + 3)
    try contents.write(to: url)
    try Data().write(to: dest)
    let input = try FileHandle(forReadingFrom: url)
    let output = try FileHandle(forWritingTo: dest)
    defer {
      try? input.close()
      try? output.close()
    }
    try input.seek(toOffset: 47)
    let checksum = try VendorPackage.digest(input, copyingTo: output)
    XCTAssertEqual(try input.offset(), 47)
    XCTAssertEqual(checksum.count, 32)
    XCTAssertEqual(try VendorPackage.digest(input), checksum)
    XCTAssertEqual(try Data(contentsOf: dest), contents)
    let pipe = Pipe()
    XCTAssertThrowsError(try VendorPackage.digest(pipe.fileHandleForReading))
    XCTAssertThrowsError(try VendorPackage.digest(FileHandle.nullDevice))
  }

  func testGuidedInstallersNeverAcceptOtherDownloadHostsOrChannels() throws {
    for provider: GuidedInstaller in [.logi, .expressVPN] {
      let number = provider == .logi ? "3.0.1" : "14.4.0.17595"
      let app = application(
        provider.product, URL(filePath: "/Applications/" + provider.appName), number)
      XCTAssertTrue(provider.supports(app, release: number))
      XCTAssertFalse(provider.supports(app, release: number + ".1"))
      XCTAssertFalse(provider.supports(application(.discord, app.fileURL, number), release: number))
      let data = try JSONEncoder().encode([
        "token": provider.rawValue, "version": number,
        "sha256": String(repeating: "f", count: 64), "url": "https://example.com/vendor.zip",
      ])
      XCTAssertThrowsError(try provider.downloadRecord(data: data, number: number))
    }
    let feed = Data(
      #"{"appId":"optionsplus5","channel":"public","platform":"osx","version":"3.0.1"}"#.utf8)
    XCTAssertTrue(GuidedInstaller.logiReleaseMatches(feed, number: "3.0.1"))
    XCTAssertFalse(GuidedInstaller.logiReleaseMatches(feed, number: "3.0.2"))
  }
}

extension VendorUpdateTest {
  func testMagicianRequiresAManualInstallerAndNeverEntersThePrivilegedAllowlist() throws {
    let provider = GuidedInstaller.magician
    let version = "9.0.1.950"
    let file = "Samsung_Magician_Installer_Official_\(version).pkg"
    let address = "https://download.semiconductor.samsung.com/resources/software-resources/" + file
    let hash = String(repeating: "2", count: 64)
    var record: [String: Any] = [
      "token": provider.rawValue, "version": version, "url": address,
      "sha256": hash, "artifacts": [["installer": [["manual": file]]]],
    ]
    func check() throws -> URL {
      try provider.downloadRecord(
        data: JSONSerialization.data(withJSONObject: record), number: version
      ).url
    }
    XCTAssertNil(VendorPackage(rawValue: provider.product.rawValue))
    XCTAssertEqual(try check().absoluteString, address)
    record["sha256"] = "no_check"
    XCTAssertThrowsError(try check())
    record["sha256"] = hash
    record["url"] = address + "?redirect"
    XCTAssertThrowsError(try check())
    record["url"] = address
    record["artifacts"] = [["pkg": [file]]]
    XCTAssertThrowsError(try check())
    record["artifacts"] = [["installer": [["manual": "Other.pkg"]]]]
    XCTAssertThrowsError(try check())
    let fake = application(.magician, try folder().appending(path: provider.appName), "9.0.1.900")
    XCTAssertFalse(provider.supports(fake, release: version))
  }

  func testMagicianVerifiesMacAppAndServiceSeparatelyFromDrivers() throws {
    let number = "9.0.1.950"
    var packages = [String: Data]()
    var xml =
      #"<installer-gui-script><options rootVolumeOnly="true" hostArchitectures="arm64,x86_64"/>"#
    for (name, id, path) in [
      ("SamsungMagicianSW.pkg", "com.samsung.magician.softwarepkg", "/Applications"),
      ("SamsungMagicianSVC.pkg", "com.samsung.magician.svc", "/Library/LaunchAgents"),
      (
        "SamsungPortableSSDDriverTUniversal.pkg", "com.samsung.magicianpssduniversal.driverpkg",
        "/Library/Extensions"
      ),
      (
        "SamsungPortableSSDDriverXUniversal.pkg", "com.samsung.magicianpssduniversal.driverXpkg",
        "/Library/Extensions"
      ),
    ] {
      let version = path == "/Library/Extensions" ? "9.0.0" : number
      xml +=
        #"<pkg-ref id="\#(id)"/><pkg-ref id="\#(id)" version="\#(version)">#\#(name)</pkg-ref>"#
      let app =
        path == "/Applications"
        ? #"<bundle-version><bundle path="./SamsungMagician.app" CFBundleIdentifier="com.samsung.magician.8.0" CFBundleShortVersionString="\#(number)"/></bundle-version>"#
        : ""
      packages[name] = Data(
        #"<pkg-info identifier="\#(id)" version="\#(version)" relocatable="false" followSymLinks="false" install-location="\#(path)">\#(app)</pkg-info>"#
          .utf8)
    }
    xml += "</installer-gui-script>"
    func verify(_ record: String, version: String = "9.0.1.950") throws {
      try MagicianInstaller.verify(
        distribution: Data(record.utf8), packages: packages, expected: version)
    }
    XCTAssertNoThrow(try verify(xml))
    XCTAssertThrowsError(try verify(xml, version: "9.0.2.500"))
    XCTAssertThrowsError(
      try verify(xml.replacingOccurrences(of: "SamsungMagicianSW.pkg", with: "Another.pkg")))
    XCTAssertThrowsError(try verify(xml.replacingOccurrences(of: "arm64,x86_64", with: "i386")))
    let name = "SamsungMagicianSW.pkg"
    let main = String(decoding: try XCTUnwrap(packages[name]), as: UTF8.self)
    for original in [
      "/Applications", "com.samsung.magician.8.0", "com.samsung.magician.softwarepkg",
    ] {
      packages[name] = Data(main.replacingOccurrences(of: original, with: "other").utf8)
      XCTAssertThrowsError(try verify(xml), original)
    }
    packages[name] = Data(main.utf8)
    packages["unrelated.pkg"] = Data()
    XCTAssertThrowsError(try verify(xml))
  }

  func testAcrobatPatchNeedsEverySignedReferenceAndComponent() throws {
    let version = "26.003.22210"
    let id = "com.adobe.acrobat.AcrobatSCADCUpd2600322210"
    let ref = "com.adobe.acrobat.AcrobatUpd2600322210"
    let service = "com.adobe.AcroSCAServicesUpdater"
    var xml = "<installer-gui-script>"
    var packages = [String: Data]()
    for (name, identifier, reference, path) in [
      ("payload.pkg", id, ref, "/tmp/com.adobe.acrobat.updater"),
      ("acropython3.pkg", id + ".acropython3", ref + ".acropython3", "/tmp"),
      ("AcroSCAServicesUpdater.pkg", service, service, ""),
    ] {
      let location = path.isEmpty ? "" : #" install-location="\#(path)""#
      let number = identifier == service ? "0" : version
      xml += #"<pkg-ref id="\#(reference)" packageIdentifier="\#(identifier)"/>"#
      xml += #"<pkg-ref id="\#(reference)">#\#(name)</pkg-ref>"#
      xml += #"<pkg-ref id="\#(reference)" version="\#(number)">\#(name)</pkg-ref>"#
      packages[name] = Data(
        #"<pkg-info identifier="\#(identifier)" version="\#(number)" relocatable="false"\#(location)/>"#
          .utf8)
    }
    xml += "</installer-gui-script>"
    func verify(_ record: String, expected: String = "26.003.22210") throws {
      try AcrobatPatch.verify(
        distribution: Data(record.utf8), packages: packages, expected: expected)
    }
    XCTAssertNoThrow(try verify(xml))
    XCTAssertThrowsError(try verify(xml, expected: "26.003.22211"))
    for name in packages.keys {
      XCTAssertThrowsError(
        try verify(xml.replacingOccurrences(of: "#" + name, with: "#another.pkg")))
    }
    packages["payload.pkg"] = packages["acropython3.pkg"]
    XCTAssertThrowsError(try verify(xml))
    packages["payload.pkg"] = nil
    XCTAssertThrowsError(try verify(xml))
  }
}

extension VendorUpdateTest {
  func testAcrobatPatchRequiresExactUnifiedRegistrationAndBase() throws {
    let patch = VendorPackage.acrobat
    let info: [String: Any] = [
      "TrackName": "DC", "AcroSCA": true, "CFBundleIdentifier": patch.rawValue,
    ]
    let product: [String: Any] = [
      "ProductRoot": patch.appURL.path,
      "VersionFileURL": ["httpsURLBase": AcrobatPatch.base, "URL": AcrobatPatch.feedPath],
    ]
    func matches(_ level: Int, _ app: [String: Any] = info, _ registered: [String: Any] = product)
      -> Bool
    {
      AcrobatPatch.matches(
        info: app, app: patch.appURL, registration: registered,
        variant: [
          "bIsSingleClientApp": true, "SCAPackageLevel": level,
        ])
    }
    for level in 1...4 { XCTAssertTrue(matches(level)) }
    for level in [-1, 0, 5] { XCTAssertFalse(matches(level)) }
    var reader = info
    reader["CFBundleIdentifier"] = "com.adobe.Reader"
    XCTAssertFalse(matches(1, reader))
    reader = info
    reader["AcroSCA"] = false
    XCTAssertFalse(matches(1, reader))
    reader = info
    reader["TrackName"] = "Classic"
    XCTAssertFalse(matches(1, reader))
    var wrong = product
    wrong["ProductRoot"] = "/Applications/Copy.app"
    XCTAssertFalse(matches(1, info, wrong))
    wrong["ProductRoot"] = patch.appURL.path
    wrong["VersionFileURL"] = [
      "httpsURLBase": AcrobatPatch.base, "URL": "reader/current_version.txt",
    ]
    XCTAssertFalse(matches(1, info, wrong))
    let number = "26.003.22210"
    let release = try VendorPackageRelease(acrobatVersion: number)
    XCTAssertEqual(
      release.url.absoluteString,
      "https://ardownload3.adobe.com/pub/adobe/acrobat/mac/AcrobatDC/2600322210/AcrobatSCADCUpd2600322210.dmg"
    )
    XCTAssertEqual(patch.packageName(for: number), "AcrobatSCADCUpd2600322210.pkg")
    XCTAssertTrue(patch.isUpgrade(from: "26.003.22209", to: number))
    XCTAssertFalse(patch.isUpgrade(from: number, to: number))
    for wrong in [
      "26.3.22210", "26.003.22210/..", "26.003.00000\n", "11.003.22210", "0026.3.22210",
    ] {
      XCTAssertThrowsError(try VendorPackageRelease(acrobatVersion: wrong))
    }
    XCTAssertThrowsError(
      try AcrobatPatch.verify(distribution: Data(), packages: [:], expected: number))
  }

  func testCatalogAliasesRequireExactProductAndNeverCrossBlenderLTSSeries() async throws {
    let root = try folder()
    func entry(_ token: String, _ name: String, _ number: String) throws -> UpdateRepository.Entry {
      let record: [String: Any] = [
        "token": token, "version": number, "artifacts": [["app": [name]]],
        "depends_on": [:] as [String: String],
      ]
      return try JSONDecoder().decode(
        UpdateRepository.Entry.self, from: JSONSerialization.data(withJSONObject: record))
    }
    let records = try [
      entry("blender", "Blender.app", "5.3.1"), entry("blender@lts", "Blender.app", "5.2.6"),
      entry("samsung-magician", "Samsung Magician Software.app", "9.0.1.950"),
      entry("wrong", "Samsung Magician Software.app", "20.0.0"),
    ]
    let repo = UpdateRepositoryReuseCache {
      .init(entries: records, unsupportedBundleIdentifiers: [], expiresAt: .distantFuture)
    }.repository()
    for (number, expected) in [("5.2.5", "blender@lts"), ("4.5.4", nil), ("5.3.0", "blender")] {
      let app = application(.blender, root.appending(path: "Blender.app"), number)
      let result = await repo.entry(for: app)
      XCTAssertEqual(result?.token, expected)
    }
    for (id, filename, expected) in [
      ("com.samsung.magician.8.0", "SamsungMagician.app", "samsung-magician"),
      ("com.samsung.magician.8.0", "Another.app", nil), ("other", "SamsungMagician.app", nil),
    ] {
      let app = App.Bundle(
        version: Version(versionNumber: "9.0.2.500", buildNumber: nil), name: filename,
        bundleIdentifier: id, fileURL: root.appending(path: filename), source: .none)
      let result = await repo.entry(for: app)
      XCTAssertEqual(result?.token, expected)
      if expected != nil {
        let update = try await HomebrewUpdateChecker(with: app, repository: repo).check()
        XCTAssertFalse(update.updateAvailable)
        XCTAssertFalse(update.usesBuiltInUpdater)
      }
    }
  }
}

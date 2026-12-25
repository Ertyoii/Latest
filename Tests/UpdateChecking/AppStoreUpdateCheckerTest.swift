//
//  AppStoreUpdateCheckerTest.swift
//  Latest Tests
//
//  Created by ertyoii on 12.05.26.
//  Copyright © 2026 Max Langer. All rights reserved.
//
//  Fork contributions © 2026 ertyoii. First committed in this fork 2026-05-12.
//  Licensed under GPL-3.0; see LICENSE.md.

import CommerceKit
import StoreFoundation
import Synchronization
import XCTest

@testable import Latest

class AppStoreUpdateCheckerTest: XCTestCase {
  @MainActor
  func testDownloadObserverRegistrationReturnsRemovableStringToken() {
    let observer = PassiveAppStoreDownloadObserver()
    let queue = CKDownloadQueue.shared()
    let token: String = queue.add(observer)
    defer { queue.removeObserver(token) }
    XCTAssertFalse(token.isEmpty)
  }

  @MainActor
  func testMissingPurchaseResponseSurvivesSwiftAsyncImport() async throws {
    let purchase = SSPurchase(buyParameters: "")
    let (_, completed, response) = try await EmptyAppStorePurchaseController().perform(
      purchase, withOptions: 0)
    XCTAssertFalse(completed)
    XCTAssertNil(response, "A missing callback response must not be force-unwrapped by Swift")
  }

  @MainActor
  func testMacOfferPreparesAnUpdateAndStaleMetadataUsesTheOriginalRedownload() async throws {
    let config = URLSessionConfiguration.ephemeral
    config.protocolClasses = [AppStoreLookupURLProtocol.self]
    let session = URLSession(configuration: config)
    defer { session.invalidateAndCancel() }
    let app = makeTestApp(name: "Kindle", version: "7.67", remoteVersion: "7.68")
    let url = URL(string: "macappstore://apps.apple.com/us/app/id302584613?mt=12")!
    for target in ["7.68", "7.69"] {
      let operation = AppStoreUpdateOperation(
        app: app.bundle, itemIdentifier: 302_584_613, pageURL: url, targetVersion: target)
      let prepared = await operation.preparePurchase(session: session)
      let purchase = try XCTUnwrap(prepared)
      XCTAssertTrue(purchase.isUpdate)
      XCTAssertEqual(purchase.itemIdentifier, 302_584_613)
      XCTAssertEqual(purchase.downloadMetadata?.itemIdentifier, 302_584_613)
      XCTAssertEqual(purchase.downloadMetadata?.kind, "software")
      XCTAssertEqual(purchase.isRedownload, target != "7.68")
      let redownload =
        "productType=C&price=0&salableAdamId=302584613&pg=default&appExtVrsId=0&pricingParameters=STDRDL"
      XCTAssertEqual(
        purchase.buyParameters,
        target == "7.68" ? AppStoreLookupURLProtocol.updateParams : redownload)
    }
  }

  func testOfferRejectsUnrelatedAppsPlatformsVersionsAndUnexpectedPurchaseFields() {
    let html = AppStoreLookupURLProtocol.productPage
    for (original, replacement) in [
      ("serialized-server-data", "unrelated-data"), ("com.example.Kindle", "com.example.Other"),
      (#""adamId":"302584613""#, #""adamId":"1""#), (#""mac""#, #""iphone""#),
      ("appExtVrsId=567", "appExtVrsId=568"), ("salableAdamId=302584613", "salableAdamId=1"),
      ("SWUPD", "STDRDL"), ("price=0", "price=1"), ("price=0", "price=0&price=0"),
      ("price=0", "price=0&unexpected=true"),
    ] {
      let modified = html.replacingOccurrences(of: original, with: replacement)
      XCTAssertNil(
        AppStoreUpdateOffer(
          html: Data(modified.utf8), itemIdentifier: 302_584_613,
          bundleIdentifiers: ["com.example.Kindle"], version: "7.68"),
        "Accepted \(replacement)")
    }
  }

  @MainActor
  func testCancellingOfferLookupDoesNotPrepareAFallbackPurchase() async {
    let config = URLSessionConfiguration.ephemeral
    config.protocolClasses = [ControlledAppStoreURLProtocol.self]
    let session = URLSession(configuration: config)
    let control = ControlledAppStoreURLProtocol.Control(failure: nil, firstEmptyStatus: nil)
    ControlledAppStoreURLProtocol.controls.withLock { $0["id123"] = control }
    defer {
      session.invalidateAndCancel()
      ControlledAppStoreURLProtocol.controls.withLock { $0["id123"] = nil }
    }
    let app = makeTestApp(name: "Cancelled", version: "1", remoteVersion: "2")
    let operation = AppStoreUpdateOperation(
      app: app.bundle, itemIdentifier: 123,
      pageURL: URL(string: "macappstore://apps.apple.com/app/id123")!,
      targetVersion: "2")
    let completed = expectation(description: "Offer lookup stopped")
    let task = Task { @MainActor in
      let purchase = await operation.preparePurchase(session: session)
      XCTAssertNil(purchase)
      completed.fulfill()
    }
    await fulfillment(of: [control.started], timeout: 2)
    operation.cancel()
    await fulfillment(of: [completed], timeout: 1)
    await task.value
    XCTAssertEqual(control.requestCount, 1)
  }

  func testDownloadFieldsCanBeAbsentBeforeProgressStarts() {
    let download = SSDownload()
    download.metadata = nil
    download.status = nil
    XCTAssertNil(download.metadata)
    XCTAssertNil(download.status)

    let status = SSDownloadStatus()
    status.error = nil
    XCTAssertNil(status.error)
    XCTAssertNil(status.activePhase)

    let response = SSPurchaseResponse()
    response.downloads = nil
    XCTAssertNil(response.downloads)

    let metadata = SSDownloadMetadata(kind: "software")
    XCTAssertEqual(metadata.kind, "software")
  }

  @MainActor
  func testNativeActionKeepsItsCapabilityWhenCheckedUnderManualPreference() async throws {
    let configuration = URLSessionConfiguration.ephemeral
    configuration.protocolClasses = [AppStoreLookupURLProtocol.self]
    let session = URLSession(configuration: configuration)
    defer { session.invalidateAndCancel() }
    let app = App.Bundle(
      version: Version(versionNumber: "1", buildNumber: nil), name: "Native",
      bundleIdentifier: "com.example.native.\(UUID())", fileURL: temporaryAppURL(),
      source: .appStore)
    let update = try await AppStoreUpdateChecker(
      with: app, session: session, installer: { .appStore }
    ).check()
    guard case .builtIn = update.updateAction else {
      return XCTFail(
        "A native app must retain its update capability when manual mode later changes")
    }
    let wrappedURL = temporaryAppURL()
    try writeReceipt(
      at: wrappedURL.appendingPathComponent("Contents/Wrapper/Wrapper.app/_MASReceipt/receipt"))
    let wrapped = App.Bundle(
      version: app.version, name: "Wrapped", bundleIdentifier: "com.example.wrapped.\(UUID())",
      fileURL: wrappedURL, source: .appStore)
    let wrappedUpdate = try await AppStoreUpdateChecker(
      with: wrapped, session: session, installer: { .appStore }
    )
    .check()
    guard case .external = wrappedUpdate.updateAction else {
      return XCTFail("Wrapped iOS apps must keep their external-only capability")
    }
  }

  @MainActor
  func testInspectAndInstallDispatchSeparateActionsForTheSameCheckedProduct() async throws {
    let config = URLSessionConfiguration.ephemeral
    config.protocolClasses = [AppStoreLookupURLProtocol.self]
    let session = URLSession(configuration: config)
    defer { session.invalidateAndCancel() }
    let bundle = App.Bundle(
      version: Version(versionNumber: "1", buildNumber: nil), name: "Native",
      bundleIdentifier: "com.example.preview.\(UUID())", fileURL: temporaryAppURL(),
      source: .appStore)
    let preference = Mutex(AppStoreUpdateSettings.Installer.latest)
    let intents = Mutex([AppStoreUpdateButton.Intent]())
    let checker = AppStoreUpdateChecker(
      with: bundle, session: session, installer: { preference.withLock { $0 } },
      handoff: { app, entry, intent in
        XCTAssertTrue(app === bundle)
        XCTAssertEqual(entry.appStoreIdentifier, 302_584_613)
        XCTAssertEqual(entry.storeName, "Sample")
        XCTAssertEqual(entry.developerName, "Sample Inc.")
        intents.withLock { $0.append(intent) }
      })
    let update = try await checker.check()
    guard case .builtIn(let preview?, _) = update.updateAction else {
      return XCTFail("The native product must have a read-only preview.")
    }
    let app = App(bundle: bundle, update: .success(update), isIgnored: false)
    let queue = UpdateQueue.shared
    let service = AppUpdateService(queue: queue)
    let wasSuspended = queue.isSuspended
    queue.isSuspended = true
    defer {
      queue.cancelUpdate(for: bundle.identifier)
      queue.isSuspended = wasSuspended
    }
    XCTAssertTrue(intents.withLock { $0.isEmpty })
    preview(bundle)
    XCTAssertEqual(intents.withLock { $0 }, [.inspect])
    preference.withLock { $0 = .assistedAppStore }
    XCTAssertFalse(service.isUpdating(app))
    service.update(app)
    XCTAssertEqual(intents.withLock { $0 }, [.inspect, .update])
    XCTAssertFalse(service.isUpdating(app))
  }

  @MainActor
  func testNativeUpdateClickImmediatelyQueuesOnceWithoutOpeningSetup() async throws {
    let config = URLSessionConfiguration.ephemeral
    config.protocolClasses = [AppStoreLookupURLProtocol.self]
    let session = URLSession(configuration: config)
    defer { session.invalidateAndCancel() }
    let bundle = App.Bundle(
      version: Version(versionNumber: "1", buildNumber: nil), name: "Native",
      bundleIdentifier: "com.example.store.\(UUID())", fileURL: temporaryAppURL(), source: .appStore
    )
    let update = try await AppStoreUpdateChecker(
      with: bundle, session: session, installer: { .latest }
    ).check()
    let app = App(bundle: bundle, update: .success(update), isIgnored: false)
    let queue = UpdateQueue.shared
    let suspended = queue.isSuspended
    queue.isSuspended = true
    defer {
      queue.cancelUpdate(for: bundle.identifier)
      queue.isSuspended = suspended
    }
    let service = AppUpdateService(queue: queue)
    service.update(app)
    service.update(app)
    XCTAssertTrue(service.isUpdating(app))
    XCTAssertEqual(
      queue.operations.compactMap { $0 as? AppStoreUpdateOperation }
        .filter { $0.appIdentifier == bundle.identifier }.count, 1)
    XCTAssertFalse(UpdateInstallHelperAlert.shared.isPresented)
  }

  func testTransportCancellationDoesNotTryAnotherEntity() async throws {
    let (checker, session, control, identifier) = controlledLookup(failure: .cancelled)
    defer {
      session.invalidateAndCancel()
      ControlledAppStoreURLProtocol.controls.withLock { $0[identifier] = nil }
    }
    do {
      _ = try await checker.check()
      XCTFail("A cancelled transport must fail")
    } catch {
      XCTAssertTrue(error is CancellationError || (error as? URLError)?.code == .cancelled)
    }
    XCTAssertEqual(control.requestCount, 1)
  }

  func testTimeoutStopsAfterOneRequestWhileMissingResultsTryTheNextEntity() async throws {
    let outcomes: [(URLError.Code?, Int)] = [(.timedOut, 200), (nil, 200), (nil, 404)]
    for (failure, firstStatusCode) in outcomes {
      let (checker, session, control, identifier) = controlledLookup(
        failure: failure, firstEmptyStatus: firstStatusCode)
      defer {
        session.invalidateAndCancel()
        ControlledAppStoreURLProtocol.controls.withLock { $0[identifier] = nil }
      }
      if let failure {
        do {
          _ = try await checker.check()
          XCTFail("Expected a transport error")
        } catch {
          XCTAssertEqual((error as? URLError)?.code, failure)
        }
        XCTAssertEqual(control.requestCount, 1)
      } else {
        let update = try await checker.check()
        XCTAssertEqual(update.remoteVersion.versionNumber, "2.0")
        XCTAssertEqual(control.requestCount, 2)
      }
    }
  }

  func testProductPagePreservesPathQueryAndFractionalReleaseDate() throws {
    func entry(_ page: String, id: UInt64 = 123) throws -> AppStoreEntry {
      let json = """
        {"version":"2","minimumOsVersion":"14.0","bundleId":"com.example.app",
         "trackId":\(id),"trackViewUrl":"\(page)","currentVersionReleaseDate":"2026-10-02T03:19:36.125Z"}
        """
      return try JSONDecoder().decode(AppStoreEntry.self, from: Data(json.utf8))
    }
    let product = try entry(
      "https://apps.apple.com/us/app/https-tools/id123?source=https%3A%2F%2Ftest")
    XCTAssertEqual(
      product.pageURL.absoluteString,
      "macappstore://apps.apple.com/us/app/https-tools/id123?source=https%3A%2F%2Ftest")
    XCTAssertEqual(
      product.date, try Date("2026-10-02T03:19:36Z", strategy: .iso8601).addingTimeInterval(0.125))
    XCTAssertEqual(try entry("https://itunes.apple.com/app/id123").pageURL.scheme, "macappstore")
    for page in [
      "https://apps.apple.com/app/id124", "file:///app/id123",
      "https://apps.apple.com.example/app/id123", "https://user@apps.apple.com/app/id123",
      "https://apps.apple.com:8080/app/id123", "http://apps.apple.com/app/id123",
    ] {
      XCTAssertThrowsError(try entry(page), page)
    }
    XCTAssertThrowsError(try entry("https://apps.apple.com/app/id0", id: 0))
  }

  func testLookupRejectsPartialResponsesAndUnrelatedBundles() async throws {
    for status in [206, 200] {
      let (checker, session, control, identifier) = controlledLookup()
      defer {
        session.invalidateAndCancel()
        ControlledAppStoreURLProtocol.controls.withLock { $0[identifier] = nil }
      }
      let lookup = Task { try await checker.check() }
      await fulfillment(of: [control.started], timeout: 2)
      let request = try XCTUnwrap(control.firstRequest)
      request.complete(
        statusCode: status, bundleIdentifier: status == 200 ? "com.example.other" : identifier)
      do {
        _ = try await lookup.value
        XCTFail("Unexpected release from status \(status)")
      } catch {
        XCTAssertEqual((error as? URLError)?.code, .badServerResponse)
      }
      XCTAssertEqual(control.requestCount, 1)
    }
  }

  func testCancelledLookupReaderStopsWhileSharedFetchContinues() async throws {
    let (checker, session, control, identifier) = controlledLookup()
    defer {
      session.invalidateAndCancel()
      ControlledAppStoreURLProtocol.controls.withLock { $0[identifier] = nil }
    }
    let stopped = expectation(description: "Cancelled reader stopped before transport completed")
    let reader = Task {
      let result: Result<App.Update, Error>
      do { result = .success(try await checker.check()) } catch { result = .failure(error) }
      stopped.fulfill()
      return result
    }
    await fulfillment(of: [control.started], timeout: 2)
    reader.cancel()
    await fulfillment(of: [stopped], timeout: 0.5)
    let otherReader = Task { try await checker.check() }
    let request = try XCTUnwrap(control.firstRequest)
    request.complete()
    let cancelled = await reader.value
    guard case .failure(let error) = cancelled else {
      return XCTFail("Cancelled lookup returned an update")
    }
    XCTAssertTrue(error is CancellationError)
    let update = try await otherReader.value
    XCTAssertEqual(update.remoteVersion.versionNumber, "2.0")
    XCTAssertEqual(control.requestCount, 1, "Readers must share the unfinished fetch")
  }

  private func controlledLookup(
    failure: URLError.Code? = nil, firstEmptyStatus: Int? = nil
  ) -> (
    AppStoreUpdateChecker, URLSession, ControlledAppStoreURLProtocol.Control, String
  ) {
    let identifier = "com.example.lookup.\(UUID())"
    let control = ControlledAppStoreURLProtocol.Control(
      failure: failure, firstEmptyStatus: firstEmptyStatus)
    ControlledAppStoreURLProtocol.controls.withLock { $0[identifier] = control }
    let configuration = URLSessionConfiguration.ephemeral
    configuration.protocolClasses = [ControlledAppStoreURLProtocol.self]
    let session = URLSession(configuration: configuration)
    let app = App.Bundle(
      version: Version(versionNumber: "1.0", buildNumber: nil), name: "Lookup",
      bundleIdentifier: identifier, fileURL: temporaryAppURL(), source: .appStore)
    return (
      AppStoreUpdateChecker(with: app, session: session), session, control, identifier
    )
  }

  func testNativeMacAppStoreAppsPreferDesktopLookupBeforeFallback() throws {
    XCTAssertEqual(
      AppStoreUpdateChecker.lookupEntityTypes(isIOSAppBundle: false),
      ["desktopSoftware", "macSoftware"])
  }

  func testWrappedIOSAppsSkipDesktopLookup() throws {
    XCTAssertEqual(
      AppStoreUpdateChecker.lookupEntityTypes(isIOSAppBundle: true), ["macSoftware"])
  }

  func testLookupBundleIdentifiersPreferExactIdentifierBeforeAliases() throws {
    XCTAssertEqual(
      AppStoreUpdateChecker.lookupBundleIdentifiers(for: "com.example.App"),
      ["com.example.App"]
    )
  }

  func testLookupBundleIdentifiersIncludeLegacyIWorkAliases() throws {
    XCTAssertEqual(
      AppStoreUpdateChecker.lookupBundleIdentifiers(for: "com.apple.iWork.Keynote"),
      ["com.apple.iWork.Keynote", "com.apple.Keynote"]
    )
    XCTAssertEqual(
      AppStoreUpdateChecker.lookupBundleIdentifiers(for: "com.apple.iWork.Numbers"),
      ["com.apple.iWork.Numbers", "com.apple.Numbers"]
    )
    XCTAssertEqual(
      AppStoreUpdateChecker.lookupBundleIdentifiers(for: "com.apple.iWork.Pages"),
      ["com.apple.iWork.Pages", "com.apple.Pages"]
    )
  }

  func testMissingReceiptDoesNotClassifyAnAppAsPurchased() throws {
    let appURL = temporaryAppURL()
    try FileManager.default.createDirectory(at: appURL, withIntermediateDirectories: true)
    XCTAssertNil(AppStoreReceipt.find(inContentsAt: appURL.path + "/Contents"))
  }

  func testFindsStandardMacAppReceipt() throws {
    let appURL = temporaryAppURL()
    try writeReceipt(at: appURL.appending(path: "Contents/_MASReceipt/receipt"))
    XCTAssertEqual(AppStoreReceipt.find(inContentsAt: appURL.path + "/Contents"), .standard)
    XCTAssertFalse(AppStoreUpdateChecker.isIOSAppBundle(at: appURL))
  }

  func testFindsWrappedIOSReceipt() throws {
    let appURL = temporaryAppURL()
    let receiptURL = appURL.appendingPathComponent(
      "Contents/Wrapper/WrappedBundle.app/_MASReceipt/receipt", isDirectory: false)
    try writeReceipt(at: receiptURL)
    guard case .wrapped(let url) = AppStoreReceipt.find(inContentsAt: appURL.path + "/Contents")
    else { return XCTFail("Missing wrapped receipt") }
    XCTAssertEqual(url.resolvingSymlinksInPath(), receiptURL.resolvingSymlinksInPath())
    XCTAssertTrue(AppStoreUpdateChecker.isIOSAppBundle(at: appURL))
  }

  func testStandardReceiptTakesPriorityOverCachedWrappedReceipt() throws {
    let appURL = temporaryAppURL()
    let contents = appURL.path + "/Contents"
    let wrapped = appURL.appendingPathComponent(
      "Contents/Wrapper/WrappedBundle.app/_MASReceipt/receipt", isDirectory: false)
    try writeReceipt(at: wrapped)
    let previous = try XCTUnwrap(AppStoreReceipt.find(inContentsAt: contents))
    try writeReceipt(at: appURL.appending(path: "Contents/_MASReceipt/receipt"))
    XCTAssertEqual(AppStoreReceipt.find(inContentsAt: contents, previous: previous), .standard)
    XCTAssertFalse(AppStoreUpdateChecker.isIOSAppBundle(at: appURL))
  }

  @MainActor
  func testSparseAndOutOfOrderStoreProgressKeepsTheLastMeasurement() {
    let app = makeTestApp(name: "Store progress", version: "1", remoteVersion: "2")
    let operation = AppStoreUpdateOperation(
      app: app.bundle, itemIdentifier: 123, pageURL: AppStoreUpdateSettings.updatesPage,
      targetVersion: "2")
    func receive(_ phase: Int64?, _ loaded: Int64, _ total: Int64) -> UpdateActionPresentation {
      operation.receiveProgress(phase: phase, loaded: loaded, total: total)
      return .make(for: app, progressState: operation.progressState)
    }
    let measured = receive(0, 60, 100)
    XCTAssertEqual(receive(nil, 0, 0), measured)
    XCTAssertEqual(receive(0, 45, 100), measured)
    XCTAssertEqual(
      receive(0, 75, 0),
      .make(for: app, progressState: .downloading(loadedSize: 75, totalSize: 100)))
    let unmeasured = receive(1, 0, 0)
    XCTAssertEqual(unmeasured, .make(for: app, progressState: .extracting(progress: nil)))
    XCTAssertEqual(receive(0, 100, 100), unmeasured)
    let extracting = receive(1, 1, 2)
    XCTAssertEqual(extracting, .make(for: app, progressState: .extracting(progress: 0.5)))
    XCTAssertEqual(receive(1, 0, 0), extracting)
    XCTAssertEqual(receive(1, 1, 4), extracting)
  }

  @MainActor
  func testDownloadCanBeDeletedBeforeMainActorHandlesRemoval() async throws {
    let directory = temporaryAppURL()
    let folder = directory.appendingPathComponent("123")
    try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
    let payload = Data("finished package".utf8)
    let receipt = Data("finished receipt".utf8)
    try payload.write(to: folder.appendingPathComponent("update.pkg"))
    try receipt.write(to: folder.appendingPathComponent("receipt"))
    let app = makeTestApp(name: "Store fixture", version: "1", remoteVersion: "2")
    let installations = Mutex(0)
    let op = AppStoreUpdateOperation(
      app: app.bundle, itemIdentifier: 123, pageURL: AppStoreUpdateSettings.updatesPage,
      targetVersion: "2", downloadDirectory: directory
    ) { package, url, data in
      XCTAssertEqual(try package.readToEnd(), payload)
      XCTAssertEqual(url, app.fileURL)
      XCTAssertEqual(data, receipt)
      installations.withLock { $0 += 1 }
    }
    let download = SSDownload()
    let metadata = SSDownloadMetadata(kind: "software")
    metadata.itemIdentifier = 123
    download.metadata = metadata
    let status = SSDownloadStatus()
    download.status = status
    let queue = CKDownloadQueue.shared()
    let completion = expectation(description: "Manual installation is already reconciled")
    let observer = NotificationCenter.default.addObserver(
      forName: .latestUpdateOperationDidFinish, object: op, queue: nil
    ) { notification in
      let completed = notification.object as? AppStoreUpdateOperation
      XCTAssertTrue(
        completed?.hasBegunCommit == true, "Do not schedule another discovery after reconciliation")
      completion.fulfill()
    }
    defer { NotificationCenter.default.removeObserver(observer) }
    op.downloadQueue(queue, statusChangedFor: download)
    try FileManager.default.removeItem(at: folder)
    status.error = NSError(domain: "PKInstallErrorDomain", code: 201)
    status.isCancelled = true
    op.downloadQueue(queue, changedWithRemoval: download)
    await fulfillment(of: [completion], timeout: 2)
    XCTAssertTrue(op.isFinished)
    XCTAssertNil(op.error)
    XCTAssertEqual(installations.withLock { $0 }, 1)
  }

  func testDownloadedArtifactsSurviveRemovalAndRefreshWhenInodeChanges() throws {
    let folder = temporaryAppURL().deletingPathExtension()
    try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
    let package = folder.appendingPathComponent("update.pkg")
    let receipt = folder.appendingPathComponent("receipt")
    try Data("partial".utf8).write(to: package)
    try Data("receipt-1".utf8).write(to: receipt)
    let artifacts = AppStoreDownloadArtifacts()
    defer { try? FileManager.default.removeItem(at: folder) }
    artifacts.capture(in: folder)
    // The store replaces partial files, then removes its folder before the UI can run.
    try Data("complete".utf8).write(to: package, options: .atomic)
    try Data("receipt-2".utf8).write(to: receipt, options: .atomic)
    artifacts.capture(in: folder)
    try FileManager.default.removeItem(at: folder)
    artifacts.capture(in: folder)
    let files = try XCTUnwrap(artifacts.take())
    XCTAssertEqual(try files.package?.readToEnd(), Data("complete".utf8))
    XCTAssertEqual(files.receiptData, Data("receipt-2".utf8))
    artifacts.capture(in: folder)
    XCTAssertNil(artifacts.take(), "Late callbacks cannot reopen a finished download")

  }

  func testReportedPackageAndEarlyMetadataReceiptSurviveStoreCleanup() throws {
    let root = temporaryAppURL()
    let cache = root.appendingPathComponent("com.apple.appstore")
    let legacyFolder = cache.appendingPathComponent("123")
    let directory = root.appendingPathComponent("com.apple.appstoreagent/com.apple.appstore")
      .appendingPathComponent(UUID().uuidString)
    try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
    let package = directory.appendingPathComponent("download.pkg")
    let payload = Data("complete local asset".utf8)
    let receipt = Data("receipt from an earlier callback".utf8)
    try payload.write(to: package)
    let artifacts = AppStoreDownloadArtifacts()
    artifacts.capture(in: legacyFolder, assetPaths: [package.path], receiptData: receipt)
    try FileManager.default.removeItem(at: directory)
    artifacts.capture(in: legacyFolder, assetPaths: [package.path], receiptData: Data())
    let files = try XCTUnwrap(artifacts.take())
    XCTAssertEqual(try files.package?.readToEnd(), payload)
    XCTAssertEqual(files.receiptData, receipt)
  }

  func testReportedPackageFromAnotherItemOrOutsideTheStoreCacheIsIgnored() throws {
    let root = temporaryAppURL()
    let cache = root.appendingPathComponent("com.apple.appstore")
    for directory in [
      cache.appendingPathComponent("456"), root.appendingPathComponent("elsewhere/123"),
    ] {
      try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
      let package = directory.appendingPathComponent("update.pkg")
      try Data("unrelated".utf8).write(to: package)
      let artifacts = AppStoreDownloadArtifacts()
      artifacts.capture(in: cache.appendingPathComponent("123"), assetPaths: [package.path])
      XCTAssertNil(artifacts.take()?.package)
    }
  }

  func testManualInstallRepairsOnlyPackageKitEntitlementFailure() {
    XCTAssertTrue(
      AppStoreDownloadArtifacts.requiresPackageInstallation(
        NSError(domain: "PKInstallErrorDomain", code: 201)))
    XCTAssertTrue(
      AppStoreDownloadArtifacts.requiresPackageInstallation(
        NSError(
          domain: "wrapper", code: 1,
          userInfo: [
            NSUnderlyingErrorKey:
              NSError(domain: "PKInstallErrorDomain", code: 201)
          ])))
    XCTAssertFalse(
      AppStoreDownloadArtifacts.requiresPackageInstallation(
        NSError(domain: "PKInstallErrorDomain", code: 202)))
    XCTAssertFalse(
      AppStoreDownloadArtifacts.requiresPackageInstallation(
        NSError(domain: NSURLErrorDomain, code: NSURLErrorCancelled)))
  }

  func testPackageKitRestrictionUsesHelperEvenWhenAppleMarksDownloadCancelled() {
    let error = NSError(domain: "PKInstallErrorDomain", code: 201)
    let result = AppStoreDownloadResult(
      failed: true, cancelled: true, error: error, wasCancelled: false)
    guard case .installPackage = result else {
      return XCTFail("Apple's cancellation flag must not skip the PackageKit workaround")
    }
    let userCancelled = AppStoreDownloadResult(
      failed: true, cancelled: true, error: error, wasCancelled: true)
    guard case .failed(let failure) = userCancelled else {
      return XCTFail("Cancelling in Latest must prevent installation")
    }
    XCTAssertTrue(failure is CancellationError)
  }

  @MainActor
  func testOnlyStoreInitiatedCancellationOffersRecovery() async throws {
    let app = makeTestApp(name: "Cancel fixture", version: "1", remoteVersion: "2")
    let url = URL(string: "macappstore://apps.apple.com/app/id123")!
    for userCancelled in [false, true] {
      let operation = AppStoreUpdateOperation(
        app: app.bundle, itemIdentifier: 123, pageURL: url, targetVersion: "2")
      if userCancelled { operation.cancel() }
      operation.finish(with: CancellationError())
      try await waitForHelper { operation.isFinished }
      if userCancelled {
        XCTAssertNil(operation.error)
      } else {
        let failure = try XCTUnwrap(operation.error as? AppStoreUpdateFailure)
        XCTAssertEqual(failure.pageURL, url)
        XCTAssertEqual(failure.explanation, "The App Store cancelled the download.")
      }
    }
  }

  func testDownloadRemovalDoesNotHideErrorsOrReportCancellationAsSuccess() {
    let error = NSError(domain: NSURLErrorDomain, code: NSURLErrorTimedOut)
    let errored = AppStoreDownloadResult(
      failed: false, cancelled: false, error: error, wasCancelled: false)
    guard case .failed(let failure) = errored else {
      return XCTFail("An error must take priority over Apple's failure flag")
    }
    XCTAssertEqual(failure as NSError, error)
    let cancelled = AppStoreDownloadResult(
      failed: false, cancelled: true, error: nil, wasCancelled: false)
    guard case .failed(let cancellation) = cancelled else {
      return XCTFail("A cancelled download must not report success")
    }
    XCTAssertTrue(cancellation is CancellationError)
  }

  func testRefreshDiscoversMacUpdateDespiteStaleHTTPCaches() async throws {
    let configuration = URLSessionConfiguration.ephemeral
    configuration.protocolClasses = [AppStoreLookupURLProtocol.self]
    let session = URLSession(configuration: configuration)
    defer { session.invalidateAndCancel() }
    let app = App.Bundle(
      version: Version(versionNumber: "7.67", buildNumber: "1.472078.10"),
      name: "Amazon Kindle", bundleIdentifier: "com.example.Kindle.\(UUID().uuidString)",
      fileURL: temporaryAppURL(), source: .appStore)
    let checker = AppStoreUpdateChecker(with: app, session: session)

    let update = try await checker.check()
    XCTAssertEqual(update.remoteVersion.versionNumber, "7.68")
    XCTAssertTrue(update.updateAvailable, "The available Mac release must appear as an update")
    XCTAssertEqual(update.minimumOSVersion?.majorVersion, 14)
    XCTAssertEqual(update.date, ISO8601DateFormatter().date(from: "2026-10-02T03:19:36Z"))
    guard case .html(let notes) = update.releaseNotes else {
      return XCTFail("The App Store response should retain its release notes")
    }
    XCTAssertEqual(notes, "- Fixed launch.\n- Improved sync.\nThanks for updating.")

    // An explicit refresh must fetch current metadata again, beyond the actor cache.
    await AppStoreUpdateChecker.invalidateLookupCache()
    let refreshed = try await checker.check()
    XCTAssertTrue(refreshed.updateAvailable)
    XCTAssertEqual(refreshed.remoteVersion.versionNumber, "7.68")
  }

  private func temporaryAppURL() -> URL {
    let url = FileManager.default.temporaryDirectory
      .appendingPathComponent(UUID().uuidString, isDirectory: true)
      .appendingPathExtension("app")
    addTeardownBlock {
      try? FileManager.default.removeItem(at: url)
    }
    return url
  }

  private func writeReceipt(at url: URL) throws {
    try FileManager.default.createDirectory(
      at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
    try Data().write(to: url)
  }

}

/// Observe the real queue without initiating or changing a download.
private final class PassiveAppStoreDownloadObserver: NSObject, CKDownloadQueueObserver {
  func downloadQueue(_ queue: CKDownloadQueue, changedWithAddition download: SSDownload) {}
  func downloadQueue(_ queue: CKDownloadQueue, changedWithRemoval download: SSDownload) {}
  func downloadQueue(_ queue: CKDownloadQueue, statusChangedFor download: SSDownload) {}
}

/// Exercise the Clang callback-to-async bridge without contacting the App Store.
private final class EmptyAppStorePurchaseController: CKPurchaseController {
  override func perform(
    _ purchase: SSPurchase, withOptions options: UInt64,
    completionHandler: SSPurchaseCompletion?
  ) {
    completionHandler?(purchase, false, nil, nil)
  }
}

/// Models two independent stale layers: a URL-keyed CDN and URLSession's HTTP cache.
private final class AppStoreLookupURLProtocol: URLProtocol, @unchecked Sendable {
  static let updateParams =
    "productType=C&price=0&salableAdamId=302584613&pricingParameters=SWUPD&pg=default&appExtVrsId=567"
  static let productPage = """
    <script type="application/json" id="serialized-server-data">
    {"data":[{"data":{
      "lockup":{"adamId":"302584613","bundleId":"com.example.Kindle"},
      "pageMetrics":{"pageRenderFields":{"platformContext":"mac"}},
      "shelfMapping":{"mostRecentVersion":{"seeAllAction":{"pageData":{
        "shelves":[{"items":[{"primarySubtitle":"7.68"}]}]
      }}}},
      "externalVersionIdentifier":567,"updateBuyParams":"\(updateParams)"
    }}]}
    </script>
    """

  override class func canInit(with request: URLRequest) -> Bool { true }
  override class func canonicalRequest(for request: URLRequest) -> URLRequest { request }

  override func startLoading() {
    let url = request.url!
    if url.host == "apps.apple.com" {
      XCTAssertEqual(url.absoluteString, "https://apps.apple.com/us/app/id302584613?platform=mac")
      respond(with: Self.productPage)
      return
    }
    let items = URLComponents(url: url, resolvingAgainstBaseURL: false)!.queryItems!
    let hasFreshURL = items.contains { $0.name == "t" && $0.value?.isEmpty == false }
    let bypassesLocalCache = request.cachePolicy == .reloadIgnoringLocalCacheData
    let fresh = hasFreshURL && bypassesLocalCache
    let entity = items.first { $0.name == "entity" }?.value
    let bundleID = items.first { $0.name == "bundleId" }!.value!
    // A newer iOS version must never replace a valid native Mac response.
    let version = entity == "desktopSoftware" ? (fresh ? "7.68" : "7.67") : "7.68.1"
    let body = """
      {"results":[{"version":"\(version)","minimumOsVersion":"14.0","bundleId":"\(bundleID)",
      "trackName":"Sample","artistName":"Sample Inc.",
      "releaseNotes":"- Fixed launch.<br>- Improved sync.<br />Thanks for updating.",
      "currentVersionReleaseDate":"2026-10-02T03:19:36Z",
      "trackViewUrl":"https://apps.apple.com/us/app/id302584613","trackId":302584613}]}
      """
    respond(with: body)
  }

  private func respond(with body: String) {
    client?.urlProtocol(
      self,
      didReceive: HTTPURLResponse(
        url: request.url!, statusCode: 200, httpVersion: nil, headerFields: nil)!,
      cacheStoragePolicy: .notAllowed)
    client?.urlProtocol(self, didLoad: Data(body.utf8))
    client?.urlProtocolDidFinishLoading(self)
  }

  override func stopLoading() {}
}

private final class ControlledAppStoreURLProtocol: URLProtocol, @unchecked Sendable {
  final class Control: @unchecked Sendable {
    let started = XCTestExpectation(description: "Transport started")
    private let lock = NSLock()
    private var requests = [ControlledAppStoreURLProtocol]()
    var requestCount: Int { lock.withLock { requests.count } }
    var firstRequest: ControlledAppStoreURLProtocol? { lock.withLock { requests.first } }
    func record(_ request: ControlledAppStoreURLProtocol) -> Bool {
      lock.withLock {
        requests.append(request)
        return requests.count == 1
      }
    }
    let failure: URLError.Code?
    let firstEmptyStatus: Int?
    init(failure: URLError.Code?, firstEmptyStatus: Int?) {
      self.failure = failure
      self.firstEmptyStatus = firstEmptyStatus
    }
  }
  static let controls = Mutex<[String: Control]>([:])
  override class func canInit(with request: URLRequest) -> Bool { true }
  override class func canonicalRequest(for request: URLRequest) -> URLRequest { request }
  override func startLoading() {
    let identifier =
      URLComponents(url: request.url!, resolvingAgainstBaseURL: false)?.queryItems?.first {
        $0.name == "bundleId"
      }?.value ?? request.url!.lastPathComponent
    guard let control = Self.controls.withLock({ $0[identifier] }) else { return }
    let isFirst = control.record(self)
    if isFirst { control.started.fulfill() }
    if let failure = control.failure {
      client?.urlProtocol(self, didFailWithError: URLError(failure))
    } else if let firstEmptyStatus = control.firstEmptyStatus {
      complete(empty: isFirst, statusCode: isFirst ? firstEmptyStatus : 200)
    }
  }
  func complete(empty: Bool = false, statusCode: Int = 200, bundleIdentifier: String? = nil) {
    let bundleID =
      bundleIdentifier ?? URLComponents(url: request.url!, resolvingAgainstBaseURL: false)?
      .queryItems?.first { $0.name == "bundleId" }?.value ?? ""
    let body =
      empty
      ? #"{"results":[]}"#
      : #"{"results":[{"version":"2.0","bundleId":"\#(bundleID)","minimumOsVersion":"14.0","trackViewUrl":"https://apps.apple.com/app/id123","trackId":123}]}"#
    client?.urlProtocol(
      self,
      didReceive: HTTPURLResponse(
        url: request.url!, statusCode: statusCode, httpVersion: nil, headerFields: nil)!,
      cacheStoragePolicy: .notAllowed)
    client?.urlProtocol(self, didLoad: Data(body.utf8))
    client?.urlProtocolDidFinishLoading(self)
  }
  override func stopLoading() {}
}

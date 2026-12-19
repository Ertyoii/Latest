import Sparkle
import Synchronization
import XCTest

@testable import Latest

@MainActor
final class SparkleUpdateCheckerTest: XCTestCase {
  private let app = App.Bundle(
    version: Version(versionNumber: "1.0", buildNumber: "100"), name: "Test",
    bundleIdentifier: "com.example.sparkle", fileURL: URL(filePath: "/tmp/Test.app"),
    source: .sparkle, modificationDate: .distantPast)

  private func update(
    description: String? = nil, notes: URL? = nil, info: URL? = nil, minimum: String? = nil
  ) -> App.Update {
    let release = SparkleUpdateChecker.Release(
      displayVersion: "2.0", build: "200", minimumSystemVersion: minimum, date: .distantPast,
      description: description, releaseNotesURL: notes, informationURL: info)
    return SparkleUpdateChecker.update(
      for: app, release: release, feed: URL(string: "https://example.invalid/updates/feed.xml"))
  }

  func testSparkleKeepsUsefulEmbeddedNotesAndConstrainsTheMinimumSystem() {
    let text = "<p>Fixed a crash when opening a new project.</p>"
    let result = update(
      description: text, notes: URL(string: "https://example.invalid/changes"), minimum: "101.2.3")
    guard case .html(let html) = result.releaseNotes else {
      return XCTFail("Missing embedded notes")
    }
    XCTAssertEqual(html, text)
    XCTAssertTrue(result.app === app)
    XCTAssertEqual(result.remoteVersion, Version(versionNumber: "2.0", buildNumber: "200"))
    XCTAssertEqual(result.date, .distantPast)
    XCTAssertEqual(result.minimumOSVersion?.minorVersion, 2)
    XCTAssertFalse(result.updateAvailable)
    XCTAssertTrue(result.usesBuiltInUpdater)
    XCTAssertEqual(result.source, .sparkle)
  }

  func testSparkleResolvesRelativeNotesAndPrefersAnExplicitFeedLink() {
    let link = #"<a href="../changelog">Release Notes</a>"#
    let explicit = URL(string: "https://example.invalid/notes.html")!
    for url in [nil, explicit] {
      let result = update(description: link, notes: url)
      guard case .url(let resolved) = result.releaseNotes else {
        return XCTFail("Missing notes URL")
      }
      XCTAssertEqual(
        resolved.absoluteString, url?.absoluteString ?? "https://example.invalid/changelog")
      XCTAssertTrue(result.updateAvailable)
    }
  }

  func testEmbeddedIndexYieldsToTheExplicitOrVersionMatchedLink() {
    let index = """
      <h2>Available installers</h2><ul>
      <li><a href="../notes/1.9">1.9 Planned update, September 2026</a></li>
      <li><a href="../notes/2.0">2.0 Planned update, December 2026</a></li>
      </ul>
      """
    let explicit = URL(string: "https://example.invalid/notes/current")!
    for link in [nil, explicit] {
      let result = update(description: index, notes: link)
      guard case .url(let resolved) = result.releaseNotes else {
        return XCTFail("An installer index is not a release body")
      }
      XCTAssertEqual(
        resolved.absoluteString, link?.absoluteString ?? "https://example.invalid/notes/2.0")
    }
  }

  func testInformationalReleasesAreNeverInstalledByUpdateAll() throws {
    for (link, label) in [
      ("https://vendor.example/upgrade", "vendor.example"),
      ("file:///tmp/Example.app", app.name),
      ("https://vendor.example@unrelated.example/page", app.name),
    ] {
      let result = update(info: try XCTUnwrap(URL(string: link)))
      XCTAssertTrue(result.updateAvailable)
      XCTAssertFalse(result.usesBuiltInUpdater)
      XCTAssertEqual(result.externalUpdaterName, label)
    }
  }

  func testAnInformationCheckCancelsAnUnexpectedDownloadAndAcknowledgesErrors() async throws {
    let checker = SparkleUpdateChecker(feedURL: nil)
    var cancelled = false
    do {
      _ = try await checker.readRelease {
        checker.showDownloadInitiated { cancelled = true }
      }
      XCTFail("Unexpected download during check")
    } catch LatestError.updateInfoUnavailable {}
    XCTAssertTrue(cancelled)
    let missing = SparkleUpdateChecker(feedURL: nil)
    var acknowledged = false
    do {
      _ = try await missing.readRelease {
        missing.showUpdateNotFoundWithError(URLError(.cannotFindHost)) { acknowledged = true }
      }
      XCTFail("Missing appcast item must report the original error")
    } catch let error as URLError {
      XCTAssertEqual(error.code, .cannotFindHost)
    }
    XCTAssertTrue(acknowledged)
  }

  func testCancelledCheckStopsSparkleAndIgnoresLateCallbacks() async {
    let checker = SparkleUpdateChecker(feedURL: nil)
    let started = expectation(description: "Sparkle registered cancellation")
    var cancellations = 0
    let request = Task {
      try await checker.readRelease {
        checker.showUserInitiatedUpdateCheck { cancellations += 1 }
        started.fulfill()
      }
    }
    await fulfillment(of: [started], timeout: 2)
    request.cancel()
    guard case .failure(let error) = await request.result else {
      return XCTFail("Expected cancellation")
    }
    XCTAssertTrue(error is CancellationError)
    XCTAssertEqual(cancellations, 1)
    var acknowledged = false
    checker.showUpdaterError(URLError(.cancelled)) { acknowledged = true }
    XCTAssertTrue(acknowledged)
  }

  func testTimeoutCancelsUnderlyingCheckEvenWhenItCallsBackSynchronously() async {
    let checker = SparkleUpdateChecker(feedURL: nil)
    var cancellations = 0
    do {
      _ = try await checker.readRelease(timeout: .milliseconds(10)) {
        checker.showUserInitiatedUpdateCheck {
          cancellations += 1
          checker.showUpdaterError(URLError(.cancelled)) {}
        }
      }
      XCTFail("Expected timeout")
    } catch {
      XCTAssertEqual((error as? URLError)?.code, .timedOut)
    }
    XCTAssertEqual(cancellations, 1)
  }

  func testSynchronousFailureIsDeliveredOnceAndRetiresDeadline() async {
    let checker = SparkleUpdateChecker(feedURL: nil)
    do {
      _ = try await checker.readRelease(timeout: .zero) {
        checker.showUserInitiatedUpdateCheck { XCTFail("A completed check must not be cancelled") }
        checker.showUpdaterError(URLError(.badServerResponse)) {}
        throw URLError(.cannotConnectToHost)
      }
      XCTFail("Expected error")
    } catch {
      XCTAssertEqual((error as? URLError)?.code, .badServerResponse)
    }
    await Task.yield()
  }

  func testBothSparkleDriversInterceptAutomaticReleaseNotesDownloads() {
    let selector = #selector(SPUUpdaterDelegate.updater(_:shouldDownloadReleaseNotesForUpdate:))
    XCTAssertTrue(SparkleUpdateChecker(feedURL: nil).responds(to: selector))
    XCTAssertTrue(
      SparkleUpdateOperation(appIdentifier: URL(filePath: "/tmp/Test.app")).responds(to: selector))
  }
}

@MainActor
final class SparkleUpdateOperationTest: XCTestCase {
  func testOversizedProgressReportsSaturateWithoutWrapping() async {
    let operation = makeOperation()
    let published = expectation(description: "Clamped totals")
    operation.progressHandler = { [weak operation] _ in
      guard case .downloading(let received, let expected, _) = operation?.progressState else {
        return
      }
      XCTAssertEqual(received, Int64.max)
      XCTAssertEqual(expected, Int64.max)
      published.fulfill()
    }
    operation.showDownloadDidReceiveExpectedContentLength(UInt64.max)
    operation.showDownloadDidReceiveData(ofLength: UInt64.max)
    operation.showDownloadDidReceiveData(ofLength: 1)
    await fulfillment(of: [published], timeout: 1)
    operation.finish()
  }

  func testDownloadProgressCoalescesAndUsesLatestByteCounts() async {
    let operation = makeOperation()
    let published = expectation(description: "Latest download totals")
    operation.progressHandler = { [weak operation] _ in
      guard
        case .downloading(let received, let expected, let cancellable) = operation?.progressState
      else { return }
      XCTAssertEqual(received, 130)
      XCTAssertEqual(expected, 130)
      XCTAssertTrue(cancellable)
      published.fulfill()
    }
    operation.showDownloadDidReceiveExpectedContentLength(100)
    operation.showDownloadDidReceiveData(ofLength: 60)
    operation.showDownloadDidReceiveData(ofLength: 70)
    await fulfillment(of: [published], timeout: 1)
    operation.finish()
  }

  func testPendingDownloadProgressCannotReplaceExtractionOrInstallation() async {
    let extracting = makeOperation()
    let installing = makeOperation()
    let staleDownload = expectation(description: "No download progress after phase transition")
    staleDownload.isInverted = true
    for operation in [extracting, installing] {
      operation.progressHandler = { [weak operation] _ in
        if case .downloading = operation?.progressState { staleDownload.fulfill() }
      }
      operation.showDownloadDidReceiveExpectedContentLength(100)
      operation.showDownloadDidReceiveData(ofLength: 100)
    }
    extracting.showDownloadDidStartExtractingUpdate()
    extracting.showExtractionReceivedProgress(0.5)
    installing.showInstallingUpdate(
      withApplicationTerminated: true, retryTerminatingApplication: {})

    await fulfillment(of: [staleDownload], timeout: 0.35)
    if case .extracting(let progress, let cancellable) = extracting.progressState {
      XCTAssertEqual(progress, 0.5)
      XCTAssertFalse(cancellable)
    } else {
      XCTFail("Extraction must remain visible")
    }
    if case .installing = installing.progressState {
      // Installation must not regress to downloading.
    } else {
      XCTFail("Installation must remain visible")
    }
    extracting.finish()
    installing.finish()
  }

  func testFallbackDownloadKeepsInstallerHandoffProtected() async {
    let operation = makeOperation()
    operation.showDownloadDidStartExtractingUpdate()
    let published = expectation(description: "Protected full download after delta failure")
    operation.progressHandler = { [weak operation] _ in
      guard
        case .downloading(let received, let expected, let cancellable) = operation?.progressState
      else { return }
      XCTAssertEqual(received, 20)
      XCTAssertEqual(expected, 100)
      XCTAssertFalse(cancellable)
      published.fulfill()
    }
    operation.showDownloadDidReceiveExpectedContentLength(100)
    operation.showDownloadDidReceiveData(ofLength: 20)
    await fulfillment(of: [published], timeout: 1)
    operation.cancel()
    XCTAssertFalse(operation.isCancelled)
    XCTAssertFalse(operation.isFinished)
    operation.finish()
  }

  func testCancellationFinishesAndCallsSparkleOnMainActor() async {
    let operation = makeOperation()
    let cancelled = expectation(description: "Sparkle cancellation callback")
    operation.showDownloadInitiated {
      XCTAssertTrue(Thread.isMainThread)
      cancelled.fulfill()
    }
    operation.showDownloadDidReceiveExpectedContentLength(100)
    await Task.detached { operation.cancel() }.value
    XCTAssertTrue(operation.isCancelled)
    XCTAssertTrue(operation.isFinished)
    await fulfillment(of: [cancelled], timeout: 1)
    if case .none = operation.progressState {
      // Completion clears progress synchronously, before actor cleanup.
    } else {
      XCTFail("Cancelled operation must clear its progress")
    }
  }

  func testCancelAfterInstallationHandoffWaitsForSuccessAndRefreshes() async {
    let operation = makeOperation()
    let notices = Mutex(0)
    let observer = NotificationCenter.default.addObserver(
      forName: .latestUpdateOperationDidFinish, object: operation, queue: nil
    ) { _ in notices.withLock { $0 += 1 } }
    defer { NotificationCenter.default.removeObserver(observer) }
    operation.showReady { XCTAssertEqual($0, .install) }
    await Task.detached { operation.cancel() }.value
    XCTAssertFalse(operation.isCancelled)
    XCTAssertFalse(operation.isFinished)
    operation.showUpdateInstalledAndRelaunched(false, acknowledgement: {})
    XCTAssertTrue(operation.isFinished)
    XCTAssertEqual(notices.withLock { $0 }, 1)

    let cancelled = makeOperation()
    cancelled.cancel()
    cancelled.showReady { XCTAssertEqual($0, .skip) }
  }

  func testClosedAppInstallationProtectsCommitWithoutReadyCallback() async {
    for beforeStageTwo in [true, false] {
      let operation = makeOperation()
      let notices = Mutex(0)
      let observer = NotificationCenter.default.addObserver(
        forName: .latestUpdateOperationDidFinish, object: operation, queue: nil
      ) { _ in notices.withLock { $0 += 1 } }
      defer { NotificationCenter.default.removeObserver(observer) }
      // Sparkle can replace a closed target before its stage-two callback arrives.
      if beforeStageTwo {
        operation.showDownloadDidStartExtractingUpdate()
      } else {
        operation.showInstallingUpdate(
          withApplicationTerminated: true, retryTerminatingApplication: {})
      }
      await Task.detached { operation.cancel() }.value
      XCTAssertFalse(operation.isCancelled)
      XCTAssertFalse(operation.isFinished)
      operation.showInstallingUpdate(
        withApplicationTerminated: true, retryTerminatingApplication: {})
      operation.showUpdateInstalledAndRelaunched(false, acknowledgement: {})
      XCTAssertTrue(operation.isFinished)
      XCTAssertEqual(notices.withLock { $0 }, 1)
    }
  }

  func testWaitingForTargetQuitOffersRetryThroughExistingOperation() async {
    let app = makeTestApp(name: "Sparkle target", version: "1", remoteVersion: "2")
    let queue = UpdateQueue()
    queue.isSuspended = true
    let operation = SparkleUpdateOperation(appIdentifier: app.identifier)
    queue.addOperation(operation)
    defer {
      operation.finish()
      queue.isSuspended = false
    }
    operation.showReady { XCTAssertEqual($0, .install) }
    var retries = 0
    operation.showInstallingUpdate(
      withApplicationTerminated: false, retryTerminatingApplication: { retries += 1 })
    let model = UpdateActionViewModel(app: app, updating: AppUpdateService(queue: queue))
    model.performAction()
    model.performAction()
    XCTAssertEqual(retries, 2, "A refused quit must remain retryable without creating a new update")
    XCTAssertFalse(operation.isFinished)
    XCTAssertFalse(operation.isCancelled)

    operation.showInstallingUpdate(
      withApplicationTerminated: true, retryTerminatingApplication: { retries += 100 })
    for _ in 0..<100 {
      if model.presentation == .make(for: app, progressState: .installing) { break }
      await Task.yield()
    }
    model.performAction()
    XCTAssertEqual(retries, 2, "The retry action must disappear after the target has quit")
  }

  private func makeOperation() -> SparkleUpdateOperation {
    SparkleUpdateOperation(appIdentifier: URL(fileURLWithPath: "/tmp/Sparkle.app"))
  }
}

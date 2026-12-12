// Fork contributions © 2026 ertyoii. Licensed under GPL-3.0; see LICENSE.md.

import Observation
import Synchronization
import XCTest

@testable import Latest

final class UpdateProgressTest: XCTestCase {
  @MainActor
  func testProgressOnlyInvalidatesCheckCommandAtScanBoundaries() {
    let service = UpdateCheckingService()
    let coordinator = UpdateCheckCoordinator()
    service.updateCheckerDidStartScanningForApps(coordinator)
    XCTAssertTrue(service.isIndeterminate)
    XCTAssertNil(service.progressFraction)
    let commandChanges = Mutex(0)
    withObservationTracking {
      _ = service.isRunning
    } onChange: {
      commandChanges.withLock { $0 += 1 }
    }
    service.updateChecker(coordinator, didStartCheckingApps: 2, generation: 1)
    XCTAssertEqual(service.progressFraction, 0)
    let progressChanges = Mutex(0)
    withObservationTracking {
      _ = service.progressFraction
    } onChange: {
      progressChanges.withLock { $0 += 1 }
    }
    let result = makeTestApp(name: "One", version: "1")
    service.updateChecker(coordinator, didCheckApps: [result], generation: 1)
    XCTAssertEqual(service.progressFraction, 0.5)
    XCTAssertEqual(progressChanges.withLock { $0 }, 1)
    XCTAssertEqual(commandChanges.withLock { $0 }, 0)
    service.updateCheckerDidFinishCheckingForUpdates(coordinator, generation: 1)
    XCTAssertEqual(commandChanges.withLock { $0 }, 1)
    XCTAssertFalse(service.isRunning)
    service.updateCheckerDidStartScanningForApps(coordinator)
    XCTAssertEqual(service.checkedApps, 0)
    XCTAssertNil(service.progressFraction)
  }

  @MainActor
  func testProgressRejectsLateBatchesFromReplacedOrFinishedScans() {
    let service = UpdateCheckingService()
    let coordinator = UpdateCheckCoordinator()
    let results = [makeTestApp(name: "One", version: "1"), makeTestApp(name: "Two", version: "1")]
    service.updateChecker(coordinator, didStartCheckingApps: 4, generation: 1)
    service.updateChecker(coordinator, didStartCheckingApps: 4, generation: 2)
    service.updateChecker(coordinator, didCheckApps: results, generation: 1)
    XCTAssertEqual(service.checkedApps, 0)
    service.updateChecker(coordinator, didCheckApps: results, generation: 2)
    XCTAssertEqual(service.progressFraction, 0.5)
    service.updateCheckerDidFinishCheckingForUpdates(coordinator, generation: 2)
    service.updateChecker(coordinator, didCheckApps: results, generation: 2)
    XCTAssertEqual(service.checkedApps, 2)
    XCTAssertFalse(service.isRunning)
  }

  @MainActor
  func testUpdateProgressAggregatesOverlappingBatches() {
    let service = UpdateCheckingService()
    let coordinator = UpdateCheckCoordinator()

    service.updateCheckerDidStartScanningForApps(coordinator)
    service.updateChecker(coordinator, didStartCheckingApps: 4, generation: 1)
    service.updateChecker(coordinator, didStartCheckingApps: 1, generation: 1)

    XCTAssertTrue(service.isRunning)
    XCTAssertFalse(service.isIndeterminate)
    XCTAssertEqual(service.totalApps, 5)

    service.updateCheckerDidFinishCheckingForUpdates(coordinator, generation: 1)
    XCTAssertTrue(service.isRunning)

    service.updateCheckerDidFinishCheckingForUpdates(coordinator, generation: 1)
    XCTAssertFalse(service.isRunning)
  }

  @MainActor
  func testReplacementBatchDiscardsProgressForCancelledGeneration() {
    let service = UpdateCheckingService()
    let coordinator = UpdateCheckCoordinator()

    service.updateCheckerDidStartScanningForApps(coordinator)
    service.updateChecker(coordinator, didStartCheckingApps: 38, generation: 1)
    service.updateChecker(
      coordinator, didCheckApps: [makeTestApp(name: "Checked", version: "1")], generation: 1)

    service.updateChecker(coordinator, didStartCheckingApps: 1, generation: 2)

    XCTAssertTrue(service.isRunning)
    XCTAssertEqual(service.checkedApps, 0)
    XCTAssertEqual(service.totalApps, 1)

    service.updateCheckerDidFinishCheckingForUpdates(coordinator, generation: 1)
    XCTAssertTrue(service.isRunning)

    service.updateCheckerDidFinishCheckingForUpdates(coordinator, generation: 2)
    XCTAssertFalse(service.isRunning)
  }

}

//
//  UpdateQueueTest.swift
//  Latest Tests
//
//  Created by ertyoii on 28.05.26.
//  Copyright © 2026 Max Langer. All rights reserved.
//
//  Fork contributions © 2026 ertyoii. First committed in this fork 2026-05-28.
//  Licensed under GPL-3.0; see LICENSE.md.

import Combine
import Synchronization
import XCTest

@testable import Latest

@MainActor
final class UpdateQueueTest: XCTestCase {
  func testInstallerHandoffCannotBeQueuedTwiceOrRestarted() async throws {
    let queue = UpdateQueue()
    queue.isSuspended = true
    defer { queue.isSuspended = false }
    let inProgress = TestUpdateOperation(identifier: URL(filePath: "/tmp/Committing.app"))
    try inProgress.beginCommit()
    queue.addOperation(inProgress)
    XCTAssertFalse(queue.contains(inProgress.appIdentifier))
    inProgress.complete()
    let started = expectation(description: "Queue acknowledged existing installer")
    let finished = expectation(description: "Existing installer finished")
    let waiting = TestUpdateOperation(identifier: URL(filePath: "/tmp/Queued.app"))
    let observation = waiting.observe(\.isExecuting, options: [.new]) { _, change in
      if change.newValue == true { started.fulfill() }
    }
    defer { observation.invalidate() }
    waiting.completionBlock = { finished.fulfill() }
    queue.addOperation(waiting)
    try waiting.beginCommit()
    waiting.progressState = .installing
    queue.isSuspended = false
    await fulfillment(of: [started], timeout: 2)
    waiting.cancel()
    XCTAssertTrue(waiting.isExecuting)
    XCTAssertFalse(waiting.isCancelled)
    if case .initializing = waiting.progressState { XCTFail("A second installation started") }
    waiting.complete()
    await fulfillment(of: [finished], timeout: 2)
  }

  func testWaitingCancellationRespectsQueueSlotsAndDoesNotStartAnInstaller() async {
    let queue = UpdateQueue()
    queue.maxConcurrentOperationCount = 1
    let entered = expectation(description: "Only slot in use")
    let first = TestUpdateOperation(identifier: URL(filePath: "/tmp/First.app"), didStart: entered)
    queue.addOperation(first)
    await fulfillment(of: [entered], timeout: 2)
    let cancelled = SparkleUpdateOperation(appIdentifier: URL(filePath: "/tmp/Waiting.app"))
    let done = expectation(description: "Cancelled operation left the queue")
    cancelled.completionBlock = { done.fulfill() }
    let executions = Mutex(0)
    let running = cancelled.observe(\.isExecuting, options: [.new]) { _, change in
      if change.newValue == true { executions.withLock { $0 += 1 } }
    }
    defer { running.invalidate() }
    queue.isSuspended = true
    queue.addOperation(cancelled)
    queue.cancelUpdate(for: cancelled.appIdentifier)
    XCTAssertTrue(cancelled.isCancelled)
    XCTAssertFalse(cancelled.isFinished)
    first.complete()
    queue.isSuspended = false
    await fulfillment(of: [done], timeout: 2)
    XCTAssertTrue(cancelled.isFinished)
    XCTAssertNil(cancelled.error)
    XCTAssertFalse(queue.contains(cancelled.appIdentifier))
    XCTAssertEqual(executions.withLock { $0 }, 0)
  }

  func testTerminalCallbacksCanReenterAndRaceWithoutChangingTheResult() {
    let operation = TestUpdateOperation(identifier: URL(filePath: "/tmp/Race.app"))
    let terminalCalls = Mutex(0)
    let notices = Mutex(0)
    let observer = NotificationCenter.default.addObserver(
      forName: .latestUpdateOperationDidFinish, object: operation, queue: nil
    ) { _ in notices.withLock { $0 += 1 } }
    defer { NotificationCenter.default.removeObserver(observer) }
    operation.progressHandler = { [weak operation] _ in
      guard let operation, case .none = operation.progressState else { return }
      terminalCalls.withLock { $0 += 1 }
      operation.cancel()
      operation.finish(with: URLError(.timedOut))
    }
    DispatchQueue.concurrentPerform(iterations: 100) { _ in operation.complete() }
    XCTAssertTrue(operation.isFinished)
    XCTAssertFalse(operation.isCancelled)
    XCTAssertNil(operation.error)
    XCTAssertEqual(terminalCalls.withLock { $0 }, 1)
    XCTAssertEqual(notices.withLock { $0 }, 1)
  }

  func testOperationReportsOnlyTheActualStartAndCompletion() async throws {
    let queue = UpdateQueue()
    let started = expectation(description: "Started")
    let finished = expectation(description: "Finished")
    let operation = TestUpdateOperation(
      identifier: URL(filePath: "/tmp/One.app"), didStart: started)
    operation.completionBlock = { finished.fulfill() }
    let executions = Mutex<[Bool]>([])
    let completions = Mutex<[Bool]>([])
    let running = operation.observe(\.isExecuting, options: [.new]) { _, change in
      if let value = change.newValue { executions.withLock { $0.append(value) } }
    }
    let done = operation.observe(\.isFinished, options: [.new]) { _, change in
      if let value = change.newValue { completions.withLock { $0.append(value) } }
    }
    defer {
      running.invalidate()
      done.invalidate()
    }
    XCTAssertTrue(operation.isAsynchronous)
    queue.addOperation(operation)
    await fulfillment(of: [started], timeout: 2)
    XCTAssertTrue(operation.isExecuting)
    XCTAssertFalse(operation.isFinished)
    XCTAssertTrue(queue.contains(operation.appIdentifier))
    operation.complete()
    await fulfillment(of: [finished], timeout: 2)
    operation.complete()
    XCTAssertEqual(executions.withLock { $0 }, [true, false])
    XCTAssertEqual(completions.withLock { $0 }, [true])
    XCTAssertFalse(queue.contains(operation.appIdentifier))
  }

  func testLateFailureCancellationAndProgressCannotRewriteTerminalResult() {
    for success in [true, false] {
      let operation = TestUpdateOperation(identifier: URL(filePath: "/tmp/Late.app"))
      let notices = Mutex(0)
      let observer = NotificationCenter.default.addObserver(
        forName: .latestUpdateOperationDidFinish, object: operation, queue: nil
      ) { _ in notices.withLock { $0 += 1 } }
      defer { NotificationCenter.default.removeObserver(observer) }
      if success {
        operation.complete()
      } else {
        operation.finish(with: URLError(.cannotCreateFile))
      }
      operation.finish(with: URLError(.cancelled))
      operation.cancel()
      operation.progressState = .downloading(loadedSize: 5, totalSize: 10)
      XCTAssertTrue(operation.isFinished)
      XCTAssertFalse(operation.isCancelled)
      XCTAssertThrowsError(try operation.beginCommit())
      XCTAssertEqual(notices.withLock { $0 }, success ? 1 : 0)
      if success {
        XCTAssertNil(operation.error)
        guard case .none = operation.progressState else {
          return XCTFail("Late progress replaced completion")
        }
      } else {
        XCTAssertEqual((operation.error as? URLError)?.code, .cannotCreateFile)
        guard case .error(let error) = operation.progressState else {
          return XCTFail("Lost the original error")
        }
        XCTAssertEqual((error as? URLError)?.code, .cannotCreateFile)
      }
    }
  }

  func testDuplicateUpdateOperationIsNotQueued() {
    let queue = UpdateQueue()
    let identifier = URL(fileURLWithPath: "/Applications/Duplicate-\(UUID().uuidString).app")
    let didStart = expectation(description: "Operation started")
    let didFinish = expectation(description: "Operation finished")
    let firstOperation = TestUpdateOperation(identifier: identifier, didStart: didStart)
    firstOperation.completionBlock = {
      didFinish.fulfill()
    }
    let secondOperation = TestUpdateOperation(identifier: identifier)

    queue.addOperation(firstOperation)
    wait(for: [didStart], timeout: 2)

    queue.addOperation(secondOperation)

    let matchingOperations = queue.operations.compactMap { $0 as? UpdateOperation }
      .filter {
        $0.appIdentifier == identifier
      }
    XCTAssertEqual(matchingOperations.count, 1)
    XCTAssertTrue(matchingOperations.first === firstOperation)
    XCTAssertFalse(secondOperation.isExecuting)
    XCTAssertFalse(secondOperation.isFinished)

    firstOperation.complete()
    wait(for: [didFinish], timeout: 2)
  }

  func testFinishedUpdateOperationIsRemovedFromLookupIndex() {
    let queue = UpdateQueue()
    let identifier = URL(fileURLWithPath: "/Applications/Finished-\(UUID().uuidString).app")
    let didStart = expectation(description: "Operation started")
    let didFinish = expectation(description: "Operation finished")
    let operation = TestUpdateOperation(identifier: identifier, didStart: didStart)
    operation.completionBlock = {
      didFinish.fulfill()
    }

    queue.addOperation(operation)
    wait(for: [didStart], timeout: 2)
    operation.complete()
    wait(for: [didFinish], timeout: 2)

    XCTAssertFalse(queue.contains(identifier))
  }

  func testStateStreamImmediatelyYieldsCurrentState() async {
    let queue = UpdateQueue()
    let identifier = URL(fileURLWithPath: "/Applications/Stream-\(UUID().uuidString).app")
    var iterator = queue.states(for: identifier).makeAsyncIterator()

    guard let state = await iterator.next() else {
      return XCTFail("Expected an initial queue state")
    }
    if case .none = state {
      return
    }
    XCTFail("Expected .none state, got \(state)")
  }

  func testStateChangesReturnsCurrentWithoutRepublishingIt() async {
    let queue = UpdateQueue()
    let identifier = URL(fileURLWithPath: "/Applications/StateChanges-\(UUID().uuidString).app")
    let feed = queue.stateChanges(for: identifier)
    if case .none = feed.current {
      // Expected current value.
    } else {
      XCTFail("Expected .none current state, got \(feed.current)")
    }

    let didReceiveDuplicate = expectation(description: "No duplicate initial state")
    didReceiveDuplicate.isInverted = true
    let observation = Task {
      for await _ in feed.changes {
        didReceiveDuplicate.fulfill()
        break
      }
    }
    await fulfillment(of: [didReceiveDuplicate], timeout: 0.05)
    observation.cancel()
  }

  func testNewFeedDoesNotReplayProgressPublishedBeforeSubscription() async {
    let queue = UpdateQueue()
    queue.isSuspended = true
    let identifier = URL(fileURLWithPath: "/tmp/Progress-\(UUID()).app")
    let operation = TestUpdateOperation(identifier: identifier)
    queue.addOperation(operation)
    operation.progressState = .downloading(loadedSize: 50, totalSize: 100)
    let feed = queue.stateChanges(for: identifier)
    guard case .downloading(50, 100, _) = feed.current else {
      queue.isSuspended = false
      operation.complete()
      return XCTFail("Expected the current download state")
    }
    let historical = expectation(description: "No historical progress")
    historical.isInverted = true
    let observation = Task {
      for await _ in feed.changes {
        historical.fulfill()
        break
      }
    }
    await fulfillment(of: [historical], timeout: 0.05)
    observation.cancel()
    queue.isSuspended = false
    operation.complete()
  }

  func testLateProgressCallbackCannotEraseTerminalError() async throws {
    let queue = UpdateQueue()
    let identifier = URL(fileURLWithPath: "/tmp/Delayed-\(UUID()).app")
    let started = expectation(description: "Operation started")
    let operation = TestUpdateOperation(identifier: identifier, didStart: started)
    queue.addOperation(operation)
    await fulfillment(of: [started], timeout: 2)
    var iterator = queue.stateChanges(for: identifier).changes.makeAsyncIterator()
    // A progress setter takes its callback under a lock, then invokes it outside the lock.
    let delayed = try XCTUnwrap(operation.progressHandler)
    operation.finish(with: URLError(.cannotWriteToFile))
    delayed(operation)
    guard case .error(let error) = await iterator.next() else {
      return XCTFail("The late callback replaced the terminal error")
    }
    XCTAssertEqual((error as? URLError)?.code, .cannotWriteToFile)
  }

  func testSingleBurstPublishesItsLastMeasurementEvenIfTheDownloadPauses() async {
    let queue = UpdateQueue()
    let identifier = URL(fileURLWithPath: "/tmp/Burst-\(UUID()).app")
    let started = expectation(description: "Operation started")
    let operation = TestUpdateOperation(identifier: identifier, didStart: started)
    queue.addOperation(operation)
    defer { operation.complete() }
    await fulfillment(of: [started], timeout: 2)
    let stream = queue.stateChanges(for: identifier).changes
    let observed = expectation(description: "Last measurement delivered")
    let observation = Task {
      for await update in stream {
        if case .downloading(499, 1_000, true) = update {
          observed.fulfill()
          break
        }
      }
    }
    defer { observation.cancel() }
    for bytes in 0..<500 {
      operation.progressState = .downloading(loadedSize: Int64(bytes), totalSize: 1_000)
    }
    guard case .downloading(499, 1_000, true) = queue.state(for: identifier) else {
      return XCTFail("Synchronous reads must be current")
    }
    await fulfillment(of: [observed], timeout: 1)
  }

  func testProgressBurstKeepsTerminalErrorForExistingFeed() async {
    let queue = UpdateQueue()
    let identifier = URL(fileURLWithPath: "/tmp/ProgressBurst-\(UUID()).app")
    let started = expectation(description: "Operation started")
    let operation = TestUpdateOperation(identifier: identifier, didStart: started)
    queue.addOperation(operation)
    await fulfillment(of: [started], timeout: 2)
    var iterator = queue.stateChanges(for: identifier).changes.makeAsyncIterator()
    for bytes in 0..<10_000 {
      operation.progressState = .downloading(loadedSize: Int64(bytes), totalSize: 10_000)
    }
    operation.finish(with: URLError(.cannotWriteToFile))
    guard case .error(let error) = await iterator.next() else {
      return XCTFail("The bounded feed must already contain the terminal error")
    }
    XCTAssertEqual((error as? URLError)?.code, .cannotWriteToFile)
  }

  func testBothPerAppFeedsReceiveSubsequentUpdates() async {
    let queue = UpdateQueue()
    let identifier = URL(fileURLWithPath: "/Applications/Feeds-\(UUID().uuidString).app")
    let operation = TestUpdateOperation(identifier: identifier)
    defer { operation.complete() }
    let states = queue.states(for: identifier)
    let changes = queue.stateChanges(for: identifier).changes
    let received = expectation(description: "Both feeds receive an update")
    received.expectedFulfillmentCount = 2
    let tasks = [states, changes].map { stream in
      Task {
        for await state in stream {
          if case .none = state { continue }
          received.fulfill()
          break
        }
      }
    }
    defer { tasks.forEach { $0.cancel() } }
    queue.addOperation(operation)
    await fulfillment(of: [received], timeout: 2)
  }

}

private final class TestUpdateOperation: UpdateOperation, @unchecked Sendable {
  private let didStart: XCTestExpectation?

  init(identifier: App.Bundle.Identifier, didStart: XCTestExpectation? = nil) {
    self.didStart = didStart
    super.init(appIdentifier: identifier)
  }

  override func execute() {
    super.execute()
    didStart?.fulfill()
  }

  func complete() {
    finish()
  }
}

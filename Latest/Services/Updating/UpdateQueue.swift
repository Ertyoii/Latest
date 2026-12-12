//
//  UpdateQueue.swift
//  Latest
//
//  Created by Max Langer on 01.07.19.
//  Copyright © 2019 Max Langer. All rights reserved.
//

import Foundation

/// The queue where update operations are scheduled on.
class UpdateQueue: OperationQueue, @unchecked Sendable {

  // MARK: - Initialization
  override init() {
    super.init()

    self.maxConcurrentOperationCount = 3
  }

  /// The shared instance of the queue.
  static let shared = UpdateQueue()

  private let operationIndexLock = NSLock()

  private var operationsByIdentifier = [App.Bundle.Identifier: UpdateOperation]()

  private var appStoreFailures = [App.Bundle.Identifier: AppStoreUpdateFailure]()

  // MARK: - Public Methods

  /// Cancels the update operation for the given app.
  func cancelUpdate(for identifier: App.Bundle.Identifier) {
    guard let operation = self.operation(for: identifier) else { return }
    operation.cancel()
  }

  @MainActor
  func retryTermination(for identifier: App.Bundle.Identifier) {
    operation(for: identifier)?.retryTermination()
  }

  /// Whether the queue contains an update operation for the given app.
  func contains(_ identifier: App.Bundle.Identifier) -> Bool {
    return self.operation(for: identifier) != nil
  }

  /// Returns the state for a given app.
  func state(for identifier: App.Bundle.Identifier) -> UpdateOperation.ProgressState {
    operationIndexLock.withLock {
      if let operation = operationsByIdentifier[identifier] {
        if let progress = operation.activeProgress { return progress }
        if let failure = operation.error as? AppStoreUpdateFailure { return .error(failure) }
      }
      return appStoreFailures[identifier].map { .error($0) } ?? .none
    }
  }

  override func addOperation(_ op: Operation) {
    // Abort if the operation is of an unknown type
    guard let operation = op as? UpdateOperation else {
      assertionFailure("Added unknown operation \(op.self) to update queue.")
      return
    }

    // Abort if the app is already in the queue
    guard index(operation) else {
      return
    }

    let previousCompletionBlock = operation.completionBlock
    operation.completionBlock = { [weak self, weak operation] in
      previousCompletionBlock?()

      guard let operation else { return }
      self?.removeIndexedOperation(operation)
    }

    operation.progressHandler = { [weak self] operation in
      self?.publishState(for: operation)
    }

    super.addOperation(op)
  }

  // MARK: - State Feeds

  /// One set of listeners and one pending measurement per visible app.
  /// Access only while holding stateFeedLock.
  private final class Feed {
    var listeners = [UUID: AsyncStream<UpdateProgressState>.Continuation]()
    var pending: UpdateProgressState?

    func publish(_ progress: UpdateProgressState) {
      pending = nil
      for listener in listeners.values { listener.yield(progress) }
    }

    func flush() {
      if let pending { publish(pending) }
    }
  }

  private let stateFeedLock = NSLock()
  private var feeds = [App.Bundle.Identifier: Feed]()

  @MainActor
  func states(for identifier: App.Bundle.Identifier) -> AsyncStream<UpdateOperation.ProgressState> {
    makeStateFeed(for: identifier, includesCurrentState: true).changes
  }

  /// Registers a stream and captures current progress under the publication lock,
  /// without replaying publications made before registration. SwiftUI state owners
  /// use this to avoid publishing the initial value during view construction.
  @MainActor
  func stateChanges(
    for identifier: App.Bundle.Identifier
  ) -> UpdateStateFeed {
    makeStateFeed(for: identifier, includesCurrentState: false)
  }

  @MainActor
  private func makeStateFeed(for identifier: App.Bundle.Identifier, includesCurrentState: Bool)
    -> UpdateStateFeed
  {
    let streamIdentifier = UUID()
    let (stream, continuation) = AsyncStream.makeStream(
      of: UpdateOperation.ProgressState.self,
      bufferingPolicy: .bufferingNewest(1)
    )
    let currentState = stateFeedLock.withLock {
      let feed = feeds[identifier] ?? Feed()
      // Flush to existing readers before adding a new one. Its initial
      // snapshot already includes all progress recorded so far.
      feed.flush()
      let current = state(for: identifier)
      feed.listeners[streamIdentifier] = continuation
      feeds[identifier] = feed
      if includesCurrentState { continuation.yield(current) }
      return current
    }
    continuation.onTermination = { [weak self] _ in
      Task { @MainActor [weak self] in
        self?.removeStateContinuation(streamIdentifier, for: identifier)
      }
    }
    return (currentState, stream)
  }

  private func publishState(for operation: UpdateOperation) {
    let identifier = operation.appIdentifier
    stateFeedLock.withLock {
      guard let feed = feeds[identifier], let progress = operation.activeProgress else { return }
      switch progress {
      case .downloading, .extracting:
        // Coalesce chunks while the main actor is busy. Phase changes and
        // completion supersede any pending measurement synchronously.
        let scheduled = feed.pending != nil
        feed.pending = progress
        guard !scheduled else { return }
        Task { @MainActor [weak self] in
          guard let self else { return }
          self.stateFeedLock.withLock { self.feeds[identifier]?.flush() }
        }
      default:
        feed.publish(progress)
      }
    }
  }

  private func removeStateContinuation(
    _ streamIdentifier: UUID, for identifier: App.Bundle.Identifier
  ) {
    stateFeedLock.withLock {
      guard let feed = feeds[identifier] else { return }
      feed.listeners.removeValue(forKey: streamIdentifier)
      if feed.listeners.isEmpty { feeds[identifier] = nil }
    }
  }

  // MARK: - Helper

  /// Returns the operation for the given app.
  private func operation(for identifier: App.Bundle.Identifier) -> UpdateOperation? {
    operationIndexLock.withLock {
      guard let operation = operationsByIdentifier[identifier] else {
        return nil
      }

      if operation.isFinished {
        return nil
      }

      return operation
    }
  }

  private func index(_ operation: UpdateOperation) -> Bool {
    operationIndexLock.withLock {
      if let existingOperation = operationsByIdentifier[operation.appIdentifier],
        !existingOperation.isFinished
      {
        return false
      }

      guard operation.prepareToEnqueue() else { return false }
      appStoreFailures[operation.appIdentifier] = nil
      operationsByIdentifier[operation.appIdentifier] = operation
      return true
    }
  }

  private func removeIndexedOperation(_ operation: UpdateOperation) {
    operationIndexLock.withLock {
      guard operationsByIdentifier[operation.appIdentifier] === operation else {
        return
      }

      appStoreFailures[operation.appIdentifier] = operation.error as? AppStoreUpdateFailure
      operationsByIdentifier[operation.appIdentifier] = nil
    }
  }

}

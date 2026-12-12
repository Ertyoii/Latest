//
//  UpdateOperation.swift
//  Latest
//
//  Created by Max Langer on 01.07.19.
//  Copyright © 2019 Max Langer. All rights reserved.
//

import Foundation
import Synchronization

extension Notification.Name {
  static let latestUpdateOperationDidFinish = Notification.Name("LatestUpdateOperationDidFinish")
}

/// A single asynchronous install. The queue owns the operation until its
/// provider finishes, including any rollback after a failed installation.
class UpdateOperation: Operation, @unchecked Sendable {
  typealias ProgressState = UpdateProgressState
  typealias ProgressHandler = @Sendable (UpdateOperation) -> Void
  static let appIdentifierUserInfoKey = "appIdentifier"
  let appIdentifier: App.Bundle.Identifier

  private enum Phase { case ready, queued, starting, executing, finished }
  private enum Disposition { case active, cancelling, finishing }

  private struct State: Sendable {
    var phase = Phase.ready
    var disposition = Disposition.active
    // Completion observers still need to know which installer reconciled the app.
    var hasBegunCommit = false
    var error: Error?
    var progress: ProgressState = .pending
    var handler: ProgressHandler?

    var canStart: Bool {
      phase == .ready && !hasBegunCommit && disposition != .finishing
    }
  }

  // Serialize the KVO transitions, including Foundation's synchronous
  // cancellation observers. State reads never take the transition lock.
  private let transitions = NSRecursiveLock()
  private let state = Mutex(State())

  init(appIdentifier: App.Bundle.Identifier) {
    self.appIdentifier = appIdentifier
  }

  final override var isAsynchronous: Bool { true }
  @objc dynamic final override var isExecuting: Bool { state.withLock { $0.phase == .executing } }
  @objc dynamic final override var isFinished: Bool { state.withLock { $0.phase == .finished } }
  var hasBegunCommit: Bool { state.withLock { $0.hasBegunCommit } }
  var error: Error? { state.withLock { $0.error } }

  var progressHandler: ProgressHandler? {
    get { state.withLock { $0.handler } }
    set {
      state.withLock { $0.handler = newValue }
      newValue?(self)
    }
  }

  /// Completion publishes its result before marking the operation finished.
  /// Callbacks that still have to acquire the queue's publication lock must
  /// stop once that transition has happened.
  var activeProgress: ProgressState? {
    state.withLock { $0.phase == .finished ? nil : $0.progress }
  }

  var progressState: ProgressState {
    get { state.withLock { $0.progress } }
    set {
      let handler = state.withLock { state -> ProgressHandler? in
        guard state.disposition != .finishing else { return nil }
        if state.disposition == .cancelling {
          guard case .cancelling = newValue else { return nil }
        }
        state.progress = newValue
        return state.handler
      }
      handler?(self)
    }
  }

  func prepareToEnqueue() -> Bool {
    state.withLock { state in
      guard state.canStart else { return false }
      state.phase = .queued
      return true
    }
  }

  final override func start() {
    // A queued operation may be cancelled before a slot opens. Foundation
    // still calls start and expects the terminal KVO transition from here.
    let disposition = state.withLock { state -> Disposition? in
      guard state.phase == .queued || state.canStart
      else { return nil }
      state.phase = .starting
      return state.disposition
    }
    guard let disposition else { return }
    if disposition == .finishing {
      publishCompletion()
      return
    }
    let launchProvider = transitions.withLock {
      guard state.withLock({ $0.disposition == .active }) else { return false }
      willChangeValue(forKey: "isExecuting")
      let needsLaunch = state.withLock { state in
        guard state.disposition == .active else { return false }
        state.phase = .executing
        // A provider that has already handed off to its installer only
        // needs its completion callback. Never start a second installation.
        return !state.hasBegunCommit
      }
      didChangeValue(forKey: "isExecuting")
      return needsLaunch
    }
    if isCancelled {
      finish()
    } else if launchProvider, !isFinished, !hasBegunCommit {
      execute()
    }
  }

  func execute() {
    progressState = .initializing
  }

  override func cancel() {
    let accepted = transitions.withLock {
      let cancelled = state.withLock { state in
        guard state.disposition == .active, !state.hasBegunCommit else { return false }
        state.disposition = .cancelling
        return true
      }
      if cancelled { super.cancel() }
      return cancelled
    }
    if accepted { progressState = .cancelling }
  }

  /// After the handoff, cancellation cannot interrupt installation or rollback.
  func beginCommit() throws {
    try state.withLock { state in
      try Task.checkCancellation()
      guard state.disposition == .active else {
        throw CancellationError()
      }
      state.hasBegunCommit = true
    }
  }

  @MainActor func retryTermination() {}

  final func finish() { finish(with: nil) }

  func finish(with error: Error?) {
    // Claim the first terminal result before invoking any observers. A late
    // callback must never replace the error, resume work or post a second success.
    let accepted = transitions.withLock {
      state.withLock { state in
        guard state.disposition != .finishing else { return false }
        state.disposition = .finishing
        state.error = error
        state.progress = error.map(ProgressState.error) ?? .none
        return state.phase != .queued
      }
    }
    guard accepted else { return }
    publishCompletion()
  }

  private func publishCompletion() {
    // The queue samples progress before it removes the finished operation.
    progressHandler?(self)
    let wasExecuting = isExecuting
    if wasExecuting { willChangeValue(forKey: "isExecuting") }
    willChangeValue(forKey: "isFinished")
    state.withLock { $0.phase = .finished }
    didChangeValue(forKey: "isFinished")
    if wasExecuting { didChangeValue(forKey: "isExecuting") }
    didFinish()

    if error == nil && !isCancelled {
      NotificationCenter.default.post(
        name: .latestUpdateOperationDidFinish, object: self,
        userInfo: [Self.appIdentifierUserInfoKey: appIdentifier])
    }
  }

  func didFinish() {}
}

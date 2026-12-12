//
//  BoundedUpdateCheckExecutor.swift
//  Latest
//
//  Created by Max Langer on 03.10.19.
//  Copyright © 2019 Max Langer. All rights reserved.
//

import Foundation
import OSLog

private let updateCheckEngineSignposter = OSSignposter(
  subsystem: Bundle.main.bundleIdentifier ?? "com.max-langer.Latest",
  category: "UpdateCheckPerformance"
)

struct IndexedUpdateCheckResult<Value: Sendable>: Sendable {
  let index: Int
  let result: Result<Value, Error>
}

struct UpdateCheckExecutionMetrics: Equatable, Sendable {
  let scheduledCount: Int
  let completedCount: Int
  let wasCancelled: Bool
  let duration: Duration
}

struct UpdateCheckExecution<Value: Sendable>: Sendable {
  let results: [IndexedUpdateCheckResult<Value>]
  let metrics: UpdateCheckExecutionMetrics
}

/// Runs update checks as child tasks while bounding active work. New work is
/// admitted only when a previous child finishes, so cancellation cannot leave a
/// large backlog of detached or queued checks behind.
struct BoundedUpdateCheckExecutor: Sendable {
  let maximumConcurrentTasks: Int

  init(maximumConcurrentTasks: Int = 6) {
    precondition(maximumConcurrentTasks > 0)
    self.maximumConcurrentTasks = maximumConcurrentTasks
  }

  func run<Input: Sendable, Output: Sendable>(
    _ inputs: [Input],
    collectResults: Bool = true,
    onCompletion: (@Sendable (IndexedUpdateCheckResult<Output>) -> Void)? = nil,
    operation: @escaping @Sendable (Input) async throws -> Output
  ) async -> UpdateCheckExecution<Output> {
    let clock = ContinuousClock()
    let startedAt = clock.now
    let signpostID = updateCheckEngineSignposter.makeSignpostID()
    let interval = updateCheckEngineSignposter.beginInterval("Update Check Batch", id: signpostID)
    defer { updateCheckEngineSignposter.endInterval("Update Check Batch", interval) }

    var results = [IndexedUpdateCheckResult<Output>]()
    if collectResults {
      results.reserveCapacity(inputs.count)
    }
    var scheduledCount = 0
    var completedCount = 0
    var encounteredCancellation = false
    @Sendable func check(_ index: Int) async -> IndexedUpdateCheckResult<Output> {
      do {
        try Task.checkCancellation()
        return IndexedUpdateCheckResult(
          index: index, result: .success(try await operation(inputs[index])))
      } catch {
        return IndexedUpdateCheckResult(index: index, result: .failure(error))
      }
    }

    func accept(_ result: IndexedUpdateCheckResult<Output>) {
      completedCount += 1
      if case .failure(let error) = result.result, error is CancellationError {
        encounteredCancellation = true
      }
      if collectResults { results.append(result) }
      onCompletion?(result)
    }

    if maximumConcurrentTasks == 1 || inputs.count <= 1 {
      // Homebrew matches use one shared catalog. A child task per synchronous
      // lookup adds scheduling work without creating any parallelism.
      for index in inputs.indices {
        guard !Task.isCancelled else { break }
        scheduledCount += 1
        accept(await check(index))
      }
    } else {
      await withTaskGroup(of: IndexedUpdateCheckResult<Output>.self) { group in
        func addNextTask() {
          guard scheduledCount < inputs.count, !Task.isCancelled else { return }
          let index = scheduledCount
          scheduledCount += 1
          group.addTask { await check(index) }
        }
        for _ in 0..<min(maximumConcurrentTasks, inputs.count) { addNextTask() }
        while let result = await group.next() {
          accept(result)
          if Task.isCancelled {
            group.cancelAll()
          } else {
            addNextTask()
          }
        }
      }
      if collectResults { results.sort { $0.index < $1.index } }
    }

    let wasCancelled = Task.isCancelled || encounteredCancellation
    return UpdateCheckExecution(
      results: results,
      metrics: UpdateCheckExecutionMetrics(
        scheduledCount: scheduledCount,
        completedCount: completedCount,
        wasCancelled: wasCancelled,
        duration: startedAt.duration(to: clock.now)
      )
    )
  }
}

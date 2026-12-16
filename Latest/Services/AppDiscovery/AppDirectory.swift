//
//  AppDirectory.swift
//  Latest
//
//  Created by Max Langer on 02.01.18.
//  Copyright © 2018 Max Langer. All rights reserved.
//

import Darwin
import Foundation
import OSLog
import Synchronization

private let appDirectoryLogger = Logger(
  subsystem: Foundation.Bundle.main.bundleIdentifier ?? "com.max-langer.Latest",
  category: "AppDiscovery"
)
private let appDirectorySignposter = OSSignposter(
  subsystem: Foundation.Bundle.main.bundleIdentifier ?? "com.max-langer.Latest",
  category: "AppDiscoveryPerformance"
)

/// Collects one configured folder and tracks filesystem changes on its serial queue.
final class AppDirectory: @unchecked Sendable {
  private struct CollectionRequest: Sendable {
    var notifyHandler: Bool
    var completions: [RefreshCompletion]
  }

  /// The url on which the listener reacts to changes on
  let url: URL

  /// The bundles collected within this directory.
  var bundles: [App.Bundle] {
    collectedBundles.withLock { $0 }
  }

  private let collectedBundles = Mutex([App.Bundle]())

  typealias UpdateHandler = @Sendable () -> Void
  typealias RefreshCompletion = @Sendable () -> Void

  /// The handler to be called once the directory contents change.
  let handler: UpdateHandler

  /// The queue on which updates to the collection are being performed.
  private let collectionQueue: DispatchQueue
  private let bundleCollector: @Sendable (URL) -> [App.Bundle]
  private let collectionRequestLock = NSLock()
  private var isCollectionScheduledOrRunning = false
  private var pendingCollectionRequest: CollectionRequest?

  private var listener: (path: String, source: DispatchSourceFileSystemObject)?
  private var writeTimer: DispatchSourceTimer?

  /// Open slow volumes on the collection queue. If a location is missing,
  /// follow the closest available parent until the volume or folder returns.
  private func startListeningIfNeeded() {
    let target = url.path
    var path = target
    while listener?.path != path {
      let descriptor = open(path, O_EVTONLY | O_DIRECTORY | O_CLOEXEC)
      if descriptor >= 0 {
        listen(to: descriptor, path: path, isTarget: path == target)
        return
      }
      guard errno == ENOENT || errno == ENOTDIR else { return }
      let parent = (path as NSString).deletingLastPathComponent
      guard !parent.isEmpty, parent != path else { return }
      path = parent
    }
  }

  private func listen(to descriptor: Int32, path: String, isTarget: Bool) {
    let source = DispatchSource.makeFileSystemObjectSource(
      fileDescriptor: descriptor,
      eventMask: [.write, .delete, .rename, .revoke],
      queue: collectionQueue)

    if !isTarget {
      // Close the race between a failed open and registration on its parent.
      source.setRegistrationHandler { [weak self, weak source] in
        guard let self, let source, self.listener?.source === source else { return }
        self.checkForReconnection()
      }
    }
    source.setEventHandler { [weak self, weak source] in
      guard let self, let source, self.listener?.source === source else { return }
      let lostDirectory = !source.data.intersection([.delete, .rename, .revoke]).isEmpty
      if lostDirectory {
        source.cancel()
        self.listener = nil
      }
      if !isTarget {
        self.checkForReconnection()
      } else if lostDirectory {
        self.collectBundles()
      } else {
        self.scheduleWriteCollection()
      }
    }
    source.setCancelHandler { close(descriptor) }

    listener?.source.cancel()
    listener = (path, source)
    source.activate()
  }

  /// Wait for files to settle before walking the entire folder. Reuse one
  /// timer even when an installer streams hundreds of writes in a burst.
  private func scheduleWriteCollection() {
    let deadline = DispatchTime.now() + .milliseconds(250)
    if let writeTimer {
      writeTimer.schedule(deadline: deadline)
      return
    }
    let timer = DispatchSource.makeTimerSource(queue: collectionQueue)
    timer.setEventHandler { [weak self] in self?.collectBundles() }
    writeTimer = timer
    timer.schedule(deadline: deadline)
    timer.activate()
  }

  private func checkForReconnection() {
    startListeningIfNeeded()
    // Unrelated writes in an ancestor must not trigger a collection.
    if listener?.path == url.path { collectBundles() }
  }

  /// Initializes the class and resumes the listener automatically
  init(
    url: URL,
    notifyOnInitialCollection: Bool = true,
    initialCollectionCompletion: RefreshCompletion? = nil,
    bundleCollector: @escaping @Sendable (URL) -> [App.Bundle] = {
      BundleCollector.collectBundles(at: $0)
    },
    updateHandler: @escaping UpdateHandler
  ) {
    self.url = url
    self.handler = updateHandler
    self.bundleCollector = bundleCollector
    self.collectionQueue = DispatchQueue(label: "AppDirectoryCollectionQueue.\(url.path)")

    collectBundles(
      notifyHandler: notifyOnInitialCollection,
      completion: initialCollectionCompletion
    )
  }

  deinit {
    writeTimer?.cancel()
    listener?.source.cancel()
  }

  /// Forces the directory contents to be read from disk.
  func refresh(completion: RefreshCompletion? = nil) {
    collectBundles(notifyHandler: false, completion: completion)
  }

  /// A launcher can switch hosts without writing anything in this directory.
  /// Serialize the reread with directory walks so an older walk cannot undo it.
  func refreshApplications(
    withIdentifier identifier: String,
    collect: @escaping @Sendable (URL) -> App.Bundle? = BundleCollector.collectBundle
  ) {
    collectionQueue.async { [self] in
      var current = bundles
      var changed = false
      for (index, bundle) in current.enumerated() where bundle.bundleIdentifier == identifier {
        guard let refreshed = collect(bundle.fileURL), refreshed.bundleIdentifier == identifier,
          !refreshed.matchesMetadata(of: bundle)
        else { continue }
        current[index] = refreshed
        changed = true
      }
      if changed {
        collectedBundles.withLock { $0 = current }
        handler()
      }
    }
  }

  /// Triggers an update run
  private func collectBundles(notifyHandler: Bool = true, completion: RefreshCompletion? = nil) {
    let request = CollectionRequest(
      notifyHandler: notifyHandler,
      completions: completion.map { [$0] } ?? []
    )

    collectionRequestLock.lock()
    if isCollectionScheduledOrRunning {
      if pendingCollectionRequest == nil {
        pendingCollectionRequest = request
      } else {
        if notifyHandler { pendingCollectionRequest?.notifyHandler = true }
        if let completion { pendingCollectionRequest?.completions.append(completion) }
      }
      collectionRequestLock.unlock()
      return
    }
    isCollectionScheduledOrRunning = true
    collectionRequestLock.unlock()

    collectionQueue.async {
      self.performCollections(startingWith: request)
    }
  }

  private func performCollections(startingWith initialRequest: CollectionRequest) {
    var request = initialRequest
    // A manual or post-install refresh can satisfy a pending write now.
    if let writeTimer {
      writeTimer.cancel()
      self.writeTimer = nil
      request.notifyHandler = true
    }

    while true {
      let signpostID = appDirectorySignposter.makeSignpostID()
      let interval = appDirectorySignposter.beginInterval("Collect App Bundles", id: signpostID)
      let start = DispatchTime.now().uptimeNanoseconds
      startListeningIfNeeded()
      let bundles = bundleCollector(url)
      let duration = Double(DispatchTime.now().uptimeNanoseconds - start) / 1_000_000
      collectedBundles.withLock { $0 = bundles }
      appDirectorySignposter.endInterval("Collect App Bundles", interval)
      appDirectoryLogger.info(
        "Collected \(bundles.count, privacy: .public) apps from \(self.url.lastPathComponent, privacy: .private) in \(duration, privacy: .public) ms"
      )
      if request.notifyHandler {
        handler()
      }
      request.completions.forEach { $0() }

      collectionRequestLock.lock()
      if let pendingRequest = pendingCollectionRequest {
        pendingCollectionRequest = nil
        collectionRequestLock.unlock()
        request = pendingRequest
        continue
      }

      isCollectionScheduledOrRunning = false
      collectionRequestLock.unlock()
      return
    }
  }

}

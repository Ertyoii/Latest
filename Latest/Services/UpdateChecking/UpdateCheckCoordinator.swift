//
//  UpdateCheckCoordinator.swift
//  Latest
//
//  Created by Max Langer on 07.04.17.
//  Copyright © 2017 Max Langer. All rights reserved.
//

import Foundation
import OSLog
import Synchronization

private let updateCheckLogger = Logger(
  subsystem: Foundation.Bundle.main.bundleIdentifier ?? "com.max-langer.Latest",
  category: "UpdateCheck"
)

/// Protocol that defines some methods on reporting the progress of the update checking process.
@MainActor
protocol UpdateCheckProgressReporting: AnyObject {

  /// Indicates that the scan process has been started.
  func updateCheckerDidStartScanningForApps(_ updateChecker: UpdateCheckCoordinator)

  /**
  The process of checking apps for updates has started
  - parameter numberOfApps: The number of apps that will be checked
  - parameter generation: The check generation that owns this batch
  */
  func updateChecker(
    _ updateChecker: UpdateCheckCoordinator,
    didStartCheckingApps numberOfApps: Int,
    generation: Int
  )

  /// All results accepted since the main actor last reported progress.
  func updateChecker(_ updateChecker: UpdateCheckCoordinator, didCheckApps: [App], generation: Int)

  /// Called after the update checker finished checking for updates.
  func updateCheckerDidFinishCheckingForUpdates(
    _ updateChecker: UpdateCheckCoordinator, generation: Int)

}

/// Composition boundary used by UI-facing update services. The concrete
/// coordinator remains responsible for discovery and scheduling internals.
protocol UpdateCheckCoordinating: AnyObject {
  var appProvider: any AppProviding { get }
  @MainActor
  var progressDelegate: (any UpdateCheckProgressReporting)? { get set }
  @MainActor
  func run(hardRefresh: Bool)
}

/// UpdateCheckCoordinator handles the logic for checking for updates.
/// Update sources are registered in `availableCheckers`.
final class UpdateCheckCoordinator: UpdateCheckCoordinating, @unchecked Sendable {
  typealias Check = @Sendable (App.Bundle, UpdateRepository?) async throws -> App.Update

  /// The object holding the apps found by the checker.
  var appProvider: AppProviding {
    return self.dataStore
  }

  // MARK: - Initialization

  /// The shared instance of the update checker.
  static let shared = UpdateCheckCoordinator()

  private var updateCompletionObserver: NSObjectProtocol?
  private let check: Check
  private let repositoryProvider: @Sendable () -> UpdateRepository?

  init(
    check: @escaping Check = UpdateCheckCoordinator.check,
    repositoryProvider: @escaping @Sendable () -> UpdateRepository? = UpdateRepository.newRepository
  ) {
    self.check = check
    self.repositoryProvider = repositoryProvider
    self.updateCompletionObserver = NotificationCenter.default.addObserver(
      forName: .latestUpdateOperationDidFinish,
      object: nil,
      queue: nil
    ) { [weak self] notification in
      self?.refreshUpdatedApp(from: notification)
    }
  }

  deinit {
    if let updateCompletionObserver {
      NotificationCenter.default.removeObserver(updateCompletionObserver)
    }
  }

  // MARK: - Update Checking

  /// Whether the checker is currently waiting for the initial update check.
  @MainActor private var waitForInitialCheck = true

  /// The delegate for the progress of the entire update checking progress
  @MainActor weak var progressDelegate: UpdateCheckProgressReporting?

  /// The library containing all bundles loaded from disk.
  @MainActor private lazy var library: AppLibrary = {
    AppLibrary(
      cache: .live, previewHandler: { [weak self] in self?.showDiscoveredPreview($0) },
      handler: { [weak self] in self?.updateDiscoveredBundles($0) })
  }()

  /// Previews may include cached or partial inventory. Only a complete live
  /// collection starts checks and supplies bundles to the installers.
  func showDiscoveredPreview(_ bundles: [App.Bundle]) {
    updateCheckSchedulingLock.withLock {
      guard !hasDiscoveredApps else { return }
      dataStore.set(
        appBundles: Set(bundles), checkingGeneration: updateCheckGeneration.currentOrBegin())
    }
  }

  /// Reconciles a complete discovery snapshot and schedules its update checks.
  func updateDiscoveredBundles(_ bundles: [App.Bundle], forceRefresh: Bool = false) {
    updateCheckSchedulingLock.withLock {
      let bundles = Set(bundles)
      guard forceRefresh || !hasDiscoveredApps || !dataStore.containsSameBundles(as: bundles) else {
        return
      }
      hasDiscoveredApps = true
      // Invalidate before replacing the store so late results cannot restore removed apps.
      let generation = beginUpdateCheckGeneration(replacing: bundles)
      scheduleUpdateCheck(on: Array(bundles), generation: generation, isFullScan: true)
    }
  }

  /// The data store updated apps should be passed to
  private let dataStore = AppDataStore()

  func app(at identifier: App.Bundle.Identifier) -> App? { dataStore.app(at: identifier) }

  private struct CheckerDefinition: Sendable {
    let source: App.Source
    let check: @Sendable (App.Bundle, UpdateRepository?) async throws -> App.Update
  }

  private static let availableCheckers: [CheckerDefinition] = [
    CheckerDefinition(
      source: .appStore,
      check: { bundle, _ in try await AppStoreUpdateChecker(with: bundle).check() }
    ),
    CheckerDefinition(
      source: .sparkle,
      check: { bundle, _ in try await SparkleUpdateChecker.check(bundle) }
    ),
    CheckerDefinition(
      source: .none,
      check: { bundle, repository in
        try await HomebrewUpdateChecker(with: bundle, repository: repository).check()
      }
    ),
  ]

  private let updateCheckSchedulingLock = NSLock()
  private var activeUpdateCheckTasks = [UUID: Task<Void, Never>]()
  private var hasDiscoveredApps = false

  private let updateCheckGeneration = UpdateCheckGenerationTracker()

  /// Initiate the update check, if not already running.
  @MainActor
  func run(hardRefresh: Bool = false) {
    self.progressDelegate?.updateCheckerDidStartScanningForApps(self)

    if self.waitForInitialCheck {
      self.waitForInitialCheck = false
      self.library.startQuery()
      return
    }

    invalidateActiveUpdateCheck()
    Task { [weak self] in
      if hardRefresh {
        await AppStoreUpdateChecker.invalidateLookupCache()
      }
      guard let self else { return }

      self.library.reload { [weak self] bundles in
        self?.updateDiscoveredBundles(bundles, forceRefresh: true)
      }
    }
  }

  /// Prevents results from the previous generation from being published while a manual rescan is collecting bundles.
  private func invalidateActiveUpdateCheck() {
    updateCheckSchedulingLock.withLock {
      _ = beginUpdateCheckGeneration()
    }
  }

  /// Called while holding the scheduling lock.
  private func beginUpdateCheckGeneration(replacing bundles: Set<App.Bundle>? = nil) -> Int {
    let generation = updateCheckGeneration.begin()
    activeUpdateCheckTasks.values.forEach { $0.cancel() }
    activeUpdateCheckTasks.removeAll(keepingCapacity: true)
    if let bundles {
      dataStore.set(appBundles: bundles, checkingGeneration: generation)
    } else {
      dataStore.beginUpdateCheck(generation: generation)
    }
    return generation
  }

  /// Called while holding the scheduling lock so registration and cancellation are atomic.
  private func scheduleUpdateCheck(
    on bundles: [App.Bundle], generation: Int, isFullScan: Bool = false
  ) {
    let taskID = UUID()
    let task = Task(priority: .userInitiated) { [weak self] in
      guard let self else { return }
      defer { self.removeActiveTask(taskID) }
      guard !Task.isCancelled else { return }
      await self.performUpdateCheck(
        on: bundles,
        generation: generation,
        isFullScan: isFullScan
      )
    }
    activeUpdateCheckTasks[taskID] = task
  }

  private func performUpdateCheck(
    on bundles: [App.Bundle],
    generation: Int,
    isFullScan: Bool
  ) async {
    // Build the deterministic schedule outside the registration lock. Avoid
    // converting both URLs to paths again on every sorting comparison.
    let ordered = bundles.compactMap { bundle -> (String, App.Bundle)? in
      guard Self.checker(for: bundle.source) != nil else { return nil }
      return (bundle.fileURL.path, bundle)
    }.sorted { $0.0 < $1.0 }
    var catalog = [App.Bundle]()
    var network = [App.Bundle]()
    for (_, bundle) in ordered {
      if HomebrewUpdateChecker.usesCatalog(for: bundle) {
        catalog.append(bundle)
      } else {
        network.append(bundle)
      }
    }

    let progress = isFullScan ? PendingProgress() : nil
    if isFullScan {
      await MainActor.run {
        guard self.updateCheckGeneration.isCurrent(generation), !Task.isCancelled else { return }
        self.progressDelegate?.updateChecker(
          self, didStartCheckingApps: ordered.count, generation: generation)
      }
    }
    guard !Task.isCancelled else { return }
    let start = ContinuousClock.now
    // Indexed catalog matches share one fetch and need no network slots.
    async let networkCount = checkBatch(
      network, limit: 6, generation: generation, progress: progress)
    async let catalogCount = checkBatch(
      catalog, limit: 1, generation: generation, progress: progress, usesCatalog: true)
    let completed = await networkCount + catalogCount
    guard updateCheckGeneration.isCurrent(generation), !Task.isCancelled else { return }
    let elapsed = start.duration(to: .now)
    updateCheckLogger.info(
      "Finished update check generation \(generation, privacy: .public), completed \(completed, privacy: .public) of \(ordered.count, privacy: .public) in \(String(describing: elapsed), privacy: .public)"
    )
    guard let progress else { return }
    await MainActor.run {
      guard self.updateCheckGeneration.isCurrent(generation), !Task.isCancelled else { return }
      // The last accept may have queued a main-actor task behind this one.
      self.report(progress, generation: generation)
      _ = self.updateCheckGeneration.withCurrent(generation) {
        self.dataStore.finishUpdateCheck(generation: generation)
      }
      self.progressDelegate?.updateCheckerDidFinishCheckingForUpdates(self, generation: generation)
    }
  }

  /// Both provider batches feed one buffer per scan. Only an empty-to-nonempty
  /// transition schedules a main-actor task, including for bursts of cache hits.
  private final class PendingProgress: Sendable {
    private let pending = Mutex([App]())

    func append(_ app: App) -> Bool {
      pending.withLock {
        $0.append(app)
        return $0.count == 1
      }
    }

    func take() -> [App] {
      pending.withLock {
        let batch = $0
        $0 = []
        return batch
      }
    }
  }

  @MainActor
  private func report(_ progress: PendingProgress, generation: Int) {
    let batch = progress.take()
    guard !batch.isEmpty, updateCheckGeneration.isCurrent(generation) else { return }
    progressDelegate?.updateChecker(self, didCheckApps: batch, generation: generation)
  }

  private func checkBatch(
    _ bundles: [App.Bundle], limit: Int, generation: Int, progress: PendingProgress?,
    usesCatalog: Bool = false
  ) async -> Int {
    guard !bundles.isEmpty, !Task.isCancelled else { return 0 }
    let repository = usesCatalog ? repositoryProvider() : nil
    let execution = await BoundedUpdateCheckExecutor(maximumConcurrentTasks: limit).run(
      bundles, collectResults: false,
      onCompletion: { [weak self] (result: IndexedUpdateCheckResult<App.Update>) in
        guard let self else { return }
        let bundle = bundles[result.index]
        let accepted = self.updateCheckGeneration.withCurrent(generation) {
          self.dataStore.accept(result.result, for: bundle, afterInstall: progress == nil)
        }
        guard let accepted, let app = accepted, let progress, progress.append(app) else { return }
        Task { @MainActor in self.report(progress, generation: generation) }
      }
    ) { [check] bundle in
      try await check(bundle, repository)
    }
    return execution.metrics.completedCount
  }

  private func removeActiveTask(_ taskID: UUID) {
    updateCheckSchedulingLock.withLock {
      activeUpdateCheckTasks[taskID] = nil
    }
  }

  @MainActor
  func whileReplacingStoreApp(_ bundle: App.Bundle, install: () async throws -> URL) async throws {
    library.beginReplacing(bundle)
    let result: Result<URL, Error>
    do {
      result = .success(try await install())
    } catch {
      result = .failure(error)
    }
    // Rebase the existing Store notes and action onto the installed version
    // before the operation releases its progress control.
    let registeredURL = try? result.get()
    let (installed, sameCopy) = await Self.installedCopy(
      at: bundle.fileURL, registeredURL: registeredURL)
    library.finishReplacing(at: bundle.identifier, with: installed, registeredURL: registeredURL) {
      installed in
      guard sameCopy, installed.source == .appStore,
        installed.bundleIdentifier == bundle.bundleIdentifier
      else { return }
      self.recheckInstalledBundle(installed)
    }
    dataStore.publishCurrentApps()
    let updatedURL = try result.get()
    guard sameCopy else {
      throw LatestError.custom(
        title: String(localized: "The App Store updated a different copy of this app."),
        description: String(
          localized: "Updated \(updatedURL.path) instead of \(bundle.fileURL.path)."))
    }
    guard installed?.source == .appStore, installed?.bundleIdentifier == bundle.bundleIdentifier
    else {
      throw LatestError.custom(
        title: String(localized: "The installed App Store copy could not be verified."),
        description: bundle.fileURL.path)
    }
  }

  /// Reconcile even after cancellation. PackageKit may already have replaced
  /// the selected copy and returned a differently capitalized path or symlink.
  @concurrent
  private static func installedCopy(at url: URL, registeredURL: URL?) async -> (App.Bundle?, Bool) {
    let installed = BundleCollector.collectBundle(at: url)
    guard let registeredURL else { return (installed, false) }
    if registeredURL.standardizedFileURL.path == url.standardizedFileURL.path {
      return (installed, true)
    }
    let keys: Set<URLResourceKey> = [.fileResourceIdentifierKey]
    guard
      let selected = try? url.resolvingSymlinksInPath().resourceValues(forKeys: keys)
        .fileResourceIdentifier,
      let registered = try? registeredURL.resolvingSymlinksInPath().resourceValues(forKeys: keys)
        .fileResourceIdentifier
    else { return (installed, false) }
    return (installed, selected.isEqual(registered))
  }

  private func recheckInstalledBundle(_ bundle: App.Bundle) {
    updateCheckSchedulingLock.withLock {
      guard dataStore.app(at: bundle.identifier) != nil else { return }
      _ = dataStore.set(appBundle: bundle)
      scheduleUpdateCheck(on: [bundle], generation: updateCheckGeneration.currentOrBegin())
    }
  }

  private func refreshUpdatedApp(from notification: Notification) {
    // The manual installer already verified and reconciled its registered path.
    if let store = notification.object as? AppStoreUpdateOperation, store.hasBegunCommit { return }
    guard
      let appIdentifier = notification.userInfo?[UpdateOperation.appIdentifierUserInfoKey]
        as? App.Bundle.Identifier
    else {
      return
    }

    Task.detached(priority: .utility) { [weak self] in
      try? await Task.sleep(for: .milliseconds(300))
      guard !Task.isCancelled else { return }

      guard let self, let bundle = BundleCollector.collectBundle(at: appIdentifier) else {
        return
      }

      self.recheckInstalledBundle(bundle)
    }
  }

}

final class UpdateCheckGenerationTracker: Sendable {

  private let currentGeneration = Mutex(0)

  func begin() -> Int {
    currentGeneration.withLock { currentGeneration in
      currentGeneration += 1
      return currentGeneration
    }
  }

  func currentOrBegin() -> Int {
    currentGeneration.withLock { currentGeneration in
      if currentGeneration == 0 {
        currentGeneration = 1
      }

      return currentGeneration
    }
  }

  /// Serialize result acceptance with generation changes. The operation must not
  /// reenter this tracker or invoke observers; AppDataStore publishes asynchronously.
  func withCurrent<Value>(_ generation: Int, perform operation: () -> Value) -> Value? {
    currentGeneration.withLock { current in
      guard generation == current else { return nil }
      return operation()
    }
  }

  func isCurrent(_ generation: Int) -> Bool {
    currentGeneration.withLock { currentGeneration in
      generation == currentGeneration
    }
  }

}

// MARK: - Update Checking Operations

extension UpdateCheckCoordinator {

  static func check(_ bundle: App.Bundle, repository: UpdateRepository?) async throws -> App.Update
  {
    guard let checker = checker(for: bundle.source) else {
      throw LatestError.updateInfoUnavailable
    }
    return try await checker.check(bundle, repository)
  }

  private static func checker(for source: App.Source) -> CheckerDefinition? {
    availableCheckers.first { $0.source == source }
  }

}

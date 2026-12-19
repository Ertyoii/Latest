import Foundation
import Synchronization

/// A coherent collection and scan phase; consumers need not sample mutable state.
struct AppListUpdate: Sendable {
  let apps: [App]
  let checkingGeneration: Int?
}

/// The Dock and Update All command must describe the same inventory.
struct AvailableUpdateCounts: Equatable, Sendable {
  private(set) var total = 0
  private(set) var builtIn = 0
  private(set) var bulk = 0

  init(_ apps: some Sequence<App>) {
    for app in apps where app.updateAvailable && !app.isIgnored {
      total += 1
      if app.usesBuiltInUpdater { builtIn += 1 }
      if app.allowsBulkUpdate { bulk += 1 }
    }
  }
}

protocol AppProviding {
  var updateCounts: AvailableUpdateCounts { get }
  var updatableApps: [App] { get }
  @MainActor func updates() -> AsyncStream<AppListUpdate>
  func setIgnoredState(_ ignored: Bool, for app: App)
}

/// All collection/index/preference mutations share one mutex. Snapshots leave the
/// lock before counting updates or running main-actor observers.
final class AppDataStore: AppProviding, Sendable {
  // Foundation documents UserDefaults as thread-safe but does not declare it
  // Sendable. Only this adapter crosses that boundary.
  private struct Preferences: @unchecked Sendable {
    let value: UserDefaults
  }
  private struct State: Sendable {
    var appsByIdentifier = [App.Bundle.Identifier: App]()
    var pendingCheckGeneration: Int?
    var scheduledUpdate: (task: Task<Void, Never>, incremental: Bool)?
    var nextIncrementalUpdate: ContinuousClock.Instant?
    var ignoredAppIdentifiers: Set<String>
    var savingIgnoredIdentifiers = false

    func listUpdate() -> AppListUpdate {
      AppListUpdate(
        apps: Array(appsByIdentifier.values), checkingGeneration: pendingCheckGeneration)
    }

    mutating func takeUpdate() -> AppListUpdate {
      // An immediate publication includes all results awaiting the next throttle tick.
      scheduledUpdate?.task.cancel()
      scheduledUpdate = nil
      nextIncrementalUpdate = nil
      return listUpdate()
    }

    func app(for bundle: App.Bundle) -> App {
      if let previous = appsByIdentifier[bundle.identifier],
        previous.bundleIdentifier == bundle.bundleIdentifier,
        previous.bundle.source == bundle.source
      {
        return previous.bundle.matchesMetadata(of: bundle)
          ? previous : previous.with(bundle: bundle)
      }
      // A path can be reused by another product or distribution channel.
      // Its old update action and ignore preference do not identify the replacement.
      return App(
        bundle: bundle, update: nil,
        isIgnored: ignoredAppIdentifiers.contains(bundle.bundleIdentifier))
    }
  }

  private let state: Mutex<State>
  private let preferences: Preferences
  private static let ignoredAppsKey = "IgnoredAppsKey"
  @MainActor private let updateStreams = MainActorAsyncStreamRegistry<AppListUpdate>()

  init(userDefaults: UserDefaults = .standard) {
    preferences = Preferences(value: userDefaults)
    state = Mutex(
      State(
        ignoredAppIdentifiers: Set(userDefaults.stringArray(forKey: Self.ignoredAppsKey) ?? [])
      ))
  }

  var apps: [App] { state.withLock { Array($0.appsByIdentifier.values) } }
  func app(at identifier: App.Bundle.Identifier) -> App? {
    state.withLock { $0.appsByIdentifier[identifier] }
  }

  // Dictionary.Values keeps a copy-on-write snapshot. Avoid allocating the
  // entire app array to answer a menu query or count a Dock badge.
  private var values: Dictionary<App.Bundle.Identifier, App>.Values {
    state.withLock { $0.appsByIdentifier.values }
  }

  var updateCounts: AvailableUpdateCounts { AvailableUpdateCounts(values) }
  var updatableApps: [App] {
    values.filter { $0.updateAvailable && $0.allowsBulkUpdate && !$0.isIgnored }
  }

  /// Discovery identity alone is insufficient: an existing path may have new metadata.
  func containsSameBundles(as bundles: Set<App.Bundle>) -> Bool {
    state.withLock { state in
      state.appsByIdentifier.count == bundles.count
        && bundles.allSatisfy { bundle in
          guard let current = state.appsByIdentifier[bundle.identifier]?.bundle else {
            return false
          }
          return current.matchesMetadata(of: bundle)
        }
    }
  }

  /// A discovery pass replaces its rows and scan phase in the same transaction.
  func set(appBundles: Set<App.Bundle>, checkingGeneration: Int? = nil) {
    state.withLock { state in
      if let checkingGeneration { state.pendingCheckGeneration = checkingGeneration }
      var appsByIdentifier = [App.Bundle.Identifier: App]()
      appsByIdentifier.reserveCapacity(appBundles.count)
      for bundle in appBundles {
        appsByIdentifier[bundle.identifier] = state.app(for: bundle)
      }
      state.appsByIdentifier = appsByIdentifier
      // Promote a pending incremental update to the next UI turn.
      scheduleUpdate(&state, immediately: true)
    }
  }

  func set(appBundle bundle: App.Bundle) -> App {
    state.withLock { state in
      let app = state.app(for: bundle)
      state.appsByIdentifier[app.identifier] = app
      scheduleUpdate(&state, immediately: true)
      return app
    }
  }

  func set(_ update: Result<App.Update, Error>?, for bundle: App.Bundle) -> App {
    state.withLock { state in
      let ignored = state.ignoredAppIdentifiers.contains(bundle.bundleIdentifier)
      let app = App(bundle: bundle, update: update, isIgnored: ignored)
      state.appsByIdentifier[app.identifier] = app
      scheduleUpdate(&state)
      return app
    }
  }

  /// A targeted post-install refresh can change metadata within an ongoing
  /// scan generation. Accept only results for the currently installed bundle.
  func accept(
    _ update: Result<App.Update, Error>, for bundle: App.Bundle, afterInstall: Bool = false
  ) -> App? {
    state.withLock { state -> App? in
      guard let current = state.appsByIdentifier[bundle.identifier],
        current.bundle.matchesMetadata(of: bundle)
      else { return nil }
      // A background recheck can fail offline after a successful Store installation.
      if afterInstall, case .failure = update, current.source == .appStore,
        let release = current.remoteVersion,
        bundle.version.comparisonForUpdate(to: release) == .samePrecedence
      {
        return nil
      }
      let app = App(bundle: bundle, update: update, isIgnored: current.isIgnored)
      state.appsByIdentifier[app.identifier] = app
      scheduleUpdate(&state, immediately: afterInstall)
      return app
    }
  }

  func setIgnoredState(_ ignored: Bool, for app: App) {
    var pending = state.withLock { state -> Set<String>? in
      guard state.ignoredAppIdentifiers.contains(app.bundleIdentifier) != ignored else {
        return nil
      }
      if ignored {
        state.ignoredAppIdentifiers.insert(app.bundleIdentifier)
      } else {
        state.ignoredAppIdentifiers.remove(app.bundleIdentifier)
      }
      // Preferences belong to an app identifier, including every installed copy.
      // A settled UI row can outlive discovery; never reinsert its removed path.
      for (identifier, current) in state.appsByIdentifier
      where current.bundleIdentifier == app.bundleIdentifier {
        state.appsByIdentifier[identifier] = current.with(ignoredState: ignored)
      }
      scheduleUpdate(&state, immediately: true)
      guard !state.savingIgnoredIdentifiers else { return nil }
      state.savingIgnoredIdentifiers = true
      return state.ignoredAppIdentifiers
    }

    // UserDefaults synchronously notifies observers that can read or change
    // this store. One writer drains any changes made while it was saving.
    while let identifiers = pending {
      preferences.value.set(Array(identifiers), forKey: Self.ignoredAppsKey)
      pending = state.withLock { state in
        guard state.ignoredAppIdentifiers == identifiers else { return state.ignoredAppIdentifiers }
        state.savingIgnoredIdentifiers = false
        return nil
      }
    }
  }

  /// Publish discovery and status changes throughout the current scan.
  func beginUpdateCheck(generation: Int) {
    state.withLock { state in
      state.pendingCheckGeneration = generation
      scheduleUpdate(&state, immediately: true)
    }
  }

  @MainActor func finishUpdateCheck(generation: Int) {
    let update = state.withLock { state -> AppListUpdate? in
      guard state.pendingCheckGeneration == generation else { return nil }
      state.pendingCheckGeneration = nil
      return state.takeUpdate()
    }
    if let update { updateStreams.yield(update) }
  }

  @MainActor func updates() -> AsyncStream<AppListUpdate> {
    updateStreams.stream(initialValue: state.withLock { $0.listUpdate() })
  }

  @MainActor func publishCurrentApps() {
    updateStreams.yield(state.withLock { $0.takeUpdate() })
  }

  private func scheduleUpdate(_ state: inout State, immediately: Bool = false) {
    // Publish the leading result on the next main-actor turn. Only subsequent
    // results in a burst need to wait for the rest of the throttle interval.
    if let scheduled = state.scheduledUpdate {
      guard immediately && scheduled.incremental else { return }
      scheduled.task.cancel()
    }
    let deadline = immediately ? nil : state.nextIncrementalUpdate
    let task = Task { @MainActor [weak self] in
      if let deadline, deadline > .now {
        do { try await Task.sleep(until: deadline, clock: .continuous) } catch { return }
      }
      guard let self else { return }
      let update = self.state.withLock { state -> AppListUpdate? in
        // Discovery can replace a throttled task as it waits for this lock.
        // Never consume a newer task's scheduled publication.
        guard !Task.isCancelled else { return nil }
        state.scheduledUpdate = nil
        state.nextIncrementalUpdate = immediately ? nil : .now + .milliseconds(150)
        return state.listUpdate()
      }
      if let update { self.updateStreams.yield(update) }
    }
    state.scheduledUpdate = (task, !immediately)
  }
}

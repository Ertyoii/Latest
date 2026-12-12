//
//  UpdateCheckingService.swift
//  Latest
//
//  Created by ertyoii on 31.05.26.
//  Copyright © 2026 Max Langer. All rights reserved.
//
//  Fork contributions © 2026 ertyoii. First committed in this fork 2026-06-04.
//  Licensed under GPL-3.0; see LICENSE.md.

import Foundation
import Observation

@MainActor
@Observable
final class UpdateCheckingService: UpdateCheckProgressReporting {
  private(set) var isRunning = false
  private(set) var checkedApps = 0
  private(set) var totalApps = 0
  private var generation: Int?
  @ObservationIgnored private var batches = 0
  var isIndeterminate: Bool { isRunning && generation == nil }

  private let coordinator: any UpdateCheckCoordinating
  private let appStoreUpdateService: any AppStoreUpdateServicing
  private let workspace: any ApplicationWorkspace
  private let updating: any AppUpdating

  init(
    coordinator: any UpdateCheckCoordinating = UpdateCheckCoordinator.shared,
    appStoreUpdateService: any AppStoreUpdateServicing = LiveAppStoreUpdateService.shared,
    workspace: any ApplicationWorkspace = MacApplicationWorkspace.shared,
    updating: any AppUpdating = AppUpdateService.shared
  ) {
    self.coordinator = coordinator
    self.appStoreUpdateService = appStoreUpdateService
    self.workspace = workspace
    self.updating = updating
  }

  var progressFraction: Double? {
    guard !isIndeterminate, totalApps > 0 else { return nil }
    return Double(checkedApps) / Double(totalApps)
  }

  func startReportingProgress() {
    coordinator.progressDelegate = self
  }

  func stopReportingProgress() {
    if coordinator.progressDelegate === self {
      coordinator.progressDelegate = nil
    }
  }

  func checkForUpdates() {
    checkForUpdates(hardRefresh: true)
  }

  /// Startup can reuse short-lived App Store lookups; an explicit user refresh
  /// invalidates them so the command retains its expected force-refresh behavior.
  func checkForUpdates(hardRefresh: Bool) {
    startReportingProgress()
    coordinator.run(hardRefresh: hardRefresh)
  }

  func updateAll() {
    var apps = [App]()
    var opensAppStore = false
    for app in coordinator.appProvider.updatableApps where !updating.isUpdating(app) {
      if app.bundle.source == .appStore {
        if appStoreUpdateService.alwaysUsesManualUpdates {
          opensAppStore = true
          continue
        }
        if case .external = app.updateAction {
          opensAppStore = true
          continue
        }
      }
      if case .builtIn = app.updateAction { apps.append(app) }
    }

    if opensAppStore {
      workspace.open(AppStoreUpdateSettings.updatesPage)
    }
    apps.forEach { updating.update($0, isBulkUpdate: true) }
  }

  func updateCheckerDidStartScanningForApps(_ updateChecker: UpdateCheckCoordinator) {
    MigrationTelemetry.shared.scanStarted()
    isRunning = true
    generation = nil
    checkedApps = 0
    totalApps = 0
    batches = 0
  }

  func updateChecker(
    _ updateChecker: UpdateCheckCoordinator,
    didStartCheckingApps numberOfApps: Int,
    generation: Int
  ) {
    if self.generation == generation {
      batches += 1
      totalApps += numberOfApps
    } else {
      isRunning = true
      self.generation = generation
      batches = 1
      checkedApps = 0
      totalApps = numberOfApps
    }
  }

  func updateChecker(
    _ updateChecker: UpdateCheckCoordinator, didCheckApps apps: [App], generation: Int
  ) {
    guard self.generation == generation, !apps.isEmpty else { return }
    checkedApps += apps.count
  }

  func updateCheckerDidFinishCheckingForUpdates(
    _ updateChecker: UpdateCheckCoordinator, generation: Int
  ) {
    guard self.generation == generation else { return }
    batches -= 1
    guard batches == 0 else { return }
    isRunning = false
    self.generation = nil
    MigrationTelemetry.shared.scanFinished(appCount: totalApps)
  }
}

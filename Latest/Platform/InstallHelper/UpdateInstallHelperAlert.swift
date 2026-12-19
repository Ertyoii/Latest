// Copyright © 2026 Max Langer and ertyoii. Licensed under GPL-3.0; see LICENSE.md.

import Foundation
import Observation
import SwiftUI

/// Only interrupted updates reach this sheet. A healthy helper stays out of the way.
@MainActor
@Observable
final class UpdateInstallHelperAlert {
  static let shared = UpdateInstallHelperAlert()
  var isPresented = false
  private(set) var isChecking = false
  private var error = InstallHelperError.installHelperNotRegistered
  @ObservationIgnored private var updates: [(url: URL, vendor: Bool, start: () -> Void)] = []
  private var hasVendor = false
  @ObservationIgnored private var checkTask: Task<Void, Never>?
  private let helper: any InstallHelperServicing
  private let workspace: any ApplicationWorkspace

  init(
    helper: any InstallHelperServicing = LiveInstallHelperService.shared,
    workspace: any ApplicationWorkspace = MacApplicationWorkspace.shared
  ) {
    self.helper = helper
    self.workspace = workspace
  }

  func prepare(
    fallbackURL: URL, error: InstallHelperError, vendor: Bool = false, update: @escaping () -> Void
  ) {
    let isFirst = updates.isEmpty
    updates.append((fallbackURL, vendor, update))
    hasVendor = hasVendor || vendor
    guard isFirst else { return }
    self.error = error
    isPresented = true
  }

  var title: String {
    switch error {
    case .installHelperNotRegistered, .installHelperRequiresApproval:
      hasVendor
        ? NSLocalizedString(
          "AllowVendorUpdates", value: "Allow updates on this Mac", comment: "Vendor update")
        : "Allow App Store updates"
    case .unavailable:
      hasVendor
        ? NSLocalizedString(
          "VendorFallbackTitle", value: "Continue on the download page", comment: "Vendor update")
        : "Continue in the App Store"
    }
  }

  var message: String {
    switch error {
    case .installHelperNotRegistered:
      hasVendor
        ? NSLocalizedString(
          "VendorPermission",
          value: "Give Latest permission to install the selected signed updates on this Mac.",
          comment: "Vendor update")
        : "Give Latest permission to install App Store updates on this Mac."
    case .installHelperRequiresApproval:
      "Turn on Latest under Login Items & Extensions in System Settings. Your update will continue when you return."
    case .unavailable(let reason): reason
    }
  }

  var primaryTitle: String {
    switch error {
    case .installHelperNotRegistered: "Continue"
    case .installHelperRequiresApproval: "Open Settings"
    case .unavailable:
      hasVendor
        ? NSLocalizedString(
          "VendorFallbackButton", value: "Open Update Pages", comment: "Vendor update")
        : "Open App Store"
    }
  }

  func performPrimaryAction() {
    switch error {
    case .installHelperNotRegistered, .installHelperRequiresApproval:
      check(register: true)
    case .unavailable:
      let store = updates.filter { !$0.vendor }
      var pages = Set(updates.filter(\.vendor).map(\.url))
      if let url = store.count > 1 ? AppStoreUpdateSettings.updatesPage : store.first?.url {
        pages.insert(url)
      }
      cancel()
      for page in pages { workspace.open(page) }
    }
  }

  func resumeIfAvailable() {
    guard error == .installHelperRequiresApproval else { return }
    check(register: false)
  }

  private func check(register: Bool) {
    guard !updates.isEmpty, checkTask == nil else { return }
    isChecking = true
    checkTask = Task {
      do {
        if register { try helper.register() }
        try await helper.prepareForUpdates()
        try Task.checkCancellation()
        let ready = updates
        cancel()
        ready.forEach { $0.start() }
      } catch {
        guard !Task.isCancelled else { return }
        self.error = error as? InstallHelperError ?? .unavailable(error.localizedDescription)
        isChecking = false
        checkTask = nil
      }
    }
  }

  func cancel() {
    checkTask?.cancel()
    checkTask = nil
    updates.removeAll()
    hasVendor = false
    isChecking = false
    isPresented = false
  }
}

struct UpdateInstallHelperPresentation: ViewModifier {
  @Bindable var presenter: UpdateInstallHelperAlert = .shared
  @Environment(\.scenePhase) private var scenePhase

  func body(content: Content) -> some View {
    content
      .sheet(
        isPresented: $presenter.isPresented,
        onDismiss: { if !presenter.isPresented { presenter.cancel() } }
      ) {
        VStack(alignment: .leading, spacing: 12) {
          Text(presenter.title).font(.headline)
          Text(presenter.message).fixedSize(horizontal: false, vertical: true)
          HStack {
            if presenter.isChecking { ProgressView().controlSize(.small) }
            Spacer()
            Button("Cancel", role: .cancel) { presenter.cancel() }
              .keyboardShortcut(.cancelAction)
            Button(presenter.primaryTitle) { presenter.performPrimaryAction() }
              .keyboardShortcut(.defaultAction)
              .disabled(presenter.isChecking)
          }
          .padding(.top, 6)
        }
        .padding(20)
        .frame(width: 380, alignment: .leading)
      }
      .onChange(of: scenePhase) { _, phase in
        if phase == .active { presenter.resumeIfAvailable() }
      }
  }
}

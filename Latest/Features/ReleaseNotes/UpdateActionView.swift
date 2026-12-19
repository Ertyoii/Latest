//
//  UpdateActionView.swift
//  Latest
//
//  Created by ertyoii on 19.07.26.
//  Copyright © 2026 Max Langer. All rights reserved.
//
//  Fork contributions © 2026 ertyoii. First committed in this fork 2026-08-01.
//  Licensed under GPL-3.0; see LICENSE.md.

import AppKit
import Combine
import SwiftUI

@MainActor
final class UpdateActionViewModel: ObservableObject {
  let app: App
  @Published private(set) var presentation: UpdateActionPresentation
  @Published private(set) var presentedError: String?
  var isPresentingError: Bool {
    get { presentedError != nil }
    set { if !newValue { presentedError = nil } }
  }

  private var observationTask: Task<Void, Never>?
  private let workspace: any ApplicationWorkspace
  private let updating: any AppUpdating

  init(
    app: App,
    workspace: any ApplicationWorkspace = MacApplicationWorkspace.shared,
    updating: any AppUpdating = AppUpdateService.shared
  ) {
    self.app = app
    self.workspace = workspace
    self.updating = updating
    let feed = updating.stateChanges(for: app.identifier)
    _presentation = Published(
      initialValue: updating.presentation(
        for: app,
        progressState: feed.current
      ))
    observationTask = Task { [weak self] in
      for await state in feed.changes {
        guard !Task.isCancelled, let self else { break }
        let next = updating.presentation(for: app, progressState: state)
        if self.presentation != next { self.presentation = next }
      }
    }
  }

  deinit {
    observationTask?.cancel()
  }

  func performAction() {
    switch presentation {
    case .update, .appStoreFailed:
      updating.update(app)
    case .open:
      workspace.openApplication(at: app.fileURL)
    case .progress(_, _, let cancellable):
      if cancellable { updating.cancel(app) }
    case .retryTermination:
      updating.retryTermination(app)
    case .failed(let description):
      presentedError = description
    case .waiting:
      break
    }
  }

  func openAppStore(_ url: URL) { workspace.open(url) }

  func openVendorPage() {
    if let url = app.vendorUpdatePage { workspace.open(url) }
  }

  func retry() {
    updating.update(app)
  }
}

struct UpdateActionView: View {
  @ObservedObject var viewModel: UpdateActionViewModel
  var handoff: AppStoreHandoff.Notice?

  var body: some View {
    UpdateActionSurface(
      app: viewModel.app,
      presentation: viewModel.presentation,
      handoff: handoff,
      performAction: viewModel.performAction, openAppStore: viewModel.openAppStore
    )
    .alert(
      errorTitle, isPresented: $viewModel.isPresentingError, presenting: viewModel.presentedError
    ) { _ in
      Button(NSLocalizedString("RetryAction", comment: "Retry update"), action: viewModel.retry)
        .keyboardShortcut(.defaultAction)
      if viewModel.app.vendorUpdatePage != nil {
        Button(
          NSLocalizedString(
            "VendorUpdatePage", value: "Open Vendor Website", comment: "Manual update recovery"),
          action: viewModel.openVendorPage)
      }
      Button(role: .cancel) {}
    } message: { description in
      Text(verbatim: description)
    }
  }

  private var errorTitle: String {
    guard viewModel.isPresentingError else { return "" }
    return String.localizedStringWithFormat(
      NSLocalizedString(
        "UpdateErrorAlertTitle", comment: "Title of alert stating that an app update failed"),
      viewModel.app.name)
  }
}

/// Stateless rendering for the update action. Keeping queue observation and side effects
/// outside this view keeps action routing separate from presentation.
struct UpdateActionSurface: View {
  let app: App
  let presentation: UpdateActionPresentation
  let handoff: AppStoreHandoff.Notice?
  let performAction: () -> Void
  let openAppStore: (URL) -> Void

  init(
    app: App,
    presentation: UpdateActionPresentation,
    handoff: AppStoreHandoff.Notice? = nil,
    performAction: @escaping () -> Void,
    openAppStore: @escaping (URL) -> Void = { NSWorkspace.shared.open($0) }
  ) {
    self.app = app
    self.presentation = presentation
    self.handoff = handoff
    self.performAction = performAction
    self.openAppStore = openAppStore
  }

  private var storeLink: URL? {
    if case .appStoreFailed(_, let url) = presentation { return url }
    guard let handoff, handoff.result != nil, handoff.result != .verified else { return nil }
    return handoff.pageURL
  }

  private var control: UpdateActionPresentation {
    guard let handoff, handoff.result == nil else { return presentation }
    return .waiting(handoff.message)
  }

  var body: some View {
    VStack(spacing: 5) {
      if case .appStoreFailed(let reason, _) = presentation {
        Text("Update failed").font(.caption).foregroundStyle(.secondary)
          .fixedSize().help(reason).accessibilityHint(reason)
      }
      UpdateActionControl(
        app: app,
        presentation: control,
        performAction: performAction
      )
      .disabled(handoff?.result?.attempted == true)
      .opacity(handoff?.result?.attempted == true ? 0.5 : 1)
      .frame(
        width: VisualMetrics.detailUpdateButtonWidth,
        height: VisualMetrics.detailUpdateButtonHeight
      )

      if let url = storeLink {
        Button("Open App Store") { openAppStore(url) }
          .buttonStyle(.link)
          .controlSize(.small)
          .fixedSize()
          .accessibilityLabel("Open \(app.name) in the App Store")
          .accessibilityIdentifier("update.app-store-fallback")
      } else if case .update = presentation,
        app.source == .restart || app.source == .launch || app.opensExternalUpdater
      {
        Text(actionDetail)
          .font(.system(size: 9))
          .lineLimit(1)
          .fixedSize(horizontal: true, vertical: false)
      } else if app.updateAvailable, !app.opensExternalUpdater,
        let externalUpdaterName = app.externalUpdaterName
      {
        Text(
          String(
            format: NSLocalizedString(
              "ExternalUpdateActionWithAppName",
              comment: "Explanatory label below an external update button"
            ),
            externalUpdaterName
          )
        )
        .font(.system(size: 9))
        .lineLimit(1)
        .fixedSize(horizontal: true, vertical: false)
      }
    }
    .frame(width: VisualMetrics.detailUpdateButtonWidth, height: VisualMetrics.detailIconSize)
  }

  private var actionDetail: String {
    if let label = app.externalUpdaterName {
      if label != app.name { return label }
      return NSLocalizedString(
        "ManualUpdateLabel", value: "Manual update", comment: "Finish in the opened app")
    }
    return NSLocalizedString(
      "ToUpdateLabel", value: "to update", comment: "Subtitle under Open or Restart")
  }
}

@MainActor
enum UpdateActionVisualStyle {
  static let backgroundColor = Color(
    .sRGB, red: 0.9488552213,
    green: 0.9487094283,
    blue: 0.9693081975,
    opacity: 1
  )
  static let highlightedBackgroundColor = Color(
    .sRGB, red: 0.7995074391,
    green: 0.8113409281,
    blue: 0.8403512836,
    opacity: 1
  )
  static let errorImage = NSImage(
    systemSymbolName: "exclamationmark.triangle.fill", accessibilityDescription: nil)
  static let capsuleHorizontalInset: CGFloat = 0.25
  static let progressAnimation = Animation.linear(duration: 0.6)
  static let progressDiameter: CGFloat = 20
  static let progressLineWidth: CGFloat = 2.5
  static let pauseBarSize = CGSize(width: 2, height: 8)
  static let pauseBarSpacing: CGFloat = 2
}

private struct UpdateActionControl: View {
  let app: App
  private var appName: String { app.name }
  let presentation: UpdateActionPresentation
  let performAction: () -> Void

  private var updateTitle: String {
    if app.source == .restart {
      return NSLocalizedString(
        "RestartAction", value: "Restart", comment: "Restart the app to activate an update")
    }
    if app.opensExternalUpdater || app.source == .launch {
      return NSLocalizedString("OpenAction", comment: "Action to open an app")
    }
    return NSLocalizedString("UpdateAction", comment: "Action to update an app")
  }

  @ViewBuilder
  var body: some View {
    switch presentation {
    case .update:
      UpdateActionCapsule(
        content: .title(updateTitle),
        accessibilityLabel: app.source == .restart || app.source == .launch
          || app.opensExternalUpdater
          ? UpdateActionTitle.text(for: app) : "Update \(appName)",
        performAction: performAction
      )
    case .open:
      UpdateActionCapsule(
        content: .title(NSLocalizedString("OpenAction", comment: "Action to open an app")),
        accessibilityLabel: "Open \(appName)",
        performAction: performAction
      )
    case .retryTermination:
      UpdateActionCapsule(
        content: .title(NSLocalizedString("RetryAction", comment: "Retry quitting the app")),
        accessibilityLabel: "Retry quitting \(appName)",
        performAction: performAction
      )
      .help("Save your work, then retry quitting \(appName) to finish the update.")
      .accessibilityIdentifier("update.retry-termination")
    case .waiting(let status):
      UpdateActionIndeterminateIndicator()
        .help(status)
        .accessibilityLabel(status)
    case .progress(let fraction, let status, let cancellable):
      Button {
        performAction()
      } label: {
        UpdateActionProgressIndicator(fraction: fraction, cancellable: cancellable)
          .contentShape(Rectangle())
      }
      .buttonStyle(.plain)
      .disabled(!cancellable)
      .help(status)
      .accessibilityLabel(status)
      .accessibilityHint(cancellable ? "Cancel update" : "")
      .accessibilityIdentifier("update.progress")
    case .appStoreFailed(let reason, _):
      UpdateActionCapsule(
        content: .title(NSLocalizedString("RetryAction", comment: "Retry update")),
        accessibilityLabel: "Retry updating \(appName)",
        performAction: performAction
      )
      .help(reason)
      .accessibilityHint(reason)
      .accessibilityIdentifier("update.retry-app-store")
    case .failed:
      UpdateActionCapsule(
        content: .image(UpdateActionVisualStyle.errorImage),
        accessibilityLabel: NSLocalizedString(
          "ErrorButtonAccessibilityTitle",
          comment: "Description of button that opens an error dialogue"
        ),
        performAction: performAction
      )
    }
  }
}

private struct UpdateActionCapsule: View {
  enum Content {
    case title(String)
    case image(NSImage?)
  }

  let content: Content
  let accessibilityLabel: String
  let performAction: () -> Void

  var body: some View {
    Button(action: performAction) {
      switch content {
      case .title(let title): Text(title)
      case .image(let image):
        if let image { Image(nsImage: image).offset(x: -0.25, y: -0.5) }
      }
    }
    .accessibilityLabel(accessibilityLabel)
    .buttonStyle(UpdateActionCapsuleStyle())
  }
}

private struct UpdateActionCapsuleStyle: ButtonStyle {
  func makeBody(configuration: Configuration) -> some View {
    configuration.label
      .font(.system(size: 12, weight: .medium))
      .foregroundStyle(Color(nsColor: .controlAccentColor))
      .offset(x: -0.25, y: -0.5)
      .frame(maxWidth: .infinity, maxHeight: .infinity)
      .background {
        Capsule(style: .circular)
          .fill(
            configuration.isPressed
              ? UpdateActionVisualStyle.highlightedBackgroundColor
              : UpdateActionVisualStyle.backgroundColor
          )
          .offset(x: -0.25)
      }
      .padding(.horizontal, UpdateActionVisualStyle.capsuleHorizontalInset)
      .contentShape(Rectangle())
  }
}

private struct UpdateActionIndeterminateIndicator: View {
  @Environment(\.accessibilityReduceMotion) private var reduceMotion

  var body: some View {
    TimelineView(.animation(paused: reduceMotion)) { context in
      Circle()
        .trim(from: 0, to: 0.75)
        .stroke(
          Color(nsColor: .tertiaryLabelColor),
          style: StrokeStyle(
            lineWidth: UpdateActionVisualStyle.progressLineWidth,
            lineCap: .round
          )
        )
        .rotationEffect(
          .degrees(
            reduceMotion
              ? 90 : context.date.timeIntervalSinceReferenceDate * 360
          ))
    }
    .frame(
      width: UpdateActionVisualStyle.progressDiameter,
      height: UpdateActionVisualStyle.progressDiameter
    )
  }
}

private struct UpdateActionProgressIndicator: View {
  let fraction: Double?
  let cancellable: Bool
  @Environment(\.accessibilityReduceMotion) private var reduceMotion

  var body: some View {
    TimelineView(.animation(paused: fraction != nil || reduceMotion)) { context in
      ZStack {
        Circle()
          .stroke(
            Color(nsColor: .tertiaryLabelColor),
            lineWidth: UpdateActionVisualStyle.progressLineWidth
          )
        Circle()
          .trim(from: 0, to: fraction ?? 0.25)
          .stroke(
            Color(nsColor: .controlAccentColor),
            style: StrokeStyle(
              lineWidth: UpdateActionVisualStyle.progressLineWidth,
              lineCap: .round
            )
          )
          .animation(
            reduceMotion || fraction == nil ? nil : UpdateActionVisualStyle.progressAnimation,
            value: fraction
          )
          // The detail pane suppresses navigation animations. Animate only the measured arc.
          .transaction { $0.disablesAnimations = false }
          .rotationEffect(
            .degrees(
              fraction == nil && !reduceMotion
                ? context.date.timeIntervalSinceReferenceDate
                  .truncatingRemainder(dividingBy: 1) * 360 : -90))

        if cancellable {
          HStack(spacing: UpdateActionVisualStyle.pauseBarSpacing) {
            ForEach(0..<2, id: \.self) { _ in
              RoundedRectangle(cornerRadius: 1)
                .fill(Color(nsColor: .controlAccentColor))
                .frame(
                  width: UpdateActionVisualStyle.pauseBarSize.width,
                  height: UpdateActionVisualStyle.pauseBarSize.height
                )
            }
          }
        }
      }
    }
    .frame(
      width: UpdateActionVisualStyle.progressDiameter,
      height: UpdateActionVisualStyle.progressDiameter
    )
  }
}

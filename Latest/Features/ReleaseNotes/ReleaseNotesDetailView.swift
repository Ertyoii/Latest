//
//  ReleaseNotesDetailView.swift
//  Latest
//
//  Created by ertyoii on 31.05.26.
//  Copyright © 2026 Max Langer. All rights reserved.
//
//  Fork contributions © 2026 ertyoii. First committed in this fork 2026-06-04.
//  Licensed under GPL-3.0; see LICENSE.md.

import AppKit
import SwiftUI

struct ReleaseNotesDetailView: View {
  private struct Selection: Equatable {
    let app: ObjectIdentifier?
    let keyboard: Bool
  }

  let updatesViewModel: UpdatesListViewModel
  @StateObject private var detailViewModel: ReleaseNotesDetailViewModel

  init(
    updatesViewModel: UpdatesListViewModel,
    detailViewModel: ReleaseNotesDetailViewModel? = nil
  ) {
    self.updatesViewModel = updatesViewModel
    _detailViewModel = StateObject(wrappedValue: detailViewModel ?? ReleaseNotesDetailViewModel())
  }

  var body: some View {
    ReleaseNotesDetailSurface(
      app: detailViewModel.app,
      contentState: detailViewModel.contentState,
      showsSupportStatus: updatesViewModel.showsSupportStatus,
      updating: updatesViewModel.updating,
      components: detailViewModel.app.map { updatesViewModel.snapshot.components(of: $0) } ?? [],
      componentAction: { component in
        if component.bundleIdentifier == "com.amazon.UsbFileManager" {
          updatesViewModel.open(component)
        } else {
          updatesViewModel.revealInFinder(component)
        }
      }
    )
    .task(
      id: Selection(
        app: updatesViewModel.selectedApp.map(ObjectIdentifier.init),
        keyboard: updatesViewModel.isKeyboardSelection)
    ) {
      guard !Task.isCancelled else { return }
      detailViewModel.display(
        updatesViewModel.selectedApp,
        waitForSelectionToSettle: updatesViewModel.isKeyboardSelection)
    }
    .onReceive(
      NotificationCenter.default.publisher(for: ReleaseNotesSourceCatalog.didRefreshNotification)
    ) { _ in
      // The selected app can remain unchanged after discovery settles. A late
      // catalog activation must still retry its notes with the new cache key.
      detailViewModel.display(
        updatesViewModel.selectedApp,
        waitForSelectionToSettle: updatesViewModel.isKeyboardSelection)
    }
    .transaction { transaction in
      transaction.animation = nil
      transaction.disablesAnimations = true
    }
  }

}

struct ReleaseNotesDetailSurface: View {
  let app: App?
  let contentState: ReleaseNotesDetailContentState
  var showsSupportStatus = true
  var updating: any AppUpdating = AppUpdateService.shared
  let components: [App]
  let componentAction: (App) -> Void
  // SwiftUI compares stored view inputs using App equality. Object identity
  // keeps equal-version source/action refreshes from skipping this surface.
  private let appIdentity: ObjectIdentifier?

  init(
    app: App?, contentState: ReleaseNotesDetailContentState, showsSupportStatus: Bool = true,
    updating: any AppUpdating = AppUpdateService.shared,
    components: [App] = [], componentAction: @escaping (App) -> Void = { _ in }
  ) {
    self.app = app
    self.contentState = contentState
    self.showsSupportStatus = showsSupportStatus
    self.updating = updating
    self.components = components
    self.componentAction = componentAction
    appIdentity = app.map(ObjectIdentifier.init)
  }

  var body: some View {
    VStack(spacing: 0) {
      if let app {
        ReleaseNotesHeaderView(
          app: app, showsSupportStatus: showsSupportStatus, updating: updating)
        if !components.isEmpty {
          CompanionAppsView(components: components, action: componentAction)
            .id(app.identifier)
          Divider()
        }
      }
      content
    }
    .frame(maxWidth: .infinity, maxHeight: .infinity)
    .background(Color(nsColor: .textBackgroundColor))
  }

  private var content: some View {
    ZStack {
      ReleaseNotesWebView(text: displayedText)
        .opacity(displayedText == nil ? 0 : 1)
        .allowsHitTesting(displayedText != nil)
        .accessibilityHidden(displayedText == nil)

      switch contentState {
      case .message(let message):
        ReleaseNotesMessageView(message: message)
      case .loading:
        ProgressView()
          .controlSize(.regular)
          .accessibilityLabel("Loading Release Notes")
      case .text:
        EmptyView()
      }
    }
    .frame(maxWidth: .infinity, maxHeight: .infinity)
  }

  private var displayedText: ReleaseNotesContent? {
    if case .text(let text) = contentState { return text }
    return nil
  }
}

private struct CompanionAppsView: View {
  let components: [App]
  let action: (App) -> Void

  var body: some View {
    DisclosureGroup {
      ForEach(components, id: \.identifier) { component in
        HStack {
          Text(verbatim: component.name)
            .lineLimit(1)
          Text(verbatim: component.version.versionNumber ?? component.version.buildNumber ?? "")
            .foregroundStyle(.secondary)
            .monospacedDigit()
          Spacer()
          Button(
            component.bundleIdentifier == "com.amazon.UsbFileManager"
              ? NSLocalizedString("OpenAction", comment: "Open an app")
              : NSLocalizedString(
                "RevealComponent", value: "Show in Finder",
                comment: "Reveal component without launching it")
          ) { action(component) }
          .controlSize(.small)
        }
        .padding(.top, 4)
      }
    } label: {
      Text(
        NSLocalizedString(
          "CompanionApps", value: "Related components", comment: "Apps installed with this product")
      )
      .fontWeight(.medium)
    }
    .font(.callout)
    .padding(.horizontal, VisualMetrics.detailHeaderHorizontalPadding)
    .padding(.vertical, 8)
    .accessibilityIdentifier("release-notes.components")
  }
}

struct ReleaseNotesHeaderView: View {
  let app: App
  let showsSupportStatus: Bool
  let updating: any AppUpdating
  // App equality compares identifiers and versions; refreshed metadata/actions need object identity.
  private let appIdentity: ObjectIdentifier

  init(
    app: App, showsSupportStatus: Bool = true,
    updating: any AppUpdating = AppUpdateService.shared
  ) {
    self.app = app
    self.showsSupportStatus = showsSupportStatus
    self.updating = updating
    appIdentity = ObjectIdentifier(app)
  }

  var body: some View {
    HStack(spacing: 5) {
      AppIconView(app: app, showsPlaceholder: false)
        .frame(width: VisualMetrics.detailIconSize, height: VisualMetrics.detailIconSize)
        .accessibilityHidden(true)

      ReleaseNotesHeaderControls(
        app: app, showsSupportStatus: showsSupportStatus, updating: updating
      )
      .id(appIdentity)

    }
    .padding(.horizontal, VisualMetrics.detailHeaderHorizontalPadding)
    .frame(height: VisualMetrics.detailHeaderHeight)
    .background(.bar)
    .overlay(alignment: .bottom) {
      Divider()
    }
    .accessibilityElement(children: .contain)
    .accessibilityIdentifier("release-notes.header")
  }

}

private struct ReleaseNotesHeaderControls: View {
  let app: App
  let showsSupportStatus: Bool
  @StateObject private var action: UpdateActionViewModel
  @AppStorage(AppStoreUpdateSettings.alwaysPerformManualUpdates.rawValue)
  private var useAppStore = false
  @AppStorage(AppStoreUpdateSettings.pressUpdateInAppStore.rawValue)
  private var assist = false

  init(app: App, showsSupportStatus: Bool, updating: any AppUpdating) {
    self.app = app
    self.showsSupportStatus = showsSupportStatus
    _action = StateObject(wrappedValue: UpdateActionViewModel(app: app, updating: updating))
  }

  private var preview: App.Update.UpdateAction? {
    guard #available(macOS 27.3, *), useAppStore, assist, app.bundle.source == .appStore,
      app.updateAvailable, action.presentation == .update,
      case .builtIn(let preview, _) = app.updateAction
    else { return nil }
    return preview
  }

  var body: some View {
    let preview = self.preview
    let notice =
      preview == nil
      ? nil
      : AppStoreHandoff.shared.notice(for: app.bundle, version: app.remoteVersion?.versionNumber)
    Group {
      VStack(alignment: .leading, spacing: 0) {
        appTitle
          .offset(y: VisualMetrics.detailTitleVerticalCorrection)
          .frame(height: 19)

        if let version = app.localizedVersionInformation?.combined(includeNew: app.updateAvailable)
        {
          Text(version)
            .font(.system(size: 11))
            .foregroundStyle(Color(nsColor: .secondaryLabelColor))
            .offset(y: VisualMetrics.detailMetadataLineVerticalCorrection)
            .lineLimit(1)
        }
      }
      .frame(maxWidth: .infinity, alignment: .leading)
      // The activity or date line fits below the version without moving the title.
      .overlay(alignment: .topLeading) {
        GeometryReader { geometry in
          Group {
            if app.usesBuiltInUpdater || app.source == .guidedInstaller,
              let status = action.presentation.activityStatus ?? notice?.message
            {
              Text(verbatim: status)
                .monospacedDigit()
                .help(status)
                .accessibilityIdentifier("update.activity-status")
            } else if let date = app.latestUpdateDate {
              Text(date, format: .dateTime.year().month(.wide).day())
            }
          }
          .font(.system(size: 11))
          .foregroundStyle(Color(nsColor: .secondaryLabelColor))
          .lineLimit(1)
          .offset(y: geometry.size.height + VisualMetrics.detailMetadataLineVerticalCorrection)
        }
      }
      .offset(y: VisualMetrics.detailMetadataVerticalOffset)
      .layoutPriority(1)

      UpdateActionView(viewModel: action, handoff: notice)
        .contextMenu {
          if let preview, notice == nil || notice?.result?.attempted == false {
            Button("Check Without Updating") { preview(app.bundle) }
              .accessibilityIdentifier("update.inspect-app-store")
          }
        }
    }
  }

  @ViewBuilder
  private var appTitle: some View {
    if showsSupportStatus {
      ViewThatFits(in: .horizontal) {
        HStack(spacing: 8) {
          appName
            .fixedSize(horizontal: true, vertical: false)
          SupportStatusButton(app: app)
        }

        HStack(spacing: 5) {
          appName
          SupportStatusButton(app: app, showsLabel: false)
        }
      }
    } else {
      appName
    }
  }

  private var appName: some View {
    Text(app.name)
      .font(.system(size: 13, weight: .semibold))
      .lineLimit(1)
      .truncationMode(.tail)
  }
}

private struct ReleaseNotesMessageView: View {
  let message: ReleaseNotesMessage

  var body: some View {
    VStack(spacing: 8) {
      if let title = message.title, !title.isEmpty {
        Text(title)
          .font(.headline)
      }
      Text(message.description)
        .multilineTextAlignment(.center)
    }
    .frame(maxWidth: 420)
    .padding(24)
    .frame(maxWidth: .infinity, maxHeight: .infinity)
    .accessibilityElement(children: .combine)
    .accessibilityIdentifier("release-notes.message")
  }
}

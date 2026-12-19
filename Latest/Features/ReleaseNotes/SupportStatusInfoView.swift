//
//  SupportStatusInfoView.swift
//  Latest
//
//  Created by ertyoii on 19.07.26.
//  Copyright © 2026 Max Langer. All rights reserved.
//
//  Fork contributions © 2026 ertyoii. First committed in this fork 2026-08-01.
//  Licensed under GPL-3.0; see LICENSE.md.

import SwiftUI

struct SupportStatusButton: View {
  let app: App
  var showsLabel = true
  @State private var showsInfo = false

  var body: some View {
    Button {
      showsInfo.toggle()
    } label: {
      HStack(spacing: 2) {
        if app.isSourcePending {
          Image(systemName: "ellipsis")
            .foregroundStyle(.secondary)
            .frame(width: 16, height: 16)
          if showsLabel {
            Text(
              NSLocalizedString(
                "PendingSupportLabel", value: "Checking", comment: "Pending support lookup")
            )
            .foregroundStyle(.secondary)
          }
        } else {
          Image(nsImage: app.source.supportState.statusImage)
            .resizable()
            .scaledToFit()
            .frame(width: 16, height: 16)
          if showsLabel {
            Text(app.source.supportState.compactLabel)
          }
        }
      }
      .padding(.leading, 2)
      .padding(.trailing, 4)
      .font(.system(size: 11, weight: .bold))
      .foregroundStyle(.tint)
      .fixedSize()
      .offset(x: VisualMetrics.supportStatusHorizontalCorrection)
    }
    .buttonStyle(.plain)
    .disabled(app.isSourcePending)
    .accessibilityLabel(app.localizedSupportStatus)
    .accessibilityHint("Show support information")
    .popover(isPresented: $showsInfo, arrowEdge: .bottom) {
      SupportStatusInfoView(app: app)
    }
  }
}

struct SupportStatusInfoView: View {
  private static let issueURL = URL(string: "https://github.com/mangerlahn/Latest/issues")!

  let app: App

  var body: some View {
    VStack(alignment: .trailing, spacing: 10) {
      HStack(alignment: .top, spacing: 8) {
        Image(nsImage: app.source.supportState.statusImage)
          .resizable()
          .scaledToFit()
          .frame(width: 16, height: 16)
          .accessibilityHidden(true)

        VStack(alignment: .leading, spacing: 5) {
          Text(app.source.supportState.label)
            .font(.system(size: 13, weight: .semibold))
          Text(supportDescription)
            .fixedSize(horizontal: false, vertical: true)
        }
        .frame(maxWidth: .infinity, alignment: .leading)
      }
      .frame(width: 300)

      if app.source == .localBuild {
        Link(
          NSLocalizedString(
            "ViewForkReleases", value: "View Releases", comment: "Local build release history"),
          destination: URL(string: "https://github.com/Ertyoii/Latest/releases")!
        )
        .controlSize(.small)
      } else if showsReportIssue {
        Link(destination: Self.issueURL) {
          Text(
            NSLocalizedString(
              "pNJ-Hl-Qxz.title",
              tableName: "Main",
              value: "Report Issue…",
              comment: "Button title in the support status popover"
            ))
        }
        .buttonStyle(.bordered)
        .controlSize(.small)
      }
    }
    .padding(.top, 12)
    .padding(.leading, 5)
    .padding(.trailing, 15)
    .padding(.bottom, 15)
    .frame(width: 325, alignment: .top)
    .frame(minHeight: contentHeight, alignment: .top)
    .accessibilityElement(children: .contain)
  }

  private var contentHeight: CGFloat {
    showsReportIssue ? 132 : 98
  }

  private var showsReportIssue: Bool {
    if case .full = app.source.supportState { true } else { false }
  }

  private var supportDescription: String {
    switch app.source {
    case .guidedInstaller:
      if app.bundleIdentifier == "com.samsung.magician.8.0" {
        return NSLocalizedString(
          "GuidedMagicianSupport",
          value:
            "Latest verifies Samsung’s Mac package and opens it in Installer. Review any driver changes and restart prompts there. Drive firmware is managed separately.",
          comment: "Interactive Mac software installer")
      }
      return NSLocalizedString(
        "GuidedSupportDescription",
        value:
          "Latest can download and verify the official installer. Follow the vendor’s instructions to finish. Latest then checks the installed version.",
        comment: "Guided installation")
    case .launch where app.updateAvailable:
      return NSLocalizedString(
        "LaunchSupportDescription",
        value:
          "A signed update is ready. Open the app from Latest to apply it and verify the version. Update All skips this step.",
        comment: "Activate a staged update")
    case .restart where app.updateAvailable:
      return NSLocalizedString(
        "RestartSupportDescription",
        value:
          "The app has downloaded an update. Latest can restart it and check which version opened. Update All skips this step.",
        comment: "Staged update support")
    case .vendorDownload, .launch, .restart:
      if app.bundleIdentifier == "com.hnc.Discord" {
        return NSLocalizedString(
          "DiscordSupport",
          value:
            "Discord downloads its own updates. Once a signed update is ready, refresh Latest to open or restart Discord and verify the version. Update All skips this step.",
          comment: "Discord downloads releases for activation in Latest")
      }
      return NSLocalizedString(
        "ObsidianSupport",
        value:
          "Download early access updates in Obsidian. Leave it running and refresh Latest to restart Obsidian and verify the version. Update All skips this step.",
        comment: "Obsidian handles authenticated downloads")
    case .sparkle where app.externalUpdaterName != nil:
      return NSLocalizedString(
        "SparkleInformationSupport",
        value:
          "Latest can install regular updates. For this release, the developer provides information only. Open it separately to review the upgrade options.",
        comment: "Informational Sparkle release without an installable update")
    case .vendorPackage:
      return NSLocalizedString(
        "PackageSupportDescription",
        value:
          "Latest can install the vendor’s signed package with your approval. Start this update separately from Update All.",
        comment: "Package support")
    case .managedCask:
      return NSLocalizedString(
        "ManagedCaskDescription",
        value:
          "Homebrew manages this copy. Latest can ask Homebrew to upgrade it and verify the installed version.",
        comment: "Managed cask support")
    case .homebrew, .vendor:
      switch app.bundleIdentifier {
      case "md.obsidian":
        return NSLocalizedString(
          "ObsidianInstallerSupport",
          value:
            "This release requires a newer desktop installer. Install the latest desktop version from Obsidian’s website first.",
          comment: "Obsidian desktop installer is too old")
      case "com.adobe.Acrobat.Pro":
        return NSLocalizedString(
          "AcrobatSupport",
          value:
            "Latest checks the registered Adobe channel. To update this copy, open Acrobat and choose Help → Check for Updates.",
          comment: "Use Acrobat’s own updater")
      case "com.samsung.magician.8.0":
        return NSLocalizedString(
          "MagicianSupport",
          value:
            "Latest checks the Mac app version in Homebrew. Use Samsung Magician to update the app. Drive firmware is managed separately.",
          comment: "Application updates only")
      case "com.amazon.SendToKindle":
        return NSLocalizedString(
          "KindleSupport",
          value:
            "Amazon distributes Send to Kindle and USB File Manager together. Get the Mac installer from Amazon to update the suite.",
          comment: "Amazon suite installer")
      default: break
      }
    default: break
    }
    return switch app.source.supportState {
    case .local:
      NSLocalizedString(
        "LocalBuildDescription",
        value:
          "This development build has no configured update feed. Check releases from this fork or build it locally.",
        comment: "Local development build")
    case .none:
      NSLocalizedString("NoSupportDescription", comment: "Description for apps without support")
    case .limited:
      NSLocalizedString(
        "LimitedSupportDescription", comment: "Description for apps with limited support")
    case .full:
      NSLocalizedString("FullSupportDescription", comment: "Description for apps with full support")
    }
  }
}

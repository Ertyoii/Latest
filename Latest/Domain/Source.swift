//
//  Source.swift
//  Latest
//
//  Created by Max Langer on 14.03.22.
//  Copyright © 2022 Max Langer. All rights reserved.
//

extension App {

  /// The source of update information.
  enum Source: String, Equatable, Sendable {
    /// No known source had information about this app. It is unsupported by the update checker.
    case none

    /// The Sparkle Updater is the update source.
    case sparkle

    /// The Mac App Store is the update source.
    case appStore

    /// Homebrew is the update source.
    case homebrew

    /// A vendor-signed standalone application download installed within Latest.
    case directDownload

    /// A specific installation managed by Homebrew.
    case managedCask

    /// The vendor downloads releases that Latest can activate once they are ready.
    case vendorDownload

    /// The running vendor app has already staged this update.
    case restart

    /// The vendor launcher can activate a signed payload without quitting an app.
    case launch

    /// A signed third-party installation package, installed with the user's approval.
    case vendorPackage

    /// Latest can verify and open an installer that requires vendor interaction.
    case guidedInstaller

    /// A development build without a configured distribution channel.
    case localBuild

    /// A vendor feed whose installer must be opened outside Latest.
    case vendor

  }
}

// MARK: - Support State

extension App.Source {
  /// Possible states for whether a source is supported by the app.
  // Referenced by supportState and presentation; the analyzer misses contextual cases.
  // swiftlint:disable:next unused_declaration
  enum SupportState: Sendable {
    /// Latest can perform updates for this installation, possibly with prerequisites.
    case full

    /// There is some update information available, but it may be incomplete. In-app updates do not work.
    case limited

    case local

    /// The source is unknown and no update information is available.
    case none
  }

  /// Whether the source is supported by the app.
  var supportState: SupportState {
    switch self {
    case .none:
      return .none
    case .sparkle, .appStore, .directDownload, .managedCask, .vendorDownload, .restart, .launch,
      .vendorPackage:
      return .full
    case .localBuild:
      return .local
    case .homebrew, .vendor, .guidedInstaller:
      return .limited
    }
  }
}

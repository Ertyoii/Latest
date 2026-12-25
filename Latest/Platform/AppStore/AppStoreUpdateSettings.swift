//
//  AppStoreUpdateSettings.swift
//  Latest
//
//  Created by Max Langer on 03.10.19.
//  Copyright © 2019 Max Langer. All rights reserved.
//

import Foundation

/// Collection of settings around app store updates
enum AppStoreUpdateSettings: String {
  static let updatesPage = URL(string: "macappstore://apps.apple.com/updates")!

  /// Send updates to the App Store instead of using Latest's installer.
  case alwaysPerformManualUpdates = "AlwaysPerformManualUpdates"

  /// Only applies to an individual update explicitly sent to the App Store.
  case pressUpdateInAppStore = "PressUpdateInAppStore"

  enum Installer: Sendable {
    case latest
    case appStore
    case assistedAppStore
  }

  static func installer(in defaults: UserDefaults = .standard) -> Installer {
    guard defaults.bool(forKey: alwaysPerformManualUpdates.rawValue) else { return .latest }
    guard #available(macOS 27.3, *), defaults.bool(forKey: pressUpdateInAppStore.rawValue)
    else { return .appStore }
    return .assistedAppStore
  }
}

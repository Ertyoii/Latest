import Foundation

/// Casks whose release consists of one signed app. Never interpret installer
/// scripts or turn catalog text into a command line.
enum StandaloneCask: String, Sendable {
  case blender, notion, tldraw
  case blenderLTS = "blender@lts"

  var vendor: VendorApplication {
    switch self {
    case .blender, .blenderLTS: .blender
    case .notion: .notion
    case .tldraw: .tldraw
    }
  }

  var appName: String {
    switch self {
    case .blender, .blenderLTS: "Blender.app"
    case .notion: "Notion.app"
    case .tldraw: "tldraw office.app"
    }
  }

  static func blenderTrack(_ number: String?) -> String? {
    guard let fields = VendorApplication.numericVersion(number) else { return nil }
    let series = "\(fields[0]).\(fields[1])"
    return ["2.83", "2.93", "3.3", "3.6", "4.2", "4.5", "5.2"].contains(series) ? series : nil
  }

  func supports(_ app: App.Bundle) -> Bool {
    guard app.bundleIdentifier == vendor.rawValue, app.fileURL.lastPathComponent == appName,
      let version = app.version.versionNumber, VendorApplication.numericVersion(version) != nil,
      app.fileURL.standardizedFileURL.path == app.fileURL.resolvingSymlinksInPath().path
    else { return false }

    if vendor == .notion,
      CFPreferencesAppValueIsForced("NotionNoAutoUpdates" as CFString, vendor.rawValue as CFString),
      CFPreferencesCopyAppValue("NotionNoAutoUpdates" as CFString, vendor.rawValue as CFString)
        as? Bool == true
    {
      return false
    }
    if vendor == .blender {
      let lts = Self.blenderTrack(version)
      guard (lts != nil) == (self == .blenderLTS) else { return false }
      let resources = app.fileURL.appending(path: "Contents/Resources")
      let series = version.split(separator: ".").prefix(2).joined(separator: ".")
      for folder in ["portable", "\(series)/config"] {
        if FileManager.default.fileExists(atPath: resources.appending(path: folder).path) {
          return false
        }
      }
    }
    return true
  }

  func acceptsURL(_ url: URL) -> Bool {
    guard url.isHTTPSWithoutCredentials, url.port == nil else { return false }
    switch self {
    case .blender, .blenderLTS:
      return url.host() == "download.blender.org" && url.path.hasPrefix("/release/Blender")
    case .notion:
      return url.host() == "desktop-release.notion-static.com" && url.path.hasPrefix("/Notion-")
    case .tldraw:
      return url.host() == "github.com"
        && url.path.hasPrefix("/tldraw/tldraw-office/releases/download/")
    }
  }

  func acceptsRelease(_ release: AppDownloadRelease, replacing app: App.Bundle) -> Bool {
    guard supports(app), release.sha256 != nil, release.appPath == appName,
      VendorApplication.numericVersion(release.version.versionNumber) != nil,
      release.version.buildNumber == nil
    else { return false }
    if self == .blenderLTS {
      return Self.blenderTrack(app.version.versionNumber)
        == Self.blenderTrack(release.version.versionNumber)
    }
    return true
  }

  enum Ownership: Equatable, Sendable {
    case standalone
    case managed(prefix: URL, version: String)
    case uncertain
  }

  /// A global receipt alone may belong to another copy. Cross-check its version
  /// directory and link to this exact installation, without executing brew on scans.
  func ownership(
    of app: App.Bundle,
    prefixes: [URL] = [URL(filePath: "/opt/homebrew"), URL(filePath: "/usr/local")]
  ) -> Ownership {
    struct Receipt: Decodable {
      struct Source: Decodable {
        let tap: String
        let version: String
      }
      let source: Source
    }
    var owner: Ownership = .standalone
    for prefix in prefixes {
      let root = prefix.appending(path: "Caskroom/\(rawValue)")
      guard FileManager.default.fileExists(atPath: root.path) else { continue }
      let receipt = root.appending(path: ".metadata/INSTALL_RECEIPT.json")
      guard let data = BoundedFile.read(receipt, maximumSize: 256 * 1024),
        let source = try? JSONDecoder().decode(Receipt.self, from: data).source,
        source.tap == "homebrew/cask", VendorApplication.numericVersion(source.version) != nil
      else { return .uncertain }
      let link = root.appending(path: "\(source.version)/\(appName)")
      guard (try? link.resourceValues(forKeys: [.isSymbolicLinkKey]).isSymbolicLink) == true
      else { return .uncertain }
      guard link.resolvingSymlinksInPath().path == app.fileURL.standardizedFileURL.path else {
        continue
      }
      guard owner == .standalone,
        FileManager.default.isExecutableFile(atPath: prefix.appending(path: "bin/brew").path),
        source.version == app.version.versionNumber
      else { return .uncertain }
      owner = .managed(prefix: prefix, version: source.version)
    }
    return owner
  }
}

/// Delegate only an existing, positively identified Homebrew installation.
/// There is no second, direct replacement if brew fails.
final class ManagedCaskUpdateOperation: DownloadUpdateOperation, @unchecked Sendable {
  let cask: StandaloneCask
  let prefix: URL

  init(app: App.Bundle, cask: StandaloneCask, prefix: URL, number: String) {
    self.cask = cask
    self.prefix = prefix
    super.init(app: app, offer: (.managedCask, number))
  }

  override func performUpdate() async throws {
    let release = try await AppDownloadSource.homebrew(cask.rawValue).release()
    guard cask.acceptsRelease(release, replacing: app),
      release.version.versionNumber == offer?.version,
      app.version.comparisonForUpdate(to: release.version) == .older,
      cask.vendor.validates(app.fileURL)
    else { throw AppDownloadError.versionMismatch }

    try await withApplicationClosed { [self] in
      guard case .managed(let owner, _) = cask.ownership(of: app), prefix == owner,
        let current = BundleCollector.collectBundle(at: app.fileURL),
        current.matchesMetadata(of: app), cask.supports(current)
      else { throw AppDownloadError.versionMismatch }
      try requireClosed()
      try beginCommit()
      progressState = .installing
      _ = try await InstallerCommand.run(
        prefix.appending(path: "bin/brew").path,
        [
          "upgrade", "--cask", "--require-sha", "--greedy-auto-updates",
          "homebrew/cask/\(cask.rawValue)",
        ],
        cancellable: false, timeout: .seconds(1800),
        environment: [
          "HOME": FileManager.default.homeDirectoryForCurrentUser.path,
          "PATH": "\(prefix.path)/bin:/usr/bin:/bin:/usr/sbin:/sbin",
          "LANG": "en_US.UTF-8", "HOMEBREW_NO_ANALYTICS": "1", "HOMEBREW_NO_AUTO_UPDATE": "1",
          "HOMEBREW_NO_INSTALL_CLEANUP": "1", "HOMEBREW_NO_ENV_HINTS": "1",
        ])
      guard let installed = BundleCollector.collectBundle(at: app.fileURL),
        cask.supports(installed), cask.vendor.validates(app.fileURL),
        case .managed(let newOwner, _) = cask.ownership(of: installed), prefix == newOwner,
        [.samePrecedence, .newer].contains(
          installed.version.comparisonForUpdate(to: release.version))
      else { throw AppDownloadError.versionMismatch }
    }
  }
}

import AppKit
import Foundation

/// Interactive installers own their settings, authorization and service changes.
/// Never run a cask's script, or pass silent-install flags to the vendor.
enum GuidedInstaller: String, Sendable {
  case expressVPN = "expressvpn"
  case logi = "logi-options+"
  case magician = "samsung-magician"

  var product: VendorApplication {
    switch self {
    case .logi: .logi
    case .expressVPN: .expressVPN
    case .magician: .magician
    }
  }

  var appName: String {
    switch self {
    case .logi: "logioptionsplus.app"
    case .expressVPN: "ExpressVPN.app"
    case .magician: "SamsungMagician.app"
    }
  }

  private var bundledInstaller: (name: String, signer: VendorApplication)? {
    switch self {
    case .logi: ("logioptionsplus_installer.app", .logiInstaller)
    case .expressVPN: ("ExpressVPN Installer.app", .expressVPN)
    case .magician: nil
    }
  }

  /// Samsung's installer publishes a link into this user's Application Support.
  /// The system Installer owns it. Never replace or retarget the link.
  private func installedURL(_ app: App.Bundle) -> URL? {
    guard app.bundleIdentifier == product.rawValue,
      app.fileURL.standardizedFileURL.path == "/Applications/" + appName
    else { return nil }
    let resolved = app.fileURL.resolvingSymlinksInPath()
    if self == .magician {
      let target = URL.applicationSupportDirectory.appending(
        path: "Samsung/Samsung Magician/" + appName)
      return resolved.path == target.path ? resolved : nil
    }
    return resolved.path == app.fileURL.standardizedFileURL.path ? resolved : nil
  }

  func validatesInstalledApp(_ app: App.Bundle) -> Bool {
    guard let url = installedURL(app) else { return false }
    return product.validates(url)
  }

  func supports(_ app: App.Bundle, release: String) -> Bool {
    let parts = self == .logi ? 3 : 4
    return installedURL(app) != nil
      && VendorApplication.numericVersion(app.version.versionNumber, parts: parts) != nil
      && VendorApplication.numericVersion(release, parts: parts) != nil
  }

  func action(number: String) -> App.Update.Action {
    .external(
      label: NSLocalizedString("OfficialInstaller", value: "Installer", comment: "Vendor installer")
    ) { app in
      UpdateQueue.shared.addOperation(
        GuidedInstallerOperation(app: app, provider: self, number: number))
    }
  }

  func downloadRecord(data: Data, number: String) throws -> (url: URL, hash: String?) {
    let record = try AppDownloadRelease.record(data)
    guard record["token"] as? String == rawValue, record["version"] as? String == number,
      VendorApplication.numericVersion(number, parts: self == .logi ? 3 : 4) != nil,
      let hash = record["sha256"] as? String
    else { throw AppDownloadError.invalidMetadata }
    let address: String
    switch self {
    case .expressVPN:
      address =
        "https://www.expressvpn.works/clients/mac/expressvpn-macos-universal-\(number)_release.zip"
      guard SHA256Hex.isValid(hash) else { throw AppDownloadError.invalidMetadata }
    case .logi:
      address =
        "https://download01.logi.com/web/ftp/pub/techsupport/optionsplus/logioptionsplus_installer.zip"
      guard hash == "no_check" || SHA256Hex.isValid(hash) else {
        throw AppDownloadError.invalidMetadata
      }
    case .magician:
      let filename = "Samsung_Magician_Installer_Official_\(number).pkg"
      guard SHA256Hex.isValid(hash), let artifacts = record["artifacts"] as? [[String: Any]],
        artifacts.filter({ $0["installer"] != nil }).count == 1,
        artifacts.compactMap({ $0["installer"] as? [[String: String]] }) == [
          [["manual": filename]]
        ],
        !artifacts.contains(where: { $0["app"] != nil || $0["pkg"] != nil })
      else { throw AppDownloadError.invalidMetadata }
      address =
        "https://download.semiconductor.samsung.com/resources/software-resources/" + filename
    }
    guard record["url"] as? String == address, let url = URL(string: address) else {
      throw AppDownloadError.invalidMetadata
    }
    return (url, hash == "no_check" ? nil : hash.lowercased())
  }

  static func logiReleaseMatches(_ data: Data, number: String) -> Bool {
    struct Feed: Decodable {
      let appId: String
      let platform: String
      let channel: String
      let version: String
    }
    guard let feed = try? JSONDecoder().decode(Feed.self, from: data) else { return false }
    return feed.appId == "optionsplus5" && feed.platform == "osx" && feed.channel == "public"
      && feed.version == number
  }

  func release(number: String) async throws -> (url: URL, hash: String?) {
    func metadata(_ string: String) async throws -> Data {
      let request = URLRequest(
        url: URL(string: string)!, cachePolicy: .reloadIgnoringLocalCacheData, timeoutInterval: 30)
      return try await AppDownloadSource.metadata(for: request, maximumSize: 2 * 1024 * 1024)
    }
    if self == .logi {
      let feed = try await metadata(
        "https://updates.optionsplus.logitechg.com/pipeline/v2/update/optionsplus5/osx/public/update.json"
      )
      guard Self.logiReleaseMatches(feed, number: number) else {
        throw AppDownloadError.versionMismatch
      }
    }
    let data = try await metadata("https://formulae.brew.sh/api/cask/\(rawValue).json")
    return try downloadRecord(data: data, number: number)
  }

  func prepare(archive: URL, work: URL, number: String, hash: String?) async throws -> URL {
    if let hash { try AppDownloadUpdateOperation.verifyChecksum(of: archive, expected: hash) }
    guard let installer = bundledInstaller else {
      guard self == .magician, hash != nil else { throw AppDownloadError.invalidMetadata }
      try MagicianInstaller.validate(package: archive, work: work, expected: number)
      return archive
    }
    let extracted = work.appending(path: "contents")
    try FileManager.default.createDirectory(at: extracted, withIntermediateDirectories: false)
    try await AppDownloadUpdateOperation.extractZIP(at: archive, to: extracted)
    let url = extracted.appending(path: installer.name)
    guard installer.signer.validates(url) else {
      throw AppDownloadError.identityMismatch
    }
    try AppDownloadUpdateOperation.validateCompatibility(of: url)
    // The Logi bootstrapper has a separate version from the software it installs.
    if self == .expressVPN {
      guard let candidate = BundleCollector.collectBundle(at: url),
        candidate.version.versionNumber == number
      else { throw AppDownloadError.versionMismatch }
    }
    let result = try await InstallerCommand.run(
      "/usr/sbin/spctl",
      [
        "--assess", "--type", "execute", "--ignore-cache", "-vv", url.path,
      ])
    guard result.split(whereSeparator: \.isNewline).contains("source=Notarized Developer ID")
    else { throw AppDownloadError.identityMismatch }
    return url
  }

  func revalidate(_ url: URL, hash: String?) throws {
    if let installer = bundledInstaller {
      guard url.lastPathComponent == installer.name, installer.signer.validates(url) else {
        throw AppDownloadError.identityMismatch
      }
    } else {
      guard self == .magician, let hash,
        url.resolvingSymlinksInPath().path == url.standardizedFileURL.path
      else { throw AppDownloadError.invalidMetadata }
      try AppDownloadUpdateOperation.verifyChecksum(of: url, expected: hash)
    }
  }
}

final class GuidedInstallerOperation: DownloadUpdateOperation, @unchecked Sendable {
  let provider: GuidedInstaller
  let number: String

  init(app: App.Bundle, provider: GuidedInstaller, number: String) {
    self.provider = provider
    self.number = number
    super.init(app: app, offer: (.guidedInstaller, number))
  }

  override func performUpdate() async throws {
    let target = Version(versionNumber: number, buildNumber: nil)
    guard provider.supports(app, release: number),
      app.version.comparisonForUpdate(to: target) == .older,
      provider.validatesInstalledApp(app)
    else { throw AppDownloadError.identityMismatch }
    let release = try await provider.release(number: number)
    let manager = FileManager.default
    let work = manager.temporaryDirectory.appending(path: "LatestInstaller-" + UUID().uuidString)
    try manager.createDirectory(
      at: work, withIntermediateDirectories: false, attributes: [.posixPermissions: 0o700])
    var handedOff = false
    defer { if !handedOff { try? manager.removeItem(at: work) } }
    let archive = try await download(from: release.url, into: work, maximumSize: 512 * 1024 * 1024)
    progressState = .extracting(progress: nil)
    let candidate = try await provider.prepare(
      archive: archive, work: work, number: number, hash: release.hash)
    try await confirm()
    try Task.checkCancellation()
    try provider.revalidate(candidate, hash: release.hash)
    guard let current = BundleCollector.collectBundle(at: app.fileURL),
      current.matchesMetadata(of: app), provider.validatesInstalledApp(current)
    else { throw AppDownloadError.versionMismatch }
    try beginCommit()
    progressState = .installing
    let session = try await launch(candidate, work: work)
    handedOff = true
    // An installer can leave before its helper finishes. Check the actual app
    // for a short grace period, and never report a launch as an installation.
    var closedChecks = 0
    for _ in 0..<600 {
      if let installed = BundleCollector.collectBundle(at: app.fileURL),
        provider.supports(installed, release: number),
        [.samePrecedence, .newer].contains(installed.version.comparisonForUpdate(to: target)),
        provider.validatesInstalledApp(installed)
      {
        return
      }
      if session.isTerminated { closedChecks += 1 }
      if closedChecks >= 15 { break }
      try await Task.sleep(for: .seconds(1))
    }
    throw VendorPackageError.installation
  }

  @MainActor private func confirm() throws {
    try Task.checkCancellation()
    let alert = NSAlert()
    alert.messageText = String.localizedStringWithFormat(
      NSLocalizedString(
        "OpenVendorInstallerPrompt", value: "Open the official %@ installer?",
        comment: "Vendor update"), app.name)
    alert.informativeText =
      switch provider {
      case .expressVPN:
        NSLocalizedString(
          "VPNInstallWarning",
          value:
            "Updating can interrupt your VPN connection. Follow the installer’s instructions to finish.",
          comment: "Vendor update")
      case .logi:
        NSLocalizedString(
          "LogiInstallWarning",
          value:
            "Updating can interrupt connected devices. Review the options in Logitech’s installer to finish.",
          comment: "Vendor update")
      case .magician:
        NSLocalizedString(
          "MagicianInstallWarning",
          value:
            "Finish drive operations first. Samsung’s installer may replace storage drivers, remove older Samsung SSD software and require a Mac restart. This updates the Mac software only.",
          comment: "Vendor update")
      }
    alert.addButton(
      withTitle: NSLocalizedString(
        "OpenVendorInstaller", value: "Open Installer", comment: "Vendor update"))
    alert.addButton(
      withTitle: NSLocalizedString("CancelVendorUpdate", value: "Cancel", comment: "Vendor update"))
    guard alert.runModal() == .alertFirstButtonReturn else { throw CancellationError() }
  }

  @MainActor private func launch(_ url: URL, work: URL) async throws -> NSRunningApplication {
    let configuration = NSWorkspace.OpenConfiguration()
    // ExpressVPN uses the same bundle identifier for the installer and client.
    configuration.createsNewApplicationInstance = true
    let running: NSRunningApplication
    if provider == .magician {
      running = try await NSWorkspace.shared.open(
        [url], withApplicationAt: URL(filePath: "/System/Library/CoreServices/Installer.app"),
        configuration: configuration)
    } else {
      running = try await NSWorkspace.shared.openApplication(
        at: url, configuration: configuration)
    }
    Task { @MainActor in
      while !running.isTerminated { try? await Task.sleep(for: .seconds(2)) }
      await Task.detached(priority: .utility) { try? FileManager.default.removeItem(at: work) }
        .value
    }
    return running
  }
}

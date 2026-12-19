import AppKit
import Foundation

extension App {
  /// Recovery always uses a known vendor page. A failed verification must
  /// never open a downloaded file or start an installer a second time.
  var vendorUpdatePage: URL? {
    guard updateAvailable, let product = VendorApplication(rawValue: bundleIdentifier) else {
      return nil
    }
    switch (source, product) {
    case (.vendorPackage, _):
      return VendorPackage(rawValue: bundleIdentifier)?.fallbackPage
    case (.guidedInstaller, .expressVPN):
      return URL(
        string: "https://www.expressvpn.com/support/knowledge-hub/download-update-expressvpn-app/")
    case (.guidedInstaller, .logi):
      return URL(string: "https://www.logitech.com/en-us/software/logi-options-plus.html")
    case (.guidedInstaller, .magician):
      return URL(string: "https://semiconductor.samsung.com/consumer-storage/support/tools/")
    case (.launch, .discord), (.restart, .discord):
      return URL(string: "https://discord.com/download")
    case (.restart, .obsidian), (.directDownload, .obsidian):
      return URL(string: "https://obsidian.md/download")
    case (.directDownload, .blender), (.managedCask, .blender):
      return URL(string: "https://www.blender.org/download/")
    case (.directDownload, .notion), (.managedCask, .notion):
      return URL(string: "https://www.notion.com/desktop")
    case (.directDownload, .tldraw), (.managedCask, .tldraw):
      return URL(string: "https://office.tldraw.com/docs/install")
    default: return nil
    }
  }
}

struct VendorPackageRelease: Sendable {
  let url: URL
  let sha256: String?

  init(
    data: Data, product: VendorPackage, number: String,
    platform: String = AppDownloadRelease.platform
  ) throws {
    let record = try AppDownloadRelease.record(data, platform: platform)
    guard VendorApplication.numericVersion(number, parts: 4) != nil,
      record["token"] as? String == product.token, record["version"] as? String == number,
      let artifacts = record["artifacts"] as? [[String: Any]],
      artifacts.filter({ $0["pkg"] != nil }).count == 1,
      artifacts.compactMap({ $0["pkg"] as? [String] }) == [[product.packageName(for: number)]],
      !artifacts.contains(where: { $0["app"] != nil || $0["installer"] != nil }),
      let hash = record["sha256"] as? String
    else { throw AppDownloadError.invalidMetadata }
    let address: String
    switch product {
    case .acrobat: throw AppDownloadError.invalidMetadata
    case .zoom:
      let architecture = platform.hasPrefix("arm64_") ? "arm64/" : ""
      address = "https://cdn.zoom.us/prod/\(number)/\(architecture)zoomusInstallerFull.pkg"
      guard SHA256Hex.isValid(hash) else { throw AppDownloadError.invalidMetadata }
      sha256 = hash.lowercased()
    case .garmin:
      address = "https://download.garmin.com/omt/express/GarminExpress.dmg"
      guard hash == "no_check" || SHA256Hex.isValid(hash) else {
        throw AppDownloadError.invalidMetadata
      }
      sha256 = hash == "no_check" ? nil : hash.lowercased()
    }
    guard record["url"] as? String == address, let url = URL(string: address) else {
      throw AppDownloadError.invalidMetadata
    }
    self.url = url
  }

  init(acrobatVersion number: String) throws {
    guard AcrobatPatch.versionFields(number) != nil else { throw AppDownloadError.invalidMetadata }
    let digits = number.replacingOccurrences(of: ".", with: "")
    let filename = AcrobatPatch.basename(number) + ".dmg"
    guard
      let url = URL(
        string:
          "https://ardownload3.adobe.com/pub/adobe/acrobat/mac/AcrobatDC/\(digits)/\(filename)")
    else {
      throw AppDownloadError.invalidMetadata
    }
    self.url = url
    sha256 = nil
  }

  static func fetch(product: VendorPackage, number: String) async throws -> Self {
    if product == .acrobat {
      let url = URL(string: AcrobatPatch.base + "/" + AcrobatPatch.feedPath)!
      let request = URLRequest(
        url: url, cachePolicy: .reloadIgnoringLocalCacheData, timeoutInterval: 20)
      let data = try await AppDownloadSource.metadata(for: request, maximumSize: 256)
      guard
        String(decoding: data, as: UTF8.self).trimmingCharacters(in: .whitespacesAndNewlines)
          == number
      else { throw VendorPackageError.version }
      return try Self(acrobatVersion: number)
    }
    let url = URL(string: "https://formulae.brew.sh/api/cask/\(product.token).json")!
    let request = URLRequest(
      url: url, cachePolicy: .reloadIgnoringLocalCacheData, timeoutInterval: 30)
    let data = try await AppDownloadSource.metadata(for: request, maximumSize: 2 * 1024 * 1024)
    return try Self(data: data, product: product, number: number)
  }
}

extension VendorPackage {
  var token: String {
    switch self {
    case .zoom: "zoom"
    case .garmin: "garmin-express"
    case .acrobat: "adobe-acrobat-pro"
    }
  }

  func packageName(for number: String) -> String {
    switch self {
    case .zoom: "zoomusInstallerFull.pkg"
    case .garmin: "Install Garmin Express.pkg"
    case .acrobat: AcrobatPatch.basename(number) + ".pkg"
    }
  }

  var fallbackPage: URL {
    switch self {
    case .zoom: URL(string: "https://zoom.us/download")!
    case .garmin: URL(string: "https://www.garmin.com/express/")!
    case .acrobat:
      URL(string: "https://www.adobe.com/devnet-docs/acrobatetk/tools/ReleaseNotesDC/")!
    }
  }

  /// Garmin's installer removes discontinued companion apps. Do not initiate
  /// that migration from Latest. Leave managed installations with their owners.
  func canInstall(_ app: App.Bundle) -> Bool {
    guard app.bundleIdentifier == rawValue, app.fileURL.standardizedFileURL.path == appURL.path,
      let number = installedVersion(verifySignature: false), number == app.version.versionNumber
    else { return false }
    for prefix in ["/opt/homebrew", "/usr/local"] {
      if FileManager.default.fileExists(
        atPath: "\(prefix)/Caskroom/\(token)/.metadata/INSTALL_RECEIPT.json")
      {
        return false
      }
    }
    switch self {
    case .acrobat:
      return NSWorkspace.shared.urlsForApplications(withBundleIdentifier: rawValue)
        .allSatisfy { $0.standardizedFileURL.path == appURL.path }
    case .zoom:
      return !FileManager.default.fileExists(
        atPath: URL.homeDirectory.appending(path: "Applications/zoom.us.app").path)
    case .garmin:
      let legacy = ["com.garmin.LifetimeMapUpdate", "com.garmin.antagent", "com.garmin.expressfit"]
      return legacy.allSatisfy {
        NSWorkspace.shared.urlsForApplications(withBundleIdentifier: $0).isEmpty
      }
    }
  }

  func action(version: String) -> App.Update.Action {
    .individual { app in
      UpdateQueue.shared.addOperation(
        VendorPackageUpdateOperation(app: app, product: self, number: version))
    }
  }
}

/// The user approves an individual vendor update. Receipt handling and vendor
/// package verification are intentionally separate, even in the XPC helper.
final class VendorPackageUpdateOperation: DownloadUpdateOperation, @unchecked Sendable {
  let product: VendorPackage
  let number: String

  init(app: App.Bundle, product: VendorPackage, number: String) {
    self.product = product
    self.number = number
    super.init(app: app, offer: (.vendorPackage, number))
  }

  override func performUpdate() async throws {
    guard product.canInstall(app), let original = app.version.versionNumber,
      product.isUpgrade(from: original, to: number),
      product.installedVersion(verifySignature: true) == original
    else { throw VendorPackageError.unavailable }
    let release = try await VendorPackageRelease.fetch(product: product, number: number)
    try await prepareHelper()
    let manager = FileManager.default
    let work = manager.temporaryDirectory.appending(path: "LatestPackage-" + UUID().uuidString)
    try manager.createDirectory(
      at: work, withIntermediateDirectories: false, attributes: [.posixPermissions: 0o700])
    defer { try? manager.removeItem(at: work) }
    let archive = try await download(
      from: release.url, into: work, maximumSize: VendorPackage.maximumBytes)
    if let hash = release.sha256 {
      try AppDownloadUpdateOperation.verifyChecksum(of: archive, expected: hash)
    }
    progressState = .extracting(progress: nil)
    let url: URL
    switch product {
    case .zoom:
      url = archive
    case .garmin, .acrobat:
      url = work.appending(path: "update.pkg")
      let mount = work.appending(path: "image")
      try manager.createDirectory(at: mount, withIntermediateDirectories: false)
      try await AppDownloadUpdateOperation.stageItem(
        from: archive, path: product.packageName(for: number), extracted: mount, to: url)
    }
    try Task.checkCancellation()
    let package = try FileHandle(forReadingFrom: url)
    defer { try? package.close() }
    let digest = try VendorPackage.digest(package)
    try product.verifyPackage(at: url, expected: number, workingDirectory: work)
    try Task.checkCancellation()
    let approved = try await confirmInstallation()
    try Task.checkCancellation()
    guard product.canInstall(app),
      product.installedVersion(verifySignature: true) == original
    else { throw VendorPackageError.version }
    try await withVendorClosed(approved: approved) { [self] in
      guard product.canInstall(app),
        product.installedVersion(verifySignature: true) == original,
        Self.runningApplications(product).isEmpty
      else { throw VendorPackageError.unavailable }
      try beginCommit()
      progressState = .installing
      let installed = try await InstallHelper.installVendorPackage(
        package, product: product, from: original, to: number, digest: digest)
      guard installed.path == product.appURL.path,
        product.installedVersion(verifySignature: true) == number
      else { throw VendorPackageError.installation }
    }
  }

  private func prepareHelper() async throws {
    do { try await InstallHelper.prepareForUpdates() } catch {
      try Task.checkCancellation()
      let issue = error as? InstallHelperError ?? .unavailable(error.localizedDescription)
      await MainActor.run { [product, number, app] in
        UpdateInstallHelperAlert.shared.prepare(
          fallbackURL: product.fallbackPage, error: issue, vendor: true
        ) {
          product.action(version: number).perform(with: app, isBulkUpdate: false)
        }
      }
      throw CancellationError()
    }
  }

  private static func runningApplications(_ product: VendorPackage) -> [NSRunningApplication] {
    var ids = [product.rawValue]
    if product == .garmin { ids.append(VendorPackage.garminService) }
    return ids.flatMap { NSRunningApplication.runningApplications(withBundleIdentifier: $0) }
      .filter { !$0.isTerminated }
  }

  private func processes(_ running: [NSRunningApplication]) throws -> Set<VendorProcess> {
    let service = app.fileURL.appending(path: VendorPackage.garminServicePath)
    return try Set(
      running.map { process in
        let target = process.bundleIdentifier == product.rawValue ? app.fileURL : service
        guard let value = VendorProcess.snapshot(of: process), value.url.path == target.path else {
          throw VendorPackageError.unavailable
        }
        return value
      })
  }

  @MainActor
  private func confirmInstallation() throws -> Set<VendorProcess> {
    try Task.checkCancellation()
    let approved = try processes(Self.runningApplications(product))
    let alert = NSAlert()
    alert.messageText = String.localizedStringWithFormat(
      NSLocalizedString("VendorInstallPrompt", value: "Install %@ %@?", comment: "Vendor update"),
      app.name, number)
    let warning =
      switch product {
      case .zoom:
        NSLocalizedString(
          "ZoomInstallWarning", value: "Finish any meetings or screen sharing first.",
          comment: "Vendor update")
      case .garmin:
        NSLocalizedString(
          "GarminInstallWarning",
          value:
            "Finish device syncs and disconnect your Garmin device first. Garmin Express Service will also quit.",
          comment: "Vendor update")
      case .acrobat:
        NSLocalizedString(
          "AcrobatInstallWarning",
          value:
            "Save open documents and close Acrobat tools first. This patch updates the unified DC installation and its services.",
          comment: "Vendor update")
      }
    alert.informativeText = String.localizedStringWithFormat(
      NSLocalizedString(
        "VendorInstallWarning",
        value:
          "%@ The vendor’s installer can replace background services and reopen the app. Latest can’t undo these changes.",
        comment: "Vendor update"), warning)
    alert.addButton(
      withTitle: NSLocalizedString(
        "InstallVendorUpdate", value: "Install Update", comment: "Vendor update"))
    alert.addButton(
      withTitle: NSLocalizedString("CancelVendorUpdate", value: "Cancel", comment: "Vendor update"))
    guard alert.runModal() == .alertFirstButtonReturn else { throw CancellationError() }
    return approved
  }

  @MainActor
  private func withVendorClosed(
    approved: Set<VendorProcess>, _ install: @Sendable () async throws -> Void
  ) async throws {
    let running = Self.runningApplications(product)
    // The modal runs a nested event loop. A new meeting, sync or document
    // may have started in a different process since the user was asked.
    guard try processes(running).isSubset(of: approved) else {
      throw VendorPackageError.sessionChanged
    }
    func reopen() {
      guard running.contains(where: { $0.bundleIdentifier == product.rawValue && $0.isTerminated }),
        VendorProcess.isClosed(product.vendor)
      else { return }
      MacApplicationWorkspace.shared.openApplication(at: app.fileURL)
    }
    do {
      try await ApplicationQuitLifecycle.run(
        terminate: { running.forEach { $0.terminate() } },
        isTerminated: { running.allSatisfy(\.isTerminated) },
        reopen: {}, install: install)
      reopen()
    } catch {
      // A disconnected helper may still be installing. Only restore the old
      // app when no package was committed and its signature still verifies.
      if !hasBegunCommit, !running.isEmpty,
        await Task.detached(
          priority: .utility,
          operation: { [product, app] in
            product.installedVersion(verifySignature: true) == app.version.versionNumber
          }
        ).value
      {
        reopen()
      }
      throw error
    }
  }
}

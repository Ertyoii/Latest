import AppKit
import Foundation

struct VendorProcess: Hashable, Sendable {
  let pid: pid_t
  let url: URL
  let launched: Date

  static func isClosed(_ vendor: VendorApplication) -> Bool {
    NSRunningApplication.runningApplications(withBundleIdentifier: vendor.rawValue).allSatisfy(
      \.isTerminated)
  }

  static func current(_ vendor: VendorApplication) -> Self? {
    let running = NSRunningApplication.runningApplications(withBundleIdentifier: vendor.rawValue)
      .filter { !$0.isTerminated }
    guard running.count == 1, let process = running.first else { return nil }
    return snapshot(of: process)
  }

  static func snapshot(of process: NSRunningApplication) -> Self? {
    guard let url = process.bundleURL, let date = process.launchDate,
      process.processIdentifier > 0
    else { return nil }
    return Self(pid: process.processIdentifier, url: url.standardizedFileURL, launched: date)
  }
}

/// A restart can only activate a payload that the vendor has already staged.
/// Always reopen the original launcher. Never change the vendor's update database.
struct StagedAppUpdate: Sendable {
  let vendor: VendorApplication
  let number: String
  let process: VendorProcess?
  var source: App.Source { process == nil ? .launch : .restart }
  let payload: URL
  let signature: FileSystemItemSignature

  static func supportsDiscord(_ app: App.Bundle) -> Bool {
    app.bundleIdentifier == VendorApplication.discord.rawValue
      && app.fileURL.lastPathComponent == "Discord.app"
      && VendorApplication.numericVersion(app.version.versionNumber) != nil
      && stableLauncher(app.fileURL)
  }

  static func available(
    for app: App.Bundle, vendor: VendorApplication, version: Version,
    support: URL = .applicationSupportDirectory,
    running: (VendorApplication) -> VendorProcess? = VendorProcess.current,
    closed: (VendorApplication) -> Bool = VendorProcess.isClosed
  ) -> Self? {
    guard app.bundleIdentifier == vendor.rawValue,
      let number = version.versionNumber, VendorApplication.numericVersion(number) != nil,
      app.version.comparisonForUpdate(to: version) == .older
    else { return nil }
    let process = running(vendor)
    let payload: URL
    let marker: URL
    switch vendor {
    case .discord:
      guard supportsDiscord(app), let current = app.version.versionNumber else { return nil }
      if let process {
        guard process.url.path == discordHost(current, in: support).path,
          matchesDiscordHost(at: process.url, number: current)
        else { return nil }
      } else if !closed(vendor) {
        return nil
      }
      payload = discordHost(number, in: support)
      guard matchesDiscordHost(at: payload, number: number) else { return nil }
      marker = payload.appending(path: "Contents/MacOS/Discord")
    case .obsidian:
      guard let process, process.url.path == app.fileURL.standardizedFileURL.path else {
        return nil
      }
      let directory = support.appending(path: "obsidian", directoryHint: .isDirectory)
      payload = directory.appending(path: "obsidian-\(number).asar")
      guard InstalledAppVersion.asarVersion(at: payload) == number,
        let loaded = ObsidianRuntime.loaded(
          since: process.launched, directory: directory, app: app.fileURL),
        loaded != payload.path
      else { return nil }
      marker = payload
    default: return nil
    }
    guard payload.resolvingSymlinksInPath().path == payload.standardizedFileURL.path,
      let signature = FileSystemItemSignature(url: marker), signature.isRegularFile
    else { return nil }
    return Self(
      vendor: vendor, number: number, process: process, payload: payload, signature: signature)
  }

  private static func discordHost(_ number: String, in support: URL) -> URL {
    support.appending(path: "discord/app-\(number)/Discord.app", directoryHint: .isDirectory)
      .standardizedFileURL
  }

  private static func stableLauncher(_ app: URL) -> Bool {
    let url = app.appending(path: "Contents/Resources/launcher.conf")
    guard let data = BoundedFile.read(url, maximumSize: 4096) else { return false }
    let channels = String(decoding: data, as: UTF8.self).split(whereSeparator: \.isNewline)
      .filter { $0.trimmingCharacters(in: .whitespaces).hasPrefix("channel") }
    return channels.count == 1
      && channels.first?.trimmingCharacters(in: .whitespaces) == #"channel = "stable""#
  }

  static func matchesDiscordHost(at url: URL, number: String) -> Bool {
    struct Build: Decodable {
      let version: String
      let releaseChannel: String
    }
    let executable = url.appending(path: "Contents/MacOS/Discord")
    guard let info = Bundle.infoDictionary(forAppAt: url),
      info["CFBundleIdentifier"] as? String == VendorApplication.discord.rawValue,
      info["CFBundleShortVersionString"] as? String == number,
      info["CFBundleExecutable"] as? String == "Discord",
      FileSystemItemSignature(url: executable)?.isRegularFile == true,
      FileManager.default.isExecutableFile(atPath: executable.path),
      let data = BoundedFile.read(
        url.appending(path: "Contents/Resources/build_info.json"), maximumSize: 16384),
      let build = try? JSONDecoder().decode(Build.self, from: data)
    else { return false }
    return build.version == number && build.releaseChannel == "stable"
  }

  func verifyBeforeRestart(_ app: App.Bundle) throws {
    let version = Version(versionNumber: number, buildNumber: nil)
    guard let fresh = Self.available(for: app, vendor: vendor, version: version),
      fresh.process == process, fresh.payload == payload, fresh.signature == signature,
      vendor.validates(app.fileURL)
    else { throw RestartError.changed }
    if vendor == .discord {
      guard process.map({ vendor.validates($0.url) }) ?? true, vendor.validates(payload) else {
        throw AppDownloadError.identityMismatch
      }
    }
  }

  func activated(by newProcess: VendorProcess, app: URL) -> Bool {
    if let process {
      guard newProcess.launched > process.launched, newProcess.pid != process.pid else {
        return false
      }
    }
    switch vendor {
    case .discord:
      return newProcess.url.path == payload.path
        && Self.matchesDiscordHost(at: newProcess.url, number: number)
        && vendor.validates(newProcess.url)
    case .obsidian:
      return newProcess.url.path == app.standardizedFileURL.path
        && ObsidianRuntime.loaded(
          since: newProcess.launched, directory: payload.deletingLastPathComponent(), app: app)
          == payload.path
        && FileSystemItemSignature(url: payload) == signature
        && InstalledAppVersion.asarVersion(at: payload) == number && vendor.validates(app)
    default: return false
    }
  }

  var action: App.Update.Action {
    .individual { app in
      UpdateQueue.shared.addOperation(RestartUpdateOperation(app: app, update: self))
    }
  }
}

private enum RestartError: LocalizedError {
  case changed, notActivated
  var errorDescription: String? {
    switch self {
    case .changed:
      NSLocalizedString(
        "StagedUpdateChanged",
        value: "The running app or its downloaded update changed. Check for updates again.",
        comment: "Vendor update")
    case .notActivated:
      NSLocalizedString(
        "StagedUpdateNotActivated",
        value:
          "Latest could not confirm the new version after launch. Check the app’s updater, then refresh Latest.",
        comment: "Vendor update")
    }
  }
}

final class RestartUpdateOperation: DownloadUpdateOperation, @unchecked Sendable {
  private let update: StagedAppUpdate

  init(app: App.Bundle, update: StagedAppUpdate) {
    self.update = update
    super.init(app: app, offer: (update.source, update.number))
  }

  override func performUpdate() async throws {
    try update.verifyBeforeRestart(app)
    if update.process != nil {
      try await confirmRestart()
      try update.verifyBeforeRestart(app)
    }
    let requested = Date()
    try await restart()
    for _ in 0..<120 {
      if let current = VendorProcess.current(update.vendor),
        current.launched >= requested.addingTimeInterval(-1),
        update.activated(by: current, app: app.fileURL),
        VendorProcess.current(update.vendor) == current
      {
        return
      }
      try await Task.sleep(for: .milliseconds(250))
    }
    throw RestartError.notActivated
  }

  @MainActor private func confirmRestart() throws {
    try Task.checkCancellation()
    let alert = NSAlert()
    alert.messageText = String.localizedStringWithFormat(
      NSLocalizedString(
        "RestartVendorPrompt", value: "Restart %@ to update to %@?", comment: "Vendor update"),
      app.name, update.number)
    alert.informativeText =
      update.vendor == .discord
      ? NSLocalizedString(
        "DiscordCallWarning",
        value:
          "Restarting will disconnect calls and screen sharing. Latest will check which version opens.",
        comment: "Vendor update")
      : NSLocalizedString(
        "ObsidianRestartWarning",
        value: "Save your work first. Latest will restart Obsidian and check which version loads.",
        comment: "Vendor update")
    alert.addButton(
      withTitle: NSLocalizedString("RestartAction", value: "Restart", comment: "Vendor update"))
    alert.addButton(
      withTitle: NSLocalizedString("CancelVendorUpdate", value: "Cancel", comment: "Vendor update"))
    guard alert.runModal() == .alertFirstButtonReturn else { throw CancellationError() }
  }

  @MainActor private func restart() async throws {
    guard let process = update.process else {
      guard VendorProcess.isClosed(update.vendor) else { throw RestartError.changed }
      try beginCommit()
      progressState = .installing
      MacApplicationWorkspace.shared.openApplication(at: app.fileURL)
      return
    }
    guard VendorProcess.current(update.vendor) == process,
      let running = NSRunningApplication(processIdentifier: process.pid),
      running.bundleIdentifier == update.vendor.rawValue,
      running.bundleURL?.standardizedFileURL.path == process.url.path
    else { throw RestartError.changed }
    try beginCommit()
    progressState = .installing
    try await ApplicationQuitLifecycle.run(
      terminate: { running.terminate() },
      isTerminated: { running.isTerminated },
      reopen: {
        if VendorProcess.isClosed(update.vendor) {
          MacApplicationWorkspace.shared.openApplication(at: app.fileURL)
        }
      }, install: {})
  }
}

import CryptoKit
import Darwin
import Foundation

/// The privileged API accepts only these product identities. All paths, package
/// references and installer arguments are derived from this table in the helper.
enum VendorPackage: String, Sendable, CaseIterable {
  case zoom = "us.zoom.xos"
  case garmin = "com.garmin.renu.client"
  case acrobat = "com.adobe.Acrobat.Pro"

  static let maximumBytes = 2 * 1024 * 1024 * 1024
  static let garminService = "com.garmin.renu.service"
  static let garminServicePath = "Contents/Library/LoginItems/Garmin Express Service.app"

  var vendor: VendorApplication {
    switch self {
    case .zoom: .zoom
    case .garmin: .garmin
    case .acrobat: .acrobat
    }
  }

  var appURL: URL {
    let path =
      switch self {
      case .zoom: "/Applications/zoom.us.app"
      case .garmin: "/Applications/Garmin Express.app"
      case .acrobat: "/Applications/Adobe Acrobat DC/Adobe Acrobat.app"
      }
    return URL(filePath: path, directoryHint: .isDirectory)
  }

  struct SingleComponent {
    let packageID: String
    let component: String
    let location: String
  }

  var singleComponent: SingleComponent? {
    switch self {
    case .zoom:
      SingleComponent(
        packageID: "us.zoom.pkg.videomeeting", component: "zoomus.pkg", location: "/Applications")
    case .garmin:
      SingleComponent(packageID: rawValue, component: "temp.pkg", location: appURL.path)
    case .acrobat:
      nil
    }
  }

  func versionFields(_ number: String?) -> [Int]? {
    if self == .acrobat { return AcrobatPatch.versionFields(number) }
    return VendorApplication.numericVersion(number, parts: 4)
  }

  func version(from info: [String: Any]) -> String? {
    let key = self == .zoom ? "CFBundleVersion" : "CFBundleShortVersionString"
    guard info["CFBundleIdentifier"] as? String == rawValue, let number = info[key] as? String,
      versionFields(number) != nil
    else { return nil }
    if self == .acrobat, !AcrobatPatch.supports(info: info, app: appURL) { return nil }
    if self == .zoom, let managed = info["ZITPackage"], (managed as? NSNumber)?.boolValue != false {
      return nil
    }
    return number
  }

  /// Read the plist directly both before and after installer. Bundle caches,
  /// package receipts (Garmin reports 0) and marketing versions are unsuitable.
  func installedVersion(verifySignature: Bool) -> String? {
    let manager = FileManager.default
    if self == .zoom {
      let policies = [
        "/Library/Managed Preferences/us.zoom.config.plist",
        "/Library/Managed Preferences/us.zoom.xos.plist",
        "/Library/Preferences/us.zoom.config.plist",
        "/Applications/.zoomusUpdateUseOnly/ZoomInstallerIT.pkg",
      ]
      guard !policies.contains(where: manager.fileExists(atPath:)) else { return nil }
    }
    let file = appURL.appending(path: "Contents/Info.plist")
    guard file.resolvingSymlinksInPath().path == file.path,
      let size = try? file.resourceValues(forKeys: [.fileSizeKey]).fileSize,
      size <= 2 * 1024 * 1024,
      let data = try? Data(contentsOf: file),
      let info = try? PropertyListSerialization.propertyList(from: data, format: nil)
        as? [String: Any],
      let number = version(from: info), !verifySignature || vendor.validates(appURL)
    else { return nil }
    return number
  }

  func isUpgrade(from installed: String?, to expected: String) -> Bool {
    guard let current = versionFields(installed), let target = versionFields(expected) else {
      return false
    }
    return current.lexicographicallyPrecedes(target)
  }

  /// Copying and assessing a large package can outlast a concurrent vendor
  /// update. Require the exact consented version immediately before installation.
  func applyUpgrade(
    from original: String, to target: String, readSignedVersion: () -> String?,
    install: () throws -> Void
  ) throws {
    guard isUpgrade(from: original, to: target), readSignedVersion() == original else {
      throw VendorPackageError.version
    }
    try install()
    guard readSignedVersion() == target else { throw VendorPackageError.installation }
  }

  /// Bind the helper's private copy to the exact bytes checked by Latest.
  /// pread ignores a shared descriptor's seek position, including changes
  /// while an XPC transfer is in progress. Never stream from a device or FIFO.
  static func digest(_ source: FileHandle, copyingTo output: FileHandle? = nil) throws -> Data {
    let descriptor = source.fileDescriptor
    var status = stat()
    guard fstat(descriptor, &status) == 0, status.st_mode & S_IFMT == S_IFREG,
      (1...Int64(maximumBytes)).contains(status.st_size)
    else { throw VendorPackageError.product }
    var hash = SHA256()
    var position: Int64 = 0
    var chunk = Data(count: 1024 * 1024)
    while position < status.st_size {
      let length = min(chunk.count, Int(status.st_size - position))
      let count = chunk.withUnsafeMutableBytes {
        pread(descriptor, $0.baseAddress, length, position)
      }
      if count < 0 && errno == EINTR { continue }
      guard count > 0 else { throw VendorPackageError.product }
      hash.update(data: chunk.prefix(count))
      try output?.write(contentsOf: chunk.prefix(count))
      position += Int64(count)
    }
    return Data(hash.finalize())
  }

  /// Assess the private copy, then expand only packages whose notarized
  /// Developer ID Installer leaf belongs to the approved vendor.
  func verifyPackage(at url: URL, expected: String, workingDirectory: URL) throws {
    guard versionFields(expected) != nil else {
      throw VendorPackageError.version
    }
    let components = singleComponent.map { Set([$0.component]) } ?? AcrobatPatch.components
    let records = try Self.inspect(
      at: url, workingDirectory: workingDirectory, signedBy: vendor, components: components)
    if let layout = singleComponent, let info = records.packages[layout.component] {
      try verifyMetadata(distribution: records.distribution, info: info, expected: expected)
    } else {
      guard self == .acrobat else { throw VendorPackageError.product }
      try AcrobatPatch.verify(
        distribution: records.distribution, packages: records.packages, expected: expected)
    }
  }

  /// The app can also inspect packages that require the macOS Installer UI.
  /// Only a VendorPackage can cross the helper's installation boundary.
  static func inspect(
    at url: URL, workingDirectory: URL, signedBy vendor: VendorApplication, components: Set<String>
  ) throws -> (distribution: Data, packages: [String: Data]) {
    guard url.isFileURL, url.resolvingSymlinksInPath().path == url.standardizedFileURL.path,
      try url.resourceValues(forKeys: [.isRegularFileKey]).isRegularFile == true
    else { throw VendorPackageError.product }
    let assessment = try Self.run(
      "/usr/sbin/spctl", ["--assess", "--type", "install", "--ignore-cache", "-vv", url.path])
    let signature = try Self.run("/usr/sbin/pkgutil", ["--check-signature", url.path])
    guard acceptsSigner(vendor, assessment: assessment, signature: signature) else {
      throw VendorPackageError.signature
    }
    let expanded = workingDirectory.appending(path: UUID().uuidString)
    defer { try? FileManager.default.removeItem(at: expanded) }
    _ = try Self.run("/usr/sbin/pkgutil", ["--expand", url.path, expanded.path])
    let packages = try FileManager.default.contentsOfDirectory(atPath: expanded.path)
      .filter { $0.hasSuffix(".pkg") }
    guard Set(packages) == components else { throw VendorPackageError.product }
    func metadata(_ path: String) throws -> Data {
      let file = expanded.appending(path: path)
      let fields = try file.resourceValues(forKeys: [.fileSizeKey, .isRegularFileKey])
      guard file.resolvingSymlinksInPath().path == file.standardizedFileURL.path,
        fields.isRegularFile == true, let size = fields.fileSize,
        (1...1024 * 1024).contains(size)
      else { throw VendorPackageError.product }
      return try Data(contentsOf: file)
    }
    let records = try Dictionary(
      uniqueKeysWithValues: packages.map { ($0, try metadata("\($0)/PackageInfo")) })
    return (try metadata("Distribution"), records)
  }

  static func acceptsSigner(_ vendor: VendorApplication, assessment: String, signature: String)
    -> Bool
  {
    let chain = signature.split(whereSeparator: \.isNewline).map {
      $0.trimmingCharacters(in: .whitespaces)
    }
    guard let index = chain.firstIndex(of: "Certificate Chain:"), index + 1 < chain.count else {
      return false
    }
    let leaf = chain[index + 1]
    let lines = assessment.split(whereSeparator: \.isNewline)
    return leaf.hasPrefix("1. Developer ID Installer: ") && leaf.hasSuffix(" (\(vendor.team))")
      && lines.contains("source=Notarized Developer ID")
      && lines.contains { $0 == "origin=" + leaf.dropFirst(3) }
  }

  static func root(_ data: Data) throws -> XMLElement {
    guard data.count <= 1024 * 1024, let text = String(data: data, encoding: .utf8),
      !text.contains("<!DOCTYPE"), !text.contains("<!ENTITY"),
      let element = try XMLDocument(data: data, options: [.nodeLoadExternalEntitiesNever])
        .rootElement()
    else { throw VendorPackageError.product }
    return element
  }

  func verifyMetadata(distribution: Data, info: Data, expected: String) throws {
    guard let layout = singleComponent else { throw VendorPackageError.product }
    let spec = try Self.root(distribution)
    let pkg = try Self.root(info)
    let version = self == .zoom ? expected : "0"
    guard VendorApplication.numericVersion(expected, parts: 4) != nil,
      spec.name == "installer-gui-script", pkg.name == "pkg-info",
      pkg.attribute(forName: "identifier")?.stringValue == layout.packageID,
      pkg.attribute(forName: "install-location")?.stringValue == layout.location,
      pkg.attribute(forName: "relocatable")?.stringValue == "false",
      pkg.attribute(forName: "version")?.stringValue == version
    else { throw VendorPackageError.product }
    let references = try spec.nodes(forXPath: ".//pkg-ref").compactMap { $0 as? XMLElement }
    guard references.allSatisfy({ $0.attribute(forName: "id")?.stringValue == layout.packageID })
    else {
      throw VendorPackageError.product
    }
    let sources = references.filter {
      !($0.stringValue ?? "").trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
    }
    guard sources.count == 1, let source = sources.first,
      source.stringValue == "#\(layout.component)",
      source.attribute(forName: "version")?.stringValue == version
    else { throw VendorPackageError.product }

    if self == .zoom {
      guard
        spec.elements(forName: "product").first?.attribute(forName: "version")?.stringValue
          == expected
      else {
        throw VendorPackageError.version
      }
    } else {
      // Garmin's signed product references the service at the same release
      // as the client. Reject a stale image or a disagreement between manifests.
      for (document, path) in [
        (spec, Self.garminServicePath), (pkg, "./" + Self.garminServicePath),
      ] {
        let services = try document.nodes(
          forXPath: ".//bundle[@id='\(Self.garminService)'][@path]"
        ).compactMap { $0 as? XMLElement }
        guard services.count == 1, let service = services.first,
          service.attribute(forName: "path")?.stringValue == path,
          service.attribute(forName: "CFBundleShortVersionString")?.stringValue == expected
        else { throw VendorPackageError.version }
      }
    }
  }

  private static func run(_ executable: String, _ arguments: [String]) throws -> String {
    let process = Process()
    process.executableURL = URL(filePath: executable)
    process.arguments = arguments
    process.environment = ["PATH": "/usr/bin:/bin:/usr/sbin:/sbin", "LANG": "C", "LC_ALL": "C"]
    process.standardInput = FileHandle.nullDevice
    let pipe = Pipe()
    process.standardOutput = pipe
    process.standardError = pipe
    try process.run()
    let output = pipe.fileHandleForReading.readDataToEndOfFile()
    process.waitUntilExit()
    guard process.terminationStatus == 0, output.count < 256 * 1024 else {
      throw VendorPackageError.signature
    }
    return String(decoding: output, as: UTF8.self)
  }
}

enum VendorPackageError: LocalizedError {
  case signature, product, version, installation, unavailable, sessionChanged

  var errorDescription: String? {
    switch self {
    case .sessionChanged:
      NSLocalizedString(
        "VendorSessionChanged", value: "The app started again. Finish your work before retrying.",
        comment: "Vendor update")
    case .signature:
      NSLocalizedString(
        "VendorPackageSignatureError",
        value: "macOS could not verify the vendor’s notarized installer.", comment: "Vendor update")
    case .product:
      NSLocalizedString(
        "VendorPackageProductError",
        value: "The package does not match the expected product or installation location.",
        comment: "Vendor update")
    case .version:
      NSLocalizedString(
        "VendorPackageVersionError",
        value: "The installed or downloaded version has changed. Check for updates again.",
        comment: "Vendor update")
    case .installation:
      NSLocalizedString(
        "VendorPackageInstallationError",
        value:
          "Latest could not confirm the installed version and signature. Check the vendor’s installer before retrying.",
        comment: "Vendor update")
    case .unavailable:
      NSLocalizedString(
        "VendorPackageUnavailable", value: "Use the app’s own updater for this installation.",
        comment: "Vendor update")
    }
  }
}

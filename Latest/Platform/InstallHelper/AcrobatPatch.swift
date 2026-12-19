import Foundation

/// The unified DC installer chooses a task set for the installed SCA level.
/// Its three components and their receipts differ from ordinary app packages.
enum AcrobatPatch {
  static let registration = URL(
    filePath:
      "/Library/Application Support/Adobe/ARMDC/Registered Products/com.adobe.acrobat.dc.plist")
  static let variant = URL(
    filePath:
      "/Library/Application Support/Adobe/Acrobat/DC/SupportFiles/Preferences/com.adobe.acrobat.scainstaller.plist"
  )
  static let base = "https://armmf.adobe.com"
  static let feedPath = "arm-manifests/mac/AcrobatDC/acrobatSCA/current_version.txt"
  static let components: Set<String> = [
    "payload.pkg", "acropython3.pkg", "AcroSCAServicesUpdater.pkg",
  ]

  static func versionFields(_ number: String?) -> [Int]? {
    guard let number, let fields = VendorApplication.numericVersion(number),
      number.split(separator: ".").map(\.count) == [2, 3, 5], fields[0] >= 24
    else { return nil }
    return fields
  }

  static func basename(_ number: String) -> String {
    "AcrobatSCADCUpd" + number.replacingOccurrences(of: ".", with: "")
  }

  static func supports(info: [String: Any], app: URL) -> Bool {
    // Respect administrative policy and installation overrides. The vendor's
    // own updater remains available when a machine has a custom rollout.
    let excluded = [
      "/Library/Preferences/com.adobe.Acrobat.Pro.plist",
      "/Library/Managed Preferences/com.adobe.Acrobat.Pro.plist",
      "/Library/Application Support/Adobe/Acrobat/11.0/com.adobe.Acrobat.InstallerOverrides",
      "/Library/Application Support/Adobe/Acrobat/11.0/com.adobe.Acrobat.InstallerOverrides.plist",
    ]
    guard !excluded.contains(where: FileManager.default.fileExists(atPath:)),
      let product = plist(registration), let config = plist(variant)
    else { return false }
    return matches(info: info, app: app, registration: product, variant: config)
  }

  static func matches(
    info: [String: Any], app: URL, registration: [String: Any], variant: [String: Any]
  ) -> Bool {
    guard info["CFBundleIdentifier"] as? String == VendorApplication.acrobat.rawValue,
      info["AcroSCA"] as? Bool == true, info["TrackName"] as? String == "DC",
      registration["ProductRoot"] as? String == app.path,
      let feed = registration["VersionFileURL"] as? [String: String],
      feed["httpsURLBase"] == base, feed["URL"] == feedPath,
      variant["bIsSingleClientApp"] as? Bool == true,
      let level = variant["SCAPackageLevel"] as? Int, (1...4).contains(level)
    else { return false }
    return true
  }

  private static func plist(_ url: URL) -> [String: Any]? {
    guard url.resolvingSymlinksInPath().path == url.path,
      let values = try? url.resourceValues(forKeys: [.fileSizeKey, .isRegularFileKey]),
      values.isRegularFile == true, let size = values.fileSize, size <= 128 * 1024,
      let data = try? Data(contentsOf: url)
    else { return nil }
    return try? PropertyListSerialization.propertyList(from: data, format: nil) as? [String: Any]
  }

  static func verify(distribution: Data, packages: [String: Data], expected: String) throws {
    guard versionFields(expected) != nil, Set(packages.keys) == components else {
      throw VendorPackageError.product
    }
    let spec = try VendorPackage.root(distribution)
    let suffix = expected.replacingOccurrences(of: ".", with: "")
    let reference = "com.adobe.acrobat.AcrobatUpd" + suffix
    let identifier = "com.adobe.acrobat." + basename(expected)
    let service = "com.adobe.AcroSCAServicesUpdater"
    let refs = try spec.nodes(forXPath: ".//pkg-ref").compactMap { $0 as? XMLElement }
    guard spec.name == "installer-gui-script",
      Set(refs.compactMap { $0.attribute(forName: "id")?.stringValue }) == [
        reference, reference + ".acropython3", service,
      ],
      refs.count == 9
    else { throw VendorPackageError.product }

    func verifyComponent(
      _ name: String, id: String, ref: String, location: String?, version: String
    ) throws {
      guard let data = packages[name] else { throw VendorPackageError.product }
      let info = try VendorPackage.root(data)
      let entries = refs.filter { $0.attribute(forName: "id")?.stringValue == ref }
      guard info.name == "pkg-info",
        info.attribute(forName: "identifier")?.stringValue == id,
        info.attribute(forName: "version")?.stringValue == version,
        info.attribute(forName: "install-location")?.stringValue == location,
        info.attribute(forName: "relocatable")?.stringValue == "false",
        entries.count == 3, entries.contains(where: { $0.stringValue == "#" + name }),
        entries.contains(where: {
          $0.stringValue == name
            && ($0.attribute(forName: "version")?.stringValue == expected || ref == service)
        }),
        entries.contains(where: {
          ($0.stringValue ?? "").trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
            && (ref == service || $0.attribute(forName: "packageIdentifier")?.stringValue == id)
        })
      else { throw VendorPackageError.product }
    }
    try verifyComponent(
      "payload.pkg", id: identifier, ref: reference, location: "/tmp/com.adobe.acrobat.updater",
      version: expected)
    try verifyComponent(
      "acropython3.pkg", id: identifier + ".acropython3", ref: reference + ".acropython3",
      location: "/tmp", version: expected)
    try verifyComponent(
      "AcroSCAServicesUpdater.pkg", id: service, ref: service, location: nil, version: "0")
  }
}

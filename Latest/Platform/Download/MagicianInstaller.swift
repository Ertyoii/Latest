import Foundation

/// Samsung's signed distribution also contains drivers and interactive scripts.
/// Inspect it here. It is never an eligible privileged-helper product.
enum MagicianInstaller {
  private static let components = [
    "SamsungMagicianSW.pkg": ("com.samsung.magician.softwarepkg", "/Applications"),
    "SamsungMagicianSVC.pkg": ("com.samsung.magician.svc", "/Library/LaunchAgents"),
    "SamsungPortableSSDDriverTUniversal.pkg":
      ("com.samsung.magicianpssduniversal.driverpkg", "/Library/Extensions"),
    "SamsungPortableSSDDriverXUniversal.pkg":
      ("com.samsung.magicianpssduniversal.driverXpkg", "/Library/Extensions"),
  ]

  static func validate(package: URL, work: URL, expected: String) throws {
    let records = try VendorPackage.inspect(
      at: package, workingDirectory: work, signedBy: .magician, components: Set(components.keys))
    try verify(distribution: records.distribution, packages: records.packages, expected: expected)
  }

  static func verify(distribution: Data, packages: [String: Data], expected: String) throws {
    let spec = try VendorPackage.root(distribution)
    let refs = try spec.nodes(forXPath: ".//pkg-ref").compactMap { $0 as? XMLElement }
    guard VendorApplication.numericVersion(expected, parts: 4) != nil,
      spec.name == "installer-gui-script", refs.count == 2 * components.count,
      Set(packages.keys) == Set(components.keys),
      let options = spec.elements(forName: "options").first,
      options.attribute(forName: "rootVolumeOnly")?.stringValue == "true",
      let architectures = options.attribute(forName: "hostArchitectures")?.stringValue,
      architectures.split(separator: ",").contains(
        Substring(AppDownloadSource.hostArchitectureName))
    else { throw VendorPackageError.product }
    for (name, (id, location)) in components {
      guard let data = packages[name] else { throw VendorPackageError.product }
      let info = try VendorPackage.root(data)
      let items = refs.filter { $0.attribute(forName: "id")?.stringValue == id }
      guard info.name == "pkg-info", info.attribute(forName: "identifier")?.stringValue == id,
        info.attribute(forName: "install-location")?.stringValue == location,
        info.attribute(forName: "relocatable")?.stringValue == "false",
        info.attribute(forName: "followSymLinks")?.stringValue == "false",
        let version = info.attribute(forName: "version")?.stringValue,
        items.count == 2, items.contains(where: { ($0.stringValue ?? "").isEmpty }),
        items.contains(where: {
          $0.stringValue == "#" + name && $0.attribute(forName: "version")?.stringValue == version
        })
      else { throw VendorPackageError.product }
      if location == "/Library/Extensions" {
        guard VendorApplication.numericVersion(version) != nil else {
          throw VendorPackageError.version
        }
        continue
      }
      guard version == expected else { throw VendorPackageError.version }
      if name == "SamsungMagicianSW.pkg" {
        let bundles = try info.nodes(
          forXPath: "./bundle-version/bundle[@path='./SamsungMagician.app']")
        guard bundles.count == 1, let main = bundles.first as? XMLElement,
          main.attribute(forName: "CFBundleIdentifier")?.stringValue
            == VendorApplication.magician.rawValue,
          main.attribute(forName: "CFBundleShortVersionString")?.stringValue == expected
        else { throw VendorPackageError.version }
      }
    }
  }
}

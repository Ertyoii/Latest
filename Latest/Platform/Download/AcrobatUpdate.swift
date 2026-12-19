import Foundation

/// ARMDC registers the installed product and channel. Match known endpoints
/// literally. Never use an arbitrary URL read from a preferences file.
enum AcrobatUpdate {
  static func endpoint(for bundle: App.Bundle, registration: URL = AcrobatPatch.registration)
    -> URL?
  {
    struct Product: Decodable {
      struct Feed: Decodable {
        let httpsURLBase: String
        let URL: String
      }
      let ProductRoot: String
      let VersionFileURL: Feed
    }
    guard bundle.bundleIdentifier == VendorApplication.acrobat.rawValue,
      Bundle.infoDictionary(forAppAt: bundle.fileURL)?["TrackName"] as? String == "DC",
      let data = BoundedFile.read(registration, maximumSize: 128 * 1024),
      let product = try? PropertyListDecoder().decode(Product.self, from: data),
      product.ProductRoot == bundle.fileURL.standardizedFileURL.path,
      product.VersionFileURL.httpsURLBase == AcrobatPatch.base
    else { return nil }
    let path = product.VersionFileURL.URL
    guard
      path == AcrobatPatch.feedPath
        || path == "arm-manifests/mac/AcrobatDC/acrobat/current_version.txt"
    else { return nil }
    return URL(string: "\(AcrobatPatch.base)/\(path)")
  }

  static func update(for bundle: App.Bundle, data: Data) throws -> App.Update {
    let number = String(decoding: data, as: UTF8.self).trimmingCharacters(
      in: .whitespacesAndNewlines)
    guard VendorApplication.numericVersion(number) != nil else {
      throw AppDownloadError.invalidMetadata
    }
    let version = Version(versionNumber: number, buildNumber: nil)
    let patch = VendorPackage.acrobat
    let eligible = AcrobatPatch.versionFields(number) != nil && patch.canInstall(bundle)
    return App.Update(
      app: bundle, remoteVersion: version,
      minimumOSVersion: nil, source: eligible ? .vendorPackage : .vendor, date: nil,
      releaseNotes: ReleaseNotesSourceCatalog.releaseNotes(for: bundle, remoteVersion: version),
      updateAction: eligible ? patch.action(version: number) : .openApplication(named: bundle.name))
  }

  static func check(_ bundle: App.Bundle) async throws -> App.Update {
    guard let url = endpoint(for: bundle) else { throw LatestError.updateInfoUnavailable }
    let request = URLRequest(
      url: url, cachePolicy: .reloadIgnoringLocalCacheData, timeoutInterval: 20)
    let data = try await AppDownloadSource.metadata(for: request, maximumSize: 256)
    try Task.checkCancellation()
    return try update(for: bundle, data: data)
  }
}

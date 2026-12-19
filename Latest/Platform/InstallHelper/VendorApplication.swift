import Foundation
import Security

/// Identifiers and signing requirements shared by the app and the installer.
/// Only constants from this table are interpolated into a code requirement.
enum VendorApplication: String, Sendable {
  case blender = "org.blenderfoundation.blender"
  case notion = "notion.id"
  case tldraw = "com.tldraw.desktop"
  case discord = "com.hnc.Discord"
  case obsidian = "md.obsidian"
  case zoom = "us.zoom.xos"
  case garmin = "com.garmin.renu.client"
  case acrobat = "com.adobe.Acrobat.Pro"
  case logi = "com.logi.optionsplus"
  case logiInstaller = "com.logi.optionsplus.installer"
  case expressVPN = "com.express.vpn"
  case magician = "com.samsung.magician.8.0"

  var team: String {
    switch self {
    case .blender: "68UA947AUU"
    case .notion: "LBQJ96FQ8D"
    case .tldraw: "T4G22CLJ2K"
    case .discord: "53Q6R32WPB"
    case .obsidian: "6JSW4SJWN9"
    case .zoom: "BJ4HAAB9B3"
    case .garmin: "72ES32VZUA"
    case .acrobat: "JQ525L2MZD"
    case .logi, .logiInstaller: "QED4VVPZWA"
    case .expressVPN: "TC292Y5427"
    case .magician: "8S33FS7Q5Q"
    }
  }

  func validates(_ url: URL) -> Bool {
    let rule = """
      identifier "\(rawValue)" and anchor apple generic and \
      certificate 1[field.1.2.840.113635.100.6.2.6] exists and \
      certificate leaf[field.1.2.840.113635.100.6.1.13] exists and \
      certificate leaf[subject.OU] = "\(team)"
      """
    var code: SecStaticCode?
    var requirement: SecRequirement?
    // Zoom's installed bundle may contain Finder metadata rejected by strict
    // resource rules. Still verify all code, its Apple chain and publisher.
    let flags = SecCSFlags(
      rawValue: kSecCSCheckAllArchitectures | kSecCSCheckNestedCode
        | (self == .zoom ? 0 : kSecCSStrictValidate))
    guard url.isFileURL, url.standardizedFileURL.path == url.resolvingSymlinksInPath().path,
      SecRequirementCreateWithString(rule as CFString, [], &requirement) == errSecSuccess,
      let requirement,
      SecStaticCodeCreateWithPath(url as CFURL, [], &code) == errSecSuccess, let code
    else { return false }
    return SecStaticCodeCheckValidity(code, flags, requirement) == errSecSuccess
  }

  /// Numeric releases used in fixed download paths and signed package metadata.
  static func numericVersion(_ number: String?, parts: Int = 3) -> [Int]? {
    guard let number, number.utf8.count <= 64 else { return nil }
    let fields = number.split(separator: ".", omittingEmptySubsequences: false)
    guard fields.count == parts else { return nil }
    var result = [Int]()
    for field in fields {
      guard field.utf8.allSatisfy({ (48...57).contains($0) }), let value = Int(field) else {
        return nil
      }
      result.append(value)
    }
    return result
  }
}

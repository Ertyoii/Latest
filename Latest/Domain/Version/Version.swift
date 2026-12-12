//
//  Version.swift
//  Latest
//
//  Created by Max Langer on 01.11.17.
//  Copyright © 2017 Max Langer. All rights reserved.
//

import Foundation

/// An app's version and build identifiers. Identity compares the stored identifiers,
/// with all empty forms treated alike. Vendor-specific update precedence is separate.
struct Version: Hashable, Sendable {

  /// The version number itself
  let versionNumber: String?

  /// The build number itself
  let buildNumber: String?

  private let version: Field?
  private let build: Field?
  let isEmpty: Bool

  init(versionNumber: String?, buildNumber: String?) {
    self.versionNumber = versionNumber
    self.buildNumber = buildNumber
    version = versionNumber.map { Field($0, ignoringVersionPrefix: true) }
    // Only display versions ignore the leading v. Other matching fields can
    // share their parsed storage, even when they contain vendor qualifiers.
    if buildNumber == versionNumber, buildNumber?.utf8.first != UInt8(ascii: "v"),
      buildNumber?.utf8.first != UInt8(ascii: "V")
    {
      build = version
    } else {
      build = buildNumber.map { Field($0) }
    }
    isEmpty = version?.hasContent != true && build?.hasContent != true
  }

  // MARK: - Identity

  static func == (lhs: Version, rhs: Version) -> Bool {
    if lhs.isEmpty && rhs.isEmpty { return true }
    return lhs.versionNumber == rhs.versionNumber && lhs.buildNumber == rhs.buildNumber
  }

  // MARK: - Hashing

  func hash(into hasher: inout Hasher) {
    guard !isEmpty else {
      hasher.combine("Version.empty")
      return
    }

    hasher.combine(versionNumber)
    hasher.combine(buildNumber)
  }

  // MARK: - Update Precedence

  enum UpdateComparison: Sendable {
    case older, newer, samePrecedence, unavailable
  }

  /// Uses this value's build-number fallback rules. The comparison is directional;
  /// it does not define identity or a total order suitable for sorting.
  func comparisonForUpdate(to other: Version) -> UpdateComparison {
    if isEmpty && other.isEmpty { return .samePrecedence }
    if let build, let otherBuild = other.build, buildNumber != versionNumber {
      return build.compare(to: otherBuild)
    }
    guard let version, let otherVersion = other.version else { return .unavailable }
    return version.compare(to: otherVersion)
  }

  /// Keep an integer build inline. A compound field stores a single sequence
  /// of numbers, qualifiers and their original separators for sanitization.
  fileprivate enum Field: Sendable {
    case integer(Int)
    case compound([Part])

    init(_ value: String, ignoringVersionPrefix: Bool = false) {
      if let number = Int(value) {
        self = .integer(number)
      } else {
        self = .compound(value.versionParts(ignoringVersionPrefix: ignoringVersionPrefix))
      }
    }

    var hasContent: Bool {
      switch self {
      case .integer: true
      case .compound(let parts): parts.contains { !$0.isSeparator }
      }
    }

    var parts: [Part] {
      switch self {
      case .integer(let value): [.number(value)]
      case .compound(let parts): parts
      }
    }

    func compare(to other: Self) -> UpdateComparison {
      if case .integer(let lhs) = self, case .integer(let rhs) = other {
        return lhs == rhs ? .samePrecedence : (lhs < rhs ? .older : .newer)
      }
      return Self.compare(parts, other.parts)
    }

    private static func compare(_ lhs: [Part], _ rhs: [Part]) -> UpdateComparison {
      var i = 0
      var j = 0
      while i < lhs.count && j < rhs.count {
        switch (lhs[i], rhs[j]) {
        case (.separator, .separator): break
        // Hold the shorter field at its separator until the other side
        // finishes this component. Trailing zeroes have no precedence.
        case (.separator, let extra):
          if let order = extra.extraPrecedence(onLeft: false) { return order }
          j += 1
          continue
        case (let extra, .separator):
          if let order = extra.extraPrecedence(onLeft: true) { return order }
          i += 1
          continue
        case (.number(let left), .number(let right)):
          if left != right { return left < right ? .older : .newer }
        case (.text(let left), .text(let right)):
          switch left.compare(right) {
          case .orderedAscending: return .older
          case .orderedDescending: return .newer
          case .orderedSame: break
          }
        case (.text, .number): return .older
        case (.number, .text): return .newer
        }
        i += 1
        j += 1
      }
      for part in lhs[i...] {
        if let order = part.extraPrecedence(onLeft: true) { return order }
      }
      for part in rhs[j...] {
        if let order = part.extraPrecedence(onLeft: false) { return order }
      }
      return .samePrecedence
    }
  }

  fileprivate enum Part: Equatable, Sendable {
    case number(Int)
    case text(String)
    case separator(String)

    var isSeparator: Bool {
      if case .separator = self { return true }
      return false
    }

    var string: String {
      switch self {
      case .number(let value): String(value)
      case .text(let value), .separator(let value): value
      }
    }

    func extraPrecedence(onLeft: Bool) -> UpdateComparison? {
      switch self {
      case .number(0), .separator: nil
      case .number: onLeft ? .newer : .older
      case .text: onLeft ? .older : .newer
      }
    }
  }
}

extension Version: CustomDebugStringConvertible {
  var debugDescription: String {
    return "Version: \(versionNumber ?? "None"), Build: \(buildNumber ?? "None")"
  }
}

extension String {
  fileprivate func versionParts(ignoringVersionPrefix: Bool = false) -> [Version.Part] {
    if isContiguousUTF8,
      let parts = Self.asciiParts(utf8Span.span, ignoringVersionPrefix: ignoringVersionPrefix)
    {
      return parts
    }
    let input = normalizingSupplementaryDigits()
    let scanner = Scanner(string: input)
    // Appcasts often display "v1.2" while bundle metadata contains "1.2".
    // Ignore that numeric prefix for precedence, retaining the stored display.
    if ignoringVersionPrefix, input.first == "v" || input.first == "V",
      input.dropFirst().first?.isNumber == true
    {
      scanner.currentIndex = input.index(after: input.startIndex)
    }

    var parts = [Version.Part]()
    while !scanner.isAtEnd {
      if let number = scanner.scanInt() {
        parts.append(.number(number))
      } else if let separator = scanner.scanCharacters(from: .separators) {
        parts.append(.separator(separator))
      } else if let text = scanner.scanCharacters(from: .letters) {
        parts.append(.text(text))
      } else if let character = scanner.scanCharacter() {
        parts.append(.text(String(character)))
      } else {
        break
      }
    }
    return parts
  }

  /// Scanner recognizes BMP decimal digits but can fail to advance over
  /// supplementary ones. Normalize them only for comparison, including when
  /// mixed with ASCII digits in a single number.
  private func normalizingSupplementaryDigits() -> String {
    guard utf8.contains(where: { $0 >= 0xf0 }) else { return self }
    var result = ""
    result.reserveCapacity(utf8.count)
    for scalar in unicodeScalars {
      if scalar.value > 0xffff, scalar.properties.numericType == .decimal,
        let digit = scalar.properties.numericValue
      {
        result.unicodeScalars.append(Unicode.Scalar(UInt8(ascii: "0") + UInt8(digit)))
      } else {
        result.unicodeScalars.append(scalar)
      }
    }
    return result
  }

  /// Parse the common ASCII forms without constructing a Scanner. Signs,
  /// consecutive punctuation, overflow and Unicode keep Foundation's rules.
  private static func asciiParts(
    _ bytes: Span<UInt8>, ignoringVersionPrefix: Bool
  ) -> [Version.Part]? {
    func digit(_ byte: UInt8) -> Bool { (UInt8(ascii: "0")...UInt8(ascii: "9")).contains(byte) }
    func letter(_ byte: UInt8) -> Bool {
      (UInt8(ascii: "A")...UInt8(ascii: "Z")).contains(byte)
        || (UInt8(ascii: "a")...UInt8(ascii: "z")).contains(byte)
    }

    var parts = [Version.Part]()
    // A major.minor.patch version has five tokens.
    parts.reserveCapacity(Swift.min(5, bytes.count))
    var index = 0
    if ignoringVersionPrefix, bytes.count > 1,
      bytes[0] == UInt8(ascii: "v") || bytes[0] == UInt8(ascii: "V"), digit(bytes[1])
    {
      index = 1
    }
    while index < bytes.count {
      let byte = bytes[index]
      if digit(byte) {
        var number = 0
        repeat {
          let (scaled, overflow) = number.multipliedReportingOverflow(by: 10)
          let (value, additionOverflow) = scaled.addingReportingOverflow(
            Int(bytes[index] - UInt8(ascii: "0")))
          guard !overflow, !additionOverflow else { return nil }
          number = value
          index += 1
        } while index < bytes.count && digit(bytes[index])
        parts.append(.number(number))
      } else if letter(byte) {
        let start = index
        repeat { index += 1 } while index < bytes.count && letter(bytes[index])
        guard let text = try? UTF8Span(validating: bytes.extracting(start..<index)) else {
          return nil
        }
        parts.append(.text(String(copying: text)))
      } else if byte == UInt8(ascii: ".") || byte == UInt8(ascii: "-") {
        index += 1
        if index < bytes.count && !letter(bytes[index]) {
          guard byte == UInt8(ascii: "."), digit(bytes[index]) else { return nil }
        }
        parts.append(.separator(byte == UInt8(ascii: ".") ? "." : "-"))
      } else {
        return nil
      }
    }
    return parts
  }
}

extension CharacterSet {

  /// Contains all delimiters used by a version string
  fileprivate static let separators = CharacterSet.whitespacesAndNewlines.union(
    .punctuationCharacters)

  /// Contains any characters but separators and digits
  fileprivate static let letters = CharacterSet.separators.union(.decimalDigits).inverted

}

extension Version {
  /// Vendors sometimes append the local build to a remote display version.
  func sanitize(with appVersion: Version) -> Version {
    guard let version, let localBuild = appVersion.buildNumber, !localBuild.isEmpty else {
      return self
    }
    if localBuild == appVersion.versionNumber {
      // A four-component vendor version can add a revision to the app's
      // three-component display/build identifier.
      guard let split = version.splitBuild, split.prefix.count(where: \.isSeparator) == 2,
        let shortened = split.prefix.normalized, shortened == localBuild
      else { return self }
      return Version(versionNumber: shortened, buildNumber: buildNumber)
    }
    if versionNumber == localBuild { return Version(versionNumber: nil, buildNumber: localBuild) }
    guard buildNumber == nil, let split = version.splitBuild, split.build == localBuild else {
      return self
    }
    // A matching suffix alone would hide updates such as 1.2.4 (5) → 1.2.5.
    // The preceding components must match the whole installed display version.
    if !split.prefix.isEmpty, let installed = appVersion.version,
      !split.prefix.elementsEqual(installed.parts)
    {
      return self
    }
    return Version(versionNumber: split.prefix.normalized, buildNumber: localBuild)
  }
}

extension Version.Field {
  fileprivate var splitBuild: (prefix: ArraySlice<Version.Part>, build: String)? {
    let parts = self.parts
    guard parts.last?.isSeparator == false else { return nil }
    if let end = parts.lastIndex(where: \.isSeparator) {
      return (parts[..<end], parts[(end + 1)...].map(\.string).joined())
    }
    return ([], parts.map(\.string).joined())
  }
}

extension ArraySlice where Element == Version.Part {
  fileprivate var normalized: String? {
    let value = map(\.string).joined()
    return value.isEmpty ? nil : value
  }
}

extension OperatingSystemVersion {

  init(string: String) throws {
    let components = string.versionParts().compactMap { part -> Int? in
      guard case .number(let value) = part else { return nil }
      return value
    }
    guard !components.isEmpty else {
      throw OperatingSystemVersionError.parsingError(version: string)
    }

    let major = components[0]
    let minor = components.count > 1 ? components[1] : 0
    let patch = components.count > 2 ? components[2] : 0
    self.init(majorVersion: major, minorVersion: minor, patchVersion: patch)
  }

  enum OperatingSystemVersionError: Error {
    case parsingError(version: String)
  }

}

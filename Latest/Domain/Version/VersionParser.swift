//
//  VersionParser.swift
//  Latest
//
//  Created by Max Langer on 29.11.23.
//  Copyright © 2023 Max Langer. All rights reserved.
//

import Foundation

/// Vendor formats use literal ASCII delimiters. Work on UTF-8 slices so
/// punctuation next to a combining mark remains a separate delimiter.
enum VersionParser {
  private typealias Bytes = Substring.UTF8View

  static func parse(buildNumber value: String) -> String? {
    guard !value.isEmpty else { return nil }
    if isPlainNumber(value) { return value }
    let bytes = firstLine(value)
    // JetBrains product codes take priority over slashes and revisions.
    if bytes.dropFirst(2).first == UInt8(ascii: "-"),
      bytes.prefix(2).allSatisfy({ (UInt8(ascii: "A")...UInt8(ascii: "Z")).contains($0) })
    {
      return String(decoding: bytes.dropFirst(3), as: UTF8.self)
    }
    if let slash = bytes.lastIndex(of: UInt8(ascii: "/")) {
      return String(decoding: bytes[bytes.index(after: slash)...], as: UTF8.self)
    }
    if let revision = revision(in: bytes) {
      return String(decoding: revision.build, as: UTF8.self)
    }
    return bytes.endIndex == value.endIndex ? value : String(decoding: bytes, as: UTF8.self)
  }

  static func parse(versionNumber value: String) -> String? {
    guard !value.isEmpty else { return nil }
    if isPlainNumber(value) { return value }
    let bytes = firstLine(value)
    if bytes.starts(with: "Build ".utf8) {
      return String(decoding: bytes.dropFirst(6), as: UTF8.self)
    }
    if bytes.first == UInt8(ascii: "v") {
      return String(decoding: bytes.dropFirst(), as: UTF8.self)
    }
    // The first applicable rule wins, using its final occurrence.
    for marker in ["-HEAD-", "-stable", ".osx"] {
      if let start = lastMarker(marker, in: bytes) {
        return String(decoding: bytes[..<start], as: UTF8.self)
      }
    }
    if let revision = revision(in: bytes) {
      return String(decoding: revision.version, as: UTF8.self)
    }
    // Word suffixes must end the entire field, apart from a final line break.
    if bytes.endIndex == value.endIndex || value.index(after: bytes.endIndex) == value.endIndex {
      for suffix in ["-release", "-latest", "-demo"]
      where bytes.suffix(suffix.utf8.count).elementsEqual(suffix.utf8) {
        return String(decoding: bytes.dropLast(suffix.utf8.count), as: UTF8.self)
      }
    }
    return bytes.endIndex == value.endIndex ? value : String(decoding: bytes, as: UTF8.self)
  }

  static func parse(combinedVersionNumber value: String) -> Version {
    guard !value.isEmpty else { return Version(versionNumber: nil, buildNumber: nil) }
    let bytes = value.utf8
    func delimiter(_ byte: UInt8) -> Bool {
      byte == UInt8(ascii: ",") || byte == UInt8(ascii: "-")
    }
    guard let separator = bytes.firstIndex(where: delimiter) else {
      let line = firstLine(value)
      let version = line.endIndex == value.endIndex ? value : String(decoding: line, as: UTF8.self)
      return Version(versionNumber: version, buildNumber: nil)
    }
    let tail = bytes[bytes.index(after: separator)...]
    let end = tail.firstIndex(where: delimiter) ?? tail.endIndex
    return Version(
      versionNumber: String(decoding: bytes[..<separator], as: UTF8.self),
      buildNumber: String(decoding: tail[..<end], as: UTF8.self))
  }

  private static func isPlainNumber(_ value: String) -> Bool {
    value.utf8.allSatisfy {
      $0 == UInt8(ascii: ".") || (UInt8(ascii: "0")...UInt8(ascii: "9")).contains($0)
    }
  }

  private static func firstLine(_ value: String) -> Bytes {
    if value.utf8.allSatisfy({ $0 >= 32 && $0 < 128 }) { return value.utf8[...] }
    let end =
      value.unicodeScalars.firstIndex(where: CharacterSet.newlines.contains) ?? value.endIndex
    return value.utf8[..<end]
  }

  private static func lastMarker(_ marker: String, in bytes: Bytes) -> String.Index? {
    guard let head = marker.utf8.first else { return nil }
    var end = bytes.endIndex
    while let start = bytes[..<end].lastIndex(of: head) {
      if bytes[start...].starts(with: marker.utf8) { return start }
      end = start
    }
    return nil
  }

  // A revision such as "1.2 (r1234)" supplies both fields.
  private static func revision(in bytes: Bytes) -> (version: Bytes, build: Bytes)? {
    guard let close = bytes.lastIndex(of: UInt8(ascii: ")")),
      let open = lastMarker(" (r", in: bytes[..<close])
    else { return nil }
    return (bytes[..<open], bytes[bytes.index(open, offsetBy: 3)..<close])
  }
}

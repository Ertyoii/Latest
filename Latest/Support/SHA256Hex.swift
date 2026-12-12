// Fork contributions © 2026 ertyoii. Licensed under GPL-3.0; see LICENSE.md.

import CryptoKit

enum SHA256Hex {
  private static let digits = Array("0123456789abcdef".utf8)

  static func digest(of string: String) -> String {
    var value = string
    var hasher = SHA256()
    value.withUTF8 { hasher.update(bufferPointer: UnsafeRawBufferPointer($0)) }
    return encode(hasher.finalize())
  }

  static func isValid(_ value: String) -> Bool {
    value.utf8.count == SHA256.Digest.byteCount * 2
      && value.utf8.allSatisfy {
        (48...57).contains($0) || (65...70).contains($0) || (97...102).contains($0)
      }
  }

  static func encode(_ digest: SHA256.Digest) -> String {
    var bytes = [UInt8]()
    bytes.reserveCapacity(SHA256.Digest.byteCount * 2)
    for byte in digest {
      bytes.append(digits[Int(byte >> 4)])
      bytes.append(digits[Int(byte & 15)])
    }
    return String(decoding: bytes, as: UTF8.self)
  }
}

// Fork contributions © 2026 ertyoii. Licensed under GPL-3.0; see LICENSE.md.

import Darwin

extension UnsafeBufferPointer where Element == UInt8 {
  /// Literal byte search for normalized ASCII names and numeric versions.
  /// Both buffers are borrowed for the duration of the call.
  func containsBytes(_ needle: UnsafeBufferPointer<UInt8>) -> Bool {
    if needle.isEmpty { return true }
    guard count >= needle.count, let baseAddress, let pattern = needle.baseAddress else {
      return false
    }
    return memmem(baseAddress, count, pattern, needle.count) != nil
  }
}

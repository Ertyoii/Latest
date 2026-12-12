// Fork contributions © 2026 ertyoii. Licensed under GPL-3.0; see LICENSE.md.

import Darwin
import Foundation

/// Validate and read the same open file. Disposable caches never follow
/// symlinks. Installed applications can legitimately link their metadata.
struct BoundedFile: ~Copyable {
  private let descriptor: Int32
  let size: Int

  init?(_ url: URL, followSymlinks: Bool = false) {
    guard url.isFileURL else { return nil }
    let flags = O_RDONLY | O_CLOEXEC | O_NONBLOCK | (followSymlinks ? 0 : O_NOFOLLOW)
    let descriptor = open(url.path, flags)
    guard descriptor >= 0 else { return nil }
    var file = stat()
    guard fstat(descriptor, &file) == 0, file.st_mode & S_IFMT == S_IFREG,
      let size = Int(exactly: file.st_size), size >= 0
    else {
      close(descriptor)
      return nil
    }
    self.descriptor = descriptor
    self.size = size
  }

  deinit { close(descriptor) }

  static func read(_ url: URL, maximumSize: Int, followSymlinks: Bool = false) -> Data? {
    guard let file = BoundedFile(url, followSymlinks: followSymlinks), file.size <= maximumSize
    else { return nil }
    return file.read(at: 0, count: file.size)
  }

  func read(at position: Int, count: Int) -> Data? {
    guard position >= 0, count >= 0, count <= size - position else { return nil }
    if count == 0 { return Data() }
    var data = Data(count: count)
    let complete = data.withUnsafeMutableBytes { buffer -> Bool in
      guard let base = buffer.baseAddress else { return false }
      var offset = 0
      while offset < count {
        let read = pread(descriptor, base + offset, count - offset, off_t(position + offset))
        if read < 0, errno == EINTR { continue }
        guard read > 0 else { return false }
        offset += read
      }
      return true
    }
    return complete ? data : nil
  }
}

/// Detect atomic replacements and metadata changes even when file size
/// and modification time are preserved.
struct FileSystemItemSignature: Equatable, Sendable {
  let device: dev_t
  let inode: UInt64
  let changeSeconds: Int
  let changeNanoseconds: Int
  let modificationSeconds: Int
  let modificationNanoseconds: Int
  let size: Int64
  let isRegularFile: Bool

  var modificationDate: Date {
    Date(
      timeIntervalSince1970: TimeInterval(modificationSeconds)
        + TimeInterval(modificationNanoseconds) / 1_000_000_000
    )
  }

  init?(url: URL) {
    self.init(path: url.path)
  }

  init?(path: String) {
    var fileInfo = stat()
    guard stat(path, &fileInfo) == 0 else { return nil }

    self.device = fileInfo.st_dev
    self.inode = fileInfo.st_ino
    self.changeSeconds = fileInfo.st_ctimespec.tv_sec
    self.changeNanoseconds = fileInfo.st_ctimespec.tv_nsec
    self.modificationSeconds = Int(fileInfo.st_mtimespec.tv_sec)
    self.modificationNanoseconds = Int(fileInfo.st_mtimespec.tv_nsec)
    self.size = fileInfo.st_size
    self.isRegularFile = fileInfo.st_mode & S_IFMT == S_IFREG
  }
}

import Foundation
import Synchronization

/// Some vendors update their payload without updating the outer bundle's plist.
/// Read their installed metadata without executing an application's code during a scan.
enum InstalledAppVersion {
  static let discordIdentifier = "com.hnc.Discord"

  static func resolve(
    for bundle: App.Bundle, applicationSupport: URL? = nil,
    locations: (String) -> ApplicationLocations = ApplicationLocations.lookup
  ) -> App.Bundle {
    let payload: (String, URL)?
    switch bundle.bundleIdentifier {
    case "us.zoom.xos", "com.amazon.SendToKindle":
      guard let build = bundle.version.buildNumber,
        VendorApplication.numericVersion(build, parts: 4) != nil
      else { return bundle }
      payload = (build, bundle.fileURL.appending(path: "Contents/Info.plist"))
    case "com.express.vpn":
      let file = bundle.fileURL.appending(path: "Contents/Resources/version.txt")
      guard let data = BoundedFile.read(file, maximumSize: 4096),
        let number = expressVersion(data, display: bundle.version.versionNumber)
      else { return bundle }
      payload = (number, file)
    case discordIdentifier:
      let config = bundle.fileURL.appending(path: "Contents/Resources/launcher.conf")
      guard FileSystemItemSignature(url: config)?.isRegularFile == true else { return bundle }
      payload = discordPayload(
        for: bundle, applicationSupport: applicationSupport ?? URL.applicationSupportDirectory,
        locations: locations(discordIdentifier))
    case "md.obsidian":
      // Looking up the user's home directory for every other app can cost
      // more than checking its entire cached file signature.
      let process = VendorProcess.current(.obsidian)
      let runningSince =
        process?.url.path == bundle.fileURL.standardizedFileURL.path
        ? process?.launched : nil
      payload = obsidianPayload(
        for: bundle, applicationSupport: applicationSupport ?? URL.applicationSupportDirectory,
        runningSince: runningSince)
    case "com.zed-industries.delta":
      let executable = bundle.fileURL.appendingPathComponent(
        "Contents/MacOS/delta-app", isDirectory: false)
      payload = cachedVersion(at: executable, read: readDeltaVersion).map { ($0, executable) }
    default:
      return bundle
    }
    guard let (number, url) = payload, number != bundle.version.versionNumber else { return bundle }
    let date =
      (try? url.resourceValues(forKeys: [.contentModificationDateKey]))?
      .contentModificationDate ?? bundle.modificationDate
    return App.Bundle(
      version: Version(versionNumber: number, buildNumber: nil), name: bundle.name,
      bundleIdentifier: bundle.bundleIdentifier, fileURL: bundle.fileURL, source: bundle.source,
      modificationDate: max(bundle.modificationDate, date))
  }

  static func expressVersion(_ data: Data, display: String?) -> String? {
    guard let display, VendorApplication.numericVersion(display) != nil,
      let line = String(decoding: data, as: UTF8.self).split(whereSeparator: \.isNewline).first,
      line.hasPrefix(display + "+")
    else { return nil }
    let number = line.replacingOccurrences(of: "+", with: ".")
    return VendorApplication.numericVersion(number, parts: 4) == nil ? nil : number
  }

  /// Discord's launcher and host share an identifier. Prefer the running host.
  /// When Discord is closed, multiple registered hosts can include rollback copies.
  private static func discordPayload(
    for bundle: App.Bundle, applicationSupport: URL, locations: ApplicationLocations
  ) -> (String, URL)? {
    let directory = applicationSupport.appending(path: "discord", directoryHint: .isDirectory)
      .standardizedFileURL
    var selected: (number: String, plist: URL)?
    for url in Set(locations.candidates)
    where url.isFileURL && url.lastPathComponent == "Discord.app" {
      let parent = url.deletingLastPathComponent().standardizedFileURL
      guard parent.deletingLastPathComponent() == directory,
        parent.lastPathComponent.hasPrefix("app-")
      else { continue }
      let number = String(parent.lastPathComponent.dropFirst(4))
      let executable = url.appending(path: "Contents/MacOS/Discord", directoryHint: .notDirectory)
      guard isVersion(number), let info = Bundle.infoDictionary(forAppAt: url),
        info["CFBundleIdentifier"] as? String == discordIdentifier,
        info["CFBundleShortVersionString"] as? String == number,
        info["CFBundleExecutable"] as? String == "Discord",
        FileSystemItemSignature(url: executable)?.isRegularFile == true,
        FileManager.default.isExecutableFile(atPath: executable.path)
      else { continue }
      guard selected == nil else { return nil }
      selected = (number, url.appending(path: "Contents/Info.plist"))
    }
    guard let selected else { return nil }
    let host = Version(versionNumber: selected.number, buildNumber: nil)
    return bundle.version.comparisonForUpdate(to: host) == .older ? selected : nil
  }

  static func obsidianPayload(for bundle: App.Bundle, applicationSupport: URL, runningSince: Date?)
    -> (String, URL)?
  {
    let directory = applicationSupport.appendingPathComponent("obsidian", isDirectory: true)
    let loaded = runningSince.flatMap {
      ObsidianRuntime.loaded(since: $0, directory: directory, app: bundle.fileURL)
    }
    let updates =
      (try? FileManager.default.contentsOfDirectory(
        at: directory, includingPropertiesForKeys: [.isRegularFileKey])) ?? []
    var selected: (String, URL)?
    var version = bundle.version
    for url in updates
    where url.lastPathComponent.hasPrefix("obsidian-")
      && url.pathExtension == "asar"
    {
      let number = String(url.deletingPathExtension().lastPathComponent.dropFirst(9))
      guard isVersion(number) else { continue }
      if let loaded {
        // Directory enumeration can canonicalize /var to /private/var. The
        // log parser has already required this exact application-support folder.
        guard loaded == directory.appendingPathComponent(url.lastPathComponent).path else {
          continue
        }
      } else if let runningSince {
        guard
          let metadata = try? url.resourceValues(forKeys: [
            .creationDateKey, .contentModificationDateKey,
          ]),
          let created = metadata.creationDate, let modified = metadata.contentModificationDate,
          max(created, modified) <= runningSince
        else { continue }
      }
      let candidate = Version(versionNumber: number, buildNumber: nil)
      guard
        (try? url.resourceValues(forKeys: [.isRegularFileKey]).isRegularFile) == true,
        version.comparisonForUpdate(to: candidate) == .older,
        cachedVersion(at: url, read: asarVersion) == number
      else { continue }
      selected = (number, url)
      version = candidate
    }
    return selected
  }

  private struct ASARIndex: Decodable {
    struct Files: Decodable {
      struct Entry: Decodable {
        let size: Int
        let offset: String

        func start(in fileSize: Int, payload: Int) -> Int? {
          guard let offset = Int(offset), offset >= 0, offset <= fileSize - payload,
            size >= 0, size <= fileSize - payload - offset
          else { return nil }
          return payload + offset
        }
      }
      let main: Entry
      let package: Entry
      private enum CodingKeys: String, CodingKey {
        case main = "main.js"
        case package = "package.json"
      }
    }
    let files: Files
  }

  /// ASAR starts with two Chromium Pickle headers, followed by a JSON file index.
  /// Read just the required entries and keep every read on the validated descriptor.
  static func asarVersion(at url: URL) -> String? {
    struct Package: Decodable {
      let name: String
      let version: String
    }

    guard let file = BoundedFile(url), let prefix = file.read(at: 0, count: 16) else { return nil }
    func uint32(_ offset: Int) -> Int {
      prefix.withUnsafeBytes {
        Int(UInt32(littleEndian: $0.loadUnaligned(fromByteOffset: offset, as: UInt32.self)))
      }
    }
    let headerSize = uint32(4)
    let jsonSize = uint32(12)
    let payload = 8 + headerSize
    let decoder = JSONDecoder()
    guard uint32(0) == 4, (8...4 * 1_024 * 1_024).contains(headerSize), payload <= file.size,
      jsonSize <= headerSize - 8, let header = file.read(at: 16, count: jsonSize),
      let files = try? decoder.decode(ASARIndex.self, from: header).files,
      files.main.start(in: file.size, payload: payload) != nil,
      (1...65_536).contains(files.package.size),
      let position = files.package.start(in: file.size, payload: payload),
      let data = file.read(at: position, count: files.package.size),
      let package = try? decoder.decode(Package.self, from: data),
      package.name == "obsidian-dev", isVersion(package.version)
    else { return nil }
    return package.version
  }

  private struct Payload: Sendable {
    let signature: FileSystemItemSignature
    let version: String
  }
  private static let payloads = Mutex(ExpiringCache<URL, Payload>(countLimit: 64))

  /// Only discovery uses this cache. The installer always validates the actual
  /// archive, even when a previous scan already read the same version.
  private static func cachedVersion(at url: URL, read: (URL) -> String?) -> String? {
    guard let signature = FileSystemItemSignature(url: url), signature.isRegularFile
    else { return nil }
    if let cached = payloads.withLock({ $0.value(for: url) }), cached.signature == signature {
      return cached.version
    }
    guard let version = read(url) else { return nil }
    payloads.withLock { cache in
      cache.store(
        Payload(signature: signature, version: version), for: url, lifetime: .seconds(3600))
    }
    return version
  }

  private static func readDeltaVersion(at url: URL) -> String? {
    guard let file = BoundedFile(url, followSymlinks: true), file.size <= 512 * 1_024 * 1_024
    else { return nil }
    let diagnostic: StaticString = "could not build HTTP client"
    let commitLength = 40
    let versionLimit = 32
    let overlapSize = versionLimit + commitLength + diagnostic.utf8CodeUnitCount
    var offset = 0
    var version: String?
    var conflictingVersions = false
    while offset < file.size {
      // Include complete metadata for a marker straddling the read boundary.
      // A marker wholly in the overlap was already checked with its full prefix.
      let overlap = min(offset, overlapSize)
      let end = min(offset + 512 * 1_024, file.size)
      guard let data = file.read(at: offset - overlap, count: end - offset + overlap) else {
        return nil
      }
      offset = end
      var cursor = data.startIndex
      while let marker = data.firstMarker("zed_username", from: cursor) {
        cursor = marker.upperBound
        guard cursor > overlap else { continue }
        let prefix = data[..<marker.lowerBound]
        let bytes = trailingVersion(in: prefix.suffix(versionLimit))
        let key = "delta_version".utf8
        if !bytes.isEmpty, prefix.dropLast(bytes.count).suffix(key.count).elementsEqual(key),
          let number = String(bytes: bytes, encoding: .utf8), isVersion(number)
        {
          return number
        }
      }

      // Recent builds place the version and source commit before a diagnostic.
      // Trust these only when they agree and no explicit version key was found.
      guard !conflictingVersions else { continue }
      cursor = data.startIndex
      while let marker = data.firstMarker(diagnostic, from: cursor) {
        cursor = marker.upperBound
        guard cursor > overlap else { continue }
        let prefix = data[..<marker.lowerBound]
        let commit = prefix.suffix(commitLength)
        guard commit.count == commitLength,
          commit.allSatisfy({ (48...57).contains($0) || (97...102).contains($0) })
        else { continue }
        let bytes = trailingVersion(in: prefix.dropLast(commitLength).suffix(versionLimit))
        guard let number = String(bytes: bytes, encoding: .utf8), isVersion(number) else {
          continue
        }
        if let version, version != number {
          conflictingVersions = true
          break
        }
        version = number
      }
    }
    return conflictingVersions ? nil : version
  }

  private static func trailingVersion(in data: Data) -> Data {
    var start = data.endIndex
    while start > data.startIndex {
      let byte = data[start - 1]
      guard (48...57).contains(byte) || byte == UInt8(ascii: ".") else { break }
      start -= 1
    }
    return data[start...]
  }

  private static func isVersion(_ string: String) -> Bool {
    string.range(of: #"^[0-9]+\.[0-9]+\.[0-9]+$"#, options: .regularExpression) != nil
  }
}

extension Data {
  /// Search for a fixed binary marker, limiting candidate starts so the
  /// complete comparison always stays inside this read.
  fileprivate func firstMarker(_ marker: StaticString, from index: Index) -> Range<Index>? {
    let length = marker.utf8CodeUnitCount
    guard length > 0, index >= startIndex, index <= endIndex - length else { return nil }
    return withUnsafeBytes { (bytes: UnsafeRawBufferPointer) -> Range<Index>? in
      guard let base = bytes.baseAddress else { return nil }
      let pattern = marker.utf8Start
      let limit = bytes.count - length + 1
      var position = index - startIndex
      while position < limit,
        let match = memchr(base + position, Int32(pattern.pointee), limit - position)
      {
        let offset = base.distance(to: match)
        if memcmp(match, pattern, length) == 0 {
          let found = startIndex + offset
          return found..<(found + length)
        }
        position = offset + 1
      }
      return nil
    }
  }
}

/// Obsidian can download an ASAR hours before activating it. Only inspect
/// bounded launch markers from this session, never vault files or credentials.
enum ObsidianRuntime {
  static func loaded(since launch: Date, directory: URL, app: URL) -> String? {
    guard let file = BoundedFile(directory.appending(path: "obsidian.log")) else { return nil }
    let count = min(128 * 1024, file.size)
    guard let data = file.read(at: file.size - count, count: count) else { return nil }
    let prefix = directory.appending(path: "obsidian-").path
    let main = app.appending(path: "Contents/Resources/obsidian.asar").path
    for line in String(decoding: data, as: UTF8.self).split(whereSeparator: \.isNewline).reversed()
    {
      let updated = " Loaded updated app "
      let original = " Loaded main app package "
      let message = line.dropFirst(19)
      let path: String
      if message.hasPrefix(updated + prefix), message.hasSuffix(".asar") {
        path = String(message.dropFirst(updated.count))
        let number = String(path.dropFirst(prefix.count).dropLast(5))
        guard VendorApplication.numericVersion(number) != nil else { continue }
      } else if message == original + main {
        path = main
      } else {
        continue
      }
      let formatter = DateFormatter()
      formatter.locale = Locale(identifier: "en_US_POSIX")
      formatter.timeZone = TimeZone(secondsFromGMT: 0)
      formatter.dateFormat = "yyyy-MM-dd HH:mm:ss"
      guard let date = formatter.date(from: String(line.prefix(19))),
        date >= launch.addingTimeInterval(-1), date <= Date().addingTimeInterval(1)
      else { return nil }
      return path
    }
    return nil
  }
}

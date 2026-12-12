// Fork contributions © 2026 ertyoii. Licensed under GPL-3.0; see LICENSE.md.

import Foundation
import Synchronization
import XCTest

/// Offline metadata responses shared by update and release note clients.
final class MetadataBytesProtocol: URLProtocol, @unchecked Sendable {
  static let body = Data((0..<(32 * 1_024 + 7)).map { UInt8(truncatingIfNeeded: $0) })
  static let pending = Mutex<(started: XCTestExpectation, stopped: XCTestExpectation)?>(nil)

  override class func canInit(with request: URLRequest) -> Bool { true }
  override class func canonicalRequest(for request: URLRequest) -> URLRequest { request }
  override func startLoading() {
    let url = request.url!
    let path = url.lastPathComponent
    if path == "stall" {
      Self.pending.withLock { $0?.started }?.fulfill()
      return
    }
    if path == "failed" {
      client?.urlProtocol(self, didFailWithError: URLError(.networkConnectionLost))
      return
    }
    let headers =
      switch path {
      case "understated": ["Content-Length": "1"]
      case "declared": ["Content-Length": "2"]
      default: [String: String]()
      }
    let response = HTTPURLResponse(
      url: url, statusCode: 200, httpVersion: nil, headerFields: headers)!
    client?.urlProtocol(self, didReceive: response, cacheStoragePolicy: .notAllowed)
    if path != "empty", path != "declared" {
      client?.urlProtocol(self, didLoad: Self.body.prefix(16_384))
      client?.urlProtocol(self, didLoad: Self.body.dropFirst(16_384))
    }
    client?.urlProtocolDidFinishLoading(self)
  }

  override func stopLoading() {
    if request.url?.lastPathComponent == "stall" {
      Self.pending.withLock { $0?.stopped }?.fulfill()
    }
  }
}

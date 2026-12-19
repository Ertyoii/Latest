// Fork contributions © 2026 ertyoii. Licensed under GPL-3.0; see LICENSE.md.

import AppKit
import ScreenCaptureKit
import WebKit
import XCTest

@MainActor
func captureWindowBitmap(_ window: NSWindow) async throws -> NSBitmapImageRep {
  let shareable = try await SCShareableContent.currentProcess
  let capturedWindow = try XCTUnwrap(shareable.windows.first { $0.windowID == window.windowNumber })
  let configuration = SCStreamConfiguration()
  configuration.width = Int(window.frame.width * 2)
  configuration.height = Int(window.frame.height * 2)
  configuration.showsCursor = false
  configuration.scalesToFit = true
  let image = try await SCScreenshotManager.captureImage(
    contentFilter: SCContentFilter(desktopIndependentWindow: capturedWindow),
    configuration: configuration)
  return NSBitmapImageRep(cgImage: image)
}

extension NSView {
  func descendant<ViewType: NSView>(of type: ViewType.Type) -> ViewType? {
    if let match = self as? ViewType {
      return match
    }
    return subviews.lazy.compactMap { $0.descendant(of: type) }.first
  }
}

@MainActor
func settledWindowBitmap(_ window: NSWindow, crop: CGRect? = nil) async throws -> NSBitmapImageRep {
  var previous: Data?
  var stableFrames = 0
  for _ in 0..<100 {
    var bitmap = try await captureWindowBitmap(window)
    if let crop {
      bitmap = NSBitmapImageRep(cgImage: try XCTUnwrap(bitmap.cgImage?.cropping(to: crop)))
    }
    let pixels = try rgba(bitmap)
    stableFrames = pixels == previous ? stableFrames + 1 : 0
    if stableFrames >= 5 { return bitmap }
    previous = pixels
    try await Task.sleep(for: .milliseconds(50))
  }
  XCTFail("Captured pixels did not settle after 100 frames")
  throw CocoaError(.coderInvalidValue)
}

@MainActor
func waitForReleaseNotesWebView(in window: NSWindow) async throws -> WKWebView {
  let deadline = ContinuousClock.now + .seconds(5)
  while ContinuousClock.now < deadline {
    window.layoutIfNeeded()
    if let web = window.contentView?.descendant(of: WKWebView.self) { return web }
    try await Task.sleep(for: .milliseconds(20))
  }
  return try XCTUnwrap(
    window.contentView?.descendant(of: WKWebView.self), "Release notes did not appear")
}

@MainActor
func waitForWebContent(_ web: WKWebView, containing text: String) async throws {
  let deadline = Date(timeIntervalSinceNow: 10)
  while Date() < deadline {
    if let body = try? await web.evaluateJavaScript("document.body.innerText") as? String,
      body.contains(text), !web.isLoading
    {
      return
    }
    try await Task.sleep(for: .milliseconds(50))
  }
  XCTFail("WebKit did not render expected content: \(text)")
}

@MainActor
func waitForWebPaint(_ web: WKWebView) async throws {
  var ready = false
  for _ in 0..<200 {
    ready =
      (try? await web.evaluateJavaScript(
        "document.readyState === 'complete' && !!document.querySelector('main')?.textContent.length"
      ) as? Bool) == true && !web.isLoading
    if ready { break }
    try await Task.sleep(for: .milliseconds(50))
  }
  XCTAssertTrue(ready, "Release notes must be loaded before comparing pixels")
  // WebKit suspends animation-frame callbacks in an inactive XCTest host.
  // Snapshotting asks the actual renderer to finish painting without relying
  // on application focus or an unbounded JavaScript promise.
  _ = try await web.takeSnapshot(configuration: nil)
  web.displayIfNeeded()
}
func rgba(_ bitmap: NSBitmapImageRep) throws -> Data {
  let image = try XCTUnwrap(bitmap.cgImage)
  var data = Data(count: bitmap.pixelsWide * bitmap.pixelsHigh * 4)
  try data.withUnsafeMutableBytes { bytes in
    let context = try XCTUnwrap(
      CGContext(
        data: bytes.baseAddress,
        width: bitmap.pixelsWide, height: bitmap.pixelsHigh, bitsPerComponent: 8,
        bytesPerRow: bitmap.pixelsWide * 4, space: CGColorSpaceCreateDeviceRGB(),
        bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue))
    context.draw(
      image, in: CGRect(x: 0, y: 0, width: bitmap.pixelsWide, height: bitmap.pixelsHigh))
  }
  return data
}

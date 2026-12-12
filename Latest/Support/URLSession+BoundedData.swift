// Fork contributions © 2026 ertyoii. Licensed under GPL-3.0; see LICENSE.md.

import Foundation
import Synchronization

private typealias ResponseStream = AsyncThrowingStream<(data: Data, response: URLResponse), Error>

extension URL {
  var isHTTPSWithoutCredentials: Bool {
    scheme?.lowercased() == "https" && host?.isEmpty == false && user == nil && password == nil
  }
}

extension URLSession {
  /// A byte limit for small metadata responses. Installer payloads stream to disk separately.
  func data(for request: URLRequest, maximumResponseSize: Int) async throws
    -> (data: Data, response: URLResponse)
  {
    try Task.checkCancellation()
    guard maximumResponseSize >= 0 else { throw URLError(.dataLengthExceedsMaximum) }
    let (stream, result) = ResponseStream.makeStream()
    let task = dataTask(with: request)
    task.delegate = BoundedResponse(limit: maximumResponseSize, result: result)
    result.onTermination = { [weak task] reason in
      if case .cancelled = reason { task?.cancel() }
    }
    task.resume()
    var iterator = stream.makeAsyncIterator()
    guard let response = try await iterator.next() else { throw CancellationError() }
    try Task.checkCancellation()
    return response
  }
}

/// Consume URLSession's native chunks. Enforce the limit before buffering even
/// when the server omits Content-Length or sends a compressed response.
private final class BoundedResponse: NSObject, URLSessionDataDelegate {
  private let limit: Int
  private let result: ResponseStream.Continuation
  private let buffer = Mutex(Data())

  init(limit: Int, result: ResponseStream.Continuation) {
    self.limit = limit
    self.result = result
  }

  func urlSession(
    _ session: URLSession, task: URLSessionTask,
    willPerformHTTPRedirection response: HTTPURLResponse,
    newRequest request: URLRequest, completionHandler: @escaping @Sendable (URLRequest?) -> Void
  ) {
    if task.originalRequest?.url?.isHTTPSWithoutCredentials == true,
      request.url?.isHTTPSWithoutCredentials != true
    {
      completionHandler(nil)
    } else {
      completionHandler(request)
    }
  }

  func urlSession(
    _ session: URLSession, dataTask: URLSessionDataTask, didReceive response: URLResponse,
    completionHandler: @escaping @Sendable (URLSession.ResponseDisposition) -> Void
  ) {
    guard response.expectedContentLength <= Int64(limit) else {
      result.finish(throwing: URLError(.dataLengthExceedsMaximum))
      completionHandler(.cancel)
      return
    }
    if response.expectedContentLength > 0 {
      buffer.withLock { $0.reserveCapacity(Int(response.expectedContentLength)) }
    }
    completionHandler(.allow)
  }

  func urlSession(_ session: URLSession, dataTask: URLSessionDataTask, didReceive data: Data) {
    let fits = buffer.withLock { bytes in
      guard data.count <= limit - bytes.count else { return false }
      bytes.append(data)
      return true
    }
    if !fits {
      result.finish(throwing: URLError(.dataLengthExceedsMaximum))
      dataTask.cancel()
    }
  }

  func urlSession(_ session: URLSession, task: URLSessionTask, didCompleteWithError error: Error?) {
    if let error {
      result.finish(throwing: error)
    } else if let response = task.response {
      result.yield((data: buffer.withLock { $0 }, response: response))
      result.finish()
    } else {
      result.finish(throwing: URLError(.badServerResponse))
    }
  }
}

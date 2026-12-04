import Foundation

/// The HTTP layer an ``OpenAIClient`` (and, in `OpenAIForFoundationModels`,
/// an `OpenAIExecutor` or `OpenAIModelCatalog`) talks through.
///
/// Production uses `URLSession`. Supply your own transport to run requests
/// against scripted responses without a network, or to route traffic through
/// your own networking stack.
///
/// The caller still validates the base URL, builds the request body and
/// attaches the headers it would send in production, so a transport sees the
/// exact `URLRequest` (URL, headers, JSON body) OpenAI would receive.
public protocol OpenAIHTTPTransport: Sendable {
  /// Plain request/response (`GET /v1/models`, a non-streamed
  /// `POST /v1/responses`).
  func data(for request: URLRequest) async throws -> (Data, URLResponse)

  /// Streaming request. Return the raw response body as bytes (SSE `data:`
  /// frames for `POST /v1/responses`) together with the HTTP response.
  func bytes(
    for request: URLRequest
  ) async throws -> (AsyncThrowingStream<UInt8, Error>, URLResponse)
}

/// `URLSession`-backed transport used in production.
package struct URLSessionTransport: HTTPTransport {
  private let session: URLSession

  package init(session: URLSession = .shared) {
    self.session = session
  }

  package func data(for request: URLRequest) async throws -> (Data, URLResponse) {
    try await session.data(for: request)
  }

  package func bytes(
    for request: URLRequest
  ) async throws -> (AsyncThrowingStream<UInt8, Error>, URLResponse) {
    let (asyncBytes, response) = try await session.bytes(for: request)
    let stream = AsyncThrowingStream<UInt8, Error> { continuation in
      let task = Task {
        do {
          for try await byte in asyncBytes { continuation.yield(byte) }
          continuation.finish()
        } catch {
          continuation.finish(throwing: error)
        }
      }
      continuation.onTermination = { _ in task.cancel() }
    }
    return (stream, response)
  }
}

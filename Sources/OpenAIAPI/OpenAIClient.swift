import Foundation

/// A small client for OpenAI's Responses and Models endpoints, with no
/// Foundation Models dependency.
///
/// Use it for a request that is not a `LanguageModelSession` turn: function
/// tools whose calls the host runs, a short tool-less completion, a request
/// with OpenAI's hosted web search. ``send(_:headers:)`` returns the decoded
/// response; ``stream(_:headers:)`` yields its events.
///
/// When the request must outlive the app's process (a background
/// `URLSession` upload), build it with ``urlRequest(for:streaming:headers:)``
/// and decode the reply later with ``decodeResponse(_:from:)``: both behave
/// exactly as ``send(_:headers:)`` does.
///
/// Request bodies are encoded with sorted keys, so equal requests are equal
/// bytes (a prompt-cache prefix depends on it).
public struct OpenAIClient: Sendable {
  public let configuration: Configuration
  private let transport: any OpenAIHTTPTransport

  private static let jsonEncoder: JSONEncoder = {
    let encoder = JSONEncoder()
    encoder.outputFormatting = [.sortedKeys]
    return encoder
  }()

  private static let jsonDecoder = JSONDecoder()

  /// A client on `URLSession`.
  public init(configuration: Configuration, session: URLSession = .shared) {
    self.init(
      configuration: configuration,
      transport: URLSessionTransport(session: session)
    )
  }

  /// A client on your own transport (a scripted one in tests).
  public init(configuration: Configuration, transport: any OpenAIHTTPTransport) {
    self.configuration = configuration
    self.transport = transport
  }

  /// `GET /v1/models`.
  public func listModels(
    headers: [String: String] = [:]
  ) async throws -> [OpenAIModelDescriptor] {
    var request = URLRequest(url: configuration.baseURL.appending(path: "models"))
    request.httpMethod = "GET"
    applyHeaders(to: &request, extra: headers)

    let (data, response) = try await transport.data(for: request)
    try Self.check(response, body: data)
    return try Self.jsonDecoder.decode(ModelsListResponse.self, from: data).data
  }

  /// One non-streamed `POST /v1/responses`.
  ///
  /// - Parameter headers: Extra headers (a proxy's own, for example). They
  ///   cannot replace `Authorization`, the account headers, `Content-Type`
  ///   or `User-Agent`, and control characters are removed.
  /// - Throws: ``OpenAIAPIError`` for an HTTP error (with its status, `code`,
  ///   `type`, request id and retry-after), a transport error as is, or a
  ///   `DecodingError` for a body that is not a response.
  public func send(
    _ request: OpenAIResponseRequest,
    headers: [String: String] = [:]
  ) async throws -> OpenAIResponse {
    try await sendWithHTTPDetails(request, headers: headers).body
  }

  /// ``send(_:headers:)``, also returning the HTTP status and response
  /// headers, which a host behind a proxy may need. The headers are handed
  /// over untouched and never logged.
  public func sendWithHTTPDetails(
    _ request: OpenAIResponseRequest,
    headers: [String: String] = [:]
  ) async throws -> OpenAIHTTPReply<OpenAIResponse> {
    let (data, response) = try await transport.data(
      for: try urlRequest(for: request, streaming: false, headers: headers)
    )
    let http = response as? HTTPURLResponse
    return OpenAIHTTPReply(
      body: try Self.decode(data, response: response),
      statusCode: http?.statusCode,
      headers: http.map(Self.headerFields) ?? [:]
    )
  }

  /// A streamed `POST /v1/responses`: every event, ending with
  /// ``OpenAIResponseStreamEvent/completed(_:)``.
  ///
  /// The stream throws an ``OpenAIAPIError`` for an HTTP error, a failed,
  /// refused or incomplete response, or a stream that ends before
  /// `response.completed`.
  public func stream(
    _ request: OpenAIResponseRequest,
    headers: [String: String] = [:]
  ) -> AsyncThrowingStream<OpenAIResponseStreamEvent, Error> {
    AsyncThrowingStream { continuation in
      let task = Task {
        do {
          let (bytes, response) = try await transport.bytes(
            for: urlRequest(for: request, streaming: true, headers: headers)
          )

          if let http = response as? HTTPURLResponse, http.statusCode >= 400 {
            var errorBody = Data()
            errorBody.reserveCapacity(1024)
            for try await byte in bytes {
              try Task.checkCancellation()
              errorBody.append(byte)
            }
            try Self.check(response, body: errorBody)
          }

          // An error reported inside a 200 stream keeps the request id of
          // the HTTP response it arrived on.
          let requestID = (response as? HTTPURLResponse)?
            .value(forHTTPHeaderField: "x-request-id")
          do {
            var sawEvent = false
            var completed = false
            for try await event in SSEParser.events(from: bytes) {
              try Task.checkCancellation()
              sawEvent = true
              continuation.yield(event)
              if case .completed = event {
                completed = true
                break
              }
            }

            guard sawEvent else {
              throw APIError(
                kind: .api,
                message: "Stream ended without any decodable Responses API events."
              )
            }
            guard completed else {
              throw APIError(
                kind: .api,
                message: "Stream ended before response.completed; the response may be incomplete."
              )
            }
          } catch let failure as APIError {
            var error = failure
            if error.requestID == nil, let requestID, !requestID.isEmpty {
              error.requestID = requestID
            }
            throw error
          }
          continuation.finish()
        } catch {
          continuation.finish(throwing: error)
        }
      }
      continuation.onTermination = { _ in task.cancel() }
    }
  }

  // MARK: - Send it yourself

  /// The exact `URLRequest` ``send(_:headers:)`` (`streaming: false`) or
  /// ``stream(_:headers:)`` (`streaming: true`) would send for `request`:
  /// URL, method, the configured auth and account headers, `headers`, and the
  /// body bytes. ``OpenAIResponseRequest/stream`` is set from `streaming`.
  ///
  /// For a background `URLSession` upload, write `httpBody` to a file and
  /// upload it with this request; decode the reply with
  /// ``decodeResponse(_:from:)``. Use `streaming: false` there: a stream's
  /// body is a series of events, not one response.
  public func urlRequest(
    for request: OpenAIResponseRequest,
    streaming: Bool = false,
    headers: [String: String] = [:]
  ) throws -> URLRequest {
    var body = request
    body.stream = streaming
    var urlRequest = URLRequest(url: configuration.baseURL.appending(path: "responses"))
    urlRequest.httpMethod = "POST"
    applyHeaders(to: &urlRequest, extra: headers)
    urlRequest.httpBody = try Self.jsonEncoder.encode(body)
    return urlRequest
  }

  /// Decodes a non-streamed `POST /v1/responses` reply the host fetched
  /// itself, exactly as ``send(_:headers:)`` would: the response, or the
  /// same ``OpenAIAPIError`` (status, `code`, `type`, request id,
  /// retry-after) for an HTTP error, or a `DecodingError`.
  public static func decodeResponse(
    _ data: Data,
    from response: HTTPURLResponse
  ) throws -> OpenAIResponse {
    try decode(data, response: response)
  }

  /// ``decodeResponse(_:from:)`` from a status and headers the host stored
  /// (header names are matched without regard to case).
  public static func decodeResponse(
    _ data: Data,
    statusCode: Int,
    headers: [String: String] = [:]
  ) throws -> OpenAIResponse {
    try decodeResponse(data, statusCode: statusCode, headers: headers, now: Date())
  }

  package static func decodeResponse(
    _ data: Data,
    statusCode: Int,
    headers: [String: String],
    now: Date
  ) throws -> OpenAIResponse {
    // A placeholder URL: only the status and headers are read.
    guard
      let response = HTTPURLResponse(
        url: URL(string: "https://localhost/v1/responses")!,
        statusCode: statusCode,
        httpVersion: "HTTP/1.1",
        headerFields: headers
      )
    else {
      throw APIError(kind: .other, message: "Invalid HTTP status \(statusCode).")
    }
    return try decode(data, response: response, now: now)
  }

  private static func decode(
    _ data: Data,
    response: URLResponse,
    now: Date = Date()
  ) throws -> OpenAIResponse {
    try check(response, body: data, now: now)
    return try jsonDecoder.decode(OpenAIResponse.self, from: data)
  }

  private static func headerFields(_ response: HTTPURLResponse) -> [String: String] {
    var fields: [String: String] = [:]
    for (key, value) in response.allHeaderFields {
      guard let name = key as? String else { continue }
      fields[name] = (value as? String) ?? "\(value)"
    }
    return fields
  }

  // MARK: - Headers

  private func applyHeaders(to request: inout URLRequest, extra: [String: String]) {
    applyDefaultHeaders(to: &request)
    for (key, value) in HeaderSanitizer.sanitize(extra) {
      request.setValue(value, forHTTPHeaderField: key)
    }
    applyDefaultHeaders(to: &request)
  }

  private func applyDefaultHeaders(to request: inout URLRequest) {
    request.setValue("application/json", forHTTPHeaderField: "Content-Type")
    request.setValue(Telemetry.userAgent, forHTTPHeaderField: "User-Agent")
    switch configuration.auth {
    case .apiKey(let key):
      request.setValue("Bearer \(key)", forHTTPHeaderField: "Authorization")
    case .none:
      break
    }
    if let organizationID = configuration.organizationID {
      request.setValue(organizationID, forHTTPHeaderField: "OpenAI-Organization")
    }
    if let projectID = configuration.projectID {
      request.setValue(projectID, forHTTPHeaderField: "OpenAI-Project")
    }
  }

  /// Throws the classified error of an HTTP failure, with its request id and
  /// rate-limit headers.
  package static func check(_ response: URLResponse, body: Data, now: Date = Date()) throws {
    guard let http = response as? HTTPURLResponse, http.statusCode >= 400 else {
      return
    }
    var error = APIError(statusCode: http.statusCode, body: body)
    error.applyResponseHeaders(http, now: now)
    throw error
  }
}

/// A decoded body with the HTTP facts of the reply it came in.
public struct OpenAIHTTPReply<Body: Sendable>: Sendable {
  public var body: Body
  /// The HTTP status; `nil` when the transport returned a non-HTTP response.
  public var statusCode: Int?
  /// The response headers as received. Header names keep the transport's
  /// spelling: look them up with ``header(_:)``.
  public var headers: [String: String]

  public init(body: Body, statusCode: Int?, headers: [String: String]) {
    self.body = body
    self.statusCode = statusCode
    self.headers = headers
  }

  /// The value of header `name`, matched without regard to case.
  public func header(_ name: String) -> String? {
    if let exact = headers[name] { return exact }
    let wanted = name.lowercased()
    return headers.first { $0.key.lowercased() == wanted }?.value
  }

  /// The `x-request-id` header.
  public var requestID: String? { header("x-request-id") }
}

extension OpenAIHTTPReply: Equatable where Body: Equatable {}
extension OpenAIHTTPReply: Hashable where Body: Hashable {}

package enum Telemetry {
  /// This package's version, as released.
  package static let version = "0.4.0"
  static let userAgent = "OpenAIForFoundationModels/\(version) (Swift)"
}

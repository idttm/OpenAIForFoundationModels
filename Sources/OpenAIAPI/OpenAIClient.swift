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
///
/// Every request path checks the configuration first
/// (``Configuration/validate()``): an API key is sent only to OpenAI's API
/// host over HTTPS, a relay only over HTTPS or to a loopback address. A
/// refused configuration throws ``OpenAIEndpointError`` before a request is
/// built or the transport is called.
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

  /// `GET /v1/models`, in the order listed. A row that does not decode, or
  /// has no id, is skipped; one bad row never fails the list.
  public func listModels(
    headers: [String: String] = [:]
  ) async throws -> [OpenAIModelDescriptor] {
    try configuration.validate()
    var request = URLRequest(url: configuration.baseURL.appending(path: "models"))
    request.httpMethod = "GET"
    applyHeaders(to: &request, extra: headers)

    let (data, response) = try await transport.data(for: request)
    try Self.check(response, body: data)
    return try Self.jsonDecoder.decode(ModelsListResponse.self, from: data).data
  }

  /// One non-streamed `POST /v1/responses`.
  ///
  /// With ``Configuration/retryPolicy`` set, a retryable failure (a 429, a
  /// 408 or 5xx, a connection that could not be opened or was lost) is sent
  /// again under that policy's rule; by default the request is sent once.
  ///
  /// - Parameters:
  ///   - headers: Extra headers (a proxy's own, for example). They cannot
  ///     replace `Authorization`, the account headers, `Content-Type` or
  ///     `User-Agent`, and control characters are removed.
  ///   - deadline: When the whole call must end, retries and waits included:
  ///     no attempt starts and no wait runs past it, and each attempt's
  ///     `URLRequest.timeoutInterval` is cut to the time left. An attempt
  ///     still in flight at the deadline is cancelled (the transport must
  ///     honour task cancellation, as `URLSession` does) and the call throws
  ///     `URLError(.timedOut)`; so does a reply that arrives after it. A
  ///     failure that ends the last attempt before the deadline surfaces as
  ///     it is.
  /// - Throws: ``OpenAIEndpointError`` for a refused configuration (nothing
  ///   sent); ``OpenAIAPIError`` for an HTTP error (with its status, `code`,
  ///   `type`, request id and retry-after), a transport error as is, or a
  ///   `DecodingError` for a body that is not a response. With retries on,
  ///   the error carries the attempt count: read it with
  ///   ``attempts(of:)``.
  public func send(
    _ request: OpenAIResponseRequest,
    headers: [String: String] = [:],
    deadline: Date? = nil
  ) async throws -> OpenAIResponse {
    try await sendWithHTTPDetails(request, headers: headers, deadline: deadline).body
  }

  /// ``send(_:headers:deadline:)``, also returning the HTTP status and
  /// response headers, which a host behind a proxy may need. The headers are
  /// handed over untouched; the reply's description shows only their names.
  public func sendWithHTTPDetails(
    _ request: OpenAIResponseRequest,
    headers: [String: String] = [:],
    deadline: Date? = nil
  ) async throws -> OpenAIHTTPReply<OpenAIResponse> {
    let built = try urlRequest(for: request, streaming: false, headers: headers)
    let policy = configuration.retryPolicy
    guard policy.maxRetries > 0 || deadline != nil else {
      return try await attempt(built)
    }

    let environment = policy.environment ?? .live
    let counts = policy.maxRetries > 0
    var attempts = 0
    var waited: TimeInterval = 0
    while true {
      var attemptRequest = built
      var left: TimeInterval?
      if let deadline {
        let remaining = deadline.timeIntervalSince(environment.now())
        guard remaining > 0 else {
          throw Self.annotated(URLError(.timedOut), attempts: counts ? attempts : nil)
        }
        attemptRequest.timeoutInterval = min(built.timeoutInterval, remaining)
        left = remaining
      }
      attempts += 1
      do {
        guard let deadline, let left else { return try await attempt(attemptRequest) }
        let reply = try await attempt(attemptRequest, within: left)
        // A reply that arrives after the deadline is not accepted.
        guard environment.now() < deadline else { throw DeadlinePassed() }
        return reply
      } catch is DeadlinePassed {
        throw Self.annotated(URLError(.timedOut), attempts: counts ? attempts : nil)
      } catch {
        let now = environment.now()
        guard
          let wait = policy.delay(
            beforeRetry: attempts,
            after: error,
            waited: waited,
            now: now,
            random: environment.random()
          ),
          deadline.map({ now.addingTimeInterval(wait) < $0 }) ?? true
        else {
          throw Self.annotated(error, attempts: counts ? attempts : nil)
        }
        // Cancellation ends the wait with CancellationError, never a retry.
        try await environment.sleep(wait)
        waited += wait
      }
    }
  }

  /// One attempt raced against the time left: when `seconds` pass first,
  /// the attempt is cancelled and ``DeadlinePassed`` is thrown.
  private func attempt(
    _ request: URLRequest,
    within seconds: TimeInterval
  ) async throws -> OpenAIHTTPReply<OpenAIResponse> {
    try await withThrowingTaskGroup(of: OpenAIHTTPReply<OpenAIResponse>?.self) { group in
      group.addTask { try await self.attempt(request) }
      group.addTask {
        try await Task.sleep(for: .seconds(seconds))
        return nil
      }
      defer { group.cancelAll() }
      guard let first = try await group.next(), let reply = first else {
        throw DeadlinePassed()
      }
      return reply
    }
  }

  /// The deadline of ``sendWithHTTPDetails(_:headers:deadline:)`` passed.
  private struct DeadlinePassed: Error {}

  private func attempt(_ request: URLRequest) async throws -> OpenAIHTTPReply<OpenAIResponse> {
    let (data, response) = try await transport.data(for: request)
    let http = response as? HTTPURLResponse
    return OpenAIHTTPReply(
      body: try Self.decode(data, response: response),
      statusCode: http?.statusCode,
      headers: http.map(Self.headerFields) ?? [:]
    )
  }

  /// The `userInfo` key under which a `URLError` from a retried call carries
  /// its attempt count.
  public static let attemptsUserInfoKey = "OpenAIClientAttempts"

  /// How many HTTP attempts a call made before it threw `error`, when
  /// retries were on (``Configuration/retryPolicy``): from
  /// ``OpenAIAPIError/attempts``, or a `URLError`'s
  /// ``attemptsUserInfoKey``. `nil` for a call without retries and for other
  /// errors.
  public static func attempts(of error: any Error) -> Int? {
    switch error {
    case let api as OpenAIAPIError:
      return api.attempts
    case let url as URLError:
      return url.userInfo[attemptsUserInfoKey] as? Int
    default:
      return nil
    }
  }

  private static func annotated(_ error: any Error, attempts: Int?) -> any Error {
    guard let attempts else { return error }
    switch error {
    case var api as OpenAIAPIError:
      api.attempts = attempts
      return api
    case let url as URLError:
      var info = url.userInfo
      info[attemptsUserInfoKey] = attempts
      return URLError(url.code, userInfo: info)
    default:
      return error
    }
  }

  /// A streamed `POST /v1/responses`: every event, ending with
  /// ``OpenAIResponseStreamEvent/completed(_:)``.
  ///
  /// The stream throws ``OpenAIEndpointError`` for a refused configuration
  /// (before the transport is called), an ``OpenAIAPIError`` for an HTTP
  /// error, a failed, refused or incomplete response, or a stream that ends
  /// before `response.completed`. An error reported inside a `200` stream
  /// carries that response's request id and rate-limit headers
  /// (`retry-after`, `x-ratelimit-reset-*`), read as for an HTTP error.
  /// Streams are never retried.
  public func stream(
    _ request: OpenAIResponseRequest,
    headers: [String: String] = [:]
  ) -> AsyncThrowingStream<OpenAIResponseStreamEvent, Error> {
    stream(request, headers: headers, readsRateLimitHeadersOnStreamErrors: true)
  }

  /// ``stream(_:headers:)``. With `readsRateLimitHeadersOnStreamErrors`
  /// off, an error inside a `200` stream gets only the request id: a
  /// `LanguageModelSession` turn keeps its 0.3 behaviour.
  package func stream(
    _ request: OpenAIResponseRequest,
    headers: [String: String],
    readsRateLimitHeadersOnStreamErrors: Bool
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
            if readsRateLimitHeadersOnStreamErrors, let http = response as? HTTPURLResponse {
              // The same reading as an HTTP error's (`check`).
              error.applyResponseHeaders(http)
            } else if error.requestID == nil, let requestID, !requestID.isEmpty {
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
  ///
  /// - Throws: ``OpenAIEndpointError`` when the configuration may not be
  ///   sent to its base URL (see ``Configuration/validate()``).
  public func urlRequest(
    for request: OpenAIResponseRequest,
    streaming: Bool = false,
    headers: [String: String] = [:]
  ) throws -> URLRequest {
    try configuration.validate()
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
    return try JSONDecoder.readingExactArguments(of: data).decode(OpenAIResponse.self, from: data)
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
    case .relay(let relayHeaders):
      for (key, value) in HeaderSanitizer.sanitize(relayHeaders) {
        request.setValue(value, forHTTPHeaderField: key)
      }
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

extension OpenAIHTTPReply: CustomStringConvertible, CustomDebugStringConvertible,
  CustomReflectable
{
  /// The status, the request id and the header names; never a header's
  /// value (a relay's cookie, for example) or the body.
  public var description: String {
    let status = statusCode.map(String.init) ?? "nil"
    let names = headers.keys.sorted { $0.lowercased() < $1.lowercased() }
    return
      "OpenAIHTTPReply(statusCode: \(status), requestID: \(requestID ?? "nil"), "
      + "headerNames: [\(names.joined(separator: ", "))])"
  }

  public var debugDescription: String { description }

  /// What `dump` and debuggers show: the same as ``description``.
  public var customMirror: Mirror {
    Mirror(
      self,
      children: [
        "statusCode": statusCode as Any,
        "requestID": requestID as Any,
        "headerNames": headers.keys.sorted { $0.lowercased() < $1.lowercased() },
      ],
      displayStyle: .struct
    )
  }
}

extension OpenAIHTTPReply: Equatable where Body: Equatable {}
extension OpenAIHTTPReply: Hashable where Body: Hashable {}

package enum Telemetry {
  /// This package's version, as released.
  package static let version = "0.4.0"
  static let userAgent = "OpenAIForFoundationModels/\(version) (Swift)"
}

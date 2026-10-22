import Foundation
import OpenAIAPI

// MARK: - Public transport seam

/// The HTTP layer an ``OpenAIExecutor`` (and an ``OpenAIModelCatalog``)
/// talks through.
///
/// Production uses `URLSession`. Supply your own transport to run a real
/// `LanguageModelSession` against scripted responses without a network (see
/// ``ScriptedOpenAITransport``), or to route traffic through your own
/// networking stack.
///
/// The executor still validates the base URL, builds the request body and
/// attaches the headers it would send in production, so a transport sees the
/// exact `URLRequest` (URL, headers, JSON body) OpenAI would receive.
public protocol OpenAIHTTPTransport: Sendable {
  /// Plain request/response (used by `GET /v1/models`).
  func data(for request: URLRequest) async throws -> (Data, URLResponse)

  /// Streaming request. Return the raw response body as bytes (SSE `data:`
  /// frames for `POST /v1/responses`) together with the HTTP response.
  func bytes(
    for request: URLRequest
  ) async throws -> (AsyncThrowingStream<UInt8, Error>, URLResponse)
}

/// A transport carried inside ``OpenAIExecutor/Configuration``.
///
/// The configuration must stay `Hashable`, while a transport is an arbitrary
/// value; this handle gives it an identity. Two handles are equal only when
/// they were created by the same `init`, so every model value that shares a
/// handle shares one executor, and a new handle gets a new executor.
///
/// Passing a transport to `OpenAILanguageModel(…, transport:)` wraps it in a
/// new handle. To build several model values on one executor, create the
/// handle once and pass the handle itself; it is used as is:
///
/// ```swift
/// let transport = OpenAITransportHandle(MyTransport())
/// let fast = OpenAILanguageModel(name: "gpt-6-luna", auth: auth, transport: transport)
/// let again = OpenAILanguageModel(name: "gpt-6-luna", auth: auth, transport: transport)
/// // fast and again share one executor.
/// ```
public struct OpenAITransportHandle: Hashable, Sendable, OpenAIHTTPTransport {
  private let identity: UUID
  /// The wrapped transport.
  public let transport: any OpenAIHTTPTransport

  public init(_ transport: any OpenAIHTTPTransport) {
    self.identity = UUID()
    self.transport = transport
  }

  /// `transport` itself when it is already a handle, else a new handle.
  static func reusing(_ transport: any OpenAIHTTPTransport) -> OpenAITransportHandle {
    (transport as? OpenAITransportHandle) ?? OpenAITransportHandle(transport)
  }

  public static func == (lhs: OpenAITransportHandle, rhs: OpenAITransportHandle) -> Bool {
    lhs.identity == rhs.identity
  }

  public func hash(into hasher: inout Hasher) {
    hasher.combine(identity)
  }

  // MARK: OpenAIHTTPTransport (forwards to the wrapped transport)

  public func data(for request: URLRequest) async throws -> (Data, URLResponse) {
    try await transport.data(for: request)
  }

  public func bytes(
    for request: URLRequest
  ) async throws -> (AsyncThrowingStream<UInt8, Error>, URLResponse) {
    try await transport.bytes(for: request)
  }
}

/// Adapts a public transport to the package-internal client seam.
struct HostTransportAdapter: HTTPTransport {
  let base: any OpenAIHTTPTransport

  func data(for request: URLRequest) async throws -> (Data, URLResponse) {
    try await base.data(for: request)
  }

  func bytes(
    for request: URLRequest
  ) async throws -> (AsyncThrowingStream<UInt8, Error>, URLResponse) {
    try await base.bytes(for: request)
  }
}

// MARK: - Scripted transport for host tests

/// A finite, scripted transport for tests: replies are served in order and
/// every request the executor sends is recorded.
///
/// ```swift
/// @_spi(Testing) import OpenAIForFoundationModels
///
/// let transport = ScriptedOpenAITransport(replies: [
///   .sse([
///     #"{"type":"response.output_text.delta","delta":"hi"}"#,
///     #"{"type":"response.completed","response":{"id":"resp_1","status":"completed"}}"#,
///   ]),
/// ])
/// let model = OpenAILanguageModel(
///   name: "gpt-6-luna",
///   auth: .apiKey("test"),
///   transport: transport
/// )
/// let session = LanguageModelSession(model: model)
/// _ = try await session.respond(to: "Hello")
/// let body = try await transport.requestJSON(at: 0)  // the Responses body
/// ```
@_spi(Testing)
public actor ScriptedOpenAITransport: OpenAIHTTPTransport {
  /// One scripted HTTP reply.
  public struct Reply: Sendable {
    public var statusCode: Int
    public var headers: [String: String]
    public var body: Data

    public init(statusCode: Int = 200, headers: [String: String] = [:], body: Data) {
      self.statusCode = statusCode
      self.headers = headers
      self.body = body
    }

    /// A `200` SSE stream: each payload (a Responses stream event as JSON)
    /// becomes one `data:` frame. End with a `response.completed` event, or
    /// the executor reports a truncated stream.
    public static func sse(_ payloads: [String], headers: [String: String] = [:]) -> Reply {
      var text = ""
      for payload in payloads {
        text += "data: \(payload)\n\n"
      }
      var all = headers
      if all["Content-Type"] == nil { all["Content-Type"] = "text/event-stream" }
      return Reply(statusCode: 200, headers: all, body: Data(text.utf8))
    }

    /// An HTTP error with an OpenAI-style JSON body
    /// (`{"error":{"message":…,"type":…,"code":…,"param":…}}`).
    public static func error(
      status: Int,
      body: String,
      headers: [String: String] = [:]
    ) -> Reply {
      Reply(statusCode: status, headers: headers, body: Data(body.utf8))
    }
  }

  /// Thrown when the executor asks for more replies than were scripted.
  public struct RepliesExhausted: Error, Sendable {
    public let requestCount: Int
  }

  private var pending: [Reply]
  private var recorded: [URLRequest] = []

  public init(replies: [Reply] = []) {
    self.pending = replies
  }

  /// Appends a reply to the end of the script.
  public func enqueue(_ reply: Reply) {
    pending.append(reply)
  }

  /// Every request the executor sent, in order.
  public var requests: [URLRequest] { recorded }

  /// The raw JSON bodies of every request, in order.
  public var requestBodies: [Data] { recorded.map { $0.httpBody ?? Data() } }

  /// Replies that have not been served yet.
  public var remainingReplyCount: Int { pending.count }

  /// The JSON object sent as the body of request `index`.
  ///
  /// The dictionary is built from the recorded bytes on each call.
  public func requestJSON(at index: Int) throws -> [String: any Sendable] {
    let body = recorded[index].httpBody ?? Data()
    let object = try JSONSerialization.jsonObject(with: body)
    guard let dictionary = object as? [String: Any] else {
      throw CocoaError(.propertyListReadCorrupt)
    }
    return Self.sendable(dictionary)
  }

  // MARK: OpenAIHTTPTransport

  public func data(for request: URLRequest) async throws -> (Data, URLResponse) {
    let reply = try next(for: request)
    return (reply.body, Self.response(for: request, reply: reply))
  }

  public func bytes(
    for request: URLRequest
  ) async throws -> (AsyncThrowingStream<UInt8, Error>, URLResponse) {
    let reply = try next(for: request)
    let body = reply.body
    let stream = AsyncThrowingStream<UInt8, Error> { continuation in
      for byte in body {
        continuation.yield(byte)
      }
      continuation.finish()
    }
    return (stream, Self.response(for: request, reply: reply))
  }

  // MARK: Private

  private func next(for request: URLRequest) throws -> Reply {
    recorded.append(request)
    guard !pending.isEmpty else {
      throw RepliesExhausted(requestCount: recorded.count)
    }
    return pending.removeFirst()
  }

  private static func response(for request: URLRequest, reply: Reply) -> URLResponse {
    HTTPURLResponse(
      url: request.url ?? OpenAILanguageModel.defaultBaseURL,
      statusCode: reply.statusCode,
      httpVersion: "HTTP/1.1",
      headerFields: reply.headers
    )!
  }

  /// `JSONSerialization` yields Foundation containers; rebuild them from
  /// Sendable Swift values so the dictionary can leave the actor.
  private static func sendable(_ dictionary: [String: Any]) -> [String: any Sendable] {
    var out: [String: any Sendable] = [:]
    for (key, value) in dictionary {
      out[key] = sendable(value)
    }
    return out
  }

  private static func sendable(_ value: Any) -> any Sendable {
    switch value {
    case let dictionary as [String: Any]:
      return sendable(dictionary)
    case let array as [Any]:
      return array.map { sendable($0) }
    case let string as String:
      return string
    case let number as NSNumber:
      switch String(cString: number.objCType) {
      case "c", "B": return number.boolValue
      case "d", "f": return number.doubleValue
      default: return number.intValue
      }
    default:
      // NSNull
      return Optional<String>.none as any Sendable
    }
  }
}

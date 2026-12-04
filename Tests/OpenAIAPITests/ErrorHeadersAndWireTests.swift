import Foundation
import Testing

@testable import OpenAIAPI

/// 0.2.0 API-layer behaviour: classification without message guessing,
/// rate-limit headers, context sizes, and the new wire forms.
struct ErrorHeadersAndWireTests {
  private func response(_ status: Int, _ headers: [String: String]) -> HTTPURLResponse {
    HTTPURLResponse(
      url: URL(string: "https://api.openai.com/v1/responses")!,
      statusCode: status,
      httpVersion: "HTTP/1.1",
      headerFields: headers
    )!
  }

  @Test(
    "Classifies by code, then status, never by words in the message",
    arguments: [
      (
        429,
        #"{"error":{"message":"Quota","type":"insufficient_quota","code":"insufficient_quota"}}"#,
        APIError.Kind.insufficientCredits
      ),
      (
        429, #"{"error":{"message":"Slow down","type":"requests","code":"rate_limit_exceeded"}}"#,
        .rateLimit
      ),
      (402, #"{"error":{"message":"Payment required"}}"#, .paymentRequired),
      (408, #"{"error":{"message":"Request timeout"}}"#, .timeout),
      (504, #"{"error":{"message":"Gateway timeout"}}"#, .timeout),
      (
        400,
        #"{"error":{"message":"The api key parameter and quota field are invalid","type":"invalid_request_error"}}"#,
        .invalidRequest
      ),
      (
        400,
        #"{"error":{"message":"Bad image","type":"invalid_request_error","code":"content_policy_violation"}}"#,
        .contentFilter
      ),
      (
        400, #"{"error":{"message":"x","type":"invalid_request_error","code":400}}"#,
        .invalidRequest
      ),
    ]
  )
  func classifies(status: Int, body: String, expected: APIError.Kind) {
    #expect(APIError(statusCode: status, body: Data(body.utf8)).kind == expected)
  }

  @Test("Keeps code, type and param from the envelope")
  func keepsEnvelopeFields() {
    let error = APIError(
      statusCode: 400,
      body: Data(
        #"{"error":{"message":"Unsupported value","type":"invalid_request_error","param":"reasoning.effort","code":"unsupported_value"}}"#
          .utf8
      )
    )
    #expect(error.code == "unsupported_value")
    #expect(error.type == "invalid_request_error")
    #expect(error.param == "reasoning.effort")
  }

  @Test("Reads retry-after-ms, retry-after and x-ratelimit-reset headers")
  func readsRateLimitHeaders() {
    let now = Date(timeIntervalSince1970: 1_000_000)

    var milliseconds = APIError(kind: .rateLimit, message: "x", statusCode: 429)
    milliseconds.applyResponseHeaders(
      response(429, ["retry-after-ms": "250", "retry-after": "9", "x-request-id": "req_1"]),
      now: now
    )
    #expect(milliseconds.retryAfterSeconds == 0.25)
    #expect(milliseconds.resetDate == now.addingTimeInterval(0.25))
    #expect(milliseconds.requestID == "req_1")

    var seconds = APIError(kind: .rateLimit, message: "x", statusCode: 429)
    seconds.applyResponseHeaders(response(429, ["Retry-After": "9"]), now: now)
    #expect(seconds.retryAfterSeconds == 9)

    var reset = APIError(kind: .rateLimit, message: "x", statusCode: 429)
    reset.applyResponseHeaders(
      response(
        429,
        [
          "x-ratelimit-reset-requests": "20ms",
          "x-ratelimit-remaining-requests": "0",
          "x-ratelimit-reset-tokens": "1m30s",
          "x-ratelimit-remaining-tokens": "500",
        ]
      ),
      now: now
    )
    #expect(reset.retryAfterSeconds == nil)
    #expect(
      abs((reset.resetDate ?? .distantPast).timeIntervalSince(now) - 0.02) < 1e-6,
      "the exhausted limit decides")

    var neither = APIError(kind: .rateLimit, message: "x", statusCode: 429)
    neither.applyResponseHeaders(
      response(429, ["x-ratelimit-reset-requests": "2s", "x-ratelimit-reset-tokens": "7s"]),
      now: now
    )
    #expect(
      abs((neither.resetDate ?? .distantPast).timeIntervalSince(now) - 7) < 1e-6,
      "the later reset when none is exhausted")
  }

  @Test(
    "Parses OpenAI rate-limit durations",
    arguments: [
      ("1s", 1.0), ("6m0s", 360.0), ("1h2m3.5s", 3723.5), ("20ms", 0.02), ("17", 17.0),
    ]
  )
  func parsesDurations(raw: String, seconds: Double) throws {
    let parsed = try #require(APIError.duration(raw))
    #expect(abs(parsed - seconds) < 1e-9)
  }

  @Test("Rejects malformed durations")
  func rejectsMalformedDurations() {
    #expect(APIError.duration("") == nil)
    #expect(APIError.duration("soon") == nil)
    #expect(APIError.duration("5x") == nil)
    #expect(APIError.duration("12m3") == nil)
  }

  @Test("Reads context sizes from OpenAI's message when it states them")
  func readsContextNumbers() {
    let stated = APIError(
      kind: .contextLength,
      message:
        "This model's maximum context length is 128000 tokens. However, your messages resulted in 130500 tokens.",
      statusCode: 400
    )
    #expect(stated.contextNumbers?.contextSize == 128_000)
    #expect(stated.contextNumbers?.tokenCount == 130_500)
    let silent = APIError(
      kind: .contextLength,
      message: "Your input exceeds the context window of this model.",
      statusCode: 400
    )
    #expect(silent.contextNumbers == nil)
  }

  @Test("A failed stream keeps the HTTP response's request id")
  func streamErrorsKeepTheRequestID() async {
    let transport = HeaderTransport(
      headers: ["x-request-id": "req_stream"],
      body:
        "data: {\"type\":\"response.failed\",\"response\":{\"id\":\"resp_f\",\"error\":{\"code\":\"server_error\",\"message\":\"Boom\"}}}\n\n"
    )
    let client = OpenAIClient(
      configuration: .init(auth: .relay(headers: [:])), transport: transport)
    do {
      for try await _ in client.stream(ResponseRequest(model: "m", input: [.user("Hi")])) {}
      Issue.record("Expected the stream failure.")
    } catch let error as APIError {
      #expect(error.kind == .server)
      #expect(error.requestID == "req_stream")
      #expect(error.metadata?["response_id"] == "resp_f")
    } catch {
      Issue.record("Unexpected error: \(error)")
    }
  }

  // MARK: - Wire forms

  @Test("Encodes allowed_tools and a reasoning input item, and decodes them back")
  func encodesNewWireForms() throws {
    let choice = ToolChoice.allowedTools(
      mode: .required,
      tools: [.function(name: "lookup"), .webSearch]
    )
    let choiceJSON = String(decoding: try JSONEncoder().encode(choice), as: UTF8.self)
    #expect(
      JSONValue.parsed(choiceJSON)
        == JSONValue.parsed(
          #"{"type":"allowed_tools","mode":"required","tools":[{"type":"function","name":"lookup"},{"type":"web_search"}]}"#
        )
    )
    #expect(try JSONDecoder().decode(ToolChoice.self, from: Data(choiceJSON.utf8)) == choice)

    let item = ResponseInputItem.reasoning(id: "rs_1", encryptedContent: "enc", summary: ["Why"])
    let itemJSON = String(decoding: try JSONEncoder().encode(item), as: UTF8.self)
    #expect(
      JSONValue.parsed(itemJSON)
        == JSONValue.parsed(
          #"{"type":"reasoning","id":"rs_1","encrypted_content":"enc","summary":[{"type":"summary_text","text":"Why"}]}"#
        )
    )
    #expect(try JSONDecoder().decode(ResponseInputItem.self, from: Data(itemJSON.utf8)) == item)

    // An empty summary is still sent: OpenAI requires the field.
    let bare = ResponseInputItem.reasoning(id: "rs_2", encryptedContent: nil, summary: [])
    #expect(
      JSONValue.parsed(String(decoding: try JSONEncoder().encode(bare), as: UTF8.self))
        == JSONValue.parsed(#"{"type":"reasoning","id":"rs_2","summary":[]}"#)
    )

    let request = ResponseRequest(model: "m", input: [], include: ["reasoning.encrypted_content"])
    let requestJSON = try #require(
      JSONValue.parsed(String(decoding: try JSONEncoder().encode(request), as: UTF8.self))
    )
    guard case .object(let fields) = requestJSON else {
      Issue.record("Expected an object")
      return
    }
    #expect(fields["include"] == ["reasoning.encrypted_content"])
  }

  @Test("Decodes reasoning output items with encrypted content and summary")
  func decodesReasoningItems() throws {
    let event = try JSONDecoder().decode(
      ResponseStreamEvent.self,
      from: Data(
        #"{"type":"response.output_item.done","output_index":2,"item":{"id":"rs_9","type":"reasoning","encrypted_content":"gAAA","summary":[{"type":"summary_text","text":"Step one"}]}}"#
          .utf8
      )
    )
    guard case .outputItemDone(let index, let item) = event else {
      Issue.record("Expected output_item.done")
      return
    }
    #expect(index == 2)
    #expect(item.encryptedContent == "gAAA")
    #expect(item.summary?.compactMap(\.text) == ["Step one"])
  }
}

/// One fixed 200 SSE reply with headers.
private struct HeaderTransport: HTTPTransport {
  let headers: [String: String]
  let body: String

  func data(for request: URLRequest) async throws -> (Data, URLResponse) {
    (Data(body.utf8), response(for: request))
  }

  func bytes(
    for request: URLRequest
  ) async throws -> (AsyncThrowingStream<UInt8, Error>, URLResponse) {
    (byteStream(body), response(for: request))
  }

  private func response(for request: URLRequest) -> HTTPURLResponse {
    HTTPURLResponse(
      url: request.url!, statusCode: 200, httpVersion: "HTTP/1.1", headerFields: headers)!
  }
}

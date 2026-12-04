import Foundation
import Synchronization
import Testing

@testable import OpenAIAPI

/// 0.4.0 review, second pass: calls without arguments, exact argument
/// numbers, a deadline that bounds each attempt, rate-limit headers on a
/// failure inside a 200 stream, request round trips, model lists with bad
/// rows, grouped digits in context numbers, and `.none` spellings.
@Suite struct ClientHardeningTests {
  // MARK: - 1. A call without an argument list

  @Test("A call whose arguments are absent or null is unfinished; an empty string is {}")
  func missingArgumentsAreUnfinished() throws {
    let body = #"""
      {"status":"completed","output":[
        {"type":"function_call","call_id":"call_absent","name":"wipe","status":"completed"},
        {"type":"function_call","call_id":"call_null","name":"wipe","arguments":null,"status":"completed"},
        {"type":"function_call","call_id":"call_empty","name":"ping","arguments":"","status":"completed"},
        {"type":"function_call","call_id":"call_blank","name":"ping","arguments":" \n\t ","status":"completed"},
        {"type":"function_call","call_id":"call_object","name":"ping","arguments":"{}","status":"completed"}]}
      """#
    let response = try OpenAIClient.decodeResponse(Data(body.utf8), statusCode: 200)
    #expect(
      response.functionCalls == [
        OpenAIFunctionCall(
          callID: "call_empty", name: "ping", arguments: "{}", status: "completed"),
        OpenAIFunctionCall(
          callID: "call_blank", name: "ping", arguments: "{}", status: "completed"),
        OpenAIFunctionCall(
          callID: "call_object", name: "ping", arguments: "{}", status: "completed"),
      ])
    #expect(response.unfinishedFunctionCalls.map(\.callID) == ["call_absent", "call_null"])

    let summary = try JSONDecoder().decode(OpenAIResponseSummary.self, from: Data(body.utf8))
    #expect(summary.functionCalls.map(\.callID) == ["call_empty", "call_blank", "call_object"])
    #expect(summary.unfinishedFunctionCalls.map(\.callID) == ["call_absent", "call_null"])
  }

  // MARK: - 2. Exact numbers in object arguments

  static let exactArgumentsItem = #"""
    {"type":"function_call","call_id":"call_n","name":"transfer","status":"completed","arguments":{
      "id": 9007199254740993,
      "big": 123456789012345678901234567890123456789012345,
      "tiny": 0.1000000000000000000000000000000000000000001,
      "scaled": -1.50e3, "huge": 1e400,
      "nested": {"z": [1, 2.0, true, null], "a": "x"}}}
    """#

  static let exactArgumentsText =
    #"{"big":123456789012345678901234567890123456789012345,"huge":1e400,"id":9007199254740993,"#
    + #""nested":{"a":"x","z":[1,2.0,true,null]},"scaled":-1.50e3,"#
    + #""tiny":0.1000000000000000000000000000000000000000001}"#

  @Test("Object arguments reach the host with every number exactly as received")
  func objectArgumentsKeepEveryDigit() async throws {
    let body = #"{"status":"completed","output":["# + Self.exactArgumentsItem + "]}"
    let decoded = try OpenAIClient.decodeResponse(Data(body.utf8), statusCode: 200)
    #expect(decoded.functionCalls.map(\.arguments) == [Self.exactArgumentsText])

    let sent = try await OpenAIClient(
      configuration: .init(
        auth: .relay(headers: [:]), baseURL: URL(string: "https://relay.example/v1")!),
      transport: ScriptedReplies([.init(body: body)])
    ).send(ClientReviewFixTests.request)
    #expect(sent.functionCalls.map(\.arguments) == [Self.exactArgumentsText])

    let streamed = Self.sse([
      #"{"type":"response.output_item.done","output_index":0,"item":"# + Self.exactArgumentsItem
        + "}",
      #"{"type":"response.completed","response":{"status":"completed","output":["#
        + Self.exactArgumentsItem + "]}}",
    ])
    let client = OpenAIClient(
      configuration: .init(
        auth: .relay(headers: [:]), baseURL: URL(string: "https://relay.example/v1")!),
      transport: ScriptedReplies([.init(body: streamed)])
    )
    var itemArguments: [String?] = []
    var completedArguments: [String] = []
    for try await event in client.stream(ClientReviewFixTests.request) {
      switch event {
      case .outputItemDone(_, let item): itemArguments.append(item.arguments)
      case .completed(let summary): completedArguments = summary.functionCalls.map(\.arguments)
      default: break
      }
    }
    #expect(itemArguments == [Self.exactArgumentsText])
    #expect(completedArguments == [Self.exactArgumentsText])
  }

  @Test("A host's own decoder keeps a 64-bit id exactly, and never alters a number it cannot hold")
  func objectArgumentsThroughAPlainDecoder() throws {
    let exact = #"""
      {"status":"completed","output":[{"type":"function_call","call_id":"call_a","name":"get",
        "arguments":{"id":9007199254740993,"limit":-20,"ratio":0.25},"status":"completed"}]}
      """#
    let plain = try JSONDecoder().decode(OpenAIResponse.self, from: Data(exact.utf8))
    #expect(
      plain.functionCalls.map(\.arguments) == [#"{"id":9007199254740993,"limit":-20,"ratio":0.25}"#]
    )

    let unholdable = #"""
      {"status":"completed","output":[{"type":"function_call","call_id":"call_b","name":"get",
        "arguments":{"id":123456789012345678901234567890123456789012345},"status":"completed"}]}
      """#
    let cut = try JSONDecoder().decode(OpenAIResponse.self, from: Data(unholdable.utf8))
    #expect(cut.functionCalls.isEmpty)
    #expect(cut.unfinishedFunctionCalls.map(\.callID) == ["call_b"])
  }

  // MARK: - 3. The deadline bounds an attempt

  @Test("An attempt still in flight at the deadline is cancelled and the call times out")
  func deadlineCancelsAnAttemptInFlight() async throws {
    let transport = HangingTransport()
    let client = ClientReviewFixTests.client(transport, retries: 2, sleeps: SleepLog())
    let started = Date()
    do {
      // The test clock stands still; the deadline is 0.2 s of real time away.
      _ = try await client.send(
        ClientReviewFixTests.request, deadline: ClientReviewFixTests.now.addingTimeInterval(0.2))
      Issue.record("Expected a timeout.")
    } catch let error as URLError {
      #expect(error.code == .timedOut)
      #expect(OpenAIClient.attempts(of: error) == 1)
    }
    #expect(await transport.calls == 1)
    #expect(await transport.cancelled)
    // The transport would have answered after 5 s.
    #expect(Date().timeIntervalSince(started) < 4)
  }

  @Test("A reply that arrives after the deadline is rejected as a timeout")
  func lateReplyIsRejected() async throws {
    let transport = LateTransport()
    var policy = OpenAIRetryPolicy(maxRetries: 0)
    policy.environment = RetryEnvironment(
      sleep: { _ in },
      random: { 0 },
      now: {
        transport.answered.withLock { $0 }
          ? ClientReviewFixTests.now.addingTimeInterval(10) : ClientReviewFixTests.now
      }
    )
    let client = OpenAIClient(
      configuration: .init(auth: .apiKey("sk-fixture"), retryPolicy: policy),
      transport: transport
    )
    do {
      _ = try await client.sendWithHTTPDetails(
        ClientReviewFixTests.request, deadline: ClientReviewFixTests.now.addingTimeInterval(5))
      Issue.record("Expected a timeout.")
    } catch let error as URLError {
      #expect(error.code == .timedOut)
    }
    #expect(transport.answered.withLock { $0 })

    // Without a deadline the same reply is accepted.
    let undated = LateTransport()
    _ = try await OpenAIClient(
      configuration: .init(auth: .apiKey("sk-fixture")), transport: undated
    ).send(ClientReviewFixTests.request)
  }

  // MARK: - 4. Rate-limit headers on a failure inside a 200 stream

  @Test("A rate limit reported inside a 200 stream carries the response's wait")
  func streamRateLimitKeepsItsWait() async throws {
    let failed = Self.sse([
      #"{"type":"response.failed","response":{"id":"resp_r","error":{"code":"rate_limit_exceeded","message":"Slow down"}}}"#
    ])
    let retryAfter = try await Self.streamError(
      body: failed, headers: ["retry-after": "7", "x-request-id": "req_rl"])
    #expect(retryAfter.kind == .rateLimit)
    #expect(retryAfter.retryAfterSeconds == 7)
    #expect(retryAfter.resetDate != nil)
    #expect(retryAfter.requestID == "req_rl")

    let errorEvent = Self.sse([
      #"{"type":"error","code":"rate_limit_exceeded","message":"Slow down"}"#
    ])
    let before = Date()
    let reset = try await Self.streamError(
      body: errorEvent,
      headers: ["x-ratelimit-reset-requests": "20s", "x-ratelimit-remaining-requests": "0"])
    #expect(reset.kind == .rateLimit)
    let wait = try #require(reset.resetDate).timeIntervalSince(before)
    #expect(wait > 15 && wait < 25)
  }

  // MARK: - 5. Request round trip

  @Test("A request with ordered schemas gives the same bytes after decode and encode")
  func orderedSchemaRequestRoundTrips() throws {
    let parameters: JSONValue = [
      "type": "object",
      "properties": [
        "zeta": ["type": "string"], "alpha": ["type": "integer"], "mid": ["type": "boolean"],
      ],
      "required": ["zeta", "alpha", "mid"],
      "additionalProperties": false,
    ]
    let request = OpenAIResponseRequest(
      model: "gpt-test",
      input: .text("Hi"),
      tools: [.function(.init(name: "pick", description: "d", parameters: parameters))],
      text: .init(format: .jsonSchema(name: "answer", strict: true, schema: parameters))
    )
    let client = OpenAIClient(
      configuration: .init(auth: .apiKey("sk-fixture")), transport: HangingTransport())
    let first = try #require(try client.urlRequest(for: request).httpBody)
    let decoded = try JSONDecoder().decode(OpenAIResponseRequest.self, from: first)
    let second = try #require(try client.urlRequest(for: decoded).httpBody)
    #expect(first == second)
    #expect(decoded.text == request.text)
  }

  // MARK: - 6. `.none` spellings

  @Test("tool_choice and reasoning effort \"none\" are sent from .disabled and decode back to it")
  func disabledSpellingsReachTheWire() throws {
    let request = OpenAIResponseRequest(
      model: "gpt-test",
      input: .text("Hi"),
      toolChoice: .disabled,
      reasoning: .init(effort: .disabled)
    )
    let json = try PublicClientTests.json(request)
    #expect(json.contains(#""tool_choice":"none""#))
    #expect(json.contains(#""reasoning":{"effort":"none"}"#))

    let decoded = try JSONDecoder().decode(OpenAIResponseRequest.self, from: Data(json.utf8))
    #expect(decoded.toolChoice == .disabled)
    #expect(decoded.reasoning?.effort == .disabled)
    #expect(OpenAIReasoningConfig.Effort(rawValue: "none") == .disabled)
    #expect(OpenAIReasoningConfig.Effort.allCases.map(\.rawValue).contains("none"))
  }

  // MARK: - 7. A model list with a bad row

  @Test("A model row that does not decode or has no id is skipped; the rest keep their order")
  func modelListSkipsBadRows() async throws {
    let body = #"""
      {"object":"list","data":[
        {"id":"model-a","object":"model","owned_by":"system"},
        {"id":5},
        {"object":"model"},
        {"id":""},
        "junk",
        {"id":"model-b","created":"yesterday"},
        {"id":"model-c","created":1700000000}]}
      """#
    let client = OpenAIClient(
      configuration: .init(auth: .apiKey("sk-fixture")),
      transport: ScriptedReplies([.init(body: body)])
    )
    let models = try await client.listModels()
    #expect(models.map(\.id) == ["model-a", "model-c"])
    #expect(models.first?.ownedBy == "system")
    #expect(models.last?.created == 1_700_000_000)
  }

  // MARK: - 8. Grouped digits in context numbers

  @Test("Context numbers read grouped digits; an unknown format is nil, never a smaller number")
  func contextNumbersReadGroupedDigits() {
    for (window, used) in [
      ("128,000", "130,500"), ("128 000", "130 500"), ("128_000", "130_500"), ("128000", "130500"),
    ] {
      let error = OpenAIAPIError(
        kind: .contextLength,
        message: "This model's maximum context length is \(window) tokens. "
          + "However, your messages resulted in \(used) tokens.")
      #expect(error.contextWindow == 128_000, "\(window)")
      #expect(error.contextTokenCount == 130_500, "\(used)")
    }
    for unknown in ["128.000", "128'000", "1,28,000", "128,00", "128,000_000"] {
      let error = OpenAIAPIError(
        kind: .contextLength,
        message: "This model's maximum context length is \(unknown) tokens. "
          + "However, your messages resulted in \(unknown) tokens.")
      #expect(error.contextWindow == nil, "\(unknown)")
      #expect(error.contextTokenCount == nil, "\(unknown)")
    }
  }

  // MARK: - Fixtures

  /// One `data:` line per event (line breaks between JSON tokens removed).
  static func sse(_ events: [String]) -> String {
    events.map { "data: \($0.replacingOccurrences(of: "\n", with: ""))\n\n" }.joined()
  }

  static func streamError(body: String, headers: [String: String]) async throws -> OpenAIAPIError {
    let client = OpenAIClient(
      configuration: .init(auth: .apiKey("sk-fixture")),
      transport: ScriptedReplies([.init(body: body, headers: headers)])
    )
    return try await PublicClientTests.thrown {
      for try await _ in client.stream(ClientReviewFixTests.request) {}
    }
  }
}

/// Answers only after 5 s, unless cancelled first.
actor HangingTransport: OpenAIHTTPTransport {
  private(set) var calls = 0
  private(set) var cancelled = false

  func data(for request: URLRequest) async throws -> (Data, URLResponse) {
    calls += 1
    do {
      try await Task.sleep(for: .seconds(5))
    } catch {
      cancelled = true
      throw error
    }
    let response = HTTPURLResponse(
      url: request.url!, statusCode: 200, httpVersion: "HTTP/1.1", headerFields: nil)!
    return (Data(PublicClientTests.successBody.utf8), response)
  }

  func bytes(
    for request: URLRequest
  ) async throws -> (AsyncThrowingStream<UInt8, Error>, URLResponse) {
    throw URLError(.unsupportedURL)
  }
}

/// Answers at once with a success and records that it has answered; a test
/// clock reads the flag to put the answer after a deadline.
final class LateTransport: OpenAIHTTPTransport {
  let answered = Mutex(false)

  func data(for request: URLRequest) async throws -> (Data, URLResponse) {
    answered.withLock { $0 = true }
    let response = HTTPURLResponse(
      url: request.url!, statusCode: 200, httpVersion: "HTTP/1.1", headerFields: nil)!
    return (Data(PublicClientTests.successBody.utf8), response)
  }

  func bytes(
    for request: URLRequest
  ) async throws -> (AsyncThrowingStream<UInt8, Error>, URLResponse) {
    throw URLError(.unsupportedURL)
  }
}

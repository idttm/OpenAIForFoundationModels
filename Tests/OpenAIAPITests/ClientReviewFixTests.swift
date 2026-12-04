import Foundation
import Testing

@testable import OpenAIAPI

/// 0.4.0 review: where a key may go, which calls are safe to run, lenient
/// call decoding, opt-in retries, citation units, replay items, lossless
/// request decoding, context numbers and reply descriptions.
@Suite struct ClientReviewFixTests {
  // MARK: - 1. Endpoint rule

  @Test("An API key bound for a custom HTTPS host is refused before the transport is called")
  func keyToCustomHostIsRefused() async throws {
    let transport = ScriptedReplies([.init(body: PublicClientTests.successBody)])
    let client = OpenAIClient(
      configuration: .init(
        auth: .apiKey("sk-fixture-secret"),
        baseURL: URL(string: "https://relay.example/v1")!
      ),
      transport: transport
    )

    await #expect(throws: OpenAIEndpointError.self) {
      _ = try await client.send(Self.request)
    }
    await #expect(throws: OpenAIEndpointError.self) {
      _ = try await client.sendWithHTTPDetails(Self.request)
    }
    await #expect(throws: OpenAIEndpointError.self) {
      for try await _ in client.stream(Self.request) {}
    }
    await #expect(throws: OpenAIEndpointError.self) {
      _ = try await client.listModels()
    }
    #expect(throws: OpenAIEndpointError.self) {
      _ = try client.urlRequest(for: Self.request)
    }
    #expect(await transport.requests.isEmpty)
  }

  @Test("An API key over plain HTTP, even to OpenAI's host, is refused")
  func keyOverHTTPIsRefused() {
    for url in ["http://api.openai.com/v1", "https://user:pw@api.openai.com/v1"] {
      let configuration = OpenAIClient.Configuration(
        auth: .apiKey("sk-fixture"), baseURL: URL(string: url)!)
      #expect(throws: OpenAIEndpointError.self) { try configuration.validate() }
    }
    let openAI = OpenAIClient.Configuration(auth: .apiKey("sk-fixture"))
    #expect(throws: Never.self) { try openAI.validate() }
  }

  @Test("The relay mode sends the host's headers and no Authorization of the package's")
  func relaySendsHostHeaders() async throws {
    let transport = ScriptedReplies([.init(body: PublicClientTests.successBody)])
    let client = OpenAIClient(
      configuration: .init(
        auth: .relay(headers: [
          "X-Relay-Session": "session-fixture",
          "Authorization": "Bearer smuggled",
          "Cookie": "c=1",
          "X-Trace": "a\r\nInjected: yes",
        ]),
        baseURL: URL(string: "https://relay.example/v1")!
      ),
      transport: transport
    )

    _ = try await client.send(Self.request, headers: ["Authorization": "Bearer extra"])

    let sent = try #require(await transport.requests.first)
    #expect(sent.url?.absoluteString == "https://relay.example/v1/responses")
    #expect(sent.value(forHTTPHeaderField: "X-Relay-Session") == "session-fixture")
    #expect(sent.value(forHTTPHeaderField: "Authorization") == nil)
    #expect(sent.value(forHTTPHeaderField: "Cookie") == nil)
    #expect(sent.value(forHTTPHeaderField: "X-Trace") == "aInjected: yes")
    #expect(sent.value(forHTTPHeaderField: "Content-Type") == "application/json")
    let built = try client.urlRequest(for: Self.request)
    #expect(sent.allHTTPHeaderFields == built.allHTTPHeaderFields)
    #expect(sent.httpBody == built.httpBody)
    let auth = OpenAIClient.Configuration.Auth.relay(headers: ["X-Relay-Session": "session-fixture"]
    )
    #expect(!String(describing: auth).contains("session-fixture"))
    #expect(String(describing: auth).contains("X-Relay-Session"))
  }

  @Test("A relay, and .none, may use HTTPS or loopback HTTP only")
  func relayURLRule() {
    let allowed = ["https://relay.example/v1", "http://localhost:8080/v1", "http://127.0.0.1/v1"]
    let refused = [
      "http://relay.example/v1", "ftp://relay.example/v1", "https://u:p@relay.example",
    ]
    for auth in [OpenAIClient.Configuration.Auth.none, .relay(headers: ["X-A": "1"])] {
      for url in allowed {
        let configuration = OpenAIClient.Configuration(auth: auth, baseURL: URL(string: url)!)
        #expect(throws: Never.self) { try configuration.validate() }
      }
      for url in refused {
        let configuration = OpenAIClient.Configuration(auth: auth, baseURL: URL(string: url)!)
        #expect(throws: OpenAIEndpointError.self) { try configuration.validate() }
      }
    }
    #expect(OpenAIClient.Configuration.Auth.none == .relay(headers: [:]))
  }

  // MARK: - 2. Unfinished function calls

  @Test("An incomplete response's unfinished call is not runnable, but is reachable")
  func unfinishedCallIsNotRunnable() throws {
    let body = #"""
      {"id":"resp_cut","status":"incomplete","incomplete_details":{"reason":"max_output_tokens"},
       "output":[{"type":"function_call","id":"fc_1","call_id":"call_1","name":"delete_file",
                  "arguments":"{\"path\":\"/tm","status":"in_progress"}]}
      """#
    let response = try JSONDecoder().decode(OpenAIResponse.self, from: Data(body.utf8))
    #expect(response.functionCalls.isEmpty)
    #expect(
      response.unfinishedFunctionCalls == [
        OpenAIFunctionCall(
          id: "fc_1", callID: "call_1", name: "delete_file", arguments: #"{"path":"/tm"#,
          status: "in_progress")
      ])

    let summary = try JSONDecoder().decode(OpenAIResponseSummary.self, from: Data(body.utf8))
    #expect(summary.functionCalls.isEmpty)
    #expect(summary.unfinishedFunctionCalls.map(\.callID) == ["call_1"])
  }

  @Test("In a completed response, an item that is not completed is not runnable")
  func unfinishedItemInCompletedResponse() throws {
    let body = #"""
      {"status":"completed","output":[
        {"type":"function_call","call_id":"call_a","name":"a","arguments":"{}","status":"completed"},
        {"type":"function_call","call_id":"call_b","name":"b","arguments":"{","status":"incomplete"},
        {"type":"function_call","call_id":"call_c","name":"c","arguments":"{}"}]}
      """#
    let response = try JSONDecoder().decode(OpenAIResponse.self, from: Data(body.utf8))
    #expect(response.functionCalls.map(\.callID) == ["call_a", "call_c"])
    #expect(response.unfinishedFunctionCalls.map(\.callID) == ["call_b"])
  }

  // MARK: - 3. Object arguments, missing call id

  @Test("Object arguments decode as sorted JSON text; a call without an id is never run")
  func mixedCallBatchDecodes() throws {
    let body = #"""
      {"status":"completed","output":[
        {"type":"function_call","call_id":"call_1","name":"lookup","arguments":"{\"q\":\"x\"}","status":"completed"},
        {"type":"function_call","call_id":"call_2","name":"plot","arguments":{"y":[1,2],"x":"a"},"status":"completed"},
        {"type":"function_call","name":"orphan","arguments":"{}","status":"completed"}],
       "usage":{"input_tokens":12,"output_tokens":7,"total_tokens":19}}
      """#
    let response = try JSONDecoder().decode(OpenAIResponse.self, from: Data(body.utf8))
    #expect(
      response.functionCalls == [
        OpenAIFunctionCall(
          callID: "call_1", name: "lookup", arguments: #"{"q":"x"}"#, status: "completed"),
        OpenAIFunctionCall(
          callID: "call_2", name: "plot", arguments: #"{"x":"a","y":[1,2]}"#, status: "completed"),
      ])
    #expect(response.unfinishedFunctionCalls.isEmpty)
    #expect(response.output.count == 3)
    #expect(response.output[2].callID == nil)
    #expect(response.usage?.inputTokens == 12)
    #expect(response.usage?.totalTokens == 19)
  }

  // MARK: - 4. Opt-in retries

  @Test("503 then 200 succeeds on the second attempt")
  func retriesA503() async throws {
    let sleeps = SleepLog()
    let transport = ScriptedReplies([
      .init(status: 503, body: #"{"error":{"message":"busy","type":"server_error"}}"#),
      .init(body: PublicClientTests.successBody),
    ])
    let client = Self.client(transport, retries: 2, sleeps: sleeps)

    let response = try await client.send(Self.request)
    #expect(response.id == "resp_fixture_1")
    #expect(await transport.requests.count == 2)
    #expect(await sleeps.waits == [0.5])
  }

  @Test("A 429 with retry-after waits what the server asked")
  func retriesA429AfterItsWait() async throws {
    let sleeps = SleepLog()
    let transport = ScriptedReplies([
      .init(
        status: 429,
        body:
          #"{"error":{"message":"slow down","type":"rate_limit_error","code":"rate_limit_exceeded"}}"#,
        headers: ["retry-after": "3"]),
      .init(body: PublicClientTests.successBody),
    ])
    let client = Self.client(transport, retries: 2, sleeps: sleeps)

    let reply = try await client.sendWithHTTPDetails(Self.request)
    #expect(reply.statusCode == 200)
    #expect(await sleeps.waits == [3])
    #expect(await transport.requests.count == 2)
  }

  @Test("A 401 is not retried, and the error says one attempt")
  func doesNotRetryA401() async throws {
    let sleeps = SleepLog()
    let transport = ScriptedReplies([
      .init(status: 401, body: #"{"error":{"message":"bad key","type":"authentication_error"}}"#),
      .init(body: PublicClientTests.successBody),
    ])
    let client = Self.client(transport, retries: 2, sleeps: sleeps)

    let error = try await PublicClientTests.thrown { _ = try await client.send(Self.request) }
    #expect(error.kind == .authentication)
    #expect(error.attempts == 1)
    #expect(OpenAIClient.attempts(of: error) == 1)
    #expect(await transport.requests.count == 1)
    #expect(await sleeps.waits.isEmpty)
  }

  @Test("Exhausted retries report every attempt")
  func reportsAttemptsWhenExhausted() async throws {
    let busy = ScriptedReplies.Reply(status: 503, body: "busy")
    let transport = ScriptedReplies([busy, busy, busy, busy])
    let client = Self.client(transport, retries: 2, sleeps: SleepLog())

    let error = try await PublicClientTests.thrown { _ = try await client.send(Self.request) }
    #expect(error.statusCode == 503)
    #expect(error.attempts == 3)
    #expect(await transport.requests.count == 3)
  }

  @Test("A dropped connection is retried; a final one carries its attempts")
  func retriesALostConnection() async throws {
    let recovers = FailingTransport(failures: 1, then: PublicClientTests.successBody)
    let client = Self.client(recovers, retries: 2, sleeps: SleepLog())
    _ = try await client.send(Self.request)
    #expect(await recovers.calls == 2)

    let never = FailingTransport(failures: 10, then: "")
    let failing = Self.client(never, retries: 1, sleeps: SleepLog())
    do {
      _ = try await failing.send(Self.request)
      Issue.record("Expected a URLError.")
    } catch let error as URLError {
      #expect(error.code == .networkConnectionLost)
      #expect(OpenAIClient.attempts(of: error) == 2)
    }
    #expect(await never.calls == 2)
  }

  @Test("The deadline stops the loop: no wait or attempt runs past it")
  func deadlineStopsRetries() async throws {
    let sleeps = SleepLog()
    let busy = ScriptedReplies.Reply(status: 503, body: "busy")
    let transport = ScriptedReplies([busy, busy, busy])
    // The first retry would wait 2 s; only 1 s is left.
    let client = Self.client(transport, retries: 5, backoff: 2, sleeps: sleeps)
    let deadline = Self.now.addingTimeInterval(1)

    let error = try await PublicClientTests.thrown {
      _ = try await client.send(Self.request, deadline: deadline)
    }
    #expect(error.statusCode == 503)
    #expect(error.attempts == 1)
    #expect(await sleeps.waits.isEmpty)
    let sent = try #require(await transport.requests.first)
    #expect(sent.timeoutInterval <= 1)
    #expect(await transport.requests.count == 1)

    // A deadline already past sends nothing.
    let idle = ScriptedReplies([.init(body: PublicClientTests.successBody)])
    let late = Self.client(idle, retries: 5, sleeps: sleeps)
    do {
      _ = try await late.send(Self.request, deadline: Self.now)
      Issue.record("Expected a timeout.")
    } catch let error as URLError {
      #expect(error.code == .timedOut)
    }
    #expect(await idle.requests.isEmpty)
  }

  @Test("By default a request is sent once and its error carries no attempt count")
  func defaultSendsOnce() async throws {
    let transport = ScriptedReplies([
      .init(status: 503, body: "busy"),
      .init(body: PublicClientTests.successBody),
    ])
    let client = OpenAIClient(
      configuration: .init(auth: .apiKey("sk-fixture")), transport: transport)
    #expect(client.configuration.retryPolicy == .disabled)

    let error = try await PublicClientTests.thrown { _ = try await client.send(Self.request) }
    #expect(error.statusCode == 503)
    #expect(error.attempts == nil)
    #expect(OpenAIClient.attempts(of: error) == nil)
    #expect(await transport.requests.count == 1)
  }

  // MARK: - 5. Citation units

  @Test("Citation ranges count Unicode scalars, validate against their part, keep the raw offsets")
  func citationRangesWithEmoji() throws {
    // "Hi 👋 A." is 7 Unicode scalars (8 UTF-16 units).
    let body = #"""
      {"status":"completed","output":[{"type":"message","content":[
        {"type":"output_text","text":"Hi 👋 A.","annotations":[
          {"type":"url_citation","start_index":5,"end_index":6,"url":"https://example.com/a"}]},
        {"type":"output_text","text":" B.","annotations":[
          {"type":"url_citation","start_index":1,"end_index":2,"url":"https://example.com/b"},
          {"type":"url_citation","start_index":1,"end_index":9,"url":"https://example.com/past-end"}]}]}]}
      """#
    let response = try JSONDecoder().decode(OpenAIResponse.self, from: Data(body.utf8))
    let citations = response.citations
    #expect(
      citations == [
        OpenAICitation(
          url: "https://example.com/a", range: 5..<6, startIndex: 5, endIndex: 6, textPartIndex: 0),
        OpenAICitation(
          url: "https://example.com/b", range: 8..<9, startIndex: 1, endIndex: 2, textPartIndex: 1),
        OpenAICitation(
          url: "https://example.com/past-end", range: nil, startIndex: 1, endIndex: 9,
          textPartIndex: 1),
      ])

    let scalars = Array(response.outputText.unicodeScalars)
    func cited(_ range: Range<Int>?) -> String {
      guard let range else { return "" }
      var view = String.UnicodeScalarView()
      view.append(contentsOf: scalars[range])
      return String(view)
    }
    #expect(cited(citations[0].range) == "A")
    #expect(cited(citations[1].range) == "B")

    // The raw fields survive Codable.
    let data = try PublicClientTests.encoder.encode(citations[1])
    #expect(try JSONDecoder().decode(OpenAICitation.self, from: data) == citations[1])
  }

  // MARK: - 6. Replay item

  @Test("A call's replay item has call_id, name and arguments, and no item id")
  func replayItemHasNoItemID() throws {
    let call = OpenAIFunctionCall(
      id: "fc_1", callID: "call_1", name: "lookup", arguments: #"{"q":"x"}"#, status: "completed")
    let data = try PublicClientTests.encoder.encode(call.inputItem)
    #expect(
      String(decoding: data, as: UTF8.self)
        == #"{"arguments":"{\"q\":\"x\"}","call_id":"call_1","name":"lookup","type":"function_call"}"#
    )
  }

  // MARK: - 7. Lossless request decoding

  @Test("A request with any function tool or an unknown tool decodes back to the same bytes")
  func requestRoundTrips() throws {
    let parameters: JSONValue = ["type": "object", "properties": [:]]
    let request = OpenAIResponseRequest(
      model: "gpt-test",
      input: .text("Hi"),
      tools: [
        .raw(["type": "function", "name": "loose", "parameters": parameters]),
        .function(.init(name: "lax", description: nil, parameters: parameters, strict: false)),
        .function(.init(name: "tight", description: "d", parameters: parameters, strict: true)),
        .raw(["type": "file_search", "vector_store_ids": ["vs_fixture"]]),
        .raw(["type": "web_search", "filters": ["allowed_domains": ["example.com"]]]),
      ]
    )
    let first = try PublicClientTests.encoder.encode(request)
    let decoded = try JSONDecoder().decode(OpenAIResponseRequest.self, from: first)
    let second = try PublicClientTests.encoder.encode(decoded)
    #expect(first == second)

    let tools = try #require(decoded.tools)
    #expect(
      tools[0]
        == .function(.init(name: "loose", description: nil, parameters: parameters, strict: nil)))
    // No `strict` key is invented for the tool that had none.
    #expect(
      String(decoding: first, as: UTF8.self).contains(
        #"{"name":"loose","parameters":{"properties":{},"type":"object"},"type":"function"}"#))
    if case .raw = tools[3] {} else { Issue.record("An unknown tool must stay raw.") }
    if case .raw = tools[4] {} else { Issue.record("An unmodelled field must keep the entry raw.") }
  }

  // MARK: - 8. Context numbers

  @Test("A context-length error exposes its window and token count")
  func contextNumbersArePublic() throws {
    let body = #"""
      {"error":{"message":"This model's maximum context length is 128000 tokens. However, your messages resulted in 130000 tokens.","type":"invalid_request_error","code":"context_length_exceeded"}}
      """#
    let error = try PublicClientTests.thrownNow {
      _ = try OpenAIClient.decodeResponse(Data(body.utf8), statusCode: 400)
    }
    #expect(error.kind == .contextLength)
    #expect(error.contextWindow == 128_000)
    #expect(error.contextTokenCount == 130_000)

    let plain = OpenAIAPIError(kind: .contextLength, message: "Input too long.")
    #expect(plain.contextWindow == nil)
    #expect(plain.contextTokenCount == nil)
  }

  // MARK: - 9. Reply description

  @Test("Printing a reply shows status, request id and header names, never header values")
  func replyDescriptionHidesHeaderValues() {
    let reply = OpenAIHTTPReply(
      body: "body-fixture",
      statusCode: 200,
      headers: ["Set-Cookie": "SENTINEL-cookie-value", "x-request-id": "req_fixture"]
    )
    var dumped = ""
    dump(reply, to: &dumped)
    for text in ["\(reply)", String(reflecting: reply), dumped] {
      #expect(!text.contains("SENTINEL"))
      #expect(text.contains("Set-Cookie"))
      #expect(text.contains("200"))
      #expect(text.contains("req_fixture"))
    }
  }

  // MARK: - Fixtures

  static let request = OpenAIResponseRequest(model: "gpt-test", input: .text("Hi"), stream: false)
  static let now = Date(timeIntervalSince1970: 1_800_000_000)

  static func client(
    _ transport: any OpenAIHTTPTransport,
    retries: Int,
    backoff: TimeInterval = 0.5,
    sleeps: SleepLog
  ) -> OpenAIClient {
    var policy = OpenAIRetryPolicy(maxRetries: retries, initialBackoff: backoff, maxBackoff: 8)
    policy.environment = RetryEnvironment(
      sleep: { await sleeps.record($0) },
      random: { 0 },
      now: { Self.now }
    )
    return OpenAIClient(
      configuration: .init(auth: .apiKey("sk-fixture"), retryPolicy: policy),
      transport: transport
    )
  }
}

/// The waits a retry loop asked for.
actor SleepLog {
  private(set) var waits: [TimeInterval] = []
  func record(_ seconds: TimeInterval) { waits.append(seconds) }
}

/// Loses the connection `failures` times, then answers 200 with `body`.
actor FailingTransport: OpenAIHTTPTransport {
  private var failures: Int
  private let body: String
  private(set) var calls = 0

  init(failures: Int, then body: String) {
    self.failures = failures
    self.body = body
  }

  func data(for request: URLRequest) async throws -> (Data, URLResponse) {
    calls += 1
    if failures > 0 {
      failures -= 1
      throw URLError(.networkConnectionLost)
    }
    let response = HTTPURLResponse(
      url: request.url!, statusCode: 200, httpVersion: "HTTP/1.1", headerFields: nil)!
    return (Data(body.utf8), response)
  }

  func bytes(
    for request: URLRequest
  ) async throws -> (AsyncThrowingStream<UInt8, Error>, URLResponse) {
    throw URLError(.unsupportedURL)
  }
}

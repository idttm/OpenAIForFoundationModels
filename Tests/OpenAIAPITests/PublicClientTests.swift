import Foundation
import Testing

@testable import OpenAIAPI

/// 0.4.0: the public client, the send-it-yourself pair, the new request
/// fields and the typed response (citations, function calls, search items).
@Suite struct PublicClientTests {
  // MARK: - Send it yourself: the request

  @Test("The request the client sends equals the one urlRequest(for:) builds")
  func builtRequestEqualsSentRequest() async throws {
    let transport = ScriptedReplies([
      .init(body: Self.successBody),
      .init(body: Self.sse(#"{"type":"response.completed","response":{"status":"completed"}}"#)),
    ])
    let client = OpenAIClient(
      configuration: .init(
        auth: .apiKey("sk-fixture"),
        organizationID: "org_fixture",
        projectID: "proj_fixture"
      ),
      transport: transport
    )
    let request = Self.searchRequest
    let extra = ["X-Proxy-Trace": "trace-1", "Authorization": "Bearer replaced"]

    _ = try await client.send(request, headers: extra)
    for try await _ in client.stream(request, headers: extra) {}

    let sent = await transport.requests
    #expect(sent.count == 2)
    let builtPlain = try client.urlRequest(for: request, streaming: false, headers: extra)
    let builtStreamed = try client.urlRequest(for: request, streaming: true, headers: extra)
    for (sentRequest, built) in zip(sent, [builtPlain, builtStreamed]) {
      #expect(sentRequest.url == built.url)
      #expect(sentRequest.httpMethod == built.httpMethod)
      #expect(sentRequest.allHTTPHeaderFields == built.allHTTPHeaderFields)
      #expect(sentRequest.httpBody == built.httpBody)
    }

    #expect(builtPlain.url?.absoluteString == "https://api.openai.com/v1/responses")
    #expect(builtPlain.httpMethod == "POST")
    #expect(builtPlain.value(forHTTPHeaderField: "Authorization") == "Bearer sk-fixture")
    #expect(builtPlain.value(forHTTPHeaderField: "OpenAI-Organization") == "org_fixture")
    #expect(builtPlain.value(forHTTPHeaderField: "OpenAI-Project") == "proj_fixture")
    #expect(builtPlain.value(forHTTPHeaderField: "X-Proxy-Trace") == "trace-1")
    #expect(builtPlain.value(forHTTPHeaderField: "Content-Type") == "application/json")
    let plainBody = try #require(builtPlain.httpBody)
    let streamedBody = try #require(builtStreamed.httpBody)
    #expect(String(decoding: plainBody, as: UTF8.self).contains(#""stream":false"#))
    #expect(String(decoding: streamedBody, as: UTF8.self).contains(#""stream":true"#))
  }

  // MARK: - Send it yourself: the reply

  @Test("Decoding a recorded success gives what send gives")
  func decodesSuccessLikeSend() async throws {
    let headers = ["x-request-id": "req_fixture_ok", "openai-processing-ms": "42"]
    let transport = ScriptedReplies([.init(body: Self.successBody, headers: headers)])
    let client = OpenAIClient(
      configuration: .init(auth: .relay(headers: [:])), transport: transport)

    let detailed = try await client.sendWithHTTPDetails(Self.searchRequest)
    let decoded = try OpenAIClient.decodeResponse(
      Data(Self.successBody.utf8), from: Self.http(200, headers))
    let fromStored = try OpenAIClient.decodeResponse(
      Data(Self.successBody.utf8), statusCode: 200, headers: headers)

    #expect(decoded == detailed.body)
    #expect(fromStored == detailed.body)
    #expect(decoded.id == "resp_fixture_1")
    // The HTTP facts of a non-streamed call, for a host behind a proxy.
    #expect(detailed.statusCode == 200)
    #expect(detailed.requestID == "req_fixture_ok")
    #expect(detailed.header("OpenAI-Processing-Ms") == "42")
  }

  @Test("Decoding a recorded API error gives the error send throws")
  func decodesAPIErrorLikeSend() async throws {
    let body =
      #"{"error":{"message":"Rate limit reached for requests","type":"requests","code":"rate_limit_exceeded","param":null}}"#
    let headers = ["x-request-id": "req_fixture_429", "retry-after-ms": "1500"]
    let transport = ScriptedReplies([.init(status: 429, body: body, headers: headers)])
    let client = OpenAIClient(
      configuration: .init(auth: .relay(headers: [:])), transport: transport)

    let sent = try await Self.thrown { _ = try await client.send(Self.searchRequest) }
    let decoded = try Self.thrownNow {
      _ = try OpenAIClient.decodeResponse(Data(body.utf8), from: Self.http(429, headers))
    }
    let fromStored = try Self.thrownNow {
      _ = try OpenAIClient.decodeResponse(Data(body.utf8), statusCode: 429, headers: headers)
    }

    for error in [decoded, fromStored] {
      #expect(error.kind == sent.kind)
      #expect(error.message == sent.message)
      #expect(error.statusCode == sent.statusCode)
      #expect(error.code == sent.code)
      #expect(error.type == sent.type)
      #expect(error.requestID == sent.requestID)
      #expect(error.retryAfterSeconds == sent.retryAfterSeconds)
      let sentReset = try #require(sent.resetDate)
      let reset = try #require(error.resetDate)
      #expect(abs(reset.timeIntervalSince(sentReset)) < 5)
    }
    #expect(sent.kind == .rateLimit)
    #expect(sent.statusCode == 429)
    #expect(sent.code == "rate_limit_exceeded")
    #expect(sent.requestID == "req_fixture_429")
    #expect(sent.retryAfterSeconds == 1.5)
  }

  @Test("Decoding a recorded non-JSON 5xx gives the error send throws")
  func decodesGatewayErrorLikeSend() async throws {
    let body = "<html>bad gateway</html>"
    let headers = ["X-Request-Id": "req_fixture_502"]
    let transport = ScriptedReplies([.init(status: 502, body: body, headers: headers)])
    let client = OpenAIClient(
      configuration: .init(auth: .relay(headers: [:])), transport: transport)

    let sent = try await Self.thrown { _ = try await client.send(Self.searchRequest) }
    let decoded = try Self.thrownNow {
      _ = try OpenAIClient.decodeResponse(Data(body.utf8), from: Self.http(502, headers))
    }
    let fromStored = try Self.thrownNow {
      _ = try OpenAIClient.decodeResponse(Data(body.utf8), statusCode: 502, headers: headers)
    }

    #expect(decoded == sent)
    #expect(fromStored == sent)
    #expect(sent.kind == .server)
    #expect(sent.statusCode == 502)
    #expect(sent.message == body)
    #expect(sent.requestID == "req_fixture_502")
  }

  // MARK: - Request encoding

  @Test("A 0.3-shaped request encodes to the same bytes as before")
  func unchangedRequestShape() throws {
    let request = OpenAIResponseRequest(model: "m", input: [.user("Hi")], tools: [.webSearch])
    #expect(
      try Self.json(request)
        == #"{"input":[{"content":"Hi","role":"user","type":"message"}],"model":"m","store":false,"stream":true,"tools":[{"type":"web_search"}]}"#
    )
  }

  @Test("Encodes text input, instructions, hosted search options and a raw tool")
  func encodesNewRequestFields() throws {
    var request = Self.searchRequest
    request.stream = false
    #expect(
      try Self.json(request)
        == #"{"include":["web_search_call.action.sources"],"input":"Find the tide times.","instructions":"Cite sources.","max_tool_calls":2,"metadata":{"purpose":"test"},"model":"gpt-test","store":false,"stream":false,"tool_choice":"auto","tools":[{"search_context_size":"low","type":"web_search","user_location":{"city":"Exampleton","country":"GB","timezone":"Europe\/London","type":"approximate"}},{"container":{"type":"auto"},"type":"code_interpreter"}]}"#
    )
  }

  @Test("Encodes system messages and input_file parts")
  func encodesSystemRoleAndFiles() throws {
    let inline = OpenAIInputFile.inline(
      Data("%PDF-".utf8), filename: "a.pdf", mimeType: "application/pdf")
    #expect(inline == .data("data:application/pdf;base64,JVBERi0=", filename: "a.pdf"))
    let request = OpenAIResponseRequest(
      model: "m",
      input: [
        .system("Be brief."),
        .message(
          role: .user,
          content: .parts([.text("Summarise."), .file(.id("file-fixture1")), .file(inline)])
        ),
      ]
    )
    #expect(
      try Self.json(request)
        == #"{"input":[{"content":"Be brief.","role":"system","type":"message"},{"content":[{"text":"Summarise.","type":"input_text"},{"file_id":"file-fixture1","type":"input_file"},{"file_data":"data:application\/pdf;base64,JVBERi0=","filename":"a.pdf","type":"input_file"}],"role":"user","type":"message"}],"model":"m","store":false,"stream":true}"#
    )
    // And back.
    let decoded = try JSONDecoder().decode(
      OpenAIResponseRequest.self, from: Data(try Self.json(request).utf8))
    #expect(decoded == request)
  }

  @Test("Equal requests encode to equal bytes")
  func equalRequestsEncodeEqually() throws {
    func make() -> OpenAIResponseRequest {
      OpenAIResponseRequest(
        model: "gpt-test",
        input: .items([.developer("Rules."), .user("Question?")]),
        tools: [
          .function(
            OpenAIFunctionTool(
              name: "lookup",
              description: "Looks a thing up",
              parameters: [
                "type": "object", "properties": ["q": ["type": "string"]], "required": ["q"],
                "additionalProperties": false,
              ]
            )),
          .configuredWebSearch(.init(searchContextSize: .medium)),
        ],
        toolChoice: .required,
        reasoning: .init(effort: .low, summary: .auto),
        parallelToolCalls: false,
        safetyIdentifier: "user-hash",
        promptCacheKey: "cache-1",
        include: ["reasoning.encrypted_content"],
        metadata: ["a": "1", "b": "2", "c": "3", "d": "4", "e": "5"]
      )
    }
    let first = try Self.encoder.encode(make())
    let second = try Self.encoder.encode(make())
    #expect(first == second)
  }

  @Test("A text input reads as one user message; setting items replaces it")
  func textInputAsItems() throws {
    var request = OpenAIResponseRequest(model: "m", input: .text("Hello"))
    #expect(request.input == [.user("Hello")])
    let decoded = try JSONDecoder().decode(
      OpenAIResponseRequest.self, from: try Self.encoder.encode(request))
    #expect(decoded.inputValue == .text("Hello"))

    request.input.append(.assistant("Hi"))
    #expect(request.inputValue == .items([.user("Hello"), .assistant("Hi")]))
  }

  // MARK: - Response decoding

  @Test("Decodes citations, function calls, search items, usage and status")
  func decodesTypedResponse() throws {
    let response = try JSONDecoder().decode(OpenAIResponse.self, from: Data(Self.successBody.utf8))

    #expect(response.status == "completed")
    #expect(response.model == "gpt-test-2026-01-01")
    #expect(response.incompleteDetails == nil)
    #expect(response.outputText == "H\u{E9}llo A. B. More A.")
    #expect(
      response.functionCalls == [
        OpenAIFunctionCall(
          id: "fc_1", callID: "call_1", name: "lookup", arguments: #"{"q":"x"}"#,
          status: "completed")
      ])
    #expect(response.unfinishedFunctionCalls.isEmpty)
    // Replayed without its fc_ item id (see ClientReviewFixTests).
    #expect(
      response.functionCalls.first?.inputItem
        == .functionCall(id: nil, callID: "call_1", name: "lookup", arguments: #"{"q":"x"}"#))
    #expect(
      response.functionCalls.first?.output("42")
        == .functionCallOutput(callID: "call_1", output: "42"))

    // One per URL, in order of first appearance; later parts are shifted
    // past the earlier text ("Héllo A. B." is 11 scalars).
    #expect(
      response.citations == [
        OpenAICitation(
          url: "https://example.com/a", title: "A", range: 6..<8,
          startIndex: 6, endIndex: 8, textPartIndex: 0),
        OpenAICitation(
          url: "https://example.org/b", title: "B", range: 9..<11,
          startIndex: 9, endIndex: 11, textPartIndex: 0),
        OpenAICitation(
          url: "https://example.net/c", title: nil, range: 12..<16,
          startIndex: 1, endIndex: 5, textPartIndex: 1),
      ])

    let search = try #require(response.output.first { $0.type == "web_search_call" })
    #expect(search.status == "completed")
    #expect(search.action?.type == "search")
    #expect(search.action?.query == "tide times")
    #expect(
      search.action?.sources?.map(\.url) == ["https://example.com/a", "https://example.org/b"])

    let message = try #require(response.output.first { $0.type == "message" })
    let kinds = message.content?.first?.annotations?.map(\.type)
    #expect(kinds == ["url_citation", "url_citation", "file_citation"])

    let usage = try #require(response.usage)
    #expect(usage.inputTokens == 100)
    #expect(usage.cachedInputTokens == 40)
    #expect(usage.outputTokens == 20)
    #expect(usage.reasoningTokens == 8)
  }

  @Test("Decodes an incomplete response's reason")
  func decodesIncompleteDetails() throws {
    let response = try JSONDecoder().decode(
      OpenAIResponse.self,
      from: Data(
        #"{"id":"resp_cut","status":"incomplete","incomplete_details":{"reason":"max_output_tokens"},"output":[]}"#
          .utf8)
    )
    #expect(response.status == "incomplete")
    #expect(response.incompleteDetails?.reason == "max_output_tokens")
    #expect(response.citations.isEmpty)
  }

  @Test("A citation round-trips through Codable with its range")
  func citationCodable() throws {
    let citation = OpenAICitation(url: "https://example.com/a", title: "A", range: 3..<9)
    let data = try Self.encoder.encode(citation)
    #expect(
      String(decoding: data, as: UTF8.self)
        == #"{"end_index":9,"start_index":3,"title":"A","url":"https:\/\/example.com\/a"}"#)
    #expect(try JSONDecoder().decode(OpenAICitation.self, from: data) == citation)
  }

  @Test("The API key never appears in a configuration's description")
  func authDescriptionIsRedacted() {
    let auth = OpenAIClient.Configuration.Auth.apiKey("sk-fixture-secret")
    #expect(!String(describing: auth).contains("sk-fixture-secret"))
    #expect(!String(reflecting: auth).contains("sk-fixture-secret"))
  }

  // MARK: - Fixtures

  static let searchRequest = OpenAIResponseRequest(
    model: "gpt-test",
    input: .text("Find the tide times."),
    tools: [
      .configuredWebSearch(
        .init(
          searchContextSize: .low,
          userLocation: .init(country: "GB", city: "Exampleton", timezone: "Europe/London")
        )),
      .raw(["type": "code_interpreter", "container": ["type": "auto"]]),
    ],
    toolChoice: .auto,
    include: ["web_search_call.action.sources"],
    instructions: "Cite sources.",
    maxToolCalls: 2,
    metadata: ["purpose": "test"]
  )

  static let successBody = #"""
    {"id":"resp_fixture_1","object":"response","status":"completed","model":"gpt-test-2026-01-01",
     "output":[
      {"type":"web_search_call","id":"ws_1","status":"completed","action":{"type":"search","query":"tide times","sources":[{"type":"url","url":"https://example.com/a"},{"type":"url","url":"https://example.org/b"}]}},
      {"type":"reasoning","id":"rs_1","summary":[],"encrypted_content":"enc-fixture"},
      {"type":"function_call","id":"fc_1","call_id":"call_1","name":"lookup","arguments":"{\"q\":\"x\"}","status":"completed"},
      {"type":"message","id":"msg_1","role":"assistant","status":"completed","content":[
        {"type":"output_text","text":"Héllo A. B.","annotations":[
          {"type":"url_citation","start_index":9,"end_index":11,"url":"https://example.org/b","title":"B"},
          {"type":"url_citation","start_index":6,"end_index":8,"url":"https://example.com/a","title":"A"},
          {"type":"file_citation","file_id":"file-fixture2","index":1}]},
        {"type":"output_text","text":" More A.","annotations":[
          {"type":"url_citation","start_index":1,"end_index":7,"url":"https://example.com/a","title":"A again"},
          {"type":"url_citation","start_index":1,"end_index":5,"url":"https://example.net/c"}]}]}
     ],
     "usage":{"input_tokens":100,"input_tokens_details":{"cached_tokens":40},"output_tokens":20,"output_tokens_details":{"reasoning_tokens":8},"total_tokens":120},
     "incomplete_details":null}
    """#

  static let encoder: JSONEncoder = {
    let encoder = JSONEncoder()
    encoder.outputFormatting = [.sortedKeys]
    return encoder
  }()

  static func json(_ request: OpenAIResponseRequest) throws -> String {
    String(decoding: try encoder.encode(request), as: UTF8.self)
  }

  static func sse(_ payloads: String...) -> String {
    payloads.map { "data: \($0)\n\n" }.joined()
  }

  static func http(_ status: Int, _ headers: [String: String]) -> HTTPURLResponse {
    HTTPURLResponse(
      url: URL(string: "https://api.openai.com/v1/responses")!,
      statusCode: status,
      httpVersion: "HTTP/1.1",
      headerFields: headers
    )!
  }

  static func thrown(_ body: () async throws -> Void) async throws -> OpenAIAPIError {
    do {
      try await body()
    } catch let error as OpenAIAPIError {
      return error
    }
    throw Unexpected()
  }

  static func thrownNow(_ body: () throws -> Void) throws -> OpenAIAPIError {
    do {
      try body()
    } catch let error as OpenAIAPIError {
      return error
    }
    throw Unexpected()
  }

  struct Unexpected: Error {}
}

/// Replies served in order, with status and headers; every request recorded.
actor ScriptedReplies: OpenAIHTTPTransport {
  struct Reply: Sendable {
    var status = 200
    var body: String
    var headers: [String: String] = [:]
  }

  private var pending: [Reply]
  private(set) var requests: [URLRequest] = []

  init(_ replies: [Reply]) {
    pending = replies
  }

  func data(for request: URLRequest) async throws -> (Data, URLResponse) {
    let reply = next(request)
    return (Data(reply.body.utf8), response(request, reply))
  }

  func bytes(
    for request: URLRequest
  ) async throws -> (AsyncThrowingStream<UInt8, Error>, URLResponse) {
    let reply = next(request)
    return (byteStream(reply.body), response(request, reply))
  }

  private func next(_ request: URLRequest) -> Reply {
    requests.append(request)
    return pending.isEmpty ? Reply(status: 599, body: "no reply scripted") : pending.removeFirst()
  }

  private func response(_ request: URLRequest, _ reply: Reply) -> HTTPURLResponse {
    HTTPURLResponse(
      url: request.url!,
      statusCode: reply.status,
      httpVersion: "HTTP/1.1",
      headerFields: reply.headers
    )!
  }
}

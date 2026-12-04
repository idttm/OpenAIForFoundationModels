import Foundation
import FoundationModels
import Testing

@testable import OpenAIAPI
@_spi(Testing) @testable import OpenAIForFoundationModels

/// Scripted Responses streams and models for session-level tests.
enum Fixture {
  struct Failure: Error, CustomStringConvertible {
    let description: String
  }

  /// Every capability, with every effort, as a catalog would describe it.
  static let fullCapabilities = OpenAIModel.Capabilities(
    toolCalling: true,
    guidedGeneration: true,
    vision: true,
    reasoning: true,
    sampling: false,
    webSearch: true
  )

  /// A model on a scripted transport. Retries are off unless `options` says
  /// otherwise, so suites that assert one failure script exactly one reply.
  static func model(
    _ id: String = "gpt-6-luna",
    transport: any OpenAIHTTPTransport,
    capabilities: OpenAIModel.Capabilities? = nil,
    reasoningSupport: OpenAIModel.ReasoningSupport? = nil,
    reasoning: OpenAIReasoning? = nil,
    storeResponses: Bool = false,
    promptCacheKey: String? = nil,
    safetyIdentifier: String? = nil,
    builtInTools: Set<OpenAIBuiltInTool> = [],
    options: OpenAIRequestOptions = OpenAIRequestOptions(retry: .disabled)
  ) -> OpenAILanguageModel {
    OpenAILanguageModel(
      name: OpenAIModel(id: id, capabilities: capabilities, reasoning: reasoningSupport),
      auth: .apiKey("sk-fixture"),
      reasoning: reasoning,
      builtInTools: builtInTools,
      storeResponses: storeResponses,
      safetyIdentifier: safetyIdentifier,
      promptCacheKey: promptCacheKey,
      transport: transport,
      requestOptions: options
    )
  }

  /// JSON-encodes a Swift string (quotes included) for hand-written events.
  static func json(_ value: String) -> String {
    let data = (try? JSONEncoder().encode(value)) ?? Data("\"\"".utf8)
    return String(decoding: data, as: UTF8.self)
  }

  static func usage(
    input: Int,
    cached: Int = 0,
    output: Int,
    reasoning: Int = 0
  ) -> String {
    #"{"input_tokens":\#(input),"input_tokens_details":{"cached_tokens":\#(cached)},"output_tokens":\#(output),"output_tokens_details":{"reasoning_tokens":\#(reasoning)},"total_tokens":\#(input + output)}"#
  }

  /// A text answer streamed in `parts`, ending with `response.completed`.
  static func textReply(
    _ parts: [String],
    id: String = "resp_text",
    model: String = "gpt-6-luna-2026-09-01",
    usage: String = Fixture.usage(input: 2, output: 3),
    headers: [String: String] = [:]
  ) -> ScriptedOpenAITransport.Reply {
    var payloads = [
      #"{"type":"response.created","response":{"id":"\#(id)","model":"\#(model)","status":"in_progress"}}"#
    ]
    payloads += parts.map {
      #"{"type":"response.output_text.delta","delta":\#(json($0))}"#
    }
    payloads.append(
      #"{"type":"response.completed","response":{"id":"\#(id)","model":"\#(model)","status":"completed","usage":\#(usage)}}"#
    )
    return .sse(payloads, headers: headers)
  }

  struct Call {
    var callID: String
    var itemID: String
    var name = "echo"
    var arguments: String

    static func echo(_ callID: String, _ value: String, itemID: String? = nil) -> Call {
      Call(
        callID: callID,
        itemID: itemID ?? "fc_" + callID,
        arguments: #"{"value":"\#(value)"}"#
      )
    }
  }

  struct Reasoning {
    var id: String
    var encrypted: String?
    var summary: [String] = []
  }

  /// One tool round: optional reasoning items, then the calls, their
  /// arguments streamed in two fragments.
  static func toolReply(
    _ calls: [Call],
    reasoning: [Reasoning] = [],
    id: String = "resp_tools",
    model: String = "gpt-6-luna-2026-09-01",
    usage: String = Fixture.usage(input: 10, output: 5)
  ) -> ScriptedOpenAITransport.Reply {
    var payloads = [
      #"{"type":"response.created","response":{"id":"\#(id)","model":"\#(model)","status":"in_progress"}}"#
    ]
    var index = 0
    for item in reasoning {
      payloads.append(
        #"{"type":"response.output_item.added","output_index":\#(index),"item":{"id":"\#(item.id)","type":"reasoning","summary":[]}}"#
      )
      let summary = item.summary.map { #"{"type":"summary_text","text":\#(json($0))}"# }
        .joined(separator: ",")
      let encrypted = item.encrypted.map { #","encrypted_content":\#(json($0))"# } ?? ""
      payloads.append(
        #"{"type":"response.output_item.done","output_index":\#(index),"item":{"id":"\#(item.id)","type":"reasoning","summary":[\#(summary)]\#(encrypted)}}"#
      )
      index += 1
    }
    for call in calls {
      payloads.append(
        #"{"type":"response.output_item.added","output_index":\#(index),"item":{"id":"\#(call.itemID)","type":"function_call","call_id":"\#(call.callID)","name":"\#(call.name)","arguments":""}}"#
      )
      let half = call.arguments.index(call.arguments.startIndex, offsetBy: call.arguments.count / 2)
      for fragment in [String(call.arguments[..<half]), String(call.arguments[half...])] {
        payloads.append(
          #"{"type":"response.function_call_arguments.delta","item_id":"\#(call.itemID)","output_index":\#(index),"delta":\#(json(fragment))}"#
        )
      }
      payloads.append(
        #"{"type":"response.function_call_arguments.done","item_id":"\#(call.itemID)","output_index":\#(index),"arguments":\#(json(call.arguments))}"#
      )
      payloads.append(
        #"{"type":"response.output_item.done","output_index":\#(index),"item":{"id":"\#(call.itemID)","type":"function_call","call_id":"\#(call.callID)","name":"\#(call.name)","arguments":\#(json(call.arguments))}}"#
      )
      index += 1
    }
    payloads.append(
      #"{"type":"response.completed","response":{"id":"\#(id)","model":"\#(model)","status":"completed","usage":\#(usage)}}"#
    )
    return .sse(payloads)
  }

  /// An OpenAI error body.
  static func errorBody(
    _ message: String,
    type: String = "invalid_request_error",
    code: String? = nil,
    param: String? = nil
  ) -> String {
    let code = code.map(json) ?? "null"
    let param = param.map(json) ?? "null"
    return
      #"{"error":{"message":\#(json(message)),"type":"\#(type)","param":\#(param),"code":\#(code)}}"#
  }

  static func object(_ body: Data) throws -> [String: Any] {
    guard let object = try JSONSerialization.jsonObject(with: body) as? [String: Any] else {
      throw Failure(description: "request body is not a JSON object")
    }
    return object
  }

  static func input(_ body: Data) throws -> [[String: Any]] {
    guard let input = try object(body)["input"] as? [[String: Any]] else {
      throw Failure(description: "request body has no input array")
    }
    return input
  }

  /// The `type` of each input item (`message` items as their role).
  static func shape(_ input: [[String: Any]]) -> [String] {
    input.map { item in
      let type = item["type"] as? String ?? "?"
      return type == "message" ? (item["role"] as? String ?? "message") : type
    }
  }

  /// Re-reads a JSON fragment as `JSONValue` (order-insensitive comparison).
  static func jsonValue(_ any: Any) throws -> JSONValue {
    let data = try JSONSerialization.data(withJSONObject: any, options: [.fragmentsAllowed])
    return try JSONDecoder().decode(JSONValue.self, from: data)
  }

  /// A framework request for `RequestBuilder` tests.
  static func request(
    _ entries: [Transcript.Entry],
    tools: [Transcript.ToolDefinition] = [],
    schema: GenerationSchema? = nil,
    generationOptions: GenerationOptions = GenerationOptions(),
    contextOptions: ContextOptions = ContextOptions(),
    metadata: [String: String] = [:]
  ) -> LanguageModelExecutorGenerationRequest {
    LanguageModelExecutorGenerationRequest(
      id: UUID(),
      transcript: Transcript(entries: entries),
      enabledTools: tools,
      schema: schema,
      generationOptions: generationOptions,
      contextOptions: contextOptions,
      metadata: metadata
    )
  }

  static func text(_ value: String) -> Transcript.Segment {
    .text(Transcript.TextSegment(content: value))
  }

  static func prompt(_ value: String) -> Transcript.Entry {
    .prompt(Transcript.Prompt(segments: [text(value)], options: GenerationOptions()))
  }

  static func instructions(_ value: String) -> Transcript.Entry {
    .instructions(Transcript.Instructions(segments: [text(value)], toolDefinitions: []))
  }

  static func response(_ value: String) -> Transcript.Entry {
    .response(Transcript.Response(segments: value.isEmpty ? [] : [text(value)]))
  }

  static func calls(
    _ ids: [String],
    name: String = "echo",
    itemIDs: [String?]? = nil
  ) throws -> Transcript.Entry {
    var calls: [Transcript.ToolCall] = []
    for (offset, id) in ids.enumerated() {
      let arguments = try GeneratedContent(json: #"{"value":"\#(id)"}"#)
      if let itemID = itemIDs?[offset] {
        calls.append(
          Transcript.ToolCall(
            id: id,
            metadata: [EventTranslator.itemIDMetadataKey: itemID],
            toolName: name,
            arguments: arguments
          )
        )
      } else {
        calls.append(Transcript.ToolCall(id: id, toolName: name, arguments: arguments))
      }
    }
    return .toolCalls(Transcript.ToolCalls(calls))
  }

  static func output(_ id: String, _ value: String, name: String = "echo") -> Transcript.Entry {
    .toolOutput(Transcript.ToolOutput(id: id, toolName: name, segments: [text(value)]))
  }

  /// A reasoning entry holding a stored step record.
  static func reasoning(
    _ items: [ReplayableStep.Item],
    omitsHostedItems: Bool = false
  ) throws -> Transcript.Entry {
    let record = ReplayableStep(items: items, omitsHostedItems: omitsHostedItems)
    let metadata = try #require(record.metadata())
    return .reasoning(Transcript.Reasoning(metadata: metadata, segments: []))
  }

  /// A stored reasoning item.
  static func rs(
    _ id: String,
    encrypted: String? = "enc",
    model: String = "gpt-6-luna"
  ) -> ReplayableStep.Item {
    .reasoning(
      item: ReplayableReasoning(id: id, encryptedContent: encrypted, summary: [], model: model))
  }

  /// The reasoning records of a transcript.
  static func steps(in transcript: Transcript) -> [ReplayableStep] {
    transcript.compactMap { entry in
      if case .reasoning(let reasoning) = entry { return ReplayableStep.decode(from: reasoning) }
      return nil
    }
  }

  static func toolDefinition(_ name: String) throws -> Transcript.ToolDefinition {
    try Transcript.ToolDefinition(
      name: name,
      description: "Fixture tool \(name).",
      parameters: GenerationSchema(
        root: DynamicGenerationSchema(name: "Arguments", properties: []),
        dependencies: []
      )
    )
  }

  /// The response entries of a transcript.
  static func responses(in transcript: Transcript) -> [Transcript.Response] {
    transcript.compactMap { entry in
      if case .response(let response) = entry { return response }
      return nil
    }
  }

  static func toolCalls(in transcript: Transcript) -> [Transcript.ToolCall] {
    transcript.flatMap { entry -> [Transcript.ToolCall] in
      if case .toolCalls(let calls) = entry { return Array(calls) }
      return []
    }
  }
}

@Generable
struct EchoArguments {
  var value: String
}

/// Returns its argument, so tool results are predictable.
struct EchoTool: Tool {
  let name = "echo"
  let description = "Returns the supplied value."
  func call(arguments: EchoArguments) async throws -> String { arguments.value }
}

/// Records what the translator emits, for event-level tests.
actor EventRecorder: GenerationEventSink {
  private(set) var events: [TranslatedEvent] = []

  func emit(_ event: TranslatedEvent) async {
    events.append(event)
  }
}

/// A thread-safe box for values a `@Sendable` closure records.
final class Recorder<Value: Sendable>: @unchecked Sendable {
  private let lock = NSLock()
  private var stored: [Value] = []

  func append(_ value: Value) {
    lock.lock()
    defer { lock.unlock() }
    stored.append(value)
  }

  var values: [Value] {
    lock.lock()
    defer { lock.unlock() }
    return stored
  }
}

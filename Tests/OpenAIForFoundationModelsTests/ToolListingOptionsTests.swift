import Foundation
import FoundationModels
import Testing

@testable import OpenAIAPI
@_spi(Testing) @testable import OpenAIForFoundationModels

@Generable
struct NoteSearchArguments {
  @Guide(description: "Words to look for.")
  var query: String
  @Guide(description: "Most results to return.")
  var limit: Int?
  @Guide(description: "Only items changed after this ISO 8601 date.")
  var since: String?
  @Guide(description: "Include archived items.")
  var includeArchived: Bool?
}

/// Records the arguments it is called with.
struct NoteSearchTool: Tool {
  struct Seen: Hashable, Sendable {
    var query: String
    var limit: Int?
    var since: String?
    var includeArchived: Bool?
  }

  let name = "search"
  let description = "Searches the notes."
  let calls: Recorder<Seen>

  func call(arguments: NoteSearchArguments) async throws -> String {
    calls.append(
      Seen(
        query: arguments.query,
        limit: arguments.limit,
        since: arguments.since,
        includeArchived: arguments.includeArchived
      )
    )
    return "found"
  }
}

/// 0.3.0: `strictFunctionTools`, `listsToolsOnToolFreeSteps` and
/// `removesUncallableTools`. With the defaults every request is the same,
/// byte for byte, as in 0.2.
@Suite struct ToolListingOptionsTests {
  private let model = OpenAIModel(id: "gpt-6-luna")

  // MARK: - Request bodies as 0.2 sent them

  /// The request bodies below were produced by the 0.2 builder (before these
  /// options existed) with the same tools, prompt and decisions.
  private static let prefix =
    #"{"include":["reasoning.encrypted_content"],"input":[{"content":"Go","role":"user","type":"message"}],"model":"gpt-6-luna","#
  private static let strictSearch =
    #"{"description":"Searches the notes.","name":"search","parameters":{"additionalProperties":false,"properties":{"includeArchived":{"anyOf":[{"description":"Include archived items.","type":"boolean"},{"type":"null"}]},"limit":{"anyOf":[{"description":"Most results to return.","type":"integer"},{"type":"null"}]},"query":{"description":"Words to look for.","type":"string"},"since":{"anyOf":[{"description":"Only items changed after this ISO 8601 date.","type":"string"},{"type":"null"}]}},"required":["includeArchived","limit","query","since"],"type":"object"},"strict":true,"type":"function"}"#
  private static let strictEcho =
    #"{"description":"Fixture tool echo.","name":"echo","parameters":{"additionalProperties":false,"properties":{},"required":[],"type":"object"},"strict":true,"type":"function"}"#
  /// `.all` (and no policy).
  private static let allBody =
    prefix + #""parallel_tool_calls":true,"store":false,"stream":true,"tools":["#
    + strictSearch + "," + strictEcho + "]}"
  /// `.only(["echo"])`.
  private static let onlyEchoBody =
    prefix
    + #""parallel_tool_calls":true,"store":false,"stream":true,"tool_choice":{"mode":"auto","tools":[{"name":"echo","type":"function"}],"type":"allowed_tools"},"tools":["#
    + strictSearch + "," + strictEcho + "]}"
  /// `.none`.
  private static let noneBody = prefix + #""store":false,"stream":true}"#

  /// The search tool as declared: `query` required, the rest optional.
  private static let nonStrictSearch =
    #"{"description":"Searches the notes.","name":"search","parameters":{"additionalProperties":false,"properties":{"includeArchived":{"description":"Include archived items.","type":"boolean"},"limit":{"description":"Most results to return.","type":"integer"},"query":{"description":"Words to look for.","type":"string"},"since":{"description":"Only items changed after this ISO 8601 date.","type":"string"}},"required":["query"],"type":"object"},"strict":false,"type":"function"}"#

  // MARK: - Helpers

  private func tools() throws -> [Transcript.ToolDefinition] {
    [
      Transcript.ToolDefinition(
        name: "search",
        description: "Searches the notes.",
        parameters: NoteSearchArguments.generationSchema
      ),
      try Fixture.toolDefinition("echo"),
    ]
  }

  private func build(
    _ decision: OpenAIStepDecision? = nil,
    tools: [Transcript.ToolDefinition]? = nil,
    model: OpenAIModel? = nil,
    builtIns: Set<OpenAIBuiltInTool> = [],
    generationOptions: GenerationOptions = GenerationOptions(),
    options: OpenAIRequestOptions = OpenAIRequestOptions()
  ) throws -> ResponseRequest {
    var options = options
    if let decision { options.stepPolicy = OpenAIStepPolicy { _ in decision } }
    return try RequestBuilder.build(
      from: Fixture.request(
        [Fixture.prompt("Go")],
        tools: try tools ?? self.tools(),
        generationOptions: generationOptions
      ),
      model: model ?? self.model,
      builtInTools: builtIns,
      options: options
    ).request
  }

  /// The body as the client sends it (sorted keys).
  private func body(_ request: ResponseRequest) throws -> String {
    let encoder = JSONEncoder()
    encoder.outputFormatting = [.sortedKeys]
    return String(decoding: try encoder.encode(request), as: UTF8.self)
  }

  private func object(_ request: ResponseRequest) throws -> [String: Any] {
    try Fixture.object(Data(try body(request).utf8))
  }

  private func toolNames(_ request: ResponseRequest) -> [String] {
    (request.tools ?? []).map {
      switch $0 {
      case .function(let definition): definition.name
      case .webSearch, .configuredWebSearch: "web_search"
      case .raw: "raw"
      }
    }
  }

  private let explicitDefaults = OpenAIRequestOptions(
    strictFunctionTools: true,
    listsToolsOnToolFreeSteps: false,
    removesUncallableTools: false
  )

  // MARK: - Defaults

  @Test func theDefaultsSendTheSameBytesAs02() throws {
    for options in [OpenAIRequestOptions(), .default, explicitDefaults] {
      #expect(try body(build(options: options)) == Self.allBody)
      #expect(try body(build(.default, options: options)) == Self.allBody)
      #expect(
        try body(build(OpenAIStepDecision(tools: .only(["echo"])), options: options))
          == Self.onlyEchoBody)
      #expect(try body(build(OpenAIStepDecision(tools: .none), options: options)) == Self.noneBody)
    }
  }

  // MARK: - strictFunctionTools

  @Test func nonStrictToolsSendTheSchemaAsDeclared() throws {
    let search = [try #require(try tools().first)]
    let strict = try body(build(tools: search))
    let nonStrict = try body(
      build(tools: search, options: OpenAIRequestOptions(strictFunctionTools: false)))
    let rest = #""parallel_tool_calls":true,"store":false,"stream":true,"tools":["#
    #expect(strict == Self.prefix + rest + Self.strictSearch + "]}")
    // The only difference: the tool's `strict` flag and its parameter schema.
    #expect(nonStrict == Self.prefix + rest + Self.nonStrictSearch + "]}")
  }

  /// One tool with one required and three optional parameters: the tool
  /// definition is 591 bytes strict and 474 bytes non-strict, the whole
  /// request 779 and 662 bytes (117 bytes, 15% smaller).
  @Test func nonStrictRequestOfAToolWithOptionalParametersIs662BytesInsteadOf779() throws {
    let search = [try #require(try tools().first)]
    let strict = try body(build(tools: search))
    let nonStrict = try body(
      build(tools: search, options: OpenAIRequestOptions(strictFunctionTools: false)))
    #expect(Self.strictSearch.utf8.count == 591)
    #expect(Self.nonStrictSearch.utf8.count == 474)
    #expect(strict.utf8.count == 779)
    #expect(nonStrict.utf8.count == 662)
    #expect(nonStrict.utf8.count < strict.utf8.count)
  }

  @Test func nonStrictToolsKeepStructuredOutputsStrict() throws {
    let request = try RequestBuilder.build(
      from: Fixture.request(
        [Fixture.prompt("Go")],
        tools: try tools(),
        schema: NoteSearchArguments.generationSchema
      ),
      model: model,
      options: OpenAIRequestOptions(strictFunctionTools: false)
    ).request
    let strictFormat = try RequestBuilder.build(
      from: Fixture.request(
        [Fixture.prompt("Go")],
        tools: try tools(),
        schema: NoteSearchArguments.generationSchema
      ),
      model: model
    ).request.text
    #expect(request.text == strictFormat)
    let text = try #require(try object(request)["text"] as? [String: Any])
    #expect((text["format"] as? [String: Any])?["strict"] as? Bool == true)
  }

  @Test func nonStrictToolsCarryOverToEveryStepShape() throws {
    let options = OpenAIRequestOptions(strictFunctionTools: false)
    for decision in [OpenAIStepDecision.default, OpenAIStepDecision(tools: .only(["echo"]))] {
      let request = try build(decision, options: options)
      for tool in request.tools ?? [] {
        guard case .function(let definition) = tool else { continue }
        #expect(definition.strict == false)
      }
      #expect(toolNames(request) == ["search", "echo"])
    }
  }

  @Test(arguments: [false, true])
  func toolArgumentsDecodeWhetherOptionalsAreOmittedOrNull(strict: Bool) async throws {
    let calls = Recorder<NoteSearchTool.Seen>()
    let transport = ScriptedOpenAITransport(replies: [
      Fixture.toolReply([
        Fixture.Call(
          callID: "call_o", itemID: "fc_o", name: "search", arguments: #"{"query":"omitted"}"#),
        Fixture.Call(
          callID: "call_n",
          itemID: "fc_n",
          name: "search",
          arguments: #"{"includeArchived":null,"limit":null,"query":"null","since":null}"#
        ),
        Fixture.Call(
          callID: "call_v",
          itemID: "fc_v",
          name: "search",
          arguments: #"{"includeArchived":true,"limit":3,"query":"set","since":"2026-01-01"}"#
        ),
      ]),
      Fixture.textReply(["done"]),
    ])
    let session = LanguageModelSession(
      model: Fixture.model(
        transport: transport,
        options: OpenAIRequestOptions(retry: .disabled, strictFunctionTools: strict)
      ),
      tools: [NoteSearchTool(calls: calls)]
    )
    let response = try await session.respond(to: "Find it")
    #expect(response.content == "done")

    let byQuery = Dictionary(uniqueKeysWithValues: calls.values.map { ($0.query, $0) })
    #expect(byQuery["omitted"] == NoteSearchTool.Seen(query: "omitted"))
    #expect(byQuery["null"] == NoteSearchTool.Seen(query: "null"))
    #expect(
      byQuery["set"]
        == NoteSearchTool.Seen(query: "set", limit: 3, since: "2026-01-01", includeArchived: true)
    )

    let sent = try Fixture.object(await transport.requestBodies[0])
    let tool = try #require((sent["tools"] as? [[String: Any]])?.first)
    #expect(tool["strict"] as? Bool == strict)
  }

  // MARK: - listsToolsOnToolFreeSteps

  @Test func aToolFreeStepKeepsTheToolsAndSendsChoiceNone() throws {
    let options = OpenAIRequestOptions(listsToolsOnToolFreeSteps: true)
    let all = try object(build(.default, options: options))
    for decision in [OpenAIStepDecision(tools: .none), OpenAIStepDecision(tools: .only(["ghost"]))]
    {
      let request = try build(decision, options: options)
      let sent = try object(request)
      #expect(try Fixture.jsonValue(sent["tools"]!) == Fixture.jsonValue(all["tools"]!))
      #expect(sent["tool_choice"] as? String == "none")
      #expect(sent["parallel_tool_calls"] as? Bool == true)
      // Everything else is as in the step with every tool callable.
      var rest = sent
      rest["tool_choice"] = nil
      #expect(try Fixture.jsonValue(rest) == Fixture.jsonValue(all))
    }
    // A step's own choice does not reopen the tools.
    let forced = try build(
      OpenAIStepDecision(tools: .none, toolChoice: .required), options: options)
    #expect(forced.toolChoice == ToolChoice.disabled)
    // Built-in tools are listed too, and covered by `"none"`.
    let withWeb = try build(
      OpenAIStepDecision(tools: .none), builtIns: [.webSearch], options: options)
    #expect(toolNames(withWeb) == ["search", "echo", "web_search"])
    #expect(withWeb.toolChoice == ToolChoice.disabled)
  }

  @Test func aToolFreeStepWithNothingToListSendsNoTools() throws {
    let options = OpenAIRequestOptions(listsToolsOnToolFreeSteps: true)
    #expect(
      try body(build(OpenAIStepDecision(tools: .none), tools: [], options: options))
        == Self.noneBody)
    // A model without function calling: nothing is gated, nothing is listed.
    let plain = OpenAIModel(id: "plain", capabilities: .unknown)
    let request = try RequestBuilder.build(
      from: Fixture.request([Fixture.prompt("Go")], tools: try tools()),
      model: plain,
      strictCapabilities: true,
      options: OpenAIRequestOptions(
        stepPolicy: OpenAIStepPolicy { _ in OpenAIStepDecision(tools: .none) },
        listsToolsOnToolFreeSteps: true
      )
    ).request
    #expect(request.tools == nil)
    #expect(request.toolChoice == nil)
  }

  @Test func throughASessionTheToolFreeStepRepeatsThePreviousStepsTools() async throws {
    let policy = OpenAIStepPolicy { step in
      step.stepIndex == 0 ? .default : OpenAIStepDecision(tools: .none)
    }
    let transport = ScriptedOpenAITransport(replies: [
      Fixture.toolReply([.echo("call_t", "v")]),
      Fixture.textReply(["answered"]),
    ])
    let session = LanguageModelSession(
      model: Fixture.model(
        transport: transport,
        options: OpenAIRequestOptions(
          retry: .disabled, stepPolicy: policy, listsToolsOnToolFreeSteps: true)
      ),
      tools: [EchoTool()]
    )
    let response = try await session.respond(to: "Go")
    #expect(response.content == "answered")

    let bodies = await transport.requestBodies
    #expect(bodies.count == 2)
    let first = try Fixture.object(bodies[0])
    let second = try Fixture.object(bodies[1])
    #expect(first["tool_choice"] == nil)
    #expect(second["tool_choice"] as? String == "none")
    #expect(try Fixture.jsonValue(second["tools"]!) == Fixture.jsonValue(first["tools"]!))
    #expect(second["parallel_tool_calls"] as? Bool == first["parallel_tool_calls"] as? Bool)
  }

  // MARK: - removesUncallableTools

  @Test func aNarrowedStepListsOnlyTheCallableTools() throws {
    let options = OpenAIRequestOptions(removesUncallableTools: true)
    let request = try build(OpenAIStepDecision(tools: .only(["echo", "ghost"])), options: options)
    #expect(toolNames(request) == ["echo"])
    let sent = try object(request)
    #expect(sent["tool_choice"] == nil)
    #expect(!(try body(request)).contains("allowed_tools"))
    // Exactly one difference from the 0.2 narrowed request: the search tool
    // is gone and `allowed_tools` with it.
    #expect(
      try body(request)
        == Self.prefix + #""parallel_tool_calls":true,"store":false,"stream":true,"tools":["#
        + Self.strictEcho + "]}"
    )
  }

  @Test func aNarrowedStepKeepsBuiltInsAndAPlainChoice() throws {
    let options = OpenAIRequestOptions(removesUncallableTools: true)
    let withWeb = try build(
      OpenAIStepDecision(tools: .only(["echo"])), builtIns: [.webSearch], options: options)
    #expect(toolNames(withWeb) == ["echo", "web_search"])
    #expect(withWeb.toolChoice == nil)

    let required = try build(
      OpenAIStepDecision(tools: .only(["echo"]), toolChoice: .required),
      options: options
    )
    #expect(required.toolChoice == .required)

    let inherited = try build(
      OpenAIStepDecision(tools: .only(["echo"])),
      generationOptions: GenerationOptions(toolCallingMode: .required),
      options: options
    )
    #expect(inherited.toolChoice == .required)

    // A named function that is not callable falls back to GenerationOptions.
    let named = try build(
      OpenAIStepDecision(tools: .only(["echo"]), toolChoice: .function("search")), options: options)
    #expect(named.toolChoice == nil)
    let callable = try build(
      OpenAIStepDecision(tools: .only(["echo"]), toolChoice: .function("echo")), options: options)
    #expect(callable.toolChoice == .function(name: "echo"))
  }

  @Test func removingChangesNothingWhenEveryToolIsCallable() throws {
    let options = OpenAIRequestOptions(removesUncallableTools: true)
    #expect(try body(build(options: options)) == Self.allBody)
    #expect(
      try body(build(OpenAIStepDecision(tools: .only(["search", "echo"])), options: options))
        == Self.allBody)
    #expect(try body(build(OpenAIStepDecision(tools: .none), options: options)) == Self.noneBody)
  }
}

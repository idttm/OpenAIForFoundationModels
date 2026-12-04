import Foundation
import FoundationModels
import Testing

@testable import OpenAIAPI
@_spi(Testing) @testable import OpenAIForFoundationModels

/// Item 5: the per-step policy decides tools, `tool_choice`,
/// `parallel_tool_calls` and a one-off instruction per request.
@Suite struct StepPolicyTests {
  private let model = OpenAIModel(id: "gpt-6-luna")

  private func build(
    _ decision: OpenAIStepDecision,
    tools: [String] = ["echo", "lookup", "notes"],
    builtIns: Set<OpenAIBuiltInTool> = [],
    generationOptions: GenerationOptions = GenerationOptions()
  ) throws -> ResponseRequest {
    let policy = OpenAIStepPolicy { _ in decision }
    return try RequestBuilder.build(
      from: Fixture.request(
        [Fixture.prompt("Go")],
        tools: try tools.map(Fixture.toolDefinition),
        generationOptions: generationOptions
      ),
      model: model,
      builtInTools: builtIns,
      options: OpenAIRequestOptions(stepPolicy: policy)
    ).request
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

  private func wire(_ choice: ToolChoice?) throws -> JSONValue? {
    guard let choice else { return nil }
    return JSONValue.parsed(String(decoding: try JSONEncoder().encode(choice), as: UTF8.self))
  }

  @Test func onlyKeepsEveryToolListedAndAllowsTheSubset() throws {
    let request = try build(OpenAIStepDecision(tools: .only(["lookup", "ghost"])))
    // The tools list (and the prompt-cache prefix) is unchanged.
    #expect(toolNames(request) == ["echo", "lookup", "notes"])
    #expect(request.toolChoice == .allowedTools(mode: .auto, tools: [.function(name: "lookup")]))
    #expect(
      try wire(request.toolChoice)
        == JSONValue.parsed(
          #"{"type":"allowed_tools","mode":"auto","tools":[{"type":"function","name":"lookup"}]}"#
        )
    )
  }

  @Test func onlyWithARequiredChoiceUsesTheRequiredMode() throws {
    let request = try build(
      OpenAIStepDecision(tools: .only(["echo", "notes"]), toolChoice: .required))
    #expect(
      request.toolChoice
        == .allowedTools(
          mode: .required, tools: [.function(name: "echo"), .function(name: "notes")])
    )
    // GenerationOptions `.required` is inherited the same way.
    let inherited = try build(
      OpenAIStepDecision(tools: .only(["echo"])),
      generationOptions: GenerationOptions(toolCallingMode: .required)
    )
    #expect(
      inherited.toolChoice == .allowedTools(mode: .required, tools: [.function(name: "echo")]))
  }

  @Test func onlyEveryEnabledToolSendsAPlainChoice() throws {
    let request = try build(OpenAIStepDecision(tools: .only(["notes", "echo", "lookup"])))
    #expect(request.toolChoice == nil)
    #expect(toolNames(request) == ["echo", "lookup", "notes"])
  }

  @Test func onlyKeepsBuiltInWebSearchCallable() throws {
    let request = try build(OpenAIStepDecision(tools: .only(["echo"])), builtIns: [.webSearch])
    #expect(toolNames(request) == ["echo", "lookup", "notes", "web_search"])
    #expect(
      request.toolChoice
        == .allowedTools(mode: .auto, tools: [.function(name: "echo"), .webSearch])
    )
  }

  @Test func noneSendsNoToolsAtAll() throws {
    for decision in [OpenAIStepDecision(tools: .none), OpenAIStepDecision(tools: .only(["ghost"]))]
    {
      let request = try build(decision)
      #expect(request.tools == nil)
      #expect(request.toolChoice == nil)
      #expect(request.parallelToolCalls == nil)
    }
    // `.none` also removes built-in tools.
    let withBuiltIns = try build(OpenAIStepDecision(tools: .none), builtIns: [.webSearch])
    #expect(withBuiltIns.tools == nil)
  }

  @Test func noneNeverValidatesTheToolsItDoesNotSend() throws {
    let request = Fixture.request(
      [Fixture.prompt("Answer in text")],
      tools: [try Fixture.toolDefinition("echo")]
    )
    let noTools = OpenAIModel(id: "plain", capabilities: .unknown)
    // `.all` sends the tool, so the strict capability gate applies.
    #expect(throws: LanguageModelError.self) {
      _ = try RequestBuilder.build(from: request, model: noTools, strictCapabilities: true)
    }
    // `.none` sends no tool, so nothing about the tool can fail the request.
    let built = try RequestBuilder.build(
      from: request,
      model: noTools,
      strictCapabilities: true,
      options: OpenAIRequestOptions(
        stepPolicy: OpenAIStepPolicy { _ in OpenAIStepDecision(tools: .none) })
    ).request
    #expect(built.tools == nil)
    #expect(built.toolChoice == nil)
  }

  @Test func toolChoiceOverridesGenerationOptions() throws {
    let required = GenerationOptions(toolCallingMode: .required)
    #expect(
      try build(OpenAIStepDecision(toolChoice: .auto), generationOptions: required).toolChoice
        == .auto)
    #expect(try build(OpenAIStepDecision(toolChoice: .required)).toolChoice == .required)
    #expect(
      try build(OpenAIStepDecision(toolChoice: .none), generationOptions: required).toolChoice
        == ToolChoice.disabled)
    #expect(
      try build(OpenAIStepDecision(toolChoice: .function("lookup"))).toolChoice
        == .function(name: "lookup"))
    #expect(try build(.default, generationOptions: required).toolChoice == .required)
    #expect(try build(.default).toolChoice == nil)
    #expect(
      try wire(build(OpenAIStepDecision(toolChoice: .function("lookup"))).toolChoice)
        == JSONValue.parsed(#"{"type":"function","name":"lookup"}"#)
    )
  }

  @Test func aFunctionChoiceForAToolNotCallableFallsBack() throws {
    let required = GenerationOptions(toolCallingMode: .required)
    // Not enabled at all: GenerationOptions decide.
    #expect(
      try build(OpenAIStepDecision(toolChoice: .function("ghost")), generationOptions: required)
        .toolChoice == .required)
    // Enabled but not allowed this step: the allowed set decides.
    let restricted = try build(
      OpenAIStepDecision(tools: .only(["echo"]), toolChoice: .function("lookup")))
    #expect(restricted.toolChoice == .allowedTools(mode: .auto, tools: [.function(name: "echo")]))
  }

  @Test func parallelToolCallsDefaultsToTrueAndFollowsTheDecision() throws {
    #expect(try build(.default).parallelToolCalls == true)
    #expect(try build(OpenAIStepDecision(parallelToolCalls: false)).parallelToolCalls == false)
    #expect(try build(.default, tools: []).parallelToolCalls == nil)
  }

  @Test func theInstructionIsTheLastInputItem() throws {
    let request = try build(OpenAIStepDecision(instruction: "Answer now, in one sentence."))
    #expect(request.input.last == .developer("Answer now, in one sentence."))
    let blank = try build(OpenAIStepDecision(instruction: "   "))
    #expect(blank.input.last?.messageRole == .user)
  }

  // MARK: - Through a session

  @Test func theContextCountsStepsAndCallsAndCarriesStringMetadata() async throws {
    let contexts = Recorder<OpenAIStepContext>()
    let policy = OpenAIStepPolicy { context in
      contexts.append(context)
      return .default
    }
    let transport = ScriptedOpenAITransport(replies: [
      Fixture.toolReply([.echo("call_s", "v")]),
      Fixture.textReply(["done"]),
      Fixture.textReply(["again"]),
    ])
    let session = LanguageModelSession(
      model: Fixture.model(
        transport: transport,
        options: OpenAIRequestOptions(retry: .disabled, stepPolicy: policy)
      ),
      tools: [EchoTool()]
    )
    _ = try await session.respond(to: "Go", metadata: ["myapp.turn": "t1", "myapp.count": 3])
    _ = try await session.respond(to: "Again", metadata: ["myapp.turn": "t2"])

    let seen = contexts.values
    #expect(seen.map(\.stepIndex) == [0, 1, 0])
    #expect(seen.map(\.enabledToolNames) == [["echo"], ["echo"], ["echo"]])
    #expect(seen[0].toolCalls.isEmpty)
    #expect(seen[1].toolCalls == [.init(name: "echo", hasOutput: true, stepIndex: 0)])
    #expect(seen[2].toolCalls.isEmpty)
    #expect(seen[0].metadata == ["myapp.turn": "t1"])
    #expect(seen[1].metadata == ["myapp.turn": "t1"])
    #expect(seen[2].metadata == ["myapp.turn": "t2"])
  }

  @Test func aPolicyShapesEachStepAndItsInstructionStaysOutOfHistory() async throws {
    let policy = OpenAIStepPolicy { step in
      step.stepIndex == 0
        ? OpenAIStepDecision(toolChoice: .required, instruction: "Call echo first.")
        : OpenAIStepDecision(tools: .none)
    }
    let transport = ScriptedOpenAITransport(replies: [
      Fixture.toolReply([.echo("call_i", "v")]),
      Fixture.textReply(["answered"]),
    ])
    let session = LanguageModelSession(
      model: Fixture.model(
        transport: transport,
        options: OpenAIRequestOptions(retry: .disabled, stepPolicy: policy)
      ),
      tools: [EchoTool()]
    )
    let response = try await session.respond(to: "Go")
    #expect(response.content == "answered")

    let bodies = await transport.requestBodies
    let first = try Fixture.object(bodies[0])
    #expect(first["tool_choice"] as? String == "required")
    let firstInput = try Fixture.input(bodies[0])
    #expect(firstInput.last?["role"] as? String == "developer")
    #expect(firstInput.last?["content"] as? String == "Call echo first.")

    let second = try Fixture.object(bodies[1])
    #expect(second["tools"] == nil)
    #expect(second["tool_choice"] == nil)
    let secondText = String(decoding: bodies[1], as: UTF8.self)
    #expect(!secondText.contains("Call echo first."), "the instruction was replayed")
  }

  @Test func aRetryResendsTheSameDecision() async throws {
    let decisions = Recorder<Int>()
    let policy = OpenAIStepPolicy { step in
      decisions.append(step.stepIndex)
      return OpenAIStepDecision(toolChoice: .none)
    }
    var retry = OpenAIRetryPolicy.default
    retry.environment = RetryEnvironment(sleep: { _ in }, random: { 0 })
    let transport = ScriptedOpenAITransport(replies: [
      .error(status: 503, body: Fixture.errorBody("Overloaded", type: "server_error")),
      Fixture.textReply(["ok"]),
    ])
    let session = LanguageModelSession(
      model: Fixture.model(
        transport: transport,
        options: OpenAIRequestOptions(retry: retry, stepPolicy: policy)
      ),
      tools: [EchoTool()]
    )
    _ = try await session.respond(to: "Go")
    #expect(decisions.values == [0])
    let bodies = await transport.requestBodies
    #expect(bodies.count == 2)
    #expect(bodies[0] == bodies[1])
  }

  @Test func policiesAreEqualOnlyByIdentity() {
    let decide: @Sendable (OpenAIStepContext) -> OpenAIStepDecision = { _ in .default }
    let a = OpenAIStepPolicy(decide)
    let b = OpenAIStepPolicy(decide)
    #expect(a == a)
    #expect(a != b)
    #expect(OpenAIRequestOptions(stepPolicy: a) == OpenAIRequestOptions(stepPolicy: a))
    #expect(OpenAIRequestOptions(stepPolicy: a) != OpenAIRequestOptions(stepPolicy: b))
  }
}

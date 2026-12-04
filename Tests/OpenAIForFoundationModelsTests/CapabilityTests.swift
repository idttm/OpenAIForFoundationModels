import Foundation
import FoundationModels
import Testing

@testable import OpenAIAPI
@_spi(Testing) @testable import OpenAIForFoundationModels

/// P1-1: model ids newer than the family table, and an app's GPT-6 ids, get
/// working capabilities; framework hints never throw.
@Suite struct CapabilityTests {
  @Generable
  struct Plan: Equatable, Sendable {
    var title: String
    var days: Int
  }

  @Test(arguments: [
    "gpt-6-luna", "gpt-6-sol", "gpt-6-astra", "gpt-6.1-sol", "GPT-6-Luna-2026-09-01",
  ])
  func gpt6IdsGetEveryCapability(id: String) {
    let model = OpenAILanguageModel(name: id, auth: .apiKey("sk-test"))
    #expect(model.model.capabilities.toolCalling)
    #expect(model.model.capabilities.guidedGeneration)
    #expect(model.model.capabilities.vision)
    #expect(model.model.capabilities.reasoning)
    #expect(!model.model.capabilities.sampling, "GPT-6 models reject temperature")
    #expect(model.capabilities.contains(.toolCalling))
    #expect(model.capabilities.contains(.guidedGeneration))
    #expect(model.capabilities.contains(.vision))
    #expect(model.capabilities.contains(.reasoning))
  }

  @Test func gpt6EffortSetsFollowTheFamily() {
    #expect(
      !OpenAIModel(id: "gpt-6-astra").reasoning!.supportedEfforts.contains(
        OpenAIReasoning.Effort.none))
    #expect(!OpenAIModel(id: "gpt-6.1-sol").reasoning!.supportedEfforts.contains(.minimal))
    #expect(
      OpenAIModel(id: "gpt-6-luna").reasoning!.supportedEfforts.contains(
        OpenAIReasoning.Effort.none))
    #expect(!OpenAIModel(id: "gpt-6-luna").reasoning!.supportedEfforts.contains(.minimal))
    #expect(OpenAIModel(id: "o4-mini").reasoning!.supportedEfforts == [.high, .medium, .low])
  }

  @Test func anIdOutsideTheFamiliesIsPermissive() {
    let model = OpenAIModel(id: "acme-next-1")
    #expect(model.capabilities == .permissiveUnknown)
    #expect(model.reasoning == .defaultForOpenAI)
    // A fine-tune is inferred as its base model.
    #expect(OpenAIModel(id: "ft:gpt-4o-mini:org::abc123").capabilities.sampling)
    #expect(!OpenAIModel(id: "ft:gpt-4o-mini:org::abc123").capabilities.reasoning)
  }

  @Test(arguments: ["text-embedding-3-large", "gpt-image-1", "dall-e-3", "whisper-1", "tts-1"])
  func nonChatSurfacesGetNothing(id: String) {
    #expect(OpenAIModel(id: id).capabilities == .unknown)
  }

  /// The README quick start shape with a default model id, end to end:
  /// tools, a fixed effort and a typed answer are sent and nothing throws.
  @Test func gpt6SessionSendsToolsReasoningAndSchemaWithoutThrowing() async throws {
    let transport = ScriptedOpenAITransport(replies: [
      Fixture.textReply(["Day 1: …"]),
      Fixture.textReply([#"{"title":"Kyoto","days":3}"#]),
    ])
    let model = OpenAILanguageModel(
      name: "gpt-6-luna",
      auth: .apiKey("sk-test"),
      reasoning: .effort(.high),
      transport: transport,
      requestOptions: OpenAIRequestOptions(retry: .disabled)
    )
    let session = LanguageModelSession(model: model, tools: [EchoTool()])

    let answer = try await session.respond(to: "Plan a weekend in Kyoto.")
    #expect(answer.content == "Day 1: …")
    let plan = try await session.respond(to: "As a plan.", generating: Plan.self)
    #expect(plan.content == Plan(title: "Kyoto", days: 3))

    let bodies = await transport.requestBodies
    #expect(bodies.count == 2)
    let first = try Fixture.object(bodies[0])
    #expect(first["model"] as? String == "gpt-6-luna")
    #expect((first["reasoning"] as? [String: Any])?["effort"] as? String == "high")
    let tools = try #require(first["tools"] as? [[String: Any]])
    #expect(tools.map { $0["name"] as? String } == ["echo"])
    #expect(first["include"] as? [String] == ["reasoning.encrypted_content"])
    #expect(first["temperature"] == nil)

    let second = try Fixture.object(bodies[1])
    let format = (second["text"] as? [String: Any])?["format"] as? [String: Any]
    #expect(format?["type"] as? String == "json_schema")
  }

  @Test func explicitlyUnknownCapabilitiesStillThrowTheNativeError() throws {
    let request = Fixture.request(
      [Fixture.prompt("Use a tool")],
      tools: [try Fixture.toolDefinition("echo")]
    )
    do {
      _ = try RequestBuilder.build(
        from: request,
        model: OpenAIModel(id: "plain", capabilities: .unknown),
        strictCapabilities: true
      )
      Issue.record("tools on a model without tool calling were sent")
    } catch let error as LanguageModelError {
      guard case .unsupportedCapability(let value) = error else {
        Issue.record("expected unsupportedCapability, got \(error)")
        return
      }
      #expect(value.capability == .toolCalling)
      #expect(
        error.openAIError == .unsupportedCapability("plain does not advertise function calling."))
    }
  }

  @Test func aFrameworkHintOnANonReasoningModelIsDropped() throws {
    let request = Fixture.request(
      [Fixture.prompt("Think hard")],
      contextOptions: ContextOptions(reasoningLevel: .deep)
    )
    let built = try RequestBuilder.build(
      from: request,
      model: OpenAIModel(id: "gpt-4o-mini"),
      strictCapabilities: true
    )
    #expect(built.request.reasoning == nil)
    #expect(built.request.include == nil)

    // Only a fixed `reasoning:` is a demand.
    #expect(throws: LanguageModelError.self) {
      _ = try RequestBuilder.build(
        from: request,
        model: OpenAIModel(id: "gpt-4o-mini"),
        fixedReasoning: .effort(.high),
        strictCapabilities: true
      )
    }
  }

  @Test func theCatalogDefaultEffortYieldsToRequestHints() throws {
    let model = OpenAILanguageModel(catalogModel: OpenAIModel(id: "gpt-6-luna"), auth: .apiKey("k"))
    let configuration = model.executorConfiguration
    #expect(configuration.fixedReasoning == nil)
    #expect(configuration.defaultReasoning == .effort(.medium))

    func effort(_ contextOptions: ContextOptions, metadata: [String: String] = [:]) throws
      -> String?
    {
      try RequestBuilder.build(
        from: Fixture.request(
          [Fixture.prompt("Hi")],
          contextOptions: contextOptions,
          metadata: metadata
        ),
        model: configuration.model,
        fixedReasoning: configuration.fixedReasoning,
        defaultReasoning: configuration.defaultReasoning
      ).request.reasoning?.effort?.rawValue
    }
    #expect(try effort(ContextOptions()) == "medium")
    #expect(try effort(ContextOptions(reasoningLevel: .light)) == "low")
    #expect(
      try effort(
        ContextOptions(reasoningLevel: .light),
        metadata: [OpenAIRequestMetadata.reasoningEffort: "high"]) == "high")

    // An explicit `reasoning:` stays fixed.
    let fixed = OpenAILanguageModel(
      catalogModel: OpenAIModel(id: "gpt-6-luna"),
      auth: .apiKey("k"),
      reasoning: .effort(.low)
    )
    #expect(fixed.executorConfiguration.fixedReasoning == .effort(.low))
    #expect(fixed.executorConfiguration.defaultReasoning == nil)
  }

  @Test func theCatalogKeepsUnknownFamilyIds() async throws {
    let transport = ScriptedOpenAITransport(replies: [
      .init(
        body: Data(
          #"{"object":"list","data":[{"id":"text-embedding-3-large"},{"id":"gpt-6-luna","owned_by":"openai"},{"id":"acme-next"},{"id":"whisper-1"}]}"#
            .utf8
        )
      )
    ])
    let catalog = try OpenAIModelCatalog(auth: .apiKey("sk-test"), transport: transport)
    let models = try await catalog.refresh()
    #expect(models.map(\.id) == ["acme-next", "gpt-6-luna"])
    let luna = try await catalog.resolve(id: "gpt-6-luna", refreshIfNeeded: false)
    #expect(luna.isCatalogBacked)
    #expect(luna.capabilities.toolCalling)
    let request = try #require(await transport.requests.first)
    #expect(request.url?.path == "/v1/models")
  }
}

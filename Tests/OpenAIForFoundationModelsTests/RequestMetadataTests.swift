import Foundation
import FoundationModels
import Testing

@testable import OpenAIAPI
@_spi(Testing) @testable import OpenAIForFoundationModels

/// Item 5: per-request values through `metadata:` instead of new executors.
@Suite struct RequestMetadataTests {
  @Test func metadataKeysOverrideTheModelValues() async throws {
    let transport = ScriptedOpenAITransport(replies: [
      Fixture.textReply(["one"]), Fixture.textReply(["two"]),
    ])
    let session = LanguageModelSession(
      model: Fixture.model(
        transport: transport,
        promptCacheKey: "model-key",
        safetyIdentifier: "model-user"
      )
    )
    _ = try await session.respond(
      to: "First",
      metadata: [
        OpenAIRequestMetadata.promptCacheKey: "chat-42",
        OpenAIRequestMetadata.safetyIdentifier: "user-7",
        OpenAIRequestMetadata.reasoningEffort: "low",
      ]
    )
    _ = try await session.respond(
      to: "Second", metadata: [OpenAIRequestMetadata.promptCacheKey: "   "])

    let bodies = await transport.requestBodies
    let first = try Fixture.object(bodies[0])
    #expect(first["prompt_cache_key"] as? String == "chat-42")
    #expect(first["safety_identifier"] as? String == "user-7")
    #expect((first["reasoning"] as? [String: Any])?["effort"] as? String == "low")

    // Blank values fall back to the model's own.
    let second = try Fixture.object(bodies[1])
    #expect(second["prompt_cache_key"] as? String == "model-key")
    #expect(second["safety_identifier"] as? String == "model-user")
    #expect(second["reasoning"] == nil)
  }

  @Test func aRequestEffortWinsOverAFixedOneAndIsClampedToTheModel() throws {
    func effort(_ model: OpenAIModel, fixed: OpenAIReasoning?, requested: String) throws -> String?
    {
      try RequestBuilder.build(
        from: Fixture.request(
          [Fixture.prompt("Hi")],
          contextOptions: ContextOptions(reasoningLevel: .deep),
          metadata: [OpenAIRequestMetadata.reasoningEffort: requested]
        ),
        model: model,
        fixedReasoning: fixed
      ).request.reasoning?.effort?.rawValue
    }
    #expect(
      try effort(OpenAIModel(id: "gpt-6-luna"), fixed: .effort(.high), requested: "none") == "none")
    // Astra takes neither `none` nor `minimal`: the nearest is `low`.
    #expect(try effort(OpenAIModel(id: "gpt-6-astra"), fixed: nil, requested: "none") == "low")
    #expect(try effort(OpenAIModel(id: "gpt-6-luna"), fixed: nil, requested: "off") == "none")
    // An unknown value is ignored: the hint (`.deep` → high) decides.
    #expect(try effort(OpenAIModel(id: "gpt-6-luna"), fixed: nil, requested: "turbo") == "high")
    // A model without reasoning ignores it, even with strict capabilities.
    #expect(try effort(OpenAIModel(id: "gpt-4.1"), fixed: nil, requested: "high") == nil)
  }

  @Test func theStepContextSeesOnlyStringValues() {
    let context = OpenAIStepContext(
      transcript: Transcript(entries: [Fixture.prompt("Hi")]),
      enabledTools: [],
      metadata: [
        "a": GeneratedContent("x"),
        "b": GeneratedContent(2),
      ]
    )
    #expect(context.metadata == ["a": "x"])
    #expect(context.stepIndex == 0)
  }
}

/// One executor per configuration: values with an identity are reused, not
/// re-created per model value.
@Suite struct ExecutorIdentityTests {
  @Test func aHandlePassedAsTheTransportIsUsedAsIs() {
    let handle = OpenAITransportHandle(ScriptedOpenAITransport())
    let first = OpenAILanguageModel(name: "gpt-6-luna", auth: .apiKey("k"), transport: handle)
    let second = OpenAILanguageModel(name: "gpt-6-luna", auth: .apiKey("k"), transport: handle)
    #expect(first.transport == handle)
    #expect(first.executorConfiguration == second.executorConfiguration)

    // A bare transport gets a new handle each time: a new executor.
    let scripted = ScriptedOpenAITransport()
    let a = OpenAILanguageModel(name: "gpt-6-luna", auth: .apiKey("k"), transport: scripted)
    let b = OpenAILanguageModel(name: "gpt-6-luna", auth: .apiKey("k"), transport: scripted)
    #expect(a.executorConfiguration != b.executorConfiguration)
  }

  @Test func oneOptionsValueKeepsOneExecutorAcrossModelValues() {
    let pricing = OpenAIPricing { _, _ in nil }
    let policy = OpenAIStepPolicy { _ in .default }
    let options = OpenAIRequestOptions(stepPolicy: policy, pricing: pricing)
    let a = OpenAILanguageModel(name: "gpt-6-luna", auth: .apiKey("k"), requestOptions: options)
    let b = OpenAILanguageModel(name: "gpt-6-luna", auth: .apiKey("k"), requestOptions: options)
    #expect(a.executorConfiguration == b.executorConfiguration)
    let rebuilt = OpenAILanguageModel(
      name: "gpt-6-luna",
      auth: .apiKey("k"),
      requestOptions: OpenAIRequestOptions(
        stepPolicy: policy, pricing: OpenAIPricing { _, _ in nil })
    )
    #expect(a.executorConfiguration != rebuilt.executorConfiguration)
  }

  @Test func aSharedHandleStillServesEveryRequest() async throws {
    let scripted = ScriptedOpenAITransport(replies: [
      Fixture.textReply(["one"]), Fixture.textReply(["two"]),
    ])
    let handle = OpenAITransportHandle(scripted)
    let options = OpenAIRequestOptions(retry: .disabled)
    let first = LanguageModelSession(
      model: OpenAILanguageModel(
        name: "gpt-6-luna", auth: .apiKey("k"), transport: handle, requestOptions: options)
    )
    let second = LanguageModelSession(
      model: OpenAILanguageModel(
        name: "gpt-6-luna", auth: .apiKey("k"), transport: handle, requestOptions: options)
    )
    #expect(try await first.respond(to: "A").content == "one")
    #expect(try await second.respond(to: "B").content == "two")
    #expect((await scripted.requestBodies).count == 2)
  }
}

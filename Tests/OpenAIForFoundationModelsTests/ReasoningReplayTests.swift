import Foundation
import FoundationModels
import Testing

@testable import OpenAIAPI
@_spi(Testing) @testable import OpenAIForFoundationModels

/// Item 7: reasoning items go back with their tool calls; `include`,
/// summaries and per-model efforts; one correction of rejected settings.
@Suite struct ReasoningReplayTests {
  @Test func aToolRoundSendsItsReasoningItemBackBeforeItsCall() async throws {
    let transport = ScriptedOpenAITransport(replies: [
      Fixture.toolReply(
        [.echo("call_r", "v")],
        reasoning: [.init(id: "rs_1", encrypted: "enc-1", summary: ["Plan the lookup."])]
      ),
      Fixture.textReply(["thought through"]),
      Fixture.textReply(["next turn"]),
    ])
    let session = LanguageModelSession(
      model: Fixture.model(transport: transport),
      tools: [EchoTool()]
    )
    let response = try await session.respond(to: "Think, then use the tool.")
    #expect(response.content == "thought through")

    // The transcript holds the item for later requests.
    let stored = session.transcript.flatMap { entry -> [ReplayableReasoning] in
      if case .reasoning(let reasoning) = entry { return ReplayableReasoning.items(in: reasoning) }
      return []
    }
    #expect(stored == [ReplayableReasoning(id: "rs_1", encryptedContent: "enc-1", summary: ["Plan the lookup."])])

    let bodies = await transport.requestBodies
    let first = try Fixture.object(bodies[0])
    #expect(first["include"] as? [String] == ["reasoning.encrypted_content"])
    #expect(first["store"] as? Bool == false)
    #expect((first["reasoning"] as? [String: Any])?["summary"] == nil, "summaries are opt-in")

    let input = try Fixture.input(bodies[1])
    #expect(Fixture.shape(input) == ["user", "reasoning", "function_call", "function_call_output"])
    #expect(
      try Fixture.jsonValue(input[1])
        == JSONValue.parsed(
          #"{"type":"reasoning","id":"rs_1","encrypted_content":"enc-1","summary":[{"type":"summary_text","text":"Plan the lookup."}]}"#
        )
    )
    // The call keeps its item id because its reasoning item goes with it.
    #expect(input[2]["id"] as? String == "fc_call_r")
    #expect(input[2]["call_id"] as? String == "call_r")

    // The next turn still sends the same prefix (cache-stable).
    _ = try await session.respond(to: "And again.")
    let next = try Fixture.input(try #require(await transport.requestBodies.last))
    #expect(Array(Fixture.shape(next).prefix(4)) == ["user", "reasoning", "function_call", "function_call_output"])
  }

  @Test func reasoningWithoutACallOfItsStepIsNotSent() throws {
    let entries: [Transcript.Entry] = [
      Fixture.prompt("Hi"),
      try Fixture.reasoning([.init(id: "rs_answer", encryptedContent: "enc", summary: [])]),
      Fixture.response("Hello."),
      Fixture.prompt("Use the tool"),
      try Fixture.reasoning([.init(id: "rs_trimmed", encryptedContent: "enc", summary: [])]),
      try Fixture.calls(["call_t"], itemIDs: ["fc_t"]),
    ]
    let input = try RequestBuilder.build(
      from: Fixture.request(entries),
      model: OpenAIModel(id: "gpt-6-luna")
    ).request.input
    #expect(!input.contains { if case .reasoning = $0 { return true } else { return false } })
    #expect(!input.contains { if case .functionCall = $0 { return true } else { return false } })
  }

  @Test func aCallKeepsItsItemIDOnlyWithItsReasoning() throws {
    // Reasoning written by another executor carries no Responses item.
    let foreign = Transcript.Entry.reasoning(
      Transcript.Reasoning(segments: [Fixture.text("other model's thoughts")])
    )
    let input = try RequestBuilder.build(
      from: Fixture.request([
        Fixture.prompt("Go"),
        foreign,
        try Fixture.calls(["call_f"], itemIDs: ["fc_f"]),
        Fixture.output("call_f", "v"),
      ]),
      model: OpenAIModel(id: "gpt-6-luna")
    ).request.input
    let ids = input.compactMap { item -> String?? in
      if case .functionCall(let id, _, _, _) = item { return .some(id) }
      return nil
    }
    #expect(ids == [nil], "the call kept an item id without its reasoning item")
    #expect(!input.contains { if case .reasoning = $0 { return true } else { return false } })
  }

  @Test func storedResponsesReplayReasoningByIDWithoutInclude() throws {
    let built = try RequestBuilder.build(
      from: Fixture.request([
        Fixture.prompt("Go"),
        try Fixture.reasoning([.init(id: "rs_s", encryptedContent: nil, summary: [])]),
        try Fixture.calls(["call_s"], itemIDs: ["fc_s"]),
        Fixture.output("call_s", "v"),
      ]),
      model: OpenAIModel(id: "gpt-6-luna"),
      storeResponses: true
    ).request
    #expect(built.include == nil)
    #expect(built.input[1] == .reasoning(id: "rs_s", encryptedContent: nil, summary: []))
    guard case .functionCall(let id, _, _, _) = built.input[2] else {
      Issue.record("expected the call after its reasoning")
      return
    }
    #expect(id == "fc_s")

    // Stateless, an item without encrypted content cannot be resolved: not sent.
    let stateless = try RequestBuilder.build(
      from: Fixture.request([
        Fixture.prompt("Go"),
        try Fixture.reasoning([.init(id: "rs_s", encryptedContent: nil, summary: [])]),
        try Fixture.calls(["call_s"], itemIDs: ["fc_s"]),
        Fixture.output("call_s", "v"),
      ]),
      model: OpenAIModel(id: "gpt-6-luna")
    ).request
    #expect(!stateless.input.contains { if case .reasoning = $0 { return true } else { return false } })
  }

  @Test func summariesAreSentOnlyWhenRequested() throws {
    let request = Fixture.request([Fixture.prompt("Hi")], contextOptions: ContextOptions(reasoningLevel: .moderate))
    let plain = try RequestBuilder.build(from: request, model: OpenAIModel(id: "gpt-6-luna")).request
    #expect(plain.reasoning == ReasoningConfig(effort: .medium, summary: nil))
    let summarized = try RequestBuilder.build(
      from: request,
      model: OpenAIModel(id: "gpt-6-luna"),
      options: OpenAIRequestOptions(reasoningSummary: .auto)
    ).request
    #expect(summarized.reasoning == ReasoningConfig(effort: .medium, summary: .auto))
  }

  // MARK: - One correction of rejected reasoning settings

  private static let unsupportedMinimal = Fixture.errorBody(
    "Unsupported value: 'reasoning.effort' does not support 'minimal' with this model. Supported values are: 'low', 'medium', and 'high'.",
    code: "unsupported_value",
    param: "reasoning.effort"
  )

  /// Claims every effort, so the request really sends `minimal`.
  private func everyEffortModel(_ transport: ScriptedOpenAITransport) -> OpenAILanguageModel {
    Fixture.model(
      transport: transport,
      reasoningSupport: .defaultForOpenAI,
      reasoning: .effort(.minimal)
    )
  }

  @Test func anUnsupportedEffortIsCorrectedFromTheErrorOnce() async throws {
    let transport = ScriptedOpenAITransport(replies: [
      .error(status: 400, body: Self.unsupportedMinimal),
      Fixture.textReply(["corrected"]),
    ])
    let session = LanguageModelSession(model: everyEffortModel(transport))
    let response = try await session.respond(to: "Quick one.")
    #expect(response.content == "corrected")

    let bodies = await transport.requestBodies
    #expect(bodies.count == 2)
    let first = try Fixture.object(bodies[0])
    let second = try Fixture.object(bodies[1])
    #expect((first["reasoning"] as? [String: Any])?["effort"] as? String == "minimal")
    #expect((second["reasoning"] as? [String: Any])?["effort"] as? String == "low")
    #expect(OpenAIUsageMetadata.attempts(from: response.usage) == 2)
  }

  @Test func theCorrectionHappensOnlyOnce() async throws {
    let transport = ScriptedOpenAITransport(replies: [
      .error(status: 400, body: Self.unsupportedMinimal),
      .error(status: 400, body: Self.unsupportedMinimal),
      Fixture.textReply(["never"]),
    ])
    let session = LanguageModelSession(model: everyEffortModel(transport))
    do {
      _ = try await session.respond(to: "Quick one.")
      Issue.record("a second rejection was corrected again")
    } catch let error as OpenAIError {
      guard case .http(400, _) = error else {
        Issue.record("expected HTTP 400, got \(error)")
        return
      }
    }
    #expect((await transport.requestBodies).count == 2)
  }

  @Test func aModelWithoutReasoningIsResentWithoutIt() async throws {
    let transport = ScriptedOpenAITransport(replies: [
      .error(
        status: 400,
        body: Fixture.errorBody(
          "Unsupported parameter: 'reasoning.effort' is not supported with this model.",
          code: "unsupported_parameter",
          param: "reasoning.effort"
        )
      ),
      Fixture.textReply(["plain"]),
    ])
    // An unknown id is permissive: reasoning and `include` are sent first.
    let session = LanguageModelSession(
      model: Fixture.model("acme-chat", transport: transport, reasoning: .effort(.low))
    )
    _ = try await session.respond(to: "Hi")
    let bodies = await transport.requestBodies
    let first = try Fixture.object(bodies[0])
    #expect(first["reasoning"] != nil)
    #expect(first["include"] != nil)
    let second = try Fixture.object(bodies[1])
    #expect(second["reasoning"] == nil)
    #expect(second["include"] == nil)
  }

  @Test func aRejectedSummaryOrIncludeIsDropped() async throws {
    let transport = ScriptedOpenAITransport(replies: [
      .error(
        status: 400,
        body: Fixture.errorBody(
          "Your organization must be verified to generate reasoning summaries.",
          code: "unsupported_value",
          param: "reasoning.summary"
        )
      ),
      Fixture.textReply(["ok"]),
    ])
    let session = LanguageModelSession(
      model: Fixture.model(
        transport: transport,
        reasoning: .effort(.low),
        options: OpenAIRequestOptions(retry: .disabled, reasoningSummary: .auto)
      )
    )
    _ = try await session.respond(to: "Hi")
    let bodies = await transport.requestBodies
    let first = try Fixture.object(bodies[0])
    #expect((first["reasoning"] as? [String: Any])?["summary"] as? String == "auto")
    let secondBody = try Fixture.object(bodies[1])
    let second = try #require(secondBody["reasoning"] as? [String: Any])
    #expect(second["summary"] == nil)
    #expect(second["effort"] as? String == "low")

    let request = ResponseRequest(model: "m", input: [], include: ["reasoning.encrypted_content"])
    let adjusted = ReasoningCompatibility.adjusted(
      request,
      after: APIError(
        kind: .invalidRequest,
        message: "Encrypted content is not supported with this model.",
        statusCode: 400,
        param: "include"
      ),
      model: OpenAIModel(id: "m")
    )
    #expect(adjusted?.include == nil)
    #expect(adjusted != nil)
  }

  @Test func supportedEffortsAreReadFromTheMessage() {
    #expect(
      ReasoningCompatibility.supportedEfforts(
        in: "Unsupported value: 'reasoning.effort' does not support 'none'. Supported values are: 'low', 'medium', 'high', and 'xhigh'."
      ) == [.low, .medium, .high, .xhigh]
    )
    #expect(ReasoningCompatibility.supportedEfforts(in: "Something else.").isEmpty)
  }
}

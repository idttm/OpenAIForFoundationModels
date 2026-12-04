import Foundation
import FoundationModels
import Testing

@testable import OpenAIAPI
@_spi(Testing) @testable import OpenAIForFoundationModels

/// Reasoning items go back only with their own step, in OpenAI's order, to
/// the same model and within the turn; rejected reasoning settings are
/// corrected (at most two kinds per request) and remembered.
@Suite struct ReasoningReplayTests {
  private let luna = OpenAIModel(id: "gpt-6-luna")

  private func input(
    _ entries: [Transcript.Entry],
    model: OpenAIModel? = nil,
    storeResponses: Bool = false
  ) throws -> [ResponseInputItem] {
    try RequestBuilder.build(
      from: Fixture.request(entries),
      model: model ?? luna,
      storeResponses: storeResponses
    ).request.input
  }

  private func hasReasoning(_ items: [ResponseInputItem]) -> Bool {
    items.contains { if case .reasoning = $0 { return true } else { return false } }
  }

  private func callItemIDs(_ items: [ResponseInputItem]) -> [String?] {
    items.compactMap { item -> String?? in
      if case .functionCall(let id, _, _, _) = item { return .some(id) }
      return nil
    }
  }

  // MARK: - Through a session

  @Test func aToolRoundSendsItsStepBackAndTheNextTurnDoesNot() async throws {
    let transport = ScriptedOpenAITransport(replies: [
      Fixture.toolReply(
        [.echo("call_r", "v")],
        reasoning: [.init(id: "rs_1", encrypted: "enc-1", summary: ["Plan the lookup."])]
      ),
      Fixture.textReply(["thought through"]),
      Fixture.textReply(["next turn"]),
    ])
    let session = LanguageModelSession(
      model: Fixture.model(transport: transport), tools: [EchoTool()])
    let response = try await session.respond(to: "Think, then use the tool.")
    #expect(response.content == "thought through")

    // The transcript holds the step, with the model that produced it.
    let steps = Fixture.steps(in: session.transcript)
    #expect(
      steps == [
        ReplayableStep(
          items: [
            .reasoning(
              item: ReplayableReasoning(
                id: "rs_1", encryptedContent: "enc-1", summary: ["Plan the lookup."],
                model: "gpt-6-luna"
              )
            ),
            .functionCall(id: "fc_call_r", callID: "call_r"),
          ],
          omitsHostedItems: false
        )
      ]
    )

    let bodies = await transport.requestBodies
    let first = try Fixture.object(bodies[0])
    #expect(first["include"] as? [String] == ["reasoning.encrypted_content"])
    #expect((first["reasoning"] as? [String: Any])?["summary"] == nil, "summaries are opt-in")

    let second = try Fixture.input(bodies[1])
    #expect(
      Fixture.shape(second) == ["user", "reasoning", "function_call", "function_call_output"])
    #expect(
      try Fixture.jsonValue(second[1])
        == JSONValue.parsed(
          #"{"type":"reasoning","id":"rs_1","encrypted_content":"enc-1","summary":[{"type":"summary_text","text":"Plan the lookup."}]}"#
        )
    )
    #expect(second[2]["id"] as? String == "fc_call_r")

    // The next turn: the earlier step goes back plainly, without its ids.
    _ = try await session.respond(to: "And again.")
    let third = try Fixture.input(try #require(await transport.requestBodies.last))
    #expect(
      Fixture.shape(third) == [
        "user", "function_call", "function_call_output", "assistant", "user",
      ])
    #expect(third[1]["id"] == nil)
  }

  @Test func aPreambleMessageKeepsItsPlaceAndItsIDWithItsReasoning() async throws {
    let arguments = Fixture.json(#"{"value":"v"}"#)
    let transport = ScriptedOpenAITransport(replies: [
      .sse([
        #"{"type":"response.created","response":{"id":"resp_p","model":"gpt-6-luna"}}"#,
        #"{"type":"response.output_item.added","output_index":0,"item":{"id":"rs_p","type":"reasoning","summary":[]}}"#,
        #"{"type":"response.output_item.done","output_index":0,"item":{"id":"rs_p","type":"reasoning","encrypted_content":"enc-p","summary":[]}}"#,
        #"{"type":"response.output_item.added","output_index":1,"item":{"id":"msg_p","type":"message","role":"assistant","content":[]}}"#,
        #"{"type":"response.output_text.delta","item_id":"msg_p","output_index":1,"delta":"Let me check."}"#,
        #"{"type":"response.output_item.added","output_index":2,"item":{"id":"fc_p","type":"function_call","call_id":"call_p","name":"echo","arguments":\#(arguments)}}"#,
        #"{"type":"response.completed","response":{"id":"resp_p","status":"completed"}}"#,
      ]),
      Fixture.textReply(["done"]),
    ])
    let session = LanguageModelSession(
      model: Fixture.model(transport: transport), tools: [EchoTool()])
    _ = try await session.respond(to: "Check it.")

    let second = try Fixture.input(try #require(await transport.requestBodies.last))
    #expect(
      Fixture.shape(second) == [
        "user", "reasoning", "assistant", "function_call", "function_call_output",
      ])
    #expect(
      try Fixture.jsonValue(second[2])
        == JSONValue.parsed(
          #"{"type":"message","role":"assistant","id":"msg_p","status":"completed","content":[{"type":"output_text","text":"Let me check.","annotations":[]}]}"#
        )
    )
    #expect(second[3]["id"] as? String == "fc_p")
  }

  @Test func aHostedToolItemDropsItsStepsReasoningAndIDs() async throws {
    let arguments = Fixture.json(#"{"value":"v"}"#)
    let transport = ScriptedOpenAITransport(replies: [
      .sse([
        #"{"type":"response.created","response":{"id":"resp_w","model":"gpt-6-luna"}}"#,
        #"{"type":"response.output_item.done","output_index":0,"item":{"id":"rs_w","type":"reasoning","encrypted_content":"enc-w","summary":[]}}"#,
        #"{"type":"response.output_item.added","output_index":1,"item":{"id":"ws_1","type":"web_search_call","status":"completed"}}"#,
        #"{"type":"response.output_item.added","output_index":2,"item":{"id":"fc_w","type":"function_call","call_id":"call_w","name":"echo","arguments":\#(arguments)}}"#,
        #"{"type":"response.completed","response":{"id":"resp_w","status":"completed"}}"#,
      ]),
      Fixture.textReply(["done"]),
    ])
    let session = LanguageModelSession(
      model: Fixture.model(transport: transport, builtInTools: [.webSearch]),
      tools: [EchoTool()]
    )
    _ = try await session.respond(to: "Search, then echo.")

    #expect(Fixture.steps(in: session.transcript).first?.omitsHostedItems == true)
    let second = try Fixture.input(try #require(await transport.requestBodies.last))
    #expect(Fixture.shape(second) == ["user", "function_call", "function_call_output"])
    #expect(second[1]["id"] == nil)
  }

  // MARK: - Replay rules

  @Test func aCallDroppedByRepairDropsItsStepsReasoningAndIDs() throws {
    let items = try input([
      Fixture.prompt("Two lookups"),
      try Fixture.reasoning([
        Fixture.rs("rs_d"),
        .functionCall(id: "fc_a", callID: "call_a"),
        .functionCall(id: "fc_b", callID: "call_b"),
      ]),
      try Fixture.calls(["call_a", "call_b"], itemIDs: ["fc_a", "fc_b"]),
      Fixture.output("call_a", "alpha"),
    ])
    #expect(!hasReasoning(items))
    #expect(callItemIDs(items) == [nil])
  }

  @Test func anotherModelsReasoningIsNeverSent() throws {
    let entries: [Transcript.Entry] = [
      Fixture.prompt("Go"),
      try Fixture.reasoning([
        Fixture.rs("rs_sol", model: "gpt-6-sol"), .functionCall(id: "fc_s", callID: "call_s"),
      ]),
      try Fixture.calls(["call_s"], itemIDs: ["fc_s"]),
      Fixture.output("call_s", "v"),
    ]
    let items = try input(entries)
    #expect(!hasReasoning(items))
    #expect(callItemIDs(items) == [nil])
    // The model that produced it does get it back.
    let own = try input(entries, model: OpenAIModel(id: "gpt-6-sol"))
    #expect(hasReasoning(own))
    #expect(callItemIDs(own) == ["fc_s"])
  }

  @Test func anEarlierTurnsReasoningIsNeverSent() throws {
    let items = try input([
      Fixture.prompt("First"),
      try Fixture.reasoning([Fixture.rs("rs_old"), .functionCall(id: "fc_o", callID: "call_o")]),
      try Fixture.calls(["call_o"], itemIDs: ["fc_o"]),
      Fixture.output("call_o", "v"),
      Fixture.response("Answered."),
      Fixture.prompt("Second"),
    ])
    #expect(!hasReasoning(items))
    #expect(callItemIDs(items) == [nil])
  }

  @Test func reasoningWithoutACallOfItsStepIsNotSent() throws {
    let items = try input([
      Fixture.prompt("Use the tool"),
      try Fixture.reasoning([Fixture.rs("rs_trimmed"), .functionCall(id: "fc_t", callID: "call_t")]
      ),
      try Fixture.calls(["call_t"], itemIDs: ["fc_t"]),
    ])
    #expect(!hasReasoning(items))
    #expect(callItemIDs(items).isEmpty)
  }

  @Test func aForeignReasoningEntryLeavesNoItemIDs() throws {
    let foreign = Transcript.Entry.reasoning(
      Transcript.Reasoning(segments: [Fixture.text("other model's thoughts")])
    )
    let items = try input([
      Fixture.prompt("Go"),
      foreign,
      try Fixture.calls(["call_f"], itemIDs: ["fc_f"]),
      Fixture.output("call_f", "v"),
    ])
    #expect(callItemIDs(items) == [nil])
    #expect(!hasReasoning(items))
  }

  @Test func storedResponsesReplayReasoningByIDWithoutInclude() throws {
    let entries: [Transcript.Entry] = [
      Fixture.prompt("Go"),
      try Fixture.reasoning([
        Fixture.rs("rs_s", encrypted: nil), .functionCall(id: "fc_s", callID: "call_s"),
      ]),
      try Fixture.calls(["call_s"], itemIDs: ["fc_s"]),
      Fixture.output("call_s", "v"),
    ]
    let stored = try RequestBuilder.build(
      from: Fixture.request(entries), model: luna, storeResponses: true
    ).request
    #expect(stored.include == nil)
    #expect(stored.input[1] == .reasoning(id: "rs_s", encryptedContent: nil, summary: []))
    #expect(callItemIDs(stored.input) == ["fc_s"])

    // Stateless, an item without encrypted content cannot be resolved.
    let stateless = try input(entries)
    #expect(!hasReasoning(stateless))
    #expect(callItemIDs(stateless) == [nil])
  }

  @Test func summariesAreSentOnlyWhenRequested() throws {
    let request = Fixture.request(
      [Fixture.prompt("Hi")], contextOptions: ContextOptions(reasoningLevel: .moderate))
    let plain = try RequestBuilder.build(from: request, model: luna).request
    #expect(plain.reasoning == ReasoningConfig(effort: .medium, summary: nil))
    let summarized = try RequestBuilder.build(
      from: request,
      model: luna,
      options: OpenAIRequestOptions(reasoningSummary: .auto)
    ).request
    #expect(summarized.reasoning == ReasoningConfig(effort: .medium, summary: .auto))
  }

  // MARK: - Corrections of rejected settings

  private static let unsupportedMinimal = Fixture.errorBody(
    "Unsupported value: 'reasoning.effort' does not support 'minimal' with this model. Supported values are: 'low', 'medium', and 'high'.",
    code: "unsupported_value",
    param: "reasoning.effort"
  )
  private static let summaryRejected = Fixture.errorBody(
    "Your organization must be verified to generate reasoning summaries.",
    code: "unsupported_value",
    param: "reasoning.summary"
  )
  private static let includeRejected = Fixture.errorBody(
    "Encrypted content is not supported with this model.",
    code: "unsupported_parameter",
    param: "include"
  )

  /// Claims every effort, so the request really sends `minimal`.
  private func everyEffortModel(
    _ transport: ScriptedOpenAITransport,
    summary: OpenAIReasoning.Summary? = nil
  ) -> OpenAILanguageModel {
    Fixture.model(
      transport: transport,
      reasoningSupport: .defaultForOpenAI,
      reasoning: .effort(.minimal),
      options: OpenAIRequestOptions(retry: .disabled, reasoningSummary: summary)
    )
  }

  private func reasoning(_ body: Data) throws -> [String: Any]? {
    try Fixture.object(body)["reasoning"] as? [String: Any]
  }

  @Test func anUnsupportedEffortIsCorrectedFromTheError() async throws {
    let transport = ScriptedOpenAITransport(replies: [
      .error(status: 400, body: Self.unsupportedMinimal),
      Fixture.textReply(["corrected"]),
    ])
    let session = LanguageModelSession(model: everyEffortModel(transport))
    let response = try await session.respond(to: "Quick one.")
    #expect(response.content == "corrected")

    let bodies = await transport.requestBodies
    #expect(bodies.count == 2)
    let first = try reasoning(bodies[0])
    let second = try reasoning(bodies[1])
    #expect(first?["effort"] as? String == "minimal")
    #expect(second?["effort"] as? String == "low")
    #expect(OpenAIUsageMetadata.attempts(from: response.usage) == 2)
  }

  @Test func theSameCorrectionIsNeverAppliedTwice() async throws {
    let transport = ScriptedOpenAITransport(replies: [
      .error(status: 400, body: Self.unsupportedMinimal),
      .error(status: 400, body: Self.unsupportedMinimal),
      Fixture.textReply(["never"]),
    ])
    let session = LanguageModelSession(model: everyEffortModel(transport))
    do {
      _ = try await session.respond(to: "Quick one.")
      Issue.record("a second rejection of the same kind was corrected again")
    } catch let error as OpenAIError {
      guard case .http(400, _, _) = error else {
        Issue.record("expected HTTP 400, got \(error)")
        return
      }
    }
    #expect((await transport.requestBodies).count == 2)
  }

  @Test func twoDifferentCorrectionsAreAppliedAndNoThird() async throws {
    let transport = ScriptedOpenAITransport(replies: [
      .error(status: 400, body: Self.summaryRejected),
      .error(status: 400, body: Self.unsupportedMinimal),
      Fixture.textReply(["twice corrected"]),
    ])
    let session = LanguageModelSession(model: everyEffortModel(transport, summary: .auto))
    let response = try await session.respond(to: "Quick one.")
    #expect(response.content == "twice corrected")
    let bodies = await transport.requestBodies
    #expect(bodies.count == 3)
    let first = try reasoning(bodies[0])
    let third = try reasoning(bodies[2])
    #expect(first?["summary"] as? String == "auto")
    #expect(third?["summary"] == nil)
    #expect(third?["effort"] as? String == "low")

    let limitedTransport = ScriptedOpenAITransport(replies: [
      .error(status: 400, body: Self.summaryRejected),
      .error(status: 400, body: Self.unsupportedMinimal),
      .error(status: 400, body: Self.includeRejected),
      Fixture.textReply(["never"]),
    ])
    let limited = LanguageModelSession(model: everyEffortModel(limitedTransport, summary: .auto))
    await #expect(throws: (any Error).self) { _ = try await limited.respond(to: "Quick one.") }
    #expect((await limitedTransport.requestBodies).count == 3)
  }

  @Test func encryptedReasoningUnsupportedDropsReasoningToo() async throws {
    let transport = ScriptedOpenAITransport(replies: [
      .error(status: 400, body: Self.includeRejected),
      Fixture.textReply(["plain"]),
    ])
    let session = LanguageModelSession(
      model: Fixture.model("acme-chat", transport: transport, reasoning: .effort(.low))
    )
    _ = try await session.respond(to: "Hi")
    let bodies = await transport.requestBodies
    let first = try Fixture.object(bodies[0])
    #expect(first["include"] != nil)
    #expect(first["reasoning"] != nil)
    let second = try Fixture.object(bodies[1])
    #expect(second["include"] == nil)
    #expect(second["reasoning"] == nil)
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
    let session = LanguageModelSession(
      model: Fixture.model("acme-chat", transport: transport, reasoning: .effort(.low))
    )
    _ = try await session.respond(to: "Hi")
    let bodies = await transport.requestBodies
    let first = try Fixture.object(bodies[0])
    #expect(first["reasoning"] != nil)
    let second = try Fixture.object(bodies[1])
    #expect(second["reasoning"] == nil)
    #expect(second["include"] == nil)
  }

  @Test func aRejectedReplayItemIsResentWithoutReasoningOrIDs() async throws {
    let transport = ScriptedOpenAITransport(replies: [
      Fixture.toolReply([.echo("call_x", "v")], reasoning: [.init(id: "rs_x", encrypted: "enc-x")]),
      .error(
        status: 400,
        body: Fixture.errorBody(
          "Item 'rs_x' of type 'reasoning' was provided without its required following item.",
          param: "input"
        )
      ),
      Fixture.textReply(["recovered"]),
    ])
    let session = LanguageModelSession(
      model: Fixture.model(transport: transport), tools: [EchoTool()])
    let response = try await session.respond(to: "Go")
    #expect(response.content == "recovered")

    let bodies = await transport.requestBodies
    #expect(bodies.count == 3)
    #expect(Fixture.shape(try Fixture.input(bodies[1])).contains("reasoning"))
    let resent = try Fixture.input(bodies[2])
    #expect(Fixture.shape(resent) == ["user", "function_call", "function_call_output"])
    #expect(resent[1]["id"] == nil)
  }

  @Test func rejectedSettingsAreRememberedForLaterSteps() async throws {
    let transport = ScriptedOpenAITransport(replies: [
      .error(status: 400, body: Self.unsupportedMinimal),
      Fixture.toolReply([.echo("call_m", "v")]),
      Fixture.textReply(["remembered"]),
    ])
    let session = LanguageModelSession(model: everyEffortModel(transport), tools: [EchoTool()])
    _ = try await session.respond(to: "Use the tool.")
    let bodies = await transport.requestBodies
    #expect(bodies.count == 3, "a later step paid the same 400 again")
    let laterStep = try reasoning(bodies[2])
    #expect(laterStep?["effort"] as? String == "low")

    let includeTransport = ScriptedOpenAITransport(replies: [
      .error(status: 400, body: Self.includeRejected),
      Fixture.toolReply([.echo("call_n", "v")]),
      Fixture.textReply(["remembered"]),
    ])
    let plain = LanguageModelSession(
      model: Fixture.model("acme-chat", transport: includeTransport, reasoning: .effort(.low)),
      tools: [EchoTool()]
    )
    _ = try await plain.respond(to: "Use the tool.")
    let later = try Fixture.object(try #require(await includeTransport.requestBodies.last))
    #expect(later["include"] == nil)
    #expect(later["reasoning"] == nil)
  }

  @Test func supportedEffortsAndItemIDsAreReadFromTheMessage() {
    #expect(
      ReasoningCompatibility.supportedEfforts(
        in:
          "Unsupported value: 'reasoning.effort' does not support 'none'. Supported values are: 'low', 'medium', 'high', and 'xhigh'."
      ) == [.low, .medium, .high, .xhigh]
    )
    #expect(ReasoningCompatibility.supportedEfforts(in: "Something else.").isEmpty)
    #expect(
      ReasoningCompatibility.namesReplayItem(
        "Item 'fc_123' of type 'function_call' was provided without its required 'reasoning' item: 'rs_456'."
      )
    )
    #expect(
      !ReasoningCompatibility.namesReplayItem(
        "Unsupported value: 'reasoning.effort' does not support 'minimal'."))
  }
}

import Foundation
import FoundationModels
import Testing

@testable import OpenAIAPI
@_spi(Testing) @testable import OpenAIForFoundationModels

/// Item 3: each step reports its tokens once, on the step's entry kind, and
/// a host price becomes per-step and per-turn cost.
@Suite struct UsageTests {
  /// 0.25 per token, for exact sums; `nil` for any other model.
  private func pricing(models: Recorder<String>) -> OpenAIPricing {
    OpenAIPricing { model, usage in
      models.append(model)
      guard model == "gpt-6-luna" else { return nil }
      return Double(usage.inputTokens + usage.outputTokens) * 0.25
    }
  }

  @Test func tokensAndCostAddUpOverToolRoundsAndTurns() async throws {
    let models = Recorder<String>()
    let transport = ScriptedOpenAITransport(replies: [
      Fixture.toolReply(
        [.echo("call_cost", "x")],
        usage: Fixture.usage(input: 10, cached: 4, output: 5, reasoning: 2)
      ),
      Fixture.textReply(
        ["round two"], usage: Fixture.usage(input: 20, cached: 6, output: 7, reasoning: 3)),
      Fixture.textReply(["next turn"], usage: Fixture.usage(input: 4, output: 1)),
    ])
    let session = LanguageModelSession(
      model: Fixture.model(
        transport: transport,
        options: OpenAIRequestOptions(retry: .disabled, pricing: pricing(models: models))
      ),
      tools: [EchoTool()]
    )

    let first = try await session.respond(to: "Spend two rounds.")
    #expect(first.content == "round two")

    // Tokens: the session sums both steps, each sent once.
    #expect(session.usage.input.totalTokenCount == 30)
    #expect(session.usage.input.cachedTokenCount == 10)
    #expect(session.usage.output.totalTokenCount == 12)
    #expect(session.usage.output.reasoningTokenCount == 5)

    // Cost: the last step carries its own cost and the turn total.
    #expect(first.usage.metadata[OpenAIUsageMetadata.cost]?.kind == .number(6.75))
    #expect(OpenAIUsageMetadata.costOfTurn(from: first.usage) == 10.5)
    #expect(OpenAIUsageMetadata.totalCost(in: session.transcript) == 10.5)
    // The pricing hook is asked with the id the request named.
    #expect(models.values == ["gpt-6-luna", "gpt-6-luna"])

    // The tool round recorded its figures on its first call.
    let call = try #require(Fixture.toolCalls(in: session.transcript).first)
    #expect(call.metadata[OpenAIUsageMetadata.cost]?.kind == .number(3.75))
    #expect(call.metadata[OpenAIUsageMetadata.inputTokens]?.kind == .number(10))
    #expect(call.metadata[OpenAIUsageMetadata.responseID]?.kind == .string("resp_tools"))
    #expect(call.metadata[OpenAIUsageMetadata.model]?.kind == .string("gpt-6-luna-2026-09-01"))
    #expect(call.metadata[EventTranslator.itemIDMetadataKey]?.kind == .string("fc_call_cost"))
    #expect(Fixture.responses(in: session.transcript).count == 1)

    let second = try await session.respond(to: "One more.")
    #expect(second.content == "next turn")
    #expect(OpenAIUsageMetadata.costOfTurn(from: second.usage) == 1.25)
    #expect(OpenAIUsageMetadata.totalCost(in: session.transcript) == 11.75)
    #expect(session.usage.input.totalTokenCount == 34)
    #expect(session.usage.output.totalTokenCount == 13)
  }

  @Test func withoutAPriceTokensAreStillReportedAndNoCostIs() async throws {
    let transport = ScriptedOpenAITransport(replies: [
      Fixture.textReply(["hi"], usage: Fixture.usage(input: 7, cached: 2, output: 3, reasoning: 1))
    ])
    let session = LanguageModelSession(model: Fixture.model(transport: transport))
    let response = try await session.respond(to: "Hello")

    #expect(session.usage.input.totalTokenCount == 7)
    #expect(session.usage.input.cachedTokenCount == 2)
    #expect(session.usage.output.reasoningTokenCount == 1)
    #expect(response.usage.metadata[OpenAIUsageMetadata.cost] == nil)
    #expect(response.usage.metadata[OpenAIUsageMetadata.turnCost] == nil)
    #expect(OpenAIUsageMetadata.costOfTurn(from: response.usage) == nil)
    let entry = try #require(Fixture.responses(in: session.transcript).last)
    #expect(entry.metadata[OpenAIUsageMetadata.totalTokens]?.kind == .number(10))
  }

  @Test func aModelTheHostCannotPriceReportsNoCost() async throws {
    let models = Recorder<String>()
    let transport = ScriptedOpenAITransport(replies: [Fixture.textReply(["hi"])])
    let session = LanguageModelSession(
      model: Fixture.model(
        "gpt-6-astra",
        transport: transport,
        options: OpenAIRequestOptions(retry: .disabled, pricing: pricing(models: models))
      )
    )
    let response = try await session.respond(to: "Hello")
    #expect(models.values == ["gpt-6-astra"])
    #expect(response.usage.metadata[OpenAIUsageMetadata.cost] == nil)
  }

  /// Event level: one usage event per step, on the tool-calls entry for a
  /// tool step, and no response-entry event at all.
  @Test func aToolStepSendsUsageOnceOnItsToolCallsEntry() async throws {
    let reply = Fixture.toolReply([.echo("call_u", "v")], usage: Fixture.usage(input: 3, output: 2))
    let events = SSEParser.events(from: Self.bytes(reply.body))
    let recorder = EventRecorder()
    try await EventTranslator(
      responseEntryID: "response",
      reasoningEntryID: "reasoning",
      toolCallsEntryID: "tools"
    ).translate(events, into: recorder)

    let recorded = await recorder.events
    let usages = recorded.filter {
      switch $0 {
      case .responseUsage, .toolCallsUsage: return true
      default: return false
      }
    }
    #expect(usages.count == 1)
    guard case .toolCallsUsage(let entryID, let usage) = usages.first else {
      Issue.record("usage was not sent on the tool-calls entry")
      return
    }
    #expect(entryID == "tools")
    #expect(usage.inputTokens == 3 && usage.outputTokens == 2)
    #expect(
      !recorded.contains {
        switch $0 {
        case .responseText, .responseMetadata, .responseUsage: return true
        default: return false
        }
      })
  }

  // MARK: - Terminal failures still used tokens

  private func failure(
    _ reply: ScriptedOpenAITransport.Reply
  ) async -> (any Error)? {
    let models = Recorder<String>()
    let transport = ScriptedOpenAITransport(replies: [reply])
    let session = LanguageModelSession(
      model: Fixture.model(
        transport: transport,
        options: OpenAIRequestOptions(retry: .disabled, pricing: pricing(models: models))
      )
    )
    do {
      _ = try await session.respond(to: "Hello")
      return nil
    } catch {
      return error
    }
  }

  @Test func aRefusalReportsTheTokensAndCostItUsed() async throws {
    let error = await failure(
      .sse([
        #"{"type":"response.created","response":{"id":"resp_r","model":"gpt-6-luna"}}"#,
        #"{"type":"response.refusal.done","response_id":"resp_r","refusal":"No."}"#,
        #"{"type":"response.completed","response":{"id":"resp_r","status":"completed","output":[{"type":"message","content":[{"type":"refusal","refusal":"No."}]}],"usage":\#(Fixture.usage(input: 9, output: 4))}}"#,
      ])
    )
    let refusal = try #require(error as? LanguageModelError)
    guard case .refusal = refusal else {
      Issue.record("expected refusal, got \(refusal)")
      return
    }
    #expect(refusal.openAIMetadata[OpenAIUsageMetadata.inputTokens] as? Int == 9)
    #expect(refusal.openAIMetadata[OpenAIUsageMetadata.outputTokens] as? Int == 4)
    #expect(refusal.openAIMetadata[OpenAIUsageMetadata.cost] as? Double == 3.25)
  }

  @Test func anIncompleteResponseReportsTheTokensAndCostItUsed() async throws {
    let error = await failure(
      .sse([
        #"{"type":"response.created","response":{"id":"resp_i","model":"gpt-6-luna"}}"#,
        #"{"type":"response.output_text.delta","delta":"A long ans"}"#,
        #"{"type":"response.incomplete","response":{"id":"resp_i","status":"incomplete","incomplete_details":{"reason":"max_output_tokens"},"usage":\#(Fixture.usage(input: 20, output: 100, reasoning: 60))}}"#,
      ])
    )
    let incomplete = try #require(error as? OpenAIError)
    #expect(incomplete == .incomplete(reason: "max_output_tokens"))
    #expect(
      incomplete.details?.usage
        == OpenAIUsage(inputTokens: 20, outputTokens: 100, reasoningTokens: 60))
    #expect(incomplete.details?.cost == 30)
    #expect(incomplete.details?.responseID == "resp_i")

    let filtered = await failure(
      .sse([
        #"{"type":"response.incomplete","response":{"id":"resp_f","status":"incomplete","incomplete_details":{"reason":"content_filter"},"usage":\#(Fixture.usage(input: 8, output: 0))}}"#
      ])
    )
    let guardrail = try #require(filtered as? LanguageModelError)
    #expect(guardrail.openAIMetadata[OpenAIUsageMetadata.inputTokens] as? Int == 8)
    #expect(guardrail.openAIMetadata[OpenAIUsageMetadata.cost] as? Double == 2)
  }

  /// Event level: the failed step's usage is sent once, before the error.
  @Test func aFailedStepSendsItsUsageOnceBeforeThrowing() async throws {
    let payloads = [
      #"{"type":"response.output_text.delta","delta":"Partial"}"#,
      #"{"type":"response.incomplete","response":{"id":"resp_e","status":"incomplete","incomplete_details":{"reason":"max_output_tokens"},"usage":\#(Fixture.usage(input: 5, output: 7))}}"#,
    ]
    let body = Data(payloads.map { "data: \($0)\n\n" }.joined().utf8)
    let recorder = EventRecorder()
    var thrown: APIError?
    do {
      try await EventTranslator(responseEntryID: "response", requestedModel: "gpt-6-luna")
        .translate(SSEParser.events(from: Self.bytes(body)), into: recorder)
    } catch let error as APIError {
      thrown = error
    }
    #expect(thrown?.kind == .incomplete)
    let usages = await recorder.events.filter {
      if case .responseUsage = $0 { return true }
      return false
    }
    #expect(usages.count == 1)
    guard case .responseUsage("response", let usage) = usages.first else { return }
    #expect(usage.inputTokens == 5 && usage.outputTokens == 7)
  }

  static func bytes(_ data: Data) -> AsyncThrowingStream<UInt8, Error> {
    AsyncThrowingStream { continuation in
      for byte in data { continuation.yield(byte) }
      continuation.finish()
    }
  }
}

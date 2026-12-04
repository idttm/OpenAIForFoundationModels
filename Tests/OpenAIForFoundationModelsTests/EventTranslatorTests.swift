import Foundation
import FoundationModels
import Testing

@testable import OpenAIAPI
@testable import OpenAIForFoundationModels

struct EventTranslatorTests {
  private func events(_ payloads: [String]) -> AsyncThrowingStream<ResponseStreamEvent, Error> {
    AsyncThrowingStream { continuation in
      let decoder = JSONDecoder()
      for payload in payloads {
        do {
          continuation.yield(
            try decoder.decode(ResponseStreamEvent.self, from: Data(payload.utf8))
          )
        } catch {
          continuation.finish(throwing: error)
          return
        }
      }
      continuation.finish()
    }
  }

  private func translate(_ payloads: [String]) async throws -> [TranslatedEvent] {
    let recorder = EventRecorder()
    try await EventTranslator(
      responseEntryID: "response",
      reasoningEntryID: "reasoning",
      toolCallsEntryID: "tools",
      requestedModel: "gpt-5-mini"
    ).translate(events(payloads), into: recorder)
    return await recorder.events
  }

  @Test("Translates reasoning, text and usage of an answer step, in order")
  func translatesSemanticEvents() async throws {
    let recorded = try await translate([
      #"{"type":"response.created","response":{"id":"resp_1","model":"gpt-5-mini"}}"#,
      #"{"type":"response.reasoning_summary_text.delta","delta":"Brief rationale"}"#,
      #"{"type":"response.output_text.delta","delta":"Hello"}"#,
      #"{"type":"response.completed","response":{"id":"resp_1","status":"completed","usage":{"input_tokens":3,"output_tokens":2,"total_tokens":5,"input_tokens_details":{"cached_tokens":1},"output_tokens_details":{"reasoning_tokens":1}}}}"#,
    ])

    #expect(recorded.count == 4)
    #expect(recorded[0] == .reasoningText(entryID: "reasoning", text: "Brief rationale"))
    #expect(recorded[1] == .responseText(entryID: "response", text: "Hello"))
    guard case .responseMetadata("response", let values) = recorded[2] else {
      Issue.record("expected the response entry's metadata, got \(recorded[2])")
      return
    }
    #expect(values[OpenAIUsageMetadata.model]?.kind == .string("gpt-5-mini"))
    #expect(values[OpenAIUsageMetadata.responseID]?.kind == .string("resp_1"))
    #expect(values[OpenAIUsageMetadata.totalTokens]?.kind == .number(5))
    guard case .responseUsage("response", let usage) = recorded[3] else {
      Issue.record("expected the response entry's usage, got \(recorded[3])")
      return
    }
    #expect(usage.inputTokens == 3)
    #expect(usage.cachedInputTokens == 1)
    #expect(usage.outputTokens == 2)
    #expect(usage.reasoningTokens == 1)
  }

  @Test("Maps OpenAI usage to runtime-compatible response metadata")
  func mapsUsageMetadata() throws {
    let event = try JSONDecoder().decode(
      ResponseStreamEvent.self,
      from: Data(
        #"""
        {"type":"response.completed","response":{"usage":{"input_tokens":3,"output_tokens":2,"total_tokens":5,"input_tokens_details":{"cached_tokens":1},"output_tokens_details":{"reasoning_tokens":1}}}}
        """#.utf8
      )
    )
    guard case .completed(let response) = event, let usage = response.usage else {
      Issue.record("Expected completed response usage")
      return
    }

    #expect(
      EventTranslator.usageMetadata(usage)
        == [
          "openai.usage.input_tokens": 3,
          "openai.usage.output_tokens": 2,
          "openai.usage.total_tokens": 5,
          "openai.usage.cached_tokens": 1,
          "openai.usage.reasoning_tokens": 1,
        ]
    )
  }

  @Test("Keeps the OpenAI call ID while function arguments stream")
  func preservesCallIDAcrossArgumentDeltas() async throws {
    let recorded = try await translate([
      #"{"type":"response.output_item.added","output_index":0,"item":{"id":"fc_1","type":"function_call","call_id":"call_1","name":"current_time","arguments":""}}"#,
      #"{"type":"response.function_call_arguments.delta","item_id":"fc_1","output_index":0,"delta":"{\"timeZone\":"}"#,
      #"{"type":"response.function_call_arguments.delta","item_id":"fc_1","output_index":0,"delta":"\"America/Chicago\"}"}"#,
      #"{"type":"response.function_call_arguments.done","item_id":"fc_1","output_index":0,"arguments":"{\"timeZone\":\"America/Chicago\"}"}"#,
      #"{"type":"response.output_item.done","output_index":0,"item":{"id":"fc_1","type":"function_call","call_id":"call_1","name":"current_time","arguments":"{\"timeZone\":\"America/Chicago\"}"}}"#,
    ])

    var fragments: [String] = []
    for event in recorded {
      if case .toolCallArguments("tools", let callID, let name, let fragment) = event {
        #expect(callID == "call_1")
        #expect(name == "current_time")
        fragments.append(fragment)
      }
    }
    #expect(fragments.joined() == #"{"timeZone":"America/Chicago"}"#)
    guard case .toolCallMetadata("tools", "call_1", "current_time", let values) = recorded.last
    else {
      Issue.record("expected the call's metadata last, got \(String(describing: recorded.last))")
      return
    }
    #expect(values[EventTranslator.itemIDMetadataKey]?.kind == .string("fc_1"))
  }

  @Test("Buffers arguments that arrive before the call's id and name")
  func buffersEarlyArguments() async throws {
    let recorded = try await translate([
      #"{"type":"response.function_call_arguments.delta","item_id":"fc_9","output_index":0,"delta":"{\"a\":"}"#,
      #"{"type":"response.output_item.added","output_index":0,"item":{"id":"fc_9","type":"function_call","call_id":"call_9","name":"lookup","arguments":""}}"#,
      #"{"type":"response.function_call_arguments.delta","item_id":"fc_9","output_index":0,"delta":"1}"}"#,
    ])
    let arguments = recorded.compactMap { event -> (String, String)? in
      if case .toolCallArguments(_, let callID, _, let fragment) = event {
        return (callID, fragment)
      }
      return nil
    }
    // Never announced under the `fc_` item id or an empty name.
    #expect(arguments.map(\.0) == ["call_9", "call_9"])
    #expect(arguments.map(\.1).joined() == #"{"a":1}"#)
  }

  @Test("Stores finished reasoning items, never reasoning text as the answer")
  func storesReasoningItems() async throws {
    let recorded = try await translate([
      #"{"type":"response.output_item.added","output_index":0,"item":{"id":"rs_1","type":"reasoning","summary":[]}}"#,
      #"{"type":"response.output_item.done","output_index":0,"item":{"id":"rs_1","type":"reasoning","encrypted_content":"opaque","summary":[{"type":"summary_text","text":"Why"}]}}"#,
      #"{"type":"response.completed","response":{"id":"resp_r","status":"completed","output":[{"id":"rs_1","type":"reasoning","content":[{"type":"reasoning_text","text":"secret chain"}]},{"type":"message","content":[{"type":"output_text","text":"Answer"}]}]}}"#,
    ])
    guard case .reasoningMetadata("reasoning", let values) = recorded.first,
      let stored = values[EventTranslator.reasoningStepMetadataKey]
    else {
      Issue.record("expected reasoning metadata first, got \(recorded)")
      return
    }
    let step = try JSONDecoder().decode(ReplayableStep.self, from: Data(stored.jsonString.utf8))
    #expect(
      step.reasoning
        == [
          ReplayableReasoning(
            id: "rs_1", encryptedContent: "opaque", summary: ["Why"], model: "gpt-5-mini")
        ]
    )
    #expect(!step.omitsHostedItems)
    // The no-delta fallback reads only message output text.
    #expect(recorded.contains(.responseText(entryID: "response", text: "Answer")))
    #expect(!recorded.contains(.responseText(entryID: "response", text: "secret chainAnswer")))
  }

  @Test("Propagates a semantic failure")
  func propagatesFailure() async {
    let expected = APIError(kind: .rateLimit, message: "Slow down")
    let events = AsyncThrowingStream<ResponseStreamEvent, Error> { continuation in
      continuation.yield(.failed(expected))
      continuation.finish()
    }
    let recorder = EventRecorder()

    do {
      try await EventTranslator().translate(events, into: recorder)
      Issue.record("Expected the Responses stream failure.")
    } catch let error as APIError {
      #expect(error == expected)
    } catch {
      Issue.record("Unexpected error: \(error)")
    }
  }
}

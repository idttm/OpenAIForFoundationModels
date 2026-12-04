import Foundation
import FoundationModels
import Testing

@testable import OpenAIAPI
@_spi(Testing) @testable import OpenAIForFoundationModels

/// 0.4.0: a hosted web search's `url_citation`s reach the host in the
/// response metadata, next to the token counts.
@Suite struct CitationMetadataTests {
  @Test func aSearchedAnswersCitationsArriveOnceEachInOrder() async throws {
    let transport = ScriptedOpenAITransport(replies: [Self.searchedAnswer()])
    let session = LanguageModelSession(
      model: Fixture.model(
        transport: transport,
        capabilities: Fixture.fullCapabilities,
        builtInTools: [.webSearch]
      )
    )

    let response = try await session.respond(to: "When are the tides?")
    #expect(response.content == "High tide is at 6. Low tide at noon.")

    let expected = [
      OpenAICitation(
        url: "https://tides.example/high", title: "High tide", range: 0..<18,
        startIndex: 0, endIndex: 18, textPartIndex: 0),
      OpenAICitation(
        url: "https://tides.example/low", title: "Low tide", range: 19..<36,
        startIndex: 19, endIndex: 36, textPartIndex: 0),
    ]
    // On the usage metadata, like the token counts …
    #expect(OpenAIUsageMetadata.citations(from: response.usage) == expected)
    // … and on the transcript's response entry.
    let entry = try #require(Fixture.responses(in: session.transcript).last)
    #expect(OpenAIUsageMetadata.citations(from: entry.metadata) == expected)
    // The usage figures are still there.
    #expect(response.usage.metadata[OpenAIUsageMetadata.responseID]?.kind == .string("resp_web"))

    // The request listed the hosted tool.
    let body = try #require(await transport.requestBodies.first)
    #expect(String(decoding: body, as: UTF8.self).contains(#"{"type":"web_search"}"#))
  }

  @Test func anAnswerWithoutCitationsHasNoCitationsKey() async throws {
    let transport = ScriptedOpenAITransport(replies: [Fixture.textReply(["plain answer"])])
    let session = LanguageModelSession(
      model: Fixture.model(
        transport: transport,
        capabilities: Fixture.fullCapabilities,
        builtInTools: [.webSearch]
      )
    )

    let response = try await session.respond(to: "Hello")
    #expect(response.content == "plain answer")
    #expect(response.usage.metadata[OpenAIUsageMetadata.citations] == nil)
    let entry = try #require(Fixture.responses(in: session.transcript).last)
    #expect(entry.metadata[OpenAIUsageMetadata.citations] == nil)
    #expect(OpenAIUsageMetadata.citations(from: response.usage).isEmpty)
    // The step's own figures are unchanged.
    #expect(response.usage.metadata[OpenAIUsageMetadata.responseID]?.kind == .string("resp_text"))
  }

  @Test func theTranslatorRecordsCitationsOnTheResponseEntry() async throws {
    let recorder = EventRecorder()
    let translator = EventTranslator(
      responseEntryID: "r", reasoningEntryID: "s", toolCallsEntryID: "t")
    try await translator.translate(Self.events(Self.searchedPayloads), into: recorder)

    let metadata = await recorder.events.compactMap { event -> [String: GeneratedContent]? in
      if case .responseMetadata(let entryID, let values) = event, entryID == "r" { return values }
      return nil
    }
    #expect(metadata.count == 1)
    let citations = OpenAIUsageMetadata.citations(from: try #require(metadata.first))
    #expect(citations.map(\.url) == ["https://tides.example/high", "https://tides.example/low"])
  }

  // MARK: - Fixtures

  /// A web search, then an answer whose finished message carries three
  /// annotations (one URL twice); `response.completed` repeats both items.
  static let searchedPayloads: [String] = {
    let search =
      #"{"type":"web_search_call","id":"ws_1","status":"completed","action":{"type":"search","query":"tides"}}"#
    let message =
      #"{"type":"message","id":"msg_1","role":"assistant","status":"completed","content":[{"type":"output_text","text":"High tide is at 6. Low tide at noon.","annotations":[{"type":"url_citation","start_index":0,"end_index":18,"url":"https://tides.example/high","title":"High tide"},{"type":"url_citation","start_index":19,"end_index":36,"url":"https://tides.example/low","title":"Low tide"},{"type":"url_citation","start_index":19,"end_index":36,"url":"https://tides.example/high","title":"High again"}]}]}"#
    return [
      #"{"type":"response.created","response":{"id":"resp_web","model":"gpt-6-luna-2026-09-01","status":"in_progress"}}"#,
      #"{"type":"response.output_item.added","output_index":0,"item":{"type":"web_search_call","id":"ws_1","status":"in_progress"}}"#,
      #"{"type":"response.output_item.done","output_index":0,"item":\#(search)}"#,
      #"{"type":"response.output_item.added","output_index":1,"item":{"type":"message","id":"msg_1","role":"assistant","status":"in_progress","content":[]}}"#,
      #"{"type":"response.output_text.delta","output_index":1,"delta":"High tide is at 6. "}"#,
      #"{"type":"response.output_text.delta","output_index":1,"delta":"Low tide at noon."}"#,
      #"{"type":"response.output_text.annotation.added","output_index":1,"annotation_index":0,"annotation":{"type":"url_citation","start_index":0,"end_index":18,"url":"https://tides.example/high","title":"High tide"}}"#,
      #"{"type":"response.output_item.done","output_index":1,"item":\#(message)}"#,
      #"{"type":"response.completed","response":{"id":"resp_web","model":"gpt-6-luna-2026-09-01","status":"completed","output":[\#(search),\#(message)],"usage":\#(Fixture.usage(input: 30, output: 12))}}"#,
    ]
  }()

  static func searchedAnswer() -> ScriptedOpenAITransport.Reply {
    .sse(searchedPayloads)
  }

  static func events(_ payloads: [String]) -> AsyncThrowingStream<ResponseStreamEvent, Error> {
    let decoder = JSONDecoder()
    return AsyncThrowingStream { continuation in
      for payload in payloads {
        do {
          continuation.yield(try decoder.decode(ResponseStreamEvent.self, from: Data(payload.utf8)))
        } catch {
          continuation.finish(throwing: error)
          return
        }
      }
      continuation.finish()
    }
  }
}

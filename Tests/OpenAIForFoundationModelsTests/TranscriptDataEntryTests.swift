import Foundation
import FoundationModels
import Testing
import UniformTypeIdentifiers

@testable import OpenAIAPI
@_spi(Testing) @testable import OpenAIForFoundationModels

#if canImport(FoundationModels, _version: 2.1.14)
  /// The 27.2 SDKs add `Transcript.Entry.data` and `Transcript.Attachment.data`.
  /// Plain text and JSON reach the model as text where the entry stands; other
  /// content and unknown kinds throw instead of vanishing from the request.
  /// Each test that builds the new cases needs OS 27.2; Swift Testing does not
  /// allow `@available` on the suite itself.
  @Suite struct TranscriptDataEntryTests {
    private let model = OpenAIModel(id: "gpt-6-luna")

    private func input(_ entries: [Transcript.Entry]) throws -> [ResponseInputItem] {
      try RequestBuilder.build(from: Fixture.request(entries), model: model).request.input
    }

    @available(iOS 27.2, macOS 27.2, visionOS 27.2, watchOS 27.2, *)
    private func dataEntry(_ type: UTType, _ content: String) -> Transcript.Entry {
      .data(Transcript.DataEntry(contentType: type, content: Data(content.utf8)))
    }

    @available(iOS 27.2, macOS 27.2, visionOS 27.2, watchOS 27.2, *)
    private func dataPrompt(_ type: UTType, _ content: Data) -> Transcript.Entry {
      let attachment = Transcript.AttachmentSegment(
        content: .data(Transcript.DataAttachment(contentType: type, content: content))
      )
      return .prompt(
        Transcript.Prompt(
          segments: [Fixture.text("Read this: "), .attachment(attachment)],
          options: GenerationOptions()
        )
      )
    }

    private func unsupportedContent(
      _ entries: [Transcript.Entry]
    ) throws -> LanguageModelError.UnsupportedTranscriptContent {
      let error = try #require(throws: LanguageModelError.self) { try input(entries) }
      guard case .unsupportedTranscriptContent(let content) = error else {
        Issue.record("expected unsupportedTranscriptContent, got \(error)")
        throw error
      }
      return content
    }

    @available(iOS 27.2, macOS 27.2, visionOS 27.2, watchOS 27.2, *)
    @Test func aTranscriptWithoutDataBuildsTheSameInputAsBefore() throws {
      // The entries and roles of RequestBuilderTests.mapsTranscript, compared whole.
      let items = try input([
        Fixture.instructions("Be concise."),
        Fixture.prompt("Hello"),
        Fixture.response("Hi."),
        Fixture.prompt("What can you do?"),
      ])
      #expect(
        items == [
          .developer("Be concise."), .user("Hello"), .assistant("Hi."), .user("What can you do?"),
        ])
    }

    @available(iOS 27.2, macOS 27.2, visionOS 27.2, watchOS 27.2, *)
    @Test func aPlainTextDataEntryJoinsTheAssistantMessageItFollows() throws {
      let items = try input([
        Fixture.instructions("Be concise."),
        Fixture.prompt("Hello"),
        Fixture.response("Hi."),
        dataEntry(.plainText, "Saved note: buy milk"),
        Fixture.prompt("What can you do?"),
      ])
      #expect(
        items == [
          .developer("Be concise."),
          .user("Hello"),
          .assistant("Hi.\n\nSaved note: buy milk"),
          .user("What can you do?"),
        ])
    }

    @available(iOS 27.2, macOS 27.2, visionOS 27.2, watchOS 27.2, *)
    @Test func aJSONDataEntryAfterAPromptIsAnAssistantMessageInItsPlace() throws {
      let json = #"{"city":"Paris","days":3}"#
      let items = try input([
        Fixture.prompt("Plan a trip"),
        dataEntry(.json, json),
        Fixture.prompt("Make it shorter"),
      ])
      #expect(items == [.user("Plan a trip"), .assistant(json), .user("Make it shorter")])
    }

    @available(iOS 27.2, macOS 27.2, visionOS 27.2, watchOS 27.2, *)
    @Test func aDataEntryTurnsOffReplayOfItsStepsStoredReasoning() throws {
      func entries(withData: Bool) throws -> [Transcript.Entry] {
        var entries: [Transcript.Entry] = [
          Fixture.prompt("Check it"),
          try Fixture.reasoning([
            Fixture.rs("rs_1"), .message(id: "msg_1"), .functionCall(id: "fc_1", callID: "call_1"),
          ]),
          Fixture.response("Let me check."),
        ]
        if withData { entries.append(dataEntry(.plainText, "note")) }
        entries += [
          try Fixture.calls(["call_1"], itemIDs: ["fc_1"]), Fixture.output("call_1", "v"),
        ]
        return entries
      }
      // Without the entry the step goes back as OpenAI produced it.
      #expect(
        try input(entries(withData: false)).contains(
          .reasoning(id: "rs_1", encryptedContent: "enc", summary: [])))

      // The record does not describe the entry's text, so the step is sent plainly.
      let items = try input(entries(withData: true))
      #expect(!items.contains { if case .reasoning = $0 { true } else { false } })
      #expect(items.contains(.assistant("Let me check.\n\nnote")))
    }

    @available(iOS 27.2, macOS 27.2, visionOS 27.2, watchOS 27.2, *)
    @Test func otherDataEntryContentThrowsUnsupportedTranscriptContent() throws {
      let pdf = Transcript.Entry.data(
        Transcript.DataEntry(contentType: .pdf, content: Data("%PDF-1.7".utf8))
      )
      let content = try unsupportedContent([Fixture.prompt("Hi"), pdf])
      #expect(content.unsupportedContent == [pdf])
      #expect(content.debugDescription.contains(UTType.pdf.identifier))
      #expect(content.metadata[OpenAIErrorMetadata.underlyingError] is OpenAIError)

      let notUTF8 = Transcript.Entry.data(
        Transcript.DataEntry(contentType: .plainText, content: Data([0xFF, 0xFE, 0xFD]))
      )
      #expect(
        try unsupportedContent([Fixture.prompt("Hi"), notUTF8]).unsupportedContent == [notUTF8])
    }

    @available(iOS 27.2, macOS 27.2, visionOS 27.2, watchOS 27.2, *)
    @Test func aTextDataAttachmentIsSentAsPromptText() throws {
      let items = try input([dataPrompt(.json, Data(#"{"a":1}"#.utf8))])
      #expect(items == [.user(#"Read this: {"a":1}"#)])
    }

    @available(iOS 27.2, macOS 27.2, visionOS 27.2, watchOS 27.2, *)
    @Test func anotherDataAttachmentThrowsUnsupportedTranscriptContent() throws {
      let prompt = dataPrompt(.pdf, Data("%PDF-1.7".utf8))
      #expect(try unsupportedContent([prompt]).unsupportedContent == [prompt])
    }
  }
#endif

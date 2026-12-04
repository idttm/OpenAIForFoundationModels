import Foundation
import FoundationModels
import Testing

@testable import OpenAIAPI
@_spi(Testing) @testable import OpenAIForFoundationModels

/// P1-2: every `function_call` sent has its `function_call_output` and the
/// other way round; no empty assistant message is ever sent.
@Suite struct ToolPairingTests {
  private let model = OpenAIModel(id: "gpt-6-luna")

  private func input(_ entries: [Transcript.Entry]) throws -> [ResponseInputItem] {
    try RequestBuilder.build(from: Fixture.request(entries), model: model).request.input
  }

  private func callIDs(_ items: [ResponseInputItem]) -> [String] {
    items.compactMap {
      if case .functionCall(_, let callID, _, _) = $0 { return callID }
      return nil
    }
  }

  private func outputIDs(_ items: [ResponseInputItem]) -> [String] {
    items.compactMap {
      if case .functionCallOutput(let callID, _) = $0 { return callID }
      return nil
    }
  }

  @Test func aCallWithoutItsOutputIsDropped() throws {
    let items = try input([
      Fixture.prompt("Two lookups"),
      try Fixture.calls(["call_a", "call_b"]),
      Fixture.output("call_a", "alpha"),
      Fixture.response("Only alpha came back."),
    ])
    #expect(callIDs(items) == ["call_a"])
    #expect(outputIDs(items) == ["call_a"])
    #expect(items.last == .assistant("Only alpha came back."))
  }

  @Test func anOutputWithoutItsCallIsDropped() throws {
    let items = try input([
      Fixture.prompt("Hello"),
      Fixture.output("call_x", "stray"),
      Fixture.response("ok"),
    ])
    #expect(outputIDs(items).isEmpty)
    #expect(items.count == 2)
  }

  @Test func aRepeatedCallIDKeepsItsFirstCallAndOutput() throws {
    let items = try input([
      Fixture.prompt("Again"),
      try Fixture.calls(["call_d"]),
      Fixture.output("call_d", "first"),
      try Fixture.calls(["call_d"]),
      Fixture.output("call_d", "second"),
      Fixture.response("done"),
    ])
    #expect(callIDs(items) == ["call_d"])
    #expect(outputIDs(items) == ["call_d"])
    #expect(items.contains(.functionCallOutput(callID: "call_d", output: "first")))
    #expect(!items.contains(.functionCallOutput(callID: "call_d", output: "second")))
  }

  @Test func aCallLeftOpenAcrossANewPromptIsAnOrphan() throws {
    let items = try input([
      Fixture.prompt("Start"),
      try Fixture.calls(["call_p"]),
      Fixture.prompt("Never mind"),
      Fixture.output("call_p", "late"),
    ])
    #expect(callIDs(items).isEmpty)
    #expect(outputIDs(items).isEmpty)
    #expect(items.compactMap(\.messageRole) == [.user, .user])
  }

  @Test func emptyResponseEntriesAreNeverSent() throws {
    let items = try input([
      Fixture.prompt("Use the tool"),
      Fixture.response(""),
      try Fixture.calls(["call_e"]),
      Fixture.output("call_e", "value"),
      Fixture.response("done"),
    ])
    let assistant = items.filter { $0.messageRole == .assistant }
    #expect(assistant == [.assistant("done")])
    #expect(callIDs(items) == ["call_e"])
  }

  // MARK: - Through a session

  @Test func aToolRoundCreatesNoEmptyResponseAndReplaysMatchingPairs() async throws {
    let transport = ScriptedOpenAITransport(replies: [
      Fixture.toolReply([.echo("call_1", "alpha"), .echo("call_2", "beta")]),
      Fixture.textReply(["both done"]),
    ])
    let session = LanguageModelSession(
      model: Fixture.model(transport: transport),
      tools: [EchoTool()]
    )
    let response = try await session.respond(to: "Echo alpha and beta.")
    #expect(response.content == "both done")

    // The tool round left no empty response entry behind.
    let responses = Fixture.responses(in: session.transcript)
    #expect(responses.count == 1)
    #expect(responses.allSatisfy { !$0.segments.isEmpty })

    let input = try Fixture.input(try #require(await transport.requestBodies.last))
    #expect(
      Fixture.shape(input) == [
        "user", "function_call", "function_call", "function_call_output", "function_call_output",
      ])
    let calls = input.filter { $0["type"] as? String == "function_call" }
    #expect(calls.compactMap { $0["call_id"] as? String } == ["call_1", "call_2"])
    var results: [String: String] = [:]
    for output in input where output["type"] as? String == "function_call_output" {
      if let id = output["call_id"] as? String { results[id] = output["output"] as? String }
    }
    #expect(results == ["call_1": "alpha", "call_2": "beta"])
    #expect(calls.first?["name"] as? String == "echo")
    let arguments = try #require(calls.first?["arguments"] as? String)
    #expect(JSONValue.parsed(arguments) == ["value": "alpha"])
  }

  @Test func aTrimmedOutputNeverLeavesAnOrphanCall() async throws {
    let transport = ScriptedOpenAITransport(replies: [
      Fixture.toolReply([.echo("call_trim", "kept")]),
      Fixture.textReply(["tool completed"]),
      Fixture.textReply(["after trim"]),
    ])
    let session = LanguageModelSession(
      model: Fixture.model(transport: transport),
      tools: [EchoTool()]
    )
    _ = try await session.respond(to: "Use the tool.")

    // iOS 27 transcripts are editable: the host drops the tool result.
    session.transcript.removeAll { entry in
      if case .toolOutput = entry { return true }
      return false
    }
    let after = try await session.respond(to: "Continue.")
    #expect(after.content == "after trim")

    let input = try Fixture.input(try #require(await transport.requestBodies.last))
    #expect(Fixture.shape(input) == ["user", "assistant", "user"])
    #expect((input[1]["content"] as? String) == "tool completed")
  }

  @Test func aTrimmedCallNeverLeavesAnOrphanOutput() async throws {
    let transport = ScriptedOpenAITransport(replies: [
      Fixture.toolReply([.echo("call_gone", "orphan")]),
      Fixture.textReply(["tool completed"]),
      Fixture.textReply(["after trim"]),
    ])
    let session = LanguageModelSession(
      model: Fixture.model(transport: transport),
      tools: [EchoTool()]
    )
    _ = try await session.respond(to: "Use the tool.")

    session.transcript.removeAll { entry in
      if case .toolCalls = entry { return true }
      return false
    }
    _ = try await session.respond(to: "Continue.")

    let input = try Fixture.input(try #require(await transport.requestBodies.last))
    #expect(Fixture.shape(input) == ["user", "assistant", "user"])
  }
}

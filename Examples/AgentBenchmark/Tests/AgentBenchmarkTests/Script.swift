import AgentBenchmarkCore
import Foundation
@_spi(Testing) import OpenAIForFoundationModels

/// Scripted Responses streams that stand in for the model, so a scenario
/// runs through the real session, policy, tools and checks with no network.
enum Script {
  /// Every scripted step reports this usage.
  static let usage =
    #"{"input_tokens":1000,"input_tokens_details":{"cached_tokens":400},"output_tokens":100,"output_tokens_details":{"reasoning_tokens":40},"total_tokens":1100}"#
  /// A test price: 600 fresh + 400 cached input and 100 output tokens per step.
  static let price = TokenPrice(input: 1, cachedInput: 0.5, output: 2)
  /// (600 × 1 + 400 × 0.5 + 100 × 2) / 1M.
  static let stepCost = 0.001

  /// One tool round: the calls, each with its arguments as JSON text.
  static func round(
    _ calls: [(name: String, arguments: String)],
    id: String
  ) -> ScriptedOpenAITransport.Reply {
    var payloads = [created(id)]
    for (index, call) in calls.enumerated() {
      let callID = "call_\(id)_\(index)"
      let itemID = "fc_\(id)_\(index)"
      let arguments = json(call.arguments)
      payloads += [
        #"{"type":"response.output_item.added","output_index":\#(index),"item":{"id":"\#(itemID)","type":"function_call","call_id":"\#(callID)","name":"\#(call.name)","arguments":""}}"#,
        #"{"type":"response.function_call_arguments.delta","item_id":"\#(itemID)","output_index":\#(index),"delta":\#(arguments)}"#,
        #"{"type":"response.function_call_arguments.done","item_id":"\#(itemID)","output_index":\#(index),"arguments":\#(arguments)}"#,
        #"{"type":"response.output_item.done","output_index":\#(index),"item":{"id":"\#(itemID)","type":"function_call","call_id":"\#(callID)","name":"\#(call.name)","arguments":\#(arguments)}}"#,
      ]
    }
    payloads.append(completed(id))
    return .sse(payloads)
  }

  /// A text answer.
  static func text(_ text: String, id: String) -> ScriptedOpenAITransport.Reply {
    .sse([
      created(id),
      #"{"type":"response.output_text.delta","delta":\#(json(text))}"#,
      completed(id),
    ])
  }

  /// A runner over `transport`, built exactly as the command builds it.
  static func runner(
    _ transport: ScriptedOpenAITransport,
    toolOptions: ToolListingOptions = ToolListingOptions()
  ) -> BenchmarkRunner {
    let store = TurnStore()
    let model = BenchmarkModel.make(
      id: "gpt-6-luna", auth: .apiKey("offline-test"), price: price, store: store,
      toolOptions: toolOptions, transport: transport)
    return BenchmarkRunner(model: model, store: store, priced: true)
  }

  /// The names in a request's `tools`, in order.
  static func toolNames(_ body: [String: any Sendable]) -> [String] {
    ((body["tools"] as? [any Sendable]) ?? []).compactMap {
      ($0 as? [String: any Sendable])?["name"] as? String
    }
  }

  /// The `strict` flag of every function tool in a request.
  static func strictFlags(_ body: [String: any Sendable]) -> [Bool?] {
    ((body["tools"] as? [any Sendable]) ?? []).compactMap {
      ($0 as? [String: any Sendable]).map { $0["strict"] as? Bool }
    }
  }

  /// The callable names of an `allowed_tools` choice; `nil` for any other choice.
  static func allowedTools(_ body: [String: any Sendable]) -> [String]? {
    guard let choice = body["tool_choice"] as? [String: any Sendable],
      choice["type"] as? String == "allowed_tools"
    else { return nil }
    return ((choice["tools"] as? [any Sendable]) ?? []).compactMap {
      ($0 as? [String: any Sendable])?["name"] as? String
    }
  }

  private static func created(_ id: String) -> String {
    #"{"type":"response.created","response":{"id":"\#(id)","model":"gpt-6-luna","status":"in_progress"}}"#
  }

  private static func completed(_ id: String) -> String {
    #"{"type":"response.completed","response":{"id":"\#(id)","model":"gpt-6-luna","status":"completed","usage":\#(usage)}}"#
  }

  /// A JSON string literal (quotes included).
  private static func json(_ value: String) -> String {
    let data = (try? JSONEncoder().encode(value)) ?? Data("\"\"".utf8)
    return String(decoding: data, as: UTF8.self)
  }
}

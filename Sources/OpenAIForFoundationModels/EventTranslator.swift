import Foundation
import FoundationModels
import OpenAIAPI
import Synchronization

// MARK: - Translated events

/// What the translator emits. One case per framework channel action it uses,
/// so tests can inspect events by value (the framework's `Event` is opaque).
enum TranslatedEvent: Sendable, Equatable {
  case responseText(entryID: String, text: String)
  case responseMetadata(entryID: String, values: [String: GeneratedContent])
  case responseUsage(entryID: String, usage: StepUsage)
  case reasoningText(entryID: String, text: String)
  case reasoningMetadata(entryID: String, values: [String: GeneratedContent])
  case toolCallArguments(entryID: String, callID: String, name: String, fragment: String)
  case toolCallMetadata(
    entryID: String, callID: String, name: String, values: [String: GeneratedContent]
  )
  case toolCallsUsage(entryID: String, usage: StepUsage)

  /// The framework event this stands for.
  var channelEvent: LanguageModelExecutorGenerationChannel.Event {
    let tokens = EventTranslator.deltaTokenCount
    switch self {
    case .responseText(let entryID, let text):
      return .response(entryID: entryID, action: .appendText(text, tokenCount: tokens))
    case .responseMetadata(let entryID, let values):
      return .response(entryID: entryID, action: .updateMetadata(Self.convertible(values)))
    case .responseUsage(let entryID, let usage):
      return .response(
        entryID: entryID,
        action: .updateUsage(
          input: usage.channelInput,
          output: usage.channelOutput,
          metadata: Self.convertible(usage.metadata)
        )
      )
    case .reasoningText(let entryID, let text):
      return .reasoning(entryID: entryID, action: .appendText(text, tokenCount: tokens))
    case .reasoningMetadata(let entryID, let values):
      return .reasoning(entryID: entryID, action: .updateMetadata(Self.convertible(values)))
    case .toolCallArguments(let entryID, let callID, let name, let fragment):
      return .toolCalls(
        entryID: entryID,
        action: .toolCall(
          id: callID,
          name: name,
          action: .appendArguments(fragment, tokenCount: tokens)
        )
      )
    case .toolCallMetadata(let entryID, let callID, let name, let values):
      return .toolCalls(
        entryID: entryID,
        action: .toolCall(id: callID, name: name, action: .updateMetadata(Self.convertible(values)))
      )
    case .toolCallsUsage(let entryID, let usage):
      return .toolCalls(
        entryID: entryID,
        action: .updateUsage(
          input: usage.channelInput,
          output: usage.channelOutput,
          metadata: Self.convertible(usage.metadata)
        )
      )
    }
  }

  private static func convertible(
    _ values: [String: GeneratedContent]
  ) -> [String: any ConvertibleToGeneratedContent] {
    values.mapValues { $0 as any ConvertibleToGeneratedContent }
  }
}

/// Token counts and usage metadata of one model step.
struct StepUsage: Sendable, Equatable {
  var inputTokens: Int
  var cachedInputTokens: Int
  var outputTokens: Int
  var reasoningTokens: Int
  var metadata: [String: GeneratedContent]

  var channelInput: LanguageModelExecutorGenerationChannel.Usage.Input {
    .init(totalTokenCount: inputTokens, cachedTokenCount: cachedInputTokens)
  }

  var channelOutput: LanguageModelExecutorGenerationChannel.Usage.Output {
    .init(totalTokenCount: outputTokens, reasoningTokenCount: reasoningTokens)
  }
}

// MARK: - Generation event sink

/// Receives translated events without coupling translation to the framework
/// channel type. Production uses ``LanguageModelExecutorGenerationChannel``;
/// unit tests inject a recorder.
protocol GenerationEventSink: Sendable {
  func emit(_ event: TranslatedEvent) async
}

extension LanguageModelExecutorGenerationChannel: GenerationEventSink {
  func emit(_ event: TranslatedEvent) async {
    await send(event.channelEvent)
  }
}

/// Forwards events and remembers whether any reached the session, which is
/// what decides whether a failed attempt may be retried.
final class DeliveryTrackingSink<Base: GenerationEventSink>: GenerationEventSink {
  let base: Base
  private let flag = Mutex(false)

  init(base: Base) {
    self.base = base
  }

  /// Whether at least one event was forwarded.
  var delivered: Bool { flag.withLock { $0 } }

  func emit(_ event: TranslatedEvent) async {
    flag.withLock { $0 = true }
    await base.emit(event)
  }
}

// MARK: - Reasoning steps on the transcript

/// One Responses reasoning item.
struct ReplayableReasoning: Codable, Sendable, Equatable {
  var id: String
  var encryptedContent: String?
  var summary: [String]
  /// The model id the request named; items go back only to the same model.
  var model: String

  private enum CodingKeys: String, CodingKey {
    case id, summary, model
    case encryptedContent = "encrypted_content"
  }
}

/// A model step's Responses output items, in OpenAI's order, stored on the
/// step's `Transcript.Reasoning` metadata so a later request of the same
/// turn can send the step back as OpenAI produced it.
struct ReplayableStep: Codable, Sendable, Equatable {
  enum Item: Codable, Sendable, Equatable {
    case reasoning(item: ReplayableReasoning)
    /// An assistant message (`msg_…`); its text is the step's response entry.
    case message(id: String)
    /// A function call (`fc_…` item id, `call_id`); its arguments are the
    /// step's tool-call entry.
    case functionCall(id: String?, callID: String)
  }

  var items: [Item]
  /// The step had output items the transcript does not record (a hosted
  /// `web_search_call`, …), so it cannot be sent back faithfully.
  var omitsHostedItems: Bool

  var reasoning: [ReplayableReasoning] {
    items.compactMap {
      if case .reasoning(let item) = $0 { return item }
      return nil
    }
  }

  /// The step stored on `reasoning` by this package, or `nil` (reasoning
  /// written by any other executor).
  static func decode(from reasoning: Transcript.Reasoning) -> ReplayableStep? {
    guard let stored = reasoning.metadata[EventTranslator.reasoningStepMetadataKey],
      let data = stored.jsonString.data(using: .utf8)
    else { return nil }
    return try? JSONDecoder().decode(ReplayableStep.self, from: data)
  }

  /// The step as reasoning metadata.
  func metadata() -> [String: GeneratedContent]? {
    guard let data = try? JSONEncoder().encode(self),
      let content = try? GeneratedContent(json: String(decoding: data, as: UTF8.self))
    else { return nil }
    return [EventTranslator.reasoningStepMetadataKey: content]
  }
}

// MARK: - Translator

/// Translates OpenAI Responses semantic events into Foundation Models channel
/// events, for one model step.
///
/// Emit order:
/// 1. reasoning text (summaries, when requested), response text and tool-call
///    arguments as they arrive; a tool call is announced once both its
///    `call_id` and name are known (earlier argument fragments are buffered),
///    so the framework sees exactly one call per OpenAI call;
/// 2. when the step has reasoning, its output items in order (reasoning
///    `id`, `encrypted_content` and summary; message and call ids) as
///    reasoning metadata, when each reasoning item finishes and at the end;
/// 3. at the end, the step's entry metadata (model, response id, token
///    counts, cost) and its usage, on the tool-calls entry for a tool step
///    (no empty response entry is created) or on the response entry
///    otherwise. Each tool call also records its `fc_…` item id.
///
/// Within a step the framework keeps only the last `updateUsage`, and across
/// steps it sums token counts, so usage is sent once, at the end.
struct EventTranslator: Sendable {
  let responseEntryID: String
  let reasoningEntryID: String
  let toolCallsEntryID: String
  /// The model id the request named, passed to ``pricing``.
  let requestedModel: String
  let pricing: OpenAIPricing?
  /// Cost already spent by earlier tool rounds of the current turn.
  let priorTurnCost: Double

  /// Placeholder token count for streamed deltas. Authoritative totals arrive
  /// with `updateUsage` at the end of the step.
  static let deltaTokenCount = 1

  /// Reasoning metadata key holding the step's ``ReplayableStep`` as JSON.
  static let reasoningStepMetadataKey = "openai.reasoning_step"
  /// Tool-call metadata key holding the call's Responses item id (`fc_…`).
  static let itemIDMetadataKey = "openai.item_id"

  init(
    responseEntryID: String = UUID().uuidString,
    reasoningEntryID: String = UUID().uuidString,
    toolCallsEntryID: String = UUID().uuidString,
    requestedModel: String = "",
    pricing: OpenAIPricing? = nil,
    priorTurnCost: Double = 0
  ) {
    self.responseEntryID = responseEntryID
    self.reasoningEntryID = reasoningEntryID
    self.toolCallsEntryID = toolCallsEntryID
    self.requestedModel = requestedModel
    self.pricing = pricing
    self.priorTurnCost = priorTurnCost
  }

  /// - Parameter attempt: Which HTTP attempt this stream is (1 unless the
  ///   executor retried); more than one is reported in the step's metadata.
  func translate(
    _ events: AsyncThrowingStream<ResponseStreamEvent, Error>,
    into sink: some GenerationEventSink,
    attempt: Int = 1
  ) async throws {
    var state = StepState()
    state.attempts = attempt

    do {
      try await consume(events, state: &state, sink: sink)
    } catch let failure as APIError where failure.usage != nil && Self.billsOnFailure(failure.kind)
    {
      // A refused or incomplete response still used tokens: report them
      // (and their price) once, then fail with them on the error.
      throw await failedStep(failure, state: &state, sink: sink)
    }

    await finish(&state, sink: sink)
  }

  /// Terminal failures whose response used tokens that OpenAI bills.
  static func billsOnFailure(_ kind: APIError.Kind) -> Bool {
    kind == .refusal || kind == .incomplete || kind == .contentFilter
  }

  private func consume(
    _ events: AsyncThrowingStream<ResponseStreamEvent, Error>,
    state: inout StepState,
    sink: some GenerationEventSink
  ) async throws {
    for try await event in events {
      try Task.checkCancellation()

      switch event {
      case .created(let response):
        state.note(response)

      case .outputTextDelta(let delta):
        guard !delta.isEmpty else { continue }
        state.textSent = true
        await sink.emit(.responseText(entryID: responseEntryID, text: delta))

      case .reasoningDelta(let delta):
        guard !delta.isEmpty else { continue }
        await sink.emit(.reasoningText(entryID: reasoningEntryID, text: delta))

      case .outputItemAdded(let index, let item):
        await accept(item, index: index, finished: false, state: &state, sink: sink)

      case .outputItemDone(let index, let item):
        await accept(item, index: index, finished: true, state: &state, sink: sink)

      case .functionCallArgumentsDelta(_, let outputIndex, let delta):
        await appendArguments(delta, index: outputIndex, state: &state, sink: sink)

      case .functionCallArgumentsDone(_, let outputIndex, let arguments):
        // Only when no fragment arrived before (some relays send only this).
        if state.calls[outputIndex]?.receivedArguments != true {
          await appendArguments(arguments, index: outputIndex, state: &state, sink: sink)
        }

      case .completed(let response):
        state.note(response)
        if let usage = response.usage { state.usage = usage }
        let output = response.output ?? []
        if !state.textSent {
          // Never reasoning text: only `message` items' output text.
          let text = output.map(\.outputText).joined()
          if !text.isEmpty {
            state.textSent = true
            await sink.emit(.responseText(entryID: responseEntryID, text: text))
          }
        }
        for (index, item) in output.enumerated() {
          await accept(item, index: index, finished: true, state: &state, sink: sink)
        }

      case .failed(let error):
        throw error

      case .ignored:
        continue
      }
    }
  }

  // MARK: - Output items

  private func accept(
    _ item: ResponseOutputItem,
    index: Int,
    finished: Bool,
    state: inout StepState,
    sink: some GenerationEventSink
  ) async {
    switch item.type {
    case "function_call":
      if state.calls[index] == nil { state.callOrder.append(index) }
      var call = state.calls[index] ?? PendingCall()
      if call.callID == nil, let id = item.callID, !id.isEmpty { call.callID = id }
      if call.name.isEmpty, let name = item.name, !name.isEmpty { call.name = name }
      if call.itemID == nil, let id = item.id, !id.isEmpty { call.itemID = id }
      // The item's arguments count only when no fragment arrived.
      if !call.receivedArguments, let arguments = item.arguments, !arguments.isEmpty {
        call.receivedArguments = true
        call.buffered += arguments
      }
      if !call.announced, let id = call.callID, !call.name.isEmpty {
        await announce(&call, id: id, sink: sink)
      } else if call.announced, !call.buffered.isEmpty, let id = call.callID {
        await sink.emit(
          .toolCallArguments(
            entryID: toolCallsEntryID, callID: id, name: call.name, fragment: call.buffered
          )
        )
        call.buffered = ""
      }
      state.calls[index] = call

    case "reasoning":
      guard let id = item.id, !id.isEmpty else { return }
      var stored =
        state.reasoning[index]
        ?? ReplayableReasoning(id: id, encryptedContent: nil, summary: [], model: requestedModel)
      if let encrypted = item.encryptedContent, !encrypted.isEmpty {
        stored.encryptedContent = encrypted
      }
      let summary = (item.summary ?? []).compactMap(\.text).filter { !$0.isEmpty }
      if !summary.isEmpty { stored.summary = summary }
      state.reasoning[index] = stored
      if finished { await emitStep(&state, sink: sink) }

    case "message":
      if state.messages[index] == nil, let id = item.id, !id.isEmpty {
        state.messages[index] = id
      }
      // The finished item carries the text's annotations (a web search's
      // `url_citation`s); `response.completed` repeats it under the same index.
      if finished, item.content != nil {
        state.finishedMessages[index] = item
      }

    default:
      // A hosted tool's item (`web_search_call`, …): the transcript has no
      // entry for it, so this step cannot be sent back as OpenAI produced it.
      state.omitsHostedItems = true
    }
  }

  private func appendArguments(
    _ fragment: String,
    index: Int,
    state: inout StepState,
    sink: some GenerationEventSink
  ) async {
    guard !fragment.isEmpty else { return }
    if state.calls[index] == nil { state.callOrder.append(index) }
    var call = state.calls[index] ?? PendingCall()
    call.receivedArguments = true
    if call.announced, let id = call.callID {
      await sink.emit(
        .toolCallArguments(
          entryID: toolCallsEntryID, callID: id, name: call.name, fragment: fragment)
      )
    } else {
      call.buffered += fragment
    }
    state.calls[index] = call
  }

  private func announce(
    _ call: inout PendingCall,
    id: String,
    sink: some GenerationEventSink
  ) async {
    await sink.emit(
      .toolCallArguments(
        entryID: toolCallsEntryID,
        callID: id,
        name: call.name,
        fragment: call.buffered
      )
    )
    call.callID = id
    call.buffered = ""
    call.announced = true
  }

  /// The step's output items in OpenAI's order, when it has reasoning.
  private func step(_ state: StepState) -> ReplayableStep? {
    guard !state.reasoning.isEmpty else { return nil }
    let indices = Set(state.reasoning.keys).union(state.messages.keys).union(state.calls.keys)
    var items: [ReplayableStep.Item] = []
    for index in indices.sorted() {
      if let reasoning = state.reasoning[index] {
        items.append(.reasoning(item: reasoning))
      } else if let message = state.messages[index] {
        items.append(.message(id: message))
      } else if let call = state.calls[index], let callID = call.callID, call.announced {
        items.append(.functionCall(id: call.itemID, callID: callID))
      }
    }
    return ReplayableStep(items: items, omitsHostedItems: state.omitsHostedItems)
  }

  private func emitStep(_ state: inout StepState, sink: some GenerationEventSink) async {
    guard let step = step(state), step != state.emittedStep,
      let values = step.metadata()
    else { return }
    await sink.emit(.reasoningMetadata(entryID: reasoningEntryID, values: values))
    state.emittedStep = step
  }

  /// Reports a failed response's usage on the step's entry and returns the
  /// error with its cost.
  private func failedStep(
    _ failure: APIError,
    state: inout StepState,
    sink: some GenerationEventSink
  ) async -> APIError {
    var error = failure
    guard let wire = failure.usage else { return error }
    state.usage = wire
    let tokens = Self.usage(of: wire)
    let cost = pricing?.cost(model: requestedModel, usage: tokens)
    let usage = stepUsage(tokens, entryValues: entryMetadata(state, cost: cost), cost: cost)
    if state.calls.values.contains(where: \.announced) {
      await sink.emit(.toolCallsUsage(entryID: toolCallsEntryID, usage: usage))
    } else {
      await sink.emit(.responseUsage(entryID: responseEntryID, usage: usage))
    }
    error.cost = cost
    return error
  }

  // MARK: - End of step

  private func finish(_ state: inout StepState, sink: some GenerationEventSink) async {
    // A call whose id never arrived still runs, under a local id that the
    // request builder replays as the matching `call_id`.
    var calls: [(id: String, name: String, itemID: String?)] = []
    for index in state.callOrder {
      guard var call = state.calls[index] else { continue }
      if !call.announced {
        let id = call.callID ?? "call_\(index)_\(UUID().uuidString.prefix(8).lowercased())"
        await announce(&call, id: id, sink: sink)
        state.calls[index] = call
      }
      if let id = call.callID { calls.append((id, call.name, call.itemID)) }
    }

    await emitStep(&state, sink: sink)

    let tokens = state.usage.map(Self.usage(of:))
    let cost = tokens.flatMap { pricing?.cost(model: requestedModel, usage: $0) }
    let entryValues = entryMetadata(state, cost: cost)
    let usage = tokens.map { stepUsage($0, entryValues: entryValues, cost: cost) }

    if !calls.isEmpty {
      for (offset, call) in calls.enumerated() {
        var values = offset == 0 ? entryValues : [:]
        if let itemID = call.itemID {
          values[Self.itemIDMetadataKey] = GeneratedContent(itemID)
        }
        guard !values.isEmpty else { continue }
        await sink.emit(
          .toolCallMetadata(
            entryID: toolCallsEntryID, callID: call.id, name: call.name, values: values
          )
        )
      }
      if let usage {
        await sink.emit(.toolCallsUsage(entryID: toolCallsEntryID, usage: usage))
      }
    } else {
      if !entryValues.isEmpty {
        await sink.emit(.responseMetadata(entryID: responseEntryID, values: entryValues))
      }
      if let usage {
        await sink.emit(.responseUsage(entryID: responseEntryID, usage: usage))
      }
    }
  }

  /// Recorded on the step's transcript entry (what `totalCost(in:)` sums).
  private func entryMetadata(_ state: StepState, cost: Double?) -> [String: GeneratedContent] {
    var values: [String: GeneratedContent] = [:]
    if let model = state.model {
      values[OpenAIUsageMetadata.model] = GeneratedContent(model)
    }
    if let id = state.responseID {
      values[OpenAIUsageMetadata.responseID] = GeneratedContent(id)
    }
    if let usage = state.usage {
      for (key, value) in Self.usageMetadata(usage) {
        values[key] = GeneratedContent(value)
      }
    }
    if let cost {
      values[OpenAIUsageMetadata.cost] = GeneratedContent(cost)
    }
    if state.attempts > 1 {
      values[OpenAIUsageMetadata.attempts] = GeneratedContent(state.attempts)
    }
    let citations = OpenAICitation.citations(
      in: state.finishedMessages.sorted { $0.key < $1.key }.map(\.value)
    )
    if !citations.isEmpty {
      values[OpenAIUsageMetadata.citations] = OpenAIUsageMetadata.content(of: citations)
    }
    return values
  }

  private func stepUsage(
    _ tokens: OpenAIUsage,
    entryValues: [String: GeneratedContent],
    cost: Double?
  ) -> StepUsage {
    var metadata = entryValues
    if cost != nil || priorTurnCost > 0 {
      metadata[OpenAIUsageMetadata.turnCost] = GeneratedContent(priorTurnCost + (cost ?? 0))
    }
    return StepUsage(
      inputTokens: tokens.inputTokens,
      cachedInputTokens: tokens.cachedInputTokens,
      outputTokens: tokens.outputTokens,
      reasoningTokens: tokens.reasoningTokens,
      metadata: metadata
    )
  }

  static func usage(of usage: ResponseUsage) -> OpenAIUsage {
    OpenAIUsage(
      inputTokens: usage.inputTokens ?? 0,
      cachedInputTokens: usage.inputTokensDetails?.cachedTokens ?? 0,
      outputTokens: usage.outputTokens ?? 0,
      reasoningTokens: usage.outputTokensDetails?.reasoningTokens ?? 0
    )
  }

  static func usageMetadata(_ usage: ResponseUsage) -> [String: Int] {
    let inputTokens = usage.inputTokens ?? 0
    let outputTokens = usage.outputTokens ?? 0

    return [
      OpenAIUsageMetadata.inputTokens: inputTokens,
      OpenAIUsageMetadata.outputTokens: outputTokens,
      OpenAIUsageMetadata.totalTokens: usage.totalTokens ?? inputTokens + outputTokens,
      OpenAIUsageMetadata.cachedTokens: usage.inputTokensDetails?.cachedTokens ?? 0,
      OpenAIUsageMetadata.reasoningTokens: usage.outputTokensDetails?.reasoningTokens ?? 0,
    ]
  }
}

// MARK: - Step state

private struct StepState {
  var model: String?
  var responseID: String?
  var usage: ResponseUsage?
  var textSent = false
  var calls: [Int: PendingCall] = [:]
  var callOrder: [Int] = []
  var reasoning: [Int: ReplayableReasoning] = [:]
  var messages: [Int: String] = [:]
  /// Finished `message` items by output index, for their citations.
  var finishedMessages: [Int: ResponseOutputItem] = [:]
  var omitsHostedItems = false
  var emittedStep: ReplayableStep?
  /// HTTP attempts this step took (retries before any content + 1).
  var attempts = 1

  mutating func note(_ response: ResponseSummary) {
    if let model = response.model, !model.isEmpty { self.model = model }
    if let id = response.id, !id.isEmpty { responseID = id }
  }
}

/// One OpenAI function call (keyed by its `output_index`) while it streams.
private struct PendingCall {
  var callID: String?
  var itemID: String?
  var name = ""
  /// Argument fragments received before the call could be announced.
  var buffered = ""
  var receivedArguments = false
  var announced = false
}

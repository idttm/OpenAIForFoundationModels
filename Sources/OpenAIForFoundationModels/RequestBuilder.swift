import Foundation
import FoundationModels
import OpenAIAPI

/// Pure translation from a Foundation Models generation request to OpenAI's
/// Responses API.
enum RequestBuilder {
  struct Built: Sendable {
    var request: ResponseRequest
    var isStructured: Bool
  }

  /// Requested with `store: false` so reasoning items can be sent back.
  static let encryptedReasoningInclude = "reasoning.encrypted_content"

  static func build(
    from request: LanguageModelExecutorGenerationRequest,
    model: OpenAIModel,
    fixedReasoning: OpenAIReasoning? = nil,
    defaultReasoning: OpenAIReasoning? = nil,
    builtInTools: Set<OpenAIBuiltInTool> = [],
    storeResponses: Bool = false,
    safetyIdentifier: String? = nil,
    promptCacheKey: String? = nil,
    strictCapabilities: Bool = true,
    options: OpenAIRequestOptions = .default
  ) throws -> Built {
    var input = try transcriptInput(
      from: request.transcript,
      modelID: model.id,
      replaysStoredReasoning: storeResponses,
      images: options.images
    )

    // Called once per request; a retry resends this body, so it reuses the decision.
    let step = stepDecision(for: request, policy: options.stepPolicy)

    // Only tools that are sent are converted and gated: with `.none` a
    // request never fails on a tool it does not offer. Listed anyway
    // (`listsToolsOnToolFreeSteps`), they are converted without the gate,
    // and a tool that cannot be sent leaves the request without tools.
    let functionTools: [ToolDefinition]
    switch step.tools {
    case .none where options.listsToolsOnToolFreeSteps:
      let listed = try? resolveTools(
        request.enabledToolDefinitions,
        model: model,
        strict: false,
        strictSchemas: options.strictFunctionTools
      )
      functionTools = listed ?? []
    case .none:
      functionTools = []
    case .all, .only:
      functionTools = try resolveTools(
        request.enabledToolDefinitions,
        model: model,
        strict: strictCapabilities,
        strictSchemas: options.strictFunctionTools
      )
    }
    let builtIns = responseBuiltIns(builtInTools, model: model, strict: strictCapabilities)
    let selection = selectTools(
      functions: functionTools,
      builtIns: builtIns,
      callable: step.tools.callable(request.enabledToolDefinitions),
      decision: step,
      inherited: toolChoice(for: request.generationOptions.toolCallingMode),
      listsToolsWhenNoneCallable: options.listsToolsOnToolFreeSteps,
      removesUncallable: options.removesUncallableTools
    )

    input = try applyVisionPolicy(
      input,
      model: model,
      strict: strictCapabilities
    )

    let reasoning = try ReasoningPolicy.resolve(
      requestEffort: OpenAIRequestMetadata.string(
        OpenAIRequestMetadata.reasoningEffort,
        in: request.metadata
      ),
      fixed: fixedReasoning,
      frameworkLevel: frameworkReasoning(from: request.contextOptions),
      defaultReasoning: defaultReasoning,
      summary: options.reasoningSummary,
      model: model,
      strict: strictCapabilities
    )

    var response = ResponseRequest(
      model: model.id,
      input: input,
      stream: true,
      store: storeResponses,
      maxOutputTokens: request.generationOptions.maximumResponseTokens,
      tools: selection.tools.isEmpty ? nil : selection.tools,
      toolChoice: selection.toolChoice,
      reasoning: reasoning,
      parallelToolCalls: selection.sendsFunctions ? (step.parallelToolCalls ?? true) : nil,
      safetyIdentifier: OpenAIRequestMetadata.string(
        OpenAIRequestMetadata.safetyIdentifier,
        in: request.metadata
      ) ?? nonBlank(safetyIdentifier),
      promptCacheKey: OpenAIRequestMetadata.string(
        OpenAIRequestMetadata.promptCacheKey,
        in: request.metadata
      ) ?? nonBlank(promptCacheKey),
      // Stateless reasoning items are only usable again with their
      // encrypted content.
      include: !storeResponses && model.capabilities.reasoning
        ? [encryptedReasoningInclude] : nil
    )

    applySampling(request.generationOptions, to: &response, model: model)

    let isStructured = request.schema != nil
    if let schema = request.schema {
      try applySchemaCapability(
        schema,
        includeInPrompt: request.contextOptions.includeSchemaInPrompt ?? true,
        model: model,
        strict: strictCapabilities,
        to: &response
      )
    }

    // Last: after the schema hint, which rewrites the first developer message.
    if let instruction = step.instruction.flatMap({ nonBlank($0) }) {
      response.input.append(.developer(instruction))
    }

    // After everything else: the body measured here is the body sent.
    if let limit = options.images.maxRequestBytes {
      response = try boundingImages(
        response,
        limit: limit,
        labels: imageLabels(in: request.transcript),
        omittedText: options.images.omittedImageText
      ).request
    }

    return Built(request: response, isStructured: isStructured)
  }

  // MARK: - Step policy

  /// The policy's decision for this request, or ``OpenAIStepDecision/default``.
  static func stepDecision(
    for request: LanguageModelExecutorGenerationRequest,
    policy: OpenAIStepPolicy?
  ) -> OpenAIStepDecision {
    guard let policy else { return .default }
    return policy.decision(
      for: OpenAIStepContext(
        transcript: request.transcript,
        enabledTools: request.enabledToolDefinitions,
        metadata: request.metadata
      )
    )
  }

  struct ToolSelection {
    var tools: [ResponseTool]
    var toolChoice: ToolChoice?
    var sendsFunctions: Bool
  }

  /// The `tools` and `tool_choice` a request sends.
  ///
  /// - ``OpenAIStepDecision/Tools/none`` (or nothing callable left) sends no
  ///   tools at all; with `listsToolsWhenNoneCallable`, every tool with
  ///   `tool_choice: "none"`.
  /// - Otherwise every enabled tool is listed, so the request prefix (and
  ///   OpenAI's prompt cache) stays the same from step to step; a subset of
  ///   callable function tools is expressed as `allowed_tools`, or, with
  ///   `removesUncallable`, by listing only the callable ones.
  static func selectTools(
    functions: [ToolDefinition],
    builtIns: [ResponseTool],
    callable: [String],
    decision: OpenAIStepDecision,
    inherited: ToolChoice?,
    listsToolsWhenNoneCallable: Bool = false,
    removesUncallable: Bool = false
  ) -> ToolSelection {
    let callableSet = Set(callable)
    let callableFunctions = functions.filter { callableSet.contains($0.name) }
    let noTools: Bool
    switch decision.tools {
    case .none:
      noTools = true
    case .all, .only:
      noTools = callableFunctions.isEmpty && builtIns.isEmpty
    }
    guard !noTools else {
      let listed = functions.map(ResponseTool.function) + builtIns
      if listsToolsWhenNoneCallable, !listed.isEmpty {
        // The same `tools` as a step with every tool callable, so the prefix
        // stays cacheable; `"none"` keeps the model from calling any.
        return ToolSelection(
          tools: listed,
          toolChoice: ToolChoice.disabled,
          sendsFunctions: !functions.isEmpty
        )
      }
      return ToolSelection(tools: [], toolChoice: nil, sendsFunctions: false)
    }

    // Removing the uncallable tools lists exactly the callable ones, so
    // nothing is left to restrict with `allowed_tools`.
    let listedFunctions = removesUncallable ? callableFunctions : functions
    let restricted = callableFunctions.count < listedFunctions.count
    let tools = listedFunctions.map(ResponseTool.function) + builtIns
    guard !listedFunctions.isEmpty else {
      // Built-in tools only: no `tool_choice`, as in 0.1.0.
      return ToolSelection(tools: tools, toolChoice: nil, sendsFunctions: false)
    }

    var choice: ToolChoice?
    switch decision.toolChoice {
    case .fromGenerationOptions:
      choice = inherited
    case .auto:
      choice = .auto
    case .required:
      choice = .required
    case .none:
      choice = ToolChoice.disabled
    case .function(let name):
      choice = callableSet.contains(name) ? .function(name: name) : inherited
    }

    if restricted {
      switch choice {
      case .some(.function), .some(ToolChoice.disabled):
        // `"none"` and a named call already decide which tool may run.
        break
      case .some(.required):
        choice = allowedTools(.required, callableFunctions, builtIns)
      default:
        choice = allowedTools(.auto, callableFunctions, builtIns)
      }
    }
    return ToolSelection(tools: tools, toolChoice: choice, sendsFunctions: true)
  }

  private static func allowedTools(
    _ mode: ToolChoice.AllowedToolsMode,
    _ functions: [ToolDefinition],
    _ builtIns: [ResponseTool]
  ) -> ToolChoice {
    var allowed = functions.map { ToolChoice.AllowedTool.function(name: $0.name) }
    for tool in builtIns {
      if case .webSearch = tool { allowed.append(.webSearch) }
    }
    return .allowedTools(mode: mode, tools: allowed)
  }

  // MARK: - Transcript → input items

  /// One model response (a run of response, reasoning and tool-call
  /// entries) of the transcript.
  private struct PendingStep {
    var texts: [String] = []
    var records: [ReplayableStep] = []
    var calls: [(call: Transcript.ToolCall, itemID: String?)] = []
    /// After the transcript's latest prompt.
    var inCurrentTurn = false
    /// Holds a data entry's text, which no stored record describes.
    var hasDataEntry = false

    var isEmpty: Bool { texts.isEmpty && records.isEmpty && calls.isEmpty }
    var text: String { texts.filter { !$0.isEmpty }.joined(separator: "\n\n") }
  }

  /// An input item and the model response (step) it came from.
  private struct TaggedItem {
    var item: ResponseInputItem
    var step: Int?
  }

  /// The transcript as Responses input items.
  ///
  /// Every step is first written plainly (its text as an assistant message,
  /// its calls without item ids) and tool pairing is repaired. A step of the
  /// current turn is then sent back as OpenAI produced it (reasoning,
  /// message and calls in their original order, with their item ids) only
  /// when ``replaysStep`` allows it; otherwise it stays plain, which OpenAI
  /// always accepts.
  private static func transcriptInput(
    from transcript: Transcript,
    modelID: String,
    replaysStoredReasoning: Bool = false,
    images: OpenAIImageEncoding = .default
  ) throws -> [ResponseInputItem] {
    let entries = Array(transcript)
    let latestPrompt = entries.lastIndex { entry in
      if case .prompt = entry { return true }
      return false
    }
    var items: [TaggedItem] = []
    var steps: [PendingStep] = []
    var step = PendingStep()

    func flush() {
      guard !step.isEmpty else { return }
      let index = steps.count
      let text = step.text
      if !text.isEmpty {
        // An empty assistant message says nothing; it is never sent.
        items.append(TaggedItem(item: .assistant(text), step: index))
      }
      for (call, _) in step.calls {
        items.append(
          TaggedItem(
            item: .functionCall(
              id: nil,
              callID: call.id,
              name: call.toolName,
              arguments: call.arguments.jsonString
            ),
            step: index
          )
        )
      }
      steps.append(step)
      step = PendingStep()
    }

    for (position, entry) in entries.enumerated() {
      let inCurrentTurn = latestPrompt.map { position > $0 } ?? true
      switch entry {
      case .instructions(let instructions):
        flush()
        let value = text(of: instructions.segments)
        if !value.isEmpty { items.append(TaggedItem(item: .developer(value), step: nil)) }

      case .prompt(let prompt):
        flush()
        items.append(
          TaggedItem(
            item: .message(
              role: .user,
              content: try inputContent(from: prompt.segments, entry: entry, images: images)
            ),
            step: nil
          )
        )

      case .response(let response):
        step.inCurrentTurn = inCurrentTurn
        step.texts.append(text(of: response.segments))

      case .reasoning(let reasoning):
        step.inCurrentTurn = inCurrentTurn
        // Only this package's own record; reasoning from another executor
        // has no Responses form.
        if let record = ReplayableStep.decode(from: reasoning) { step.records.append(record) }

      case .toolCalls(let calls):
        step.inCurrentTurn = inCurrentTurn
        for call in calls {
          let itemID: String?
          if let stored = call.metadata[EventTranslator.itemIDMetadataKey],
            case .string(let value) = stored.kind, !value.isEmpty
          {
            itemID = value
          } else {
            itemID = nil
          }
          step.calls.append((call, itemID))
        }

      case .toolOutput(let output):
        flush()
        items.append(
          TaggedItem(
            item: .functionCallOutput(callID: output.id, output: text(of: output.segments)),
            step: nil
          )
        )

      #if canImport(FoundationModels, _version: 2.1.14)
        // `Transcript.Entry.data` exists from the 27.2 SDKs (FoundationModels
        // 2.1.14); an older SDK compiles without this case.
        case .data:
          // A data entry is a value the model produced (`DataEntryRepresentable`),
          // so its text joins the model response it belongs to, in order.
          if let value = try dataEntryText(entry), !value.isEmpty {
            step.inCurrentTurn = inCurrentTurn
            step.texts.append(value)
            step.hasDataEntry = true
          }
      #endif

      @unknown default:
        // An entry kind this version does not know is never dropped silently:
        // sending the conversation without it would change what the model sees.
        throw ErrorMapper.unsupportedTranscriptContent(
          [entry],
          "The transcript holds an entry kind this package cannot send to OpenAI."
        )
      }
    }
    flush()

    let keep = repairToolPairing(items)

    // Which calls of each step survived the repair.
    var keptCalls: [Int: Set<String>] = [:]
    for (index, tagged) in items.enumerated() where keep[index] {
      if case .functionCall(_, let callID, _, _) = tagged.item, let owner = tagged.step {
        keptCalls[owner, default: []].insert(callID)
      }
    }

    var result: [ResponseInputItem] = []
    result.reserveCapacity(items.count)
    var replayed = Set<Int>()
    for (index, tagged) in items.enumerated() where keep[index] {
      guard let owner = tagged.step,
        let original = replay(
          steps[owner],
          keptCalls: keptCalls[owner] ?? [],
          modelID: modelID,
          storesResponses: replaysStoredReasoning
        )
      else {
        result.append(tagged.item)
        continue
      }
      if replayed.insert(owner).inserted { result += original }
    }
    return result
  }

  /// The step's items as OpenAI produced them, or `nil` to send it plainly.
  ///
  /// A step goes back with its reasoning only when all of these hold;
  /// dropping reasoning (and the item ids that depend on it) is always
  /// accepted, while a broken or foreign dependency is a 400:
  /// - it is in the current turn (after the latest prompt);
  /// - it has exactly one stored record, from the same model id;
  /// - every reasoning item carries `encrypted_content` (or responses are
  ///   stored);
  /// - it had no hosted-tool item the transcript does not record;
  /// - every one of its calls survived pairing repair, and the record names
  ///   exactly those calls;
  /// - it holds no data entry (the record cannot describe one);
  /// - its text matches the record (one message, or none).
  private static func replay(
    _ step: PendingStep,
    keptCalls: Set<String>,
    modelID: String,
    storesResponses: Bool
  ) -> [ResponseInputItem]? {
    guard step.inCurrentTurn, !step.hasDataEntry, step.records.count == 1,
      let record = step.records.first,
      !record.omitsHostedItems
    else { return nil }
    let reasoning = record.reasoning
    guard !reasoning.isEmpty,
      reasoning.allSatisfy({ $0.model == modelID }),
      storesResponses || reasoning.allSatisfy({ $0.encryptedContent != nil })
    else { return nil }

    let stepCalls = step.calls.map(\.call.id)
    guard !stepCalls.isEmpty, Set(stepCalls) == keptCalls, Set(stepCalls).count == stepCalls.count
    else { return nil }
    var recordCalls: [String] = []
    var messageIDs: [String] = []
    for item in record.items {
      switch item {
      case .functionCall(_, let callID): recordCalls.append(callID)
      case .message(let id): messageIDs.append(id)
      case .reasoning: break
      }
    }
    let text = step.text
    guard recordCalls.sorted() == stepCalls.sorted(),
      messageIDs.count <= 1,
      messageIDs.isEmpty == text.isEmpty
    else { return nil }

    var output: [ResponseInputItem] = []
    for item in record.items {
      switch item {
      case .reasoning(let reasoning):
        output.append(
          .reasoning(
            id: reasoning.id,
            encryptedContent: reasoning.encryptedContent,
            summary: reasoning.summary
          )
        )
      case .message(let id):
        output.append(.outputMessage(id: id, text: text))
      case .functionCall(let recordedID, let callID):
        guard let match = step.calls.first(where: { $0.call.id == callID }) else {
          return nil
        }
        output.append(
          .functionCall(
            id: recordedID ?? match.itemID,
            callID: callID,
            name: match.call.toolName,
            arguments: match.call.arguments.jsonString
          )
        )
      }
    }
    return output
  }

  // MARK: - Tool call / output pairing

  /// Every `function_call` must be answered by a `function_call_output` with
  /// the same `call_id`, and every output must answer an earlier call;
  /// OpenAI rejects anything else with a 400.
  ///
  /// iOS 27 transcripts are editable, so a host that trims or rewrites
  /// history can leave either side alone. Repair drops the orphan side and
  /// never invents content:
  /// - a call with no output before the next user or developer message is
  ///   dropped;
  /// - an output whose call is not open (never made, already answered, or
  ///   made before the last user or developer message) is dropped;
  /// - a repeated `call_id` keeps its first call and first output.
  ///
  /// Returns which items to keep.
  private static func repairToolPairing(_ items: [TaggedItem]) -> [Bool] {
    var keep = Array(repeating: true, count: items.count)
    var openCalls: [String: Int] = [:]
    var seenCallIDs = Set<String>()

    for (index, tagged) in items.enumerated() {
      switch tagged.item {
      case .functionCall(_, let callID, _, _):
        if seenCallIDs.contains(callID) {
          keep[index] = false
        } else {
          seenCallIDs.insert(callID)
          openCalls[callID] = index
          keep[index] = false  // until its output arrives
        }
      case .functionCallOutput(let callID, _):
        if let call = openCalls.removeValue(forKey: callID) {
          keep[call] = true
        } else {
          keep[index] = false
        }
      case .message(let role, _) where role != .assistant:
        // A call left open across a new prompt is an orphan.
        openCalls.removeAll()
      default:
        break
      }
    }
    return keep
  }

  // MARK: - Capability gates

  /// - Parameters:
  ///   - strict: The capability gate (`strictCapabilities`).
  ///   - strictSchemas: Strict function tools (`strictFunctionTools`).
  private static func resolveTools(
    _ definitions: [Transcript.ToolDefinition],
    model: OpenAIModel,
    strict: Bool,
    strictSchemas: Bool
  ) throws -> [ToolDefinition] {
    guard !definitions.isEmpty else { return [] }
    guard model.capabilities.toolCalling else {
      if strict {
        throw ErrorMapper.unsupported(
          .toolCalling,
          "\(model.id) does not advertise function calling."
        )
      }
      return []
    }
    return try definitions.map {
      ToolDefinition(
        name: $0.name,
        description: $0.description,
        parameters: try jsonSchema(from: $0.parameters, strict: strictSchemas),
        strict: strictSchemas
      )
    }
  }

  private static func responseBuiltIns(
    _ builtIns: Set<OpenAIBuiltInTool>,
    model: OpenAIModel,
    strict: Bool
  ) -> [ResponseTool] {
    var result: [ResponseTool] = []
    if builtIns.contains(.webSearch),
      model.capabilities.webSearch || !strict
    {
      result.append(.webSearch)
    }
    return result
  }

  private static func applyVisionPolicy(
    _ input: [ResponseInputItem],
    model: OpenAIModel,
    strict: Bool
  ) throws -> [ResponseInputItem] {
    let containsImage = input.contains { item in
      guard case .message(_, .parts(let parts)) = item else { return false }
      return parts.contains {
        if case .imageURL = $0 { return true }
        return false
      }
    }
    guard containsImage, !model.capabilities.vision else { return input }
    if strict {
      throw ErrorMapper.unsupported(
        .vision,
        "\(model.id) does not advertise image input."
      )
    }
    return input.map(stripImages)
  }

  private static func applySchemaCapability(
    _ schema: GenerationSchema,
    includeInPrompt: Bool,
    model: OpenAIModel,
    strict: Bool,
    to request: inout ResponseRequest
  ) throws {
    guard model.capabilities.guidedGeneration else {
      if strict {
        throw ErrorMapper.unsupported(
          .guidedGeneration,
          "\(model.id) does not advertise Responses API Structured Outputs."
        )
      }
      return
    }
    try applyStructuredOutput(
      schema,
      includeInPrompt: includeInPrompt,
      to: &request
    )
  }

  private static func toolChoice(
    for mode: GenerationOptions.ToolCallingMode?
  ) -> ToolChoice? {
    guard let mode else { return nil }
    switch mode.kind {
    case .required:
      return ToolChoice.required
    case .disallowed:
      return ToolChoice.disabled
    case .allowed:
      return nil
    @unknown default:
      return nil
    }
  }

  private static func frameworkReasoning(
    from options: ContextOptions
  ) -> ReasoningPolicy.FrameworkReasoningLevel? {
    guard let level = options.reasoningLevel else { return nil }
    switch level {
    case .light:
      return .light
    case .moderate:
      return .moderate
    case .deep:
      return .deep
    case .custom(let value):
      return .custom(value)
    @unknown default:
      return nil
    }
  }

  private static func applySampling(
    _ options: GenerationOptions,
    to request: inout ResponseRequest,
    model: OpenAIModel
  ) {
    guard model.capabilities.sampling else { return }
    request.temperature = options.temperature
    guard let mode = options.samplingMode else { return }
    switch mode.kind {
    case .greedy:
      request.temperature = 0
    case .randomTopK:
      // Responses does not expose top_k.
      break
    case .randomProbabilityThreshold(let probability, _):
      request.topP = probability
    @unknown default:
      break
    }
  }

  private static func nonBlank(_ value: String?) -> String? {
    guard let value else { return nil }
    let trimmed = value.trimmingCharacters(in: .whitespacesAndNewlines)
    return trimmed.isEmpty ? nil : trimmed
  }
}

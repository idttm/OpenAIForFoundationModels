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
      replaysStoredReasoning: storeResponses
    )

    // Called once per request; a retry resends this body, so it reuses the decision.
    let step = stepDecision(for: request, policy: options.stepPolicy)

    let functionTools = try resolveTools(
      request.enabledToolDefinitions,
      model: model,
      strict: strictCapabilities
    )
    let builtIns = responseBuiltIns(builtInTools, model: model, strict: strictCapabilities)
    let selection = selectTools(
      functions: functionTools,
      builtIns: builtIns,
      callable: step.tools.callable(request.enabledToolDefinitions),
      decision: step,
      inherited: toolChoice(for: request.generationOptions.toolCallingMode)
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
  ///   tools at all.
  /// - Otherwise every enabled tool is listed, so the request prefix (and
  ///   OpenAI's prompt cache) stays the same from step to step; a subset of
  ///   callable function tools is expressed as `allowed_tools`.
  static func selectTools(
    functions: [ToolDefinition],
    builtIns: [ResponseTool],
    callable: [String],
    decision: OpenAIStepDecision,
    inherited: ToolChoice?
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
      return ToolSelection(tools: [], toolChoice: nil, sendsFunctions: false)
    }

    let tools = functions.map(ResponseTool.function) + builtIns
    guard !functions.isEmpty else {
      // Built-in tools only: no `tool_choice`, as in 0.1.0.
      return ToolSelection(tools: tools, toolChoice: nil, sendsFunctions: false)
    }

    let restricted = callableFunctions.count < functions.count
    var choice: ToolChoice?
    switch decision.toolChoice {
    case .fromGenerationOptions:
      choice = inherited
    case .auto:
      choice = .auto
    case .required:
      choice = .required
    case .none:
      choice = ToolChoice.none
    case .function(let name):
      choice = callableSet.contains(name) ? .function(name: name) : inherited
    }

    if restricted {
      switch choice {
      case .some(.function), .some(ToolChoice.none):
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

  /// Items of one model response (a run of response, reasoning and tool-call
  /// entries) before they are written to the input.
  private struct PendingStep {
    var texts: [String] = []
    var reasoning: [ReplayableReasoning] = []
    var calls: [(call: Transcript.ToolCall, itemID: String?)] = []

    var isEmpty: Bool { texts.isEmpty && reasoning.isEmpty && calls.isEmpty }
  }

  /// An input item and the model response (step) it came from.
  private struct TaggedItem {
    var item: ResponseInputItem
    var step: Int?
  }

  private static func transcriptInput(
    from transcript: Transcript,
    replaysStoredReasoning: Bool = false
  ) throws -> [ResponseInputItem] {
    var items: [TaggedItem] = []
    var step = PendingStep()
    var stepCount = 0

    func flush() {
      guard !step.isEmpty else { return }
      defer {
        step = PendingStep()
        stepCount += 1
      }
      // In the order OpenAI produced them: reasoning, message, calls.
      for reasoning in step.reasoning
      where reasoning.encryptedContent != nil || replaysStoredReasoning {
        items.append(
          TaggedItem(
            item: .reasoning(
              id: reasoning.id,
              encryptedContent: reasoning.encryptedContent,
              summary: reasoning.summary
            ),
            step: stepCount
          )
        )
      }
      let text = step.texts.filter { !$0.isEmpty }.joined(separator: "\n\n")
      if !text.isEmpty {
        // An empty assistant message says nothing; it is never sent.
        items.append(TaggedItem(item: .assistant(text), step: stepCount))
      }
      for (call, itemID) in step.calls {
        items.append(
          TaggedItem(
            item: .functionCall(
              id: itemID,
              callID: call.id,
              name: call.toolName,
              arguments: call.arguments.jsonString
            ),
            step: stepCount
          )
        )
      }
    }

    for entry in transcript {
      switch entry {
      case .instructions(let instructions):
        flush()
        let value = text(of: instructions.segments)
        if !value.isEmpty { items.append(TaggedItem(item: .developer(value), step: nil)) }

      case .prompt(let prompt):
        flush()
        items.append(
          TaggedItem(
            item: .message(role: .user, content: try inputContent(from: prompt.segments)),
            step: nil
          )
        )

      case .response(let response):
        step.texts.append(text(of: response.segments))

      case .reasoning(let reasoning):
        // Only this package's own items; reasoning from another executor has
        // no Responses form.
        step.reasoning += ReplayableReasoning.items(in: reasoning)

      case .toolCalls(let calls):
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

      @unknown default:
        break
      }
    }
    flush()

    return repairToolPairing(items)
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
  /// Reasoning items go back only with a function call of their own step
  /// (that is what OpenAI requires them for). A call keeps its `fc_…` item id
  /// only when its step's reasoning goes with it, because OpenAI rejects an
  /// item id whose reasoning item is missing.
  private static func repairToolPairing(_ items: [TaggedItem]) -> [ResponseInputItem] {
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

    var stepsWithCalls = Set<Int>()
    for (index, tagged) in items.enumerated() where keep[index] {
      if case .functionCall = tagged.item, let step = tagged.step { stepsWithCalls.insert(step) }
    }
    var stepsWithReasoning = Set<Int>()
    for (index, tagged) in items.enumerated() {
      guard case .reasoning = tagged.item, let step = tagged.step else { continue }
      if stepsWithCalls.contains(step) {
        stepsWithReasoning.insert(step)
      } else {
        keep[index] = false
      }
    }

    var result: [ResponseInputItem] = []
    result.reserveCapacity(items.count)
    for (index, tagged) in items.enumerated() where keep[index] {
      if case .functionCall(let itemID, let callID, let name, let arguments) = tagged.item,
        itemID != nil, !(tagged.step.map(stepsWithReasoning.contains) ?? false)
      {
        result.append(.functionCall(id: nil, callID: callID, name: name, arguments: arguments))
      } else {
        result.append(tagged.item)
      }
    }
    return result
  }

  // MARK: - Capability gates

  private static func resolveTools(
    _ definitions: [Transcript.ToolDefinition],
    model: OpenAIModel,
    strict: Bool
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
        parameters: try jsonSchema(from: $0.parameters),
        strict: true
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
      return ToolChoice.none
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

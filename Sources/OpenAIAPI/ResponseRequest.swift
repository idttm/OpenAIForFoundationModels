import Foundation

/// Request body for `POST /v1/responses`.
///
/// Encoded with sorted keys, and every field left `nil` is omitted, so equal
/// values always encode to the same bytes (a prompt-cache prefix depends on
/// it). ``OpenAIClient`` sets ``stream`` itself: `false` for
/// ``OpenAIClient/send(_:headers:)``, `true` for
/// ``OpenAIClient/stream(_:headers:)``.
public struct OpenAIResponseRequest: Sendable, Hashable, Codable {
  /// The request's `input`: one plain-text string, or a list of items.
  public enum Input: Sendable, Hashable {
    /// `"input": "<text>"`, which OpenAI reads as one user message.
    case text(String)
    /// `"input": [ … ]`.
    case items([OpenAIResponseInputItem])
  }

  public var model: String
  /// The `input` exactly as it is sent.
  public var inputValue: Input
  public var stream: Bool
  public var store: Bool
  /// `instructions`: a system (developer) message placed before `input`.
  public var instructions: String?
  public var maxOutputTokens: Int?
  /// `max_tool_calls`: the most hosted-tool calls the response may make.
  public var maxToolCalls: Int?
  public var temperature: Double?
  public var topP: Double?
  public var tools: [OpenAIResponseTool]?
  public var toolChoice: OpenAIToolChoice?
  public var text: OpenAITextConfiguration?
  public var reasoning: OpenAIReasoningConfig?
  public var parallelToolCalls: Bool?
  public var safetyIdentifier: String?
  public var promptCacheKey: String?
  /// Extra output to return, e.g. `"reasoning.encrypted_content"`, or
  /// `"web_search_call.action.sources"` for the pages a search read.
  public var include: [String]?
  /// `metadata`: up to 16 string pairs stored with the response.
  public var metadata: [String: String]?

  /// The input as items. A plain-text input reads as one user message;
  /// setting this replaces the input with exactly these items.
  public var input: [OpenAIResponseInputItem] {
    get {
      switch inputValue {
      case .text(let text): [.user(text)]
      case .items(let items): items
      }
    }
    set { inputValue = .items(newValue) }
  }

  public init(
    model: String,
    input: [OpenAIResponseInputItem],
    stream: Bool = true,
    store: Bool = false,
    maxOutputTokens: Int? = nil,
    temperature: Double? = nil,
    topP: Double? = nil,
    tools: [OpenAIResponseTool]? = nil,
    toolChoice: OpenAIToolChoice? = nil,
    text: OpenAITextConfiguration? = nil,
    reasoning: OpenAIReasoningConfig? = nil,
    parallelToolCalls: Bool? = nil,
    safetyIdentifier: String? = nil,
    promptCacheKey: String? = nil,
    include: [String]? = nil,
    instructions: String? = nil,
    maxToolCalls: Int? = nil,
    metadata: [String: String]? = nil
  ) {
    self.init(
      model: model,
      input: .items(input),
      stream: stream,
      store: store,
      maxOutputTokens: maxOutputTokens,
      temperature: temperature,
      topP: topP,
      tools: tools,
      toolChoice: toolChoice,
      text: text,
      reasoning: reasoning,
      parallelToolCalls: parallelToolCalls,
      safetyIdentifier: safetyIdentifier,
      promptCacheKey: promptCacheKey,
      include: include,
      instructions: instructions,
      maxToolCalls: maxToolCalls,
      metadata: metadata
    )
  }

  public init(
    model: String,
    input: Input,
    stream: Bool = true,
    store: Bool = false,
    maxOutputTokens: Int? = nil,
    temperature: Double? = nil,
    topP: Double? = nil,
    tools: [OpenAIResponseTool]? = nil,
    toolChoice: OpenAIToolChoice? = nil,
    text: OpenAITextConfiguration? = nil,
    reasoning: OpenAIReasoningConfig? = nil,
    parallelToolCalls: Bool? = nil,
    safetyIdentifier: String? = nil,
    promptCacheKey: String? = nil,
    include: [String]? = nil,
    instructions: String? = nil,
    maxToolCalls: Int? = nil,
    metadata: [String: String]? = nil
  ) {
    self.model = model
    self.inputValue = input
    self.stream = stream
    self.store = store
    self.instructions = instructions
    self.maxOutputTokens = maxOutputTokens
    self.maxToolCalls = maxToolCalls
    self.temperature = temperature
    self.topP = topP
    self.tools = tools
    self.toolChoice = toolChoice
    self.text = text
    self.reasoning = reasoning
    self.parallelToolCalls = parallelToolCalls
    self.safetyIdentifier = safetyIdentifier
    self.promptCacheKey = promptCacheKey
    self.include = include
    self.metadata = metadata
  }

  private enum CodingKeys: String, CodingKey {
    case model, input, stream, store, temperature, tools, text, reasoning, include
    case instructions, metadata
    case maxOutputTokens = "max_output_tokens"
    case maxToolCalls = "max_tool_calls"
    case topP = "top_p"
    case toolChoice = "tool_choice"
    case parallelToolCalls = "parallel_tool_calls"
    case safetyIdentifier = "safety_identifier"
    case promptCacheKey = "prompt_cache_key"
  }

  public init(from decoder: Decoder) throws {
    let c = try decoder.container(keyedBy: CodingKeys.self)
    model = try c.decode(String.self, forKey: .model)
    if let text = try? c.decode(String.self, forKey: .input) {
      inputValue = .text(text)
    } else {
      inputValue = .items(try c.decode([OpenAIResponseInputItem].self, forKey: .input))
    }
    stream = try c.decode(Bool.self, forKey: .stream)
    store = try c.decode(Bool.self, forKey: .store)
    instructions = try c.decodeIfPresent(String.self, forKey: .instructions)
    maxOutputTokens = try c.decodeIfPresent(Int.self, forKey: .maxOutputTokens)
    maxToolCalls = try c.decodeIfPresent(Int.self, forKey: .maxToolCalls)
    temperature = try c.decodeIfPresent(Double.self, forKey: .temperature)
    topP = try c.decodeIfPresent(Double.self, forKey: .topP)
    tools = try c.decodeIfPresent([OpenAIResponseTool].self, forKey: .tools)
    toolChoice = try c.decodeIfPresent(OpenAIToolChoice.self, forKey: .toolChoice)
    text = try c.decodeIfPresent(OpenAITextConfiguration.self, forKey: .text)
    reasoning = try c.decodeIfPresent(OpenAIReasoningConfig.self, forKey: .reasoning)
    parallelToolCalls = try c.decodeIfPresent(Bool.self, forKey: .parallelToolCalls)
    safetyIdentifier = try c.decodeIfPresent(String.self, forKey: .safetyIdentifier)
    promptCacheKey = try c.decodeIfPresent(String.self, forKey: .promptCacheKey)
    include = try c.decodeIfPresent([String].self, forKey: .include)
    metadata = try c.decodeIfPresent([String: String].self, forKey: .metadata)
  }

  /// The same keys the 0.3 synthesized encoding wrote (`model`, `input`,
  /// `stream`, `store` always; every other field only when set), plus the
  /// 0.4 fields, which are omitted when `nil`.
  public func encode(to encoder: Encoder) throws {
    var c = encoder.container(keyedBy: CodingKeys.self)
    try c.encode(model, forKey: .model)
    switch inputValue {
    case .text(let text): try c.encode(text, forKey: .input)
    case .items(let items): try c.encode(items, forKey: .input)
    }
    try c.encode(stream, forKey: .stream)
    try c.encode(store, forKey: .store)
    try c.encodeIfPresent(instructions, forKey: .instructions)
    try c.encodeIfPresent(maxOutputTokens, forKey: .maxOutputTokens)
    try c.encodeIfPresent(maxToolCalls, forKey: .maxToolCalls)
    try c.encodeIfPresent(temperature, forKey: .temperature)
    try c.encodeIfPresent(topP, forKey: .topP)
    try c.encodeIfPresent(tools, forKey: .tools)
    try c.encodeIfPresent(toolChoice, forKey: .toolChoice)
    try c.encodeIfPresent(text, forKey: .text)
    try c.encodeIfPresent(reasoning, forKey: .reasoning)
    try c.encodeIfPresent(parallelToolCalls, forKey: .parallelToolCalls)
    try c.encodeIfPresent(safetyIdentifier, forKey: .safetyIdentifier)
    try c.encodeIfPresent(promptCacheKey, forKey: .promptCacheKey)
    try c.encodeIfPresent(include, forKey: .include)
    try c.encodeIfPresent(metadata, forKey: .metadata)
  }
}

/// One entry of a request's `tools`.
public enum OpenAIResponseTool: Sendable, Hashable, Codable {
  /// A function tool; the host runs its calls.
  case function(OpenAIFunctionTool)
  /// OpenAI's hosted web search with its defaults: `{"type":"web_search"}`.
  case webSearch
  /// OpenAI's hosted web search with options (context size, approximate
  /// user location).
  case configuredWebSearch(OpenAIWebSearchOptions)
  /// Any other tool entry, sent exactly as given (a hosted tool this package
  /// does not model). Must be a JSON object with a `type`.
  case raw(JSONValue)

  /// Decodes losslessly: an entry becomes a typed case only when that case
  /// encodes back to the same JSON; anything else (an unknown hosted tool, a
  /// field this package does not model, a malformed typed entry) is
  /// ``raw(_:)``.
  public init(from decoder: Decoder) throws {
    let entry = try JSONValue(from: decoder)
    let typed: OpenAIResponseTool?
    switch entry {
    case .object(let fields) where fields["type"] == .string("function"):
      typed = (try? OpenAIFunctionTool(from: decoder)).map { .function($0) }
    case .object(let fields) where fields["type"] == .string("web_search"):
      typed = (try? OpenAIWebSearchOptions(from: decoder)).map { options in
        options == OpenAIWebSearchOptions() ? .webSearch : .configuredWebSearch(options)
      }
    default:
      typed = nil
    }
    if let typed, JSONValue.encoded(typed) == entry {
      self = typed
    } else {
      self = .raw(entry)
    }
  }

  public func encode(to encoder: Encoder) throws {
    switch self {
    case .function(let definition):
      try definition.encode(to: encoder)
    case .webSearch:
      var c = encoder.container(keyedBy: TypeKey.self)
      try c.encode("web_search", forKey: .type)
    case .configuredWebSearch(let options):
      try options.encode(to: encoder)
    case .raw(let value):
      try value.encode(to: encoder)
    }
  }

  private enum TypeKey: String, CodingKey { case type }
}

/// Options of OpenAI's hosted web search tool
/// (`{"type":"web_search","search_context_size":…,"user_location":…}`).
public struct OpenAIWebSearchOptions: Sendable, Hashable, Codable {
  /// How much retrieved context the search gives the model.
  public enum ContextSize: String, Sendable, Hashable, Codable, CaseIterable {
    case low
    case medium
    case high
  }

  /// An approximate location that localises results
  /// (`{"type":"approximate",…}`). Every field is optional.
  public struct UserLocation: Sendable, Hashable, Codable {
    /// An ISO 3166-1 two-letter country code, e.g. `"GB"`.
    public var country: String?
    public var region: String?
    public var city: String?
    /// An IANA time zone, e.g. `"Europe/London"`.
    public var timezone: String?

    public init(
      country: String? = nil,
      region: String? = nil,
      city: String? = nil,
      timezone: String? = nil
    ) {
      self.country = country
      self.region = region
      self.city = city
      self.timezone = timezone
    }

    private enum CodingKeys: String, CodingKey {
      case type, country, region, city, timezone
    }

    public init(from decoder: Decoder) throws {
      let c = try decoder.container(keyedBy: CodingKeys.self)
      country = try c.decodeIfPresent(String.self, forKey: .country)
      region = try c.decodeIfPresent(String.self, forKey: .region)
      city = try c.decodeIfPresent(String.self, forKey: .city)
      timezone = try c.decodeIfPresent(String.self, forKey: .timezone)
    }

    public func encode(to encoder: Encoder) throws {
      var c = encoder.container(keyedBy: CodingKeys.self)
      try c.encode("approximate", forKey: .type)
      try c.encodeIfPresent(country, forKey: .country)
      try c.encodeIfPresent(region, forKey: .region)
      try c.encodeIfPresent(city, forKey: .city)
      try c.encodeIfPresent(timezone, forKey: .timezone)
    }
  }

  public var searchContextSize: ContextSize?
  public var userLocation: UserLocation?

  public init(searchContextSize: ContextSize? = nil, userLocation: UserLocation? = nil) {
    self.searchContextSize = searchContextSize
    self.userLocation = userLocation
  }

  private enum CodingKeys: String, CodingKey {
    case type
    case searchContextSize = "search_context_size"
    case userLocation = "user_location"
  }

  public init(from decoder: Decoder) throws {
    let c = try decoder.container(keyedBy: CodingKeys.self)
    searchContextSize = try c.decodeIfPresent(ContextSize.self, forKey: .searchContextSize)
    userLocation = try c.decodeIfPresent(UserLocation.self, forKey: .userLocation)
  }

  public func encode(to encoder: Encoder) throws {
    var c = encoder.container(keyedBy: CodingKeys.self)
    try c.encode("web_search", forKey: .type)
    try c.encodeIfPresent(searchContextSize, forKey: .searchContextSize)
    try c.encodeIfPresent(userLocation, forKey: .userLocation)
  }
}

/// The request's `text` object: the output format.
public struct OpenAITextConfiguration: Sendable, Hashable, Codable {
  public var format: OpenAIResponseFormat

  public init(format: OpenAIResponseFormat) {
    self.format = format
  }
}

/// `text.format`: JSON mode or a JSON schema.
public enum OpenAIResponseFormat: Sendable, Hashable, Codable {
  case jsonObject
  case jsonSchema(name: String, strict: Bool, schema: JSONValue)

  private enum CodingKeys: String, CodingKey {
    case type, name, strict, schema
  }

  public init(from decoder: Decoder) throws {
    let c = try decoder.container(keyedBy: CodingKeys.self)
    switch try c.decode(String.self, forKey: .type) {
    case "json_object":
      self = .jsonObject
    case "json_schema":
      self = .jsonSchema(
        name: try c.decode(String.self, forKey: .name),
        strict: try c.decodeIfPresent(Bool.self, forKey: .strict) ?? true,
        schema: try c.decode(JSONValue.self, forKey: .schema)
      )
    default:
      throw DecodingError.dataCorruptedError(
        forKey: .type,
        in: c,
        debugDescription: "Unsupported text format"
      )
    }
  }

  public func encode(to encoder: Encoder) throws {
    var c = encoder.container(keyedBy: CodingKeys.self)
    switch self {
    case .jsonObject:
      try c.encode("json_object", forKey: .type)
    case .jsonSchema(let name, let strict, let schema):
      try c.encode("json_schema", forKey: .type)
      try c.encode(name, forKey: .name)
      try c.encode(strict, forKey: .strict)
      try c.encode(schema, forKey: .schema)
    }
  }
}

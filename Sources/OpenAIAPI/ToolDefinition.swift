import Foundation

/// A function tool for the OpenAI Responses API. The host runs its calls:
/// they arrive as ``OpenAIResponse/functionCalls`` and go back as
/// ``OpenAIResponseInputItem/functionCallOutput(callID:output:)``.
public struct OpenAIFunctionTool: Sendable, Hashable, Codable {
  /// Always `"function"`.
  public private(set) var type: String
  public var name: String
  public var description: String?
  public var parameters: JSONValue
  /// The `strict` flag as sent: `true` (the default of ``init``), `false`,
  /// or `nil` for a tool whose entry has no `strict` key (the key is then not
  /// written, and OpenAI applies its own default).
  public var strict: Bool?

  public init(
    name: String,
    description: String?,
    parameters: JSONValue,
    strict: Bool? = true
  ) {
    self.type = "function"
    self.name = name
    self.description = description
    self.parameters = parameters
    self.strict = strict
  }
}

/// The Responses API `tool_choice`.
public enum OpenAIToolChoice: Sendable, Hashable, Codable {
  /// `"none"`: the model calls no tool. Not named `none`, which Swift would
  /// read as `Optional.none` where a `tool_choice` is optional (nothing
  /// sent).
  case disabled
  case auto
  case required
  case function(name: String)
  /// `{"type":"allowed_tools","mode":…,"tools":[…]}`: only these tools may be
  /// called, while the request's `tools` list (and its prompt-cache prefix)
  /// stays the same.
  case allowedTools(mode: AllowedToolsMode, tools: [AllowedTool])

  /// Whether the model may (`auto`) or must (`required`) call one of the
  /// allowed tools.
  public enum AllowedToolsMode: String, Sendable, Hashable, Codable {
    case auto
    case required
  }

  /// One entry of an `allowed_tools` list.
  public enum AllowedTool: Sendable, Hashable, Codable {
    case function(name: String)
    case webSearch

    private enum CodingKeys: String, CodingKey { case type, name }

    public init(from decoder: Decoder) throws {
      let c = try decoder.container(keyedBy: CodingKeys.self)
      switch try c.decode(String.self, forKey: .type) {
      case "function":
        self = .function(name: try c.decode(String.self, forKey: .name))
      case "web_search":
        self = .webSearch
      default:
        throw DecodingError.dataCorruptedError(
          forKey: .type, in: c, debugDescription: "Unsupported allowed tool"
        )
      }
    }

    public func encode(to encoder: Encoder) throws {
      var c = encoder.container(keyedBy: CodingKeys.self)
      switch self {
      case .function(let name):
        try c.encode("function", forKey: .type)
        try c.encode(name, forKey: .name)
      case .webSearch:
        try c.encode("web_search", forKey: .type)
      }
    }
  }

  public init(from decoder: Decoder) throws {
    if let s = try? decoder.singleValueContainer().decode(String.self) {
      switch s {
      case "none": self = .disabled
      case "auto": self = .auto
      case "required": self = .required
      default:
        throw DecodingError.dataCorrupted(
          .init(codingPath: decoder.codingPath, debugDescription: "Unknown tool_choice '\(s)'")
        )
      }
      return
    }
    let c = try decoder.container(keyedBy: CodingKeys.self)
    let type = try c.decode(String.self, forKey: .type)
    switch type {
    case "function":
      self = .function(name: try c.decode(String.self, forKey: .name))
    case "allowed_tools":
      self = .allowedTools(
        mode: try c.decode(AllowedToolsMode.self, forKey: .mode),
        tools: try c.decode([AllowedTool].self, forKey: .tools)
      )
    default:
      throw DecodingError.dataCorruptedError(
        forKey: .type, in: c, debugDescription: "Expected function or allowed_tools tool_choice"
      )
    }
  }

  public func encode(to encoder: Encoder) throws {
    switch self {
    case .disabled:
      var c = encoder.singleValueContainer()
      try c.encode("none")
    case .auto:
      var c = encoder.singleValueContainer()
      try c.encode("auto")
    case .required:
      var c = encoder.singleValueContainer()
      try c.encode("required")
    case .function(let name):
      var c = encoder.container(keyedBy: CodingKeys.self)
      try c.encode("function", forKey: .type)
      try c.encode(name, forKey: .name)
    case .allowedTools(let mode, let tools):
      var c = encoder.container(keyedBy: CodingKeys.self)
      try c.encode("allowed_tools", forKey: .type)
      try c.encode(mode, forKey: .mode)
      try c.encode(tools, forKey: .tools)
    }
  }

  private enum CodingKeys: String, CodingKey { case type, name, mode, tools }
}

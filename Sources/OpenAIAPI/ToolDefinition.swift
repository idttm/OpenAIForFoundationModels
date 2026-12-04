import Foundation

/// A function tool for the OpenAI Responses API, strict unless `strict` is
/// `false`.
package struct ToolDefinition: Sendable, Hashable, Codable {
  package var type: String
  package var name: String
  package var description: String?
  package var parameters: JSONValue
  package var strict: Bool

  package init(
    name: String,
    description: String?,
    parameters: JSONValue,
    strict: Bool = true
  ) {
    self.type = "function"
    self.name = name
    self.description = description
    self.parameters = parameters
    self.strict = strict
  }
}

package enum ToolChoice: Sendable, Hashable, Codable {
  case none
  case auto
  case required
  case function(name: String)
  /// `{"type":"allowed_tools","mode":…,"tools":[…]}`: only these tools may be
  /// called, while the request's `tools` list (and its prompt-cache prefix)
  /// stays the same.
  case allowedTools(mode: AllowedToolsMode, tools: [AllowedTool])

  /// Whether the model may (`auto`) or must (`required`) call one of the
  /// allowed tools.
  package enum AllowedToolsMode: String, Sendable, Hashable, Codable {
    case auto
    case required
  }

  /// One entry of an `allowed_tools` list.
  package enum AllowedTool: Sendable, Hashable, Codable {
    case function(name: String)
    case webSearch

    private enum CodingKeys: String, CodingKey { case type, name }

    package init(from decoder: Decoder) throws {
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

    package func encode(to encoder: Encoder) throws {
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

  package init(from decoder: Decoder) throws {
    if let s = try? decoder.singleValueContainer().decode(String.self) {
      switch s {
      case "none": self = .none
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

  package func encode(to encoder: Encoder) throws {
    switch self {
    case .none:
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

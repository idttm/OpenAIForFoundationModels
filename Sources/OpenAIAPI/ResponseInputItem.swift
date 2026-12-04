import Foundation

/// One item in the OpenAI Responses API `input` array.
public enum OpenAIResponseInputItem: Sendable, Hashable, Codable {
  /// A `system`, `developer`, `user` or `assistant` message.
  case message(role: OpenAIMessageRole, content: OpenAIInputContent)
  /// A function call the model made, sent back before its output.
  case functionCall(id: String?, callID: String, name: String, arguments: String)
  /// The host's result for the call with `callID`.
  case functionCallOutput(callID: String, output: String)
  /// A reasoning item the model returned, sent back so a tool loop keeps its
  /// reasoning (`encrypted_content` is what a stateless request needs).
  case reasoning(id: String, encryptedContent: String?, summary: [String])
  /// An assistant message sent back in its output form, with its `msg_…`
  /// id: `{"type":"message","role":"assistant","id":…,"status":"completed",
  /// "content":[{"type":"output_text","text":…,"annotations":[]}]}`.
  case outputMessage(id: String, text: String)

  public static func system(_ text: String) -> Self {
    .message(role: .system, content: .text(text))
  }

  public static func developer(_ text: String) -> Self {
    .message(role: .developer, content: .text(text))
  }

  public static func user(_ text: String) -> Self {
    .message(role: .user, content: .text(text))
  }

  public static func assistant(_ text: String) -> Self {
    .message(role: .assistant, content: .text(text))
  }

  public var messageRole: OpenAIMessageRole? {
    guard case .message(let role, _) = self else { return nil }
    return role
  }

  public var messageContent: OpenAIInputContent? {
    guard case .message(_, let content) = self else { return nil }
    return content
  }

  private enum CodingKeys: String, CodingKey {
    case type, role, content, id, name, arguments, output, summary, status
    case callID = "call_id"
    case encryptedContent = "encrypted_content"
  }

  private struct OutputText: Codable {
    var type: String
    var text: String
    var annotations: [JSONValue]?
  }

  private struct SummaryText: Codable {
    var type: String
    var text: String
  }

  public init(from decoder: Decoder) throws {
    let c = try decoder.container(keyedBy: CodingKeys.self)
    let type = try c.decodeIfPresent(String.self, forKey: .type) ?? "message"
    switch type {
    case "message":
      if let id = try c.decodeIfPresent(String.self, forKey: .id),
        let parts = try? c.decode([OutputText].self, forKey: .content)
      {
        self = .outputMessage(id: id, text: parts.map(\.text).joined())
      } else {
        self = .message(
          role: try c.decode(OpenAIMessageRole.self, forKey: .role),
          content: try c.decode(OpenAIInputContent.self, forKey: .content)
        )
      }
    case "function_call":
      self = .functionCall(
        id: try c.decodeIfPresent(String.self, forKey: .id),
        callID: try c.decode(String.self, forKey: .callID),
        name: try c.decode(String.self, forKey: .name),
        arguments: try c.decode(String.self, forKey: .arguments)
      )
    case "function_call_output":
      self = .functionCallOutput(
        callID: try c.decode(String.self, forKey: .callID),
        output: try c.decode(String.self, forKey: .output)
      )
    case "reasoning":
      self = .reasoning(
        id: try c.decode(String.self, forKey: .id),
        encryptedContent: try c.decodeIfPresent(String.self, forKey: .encryptedContent),
        summary: (try c.decodeIfPresent([SummaryText].self, forKey: .summary) ?? []).map(\.text)
      )
    default:
      throw DecodingError.dataCorruptedError(
        forKey: .type,
        in: c,
        debugDescription: "Unsupported Responses input item '\(type)'"
      )
    }
  }

  public func encode(to encoder: Encoder) throws {
    var c = encoder.container(keyedBy: CodingKeys.self)
    switch self {
    case .message(let role, let content):
      try c.encode("message", forKey: .type)
      try c.encode(role, forKey: .role)
      try c.encode(content, forKey: .content)
    case .functionCall(let id, let callID, let name, let arguments):
      try c.encode("function_call", forKey: .type)
      try c.encodeIfPresent(id, forKey: .id)
      try c.encode(callID, forKey: .callID)
      try c.encode(name, forKey: .name)
      try c.encode(arguments, forKey: .arguments)
    case .functionCallOutput(let callID, let output):
      try c.encode("function_call_output", forKey: .type)
      try c.encode(callID, forKey: .callID)
      try c.encode(output, forKey: .output)
    case .outputMessage(let id, let text):
      try c.encode("message", forKey: .type)
      try c.encode(OpenAIMessageRole.assistant, forKey: .role)
      try c.encode(id, forKey: .id)
      try c.encode("completed", forKey: .status)
      try c.encode([OutputText(type: "output_text", text: text, annotations: [])], forKey: .content)
    case .reasoning(let id, let encryptedContent, let summary):
      try c.encode("reasoning", forKey: .type)
      try c.encode(id, forKey: .id)
      try c.encodeIfPresent(encryptedContent, forKey: .encryptedContent)
      // `summary` is required on a reasoning input item, even when empty.
      try c.encode(
        summary.map { SummaryText(type: "summary_text", text: $0) },
        forKey: .summary
      )
    }
  }
}

/// The author of an input message.
public enum OpenAIMessageRole: String, Sendable, Hashable, Codable {
  case system
  case developer
  case user
  case assistant
}

/// A message's content: plain text, or typed parts.
public enum OpenAIInputContent: Sendable, Hashable, Codable {
  case text(String)
  case parts([OpenAIInputContentPart])

  public init(from decoder: Decoder) throws {
    let c = try decoder.singleValueContainer()
    if let text = try? c.decode(String.self) {
      self = .text(text)
    } else {
      self = .parts(try c.decode([OpenAIInputContentPart].self))
    }
  }

  public func encode(to encoder: Encoder) throws {
    var c = encoder.singleValueContainer()
    switch self {
    case .text(let text):
      try c.encode(text)
    case .parts(let parts):
      try c.encode(parts)
    }
  }

  public var textValue: String {
    switch self {
    case .text(let text):
      return text
    case .parts(let parts):
      return parts.compactMap(\.textValue).joined()
    }
  }
}

/// One part of a message's content.
public enum OpenAIInputContentPart: Sendable, Hashable, Codable {
  /// `input_text`.
  case text(String)
  /// `input_image` by URL (an `https:` or `data:` URL), with an optional
  /// `detail` (`"low"`, `"high"`, `"auto"`).
  case imageURL(String, detail: String?)
  /// `input_file`: a file uploaded to OpenAI, or the file's bytes inline.
  case file(OpenAIInputFile)

  public var textValue: String? {
    guard case .text(let text) = self else { return nil }
    return text
  }

  private enum CodingKeys: String, CodingKey {
    case type, text, detail, filename
    case imageURL = "image_url"
    case fileID = "file_id"
    case fileData = "file_data"
  }

  public init(from decoder: Decoder) throws {
    let c = try decoder.container(keyedBy: CodingKeys.self)
    switch try c.decode(String.self, forKey: .type) {
    case "input_text":
      self = .text(try c.decode(String.self, forKey: .text))
    case "input_image":
      self = .imageURL(
        try c.decode(String.self, forKey: .imageURL),
        detail: try c.decodeIfPresent(String.self, forKey: .detail)
      )
    case "input_file":
      if let id = try c.decodeIfPresent(String.self, forKey: .fileID) {
        self = .file(.id(id))
      } else {
        self = .file(
          .data(
            try c.decode(String.self, forKey: .fileData),
            filename: try c.decode(String.self, forKey: .filename)
          )
        )
      }
    default:
      throw DecodingError.dataCorruptedError(
        forKey: .type,
        in: c,
        debugDescription: "Unsupported Responses content part"
      )
    }
  }

  public func encode(to encoder: Encoder) throws {
    var c = encoder.container(keyedBy: CodingKeys.self)
    switch self {
    case .text(let text):
      try c.encode("input_text", forKey: .type)
      try c.encode(text, forKey: .text)
    case .imageURL(let url, let detail):
      try c.encode("input_image", forKey: .type)
      try c.encode(url, forKey: .imageURL)
      try c.encodeIfPresent(detail, forKey: .detail)
    case .file(.id(let id)):
      try c.encode("input_file", forKey: .type)
      try c.encode(id, forKey: .fileID)
    case .file(.data(let data, let filename)):
      try c.encode("input_file", forKey: .type)
      try c.encode(filename, forKey: .filename)
      try c.encode(data, forKey: .fileData)
    }
  }
}

/// The file of an `input_file` content part.
public enum OpenAIInputFile: Sendable, Hashable {
  /// `{"type":"input_file","file_id":…}`: a file uploaded to OpenAI's Files
  /// API.
  case id(String)
  /// `{"type":"input_file","filename":…,"file_data":…}`: the file inline.
  /// `data` is a `data:` URL (`"data:application/pdf;base64,…"`).
  case data(String, filename: String)

  /// The file inline, as a base64 `data:` URL of `mimeType`.
  public static func inline(
    _ bytes: Data,
    filename: String,
    mimeType: String
  ) -> OpenAIInputFile {
    .data("data:\(mimeType);base64,\(bytes.base64EncodedString())", filename: filename)
  }
}

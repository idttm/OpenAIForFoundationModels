import Foundation

/// Normalized semantic event emitted by an OpenAI Responses API SSE stream
/// (``OpenAIClient/stream(_:headers:)``).
public enum OpenAIResponseStreamEvent: Sendable, Hashable {
  /// `response.created` / `response.in_progress`.
  case created(OpenAIResponseSummary)
  case outputTextDelta(String)
  case reasoningDelta(String)
  case outputItemAdded(index: Int, item: OpenAIResponseOutputItem)
  /// `response.output_item.done`: the finished item. A reasoning item's
  /// `encrypted_content` and summary arrive here.
  case outputItemDone(index: Int, item: OpenAIResponseOutputItem)
  case functionCallArgumentsDelta(itemID: String?, outputIndex: Int, delta: String)
  case functionCallArgumentsDone(itemID: String?, outputIndex: Int, arguments: String)
  /// `response.completed`: the whole response, with its output and usage.
  case completed(OpenAIResponseSummary)
  /// An error event, `response.failed`, `response.incomplete`, or a refusal.
  /// ``OpenAIClient/stream(_:headers:)`` yields it and then throws it.
  case failed(OpenAIAPIError)
  /// An event this package does not model (its `type`).
  case ignored(type: String)
}

/// The `response` object of a stream event. In `response.completed` it is
/// the whole response; in `response.created` its `output` is still empty.
public struct OpenAIResponseSummary: Sendable, Hashable, Decodable {
  public var id: String?
  /// The model OpenAI served the request with (a dated snapshot id).
  public var model: String?
  public var status: String?
  public var usage: OpenAIResponseUsage?
  public var error: OpenAIResponseErrorPayload?
  public var output: [OpenAIResponseOutputItem]?
  public var incompleteDetails: OpenAIResponseIncompleteDetails?

  private enum CodingKeys: String, CodingKey {
    case id, model, status, usage, error, output
    case incompleteDetails = "incomplete_details"
  }

  public var refusalMessage: String? {
    let refusal = output?.flatMap { $0.content ?? [] }.first { $0.type == "refusal" }
    guard let refusal else { return nil }
    return refusal.refusal ?? ""
  }
}

/// Why a response is `incomplete` (`"max_output_tokens"`, `"content_filter"`).
public struct OpenAIResponseIncompleteDetails: Sendable, Hashable, Decodable {
  public var reason: String?
}

/// One item of a response's `output`: a `message`, a `function_call`, a
/// `reasoning` item, or a hosted tool's item such as `web_search_call`.
public struct OpenAIResponseOutputItem: Sendable, Hashable, Decodable {
  public var id: String?
  /// `"message"`, `"function_call"`, `"reasoning"`, `"web_search_call"`, …
  public var type: String
  /// Function calls: the id the output must name.
  public var callID: String?
  /// Function calls: the function's name.
  public var name: String?
  /// Function calls: the arguments as JSON text (arguments that arrive as a
  /// JSON object are turned into its text, with sorted keys and each number
  /// exactly as received). `nil` when the item has none, they are `null`, or
  /// a number in them cannot be copied exactly (see
  /// ``OpenAIResponse/unfinishedFunctionCalls``).
  public var arguments: String?
  /// Messages: the content parts (`output_text` with its annotations,
  /// `refusal`).
  public var content: [OpenAIResponseContent]?
  /// Reasoning items: the opaque state to send back when `store` is false.
  public var encryptedContent: String?
  /// Reasoning items: the summary parts (`summary_text`).
  public var summary: [OpenAIResponseSummaryPart]?
  /// The item's `status` (`"completed"`, `"in_progress"`, …), when sent.
  public var status: String?
  /// `web_search_call` items: what the search did.
  public var action: OpenAIWebSearchAction?

  public init(
    id: String? = nil,
    type: String,
    callID: String? = nil,
    name: String? = nil,
    arguments: String? = nil,
    content: [OpenAIResponseContent]? = nil,
    encryptedContent: String? = nil,
    summary: [OpenAIResponseSummaryPart]? = nil,
    status: String? = nil,
    action: OpenAIWebSearchAction? = nil
  ) {
    self.id = id
    self.type = type
    self.callID = callID
    self.name = name
    self.arguments = arguments
    self.content = content
    self.encryptedContent = encryptedContent
    self.summary = summary
    self.status = status
    self.action = action
  }

  private enum CodingKeys: String, CodingKey {
    case id, type, name, arguments, content, summary, status, action
    case callID = "call_id"
    case encryptedContent = "encrypted_content"
  }

  public init(from decoder: Decoder) throws {
    let c = try decoder.container(keyedBy: CodingKeys.self)
    id = try c.decodeIfPresent(String.self, forKey: .id)
    type = try c.decode(String.self, forKey: .type)
    callID = try c.decodeIfPresent(String.self, forKey: .callID)
    name = try c.decodeIfPresent(String.self, forKey: .name)
    // Usually JSON text; arguments sent as a JSON value (an object) are kept
    // as their JSON text with sorted keys and every number as received, so
    // the rest of the response still decodes. Absent or `null` stays `nil`.
    if let text = try? c.decodeIfPresent(String.self, forKey: .arguments) {
      arguments = text
    } else {
      arguments = ExactArguments.text(in: c, forKey: .arguments, decoder: decoder)
    }
    // Content and summary shapes vary by item type; an unexpected shape must
    // not make the whole event undecodable.
    content = try? c.decodeIfPresent([OpenAIResponseContent].self, forKey: .content)
    encryptedContent = try? c.decodeIfPresent(String.self, forKey: .encryptedContent)
    summary = try? c.decodeIfPresent([OpenAIResponseSummaryPart].self, forKey: .summary)
    status = try? c.decodeIfPresent(String.self, forKey: .status)
    action = try? c.decodeIfPresent(OpenAIWebSearchAction.self, forKey: .action)
  }

  /// The text of a `message` item's `output_text` parts.
  public var outputText: String {
    guard type == "message" else { return "" }
    return (content ?? [])
      .filter { $0.type == "output_text" }
      .compactMap(\.text)
      .joined()
  }
}

/// One part of a reasoning item's summary.
public struct OpenAIResponseSummaryPart: Sendable, Hashable, Decodable {
  public var type: String?
  public var text: String?

  public init(type: String? = "summary_text", text: String?) {
    self.type = type
    self.text = text
  }
}

/// One content part of an output `message`.
public struct OpenAIResponseContent: Sendable, Hashable, Decodable {
  /// `"output_text"` or `"refusal"`.
  public var type: String
  public var text: String?
  public var refusal: String?
  /// `output_text` parts: what OpenAI attached to the text, such as the
  /// `url_citation`s of a web search.
  public var annotations: [OpenAIResponseAnnotation]?

  public init(
    type: String,
    text: String? = nil,
    refusal: String? = nil,
    annotations: [OpenAIResponseAnnotation]? = nil
  ) {
    self.type = type
    self.text = text
    self.refusal = refusal
    self.annotations = annotations
  }

  private enum CodingKeys: String, CodingKey {
    case type, text, refusal, annotations
  }

  public init(from decoder: Decoder) throws {
    let c = try decoder.container(keyedBy: CodingKeys.self)
    type = try c.decode(String.self, forKey: .type)
    text = try c.decodeIfPresent(String.self, forKey: .text)
    refusal = try c.decodeIfPresent(String.self, forKey: .refusal)
    // An annotation kind this package does not model must not make the
    // message undecodable: each is decoded on its own.
    annotations =
      (try? c.decodeIfPresent([Lenient<OpenAIResponseAnnotation>].self, forKey: .annotations))?
      .compactMap(\.value)
  }
}

/// A response's `usage`.
public struct OpenAIResponseUsage: Sendable, Hashable, Codable {
  public var inputTokens: Int?
  public var outputTokens: Int?
  public var totalTokens: Int?
  public var inputTokensDetails: InputTokenDetails?
  public var outputTokensDetails: OutputTokenDetails?

  private enum CodingKeys: String, CodingKey {
    case inputTokens = "input_tokens"
    case outputTokens = "output_tokens"
    case totalTokens = "total_tokens"
    case inputTokensDetails = "input_tokens_details"
    case outputTokensDetails = "output_tokens_details"
  }

  public struct InputTokenDetails: Sendable, Hashable, Codable {
    public var cachedTokens: Int?
    private enum CodingKeys: String, CodingKey {
      case cachedTokens = "cached_tokens"
    }
  }

  public struct OutputTokenDetails: Sendable, Hashable, Codable {
    public var reasoningTokens: Int?
    private enum CodingKeys: String, CodingKey {
      case reasoningTokens = "reasoning_tokens"
    }
  }
}

/// The `error` object of a failed response or an `error` stream event.
public struct OpenAIResponseErrorPayload: Sendable, Hashable, Decodable {
  public var type: String?
  public var code: String?
  public var message: String
  public var param: String?

  public init(type: String? = nil, code: String? = nil, message: String, param: String? = nil) {
    self.type = type
    self.code = code
    self.message = message
    self.param = param
  }

  private enum CodingKeys: String, CodingKey {
    case type, code, message, param
  }

  public init(from decoder: Decoder) throws {
    let c = try decoder.container(keyedBy: CodingKeys.self)
    message = try c.decode(String.self, forKey: .message)
    type = try? c.decodeIfPresent(String.self, forKey: .type)
    if let text = try? c.decodeIfPresent(String.self, forKey: .code) {
      code = text
    } else if let number = try? c.decodeIfPresent(Int.self, forKey: .code) {
      code = String(number)
    } else {
      code = nil
    }
    param = try? c.decodeIfPresent(String.self, forKey: .param)
  }
}

/// Full non-streaming Responses API object, as
/// ``OpenAIClient/send(_:headers:)`` and
/// ``OpenAIClient/decodeResponse(_:from:)`` return it.
public struct OpenAIResponse: Sendable, Hashable, Decodable {
  public var id: String?
  /// The model OpenAI served the request with (a dated snapshot id).
  public var model: String?
  /// `"completed"`, `"incomplete"`, `"failed"`, …
  public var status: String?
  public var output: [OpenAIResponseOutputItem]
  public var usage: OpenAIResponseUsage?
  public var error: OpenAIResponseErrorPayload?
  /// Why the response is `incomplete`, when it is.
  public var incompleteDetails: OpenAIResponseIncompleteDetails?

  private enum CodingKeys: String, CodingKey {
    case id, model, status, output, usage, error
    case incompleteDetails = "incomplete_details"
  }

  /// The text of every `message` item (reasoning text is never included).
  public var outputText: String {
    output.map(\.outputText).joined()
  }
}

// MARK: - Wire decoding

extension ResponseStreamEvent: Decodable {
  private enum CodingKeys: String, CodingKey {
    case type, delta, item, response, error, arguments, refusal
    case itemID = "item_id"
    case outputIndex = "output_index"
    case responseID = "response_id"
  }

  public init(from decoder: Decoder) throws {
    let c = try decoder.container(keyedBy: CodingKeys.self)
    let type = try c.decode(String.self, forKey: .type)

    switch type {
    case "response.created", "response.in_progress":
      self = .created(try c.decode(ResponseSummary.self, forKey: .response))

    case "response.output_text.delta":
      self = .outputTextDelta(try c.decode(String.self, forKey: .delta))

    case "response.reasoning_summary_text.delta", "response.reasoning_text.delta":
      self = .reasoningDelta(try c.decode(String.self, forKey: .delta))

    case "response.output_item.added":
      self = .outputItemAdded(
        index: try c.decodeIfPresent(Int.self, forKey: .outputIndex) ?? 0,
        item: try c.decode(ResponseOutputItem.self, forKey: .item)
      )

    case "response.output_item.done":
      self = .outputItemDone(
        index: try c.decodeIfPresent(Int.self, forKey: .outputIndex) ?? 0,
        item: try c.decode(ResponseOutputItem.self, forKey: .item)
      )

    case "response.function_call_arguments.delta":
      self = .functionCallArgumentsDelta(
        itemID: try c.decodeIfPresent(String.self, forKey: .itemID),
        outputIndex: try c.decodeIfPresent(Int.self, forKey: .outputIndex) ?? 0,
        delta: try c.decode(String.self, forKey: .delta)
      )

    case "response.function_call_arguments.done":
      self = .functionCallArgumentsDone(
        itemID: try c.decodeIfPresent(String.self, forKey: .itemID),
        outputIndex: try c.decodeIfPresent(Int.self, forKey: .outputIndex) ?? 0,
        arguments: try c.decode(String.self, forKey: .arguments)
      )

    case "response.refusal.delta":
      // A refusal is only actionable once the terminal refusal or completed
      // response carries the full message. Keep partial deltas out of the
      // public text channel.
      self = .ignored(type: type)

    case "response.refusal.done":
      // Marked so the parser can wait for `response.completed`, which repeats
      // the refusal with the response's usage.
      var error = APIError(
        refusal: try c.decode(String.self, forKey: .refusal),
        responseID: try c.decodeIfPresent(String.self, forKey: .responseID)
      )
      error.metadata = (error.metadata ?? [:]).merging(
        [APIError.eventMetadataKey: type],
        uniquingKeysWith: { _, new in new }
      )
      self = .failed(error)

    case "response.completed":
      let response = try c.decode(ResponseSummary.self, forKey: .response)
      if let refusal = response.refusalMessage {
        var error = APIError(refusal: refusal, responseID: response.id)
        error.usage = response.usage
        self = .failed(error)
      } else {
        self = .completed(response)
      }

    case "response.failed", "response.incomplete":
      let response = try c.decode(ResponseSummary.self, forKey: .response)
      var error =
        type == "response.incomplete"
        ? APIError(incompleteReason: response.incompleteDetails?.reason, responseID: response.id)
        : APIError(responseError: response.error, responseID: response.id)
      error.usage = response.usage
      self = .failed(error)

    case "error":
      // Responses SSE errors are flat; retain relay compatibility with envelopes.
      let error =
        try c.decodeIfPresent(ResponseErrorPayload.self, forKey: .error)
        ?? ResponseErrorPayload(from: decoder)
      self = .failed(APIError(responseError: error, responseID: nil))

    default:
      self = .ignored(type: type)
    }
  }
}

extension APIError {
  /// `metadata` key naming the stream event an error came from, when the
  /// parser treats it specially (`response.refusal.done`).
  package static let eventMetadataKey = "event"

  /// A refusal from `response.refusal.done`, before `response.completed`.
  package var isEarlyRefusal: Bool {
    kind == .refusal && metadata?[Self.eventMetadataKey] == "response.refusal.done"
  }

  fileprivate init(responseError: ResponseErrorPayload?, responseID: String?) {
    let message = responseError?.message ?? "OpenAI response failed."
    self.init(
      kind: Self.classify(
        statusCode: 0,
        message: message,
        type: responseError?.type,
        code: responseError?.code
      ),
      message: message,
      statusCode: nil,
      metadata: responseID.map { ["response_id": $0] },
      code: responseError?.code,
      type: responseError?.type,
      param: responseError?.param
    )
  }

  fileprivate init(refusal: String, responseID: String?) {
    self.init(
      kind: .refusal,
      message: refusal,
      statusCode: nil,
      metadata: responseID.map { ["response_id": $0] }
    )
  }

  fileprivate init(incompleteReason: String?, responseID: String?) {
    var metadata = responseID.map { ["response_id": $0] } ?? [:]
    if let incompleteReason, !incompleteReason.isEmpty {
      metadata["incomplete_reason"] = incompleteReason
    }
    // A response stopped by the content filter is a guardrail outcome, not a
    // truncated answer.
    let filtered = incompleteReason == "content_filter"
    self.init(
      kind: filtered ? .contentFilter : .incomplete,
      message: incompleteReason.map { "OpenAI response incomplete: \($0)" }
        ?? "OpenAI response incomplete.",
      statusCode: nil,
      metadata: metadata.isEmpty ? nil : metadata,
      code: filtered ? "content_filter" : nil
    )
  }
}

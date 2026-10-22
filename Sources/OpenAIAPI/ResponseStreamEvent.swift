import Foundation

/// Normalized semantic event emitted by an OpenAI Responses API SSE stream.
package enum ResponseStreamEvent: Sendable, Hashable {
  case created(ResponseSummary)
  case outputTextDelta(String)
  case reasoningDelta(String)
  case outputItemAdded(index: Int, item: ResponseOutputItem)
  /// `response.output_item.done`: the finished item. A reasoning item's
  /// `encrypted_content` and summary arrive here.
  case outputItemDone(index: Int, item: ResponseOutputItem)
  case functionCallArgumentsDelta(itemID: String?, outputIndex: Int, delta: String)
  case functionCallArgumentsDone(itemID: String?, outputIndex: Int, arguments: String)
  case completed(ResponseSummary)
  case failed(APIError)
  case ignored(type: String)
}

package struct ResponseSummary: Sendable, Hashable, Decodable {
  package var id: String?
  package var model: String?
  package var status: String?
  package var usage: ResponseUsage?
  package var error: ResponseErrorPayload?
  package var output: [ResponseOutputItem]?
  package var incompleteDetails: ResponseIncompleteDetails?

  private enum CodingKeys: String, CodingKey {
    case id, model, status, usage, error, output
    case incompleteDetails = "incomplete_details"
  }

  package var refusalMessage: String? {
    let refusal = output?.flatMap { $0.content ?? [] }.first { $0.type == "refusal" }
    guard let refusal else { return nil }
    return refusal.refusal ?? ""
  }
}

package struct ResponseIncompleteDetails: Sendable, Hashable, Decodable {
  package var reason: String?
}

package struct ResponseOutputItem: Sendable, Hashable, Decodable {
  package var id: String?
  package var type: String
  package var callID: String?
  package var name: String?
  package var arguments: String?
  package var content: [ResponseContent]?
  /// Reasoning items: the opaque state to send back when `store` is false.
  package var encryptedContent: String?
  /// Reasoning items: the summary parts (`summary_text`).
  package var summary: [ResponseSummaryPart]?

  package init(
    id: String? = nil,
    type: String,
    callID: String? = nil,
    name: String? = nil,
    arguments: String? = nil,
    content: [ResponseContent]? = nil,
    encryptedContent: String? = nil,
    summary: [ResponseSummaryPart]? = nil
  ) {
    self.id = id
    self.type = type
    self.callID = callID
    self.name = name
    self.arguments = arguments
    self.content = content
    self.encryptedContent = encryptedContent
    self.summary = summary
  }

  private enum CodingKeys: String, CodingKey {
    case id, type, name, arguments, content, summary
    case callID = "call_id"
    case encryptedContent = "encrypted_content"
  }

  package init(from decoder: Decoder) throws {
    let c = try decoder.container(keyedBy: CodingKeys.self)
    id = try c.decodeIfPresent(String.self, forKey: .id)
    type = try c.decode(String.self, forKey: .type)
    callID = try c.decodeIfPresent(String.self, forKey: .callID)
    name = try c.decodeIfPresent(String.self, forKey: .name)
    arguments = try c.decodeIfPresent(String.self, forKey: .arguments)
    // Content and summary shapes vary by item type; an unexpected shape must
    // not make the whole event undecodable.
    content = try? c.decodeIfPresent([ResponseContent].self, forKey: .content)
    encryptedContent = try? c.decodeIfPresent(String.self, forKey: .encryptedContent)
    summary = try? c.decodeIfPresent([ResponseSummaryPart].self, forKey: .summary)
  }

  /// The text of a `message` item's `output_text` parts.
  package var outputText: String {
    guard type == "message" else { return "" }
    return (content ?? [])
      .filter { $0.type == "output_text" }
      .compactMap(\.text)
      .joined()
  }
}

/// One part of a reasoning item's summary.
package struct ResponseSummaryPart: Sendable, Hashable, Decodable {
  package var type: String?
  package var text: String?

  package init(type: String? = "summary_text", text: String?) {
    self.type = type
    self.text = text
  }
}

package struct ResponseContent: Sendable, Hashable, Decodable {
  package var type: String
  package var text: String?
  package var refusal: String?
}

package struct ResponseUsage: Sendable, Hashable, Codable {
  package var inputTokens: Int?
  package var outputTokens: Int?
  package var totalTokens: Int?
  package var inputTokensDetails: InputTokenDetails?
  package var outputTokensDetails: OutputTokenDetails?

  private enum CodingKeys: String, CodingKey {
    case inputTokens = "input_tokens"
    case outputTokens = "output_tokens"
    case totalTokens = "total_tokens"
    case inputTokensDetails = "input_tokens_details"
    case outputTokensDetails = "output_tokens_details"
  }

  package struct InputTokenDetails: Sendable, Hashable, Codable {
    package var cachedTokens: Int?
    private enum CodingKeys: String, CodingKey {
      case cachedTokens = "cached_tokens"
    }
  }

  package struct OutputTokenDetails: Sendable, Hashable, Codable {
    package var reasoningTokens: Int?
    private enum CodingKeys: String, CodingKey {
      case reasoningTokens = "reasoning_tokens"
    }
  }
}

package struct ResponseErrorPayload: Sendable, Hashable, Decodable {
  package var type: String?
  package var code: String?
  package var message: String
  package var param: String?

  package init(type: String? = nil, code: String? = nil, message: String, param: String? = nil) {
    self.type = type
    self.code = code
    self.message = message
    self.param = param
  }

  private enum CodingKeys: String, CodingKey {
    case type, code, message, param
  }

  package init(from decoder: Decoder) throws {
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

/// Full non-streaming Responses API object.
package struct ResponseObject: Sendable, Hashable, Decodable {
  package var id: String?
  package var model: String?
  package var status: String?
  package var output: [ResponseOutputItem]
  package var usage: ResponseUsage?
  package var error: ResponseErrorPayload?

  /// The text of every `message` item (reasoning text is never included).
  package var outputText: String {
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

  package init(from decoder: Decoder) throws {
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

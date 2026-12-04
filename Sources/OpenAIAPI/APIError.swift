import Foundation

/// An OpenAI failure as ``OpenAIClient`` reports it: an HTTP error (its
/// body's `error` envelope, `x-request-id` and rate-limit headers), an error
/// inside a stream, or a refused, failed or incomplete response.
///
/// ``OpenAIClient/decodeResponse(_:from:)`` throws the same value for a reply
/// the host fetched itself.
public struct OpenAIAPIError: Error, Sendable, Hashable, Codable {
  public enum Kind: String, Sendable, Hashable, Codable {
    case invalidRequest = "invalid_request_error"
    case authentication = "authentication_error"
    case permission = "permission_error"
    case notFound = "not_found_error"
    case rateLimit = "rate_limit_error"
    case insufficientCredits = "insufficient_quota"
    case paymentRequired = "payment_required"
    case contextLength = "context_length_exceeded"
    case refusal
    case incomplete
    /// The response was stopped or rejected by OpenAI's content filter.
    case contentFilter = "content_filter"
    /// HTTP 408 / 504, or a timeout reported in the stream.
    case timeout
    case api = "api_error"
    case server = "server_error"
    case other
  }

  public var kind: Kind
  public var message: String
  public var statusCode: Int?
  /// String details: `response_id`, `incomplete_reason`, and the error
  /// envelope's own `metadata` object when present.
  public var metadata: [String: String]?
  /// OpenAI's `error.code` (`"rate_limit_exceeded"`, `"unsupported_value"`, …).
  public var code: String?
  /// OpenAI's `error.type` (`"invalid_request_error"`, …).
  public var type: String?
  /// OpenAI's `error.param` (`"reasoning.effort"`, …).
  public var param: String?
  /// The `x-request-id` response header.
  public var requestID: String?
  /// `retry-after-ms` / `retry-after` in seconds, when numeric.
  public var retryAfterSeconds: Double?
  /// When the limit resets: from `retry-after(-ms)` or `x-ratelimit-reset-*`.
  public var resetDate: Date?
  /// Tokens the failed response still used (`response.incomplete`, a
  /// refusal in `response.completed`, `response.failed`).
  public var usage: OpenAIResponseUsage?
  /// The host's price for ``usage``. Set only by the Foundation Models bridge
  /// (from its pricing hook); `nil` from ``OpenAIClient``.
  public var cost: Double?
  /// HTTP attempts ``OpenAIClient`` made before this error surfaced, when
  /// its ``OpenAIClient/Configuration/retryPolicy`` allows retries; `nil`
  /// otherwise.
  public var attempts: Int?

  public init(
    kind: Kind,
    message: String,
    statusCode: Int? = nil,
    metadata: [String: String]? = nil,
    code: String? = nil,
    type: String? = nil,
    param: String? = nil
  ) {
    self.kind = kind
    self.message = message
    self.statusCode = statusCode
    self.metadata = metadata
    self.code = code
    self.type = type
    self.param = param
  }

  package init(statusCode: Int, body: Data) {
    self.statusCode = statusCode
    if let envelope = try? JSONDecoder().decode(OpenAIErrorEnvelope.self, from: body) {
      self.message = envelope.error.message
      self.metadata = envelope.error.metadata?.stringMap
      self.code = envelope.error.code
      self.type = envelope.error.type
      self.param = envelope.error.param
      self.kind = Self.classify(
        statusCode: statusCode,
        message: envelope.error.message,
        type: envelope.error.type,
        code: envelope.error.code
      )
    } else if let text = String(data: body, encoding: .utf8), !text.isEmpty {
      self.message = text
      self.kind = Self.classify(statusCode: statusCode, message: text, type: nil, code: nil)
      self.metadata = nil
    } else {
      self.message = "HTTP \(statusCode)"
      self.kind = Self.classify(statusCode: statusCode, message: "", type: nil, code: nil)
      self.metadata = nil
    }
  }

  /// Codes and types that name a billing or quota failure. OpenAI sends
  /// `insufficient_quota` with HTTP 429, so it must win over the status.
  private static let quotaCodes: Set<String> = [
    "insufficient_quota", "billing_hard_limit_reached", "billing_not_active",
  ]

  /// Classifies by OpenAI's `code`, then the HTTP status, then `type`.
  /// Message text is only read for the context-window phrases OpenAI uses;
  /// words such as "api key" or "quota" in a message never decide the kind.
  package static func classify(
    statusCode: Int,
    message: String,
    type: String?,
    code: String?
  ) -> Kind {
    if let code, quotaCodes.contains(code) { return .insufficientCredits }
    if let type, quotaCodes.contains(type) { return .insufficientCredits }
    switch code {
    case "context_length_exceeded": return .contextLength
    case "rate_limit_exceeded": return .rateLimit
    case "invalid_api_key": return .authentication
    case "content_filter", "content_policy_violation": return .contentFilter
    default: break
    }
    if let code, let exact = Kind(rawValue: code) { return exact }
    switch statusCode {
    case 401: return .authentication
    case 402: return .paymentRequired
    case 403: return .permission
    case 404: return .notFound
    case 408, 504: return .timeout
    case 429: return .rateLimit
    default: break
    }
    if isContextLengthMessage(message.lowercased()) {
      return .contextLength
    }
    if let type, let exact = Kind(rawValue: type) { return exact }
    if statusCode == 400 { return .invalidRequest }
    if (500...599).contains(statusCode) { return .server }
    return .other
  }

  private static func isContextLengthMessage(_ message: String) -> Bool {
    message.contains("context_length_exceeded")
      || message.contains("maximum context length")
      || message.contains("maximum context window")
      || message.contains("maximum context exceeded")
      || message.contains("context length exceeded")
      || message.contains("context window exceeded")
      || message.contains("exceeds the context window")
      || message.contains("too many tokens")
      || message.contains("reduce the length of the messages")
      || message.contains("input is too long")
  }
}

// MARK: - Response headers

extension APIError {
  /// Reads `x-request-id` and the rate-limit headers of an HTTP error.
  ///
  /// - `retry-after-ms` (milliseconds) wins over `retry-after` (seconds or an
  ///   HTTP date); both set ``retryAfterSeconds`` (when numeric) and
  ///   ``resetDate``.
  /// - Otherwise `x-ratelimit-reset-requests` / `x-ratelimit-reset-tokens`
  ///   (durations such as `"1s"`, `"6m0s"`, `"20ms"`) set ``resetDate``: the
  ///   limit whose `x-ratelimit-remaining-*` is `0`, else the later of the two.
  package mutating func applyResponseHeaders(_ response: HTTPURLResponse, now: Date = Date()) {
    if requestID == nil, let id = Self.header("x-request-id", in: response) {
      requestID = id
    }
    if let raw = Self.header("retry-after-ms", in: response),
      let milliseconds = Double(raw), milliseconds.isFinite, milliseconds >= 0
    {
      retryAfterSeconds = milliseconds / 1000
      resetDate = now.addingTimeInterval(milliseconds / 1000)
      return
    }
    if let raw = Self.header("retry-after", in: response) {
      if let seconds = Double(raw), seconds.isFinite, seconds >= 0 {
        retryAfterSeconds = seconds
        resetDate = now.addingTimeInterval(seconds)
        return
      }
      if let date = Self.httpDate(raw) {
        resetDate = date
        return
      }
    }

    var exhausted: [TimeInterval] = []
    var all: [TimeInterval] = []
    for limit in ["requests", "tokens"] {
      guard let raw = Self.header("x-ratelimit-reset-\(limit)", in: response),
        let seconds = Self.duration(raw)
      else { continue }
      all.append(seconds)
      if Self.header("x-ratelimit-remaining-\(limit)", in: response) == "0" {
        exhausted.append(seconds)
      }
    }
    if let wait = (exhausted.isEmpty ? all : exhausted).max() {
      resetDate = now.addingTimeInterval(wait)
    }
  }

  /// A Go-style duration (`"1s"`, `"6m0s"`, `"1h2m3.5s"`, `"20ms"`) or plain
  /// seconds, in seconds.
  package static func duration(_ raw: String) -> TimeInterval? {
    let text = raw.trimmingCharacters(in: .whitespaces).lowercased()
    guard !text.isEmpty else { return nil }
    if let plain = Double(text), plain.isFinite, plain >= 0 { return plain }

    var total: TimeInterval = 0
    var number = ""
    var sawUnit = false
    var index = text.startIndex
    while index < text.endIndex {
      let character = text[index]
      if character.isASCII, character.isNumber || character == "." {
        number.append(character)
        index = text.index(after: index)
        continue
      }
      guard let value = Double(number) else { return nil }
      let rest = text[index...]
      let unit: (length: Int, seconds: Double)
      if rest.hasPrefix("ms") {
        unit = (2, 0.001)
      } else if rest.hasPrefix("h") {
        unit = (1, 3600)
      } else if rest.hasPrefix("m") {
        unit = (1, 60)
      } else if rest.hasPrefix("s") {
        unit = (1, 1)
      } else {
        return nil
      }
      total += value * unit.seconds
      index = text.index(index, offsetBy: unit.length)
      number = ""
      sawUnit = true
    }
    guard number.isEmpty, sawUnit, total.isFinite else { return nil }
    return total
  }

  /// The model's context window in tokens, read from a context-length
  /// error's message ("maximum context length is 128000 tokens"); `nil` when
  /// the message does not say it. Parsed from text, so a reworded message
  /// gives `nil`, never a wrong number.
  public var contextWindow: Int? {
    contextNumbers.flatMap { $0.contextSize > 0 ? $0.contextSize : nil }
  }

  /// The tokens the request needed, read from a context-length error's
  /// message ("resulted in 130000 tokens"); `nil` when the message does not
  /// say it.
  public var contextTokenCount: Int? {
    contextNumbers.flatMap { $0.tokenCount > 0 ? $0.tokenCount : nil }
  }

  /// `(contextSize, tokenCount)` read from OpenAI's context-window message
  /// ("maximum context length is 128000 tokens … resulted in 130000
  /// tokens"); each is `0` when the message does not say it.
  ///
  /// A number may be grouped by thousands with `,`, a space, a no-break
  /// space or `_` (`128,000`, `128 000`, `128_000`). A number in any other
  /// form (`128.000`, `128'000`, `1,28,000`) reads as not said, never as a
  /// part of it.
  package var contextNumbers: (contextSize: Int, tokenCount: Int)? {
    let n = Self.numberPattern
    let size = Self.firstInteger(
      in: message,
      patterns: [
        #"maximum context length is \#(n)"#,
        #"context window of \#(n)"#,
        #"context length of \#(n)"#,
      ]
    )
    let tokens = Self.firstInteger(
      in: message,
      patterns: [
        #"resulted in \#(n) tokens"#,
        #"requested \#(n) tokens"#,
        #"\#(n) tokens in the messages"#,
        #"input of \#(n) tokens"#,
      ]
    )
    guard size != nil || tokens != nil else { return nil }
    return (size ?? 0, tokens ?? 0)
  }

  /// Digit runs joined by the separators a number might be grouped with,
  /// taken whole (possessive: never a shorter prefix), and not inside a
  /// longer number (no digit, or a mark and a digit, right before or after
  /// it). ``groupedInteger(_:)`` then accepts or refuses the run.
  private static let numberPattern =
    #"(?<![0-9])(?<![0-9][^\s0-9])([0-9]++(?:[,_ \u00A0\u202F][0-9]++)*+)(?![0-9])(?!\S?[0-9])"#

  private static func firstInteger(in text: String, patterns: [String]) -> Int? {
    let range = NSRange(text.startIndex..<text.endIndex, in: text)
    for pattern in patterns {
      guard
        let expression = try? NSRegularExpression(pattern: pattern, options: [.caseInsensitive]),
        let match = expression.firstMatch(in: text, range: range),
        match.numberOfRanges > 1,
        let group = Range(match.range(at: 1), in: text)
      else { continue }
      return groupedInteger(text[group])
    }
    return nil
  }

  /// Plain digits, or digits grouped by thousands with one separator kind
  /// (`,`, space, no-break space, narrow no-break space, `_`): a first group
  /// of one to three digits, then groups of exactly three. Anything else is
  /// `nil`.
  package static func groupedInteger(_ raw: Substring) -> Int? {
    let separators = Set(raw.filter { !("0"..."9").contains($0) })
    guard let separator = separators.first else { return Int(raw) }
    guard separators.count == 1,
      [",", " ", "_", "\u{00A0}", "\u{202F}"].contains(separator)
    else { return nil }
    let groups = raw.split(separator: separator, omittingEmptySubsequences: false)
    guard let first = groups.first, (1...3).contains(first.count),
      groups.dropFirst().allSatisfy({ $0.count == 3 })
    else { return nil }
    return Int(groups.joined())
  }

  private static func header(_ name: String, in response: HTTPURLResponse) -> String? {
    guard
      let raw = response.value(forHTTPHeaderField: name)?
        .trimmingCharacters(in: .whitespaces), !raw.isEmpty
    else { return nil }
    return raw
  }

  private static func httpDate(_ raw: String) -> Date? {
    let formatter = DateFormatter()
    formatter.locale = Locale(identifier: "en_US_POSIX")
    formatter.timeZone = TimeZone(identifier: "GMT")
    formatter.dateFormat = "EEE, dd MMM yyyy HH:mm:ss zzz"
    return formatter.date(from: raw)
  }
}

extension APIError: LocalizedError {
  public var errorDescription: String? {
    var parts = [message]
    if let statusCode { parts.append("(HTTP \(statusCode))") }
    return parts.joined(separator: " ")
  }
}

// MARK: - Wire envelopes

private struct OpenAIErrorEnvelope: Decodable {
  var error: Payload

  struct Payload: Decodable {
    var message: String
    var type: String?
    var code: String?
    var param: String?
    var metadata: JSONValue?

    private enum CodingKeys: String, CodingKey {
      case message, type, code, param, metadata
    }

    init(from decoder: Decoder) throws {
      let c = try decoder.container(keyedBy: CodingKeys.self)
      message = try c.decode(String.self, forKey: .message)
      type = try? c.decodeIfPresent(String.self, forKey: .type)
      // Some relays send a numeric code; keep it as text.
      if let text = try? c.decodeIfPresent(String.self, forKey: .code) {
        code = text
      } else if let number = try? c.decodeIfPresent(Int.self, forKey: .code) {
        code = String(number)
      } else {
        code = nil
      }
      param = try? c.decodeIfPresent(String.self, forKey: .param)
      metadata = try? c.decodeIfPresent(JSONValue.self, forKey: .metadata)
    }
  }
}

extension JSONValue {
  fileprivate var stringMap: [String: String]? {
    guard case .object(let dict) = self else { return nil }
    var out: [String: String] = [:]
    for (k, v) in dict {
      switch v {
      case .string(let s): out[k] = s
      case .number(let n): out[k] = String(n)
      case .bool(let b): out[k] = String(b)
      default: out[k] = v.jsonText
      }
    }
    return out
  }
}

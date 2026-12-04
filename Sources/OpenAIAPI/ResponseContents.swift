import Foundation

// MARK: - Annotations and hosted-tool items

/// One annotation of an `output_text` part. A web search's sources arrive as
/// `url_citation` annotations: `url`, `title`, and the cited span of the
/// part's text (`start_index` ..< `end_index`).
public struct OpenAIResponseAnnotation: Sendable, Hashable, Decodable {
  /// `"url_citation"`, or another kind this package passes through untyped.
  public var type: String
  public var url: String?
  public var title: String?
  public var startIndex: Int?
  public var endIndex: Int?

  public init(
    type: String,
    url: String? = nil,
    title: String? = nil,
    startIndex: Int? = nil,
    endIndex: Int? = nil
  ) {
    self.type = type
    self.url = url
    self.title = title
    self.startIndex = startIndex
    self.endIndex = endIndex
  }

  private enum CodingKeys: String, CodingKey {
    case type, url, title
    case startIndex = "start_index"
    case endIndex = "end_index"
  }

  public init(from decoder: Decoder) throws {
    let c = try decoder.container(keyedBy: CodingKeys.self)
    type = try c.decode(String.self, forKey: .type)
    url = try? c.decodeIfPresent(String.self, forKey: .url)
    title = try? c.decodeIfPresent(String.self, forKey: .title)
    startIndex = try? c.decodeIfPresent(Int.self, forKey: .startIndex)
    endIndex = try? c.decodeIfPresent(Int.self, forKey: .endIndex)
  }
}

/// The `action` of a `web_search_call` output item.
public struct OpenAIWebSearchAction: Sendable, Hashable, Decodable {
  /// One page the search used (`{"type":"url","url":…}`).
  public struct Source: Sendable, Hashable, Decodable {
    public var type: String?
    public var url: String?

    public init(type: String? = "url", url: String?) {
      self.type = type
      self.url = url
    }

    private enum CodingKeys: String, CodingKey { case type, url }

    public init(from decoder: Decoder) throws {
      let c = try decoder.container(keyedBy: CodingKeys.self)
      type = try? c.decodeIfPresent(String.self, forKey: .type)
      url = try? c.decodeIfPresent(String.self, forKey: .url)
    }
  }

  /// `"search"`, `"open_page"`, `"find"`, …
  public var type: String?
  /// `search`: the query the model ran.
  public var query: String?
  /// `open_page`: the page it opened.
  public var url: String?
  /// `search`: the pages it read. Present only when the request's
  /// ``OpenAIResponseRequest/include`` has `"web_search_call.action.sources"`.
  public var sources: [Source]?

  public init(
    type: String? = "search",
    query: String? = nil,
    url: String? = nil,
    sources: [Source]? = nil
  ) {
    self.type = type
    self.query = query
    self.url = url
    self.sources = sources
  }

  private enum CodingKeys: String, CodingKey { case type, query, url, sources }

  public init(from decoder: Decoder) throws {
    let c = try decoder.container(keyedBy: CodingKeys.self)
    type = try? c.decodeIfPresent(String.self, forKey: .type)
    query = try? c.decodeIfPresent(String.self, forKey: .query)
    url = try? c.decodeIfPresent(String.self, forKey: .url)
    sources = (try? c.decodeIfPresent([Lenient<Source>].self, forKey: .sources))?
      .compactMap(\.value)
  }
}

/// Decodes one element of a list on its own, so one unexpected element does
/// not make the whole list undecodable.
struct Lenient<Value: Decodable>: Decodable {
  let value: Value?

  init(from decoder: Decoder) throws {
    value = try? Value(from: decoder)
  }
}

// MARK: - Function calls

/// A function call the model made, for the host to run.
public struct OpenAIFunctionCall: Sendable, Hashable {
  /// The output item id (`fc_…`), when OpenAI sent one.
  public var id: String?
  /// The id the call's output must name.
  public var callID: String
  public var name: String
  /// The arguments as JSON text.
  public var arguments: String

  public init(id: String? = nil, callID: String, name: String, arguments: String) {
    self.id = id
    self.callID = callID
    self.name = name
    self.arguments = arguments
  }

  /// The call as an input item, to send back before its output.
  public var inputItem: OpenAIResponseInputItem {
    .functionCall(id: id, callID: callID, name: name, arguments: arguments)
  }

  /// The host's result for this call, as an input item.
  public func output(_ text: String) -> OpenAIResponseInputItem {
    .functionCallOutput(callID: callID, output: text)
  }

  /// The function calls of `output`, in order.
  static func calls(in output: [OpenAIResponseOutputItem]) -> [OpenAIFunctionCall] {
    output.compactMap { item in
      guard item.type == "function_call", let callID = item.callID, let name = item.name
      else { return nil }
      return OpenAIFunctionCall(
        id: item.id, callID: callID, name: name, arguments: item.arguments ?? "")
    }
  }
}

// MARK: - Citations

/// A source the answer cites: a `url_citation` annotation of its text.
public struct OpenAICitation: Sendable, Hashable, Codable {
  public var url: String
  /// The page title, when OpenAI gave one.
  public var title: String?
  /// The cited span of the answer text, when OpenAI gave one: its offsets as
  /// OpenAI reports them, shifted past any earlier text parts so they index
  /// the whole answer (``OpenAIResponse/outputText``).
  public var range: Range<Int>?

  public init(url: String, title: String? = nil, range: Range<Int>? = nil) {
    self.url = url
    self.title = title
    self.range = range
  }

  private enum CodingKeys: String, CodingKey {
    case url, title
    case startIndex = "start_index"
    case endIndex = "end_index"
  }

  public init(from decoder: Decoder) throws {
    let c = try decoder.container(keyedBy: CodingKeys.self)
    url = try c.decode(String.self, forKey: .url)
    title = try c.decodeIfPresent(String.self, forKey: .title)
    let start = try c.decodeIfPresent(Int.self, forKey: .startIndex)
    let end = try c.decodeIfPresent(Int.self, forKey: .endIndex)
    if let start, let end, start <= end { range = start..<end } else { range = nil }
  }

  public func encode(to encoder: Encoder) throws {
    var c = encoder.container(keyedBy: CodingKeys.self)
    try c.encode(url, forKey: .url)
    try c.encodeIfPresent(title, forKey: .title)
    try c.encodeIfPresent(range?.lowerBound, forKey: .startIndex)
    try c.encodeIfPresent(range?.upperBound, forKey: .endIndex)
  }

  /// The `url_citation`s of `output`'s message text, one per URL, in order
  /// of first appearance (the first citation of a URL is the one kept).
  public static func citations(in output: [OpenAIResponseOutputItem]) -> [OpenAICitation] {
    var seen: Set<String> = []
    var result: [OpenAICitation] = []
    var offset = 0
    for item in output where item.type == "message" {
      for part in item.content ?? [] where part.type == "output_text" {
        let cited = (part.annotations ?? []).enumerated()
          .filter { $0.element.type == "url_citation" }
          .sorted { lhs, rhs in
            let left = lhs.element.startIndex ?? .max
            let right = rhs.element.startIndex ?? .max
            return left == right ? lhs.offset < rhs.offset : left < right
          }
        for (_, annotation) in cited {
          guard let url = annotation.url, !url.isEmpty, seen.insert(url).inserted else {
            continue
          }
          var range: Range<Int>?
          if let start = annotation.startIndex, let end = annotation.endIndex,
            start >= 0, start <= end
          {
            range = (start + offset)..<(end + offset)
          }
          result.append(OpenAICitation(url: url, title: annotation.title, range: range))
        }
        offset += (part.text ?? "").unicodeScalars.count
      }
    }
    return result
  }
}

// MARK: - Conveniences

extension OpenAIResponse {
  /// The function calls the model made, in order: run them, then send each
  /// call's ``OpenAIFunctionCall/inputItem`` and its
  /// ``OpenAIFunctionCall/output(_:)`` in the next request.
  public var functionCalls: [OpenAIFunctionCall] {
    OpenAIFunctionCall.calls(in: output)
  }

  /// The sources the answer cites (hosted web search), one per URL, in order
  /// of first appearance.
  public var citations: [OpenAICitation] {
    OpenAICitation.citations(in: output)
  }
}

extension OpenAIResponseSummary {
  /// The text of every `message` item (reasoning text is never included).
  public var outputText: String {
    (output ?? []).map(\.outputText).joined()
  }

  /// The function calls the model made, in order.
  public var functionCalls: [OpenAIFunctionCall] {
    OpenAIFunctionCall.calls(in: output ?? [])
  }

  /// The sources the answer cites, one per URL, in order of first appearance.
  public var citations: [OpenAICitation] {
    OpenAICitation.citations(in: output ?? [])
  }
}

extension OpenAIResponseUsage {
  /// `input_tokens_details.cached_tokens`, or 0.
  public var cachedInputTokens: Int { inputTokensDetails?.cachedTokens ?? 0 }
  /// `output_tokens_details.reasoning_tokens`, or 0.
  public var reasoningTokens: Int { outputTokensDetails?.reasoningTokens ?? 0 }
}

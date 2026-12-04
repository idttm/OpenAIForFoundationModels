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
  /// The output item id (`fc_…`), when OpenAI sent one. For logs and
  /// matching only: ``inputItem`` does not send it back.
  public var id: String?
  /// The id the call's output must name.
  public var callID: String
  public var name: String
  /// The arguments as JSON text.
  public var arguments: String
  /// The output item's `status` (`"completed"`, `"in_progress"`,
  /// `"incomplete"`), when OpenAI sent one.
  public var status: String?

  public init(
    id: String? = nil,
    callID: String,
    name: String,
    arguments: String,
    status: String? = nil
  ) {
    self.id = id
    self.callID = callID
    self.name = name
    self.arguments = arguments
    self.status = status
  }

  /// The call as an input item, to send back before its output.
  ///
  /// It carries `call_id`, name and arguments but no item id: an `fc_` id
  /// replayed without the reasoning item it belongs to can be rejected, and
  /// the call id is all its output needs.
  public var inputItem: OpenAIResponseInputItem {
    .functionCall(id: nil, callID: callID, name: name, arguments: arguments)
  }

  /// The host's result for this call, as an input item.
  public func output(_ text: String) -> OpenAIResponseInputItem {
    .functionCallOutput(callID: callID, output: text)
  }

  /// The `function_call` items of `output` that have a call id and a name,
  /// in order, each with whether its argument list arrived. A call without a
  /// `call_id` is never given one.
  ///
  /// `arguments` that are present and empty (or only whitespace) are `{}`;
  /// absent or `null` arguments (or object arguments with a number that
  /// could not be copied exactly) are not an argument list, and such a call
  /// is never runnable.
  static func all(
    in output: [OpenAIResponseOutputItem]
  ) -> [(call: OpenAIFunctionCall, hasArguments: Bool)] {
    output.compactMap { item in
      guard item.type == "function_call", let callID = item.callID, !callID.isEmpty,
        let name = item.name, !name.isEmpty
      else { return nil }
      let arguments = item.arguments.map { $0.allSatisfy(\.isWhitespace) ? "{}" : $0 }
      let call = OpenAIFunctionCall(
        id: item.id, callID: callID, name: name, arguments: arguments ?? "",
        status: item.status)
      return (call, arguments != nil)
    }
  }

  /// Whether a call may be run: its response is `completed` and the item is
  /// too (an item without a `status` inside a completed response counts as
  /// completed).
  static func isRunnable(_ call: OpenAIFunctionCall, responseStatus: String?) -> Bool {
    responseStatus == "completed" && (call.status == nil || call.status == "completed")
  }

  static func runnable(
    in output: [OpenAIResponseOutputItem],
    responseStatus: String?
  ) -> [OpenAIFunctionCall] {
    all(in: output)
      .filter { $0.hasArguments && isRunnable($0.call, responseStatus: responseStatus) }
      .map(\.call)
  }

  static func unfinished(
    in output: [OpenAIResponseOutputItem],
    responseStatus: String?
  ) -> [OpenAIFunctionCall] {
    all(in: output)
      .filter { !($0.hasArguments && isRunnable($0.call, responseStatus: responseStatus)) }
      .map(\.call)
  }
}

// MARK: - Citations

/// A source the answer cites: a `url_citation` annotation of its text.
///
/// **Units.** ``range`` counts Unicode scalars (code points) of
/// ``OpenAIResponse/outputText``: the annotation's offsets, checked against
/// their own text part and shifted past the earlier parts. Which unit OpenAI
/// itself counts in is not verified in this package; a host that knows it can
/// use ``startIndex``, ``endIndex`` and ``textPartIndex`` (OpenAI's raw
/// numbers and the part they belong to) and apply them itself.
public struct OpenAICitation: Sendable, Hashable, Codable {
  public var url: String
  /// The page title, when OpenAI gave one.
  public var title: String?
  /// The cited span of the whole answer (``OpenAIResponse/outputText``), in
  /// Unicode scalars. `nil` when OpenAI gave no span, or a span that does not
  /// fit inside its own text part (never a wrong range).
  public var range: Range<Int>?
  /// OpenAI's `start_index` as sent, relative to its own text part.
  public var startIndex: Int?
  /// OpenAI's `end_index` as sent, relative to its own text part.
  public var endIndex: Int?
  /// Which text part the raw offsets belong to: the position of that part
  /// among the `output_text` parts of the response's `message` items, in
  /// order (the parts ``OpenAIResponse/outputText`` joins).
  public var textPartIndex: Int?

  public init(
    url: String,
    title: String? = nil,
    range: Range<Int>? = nil,
    startIndex: Int? = nil,
    endIndex: Int? = nil,
    textPartIndex: Int? = nil
  ) {
    self.url = url
    self.title = title
    self.range = range
    self.startIndex = startIndex
    self.endIndex = endIndex
    self.textPartIndex = textPartIndex
  }

  private enum CodingKeys: String, CodingKey {
    case url, title
    case rangeStart = "start_index"
    case rangeEnd = "end_index"
    case rawStartIndex = "raw_start_index"
    case rawEndIndex = "raw_end_index"
    case textPartIndex = "text_part_index"
  }

  /// `start_index` / `end_index` are ``range`` (whole-answer offsets);
  /// `raw_start_index`, `raw_end_index` and `text_part_index` are the raw
  /// fields.
  public init(from decoder: Decoder) throws {
    let c = try decoder.container(keyedBy: CodingKeys.self)
    url = try c.decode(String.self, forKey: .url)
    title = try c.decodeIfPresent(String.self, forKey: .title)
    let start = try c.decodeIfPresent(Int.self, forKey: .rangeStart)
    let end = try c.decodeIfPresent(Int.self, forKey: .rangeEnd)
    if let start, let end, start >= 0, start <= end { range = start..<end } else { range = nil }
    startIndex = try c.decodeIfPresent(Int.self, forKey: .rawStartIndex)
    endIndex = try c.decodeIfPresent(Int.self, forKey: .rawEndIndex)
    textPartIndex = try c.decodeIfPresent(Int.self, forKey: .textPartIndex)
  }

  public func encode(to encoder: Encoder) throws {
    var c = encoder.container(keyedBy: CodingKeys.self)
    try c.encode(url, forKey: .url)
    try c.encodeIfPresent(title, forKey: .title)
    try c.encodeIfPresent(range?.lowerBound, forKey: .rangeStart)
    try c.encodeIfPresent(range?.upperBound, forKey: .rangeEnd)
    try c.encodeIfPresent(startIndex, forKey: .rawStartIndex)
    try c.encodeIfPresent(endIndex, forKey: .rawEndIndex)
    try c.encodeIfPresent(textPartIndex, forKey: .textPartIndex)
  }

  /// The `url_citation`s of `output`'s message text, one per URL, in order
  /// of first appearance (the first citation of a URL is the one kept).
  public static func citations(in output: [OpenAIResponseOutputItem]) -> [OpenAICitation] {
    var seen: Set<String> = []
    var result: [OpenAICitation] = []
    // Unicode scalars of the earlier parts; nil once it no longer fits.
    var offset: Int? = 0
    var partIndex = 0
    for item in output where item.type == "message" {
      for part in item.content ?? [] where part.type == "output_text" {
        let length = (part.text ?? "").unicodeScalars.count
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
          result.append(
            OpenAICitation(
              url: url,
              title: annotation.title,
              range: shifted(
                start: annotation.startIndex, end: annotation.endIndex,
                partLength: length, offset: offset),
              startIndex: annotation.startIndex,
              endIndex: annotation.endIndex,
              textPartIndex: partIndex
            ))
        }
        partIndex += 1
        if let current = offset {
          let (sum, overflow) = current.addingReportingOverflow(length)
          offset = overflow ? nil : sum
        }
      }
    }
    return result
  }

  /// `start..<end` moved by `offset`, when it lies inside its own part of
  /// `partLength` scalars and the sum does not overflow.
  private static func shifted(
    start: Int?, end: Int?, partLength: Int, offset: Int?
  ) -> Range<Int>? {
    guard let start, let end, let offset, start >= 0, start <= end, end <= partLength
    else { return nil }
    let (lower, lowerOverflow) = offset.addingReportingOverflow(start)
    let (upper, upperOverflow) = offset.addingReportingOverflow(end)
    guard !lowerOverflow, !upperOverflow else { return nil }
    return lower..<upper
  }
}

// MARK: - Conveniences

extension OpenAIResponse {
  /// The function calls that are safe to run, in order: those of a
  /// `completed` response whose item is completed. Run them, then send each
  /// call's ``OpenAIFunctionCall/inputItem`` and its
  /// ``OpenAIFunctionCall/output(_:)`` in the next request.
  ///
  /// A call of an `incomplete` or `failed` response, or one whose item is
  /// not completed, may have cut-off arguments: it is in
  /// ``unfinishedFunctionCalls`` instead, never here. Check ``status`` (and
  /// ``incompleteDetails``) before continuing a host-run loop. A call whose
  /// `arguments` are absent or `null` is unfinished too; arguments that are
  /// an empty string are `{}`. A `function_call` item without a `call_id` is
  /// in neither list (only in ``output``).
  public var functionCalls: [OpenAIFunctionCall] {
    OpenAIFunctionCall.runnable(in: output, responseStatus: status)
  }

  /// The function calls that must not be run: the response is not
  /// `completed`, the item is not, or the item has no argument list. For
  /// logging or counting.
  public var unfinishedFunctionCalls: [OpenAIFunctionCall] {
    OpenAIFunctionCall.unfinished(in: output, responseStatus: status)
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

  /// The function calls that are safe to run, in order: those of a
  /// `completed` response whose item is completed (see
  /// ``OpenAIResponse/functionCalls``).
  public var functionCalls: [OpenAIFunctionCall] {
    OpenAIFunctionCall.runnable(in: output ?? [], responseStatus: status)
  }

  /// The function calls that must not be run (see
  /// ``OpenAIResponse/unfinishedFunctionCalls``).
  public var unfinishedFunctionCalls: [OpenAIFunctionCall] {
    OpenAIFunctionCall.unfinished(in: output ?? [], responseStatus: status)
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

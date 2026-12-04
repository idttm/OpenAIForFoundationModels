import Foundation

extension CodingUserInfoKey {
  /// The JSON bytes a decoder reads (`Data`). With it, a function call's
  /// object-valued `arguments` keep every number exactly as received.
  static let openAIRawJSON = CodingUserInfoKey(rawValue: "OpenAIAPI.rawJSON")!
}

extension JSONDecoder {
  /// A decoder for `data` that hands the bytes to the argument decode.
  static func readingExactArguments(of data: Data) -> JSONDecoder {
    let decoder = JSONDecoder()
    decoder.userInfo[.openAIRawJSON] = data
    return decoder
  }
}

/// Function-call `arguments` that arrive as a JSON value (an object) rather
/// than as JSON text, turned into JSON text with sorted keys.
///
/// Numbers keep their exact digits: ``JSONValue`` reads numbers through
/// `Double`, which would turn `9007199254740993` into `9007199254740992`.
/// When the decoder carries the bytes it reads (every decode inside
/// ``OpenAIClient``: `send`, `stream`, `decodeResponse`), each number is
/// copied as written, whatever its size. Without them (a host's own
/// `JSONDecoder`), numbers are read as `Decimal`: integers up to 37 digits
/// are exact, and a number with 38 or more significant digits, or of
/// magnitude 10^38 or more, gives `nil` (the call is then unfinished, never
/// altered). One limit remains on that path only: a fraction written with
/// more than 38 significant digits, such as `0.1000…0001`, is read as
/// `Decimal` reads it (`0.1`).
///
/// Absent or `null` arguments are `nil`, not `{}`.
enum ExactArguments {
  /// The JSON text of the non-string value under `key`; `nil` when it is
  /// absent, `null`, or holds a number that cannot be copied exactly.
  static func text<Key: CodingKey>(
    in container: KeyedDecodingContainer<Key>,
    forKey key: Key,
    decoder: Decoder
  ) -> String? {
    guard container.contains(key), (try? container.decodeNil(forKey: key)) == false else {
      return nil
    }
    if let data = decoder.userInfo[.openAIRawJSON] as? Data,
      let value = RawJSONReader.value(at: decoder.codingPath + [key as any CodingKey], in: data)
    {
      return value.text
    }
    return (try? container.decode(ExactJSON.self, forKey: key))?.text
  }
}

/// A JSON value whose numbers are kept as their literal text.
indirect enum ExactJSON: Decodable {
  case null
  case bool(Bool)
  case number(String)
  case string(String)
  case array([ExactJSON])
  case object([(key: String, value: ExactJSON)])

  /// Without the source bytes: numbers through `Decimal`, refused when they
  /// might not be exact (38 or more significant digits, or a magnitude of
  /// 10^38 or more, where `Decimal` silently drops digits).
  init(from decoder: Decoder) throws {
    let c = try decoder.singleValueContainer()
    if c.decodeNil() {
      self = .null
    } else if let text = try? c.decode(String.self) {
      self = .string(text)
    } else if let number = try? c.decode(Decimal.self) {
      guard let literal = Self.exactLiteral(number) else {
        throw DecodingError.dataCorruptedError(
          in: c, debugDescription: "A number that may not be held exactly.")
      }
      self = .number(literal)
    } else if let flag = try? c.decode(Bool.self) {
      self = .bool(flag)
    } else if let items = try? c.decode([ExactJSON].self) {
      self = .array(items)
    } else {
      let members = try c.decode([String: ExactJSON].self)
      self = .object(members.map { (key: $0.key, value: $0.value) })
    }
  }

  private static func exactLiteral(_ number: Decimal) -> String? {
    guard number.isFinite else { return nil }
    let text = number.description
    let digits = text.filter(\.isNumber)
    let significant = digits.drop { $0 == "0" }.reversed().drop { $0 == "0" }
    let integerDigits = text.split(separator: ".").first?.filter(\.isNumber).count ?? 0
    guard significant.count < 38, integerDigits <= 38 else { return nil }
    return text
  }

  /// Compact JSON text with sorted object keys (a repeated key keeps its
  /// last value, as `JSONDecoder` does).
  var text: String {
    switch self {
    case .null: "null"
    case .bool(let flag): flag ? "true" : "false"
    case .number(let literal): literal
    case .string(let text): Self.quoted(text)
    case .array(let items): "[" + items.map(\.text).joined(separator: ",") + "]"
    case .object(let members):
      "{"
        + Self.lastValues(members)
        .sorted { $0.key < $1.key }
        .map { Self.quoted($0.key) + ":" + $0.value.text }
        .joined(separator: ",")
        + "}"
    }
  }

  private static func lastValues(
    _ members: [(key: String, value: ExactJSON)]
  ) -> [(key: String, value: ExactJSON)] {
    var seen = Set<String>()
    var result: [(key: String, value: ExactJSON)] = []
    for member in members.reversed() where seen.insert(member.key).inserted {
      result.append(member)
    }
    return result
  }

  private static let stringEncoder = JSONEncoder()

  private static func quoted(_ text: String) -> String {
    guard let data = try? stringEncoder.encode(text) else { return "\"\"" }
    return String(decoding: data, as: UTF8.self)
  }
}

/// Reads a JSON document into ``ExactJSON``, numbers as written.
struct RawJSONReader {
  private let bytes: [UInt8]
  private var index = 0
  private var depth = 0
  private static let maxDepth = 512

  private init(_ data: Data) {
    bytes = Array(data)
  }

  /// The value at `path` (object keys and array indices from the root) of
  /// the document `data`; `nil` when the document or the path does not read.
  static func value(at path: [any CodingKey], in data: Data) -> ExactJSON? {
    var reader = RawJSONReader(data)
    guard let root = reader.parseValue() else { return nil }
    reader.skipWhitespace()
    guard reader.index == reader.bytes.count else { return nil }
    var value = root
    for key in path {
      switch value {
      case .object(let members):
        guard let match = members.last(where: { $0.key == key.stringValue }) else { return nil }
        value = match.value
      case .array(let items):
        guard let position = key.intValue, items.indices.contains(position) else { return nil }
        value = items[position]
      default:
        return nil
      }
    }
    return value
  }

  private mutating func skipWhitespace() {
    while index < bytes.count, [0x20, 0x09, 0x0A, 0x0D].contains(bytes[index]) {
      index += 1
    }
  }

  private mutating func parseValue() -> ExactJSON? {
    skipWhitespace()
    guard index < bytes.count else { return nil }
    switch bytes[index] {
    case UInt8(ascii: "{"): return parseObject()
    case UInt8(ascii: "["): return parseArray()
    case UInt8(ascii: "\""): return parseString().map(ExactJSON.string)
    case UInt8(ascii: "t"): return literal("true") ? .bool(true) : nil
    case UInt8(ascii: "f"): return literal("false") ? .bool(false) : nil
    case UInt8(ascii: "n"): return literal("null") ? .null : nil
    case UInt8(ascii: "-"), UInt8(ascii: "0")...UInt8(ascii: "9"): return parseNumber()
    default: return nil
    }
  }

  private mutating func literal(_ word: String) -> Bool {
    let expected = Array(word.utf8)
    guard bytes.count - index >= expected.count,
      Array(bytes[index..<index + expected.count]) == expected
    else { return false }
    index += expected.count
    return true
  }

  private mutating func parseObject() -> ExactJSON? {
    depth += 1
    defer { depth -= 1 }
    guard depth <= Self.maxDepth else { return nil }
    index += 1
    var members: [(key: String, value: ExactJSON)] = []
    skipWhitespace()
    if consume(UInt8(ascii: "}")) { return .object(members) }
    while true {
      skipWhitespace()
      guard index < bytes.count, bytes[index] == UInt8(ascii: "\""), let key = parseString()
      else { return nil }
      skipWhitespace()
      guard consume(UInt8(ascii: ":")), let value = parseValue() else { return nil }
      members.append((key: key, value: value))
      skipWhitespace()
      if consume(UInt8(ascii: ",")) { continue }
      return consume(UInt8(ascii: "}")) ? .object(members) : nil
    }
  }

  private mutating func parseArray() -> ExactJSON? {
    depth += 1
    defer { depth -= 1 }
    guard depth <= Self.maxDepth else { return nil }
    index += 1
    var items: [ExactJSON] = []
    skipWhitespace()
    if consume(UInt8(ascii: "]")) { return .array(items) }
    while true {
      guard let item = parseValue() else { return nil }
      items.append(item)
      skipWhitespace()
      if consume(UInt8(ascii: ",")) { continue }
      return consume(UInt8(ascii: "]")) ? .array(items) : nil
    }
  }

  private mutating func consume(_ byte: UInt8) -> Bool {
    guard index < bytes.count, bytes[index] == byte else { return false }
    index += 1
    return true
  }

  /// A string token, decoded. The opening quote is at `index`.
  private mutating func parseString() -> String? {
    let start = index
    index += 1
    var escaped = false
    while index < bytes.count {
      let byte = bytes[index]
      index += 1
      if byte == UInt8(ascii: "\\") {
        escaped = true
        guard index < bytes.count else { return nil }
        index += 1
      } else if byte == UInt8(ascii: "\"") {
        let token = bytes[start..<index]
        guard escaped else {
          return String(bytes: token.dropFirst().dropLast(), encoding: .utf8)
        }
        return try? JSONDecoder().decode(String.self, from: Data(token))
      } else if byte < 0x20 {
        return nil
      }
    }
    return nil
  }

  /// A number token, kept as written: `-? int frac? exp?`.
  private mutating func parseNumber() -> ExactJSON? {
    let start = index
    _ = consume(UInt8(ascii: "-"))
    if consume(UInt8(ascii: "0")) {
      // A leading zero stands alone.
    } else {
      guard digits() > 0 else { return nil }
    }
    if consume(UInt8(ascii: ".")) {
      guard digits() > 0 else { return nil }
    }
    if consume(UInt8(ascii: "e")) || consume(UInt8(ascii: "E")) {
      if !consume(UInt8(ascii: "+")) { _ = consume(UInt8(ascii: "-")) }
      guard digits() > 0 else { return nil }
    }
    return .number(String(decoding: bytes[start..<index], as: UTF8.self))
  }

  private mutating func digits() -> Int {
    let start = index
    while index < bytes.count, (UInt8(ascii: "0")...UInt8(ascii: "9")).contains(bytes[index]) {
      index += 1
    }
    return index - start
  }
}

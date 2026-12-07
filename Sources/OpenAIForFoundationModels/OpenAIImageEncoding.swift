import CoreGraphics
import CryptoKit
import Foundation
import FoundationModels
import ImageIO
import OpenAIAPI
import Synchronization
import UniformTypeIdentifiers

/// The size, format and `detail` image attachments are sent at.
///
/// With the default (``Format/automatic``):
/// - an image whose long edge exceeds ``maxLongEdge`` is scaled down to it;
///   a smaller image is never enlarged;
/// - photos (JPEG / HEIC sources) and images whose long edge exceeds
///   ``pngMaxLongEdge`` are sent as JPEG at ``jpegQuality`` (transparency is
///   flattened onto white);
/// - other small images stay lossless PNG.
///
/// Orientation is always baked into the pixels, once. Each image is encoded
/// once: the result is cached by a SHA-256 digest of its pixels, orientation
/// and these settings, so the history replayed on every step of a turn is not
/// encoded again.
///
/// With ``maxRequestBytes`` set, every request of a turn (each tool round included) is measured as it is about to
/// be sent: while its JSON body is over the bound, the oldest image still in it is left out and a text part stands in
/// its place, the image's attachment label when it has one (`Transcript.AttachmentSegment.label`), else
/// ``omittedImageText``. A body still over the bound with every image left out is sent as it is.
///
/// ```swift
/// // A request body with three photos that has to stay small:
/// let options = OpenAIRequestOptions(
///   images: OpenAIImageEncoding(maxLongEdge: 768, jpegQuality: 0.6, detail: .low)
/// )
/// ```
public struct OpenAIImageEncoding: Hashable, Sendable {
  public enum Format: Hashable, Sendable {
    /// JPEG for photos and large images, PNG for small ones.
    case automatic
    /// Always PNG (lossless).
    case png
  }

  /// The `detail` of an `input_image` part.
  public enum Detail: String, Hashable, Sendable {
    case low
    case high
    case auto
  }

  /// The longest edge, in pixels, an image is sent at; `nil` keeps the size.
  public var maxLongEdge: Int?
  public var format: Format
  /// JPEG quality, 0…1.
  public var jpegQuality: Double
  /// Non-photo images up to this long edge stay PNG under ``Format/automatic``.
  public var pngMaxLongEdge: Int
  /// `detail` sent with every image; `nil` sends none (OpenAI then uses `auto`).
  public var detail: Detail?
  /// The most bytes one request's JSON body may take before its images are left out, oldest first; `nil` (default):
  /// no bound.
  public var maxRequestBytes: Int?
  /// The text sent in place of an image left out for ``maxRequestBytes`` when its attachment has no label.
  public var omittedImageText: String

  /// Test hook: an isolated cache instead of the shared one.
  var cache: OpenAIImageEncodingCache?

  public init(
    maxLongEdge: Int? = 1568,
    format: Format = .automatic,
    jpegQuality: Double = 0.8,
    pngMaxLongEdge: Int = 768,
    detail: Detail? = nil,
    maxRequestBytes: Int? = nil,
    omittedImageText: String = OpenAIImageEncoding.defaultOmittedImageText
  ) {
    self.maxLongEdge = maxLongEdge
    self.format = format
    self.jpegQuality = jpegQuality
    self.pngMaxLongEdge = pngMaxLongEdge
    self.detail = detail
    self.maxRequestBytes = maxRequestBytes
    self.omittedImageText = omittedImageText
  }

  /// ``omittedImageText`` by default.
  public static let defaultOmittedImageText =
    "[An image was attached here; it was left out of this request to keep it small.]"

  /// Long edge 1568 px, JPEG at 0.8 for photos and large images, PNG up to
  /// 768 px, no `detail`.
  public static let `default` = OpenAIImageEncoding()

  /// Full-size PNG for every image, no `detail` (the 0.3.x behaviour).
  public static let original = OpenAIImageEncoding(maxLongEdge: nil, format: .png)
}

// MARK: - Encoder

enum OpenAIImageEncoder {
  /// The `data:` URL an image is sent as, from the cache when it was encoded before.
  static func dataURL(
    for image: CGImage,
    orientation: CGImagePropertyOrientation,
    encoding: OpenAIImageEncoding
  ) throws -> String {
    let cache = encoding.cache ?? .shared
    let key = digest(of: image, orientation: orientation, encoding: encoding)
    if let key, let cached = cache.value(for: key) { return cached }
    let url = try encode(image, orientation: orientation, encoding: encoding)
    if let key { cache.store(url, for: key) }
    return url
  }

  static func encode(
    _ image: CGImage,
    orientation: CGImagePropertyOrientation,
    encoding: OpenAIImageEncoding
  ) throws -> String {
    let oriented = try RequestBuilder.imageWithOrientationApplied(
      to: image, orientation: orientation)
    let size = targetSize(
      width: oriented.width, height: oriented.height, maxLongEdge: encoding.maxLongEdge)
    let resized = size.width != oriented.width || size.height != oriented.height

    if sendsPNG(image, width: oriented.width, height: oriented.height, encoding: encoding) {
      let output = resized ? try draw(oriented, size: size, opaque: false) : oriented
      return
        "data:image/png;base64,\(try data(of: output, type: .png, quality: nil).base64EncodedString())"
    }
    let output =
      resized || hasAlpha(oriented) ? try draw(oriented, size: size, opaque: true) : oriented
    let quality = min(max(encoding.jpegQuality, 0), 1)
    return
      "data:image/jpeg;base64,\(try data(of: output, type: .jpeg, quality: quality).base64EncodedString())"
  }

  /// Fits `width × height` inside `maxLongEdge`, keeping the aspect ratio;
  /// never enlarges.
  static func targetSize(width: Int, height: Int, maxLongEdge: Int?) -> (width: Int, height: Int) {
    let longEdge = max(width, height)
    guard let maxLongEdge, maxLongEdge > 0, longEdge > maxLongEdge else { return (width, height) }
    let scale = Double(maxLongEdge) / Double(longEdge)
    return (
      max(1, Int((Double(width) * scale).rounded())),
      max(1, Int((Double(height) * scale).rounded()))
    )
  }

  /// Whether `image` goes out as PNG (else JPEG) at its size `width × height` after orientation. Only the long
  /// edge counts, so the size before or after a quarter turn gives the same answer.
  static func sendsPNG(_ image: CGImage, width: Int, height: Int, encoding: OpenAIImageEncoding)
    -> Bool
  {
    switch encoding.format {
    case .png:
      return true
    case .automatic:
      let size = targetSize(width: width, height: height, maxLongEdge: encoding.maxLongEdge)
      return !isPhoto(image) && max(size.width, size.height) <= encoding.pngMaxLongEdge
    }
  }

  // MARK: Private

  private static func isPhoto(_ image: CGImage) -> Bool {
    // The source format of an image decoded through ImageIO; nil for bitmaps.
    guard let source = image.utType, let type = UTType(source as String) else { return false }
    return type.conforms(to: .jpeg) || type.conforms(to: .heic) || type.conforms(to: .heif)
  }

  private static func hasAlpha(_ image: CGImage) -> Bool {
    switch image.alphaInfo {
    case .none, .noneSkipFirst, .noneSkipLast: return false
    default: return true
    }
  }

  /// Redraws `image` at `size` with high-quality interpolation; an opaque
  /// canvas is filled white first (for JPEG).
  private static func draw(_ image: CGImage, size: (width: Int, height: Int), opaque: Bool) throws
    -> CGImage
  {
    let alpha: CGImageAlphaInfo = opaque ? .noneSkipLast : .premultipliedLast
    guard
      let context = CGContext(
        data: nil,
        width: size.width,
        height: size.height,
        bitsPerComponent: 8,
        bytesPerRow: size.width * 4,
        space: CGColorSpaceCreateDeviceRGB(),
        bitmapInfo: CGBitmapInfo.byteOrder32Big.rawValue | alpha.rawValue
      )
    else {
      throw OpenAIError.upstream(message: "Could not create an image scaling context.")
    }
    let rect = CGRect(x: 0, y: 0, width: size.width, height: size.height)
    if opaque {
      context.setFillColor(CGColor(red: 1, green: 1, blue: 1, alpha: 1))
      context.fill(rect)
    }
    context.interpolationQuality = .high
    context.draw(image, in: rect)
    guard let output = context.makeImage() else {
      throw OpenAIError.upstream(message: "Could not scale the image.")
    }
    return output
  }

  private static func data(of image: CGImage, type: UTType, quality: Double?) throws -> Data {
    let data = NSMutableData()
    guard
      let destination = CGImageDestinationCreateWithData(data, type.identifier as CFString, 1, nil)
    else {
      throw OpenAIError.upstream(message: "Could not encode the image.")
    }
    var properties: [CFString: Any] = [:]
    if let quality { properties[kCGImageDestinationLossyCompressionQuality] = quality }
    CGImageDestinationAddImage(
      destination, image, properties.isEmpty ? nil : properties as CFDictionary)
    guard CGImageDestinationFinalize(destination) else {
      throw OpenAIError.upstream(message: "Could not finalize the image encoding.")
    }
    return data as Data
  }

  /// Digest of the pixels, their layout, how they are read (the colour space with its profile or palette, the
  /// decode array, the rendering intent), the orientation, the output format chosen for the image and the settings
  /// that change the bytes (`detail` does not); `nil` when the pixels cannot be read (the image is then encoded
  /// every time). Two images with the same bytes but another palette or colour space are two entries.
  static func digest(
    of image: CGImage,
    orientation: CGImagePropertyOrientation,
    encoding: OpenAIImageEncoding
  ) -> Data? {
    guard let pixels = image.dataProvider?.data else { return nil }
    var hasher = SHA256()
    let header = [
      image.width, image.height, image.bitsPerComponent, image.bitsPerPixel, image.bytesPerRow,
      Int(image.bitmapInfo.rawValue), Int(orientation.rawValue),
      encoding.maxLongEdge ?? -1, encoding.format == .png ? 1 : 0, encoding.pngMaxLongEdge,
      Int((encoding.jpegQuality * 1000).rounded()),
      sendsPNG(image, width: image.width, height: image.height, encoding: encoding) ? 1 : 0,
      Int(image.renderingIntent.rawValue),
    ]
    header.withUnsafeBytes { hasher.update(bufferPointer: $0) }
    hashColorSpace(image.colorSpace, into: &hasher, depth: 0)
    if let decode = image.decode, let components = image.colorSpace?.numberOfComponents {
      let values = (0..<(components * 2)).map { Double(decode[$0]) }
      update(&hasher, tag: "decode")
      values.withUnsafeBytes { hasher.update(bufferPointer: $0) }
    }
    let length = CFDataGetLength(pixels)
    if length > 0, let bytes = CFDataGetBytePtr(pixels) {
      update(&hasher, tag: "pixels")
      hasher.update(bufferPointer: UnsafeRawBufferPointer(start: bytes, count: length))
    }
    return Data(hasher.finalize())
  }

  /// The colour space's identity: its model and components, its name, its ICC profile, and for an indexed space
  /// its palette and the space the palette is in.
  private static func hashColorSpace(_ space: CGColorSpace?, into hasher: inout SHA256, depth: Int)
  {
    guard let space, depth < 4 else {
      update(&hasher, tag: "space:none")
      return
    }
    update(&hasher, tag: "space")
    [Int(space.model.rawValue), space.numberOfComponents].withUnsafeBytes {
      hasher.update(bufferPointer: $0)
    }
    update(&hasher, tag: (space.name as String?) ?? "")
    if let icc = space.copyICCData() as Data? {
      update(&hasher, tag: "icc")
      icc.withUnsafeBytes { hasher.update(bufferPointer: $0) }
    }
    if let table = space.colorTable {
      update(&hasher, tag: "palette")
      [table.count].withUnsafeBytes { hasher.update(bufferPointer: $0) }
      table.withUnsafeBytes { hasher.update(bufferPointer: $0) }
    }
    if let base = space.baseColorSpace {
      hashColorSpace(base, into: &hasher, depth: depth + 1)
    }
  }

  /// A length-prefixed tag, so fields of different lengths never run together.
  private static func update(_ hasher: inout SHA256, tag: String) {
    let bytes = Array(tag.utf8)
    [bytes.count].withUnsafeBytes { hasher.update(bufferPointer: $0) }
    bytes.withUnsafeBytes { hasher.update(bufferPointer: $0) }
  }
}

// MARK: - The request bound

extension RequestBuilder {
  /// The encoder the client sends a body with (sorted keys), so a measured body is the sent body.
  private static let bodyEncoder: JSONEncoder = {
    let encoder = JSONEncoder()
    encoder.outputFormatting = [.sortedKeys]
    return encoder
  }()

  /// The bytes of `request`'s JSON body as the client sends it.
  static func bodyBytes(_ request: ResponseRequest) throws -> Int {
    try bodyEncoder.encode(request).count
  }

  /// The labels of the transcript's image attachments, in the order their parts appear in a request (prompts only:
  /// nothing else carries an image part).
  static func imageLabels(in transcript: Transcript) -> [String?] {
    var labels: [String?] = []
    for entry in transcript {
      guard case .prompt(let prompt) = entry else { continue }
      for segment in prompt.segments {
        guard case .attachment(let attachment) = segment, case .image = attachment.content else {
          continue
        }
        labels.append(attachment.label)
      }
    }
    return labels
  }

  /// `request` with images left out, oldest first, while its body is over `limit`; each left-out image becomes a
  /// text part: its label (`labels`, by the image's position), else `omittedText`. Returns how many were left out.
  static func boundingImages(
    _ request: ResponseRequest,
    limit: Int,
    labels: [String?],
    omittedText: String
  ) throws -> (request: ResponseRequest, omitted: Int) {
    var bounded = request
    var omitted = 0
    while try bodyBytes(bounded) > limit, let position = firstImage(in: bounded.input) {
      let label =
        labels.indices.contains(omitted)
        ? labels[omitted]?.trimmingCharacters(in: .whitespacesAndNewlines) : nil
      let text = label.flatMap { $0.isEmpty ? nil : $0 } ?? omittedText
      guard case .message(let role, .parts(var parts)) = bounded.input[position.item] else { break }
      parts[position.part] = .text(text)
      bounded.input[position.item] = .message(role: role, content: .parts(parts))
      omitted += 1
    }
    return (bounded, omitted)
  }

  private static func firstImage(in input: [ResponseInputItem]) -> (item: Int, part: Int)? {
    for (item, value) in input.enumerated() {
      guard case .message(_, .parts(let parts)) = value else { continue }
      if let part = parts.firstIndex(where: {
        if case .imageURL = $0 { return true }
        return false
      }) {
        return (item, part)
      }
    }
    return nil
  }
}

// MARK: - Cache

/// Encoded images by content digest, least recently used evicted first.
final class OpenAIImageEncodingCache: Hashable, Sendable {
  static let shared = OpenAIImageEncodingCache()

  private struct State {
    var values: [Data: String] = [:]
    var order: [Data] = []
    var bytes = 0
    var encodes = 0
    var hits = 0
  }

  private let capacity: Int
  private let maxBytes: Int
  private let state = Mutex(State())

  init(capacity: Int = 32, maxBytes: Int = 24 * 1024 * 1024) {
    self.capacity = capacity
    self.maxBytes = maxBytes
  }

  func value(for key: Data) -> String? {
    state.withLock { state in
      guard let value = state.values[key] else { return nil }
      state.hits += 1
      if let index = state.order.firstIndex(of: key) {
        state.order.remove(at: index)
        state.order.append(key)
      }
      return value
    }
  }

  func store(_ value: String, for key: Data) {
    let capacity = capacity
    let maxBytes = maxBytes
    state.withLock { state in
      state.encodes += 1
      if let previous = state.values[key] {
        state.bytes -= previous.utf8.count
        state.order.removeAll { $0 == key }
      }
      state.values[key] = value
      state.order.append(key)
      state.bytes += value.utf8.count
      while state.order.count > 1, state.order.count > capacity || state.bytes > maxBytes {
        let evicted = state.order.removeFirst()
        if let removed = state.values.removeValue(forKey: evicted) {
          state.bytes -= removed.utf8.count
        }
      }
    }
  }

  /// Images encoded and stored so far.
  var encodeCount: Int { state.withLock { $0.encodes } }
  /// Requests served from the cache so far.
  var hitCount: Int { state.withLock { $0.hits } }

  static func == (lhs: OpenAIImageEncodingCache, rhs: OpenAIImageEncodingCache) -> Bool {
    lhs === rhs
  }
  func hash(into hasher: inout Hasher) { hasher.combine(ObjectIdentifier(self)) }
}

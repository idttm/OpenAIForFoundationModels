import CoreGraphics
import Foundation
import FoundationModels
import ImageIO
import Testing

@testable import OpenAIAPI
@testable import OpenAIForFoundationModels

struct ImageEncodingTests {
  @Test("A large image is sent bounded, as JPEG")
  func largeImageIsBoundedJPEG() throws {
    let encoding = isolated(OpenAIImageEncoding())
    let url = try OpenAIImageEncoder.dataURL(
      for: makeImage(width: 3000, height: 2000),
      orientation: .up,
      encoding: encoding
    )
    let decoded = try decode(url, prefix: "data:image/jpeg;base64,")
    #expect(max(decoded.width, decoded.height) == 1568)
    #expect(decoded.width == 1568)
    #expect(decoded.height == 1045)
  }

  @Test("A tighter long edge is honoured, JPEG forced by pngMaxLongEdge 0")
  func customLongEdge() throws {
    let encoding = isolated(
      OpenAIImageEncoding(maxLongEdge: 512, jpegQuality: 0.6, pngMaxLongEdge: 0))
    let url = try OpenAIImageEncoder.dataURL(
      for: makeImage(width: 1200, height: 1600),
      orientation: .up,
      encoding: encoding
    )
    let decoded = try decode(url, prefix: "data:image/jpeg;base64,")
    #expect(decoded.width == 384)
    #expect(decoded.height == 512)
  }

  @Test("A small image is not enlarged and stays PNG")
  func smallImageIsNotEnlarged() throws {
    let encoding = isolated(OpenAIImageEncoding(maxLongEdge: 768))
    let url = try OpenAIImageEncoder.dataURL(
      for: makeImage(width: 300, height: 200),
      orientation: .up,
      encoding: encoding
    )
    let decoded = try decode(url, prefix: "data:image/png;base64,")
    #expect(decoded.width == 300)
    #expect(decoded.height == 200)
  }

  @Test("Orientation is applied once, before the resize")
  func orientationAppliedOnce() throws {
    let encoding = isolated(OpenAIImageEncoding(maxLongEdge: 100))
    let url = try OpenAIImageEncoder.dataURL(
      for: makeImage(width: 400, height: 200),
      orientation: .right,
      encoding: encoding
    )
    // A 400 × 200 image rotated a quarter turn is 200 × 400; a second
    // rotation would make it landscape again.
    let decoded = try decode(url, prefix: "data:image/png;base64,")
    #expect(decoded.width == 50)
    #expect(decoded.height == 100)
  }

  @Test("The cache returns the same bytes without encoding again")
  func cacheReturnsSameBytes() throws {
    let cache = OpenAIImageEncodingCache()
    var encoding = OpenAIImageEncoding(maxLongEdge: 640, jpegQuality: 0.6)
    encoding.cache = cache
    let image = makeImage(width: 1000, height: 800)

    let first = try OpenAIImageEncoder.dataURL(for: image, orientation: .up, encoding: encoding)
    let second = try OpenAIImageEncoder.dataURL(for: image, orientation: .up, encoding: encoding)
    #expect(first == second)
    #expect(cache.encodeCount == 1)
    #expect(cache.hitCount == 1)

    // Other settings are another entry.
    var smaller = encoding
    smaller.maxLongEdge = 320
    let third = try OpenAIImageEncoder.dataURL(for: image, orientation: .up, encoding: smaller)
    #expect(third != first)
    #expect(cache.encodeCount == 2)
  }

  @Test("Two images that differ only in palette or colour space are two cache entries")
  func cacheKeysTheColourInterpretation() throws {
    let cache = OpenAIImageEncodingCache()
    var encoding = OpenAIImageEncoding(maxLongEdge: 768, format: .png)
    encoding.cache = cache

    // The same index bytes read through two palettes are two different pictures.
    let grey = makeIndexed(palette: [0, 0, 0, 255, 255, 255])
    let colour = makeIndexed(palette: [255, 0, 0, 0, 0, 255])
    #expect(digest(grey, encoding) != digest(colour, encoding))
    let first = try OpenAIImageEncoder.dataURL(for: grey, orientation: .up, encoding: encoding)
    let second = try OpenAIImageEncoder.dataURL(for: colour, orientation: .up, encoding: encoding)
    #expect(first != second, "the second palette was sent with the first image's colours")
    #expect(cache.encodeCount == 2)
    #expect(cache.hitCount == 0)

    // The same RGB bytes in sRGB and in Display P3.
    let srgb = makeImage(
      width: 64, height: 64, space: try #require(CGColorSpace(name: CGColorSpace.sRGB)))
    let p3 = makeImage(
      width: 64, height: 64, space: try #require(CGColorSpace(name: CGColorSpace.displayP3)))
    #expect(digest(srgb, encoding) != digest(p3, encoding))
    _ = try OpenAIImageEncoder.dataURL(for: srgb, orientation: .up, encoding: encoding)
    _ = try OpenAIImageEncoder.dataURL(for: p3, orientation: .up, encoding: encoding)
    #expect(cache.encodeCount == 4)
    #expect(cache.hitCount == 0)

    // The same image again is still one entry.
    let again = try OpenAIImageEncoder.dataURL(for: grey, orientation: .up, encoding: encoding)
    #expect(again == first)
    #expect(cache.hitCount == 1)
  }

  @Test("detail reaches the request's input_image part")
  func detailReachesRequest() throws {
    let image = Transcript.ImageAttachment(makeImage(width: 64, height: 64))
    let prompt = Transcript.Entry.prompt(
      Transcript.Prompt(
        segments: [Fixture.text("What is this?"), .attachment(.init(content: .image(image)))],
        options: GenerationOptions()
      )
    )
    let options = OpenAIRequestOptions(
      images: isolated(OpenAIImageEncoding(maxLongEdge: 512, detail: .low))
    )
    let built = try RequestBuilder.build(
      from: Fixture.request([prompt]),
      model: OpenAIModel(id: "gpt-4o-mini"),
      strictCapabilities: false,
      options: options
    )
    let details = built.request.input.flatMap { item -> [String?] in
      guard case .message(_, .parts(let parts)) = item else { return [] }
      return parts.compactMap {
        if case .imageURL(_, let detail) = $0 { return detail }
        return nil
      }
    }
    #expect(details == ["low"])

    // No detail set: none is sent.
    let plain = try RequestBuilder.inputContent(
      from: [.attachment(.init(content: .image(image)))],
      images: isolated(OpenAIImageEncoding())
    )
    guard case .parts(let parts) = plain, case .imageURL(_, let detail) = parts.first else {
      Issue.record("Expected an input_image part.")
      return
    }
    #expect(detail == nil)
  }

  @Test("The default is bounded; original keeps full-size PNG")
  func defaults() {
    #expect(OpenAIRequestOptions.default.images.maxLongEdge == 1568)
    #expect(OpenAIRequestOptions.default.images.detail == nil)
    #expect(OpenAIImageEncoding.original.maxLongEdge == nil)
    #expect(OpenAIImageEncoding.original.format == .png)
  }

  // MARK: The request bound

  @Test("Over maxRequestBytes the image is left out and its label stands in; the body fits")
  func boundLeavesImageOutWithItsLabel() throws {
    let limit = 4_000
    let built = try build(
      [
        prompt(
          "What is this?", images: [(makeNoise(width: 200, height: 200), "[photo 1: a red square]")]
        )
      ],
      encoding: OpenAIImageEncoding(maxLongEdge: nil, format: .png, maxRequestBytes: limit)
    )
    #expect(imageCount(built.request) == 0)
    #expect(texts(built.request).contains("[photo 1: a red square]"))
    #expect(try RequestBuilder.bodyBytes(built.request) <= limit)
  }

  @Test("An image without a label is replaced by omittedImageText")
  func boundUsesTheDefaultText() throws {
    let built = try build(
      [prompt("What is this?", images: [(makeNoise(width: 200, height: 200), nil)])],
      encoding: OpenAIImageEncoding(
        maxLongEdge: nil, format: .png, maxRequestBytes: 4_000, omittedImageText: "[no image]")
    )
    #expect(imageCount(built.request) == 0)
    #expect(texts(built.request).contains("[no image]"))
  }

  @Test("Within maxRequestBytes, or with no bound, the image is sent")
  func boundKeepsAFittingImage() throws {
    let entries = [
      prompt("What is this?", images: [(makeNoise(width: 200, height: 200), "[photo 1]")])
    ]
    let wide = try build(
      entries,
      encoding: OpenAIImageEncoding(maxLongEdge: nil, format: .png, maxRequestBytes: 10_000_000))
    #expect(imageCount(wide.request) == 1)
    #expect(!texts(wide.request).contains("[photo 1]"))
    let unbounded = try build(
      entries, encoding: OpenAIImageEncoding(maxLongEdge: nil, format: .png))
    #expect(imageCount(unbounded.request) == 1)
  }

  @Test("The oldest image goes first; a newer one that fits stays")
  func boundLeavesTheOldestOutFirst() throws {
    let built = try build(
      [
        prompt("Look at this.", images: [(makeNoise(width: 200, height: 200), "[photo 1]")]),
        Fixture.response("A gradient."),
        prompt("And this one?", images: [(makeImage(width: 2, height: 2), "[photo 2]")]),
      ],
      encoding: OpenAIImageEncoding(maxLongEdge: nil, format: .png, maxRequestBytes: 4_000)
    )
    #expect(imageCount(built.request) == 1)
    #expect(texts(built.request).contains("[photo 1]"))
    #expect(!texts(built.request).contains("[photo 2]"))
  }

  @Test("Text alone over the bound: every image is left out and the request is still built")
  func boundTextAloneOver() throws {
    let built = try build(
      [
        prompt(
          String(repeating: "a", count: 6_000),
          images: [(makeImage(width: 2, height: 2), "[photo 1]")])
      ],
      encoding: OpenAIImageEncoding(maxLongEdge: nil, format: .png, maxRequestBytes: 4_000)
    )
    #expect(imageCount(built.request) == 0)
    #expect(texts(built.request).contains("[photo 1]"))
  }

  // MARK: Helpers

  /// An opaque bitmap of pseudo-random pixels: it does not compress, so its PNG is large (about 160 KB at 200 × 200).
  private func makeNoise(width: Int, height: Int) -> CGImage {
    var state: UInt32 = 2_463_534_242
    var bytes = [UInt8](repeating: 255, count: width * height * 4)
    for index in bytes.indices where index % 4 != 3 {
      state ^= state << 13
      state ^= state >> 17
      state ^= state << 5
      bytes[index] = UInt8(truncatingIfNeeded: state)
    }
    let provider = CGDataProvider(data: Data(bytes) as CFData)!
    return CGImage(
      width: width,
      height: height,
      bitsPerComponent: 8,
      bitsPerPixel: 32,
      bytesPerRow: width * 4,
      space: CGColorSpaceCreateDeviceRGB(),
      bitmapInfo: CGBitmapInfo(rawValue: CGImageAlphaInfo.noneSkipLast.rawValue),
      provider: provider,
      decode: nil,
      shouldInterpolate: false,
      intent: .defaultIntent
    )!
  }

  private func prompt(_ text: String, images: [(CGImage, String?)]) -> Transcript.Entry {
    let parts: [Transcript.Segment] = images.map { image, label in
      .attachment(
        Transcript.AttachmentSegment(
          content: .image(Transcript.ImageAttachment(image)), label: label))
    }
    return .prompt(
      Transcript.Prompt(segments: [Fixture.text(text)] + parts, options: GenerationOptions()))
  }

  private func build(_ entries: [Transcript.Entry], encoding: OpenAIImageEncoding) throws
    -> RequestBuilder.Built
  {
    try RequestBuilder.build(
      from: Fixture.request(entries),
      model: OpenAIModel(id: "gpt-4o-mini"),
      strictCapabilities: false,
      options: OpenAIRequestOptions(images: isolated(encoding))
    )
  }

  private func parts(_ request: OpenAIResponseRequest) -> [OpenAIInputContentPart] {
    request.input.flatMap { item -> [OpenAIInputContentPart] in
      guard case .message(_, .parts(let parts)) = item else { return [] }
      return parts
    }
  }

  private func imageCount(_ request: OpenAIResponseRequest) -> Int {
    parts(request).filter {
      if case .imageURL = $0 { return true }
      return false
    }.count
  }

  private func texts(_ request: OpenAIResponseRequest) -> [String] {
    parts(request).compactMap(\.textValue)
  }

  private func isolated(_ encoding: OpenAIImageEncoding) -> OpenAIImageEncoding {
    var copy = encoding
    copy.cache = OpenAIImageEncodingCache()
    return copy
  }

  private func digest(_ image: CGImage, _ encoding: OpenAIImageEncoding) -> Data? {
    OpenAIImageEncoder.digest(of: image, orientation: .up, encoding: encoding)
  }

  /// An 8 × 8 indexed bitmap of alternating indexes 0 and 1, read through `palette` (RGB triples).
  private func makeIndexed(palette: [UInt8]) -> CGImage {
    let size = 8
    let bytes = (0..<(size * size)).map { UInt8($0 % 2) }
    let space = CGColorSpace(
      indexedBaseSpace: CGColorSpaceCreateDeviceRGB(), last: palette.count / 3 - 1,
      colorTable: palette)!
    let provider = CGDataProvider(data: Data(bytes) as CFData)!
    return CGImage(
      width: size,
      height: size,
      bitsPerComponent: 8,
      bitsPerPixel: 8,
      bytesPerRow: size,
      space: space,
      bitmapInfo: CGBitmapInfo(rawValue: CGImageAlphaInfo.none.rawValue),
      provider: provider,
      decode: nil,
      shouldInterpolate: false,
      intent: .defaultIntent
    )!
  }

  /// An opaque bitmap with a gradient, so JPEG and PNG have real content.
  private func makeImage(
    width: Int, height: Int, space: CGColorSpace = CGColorSpaceCreateDeviceRGB()
  ) -> CGImage {
    var bytes = [UInt8](repeating: 255, count: width * height * 4)
    for y in 0..<height {
      for x in 0..<width {
        let offset = (y * width + x) * 4
        bytes[offset] = UInt8(x % 256)
        bytes[offset + 1] = UInt8(y % 256)
        bytes[offset + 2] = UInt8((x + y) % 256)
      }
    }
    let provider = CGDataProvider(data: Data(bytes) as CFData)!
    return CGImage(
      width: width,
      height: height,
      bitsPerComponent: 8,
      bitsPerPixel: 32,
      bytesPerRow: width * 4,
      space: space,
      bitmapInfo: CGBitmapInfo(rawValue: CGImageAlphaInfo.noneSkipLast.rawValue),
      provider: provider,
      decode: nil,
      shouldInterpolate: false,
      intent: .defaultIntent
    )!
  }

  private func decode(_ dataURL: String, prefix: String) throws -> CGImage {
    #expect(dataURL.hasPrefix(prefix))
    let data = try #require(Data(base64Encoded: String(dataURL.dropFirst(prefix.count))))
    let source = try #require(CGImageSourceCreateWithData(data as CFData, nil))
    return try #require(CGImageSourceCreateImageAtIndex(source, 0, nil))
  }
}

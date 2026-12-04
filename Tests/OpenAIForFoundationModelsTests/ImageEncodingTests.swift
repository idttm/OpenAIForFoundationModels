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
    let encoding = isolated(OpenAIImageEncoding(maxLongEdge: 512, jpegQuality: 0.6, pngMaxLongEdge: 0))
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

  // MARK: Helpers

  private func isolated(_ encoding: OpenAIImageEncoding) -> OpenAIImageEncoding {
    var copy = encoding
    copy.cache = OpenAIImageEncodingCache()
    return copy
  }

  /// An opaque bitmap with a gradient, so JPEG and PNG have real content.
  private func makeImage(width: Int, height: Int) -> CGImage {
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
      space: CGColorSpaceCreateDeviceRGB(),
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

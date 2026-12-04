import CoreGraphics
import Foundation
import FoundationModels
import ImageIO
import OpenAIAPI
import UniformTypeIdentifiers

extension RequestBuilder {
  static func text(
    of segments: [Transcript.Segment],
    separator: String = "\n"
  ) -> String {
    segments.compactMap {
      switch $0 {
      case .text(let value):
        value.content
      case .structure(let value):
        value.content.jsonString
      case .attachment:
        nil
      @unknown default:
        nil
      }
    }
    .joined(separator: separator)
  }

  /// User input content: plain text, or parts when images are present. A
  /// data attachment of plain text or JSON is sent as text; any other
  /// attachment content throws `unsupportedTranscriptContent` naming `entry`.
  static func inputContent(
    from segments: [Transcript.Segment],
    entry: Transcript.Entry? = nil
  ) throws -> InputContent {
    var parts: [InputContentPart] = []
    var plain = ""

    for segment in segments {
      switch segment {
      case .text(let value) where !value.content.isEmpty:
        parts.append(.text(value.content))
        plain += value.content
      case .text:
        break
      case .structure(let value):
        let json = value.content.jsonString
        parts.append(.text(json))
        plain += json
      case .attachment(let attachment):
        switch attachment.content {
        case .image(let image):
          parts.append(
            .imageURL(
              try imageDataURL(
                cgImage: image.cgImage,
                orientation: image.orientation
              ),
              detail: nil
            )
          )
        #if canImport(FoundationModels, _version: 2.1.14)
          // `Transcript.Attachment.data` exists from the 27.2 SDKs.
          case .data:
            let value = try dataAttachmentText(attachment.content, entry: entry)
            if !value.isEmpty {
              parts.append(.text(value))
              plain += value
            }
        #endif
        @unknown default:
          throw ErrorMapper.unsupportedTranscriptContent(
            entry.map { [$0] } ?? [],
            "The prompt holds an attachment kind this package cannot send to OpenAI."
          )
        }
      @unknown default:
        break
      }
    }

    let hasImage = parts.contains {
      if case .imageURL = $0 { return true }
      return false
    }
    return hasImage ? .parts(parts) : .text(plain)
  }

  // MARK: - Data entries and attachments (27.2 SDKs)

  /// `content` as text when `contentType` is plain text or JSON and the bytes
  /// are UTF-8; `nil` otherwise.
  static func dataText(contentType: UTType, content: Data) -> String? {
    guard contentType.conforms(to: .plainText) || contentType.conforms(to: .json) else {
      return nil
    }
    return String(data: content, encoding: .utf8)
  }

  #if canImport(FoundationModels, _version: 2.1.14)
    /// The text of a `.data` transcript entry (plain text or JSON), or `nil`
    /// for any other entry kind. Other content types throw
    /// `unsupportedTranscriptContent`.
    static func dataEntryText(_ entry: Transcript.Entry) throws -> String? {
      guard #available(iOS 27.2, macOS 27.2, visionOS 27.2, watchOS 27.2, *) else {
        throw ErrorMapper.unsupportedTranscriptContent(
          [entry], "A data entry needs OS 27.2 or later.")
      }
      guard case .data(let data) = entry else { return nil }
      guard let value = dataText(contentType: data.contentType, content: data.content) else {
        throw ErrorMapper.unsupportedTranscriptContent(
          [entry],
          "A data entry of type \(data.contentType.identifier) cannot be sent to OpenAI; "
            + "only UTF-8 plain text and JSON can."
        )
      }
      return value
    }

    /// The text of a `.data` attachment (plain text or JSON). Any other
    /// attachment throws `unsupportedTranscriptContent` naming `entry`.
    static func dataAttachmentText(
      _ attachment: Transcript.Attachment,
      entry: Transcript.Entry?
    ) throws -> String {
      let entries = entry.map { [$0] } ?? []
      guard #available(iOS 27.2, macOS 27.2, visionOS 27.2, watchOS 27.2, *) else {
        throw ErrorMapper.unsupportedTranscriptContent(
          entries, "A data attachment needs OS 27.2 or later.")
      }
      guard case .data(let data) = attachment else {
        throw ErrorMapper.unsupportedTranscriptContent(
          entries, "The prompt holds an attachment kind this package cannot send to OpenAI.")
      }
      guard let value = dataText(contentType: data.contentType, content: data.content) else {
        throw ErrorMapper.unsupportedTranscriptContent(
          entries,
          "A data attachment of type \(data.contentType.identifier) cannot be sent to OpenAI; "
            + "only UTF-8 plain text and JSON can."
        )
      }
      return value
    }
  #endif

  static func stripImages(_ item: ResponseInputItem) -> ResponseInputItem {
    guard case .message(let role, .parts(let parts)) = item else {
      return item
    }
    let text = parts.compactMap(\.textValue).joined()
    return .message(role: role, content: .text(text))
  }

  private static func imageDataURL(
    cgImage: CGImage,
    orientation: CGImagePropertyOrientation
  ) throws -> String {
    let rendered = try imageWithOrientationApplied(to: cgImage, orientation: orientation)
    let data = try pngData(from: rendered)
    return "data:image/png;base64,\(data.base64EncodedString())"
  }

  /// `image` redrawn upright, with its EXIF orientation baked into the
  /// pixels. Core Graphics only, so it is the same on every platform
  /// (watchOS has no Core Image).
  static func imageWithOrientationApplied(
    to image: CGImage,
    orientation: CGImagePropertyOrientation
  ) throws -> CGImage {
    guard orientation != .up else { return image }

    let sourceWidth = image.width
    let sourceHeight = image.height
    let swapsDimensions: Bool
    switch orientation {
    case .leftMirrored, .right, .rightMirrored, .left:
      swapsDimensions = true
    case .up, .upMirrored, .down, .downMirrored:
      swapsDimensions = false
    @unknown default:
      return image
    }

    let outputWidth = swapsDimensions ? sourceHeight : sourceWidth
    let outputHeight = swapsDimensions ? sourceWidth : sourceHeight
    let colorSpace = CGColorSpaceCreateDeviceRGB()
    let bitmapInfo = CGBitmapInfo(
      rawValue: CGBitmapInfo.byteOrder32Big.rawValue
        | CGImageAlphaInfo.premultipliedLast.rawValue
    )
    guard
      let context = CGContext(
        data: nil,
        width: outputWidth,
        height: outputHeight,
        bitsPerComponent: 8,
        bytesPerRow: outputWidth * 4,
        space: colorSpace,
        bitmapInfo: bitmapInfo.rawValue
      )
    else {
      throw OpenAIError.upstream(message: "Could not create an image orientation context.")
    }

    // These transforms map the source image's lower-left Core Graphics
    // coordinate space to the display orientation described by
    // CGImagePropertyOrientation: the continuous-coordinate form of the EXIF
    // 1–8 pixel mappings (up, up-mirrored, down, down-mirrored, transpose,
    // rotate-CW, transverse, rotate-CCW).
    let width = CGFloat(sourceWidth)
    let height = CGFloat(sourceHeight)
    let transform: CGAffineTransform
    switch orientation {
    case .upMirrored:
      transform = CGAffineTransform(a: -1, b: 0, c: 0, d: 1, tx: width, ty: 0)
    case .down:
      transform = CGAffineTransform(a: -1, b: 0, c: 0, d: -1, tx: width, ty: height)
    case .downMirrored:
      transform = CGAffineTransform(a: 1, b: 0, c: 0, d: -1, tx: 0, ty: height)
    case .leftMirrored:
      transform = CGAffineTransform(a: 0, b: -1, c: -1, d: 0, tx: height, ty: width)
    case .right:
      transform = CGAffineTransform(a: 0, b: -1, c: 1, d: 0, tx: 0, ty: width)
    case .rightMirrored:
      transform = CGAffineTransform(a: 0, b: 1, c: 1, d: 0, tx: 0, ty: 0)
    case .left:
      transform = CGAffineTransform(a: 0, b: 1, c: -1, d: 0, tx: height, ty: 0)
    case .up:
      transform = .identity
    @unknown default:
      transform = .identity
    }

    context.interpolationQuality = .none
    context.concatenate(transform)
    context.draw(image, in: CGRect(x: 0, y: 0, width: width, height: height))
    guard let oriented = context.makeImage() else {
      throw OpenAIError.upstream(message: "Could not apply image orientation.")
    }
    return oriented
  }

  private static func pngData(from image: CGImage) throws -> Data {
    let data = NSMutableData()
    guard
      let destination = CGImageDestinationCreateWithData(
        data,
        UTType.png.identifier as CFString,
        1,
        nil
      )
    else {
      throw OpenAIError.upstream(message: "Could not create a PNG encoder.")
    }
    CGImageDestinationAddImage(destination, image, nil)
    guard CGImageDestinationFinalize(destination) else {
      throw OpenAIError.upstream(message: "Could not finalize PNG encoding.")
    }
    return data as Data
  }
}

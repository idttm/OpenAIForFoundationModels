import Foundation

/// The Responses API `reasoning` request object: effort and summary.
public struct OpenAIReasoningConfig: Sendable, Hashable, Codable {
  public var effort: Effort?
  public var summary: Summary?

  public init(
    effort: Effort? = nil,
    summary: Summary? = nil
  ) {
    self.effort = effort
    self.summary = summary
  }

  public enum Effort: String, Sendable, Hashable, Codable, CaseIterable {
    case max
    case xhigh
    case high
    case medium
    case low
    case minimal
    /// `"none"`: no reasoning. Not named `none`, which Swift would read as
    /// `Optional.none` in `OpenAIReasoningConfig(effort:)` (nothing sent).
    case disabled = "none"
  }

  public enum Summary: String, Sendable, Hashable, Codable {
    case auto
    case concise
    case detailed
  }
}

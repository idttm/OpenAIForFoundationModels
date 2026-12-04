import Foundation

extension OpenAIClient {
  /// Where an ``OpenAIClient`` sends requests and how it authenticates them.
  public struct Configuration: Sendable, Hashable {
    public enum Auth: Sendable, Hashable, CustomStringConvertible, CustomDebugStringConvertible {
      /// `Authorization: Bearer <key>`.
      case apiKey(String)
      /// No credential. Use when a proxy adds auth server-side, or when the
      /// caller injects headers per request.
      case none

      /// Never contains the key.
      public var description: String {
        switch self {
        case .apiKey: "apiKey(<redacted>)"
        case .none: "none"
        }
      }

      public var debugDescription: String { description }
    }

    public var auth: Auth
    /// The API root: requests go to `<baseURL>/responses` and
    /// `<baseURL>/models`.
    public var baseURL: URL
    /// Optional OpenAI account scoping headers. These are configuration values,
    /// never accepted through untrusted per-request header maps.
    public var organizationID: String?
    public var projectID: String?

    public init(
      auth: Auth,
      baseURL: URL = URL(string: "https://api.openai.com/v1")!,
      organizationID: String? = nil,
      projectID: String? = nil
    ) {
      self.auth = auth
      self.baseURL = baseURL
      self.organizationID = organizationID
      self.projectID = projectID
    }
  }
}

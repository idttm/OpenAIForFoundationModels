import Foundation

/// Response from `GET /v1/models`.
package struct ModelsListResponse: Sendable, Decodable {
  package var data: [ModelDescriptor]
}

/// One entry of `GET /v1/models`. OpenAI's models list intentionally exposes
/// identity and ownership, not a provider capability matrix. The bridge derives conservative UI capabilities
/// separately and lets callers override them with a catalog profile.
public struct OpenAIModelDescriptor: Sendable, Hashable, Decodable {
  public var id: String
  public var object: String?
  public var created: Int?
  public var ownedBy: String?

  public init(
    id: String,
    object: String? = nil,
    created: Int? = nil,
    ownedBy: String? = nil
  ) {
    self.id = id
    self.object = object
    self.created = created
    self.ownedBy = ownedBy
  }

  private enum CodingKeys: String, CodingKey {
    case id, object, created
    case ownedBy = "owned_by"
  }
}

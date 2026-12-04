import Foundation
import OpenAIAPI

/// Shared security policy for `baseURL` selection and proxy header maps.
///
/// Used by both the executor and catalog so API keys never leave for untrusted
/// hosts and untrusted header maps cannot overwrite security-critical fields.
public enum EndpointPolicy: Sendable {
  /// Hosts allowed when using ``AuthMode/apiKey`` (key leaves the device).
  public static let trustedAPIKeyHosts: Set<String> = EndpointRule.trustedAPIKeyHosts

  /// Header names that must never be set by ``AuthMode/proxied`` maps.
  ///
  /// Matches the client-side blocked set (auth, hop-by-hop, content-type, user-agent).
  public static let protectedHeaderNames: Set<String> = HeaderSanitizer.blockedNames

  /// Validate `baseURL` for the given auth mode. The same rule as
  /// ``OpenAIClient`` applies to its own requests.
  public static func validateBaseURL(_ url: URL, for auth: AuthMode) throws {
    let sendsKey: Bool
    switch auth {
    case .apiKey: sendsKey = true
    case .proxied: sendsKey = false
    }
    guard let violation = EndpointRule.violation(of: url, sendsKey: sendsKey) else { return }
    switch violation {
    case .missingSchemeOrHost:
      throw OpenAIError.invalidEndpoint("baseURL must include scheme and host.")
    case .embeddedCredentials:
      throw OpenAIError.invalidEndpoint("baseURL must not include embedded credentials.")
    case .keyRequiresHTTPS:
      throw OpenAIError.invalidEndpoint(
        "API key auth requires an HTTPS OpenAI API base URL."
      )
    case .keyRequiresOpenAIHost:
      throw OpenAIError.invalidEndpoint(
        "API key auth only allows api.openai.com; use AuthMode.proxied for a relay."
      )
    case .relayRequiresHTTPSOrLoopback:
      throw OpenAIError.invalidEndpoint(
        "Proxy baseURL must use HTTPS (or http://localhost / 127.0.0.1 / ::1 for local relays)."
      )
    }
  }

  /// HTTPS anywhere, or HTTP only for loopback (local relay development).
  public static func isAllowedProxyURL(_ url: URL) -> Bool {
    EndpointRule.isAllowedRelayURL(url)
  }

  /// Filter proxy headers: strip CR/LF, drop protected / hop-by-hop fields.
  public static func sanitizeProxyHeaders(_ headers: [String: String]) -> [String: String] {
    HeaderSanitizer.sanitize(headers)
  }
}

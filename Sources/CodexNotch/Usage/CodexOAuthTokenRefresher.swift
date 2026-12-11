import Foundation

enum CodexTokenRefreshFailureReason: String, Equatable, Sendable {
    case expired
    case reused
    case revoked
    case invalidGrant
    case unauthorized
}

enum CodexTokenRefreshError: Error, Equatable, Sendable {
    case missingRefreshToken
    case permanent(CodexTokenRefreshFailureReason)
    case transientHTTPStatus(Int)
    case invalidResponse
    case identityMismatch
}

struct CodexOAuthRefreshContext: Equatable, Sendable {
    let refreshToken: String
    let clientID: String
    let tokenEndpoint: URL
}

struct CodexOAuthRefreshResponse: Equatable, Sendable {
    let accessToken: String
    let idToken: String?
    let refreshToken: String?
}

/// Refreshes ChatGPT/Codex OAuth credentials against OpenAI's token endpoint
/// using the exact JSON refresh-token contract implemented by `openai/codex`.
/// Never logs or persists raw tokens outside the caller's atomic storage path.
struct CodexOAuthTokenRefresher {
    static let defaultTokenEndpoint = URL(string: "https://auth.openai.com/oauth/token")!
    static let defaultClientID = "app_EMoamEEZ73f0CkXaXp7hrann"

    let session: URLSession
    let endpointOverride: URL?
    let nowProvider: () -> Date

    init(
        session: URLSession = CodexUsageClient.defaultSession,
        endpointOverride: URL? = nil,
        nowProvider: @escaping () -> Date = { .now }
    ) {
        self.session = session
        self.endpointOverride = endpointOverride
        self.nowProvider = nowProvider
    }

    static func hasRefreshToken(in data: Data) -> Bool {
        extractRefreshContext(from: data) != nil
    }

    static func isTrustedIssuerURL(_ url: URL) -> Bool {
        guard url.scheme?.lowercased() == "https",
              let host = url.host?.trimmingCharacters(in: .whitespacesAndNewlines).lowercased(),
              !host.isEmpty,
              url.user == nil,
              url.password == nil,
              url.query == nil,
              url.fragment == nil else {
            return false
        }
        return host == "openai.com" || host.hasSuffix(".openai.com")
    }

    static func extractRefreshContext(
        from data: Data,
        endpointOverride: URL? = nil
    ) -> CodexOAuthRefreshContext? {
        guard let root = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
              let tokens = root["tokens"] as? [String: Any],
              let refreshToken = nonEmpty(tokens["refresh_token"] as? String) else {
            return nil
        }

        let provenance = tokens["oauth_provenance"] as? [String: Any]
        let provenanceClientID = nonEmpty(provenance?["client_id"] as? String)
        let accessClaims = (tokens["access_token"] as? String)
            .flatMap(AccountIdentityParser.decodeJWTPayload)
        let jwtClientID = nonEmpty(accessClaims?["client_id"] as? String)
        let clientID = provenanceClientID ?? jwtClientID ?? Self.defaultClientID

        let tokenEndpoint: URL
        if let endpointOverride {
            tokenEndpoint = endpointOverride
        } else if let rawIssuer = nonEmpty(provenance?["issuer"] as? String),
                  let issuerURL = URL(string: rawIssuer),
                  isTrustedIssuerURL(issuerURL),
                  let derived = URL(string: "\(rawIssuer.trimmingCharacters(in: CharacterSet(charactersIn: "/")))/oauth/token"),
                  isTrustedIssuerURL(derived) {
            tokenEndpoint = derived
        } else {
            tokenEndpoint = Self.defaultTokenEndpoint
        }

        return CodexOAuthRefreshContext(
            refreshToken: refreshToken,
            clientID: clientID,
            tokenEndpoint: tokenEndpoint
        )
    }

    func refresh(authData: Data) async throws -> Data {
        guard let context = Self.extractRefreshContext(
            from: authData,
            endpointOverride: endpointOverride
        ) else {
            throw CodexTokenRefreshError.missingRefreshToken
        }

        var request = URLRequest(url: context.tokenEndpoint)
        request.httpMethod = "POST"
        request.cachePolicy = .reloadIgnoringLocalCacheData
        request.timeoutInterval = 30
        request.setValue("application/json", forHTTPHeaderField: "Content-Type")
        request.httpBody = try JSONEncoder().encode(
            RefreshRequestDTO(
                grantType: "refresh_token",
                clientID: context.clientID,
                refreshToken: context.refreshToken,
                refreshReason: "unauthorized_recovery"
            )
        )

        let (responseData, response) = try await session.data(for: request)
        guard let httpResponse = response as? HTTPURLResponse else {
            throw CodexTokenRefreshError.invalidResponse
        }

        guard (200...299).contains(httpResponse.statusCode) else {
            throw Self.classifyFailure(statusCode: httpResponse.statusCode, body: responseData)
        }

        let decoded: RefreshResponseDTO
        do {
            decoded = try JSONDecoder().decode(RefreshResponseDTO.self, from: responseData)
        } catch {
            throw CodexTokenRefreshError.invalidResponse
        }

        guard let accessToken = Self.nonEmpty(decoded.accessToken) else {
            throw CodexTokenRefreshError.invalidResponse
        }

        let parsed = CodexOAuthRefreshResponse(
            accessToken: accessToken,
            idToken: Self.nonEmpty(decoded.idToken),
            refreshToken: Self.nonEmpty(decoded.refreshToken)
        )
        return try Self.merging(
            response: parsed,
            into: authData,
            now: nowProvider()
        )
    }

    static func classifyFailure(
        statusCode: Int,
        body: Data
    ) -> CodexTokenRefreshError {
        let code = extractErrorCode(from: body)?.lowercased()
        switch code {
        case "refresh_token_expired":
            return .permanent(.expired)
        case "refresh_token_reused":
            return .permanent(.reused)
        case "refresh_token_invalidated", "refresh_token_revoked":
            return .permanent(.revoked)
        case "invalid_grant" where statusCode == 400:
            return .permanent(.invalidGrant)
        default:
            if statusCode == 401 {
                return .permanent(.unauthorized)
            }
            return .transientHTTPStatus(statusCode)
        }
    }

    static func merging(
        response: CodexOAuthRefreshResponse,
        into existingData: Data,
        now: Date = .now
    ) throws -> Data {
        let previousIdentity = try AccountIdentityParser.parse(existingData)
        guard var root = try? JSONSerialization.jsonObject(with: existingData) as? [String: Any],
              var tokens = root["tokens"] as? [String: Any] else {
            throw AccountError.invalidAuthFile
        }

        tokens["access_token"] = response.accessToken
        if let idToken = nonEmpty(response.idToken) {
            tokens["id_token"] = idToken
        }
        if let refreshToken = nonEmpty(response.refreshToken) {
            tokens["refresh_token"] = refreshToken
        }

        root["tokens"] = tokens
        root["last_refresh"] = formatISO8601UTC(now)

        guard JSONSerialization.isValidJSONObject(root),
              let mergedData = try? JSONSerialization.data(
                  withJSONObject: root,
                  options: [.sortedKeys, .withoutEscapingSlashes]
              ) else {
            throw CodexTokenRefreshError.invalidResponse
        }

        let updatedIdentity = try AccountIdentityParser.parse(mergedData)
        guard identitiesCompatible(previous: previousIdentity, updated: updatedIdentity) else {
            throw CodexTokenRefreshError.identityMismatch
        }
        _ = try CodexAuthReader.credentials(from: mergedData)
        return mergedData
    }

    private static func identitiesCompatible(
        previous: AccountIdentity,
        updated: AccountIdentity
    ) -> Bool {
        if let previousAccountID = previous.accountIdentifier,
           let updatedAccountID = updated.accountIdentifier {
            return previousAccountID == updatedAccountID
        }
        if let previousEmail = previous.email,
           let updatedEmail = updated.email {
            return previousEmail.caseInsensitiveCompare(updatedEmail) == .orderedSame
        }
        if previous.accountIdentifier != nil && updated.accountIdentifier == nil {
            return false
        }
        if previous.email != nil && updated.email == nil {
            return false
        }
        return true
    }

    private static func extractErrorCode(from data: Data) -> String? {
        guard let object = try? JSONSerialization.jsonObject(with: data) as? [String: Any] else {
            return nil
        }
        if let directError = nonEmpty(object["error"] as? String) {
            return directError
        }
        if let nestedError = object["error"] as? [String: Any],
           let nestedCode = nonEmpty(nestedError["code"] as? String) {
            return nestedCode
        }
        return nonEmpty(object["code"] as? String)
    }

    private static func formatISO8601UTC(_ date: Date) -> String {
        let formatter = ISO8601DateFormatter()
        formatter.timeZone = TimeZone(secondsFromGMT: 0)
        formatter.formatOptions = [.withInternetDateTime, .withFractionalSeconds]
        return formatter.string(from: date)
    }

    private static func nonEmpty(_ value: String?) -> String? {
        guard let trimmed = value?.trimmingCharacters(in: .whitespacesAndNewlines),
              !trimmed.isEmpty else {
            return nil
        }
        return trimmed
    }
}

private struct RefreshRequestDTO: Encodable {
    let grantType: String
    let clientID: String
    let refreshToken: String
    let refreshReason: String

    enum CodingKeys: String, CodingKey {
        case grantType = "grant_type"
        case clientID = "client_id"
        case refreshToken = "refresh_token"
        case refreshReason = "refresh_reason"
    }
}

private struct RefreshResponseDTO: Decodable {
    let accessToken: String?
    let idToken: String?
    let refreshToken: String?

    enum CodingKeys: String, CodingKey {
        case accessToken = "access_token"
        case idToken = "id_token"
        case refreshToken = "refresh_token"
    }
}

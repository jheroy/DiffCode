import CryptoKit
import Darwin
import Foundation
import Security

// MARK: - Auth & Error Types

enum ConnectAuthError: Error, Equatable, Sendable {
    case missingCredential
    case invalidCredential(reason: String, dpopFailureReason: String? = nil)
    case invalidRequest(reason: String)
    case insufficientScope(requiredScope: String)
    case connectApprovalPending(traceId: String, verificationCode: String?)
    case operationForbidden(reason: String)
    case internalError(reason: String)

    var httpStatus: Int {
        switch self {
        case .missingCredential, .invalidCredential:
            return 401
        case .invalidRequest:
            return 400
        case .insufficientScope, .connectApprovalPending, .operationForbidden:
            return 403
        case .internalError:
            return 500
        }
    }

    var errorPayload: ConnectAPIErrorPayload {
        let traceId = UUID().uuidString.lowercased()
        switch self {
        case .missingCredential:
            return ConnectAPIErrorPayload(
                code: "auth_invalid",
                reason: "missing_credential",
                dpopFailureReason: nil,
                requiredScope: nil,
                traceId: traceId
            )
        case let .invalidCredential(_, dpopFailureReason):
            return ConnectAPIErrorPayload(
                code: "auth_invalid",
                reason: "invalid_credential",
                dpopFailureReason: dpopFailureReason,
                requiredScope: nil,
                traceId: traceId
            )
        case let .invalidRequest(reason):
            return ConnectAPIErrorPayload(
                code: "invalid_request",
                reason: reason,
                dpopFailureReason: nil,
                requiredScope: nil,
                traceId: traceId
            )
        case let .insufficientScope(requiredScope):
            return ConnectAPIErrorPayload(
                code: "insufficient_scope",
                reason: nil,
                dpopFailureReason: nil,
                requiredScope: requiredScope,
                traceId: traceId
            )
        case let .connectApprovalPending(existingTraceId, _):
            return ConnectAPIErrorPayload(
                code: "connect_approval_pending",
                reason: nil,
                dpopFailureReason: nil,
                requiredScope: nil,
                traceId: existingTraceId
            )
        case let .operationForbidden(reason):
            return ConnectAPIErrorPayload(
                code: "operation_forbidden",
                reason: reason,
                dpopFailureReason: nil,
                requiredScope: nil,
                traceId: traceId
            )
        case let .internalError(reason):
            return ConnectAPIErrorPayload(
                code: "internal_error",
                reason: reason,
                dpopFailureReason: nil,
                requiredScope: nil,
                traceId: traceId
            )
        }
    }
}

struct ConnectAPIErrorPayload: Codable, Equatable, Sendable {
    var code: String
    var reason: String?
    var dpopFailureReason: String?
    var requiredScope: String?
    var traceId: String
}

extension ConnectAuthError {
    /// Serializes as t3code `EnvironmentAuthorizationError` for Effect RPC Failure exits.
    func rpcErrorJSON(defaultScope: String = "orchestration:read") -> JSONValue {
        let validScopes = Set(ConnectAuthConstants.standardClientScopes + ["relay:configure", "review:write"])
        let scope: String
        let message: String
        switch self {
        case let .insufficientScope(requiredScope):
            scope = validScopes.contains(requiredScope) ? requiredScope : defaultScope
            message = "This connection requires \(scope)."
        case .missingCredential:
            scope = validScopes.contains(defaultScope) ? defaultScope : "orchestration:read"
            message = "Missing connection credential."
        case let .invalidCredential(reason, dpopReason):
            scope = validScopes.contains(defaultScope) ? defaultScope : "orchestration:read"
            message = dpopReason.map { "\(reason): \($0)" } ?? "Invalid connection credential (\(reason))."
        case let .invalidRequest(reason):
            scope = validScopes.contains(defaultScope) ? defaultScope : "orchestration:read"
            message = "Invalid RPC request: \(reason)"
        case .connectApprovalPending:
            scope = validScopes.contains(defaultScope) ? defaultScope : "orchestration:read"
            message = "Device approval pending."
        case let .operationForbidden(reason):
            scope = validScopes.contains(defaultScope) ? defaultScope : "orchestration:read"
            message = "Operation forbidden: \(reason)"
        case let .internalError(reason):
            scope = validScopes.contains(defaultScope) ? defaultScope : "orchestration:read"
            message = "Internal server error: \(reason)"
        }
        return .object([
            "_tag": .string("EnvironmentAuthorizationError"),
            "message": .string(message),
            "requiredScope": .string(scope),
        ])
    }
}

// MARK: - Wire Contracts (matching t3code packages/contracts/src/auth.ts)

enum ConnectAuthConstants {
    static let pairingCodeAlphabet = Array("23456789ABCDEFGHJKLMNPQRSTUVWXYZ")
    static let pairingCodeLength = 12
    static let pairingCodeTTL: TimeInterval = 5 * 60
    static let accessTokenTTL: TimeInterval = 60 * 60 // 1 hour
    static let slidingSessionWindow: TimeInterval = 30 * 24 * 60 * 60 // 30 days
    static let tokenRotationGraceWindow: TimeInterval = 30 // 30 seconds for concurrent/retried renewal races
    static let webSocketTicketTTL: TimeInterval = 120 // 2 minutes
    static let dpopMaxClockSkewSeconds: Int64 = 300

    static let tokenExchangeGrantType = "urn:ietf:params:oauth:grant-type:token-exchange"
    static let accessTokenType = "urn:ietf:params:oauth:token-type:access_token"
    static let bootstrapTokenType = "urn:t3:params:oauth:token-type:environment-bootstrap"
    static let sessionCookieName = "t3_session"

    static let standardClientScopes: [String] = [
        "orchestration:read",
        "orchestration:operate",
        "settings:write",
        "providers:manage",
        "environment:maintain",
        "preview:operate",
        "diagnostics:read",
        "terminal:read",
        "terminal:operate",
        "source-control:write",
        "filesystem:read",
        "filesystem:write",
        "relay:read",
        "access:read",
        "access:write",
        "relay:write",
        "relay:configure",
    ]
}

extension ConnectAuthService {
    /// Upgrades persisted/renewed full-access client sessions from older builds to include newer standard
    /// scopes (`relay:configure`, `source-control:write`, `filesystem:read`) without widening restricted tokens.
    nonisolated static func upgradingStandardScopesIfNeeded(_ scopes: [String]) -> [String] {
        guard scopes.contains("access:write"),
              scopes.contains("relay:write") else {
            return scopes
        }
        var upgraded = scopes
        for required in ["relay:configure", "source-control:write", "filesystem:read"] where !upgraded.contains(required) {
            upgraded.append(required)
        }
        return upgraded
    }
}

enum ConnectSessionMethod: String, Codable, Hashable, Sendable {
    case browserSessionCookie = "browser-session-cookie"
    case bearerAccessToken = "bearer-access-token"
    case dpopAccessToken = "dpop-access-token"
}

enum ConnectWebSocketTicketUse: String, Codable, Hashable, Sendable {
    case rpc
    case media
}

struct ConnectServerAuthDescriptor: Codable, Equatable, Sendable {
    var policy: String
    var bootstrapMethods: [String]
    var sessionMethods: [String]
    var sessionCookieName: String
    var serverUpdateScope: String?
}

struct ConnectAuthSessionState: Codable, Equatable, Sendable {
    var authenticated: Bool
    var auth: ConnectServerAuthDescriptor
    var scopes: [String]?
    var permissions: [String]?
    var sessionMethod: String?
    var sessionId: String?
    var expiresAt: String?
}

struct ConnectBrowserSessionRequest: Codable, Equatable, Sendable {
    var credential: String
}

struct ConnectBrowserSessionResult: Codable, Equatable, Sendable {
    var authenticated: Bool
    var scopes: [String]
    var permissions: [String]
    var sessionMethod: String
    var expiresAt: String
}

struct ConnectTokenExchangeRequest: Codable, Equatable, Sendable {
    var grant_type: String
    var subject_token: String
    var subject_token_type: String
    var requested_token_type: String
    var scope: String?
    var client_label: String?
    var client_device_type: String?
    var client_os: String?

    /// Decodes an `application/x-www-form-urlencoded` body into `ConnectTokenExchangeRequest`.
    static func decodeFormURLEncoded(_ data: Data) throws -> ConnectTokenExchangeRequest {
        guard let raw = String(data: data, encoding: .utf8) else {
            throw ConnectAuthError.invalidRequest(reason: "invalid_form_encoding")
        }
        var fields: [String: String] = [:]
        for pair in raw.split(separator: "&", omittingEmptySubsequences: true) {
            let parts = pair.split(separator: "=", maxSplits: 1, omittingEmptySubsequences: false)
            let rawKey = String(parts[0]).replacingOccurrences(of: "+", with: " ")
            let rawValue = parts.count > 1 ? String(parts[1]).replacingOccurrences(of: "+", with: " ") : ""
            guard let key = rawKey.removingPercentEncoding,
                  let value = rawValue.removingPercentEncoding else {
                throw ConnectAuthError.invalidRequest(reason: "invalid_form_encoding")
            }
            fields[key] = value
        }
        guard let grantType = fields["grant_type"]?.trimmingCharacters(in: .whitespacesAndNewlines),
              !grantType.isEmpty,
              let subjectToken = fields["subject_token"]?.trimmingCharacters(in: .whitespacesAndNewlines),
              !subjectToken.isEmpty,
              let subjectTokenType = fields["subject_token_type"]?.trimmingCharacters(in: .whitespacesAndNewlines),
              !subjectTokenType.isEmpty,
              let requestedTokenType = fields["requested_token_type"]?.trimmingCharacters(in: .whitespacesAndNewlines),
              !requestedTokenType.isEmpty else {
            throw ConnectAuthError.invalidRequest(reason: "missing_required_fields")
        }
        return ConnectTokenExchangeRequest(
            grant_type: grantType,
            subject_token: subjectToken,
            subject_token_type: subjectTokenType,
            requested_token_type: requestedTokenType,
            scope: fields["scope"]?.trimmingCharacters(in: .whitespacesAndNewlines).nilIfEmpty,
            client_label: fields["client_label"]?.trimmingCharacters(in: .whitespacesAndNewlines).nilIfEmpty,
            client_device_type: fields["client_device_type"]?.trimmingCharacters(in: .whitespacesAndNewlines).nilIfEmpty,
            client_os: fields["client_os"]?.trimmingCharacters(in: .whitespacesAndNewlines).nilIfEmpty
        )
    }
}

struct ConnectAccessTokenResult: Codable, Equatable, Sendable {
    var access_token: String
    var issued_token_type: String
    var token_type: String
    var expires_in: Int
    var scope: String
}

struct ConnectWebSocketTicketResult: Codable, Equatable, Sendable {
    var ticket: String
    var expiresAt: String
}

struct ConnectPairingCredentialResult: Codable, Equatable, Sendable {
    var id: String
    var credential: String
    var label: String?
    var expiresAt: String
    var purpose: String?
    var access: String?
}

struct ConnectApproveDeviceRequest: Codable, Equatable, Sendable {
    var pairingLinkId: String
}

struct ConnectApproveDeviceResult: Codable, Equatable, Sendable {
    var approved: Bool
}

struct ConnectRevokeDeviceRequest: Codable, Equatable, Sendable {
    var proofKeyThumbprint: String
}

struct ConnectRevokeDeviceResult: Codable, Equatable, Sendable {
    var revoked: Bool
}

struct ConnectAuthenticatedPrincipal: Equatable, Sendable {
    var sessionId: String
    var subject: String
    var method: ConnectSessionMethod
    var scopes: Set<String>
    var proofKeyThumbprint: String?
    var expiresAt: Date
}

struct ConnectHTTPResponsePayload: Sendable {
    var status: Int
    var headers: [String: String]
    var body: Data
}

// MARK: - DPoP (RFC 9449) & Base64URL Utilities

enum ConnectBase64URL {
    static func encode(_ data: Data) -> String {
        data.base64EncodedString()
            .replacingOccurrences(of: "+", with: "-")
            .replacingOccurrences(of: "/", with: "_")
            .replacingOccurrences(of: "=", with: "")
    }

    static func decode(_ string: String) -> Data? {
        var base64 = string
            .replacingOccurrences(of: "-", with: "+")
            .replacingOccurrences(of: "_", with: "/")
        let remainder = base64.count % 4
        if remainder > 0 {
            base64.append(String(repeating: "=", count: 4 - remainder))
        }
        return Data(base64Encoded: base64)
    }
}

struct ConnectDPoPJWK: Codable, Equatable, Sendable {
    var kty: String
    var crv: String
    var x: String
    var y: String?
    var d: String?
}

struct ConnectDPoPHeader: Codable, Equatable, Sendable {
    var typ: String
    var alg: String
    var jwk: ConnectDPoPJWK
}

struct ConnectDPoPPayload: Codable, Equatable, Sendable {
    var htm: String
    var htu: String
    var jti: String
    var iat: Int64
    var ath: String?
}

struct ConnectDPoPVerifiedProof: Equatable, Sendable {
    var thumbprint: String
    var jti: String
    var iat: Int64
}

enum ConnectDPoPVerifier {
    /// Computes the RFC 7638 JWK thumbprint for EC P-256 (`ES256`) or OKP Ed25519 (`EdDSA`).
    static func computeJWKThumbprint(_ jwk: ConnectDPoPJWK) throws -> String {
        let canonicalJSON: String
        if jwk.kty == "EC", jwk.crv == "P-256", let y = jwk.y, !jwk.x.isEmpty, !y.isEmpty {
            canonicalJSON = "{\"crv\":\"\(escapeJSON(jwk.crv))\",\"kty\":\"\(escapeJSON(jwk.kty))\",\"x\":\"\(escapeJSON(jwk.x))\",\"y\":\"\(escapeJSON(y))\"}"
        } else if jwk.kty == "OKP", jwk.crv == "Ed25519", !jwk.x.isEmpty {
            canonicalJSON = "{\"crv\":\"\(escapeJSON(jwk.crv))\",\"kty\":\"\(escapeJSON(jwk.kty))\",\"x\":\"\(escapeJSON(jwk.x))\"}"
        } else {
            throw ConnectAuthError.invalidCredential(reason: "invalid_credential", dpopFailureReason: "invalid_proof")
        }
        let digest = SHA256.hash(data: Data(canonicalJSON.utf8))
        return ConnectBase64URL.encode(Data(digest))
    }

    /// Computes RFC 9449 `ath` = base64url(SHA-256(ASCII(accessToken))).
    static func computeAccessTokenHash(_ token: String) -> String {
        let digest = SHA256.hash(data: Data(token.utf8))
        return ConnectBase64URL.encode(Data(digest))
    }

    /// Strips query and fragment components per RFC 9449 Section 4.2 (`htu`), normalizing scheme, host, and default port.
    static func normalizeHTU(_ rawURL: String) -> String? {
        let trimmed = rawURL.trimmingCharacters(in: .whitespacesAndNewlines)
        guard var components = URLComponents(string: trimmed),
              let scheme = components.scheme?.lowercased(),
              !scheme.isEmpty,
              let encodedHost = components.percentEncodedHost,
              !encodedHost.isEmpty else {
            return nil
        }
        components.scheme = scheme
        components.percentEncodedHost = encodedHost.lowercased()
        if (scheme == "http" && components.port == 80) || (scheme == "https" && components.port == 443) {
            components.port = nil
        }
        components.percentEncodedQuery = nil
        components.percentEncodedFragment = nil
        if components.percentEncodedPath.isEmpty {
            components.percentEncodedPath = "/"
        }
        return components.string
    }

    static func verify(
        proof: String?,
        method: String,
        url: String,
        now: Date = Date(),
        expectedThumbprint: String? = nil,
        expectedAccessToken: String? = nil,
        maxSkewSeconds: Int64 = ConnectAuthConstants.dpopMaxClockSkewSeconds
    ) throws -> ConnectDPoPVerifiedProof {
        guard let proof = proof?.trimmingCharacters(in: .whitespacesAndNewlines), !proof.isEmpty else {
            throw ConnectAuthError.invalidCredential(reason: "invalid_credential", dpopFailureReason: "invalid_proof")
        }
        let parts = proof.split(separator: ".", omittingEmptySubsequences: false)
        guard parts.count == 3, !parts[0].isEmpty, !parts[1].isEmpty, !parts[2].isEmpty else {
            throw ConnectAuthError.invalidCredential(reason: "invalid_credential", dpopFailureReason: "invalid_proof")
        }
        let headerPart = String(parts[0])
        let payloadPart = String(parts[1])
        let sigPart = String(parts[2])

        guard let headerData = ConnectBase64URL.decode(headerPart),
              let payloadData = ConnectBase64URL.decode(payloadPart),
              let signatureData = ConnectBase64URL.decode(sigPart),
              let header = try? JSONDecoder().decode(ConnectDPoPHeader.self, from: headerData),
              let payload = try? JSONDecoder().decode(ConnectDPoPPayload.self, from: payloadData) else {
            throw ConnectAuthError.invalidCredential(reason: "invalid_credential", dpopFailureReason: "invalid_proof")
        }

        guard header.typ.lowercased() == "dpop+jwt",
              header.jwk.d == nil,
              !payload.jti.isEmpty,
              !payload.htm.isEmpty,
              !payload.htu.isEmpty else {
            throw ConnectAuthError.invalidCredential(reason: "invalid_credential", dpopFailureReason: "invalid_proof")
        }

        let thumbprint = try computeJWKThumbprint(header.jwk)
        if let expectedThumbprint, thumbprint != expectedThumbprint {
            throw ConnectAuthError.invalidCredential(reason: "invalid_credential", dpopFailureReason: "key_mismatch")
        }

        guard payload.htm.uppercased() == method.uppercased() else {
            throw ConnectAuthError.invalidCredential(reason: "invalid_credential", dpopFailureReason: "request_mismatch")
        }

        guard let normalizedRequestHTU = normalizeHTU(url),
              let normalizedProofHTU = normalizeHTU(payload.htu) ?? Optional(payload.htu),
              normalizedProofHTU == normalizedRequestHTU else {
            throw ConnectAuthError.invalidCredential(reason: "invalid_credential", dpopFailureReason: "request_mismatch")
        }

        if let expectedAccessToken {
            let expectedAth = computeAccessTokenHash(expectedAccessToken)
            guard payload.ath == expectedAth else {
                throw ConnectAuthError.invalidCredential(reason: "invalid_credential", dpopFailureReason: "token_mismatch")
            }
        }

        let signingInput = Data("\(headerPart).\(payloadPart)".utf8)
        let signatureValid: Bool
        switch header.alg {
        case "ES256":
            guard header.jwk.kty == "EC",
                  header.jwk.crv == "P-256",
                  let xData = ConnectBase64URL.decode(header.jwk.x),
                  let yString = header.jwk.y,
                  let yData = ConnectBase64URL.decode(yString),
                  xData.count == 32,
                  yData.count == 32,
                  let publicKey = try? P256.Signing.PublicKey(x963Representation: Data([0x04]) + xData + yData),
                  let signature = try? P256.Signing.ECDSASignature(rawRepresentation: signatureData) else {
                throw ConnectAuthError.invalidCredential(reason: "invalid_credential", dpopFailureReason: "invalid_proof")
            }
            signatureValid = publicKey.isValidSignature(signature, for: signingInput)
        case "EdDSA":
            guard header.jwk.kty == "OKP",
                  header.jwk.crv == "Ed25519",
                  let xData = ConnectBase64URL.decode(header.jwk.x),
                  let publicKey = try? Curve25519.Signing.PublicKey(rawRepresentation: xData) else {
                throw ConnectAuthError.invalidCredential(reason: "invalid_credential", dpopFailureReason: "invalid_proof")
            }
            signatureValid = publicKey.isValidSignature(signatureData, for: signingInput)
        default:
            throw ConnectAuthError.invalidCredential(reason: "invalid_credential", dpopFailureReason: "invalid_proof")
        }

        guard signatureValid else {
            throw ConnectAuthError.invalidCredential(reason: "invalid_credential", dpopFailureReason: "invalid_proof")
        }

        let nowSeconds = Int64(now.timeIntervalSince1970.rounded(.down))
        let skew = max(0, maxSkewSeconds)
        let (minAllowed, minOverflow) = nowSeconds.subtractingReportingOverflow(skew)
        let (maxAllowed, maxOverflow) = nowSeconds.addingReportingOverflow(skew)
        let lowerBound = minOverflow ? Int64.min : minAllowed
        let upperBound = maxOverflow ? Int64.max : maxAllowed
        if payload.iat < lowerBound || payload.iat > upperBound {
            throw ConnectAuthError.invalidCredential(reason: "invalid_credential", dpopFailureReason: "time_window")
        }

        return ConnectDPoPVerifiedProof(thumbprint: thumbprint, jti: payload.jti, iat: payload.iat)
    }

    private static func escapeJSON(_ s: String) -> String {
        s.replacingOccurrences(of: "\\", with: "\\\\")
            .replacingOccurrences(of: "\"", with: "\\\"")
    }
}

// MARK: - ConnectAuthService

struct ConnectRevocationEvent: Sendable {
    var proofKeyThumbprint: String
    var revokedSessionIDs: Set<String>
}

actor ConnectAuthService {
    private static let keychainService = "com.nanshanbei.DiffCode.connect-host-key"
    private static let minPurgeInterval: TimeInterval = 30.0
    private static let maxConsumedDPoPJTIs = 4_096
    private static let maxPairingCredentials = 64
    private static let maxWebSocketTickets = 256
    private static let maxRecentlyRotatedTokens = 256

    private struct StoredPairingCredential: Sendable {
        var id: String
        var code: String
        var label: String?
        var scopes: [String]
        var createdAt: Date
        var expiresAt: Date
        var requiresConnectApproval: Bool
        var isCloudConnect: Bool
        var pendingProofKeyThumbprint: String?
        var approvedProofKeyThumbprint: String?
        var pendingDeviceName: String?
        var pendingPlatform: String?
        var pendingVerificationCode: String?
        var consumed: Bool
    }

    private struct StoredSession: Codable, Sendable {
        var sessionId: String
        var tokenHash: String
        var subject: String
        var method: ConnectSessionMethod
        var scopes: [String]
        var proofKeyThumbprint: String?
        var issuedAt: Date
        var expiresAt: Date
        var renewalWindowExpiresAt: Date?
        var lastConnectedAt: Date?

        private enum CodingKeys: String, CodingKey {
            case sessionId, tokenHash, token, subject, method, scopes, proofKeyThumbprint
            case issuedAt, expiresAt, renewalWindowExpiresAt, lastConnectedAt
        }

        init(
            sessionId: String,
            tokenHash: String,
            subject: String,
            method: ConnectSessionMethod,
            scopes: [String],
            proofKeyThumbprint: String?,
            issuedAt: Date,
            expiresAt: Date,
            renewalWindowExpiresAt: Date?,
            lastConnectedAt: Date?
        ) {
            self.sessionId = sessionId
            self.tokenHash = tokenHash
            self.subject = subject
            self.method = method
            self.scopes = scopes
            self.proofKeyThumbprint = proofKeyThumbprint
            self.issuedAt = issuedAt
            self.expiresAt = expiresAt
            self.renewalWindowExpiresAt = renewalWindowExpiresAt
            self.lastConnectedAt = lastConnectedAt
        }

        init(from decoder: Decoder) throws {
            let c = try decoder.container(keyedBy: CodingKeys.self)
            self.sessionId = try c.decode(String.self, forKey: .sessionId)
            if let hash = try c.decodeIfPresent(String.self, forKey: .tokenHash), !hash.isEmpty {
                self.tokenHash = hash
            } else if let legacyPlain = try c.decodeIfPresent(String.self, forKey: .token), !legacyPlain.isEmpty {
                self.tokenHash = ConnectAuthService.hashToken(legacyPlain)
            } else {
                throw DecodingError.keyNotFound(
                    CodingKeys.tokenHash,
                    DecodingError.Context(codingPath: decoder.codingPath, debugDescription: "Missing tokenHash/token")
                )
            }
            self.subject = try c.decode(String.self, forKey: .subject)
            self.method = try c.decode(ConnectSessionMethod.self, forKey: .method)
            self.scopes = try c.decode([String].self, forKey: .scopes)
            self.proofKeyThumbprint = try c.decodeIfPresent(String.self, forKey: .proofKeyThumbprint)
            self.issuedAt = try c.decode(Date.self, forKey: .issuedAt)
            self.expiresAt = try c.decode(Date.self, forKey: .expiresAt)
            self.renewalWindowExpiresAt = try c.decodeIfPresent(Date.self, forKey: .renewalWindowExpiresAt)
            self.lastConnectedAt = try c.decodeIfPresent(Date.self, forKey: .lastConnectedAt)
        }

        func encode(to encoder: Encoder) throws {
            var c = encoder.container(keyedBy: CodingKeys.self)
            try c.encode(sessionId, forKey: .sessionId)
            try c.encode(tokenHash, forKey: .tokenHash)
            try c.encode(subject, forKey: .subject)
            try c.encode(method, forKey: .method)
            try c.encode(scopes, forKey: .scopes)
            try c.encodeIfPresent(proofKeyThumbprint, forKey: .proofKeyThumbprint)
            try c.encode(issuedAt, forKey: .issuedAt)
            try c.encode(expiresAt, forKey: .expiresAt)
            try c.encodeIfPresent(renewalWindowExpiresAt, forKey: .renewalWindowExpiresAt)
            try c.encodeIfPresent(lastConnectedAt, forKey: .lastConnectedAt)
        }
    }

    private struct StoredWebSocketTicket: Sendable {
        var ticket: String
        var sessionId: String
        var use: ConnectWebSocketTicketUse?
        var proofKeyThumbprint: String?
        var expiresAt: Date
    }

    private struct RecentlyRotatedToken: Sendable {
        var sessionId: String
        var proofKeyThumbprint: String
        var replacementRawToken: String
        var graceExpiresAt: Date
    }

    private struct PersistedKeyState: Codable, Sendable {
        var environmentID: String
        var privateKeyBase64: String?
        var privateKeyStoredInKeychain: Bool?
        var approvedDevices: [ConnectedClientDevice]
        var sessions: [StoredSession]?
    }

    let environmentID: String
    private let hostSigningKey: Curve25519.Signing.PrivateKey
    private let stateFileURL: URL?
    private let hostKeyFileURL: URL?
    private let useKeychainForHostKey: Bool
    private var keyStoredInKeychain: Bool
    private let canPersistState: Bool

    private var pairingCredentials: [String: StoredPairingCredential] = [:] // keyed by code
    private var sessionsByTokenHash: [String: StoredSession] = [:]
    private var recentlyRotatedTokens: [String: RecentlyRotatedToken] = [:] // keyed by hash of prior token
    private var webSocketTickets: [String: StoredWebSocketTicket] = [:]
    private var approvedDevicesByThumbprint: [String: ConnectedClientDevice] = [:]
    private var consumedDPoPJTIs: [String: Date] = [:]
    private var lastPurgeAt: Date = .distantPast
    private var revocationObservers: [UUID: @Sendable (ConnectRevocationEvent) async -> Void] = [:]

    init(
        environmentID: String? = nil,
        storageDirectory: URL? = nil,
        persistToDisk: Bool = true
    ) {
        let isRunningTests = ProcessInfo.processInfo.environment["XCTestConfigurationFilePath"] != nil
        if persistToDisk {
            let dir = storageDirectory ?? Self.defaultStorageDirectory()
            let fileURL = dir.appendingPathComponent("connect-auth-state.json")
            let keyFileURL = dir.appendingPathComponent("connect-host-key")
            let keychainEligible = (storageDirectory == nil) && !isRunningTests
            self.stateFileURL = fileURL
            self.hostKeyFileURL = keyFileURL
            self.useKeychainForHostKey = keychainEligible

            Self.ensurePrivateDirectory(dir)
            let fm = FileManager.default
            let stateExists = fm.fileExists(atPath: fileURL.path)

            if stateExists {
                if let rawData = try? Data(contentsOf: fileURL) {
                    if let persisted = try? JSONDecoder().decode(PersistedKeyState.self, from: rawData),
                       let loadedKeyResult = Self.loadExistingHostKey(
                           persisted: persisted,
                           keyFileURL: keyFileURL,
                           keychainEligible: keychainEligible
                       ) {
                        let resolvedEnvID = environmentID ?? persisted.environmentID
                        self.environmentID = resolvedEnvID
                        self.hostSigningKey = loadedKeyResult.key
                        self.canPersistState = true
                        for device in persisted.approvedDevices {
                            self.approvedDevicesByThumbprint[device.proofKeyThumbprint] = device
                        }
                        let now = Date()
                        for var session in persisted.sessions ?? [] {
                            let keepUntil = max(session.expiresAt, session.renewalWindowExpiresAt ?? session.expiresAt)
                            if keepUntil > now {
                                session.scopes = Self.upgradingStandardScopesIfNeeded(session.scopes)
                                self.sessionsByTokenHash[session.tokenHash] = session
                            }
                        }

                        var inKeychain = loadedKeyResult.fromKeychain
                        var needsRewrite = loadedKeyResult.needsMigration
                            || (persisted.privateKeyBase64 != nil)
                            || Self.containsLegacyPlaintextSessionTokens(rawData)

                        if !inKeychain && keychainEligible {
                            if Self.saveKeyToKeychain(loadedKeyResult.key.rawRepresentation, account: resolvedEnvID) {
                                inKeychain = true
                                try? fm.removeItem(at: keyFileURL)
                                needsRewrite = true
                            }
                        }
                        if !inKeychain {
                            Self.writePrivateFile(loadedKeyResult.key.rawRepresentation, to: keyFileURL)
                        }
                        self.keyStoredInKeychain = inKeychain
                        Self.enforcePrivateFilePermissions(fileURL)
                        if needsRewrite {
                            let activeSessions = self.sessionsByTokenHash.values.filter { s in
                                max(s.expiresAt, s.renewalWindowExpiresAt ?? s.expiresAt) > now
                            }
                            let migrated = PersistedKeyState(
                                environmentID: resolvedEnvID,
                                privateKeyBase64: nil,
                                privateKeyStoredInKeychain: inKeychain,
                                approvedDevices: Array(self.approvedDevicesByThumbprint.values),
                                sessions: Array(activeSessions)
                            )
                            if let encoded = try? JSONEncoder().encode(migrated) {
                                Self.writePrivateFile(encoded, to: fileURL)
                            }
                        }
                    } else {
                        // Existing state file is unreadable/corrupted: preserve a private backup instead of silently wiping identity.
                        Self.backupCorruptStateFile(fileURL, rawData: rawData)
                        ConnectDiagLog.error("Connect auth state at \(fileURL.path) was corrupted; backed up before reinitializing host identity.")
                        let freshEnvID = environmentID ?? UUID().uuidString.lowercased()
                        let freshKey = Curve25519.Signing.PrivateKey()
                        self.environmentID = freshEnvID
                        self.hostSigningKey = freshKey
                        self.canPersistState = true
                        let storedInKC = keychainEligible && Self.saveKeyToKeychain(freshKey.rawRepresentation, account: freshEnvID)
                        self.keyStoredInKeychain = storedInKC
                        if !storedInKC {
                            Self.writePrivateFile(freshKey.rawRepresentation, to: keyFileURL)
                        }
                        let initial = PersistedKeyState(
                            environmentID: freshEnvID,
                            privateKeyBase64: nil,
                            privateKeyStoredInKeychain: storedInKC,
                            approvedDevices: [],
                            sessions: []
                        )
                        if let encoded = try? JSONEncoder().encode(initial) {
                            Self.writePrivateFile(encoded, to: fileURL)
                        }
                    }
                } else {
                    // File exists but could not be read (transient I/O or permission error): do not overwrite it.
                    ConnectDiagLog.error("Connect auth state at \(fileURL.path) could not be read; refusing to overwrite existing identity.")
                    self.environmentID = environmentID ?? UUID().uuidString.lowercased()
                    self.hostSigningKey = Curve25519.Signing.PrivateKey()
                    self.keyStoredInKeychain = false
                    self.canPersistState = false
                }
            } else {
                let freshEnvID = environmentID ?? UUID().uuidString.lowercased()
                let freshKey = Curve25519.Signing.PrivateKey()
                self.environmentID = freshEnvID
                self.hostSigningKey = freshKey
                self.canPersistState = true
                let storedInKC = keychainEligible && Self.saveKeyToKeychain(freshKey.rawRepresentation, account: freshEnvID)
                self.keyStoredInKeychain = storedInKC
                if !storedInKC {
                    Self.writePrivateFile(freshKey.rawRepresentation, to: keyFileURL)
                }
                let initial = PersistedKeyState(
                    environmentID: freshEnvID,
                    privateKeyBase64: nil,
                    privateKeyStoredInKeychain: storedInKC,
                    approvedDevices: [],
                    sessions: []
                )
                if let encoded = try? JSONEncoder().encode(initial) {
                    Self.writePrivateFile(encoded, to: fileURL)
                }
            }
        } else {
            self.stateFileURL = nil
            self.hostKeyFileURL = nil
            self.useKeychainForHostKey = false
            self.keyStoredInKeychain = false
            self.canPersistState = false
            self.environmentID = environmentID ?? UUID().uuidString.lowercased()
            self.hostSigningKey = Curve25519.Signing.PrivateKey()
        }
    }

    private static func defaultStorageDirectory() -> URL {
        let appSupport = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask).first
            ?? URL(fileURLWithPath: NSTemporaryDirectory())
        return appSupport.appendingPathComponent("DiffCode/Connect", isDirectory: true)
    }

    private static func ensurePrivateDirectory(_ dir: URL) {
        let fm = FileManager.default
        try? fm.createDirectory(
            at: dir,
            withIntermediateDirectories: true,
            attributes: [.posixPermissions: NSNumber(value: 0o700)]
        )
        try? fm.setAttributes([.posixPermissions: NSNumber(value: 0o700)], ofItemAtPath: dir.path)
    }

    private static func enforcePrivateFilePermissions(_ url: URL) {
        try? FileManager.default.setAttributes([.posixPermissions: NSNumber(value: 0o600)], ofItemAtPath: url.path)
    }

    @discardableResult
    private static func writePrivateFile(_ data: Data, to url: URL) -> Bool {
        let dir = url.deletingLastPathComponent()
        ensurePrivateDirectory(dir)
        let tmpURL = dir.appendingPathComponent(".\(url.lastPathComponent).tmp-\(UUID().uuidString.lowercased())")
        let fd = Darwin.open(tmpURL.path, O_WRONLY | O_CREAT | O_TRUNC, S_IRUSR | S_IWUSR)
        guard fd >= 0 else { return false }
        var writeSucceeded = true
        data.withUnsafeBytes { rawBuf in
            guard let base = rawBuf.baseAddress else { return }
            var remaining = rawBuf.count
            var offset = 0
            while remaining > 0 {
                let written = Darwin.write(fd, base.advanced(by: offset), remaining)
                if written <= 0 {
                    if errno == EINTR { continue }
                    writeSucceeded = false
                    break
                }
                offset += written
                remaining -= written
            }
        }
        _ = Darwin.fchmod(fd, S_IRUSR | S_IWUSR)
        _ = Darwin.close(fd)
        guard writeSucceeded else {
            try? FileManager.default.removeItem(at: tmpURL)
            return false
        }
        if Darwin.rename(tmpURL.path, url.path) != 0 {
            try? FileManager.default.removeItem(at: tmpURL)
            return false
        }
        enforcePrivateFilePermissions(url)
        return true
    }

    private static let maxRetainedCorruptBackups = 3

    private static func backupCorruptStateFile(_ fileURL: URL, rawData: Data) {
        let ts = Int64(Date().timeIntervalSince1970)
        let dir = fileURL.deletingLastPathComponent()
        var backupURL = dir.appendingPathComponent("connect-auth-state.corrupt-\(ts).json")
        if FileManager.default.fileExists(atPath: backupURL.path) {
            backupURL = dir.appendingPathComponent("connect-auth-state.corrupt-\(ts)-\(UUID().uuidString.prefix(8).lowercased()).json")
        }
        writePrivateFile(rawData, to: backupURL)
        pruneCorruptStateBackups(in: dir, keeping: maxRetainedCorruptBackups)
    }

    /// Retains at most `limit` newest `connect-auth-state.corrupt-*.json` backups in `directory`.
    static func pruneCorruptStateBackups(in directory: URL, keeping limit: Int = maxRetainedCorruptBackups) {
        let cap = max(0, limit)
        let fm = FileManager.default
        guard let entries = try? fm.contentsOfDirectory(
            at: directory,
            includingPropertiesForKeys: [.contentModificationDateKey, .creationDateKey],
            options: [.skipsHiddenFiles]
        ) else {
            return
        }
        let backups = entries.filter { url in
            let name = url.lastPathComponent
            return name.hasPrefix("connect-auth-state.corrupt-") && name.hasSuffix(".json")
        }
        guard backups.count > cap else { return }
        let sorted = backups.sorted { lhs, rhs in
            let lhsDate = (try? lhs.resourceValues(forKeys: [.contentModificationDateKey]).contentModificationDate) ?? .distantPast
            let rhsDate = (try? rhs.resourceValues(forKeys: [.contentModificationDateKey]).contentModificationDate) ?? .distantPast
            if lhsDate != rhsDate { return lhsDate > rhsDate }
            return lhs.lastPathComponent > rhs.lastPathComponent
        }
        for stale in sorted.dropFirst(cap) {
            try? fm.removeItem(at: stale)
        }
    }

    private static func containsLegacyPlaintextSessionTokens(_ rawData: Data) -> Bool {
        guard let root = try? JSONSerialization.jsonObject(with: rawData) as? [String: Any],
              let sessions = root["sessions"] as? [[String: Any]] else {
            return false
        }
        return sessions.contains { $0["token"] != nil }
    }

    private static func loadExistingHostKey(
        persisted: PersistedKeyState,
        keyFileURL: URL,
        keychainEligible: Bool
    ) -> (key: Curve25519.Signing.PrivateKey, fromKeychain: Bool, needsMigration: Bool)? {
        if persisted.privateKeyStoredInKeychain == true, keychainEligible,
           let kcData = loadKeyFromKeychain(account: persisted.environmentID),
           let key = try? Curve25519.Signing.PrivateKey(rawRepresentation: kcData) {
            return (key, true, false)
        }
        if let fileKeyData = try? Data(contentsOf: keyFileURL),
           let key = try? Curve25519.Signing.PrivateKey(rawRepresentation: fileKeyData) {
            enforcePrivateFilePermissions(keyFileURL)
            return (key, false, false)
        }
        if let b64 = persisted.privateKeyBase64,
           let keyData = Data(base64Encoded: b64),
           let key = try? Curve25519.Signing.PrivateKey(rawRepresentation: keyData) {
            return (key, false, true)
        }
        if keychainEligible,
           let kcData = loadKeyFromKeychain(account: persisted.environmentID),
           let key = try? Curve25519.Signing.PrivateKey(rawRepresentation: kcData) {
            return (key, true, true)
        }
        return nil
    }

    private static func loadKeyFromKeychain(account: String) -> Data? {
        let query: [String: Any] = [
            kSecClass as String: kSecClassGenericPassword,
            kSecAttrService as String: keychainService,
            kSecAttrAccount as String: account,
            kSecUseDataProtectionKeychain as String: true,
            kSecReturnData as String: true,
            kSecMatchLimit as String: kSecMatchLimitOne,
        ]
        var item: CFTypeRef?
        let status = SecItemCopyMatching(query as CFDictionary, &item)
        guard status == errSecSuccess, let data = item as? Data, data.count == 32 else {
            return nil
        }
        return data
    }

    private static func saveKeyToKeychain(_ keyData: Data, account: String) -> Bool {
        let baseQuery: [String: Any] = [
            kSecClass as String: kSecClassGenericPassword,
            kSecAttrService as String: keychainService,
            kSecAttrAccount as String: account,
            kSecUseDataProtectionKeychain as String: true,
        ]
        let updateAttrs: [String: Any] = [
            kSecValueData as String: keyData,
            kSecAttrAccessible as String: kSecAttrAccessibleAfterFirstUnlockThisDeviceOnly,
        ]
        let updateStatus = SecItemUpdate(baseQuery as CFDictionary, updateAttrs as CFDictionary)
        if updateStatus == errSecSuccess {
            return true
        }
        if updateStatus == errSecItemNotFound {
            var addQuery = baseQuery
            addQuery[kSecValueData as String] = keyData
            addQuery[kSecAttrAccessible as String] = kSecAttrAccessibleAfterFirstUnlockThisDeviceOnly
            return SecItemAdd(addQuery as CFDictionary, nil) == errSecSuccess
        }
        return false
    }

    private func persistState(now: Date = Date()) {
        guard canPersistState, let stateFileURL else { return }
        if !keyStoredInKeychain, let hostKeyFileURL {
            if useKeychainForHostKey, Self.saveKeyToKeychain(hostSigningKey.rawRepresentation, account: environmentID) {
                keyStoredInKeychain = true
                try? FileManager.default.removeItem(at: hostKeyFileURL)
            } else if !FileManager.default.fileExists(atPath: hostKeyFileURL.path) {
                Self.writePrivateFile(hostSigningKey.rawRepresentation, to: hostKeyFileURL)
            }
        }
        let activeSessions = sessionsByTokenHash.values.filter { session in
            let keepUntil = max(session.expiresAt, session.renewalWindowExpiresAt ?? session.expiresAt)
            return keepUntil > now
        }
        let snapshot = PersistedKeyState(
            environmentID: environmentID,
            privateKeyBase64: nil,
            privateKeyStoredInKeychain: keyStoredInKeychain,
            approvedDevices: Array(approvedDevicesByThumbprint.values),
            sessions: Array(activeSessions)
        )
        if let data = try? JSONEncoder().encode(snapshot) {
            Self.writePrivateFile(data, to: stateFileURL)
        }
    }

    nonisolated static func hashToken(_ rawToken: String) -> String {
        ConnectAttachmentStore.sha256Hex(for: Data(rawToken.utf8))
    }

    func addRevocationObserver(_ handler: @escaping @Sendable (ConnectRevocationEvent) async -> Void) -> UUID {
        let id = UUID()
        revocationObservers[id] = handler
        return id
    }

    func removeRevocationObserver(id: UUID) {
        revocationObservers.removeValue(forKey: id)
    }

    // MARK: - Host Key & Ed25519 JWT Signing (for Relay / CloudLink)

    var hostPublicKeyBase64URL: String {
        ConnectBase64URL.encode(hostSigningKey.publicKey.rawRepresentation)
    }

    var hostPublicKeyRawRepresentation: Data {
        hostSigningKey.publicKey.rawRepresentation
    }

    /// Exports the host Ed25519 public key in SubjectPublicKeyInfo (SPKI) PEM format for T3 Relay link proofs.
    var hostPublicKeySPKIPEM: String {
        let spkiPrefix = Data([0x30, 0x2A, 0x30, 0x05, 0x06, 0x03, 0x2B, 0x65, 0x70, 0x03, 0x21, 0x00])
        let der = spkiPrefix + hostSigningKey.publicKey.rawRepresentation
        let b64 = der.base64EncodedString(options: [.lineLength64Characters, .endLineWithLineFeed])
        return "-----BEGIN PUBLIC KEY-----\n\(b64)\n-----END PUBLIC KEY-----"
    }

    /// Signs an Ed25519 (`EdDSA`) compact JWS/JWT with custom `typ` header and JSON payload data.
    func signEdDSAJWT(typ: String, payloadData: Data) throws -> String {
        let headerJSON = "{\"alg\":\"EdDSA\",\"typ\":\"\(typ.replacingOccurrences(of: "\"", with: "\\\""))\"}"
        let headerB64 = ConnectBase64URL.encode(Data(headerJSON.utf8))
        let payloadB64 = ConnectBase64URL.encode(payloadData)
        let signingInput = "\(headerB64).\(payloadB64)"
        let signature = try hostSigningKey.signature(for: Data(signingInput.utf8))
        return "\(signingInput).\(ConnectBase64URL.encode(signature))"
    }

    // MARK: - Pairing Codes & Verification Codes

    /// Generates a 12-character code from `23456789ABCDEFGHJKLMNPQRSTUVWXYZ` using cryptographically secure bytes.
    static func generatePairingCode() -> String {
        let alphabet = ConnectAuthConstants.pairingCodeAlphabet
        let bytes = secureRandomBytes(count: ConnectAuthConstants.pairingCodeLength)
        return String(bytes.map { alphabet[Int($0) % alphabet.count] })
    }

    /// Deterministic 8-char `XXXX-XXXX` verification code matching t3code's `connectDeviceVerificationCode`.
    nonisolated static func connectDeviceVerificationCode(proofKeyThumbprint: String) -> String {
        let base64URLAlphabet = Array("ABCDEFGHIJKLMNOPQRSTUVWXYZabcdefghijklmnopqrstuvwxyz0123456789-_")
        let pairingAlphabet = ConnectAuthConstants.pairingCodeAlphabet
        var lookup: [Character: Int] = [:]
        for (idx, ch) in base64URLAlphabet.enumerated() {
            lookup[ch] = idx
        }
        let prefix = Array(proofKeyThumbprint.prefix(8))
        var chars: [Character] = []
        chars.reserveCapacity(8)
        for idx in 0..<8 {
            let ch = idx < prefix.count ? prefix[idx] : "A"
            let value = max(0, lookup[ch] ?? 0)
            chars.append(pairingAlphabet[value % pairingAlphabet.count])
        }
        return "\(String(chars.prefix(4)))-\(String(chars.suffix(4)))"
    }

    /// Builds `http(s)://host:port/pair#token=<code>` and wraps it as `t3code://pair?pairingUrl=...`.
    nonisolated static func buildPairingAppLink(baseURL: URL, pairingCode: String) -> (pairingURL: String, appLink: String) {
        var components = URLComponents(url: baseURL, resolvingAgainstBaseURL: false) ?? URLComponents()
        components.path = "/pair"
        components.query = nil
        components.fragment = "token=\(pairingCode)"
        let pairingURL = components.string ?? "\(baseURL.absoluteString)/pair#token=\(pairingCode)"

        var linkComponents = URLComponents()
        linkComponents.scheme = "t3code"
        linkComponents.host = "pair"
        linkComponents.queryItems = [URLQueryItem(name: "pairingUrl", value: pairingURL)]
        let appLink = linkComponents.string ?? "t3code://pair?pairingUrl=\(pairingURL)"
        return (pairingURL, appLink)
    }

    func issuePairingCredential(
        label: String? = nil,
        scopes: [String]? = nil,
        ttl: TimeInterval = ConnectAuthConstants.pairingCodeTTL,
        requiresConnectApproval: Bool = false,
        isCloudConnect: Bool = false,
        now: Date = Date()
    ) -> ConnectPairingCredentialResult {
        purgeExpiredIfNeeded(now: now, force: pairingCredentials.count >= Self.maxPairingCredentials)
        if pairingCredentials.count >= Self.maxPairingCredentials {
            let overflow = pairingCredentials.count - Self.maxPairingCredentials + 1
            let oldestKeys = pairingCredentials
                .sorted { $0.value.createdAt < $1.value.createdAt }
                .prefix(overflow)
                .map(\.key)
            for key in oldestKeys {
                pairingCredentials.removeValue(forKey: key)
            }
        }
        let code = Self.generatePairingCode()
        let id = UUID().uuidString.lowercased()
        let expiresAt = now.addingTimeInterval(ttl)
        let entry = StoredPairingCredential(
            id: id,
            code: code,
            label: label,
            scopes: scopes ?? ConnectAuthConstants.standardClientScopes,
            createdAt: now,
            expiresAt: expiresAt,
            requiresConnectApproval: requiresConnectApproval,
            isCloudConnect: isCloudConnect,
            consumed: false
        )
        pairingCredentials[code] = entry
        return ConnectPairingCredentialResult(
            id: id,
            credential: code,
            label: label,
            expiresAt: Self.isoString(expiresAt),
            purpose: nil,
            access: nil
        )
    }

    func createPairingQRInfo(
        baseURL: URL,
        endpoints: [ConnectEndpointInfo] = [],
        label: String? = nil,
        requiresConnectApproval: Bool = false,
        now: Date = Date()
    ) -> ConnectPairingQRInfo {
        let issued = issuePairingCredential(
            label: label,
            requiresConnectApproval: requiresConnectApproval,
            now: now
        )
        let (_, appLink) = Self.buildPairingAppLink(baseURL: baseURL, pairingCode: issued.credential)
        return ConnectPairingQRInfo(
            pairingURL: appLink,
            pairingCode: issued.credential,
            environmentID: environmentID,
            expiresAt: now.addingTimeInterval(ConnectAuthConstants.pairingCodeTTL),
            endpoints: endpoints
        )
    }

    func revokePairingLink(id: String) -> Bool {
        guard let key = pairingCredentials.first(where: { $0.value.id == id || $0.key == id })?.key else {
            return false
        }
        pairingCredentials.removeValue(forKey: key)
        return true
    }

    // MARK: - Device Approval & Management

    func approveConnectDevice(
        pairingLinkId: String,
        expectedThumbprint: String? = nil,
        now: Date = Date()
    ) -> Bool {
        guard let (code, link) = pairingCredentials.first(where: { $0.value.id == pairingLinkId || $0.key == pairingLinkId }),
              !link.consumed,
              link.expiresAt > now,
              let thumbprint = link.pendingProofKeyThumbprint else {
            return false
        }
        if let expectedThumbprint, expectedThumbprint != thumbprint {
            return false
        }
        let verificationCode = link.pendingVerificationCode ?? Self.connectDeviceVerificationCode(proofKeyThumbprint: thumbprint)
        let device = ConnectedClientDevice(
            id: thumbprint,
            deviceName: link.pendingDeviceName ?? "T3 Mobile",
            platform: link.pendingPlatform ?? "mobile",
            proofKeyThumbprint: thumbprint,
            verificationCode: verificationCode,
            isApproved: true,
            pairedAt: now,
            lastSeenAt: now
        )
        approvedDevicesByThumbprint[thumbprint] = device
        pairingCredentials[code]?.approvedProofKeyThumbprint = thumbprint
        pairingCredentials[code]?.requiresConnectApproval = false
        persistState(now: now)
        return true
    }

    func revokeConnectDevice(proofKeyThumbprint: String) async -> Bool {
        let removedDevice = approvedDevicesByThumbprint.removeValue(forKey: proofKeyThumbprint) != nil
        var removedSessionIDs: Set<String> = []
        for (tokenHash, session) in sessionsByTokenHash where session.proofKeyThumbprint == proofKeyThumbprint {
            sessionsByTokenHash.removeValue(forKey: tokenHash)
            removedSessionIDs.insert(session.sessionId)
        }
        for (oldTokenHash, rotated) in recentlyRotatedTokens where rotated.proofKeyThumbprint == proofKeyThumbprint || removedSessionIDs.contains(rotated.sessionId) {
            recentlyRotatedTokens.removeValue(forKey: oldTokenHash)
        }
        for (ticket, stored) in webSocketTickets where stored.proofKeyThumbprint == proofKeyThumbprint || removedSessionIDs.contains(stored.sessionId) {
            webSocketTickets.removeValue(forKey: ticket)
        }
        for (code, link) in pairingCredentials where link.pendingProofKeyThumbprint == proofKeyThumbprint || link.approvedProofKeyThumbprint == proofKeyThumbprint {
            pairingCredentials.removeValue(forKey: code)
        }
        let removedSessions = !removedSessionIDs.isEmpty
        if removedDevice || removedSessions {
            persistState()
            let event = ConnectRevocationEvent(
                proofKeyThumbprint: proofKeyThumbprint,
                revokedSessionIDs: removedSessionIDs
            )
            let observers = Array(revocationObservers.values)
            for observer in observers {
                await observer(event)
            }
        }
        return removedDevice || removedSessions
    }

    func listConnectedDevices() -> [ConnectedClientDevice] {
        var devices = Array(approvedDevicesByThumbprint.values)
        for link in pairingCredentials.values where !link.consumed && link.requiresConnectApproval {
            if let thumbprint = link.pendingProofKeyThumbprint,
               approvedDevicesByThumbprint[thumbprint] == nil {
                devices.append(
                    ConnectedClientDevice(
                        id: link.id,
                        deviceName: link.pendingDeviceName ?? "Pending T3 Device",
                        platform: link.pendingPlatform ?? "mobile",
                        proofKeyThumbprint: thumbprint,
                        verificationCode: link.pendingVerificationCode ?? Self.connectDeviceVerificationCode(proofKeyThumbprint: thumbprint),
                        isApproved: false,
                        pairedAt: link.createdAt,
                        lastSeenAt: nil
                    )
                )
            }
        }
        return devices.sorted { $0.pairedAt > $1.pairedAt }
    }

    // MARK: - HTTP Endpoints

    func authDescriptor() -> ConnectServerAuthDescriptor {
        ConnectServerAuthDescriptor(
            policy: "remote-reachable",
            bootstrapMethods: ["one-time-token"],
            sessionMethods: [
                ConnectSessionMethod.browserSessionCookie.rawValue,
                ConnectSessionMethod.bearerAccessToken.rawValue,
                ConnectSessionMethod.dpopAccessToken.rawValue,
            ],
            sessionCookieName: ConnectAuthConstants.sessionCookieName,
            serverUpdateScope: "environment:maintain"
        )
    }

    /// `GET /api/auth/session`
    func handleSessionState(
        headers: [String: String],
        method: String = "GET",
        url: String,
        now: Date = Date()
    ) -> ConnectAuthSessionState {
        if let principal = try? authenticateHTTPRequest(headers: headers, method: method, url: url, now: now) {
            let scopes = Array(principal.scopes).sorted()
            return ConnectAuthSessionState(
                authenticated: true,
                auth: authDescriptor(),
                scopes: scopes,
                permissions: scopes,
                sessionMethod: principal.method.rawValue,
                sessionId: principal.sessionId,
                expiresAt: Self.isoString(principal.expiresAt)
            )
        }
        return ConnectAuthSessionState(
            authenticated: false,
            auth: authDescriptor(),
            scopes: nil,
            permissions: nil,
            sessionMethod: nil,
            sessionId: nil,
            expiresAt: nil
        )
    }

    /// `POST /api/auth/browser-session`
    func handleBrowserSession(
        body: Data,
        isHTTPS: Bool = false,
        now: Date = Date()
    ) throws -> ConnectHTTPResponsePayload {
        purgeExpiredIfNeeded(now: now)
        guard let req = try? JSONDecoder().decode(ConnectBrowserSessionRequest.self, from: body) else {
            throw ConnectAuthError.invalidRequest(reason: "invalid_request")
        }
        let code = Self.normalizePairingCredential(req.credential)
        guard var link = pairingCredentials[code], !link.consumed, link.expiresAt > now else {
            throw ConnectAuthError.invalidCredential(reason: "invalid_credential")
        }
        if link.requiresConnectApproval || link.isCloudConnect || link.pendingProofKeyThumbprint != nil || link.approvedProofKeyThumbprint != nil {
            throw ConnectAuthError.invalidCredential(reason: "invalid_credential", dpopFailureReason: "invalid_proof")
        }
        link.consumed = true
        pairingCredentials[code] = link

        let token = Self.randomTokenHex(byteCount: 32)
        let tokenHash = Self.hashToken(token)
        let sessionId = UUID().uuidString.lowercased()
        let expiresAt = now.addingTimeInterval(ConnectAuthConstants.slidingSessionWindow)
        let session = StoredSession(
            sessionId: sessionId,
            tokenHash: tokenHash,
            subject: "one-time-token",
            method: .browserSessionCookie,
            scopes: link.scopes,
            proofKeyThumbprint: nil,
            issuedAt: now,
            expiresAt: expiresAt,
            renewalWindowExpiresAt: nil,
            lastConnectedAt: now
        )
        sessionsByTokenHash[tokenHash] = session
        persistState(now: now)

        let result = ConnectBrowserSessionResult(
            authenticated: true,
            scopes: link.scopes,
            permissions: link.scopes,
            sessionMethod: ConnectSessionMethod.browserSessionCookie.rawValue,
            expiresAt: Self.isoString(expiresAt)
        )
        let encoded = try JSONEncoder().encode(result)
        let cookieHeader = Self.buildSessionCookieHeader(
            token: token,
            expiresAt: expiresAt,
            secure: isHTTPS
        )
        return ConnectHTTPResponsePayload(
            status: 200,
            headers: [
                "Content-Type": "application/json",
                "Cache-Control": "no-store",
                "Pragma": "no-cache",
                "Set-Cookie": cookieHeader,
            ],
            body: encoded
        )
    }

    /// `POST /oauth/token` (`application/x-www-form-urlencoded`)
    func handleOAuthToken(
        body: Data,
        headers: [String: String],
        requestURL: String,
        now: Date = Date()
    ) throws -> ConnectHTTPResponsePayload {
        purgeExpiredIfNeeded(now: now)
        let form = try ConnectTokenExchangeRequest.decodeFormURLEncoded(body)
        guard form.grant_type == ConnectAuthConstants.tokenExchangeGrantType,
              form.requested_token_type == ConnectAuthConstants.accessTokenType else {
            throw ConnectAuthError.invalidRequest(reason: "invalid_request")
        }

        let dpopProof = Self.headerValue("dpop", in: headers)
        switch form.subject_token_type {
        case ConnectAuthConstants.bootstrapTokenType:
            return try exchangeBootstrapCredential(
                form: form,
                dpopProof: dpopProof,
                requestURL: requestURL,
                now: now
            )
        case ConnectAuthConstants.accessTokenType:
            return try renewDPoPAccessToken(
                form: form,
                dpopProof: dpopProof,
                requestURL: requestURL,
                now: now
            )
        default:
            throw ConnectAuthError.invalidRequest(reason: "invalid_request")
        }
    }

    private func exchangeBootstrapCredential(
        form: ConnectTokenExchangeRequest,
        dpopProof: String?,
        requestURL: String,
        now: Date
    ) throws -> ConnectHTTPResponsePayload {
        let code = Self.normalizePairingCredential(form.subject_token)
        guard var link = pairingCredentials[code], !link.consumed, link.expiresAt > now else {
            throw ConnectAuthError.invalidCredential(reason: "invalid_credential")
        }

        var verifiedProof: ConnectDPoPVerifiedProof?
        if let dpopProof {
            // Note: bootstrap exchange leaves DPoP JTI unconsumed until device approval if pending.
            let proof = try ConnectDPoPVerifier.verify(
                proof: dpopProof,
                method: "POST",
                url: requestURL,
                now: now
            )
            try checkAndRecordReplay(thumbprint: proof.thumbprint, jti: proof.jti, now: now, consume: false)
            verifiedProof = proof
        }
        let verifiedThumbprint = verifiedProof?.thumbprint

        // If this pairing link is already bound to a device thumbprint (pending or approved),
        // prevent another key from overwriting `pendingProofKeyThumbprint` or preempting redemption.
        if let boundThumbprint = link.approvedProofKeyThumbprint ?? link.pendingProofKeyThumbprint {
            guard let thumbprint = verifiedThumbprint else {
                throw ConnectAuthError.invalidCredential(reason: "invalid_credential", dpopFailureReason: "invalid_proof")
            }
            guard thumbprint == boundThumbprint else {
                throw ConnectAuthError.invalidCredential(reason: "invalid_credential", dpopFailureReason: "key_mismatch")
            }
        }

        // Device approval check for T3 Connect or approval-gated pairing links.
        // Require a DPoP proof key so unapproved clients cannot bypass approval with Bearer.
        if link.requiresConnectApproval || link.isCloudConnect {
            guard let thumbprint = verifiedThumbprint else {
                throw ConnectAuthError.invalidCredential(reason: "invalid_credential", dpopFailureReason: "invalid_proof")
            }
            if approvedDevicesByThumbprint[thumbprint] == nil {
                let verificationCode = link.pendingVerificationCode ?? Self.connectDeviceVerificationCode(proofKeyThumbprint: thumbprint)
                if link.pendingProofKeyThumbprint == nil {
                    link.pendingProofKeyThumbprint = thumbprint
                    link.pendingVerificationCode = verificationCode
                    link.pendingDeviceName = form.client_label ?? link.label ?? "T3 Mobile"
                    link.pendingPlatform = form.client_device_type ?? form.client_os ?? "mobile"
                    pairingCredentials[code] = link
                }
                throw ConnectAuthError.connectApprovalPending(
                    traceId: UUID().uuidString.lowercased(),
                    verificationCode: verificationCode
                )
            }
        }

        // Consume the one-time credential and record DPoP replay marker if present.
        if let proof = verifiedProof {
            try checkAndRecordReplay(thumbprint: proof.thumbprint, jti: proof.jti, now: now, consume: true)
        }

        link.consumed = true
        pairingCredentials[code] = link

        let requestedScopes = form.scope?
            .split(whereSeparator: { $0.isWhitespace })
            .map(String.init)
        let grantedScopes: [String]
        if let requestedScopes {
            let filtered = requestedScopes.filter { link.scopes.contains($0) }
            if filtered.isEmpty {
                throw ConnectAuthError.invalidRequest(reason: "scope_not_granted")
            }
            grantedScopes = Array(Set(filtered)).sorted()
        } else {
            grantedScopes = link.scopes
        }

        let isDPoP = verifiedThumbprint != nil
        let token = Self.randomTokenHex(byteCount: 32)
        let tokenHash = Self.hashToken(token)
        let expiresAt = now.addingTimeInterval(ConnectAuthConstants.accessTokenTTL)
        let renewalWindow = isDPoP ? now.addingTimeInterval(ConnectAuthConstants.slidingSessionWindow) : nil
        let session = StoredSession(
            sessionId: UUID().uuidString.lowercased(),
            tokenHash: tokenHash,
            subject: link.isCloudConnect ? "cloud-connect" : "one-time-token",
            method: isDPoP ? .dpopAccessToken : .bearerAccessToken,
            scopes: grantedScopes,
            proofKeyThumbprint: verifiedThumbprint,
            issuedAt: now,
            expiresAt: expiresAt,
            renewalWindowExpiresAt: renewalWindow,
            lastConnectedAt: now
        )
        sessionsByTokenHash[tokenHash] = session

        if let thumbprint = verifiedThumbprint, approvedDevicesByThumbprint[thumbprint] == nil {
            approvedDevicesByThumbprint[thumbprint] = ConnectedClientDevice(
                id: thumbprint,
                deviceName: form.client_label ?? link.label ?? "T3 Client",
                platform: form.client_device_type ?? form.client_os ?? "mobile",
                proofKeyThumbprint: thumbprint,
                verificationCode: Self.connectDeviceVerificationCode(proofKeyThumbprint: thumbprint),
                isApproved: true,
                pairedAt: now,
                lastSeenAt: now
            )
        }
        persistState(now: now)

        return try makeAccessTokenHTTPResponse(session: session, rawAccessToken: token, now: now)
    }

    private func renewDPoPAccessToken(
        form: ConnectTokenExchangeRequest,
        dpopProof: String?,
        requestURL: String,
        now: Date
    ) throws -> ConnectHTTPResponsePayload {
        if form.scope != nil {
            throw ConnectAuthError.invalidRequest(reason: "invalid_scope")
        }
        let subjectHash = Self.hashToken(form.subject_token)
        let existingSession = sessionsByTokenHash[subjectHash]
        let graceMatch: (session: StoredSession, replacementRawToken: String)? = {
            guard existingSession == nil,
                  let rotated = recentlyRotatedTokens[subjectHash],
                  rotated.graceExpiresAt > now,
                  let active = sessionsByTokenHash.values.first(where: {
                      $0.sessionId == rotated.sessionId &&
                      $0.proofKeyThumbprint == rotated.proofKeyThumbprint &&
                      ($0.renewalWindowExpiresAt ?? .distantPast) > now
                  }) else {
                return nil
            }
            return (active, rotated.replacementRawToken)
        }()
        guard let targetSession = existingSession ?? graceMatch?.session,
              let thumbprint = targetSession.proofKeyThumbprint,
              let renewalEnd = targetSession.renewalWindowExpiresAt,
              renewalEnd > now else {
            throw ConnectAuthError.invalidCredential(reason: "invalid_credential")
        }

        let proof = try ConnectDPoPVerifier.verify(
            proof: dpopProof,
            method: "POST",
            url: requestURL,
            now: now,
            expectedThumbprint: thumbprint
        )
        try checkAndRecordReplay(thumbprint: proof.thumbprint, jti: proof.jti, now: now, consume: true)

        let responseSession: StoredSession
        let responseRawToken: String
        if let graceMatch {
            var active = graceMatch.session
            active.lastConnectedAt = now
            sessionsByTokenHash[active.tokenHash] = active
            responseSession = active
            responseRawToken = graceMatch.replacementRawToken
        } else {
            // Rotate access token, slide the 30-day renewal window forward, and keep a short grace window
            // so concurrent or retried renewal requests still holding the prior token remain idempotent.
            sessionsByTokenHash.removeValue(forKey: subjectHash)
            let newToken = Self.randomTokenHex(byteCount: 32)
            let newTokenHash = Self.hashToken(newToken)
            if recentlyRotatedTokens.count >= Self.maxRecentlyRotatedTokens {
                purgeExpiredIfNeeded(now: now, force: true)
                if recentlyRotatedTokens.count >= Self.maxRecentlyRotatedTokens,
                   let oldest = recentlyRotatedTokens.min(by: { $0.value.graceExpiresAt < $1.value.graceExpiresAt })?.key {
                    recentlyRotatedTokens.removeValue(forKey: oldest)
                }
            }
            recentlyRotatedTokens[subjectHash] = RecentlyRotatedToken(
                sessionId: targetSession.sessionId,
                proofKeyThumbprint: thumbprint,
                replacementRawToken: newToken,
                graceExpiresAt: now.addingTimeInterval(ConnectAuthConstants.tokenRotationGraceWindow)
            )
            let newExpiresAt = now.addingTimeInterval(ConnectAuthConstants.accessTokenTTL)
            let newRenewalEnd = now.addingTimeInterval(ConnectAuthConstants.slidingSessionWindow)
            let renewedScopes = Self.upgradingStandardScopesIfNeeded(targetSession.scopes)
            let renewedSession = StoredSession(
                sessionId: targetSession.sessionId,
                tokenHash: newTokenHash,
                subject: targetSession.subject,
                method: .dpopAccessToken,
                scopes: renewedScopes,
                proofKeyThumbprint: thumbprint,
                issuedAt: targetSession.issuedAt,
                expiresAt: newExpiresAt,
                renewalWindowExpiresAt: newRenewalEnd,
                lastConnectedAt: now
            )
            sessionsByTokenHash[newTokenHash] = renewedSession
            responseSession = renewedSession
            responseRawToken = newToken
        }
        if var device = approvedDevicesByThumbprint[thumbprint] {
            device.lastSeenAt = now
            approvedDevicesByThumbprint[thumbprint] = device
        }
        persistState(now: now)
        return try makeAccessTokenHTTPResponse(session: responseSession, rawAccessToken: responseRawToken, now: now)
    }

    private func makeAccessTokenHTTPResponse(
        session: StoredSession,
        rawAccessToken: String,
        now: Date
    ) throws -> ConnectHTTPResponsePayload {
        let expiresIn = max(0, Int(session.expiresAt.timeIntervalSince(now)))
        let result = ConnectAccessTokenResult(
            access_token: rawAccessToken,
            issued_token_type: ConnectAuthConstants.accessTokenType,
            token_type: session.proofKeyThumbprint != nil ? "DPoP" : "Bearer",
            expires_in: expiresIn,
            scope: session.scopes.joined(separator: " ")
        )
        let encoded = try JSONEncoder().encode(result)
        return ConnectHTTPResponsePayload(
            status: 200,
            headers: [
                "Content-Type": "application/json",
                "Cache-Control": "no-store",
                "Pragma": "no-cache",
            ],
            body: encoded
        )
    }

    /// `POST /api/auth/websocket-ticket` and `POST /api/auth/websocket-ticket/:use`
    func issueWebSocketTicket(
        for principal: ConnectAuthenticatedPrincipal,
        use: ConnectWebSocketTicketUse? = nil,
        now: Date = Date()
    ) -> ConnectWebSocketTicketResult {
        purgeExpiredIfNeeded(now: now, force: webSocketTickets.count >= Self.maxWebSocketTickets)
        if webSocketTickets.count >= Self.maxWebSocketTickets {
            let overflow = webSocketTickets.count - Self.maxWebSocketTickets + 1
            let oldestKeys = webSocketTickets
                .sorted { $0.value.expiresAt < $1.value.expiresAt }
                .prefix(overflow)
                .map(\.key)
            for key in oldestKeys {
                webSocketTickets.removeValue(forKey: key)
            }
        }
        let ticket = Self.randomTokenHex(byteCount: 24)
        let expiresAt = now.addingTimeInterval(ConnectAuthConstants.webSocketTicketTTL)
        let boundThumbprint: String?
        if principal.method == .dpopAccessToken, let thumbprint = principal.proofKeyThumbprint {
            boundThumbprint = (use == nil || use == .rpc) ? thumbprint : nil
        } else {
            boundThumbprint = nil
        }
        webSocketTickets[ticket] = StoredWebSocketTicket(
            ticket: ticket,
            sessionId: principal.sessionId,
            use: use,
            proofKeyThumbprint: boundThumbprint,
            expiresAt: expiresAt
        )
        return ConnectWebSocketTicketResult(
            ticket: ticket,
            expiresAt: Self.isoString(expiresAt)
        )
    }

    // MARK: - Request & WebSocket Authentication

    func authenticateHTTPRequest(
        headers: [String: String],
        method: String,
        url: String,
        now: Date = Date()
    ) throws -> ConnectAuthenticatedPrincipal {
        purgeExpiredIfNeeded(now: now)
        if let authHeader = Self.headerValue("authorization", in: headers) {
            if authHeader.lowercased().hasPrefix("dpop ") {
                let token = String(authHeader.dropFirst(5)).trimmingCharacters(in: .whitespacesAndNewlines)
                let tokenHash = Self.hashToken(token)
                guard !token.isEmpty,
                      var session = sessionsByTokenHash[tokenHash],
                      session.expiresAt > now,
                      session.method == .dpopAccessToken,
                      let thumbprint = session.proofKeyThumbprint else {
                    throw ConnectAuthError.invalidCredential(reason: "invalid_credential")
                }
                let proofHeader = Self.headerValue("dpop", in: headers)
                let proof = try ConnectDPoPVerifier.verify(
                    proof: proofHeader,
                    method: method,
                    url: url,
                    now: now,
                    expectedThumbprint: thumbprint,
                    expectedAccessToken: token
                )
                try checkAndRecordReplay(thumbprint: proof.thumbprint, jti: proof.jti, now: now, consume: true)
                session.lastConnectedAt = now
                sessionsByTokenHash[tokenHash] = session
                return Self.principal(from: session)
            } else if authHeader.lowercased().hasPrefix("bearer ") {
                let token = String(authHeader.dropFirst(7)).trimmingCharacters(in: .whitespacesAndNewlines)
                let tokenHash = Self.hashToken(token)
                guard !token.isEmpty,
                      var session = sessionsByTokenHash[tokenHash],
                      session.expiresAt > now,
                      session.method == .bearerAccessToken,
                      session.proofKeyThumbprint == nil else {
                    throw ConnectAuthError.invalidCredential(reason: "invalid_credential")
                }
                session.lastConnectedAt = now
                sessionsByTokenHash[tokenHash] = session
                return Self.principal(from: session)
            }
        }

        if let cookieHeader = Self.headerValue("cookie", in: headers),
           let cookieToken = Self.extractCookie(named: ConnectAuthConstants.sessionCookieName, from: cookieHeader),
           !cookieToken.isEmpty {
            let tokenHash = Self.hashToken(cookieToken)
            guard var session = sessionsByTokenHash[tokenHash],
                  session.expiresAt > now,
                  session.method == .browserSessionCookie,
                  session.proofKeyThumbprint == nil else {
                throw ConnectAuthError.invalidCredential(reason: "invalid_credential")
            }
            session.lastConnectedAt = now
            sessionsByTokenHash[tokenHash] = session
            return Self.principal(from: session)
        }

        throw ConnectAuthError.missingCredential
    }

    /// Validates `wsTicket` + DPoP proof (`&dpop=` query or `DPoP` header) binding `ath` to `wsTicket`.
    func authenticateWebSocketUpgrade(
        wsTicket: String?,
        dpopProof: String?,
        headers: [String: String],
        method: String = "GET",
        url: String,
        use: ConnectWebSocketTicketUse = .rpc,
        now: Date = Date()
    ) throws -> ConnectAuthenticatedPrincipal {
        purgeExpiredIfNeeded(now: now)
        if let ticket = wsTicket?.trimmingCharacters(in: .whitespacesAndNewlines), !ticket.isEmpty {
            guard let storedTicket = webSocketTickets[ticket], storedTicket.expiresAt > now else {
                throw ConnectAuthError.invalidCredential(reason: "invalid_credential")
            }
            if let ticketUse = storedTicket.use, ticketUse != use {
                throw ConnectAuthError.invalidCredential(reason: "invalid_credential")
            }
            guard var session = sessionsByTokenHash.values.first(where: { $0.sessionId == storedTicket.sessionId }),
                  session.expiresAt > now else {
                throw ConnectAuthError.invalidCredential(reason: "invalid_credential")
            }

            // For dpop-access-token sessions (or thumbprint-bound tickets), validate `ath` against `wsTicket`.
            let expectedThumbprint = storedTicket.proofKeyThumbprint ?? (session.method == .dpopAccessToken ? session.proofKeyThumbprint : nil)
            if let expectedThumbprint {
                let headerProof = Self.headerValue("dpop", in: headers)?.trimmingCharacters(in: .whitespacesAndNewlines)
                let resolvedProof = (headerProof?.isEmpty == false ? headerProof : nil) ?? dpopProof
                let verified = try ConnectDPoPVerifier.verify(
                    proof: resolvedProof,
                    method: method,
                    url: url,
                    now: now,
                    expectedThumbprint: expectedThumbprint,
                    expectedAccessToken: ticket
                )
                try checkAndRecordReplay(thumbprint: verified.thumbprint, jti: verified.jti, now: now, consume: true)
            }

            // Consume single-use RPC/untyped tickets on upgrade; media routes share a ticket across requests.
            if storedTicket.use != .media {
                webSocketTickets.removeValue(forKey: ticket)
            }

            session.lastConnectedAt = now
            sessionsByTokenHash[session.tokenHash] = session
            return Self.principal(from: session)
        }

        return try authenticateHTTPRequest(headers: headers, method: method, url: url, now: now)
    }

    // MARK: - Helpers

    /// Normalizes typed pairing codes (`XXXX-XXXX-XXXX` -> `XXXXXXXXXXXX`) while leaving non-pairing credentials intact.
    nonisolated static func normalizePairingCredential(_ credential: String) -> String {
        let trimmed = credential.trimmingCharacters(in: .whitespacesAndNewlines)
        let compact = String(trimmed.filter { !$0.isWhitespace && $0 != "-" })
        let alphabet = Set(ConnectAuthConstants.pairingCodeAlphabet)
        let upper = compact.uppercased()
        if upper.count == ConnectAuthConstants.pairingCodeLength, upper.allSatisfy({ alphabet.contains($0) }) {
            return upper
        }
        return trimmed
    }

    private func checkAndRecordReplay(thumbprint: String, jti: String, now: Date, consume: Bool) throws {
        let key = "\(thumbprint):\(jti)"
        let replayTTL = Double(ConnectAuthConstants.dpopMaxClockSkewSeconds * 2)
        if let seenAt = consumedDPoPJTIs[key],
           now.timeIntervalSince(seenAt) <= replayTTL {
            throw ConnectAuthError.invalidCredential(reason: "invalid_credential", dpopFailureReason: "replay")
        }
        if consume {
            if consumedDPoPJTIs.count >= Self.maxConsumedDPoPJTIs {
                purgeExpiredIfNeeded(now: now, force: true)
                if consumedDPoPJTIs.count >= Self.maxConsumedDPoPJTIs {
                    let dropCount = max(1, Self.maxConsumedDPoPJTIs / 4)
                    let oldest = consumedDPoPJTIs
                        .sorted { $0.value < $1.value }
                        .prefix(dropCount)
                        .map(\.key)
                    for k in oldest {
                        consumedDPoPJTIs.removeValue(forKey: k)
                    }
                }
            }
            consumedDPoPJTIs[key] = now
        }
    }

    private func purgeExpiredIfNeeded(now: Date, force: Bool = false) {
        if !force,
           abs(now.timeIntervalSince(lastPurgeAt)) < Self.minPurgeInterval,
           consumedDPoPJTIs.count < Self.maxConsumedDPoPJTIs {
            return
        }
        lastPurgeAt = now

        let replayTTL = Double(ConnectAuthConstants.dpopMaxClockSkewSeconds * 2)
        let expiredJTIs = consumedDPoPJTIs.compactMap { now.timeIntervalSince($0.value) > replayTTL ? $0.key : nil }
        for k in expiredJTIs { consumedDPoPJTIs.removeValue(forKey: k) }

        let expiredRotated = recentlyRotatedTokens.compactMap { $0.value.graceExpiresAt <= now ? $0.key : nil }
        for k in expiredRotated { recentlyRotatedTokens.removeValue(forKey: k) }

        let expiredTickets = webSocketTickets.compactMap { $0.value.expiresAt <= now ? $0.key : nil }
        for k in expiredTickets { webSocketTickets.removeValue(forKey: k) }

        let expiredPairings = pairingCredentials.compactMap { ($0.value.consumed || $0.value.expiresAt <= now) ? $0.key : nil }
        for k in expiredPairings { pairingCredentials.removeValue(forKey: k) }

        let expiredSessions = sessionsByTokenHash.compactMap { key, session -> String? in
            let keepUntil = max(session.expiresAt, session.renewalWindowExpiresAt ?? session.expiresAt)
            return keepUntil <= now ? key : nil
        }
        for k in expiredSessions { sessionsByTokenHash.removeValue(forKey: k) }
    }

    private static func principal(from session: StoredSession) -> ConnectAuthenticatedPrincipal {
        ConnectAuthenticatedPrincipal(
            sessionId: session.sessionId,
            subject: session.subject,
            method: session.method,
            scopes: Set(session.scopes),
            proofKeyThumbprint: session.proofKeyThumbprint,
            expiresAt: session.expiresAt
        )
    }

    static func headerValue(_ name: String, in headers: [String: String]) -> String? {
        let lower = name.lowercased()
        if let exact = headers[lower] { return exact }
        for (key, value) in headers where key.lowercased() == lower {
            return value
        }
        return nil
    }

    static func extractCookie(named name: String, from cookieHeader: String) -> String? {
        for part in cookieHeader.split(separator: ";") {
            let trimmed = part.trimmingCharacters(in: .whitespacesAndNewlines)
            let eq = trimmed.split(separator: "=", maxSplits: 1, omittingEmptySubsequences: false)
            if eq.count == 2, String(eq[0]) == name {
                return String(eq[1])
            }
        }
        return nil
    }

    private final class LockedCookieDateFormatter: @unchecked Sendable {
        private let lock = NSLock()
        private let formatter: DateFormatter

        init() {
            let fmt = DateFormatter()
            fmt.locale = Locale(identifier: "en_US_POSIX")
            fmt.timeZone = TimeZone(secondsFromGMT: 0)
            fmt.dateFormat = "EEE, dd MMM yyyy HH:mm:ss 'GMT'"
            self.formatter = fmt
        }

        func string(from date: Date) -> String {
            lock.lock()
            defer { lock.unlock() }
            return formatter.string(from: date)
        }
    }

    private static let cookieDateFormatter = LockedCookieDateFormatter()

    static func buildSessionCookieHeader(token: String, expiresAt: Date, secure: Bool) -> String {
        let expiresFormatted = cookieDateFormatter.string(from: expiresAt)
        var parts = [
            "\(ConnectAuthConstants.sessionCookieName)=\(token)",
            "Path=/",
            "Expires=\(expiresFormatted)",
            "HttpOnly",
            "SameSite=Lax",
        ]
        if secure {
            parts.append("Secure")
        }
        return parts.joined(separator: "; ")
    }

    private static func secureRandomBytes(count: Int) -> [UInt8] {
        guard count > 0 else { return [] }
        var bytes = [UInt8](repeating: 0, count: count)
        let status = SecRandomCopyBytes(kSecRandomDefault, count, &bytes)
        if status == errSecSuccess {
            return bytes
        }
        var rng = SystemRandomNumberGenerator()
        for idx in 0..<count {
            bytes[idx] = UInt8.random(in: 0...255, using: &rng)
        }
        return bytes
    }

    static func randomTokenHex(byteCount: Int) -> String {
        let bytes = secureRandomBytes(count: byteCount)
        return bytes.map { String(format: "%02x", $0) }.joined()
    }

    static func isoString(_ date: Date) -> String {
        date.formatted(.iso8601.year().month().day().time(includingFractionalSeconds: true).timeZone(separator: .omitted))
    }
}

private extension String {
    var nilIfEmpty: String? {
        isEmpty ? nil : self
    }
}

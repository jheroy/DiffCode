import CryptoKit
import Foundation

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
        if abs(nowSeconds - payload.iat) > maxSkewSeconds {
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

actor ConnectAuthService {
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
        var pendingDeviceName: String?
        var pendingPlatform: String?
        var pendingVerificationCode: String?
        var consumed: Bool
    }

    private struct StoredSession: Codable, Sendable {
        var sessionId: String
        var token: String
        var subject: String
        var method: ConnectSessionMethod
        var scopes: [String]
        var proofKeyThumbprint: String?
        var issuedAt: Date
        var expiresAt: Date
        var renewalWindowExpiresAt: Date?
        var lastConnectedAt: Date?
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
        var graceExpiresAt: Date
    }

    private struct PersistedKeyState: Codable, Sendable {
        var environmentID: String
        var privateKeyBase64: String
        var approvedDevices: [ConnectedClientDevice]
        var sessions: [StoredSession]?
    }

    let environmentID: String
    private let hostSigningKey: Curve25519.Signing.PrivateKey
    private let stateFileURL: URL?

    private var pairingCredentials: [String: StoredPairingCredential] = [:] // keyed by code
    private var sessionsByToken: [String: StoredSession] = [:]
    private var recentlyRotatedTokens: [String: RecentlyRotatedToken] = [:] // keyed by prior token
    private var webSocketTickets: [String: StoredWebSocketTicket] = [:]
    private var approvedDevicesByThumbprint: [String: ConnectedClientDevice] = [:]
    private var consumedDPoPJTIs: [String: Date] = [:]

    init(
        environmentID: String? = nil,
        storageDirectory: URL? = nil,
        persistToDisk: Bool = true
    ) {
        if persistToDisk {
            let dir = storageDirectory ?? Self.defaultStorageDirectory()
            let fileURL = dir.appendingPathComponent("connect-auth-state.json")
            self.stateFileURL = fileURL
            if let data = try? Data(contentsOf: fileURL),
               let persisted = try? JSONDecoder().decode(PersistedKeyState.self, from: data),
               let keyData = Data(base64Encoded: persisted.privateKeyBase64),
               let loadedKey = try? Curve25519.Signing.PrivateKey(rawRepresentation: keyData) {
                self.environmentID = environmentID ?? persisted.environmentID
                self.hostSigningKey = loadedKey
                for device in persisted.approvedDevices {
                    self.approvedDevicesByThumbprint[device.proofKeyThumbprint] = device
                }
                let now = Date()
                for var session in persisted.sessions ?? [] {
                    let keepUntil = max(session.expiresAt, session.renewalWindowExpiresAt ?? session.expiresAt)
                    if keepUntil > now {
                        session.scopes = Self.upgradingStandardScopesIfNeeded(session.scopes)
                        self.sessionsByToken[session.token] = session
                    }
                }
            } else {
                self.environmentID = environmentID ?? UUID().uuidString.lowercased()
                self.hostSigningKey = Curve25519.Signing.PrivateKey()
                let initial = PersistedKeyState(
                    environmentID: self.environmentID,
                    privateKeyBase64: self.hostSigningKey.rawRepresentation.base64EncodedString(),
                    approvedDevices: [],
                    sessions: []
                )
                try? FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
                if let encoded = try? JSONEncoder().encode(initial) {
                    try? encoded.write(to: fileURL, options: .atomic)
                }
            }
        } else {
            self.stateFileURL = nil
            self.environmentID = environmentID ?? UUID().uuidString.lowercased()
            self.hostSigningKey = Curve25519.Signing.PrivateKey()
        }
    }

    private static func defaultStorageDirectory() -> URL {
        let appSupport = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask).first
            ?? URL(fileURLWithPath: NSTemporaryDirectory())
        return appSupport.appendingPathComponent("DiffCode/Connect", isDirectory: true)
    }

    private func persistState(now: Date = Date()) {
        guard let stateFileURL else { return }
        let activeSessions = sessionsByToken.values.filter { session in
            let keepUntil = max(session.expiresAt, session.renewalWindowExpiresAt ?? session.expiresAt)
            return keepUntil > now
        }
        let snapshot = PersistedKeyState(
            environmentID: environmentID,
            privateKeyBase64: hostSigningKey.rawRepresentation.base64EncodedString(),
            approvedDevices: Array(approvedDevicesByThumbprint.values),
            sessions: Array(activeSessions)
        )
        try? FileManager.default.createDirectory(at: stateFileURL.deletingLastPathComponent(), withIntermediateDirectories: true)
        if let data = try? JSONEncoder().encode(snapshot) {
            try? data.write(to: stateFileURL, options: .atomic)
        }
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
        var bytes = [UInt8](repeating: 0, count: ConnectAuthConstants.pairingCodeLength)
        _ = SecRandomCopyBytes(kSecRandomDefault, bytes.count, &bytes)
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
        purgeExpired(now: now)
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

    func approveConnectDevice(pairingLinkId: String, now: Date = Date()) -> Bool {
        guard let (code, link) = pairingCredentials.first(where: { $0.value.id == pairingLinkId || $0.key == pairingLinkId }),
              let thumbprint = link.pendingProofKeyThumbprint else {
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
        pairingCredentials[code]?.requiresConnectApproval = false
        persistState()
        return true
    }

    func revokeConnectDevice(proofKeyThumbprint: String) -> Bool {
        let removedDevice = approvedDevicesByThumbprint.removeValue(forKey: proofKeyThumbprint) != nil
        var removedSessions = false
        for (token, session) in sessionsByToken where session.proofKeyThumbprint == proofKeyThumbprint {
            sessionsByToken.removeValue(forKey: token)
            removedSessions = true
        }
        for (oldToken, rotated) in recentlyRotatedTokens where rotated.proofKeyThumbprint == proofKeyThumbprint {
            recentlyRotatedTokens.removeValue(forKey: oldToken)
        }
        if removedDevice || removedSessions {
            persistState()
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
        purgeExpired(now: now)
        guard let req = try? JSONDecoder().decode(ConnectBrowserSessionRequest.self, from: body) else {
            throw ConnectAuthError.invalidRequest(reason: "invalid_request")
        }
        let code = Self.normalizePairingCredential(req.credential)
        guard var link = pairingCredentials[code], !link.consumed, link.expiresAt > now else {
            throw ConnectAuthError.invalidCredential(reason: "invalid_credential")
        }
        if link.requiresConnectApproval || link.isCloudConnect {
            throw ConnectAuthError.invalidCredential(reason: "invalid_credential", dpopFailureReason: "invalid_proof")
        }
        link.consumed = true
        pairingCredentials[code] = link

        let token = Self.randomTokenHex(byteCount: 32)
        let sessionId = UUID().uuidString.lowercased()
        let expiresAt = now.addingTimeInterval(ConnectAuthConstants.slidingSessionWindow)
        let session = StoredSession(
            sessionId: sessionId,
            token: token,
            subject: "one-time-token",
            method: .browserSessionCookie,
            scopes: link.scopes,
            proofKeyThumbprint: nil,
            issuedAt: now,
            expiresAt: expiresAt,
            renewalWindowExpiresAt: nil,
            lastConnectedAt: now
        )
        sessionsByToken[token] = session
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
        purgeExpired(now: now)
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

        var verifiedThumbprint: String?
        if let dpopProof {
            // Note: bootstrap exchange leaves DPoP JTI unconsumed until device approval if pending.
            let proof = try ConnectDPoPVerifier.verify(
                proof: dpopProof,
                method: "POST",
                url: requestURL,
                now: now
            )
            try checkAndRecordReplay(thumbprint: proof.thumbprint, jti: proof.jti, now: now, consume: false)
            verifiedThumbprint = proof.thumbprint
        }

        // Device approval check for T3 Connect or approval-gated pairing links.
        // Require a DPoP proof key so unapproved clients cannot bypass approval with Bearer.
        if link.requiresConnectApproval || link.isCloudConnect {
            guard let thumbprint = verifiedThumbprint else {
                throw ConnectAuthError.invalidCredential(reason: "invalid_credential", dpopFailureReason: "invalid_proof")
            }
            if approvedDevicesByThumbprint[thumbprint] == nil {
                let verificationCode = Self.connectDeviceVerificationCode(proofKeyThumbprint: thumbprint)
                link.pendingProofKeyThumbprint = thumbprint
                link.pendingVerificationCode = verificationCode
                link.pendingDeviceName = form.client_label ?? link.label ?? "T3 Mobile"
                link.pendingPlatform = form.client_device_type ?? form.client_os ?? "mobile"
                pairingCredentials[code] = link
                throw ConnectAuthError.connectApprovalPending(
                    traceId: UUID().uuidString.lowercased(),
                    verificationCode: verificationCode
                )
            }
        }

        // Consume the one-time credential and record DPoP replay marker if present.
        if let dpopProof, let thumbprint = verifiedThumbprint {
            let proof = try ConnectDPoPVerifier.verify(
                proof: dpopProof,
                method: "POST",
                url: requestURL,
                now: now,
                expectedThumbprint: thumbprint
            )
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
        let expiresAt = now.addingTimeInterval(ConnectAuthConstants.accessTokenTTL)
        let renewalWindow = isDPoP ? now.addingTimeInterval(ConnectAuthConstants.slidingSessionWindow) : nil
        let session = StoredSession(
            sessionId: UUID().uuidString.lowercased(),
            token: token,
            subject: link.isCloudConnect ? "cloud-connect" : "one-time-token",
            method: isDPoP ? .dpopAccessToken : .bearerAccessToken,
            scopes: grantedScopes,
            proofKeyThumbprint: verifiedThumbprint,
            issuedAt: now,
            expiresAt: expiresAt,
            renewalWindowExpiresAt: renewalWindow,
            lastConnectedAt: now
        )
        sessionsByToken[token] = session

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

        return try makeAccessTokenHTTPResponse(session: session, now: now)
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
        let existingSession = sessionsByToken[form.subject_token]
        let graceSession: StoredSession? = {
            guard existingSession == nil,
                  let rotated = recentlyRotatedTokens[form.subject_token],
                  rotated.graceExpiresAt > now else {
                return nil
            }
            return sessionsByToken.values.first(where: {
                $0.sessionId == rotated.sessionId &&
                $0.proofKeyThumbprint == rotated.proofKeyThumbprint &&
                ($0.renewalWindowExpiresAt ?? .distantPast) > now
            })
        }()
        let isGraceHit = (existingSession == nil && graceSession != nil)
        guard let targetSession = existingSession ?? graceSession,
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
        if isGraceHit {
            var active = targetSession
            active.lastConnectedAt = now
            sessionsByToken[active.token] = active
            responseSession = active
        } else {
            // Rotate access token, slide the 30-day renewal window forward, and keep a short grace window
            // so concurrent or retried renewal requests still holding the prior token remain idempotent.
            sessionsByToken.removeValue(forKey: form.subject_token)
            recentlyRotatedTokens[form.subject_token] = RecentlyRotatedToken(
                sessionId: targetSession.sessionId,
                proofKeyThumbprint: thumbprint,
                graceExpiresAt: now.addingTimeInterval(ConnectAuthConstants.tokenRotationGraceWindow)
            )
            let newToken = Self.randomTokenHex(byteCount: 32)
            let newExpiresAt = now.addingTimeInterval(ConnectAuthConstants.accessTokenTTL)
            let newRenewalEnd = now.addingTimeInterval(ConnectAuthConstants.slidingSessionWindow)
            let renewedScopes = Self.upgradingStandardScopesIfNeeded(targetSession.scopes)
            let renewedSession = StoredSession(
                sessionId: targetSession.sessionId,
                token: newToken,
                subject: targetSession.subject,
                method: .dpopAccessToken,
                scopes: renewedScopes,
                proofKeyThumbprint: thumbprint,
                issuedAt: targetSession.issuedAt,
                expiresAt: newExpiresAt,
                renewalWindowExpiresAt: newRenewalEnd,
                lastConnectedAt: now
            )
            sessionsByToken[newToken] = renewedSession
            responseSession = renewedSession
        }
        if var device = approvedDevicesByThumbprint[thumbprint] {
            device.lastSeenAt = now
            approvedDevicesByThumbprint[thumbprint] = device
        }
        persistState(now: now)
        return try makeAccessTokenHTTPResponse(session: responseSession, now: now)
    }

    private func makeAccessTokenHTTPResponse(session: StoredSession, now: Date) throws -> ConnectHTTPResponsePayload {
        let expiresIn = max(0, Int(session.expiresAt.timeIntervalSince(now)))
        let result = ConnectAccessTokenResult(
            access_token: session.token,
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
        purgeExpired(now: now)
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
        purgeExpired(now: now)
        if let authHeader = Self.headerValue("authorization", in: headers) {
            if authHeader.lowercased().hasPrefix("dpop ") {
                let token = String(authHeader.dropFirst(5)).trimmingCharacters(in: .whitespacesAndNewlines)
                guard !token.isEmpty,
                      var session = sessionsByToken[token],
                      session.expiresAt > now,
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
                sessionsByToken[token] = session
                return Self.principal(from: session)
            } else if authHeader.lowercased().hasPrefix("bearer ") {
                let token = String(authHeader.dropFirst(7)).trimmingCharacters(in: .whitespacesAndNewlines)
                guard !token.isEmpty,
                      var session = sessionsByToken[token],
                      session.expiresAt > now,
                      session.proofKeyThumbprint == nil else {
                    throw ConnectAuthError.invalidCredential(reason: "invalid_credential")
                }
                session.lastConnectedAt = now
                sessionsByToken[token] = session
                return Self.principal(from: session)
            }
        }

        if let cookieHeader = Self.headerValue("cookie", in: headers),
           let cookieToken = Self.extractCookie(named: ConnectAuthConstants.sessionCookieName, from: cookieHeader),
           var session = sessionsByToken[cookieToken],
           session.expiresAt > now {
            session.lastConnectedAt = now
            sessionsByToken[cookieToken] = session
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
        purgeExpired(now: now)
        if let ticket = wsTicket?.trimmingCharacters(in: .whitespacesAndNewlines), !ticket.isEmpty {
            guard let storedTicket = webSocketTickets[ticket], storedTicket.expiresAt > now else {
                throw ConnectAuthError.invalidCredential(reason: "invalid_credential")
            }
            if let ticketUse = storedTicket.use, ticketUse != use {
                throw ConnectAuthError.invalidCredential(reason: "invalid_credential")
            }
            guard var session = sessionsByToken.values.first(where: { $0.sessionId == storedTicket.sessionId }),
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
            sessionsByToken[session.token] = session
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
        if let seenAt = consumedDPoPJTIs[key],
           now.timeIntervalSince(seenAt) <= Double(ConnectAuthConstants.dpopMaxClockSkewSeconds * 2) {
            throw ConnectAuthError.invalidCredential(reason: "invalid_credential", dpopFailureReason: "replay")
        }
        if consume {
            consumedDPoPJTIs[key] = now
        }
    }

    private func purgeExpired(now: Date) {
        let replayTTL = Double(ConnectAuthConstants.dpopMaxClockSkewSeconds * 2)
        consumedDPoPJTIs = consumedDPoPJTIs.filter { now.timeIntervalSince($0.value) <= replayTTL }
        recentlyRotatedTokens = recentlyRotatedTokens.filter { $0.value.graceExpiresAt > now }
        webSocketTickets = webSocketTickets.filter { $0.value.expiresAt > now }
        pairingCredentials = pairingCredentials.filter { !$0.value.consumed && $0.value.expiresAt > now }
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

    static func buildSessionCookieHeader(token: String, expiresAt: Date, secure: Bool) -> String {
        let formatter = DateFormatter()
        formatter.locale = Locale(identifier: "en_US_POSIX")
        formatter.timeZone = TimeZone(secondsFromGMT: 0)
        formatter.dateFormat = "EEE, dd MMM yyyy HH:mm:ss 'GMT'"
        var parts = [
            "\(ConnectAuthConstants.sessionCookieName)=\(token)",
            "Path=/",
            "Expires=\(formatter.string(from: expiresAt))",
            "HttpOnly",
            "SameSite=Lax",
        ]
        if secure {
            parts.append("Secure")
        }
        return parts.joined(separator: "; ")
    }

    static func randomTokenHex(byteCount: Int) -> String {
        var bytes = [UInt8](repeating: 0, count: byteCount)
        _ = SecRandomCopyBytes(kSecRandomDefault, byteCount, &bytes)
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

import CryptoKit
import Foundation
import XCTest
@testable import DifKit

final class ConnectProtocolTests: XCTestCase {
    // MARK: - Helpers

    private func makeES256DPoPProof(
        privateKey: P256.Signing.PrivateKey,
        method: String,
        url: String,
        jti: String = UUID().uuidString,
        iat: Int64 = Int64(Date().timeIntervalSince1970),
        accessToken: String? = nil
    ) throws -> String {
        let rawPub = privateKey.publicKey.x963Representation
        let x = ConnectBase64URL.encode(rawPub.subdata(in: 1..<33))
        let y = ConnectBase64URL.encode(rawPub.subdata(in: 33..<65))
        let header: [String: Any] = [
            "typ": "dpop+jwt",
            "alg": "ES256",
            "jwk": [
                "kty": "EC",
                "crv": "P-256",
                "x": x,
                "y": y,
            ],
        ]
        var payload: [String: Any] = [
            "htm": method,
            "htu": url,
            "jti": jti,
            "iat": iat,
        ]
        if let accessToken {
            payload["ath"] = ConnectDPoPVerifier.computeAccessTokenHash(accessToken)
        }
        let headerB64 = ConnectBase64URL.encode(try JSONSerialization.data(withJSONObject: header))
        let payloadB64 = ConnectBase64URL.encode(try JSONSerialization.data(withJSONObject: payload))
        let signingInput = "\(headerB64).\(payloadB64)"
        let sig = try privateKey.signature(for: Data(signingInput.utf8))
        return "\(signingInput).\(ConnectBase64URL.encode(sig.rawRepresentation))"
    }

    private func makeEdDSADPoPProof(
        privateKey: Curve25519.Signing.PrivateKey,
        method: String,
        url: String,
        jti: String = UUID().uuidString,
        iat: Int64 = Int64(Date().timeIntervalSince1970),
        accessToken: String? = nil
    ) throws -> String {
        let x = ConnectBase64URL.encode(privateKey.publicKey.rawRepresentation)
        let header: [String: Any] = [
            "typ": "dpop+jwt",
            "alg": "EdDSA",
            "jwk": [
                "kty": "OKP",
                "crv": "Ed25519",
                "x": x,
            ],
        ]
        var payload: [String: Any] = [
            "htm": method,
            "htu": url,
            "jti": jti,
            "iat": iat,
        ]
        if let accessToken {
            payload["ath"] = ConnectDPoPVerifier.computeAccessTokenHash(accessToken)
        }
        let headerB64 = ConnectBase64URL.encode(try JSONSerialization.data(withJSONObject: header))
        let payloadB64 = ConnectBase64URL.encode(try JSONSerialization.data(withJSONObject: payload))
        let signingInput = "\(headerB64).\(payloadB64)"
        let sig = try privateKey.signature(for: Data(signingInput.utf8))
        return "\(signingInput).\(ConnectBase64URL.encode(sig))"
    }

    // MARK: - 1. Effect RPC JSON Round-Trip

    func testEffectRPCMessageJSONRoundTrip() throws {
        let messages: [EffectRPCMessage] = [
            .request(
                id: .string("req-1"),
                tag: "orchestration.dispatchCommand",
                payload: .object(["type": .string("run.interrupt"), "threadId": .string("t-1")]),
                headers: [["x-t3-orchestration-protocol", "2"]],
                isNotification: nil,
                discard: true,
                traceId: "trace-123",
                spanId: "span-456",
                sampled: true
            ),
            .chunk(
                requestId: .int(42),
                values: [
                    .object(["kind": .string("snapshot"), "snapshotSequence": .int(1)]),
                    .object(["kind": .string("synchronized")]),
                ]
            ),
            .exit(
                requestId: .string("req-1"),
                exit: .success(value: .object(["sequence": .int(7)]))
            ),
            .exit(
                requestId: .int(99),
                exit: .failure(cause: [
                    .fail(error: .object(["code": .string("insufficient_scope")])),
                    .interrupt(fiberId: 12),
                ])
            ),
            .ping,
            .pong,
            .ack(requestId: .int(42)),
            .interrupt(requestId: .string("req-2")),
            .eof,
        ]

        for message in messages {
            let encoded = try EffectRPCCodec.encodeMessage(message)
            let decoded = try EffectRPCCodec.decodeMessages(from: encoded)
            XCTAssertEqual(decoded, [message])
        }

        // Batch array decoding compatibility with Effect RpcSerialization.json
        let batchData = try JSONEncoder().encode([EffectRPCMessage.ping, EffectRPCMessage.pong])
        let batchDecoded = try EffectRPCCodec.decodeMessages(from: batchData)
        XCTAssertEqual(batchDecoded, [.ping, .pong])
    }

    // MARK: - 2. Verification Code Determinism

    func testVerificationCodeDeterminism() {
        let thumbprint = "dBjftJeZ4CVP-mB92K27uhbUJU1p1r_wW1gFWFOEjXk"
        let first = ConnectAuthService.connectDeviceVerificationCode(proofKeyThumbprint: thumbprint)
        let second = ConnectAuthService.connectDeviceVerificationCode(proofKeyThumbprint: thumbprint)
        XCTAssertEqual(first, second)
        XCTAssertEqual(first.count, 9) // XXXX-XXXX
        XCTAssertEqual(first[first.index(first.startIndex, offsetBy: 4)], "-")

        let allowed = Set(ConnectAuthConstants.pairingCodeAlphabet)
        let stripped = first.replacingOccurrences(of: "-", with: "")
        XCTAssertTrue(stripped.allSatisfy { allowed.contains($0) })
    }

    // MARK: - 3. Form Decoding & /oauth/token + DPoP Renewal + Device Approval

    func testOAuthTokenFormDecodingAndExchange() async throws {
        let formBody = "grant_type=urn%3Aietf%3Aparams%3Aoauth%3Agrant-type%3Atoken-exchange&subject_token=ABCD1234EFGH&subject_token_type=urn%3At3%3Aparams%3Aoauth%3Atoken-type%3Aenvironment-bootstrap&requested_token_type=urn%3Aietf%3Aparams%3Aoauth%3Atoken-type%3Aaccess_token&client_label=iPhone+16&client_device_type=mobile"
        let decodedForm = try ConnectTokenExchangeRequest.decodeFormURLEncoded(Data(formBody.utf8))
        XCTAssertEqual(decodedForm.grant_type, ConnectAuthConstants.tokenExchangeGrantType)
        XCTAssertEqual(decodedForm.subject_token, "ABCD1234EFGH")
        XCTAssertEqual(decodedForm.client_label, "iPhone 16")
        XCTAssertEqual(decodedForm.client_device_type, "mobile")

        let auth = ConnectAuthService(environmentID: "env-test", persistToDisk: false)
        let issued = await auth.issuePairingCredential(label: "Mobile", requiresConnectApproval: true)
        XCTAssertEqual(issued.credential.count, 12)

        let clientKey = P256.Signing.PrivateKey()
        let tokenURL = "http://127.0.0.1:8080/oauth/token"
        let bodyData = Data(
            "grant_type=\(ConnectAuthConstants.tokenExchangeGrantType)&subject_token=\(issued.credential)&subject_token_type=\(ConnectAuthConstants.bootstrapTokenType)&requested_token_type=\(ConnectAuthConstants.accessTokenType)&client_label=Test+iPhone&client_device_type=mobile".utf8
        )

        // Omitting DPoP on an approval-gated pairing code must be rejected (401 invalid_credential)
        do {
            _ = try await auth.handleOAuthToken(body: bodyData, headers: [:], requestURL: tokenURL)
            XCTFail("Expected invalidCredential when DPoP is missing on approval-gated link")
        } catch let error as ConnectAuthError {
            XCTAssertEqual(error.httpStatus, 401)
            XCTAssertEqual(error.errorPayload.reason, "invalid_credential")
            XCTAssertEqual(error.errorPayload.dpopFailureReason, "invalid_proof")
        }

        // First attempt with DPoP should fail with 403 connect_approval_pending
        let proof1 = try makeES256DPoPProof(privateKey: clientKey, method: "POST", url: tokenURL)
        do {
            _ = try await auth.handleOAuthToken(body: bodyData, headers: ["DPoP": proof1], requestURL: tokenURL)
            XCTFail("Expected connectApprovalPending error")
        } catch let error as ConnectAuthError {
            XCTAssertEqual(error.httpStatus, 403)
            XCTAssertEqual(error.errorPayload.code, "connect_approval_pending")
        }

        // Approve device on host
        let approved = await auth.approveConnectDevice(pairingLinkId: issued.id)
        XCTAssertTrue(approved)

        // Retry exchange with hyphenated/lowercase typed pairing code -> succeeds with 1h DPoP token
        let formattedCode = "\(issued.credential.prefix(4))-\(issued.credential.dropFirst(4).prefix(4))-\(issued.credential.suffix(4))".lowercased()
        let formattedBodyData = Data(
            "grant_type=\(ConnectAuthConstants.tokenExchangeGrantType)&subject_token=\(formattedCode)&subject_token_type=\(ConnectAuthConstants.bootstrapTokenType)&requested_token_type=\(ConnectAuthConstants.accessTokenType)&client_label=Test+iPhone&client_device_type=mobile".utf8
        )
        let proof2 = try makeES256DPoPProof(privateKey: clientKey, method: "POST", url: tokenURL)
        let tokenResponse = try await auth.handleOAuthToken(body: formattedBodyData, headers: ["DPoP": proof2], requestURL: tokenURL)
        XCTAssertEqual(tokenResponse.status, 200)
        let accessTokenResult = try JSONDecoder().decode(ConnectAccessTokenResult.self, from: tokenResponse.body)
        XCTAssertEqual(accessTokenResult.token_type, "DPoP")
        XCTAssertEqual(accessTokenResult.expires_in, 3600)

        // Renew access token with access_token subject_token_type
        let renewBody = Data(
            "grant_type=\(ConnectAuthConstants.tokenExchangeGrantType)&subject_token=\(accessTokenResult.access_token)&subject_token_type=\(ConnectAuthConstants.accessTokenType)&requested_token_type=\(ConnectAuthConstants.accessTokenType)".utf8
        )
        let renewProof = try makeES256DPoPProof(privateKey: clientKey, method: "POST", url: tokenURL)
        let renewResponse = try await auth.handleOAuthToken(body: renewBody, headers: ["DPoP": renewProof], requestURL: tokenURL)
        XCTAssertEqual(renewResponse.status, 200)
        let renewed = try JSONDecoder().decode(ConnectAccessTokenResult.self, from: renewResponse.body)
        XCTAssertNotEqual(renewed.access_token, accessTokenResult.access_token)
        XCTAssertEqual(renewed.token_type, "DPoP")
    }

    func testDPoPRenewalGraceWindowAndSecurityBounds() async throws {
        let auth = ConnectAuthService(environmentID: "env-grace", persistToDisk: false)
        let issued = await auth.issuePairingCredential(label: "Mobile", requiresConnectApproval: false)
        let clientKey = P256.Signing.PrivateKey()
        let attackerKey = P256.Signing.PrivateKey()
        let tokenURL = "http://127.0.0.1:8080/oauth/token"
        let baseNow = Date()

        let bootstrapProof = try makeES256DPoPProof(
            privateKey: clientKey,
            method: "POST",
            url: tokenURL,
            iat: Int64(baseNow.timeIntervalSince1970)
        )
        let bootstrapBody = Data(
            "grant_type=\(ConnectAuthConstants.tokenExchangeGrantType)&subject_token=\(issued.credential)&subject_token_type=\(ConnectAuthConstants.bootstrapTokenType)&requested_token_type=\(ConnectAuthConstants.accessTokenType)".utf8
        )
        let bootstrapResp = try await auth.handleOAuthToken(
            body: bootstrapBody,
            headers: ["DPoP": bootstrapProof],
            requestURL: tokenURL,
            now: baseNow
        )
        let initial = try JSONDecoder().decode(ConnectAccessTokenResult.self, from: bootstrapResp.body)

        // First renewal rotates initial.access_token -> rotated.access_token
        let oldTokenRenewBody = Data(
            "grant_type=\(ConnectAuthConstants.tokenExchangeGrantType)&subject_token=\(initial.access_token)&subject_token_type=\(ConnectAuthConstants.accessTokenType)&requested_token_type=\(ConnectAuthConstants.accessTokenType)".utf8
        )
        let renewProof1 = try makeES256DPoPProof(
            privateKey: clientKey,
            method: "POST",
            url: tokenURL,
            iat: Int64(baseNow.timeIntervalSince1970)
        )
        let renewResp1 = try await auth.handleOAuthToken(
            body: oldTokenRenewBody,
            headers: ["DPoP": renewProof1],
            requestURL: tokenURL,
            now: baseNow
        )
        let rotated = try JSONDecoder().decode(ConnectAccessTokenResult.self, from: renewResp1.body)
        XCTAssertNotEqual(rotated.access_token, initial.access_token)

        // Wrong DPoP key attempting to reuse prior token within grace window must fail with key_mismatch
        let attackerProof = try makeES256DPoPProof(
            privateKey: attackerKey,
            method: "POST",
            url: tokenURL,
            iat: Int64(baseNow.timeIntervalSince1970)
        )
        do {
            _ = try await auth.handleOAuthToken(
                body: oldTokenRenewBody,
                headers: ["DPoP": attackerProof],
                requestURL: tokenURL,
                now: baseNow.addingTimeInterval(1)
            )
            XCTFail("Expected key_mismatch for wrong DPoP key during grace window")
        } catch let error as ConnectAuthError {
            XCTAssertEqual(error.httpStatus, 401)
            XCTAssertEqual(error.errorPayload.dpopFailureReason, "key_mismatch")
        }

        // Concurrent/retried renewal with prior token and valid fresh DPoP proof within grace window returns the same active token
        let renewProof2 = try makeES256DPoPProof(
            privateKey: clientKey,
            method: "POST",
            url: tokenURL,
            iat: Int64(baseNow.timeIntervalSince1970)
        )
        let graceResp = try await auth.handleOAuthToken(
            body: oldTokenRenewBody,
            headers: ["DPoP": renewProof2],
            requestURL: tokenURL,
            now: baseNow.addingTimeInterval(1)
        )
        XCTAssertEqual(graceResp.status, 200)
        let graceToken = try JSONDecoder().decode(ConnectAccessTokenResult.self, from: graceResp.body)
        XCTAssertEqual(graceToken.access_token, rotated.access_token)

        // After the grace window expires, prior token must be rejected
        let expiredProof = try makeES256DPoPProof(
            privateKey: clientKey,
            method: "POST",
            url: tokenURL,
            iat: Int64(baseNow.timeIntervalSince1970)
        )
        do {
            _ = try await auth.handleOAuthToken(
                body: oldTokenRenewBody,
                headers: ["DPoP": expiredProof],
                requestURL: tokenURL,
                now: baseNow.addingTimeInterval(ConnectAuthConstants.tokenRotationGraceWindow + 1)
            )
            XCTFail("Expected invalid_credential after grace window expiry")
        } catch let error as ConnectAuthError {
            XCTAssertEqual(error.httpStatus, 401)
            XCTAssertEqual(error.errorPayload.reason, "invalid_credential")
            XCTAssertNil(error.errorPayload.dpopFailureReason)
        }

        // Revoking the device immediately invalidates any active grace window
        let devices = await auth.listConnectedDevices()
        let thumbprint = try XCTUnwrap(devices.first?.proofKeyThumbprint)
        let newTokenRenewBody = Data(
            "grant_type=\(ConnectAuthConstants.tokenExchangeGrantType)&subject_token=\(rotated.access_token)&subject_token_type=\(ConnectAuthConstants.accessTokenType)&requested_token_type=\(ConnectAuthConstants.accessTokenType)".utf8
        )
        let renewProof3 = try makeES256DPoPProof(
            privateKey: clientKey,
            method: "POST",
            url: tokenURL,
            iat: Int64(baseNow.timeIntervalSince1970)
        )
        _ = try await auth.handleOAuthToken(
            body: newTokenRenewBody,
            headers: ["DPoP": renewProof3],
            requestURL: tokenURL,
            now: baseNow.addingTimeInterval(2)
        )
        let revoked = await auth.revokeConnectDevice(proofKeyThumbprint: thumbprint)
        XCTAssertTrue(revoked)
        let postRevokeProof = try makeES256DPoPProof(
            privateKey: clientKey,
            method: "POST",
            url: tokenURL,
            iat: Int64(baseNow.timeIntervalSince1970)
        )
        do {
            _ = try await auth.handleOAuthToken(
                body: newTokenRenewBody,
                headers: ["DPoP": postRevokeProof],
                requestURL: tokenURL,
                now: baseNow.addingTimeInterval(3)
            )
            XCTFail("Expected invalid_credential after device revocation")
        } catch let error as ConnectAuthError {
            XCTAssertEqual(error.httpStatus, 401)
            XCTAssertEqual(error.errorPayload.reason, "invalid_credential")
        }
    }

    // MARK: - 4. DPoP Proof & `ath` Validation on `wsTicket`

    func testDPoPAndWSTicketAthValidation() async throws {
        let auth = ConnectAuthService(environmentID: "env-ws", persistToDisk: false)
        let issued = await auth.issuePairingCredential(label: "EdDSA Device", requiresConnectApproval: false)
        let edKey = Curve25519.Signing.PrivateKey()
        let tokenURL = "http://127.0.0.1:8080/oauth/token"

        let tokenProof = try makeEdDSADPoPProof(privateKey: edKey, method: "POST", url: tokenURL)
        let exchangeBody = Data(
            "grant_type=\(ConnectAuthConstants.tokenExchangeGrantType)&subject_token=\(issued.credential)&subject_token_type=\(ConnectAuthConstants.bootstrapTokenType)&requested_token_type=\(ConnectAuthConstants.accessTokenType)".utf8
        )
        let tokenResp = try await auth.handleOAuthToken(body: exchangeBody, headers: ["DPoP": tokenProof], requestURL: tokenURL)
        let accessResult = try JSONDecoder().decode(ConnectAccessTokenResult.self, from: tokenResp.body)

        // Mint WS ticket over authenticated HTTP
        let ticketURL = "http://127.0.0.1:8080/api/auth/websocket-ticket/rpc"
        let ticketMintProof = try makeEdDSADPoPProof(
            privateKey: edKey,
            method: "POST",
            url: ticketURL,
            accessToken: accessResult.access_token
        )
        let principal = try await auth.authenticateHTTPRequest(
            headers: [
                "Authorization": "DPoP \(accessResult.access_token)",
                "DPoP": ticketMintProof,
            ],
            method: "POST",
            url: ticketURL
        )
        let wsTicket = await auth.issueWebSocketTicket(for: principal, use: .rpc)

        // Attempt WS upgrade with wrong `ath` -> must fail 401 invalid_credential
        let wsURL = "http://127.0.0.1:8080/ws?orchestrationProtocol=2&wsTicket=\(wsTicket.ticket)"
        let wrongAthProof = try makeEdDSADPoPProof(
            privateKey: edKey,
            method: "GET",
            url: wsURL,
            accessToken: "wrong-ticket"
        )
        do {
            _ = try await auth.authenticateWebSocketUpgrade(
                wsTicket: wsTicket.ticket,
                dpopProof: wrongAthProof,
                headers: [:],
                method: "GET",
                url: wsURL,
                use: .rpc
            )
            XCTFail("Expected token_mismatch error")
        } catch let error as ConnectAuthError {
            XCTAssertEqual(error.httpStatus, 401)
            XCTAssertEqual(error.errorPayload.reason, "invalid_credential")
            XCTAssertEqual(error.errorPayload.dpopFailureReason, "token_mismatch")
        }

        // Attempt WS upgrade with valid `ath` bound to `wsTicket.ticket` -> succeeds
        let validAthProof = try makeEdDSADPoPProof(
            privateKey: edKey,
            method: "GET",
            url: wsURL,
            accessToken: wsTicket.ticket
        )
        let wsPrincipal = try await auth.authenticateWebSocketUpgrade(
            wsTicket: wsTicket.ticket,
            dpopProof: validAthProof,
            headers: [:],
            method: "GET",
            url: wsURL,
            use: .rpc
        )
        XCTAssertEqual(wsPrincipal.sessionId, principal.sessionId)

        // Replaying the same HTTP DPoP JTI must fail with replay
        do {
            _ = try await auth.authenticateHTTPRequest(
                headers: [
                    "Authorization": "DPoP \(accessResult.access_token)",
                    "DPoP": ticketMintProof,
                ],
                method: "POST",
                url: ticketURL
            )
            XCTFail("Expected HTTP DPoP replay rejection")
        } catch let error as ConnectAuthError {
            XCTAssertEqual(error.httpStatus, 401)
            XCTAssertEqual(error.errorPayload.dpopFailureReason, "replay")
        }

        // Replaying the same ticket (even with a fresh JTI) must fail because .rpc wsTicket is single-use
        let freshProof = try makeEdDSADPoPProof(
            privateKey: edKey,
            method: "GET",
            url: wsURL,
            accessToken: wsTicket.ticket
        )
        do {
            _ = try await auth.authenticateWebSocketUpgrade(
                wsTicket: wsTicket.ticket,
                dpopProof: freshProof,
                headers: [:],
                method: "GET",
                url: wsURL,
                use: .rpc
            )
            XCTFail("Expected single-use wsTicket rejection")
        } catch let error as ConnectAuthError {
            XCTAssertEqual(error.httpStatus, 401)
            XCTAssertEqual(error.errorPayload.reason, "invalid_credential")
        }
    }

    // MARK: - 5. /.well-known/t3/environment & V2 Shell / Bounded Projection Payloads

    func testWellKnownEnvironmentPayload() async throws {
        let auth = ConnectAuthService(environmentID: "env-abc-123", persistToDisk: false)
        let projectID = UUID()
        let threadID = UUID()
        let thread = AgentThreadRecord(
            id: threadID,
            title: "Test Thread",
            origin: .t3Connect,
            projectID: projectID,
            turns: [AgentTurnRecord(userMessage: "Hello", assistantMarkdown: "World", status: .completed)]
        )
        let router = EffectRPCRouter(
            authService: auth,
            bridge: ConnectServiceBridge(
                environmentLabel: "Test Mac Studio",
                serverVersion: "2.3.4",
                listProjects: {
                    [ConnectProjectSummary(id: projectID.uuidString.lowercased(), title: "DiffCode", workspaceRoot: "/tmp/dif")]
                }
            )
        )
        let response = try await router.handleWellKnownEnvironment()
        XCTAssertEqual(response.status, 200)
        let descriptor = try JSONDecoder().decode(ConnectEnvironmentDescriptor.self, from: response.body)
        XCTAssertEqual(descriptor.environmentId, "env-abc-123")
        XCTAssertEqual(descriptor.label, "Test Mac Studio")
        XCTAssertEqual(descriptor.platform.os, "darwin")
        XCTAssertEqual(descriptor.serverVersion, "2.3.4")
        XCTAssertEqual(descriptor.orchestrationProtocolVersion, 2)
        XCTAssertTrue(descriptor.capabilities.accessTokenRenewal)
        XCTAssertTrue(descriptor.capabilities.threadForceStop)

        // Check OrchestrationProjectShell fields (`defaultModelSelection` and `scripts`)
        let principal = ConnectAuthenticatedPrincipal(
            sessionId: "s1",
            subject: "one-time-token",
            method: .dpopAccessToken,
            scopes: ["orchestration:read"],
            proofKeyThumbprint: "tp",
            expiresAt: Date().addingTimeInterval(3600)
        )
        let projectsResp = try await router.handleProjectsSnapshot(principal: principal)
        let projectsJSON = try XCTUnwrap(try JSONSerialization.jsonObject(with: projectsResp.body) as? [String: Any])
        let projectsArray = try XCTUnwrap(projectsJSON["projects"] as? [[String: Any]])
        XCTAssertEqual(projectsArray.count, 1)
        XCTAssertTrue(projectsArray[0].keys.contains("defaultModelSelection"))
        XCTAssertNotNil(projectsArray[0]["scripts"] as? [Any])

        // Check Relay awareness deepLink format (`/threads/:envId/:threadId`)
        XCTAssertEqual(
            CloudRelayAndNotifyService.buildAwarenessDeepLink(
                environmentID: "env-abc-123",
                threadID: thread.id.uuidString.lowercased()
            ),
            "/threads/env-abc-123/\(thread.id.uuidString.lowercased())"
        )
    }

    // MARK: - 6. WebSocket RFC 6455 Framing & Sec-WebSocket-Accept

    func testWebSocketRFC6455MaskingUnmaskingAndAcceptKey() throws {
        // RFC 6455 Section 1.3 test vector
        let accept = WebSocketFrameCodec.computeAcceptKey(for: "dGhlIHNhbXBsZSBub25jZQ==")
        XCTAssertEqual(accept, "s3pPLMBiTxaQ9kYGzzhZRbK+xOo=")

        // Short masked frame
        let message = Data("{\"_tag\":\"Ping\"}".utf8)
        let maskKey: [UInt8] = [0x37, 0xFA, 0x21, 0x3D]
        let encoded = WebSocketFrameCodec.encode(opcode: .text, payload: message, fin: true, maskingKey: maskKey)
        var buffer = encoded
        let decoded = try WebSocketFrameCodec.decodeNextFrame(from: &buffer)
        XCTAssertEqual(decoded?.fin, true)
        XCTAssertEqual(decoded?.opcode, .text)
        XCTAssertEqual(decoded?.masked, true)
        XCTAssertEqual(decoded?.payload, message)
        XCTAssertTrue(buffer.isEmpty)

        // Extended 16-bit payload (> 125 bytes)
        let largePayload = Data(repeating: 0x41, count: 4096)
        let largeEncoded = WebSocketFrameCodec.encode(opcode: .text, payload: largePayload, fin: true, maskingKey: maskKey)
        var largeBuffer = largeEncoded
        let largeDecoded = try WebSocketFrameCodec.decodeNextFrame(from: &largeBuffer)
        XCTAssertEqual(largeDecoded?.payload, largePayload)
        XCTAssertTrue(largeBuffer.isEmpty)
    }

    // MARK: - 7. Bark & ntfy Push Payload Formatting

    func testBarkAndNtfyPayloadFormatting() throws {
        let longText = String(repeating: "x", count: 300)
        let event = DirectNotifyEvent(
            kind: .approvalRequested,
            title: "Approval Required",
            preview: longText,
            threadID: UUID(),
            deepLink: "t3code://thread/123"
        )

        let barkConfig = DirectNotifyConfig(
            channel: .bark,
            isEnabled: true,
            endpointURL: "https://api.day.app",
            authToken: "secret",
            topicOrKey: "device-key-1"
        )
        let barkRequest = try CloudRelayAndNotifyService.buildDirectNotifyRequest(config: barkConfig, event: event)
        XCTAssertEqual(barkRequest.url?.absoluteString, "https://api.day.app/push")
        XCTAssertEqual(barkRequest.httpMethod, "POST")
        let barkBody = try XCTUnwrap(barkRequest.httpBody)
        let barkJSON = try XCTUnwrap(try JSONSerialization.jsonObject(with: barkBody) as? [String: String])
        XCTAssertEqual(barkJSON["title"], "Approval Required")
        XCTAssertEqual(barkJSON["device_key"], "device-key-1")
        XCTAssertEqual(barkJSON["url"], "t3code://thread/123")
        XCTAssertLessThanOrEqual(barkJSON["body"]?.count ?? 999, 220)

        let ntfyConfig = DirectNotifyConfig(
            channel: .ntfy,
            isEnabled: true,
            endpointURL: "https://ntfy.sh",
            authToken: "tk_123",
            topicOrKey: "diffcode-alerts"
        )
        let ntfyRequest = try CloudRelayAndNotifyService.buildDirectNotifyRequest(config: ntfyConfig, event: event)
        XCTAssertEqual(ntfyRequest.url?.absoluteString, "https://ntfy.sh/diffcode-alerts")
        XCTAssertEqual(ntfyRequest.value(forHTTPHeaderField: "Title"), "Approval Required")
        XCTAssertEqual(ntfyRequest.value(forHTTPHeaderField: "Priority"), "4")
        XCTAssertEqual(ntfyRequest.value(forHTTPHeaderField: "Click"), "t3code://thread/123")
        XCTAssertEqual(ntfyRequest.value(forHTTPHeaderField: "Authorization"), "Bearer tk_123")
        let ntfyBodyText = String(data: try XCTUnwrap(ntfyRequest.httpBody), encoding: .utf8) ?? ""
        XCTAssertLessThanOrEqual(ntfyBodyText.count, 220)
    }

    // MARK: - 8. Wire Command Mapping & Pre-Turn Checkpoint Diff Ranges

    func testWireRuntimeModeAndRuntimeRequestDecisionMapping() async throws {
        let auth = ConnectAuthService(environmentID: "env-cmd", persistToDisk: false)
        let router = EffectRPCRouter(authService: auth)
        let threadID = UUID()

        // t3code "decline" MUST map to .denyOnce (never .allowOnce)
        let declineCmd = try await router.parseOrchestrationCommand(.object([
            "type": .string("runtime-request.respond"),
            "threadId": .string(threadID.uuidString),
            "requestId": .string("req-1"),
            "decision": .string("decline"),
        ]))
        guard case .resolveRuntimeRequest(_, let declReqID, let declRes) = declineCmd else {
            return XCTFail("Expected resolveRuntimeRequest")
        }
        XCTAssertEqual(declReqID, "req-1")
        XCTAssertEqual(declRes.decision, .denyOnce)

        // accept / acceptForSession / cancel
        let acceptCmd = try await router.parseOrchestrationCommand(.object([
            "type": .string("runtime-request.respond"),
            "threadId": .string(threadID.uuidString),
            "requestId": .string("req-2"),
            "decision": .string("acceptForSession"),
        ]))
        if case .resolveRuntimeRequest(_, _, let res) = acceptCmd {
            XCTAssertEqual(res.decision, .allowAlways)
        } else {
            XCTFail("Expected resolveRuntimeRequest")
        }

        // Omitted decision with answers -> .submitAnswers preserving arrays & scalar strings
        let answersCmd = try await router.parseOrchestrationCommand(.object([
            "type": .string("runtime-request.respond"),
            "threadId": .string(threadID.uuidString),
            "requestId": .string("req-3"),
            "answers": .object([
                "q1": .array([.string("optA"), .string("optB")]),
                "q2": .string("scalarB"),
            ]),
        ]))
        if case .resolveRuntimeRequest(_, _, let res) = answersCmd {
            XCTAssertEqual(res.decision, .submitAnswers)
            XCTAssertEqual(res.answers, ["q1": ["optA", "optB"], "q2": ["scalarB"]])
        } else {
            XCTFail("Expected resolveRuntimeRequest")
        }

        // Unknown decision MUST throw invalid_command instead of falling back to .allowOnce
        do {
            _ = try await router.parseOrchestrationCommand(.object([
                "type": .string("runtime-request.respond"),
                "threadId": .string(threadID.uuidString),
                "requestId": .string("req-bad"),
                "decision": .string("bogus"),
            ]))
            XCTFail("Expected invalid_command for unknown decision")
        } catch let err as ConnectAuthError {
            XCTAssertEqual(err, .invalidRequest(reason: "invalid_command"))
        }

        // Hyphenated t3code RuntimeMode wire strings & camelCase variants
        let modePairs: [(String, RuntimeMode)] = [
            ("read-only", .readOnly),
            ("approval-required", .approvalRequired),
            ("auto-accept-edits", .autoAcceptEdits),
            ("auto", .autoAcceptEdits),
            ("full-access", .fullAccess),
            ("disabled", .disabled),
            ("approvalRequired", .approvalRequired),
        ]
        for (raw, expected) in modePairs {
            let cmd = try await router.parseOrchestrationCommand(.object([
                "type": .string("thread.runtime-mode.set"),
                "threadId": .string(threadID.uuidString),
                "runtimeMode": .string(raw),
            ]))
            if case .setRuntimeMode(_, let parsed) = cmd {
                XCTAssertEqual(parsed, expected, "Failed for \(raw)")
            } else {
                XCTFail("Expected setRuntimeMode for \(raw)")
            }
        }

        do {
            _ = try await router.parseOrchestrationCommand(.object([
                "type": .string("thread.runtime-mode.set"),
                "threadId": .string(threadID.uuidString),
                "runtimeMode": .string("unknown-mode"),
            ]))
            XCTFail("Expected invalid_command for unknown runtimeMode")
        } catch let err as ConnectAuthError {
            XCTAssertEqual(err, .invalidRequest(reason: "invalid_command"))
        }
    }

    @MainActor
    func testPreTurnCheckpointDiffRangeSelection() {
        let t0 = AgentTurnRecord(id: UUID(), userMessage: "First", checkpointID: UUID())
        let t1 = AgentTurnRecord(id: UUID(), userMessage: "Second", checkpointID: UUID())
        let turns = [t0, t1]
        let snapshots = [t0.id: "oid-pre-0", t1.id: "oid-pre-1"]

        XCTAssertEqual(
            AppStore.selectTurnDiffSpec(turns: turns, snapshotsByTurnID: snapshots, fromTurnCount: 0, toTurnCount: 1),
            .range(fromOID: "oid-pre-0", toOID: "oid-pre-1")
        )
        XCTAssertEqual(
            AppStore.selectTurnDiffSpec(turns: turns, snapshotsByTurnID: snapshots, fromTurnCount: 0, toTurnCount: 2),
            .workingTree(fromOID: "oid-pre-0")
        )
        XCTAssertEqual(
            AppStore.selectTurnDiffSpec(turns: turns, snapshotsByTurnID: snapshots, fromTurnCount: 1, toTurnCount: 2),
            .workingTree(fromOID: "oid-pre-1")
        )
        XCTAssertEqual(
            AppStore.selectTurnDiffSpec(turns: turns, snapshotsByTurnID: snapshots, fromTurnCount: 2, toTurnCount: 2),
            .empty
        )
        XCTAssertEqual(
            AppStore.selectTurnDiffSpec(turns: turns, snapshotsByTurnID: snapshots, fromTurnCount: -1, toTurnCount: 1),
            .range(fromOID: "oid-pre-0", toOID: "oid-pre-1")
        )
    }

    // MARK: - 9. Direct Pairing Fixes (ServerConfig Stream, RPC Error Envelopes, frameParts, HTTP Keep-Alive & LAN Order)

    private actor ConnectRPCTestCollector {
        var messages: [EffectRPCMessage] = []
        var tasks: [EffectRPCRequestID: Task<Void, Never>] = [:]

        func append(_ message: EffectRPCMessage) {
            messages.append(message)
        }

        func register(id: EffectRPCRequestID, task: Task<Void, Never>) {
            tasks[id] = task
        }

        func cancel(id: EffectRPCRequestID) {
            tasks[id]?.cancel()
            tasks.removeValue(forKey: id)
        }

        func count() -> Int {
            messages.count
        }

        func snapshotMessages() -> [EffectRPCMessage] {
            messages
        }

        func task(for id: EffectRPCRequestID) -> Task<Void, Never>? {
            tasks[id]
        }
    }

    func testSubscribeServerConfigAndLifecycleKeepStreamOpenAndEmitCompliantSchema() async throws {
        let auth = ConnectAuthService(environmentID: "env-cfg-1", persistToDisk: false)
        let projectID = UUID()
        let providers: [ProviderHealthStatus] = [
            ProviderHealthStatus(
                provider: .agy,
                instanceID: "123e4567-e89b-12d3-a456-426614174000",
                isInstalled: true,
                isAuthenticated: true,
                version: "   ",
                executablePath: "/usr/local/bin/agy",
                transportKind: .acp
            ),
            ProviderHealthStatus(
                provider: .claude,
                instanceID: "claude-main",
                isInstalled: true,
                isAuthenticated: false,
                version: "1.2.3",
                transportKind: .cliStreamJson
            ),
            ProviderHealthStatus(
                provider: .codex,
                instanceID: nil,
                isInstalled: false,
                isAuthenticated: false,
                transportKind: .jsonRpcStdio
            ),
            ProviderHealthStatus(
                provider: .openAIAPI,
                instanceID: "openAIAPI-default",
                isInstalled: true,
                isAuthenticated: true,
                transportKind: .httpAPI
            ),
        ]
        let router = EffectRPCRouter(
            authService: auth,
            bridge: ConnectServiceBridge(
                environmentLabel: "wen的Mac mini",
                serverVersion: "2.3.4",
                listProjects: {
                    [ConnectProjectSummary(id: projectID.uuidString.lowercased(), title: "DiffCode", workspaceRoot: "/tmp/dif-workspace")]
                },
                listProviders: { providers },
                listProviderModels: { status in
                    guard status.provider == .agy else { return [] }
                    return [
                        ProviderModelDescriptor(id: "gemini-2.5-pro", name: "Gemini 2.5 Pro", provider: .agy, isDefault: true),
                        ProviderModelDescriptor(id: "   ", name: "BlankSlugShouldDrop", provider: .agy),
                        ProviderModelDescriptor(id: "missing-name", name: "  ", provider: .agy),
                    ]
                },
                getServerConfig: {
                    .object(["cwd": .string("/tmp/dif-workspace")])
                }
            )
        )
        await router.setListenPort(49152)

        let principal = ConnectAuthenticatedPrincipal(
            sessionId: "sess-1",
            subject: "iphone-16",
            method: .dpopAccessToken,
            scopes: ["orchestration:read", "orchestration:operate"],
            proofKeyThumbprint: "tp-1",
            expiresAt: Date().addingTimeInterval(3600)
        )
        let collector = ConnectRPCTestCollector()
        let reqID: EffectRPCRequestID = .int(1)

        await router.handleRPCMessage(
            .request(id: reqID, tag: "subscribeServerConfig", payload: .object([:]), headers: []),
            principal: principal,
            send: { msg in await collector.append(msg) },
            registerStreamTask: { id, task in await collector.register(id: id, task: task) },
            cancelStreamTask: { id in await collector.cancel(id: id) }
        )

        for _ in 0..<50 {
            if await collector.count() >= 1, (await collector.task(for: reqID)) != nil {
                break
            }
            try await Task.sleep(nanoseconds: 10_000_000)
        }
        // Keep open briefly to confirm server does not emit premature Exit(Success)
        try await Task.sleep(nanoseconds: 40_000_000)

        let maybeStreamTask = await collector.task(for: reqID)
        let streamTask = try XCTUnwrap(maybeStreamTask)
        XCTAssertFalse(streamTask.isCancelled)

        let messages = await collector.snapshotMessages()
        XCTAssertEqual(messages.count, 1)
        guard case let .chunk(chunkReqID, values) = messages[0] else {
            return XCTFail("Expected Chunk message from subscribeServerConfig, got \(messages)")
        }
        XCTAssertEqual(chunkReqID, reqID)
        XCTAssertEqual(values.count, 1)

        let snapshot = values[0]
        XCTAssertEqual(snapshot["version"]?.intValue, 1)
        XCTAssertEqual(snapshot["type"]?.stringValue, "snapshot")
        let config = try XCTUnwrap(snapshot["config"])

        // Required ServerConfig keys per t3code contracts/src/server.ts
        XCTAssertNotNil(config["environment"])
        XCTAssertEqual(config["environment"]?["capabilities"]?["threadTitleRegeneration"]?.boolValue, true)
        XCTAssertEqual(config["environment"]?["capabilities"]?["environmentThemes"]?.boolValue, true)
        XCTAssertEqual(config["environment"]?["capabilities"]?["usageLimitSources"]?.boolValue, true)
        XCTAssertEqual(config["environment"]?["capabilities"]?["sideChats"]?.boolValue, true)
        XCTAssertEqual(config["environment"]?["capabilities"]?["threadSettlement"]?.boolValue, true)
        XCTAssertEqual(config["environment"]?["capabilities"]?["threadPinning"]?.boolValue, true)
        XCTAssertNotNil(config["auth"])
        XCTAssertEqual(config["cwd"]?.stringValue, "/tmp/dif-workspace")
        XCTAssertFalse((config["hostname"]?.stringValue ?? "").isEmpty)
        XCTAssertFalse((config["keybindingsConfigPath"]?.stringValue ?? "").isEmpty)
        XCTAssertNotNil(config["keybindings"]?.arrayValue)
        XCTAssertNotNil(config["issues"]?.arrayValue)
        XCTAssertNotNil(config["availableEditors"]?.arrayValue)
        XCTAssertNotNil(config["settings"])
        XCTAssertEqual(config["settings"]?["providerInstances"]?["antigravity"]?["driver"]?.stringValue, "antigravity")
        XCTAssertEqual(config["settings"]?["providerInstances"]?["antigravity"]?["enabled"]?.boolValue, true)
        XCTAssertEqual(config["settings"]?["providerInstances"]?["claude-main"]?["driver"]?.stringValue, "claudeAgent")
        XCTAssertNil(config["settings"]?["providerInstances"]?["openAIAPI-default"])
        XCTAssertEqual(config["shellThreadFamilies"]?.boolValue, true)
        XCTAssertEqual(config["threadLinkMetadata"]?.boolValue, true)
        XCTAssertEqual(config["shellOlderSettled"]?.boolValue, true)
        XCTAssertFalse((config["serverTime"]?.stringValue ?? "").isEmpty)

        let obs = try XCTUnwrap(config["observability"])
        XCTAssertFalse((obs["logsDirectoryPath"]?.stringValue ?? "").isEmpty)
        XCTAssertEqual(obs["localTracingEnabled"]?.boolValue, true)
        XCTAssertEqual(obs["otlpTracesEnabled"]?.boolValue, false)
        XCTAssertEqual(obs["otlpMetricsEnabled"]?.boolValue, false)
        XCTAssertEqual(obs["otlpLogsEnabled"]?.boolValue, false)

        // Providers schema conformance
        let wiredProviders = try XCTUnwrap(config["providers"]?.arrayValue)
        XCTAssertEqual(wiredProviders.count, 3)

        let agy = wiredProviders[0]
        XCTAssertEqual(agy["driver"]?.stringValue, "antigravity")
        XCTAssertEqual(agy["instanceId"]?.stringValue, "antigravity") // digit-leading UUID sanitized
        XCTAssertEqual(agy["version"], .null) // whitespace-only version normalized to null
        XCTAssertEqual(agy["status"]?.stringValue, "ready")
        XCTAssertEqual(agy["auth"]?["status"]?.stringValue, "authenticated")
        let agyModels = try XCTUnwrap(agy["models"]?.arrayValue)
        XCTAssertEqual(agyModels.count, 1) // blank slug/name models filtered out
        XCTAssertEqual(agyModels[0]["slug"]?.stringValue, "gemini-2.5-pro")
        XCTAssertEqual(agyModels[0]["name"]?.stringValue, "Gemini 2.5 Pro")
        XCTAssertEqual(agyModels[0]["isCustom"]?.boolValue, false)
        XCTAssertEqual(agyModels[0]["capabilities"], .null)

        let claude = wiredProviders[1]
        XCTAssertEqual(claude["driver"]?.stringValue, "claudeAgent")
        XCTAssertEqual(claude["instanceId"]?.stringValue, "claude-main")
        XCTAssertEqual(claude["version"]?.stringValue, "1.2.3")
        XCTAssertEqual(claude["status"]?.stringValue, "warning")
        XCTAssertEqual(claude["auth"]?["status"]?.stringValue, "unauthenticated")

        let codex = wiredProviders[2]
        XCTAssertEqual(codex["driver"]?.stringValue, "codex")
        XCTAssertEqual(codex["instanceId"]?.stringValue, "codex")
        XCTAssertEqual(codex["status"]?.stringValue, "error")
        XCTAssertEqual(codex["auth"]?["status"]?.stringValue, "unknown")

        // Explicit interrupt terminates subscribeServerConfig cleanly
        await router.handleRPCMessage(
            .interrupt(requestId: reqID),
            principal: principal,
            send: { msg in await collector.append(msg) },
            registerStreamTask: { id, task in await collector.register(id: id, task: task) },
            cancelStreamTask: { id in await collector.cancel(id: id) }
        )
        await streamTask.value
        let remainingTask = await collector.task(for: reqID)
        XCTAssertNil(remainingTask)

        // subscribeServerLifecycle emits welcome + ready and stays open until interrupt
        let lifecycleCollector = ConnectRPCTestCollector()
        let lifecycleID: EffectRPCRequestID = .int(2)
        await router.handleRPCMessage(
            .request(id: lifecycleID, tag: "subscribeServerLifecycle", payload: .object([:]), headers: []),
            principal: principal,
            send: { msg in await lifecycleCollector.append(msg) },
            registerStreamTask: { id, task in await lifecycleCollector.register(id: id, task: task) },
            cancelStreamTask: { id in await lifecycleCollector.cancel(id: id) }
        )
        for _ in 0..<50 {
            if await lifecycleCollector.count() >= 1, (await lifecycleCollector.task(for: lifecycleID)) != nil {
                break
            }
            try await Task.sleep(nanoseconds: 10_000_000)
        }
        let lifecycleMsgs = await lifecycleCollector.snapshotMessages()
        XCTAssertEqual(lifecycleMsgs.count, 1)
        if case let .chunk(_, lifecycleValues) = lifecycleMsgs[0] {
            XCTAssertEqual(lifecycleValues.map { $0["type"]?.stringValue }, ["welcome", "ready"])
        } else {
            XCTFail("Expected chunk from subscribeServerLifecycle")
        }
        await router.handleRPCMessage(
            .interrupt(requestId: lifecycleID),
            principal: principal,
            send: { msg in await lifecycleCollector.append(msg) },
            registerStreamTask: { id, task in await lifecycleCollector.register(id: id, task: task) },
            cancelStreamTask: { id in await lifecycleCollector.cancel(id: id) }
        )
        if let t = await lifecycleCollector.task(for: lifecycleID) {
            await t.value
        }

        // Unary server.getConfig also emits schema-compliant ServerConfig
        let unaryCollector = ConnectRPCTestCollector()
        await router.handleRPCMessage(
            .request(id: .int(3), tag: "server.getConfig", payload: .object([:]), headers: []),
            principal: principal,
            send: { msg in await unaryCollector.append(msg) },
            registerStreamTask: { id, task in await unaryCollector.register(id: id, task: task) },
            cancelStreamTask: { id in await unaryCollector.cancel(id: id) }
        )
        let unaryMsgs = await unaryCollector.snapshotMessages()
        XCTAssertEqual(unaryMsgs.count, 1)
        guard case let .exit(_, .success(unaryValue)) = unaryMsgs[0] else {
            return XCTFail("Expected success exit from server.getConfig")
        }
        XCTAssertEqual(unaryValue["cwd"]?.stringValue, "/tmp/dif-workspace")
        XCTAssertEqual(unaryValue["providers"]?.arrayValue?.count, 3)
    }

    func testEnvironmentAuthorizationRPCErrorEnvelopeAndLightweightRPCs() async throws {
        // Direct error JSON validation
        let writeErr = ConnectAuthError.insufficientScope(requiredScope: "orchestration:operate").rpcErrorJSON()
        XCTAssertEqual(writeErr["_tag"]?.stringValue, "EnvironmentAuthorizationError")
        XCTAssertEqual(writeErr["requiredScope"]?.stringValue, "orchestration:operate")
        XCTAssertFalse((writeErr["message"]?.stringValue ?? "").isEmpty)

        // Unknown scope strings sanitize back to a valid AuthEnvironmentScope literal
        let unknownScopeErr = ConnectAuthError.insufficientScope(requiredScope: "bogus:scope").rpcErrorJSON()
        XCTAssertEqual(unknownScopeErr["_tag"]?.stringValue, "EnvironmentAuthorizationError")
        XCTAssertEqual(unknownScopeErr["requiredScope"]?.stringValue, "orchestration:read")

        let fallbackErr = ConnectAuthError.invalidRequest(reason: "unsupported_method:foo").rpcErrorJSON()
        XCTAssertEqual(fallbackErr["_tag"]?.stringValue, "EnvironmentAuthorizationError")
        XCTAssertEqual(fallbackErr["requiredScope"]?.stringValue, "orchestration:read")

        let auth = ConnectAuthService(environmentID: "env-err-1", persistToDisk: false)
        let router = EffectRPCRouter(authService: auth)
        let collector = ConnectRPCTestCollector()

        // Stream request missing orchestration:read returns schema-valid EnvironmentAuthorizationError
        let limitedPrincipal = ConnectAuthenticatedPrincipal(
            sessionId: "sess-limited",
            subject: "relay-only",
            method: .bearerAccessToken,
            scopes: ["relay:read"],
            proofKeyThumbprint: nil,
            expiresAt: Date().addingTimeInterval(3600)
        )
        await router.handleRPCMessage(
            .request(id: .string("req-auth-1"), tag: "subscribeServerConfig", payload: .object([:]), headers: []),
            principal: limitedPrincipal,
            send: { msg in await collector.append(msg) },
            registerStreamTask: { id, task in await collector.register(id: id, task: task) },
            cancelStreamTask: { id in await collector.cancel(id: id) }
        )
        for _ in 0..<50 {
            if await collector.count() >= 1 { break }
            try await Task.sleep(nanoseconds: 10_000_000)
        }
        let msgs = await collector.snapshotMessages()
        XCTAssertEqual(msgs.count, 1)
        guard case let .exit(errReqID, .failure(cause)) = msgs[0],
              case let .fail(errJSON) = cause.first else {
            return XCTFail("Expected failure exit for missing scope, got \(msgs)")
        }
        XCTAssertEqual(errReqID, .string("req-auth-1"))
        XCTAssertEqual(errJSON["_tag"]?.stringValue, "EnvironmentAuthorizationError")
        XCTAssertEqual(errJSON["requiredScope"]?.stringValue, "orchestration:read")

        // Unary unknown method & lightweight handlers
        let fullPrincipal = ConnectAuthenticatedPrincipal(
            sessionId: "sess-full",
            subject: "mobile",
            method: .dpopAccessToken,
            scopes: ["orchestration:read", "orchestration:operate"],
            proofKeyThumbprint: nil,
            expiresAt: Date().addingTimeInterval(3600)
        )
        let unaryCollector = ConnectRPCTestCollector()
        await router.handleRPCMessage(
            .request(id: .int(9), tag: "unknown.method", payload: .object([:]), headers: []),
            principal: fullPrincipal,
            send: { msg in await unaryCollector.append(msg) },
            registerStreamTask: { _, _ in },
            cancelStreamTask: { _ in }
        )
        await router.handleRPCMessage(
            .request(id: .int(10), tag: "server.reportClientActivity", payload: .object([:]), headers: []),
            principal: fullPrincipal,
            send: { msg in await unaryCollector.append(msg) },
            registerStreamTask: { _, _ in },
            cancelStreamTask: { _ in }
        )
        await router.handleRPCMessage(
            .request(id: .int(11), tag: "server.getSettings", payload: .object([:]), headers: []),
            principal: fullPrincipal,
            send: { msg in await unaryCollector.append(msg) },
            registerStreamTask: { _, _ in },
            cancelStreamTask: { _ in }
        )

        let unaryMsgs = await unaryCollector.snapshotMessages()
        XCTAssertEqual(unaryMsgs.count, 3)
        if case let .exit(.int(9), .failure(unknownCause)) = unaryMsgs[0],
           case let .fail(unknownErr) = unknownCause.first {
            XCTAssertEqual(unknownErr["_tag"]?.stringValue, "EnvironmentAuthorizationError")
            XCTAssertEqual(unknownErr["requiredScope"]?.stringValue, "orchestration:read")
        } else {
            XCTFail("Expected EnvironmentAuthorizationError failure exit for unknown method")
        }
        XCTAssertEqual(unaryMsgs[1], .exit(requestId: .int(10), exit: .success(value: .null)))
        if case .exit(.int(11), .success(value: .object(_))) = unaryMsgs[2] {
            // valid ServerSettings object
        } else {
            XCTFail("Expected ServerSettings object from server.getSettings")
        }
    }

    func testWebSocketFramePartsUTF8SplittingHTTPKeepAliveAndHTUNormalization() throws {
        // 1. Short frames remain single unprefixed frames
        let short = "{\"_tag\":\"Ping\"}"
        XCTAssertEqual(WebSocketFrameCodec.splitSocketFrame(short), [short])

        // 2. Large UTF-8 payload with 3-byte CJK & 4-byte emoji splits safely on scalar boundaries
        let unit = "a文🧪"
        let repeated = String(repeating: unit, count: 6000) // ~48,000 bytes
        let maxBytes = 1024
        let parts = WebSocketFrameCodec.splitSocketFrame(repeated, maxPartBytes: maxBytes)
        XCTAssertGreaterThan(parts.count, 1)
        for (idx, part) in parts.enumerated() {
            XCTAssertLessThanOrEqual(part.utf8.count, maxBytes)
            if idx < parts.count - 1 {
                XCTAssertTrue(part.hasPrefix(WebSocketFrameCodec.framePartPrefix))
            } else {
                XCTAssertFalse(part.hasPrefix(WebSocketFrameCodec.framePartPrefix))
            }
        }
        let reassembled = parts.enumerated().map { idx, part -> String in
            idx < parts.count - 1 ? String(part.dropFirst()) : part
        }.joined()
        XCTAssertEqual(reassembled, repeated)

        // 3. Default 48 KiB threshold preserves single chunk up to 49152 bytes and splits above
        let over48K = String(repeating: "x", count: 49_200)
        let defaultParts = WebSocketFrameCodec.splitSocketFrame(over48K)
        XCTAssertEqual(defaultParts.count, 2)
        XCTAssertTrue(defaultParts[0].hasPrefix("\u{001E}"))
        XCTAssertFalse(defaultParts[1].hasPrefix("\u{001E}"))
        XCTAssertLessThanOrEqual(defaultParts[0].utf8.count, WebSocketFrameCodec.defaultFramePartBytes)

        // 4. Connection: keep-alive, Upgrade multi-token header & HTTP/1.1 keep-alive parsing
        let rawUpgrade = Data(
            ("GET /ws?frameParts=1&ticket=tok1 HTTP/1.1\r\n" +
             "Host: 192.168.1.50:8443\r\n" +
             "Connection: keep-alive, Upgrade\r\n" +
             "Upgrade: WebSocket\r\n\r\n").utf8
        )
        let parsedUpgrade = try XCTUnwrap(HTTPRequestParser.parse(from: rawUpgrade))
        XCTAssertTrue(HTTPRequestParser.isWebSocketUpgradeRequest(parsedUpgrade.request))
        XCTAssertEqual(parsedUpgrade.request.queryItems["frameParts"], "1")
        XCTAssertEqual(
            HTTPRequestParser.reconstructRequestURL(parsedUpgrade.request, fallbackPort: 8080),
            "http://192.168.1.50:8443/ws?frameParts=1&ticket=tok1"
        )

        let http11Default = ParsedHTTPRequest(
            method: "GET",
            target: "/.well-known/t3/environment",
            path: "/.well-known/t3/environment",
            httpVersion: "HTTP/1.1",
            queryItems: [:],
            headers: ["host": "127.0.0.1:8080"],
            body: Data()
        )
        XCTAssertTrue(HTTPRequestParser.shouldKeepAlive(http11Default))

        var http11Close = http11Default
        http11Close.headers["connection"] = "close"
        XCTAssertFalse(HTTPRequestParser.shouldKeepAlive(http11Close))

        let http10Default = ParsedHTTPRequest(
            method: "GET",
            target: "/health",
            path: "/health",
            httpVersion: "HTTP/1.0",
            queryItems: [:],
            headers: [:],
            body: Data()
        )
        XCTAssertFalse(HTTPRequestParser.shouldKeepAlive(http10Default))

        let keepAliveBytes = HTTPRequestParser.serializeResponse(
            ConnectHTTPResponsePayload(status: 200, headers: [:], body: Data("ok".utf8)),
            keepAlive: true
        )
        let keepAliveStr = String(decoding: keepAliveBytes, as: UTF8.self)
        XCTAssertTrue(keepAliveStr.contains("Connection: keep-alive\r\n"))
        XCTAssertTrue(keepAliveStr.contains("Keep-Alive: timeout=30\r\n"))

        let closeBytes = HTTPRequestParser.serializeResponse(
            ConnectHTTPResponsePayload(status: 200, headers: [:], body: Data("ok".utf8)),
            keepAlive: false
        )
        let closeStr = String(decoding: closeBytes, as: UTF8.self)
        XCTAssertTrue(closeStr.contains("Connection: close\r\n"))

        // 5. RFC 9449 DPoP HTU normalization
        XCTAssertEqual(
            ConnectDPoPVerifier.normalizeHTU("HTTPS://Example.COM:443?foo=bar#frag"),
            "https://example.com/"
        )
        XCTAssertEqual(
            ConnectDPoPVerifier.normalizeHTU("http://[fd7a:115c:a1e0::1]:9999/ws?ticket=abc"),
            "http://[fd7a:115c:a1e0::1]:9999/ws"
        )

        // 6. Keep-alive Data slice with non-zero startIndex must still parse subsequent requests with bodies
        let req1 = Data("GET /.well-known/t3/environment HTTP/1.1\r\nHost: 127.0.0.1:8080\r\n\r\n".utf8)
        let body2 = "grant_type=test&subject_token=ABC"
        let req2 = Data(("POST /oauth/token HTTP/1.1\r\nHost: 127.0.0.1:8080\r\nContent-Length: \(body2.utf8.count)\r\n\r\n" + body2).utf8)
        var streamBuffer = Data()
        streamBuffer.append(req1)
        let firstParsed = try XCTUnwrap(HTTPRequestParser.parse(from: streamBuffer))
        XCTAssertEqual(firstParsed.request.path, "/.well-known/t3/environment")
        streamBuffer.removeFirst(firstParsed.consumedBytes)
        XCTAssertGreaterThan(streamBuffer.startIndex, 0)
        streamBuffer.append(req2)
        let secondParsed = try XCTUnwrap(HTTPRequestParser.parse(from: streamBuffer))
        XCTAssertEqual(secondParsed.request.method, "POST")
        XCTAssertEqual(secondParsed.request.path, "/oauth/token")
        XCTAssertEqual(String(data: secondParsed.request.body, encoding: .utf8), body2)
    }

    func testConnectHTTPServerKeepAliveSequentialRequests() async throws {
        let auth = ConnectAuthService(environmentID: "env-keepalive", persistToDisk: false)
        let router = EffectRPCRouter(authService: auth)
        let server = ConnectHTTPServer(authService: auth, rpcRouter: router)
        let port = try await server.start(port: 0)
        defer { Task { await server.stop() } }

        let issued = await auth.issuePairingCredential(label: "Mobile", requiresConnectApproval: false)
        let clientKey = P256.Signing.PrivateKey()
        let tokenURL = "http://127.0.0.1:\(port)/oauth/token"
        let tokenProof = try makeES256DPoPProof(privateKey: clientKey, method: "POST", url: tokenURL)

        let config = URLSessionConfiguration.ephemeral
        config.timeoutIntervalForRequest = 3
        let session = URLSession(configuration: config)
        defer { session.invalidateAndCancel() }

        let envURL = URL(string: "http://127.0.0.1:\(port)/.well-known/t3/environment")!
        let (envData, envResp) = try await session.data(from: envURL)
        XCTAssertEqual((envResp as? HTTPURLResponse)?.statusCode, 200)
        XCTAssertFalse(envData.isEmpty)

        let sessionURL = URL(string: "http://127.0.0.1:\(port)/api/auth/session")!
        let (_, sessionResp) = try await session.data(from: sessionURL)
        XCTAssertEqual((sessionResp as? HTTPURLResponse)?.statusCode, 200)

        var tokenReq = URLRequest(url: URL(string: tokenURL)!)
        tokenReq.httpMethod = "POST"
        tokenReq.setValue("application/x-www-form-urlencoded", forHTTPHeaderField: "Content-Type")
        tokenReq.setValue(tokenProof, forHTTPHeaderField: "DPoP")
        tokenReq.httpBody = Data(
            "grant_type=\(ConnectAuthConstants.tokenExchangeGrantType)&subject_token=\(issued.credential)&subject_token_type=\(ConnectAuthConstants.bootstrapTokenType)&requested_token_type=\(ConnectAuthConstants.accessTokenType)".utf8
        )
        let (tokenData, tokenResp) = try await session.data(for: tokenReq)
        XCTAssertEqual((tokenResp as? HTTPURLResponse)?.statusCode, 200)
        let tokenResult = try JSONDecoder().decode(ConnectAccessTokenResult.self, from: tokenData)
        XCTAssertEqual(tokenResult.token_type, "DPoP")
    }

    func testPersistedSessionSurvivesAuthServiceRestart() async throws {
        let tempDir = FileManager.default.temporaryDirectory
            .appendingPathComponent("dif-connect-persist-\(UUID().uuidString)", isDirectory: true)
        defer { try? FileManager.default.removeItem(at: tempDir) }

        let clientKey = P256.Signing.PrivateKey()
        let tokenURL = "http://127.0.0.1:61178/oauth/token"
        let ticketURL = "http://127.0.0.1:61178/api/auth/websocket-ticket/rpc"

        let auth1 = ConnectAuthService(environmentID: "env-persist", storageDirectory: tempDir, persistToDisk: true)
        let issued = await auth1.issuePairingCredential(label: "Mobile", requiresConnectApproval: false)
        let tokenProof = try makeES256DPoPProof(privateKey: clientKey, method: "POST", url: tokenURL)
        let exchangeBody = Data(
            "grant_type=\(ConnectAuthConstants.tokenExchangeGrantType)&subject_token=\(issued.credential)&subject_token_type=\(ConnectAuthConstants.bootstrapTokenType)&requested_token_type=\(ConnectAuthConstants.accessTokenType)".utf8
        )
        let tokenResp = try await auth1.handleOAuthToken(body: exchangeBody, headers: ["DPoP": tokenProof], requestURL: tokenURL)
        let accessResult = try JSONDecoder().decode(ConnectAccessTokenResult.self, from: tokenResp.body)

        // Simulate app restart with a fresh ConnectAuthService reading the same storageDirectory
        let auth2 = ConnectAuthService(storageDirectory: tempDir, persistToDisk: true)
        let ticketProof = try makeES256DPoPProof(
            privateKey: clientKey,
            method: "POST",
            url: ticketURL,
            accessToken: accessResult.access_token
        )
        let principal = try await auth2.authenticateHTTPRequest(
            headers: [
                "Authorization": "DPoP \(accessResult.access_token)",
                "DPoP": ticketProof,
            ],
            method: "POST",
            url: ticketURL
        )
        XCTAssertTrue(principal.scopes.contains("orchestration:read"))
    }

    func testDirectEndpointDiscoverySortsLANBeforeBridgeAndTailscaleCGNAT() {
        let unsorted: [(interface: String, address: String)] = [
            ("utun4", "100.64.12.34"),
            ("bridge100", "172.16.0.1"),
            ("en2", "10.0.1.9"),
            ("en0", "192.168.1.25"),
            ("utun8", "100.100.1.5"),
            ("en1", "10.0.0.5"),
        ]
        let sorted = DirectEndpointDiscovery.sortLocalPrivateIPv4Addresses(unsorted)
        XCTAssertEqual(
            sorted.map { "\($0.interface):\($0.address)" },
            [
                "en0:192.168.1.25",
                "en1:10.0.0.5",
                "en2:10.0.1.9",
                "bridge100:172.16.0.1",
                "utun4:100.64.12.34",
                "utun8:100.100.1.5",
            ]
        )
    }

    // MARK: - 10. launchThread, Reasoning Capabilities & Empty Side Chat Filtering

    func testWireModelCapabilitiesAndModelSelectionCommandParsing() async throws {
        let auth = ConnectAuthService(environmentID: "env-caps", persistToDisk: false)
        let agyStatus = ProviderHealthStatus(
            provider: .agy,
            instanceID: "antigravity",
            isInstalled: true,
            isAuthenticated: true,
            transportKind: .acp
        )
        let agyModels = [
            ProviderModelDescriptor(
                id: "gemini-4-hydrogen",
                name: "Gemini 4 Hydrogen",
                provider: .agy,
                isDefault: true,
                supportedReasoningEfforts: ["low", "medium", "high"],
                defaultReasoningEffort: "high",
                options: [
                    ProviderOptionDescriptor(
                        id: "thought_level",
                        category: "thought_level",
                        label: "Thinking",
                        choices: [
                            ProviderOptionChoice(value: "low", label: "Low"),
                            ProviderOptionChoice(value: "medium", label: "Medium"),
                            ProviderOptionChoice(value: "high", label: "High", isDefault: true),
                        ],
                        currentValue: "high"
                    ),
                ]
            ),
        ]
        let agyJSON = EffectRPCRouter.wireServerProviderJSON(agyStatus, models: agyModels)
        let agyCaps = agyJSON["models"]?.arrayValue?.first?["capabilities"]
        let agyDescriptors = agyCaps?["optionDescriptors"]?.arrayValue ?? []
        XCTAssertEqual(agyDescriptors.count, 1)
        XCTAssertEqual(agyDescriptors.first?["id"]?.stringValue, "thought_level")
        XCTAssertEqual(agyDescriptors.first?["type"]?.stringValue, "select")
        XCTAssertEqual(agyDescriptors.first?["role"]?.stringValue, "reasoning")
        XCTAssertEqual(agyDescriptors.first?["currentValue"]?.stringValue, "high")
        XCTAssertEqual(agyDescriptors.first?["options"]?.arrayValue?.count, 3)

        let codexStatus = ProviderHealthStatus(
            provider: .codex,
            instanceID: "codex",
            isInstalled: true,
            isAuthenticated: true,
            transportKind: .jsonRpcStdio
        )
        let codexModels = [
            ProviderModelDescriptor(
                id: "gpt-5.4",
                name: "GPT-5.4",
                provider: .codex,
                isDefault: true,
                supportedReasoningEfforts: ["low", "medium", "high", "xhigh"],
                defaultReasoningEffort: "medium"
            ),
        ]
        let codexJSON = EffectRPCRouter.wireServerProviderJSON(codexStatus, models: codexModels)
        let codexDesc = codexJSON["models"]?.arrayValue?.first?["capabilities"]?["optionDescriptors"]?.arrayValue?.first
        XCTAssertEqual(codexDesc?["id"]?.stringValue, "reasoningEffort")
        XCTAssertEqual(codexDesc?["role"]?.stringValue, "reasoning")
        XCTAssertEqual(codexDesc?["currentValue"]?.stringValue, "medium")
        let codexOpts = codexDesc?["options"]?.arrayValue ?? []
        XCTAssertEqual(codexOpts.map { $0["id"]?.stringValue }, ["low", "medium", "high", "xhigh"])
        XCTAssertEqual(codexOpts.last?["label"]?.stringValue, "Extra High")
        XCTAssertEqual(codexOpts[1]["isDefault"]?.boolValue, true)

        let router = EffectRPCRouter(authService: auth)
        let threadID = UUID()
        let cmd = try await router.parseOrchestrationCommand(.object([
            "type": .string("thread.model-selection.set"),
            "threadId": .string(threadID.uuidString.lowercased()),
            "modelSelection": .object([
                "instanceId": .string("codex"),
                "model": .string("gpt-5.4"),
                "options": .array([
                    .object(["id": .string("reasoningEffort"), "value": .string("xhigh")]),
                ]),
            ]),
        ]))
        if case .setModelSelection(let parsedThreadID, let selection) = cmd {
            XCTAssertEqual(parsedThreadID, threadID)
            XCTAssertEqual(selection.provider, .codex)
            XCTAssertEqual(selection.modelID, "gpt-5.4")
            XCTAssertEqual(selection.reasoningEffort, "xhigh")
        } else {
            XCTFail("Expected .setModelSelection for thread.model-selection.set")
        }
    }

    @MainActor
    func testPendingSideChatDraftDeferredUntilSendAndEmptySideChatHiddenFromShell() async throws {
        // 1. ViewModel pending side-chat draft stays out of persisted threads until consumed on Send.
        let vm = AgentWorkspaceViewModel()
        let parentID = UUID()
        let parent = AgentThreadRecord(
            id: parentID,
            title: "Main Thread",
            origin: .chat,
            modelSelection: ModelSelection(provider: .codex, instanceID: "codex", modelID: "gpt-5.4", reasoningEffort: "high")
        )
        vm.threads = [parent]
        let draftID = UUID()
        vm.pendingSideChatDraft = PendingSideChatDraft(id: draftID, parentThreadID: parentID, quote: "Selected reply")
        XCTAssertTrue(vm.hasActiveSideChat)
        XCTAssertEqual(vm.activeSideChatThread?.id, draftID)
        XCTAssertEqual(vm.threads.count, 1)

        vm.closeSideChat()
        XCTAssertFalse(vm.hasActiveSideChat)
        XCTAssertNil(vm.activeSideChatThread)
        XCTAssertEqual(vm.threads.count, 1)

        vm.pendingSideChatDraft = PendingSideChatDraft(id: draftID, parentThreadID: parentID, quote: "Follow up")
        let consumed = vm.consumeSideChatDraftForSend(id: draftID)
        XCTAssertEqual(consumed?.id, draftID)
        XCTAssertNil(vm.pendingSideChatDraft)
        XCTAssertEqual(vm.activeSideChatThreadID, draftID)

        // 2. Empty persisted .sideChat threads are excluded from shell snapshot while launchThread creates real threads.
        let tempRoot = FileManager.default.temporaryDirectory
            .appendingPathComponent("dif-connect-launch-\(UUID().uuidString)", isDirectory: true)
        defer { try? FileManager.default.removeItem(at: tempRoot) }
        let store = ThreadStore(directoryURL: tempRoot.appendingPathComponent("threads", isDirectory: true))
        let checkpoints = CheckpointService(storageRootURL: tempRoot.appendingPathComponent("checkpoints", isDirectory: true))
        let orchestration = OrchestrationEngine(threadStore: store, checkpointService: checkpoints)

        let seededParent = try XCTUnwrap(try await orchestration.execute(
            .createThread(
                id: nil,
                title: "Parent",
                origin: .chat,
                projectID: nil,
                repoRootPath: nil,
                worktreePath: nil,
                modelSelection: ModelSelection(provider: .codex),
                runtimeMode: .approvalRequired,
                interactionMode: .default
            )
        ))
        _ = try await orchestration.createSideChatThread(parentThreadID: seededParent.id, quote: "Unused click")

        let auth = ConnectAuthService(environmentID: "env-launch", persistToDisk: false)
        let projectID = UUID()
        let router = EffectRPCRouter(
            authService: auth,
            bridge: ConnectServiceBridge(
                orchestration: orchestration,
                listProjects: {
                    [ConnectProjectSummary(id: projectID.uuidString.lowercased(), title: "MyDiffCode", workspaceRoot: tempRoot.path)]
                }
            )
        )
        let principal = ConnectAuthenticatedPrincipal(
            sessionId: "sess-1",
            subject: "mobile-1",
            method: .bearerAccessToken,
            scopes: ["orchestration:read", "orchestration:operate"],
            expiresAt: Date().addingTimeInterval(3600)
        )

        // Empty sideChat must not surface in orchestration.subscribeShell
        let shellCollector = ConnectRPCTestCollector()
        await router.handleRPCMessage(
            .request(id: .int(1), tag: "orchestration.subscribeShell", payload: .object([:]), headers: []),
            principal: principal,
            send: { msg in await shellCollector.append(msg) },
            registerStreamTask: { id, task in await shellCollector.register(id: id, task: task) },
            cancelStreamTask: { id in await shellCollector.cancel(id: id) }
        )
        try await Task.sleep(nanoseconds: 50_000_000)
        await shellCollector.cancel(id: .int(1))
        let shellMessages = await shellCollector.snapshotMessages()
        guard case .chunk(_, let shellChunks)? = shellMessages.first else {
            XCTFail("Expected shell snapshot chunk")
            return
        }
        let shellThreads = shellChunks.first?["snapshot"]?["threads"]?.arrayValue ?? []
        XCTAssertEqual(shellThreads.count, 1)
        XCTAssertEqual(shellThreads.first?["id"]?.stringValue, seededParent.id.uuidString.lowercased())

        // orchestration.launchThread creates thread with reasoning option and supports idempotent commandId replay
        let launchThreadID = UUID()
        let launchPayload: JSONValue = .object([
            "commandId": .string("cmd-launch-1"),
            "creationSource": .string("mobile"),
            "threadId": .string(launchThreadID.uuidString.lowercased()),
            "projectId": .string(projectID.uuidString.lowercased()),
            "title": .string("New thread"),
            "generateTitle": .bool(true),
            "modelSelection": .object([
                "instanceId": .string("codex"),
                "model": .string("gpt-5.4"),
                "options": .array([
                    .object(["id": .string("reasoningEffort"), "value": .string("high")]),
                ]),
            ]),
            "runtimeMode": .string("approval-required"),
            "interactionMode": .string("default"),
            "workspaceStrategy": .object(["type": .string("root")]),
        ])
        let launchCollector = ConnectRPCTestCollector()
        await router.handleRPCMessage(
            .request(id: .int(2), tag: "orchestration.launchThread", payload: launchPayload, headers: []),
            principal: principal,
            send: { msg in await launchCollector.append(msg) },
            registerStreamTask: { _, _ in },
            cancelStreamTask: { _ in }
        )
        let launchMsgs = await launchCollector.snapshotMessages()
        guard case .exit(_, .success(let launchResult))? = launchMsgs.first else {
            XCTFail("Expected launchThread success exit, got: \(launchMsgs)")
            return
        }
        XCTAssertEqual(launchResult["threadId"]?.stringValue, launchThreadID.uuidString.lowercased())
        XCTAssertEqual(launchResult["resumed"]?.boolValue, false)
        let projOptions = launchResult["projection"]?["thread"]?["modelSelection"]?["options"]?.arrayValue ?? []
        XCTAssertEqual(projOptions.first?["id"]?.stringValue, "reasoningEffort")
        XCTAssertEqual(projOptions.first?["value"]?.stringValue, "high")

        // Replay with same commandId returns resumed: true
        let replayCollector = ConnectRPCTestCollector()
        await router.handleRPCMessage(
            .request(id: .int(3), tag: "orchestration.launchThread", payload: launchPayload, headers: []),
            principal: principal,
            send: { msg in await replayCollector.append(msg) },
            registerStreamTask: { _, _ in },
            cancelStreamTask: { _ in }
        )
        let replayMsgs = await replayCollector.snapshotMessages()
        guard case .exit(_, .success(let replayResult))? = replayMsgs.first else {
            XCTFail("Expected replay launchThread success exit")
            return
        }
        XCTAssertEqual(replayResult["resumed"]?.boolValue, true)

        // Launching with initialMessage preserves client messageId and populates schema-valid runs[] so mobile clears Pending/Starting...
        let mobileThreadID = UUID()
        let clientMessageID = "mobile-msg-hi-001"
        let launchWithMessagePayload: JSONValue = .object([
            "commandId": .string("cmd-launch-with-msg"),
            "creationSource": .string("mobile"),
            "threadId": .string(mobileThreadID.uuidString.lowercased()),
            "projectId": .string(projectID.uuidString.lowercased()),
            "title": .string("hi"),
            "generateTitle": .bool(true),
            "modelSelection": .object([
                "instanceId": .string("codex"),
                "model": .string("gpt-5.4"),
            ]),
            "runtimeMode": .string("approval-required"),
            "interactionMode": .string("default"),
            "workspaceStrategy": .object(["type": .string("root")]),
            "initialMessage": .object([
                "messageId": .string(clientMessageID),
                "text": .string("hi"),
                "attachments": .array([]),
            ]),
        ])
        let mobileLaunchCollector = ConnectRPCTestCollector()
        await router.handleRPCMessage(
            .request(id: .int(4), tag: "orchestration.launchThread", payload: launchWithMessagePayload, headers: []),
            principal: principal,
            send: { msg in await mobileLaunchCollector.append(msg) },
            registerStreamTask: { _, _ in },
            cancelStreamTask: { _ in }
        )
        let mobileLaunchMsgs = await mobileLaunchCollector.snapshotMessages()
        guard case .exit(_, .success(let mobileLaunchResult))? = mobileLaunchMsgs.first else {
            XCTFail("Expected launchThread with initialMessage success exit, got: \(mobileLaunchMsgs)")
            return
        }
        let runs = mobileLaunchResult["projection"]?["runs"]?.arrayValue ?? []
        XCTAssertEqual(runs.count, 1)
        XCTAssertEqual(runs.first?["ordinal"]?.intValue, 1)
        XCTAssertEqual(runs.first?["userMessageId"]?.stringValue, clientMessageID)
        let messages = mobileLaunchResult["projection"]?["messages"]?.arrayValue ?? []
        XCTAssertEqual(messages.first?["id"]?.stringValue, clientMessageID)
    }

    // MARK: - 7. Real-Time Thread Streaming Events, Trailing Flush & Turn Item Projection

    func testSubscribeThreadLiveIncrementalEventsAndTrailingFlush() async throws {
        let tempRoot = FileManager.default.temporaryDirectory
            .appendingPathComponent("dif-connect-stream-\(UUID().uuidString)", isDirectory: true)
        defer { try? FileManager.default.removeItem(at: tempRoot) }

        let session = LocalStreamingMockSession()
        let driver = LocalStreamingMockDriver(kind: .codex, session: session)
        let store = ThreadStore(directoryURL: tempRoot.appendingPathComponent("threads", isDirectory: true))
        let checkpoints = CheckpointService(storageRootURL: tempRoot.appendingPathComponent("checkpoints", isDirectory: true))
        let orchestration = OrchestrationEngine(
            threadStore: store,
            checkpointService: checkpoints,
            driverLookup: { kind in kind == .codex ? driver : nil }
        )

        let thread = try XCTUnwrap(try await orchestration.execute(
            .createThread(
                id: nil,
                title: "Live Streaming",
                origin: .t3Connect,
                projectID: nil,
                repoRootPath: nil,
                worktreePath: nil,
                modelSelection: ModelSelection(provider: .codex),
                runtimeMode: .fullAccess,
                interactionMode: .default
            )
        ))

        let auth = ConnectAuthService(environmentID: "env-stream", persistToDisk: false)
        let router = EffectRPCRouter(
            authService: auth,
            bridge: ConnectServiceBridge(orchestration: orchestration)
        )
        let principal = ConnectAuthenticatedPrincipal(
            sessionId: "sess-stream",
            subject: "mobile-stream",
            method: .bearerAccessToken,
            scopes: ["orchestration:read", "orchestration:operate"],
            expiresAt: Date().addingTimeInterval(3600)
        )

        let collector = ConnectRPCTestCollector()
        await router.handleRPCMessage(
            .request(
                id: .int(10),
                tag: "orchestration.subscribeThread",
                payload: .object([
                    "threadId": .string(thread.id.uuidString.lowercased()),
                    "requestCompletionMarker": .bool(true),
                ]),
                headers: []
            ),
            principal: principal,
            send: { msg in await collector.append(msg) },
            registerStreamTask: { id, task in await collector.register(id: id, task: task) },
            cancelStreamTask: { id in await collector.cancel(id: id) }
        )
        try await Task.sleep(nanoseconds: 50_000_000)

        // Dispatch a turn that emits thinking, bash tool, task steps, and streaming text while staying open
        _ = try await orchestration.execute(
            .dispatchMessage(
                threadID: thread.id,
                text: "Run diagnostics",
                attachments: [],
                mode: .startImmediately,
                clientMessageID: "msg-user-stream-1"
            )
        )

        // Wait until the mock session is active and emit real-time deltas in a tight burst
        try await session.waitUntilStarted()
        session.emit(.thinkingDelta("Inspecting project layout..."))
        session.emit(.toolCallStarted(id: "cmd-1", title: "Run tests", kind: "bash", input: "swift test", segmentKey: nil))
        session.emit(.taskStepsUpdated([AgentTaskStep(title: "Inspect code", status: .inProgress)]))
        session.emit(.messageDelta("Working "))
        session.emit(.messageDelta("in real time!"))

        // Wait past the 160ms trailing flush window while the turn is STILL running
        try await Task.sleep(nanoseconds: 280_000_000)

        let midTurnMessages = await collector.snapshotMessages()
        let midChunkItems: [JSONValue] = midTurnMessages.flatMap { msg -> [JSONValue] in
            guard case let .chunk(_, values) = msg else { return [] }
            return values
        }
        // First chunk is initial snapshot + synchronized; subsequent live updates must be `kind: "event"`
        XCTAssertEqual(midChunkItems.first?["kind"]?.stringValue, "snapshot")
        XCTAssertTrue(midChunkItems.contains { $0["kind"]?.stringValue == "synchronized" })
        let liveEvents = midChunkItems.filter { $0["kind"]?.stringValue == "event" }
        XCTAssertFalse(liveEvents.isEmpty, "Expected incremental kind=event items while turn is still running")

        let turnItemPayloads = liveEvents.compactMap { item -> JSONValue? in
            guard item["event"]?["type"]?.stringValue == "turn-item.updated" else { return nil }
            return item["event"]?["payload"]
        }
        let emittedTypes = Set(turnItemPayloads.compactMap { $0["type"]?.stringValue })
        XCTAssertTrue(emittedTypes.contains("reasoning"), "Expected live reasoning item before completion")
        XCTAssertTrue(emittedTypes.contains("command_execution"), "Expected live command_execution item before completion")
        XCTAssertTrue(emittedTypes.contains("todo_list"), "Expected live todo_list item before completion")
        XCTAssertTrue(emittedTypes.contains("assistant_message"), "Expected live assistant_message item before completion")

        let latestAssistantText = turnItemPayloads
            .filter { $0["type"]?.stringValue == "assistant_message" }
            .last?["text"]?.stringValue
        XCTAssertEqual(latestAssistantText, "Working in real time!", "Trailing flush must preserve final burst delta")

        // Verify orchestration.getTurnItem returns the active command_execution item
        if let cmdItemID = turnItemPayloads.last(where: { $0["type"]?.stringValue == "command_execution" })?["id"]?.stringValue {
            let itemCollector = ConnectRPCTestCollector()
            await router.handleRPCMessage(
                .request(
                    id: .int(11),
                    tag: "orchestration.getTurnItem",
                    payload: .object([
                        "threadId": .string(thread.id.uuidString.lowercased()),
                        "itemId": .string(cmdItemID),
                    ]),
                    headers: []
                ),
                principal: principal,
                send: { msg in await itemCollector.append(msg) },
                registerStreamTask: { _, _ in },
                cancelStreamTask: { _ in }
            )
            let itemMsgs = await itemCollector.snapshotMessages()
            guard case let .exit(_, .success(itemResp))? = itemMsgs.first else {
                XCTFail("Expected orchestration.getTurnItem success")
                return
            }
            XCTAssertEqual(itemResp["item"]?["type"]?.stringValue, "command_execution")
        } else {
            XCTFail("Expected command_execution item id")
        }

        // Complete the turn and verify final non-streaming events arrive
        session.emit(.toolCallUpdated(id: "cmd-1", title: nil, status: .outputAvailable, input: nil, output: "All passed"))
        session.emit(.turnCompleted(stopReason: "end_turn"))
        session.finish()
        try await Task.sleep(nanoseconds: 150_000_000)

        let finalMessages = await collector.snapshotMessages()
        let finalTurnItems = finalMessages.flatMap { msg -> [JSONValue] in
            guard case let .chunk(_, values) = msg else { return [] }
            return values
        }.compactMap { item -> JSONValue? in
            guard item["kind"]?.stringValue == "event",
                  item["event"]?["type"]?.stringValue == "turn-item.updated" else { return nil }
            return item["event"]?["payload"]
        }
        let settledAssistant = finalTurnItems.last { $0["type"]?.stringValue == "assistant_message" }
        XCTAssertEqual(settledAssistant?["streaming"]?.boolValue, false)
        let settledCmd = finalTurnItems.last { $0["type"]?.stringValue == "command_execution" }
        XCTAssertEqual(settledCmd?["status"]?.stringValue, "completed")
        XCTAssertEqual(settledCmd?["output"]?.stringValue, "All passed")

        await collector.cancel(id: .int(10))
    }

    // MARK: - 8. Mobile-Assisted Cloud Link Endpoints, SPKI PEM & Deep Links

    func testMobileAssistedCloudLinkEndpointsAndDeepLinks() async throws {
        XCTAssertTrue(ConnectAuthConstants.standardClientScopes.contains("relay:configure"))

        // Backward-compatible RelayConfiguration JSON decoding defaults publishAgentActivity = true
        let legacyJSON = Data("{\"isEnabled\":true,\"relayURL\":\"https://relay.t3.codes\",\"publishOnly\":true,\"useCloudflared\":false,\"clerkAuthenticated\":false}".utf8)
        let decodedLegacy = try JSONDecoder().decode(RelayConfiguration.self, from: legacyJSON)
        XCTAssertTrue(decodedLegacy.publishAgentActivity)
        XCTAssertTrue(decodedLegacy.liveActivitiesEnabled)

        let auth = ConnectAuthService(environmentID: "env-link-test", persistToDisk: false)
        let pem = await auth.hostPublicKeySPKIPEM
        XCTAssertTrue(pem.hasPrefix("-----BEGIN PUBLIC KEY-----\n"))
        XCTAssertTrue(pem.hasSuffix("\n-----END PUBLIC KEY-----"))

        let relayService = CloudRelayAndNotifyService(authService: auth)
        let syncedConfigs = LockedRelayConfigBox()
        await relayService.setOnRelayConfigChanged { cfg in
            syncedConfigs.set(cfg)
        }

        let router = EffectRPCRouter(
            authService: auth,
            bridge: ConnectServiceBridge(relayService: relayService)
        )
        await router.setListenPort(3899)

        let readOnlyPrincipal = ConnectAuthenticatedPrincipal(
            sessionId: "s-ro",
            subject: "mobile-ro",
            method: .dpopAccessToken,
            scopes: ["relay:read"],
            proofKeyThumbprint: "tp-ro",
            expiresAt: Date().addingTimeInterval(3600)
        )
        do {
            _ = try await router.handleConnectLinkProof(
                body: Data("{\"challenge\":\"c\",\"relayIssuer\":\"https://relay.t3.codes\",\"endpoint\":{\"httpBaseUrl\":\"http://127.0.0.1:3899\",\"wsBaseUrl\":\"ws://127.0.0.1:3899/ws\",\"providerKind\":\"manual\"},\"origin\":{\"localHttpHost\":\"127.0.0.1\",\"localHttpPort\":3899}}".utf8),
                principal: readOnlyPrincipal
            )
            XCTFail("Expected insufficient_scope for missing relay:configure")
        } catch let err as ConnectAuthError {
            XCTAssertEqual(err.httpStatus, 403)
        }

        let fullPrincipal = ConnectAuthenticatedPrincipal(
            sessionId: "s-rw",
            subject: "mobile-rw",
            method: .dpopAccessToken,
            scopes: Set(ConnectAuthConstants.standardClientScopes),
            proofKeyThumbprint: "tp-rw",
            expiresAt: Date().addingTimeInterval(3600)
        )

        // 1. POST /api/connect/preferences
        let prefsResp = try await router.handleConnectPreferences(
            body: Data("{\"publishAgentActivity\":true,\"holdWebhooksWhileOffline\":false}".utf8),
            principal: fullPrincipal
        )
        XCTAssertEqual(prefsResp.status, 200)
        let prefsJSON = try JSONDecoder().decode(JSONValue.self, from: prefsResp.body)
        XCTAssertEqual(prefsJSON["linked"]?.boolValue, false)

        // 2. POST /api/connect/link-proof (caller origin must be ignored in favor of server loopback 127.0.0.1:3899)
        let challengeBody = Data("{\"iat\":1700000000}".utf8)
        let fakeChallenge = "eyJhbGciOiJFUzI1NiJ9.\(ConnectBase64URL.encode(challengeBody)).sig"
        let linkProofReq: [String: Any] = [
            "challenge": fakeChallenge,
            "relayIssuer": "https://relay.t3.codes/",
            "endpoint": [
                "httpBaseUrl": "http://192.168.1.5:3899",
                "wsBaseUrl": "ws://192.168.1.5:3899/ws",
                "providerKind": "manual",
            ],
            "origin": [
                "localHttpHost": "10.0.0.99",
                "localHttpPort": 9999,
            ],
        ]
        let proofResp = try await router.handleConnectLinkProof(
            body: try JSONSerialization.data(withJSONObject: linkProofReq),
            principal: fullPrincipal
        )
        XCTAssertEqual(proofResp.status, 200)
        XCTAssertEqual(proofResp.headers["Cache-Control"], "no-store")
        let proofJWT = try JSONDecoder().decode(String.self, from: proofResp.body)
        let parts = proofJWT.split(separator: ".")
        XCTAssertEqual(parts.count, 3)

        // Verify Ed25519 signature and claims
        let payloadData = try XCTUnwrap(ConnectBase64URL.decode(String(parts[1])))
        let sigData = try XCTUnwrap(ConnectBase64URL.decode(String(parts[2])))
        let rawPub = await auth.hostPublicKeyRawRepresentation
        let pubKey = try Curve25519.Signing.PublicKey(rawRepresentation: rawPub)
        XCTAssertTrue(pubKey.isValidSignature(sigData, for: Data("\(parts[0]).\(parts[1])".utf8)))

        let claims = try JSONDecoder().decode(JSONValue.self, from: payloadData)
        XCTAssertEqual(claims["iss"]?.stringValue, "t3-env:env-link-test")
        XCTAssertEqual(claims["aud"]?.stringValue, "https://relay.t3.codes")
        XCTAssertEqual(claims["iat"]?.intValue, 1_700_000_000)
        XCTAssertEqual(claims["origin"]?["localHttpHost"]?.stringValue, "127.0.0.1")
        XCTAssertEqual(claims["origin"]?["localHttpPort"]?.intValue, 3899)
        XCTAssertEqual(claims["environmentPublicKey"]?.stringValue, pem)
        XCTAssertEqual(claims["scopes"]?.arrayValue?.compactMap(\.stringValue), ["agent_activity_notifications"])

        // 3. POST /api/connect/relay-config
        let relayCfgReq: [String: Any] = [
            "relayUrl": "https://relay.t3.codes",
            "relayIssuer": "https://relay.t3.codes",
            "cloudUserId": "user_123",
            "environmentCredential": "env-cred-secret",
            "cloudMintPublicKey": "mint-pub-key",
            "endpointRuntime": NSNull(),
        ]
        let cfgResp = try await router.handleConnectRelayConfig(
            body: try JSONSerialization.data(withJSONObject: relayCfgReq),
            principal: fullPrincipal
        )
        XCTAssertEqual(cfgResp.status, 200)
        let synced = try XCTUnwrap(syncedConfigs.get())
        XCTAssertTrue(synced.isEnabled)
        XCTAssertTrue(synced.publishOnly)
        XCTAssertTrue(synced.clerkAuthenticated)
        XCTAssertEqual(synced.cloudUserId, "user_123")
        XCTAssertEqual(synced.environmentCredential, "env-cred-secret")

        // 4. GET /api/connect/link-state
        let linkStateResp = try await router.handleConnectLinkState(principal: fullPrincipal)
        let linkStateJSON = try JSONDecoder().decode(JSONValue.self, from: linkStateResp.body)
        XCTAssertEqual(linkStateJSON["linked"]?.boolValue, true)
        XCTAssertEqual(linkStateJSON["cloudUserId"]?.stringValue, "user_123")
        XCTAssertEqual(linkStateJSON["publishAgentActivity"]?.boolValue, true)

        // 5. POST /api/connect/unlink
        let unlinkResp = try await router.handleConnectUnlink(principal: fullPrincipal)
        XCTAssertEqual(unlinkResp.status, 200)
        let afterUnlink = await relayService.currentLinkState()
        XCTAssertEqual(afterUnlink["linked"]?.boolValue, false)

        // 6. Direct notify deep link scheme (`t3code://threads/...`) and userInputRequested priority
        let threadID = UUID()
        let directLink = CloudRelayAndNotifyService.buildDirectNotifyDeepLink(
            environmentID: "env-link-test",
            threadID: threadID.uuidString.lowercased()
        )
        XCTAssertEqual(directLink, "t3code://threads/env-link-test/\(threadID.uuidString.lowercased())")
        let ntfyConfig = DirectNotifyConfig(
            channel: .ntfy,
            isEnabled: true,
            endpointURL: "https://ntfy.sh",
            topicOrKey: "dif-topic"
        )
        let ntfyReq = try CloudRelayAndNotifyService.buildDirectNotifyRequest(
            config: ntfyConfig,
            event: DirectNotifyEvent(
                kind: .userInputRequested,
                title: "Need Input",
                preview: "Pick an option",
                threadID: threadID,
                deepLink: directLink
            )
        )
        XCTAssertEqual(ntfyReq.value(forHTTPHeaderField: "Priority"), "4")
        XCTAssertEqual(ntfyReq.value(forHTTPHeaderField: "Click"), directLink)
    }

    func testProjectStableIDDeterminism() {
        let a1 = Project.stableID(forCanonicalPath: "/tmp/example/repo-a")
        let a2 = Project.stableID(for: URL(fileURLWithPath: "/tmp/example/repo-a/", isDirectory: true))
        let b = Project.stableID(forCanonicalPath: "/tmp/example/repo-b")
        XCTAssertEqual(a1, a2)
        XCTAssertNotEqual(a1, b)
        // RFC 4122 v5 nibble check
        let uuidStr = a1.uuidString.lowercased()
        let parts = uuidStr.split(separator: "-")
        XCTAssertEqual(parts.count, 5)
        XCTAssertTrue(parts[2].hasPrefix("5"))
    }

    func testShellSnapshotResolvesStaleNilAndClosedProjectMappings() async throws {
        let tempRoot = FileManager.default.temporaryDirectory
            .appendingPathComponent("dif-connect-proj-map-\(UUID().uuidString)", isDirectory: true)
        let openRepo = tempRoot.appendingPathComponent("OpenRepo", isDirectory: true)
        let closedRepo = tempRoot.appendingPathComponent("ClosedRepo", isDirectory: true)
        try FileManager.default.createDirectory(at: openRepo.appendingPathComponent("assets"), withIntermediateDirectories: true)
        try FileManager.default.createDirectory(at: closedRepo, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: tempRoot) }

        let iconBytes = Data("<svg xmlns=\"http://www.w3.org/2000/svg\"></svg>".utf8)
        try iconBytes.write(to: openRepo.appendingPathComponent("assets/icon.svg"))
        let closedCustomPNG = Data([0x89, 0x50, 0x4E, 0x47, 0x0D, 0x0A, 0x1A, 0x0A, 0x01, 0x02])

        let store = ThreadStore(directoryURL: tempRoot.appendingPathComponent("threads", isDirectory: true))
        let checkpoints = CheckpointService(storageRootURL: tempRoot.appendingPathComponent("checkpoints", isDirectory: true))
        let engine = OrchestrationEngine(threadStore: store, checkpointService: checkpoints)

        let openProjectID = Project.stableID(for: openRepo)
        let staleRandomProjectID = UUID()

        let staleThread = try XCTUnwrap(try await engine.execute(
            .createThread(
                id: UUID(),
                title: "Stale Project ID Thread",
                origin: .chat,
                projectID: staleRandomProjectID,
                repoRootPath: openRepo.path,
                worktreePath: openRepo.path,
                modelSelection: ModelSelection(provider: .codex),
                runtimeMode: .approvalRequired,
                interactionMode: .default
            )
        ))

        let nilIDThread = try XCTUnwrap(try await engine.execute(
            .createThread(
                id: UUID(),
                title: "Nil Project ID Thread",
                origin: .chat,
                projectID: nil,
                repoRootPath: nil,
                worktreePath: openRepo.path,
                modelSelection: ModelSelection(provider: .codex),
                runtimeMode: .approvalRequired,
                interactionMode: .default
            )
        ))

        let closedRepoThread = try XCTUnwrap(try await engine.execute(
            .createThread(
                id: UUID(),
                title: "Closed Repo Thread",
                origin: .chat,
                projectID: nil,
                repoRootPath: closedRepo.path,
                worktreePath: closedRepo.path,
                modelSelection: ModelSelection(provider: .codex),
                runtimeMode: .approvalRequired,
                interactionMode: .default
            )
        ))

        let auth = ConnectAuthService(environmentID: "env-proj-map", persistToDisk: false)
        let router = EffectRPCRouter(
            authService: auth,
            bridge: ConnectServiceBridge(
                orchestration: engine,
                listProjects: {
                    [
                        ConnectProjectSummary(
                            id: openProjectID.uuidString.lowercased(),
                            title: "OpenRepo",
                            workspaceRoot: openRepo.path
                        ),
                    ]
                },
                projectCustomIconData: { root in
                    let canonical = ConnectProjectFaviconResolver.canonicalPath(root)
                    if canonical == ConnectProjectFaviconResolver.canonicalPath(closedRepo.path) {
                        return closedCustomPNG
                    }
                    return nil
                }
            )
        )
        let principal = ConnectAuthenticatedPrincipal(
            sessionId: "sess-map",
            subject: "mobile-map",
            method: .bearerAccessToken,
            scopes: ["orchestration:read"],
            expiresAt: Date().addingTimeInterval(3600)
        )

        let collector = ConnectRPCTestCollector()
        await router.handleRPCMessage(
            .request(id: .int(1), tag: "orchestration.subscribeShell", payload: .object([:]), headers: []),
            principal: principal,
            send: { msg in await collector.append(msg) },
            registerStreamTask: { id, task in await collector.register(id: id, task: task) },
            cancelStreamTask: { id in await collector.cancel(id: id) }
        )
        try await Task.sleep(nanoseconds: 50_000_000)
        await collector.cancel(id: .int(1))
        let messages = await collector.snapshotMessages()
        guard case .chunk(_, let chunks)? = messages.first,
              let snapshot = chunks.first?["snapshot"] else {
            XCTFail("Expected shell snapshot")
            return
        }

        let projects = snapshot["projects"]?.arrayValue ?? []
        let threads = snapshot["threads"]?.arrayValue ?? []
        let expectedClosedID = Project.stableID(for: closedRepo).uuidString.lowercased()

        let openProjectWire = projects.first(where: { $0["id"]?.stringValue == openProjectID.uuidString.lowercased() })
        XCTAssertNotNil(openProjectWire)
        XCTAssertEqual(openProjectWire?["faviconPath"]?.stringValue, "assets/icon.svg")

        let closedProjectWire = projects.first(where: { $0["id"]?.stringValue == expectedClosedID })
        XCTAssertNotNil(closedProjectWire)
        XCTAssertEqual(closedProjectWire?["title"]?.stringValue, "ClosedRepo")
        XCTAssertTrue(closedProjectWire?["faviconPath"]?.stringValue?.hasPrefix(".diffcode-custom-icon-") == true)

        XCTAssertEqual(
            threads.first(where: { $0["id"]?.stringValue == staleThread.id.uuidString.lowercased() })?["projectId"]?.stringValue,
            openProjectID.uuidString.lowercased()
        )
        XCTAssertEqual(
            threads.first(where: { $0["id"]?.stringValue == nilIDThread.id.uuidString.lowercased() })?["projectId"]?.stringValue,
            openProjectID.uuidString.lowercased()
        )
        XCTAssertEqual(
            threads.first(where: { $0["id"]?.stringValue == closedRepoThread.id.uuidString.lowercased() })?["projectId"]?.stringValue,
            expectedClosedID
        )

        // Verify orchestration.getThreadLinkMetadata and orchestration.getThreadProjection resolve the same projectId
        let metaCollector = ConnectRPCTestCollector()
        await router.handleRPCMessage(
            .request(
                id: .int(2),
                tag: "orchestration.getThreadLinkMetadata",
                payload: .object(["threadIds": .array([.string(staleThread.id.uuidString.lowercased())])]),
                headers: []
            ),
            principal: principal,
            send: { msg in await metaCollector.append(msg) },
            registerStreamTask: { _, _ in },
            cancelStreamTask: { _ in }
        )
        let metaMsgs = await metaCollector.snapshotMessages()
        guard case .exit(_, .success(let metaVal))? = metaMsgs.first else {
            XCTFail("Expected link metadata exit")
            return
        }
        XCTAssertEqual(
            metaVal[staleThread.id.uuidString.lowercased()]?["projectId"]?.stringValue,
            openProjectID.uuidString.lowercased()
        )

        let projCollector = ConnectRPCTestCollector()
        await router.handleRPCMessage(
            .request(
                id: .int(3),
                tag: "orchestration.getThreadProjection",
                payload: .object(["threadId": .string(closedRepoThread.id.uuidString.lowercased())]),
                headers: []
            ),
            principal: principal,
            send: { msg in await projCollector.append(msg) },
            registerStreamTask: { _, _ in },
            cancelStreamTask: { _ in }
        )
        let projMsgs = await projCollector.snapshotMessages()
        guard case .exit(_, .success(let projVal))? = projMsgs.first else {
            XCTFail("Expected projection exit")
            return
        }
        XCTAssertEqual(projVal["thread"]?["projectId"]?.stringValue, expectedClosedID)
    }

    func testScratchWorkspaceThreadsAreFilteredOutOfMobileProjects() async throws {
        let tempRoot = FileManager.default.temporaryDirectory
            .appendingPathComponent("dif-connect-scratch-filter-\(UUID().uuidString)", isDirectory: true)
        let openRepo = tempRoot.appendingPathComponent("RealRepo", isDirectory: true)
        let closedRepo = tempRoot.appendingPathComponent("ClosedRealRepo", isDirectory: true)
        try FileManager.default.createDirectory(at: openRepo, withIntermediateDirectories: true)
        try FileManager.default.createDirectory(at: closedRepo, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: tempRoot) }

        let existingScratchPath = AppStore.createScratchWorkspaceDirectory()
        defer { try? FileManager.default.removeItem(atPath: existingScratchPath) }
        let deletedScratchPath = "/tmp/dif-scratch-\(UUID().uuidString.prefix(8).lowercased())"
        let leakedBridgeScratchPath = "/tmp/dif-scratch-\(UUID().uuidString.prefix(8).lowercased())"

        let store = ThreadStore(directoryURL: tempRoot.appendingPathComponent("threads", isDirectory: true))
        let checkpoints = CheckpointService(storageRootURL: tempRoot.appendingPathComponent("checkpoints", isDirectory: true))
        let engine = OrchestrationEngine(threadStore: store, checkpointService: checkpoints)

        let openProjectID = Project.stableID(for: openRepo)

        let existingScratchThread = try XCTUnwrap(try await engine.execute(
            .createThread(
                id: UUID(),
                title: "No Project Scratch Active",
                origin: .chat,
                projectID: nil,
                repoRootPath: nil,
                worktreePath: existingScratchPath,
                modelSelection: ModelSelection(provider: .codex),
                runtimeMode: .approvalRequired,
                interactionMode: .default
            )
        ))

        let deletedScratchThread = try XCTUnwrap(try await engine.execute(
            .createThread(
                id: UUID(),
                title: "No Project Scratch Deleted",
                origin: .chat,
                projectID: nil,
                repoRootPath: nil,
                worktreePath: deletedScratchPath,
                modelSelection: ModelSelection(provider: .codex),
                runtimeMode: .approvalRequired,
                interactionMode: .default
            )
        ))

        let closedRealThread = try XCTUnwrap(try await engine.execute(
            .createThread(
                id: UUID(),
                title: "Closed Real Repo Thread",
                origin: .chat,
                projectID: nil,
                repoRootPath: closedRepo.path,
                worktreePath: closedRepo.path,
                modelSelection: ModelSelection(provider: .codex),
                runtimeMode: .approvalRequired,
                interactionMode: .default
            )
        ))

        let auth = ConnectAuthService(environmentID: "env-scratch-filter", persistToDisk: false)
        let router = EffectRPCRouter(
            authService: auth,
            bridge: ConnectServiceBridge(
                orchestration: engine,
                listProjects: {
                    [
                        ConnectProjectSummary(
                            id: openProjectID.uuidString.lowercased(),
                            title: "RealRepo",
                            workspaceRoot: openRepo.path
                        ),
                        ConnectProjectSummary(
                            id: UUID().uuidString.lowercased(),
                            title: URL(fileURLWithPath: leakedBridgeScratchPath).lastPathComponent,
                            workspaceRoot: leakedBridgeScratchPath
                        ),
                    ]
                }
            )
        )
        let principal = ConnectAuthenticatedPrincipal(
            sessionId: "sess-scratch-filter",
            subject: "mobile-scratch-filter",
            method: .bearerAccessToken,
            scopes: ["orchestration:read"],
            expiresAt: Date().addingTimeInterval(3600)
        )

        // 1. GET /api/projects excludes all dif-scratch-* directories and fake Workspace entries
        let projectsResp = try await router.handleProjectsSnapshot(principal: principal)
        let projectsPayload = try JSONDecoder().decode(JSONValue.self, from: projectsResp.body)
        let apiProjects = projectsPayload["projects"]?.arrayValue ?? []
        let apiTitles = Set(apiProjects.compactMap { $0["title"]?.stringValue })
        XCTAssertEqual(apiTitles, Set(["RealRepo", "ClosedRealRepo"]))

        // 2. projects.list RPC matches GET /api/projects
        let rpcProjectsExit = try await invokeUnaryRPC(
            router,
            id: 10,
            tag: "projects.list",
            payload: .object([:]),
            principal: principal
        )
        guard case .success(let rpcProjectsVal) = rpcProjectsExit else {
            return XCTFail("Expected projects.list success, got \(rpcProjectsExit)")
        }
        let rpcTitles = Set((rpcProjectsVal["projects"]?.arrayValue ?? []).compactMap { $0["title"]?.stringValue })
        XCTAssertEqual(rpcTitles, Set(["RealRepo", "ClosedRealRepo"]))

        // 3. orchestration.subscribeShell keeps scratch threads usable while excluding scratch projects
        let collector = ConnectRPCTestCollector()
        await router.handleRPCMessage(
            .request(id: .int(11), tag: "orchestration.subscribeShell", payload: .object([:]), headers: []),
            principal: principal,
            send: { msg in await collector.append(msg) },
            registerStreamTask: { id, task in await collector.register(id: id, task: task) },
            cancelStreamTask: { id in await collector.cancel(id: id) }
        )
        try await Task.sleep(nanoseconds: 50_000_000)

        let liveScratchPath = "/tmp/dif-scratch-\(UUID().uuidString.prefix(8).lowercased())"
        let liveScratchThread = try XCTUnwrap(try await engine.execute(
            .createThread(
                id: UUID(),
                title: "Live No Project Scratch",
                origin: .chat,
                projectID: nil,
                repoRootPath: nil,
                worktreePath: liveScratchPath,
                modelSelection: ModelSelection(provider: .codex),
                runtimeMode: .approvalRequired,
                interactionMode: .default
            )
        ))
        try await Task.sleep(nanoseconds: 100_000_000)
        await collector.cancel(id: .int(11))

        let messages = await collector.snapshotMessages()
        let allChunks = messages.flatMap { msg -> [JSONValue] in
            guard case let .chunk(_, values) = msg else { return [] }
            return values
        }
        let snapshot = try XCTUnwrap(allChunks.first?["snapshot"])
        let snapProjects = snapshot["projects"]?.arrayValue ?? []
        XCTAssertEqual(Set(snapProjects.compactMap { $0["title"]?.stringValue }), Set(["RealRepo", "ClosedRealRepo"]))

        let snapThreads = snapshot["threads"]?.arrayValue ?? []
        let expectedFallbackID = "00000000-0000-0000-0000-000000000000"
        XCTAssertEqual(
            snapThreads.first(where: { $0["id"]?.stringValue == existingScratchThread.id.uuidString.lowercased() })?["projectId"]?.stringValue,
            expectedFallbackID
        )
        XCTAssertEqual(
            snapThreads.first(where: { $0["id"]?.stringValue == deletedScratchThread.id.uuidString.lowercased() })?["projectId"]?.stringValue,
            expectedFallbackID
        )
        XCTAssertEqual(
            snapThreads.first(where: { $0["id"]?.stringValue == closedRealThread.id.uuidString.lowercased() })?["projectId"]?.stringValue,
            Project.stableID(for: closedRepo).uuidString.lowercased()
        )

        // Live event stream must emit thread.updated for the new scratch thread without emitting project.updated
        XCTAssertFalse(allChunks.contains { $0["kind"]?.stringValue == "project.updated" })
        let liveThreadUpdate = allChunks.first {
            $0["kind"]?.stringValue == "thread.updated"
                && $0["thread"]?["id"]?.stringValue == liveScratchThread.id.uuidString.lowercased()
        }
        XCTAssertEqual(liveThreadUpdate?["thread"]?["projectId"]?.stringValue, expectedFallbackID)

        // 4. orchestration.getThreadProjection resolves the same fallback projectId
        let projExit = try await invokeUnaryRPC(
            router,
            id: 12,
            tag: "orchestration.getThreadProjection",
            payload: .object(["threadId": .string(existingScratchThread.id.uuidString.lowercased())]),
            principal: principal
        )
        guard case .success(let projVal) = projExit else {
            return XCTFail("Expected getThreadProjection success, got \(projExit)")
        }
        XCTAssertEqual(projVal["thread"]?["projectId"]?.stringValue, expectedFallbackID)
        await router.stopBackgroundWatchers()

        // 5. subscribeServerLifecycle & server.getConfig never leak dif-scratch-* as cwd or projectName
        let scratchOnlyRouter = EffectRPCRouter(
            authService: ConnectAuthService(environmentID: "env-scratch-lifecycle", persistToDisk: false),
            bridge: ConnectServiceBridge(
                orchestration: engine,
                listProjects: {
                    [
                        ConnectProjectSummary(
                            id: UUID().uuidString.lowercased(),
                            title: URL(fileURLWithPath: leakedBridgeScratchPath).lastPathComponent,
                            workspaceRoot: leakedBridgeScratchPath
                        ),
                    ]
                },
                getServerConfig: {
                    .object(["cwd": .string(existingScratchPath)])
                }
            )
        )
        let lifecycleCollector = ConnectRPCTestCollector()
        await scratchOnlyRouter.handleRPCMessage(
            .request(id: .int(13), tag: "subscribeServerLifecycle", payload: .object([:]), headers: []),
            principal: principal,
            send: { msg in await lifecycleCollector.append(msg) },
            registerStreamTask: { id, task in await lifecycleCollector.register(id: id, task: task) },
            cancelStreamTask: { id in await lifecycleCollector.cancel(id: id) }
        )
        try await Task.sleep(nanoseconds: 50_000_000)
        await lifecycleCollector.cancel(id: .int(13))
        let lifecycleChunks = await lifecycleCollector.snapshotMessages().flatMap { msg -> [JSONValue] in
            guard case let .chunk(_, values) = msg else { return [] }
            return values
        }
        let welcomePayload = try XCTUnwrap(
            lifecycleChunks.first(where: { $0["type"]?.stringValue == "welcome" })?["payload"]
        )
        let welcomeCwd = try XCTUnwrap(welcomePayload["cwd"]?.stringValue)
        let welcomeProjectName = try XCTUnwrap(welcomePayload["projectName"]?.stringValue)
        XCTAssertNil(OrchestrationEngine.managedScratchWorkspaceURL(for: welcomeCwd))
        XCTAssertFalse(welcomeProjectName.hasPrefix("dif-scratch-"))

        let serverConfig = await scratchOnlyRouter.buildServerConfigJSON(nonBlockingCacheOnly: true)
        let configCwd = try XCTUnwrap(serverConfig["cwd"]?.stringValue)
        XCTAssertNil(OrchestrationEngine.managedScratchWorkspaceURL(for: configCwd))
        await scratchOnlyRouter.stopBackgroundWatchers()
    }

    func testProjectFaviconCreateURLAndAssetServing() async throws {
        let tempRoot = FileManager.default.temporaryDirectory
            .appendingPathComponent("dif-connect-assets-\(UUID().uuidString)", isDirectory: true)
        let customRepo = tempRoot.appendingPathComponent("CustomRepo", isDirectory: true)
        let svgRepo = tempRoot.appendingPathComponent("SvgRepo", isDirectory: true)
        let emptyRepo = tempRoot.appendingPathComponent("EmptyRepo", isDirectory: true)
        try FileManager.default.createDirectory(at: customRepo, withIntermediateDirectories: true)
        try FileManager.default.createDirectory(at: svgRepo.appendingPathComponent("public"), withIntermediateDirectories: true)
        try FileManager.default.createDirectory(at: emptyRepo, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: tempRoot) }

        let customPNG = Data([0x89, 0x50, 0x4E, 0x47, 0x0D, 0x0A, 0x1A, 0x0A, 0xAA, 0xBB])
        let svgData = Data("<svg xmlns=\"http://www.w3.org/2000/svg\" viewBox=\"0 0 16 16\"></svg>".utf8)
        try svgData.write(to: svgRepo.appendingPathComponent("public/favicon.svg"))

        let auth = ConnectAuthService(environmentID: "env-assets", persistToDisk: false)
        let router = EffectRPCRouter(
            authService: auth,
            bridge: ConnectServiceBridge(
                listProjects: {
                    [
                        ConnectProjectSummary(
                            id: Project.stableID(for: customRepo).uuidString.lowercased(),
                            title: "CustomRepo",
                            workspaceRoot: customRepo.path,
                            customIconData: customPNG
                        ),
                        ConnectProjectSummary(
                            id: Project.stableID(for: svgRepo).uuidString.lowercased(),
                            title: "SvgRepo",
                            workspaceRoot: svgRepo.path
                        ),
                        ConnectProjectSummary(
                            id: Project.stableID(for: emptyRepo).uuidString.lowercased(),
                            title: "EmptyRepo",
                            workspaceRoot: emptyRepo.path
                        ),
                    ]
                }
            )
        )
        let server = ConnectHTTPServer(authService: auth, rpcRouter: router)
        let principal = ConnectAuthenticatedPrincipal(
            sessionId: "sess-assets",
            subject: "mobile-assets",
            method: .bearerAccessToken,
            scopes: ["orchestration:read"],
            expiresAt: Date().addingTimeInterval(3600)
        )

        func createAssetURL(cwd: String, path: String? = nil) async throws -> JSONValue {
            var resource: [String: JSONValue] = [
                "_tag": .string("project-favicon"),
                "cwd": .string(cwd),
            ]
            if let path { resource["path"] = .string(path) }
            let collector = ConnectRPCTestCollector()
            await router.handleRPCMessage(
                .request(
                    id: .int(10),
                    tag: "assets.createUrl",
                    payload: .object(["resource": .object(resource)]),
                    headers: []
                ),
                principal: principal,
                send: { msg in await collector.append(msg) },
                registerStreamTask: { _, _ in },
                cancelStreamTask: { _ in }
            )
            let msgs = await collector.snapshotMessages()
            guard case .exit(_, .success(let result))? = msgs.first else {
                XCTFail("Expected assets.createUrl success, got \(msgs)")
                return .null
            }
            return result
        }

        // 1. Custom PNG icon
        let customRes = try await createAssetURL(cwd: customRepo.path)
        let customRelURL = try XCTUnwrap(customRes["relativeUrl"]?.stringValue)
        XCTAssertTrue(customRelURL.hasPrefix("/api/assets/"))
        XCTAssertTrue(customRelURL.hasSuffix("-project-icon.png"))
        XCTAssertNotNil(customRes["fileRevision"]?.stringValue)
        let customHTTP = await server.routeHTTPRequest(ParsedHTTPRequest(method: "GET", target: customRelURL, path: customRelURL, queryItems: [:], headers: [:], body: Data()))
        XCTAssertEqual(customHTTP.status, 200)
        XCTAssertEqual(customHTTP.headers["Content-Type"], "image/png")
        XCTAssertEqual(customHTTP.body, customPNG)

        // 2. Repo public/favicon.svg
        let svgRes = try await createAssetURL(cwd: svgRepo.path, path: "public/favicon.svg")
        let svgRelURL = try XCTUnwrap(svgRes["relativeUrl"]?.stringValue)
        XCTAssertTrue(svgRelURL.hasPrefix("/api/assets/"))
        XCTAssertTrue(svgRelURL.hasSuffix("-favicon.svg"))
        XCTAssertEqual(svgRes["sourcePath"]?.stringValue, "public/favicon.svg")
        let svgHTTP = await server.routeHTTPRequest(ParsedHTTPRequest(method: "GET", target: svgRelURL, path: svgRelURL, queryItems: [:], headers: [:], body: Data()))
        XCTAssertEqual(svgHTTP.status, 200)
        XCTAssertEqual(svgHTTP.headers["Content-Type"], "image/svg+xml")
        XCTAssertEqual(svgHTTP.body, svgData)

        // 3. Missing favicon returns t3code fallback marker & HTTP 404
        let emptyRes = try await createAssetURL(cwd: emptyRepo.path)
        let emptyRelURL = try XCTUnwrap(emptyRes["relativeUrl"]?.stringValue)
        XCTAssertTrue(emptyRelURL.hasSuffix("/\(ConnectProjectFaviconResolver.fallbackMarker)"))
        let emptyHTTP = await server.routeHTTPRequest(ParsedHTTPRequest(method: "GET", target: emptyRelURL, path: emptyRelURL, queryItems: [:], headers: [:], body: Data()))
        XCTAssertEqual(emptyHTTP.status, 404)

        // 4. Tampered token is rejected with 404
        let tamperedPath = "/api/assets/tampered.sig/icon.png"
        let tamperedHTTP = await server.routeHTTPRequest(ParsedHTTPRequest(method: "GET", target: tamperedPath, path: tamperedPath, queryItems: [:], headers: [:], body: Data()))
        XCTAssertEqual(tamperedHTTP.status, 404)
    }

    func testUTF8StreamDecoderAndHistoryTail() throws {
        var decoder = UTF8StreamDecoder()
        let fullBytes = Array("A中文🧪B".utf8)
        // Split right inside 3-byte "中" and 4-byte "🧪"
        let part1 = decoder.decode(fullBytes[0..<2]) // "A" + 1st byte of "中"
        let part2 = decoder.decode(fullBytes[2..<8]) // rest of "中" + "文" + 1st byte of "🧪"
        let part3 = decoder.decode(fullBytes[8...])  // rest of "🧪" + "B"
        XCTAssertEqual(part1 + part2 + part3 + decoder.flush(), "A中文🧪B")

        let tail = ConnectTerminalHistory.retainedTail("abc中文🧪", maxBytes: 6)
        // "🧪" (4 bytes) + "文" (3 bytes) > 6 -> retains "🧪" (4 bytes) on scalar boundary
        XCTAssertEqual(tail, "🧪")
    }

    func testTerminalMetadataAndSessionRPCLifecycle() async throws {
        let tempDir = FileManager.default.temporaryDirectory
            .appendingPathComponent("dif-term-rpc-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: tempDir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: tempDir) }

        let auth = ConnectAuthService(environmentID: "env-term-1", persistToDisk: false)
        let router = EffectRPCRouter(authService: auth)
        let fullPrincipal = ConnectAuthenticatedPrincipal(
            sessionId: "sess-term-1",
            subject: "mobile",
            method: .dpopAccessToken,
            scopes: Set(ConnectAuthConstants.standardClientScopes),
            proofKeyThumbprint: nil,
            expiresAt: Date().addingTimeInterval(3600)
        )
        let readOnlyPrincipal = ConnectAuthenticatedPrincipal(
            sessionId: "sess-term-ro",
            subject: "observer",
            method: .bearerAccessToken,
            scopes: ["terminal:read"],
            proofKeyThumbprint: nil,
            expiresAt: Date().addingTimeInterval(3600)
        )

        // 1. subscribeTerminalMetadata returns initial empty snapshot
        let metaCollector = ConnectRPCTestCollector()
        let metaReqID: EffectRPCRequestID = .string("meta-1")
        await router.handleRPCMessage(
            .request(id: metaReqID, tag: "subscribeTerminalMetadata", payload: .object([:]), headers: []),
            principal: readOnlyPrincipal,
            send: { msg in await metaCollector.append(msg) },
            registerStreamTask: { id, task in await metaCollector.register(id: id, task: task) },
            cancelStreamTask: { id in await metaCollector.cancel(id: id) }
        )
        for _ in 0..<50 {
            if await metaCollector.count() >= 1 { break }
            try await Task.sleep(nanoseconds: 10_000_000)
        }
        let initialMeta = await metaCollector.snapshotMessages()
        XCTAssertEqual(initialMeta.count, 1)
        if case let .chunk(_, values) = initialMeta[0] {
            XCTAssertEqual(values.first?["type"]?.stringValue, "snapshot")
            XCTAssertEqual(values.first?["terminals"]?.arrayValue?.count, 0)
        } else {
            XCTFail("Expected initial snapshot chunk from subscribeTerminalMetadata")
        }

        // 2. terminal.open requires terminal:operate scope
        let scopeCollector = ConnectRPCTestCollector()
        await router.handleRPCMessage(
            .request(
                id: .int(100),
                tag: "terminal.open",
                payload: .object([
                    "threadId": .string("thread-1"),
                    "terminalId": .string("term-1"),
                    "cwd": .string(tempDir.path),
                ]),
                headers: []
            ),
            principal: readOnlyPrincipal,
            send: { msg in await scopeCollector.append(msg) },
            registerStreamTask: { _, _ in },
            cancelStreamTask: { _ in }
        )
        if case let .exit(_, .failure(cause))? = (await scopeCollector.snapshotMessages()).first,
           case let .fail(errJSON) = cause.first {
            XCTAssertEqual(errJSON["_tag"]?.stringValue, "EnvironmentAuthorizationError")
            XCTAssertEqual(errJSON["requiredScope"]?.stringValue, "terminal:operate")
        } else {
            XCTFail("Expected EnvironmentAuthorizationError for terminal.open without terminal:operate")
        }

        // 3. Missing cwd returns TerminalCwdNotFoundError
        let missingCwdCollector = ConnectRPCTestCollector()
        await router.handleRPCMessage(
            .request(
                id: .int(101),
                tag: "terminal.open",
                payload: .object([
                    "threadId": .string("thread-1"),
                    "terminalId": .string("term-1"),
                    "cwd": .string(tempDir.appendingPathComponent("does-not-exist").path),
                ]),
                headers: []
            ),
            principal: fullPrincipal,
            send: { msg in await missingCwdCollector.append(msg) },
            registerStreamTask: { _, _ in },
            cancelStreamTask: { _ in }
        )
        if case let .exit(_, .failure(cause))? = (await missingCwdCollector.snapshotMessages()).first,
           case let .fail(errJSON) = cause.first {
            XCTAssertEqual(errJSON["_tag"]?.stringValue, "TerminalCwdNotFoundError")
        } else {
            XCTFail("Expected TerminalCwdNotFoundError for missing cwd")
        }

        // 4. terminal.attach creates session, emits snapshot & metadata upsert, and streams output
        let attachCollector = ConnectRPCTestCollector()
        let attachReqID: EffectRPCRequestID = .string("attach-1")
        await router.handleRPCMessage(
            .request(
                id: attachReqID,
                tag: "terminal.attach",
                payload: .object([
                    "threadId": .string("thread-1"),
                    "terminalId": .string("term-1"),
                    "cwd": .string(tempDir.path),
                    "cols": .int(100),
                    "rows": .int(30),
                ]),
                headers: []
            ),
            principal: fullPrincipal,
            send: { msg in await attachCollector.append(msg) },
            registerStreamTask: { id, task in await attachCollector.register(id: id, task: task) },
            cancelStreamTask: { id in await attachCollector.cancel(id: id) },
            viewerId: "viewer-mobile-1"
        )
        for _ in 0..<50 {
            if await attachCollector.count() >= 1 { break }
            try await Task.sleep(nanoseconds: 10_000_000)
        }
        let attachInitial = await attachCollector.snapshotMessages()
        guard case let .chunk(_, snapValues)? = attachInitial.first else {
            await router.shutdownTerminals()
            return XCTFail("Expected snapshot chunk from terminal.attach")
        }
        XCTAssertEqual(snapValues.first?["type"]?.stringValue, "snapshot")
        XCTAssertEqual(snapValues.first?["snapshot"]?["status"]?.stringValue, "running")
        XCTAssertEqual(snapValues.first?["snapshot"]?["cols"]?.intValue, 100)
        XCTAssertEqual(snapValues.first?["snapshot"]?["rows"]?.intValue, 30)

        // 5. Write command & verify output + resize + clear + close
        let writeCollector = ConnectRPCTestCollector()
        await router.handleRPCMessage(
            .request(
                id: .int(102),
                tag: "terminal.write",
                payload: .object([
                    "threadId": .string("thread-1"),
                    "terminalId": .string("term-1"),
                    "data": .string("echo DIF_TERM_OK\n"),
                ]),
                headers: []
            ),
            principal: fullPrincipal,
            send: { msg in await writeCollector.append(msg) },
            registerStreamTask: { _, _ in },
            cancelStreamTask: { _ in },
            viewerId: "viewer-mobile-1"
        )
        XCTAssertEqual((await writeCollector.snapshotMessages()).first, .exit(requestId: .int(102), exit: .success(value: .null)))

        var sawOutput = false
        for _ in 0..<100 {
            let events = (await attachCollector.snapshotMessages()).compactMap { msg -> JSONValue? in
                if case let .chunk(_, vals) = msg { return vals.first }
                return nil
            }
            let combined = events
                .filter { $0["type"]?.stringValue == "output" }
                .compactMap { $0["data"]?.stringValue }
                .joined()
            if combined.contains("DIF_TERM_OK") {
                sawOutput = true
                break
            }
            try await Task.sleep(nanoseconds: 20_000_000)
        }
        XCTAssertTrue(sawOutput, "Expected PTY output containing DIF_TERM_OK")

        // Resize & clear
        let opCollector = ConnectRPCTestCollector()
        await router.handleRPCMessage(
            .request(
                id: .int(103),
                tag: "terminal.resize",
                payload: .object([
                    "threadId": .string("thread-1"),
                    "terminalId": .string("term-1"),
                    "cols": .int(80),
                    "rows": .int(24),
                ]),
                headers: []
            ),
            principal: fullPrincipal,
            send: { msg in await opCollector.append(msg) },
            registerStreamTask: { _, _ in },
            cancelStreamTask: { _ in },
            viewerId: "viewer-mobile-1"
        )
        await router.handleRPCMessage(
            .request(
                id: .int(104),
                tag: "terminal.clear",
                payload: .object([
                    "threadId": .string("thread-1"),
                    "terminalId": .string("term-1"),
                ]),
                headers: []
            ),
            principal: fullPrincipal,
            send: { msg in await opCollector.append(msg) },
            registerStreamTask: { _, _ in },
            cancelStreamTask: { _ in }
        )

        // Close terminal and verify metadata remove event + closed event
        await router.handleRPCMessage(
            .request(
                id: .int(105),
                tag: "terminal.close",
                payload: .object([
                    "threadId": .string("thread-1"),
                    "terminalId": .string("term-1"),
                ]),
                headers: []
            ),
            principal: fullPrincipal,
            send: { msg in await opCollector.append(msg) },
            registerStreamTask: { _, _ in },
            cancelStreamTask: { _ in }
        )
        for _ in 0..<50 {
            let metaEvents = (await metaCollector.snapshotMessages()).compactMap { msg -> String? in
                if case let .chunk(_, vals) = msg { return vals.first?["type"]?.stringValue }
                return nil
            }
            if metaEvents.contains("upsert") && metaEvents.contains("remove") {
                break
            }
            try await Task.sleep(nanoseconds: 10_000_000)
        }
        let metaTypes = (await metaCollector.snapshotMessages()).compactMap { msg -> String? in
            if case let .chunk(_, vals) = msg { return vals.first?["type"]?.stringValue }
            return nil
        }
        XCTAssertTrue(metaTypes.contains("upsert"))
        XCTAssertTrue(metaTypes.contains("remove"))

        // Resume after close yields closed event
        let resumeCollector = ConnectRPCTestCollector()
        await router.handleRPCMessage(
            .request(
                id: .string("attach-resume"),
                tag: "terminal.attach",
                payload: .object([
                    "threadId": .string("thread-1"),
                    "terminalId": .string("term-1"),
                    "resume": .bool(true),
                ]),
                headers: []
            ),
            principal: fullPrincipal,
            send: { msg in await resumeCollector.append(msg) },
            registerStreamTask: { id, task in await resumeCollector.register(id: id, task: task) },
            cancelStreamTask: { id in await resumeCollector.cancel(id: id) }
        )
        for _ in 0..<50 {
            if await resumeCollector.count() >= 1 { break }
            try await Task.sleep(nanoseconds: 10_000_000)
        }
        let resumeMsgs = await resumeCollector.snapshotMessages()
        if case let .chunk(_, vals)? = resumeMsgs.first {
            XCTAssertEqual(vals.first?["type"]?.stringValue, "closed")
        } else {
            XCTFail("Expected closed event when resuming closed terminal")
        }

        await router.handleRPCMessage(
            .interrupt(requestId: metaReqID),
            principal: readOnlyPrincipal,
            send: { msg in await metaCollector.append(msg) },
            registerStreamTask: { id, task in await metaCollector.register(id: id, task: task) },
            cancelStreamTask: { id in await metaCollector.cancel(id: id) }
        )
        await router.shutdownTerminals()
    }

    func testRelayActivityPersistenceAndReconcileClearsAfterRestart() async throws {
        let tempDir = FileManager.default.temporaryDirectory
            .appendingPathComponent("dif-relay-reconcile-\(UUID().uuidString)", isDirectory: true)
        defer { try? FileManager.default.removeItem(at: tempDir) }
        let stateURL = tempDir.appendingPathComponent("relay_activity_state.json")

        let cfg = URLSessionConfiguration.ephemeral
        cfg.protocolClasses = [RelayMockURLProtocol.self]
        let mockSession = URLSession(configuration: cfg)
        RelayMockURLProtocol.reset()

        let auth = ConnectAuthService(environmentID: "env-relay-test", persistToDisk: false)
        var relayConfig = RelayConfiguration()
        relayConfig.isEnabled = true
        relayConfig.relayURL = "https://relay.example.test"
        relayConfig.publishAgentActivity = true
        relayConfig.environmentCredential = "env-cred-secret"

        let threadID = UUID()
        let relay1 = CloudRelayAndNotifyService(
            authService: auth,
            relayConfig: relayConfig,
            environmentCredential: "env-cred-secret",
            urlSession: mockSession,
            activityStateURL: stateURL
        )

        try await relay1.publishAgentActivity(
            threadID: threadID,
            projectTitle: "MyDiffCode",
            threadTitle: "Stale Check",
            phase: .running,
            headline: "Running turn"
        )
        XCTAssertEqual(RelayMockURLProtocol.recordedStates.count, 1)
        XCTAssertEqual(RelayMockURLProtocol.recordedStates.first?["state"]?["phase"]?.stringValue, "running")

        // Simulate app restart with empty in-memory signature cache loading persisted activity state.
        let relay2 = CloudRelayAndNotifyService(
            authService: auth,
            relayConfig: relayConfig,
            environmentCredential: "env-cred-secret",
            urlSession: mockSession,
            activityStateURL: stateURL
        )
        let settledThread = AgentThreadRecord(
            id: threadID,
            title: "Stale Check",
            isRunning: false,
            latestTurnStatus: .completed,
            settledOverride: .settled
        )
        await relay2.reconcileAgentActivities(threads: [settledThread])

        XCTAssertGreaterThanOrEqual(RelayMockURLProtocol.recordedStates.count, 2)
        let clearPayload = RelayMockURLProtocol.recordedStates.last
        XCTAssertEqual(clearPayload?["state"], .null)
        await relay1.shutdownActivityTasks()
        await relay2.shutdownActivityTasks()
    }

    func testRelayActivitySanitizesEmptyFieldsForRelayContract() async throws {
        let cfg = URLSessionConfiguration.ephemeral
        cfg.protocolClasses = [RelayMockURLProtocol.self]
        let mockSession = URLSession(configuration: cfg)
        RelayMockURLProtocol.reset()

        let auth = ConnectAuthService(environmentID: "env-relay-sanitize", persistToDisk: false)
        let relayConfig = RelayConfiguration(
            isEnabled: true,
            relayURL: "https://relay.example.test",
            environmentCredential: "env-cred-secret",
            publishAgentActivity: true
        )
        let relay = CloudRelayAndNotifyService(
            authService: auth,
            relayConfig: relayConfig,
            environmentCredential: "env-cred-secret",
            urlSession: mockSession,
            activityStateURL: nil
        )
        defer {
            Task { await relay.shutdownActivityTasks() }
        }

        let threadID = UUID()
        try await relay.publishAgentActivity(
            threadID: threadID,
            projectTitle: "   ",
            threadTitle: "",
            phase: .running,
            headline: "  ",
            detail: "   \n  ",
            modelTitle: ""
        )

        XCTAssertEqual(RelayMockURLProtocol.recordedStates.count, 1)
        let state = RelayMockURLProtocol.recordedStates[0]["state"]?.objectValue
        XCTAssertEqual(state?["projectTitle"]?.stringValue, "DiffCode")
        XCTAssertEqual(state?["threadTitle"]?.stringValue, "Thread")
        XCTAssertEqual(state?["headline"]?.stringValue, "Running turn")
        XCTAssertEqual(state?["modelTitle"]?.stringValue, "Agent")
        XCTAssertNil(state?["detail"], "Empty or whitespace-only detail must be omitted to satisfy Relay TrimmedNonEmptyString")
        await relay.shutdownActivityTasks()
    }

    func testRelayActivityHeartbeatRefreshesActiveRunAndStopsOnCompletion() async throws {
        let cfg = URLSessionConfiguration.ephemeral
        cfg.protocolClasses = [RelayMockURLProtocol.self]
        let mockSession = URLSession(configuration: cfg)
        RelayMockURLProtocol.reset()

        let auth = ConnectAuthService(environmentID: "env-relay-hb", persistToDisk: false)
        let relayConfig = RelayConfiguration(
            isEnabled: true,
            relayURL: "https://relay.example.test",
            environmentCredential: "env-cred-secret",
            publishAgentActivity: true
        )
        let relay = CloudRelayAndNotifyService(
            authService: auth,
            relayConfig: relayConfig,
            environmentCredential: "env-cred-secret",
            urlSession: mockSession,
            activityStateURL: nil,
            heartbeatIntervalSeconds: 0.06,
            heartbeatRetryDelaySeconds: 0.03
        )

        let threadID = UUID()
        await relay.scheduleAgentActivity(
            threadID: threadID,
            projectTitle: "MyDiffCode",
            threadTitle: "Long Task",
            phase: .running,
            headline: "Running turn",
            detail: "Working",
            debounceSeconds: 0
        )

        // Wait long enough for initial publish + at least 2 heartbeat refreshes.
        try await Task.sleep(nanoseconds: 240_000_000)
        let runningCountBeforeCompletion = RelayMockURLProtocol.recordedStates.count
        XCTAssertGreaterThanOrEqual(runningCountBeforeCompletion, 3)

        let updatedTimestamps = RelayMockURLProtocol.recordedStates.compactMap {
            $0["state"]?["updatedAt"]?.stringValue
        }
        XCTAssertEqual(updatedTimestamps.count, runningCountBeforeCompletion)

        // Transitioning to terminal `.completed` must stop subsequent heartbeats.
        await relay.scheduleAgentActivity(
            threadID: threadID,
            projectTitle: "MyDiffCode",
            threadTitle: "Long Task",
            phase: .completed,
            headline: "Turn completed",
            detail: "Done",
            debounceSeconds: 0
        )
        try await Task.sleep(nanoseconds: 50_000_000)
        let countAtCompletion = RelayMockURLProtocol.recordedStates.count
        XCTAssertEqual(RelayMockURLProtocol.recordedStates.last?["state"]?["phase"]?.stringValue, "completed")

        try await Task.sleep(nanoseconds: 150_000_000)
        XCTAssertEqual(RelayMockURLProtocol.recordedStates.count, countAtCompletion, "Heartbeat must stop once turn reaches terminal phase")
        await relay.shutdownActivityTasks()
    }

    func testRelayActivityScheduleRetriesTransientFailureAndCancelsOnClear() async throws {
        let cfg = URLSessionConfiguration.ephemeral
        cfg.protocolClasses = [RelayMockURLProtocol.self]
        let mockSession = URLSession(configuration: cfg)
        RelayMockURLProtocol.reset(statusQueue: [503, 500, 200])

        let auth = ConnectAuthService(environmentID: "env-relay-retry", persistToDisk: false)
        let relayConfig = RelayConfiguration(
            isEnabled: true,
            relayURL: "https://relay.example.test",
            environmentCredential: "env-cred-secret",
            publishAgentActivity: true
        )
        let relay = CloudRelayAndNotifyService(
            authService: auth,
            relayConfig: relayConfig,
            environmentCredential: "env-cred-secret",
            urlSession: mockSession,
            activityStateURL: nil,
            heartbeatIntervalSeconds: 60,
            retryDelaysNanoseconds: [20_000_000, 20_000_000]
        )

        let threadID = UUID()
        await relay.scheduleAgentActivity(
            threadID: threadID,
            projectTitle: "MyDiffCode",
            threadTitle: "Retry Check",
            phase: .completed,
            headline: "Turn completed",
            detail: "Finished",
            debounceSeconds: 0
        )

        try await Task.sleep(nanoseconds: 180_000_000)
        XCTAssertEqual(RelayMockURLProtocol.recordedStates.count, 3)
        XCTAssertEqual(RelayMockURLProtocol.recordedStates.last?["state"]?["phase"]?.stringValue, "completed")

        // Ensure clearing sends `state: null` even if previous attempts were retried.
        await relay.scheduleAgentActivity(
            threadID: threadID,
            projectTitle: "MyDiffCode",
            threadTitle: "Retry Check",
            phase: nil,
            debounceSeconds: 0
        )
        try await Task.sleep(nanoseconds: 60_000_000)
        XCTAssertEqual(RelayMockURLProtocol.recordedStates.last?["state"], .null)
        await relay.shutdownActivityTasks()
    }

    func testRelayActivitySkipsAmbiguousRetryForAlertPhasesAndPreservesTimestampOnSafeRetry() async throws {
        let cfg = URLSessionConfiguration.ephemeral
        cfg.protocolClasses = [RelayMockURLProtocol.self]
        let mockSession = URLSession(configuration: cfg)

        let auth = ConnectAuthService(environmentID: "env-relay-dedup", persistToDisk: false)
        let relayConfig = RelayConfiguration(
            isEnabled: true,
            relayURL: "https://relay.example.test",
            environmentCredential: "cred-1",
            publishAgentActivity: true
        )
        let relay = CloudRelayAndNotifyService(
            authService: auth,
            relayConfig: relayConfig,
            environmentCredential: "cred-1",
            urlSession: mockSession,
            activityStateURL: nil,
            heartbeatIntervalSeconds: 60,
            retryDelaysNanoseconds: [20_000_000, 20_000_000]
        )

        // 1. Ambiguous post-send failures (-1005 / -1001 / 504) on `.completed` must NOT retry (prevents duplicate mobile pushes).
        RelayMockURLProtocol.reset(outcomes: [.failure(URLError(.networkConnectionLost)), .status(200)])
        let thread1 = UUID()
        await relay.scheduleAgentActivity(
            threadID: thread1,
            projectTitle: "MyDiffCode",
            threadTitle: "No Duplicate Completed",
            phase: .completed,
            headline: "Turn completed",
            detail: "Finished",
            debounceSeconds: 0
        )
        try await Task.sleep(nanoseconds: 120_000_000)
        XCTAssertEqual(RelayMockURLProtocol.recordedStates.count, 1)

        // 2. Non-alert `.running` still retries on `-1005` so active status recovers.
        RelayMockURLProtocol.reset(outcomes: [.failure(URLError(.networkConnectionLost)), .status(200)])
        let thread2 = UUID()
        await relay.scheduleAgentActivity(
            threadID: thread2,
            projectTitle: "MyDiffCode",
            threadTitle: "Running Recovers",
            phase: .running,
            headline: "Running turn",
            debounceSeconds: 0
        )
        try await Task.sleep(nanoseconds: 120_000_000)
        XCTAssertEqual(RelayMockURLProtocol.recordedStates.count, 2)

        // 3. Definite server-side transient failure (`503` -> `200`) on `.completed` retries with identical `updatedAt`.
        RelayMockURLProtocol.reset(outcomes: [.status(503), .status(200)])
        let thread3 = UUID()
        await relay.scheduleAgentActivity(
            threadID: thread3,
            projectTitle: "MyDiffCode",
            threadTitle: "Stable Timestamp Retry",
            phase: .completed,
            headline: "Turn completed",
            debounceSeconds: 0
        )
        try await Task.sleep(nanoseconds: 120_000_000)
        XCTAssertEqual(RelayMockURLProtocol.recordedStates.count, 2)
        XCTAssertEqual(
            RelayMockURLProtocol.recordedStates[0]["state"]?["updatedAt"]?.stringValue,
            RelayMockURLProtocol.recordedStates[1]["state"]?["updatedAt"]?.stringValue
        )
        await relay.shutdownActivityTasks()
    }

    func testRelayActivityRetryRefreshesJWTProofTimestampAndPreservesAlertStateTimestamp() async throws {
        let cfg = URLSessionConfiguration.ephemeral
        cfg.protocolClasses = [RelayMockURLProtocol.self]
        let mockSession = URLSession(configuration: cfg)

        let base = Date(timeIntervalSince1970: 1_700_000_000)
        final class ManualClock: @unchecked Sendable {
            private let lock = NSLock()
            private var current: Date
            init(_ initial: Date) { self.current = initial }
            func now() -> Date {
                lock.lock()
                defer { lock.unlock() }
                return current
            }
            func set(_ date: Date) {
                lock.lock()
                current = date
                lock.unlock()
            }
        }
        final class ResetCounter: @unchecked Sendable {
            private let lock = NSLock()
            private var _count = 0
            func increment() {
                lock.lock()
                _count += 1
                lock.unlock()
            }
            var count: Int {
                lock.lock()
                defer { lock.unlock() }
                return _count
            }
        }
        let decodeIAT: (String?) -> Int64? = { jwt in
            guard let jwt else { return nil }
            let parts = jwt.split(separator: ".")
            guard parts.count >= 2,
                  let data = ConnectBase64URL.decode(String(parts[1])),
                  let obj = try? JSONSerialization.jsonObject(with: data) as? [String: Any] else {
                return nil
            }
            if let v = obj["iat"] as? Int64 { return v }
            if let v = obj["iat"] as? Int { return Int64(v) }
            return nil
        }

        let auth = ConnectAuthService(environmentID: "env-relay-jwt-refresh", persistToDisk: false)
        let relayConfig = RelayConfiguration(
            isEnabled: true,
            relayURL: "https://relay.example.test",
            environmentCredential: "cred-jwt",
            publishAgentActivity: true
        )

        // 1. Alert retry 10 minutes later keeps `state.updatedAt` stable for dedup while refreshing proof JWT `iat`/`exp`.
        let alertClock = ManualClock(base)
        let alertResets = ResetCounter()
        RelayMockURLProtocol.reset(outcomes: [.status(503), .status(200)])
        let alertRelay = CloudRelayAndNotifyService(
            authService: auth,
            relayConfig: relayConfig,
            environmentCredential: "cred-jwt",
            urlSession: mockSession,
            activityStateURL: nil,
            heartbeatIntervalSeconds: 60,
            retryDelaysNanoseconds: [80_000_000],
            idleConnectionResetSeconds: 45,
            nowProvider: { alertClock.now() },
            onResetURLSession: { alertResets.increment() }
        )
        await alertRelay.scheduleAgentActivity(
            threadID: UUID(),
            projectTitle: "MyDiffCode",
            threadTitle: "JWT Refresh Alert",
            phase: .completed,
            headline: "Turn completed",
            debounceSeconds: 0
        )
        try await Task.sleep(nanoseconds: 30_000_000)
        alertClock.set(base.addingTimeInterval(600))
        try await Task.sleep(nanoseconds: 140_000_000)
        XCTAssertEqual(RelayMockURLProtocol.recordedStates.count, 2)
        XCTAssertEqual(
            RelayMockURLProtocol.recordedStates[0]["state"]?["updatedAt"]?.stringValue,
            RelayMockURLProtocol.recordedStates[1]["state"]?["updatedAt"]?.stringValue
        )
        XCTAssertEqual(decodeIAT(RelayMockURLProtocol.recordedStates[0]["proof"]?.stringValue), Int64(base.timeIntervalSince1970))
        XCTAssertEqual(decodeIAT(RelayMockURLProtocol.recordedStates[1]["proof"]?.stringValue), Int64(base.addingTimeInterval(600).timeIntervalSince1970))
        // Idle > 45s before attempt 2 triggers a pooled connection reset even though 503 itself did not.
        XCTAssertEqual(alertResets.count, 1)
        await alertRelay.shutdownActivityTasks()

        // 2. Non-alert `.running` retry refreshes both proof JWT and `state.updatedAt` immediately, and TLS error triggers reset.
        let runClock = ManualClock(base)
        let runResets = ResetCounter()
        RelayMockURLProtocol.reset(outcomes: [.failure(URLError(.secureConnectionFailed)), .status(200)])
        let runRelay = CloudRelayAndNotifyService(
            authService: auth,
            relayConfig: relayConfig,
            environmentCredential: "cred-jwt",
            urlSession: mockSession,
            activityStateURL: nil,
            heartbeatIntervalSeconds: 60,
            retryDelaysNanoseconds: [80_000_000],
            idleConnectionResetSeconds: 45,
            nowProvider: { runClock.now() },
            onResetURLSession: { runResets.increment() }
        )
        await runRelay.scheduleAgentActivity(
            threadID: UUID(),
            projectTitle: "MyDiffCode",
            threadTitle: "JWT Refresh Run",
            phase: .running,
            headline: "Running turn",
            debounceSeconds: 0
        )
        try await Task.sleep(nanoseconds: 30_000_000)
        runClock.set(base.addingTimeInterval(10))
        try await Task.sleep(nanoseconds: 140_000_000)
        XCTAssertEqual(RelayMockURLProtocol.recordedStates.count, 2)
        XCTAssertNotEqual(
            RelayMockURLProtocol.recordedStates[0]["state"]?["updatedAt"]?.stringValue,
            RelayMockURLProtocol.recordedStates[1]["state"]?["updatedAt"]?.stringValue
        )
        XCTAssertEqual(
            decodeIAT(RelayMockURLProtocol.recordedStates[1]["proof"]?.stringValue),
            Int64(base.addingTimeInterval(10).timeIntervalSince1970)
        )
        XCTAssertEqual(runResets.count, 1)
        await runRelay.shutdownActivityTasks()

        // 3. Idle connection reset fires on next send only after `idleConnectionResetSeconds`, and HTTP 504 triggers reset.
        let idleClock = ManualClock(base)
        let idleResets = ResetCounter()
        RelayMockURLProtocol.reset(outcomes: [.status(200), .status(200), .status(504), .status(200)])
        let idleRelay = CloudRelayAndNotifyService(
            authService: auth,
            relayConfig: relayConfig,
            environmentCredential: "cred-jwt",
            urlSession: mockSession,
            activityStateURL: nil,
            heartbeatIntervalSeconds: 60,
            idleConnectionResetSeconds: 45,
            nowProvider: { idleClock.now() },
            onResetURLSession: { idleResets.increment() }
        )
        try await idleRelay.publishAgentActivity(threadID: UUID(), projectTitle: "titan", threadTitle: "T1", phase: .running, headline: "Run", now: idleClock.now())
        idleClock.set(base.addingTimeInterval(30))
        try await idleRelay.publishAgentActivity(threadID: UUID(), projectTitle: "titan", threadTitle: "T2", phase: .running, headline: "Run", now: idleClock.now())
        XCTAssertEqual(idleResets.count, 0)
        idleClock.set(base.addingTimeInterval(76))
        try? await idleRelay.publishAgentActivity(threadID: UUID(), projectTitle: "titan", threadTitle: "T3", phase: .running, headline: "Run", now: idleClock.now())
        // Idle >= 45s resets before send (1), then HTTP 504 resets after response (2).
        XCTAssertEqual(idleResets.count, 2)
        try await idleRelay.publishAgentActivity(threadID: UUID(), projectTitle: "titan", threadTitle: "T4", phase: .running, headline: "Run", now: idleClock.now())
        XCTAssertEqual(idleResets.count, 2)
        await idleRelay.shutdownActivityTasks()

        // 4. Stale `expectedGeneration` on `clearAgentActivity` must not throw away a newer active heartbeat.
        let genClock = ManualClock(base)
        RelayMockURLProtocol.reset(outcomes: [.status(200), .status(200)])
        let genRelay = CloudRelayAndNotifyService(
            authService: auth,
            relayConfig: relayConfig,
            environmentCredential: "cred-jwt",
            urlSession: mockSession,
            activityStateURL: nil,
            heartbeatIntervalSeconds: 0.06,
            heartbeatRetryDelaySeconds: 0.03,
            nowProvider: { genClock.now() }
        )
        let genThreadID = UUID()
        await genRelay.scheduleAgentActivity(threadID: genThreadID, projectTitle: "titan", threadTitle: "Gen", phase: .running, headline: "Working", debounceSeconds: 0)
        try await Task.sleep(nanoseconds: 30_000_000)
        try await genRelay.clearAgentActivity(threadID: genThreadID, force: true, now: base, expectedGeneration: 999)
        let countAfterStaleClear = RelayMockURLProtocol.recordedStates.count
        try await Task.sleep(nanoseconds: 140_000_000)
        XCTAssertGreaterThan(RelayMockURLProtocol.recordedStates.count, countAfterStaleClear, "Stale clear must not stop active heartbeat")
        await genRelay.shutdownActivityTasks()

        // 5. URLSession reset helper resets on TLS/network/ambiguous errors and skips cancel / HTTP auth errors.
        XCTAssertTrue(CloudRelayAndNotifyService.shouldResetURLSessionAfterError(URLError(.secureConnectionFailed)))
        XCTAssertTrue(CloudRelayAndNotifyService.shouldResetURLSessionAfterError(URLError(.networkConnectionLost)))
        XCTAssertTrue(CloudRelayAndNotifyService.shouldResetURLSessionAfterError(URLError(.timedOut)))
        XCTAssertTrue(CloudRelayAndNotifyService.shouldResetURLSessionAfterError(CloudRelayError.httpFailure(status: 408)))
        XCTAssertTrue(CloudRelayAndNotifyService.shouldResetURLSessionAfterError(CloudRelayError.httpFailure(status: 504)))
        XCTAssertFalse(CloudRelayAndNotifyService.shouldResetURLSessionAfterError(URLError(.cancelled)))
        XCTAssertFalse(CloudRelayAndNotifyService.shouldResetURLSessionAfterError(CloudRelayError.httpFailure(status: 401)))
        XCTAssertFalse(CloudRelayAndNotifyService.shouldResetURLSessionAfterError(CloudRelayError.httpFailure(status: 503)))

        // 6. Delivery summary formatter surfaces APNs status/reasons & skip notes without leaking device tokens.
        let sampleDeliveryJSON = Data("""
        {"ok":true,"deliveries":[{"kind":"live_activity_update","queued":true,"ok":true,"token":"secret-token"},{"kind":"live_activity_end","ok":true,"apnsReason":"Duplicate APNs delivery job skipped."},{"kind":"push_notification","ok":false,"apnsStatus":410,"apnsReason":"Unregistered"}]}
        """.utf8)
        let summary = CloudRelayAndNotifyService.formatRelayDeliverySummary(from: sampleDeliveryJSON)
        XCTAssertTrue(summary.contains("ok=true"))
        XCTAssertTrue(summary.contains("deliveries=3(ok=1,queued=1,failed=1,kinds=live_activity_update,live_activity_end,push_notification)"))
        XCTAssertTrue(summary.contains("failedReasons=410:Unregistered"))
        XCTAssertTrue(summary.contains("notes=Duplicate APNs delivery job skipped."))
        XCTAssertFalse(summary.contains("secret-token"))
    }

    func testRelayReconcileOnMobileSubscribeShellClearsStaleThreadAndSkipsPendingTask() async throws {
        let tempDir = FileManager.default.temporaryDirectory
            .appendingPathComponent("dif-relay-mobile-reconcile-\(UUID().uuidString)", isDirectory: true)
        defer { try? FileManager.default.removeItem(at: tempDir) }
        let stateURL = tempDir.appendingPathComponent("relay_activity_state.json")
        let store = ThreadStore(directoryURL: tempDir.appendingPathComponent("threads", isDirectory: true))
        let checkpoints = CheckpointService(storageRootURL: tempDir.appendingPathComponent("checkpoints", isDirectory: true))
        let orchestration = OrchestrationEngine(threadStore: store, checkpointService: checkpoints)

        let staleThread = try XCTUnwrap(try await orchestration.execute(
            .createThread(
                id: nil,
                title: "Stale Approval",
                origin: .chat,
                projectID: nil,
                repoRootPath: nil,
                worktreePath: nil,
                modelSelection: ModelSelection(provider: .codex),
                runtimeMode: .approvalRequired,
                interactionMode: .default
            )
        ))
        let pendingThread = try XCTUnwrap(try await orchestration.execute(
            .createThread(
                id: nil,
                title: "Pending Completed",
                origin: .chat,
                projectID: nil,
                repoRootPath: nil,
                worktreePath: nil,
                modelSelection: ModelSelection(provider: .codex),
                runtimeMode: .approvalRequired,
                interactionMode: .default
            )
        ))

        let cfg = URLSessionConfiguration.ephemeral
        cfg.protocolClasses = [RelayMockURLProtocol.self]
        let mockSession = URLSession(configuration: cfg)
        RelayMockURLProtocol.reset()

        let auth = ConnectAuthService(environmentID: "env-relay-reconnect", persistToDisk: false)
        let relayConfig = RelayConfiguration(
            isEnabled: true,
            relayURL: "https://relay.example.test",
            environmentCredential: "cred-reconnect",
            publishAgentActivity: true
        )
        let relay = CloudRelayAndNotifyService(
            authService: auth,
            relayConfig: relayConfig,
            environmentCredential: "cred-reconnect",
            urlSession: mockSession,
            activityStateURL: stateURL,
            heartbeatIntervalSeconds: 60
        )

        // Seed both threads as previously active on Relay.
        try await relay.publishAgentActivity(
            threadID: staleThread.id,
            projectTitle: "titan",
            threadTitle: "Stale Approval",
            phase: .waitingForApproval,
            headline: "Approval needed"
        )
        try await relay.publishAgentActivity(
            threadID: pendingThread.id,
            projectTitle: "titan",
            threadTitle: "Pending Completed",
            phase: .running,
            headline: "Running turn"
        )
        // Schedule a debounced `.completed` alert for `pendingThread` so reconcile must not clear it prematurely.
        await relay.scheduleAgentActivity(
            threadID: pendingThread.id,
            projectTitle: "titan",
            threadTitle: "Pending Completed",
            phase: .completed,
            headline: "Turn completed",
            debounceSeconds: 5.0
        )

        RelayMockURLProtocol.reset()
        let router = EffectRPCRouter(
            authService: auth,
            bridge: ConnectServiceBridge(
                orchestration: orchestration,
                relayService: relay
            )
        )
        let principal = ConnectAuthenticatedPrincipal(
            sessionId: "sess-reconnect",
            subject: "mobile-reconnect",
            method: .bearerAccessToken,
            scopes: ["orchestration:read", "orchestration:operate"],
            expiresAt: Date().addingTimeInterval(3600)
        )
        let collector = ConnectRPCTestCollector()
        await router.handleRPCMessage(
            .request(id: .int(1), tag: "orchestration.subscribeShell", payload: .object([:]), headers: []),
            principal: principal,
            send: { msg in await collector.append(msg) },
            registerStreamTask: { id, task in await collector.register(id: id, task: task) },
            cancelStreamTask: { id in await collector.cancel(id: id) }
        )
        try await Task.sleep(nanoseconds: 150_000_000)
        await collector.cancel(id: .int(1))

        XCTAssertEqual(RelayMockURLProtocol.recordedStates.count, 1)
        XCTAssertEqual(RelayMockURLProtocol.recordedStates.first?["state"], .null)
        let proof = RelayMockURLProtocol.recordedStates.first?["proof"]?.stringValue ?? ""
        let parts = proof.split(separator: ".")
        let payloadData = try XCTUnwrap(parts.count >= 2 ? ConnectBase64URL.decode(String(parts[1])) : nil)
        let claims = try XCTUnwrap(try JSONSerialization.jsonObject(with: payloadData) as? [String: Any])
        XCTAssertEqual(claims["threadId"] as? String, staleThread.id.uuidString.lowercased())

        // Verify waiting-for-input (`pendingInputKind == .question`) is preserved during reconcile.
        let questionThreadID = UUID()
        try await relay.publishAgentActivity(
            threadID: questionThreadID,
            projectTitle: "titan",
            threadTitle: "Waiting Question",
            phase: .waitingForInput,
            headline: "Input needed"
        )
        RelayMockURLProtocol.reset()
        var questionEntry = ThreadIndexEntry(record: AgentThreadRecord(
            id: questionThreadID,
            title: "Waiting Question",
            isRunning: false,
            latestTurnStatus: .completed
        ))
        questionEntry.pendingInputKind = .question
        await relay.reconcileAgentActivities(entries: [questionEntry])
        XCTAssertTrue(
            RelayMockURLProtocol.recordedStates.allSatisfy { $0["state"] != .null },
            "Waiting-for-input thread must not be cleared on reconcile"
        )

        // Verify concurrent reconcileAgentActivities calls do not overlap or emit duplicate clears.
        let concStaleID = UUID()
        let concRecRelay = CloudRelayAndNotifyService(
            authService: auth,
            relayConfig: relayConfig,
            environmentCredential: "cred-reconnect",
            urlSession: mockSession,
            activityStateURL: nil,
            heartbeatIntervalSeconds: 60
        )
        try await concRecRelay.publishAgentActivity(
            threadID: concStaleID,
            projectTitle: "titan",
            threadTitle: "Concurrent Stale",
            phase: .running,
            headline: "Running"
        )
        let concStaleEntry = ThreadIndexEntry(record: AgentThreadRecord(
            id: concStaleID,
            title: "Concurrent Stale",
            isRunning: false,
            latestTurnStatus: .completed
        ))
        RelayMockURLProtocol.reset(outcomes: [.status(200)])
        async let rec1: Void = concRecRelay.reconcileAgentActivities(entries: [concStaleEntry])
        async let rec2: Void = concRecRelay.reconcileAgentActivities(entries: [concStaleEntry])
        _ = await (rec1, rec2)
        XCTAssertEqual(
            RelayMockURLProtocol.recordedStates.count,
            1,
            "Concurrent reconcile calls must emit only one clear request for the same stale thread"
        )
        await concRecRelay.shutdownActivityTasks()

        await relay.shutdownActivityTasks()
    }

    func testAttachmentUploadCreateAssetLaunchAndProjectionRoundTrip() async throws {
        let auth = ConnectAuthService(environmentID: "env-attach-test", persistToDisk: false)
        let tempRoot = FileManager.default.temporaryDirectory
            .appendingPathComponent("dif-attach-threads-\(UUID().uuidString)", isDirectory: true)
        defer { try? FileManager.default.removeItem(at: tempRoot) }
        let store = ThreadStore(directoryURL: tempRoot.appendingPathComponent("threads", isDirectory: true))
        let checkpoints = CheckpointService(storageRootURL: tempRoot.appendingPathComponent("checkpoints", isDirectory: true))
        let engine = OrchestrationEngine(threadStore: store, checkpointService: checkpoints)
        let bridge = ConnectServiceBridge(orchestration: engine)
        let router = EffectRPCRouter(authService: auth, bridge: bridge)
        let server = ConnectHTTPServer(authService: auth, rpcRouter: router)
        let port = try await server.start(port: 0)
        defer { Task { await server.stop() } }

        let fullPrincipal = ConnectAuthenticatedPrincipal(
            sessionId: "s-attach",
            subject: "mobile-attach",
            method: .dpopAccessToken,
            scopes: Set(ConnectAuthConstants.standardClientScopes),
            proofKeyThumbprint: "tp-attach",
            expiresAt: Date().addingTimeInterval(3600)
        )

        // 1x1 valid PNG bytes
        let pngData = Data([
            0x89, 0x50, 0x4E, 0x47, 0x0D, 0x0A, 0x1A, 0x0A,
            0x00, 0x00, 0x00, 0x0D, 0x49, 0x48, 0x44, 0x52,
            0x00, 0x00, 0x00, 0x01, 0x00, 0x00, 0x00, 0x01,
            0x08, 0x06, 0x00, 0x00, 0x00, 0x1F, 0x15, 0xC4,
            0x89, 0x00, 0x00, 0x00, 0x0A, 0x49, 0x44, 0x41,
            0x54, 0x78, 0x9C, 0x63, 0x00, 0x01, 0x00, 0x00,
            0x05, 0x00, 0x01, 0x0D, 0x0A, 0x2D, 0xB4, 0x00,
            0x00, 0x00, 0x00, 0x49, 0x45, 0x4E, 0x44, 0xAE,
            0x42, 0x60, 0x82,
        ])

        // 1. attachments.createUploadUrl
        let uploadCollector = ConnectRPCTestCollector()
        let createUploadPayload: JSONValue = .object([
            "name": .string("shot.png"),
            "mimeType": .string("image/png"),
            "sizeBytes": .int(pngData.count),
        ])
        await router.handleRPCMessage(
            .request(
                id: .int(1),
                tag: "attachments.createUploadUrl",
                payload: createUploadPayload,
                headers: []
            ),
            principal: fullPrincipal,
            send: { msg in await uploadCollector.append(msg) },
            registerStreamTask: { _, _ in },
            cancelStreamTask: { _ in }
        )
        let uploadMsgs = await uploadCollector.snapshotMessages()
        guard case let .exit(_, .success(uploadInfo))? = uploadMsgs.first,
              let attachmentId = uploadInfo["attachmentId"]?.stringValue,
              let relativeUploadURL = uploadInfo["relativeUrl"]?.stringValue else {
            return XCTFail("Expected createUploadUrl success response")
        }
        defer { ConnectAttachmentStore.deleteAttachment(attachmentId: attachmentId) }
        XCTAssertTrue(relativeUploadURL.hasPrefix("/api/attachments/upload/"))

        // 2. HTTP POST raw binary upload
        let session = URLSession(configuration: .ephemeral)
        defer { session.invalidateAndCancel() }
        var postReq = URLRequest(url: URL(string: "http://127.0.0.1:\(port)\(relativeUploadURL)")!)
        postReq.httpMethod = "POST"
        postReq.setValue("image/png", forHTTPHeaderField: "Content-Type")
        postReq.httpBody = pngData
        let (_, postResp) = try await session.data(for: postReq)
        XCTAssertEqual((postResp as? HTTPURLResponse)?.statusCode, 204)

        // 3. assets.createUrl + HTTP GET fetch
        let assetCollector = ConnectRPCTestCollector()
        let createAssetPayload: JSONValue = .object([
            "resource": .object([
                "_tag": .string("attachment"),
                "attachmentId": .string(attachmentId),
                "fileName": .string("shot.png"),
                "mimeType": .string("image/png"),
            ]),
        ])
        await router.handleRPCMessage(
            .request(
                id: .int(2),
                tag: "assets.createUrl",
                payload: createAssetPayload,
                headers: []
            ),
            principal: fullPrincipal,
            send: { msg in await assetCollector.append(msg) },
            registerStreamTask: { _, _ in },
            cancelStreamTask: { _ in }
        )
        let assetMsgs = await assetCollector.snapshotMessages()
        guard case let .exit(_, .success(assetInfo))? = assetMsgs.first,
              let assetRelativeURL = assetInfo["relativeUrl"]?.stringValue else {
            return XCTFail("Expected assets.createUrl success for attachment")
        }
        XCTAssertEqual(assetInfo["imageDimensions"]?["width"]?.intValue, 1)
        XCTAssertEqual(assetInfo["imageDimensions"]?["height"]?.intValue, 1)

        let (fetchedBytes, getResp) = try await session.data(from: URL(string: "http://127.0.0.1:\(port)\(assetRelativeURL)")!)
        XCTAssertEqual((getResp as? HTTPURLResponse)?.statusCode, 200)
        XCTAssertEqual(fetchedBytes, pngData)

        // 4. orchestration.launchThread with image-only initialMessage (empty text)
        let launchCollector = ConnectRPCTestCollector()
        let launchPayload: JSONValue = .object([
            "creationSource": .string("mobile"),
            "initialMessage": .object([
                "text": .string(""),
                "attachments": .array([
                    .object([
                        "type": .string("image"),
                        "id": .string(attachmentId),
                        "name": .string("shot.png"),
                        "mimeType": .string("image/png"),
                        "sizeBytes": .int(pngData.count),
                    ]),
                ]),
            ]),
        ])
        await router.handleRPCMessage(
            .request(
                id: .int(3),
                tag: "orchestration.launchThread",
                payload: launchPayload,
                headers: []
            ),
            principal: fullPrincipal,
            send: { msg in await launchCollector.append(msg) },
            registerStreamTask: { _, _ in },
            cancelStreamTask: { _ in }
        )
        let launchMsgs = await launchCollector.snapshotMessages()
        guard case let .exit(_, .success(launchResult))? = launchMsgs.first else {
            return XCTFail("Expected launchThread success with attachment-only message")
        }
        let messages = launchResult["projection"]?["messages"]?.arrayValue ?? []
        XCTAssertEqual(messages.count, 1)
        let wireAttachments = messages.first?["attachments"]?.arrayValue ?? []
        XCTAssertEqual(wireAttachments.count, 1)
        guard let claimedAttachmentId = wireAttachments.first?["id"]?.stringValue else {
            return XCTFail("Expected claimed attachment id in projection")
        }
        defer { ConnectAttachmentStore.deleteAttachment(attachmentId: claimedAttachmentId) }
        XCTAssertTrue(attachmentId.hasPrefix(ConnectAttachmentStore.pendingPrefix))
        XCTAssertNotEqual(claimedAttachmentId, attachmentId)

        // 5. Deleting the pending upload id removes only the pending upload; the claimed thread attachment survives.
        let deleteCollector = ConnectRPCTestCollector()
        let deletePayload: JSONValue = .object(["attachmentId": .string(attachmentId)])
        await router.handleRPCMessage(
            .request(
                id: .int(4),
                tag: "attachments.delete",
                payload: deletePayload,
                headers: []
            ),
            principal: fullPrincipal,
            send: { msg in await deleteCollector.append(msg) },
            registerStreamTask: { _, _ in },
            cancelStreamTask: { _ in }
        )
        let missingCollector = ConnectRPCTestCollector()
        let missingPayload: JSONValue = .object([
            "resource": .object([
                "_tag": .string("attachment"),
                "attachmentId": .string(attachmentId),
            ]),
        ])
        await router.handleRPCMessage(
            .request(
                id: .int(5),
                tag: "assets.createUrl",
                payload: missingPayload,
                headers: []
            ),
            principal: fullPrincipal,
            send: { msg in await missingCollector.append(msg) },
            registerStreamTask: { _, _ in },
            cancelStreamTask: { _ in }
        )
        let missingMsgs = await missingCollector.snapshotMessages()
        guard case let .exit(_, .failure(causes))? = missingMsgs.first,
              case let .fail(errJSON)? = causes.first else {
            return XCTFail("Expected AssetAttachmentNotFoundError for deleted pending upload")
        }
        XCTAssertEqual(errJSON["_tag"]?.stringValue, "AssetAttachmentNotFoundError")

        // 6. Claimed attachment remains accessible even if attachments.delete is later invoked with claimedAttachmentId.
        let deleteClaimedCollector = ConnectRPCTestCollector()
        await router.handleRPCMessage(
            .request(
                id: .int(6),
                tag: "attachments.delete",
                payload: .object(["attachmentId": .string(claimedAttachmentId)]),
                headers: []
            ),
            principal: fullPrincipal,
            send: { msg in await deleteClaimedCollector.append(msg) },
            registerStreamTask: { _, _ in },
            cancelStreamTask: { _ in }
        )
        let claimedAssetCollector = ConnectRPCTestCollector()
        await router.handleRPCMessage(
            .request(
                id: .int(7),
                tag: "assets.createUrl",
                payload: .object([
                    "resource": .object([
                        "_tag": .string("attachment"),
                        "attachmentId": .string(claimedAttachmentId),
                        "fileName": .string("shot.png"),
                        "mimeType": .string("image/png"),
                    ]),
                ]),
                headers: []
            ),
            principal: fullPrincipal,
            send: { msg in await claimedAssetCollector.append(msg) },
            registerStreamTask: { _, _ in },
            cancelStreamTask: { _ in }
        )
        let claimedAssetMsgs = await claimedAssetCollector.snapshotMessages()
        guard case let .exit(_, .success(claimedAssetInfo))? = claimedAssetMsgs.first,
              let claimedRelativeURL = claimedAssetInfo["relativeUrl"]?.stringValue else {
            return XCTFail("Expected claimed attachment to remain readable after pending cleanup")
        }
        let (claimedBytes, claimedGetResp) = try await session.data(from: URL(string: "http://127.0.0.1:\(port)\(claimedRelativeURL)")!)
        XCTAssertEqual((claimedGetResp as? HTTPURLResponse)?.statusCode, 200)
        XCTAssertEqual(claimedBytes, pngData)
    }

    func testComposerContextRemappingAndAntigravityImagePromptBlocks() async throws {
        let storeRoot = FileManager.default.temporaryDirectory
            .appendingPathComponent("dif-ctx-remap-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: storeRoot, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: storeRoot) }

        let store = ThreadStore(directoryURL: storeRoot.appendingPathComponent("threads", isDirectory: true))
        let checkpoints = CheckpointService(storageRootURL: storeRoot.appendingPathComponent("checkpoints", isDirectory: true))
        let engine = OrchestrationEngine(threadStore: store, checkpointService: checkpoints)
        let auth = ConnectAuthService(environmentID: "env-ctx-remap", persistToDisk: false)
        let router = EffectRPCRouter(authService: auth, bridge: ConnectServiceBridge(orchestration: engine))
        let fullPrincipal = ConnectAuthenticatedPrincipal(
            sessionId: "s-ctx",
            subject: "mobile-ctx",
            method: .dpopAccessToken,
            scopes: ["orchestration:read", "orchestration:operate"],
            proofKeyThumbprint: "tp-ctx",
            expiresAt: Date().addingTimeInterval(3600)
        )

        let jpegBytes = Data([0xFF, 0xD8, 0xFF, 0xE0, 0x00, 0x10, 0x4A, 0x46, 0x49, 0x46, 0x00, 0x01])
        let uploadCollector = ConnectRPCTestCollector()
        await router.handleRPCMessage(
            .request(
                id: .int(1),
                tag: "attachments.createUploadUrl",
                payload: .object([
                    "name": .string("pasted-image.jpeg"),
                    "mimeType": .string("image/jpeg"),
                    "sizeBytes": .int(jpegBytes.count),
                ]),
                headers: []
            ),
            principal: fullPrincipal,
            send: { msg in await uploadCollector.append(msg) },
            registerStreamTask: { _, _ in },
            cancelStreamTask: { _ in }
        )
        let uploadMsgs = await uploadCollector.snapshotMessages()
        guard case let .exit(_, .success(uploadInfo))? = uploadMsgs.first,
              let pendingID = uploadInfo["attachmentId"]?.stringValue,
              let relativeUploadURL = uploadInfo["relativeUrl"]?.stringValue else {
            return XCTFail("Expected createUploadUrl success")
        }
        defer { ConnectAttachmentStore.deleteAttachment(attachmentId: pendingID) }
        let uploadResp = await router.handleAttachmentUploadHTTP(
            path: relativeUploadURL,
            headers: ["content-length": "\(jpegBytes.count)"],
            body: jpegBytes
        )
        XCTAssertEqual(uploadResp.status, 204)

        let launchCollector = ConnectRPCTestCollector()
        let rawText = "![pasted-image.jpeg](t3-context://v1/image/a1deef00-9beb-4fff-9e2e-e2ded6b7768a) 测试图片上传"
        let contextPayload: JSONValue = .object([
            "version": .int(1),
            "records": .array([
                .object([
                    "version": .int(1),
                    "kind": .string("image"),
                    "contextId": .string("a1deef00-9beb-4fff-9e2e-e2ded6b7768a"),
                    "label": .string("pasted-image.jpeg"),
                    "attachmentId": .string(pendingID),
                    "name": .string("pasted-image.jpeg"),
                    "mimeType": .string("image/jpeg"),
                    "sizeBytes": .int(jpegBytes.count),
                ]),
            ]),
        ])
        await router.handleRPCMessage(
            .request(
                id: .int(2),
                tag: "orchestration.launchThread",
                payload: .object([
                    "creationSource": .string("mobile"),
                    "initialMessage": .object([
                        "text": .string(rawText),
                        "context": contextPayload,
                        "attachments": .array([
                            .object([
                                "type": .string("image"),
                                "id": .string(pendingID),
                                "name": .string("pasted-image.jpeg"),
                                "mimeType": .string("image/jpeg"),
                                "sizeBytes": .int(jpegBytes.count),
                            ]),
                        ]),
                    ]),
                ]),
                headers: []
            ),
            principal: fullPrincipal,
            send: { msg in await launchCollector.append(msg) },
            registerStreamTask: { _, _ in },
            cancelStreamTask: { _ in }
        )
        let launchMsgs = await launchCollector.snapshotMessages()
        guard case let .exit(_, .success(launchResult))? = launchMsgs.first,
              let threadIDStr = launchResult["threadId"]?.stringValue,
              let threadID = UUID(uuidString: threadIDStr) else {
            return XCTFail("Expected launchThread success")
        }
        let wireMsgs = launchResult["projection"]?["messages"]?.arrayValue ?? []
        let wireClaimedID = wireMsgs.first?["attachments"]?.arrayValue?.first?["id"]?.stringValue
        XCTAssertNotNil(wireClaimedID)
        XCTAssertNotEqual(wireClaimedID, pendingID)
        if let wireClaimedID {
            defer { ConnectAttachmentStore.deleteAttachment(attachmentId: wireClaimedID) }
        }
        let wireContextRecord = wireMsgs.first?["context"]?["records"]?.arrayValue?.first
        XCTAssertEqual(wireContextRecord?["attachmentId"]?.stringValue, wireClaimedID)

        // Delete pending upload after launch and verify the persisted turn attachment & prompt blocks still work.
        ConnectAttachmentStore.deletePendingAttachment(attachmentId: pendingID)
        guard let thread = await engine.thread(id: threadID), let turn = thread.turns.first else {
            return XCTFail("Expected persisted turn")
        }
        XCTAssertEqual(T3ComposerContextCodec.displayTextForDesktop(turn.userMessage, hasAttachments: true), "测试图片上传")
        XCTAssertEqual(
            T3ComposerContextCodec.displayTextForDesktop(T3ComposerContextCodec.attachmentOnlyBootstrapPrompt, hasAttachments: true),
            ""
        )
        XCTAssertTrue(turn.fullPrompt?.contains("[Image: pasted-image.jpeg; ref=a1deef00-9beb-4fff-9e2e-e2ded6b7768a]") == true)
        XCTAssertTrue(turn.fullPrompt?.contains("<t3_context version=\"1\">") == true)
        XCTAssertTrue(turn.fullPrompt?.contains("attachmentId: \(wireClaimedID ?? "")") == true)

        let blocks = try AntigravitySession.buildPromptBlocks(prompt: turn.fullPrompt ?? turn.userMessage, attachments: turn.attachments)
        XCTAssertEqual(blocks.count, 2)
        XCTAssertEqual(blocks[1]["type"]?.stringValue, "image")
        XCTAssertEqual(blocks[1]["mimeType"]?.stringValue, "image/jpeg")
        XCTAssertEqual(blocks[1]["data"]?.stringValue, jpegBytes.base64EncodedString())

        // Missing image file must fail explicitly instead of silently dropping the image block.
        let missingAttachment = ChatAttachment(kind: .image, name: "gone.jpg", path: storeRoot.appendingPathComponent("missing.jpg").path, mimeType: "image/jpeg")
        XCTAssertThrowsError(try AntigravitySession.buildPromptBlocks(prompt: "hi", attachments: [missingAttachment]))
    }

    func testShellSnapshotCalibratesOrphanedRunningThreadsAgainstEngine() async throws {
        let storeRoot = FileManager.default.temporaryDirectory
            .appendingPathComponent("dif-shell-calib-\(UUID().uuidString)", isDirectory: true)
        defer { try? FileManager.default.removeItem(at: storeRoot) }

        let staleThreadID = UUID()
        let staleSubagentID = UUID()
        let store = ThreadStore(directoryURL: storeRoot.appendingPathComponent("threads", isDirectory: true))
        let checkpoints = CheckpointService(storageRootURL: storeRoot.appendingPathComponent("checkpoints", isDirectory: true))
        let staleRecord = AgentThreadRecord(
            id: staleThreadID,
            title: "Orphaned Running Thread",
            origin: .chat,
            isRunning: true,
            latestTurnStatus: .running
        )
        let staleSubagent = AgentThreadRecord(
            id: staleSubagentID,
            title: "Orphaned Subagent",
            origin: .subagent,
            isRunning: true,
            latestTurnStatus: .running
        )
        try await store.save(staleRecord)
        try await store.save(staleSubagent)

        let engine = OrchestrationEngine(threadStore: store, checkpointService: checkpoints)
        let auth = ConnectAuthService(environmentID: "env-shell-calib", persistToDisk: false)
        let router = EffectRPCRouter(
            authService: auth,
            bridge: ConnectServiceBridge(orchestration: engine)
        )
        let principal = ConnectAuthenticatedPrincipal(
            sessionId: "s-calib",
            subject: "mobile-calib",
            method: .dpopAccessToken,
            scopes: ["orchestration:read"],
            proofKeyThumbprint: "tp-calib",
            expiresAt: Date().addingTimeInterval(3600)
        )

        let resp = try await router.handleOrchestrationShell(
            headers: [EffectRPCRouter.orchestrationProtocolHeader: "\(EffectRPCRouter.orchestrationProtocolVersion)"],
            principal: principal
        )
        XCTAssertEqual(resp.status, 200)
        let json = try JSONDecoder().decode(JSONValue.self, from: resp.body)
        let threads = json["threads"]?.arrayValue ?? []
        XCTAssertEqual(threads.count, 1)
        XCTAssertEqual(threads.first?["id"]?.stringValue, staleThreadID.uuidString.lowercased())
        XCTAssertEqual(threads.first?["status"]?.stringValue, "idle")
        XCTAssertEqual(threads.first?["activeRunId"], .null)
    }

    func testShellSnapshotReportsLatestRunStatusAndCompletionTimestamps() async throws {
        let storeRoot = FileManager.default.temporaryDirectory
            .appendingPathComponent("dif-shell-status-\(UUID().uuidString)", isDirectory: true)
        defer { try? FileManager.default.removeItem(at: storeRoot) }

        let store = ThreadStore(directoryURL: storeRoot.appendingPathComponent("threads", isDirectory: true))
        let checkpoints = CheckpointService(storageRootURL: storeRoot.appendingPathComponent("checkpoints", isDirectory: true))

        let t0 = Date(timeIntervalSince1970: 1_790_000_000)
        let startedAt = t0.addingTimeInterval(10)
        let finishedAt = t0.addingTimeInterval(45)

        let completedID = UUID()
        let completedRecord = AgentThreadRecord(
            id: completedID,
            title: "Completed Thread",
            origin: .chat,
            turns: [
                AgentTurnRecord(
                    userMessage: "hi",
                    assistantMarkdown: "done",
                    status: .completed,
                    startedAt: startedAt,
                    finishedAt: finishedAt
                )
            ],
            isRunning: false,
            latestTurnStatus: .completed,
            createdAt: t0,
            updatedAt: finishedAt
        )

        let cancelledID = UUID()
        let cancelledRecord = AgentThreadRecord(
            id: cancelledID,
            title: "Cancelled Thread",
            origin: .chat,
            turns: [
                AgentTurnRecord(
                    userMessage: "stop",
                    status: .cancelled,
                    startedAt: startedAt,
                    finishedAt: finishedAt
                )
            ],
            isRunning: false,
            latestTurnStatus: .cancelled,
            createdAt: t0,
            updatedAt: finishedAt
        )

        let failedID = UUID()
        let failedRecord = AgentThreadRecord(
            id: failedID,
            title: "Failed Thread",
            origin: .chat,
            turns: [
                AgentTurnRecord(
                    userMessage: "boom",
                    status: .failed("error"),
                    startedAt: startedAt,
                    finishedAt: finishedAt
                )
            ],
            isRunning: false,
            latestTurnStatus: .failed("error"),
            createdAt: t0,
            updatedAt: finishedAt
        )

        let orphanedTurnID = UUID()
        let orphanedRecord = AgentThreadRecord(
            id: orphanedTurnID,
            title: "Orphaned Running Turn Thread",
            origin: .chat,
            turns: [
                AgentTurnRecord(
                    userMessage: "stuck",
                    status: .running,
                    startedAt: startedAt,
                    finishedAt: nil
                )
            ],
            isRunning: true,
            latestTurnStatus: .running,
            createdAt: t0,
            updatedAt: finishedAt
        )

        let waitingID = UUID()
        let waitingRecord = AgentThreadRecord(
            id: waitingID,
            title: "Waiting Approval Thread",
            origin: .chat,
            turns: [
                AgentTurnRecord(
                    userMessage: "approve",
                    items: [
                        AgentTurnItem(
                            createdAt: startedAt,
                            kind: .runtimeRequest(
                                requestID: "req-approve-1",
                                title: "Run command?",
                                detail: "ls",
                                questions: [],
                                resolution: nil
                            )
                        )
                    ],
                    status: .waitingApproval,
                    startedAt: startedAt,
                    finishedAt: nil
                )
            ],
            isRunning: false,
            latestTurnStatus: .waitingApproval,
            createdAt: t0,
            updatedAt: finishedAt
        )

        for record in [completedRecord, cancelledRecord, failedRecord, orphanedRecord, waitingRecord] {
            try await store.save(record)
        }

        let engine = OrchestrationEngine(threadStore: store, checkpointService: checkpoints)
        let auth = ConnectAuthService(environmentID: "env-shell-status", persistToDisk: false)
        let router = EffectRPCRouter(
            authService: auth,
            bridge: ConnectServiceBridge(orchestration: engine)
        )
        let principal = ConnectAuthenticatedPrincipal(
            sessionId: "s-status",
            subject: "mobile-status",
            method: .dpopAccessToken,
            scopes: ["orchestration:read"],
            proofKeyThumbprint: "tp-status",
            expiresAt: Date().addingTimeInterval(3600)
        )

        let resp = try await router.handleOrchestrationShell(
            headers: [EffectRPCRouter.orchestrationProtocolHeader: "\(EffectRPCRouter.orchestrationProtocolVersion)"],
            principal: principal
        )
        XCTAssertEqual(resp.status, 200)
        let json = try JSONDecoder().decode(JSONValue.self, from: resp.body)
        let threads = json["threads"]?.arrayValue ?? []
        let byID = Dictionary(uniqueKeysWithValues: threads.compactMap { item -> (String, JSONValue)? in
            guard let id = item["id"]?.stringValue else { return nil }
            return (id, item)
        })

        let completedShell = try XCTUnwrap(byID[completedID.uuidString.lowercased()])
        XCTAssertEqual(completedShell["status"]?.stringValue, "completed")
        XCTAssertEqual(completedShell["activityRunStatus"], .null)
        XCTAssertEqual(completedShell["activeRunId"], .null)
        XCTAssertEqual(completedShell["latestRunStartedAt"]?.stringValue, ConnectAuthService.isoString(startedAt))
        XCTAssertEqual(completedShell["latestRunCompletedAt"]?.stringValue, ConnectAuthService.isoString(finishedAt))

        let cancelledShell = try XCTUnwrap(byID[cancelledID.uuidString.lowercased()])
        XCTAssertEqual(cancelledShell["status"]?.stringValue, "interrupted")
        XCTAssertEqual(cancelledShell["activityRunStatus"], .null)
        XCTAssertEqual(cancelledShell["latestRunCompletedAt"]?.stringValue, ConnectAuthService.isoString(finishedAt))

        let failedShell = try XCTUnwrap(byID[failedID.uuidString.lowercased()])
        XCTAssertEqual(failedShell["status"]?.stringValue, "failed")
        XCTAssertEqual(failedShell["activityRunStatus"], .null)
        XCTAssertEqual(failedShell["latestRunCompletedAt"]?.stringValue, ConnectAuthService.isoString(finishedAt))

        let orphanedShell = try XCTUnwrap(byID[orphanedTurnID.uuidString.lowercased()])
        XCTAssertEqual(orphanedShell["status"]?.stringValue, "interrupted")
        XCTAssertEqual(orphanedShell["activityRunStatus"], .null)
        XCTAssertEqual(orphanedShell["activeRunId"], .null)
        XCTAssertEqual(orphanedShell["latestRunCompletedAt"]?.stringValue, ConnectAuthService.isoString(finishedAt))

        let waitingShell = try XCTUnwrap(byID[waitingID.uuidString.lowercased()])
        XCTAssertEqual(waitingShell["status"]?.stringValue, "waiting")
        XCTAssertEqual(waitingShell["activityRunStatus"]?.stringValue, "waiting")
        XCTAssertEqual(waitingShell["latestRunCompletedAt"], .null)
        XCTAssertNotEqual(waitingShell["pendingRuntimeRequest"], .null)
    }

    // MARK: - VCS, Git Stacked Action, Review, Workspace Entries & Server Capabilities

    private func invokeUnaryRPC(
        _ router: EffectRPCRouter,
        id: Int,
        tag: String,
        payload: JSONValue,
        principal: ConnectAuthenticatedPrincipal
    ) async throws -> EffectRPCExit {
        let collector = ConnectRPCTestCollector()
        await router.handleRPCMessage(
            .request(id: .int(id), tag: tag, payload: payload, headers: []),
            principal: principal,
            send: { msg in await collector.append(msg) },
            registerStreamTask: { reqId, task in await collector.register(id: reqId, task: task) },
            cancelStreamTask: { reqId in await collector.cancel(id: reqId) }
        )
        let messages = await collector.snapshotMessages()
        XCTAssertEqual(messages.count, 1, "Expected 1 response for \(tag), got \(messages)")
        guard case let .exit(_, exit) = messages[0] else {
            throw NSError(domain: "ConnectProtocolTests", code: 1, userInfo: [NSLocalizedDescriptionKey: "Expected Exit for \(tag)"])
        }
        return exit
    }

    private func createTempGitRepo(prefix: String) async throws -> URL {
        let root = FileManager.default.temporaryDirectory
            .appendingPathComponent("\(prefix)-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        let env: [String: String] = [
            "GIT_TERMINAL_PROMPT": "0",
            "GIT_AUTHOR_NAME": "Dif Test",
            "GIT_AUTHOR_EMAIL": "dif-test@example.com",
            "GIT_COMMITTER_NAME": "Dif Test",
            "GIT_COMMITTER_EMAIL": "dif-test@example.com",
        ]
        _ = try await Git.run(["init", "-b", "main"], in: root, environment: env)
        try Data("print(\"hello\")\n".utf8).write(to: root.appendingPathComponent("main.swift"))
        try FileManager.default.createDirectory(
            at: root.appendingPathComponent("Sources/App", isDirectory: true),
            withIntermediateDirectories: true
        )
        try Data("struct AppConfig {}\n".utf8).write(to: root.appendingPathComponent("Sources/App/Config.swift"))
        try Data([0x89, 0x50, 0x4E, 0x47]).write(to: root.appendingPathComponent("Sources/App/logo.png"))
        _ = try await Git.run(["add", "."], in: root, environment: env)
        _ = try await Git.run(["commit", "-m", "chore: initial commit"], in: root, environment: env)
        return root
    }

    func testVCSAndGitAndReviewRPCsAgainstRealRepository() async throws {
        let repo = try await createTempGitRepo(prefix: "dif-vcs-rpc")
        defer { try? FileManager.default.removeItem(at: repo) }

        // Create a secondary branch so vcs.listRefs returns multiple refs
        _ = try await Git.run(["branch", "feature/mobile-git"], in: repo)

        let auth = ConnectAuthService(environmentID: "env-vcs-1", persistToDisk: false)
        let router = EffectRPCRouter(
            authService: auth,
            bridge: ConnectServiceBridge(
                generateCommitMessage: { _, _, _ in
                    "feat: update main from mobile test"
                }
            )
        )
        let fullPrincipal = ConnectAuthenticatedPrincipal(
            sessionId: "sess-vcs",
            subject: "iphone-vcs",
            method: .dpopAccessToken,
            scopes: Set(ConnectAuthConstants.standardClientScopes),
            proofKeyThumbprint: "tp-vcs",
            expiresAt: Date().addingTimeInterval(3600)
        )
        let readOnlyPrincipal = ConnectAuthenticatedPrincipal(
            sessionId: "sess-ro",
            subject: "iphone-ro",
            method: .dpopAccessToken,
            scopes: ["orchestration:read"],
            proofKeyThumbprint: "tp-ro",
            expiresAt: Date().addingTimeInterval(3600)
        )

        // 0. Scope check rejects write RPC without source-control:write
        let deniedExit = try await invokeUnaryRPC(
            router,
            id: 100,
            tag: "vcs.createRef",
            payload: .object(["cwd": .string(repo.path), "refName": .string("denied-branch")]),
            principal: readOnlyPrincipal
        )
        guard case .failure = deniedExit else {
            return XCTFail("Expected insufficientScope failure for vcs.createRef")
        }

        // 1. vcs.listRefs returns branches with main marked current
        let listExit = try await invokeUnaryRPC(
            router,
            id: 101,
            tag: "vcs.listRefs",
            payload: .object(["cwd": .string(repo.path), "refKind": .string("local"), "limit": .int(50)]),
            principal: fullPrincipal
        )
        guard case let .success(listVal) = listExit else {
            return XCTFail("Expected success from vcs.listRefs, got \(listExit)")
        }
        XCTAssertEqual(listVal["isRepo"]?.boolValue, true)
        let refs = listVal["refs"]?.arrayValue ?? []
        XCTAssertEqual(refs.count, 2)
        XCTAssertTrue(refs.contains(where: { $0["name"]?.stringValue == "main" && $0["current"]?.boolValue == true }))
        XCTAssertTrue(refs.contains(where: { $0["name"]?.stringValue == "feature/mobile-git" }))

        // 2. subscribeVcsStatus & subscribeVcsBranch emit initial snapshots and stay open
        let streamCollector = ConnectRPCTestCollector()
        let statusReqID: EffectRPCRequestID = .int(102)
        let branchReqID: EffectRPCRequestID = .int(103)
        await router.handleRPCMessage(
            .request(id: statusReqID, tag: "subscribeVcsStatus", payload: .object(["cwd": .string(repo.path)]), headers: []),
            principal: fullPrincipal,
            send: { msg in await streamCollector.append(msg) },
            registerStreamTask: { id, task in await streamCollector.register(id: id, task: task) },
            cancelStreamTask: { id in await streamCollector.cancel(id: id) }
        )
        await router.handleRPCMessage(
            .request(id: branchReqID, tag: "subscribeVcsBranch", payload: .object(["cwd": .string(repo.path)]), headers: []),
            principal: fullPrincipal,
            send: { msg in await streamCollector.append(msg) },
            registerStreamTask: { id, task in await streamCollector.register(id: id, task: task) },
            cancelStreamTask: { id in await streamCollector.cancel(id: id) }
        )
        for _ in 0..<50 {
            if await streamCollector.count() >= 2 { break }
            try await Task.sleep(nanoseconds: 10_000_000)
        }
        let initialMsgs = await streamCollector.snapshotMessages()
        XCTAssertGreaterThanOrEqual(initialMsgs.count, 2)
        XCTAssertTrue(initialMsgs.contains { msg in
            if case let .chunk(id, vals) = msg, id == statusReqID {
                return vals.first?["_tag"]?.stringValue == "snapshot"
                    && vals.first?["local"]?["isRepo"]?.boolValue == true
                    && vals.first?["local"]?["refName"]?.stringValue == "main"
            }
            return false
        })
        XCTAssertTrue(initialMsgs.contains { msg in
            if case let .chunk(id, vals) = msg, id == branchReqID {
                return vals.first?["isRepo"]?.boolValue == true
                    && vals.first?["refName"]?.stringValue == "main"
            }
            return false
        })

        // 3. vcs.createRef + vcs.switchRef updates branch subscription
        let createExit = try await invokeUnaryRPC(
            router,
            id: 104,
            tag: "vcs.createRef",
            payload: .object(["cwd": .string(repo.path), "refName": .string("feat/work"), "switchRef": .bool(true)]),
            principal: fullPrincipal
        )
        guard case let .success(createVal) = createExit else {
            return XCTFail("Expected success from vcs.createRef")
        }
        XCTAssertEqual(createVal["refName"]?.stringValue, "feat/work")

        // Wait briefly for branch update broadcast
        for _ in 0..<30 {
            let msgs = await streamCollector.snapshotMessages()
            if msgs.contains(where: { msg in
                if case let .chunk(id, vals) = msg, id == branchReqID {
                    return vals.contains(where: { $0["refName"]?.stringValue == "feat/work" })
                }
                return false
            }) {
                break
            }
            try await Task.sleep(nanoseconds: 10_000_000)
        }

        // Interrupt open VCS streams
        await router.handleRPCMessage(
            .interrupt(requestId: statusReqID),
            principal: fullPrincipal,
            send: { msg in await streamCollector.append(msg) },
            registerStreamTask: { id, task in await streamCollector.register(id: id, task: task) },
            cancelStreamTask: { id in await streamCollector.cancel(id: id) }
        )
        await router.handleRPCMessage(
            .interrupt(requestId: branchReqID),
            principal: fullPrincipal,
            send: { msg in await streamCollector.append(msg) },
            registerStreamTask: { id, task in await streamCollector.register(id: id, task: task) },
            cancelStreamTask: { id in await streamCollector.cancel(id: id) }
        )

        // 4. Modify working tree, inspect review RPCs, then run streaming git.runStackedAction commit
        try Data("print(\"hello\")\nprint(\"world\")\n".utf8).write(to: repo.appendingPathComponent("main.swift"))

        let previewExit = try await invokeUnaryRPC(
            router,
            id: 105,
            tag: "review.getDiffPreview",
            payload: .object(["cwd": .string(repo.path), "sourceKind": .string("working-tree")]),
            principal: fullPrincipal
        )
        guard case let .success(previewVal) = previewExit else {
            return XCTFail("Expected success from review.getDiffPreview")
        }
        let sources = previewVal["sources"]?.arrayValue ?? []
        XCTAssertEqual(sources.first?["kind"]?.stringValue, "working-tree")
        XCTAssertFalse((sources.first?["files"]?.arrayValue ?? []).isEmpty)

        let fileContentsExit = try await invokeUnaryRPC(
            router,
            id: 106,
            tag: "review.getDiffFileContents",
            payload: .object([
                "cwd": .string(repo.path),
                "oldPath": .string("main.swift"),
                "newPath": .string("main.swift"),
                "sourceKind": .string("working-tree"),
                "changeType": .string("change"),
            ]),
            principal: fullPrincipal
        )
        guard case let .success(contentsVal) = fileContentsExit else {
            return XCTFail("Expected success from review.getDiffFileContents")
        }
        XCTAssertTrue(contentsVal["newContents"]?.stringValue?.contains("world") == true)

        // Streaming git.runStackedAction commit
        let gitCollector = ConnectRPCTestCollector()
        let actionReqID: EffectRPCRequestID = .int(107)
        await router.handleRPCMessage(
            .request(
                id: actionReqID,
                tag: "git.runStackedAction",
                payload: .object([
                    "actionId": .string("act-commit-1"),
                    "cwd": .string(repo.path),
                    "action": .string("commit"),
                ]),
                headers: []
            ),
            principal: fullPrincipal,
            send: { msg in await gitCollector.append(msg) },
            registerStreamTask: { id, task in await gitCollector.register(id: id, task: task) },
            cancelStreamTask: { id in await gitCollector.cancel(id: id) }
        )
        if let task = await gitCollector.task(for: actionReqID) {
            await task.value
        }
        let gitMsgs = await gitCollector.snapshotMessages()
        let progressKinds: [String] = gitMsgs.flatMap { msg -> [String] in
            if case let .chunk(_, vals) = msg {
                return vals.compactMap { $0["kind"]?.stringValue }
            }
            return []
        }
        XCTAssertTrue(progressKinds.contains("action_started"))
        XCTAssertTrue(progressKinds.contains("action_finished"))

        // 5. review.getBranchCommits against baseRef=main shows the newly created commit on feat/work
        let commitsExit = try await invokeUnaryRPC(
            router,
            id: 108,
            tag: "review.getBranchCommits",
            payload: .object(["cwd": .string(repo.path), "baseRef": .string("main")]),
            principal: fullPrincipal
        )
        guard case let .success(commitsVal) = commitsExit else {
            return XCTFail("Expected success from review.getBranchCommits")
        }
        XCTAssertEqual(commitsVal["commits"]?.arrayValue?.count, 1)
        XCTAssertEqual(commitsVal["commits"]?.arrayValue?.first?["subject"]?.stringValue, "feat: update main from mobile test")

        // 6. vcs.createWorktree + vcs.removeWorktree
        let wtCreateExit = try await invokeUnaryRPC(
            router,
            id: 109,
            tag: "vcs.createWorktree",
            payload: .object([
                "cwd": .string(repo.path),
                "refName": .string("main"),
                "newRefName": .string("wt-mobile"),
            ]),
            principal: fullPrincipal
        )
        guard case let .success(wtVal) = wtCreateExit,
              let wtPath = wtVal["worktree"]?["path"]?.stringValue else {
            return XCTFail("Expected success from vcs.createWorktree")
        }
        XCTAssertTrue(FileManager.default.fileExists(atPath: wtPath))
        let wtRemoveExit = try await invokeUnaryRPC(
            router,
            id: 110,
            tag: "vcs.removeWorktree",
            payload: .object(["cwd": .string(repo.path), "path": .string(wtPath), "force": .bool(true)]),
            principal: fullPrincipal
        )
        guard case .success = wtRemoveExit else {
            return XCTFail("Expected success from vcs.removeWorktree")
        }
    }

    func testSourceControlProviderMatchesT3CodeSchema() async throws {
        let repo = try await createTempGitRepo(prefix: "dif-vcs-provider")
        defer { try? FileManager.default.removeItem(at: repo) }

        _ = try await Git.run(["remote", "add", "origin", "git@github.com:jheroy/DiffCode.git"], in: repo)

        let vcs = ConnectVCSService()
        let local = await vcs.computeLocalStatus(cwd: repo.path)
        let provider = local["sourceControlProvider"]?.objectValue
        XCTAssertEqual(provider?["kind"]?.stringValue, "github")
        XCTAssertEqual(provider?["name"]?.stringValue, "GitHub")
        XCTAssertEqual(provider?["baseUrl"]?.stringValue, "https://github.com")
        XCTAssertNil(provider?["label"])

        let refreshed = try await vcs.refreshStatus(payload: .object(["cwd": .string(repo.path), "localOnly": .bool(true)]))
        let refreshedProvider = refreshed["sourceControlProvider"]?.objectValue
        XCTAssertEqual(refreshedProvider?["kind"]?.stringValue, "github")
        XCTAssertEqual(refreshedProvider?["name"]?.stringValue, "GitHub")
        XCTAssertEqual(refreshedProvider?["baseUrl"]?.stringValue, "https://github.com")
        XCTAssertNil(refreshedProvider?["label"])

        let selfHostedDir = FileManager.default.temporaryDirectory
            .appendingPathComponent("dif-gh-selfhosted-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: selfHostedDir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: selfHostedDir) }
        try Data("[remote \"origin\"]\n\turl = https://enterprise.github.com/team/app.git\n".utf8)
            .write(to: selfHostedDir.appendingPathComponent("config"))
        let selfHostedProvider = ConnectVCSService.detectSourceControlProvider(gitCommonDir: selfHostedDir)?.objectValue
        XCTAssertEqual(selfHostedProvider?["kind"]?.stringValue, "github")
        XCTAssertEqual(selfHostedProvider?["name"]?.stringValue, "GitHub Self-Hosted")
        XCTAssertEqual(selfHostedProvider?["baseUrl"]?.stringValue, "https://enterprise.github.com")
        XCTAssertNil(selfHostedProvider?["label"])

        try Data("[remote \"origin\"]\n\turl = https://gitlab.internal.company.com/team/app.git\n".utf8)
            .write(to: selfHostedDir.appendingPathComponent("config"))
        XCTAssertNil(ConnectVCSService.detectSourceControlProvider(gitCommonDir: selfHostedDir))
    }

    func testProjectsAndFilesystemEntriesRPCs() async throws {
        let repo = try await createTempGitRepo(prefix: "dif-entries-rpc")
        defer { try? FileManager.default.removeItem(at: repo) }

        let auth = ConnectAuthService(environmentID: "env-proj-1", persistToDisk: false)
        let router = EffectRPCRouter(authService: auth, bridge: ConnectServiceBridge())
        let fsPrincipal = ConnectAuthenticatedPrincipal(
            sessionId: "sess-fs",
            subject: "iphone-fs",
            method: .dpopAccessToken,
            scopes: Set(ConnectAuthConstants.standardClientScopes),
            proofKeyThumbprint: "tp-fs",
            expiresAt: Date().addingTimeInterval(3600)
        )
        let deniedPrincipal = ConnectAuthenticatedPrincipal(
            sessionId: "sess-no-fs",
            subject: "iphone-no-fs",
            method: .dpopAccessToken,
            scopes: ["orchestration:read"],
            proofKeyThumbprint: "tp-no-fs",
            expiresAt: Date().addingTimeInterval(3600)
        )

        // 0. Requires filesystem:read
        let deniedExit = try await invokeUnaryRPC(
            router,
            id: 200,
            tag: "projects.searchEntries",
            payload: .object(["cwd": .string(repo.path), "query": .string("Config")]),
            principal: deniedPrincipal
        )
        guard case .failure = deniedExit else {
            return XCTFail("Expected insufficientScope failure for projects.searchEntries")
        }

        // 1. projects.searchEntries with @ prefix and imageOnly filter
        let searchExit = try await invokeUnaryRPC(
            router,
            id: 201,
            tag: "projects.searchEntries",
            payload: .object(["cwd": .string(repo.path), "query": .string("@Config"), "limit": .int(20)]),
            principal: fsPrincipal
        )
        guard case let .success(searchVal) = searchExit else {
            return XCTFail("Expected success from projects.searchEntries")
        }
        let entries = searchVal["entries"]?.arrayValue ?? []
        XCTAssertTrue(entries.contains(where: { $0["path"]?.stringValue == "Sources/App/Config.swift" && $0["kind"]?.stringValue == "file" }))

        let imageSearchExit = try await invokeUnaryRPC(
            router,
            id: 202,
            tag: "projects.searchEntries",
            payload: .object(["cwd": .string(repo.path), "query": .string("logo"), "imageOnly": .bool(true)]),
            principal: fsPrincipal
        )
        guard case let .success(imageVal) = imageSearchExit else {
            return XCTFail("Expected success from imageOnly searchEntries")
        }
        XCTAssertEqual(imageVal["entries"]?.arrayValue?.first?["path"]?.stringValue, "Sources/App/logo.png")

        // 2. projects.listEntries, projects.readFile, projects.searchContents, filesystem.getMetadata
        let listExit = try await invokeUnaryRPC(
            router,
            id: 203,
            tag: "projects.listEntries",
            payload: .object(["cwd": .string(repo.path), "directoryPath": .string("Sources/App")]),
            principal: fsPrincipal
        )
        guard case let .success(listVal) = listExit else {
            return XCTFail("Expected success from projects.listEntries")
        }
        let listedEntries: [JSONValue] = listVal["entries"]?.arrayValue ?? []
        XCTAssertTrue(listedEntries.contains(where: { $0["path"]?.stringValue == "Sources/App/Config.swift" }))

        let readExit = try await invokeUnaryRPC(
            router,
            id: 204,
            tag: "projects.readFile",
            payload: .object(["cwd": .string(repo.path), "relativePath": .string("main.swift")]),
            principal: fsPrincipal
        )
        guard case let .success(readVal) = readExit else {
            return XCTFail("Expected success from projects.readFile")
        }
        XCTAssertEqual(readVal["exists"]?.boolValue, true)
        XCTAssertTrue(readVal["contents"]?.stringValue?.contains("hello") == true)

        let grepExit = try await invokeUnaryRPC(
            router,
            id: 205,
            tag: "projects.searchContents",
            payload: .object(["cwd": .string(repo.path), "query": .string("AppConfig")]),
            principal: fsPrincipal
        )
        guard case let .success(grepVal) = grepExit else {
            return XCTFail("Expected success from projects.searchContents")
        }
        XCTAssertEqual(grepVal["matches"]?.arrayValue?.first?["path"]?.stringValue, "Sources/App/Config.swift")

        let metaExit = try await invokeUnaryRPC(
            router,
            id: 206,
            tag: "filesystem.getMetadata",
            payload: .object([
                "paths": .array([
                    .string(repo.path),
                    .string(repo.appendingPathComponent("main.swift").path),
                    .string(repo.appendingPathComponent("missing.txt").path),
                ]),
            ]),
            principal: fsPrincipal
        )
        guard case let .success(metaVal) = metaExit else {
            return XCTFail("Expected success from filesystem.getMetadata")
        }
        let metaEntries = metaVal["entries"]?.arrayValue ?? []
        XCTAssertEqual(metaEntries.count, 3)
        XCTAssertEqual(metaEntries[0]["kind"]?.stringValue, "directory")
        XCTAssertEqual(metaEntries[1]["kind"]?.stringValue, "file")
        XCTAssertEqual(metaEntries[2], .null)
    }

    func testServerConfigSlashCommandsSkillsWorkspaceSnapshotsAndThreadMetadata() async throws {
        // 1. Legacy scope upgrade preserves restriction while ensuring mobile scopes
        XCTAssertEqual(ConnectAuthService.upgradingStandardScopesIfNeeded(["relay:read"]), ["relay:read"])
        let upgraded = ConnectAuthService.upgradingStandardScopesIfNeeded(["access:write", "relay:write"])
        XCTAssertTrue(upgraded.contains("relay:configure"))
        XCTAssertTrue(upgraded.contains("source-control:write"))
        XCTAssertTrue(upgraded.contains("filesystem:read"))

        // 2. server.getConfig & server.refreshProviders include slashCommands, skills & workspaceSnapshots
        let storeRoot = FileManager.default.temporaryDirectory
            .appendingPathComponent("dif-srv-cfg-\(UUID().uuidString)", isDirectory: true)
        defer { try? FileManager.default.removeItem(at: storeRoot) }
        let store = ThreadStore(directoryURL: storeRoot.appendingPathComponent("threads", isDirectory: true))
        let checkpoints = CheckpointService(storageRootURL: storeRoot.appendingPathComponent("checkpoints", isDirectory: true))
        let engine = OrchestrationEngine(threadStore: store, checkpointService: checkpoints)

        let threadID = UUID()
        try await store.save(AgentThreadRecord(
            id: threadID,
            title: "Mobile Branch Thread",
            repoRootPath: "/tmp/dif-ws",
            branch: "main"
        ))

        let auth = ConnectAuthService(environmentID: "env-srv-1", persistToDisk: false)
        let router = EffectRPCRouter(
            authService: auth,
            bridge: ConnectServiceBridge(
                orchestration: engine,
                listProviders: {
                    [ProviderHealthStatus(provider: .claude, instanceID: "claude-main", isInstalled: true, isAuthenticated: true, transportKind: .cliStreamJson)]
                },
                listProviderSlashCommands: { _, _, _ in
                    [ProviderSlashCommandDescriptor(name: "/review", description: "Run review")]
                },
                listSkills: { _ in
                    [SkillDefinition(
                        name: "tdd",
                        description: "Test-driven development",
                        source: .workspaceLocal,
                        directoryPath: "/tmp/dif-ws/.agents/skills/tdd",
                        skillFilePath: "/tmp/dif-ws/.agents/skills/tdd/SKILL.md",
                        isEnabled: true
                    )]
                }
            )
        )
        let principal = ConnectAuthenticatedPrincipal(
            sessionId: "sess-srv",
            subject: "iphone-srv",
            method: .dpopAccessToken,
            scopes: Set(ConnectAuthConstants.standardClientScopes),
            proofKeyThumbprint: "tp-srv",
            expiresAt: Date().addingTimeInterval(3600)
        )

        let refreshExit = try await invokeUnaryRPC(
            router,
            id: 300,
            tag: "server.refreshProviders",
            payload: .object([
                "instanceId": .string("claude-main"),
                "cwd": .string("/tmp/dif-ws"),
                "workspaceSnapshotsOnDemand": .bool(true),
                "machineCatalog": .bool(true),
            ]),
            principal: principal
        )
        guard case let .success(refreshVal) = refreshExit else {
            return XCTFail("Expected success from server.refreshProviders")
        }
        guard let provider = refreshVal["providers"]?.arrayValue?.first else {
            return XCTFail("Expected refreshed provider")
        }
        XCTAssertEqual(provider["slashCommands"]?.arrayValue?.first?["name"]?.stringValue, "review")
        XCTAssertEqual(provider["skills"]?.arrayValue?.first?["name"]?.stringValue, "tdd")
        XCTAssertFalse((provider["catalogDigest"]?.stringValue ?? "").isEmpty)
        let snapshots = provider["workspaceSnapshots"]?.arrayValue ?? []
        guard let snapshot = snapshots.first(where: { $0["cwd"]?.stringValue == "/tmp/dif-ws" }) else {
            return XCTFail("Expected workspaceSnapshot for /tmp/dif-ws")
        }
        XCTAssertEqual(snapshot["slashCommands"]?.arrayValue?.first?["name"]?.stringValue, "review")
        XCTAssertEqual(snapshot["skills"]?.arrayValue?.first?["name"]?.stringValue, "tdd")

        // 3. thread.metadata.update persists branch & worktreePath and shell snapshot exposes branch
        let metaUpdateExit = try await invokeUnaryRPC(
            router,
            id: 301,
            tag: "orchestration.dispatchCommand",
            payload: .object([
                "type": .string("thread.metadata.update"),
                "commandId": .string(UUID().uuidString.lowercased()),
                "threadId": .string(threadID.uuidString.lowercased()),
                "branch": .string("feat/mobile-ready"),
                "worktreePath": .string("/tmp/dif-ws-wt"),
            ]),
            principal: principal
        )
        guard case .success = metaUpdateExit else {
            return XCTFail("Expected success from thread.metadata.update, got \(metaUpdateExit)")
        }
        let updatedThread = await engine.thread(id: threadID)
        XCTAssertEqual(updatedThread?.branch, "feat/mobile-ready")
        XCTAssertEqual(updatedThread?.worktreePath, "/tmp/dif-ws-wt")

        let shellResp = try await router.handleOrchestrationShell(
            headers: [EffectRPCRouter.orchestrationProtocolHeader: "\(EffectRPCRouter.orchestrationProtocolVersion)"],
            principal: principal
        )
        let shellJSON = try JSONDecoder().decode(JSONValue.self, from: shellResp.body)
        XCTAssertEqual(shellJSON["threads"]?.arrayValue?.first?["branch"]?.stringValue, "feat/mobile-ready")
    }

    func testNilThreadProviderInstanceIDFallsBackToDefaultInstanceIDWithoutSpuriousHandover() async throws {
        let storeRoot = FileManager.default.temporaryDirectory
            .appendingPathComponent("dif-default-instance-\(UUID().uuidString)", isDirectory: true)
        defer { try? FileManager.default.removeItem(at: storeRoot) }
        let store = ThreadStore(directoryURL: storeRoot.appendingPathComponent("threads", isDirectory: true))
        let checkpoints = CheckpointService(storageRootURL: storeRoot.appendingPathComponent("checkpoints", isDirectory: true))
        let engine = OrchestrationEngine(threadStore: store, checkpointService: checkpoints)

        let threadID = UUID()
        let initialSelection = ModelSelection(provider: .agy, instanceID: nil, modelID: "gemini-4-neon", reasoningEffort: "high")
        let initialTurn = AgentTurnRecord(
            userMessage: "first",
            modelSelection: initialSelection,
            providerSessionID: "sess-orig",
            status: .completed
        )
        try await store.save(AgentThreadRecord(
            id: threadID,
            title: "Native Thread",
            repoRootPath: "/tmp/dif-ws",
            providerSessionID: "sess-orig",
            providerInstanceID: nil,
            modelSelection: initialSelection,
            turns: [initialTurn]
        ))

        let auth = ConnectAuthService(environmentID: "env-inst-1", persistToDisk: false)
        let router = EffectRPCRouter(
            authService: auth,
            bridge: ConnectServiceBridge(orchestration: engine)
        )
        let principal = ConnectAuthenticatedPrincipal(
            sessionId: "sess-inst",
            subject: "iphone-inst",
            method: .dpopAccessToken,
            scopes: Set(ConnectAuthConstants.standardClientScopes),
            proofKeyThumbprint: "tp-inst",
            expiresAt: Date().addingTimeInterval(3600)
        )

        let shellResp = try await router.handleOrchestrationShell(
            headers: [EffectRPCRouter.orchestrationProtocolHeader: "\(EffectRPCRouter.orchestrationProtocolVersion)"],
            principal: principal
        )
        let shellJSON = try JSONDecoder().decode(JSONValue.self, from: shellResp.body)
        let shellThread = try XCTUnwrap(shellJSON["threads"]?.arrayValue?.first)
        XCTAssertEqual(shellThread["providerInstanceId"]?.stringValue, "agy-default")
        XCTAssertEqual(shellThread["modelSelection"]?["instanceId"]?.stringValue, "agy-default")

        // Sending back the default instanceId must not reset providerSessionID or mark provider_switch
        let setModelExit = try await invokeUnaryRPC(
            router,
            id: 401,
            tag: "orchestration.dispatchCommand",
            payload: .object([
                "type": .string("thread.model-selection.set"),
                "commandId": .string(UUID().uuidString.lowercased()),
                "threadId": .string(threadID.uuidString.lowercased()),
                "modelSelection": .object([
                    "instanceId": .string("agy-default"),
                    "model": .string("gemini-4-neon"),
                    "reasoningEffort": .string("high"),
                ]),
            ]),
            principal: principal
        )
        guard case .success = setModelExit else {
            return XCTFail("Expected success from thread.model-selection.set, got \(setModelExit)")
        }
        let updated = await engine.thread(id: threadID)
        XCTAssertEqual(updated?.providerSessionID, "sess-orig")
        XCTAssertNil(updated?.pendingSessionRebuildReason)
        XCTAssertEqual(updated?.providerInstanceID, "agy-default")

        // Cross-provider isolation: after switching thread to .claude, legacy .agy turn & .codex queued item with nil instanceID
        // must keep their own provider defaults instead of inheriting thread.providerInstanceID ("claude-default").
        let switchedThreadID = UUID()
        let legacyAgyTurn = AgentTurnRecord(
            userMessage: "legacy agy",
            modelSelection: ModelSelection(provider: .agy, instanceID: nil, modelID: "gemini-4-neon"),
            providerSessionID: "sess-agy",
            status: .completed
        )
        let queuedCodex = QueuedThreadMessage(
            text: "queued codex",
            modelSelection: ModelSelection(provider: .codex, instanceID: nil, modelID: "gpt-5.4")
        )
        try await store.save(AgentThreadRecord(
            id: switchedThreadID,
            title: "Switched Thread",
            repoRootPath: "/tmp/dif-ws",
            providerSessionID: "sess-claude",
            providerInstanceID: "claude-default",
            modelSelection: ModelSelection(provider: .claude, instanceID: "claude-default", modelID: "claude-sonnet-4-5"),
            turns: [legacyAgyTurn],
            queuedMessages: [queuedCodex]
        ))

        let projectionExit = try await invokeUnaryRPC(
            router,
            id: 402,
            tag: "orchestration.getThreadProjection",
            payload: .object(["threadId": .string(switchedThreadID.uuidString.lowercased())]),
            principal: principal
        )
        guard case let .success(projectionJSON) = projectionExit else {
            return XCTFail("Expected success from orchestration.getThreadProjection, got \(projectionExit)")
        }
        XCTAssertEqual(projectionJSON["thread"]?["providerInstanceId"]?.stringValue, "claude-default")
        let projectedRuns = projectionJSON["runs"]?.arrayValue ?? []
        XCTAssertEqual(projectedRuns.count, 2)
        XCTAssertEqual(projectedRuns[0]["providerInstanceId"]?.stringValue, "agy-default")
        XCTAssertEqual(projectedRuns[0]["modelSelection"]?["instanceId"]?.stringValue, "agy-default")
        XCTAssertEqual(projectedRuns[0]["providerThreadId"]?.stringValue, "pth-\(switchedThreadID.uuidString.lowercased())-agy-default")
        XCTAssertEqual(projectedRuns[1]["providerInstanceId"]?.stringValue, "codex-default")
        XCTAssertEqual(projectedRuns[1]["modelSelection"]?["instanceId"]?.stringValue, "codex-default")
        XCTAssertEqual(projectedRuns[1]["providerThreadId"]?.stringValue, "pth-\(switchedThreadID.uuidString.lowercased())-codex-default")

        let projectedTurnItems = projectionJSON["turnItems"]?.arrayValue ?? []
        XCTAssertFalse(projectedTurnItems.isEmpty)
        XCTAssertEqual(projectedTurnItems[0]["providerThreadId"]?.stringValue, projectedRuns[0]["providerThreadId"]?.stringValue)
        XCTAssertEqual(projectedTurnItems[0]["providerTurnId"]?.stringValue, "pturn-\(legacyAgyTurn.id.uuidString.lowercased())")

        let projectedProviderThreads = projectionJSON["providerThreads"]?.arrayValue ?? []
        let codexProviderThread = projectedProviderThreads.first(where: { $0["providerInstanceId"]?.stringValue == "codex-default" })
        XCTAssertEqual(codexProviderThread?["id"]?.stringValue, projectedRuns[1]["providerThreadId"]?.stringValue)
        XCTAssertEqual(codexProviderThread?["status"]?.stringValue, "not_loaded")
    }

    func testActiveTurnProjectionCapabilitiesAndBusyMessageDispatchDeliveryIntent() async throws {
        let tempRoot = FileManager.default.temporaryDirectory
            .appendingPathComponent("dif-connect-busy-dispatch-\(UUID().uuidString)", isDirectory: true)
        defer { try? FileManager.default.removeItem(at: tempRoot) }

        let session = LocalStreamingMockSession()
        let driver = LocalStreamingMockDriver(kind: .codex, session: session)
        let store = ThreadStore(directoryURL: tempRoot.appendingPathComponent("threads", isDirectory: true))
        let checkpoints = CheckpointService(storageRootURL: tempRoot.appendingPathComponent("checkpoints", isDirectory: true))
        let orchestration = OrchestrationEngine(
            threadStore: store,
            checkpointService: checkpoints,
            driverLookup: { kind in kind == .codex ? driver : nil }
        )

        let thread = try XCTUnwrap(try await orchestration.execute(
            .createThread(
                id: nil,
                title: "Mobile Busy Dispatch",
                origin: .t3Connect,
                projectID: nil,
                repoRootPath: nil,
                worktreePath: nil,
                modelSelection: ModelSelection(provider: .codex, modelID: "gpt-5.4"),
                runtimeMode: .fullAccess,
                interactionMode: .default
            )
        ))

        let auth = ConnectAuthService(environmentID: "env-busy-dispatch", persistToDisk: false)
        let router = EffectRPCRouter(
            authService: auth,
            bridge: ConnectServiceBridge(orchestration: orchestration)
        )
        let principal = ConnectAuthenticatedPrincipal(
            sessionId: "sess-busy-dispatch",
            subject: "mobile-user",
            method: .bearerAccessToken,
            scopes: ["orchestration:read", "orchestration:operate"],
            expiresAt: Date().addingTimeInterval(3600)
        )

        _ = try await orchestration.execute(
            .dispatchMessage(
                threadID: thread.id,
                text: "First active turn",
                attachments: [],
                mode: .startImmediately
            )
        )
        try await session.waitUntilStarted()

        // 1. Active projection must expose attempts, providerSessions, providerThreads, and providerTurns for mobile UI.
        let projectionExit = try await invokeUnaryRPC(
            router,
            id: 501,
            tag: "orchestration.getThreadProjection",
            payload: .object(["threadId": .string(thread.id.uuidString.lowercased())]),
            principal: principal
        )
        guard case let .success(projectionJSON) = projectionExit else {
            return XCTFail("Expected projection success, got \(projectionExit)")
        }
        let runs = projectionJSON["runs"]?.arrayValue ?? []
        XCTAssertEqual(runs.count, 1)
        let attemptID = runs[0]["activeAttemptId"]?.stringValue
        XCTAssertNotNil(attemptID)
        let providerSessions = projectionJSON["providerSessions"]?.arrayValue ?? []
        XCTAssertEqual(providerSessions.count, 1)
        XCTAssertEqual(providerSessions[0]["capabilities"]?["turns"]?["supportsActiveSteering"]?.boolValue, true)
        XCTAssertEqual(providerSessions[0]["capabilities"]?["turns"]?["supportsQueuedMessages"]?.boolValue, true)
        let providerThreads = projectionJSON["providerThreads"]?.arrayValue ?? []
        XCTAssertEqual(providerThreads.count, 1)
        XCTAssertEqual(providerThreads[0]["providerSessionId"]?.stringValue, providerSessions[0]["id"]?.stringValue)
        let providerTurns = projectionJSON["providerTurns"]?.arrayValue ?? []
        XCTAssertEqual(providerTurns.count, 1)
        XCTAssertEqual(providerTurns[0]["runAttemptId"]?.stringValue, attemptID)
        XCTAssertEqual(providerTurns[0]["status"]?.stringValue, "running")

        // 2. Client auto send while active steers when provider supports active steering.
        let autoExit = try await invokeUnaryRPC(
            router,
            id: 502,
            tag: "orchestration.dispatchCommand",
            payload: .object([
                "type": .string("message.dispatch"),
                "commandId": .string(UUID().uuidString.lowercased()),
                "threadId": .string(thread.id.uuidString.lowercased()),
                "messageId": .string("msg-auto-steer"),
                "text": .string("Steer via auto intent"),
                "attachments": .array([]),
                "deliveryIntent": .string("auto"),
                "dispatchMode": .object(["type": .string("start_immediately")]),
            ]),
            principal: principal
        )
        guard case .success = autoExit else {
            return XCTFail("Expected auto dispatch while running to succeed, got \(autoExit)")
        }
        XCTAssertEqual(session.steeredPromptsSnapshot(), ["Steer via auto intent"])

        // 3. Slash command with auto intent queues instead of steering.
        let slashExit = try await invokeUnaryRPC(
            router,
            id: 503,
            tag: "orchestration.dispatchCommand",
            payload: .object([
                "type": .string("message.dispatch"),
                "commandId": .string(UUID().uuidString.lowercased()),
                "threadId": .string(thread.id.uuidString.lowercased()),
                "messageId": .string("msg-slash-queue"),
                "text": .string("/compact"),
                "attachments": .array([]),
                "deliveryIntent": .string("auto"),
                "dispatchMode": .object(["type": .string("start_immediately")]),
            ]),
            principal: principal
        )
        guard case .success = slashExit else {
            return XCTFail("Expected slash auto dispatch while running to queue, got \(slashExit)")
        }

        // 4. Plain start_immediately without deliveryIntent also queues behind the running turn instead of throwing threadBusy.
        let bareStartExit = try await invokeUnaryRPC(
            router,
            id: 504,
            tag: "orchestration.dispatchCommand",
            payload: .object([
                "type": .string("message.dispatch"),
                "commandId": .string(UUID().uuidString.lowercased()),
                "threadId": .string(thread.id.uuidString.lowercased()),
                "messageId": .string("msg-bare-start"),
                "text": .string("Queued via start_immediately fallback"),
                "attachments": .array([]),
                "dispatchMode": .object(["type": .string("start_immediately")]),
            ]),
            principal: principal
        )
        guard case .success = bareStartExit else {
            return XCTFail("Expected bare start_immediately while running to queue, got \(bareStartExit)")
        }

        let afterDispatches = await orchestration.thread(id: thread.id)
        XCTAssertEqual(
            afterDispatches?.queuedMessages.map(\.text),
            ["/compact", "Queued via start_immediately fallback"]
        )

        // 5. Cross-provider auto dispatch while active queues without interrupting the running provider and preserves requested modelSelection.
        let crossProviderExit = try await invokeUnaryRPC(
            router,
            id: 505,
            tag: "orchestration.dispatchCommand",
            payload: .object([
                "type": .string("message.dispatch"),
                "commandId": .string(UUID().uuidString.lowercased()),
                "threadId": .string(thread.id.uuidString.lowercased()),
                "messageId": .string("msg-cross-provider-queue"),
                "text": .string("Queued for Claude"),
                "attachments": .array([]),
                "deliveryIntent": .string("auto"),
                "modelSelection": .object([
                    "instanceId": .string("claude-default"),
                    "model": .string("claude-sonnet-4-5"),
                ]),
                "dispatchMode": .object(["type": .string("start_immediately")]),
            ]),
            principal: principal
        )
        guard case .success = crossProviderExit else {
            return XCTFail("Expected cross-provider auto dispatch while running to queue, got \(crossProviderExit)")
        }
        let afterCrossProvider = await orchestration.thread(id: thread.id)
        XCTAssertEqual(afterCrossProvider?.modelSelection.provider, .codex)
        XCTAssertEqual(afterCrossProvider?.queuedMessages.count, 3)
        XCTAssertEqual(afterCrossProvider?.queuedMessages.last?.modelSelection?.provider, .claude)
        XCTAssertEqual(afterCrossProvider?.queuedMessages.last?.modelSelection?.modelID, "claude-sonnet-4-5")

        // 6. queued-run.edit and queued-run.cancel mutate the queued runs by runId.
        let editableRunID = try XCTUnwrap(afterCrossProvider?.queuedMessages.first?.id)
        let cancelableRunID = try XCTUnwrap(afterCrossProvider?.queuedMessages.last?.id)
        let editExit = try await invokeUnaryRPC(
            router,
            id: 506,
            tag: "orchestration.dispatchCommand",
            payload: .object([
                "type": .string("queued-run.edit"),
                "commandId": .string(UUID().uuidString.lowercased()),
                "threadId": .string(thread.id.uuidString.lowercased()),
                "runId": .string(editableRunID.uuidString.lowercased()),
                "text": .string("/compact --edited"),
            ]),
            principal: principal
        )
        guard case .success = editExit else {
            return XCTFail("Expected queued-run.edit to succeed, got \(editExit)")
        }
        let cancelExit = try await invokeUnaryRPC(
            router,
            id: 507,
            tag: "orchestration.dispatchCommand",
            payload: .object([
                "type": .string("queued-run.cancel"),
                "commandId": .string(UUID().uuidString.lowercased()),
                "threadId": .string(thread.id.uuidString.lowercased()),
                "runId": .string(cancelableRunID.uuidString.lowercased()),
            ]),
            principal: principal
        )
        guard case .success = cancelExit else {
            return XCTFail("Expected queued-run.cancel to succeed, got \(cancelExit)")
        }
        let afterQueueMutate = await orchestration.thread(id: thread.id)
        XCTAssertEqual(
            afterQueueMutate?.queuedMessages.map(\.text),
            ["/compact --edited", "Queued via start_immediately fallback"]
        )

        session.emit(.messageDelta("Done"))
        session.finish()
    }

    // MARK: - Security, Stability, Pipeline & Caching Regression Tests

    func testSecurityDPoPCookieDowngradeAndInt64MinOverflow() async throws {
        let auth = ConnectAuthService(environmentID: "env-sec-dpop", persistToDisk: false)
        let key = P256.Signing.PrivateKey()
        let issued = await auth.issuePairingCredential(label: "SecDevice", requiresConnectApproval: true)
        let tokenURL = "http://127.0.0.1:3773/oauth/token"
        let bodyData = Data(
            "grant_type=\(ConnectAuthConstants.tokenExchangeGrantType)&subject_token=\(issued.credential)&subject_token_type=\(ConnectAuthConstants.bootstrapTokenType)&requested_token_type=\(ConnectAuthConstants.accessTokenType)&client_label=SecDevice&client_device_type=mobile".utf8
        )
        let proof1 = try makeES256DPoPProof(privateKey: key, method: "POST", url: tokenURL)
        do {
            _ = try await auth.handleOAuthToken(body: bodyData, headers: ["DPoP": proof1], requestURL: tokenURL)
            XCTFail("Expected pending approval")
        } catch let error as ConnectAuthError {
            guard case .connectApprovalPending = error else {
                return XCTFail("Expected connectApprovalPending, got \(error)")
            }
        }

        let approved = await auth.approveConnectDevice(pairingLinkId: issued.id)
        XCTAssertTrue(approved)

        let proof2 = try makeES256DPoPProof(privateKey: key, method: "POST", url: tokenURL)
        let tokenResp = try await auth.handleOAuthToken(body: bodyData, headers: ["DPoP": proof2], requestURL: tokenURL)
        let exchanged = try JSONDecoder().decode(ConnectAccessTokenResult.self, from: tokenResp.body)

        // Attempting to replay a DPoP-bound access token via Cookie header must be rejected.
        do {
            _ = try await auth.authenticateHTTPRequest(
                headers: ["cookie": "t3_session=\(exchanged.access_token)"],
                method: "GET",
                url: "http://127.0.0.1:3773/api/projects"
            )
            XCTFail("Expected DPoP token over Cookie downgrade to be rejected")
        } catch let error as ConnectAuthError {
            guard case .invalidCredential = error else {
                return XCTFail("Expected invalidCredential, got \(error)")
            }
        }

        // Int64.min iat must not crash with arithmetic overflow in abs(nowSeconds - payload.iat).
        let overflowProof = try makeES256DPoPProof(
            privateKey: key,
            method: "GET",
            url: "http://127.0.0.1:3773/api/projects",
            iat: Int64.min
        )
        do {
            _ = try ConnectDPoPVerifier.verify(
                proof: overflowProof,
                method: "GET",
                url: "http://127.0.0.1:3773/api/projects"
            )
            XCTFail("Expected Int64.min iat to fail verification cleanly")
        } catch let error as ConnectAuthError {
            guard case let .invalidCredential(_, reason) = error else {
                return XCTFail("Unexpected error: \(error)")
            }
            XCTAssertEqual(reason, "time_window")
        }
    }

    func testAuthStateHashedPersistenceLegacyMigrationPermissionsAndCorruptBackup() async throws {
        let dir = FileManager.default.temporaryDirectory
            .appendingPathComponent("dif-auth-persist-\(UUID().uuidString)", isDirectory: true)
        defer { try? FileManager.default.removeItem(at: dir) }

        let auth = ConnectAuthService(environmentID: "env-persist", storageDirectory: dir, persistToDisk: true)
        let issued = await auth.issuePairingCredential(label: "Browser", requiresConnectApproval: false)
        let tokenURL = "http://127.0.0.1:3773/oauth/token"
        let body = Data(
            "grant_type=\(ConnectAuthConstants.tokenExchangeGrantType)&subject_token=\(issued.credential)&subject_token_type=\(ConnectAuthConstants.bootstrapTokenType)&requested_token_type=\(ConnectAuthConstants.accessTokenType)".utf8
        )
        let tokenResp = try await auth.handleOAuthToken(body: body, headers: [:], requestURL: tokenURL)
        let tokenResult = try JSONDecoder().decode(ConnectAccessTokenResult.self, from: tokenResp.body)

        let stateFile = dir.appendingPathComponent("connect-auth-state.json")
        let rawState = try String(contentsOf: stateFile, encoding: .utf8)
        XCTAssertFalse(rawState.contains(tokenResult.access_token), "Plaintext session token must not be written to disk")
        XCTAssertTrue(rawState.contains("tokenHash"), "Persisted session should store SHA-256 tokenHash")

        let dirPerms = ((try FileManager.default.attributesOfItem(atPath: dir.path)[.posixPermissions]) as? NSNumber)?.intValue ?? 0
        let filePerms = ((try FileManager.default.attributesOfItem(atPath: stateFile.path)[.posixPermissions]) as? NSNumber)?.intValue ?? 0
        XCTAssertEqual(dirPerms & 0o777, 0o700)
        XCTAssertEqual(filePerms & 0o777, 0o600)

        // Reloading from disk must still authenticate the issued token via hash lookup.
        let reloaded = ConnectAuthService(environmentID: "env-persist", storageDirectory: dir, persistToDisk: true)
        let principal = try await reloaded.authenticateHTTPRequest(
            headers: ["authorization": "Bearer \(tokenResult.access_token)"],
            method: "GET",
            url: "http://127.0.0.1:3773/api/projects"
        )
        XCTAssertEqual(principal.method, .bearerAccessToken)

        // Legacy plaintext token JSON must seamlessly migrate and authenticate.
        let legacyDir = FileManager.default.temporaryDirectory
            .appendingPathComponent("dif-auth-legacy-\(UUID().uuidString)", isDirectory: true)
        defer { try? FileManager.default.removeItem(at: legacyDir) }
        try FileManager.default.createDirectory(at: legacyDir, withIntermediateDirectories: true)
        let legacyHostKeyB64 = Curve25519.Signing.PrivateKey().rawRepresentation.base64EncodedString()
        let legacyToken = "legacy-plain-token-\(UUID().uuidString)"
        let nowRef = Date().timeIntervalSinceReferenceDate
        let futureRef = Date().addingTimeInterval(3600).timeIntervalSinceReferenceDate
        let legacyJSON = """
        {
          "environmentID": "env-legacy",
          "privateKeyBase64": "\(legacyHostKeyB64)",
          "approvedDevices": [],
          "sessions": [{
            "sessionId": "sess-legacy",
            "token": "\(legacyToken)",
            "subject": "LegacyBrowser",
            "method": "bearer-access-token",
            "scopes": ["orchestration:read"],
            "issuedAt": \(nowRef),
            "expiresAt": \(futureRef)
          }]
        }
        """
        let legacyFile = legacyDir.appendingPathComponent("connect-auth-state.json")
        try Data(legacyJSON.utf8).write(to: legacyFile)
        let migrated = ConnectAuthService(environmentID: "env-legacy", storageDirectory: legacyDir, persistToDisk: true)
        let legacyPrincipal = try await migrated.authenticateHTTPRequest(
            headers: ["authorization": "Bearer \(legacyToken)"],
            method: "GET",
            url: "http://127.0.0.1:3773/api/projects"
        )
        XCTAssertEqual(legacyPrincipal.sessionId, "sess-legacy")
        let migratedContent = try String(contentsOf: legacyFile, encoding: .utf8)
        XCTAssertFalse(migratedContent.contains(legacyToken))
        XCTAssertTrue(migratedContent.contains("tokenHash"))

        // Corrupt state file must be backed up instead of silently wiped.
        let corruptDir = FileManager.default.temporaryDirectory
            .appendingPathComponent("dif-auth-corrupt-\(UUID().uuidString)", isDirectory: true)
        defer { try? FileManager.default.removeItem(at: corruptDir) }
        try FileManager.default.createDirectory(at: corruptDir, withIntermediateDirectories: true)
        try Data("{corrupt-json".utf8).write(to: corruptDir.appendingPathComponent("connect-auth-state.json"))
        _ = ConnectAuthService(environmentID: "env-corrupt", storageDirectory: corruptDir, persistToDisk: true)
        let files = (try? FileManager.default.contentsOfDirectory(atPath: corruptDir.path)) ?? []
        XCTAssertTrue(files.contains(where: { $0.hasPrefix("connect-auth-state.corrupt-") }))
    }

    func testPairingApprovalThumbprintBindingAndRevocationDisconnectsWebSocket() async throws {
        let auth = ConnectAuthService(environmentID: "env-pair-bind", persistToDisk: false)
        let keyA = P256.Signing.PrivateKey()
        let keyB = P256.Signing.PrivateKey()
        let issued = await auth.issuePairingCredential(label: "Mobile", requiresConnectApproval: true)
        let tokenURL = "http://127.0.0.1:3773/oauth/token"
        let body = Data(
            "grant_type=\(ConnectAuthConstants.tokenExchangeGrantType)&subject_token=\(issued.credential)&subject_token_type=\(ConnectAuthConstants.bootstrapTokenType)&requested_token_type=\(ConnectAuthConstants.accessTokenType)&client_label=Mobile&client_device_type=mobile".utf8
        )

        // Device A binds pending thumbprint.
        let proofA1 = try makeES256DPoPProof(privateKey: keyA, method: "POST", url: tokenURL)
        do {
            _ = try await auth.handleOAuthToken(body: body, headers: ["DPoP": proofA1], requestURL: tokenURL)
            XCTFail("Expected pending approval")
        } catch let err as ConnectAuthError {
            guard case .connectApprovalPending = err else { return XCTFail("Unexpected \(err)") }
        }

        // Device B attempts to overwrite pending thumbprint -> rejected.
        let proofB1 = try makeES256DPoPProof(privateKey: keyB, method: "POST", url: tokenURL)
        do {
            _ = try await auth.handleOAuthToken(body: body, headers: ["DPoP": proofB1], requestURL: tokenURL)
            XCTFail("Expected key_mismatch rejection for device B")
        } catch let err as ConnectAuthError {
            guard case let .invalidCredential(_, reason) = err, reason == "key_mismatch" else {
                return XCTFail("Expected key_mismatch, got \(err)")
            }
        }

        // Approve device A; device B still cannot preempt redemption.
        let approved = await auth.approveConnectDevice(pairingLinkId: issued.id)
        XCTAssertTrue(approved)
        let proofB2 = try makeES256DPoPProof(privateKey: keyB, method: "POST", url: tokenURL)
        do {
            _ = try await auth.handleOAuthToken(body: body, headers: ["DPoP": proofB2], requestURL: tokenURL)
            XCTFail("Expected device B preemption after approval to be rejected")
        } catch let err as ConnectAuthError {
            guard case let .invalidCredential(_, reason) = err, reason == "key_mismatch" else {
                return XCTFail("Expected key_mismatch, got \(err)")
            }
        }

        // Device A succeeds and connects over live WebSocket; revoking device disconnects WS immediately.
        let proofA2 = try makeES256DPoPProof(privateKey: keyA, method: "POST", url: tokenURL)
        let respA = try await auth.handleOAuthToken(body: body, headers: ["DPoP": proofA2], requestURL: tokenURL)
        let tokenA = try JSONDecoder().decode(ConnectAccessTokenResult.self, from: respA.body)

        let router = EffectRPCRouter(authService: auth, bridge: ConnectServiceBridge())
        let server = ConnectHTTPServer(authService: auth, rpcRouter: router)
        let port = try await server.start(port: 0)
        defer { Task { await server.stop() } }

        let ticketURL = "http://127.0.0.1:\(port)/api/auth/websocket-ticket"
        let ticketProof = try makeES256DPoPProof(
            privateKey: keyA,
            method: "POST",
            url: ticketURL,
            accessToken: tokenA.access_token
        )
        let principalA = try await auth.authenticateHTTPRequest(
            headers: ["authorization": "DPoP \(tokenA.access_token)", "dpop": ticketProof],
            method: "POST",
            url: ticketURL
        )
        let ticket = await auth.issueWebSocketTicket(for: principalA, use: .rpc)
        let wsHTU = "http://127.0.0.1:\(port)/ws"
        let wsProof = try makeES256DPoPProof(privateKey: keyA, method: "GET", url: wsHTU, accessToken: ticket.ticket)
        let wsURL = URL(string: "ws://127.0.0.1:\(port)/ws?orchestrationProtocol=2&wsTicket=\(ticket.ticket)&dpop=\(wsProof)")!
        let wsTask = URLSession.shared.webSocketTask(with: wsURL)
        wsTask.resume()
        let probeJSON = """
        {"_tag":"Request","id":1,"tag":"server.probe","payload":{},"headers":[]}
        """
        try await wsTask.send(.string(probeJSON))
        let firstMsg = try await wsTask.receive()
        guard case .string(let text) = firstMsg, text.contains("serverTime") else {
            return XCTFail("Expected server.probe response")
        }

        let thumbprint = try XCTUnwrap(principalA.proofKeyThumbprint)
        let revoked = await auth.revokeConnectDevice(proofKeyThumbprint: thumbprint)
        XCTAssertTrue(revoked)

        // Subsequent receive must fail because server closed the revoked socket.
        do {
            _ = try await wsTask.receive()
            XCTFail("Expected revoked WebSocket to close")
        } catch {
            // Expected close error.
        }
        await server.stop()
    }

    func testWorkspacePathAuthorizationDotGitBlockAndBoundedFileRead() async throws {
        let root = FileManager.default.temporaryDirectory
            .appendingPathComponent("dif-cwd-auth-\(UUID().uuidString)", isDirectory: true)
        let projectDir = root.appendingPathComponent("RegisteredProject", isDirectory: true)
        let outsideDir = root.appendingPathComponent("OutsideSecret", isDirectory: true)
        try FileManager.default.createDirectory(at: projectDir.appendingPathComponent(".git"), withIntermediateDirectories: true)
        try FileManager.default.createDirectory(at: outsideDir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: root) }

        try Data("ref: refs/heads/main\n".utf8).write(to: projectDir.appendingPathComponent(".git/HEAD"))
        try Data("secret".utf8).write(to: outsideDir.appendingPathComponent("secret.txt"))
        let bigChunk = String(repeating: "你好世界1234", count: 140_000) // ~1.96 MB > 1 MB cap
        try Data(bigChunk.utf8).write(to: projectDir.appendingPathComponent("large.txt"))

        let auth = ConnectAuthService(environmentID: "env-cwd", persistToDisk: false)
        let bridge = ConnectServiceBridge(
            listProjects: {
                [ConnectProjectSummary(id: UUID().uuidString.lowercased(), title: "Reg", workspaceRoot: projectDir.path)]
            },
            allowUnregisteredWorkspaceRoots: false
        )
        let router = EffectRPCRouter(authService: auth, bridge: bridge)
        let principal = ConnectAuthenticatedPrincipal(
            sessionId: "sess-cwd",
            subject: "client",
            method: .bearerAccessToken,
            scopes: Set(ConnectAuthConstants.standardClientScopes),
            expiresAt: Date().addingTimeInterval(3600)
        )

        // Outside project path must be rejected.
        let outsideExit = try await invokeUnaryRPC(
            router,
            id: 901,
            tag: "projects.readFile",
            payload: .object(["cwd": .string(outsideDir.path), "relativePath": .string("secret.txt")]),
            principal: principal
        )
        guard case .failure = outsideExit else {
            return XCTFail("Expected outside cwd to be rejected")
        }

        // .git internals inside registered project must be rejected.
        let gitExit = try await invokeUnaryRPC(
            router,
            id: 902,
            tag: "projects.readFile",
            payload: .object(["cwd": .string(projectDir.path), "relativePath": .string(".git/HEAD")]),
            principal: principal
        )
        guard case .failure = gitExit else {
            return XCTFail("Expected .git/HEAD read to be blocked")
        }

        // Large file inside registered project is bounded and safely truncated without splitting UTF-8.
        let largeExit = try await invokeUnaryRPC(
            router,
            id: 903,
            tag: "projects.readFile",
            payload: .object(["cwd": .string(projectDir.path), "relativePath": .string("large.txt")]),
            principal: principal
        )
        guard case let .success(val) = largeExit else {
            return XCTFail("Expected large file read to succeed with truncation, got \(largeExit)")
        }
        XCTAssertEqual(val["truncated"]?.boolValue, true)
        let content = val["contents"]?.stringValue ?? ""
        XCTAssertLessThanOrEqual(content.utf8.count, 1024 * 1024)
        XCTAssertTrue(content.hasPrefix("你好世界"))
    }

    func testVCSInjectionDefenseSymlinkEscapeAndPRCacheHit() async throws {
        let repo = try await createTempGitRepo(prefix: "dif-vcs-sec")
        let outsideFile = FileManager.default.temporaryDirectory.appendingPathComponent("dif-outside-\(UUID().uuidString).txt")
        try Data("outside-secret".utf8).write(to: outsideFile)
        defer {
            try? FileManager.default.removeItem(at: repo)
            try? FileManager.default.removeItem(at: outsideFile)
        }
        try FileManager.default.createSymbolicLink(at: repo.appendingPathComponent("escape.txt"), withDestinationURL: outsideFile)

        let vcs = ConnectVCSService()
        // Reject flag injection in diff/ref APIs.
        do {
            _ = try await vcs.getDiffPreview(payload: .object([
                "cwd": .string(repo.path),
                "baseRef": .string("--output=/tmp/should-not-exist"),
                "headRef": .string("HEAD"),
            ]))
            XCTFail("Expected '-' prefixed baseRef to be rejected")
        } catch is ConnectVCSError {}

        do {
            _ = try await vcs.switchRef(payload: .object([
                "cwd": .string(repo.path),
                "refName": .string("-orphan"),
            ]))
            XCTFail("Expected '-' prefixed refName to be rejected")
        } catch is ConnectVCSError {}

        // Reject symlink escape in getDiffFileContents.
        do {
            _ = try await vcs.getDiffFileContents(payload: .object([
                "cwd": .string(repo.path),
                "path": .string("escape.txt"),
            ]))
            XCTFail("Expected symlink escape to be rejected")
        } catch is ConnectVCSError {}

        // UTF-8 safe prefix truncation.
        let truncated = ConnectUTF8Safety.prefix("你好世界ABC", maxBytes: 7)
        XCTAssertEqual(truncated.text, "你好")
        XCTAssertTrue(truncated.truncated)

        // Verify PR cache hit across consecutive status refreshes.
        _ = try await vcs.refreshStatus(payload: .object(["cwd": .string(repo.path), "includeRemote": .bool(true)]))
        _ = try await vcs.refreshStatus(payload: .object(["cwd": .string(repo.path), "includeRemote": .bool(true)]))
        let stats = await vcs.prCacheStats()
        XCTAssertGreaterThanOrEqual(stats.hits, 1)
    }

    func testHTTPParserHardeningWSFrameValidationAndSubprocessLargePipe() async throws {
        // Duplicate Content-Length must be rejected.
        let dupReq = Data("POST /api/test HTTP/1.1\r\nHost: localhost\r\nContent-Length: 2\r\nContent-Length: 4\r\n\r\nabcd".utf8)
        switch HTTPRequestParser.parseIncremental(dupReq) {
        case let .invalid(status, _):
            XCTAssertEqual(status, 400)
        default:
            XCTFail("Expected duplicate Content-Length to be rejected with 400")
        }

        // WebSocket codec rejects non-zero RSV bits and unmasked frames when required.
        var badFrame = Data([0xC1, 0x80, 0x00, 0x00, 0x00, 0x00]) // RSV1 set
        XCTAssertThrowsError(try WebSocketFrameCodec.decodeNextFrame(from: &badFrame, requireMasked: true))
        var unmaskedFrame = Data([0x81, 0x02, 0x68, 0x69])
        XCTAssertThrowsError(try WebSocketFrameCodec.decodeNextFrame(from: &unmaskedFrame, requireMasked: true))

        // Large stdout + stderr (> 64KB each) must not deadlock.
        let res = try await ConnectSubprocessRunner.run(
            executable: "/bin/sh",
            arguments: ["-c", "head -c 131072 /dev/zero | tr '\\0' 'A'; head -c 131072 /dev/zero | tr '\\0' 'B' 1>&2"],
            timeoutSeconds: 10
        )
        XCTAssertEqual(res.exitCode, 0)
        XCTAssertFalse(res.timedOut)
        XCTAssertEqual(res.stdout.count, 131_072)
        XCTAssertEqual(res.stderr.count, 131_072)
    }

    func testComposerCodecCRLFAndTerminalAndAssetsAndRelayAndScheduledTasksConsistency() async throws {
        // CRLF fenced code block must not shift context reference offsets.
        let crlfText = "line1\r\nline2\r\n```\r\n[ignored](t3-context://v1/file/ign1)\r\n```\r\nPlease check [real](t3-context://v1/file/real123)\r\n"
        let refs = T3ComposerContextCodec.collectReferences(in: crlfText)
        XCTAssertEqual(refs.count, 1)
        XCTAssertEqual(refs.first?.contextID, "real123")

        // Terminal dangerous env keys blocked, normal key allowed.
        XCTAssertFalse(ConnectTerminalManager.isAllowedCustomEnvKey("DYLD_INSERT_LIBRARIES"))
        XCTAssertFalse(ConnectTerminalManager.isAllowedCustomEnvKey("ZDOTDIR"))
        XCTAssertFalse(ConnectTerminalManager.isAllowedCustomEnvKey("BASH_ENV"))
        XCTAssertFalse(ConnectTerminalManager.isAllowedCustomEnvKey("PROMPT_COMMAND"))
        XCTAssertTrue(ConnectTerminalManager.isAllowedCustomEnvKey("MY_SAFE_VAR"))

        // Inline data URL blocks SVG/HTML XSS.
        XCTAssertThrowsError(try ConnectAttachmentStore.persistInlineDataURL(
            "data:text/html;base64,\(Data("<script>alert(1)</script>".utf8).base64EncodedString())",
            attachmentId: UUID().uuidString.lowercased(),
            fileName: "xss.html",
            declaredMimeType: nil
        ))
        XCTAssertThrowsError(try ConnectAttachmentStore.persistInlineDataURL(
            "data:image/svg+xml;base64,\(Data("<svg onload=alert(1)/>".utf8).base64EncodedString())",
            attachmentId: UUID().uuidString.lowercased(),
            fileName: "xss.svg",
            declaredMimeType: nil
        ))

        // Cloud relay URL & ntfy header sanitization.
        XCTAssertNil(CloudRelayAndNotifyService.validateRelayURL("file:///etc/passwd"))
        XCTAssertNil(CloudRelayAndNotifyService.validateRelayURL("http://evil.example.com"))
        XCTAssertNotNil(CloudRelayAndNotifyService.validateRelayURL("https://relay.example.com/"))
        XCTAssertNotNil(CloudRelayAndNotifyService.validateRelayURL("http://127.0.0.1:8787"))
        XCTAssertEqual(CloudRelayAndNotifyService.sanitizeHTTPHeaderValue("Hello\r\nX-Injected: 1"), "Hello X-Injected: 1")

        // Favicon resolver disk cache hit.
        let favDir = FileManager.default.temporaryDirectory
            .appendingPathComponent("dif-fav-cache-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: favDir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: favDir) }
        try Data("<svg xmlns=\"http://www.w3.org/2000/svg\"></svg>".utf8).write(to: favDir.appendingPathComponent("favicon.svg"))
        ConnectProjectFaviconResolver.clearCache()
        _ = ConnectProjectFaviconResolver.resolve(workspaceRoot: favDir.path)
        _ = ConnectProjectFaviconResolver.resolve(workspaceRoot: favDir.path)
        XCTAssertGreaterThanOrEqual(ConnectProjectFaviconResolver.cacheStats().hits, 1)

        // scheduledTasks.list & scheduledTasks.upsert use wire schema consistent with subscribe.
        let taskID = UUID()
        let auth = ConnectAuthService(environmentID: "env-sched", persistToDisk: false)
        let projectID = UUID().uuidString.lowercased()
        let savedTask = ScheduledTaskRecord(
            id: taskID,
            name: "Daily Lint",
            isEnabled: true,
            kind: .interval,
            intervalSeconds: 1800,
            repoRootPath: favDir.path,
            prompt: "Run swiftlint"
        )
        let router = EffectRPCRouter(
            authService: auth,
            bridge: ConnectServiceBridge(
                listProjects: { [ConnectProjectSummary(id: projectID, title: "Fav", workspaceRoot: favDir.path)] },
                listScheduledTasks: { [savedTask] },
                upsertScheduledTask: { $0 }
            )
        )
        let principal = ConnectAuthenticatedPrincipal(
            sessionId: "sess-sched",
            subject: "client",
            method: .bearerAccessToken,
            scopes: Set(ConnectAuthConstants.standardClientScopes),
            expiresAt: Date().addingTimeInterval(3600)
        )
        let listExit = try await invokeUnaryRPC(router, id: 950, tag: "scheduledTasks.list", payload: .object([:]), principal: principal)
        guard case let .success(listVal) = listExit,
              let firstTask = listVal["tasks"]?.arrayValue?.first else {
            return XCTFail("Expected scheduledTasks.list success")
        }
        XCTAssertEqual(firstTask["title"]?.stringValue, "Daily Lint")
        XCTAssertEqual(firstTask["projectId"]?.stringValue, projectID)
        XCTAssertEqual(firstTask["schedule"]?["type"]?.stringValue, "interval")
        XCTAssertEqual(firstTask["schedule"]?["everyMs"]?.intValue, 1_800_000)

        let upsertExit = try await invokeUnaryRPC(
            router,
            id: 951,
            tag: "scheduledTasks.upsert",
            payload: .object([
                "id": .string(taskID.uuidString.lowercased()),
                "title": .string("Wire Created"),
                "prompt": .string("Check build"),
                "enabled": .bool(true),
                "projectId": .string(projectID),
                "schedule": .object(["type": .string("fixed_time"), "timeOfDay": .string("08:30")]),
            ]),
            principal: principal
        )
        guard case let .success(upserted) = upsertExit else {
            return XCTFail("Expected scheduledTasks.upsert success, got \(upsertExit)")
        }
        XCTAssertEqual(upserted["title"]?.stringValue, "Wire Created")
        XCTAssertEqual(upserted["schedule"]?["type"]?.stringValue, "fixed_time")
        XCTAssertEqual(upserted["schedule"]?["timeOfDay"]?.stringValue, "08:30")
    }

    func testShellTrimmingPreviewTruncationAndResumeFrom() async throws {
        let root = FileManager.default.temporaryDirectory
            .appendingPathComponent("dif-shell-trim-\(UUID().uuidString)", isDirectory: true)
        defer { try? FileManager.default.removeItem(at: root) }
        let store = ThreadStore(directoryURL: root.appendingPathComponent("threads", isDirectory: true))
        let checkpoints = CheckpointService(storageRootURL: root.appendingPathComponent("checkpoints", isDirectory: true))
        let projectID = UUID()
        let baseDate = Date(timeIntervalSince1970: 1_750_100_000)

        for idx in 0..<30 {
            let tDate = baseDate.addingTimeInterval(TimeInterval(idx * 60))
            let turn = AgentTurnRecord(
                id: UUID(),
                userMessage: "Settled prompt \(idx)",
                assistantMarkdown: "Settled response \(idx)",
                status: .completed,
                startedAt: tDate,
                finishedAt: tDate.addingTimeInterval(5)
            )
            try await store.save(AgentThreadRecord(
                id: UUID(),
                title: "Settled \(idx)",
                projectID: projectID,
                repoRootPath: "/tmp/dif-shell-ws",
                branch: "main",
                turns: [turn],
                createdAt: tDate,
                updatedAt: tDate.addingTimeInterval(10),
                settledOverride: .settled,
                settledAt: tDate.addingTimeInterval(10)
            ))
        }

        let activeID = UUID()
        let activeTurn = AgentTurnRecord(
            id: UUID(),
            userMessage: "Prompt",
            assistantMarkdown: String(repeating: "Z", count: 800),
            status: .completed,
            startedAt: baseDate.addingTimeInterval(5000),
            finishedAt: baseDate.addingTimeInterval(5005)
        )
        try await store.save(AgentThreadRecord(
            id: activeID,
            title: "Active Long Preview",
            projectID: projectID,
            repoRootPath: "/tmp/dif-shell-ws",
            branch: "main",
            turns: [activeTurn],
            createdAt: baseDate.addingTimeInterval(5000),
            updatedAt: baseDate.addingTimeInterval(5005)
        ))

        let coldStore = ThreadStore(directoryURL: root.appendingPathComponent("threads", isDirectory: true))
        let engine = OrchestrationEngine(threadStore: coldStore, checkpointService: checkpoints)
        let router = EffectRPCRouter(
            authService: ConnectAuthService(environmentID: "env-shell-trim", persistToDisk: false),
            bridge: ConnectServiceBridge(
                orchestration: engine,
                listProjects: {
                    [ConnectProjectSummary(id: projectID.uuidString.lowercased(), title: "ShellWS", workspaceRoot: "/tmp/dif-shell-ws")]
                }
            )
        )
        let principal = ConnectAuthenticatedPrincipal(
            sessionId: "sess-shell-trim",
            subject: "iphone-shell",
            method: .dpopAccessToken,
            scopes: Set(ConnectAuthConstants.standardClientScopes),
            proofKeyThumbprint: "tp-shell",
            expiresAt: Date().addingTimeInterval(3600)
        )
        let headers = ["x-t3-orchestration-protocol": "2"]

        // Stale resumeFrom falls back directly to full shell snapshot instead of {resumable: true}
        let missResp = try await router.handleOrchestrationShell(
            queryItems: ["resumeFrom": "999999"],
            headers: headers,
            principal: principal
        )
        let missJSON = try JSONDecoder().decode(JSONValue.self, from: missResp.body)
        XCTAssertNil(missJSON["resumable"])
        XCTAssertNotNil(missJSON["threads"]?.arrayValue)
        XCTAssertNotNil(missJSON["snapshotSequence"]?.intValue)

        let shellResp = try await router.handleOrchestrationShell(
            queryItems: ["omitOlderSettled": "1"],
            headers: headers,
            principal: principal
        )
        XCTAssertEqual(shellResp.status, 200)
        let shellJSON = try JSONDecoder().decode(JSONValue.self, from: shellResp.body)
        let threads = shellJSON["threads"]?.arrayValue ?? []
        XCTAssertEqual(threads.count, 26)
        let counts = shellJSON["olderSettled"]?["counts"]?.arrayValue ?? []
        let projCount = counts.first { $0["projectId"]?.stringValue == projectID.uuidString.lowercased() }?["count"]?.intValue
        XCTAssertEqual(projCount, 5)

        let activeWire = threads.first { $0["id"]?.stringValue == activeID.uuidString.lowercased() }
        XCTAssertEqual(activeWire?["latestVisibleMessage"]?["text"]?.stringValue?.count, 500)

        let snapSeq = try XCTUnwrap(shellJSON["snapshotSequence"]?.intValue)
        let hitResp = try await router.handleOrchestrationShell(
            queryItems: ["resumeFrom": String(snapSeq)],
            headers: headers,
            principal: principal
        )
        let hitJSON = try JSONDecoder().decode(JSONValue.self, from: hitResp.body)
        XCTAssertEqual(hitJSON["resumable"]?.boolValue, true)
        await router.stopBackgroundWatchers()
    }

    func testSubscribeShellAndThreadIncrementalResumeAndSnapshotRequiredFallback() async throws {
        let root = FileManager.default.temporaryDirectory
            .appendingPathComponent("dif-ws-resume-\(UUID().uuidString)", isDirectory: true)
        defer { try? FileManager.default.removeItem(at: root) }
        let store = ThreadStore(directoryURL: root.appendingPathComponent("threads", isDirectory: true))
        let checkpoints = CheckpointService(storageRootURL: root.appendingPathComponent("checkpoints", isDirectory: true))
        let projectID = UUID()
        let threadID = UUID()
        let baseDate = Date(timeIntervalSince1970: 1_750_200_000)
        try await store.save(AgentThreadRecord(
            id: threadID,
            title: "Resume Thread",
            projectID: projectID,
            repoRootPath: "/tmp/dif-ws-resume",
            branch: "main",
            turns: [AgentTurnRecord(
                id: UUID(),
                userMessage: "Hi",
                assistantMarkdown: "Hello",
                status: .completed,
                startedAt: baseDate,
                finishedAt: baseDate.addingTimeInterval(2)
            )],
            createdAt: baseDate,
            updatedAt: baseDate.addingTimeInterval(2)
        ))

        let engine = OrchestrationEngine(threadStore: store, checkpointService: checkpoints)
        let router = EffectRPCRouter(
            authService: ConnectAuthService(environmentID: "env-ws-resume", persistToDisk: false),
            bridge: ConnectServiceBridge(
                orchestration: engine,
                listProjects: {
                    [ConnectProjectSummary(id: projectID.uuidString.lowercased(), title: "ResumeWS", workspaceRoot: "/tmp/dif-ws-resume")]
                }
            )
        )
        let principal = ConnectAuthenticatedPrincipal(
            sessionId: "sess-ws-resume",
            subject: "iphone-resume",
            method: .dpopAccessToken,
            scopes: Set(ConnectAuthConstants.standardClientScopes),
            proofKeyThumbprint: "tp-resume",
            expiresAt: Date().addingTimeInterval(3600)
        )
        let headers = ["x-t3-orchestration-protocol": "2"]

        // 1. Shell resume hit -> synchronized without snapshot
        let shellResp = try await router.handleOrchestrationShell(queryItems: [:], headers: headers, principal: principal)
        let shellJSON = try JSONDecoder().decode(JSONValue.self, from: shellResp.body)
        let shellSeq = try XCTUnwrap(shellJSON["snapshotSequence"]?.intValue)
        let digest = try XCTUnwrap(shellJSON["projectIdentities"]?.stringValue)

        let shellResumeCollector = ConnectRPCTestCollector()
        await router.handleRPCMessage(
            .request(
                id: .int(1),
                tag: "orchestration.subscribeShell",
                payload: .object([
                    "afterSequence": .int(shellSeq),
                    "knownProjectIdentities": .string(digest),
                    "httpSnapshotFallback": .bool(true),
                    "requestCompletionMarker": .bool(true),
                ]),
                headers: []
            ),
            principal: principal,
            send: { msg in await shellResumeCollector.append(msg) },
            registerStreamTask: { id, task in await shellResumeCollector.register(id: id, task: task) },
            cancelStreamTask: { id in await shellResumeCollector.cancel(id: id) }
        )
        try await Task.sleep(nanoseconds: 100_000_000)
        let shellChunks = await shellResumeCollector.snapshotMessages().flatMap { msg -> [JSONValue] in
            guard case let .chunk(_, values) = msg else { return [] }
            return values
        }
        XCTAssertTrue(shellChunks.contains { $0["kind"]?.stringValue == "synchronized" })
        XCTAssertFalse(shellChunks.contains { $0["kind"]?.stringValue == "snapshot" || $0["kind"]?.stringValue == "snapshot-required" })

        // 2. Shell resume miss (mismatched projectIdentities or out-of-range afterSequence) -> snapshot-required
        let fallbackCollector = ConnectRPCTestCollector()
        await router.handleRPCMessage(
            .request(
                id: .int(2),
                tag: "orchestration.subscribeShell",
                payload: .object([
                    "afterSequence": .int(999_999),
                    "httpSnapshotFallback": .bool(true),
                    "requestCompletionMarker": .bool(true),
                ]),
                headers: []
            ),
            principal: principal,
            send: { msg in await fallbackCollector.append(msg) },
            registerStreamTask: { id, task in await fallbackCollector.register(id: id, task: task) },
            cancelStreamTask: { id in await fallbackCollector.cancel(id: id) }
        )
        try await Task.sleep(nanoseconds: 100_000_000)
        let fallbackChunks = await fallbackCollector.snapshotMessages().flatMap { msg -> [JSONValue] in
            guard case let .chunk(_, values) = msg else { return [] }
            return values
        }
        XCTAssertEqual(fallbackChunks.first?["kind"]?.stringValue, "snapshot-required")

        // 3. Thread resume hit -> synchronized without snapshot; missing thread -> RPC failure exit
        let boundedResp = try await router.handleThreadBoundedSnapshot(
            threadIDRaw: threadID.uuidString.lowercased(),
            queryItems: [:],
            headers: headers,
            principal: principal
        )
        let boundedJSON = try JSONDecoder().decode(JSONValue.self, from: boundedResp.body)
        let snapSeq = try XCTUnwrap(boundedJSON["snapshotSequence"]?.intValue)

        let threadResumeCollector = ConnectRPCTestCollector()
        await router.handleRPCMessage(
            .request(
                id: .int(3),
                tag: "orchestration.subscribeThread",
                payload: .object([
                    "threadId": .string(threadID.uuidString.lowercased()),
                    "afterSequence": .int(snapSeq),
                    "requestCompletionMarker": .bool(true),
                    "acceptBoundedSnapshot": .bool(true),
                ]),
                headers: []
            ),
            principal: principal,
            send: { msg in await threadResumeCollector.append(msg) },
            registerStreamTask: { id, task in await threadResumeCollector.register(id: id, task: task) },
            cancelStreamTask: { id in await threadResumeCollector.cancel(id: id) }
        )
        try await Task.sleep(nanoseconds: 100_000_000)
        let threadChunks = await threadResumeCollector.snapshotMessages().flatMap { msg -> [JSONValue] in
            guard case let .chunk(_, values) = msg else { return [] }
            return values
        }
        XCTAssertTrue(threadChunks.contains { $0["kind"]?.stringValue == "synchronized" })
        XCTAssertFalse(threadChunks.contains { $0["kind"]?.stringValue == "snapshot" })

        let missingCollector = ConnectRPCTestCollector()
        await router.handleRPCMessage(
            .request(
                id: .int(4),
                tag: "orchestration.subscribeThread",
                payload: .object(["threadId": .string(UUID().uuidString.lowercased())]),
                headers: []
            ),
            principal: principal,
            send: { msg in await missingCollector.append(msg) },
            registerStreamTask: { id, task in await missingCollector.register(id: id, task: task) },
            cancelStreamTask: { id in await missingCollector.cancel(id: id) }
        )
        try await Task.sleep(nanoseconds: 100_000_000)
        let hasFailure = await missingCollector.snapshotMessages().contains { msg in
            if case let .exit(_, exit) = msg, case .failure = exit { return true }
            return false
        }
        XCTAssertTrue(hasFailure)
        await router.stopBackgroundWatchers()
    }

    func testBoundedSnapshotHistoryPaginationDeferWorkAndNotFound() async throws {
        let root = FileManager.default.temporaryDirectory
            .appendingPathComponent("dif-bounded-history-\(UUID().uuidString)", isDirectory: true)
        defer { try? FileManager.default.removeItem(at: root) }
        let store = ThreadStore(directoryURL: root.appendingPathComponent("threads", isDirectory: true))
        let checkpoints = CheckpointService(storageRootURL: root.appendingPathComponent("checkpoints", isDirectory: true))
        let projectID = UUID()
        let baseDate = Date(timeIntervalSince1970: 1_750_300_000)

        let pagedThreadID = UUID()
        let pagedTurns: [AgentTurnRecord] = (0..<15).map { idx in
            let start = baseDate.addingTimeInterval(TimeInterval(idx * 30))
            return AgentTurnRecord(
                id: UUID(),
                userMessage: "Question \(idx)",
                assistantMarkdown: "Answer \(idx)",
                status: .completed,
                startedAt: start,
                finishedAt: start.addingTimeInterval(5)
            )
        }
        try await store.save(AgentThreadRecord(
            id: pagedThreadID,
            title: "Paged Thread",
            projectID: projectID,
            repoRootPath: "/tmp/dif-bounded-ws",
            turns: pagedTurns,
            createdAt: baseDate,
            updatedAt: baseDate.addingTimeInterval(600)
        ))

        let workThreadID = UUID()
        var workItems: [AgentTurnItem] = (0..<160).map { idx in
            AgentTurnItem(
                createdAt: baseDate.addingTimeInterval(TimeInterval(1000 + idx)),
                kind: .toolCall(
                    id: "w-\(idx)",
                    title: "Step \(idx)",
                    kind: "bash",
                    input: "echo \(idx)",
                    output: "ok-\(idx)",
                    status: .outputAvailable,
                    segmentKey: nil,
                    durationMs: nil
                )
            )
        }
        workItems.append(AgentTurnItem(createdAt: baseDate.addingTimeInterval(1200), kind: .markdown(text: "Done")))
        try await store.save(AgentThreadRecord(
            id: workThreadID,
            title: "Work Thread",
            projectID: projectID,
            repoRootPath: "/tmp/dif-bounded-ws",
            turns: [AgentTurnRecord(
                id: UUID(),
                userMessage: "Run many",
                items: workItems,
                assistantMarkdown: "Done",
                status: .completed,
                startedAt: baseDate.addingTimeInterval(1000),
                finishedAt: baseDate.addingTimeInterval(1205)
            )],
            createdAt: baseDate.addingTimeInterval(1000),
            updatedAt: baseDate.addingTimeInterval(1205)
        ))

        let engine = OrchestrationEngine(threadStore: store, checkpointService: checkpoints)
        let router = EffectRPCRouter(
            authService: ConnectAuthService(environmentID: "env-bounded", persistToDisk: false),
            bridge: ConnectServiceBridge(orchestration: engine)
        )
        let principal = ConnectAuthenticatedPrincipal(
            sessionId: "sess-bounded",
            subject: "iphone-bounded",
            method: .dpopAccessToken,
            scopes: Set(ConnectAuthConstants.standardClientScopes),
            proofKeyThumbprint: "tp-bounded",
            expiresAt: Date().addingTimeInterval(3600)
        )
        let headers = ["x-t3-orchestration-protocol": "2"]

        // 1. Bounded snapshot pagination + compactTurnItems + dedupeBodies
        let boundedResp = try await router.handleThreadBoundedSnapshot(
            threadIDRaw: pagedThreadID.uuidString.lowercased(),
            queryItems: ["compactTurnItems": "1", "dedupeBodies": "1"],
            headers: headers,
            principal: principal
        )
        XCTAssertEqual(boundedResp.status, 200)
        let boundedJSON = try JSONDecoder().decode(JSONValue.self, from: boundedResp.body)
        XCTAssertEqual(boundedJSON["hasMoreHistory"]?.boolValue, true)
        let cursor = try XCTUnwrap(boundedJSON["historyCursor"]?.stringValue)
        let proj = boundedJSON["projection"]?.objectValue ?? [:]
        XCTAssertEqual(proj["turnItems"]?.arrayValue?.isEmpty, true)
        XCTAssertEqual(proj["turnItemsOmitLocalVisible"]?.boolValue, true)
        let visible = proj["visibleTurnItems"]?.arrayValue ?? []
        XCTAssertEqual(visible.count, 20)
        XCTAssertEqual(visible.first?["item"]?["textOmitted"]?.boolValue, true)
        XCTAssertEqual(visible.first?["item"]?["text"]?.stringValue, "")
        XCTAssertFalse(proj["messages"]?.arrayValue?.first?["text"]?.stringValue?.isEmpty ?? true)

        // 2. /history cursor backward pagination + invalid cursor 400
        let historyResp = try await router.handleThreadHistory(
            threadIDRaw: pagedThreadID.uuidString.lowercased(),
            queryItems: ["cursor": cursor],
            headers: headers,
            principal: principal
        )
        XCTAssertEqual(historyResp.status, 200)
        let historyJSON = try JSONDecoder().decode(JSONValue.self, from: historyResp.body)
        XCTAssertEqual(historyJSON["hasMoreHistory"]?.boolValue, false)
        let historyItems = historyJSON["items"]?.arrayValue ?? []
        XCTAssertEqual(historyItems.count, 10)
        XCTAssertNil(historyItems.first?["item"]?["textOmitted"])
        XCTAssertFalse(historyItems.first?["item"]?["text"]?.stringValue?.isEmpty ?? true)

        let invalidResp = try await router.handleThreadHistory(
            threadIDRaw: pagedThreadID.uuidString.lowercased(),
            queryItems: ["cursor": "bad-cursor"],
            headers: headers,
            principal: principal
        )
        XCTAssertEqual(invalidResp.status, 400)

        // 3. deferWork=1 folding + view=work expansion
        let workBoundedResp = try await router.handleThreadBoundedSnapshot(
            threadIDRaw: workThreadID.uuidString.lowercased(),
            queryItems: ["deferWork": "1"],
            headers: headers,
            principal: principal
        )
        let workBoundedJSON = try JSONDecoder().decode(JSONValue.self, from: workBoundedResp.body)
        let workVisible = workBoundedJSON["projection"]?["visibleTurnItems"]?.arrayValue ?? []
        XCTAssertEqual(workVisible.count, 3)
        XCTAssertEqual(workVisible[1]["item"]?["deferredWork"]?["itemCount"]?.intValue, 160)
        let workCursor = try XCTUnwrap(workVisible[1]["item"]?["deferredWork"]?["cursor"]?.stringValue)
        let throughEntryID = try XCTUnwrap(workVisible[1]["sourceItemId"]?.stringValue)

        let workExpandResp = try await router.handleThreadHistory(
            threadIDRaw: workThreadID.uuidString.lowercased(),
            queryItems: ["cursor": workCursor, "view": "work", "throughEntryId": throughEntryID],
            headers: headers,
            principal: principal
        )
        XCTAssertEqual(workExpandResp.status, 200)
        let workExpandJSON = try JSONDecoder().decode(JSONValue.self, from: workExpandResp.body)
        XCTAssertEqual(workExpandJSON["items"]?.arrayValue?.count, 75)
        XCTAssertEqual(workExpandJSON["hasMoreHistory"]?.boolValue, true)

        // 4. 404 EnvironmentResourceNotFoundError with _tag and traceId
        let notFoundResp = try await router.handleThreadBoundedSnapshot(
            threadIDRaw: UUID().uuidString.lowercased(),
            queryItems: [:],
            headers: headers,
            principal: principal
        )
        XCTAssertEqual(notFoundResp.status, 404)
        let notFoundJSON = try JSONDecoder().decode(JSONValue.self, from: notFoundResp.body)
        XCTAssertEqual(notFoundJSON["_tag"]?.stringValue, "EnvironmentResourceNotFoundError")
        XCTAssertFalse(notFoundJSON["traceId"]?.stringValue?.isEmpty ?? true)
        await router.stopBackgroundWatchers()
    }

    func testServerConfigPaginationCapabilityNonBlockingCatalogAndUTF8MultiByteSplit() async throws {
        let router = EffectRPCRouter(
            authService: ConnectAuthService(environmentID: "env-cfg-cap", persistToDisk: false),
            bridge: ConnectServiceBridge(
                listProviders: {
                    [ProviderHealthStatus(provider: .codex, instanceID: "codex-main", isInstalled: true, isAuthenticated: true, transportKind: .cliStreamJson)]
                },
                listProviderModels: { _, _ in
                    try? await Task.sleep(nanoseconds: 5_000_000_000)
                    return []
                }
            )
        )
        let principal = ConnectAuthenticatedPrincipal(
            sessionId: "sess-cfg-cap",
            subject: "iphone-cfg",
            method: .dpopAccessToken,
            scopes: Set(ConnectAuthConstants.standardClientScopes),
            proofKeyThumbprint: "tp-cfg",
            expiresAt: Date().addingTimeInterval(3600)
        )

        let collector = ConnectRPCTestCollector()
        let start = Date()
        await router.handleRPCMessage(
            .request(
                id: .int(1),
                tag: "subscribeServerConfig",
                payload: .object([
                    "workspaceSnapshotsOnDemand": .bool(true),
                    "providerCatalogsOnDemand": .bool(true),
                ]),
                headers: []
            ),
            principal: principal,
            send: { msg in await collector.append(msg) },
            registerStreamTask: { id, task in await collector.register(id: id, task: task) },
            cancelStreamTask: { id in await collector.cancel(id: id) }
        )
        try await Task.sleep(nanoseconds: 100_000_000)
        XCTAssertLessThan(Date().timeIntervalSince(start), 2.0)

        let chunks = await collector.snapshotMessages().flatMap { msg -> [JSONValue] in
            guard case let .chunk(_, values) = msg else { return [] }
            return values
        }
        let cfg = chunks.first { $0["type"]?.stringValue == "snapshot" }?["config"]
        XCTAssertEqual(cfg?["threadSnapshotPagination"]?.boolValue, true)
        XCTAssertNil(cfg?["settings"]?["skillPresets"])

        // WebSocketFrameCodec.splitSocketFrame tight UTF-8 multi-byte boundary test
        let emojiCJK = String(repeating: "文🧪", count: 40) // 7 bytes per pair (3 + 4)
        for maxBytes in [8, 10, 11] {
            let parts = WebSocketFrameCodec.splitSocketFrame(emojiCJK, maxPartBytes: maxBytes)
            XCTAssertGreaterThan(parts.count, 1)
            for part in parts {
                XCTAssertLessThanOrEqual(part.utf8.count, maxBytes)
                XCTAssertNotNil(String(data: Data(part.utf8), encoding: .utf8))
            }
            let reassembled = parts.enumerated().map { idx, part -> String in
                idx < parts.count - 1 ? String(part.dropFirst()) : part
            }.joined()
            XCTAssertEqual(reassembled, emojiCJK)
        }
        await router.stopBackgroundWatchers()
    }

    func testProviderQuotaUsageLimitsMappingAndFiltering() {
        let fetchedAt = Date(timeIntervalSince1970: 1_796_000_000)
        let sessionReset = Date(timeIntervalSince1970: 1_796_018_000)
        let weeklyReset = Date(timeIntervalSince1970: 1_796_500_000)

        // 1. Codex mapping -> primary/secondary/individual + ISO checkedAt/resetsAt
        let codexSnap = ProviderQuotaSnapshot(
            instanceID: "codex-default",
            provider: .codex,
            items: [
                ProviderQuotaItem(
                    id: "session",
                    title: "5h Session Limit",
                    shortLabel: "5h",
                    brandIcon: nil,
                    remainingPercent: 85,
                    usedPercent: 15,
                    valueText: nil,
                    resetAt: sessionReset,
                    detail: nil
                ),
                ProviderQuotaItem(
                    id: "weekly",
                    title: "Weekly Limit",
                    shortLabel: "7d",
                    brandIcon: nil,
                    remainingPercent: 60,
                    usedPercent: 40,
                    valueText: nil,
                    resetAt: weeklyReset,
                    detail: nil
                ),
                ProviderQuotaItem(
                    id: "individual",
                    title: "Monthly Credit Limit",
                    shortLabel: "Credit",
                    brandIcon: nil,
                    remainingPercent: 77,
                    usedPercent: 23,
                    valueText: nil,
                    resetAt: nil,
                    detail: nil
                ),
            ],
            fetchedAt: fetchedAt
        )
        let codexLimits = EffectRPCRouter.wireServerProviderUsageLimitsJSON(codexSnap)
        XCTAssertEqual(codexLimits?["checkedAt"]?.stringValue, ConnectAuthService.isoString(fetchedAt))
        let codexWindows = codexLimits?["windows"]?.arrayValue ?? []
        XCTAssertEqual(codexWindows.count, 3)
        XCTAssertEqual(codexWindows[0]["id"]?.stringValue, "primary")
        XCTAssertEqual(codexWindows[0]["kind"]?.stringValue, "session")
        XCTAssertEqual(codexWindows[0]["usedPercent"]?.doubleValue, 15)
        XCTAssertEqual(codexWindows[0]["windowDurationMins"]?.intValue, 300)
        XCTAssertEqual(codexWindows[0]["resetsAt"]?.stringValue, ConnectAuthService.isoString(sessionReset))
        XCTAssertEqual(codexWindows[1]["id"]?.stringValue, "secondary")
        XCTAssertEqual(codexWindows[1]["kind"]?.stringValue, "weekly")
        XCTAssertEqual(codexWindows[1]["windowDurationMins"]?.intValue, 10_080)
        XCTAssertEqual(codexWindows[2]["id"]?.stringValue, "individual")
        XCTAssertEqual(codexWindows[2]["kind"]?.stringValue, "monthly")
        XCTAssertNil(codexWindows[2]["windowDurationMins"])

        // 2. Antigravity mapping honors hiddenQuotaItemIDs
        let agySnap = ProviderQuotaSnapshot(
            instanceID: "agy-default",
            provider: .agy,
            items: [
                ProviderQuotaItem(id: "gemini-5h", title: "Gemini 5h Limit", shortLabel: "5h", brandIcon: .gemini, remainingPercent: 95, usedPercent: 5, valueText: nil, resetAt: sessionReset, detail: nil),
                ProviderQuotaItem(id: "gemini-weekly", title: "Gemini Weekly Limit", shortLabel: "7d", brandIcon: .gemini, remainingPercent: 62, usedPercent: 38, valueText: nil, resetAt: nil, detail: nil),
                ProviderQuotaItem(id: "3p-5h", title: "Claude 5h Limit", shortLabel: "5h", brandIcon: .claude, remainingPercent: 80, usedPercent: 20, valueText: nil, resetAt: nil, detail: nil),
            ],
            fetchedAt: fetchedAt
        )
        let agyConfig = ProviderInstanceConfig(
            id: "agy-default",
            kind: .agy,
            label: "Antigravity",
            hiddenQuotaItemIDs: ["gemini-weekly"]
        )
        let agyLimits = EffectRPCRouter.wireServerProviderUsageLimitsJSON(agySnap, config: agyConfig)
        let agyWindows = agyLimits?["windows"]?.arrayValue ?? []
        XCTAssertEqual(agyWindows.map { $0["id"]?.stringValue }, ["gemini-5h", "3p-5h"])
        XCTAssertEqual(agyWindows.map { $0["kind"]?.stringValue }, ["session", "session"])
        XCTAssertEqual(agyWindows.map { $0["windowDurationMins"]?.intValue }, [300, 300])

        // 3. Empty snapshot without error omits usageLimits; empty snapshot with error emits probeFailed
        let emptySnap = ProviderQuotaSnapshot(instanceID: "pi-default", provider: .pi, items: [], fetchedAt: fetchedAt)
        XCTAssertNil(EffectRPCRouter.wireServerProviderUsageLimitsJSON(emptySnap))

        let failedSnap = ProviderQuotaSnapshot(
            instanceID: "agy-default",
            provider: .agy,
            items: [],
            fetchedAt: fetchedAt,
            errorMessage: "agy timed out"
        )
        let failedLimits = EffectRPCRouter.wireServerProviderUsageLimitsJSON(failedSnap)
        XCTAssertEqual(failedLimits?["windows"]?.arrayValue?.count, 0)
        XCTAssertEqual(failedLimits?["unavailable"]?["reason"]?.stringValue, "probeFailed")
        XCTAssertEqual(failedLimits?["unavailable"]?["message"]?.stringValue, "agy timed out")

        // 4. Retained windows with transient error still emit windows without unavailable
        let retainedSnap = ProviderQuotaSnapshot(
            instanceID: "claude-default",
            provider: .claude,
            items: [
                ProviderQuotaItem(id: "five_hour", title: "5h Session Limit", shortLabel: "5h", brandIcon: .claude, remainingPercent: 72, usedPercent: nil, valueText: nil, resetAt: sessionReset, detail: nil),
            ],
            fetchedAt: fetchedAt,
            errorMessage: "transient failure"
        )
        let retainedLimits = EffectRPCRouter.wireServerProviderUsageLimitsJSON(retainedSnap)
        XCTAssertNil(retainedLimits?["unavailable"])
        XCTAssertEqual(retainedLimits?["windows"]?.arrayValue?.first?["usedPercent"]?.doubleValue, 28)

        // 5. ValueText-only item without percentage is ignored rather than fabricating 0%/100%
        let valueOnlySnap = ProviderQuotaSnapshot(
            instanceID: "custom-1",
            provider: .codex,
            items: [
                ProviderQuotaItem(id: "balance", title: "Balance", shortLabel: "USD", brandIcon: nil, remainingPercent: nil, usedPercent: nil, valueText: "$18.40", resetAt: nil, detail: nil),
            ],
            fetchedAt: fetchedAt
        )
        XCTAssertNil(EffectRPCRouter.wireServerProviderUsageLimitsJSON(valueOnlySnap))
    }

    @MainActor
    func testSubscribeServerConfigSyncsExistingQuotasAndPushesDeltaUpdates() async throws {
        actor QuotaTestState {
            var quotas: [String: ProviderQuotaSnapshot]
            init(quotas: [String: ProviderQuotaSnapshot]) {
                self.quotas = quotas
            }
            func setQuotas(_ next: [String: ProviderQuotaSnapshot]) {
                quotas = next
            }
            func currentQuotas() -> [String: ProviderQuotaSnapshot] {
                quotas
            }
        }

        let t0 = Date(timeIntervalSince1970: 1_796_000_000)
        let t1 = Date(timeIntervalSince1970: 1_796_000_300)
        let reset0 = Date(timeIntervalSince1970: 1_796_018_000)
        let reset1 = Date(timeIntervalSince1970: 1_796_500_000)

        let initialCodex = ProviderQuotaSnapshot(
            instanceID: "codex-default",
            provider: .codex,
            items: [
                ProviderQuotaItem(id: "session", title: "5h Session Limit", shortLabel: "5h", brandIcon: nil, remainingPercent: 80, usedPercent: 20, valueText: nil, resetAt: reset0, detail: nil),
            ],
            fetchedAt: t0
        )
        let state = QuotaTestState(quotas: ["codex-default": initialCodex])
        let fixedCheckedAt = Date(timeIntervalSince1970: 1_796_000_000)

        let router = EffectRPCRouter(
            authService: ConnectAuthService(environmentID: "env-quota-sync", persistToDisk: false),
            bridge: ConnectServiceBridge(
                listProviders: {
                    [
                        ProviderHealthStatus(provider: .codex, instanceID: "codex-default", isInstalled: true, isAuthenticated: true, transportKind: .jsonRpcStdio, checkedAt: fixedCheckedAt),
                        ProviderHealthStatus(provider: .claude, instanceID: "claude-default", isInstalled: true, isAuthenticated: true, transportKind: .cliStreamJson, checkedAt: fixedCheckedAt),
                        ProviderHealthStatus(provider: .opencode, instanceID: "opencode-default", isInstalled: true, isAuthenticated: true, transportKind: .cliStreamJson, checkedAt: fixedCheckedAt),
                    ]
                },
                listProviderQuotas: {
                    await state.currentQuotas()
                },
                listProviderConfigs: {
                    [
                        ProviderInstanceConfig(id: "codex-default", kind: .codex, label: "Codex"),
                        ProviderInstanceConfig(id: "claude-default", kind: .claude, label: "Claude Code"),
                        ProviderInstanceConfig(id: "opencode-default", kind: .opencode, label: "OpenCode"),
                    ]
                },
                listProviderModels: { status in
                    [ProviderModelDescriptor(id: "\(status.provider.rawValue)-model", name: "\(status.provider.displayName) Model", provider: status.provider)]
                }
            )
        )

        let principal = ConnectAuthenticatedPrincipal(
            sessionId: "sess-quota",
            subject: "iphone-quota",
            method: .dpopAccessToken,
            scopes: Set(ConnectAuthConstants.standardClientScopes),
            proofKeyThumbprint: "tp-quota",
            expiresAt: Date().addingTimeInterval(3600)
        )

        // 1. Unary server.getConfig exposes existing Codex quota and leaves unrequested Claude/OpenCode empty
        let getConfigExit = try await invokeUnaryRPC(
            router,
            id: 400,
            tag: "server.getConfig",
            payload: .object([:]),
            principal: principal
        )
        guard case let .success(getConfigVal) = getConfigExit else {
            return XCTFail("Expected success from server.getConfig")
        }
        let getConfigProviders = try XCTUnwrap(getConfigVal["providers"]?.arrayValue)
        XCTAssertEqual(getConfigProviders.count, 3)
        XCTAssertEqual(getConfigProviders[0]["usageLimits"]?["windows"]?.arrayValue?.first?["usedPercent"]?.doubleValue, 20)
        XCTAssertNil(getConfigProviders[1]["usageLimits"])
        XCTAssertNil(getConfigProviders[2]["usageLimits"])

        // 2. subscribeServerConfig sends initial snapshot with existing quotas + usageLimitsCommand
        let collector = ConnectRPCTestCollector()
        let subID: EffectRPCRequestID = .int(401)
        await router.handleRPCMessage(
            .request(
                id: subID,
                tag: "subscribeServerConfig",
                payload: .object([
                    "usageLimitSources": .bool(true),
                    "usageLimitsCommand": .bool(true),
                    "providerCatalogsOnDemand": .bool(true),
                    "providerCatalogDigests": .bool(true),
                    "providerStatusDeltas": .bool(true),
                ]),
                headers: []
            ),
            principal: principal,
            send: { msg in await collector.append(msg) },
            registerStreamTask: { id, task in await collector.register(id: id, task: task) },
            cancelStreamTask: { id in await collector.cancel(id: id) }
        )

        for _ in 0..<50 {
            if await collector.count() >= 1 { break }
            try await Task.sleep(nanoseconds: 10_000_000)
        }
        let initialMsgs = await collector.snapshotMessages()
        guard case let .chunk(_, initialValues) = initialMsgs.first,
              let snapshotEvent = initialValues.first,
              snapshotEvent["type"]?.stringValue == "snapshot" else {
            return XCTFail("Expected initial snapshot chunk, got \(initialMsgs)")
        }
        let snapProviders = try XCTUnwrap(snapshotEvent["config"]?["providers"]?.arrayValue)
        XCTAssertEqual(snapProviders[0]["usageLimits"]?["checkedAt"]?.stringValue, ConnectAuthService.isoString(t0))
        XCTAssertEqual(snapProviders[0]["slashCommands"]?.arrayValue?.map { $0["name"]?.stringValue }, ["usage-limits"])
        XCTAssertNil(snapProviders[1]["usageLimits"])
        XCTAssertEqual(snapProviders[1]["slashCommands"]?.arrayValue?.isEmpty, true)
        XCTAssertNil(snapProviders[2]["usageLimits"])

        // 3. Updating desktop quotas and triggering notifyProviderConfigChanged pushes providerStatusDeltas
        let updatedCodex = ProviderQuotaSnapshot(
            instanceID: "codex-default",
            provider: .codex,
            items: [
                ProviderQuotaItem(id: "session", title: "5h Session Limit", shortLabel: "5h", brandIcon: nil, remainingPercent: 65, usedPercent: 35, valueText: nil, resetAt: reset0, detail: nil),
            ],
            fetchedAt: t1
        )
        let newClaude = ProviderQuotaSnapshot(
            instanceID: "claude-default",
            provider: .claude,
            items: [
                ProviderQuotaItem(id: "seven_day", title: "Weekly Limit", shortLabel: "7d", brandIcon: .claude, remainingPercent: 45, usedPercent: 55, valueText: nil, resetAt: reset1, detail: nil),
            ],
            fetchedAt: t1
        )
        await state.setQuotas([
            "codex-default": updatedCodex,
            "claude-default": newClaude,
        ])
        await router.notifyProviderConfigChanged()

        for _ in 0..<50 {
            if await collector.count() >= 2 { break }
            try await Task.sleep(nanoseconds: 10_000_000)
        }
        let allMsgs = await collector.snapshotMessages()
        XCTAssertGreaterThanOrEqual(allMsgs.count, 2)
        guard case let .chunk(_, deltaValues) = allMsgs[1],
              let deltaEvent = deltaValues.first else {
            return XCTFail("Expected providerStatusDeltas chunk, got \(allMsgs)")
        }
        XCTAssertEqual(deltaEvent["type"]?.stringValue, "providerStatusDeltas")
        let deltaProviders = try XCTUnwrap(deltaEvent["payload"]?["providers"]?.arrayValue)
        XCTAssertEqual(deltaProviders.count, 3)

        // Unchanged models/skills are omitted from deltas; updated usageLimits are present
        XCTAssertNil(deltaProviders[0]["models"])
        XCTAssertNil(deltaProviders[0]["skills"])
        XCTAssertNil(deltaProviders[0]["slashCommands"])
        XCTAssertEqual(deltaProviders[0]["usageLimits"]?["checkedAt"]?.stringValue, ConnectAuthService.isoString(t1))
        XCTAssertEqual(deltaProviders[0]["usageLimits"]?["windows"]?.arrayValue?.first?["usedPercent"]?.doubleValue, 35)

        // Newly fetched Claude quota appears with usage-limits command, while untouched OpenCode remains nil
        XCTAssertEqual(deltaProviders[1]["usageLimits"]?["windows"]?.arrayValue?.first?["id"]?.stringValue, "seven_day")
        XCTAssertEqual(deltaProviders[1]["usageLimits"]?["windows"]?.arrayValue?.first?["usedPercent"]?.doubleValue, 55)
        XCTAssertEqual(deltaProviders[1]["usageLimits"]?["windows"]?.arrayValue?.first?["resetsAt"]?.stringValue, ConnectAuthService.isoString(reset1))
        XCTAssertEqual(deltaProviders[1]["slashCommands"]?.arrayValue?.map { $0["name"]?.stringValue }, ["usage-limits"])
        XCTAssertNil(deltaProviders[2]["usageLimits"])

        // 4. AgentWorkspaceViewModel.quotaByInstanceID fires onQuotaByInstanceIDChanged only on actual change
        let vm = AgentWorkspaceViewModel()
        var changeCount = 0
        vm.onQuotaByInstanceIDChanged = { changeCount += 1 }
        vm.quotaByInstanceID["codex-default"] = initialCodex
        XCTAssertEqual(changeCount, 1)
        vm.quotaByInstanceID["codex-default"] = initialCodex
        XCTAssertEqual(changeCount, 1)
        vm.quotaByInstanceID["codex-default"] = updatedCodex
        XCTAssertEqual(changeCount, 2)

        // 5. server.refreshProviders with omitProviders returns empty array without clearing/fabricating quotas
        let refreshExit = try await invokeUnaryRPC(
            router,
            id: 402,
            tag: "server.refreshProviders",
            payload: .object([
                "omitProviders": .bool(true),
                "usageLimitsCommand": .bool(true),
            ]),
            principal: principal
        )
        guard case let .success(refreshVal) = refreshExit else {
            return XCTFail("Expected success from server.refreshProviders")
        }
        XCTAssertEqual(refreshVal["providers"]?.arrayValue?.isEmpty, true)
        await router.stopBackgroundWatchers()
    }

    func testThreadSnapshotProjectsDesktopCitationsAndSideThreadContextForMobile() async throws {
        let storeRoot = FileManager.default.temporaryDirectory
            .appendingPathComponent("dif-citation-wire-\(UUID().uuidString)", isDirectory: true)
        defer { try? FileManager.default.removeItem(at: storeRoot) }

        let auth = ConnectAuthService(environmentID: "env-citation-test", persistToDisk: false)
        let envID = auth.environmentID
        let threadID = UUID()
        let firstTurnID = UUID()
        let sideThreadID = UUID()

        let assistantText = "Prefix context before target snippet: let value = a + b; trailing suffix after snippet."
        let firstTurn = AgentTurnRecord(
            id: firstTurnID,
            userMessage: "Explain calculation",
            items: [AgentTurnItem(id: UUID(), kind: .markdown(text: assistantText))],
            assistantMarkdown: assistantText,
            status: .completed
        )

        let desktopCitation = AssistantCitation(
            version: 1,
            environmentID: "local",
            threadID: threadID,
            turnID: firstTurnID,
            messageID: "turn-\(firstTurnID.uuidString)",
            text: "let value = a + b;",
            prefix: String(repeating: "x", count: 44),
            suffix: String(repeating: "y", count: 44),
            comment: "Check overflow here",
            sourceOrigin: .chat
        )
        let sideLink = AssistantCitationCodec.encodeThreadReferenceLink(threadID: sideThreadID, title: "Side Mutex Check")
        let secondTurnUserText = "Review \(desktopCitation.encodeMarkdownLink()) and \(sideLink)"
        let secondTurn = AgentTurnRecord(
            id: UUID(),
            userMessage: secondTurnUserText,
            status: .running
        )

        let steerCitation = AssistantCitation(
            version: 1,
            environmentID: "local",
            threadID: threadID,
            turnID: firstTurnID,
            messageID: "turn-\(firstTurnID.uuidString)",
            text: "a + b",
            comment: "Steer note",
            sourceOrigin: .chat
        )
        let queuedCitation = AssistantCitation(
            version: 1,
            environmentID: "local",
            threadID: threadID,
            turnID: firstTurnID,
            messageID: "turn-\(firstTurnID.uuidString)",
            text: "let value",
            sourceOrigin: .chat
        )

        var seededSecondTurn = secondTurn
        seededSecondTurn.items = [
            AgentTurnItem(
                id: UUID(),
                kind: .userSteerMessage(
                    text: "Steer \(steerCitation.encodeMarkdownLink())",
                    fullPrompt: nil,
                    attachments: [],
                    timestamp: Date()
                )
            )
        ]

        let threadStore = ThreadStore(directoryURL: storeRoot.appendingPathComponent("threads", isDirectory: true))
        let checkpoints = CheckpointService(storageRootURL: storeRoot.appendingPathComponent("checkpoints", isDirectory: true))
        let engine = OrchestrationEngine(
            threadStore: threadStore,
            checkpointService: checkpoints,
            driverLookup: { _ in nil }
        )
        let record = AgentThreadRecord(
            id: threadID,
            title: "Citation Projection Test",
            origin: .chat,
            turns: [firstTurn, seededSecondTurn],
            queuedMessages: [
                QueuedThreadMessage(text: "Queued \(queuedCitation.encodeMarkdownLink())")
            ]
        )
        try await threadStore.save(record)

        let router = EffectRPCRouter(authService: auth, bridge: ConnectServiceBridge(orchestration: engine))
        let collector = ConnectRPCTestCollector()
        let principal = ConnectAuthenticatedPrincipal(
            sessionId: "s-cit",
            subject: "ios-test",
            method: .dpopAccessToken,
            scopes: ["orchestration:read", "orchestration:operate"],
            proofKeyThumbprint: "tp-cit",
            expiresAt: Date().addingTimeInterval(3600)
        )

        await router.handleRPCMessage(
            .request(
                id: .int(1),
                tag: "orchestration.getThreadProjection",
                payload: .object(["threadId": .string(threadID.uuidString.lowercased())]),
                headers: [[EffectRPCRouter.orchestrationProtocolHeader, "\(EffectRPCRouter.orchestrationProtocolVersion)"]]
            ),
            principal: principal,
            send: { msg in await collector.append(msg) },
            registerStreamTask: { _, _ in },
            cancelStreamTask: { _ in }
        )

        let msgs = await collector.snapshotMessages()
        guard case let .exit(_, .success(result))? = msgs.first,
              let wireMessages = result["messages"]?.arrayValue else {
            return XCTFail("Expected orchestration.getThreadProjection messages")
        }

        // Turn 2 user message (index 2: turn1 user, turn1 asst, turn2 user)
        let turn2UserMsg = try XCTUnwrap(wireMessages.first(where: { $0["id"]?.stringValue == "msg-user-\(seededSecondTurn.id.uuidString.lowercased())" }))
        let turn2Text = try XCTUnwrap(turn2UserMsg["text"]?.stringValue)
        XCTAssertTrue(turn2Text.contains("t3-citation://v1/\(envID)/\(threadID.uuidString.lowercased())/msg-asst-\(firstTurnID.uuidString.lowercased())?"))
        XCTAssertFalse(turn2Text.contains("turnId="))
        XCTAssertFalse(turn2Text.contains("origin="))
        XCTAssertTrue(turn2Text.contains("start="))
        XCTAssertTrue(turn2Text.contains("end="))
        XCTAssertTrue(turn2Text.contains("prefix="))
        XCTAssertTrue(turn2Text.contains("suffix="))
        XCTAssertTrue(turn2Text.contains("comment=Check%20overflow%20here"))

        let parsedCitations = AssistantCitationCodec.parseSegments(from: turn2Text).compactMap { seg -> AssistantCitation? in
            if case .citation(let c) = seg { return c }
            return nil
        }
        XCTAssertEqual(parsedCitations.count, 1)
        XCTAssertEqual(parsedCitations.first?.text, "let value = a + b;")
        XCTAssertEqual(parsedCitations.first?.comment, "Check overflow here")
        XCTAssertEqual(parsedCitations.first?.prefix?.count, 32)
        XCTAssertEqual(parsedCitations.first?.suffix?.count, 32)

        // Thread context record synthesized for side-chat reference
        let contextRecords = turn2UserMsg["context"]?["records"]?.arrayValue ?? []
        XCTAssertEqual(contextRecords.count, 1)
        XCTAssertEqual(contextRecords.first?["kind"]?.stringValue, "thread")
        XCTAssertEqual(contextRecords.first?["contextId"]?.stringValue, "thread_\(sideThreadID.uuidString)")
        XCTAssertEqual(contextRecords.first?["environmentId"]?.stringValue, envID)
        XCTAssertEqual(contextRecords.first?["threadId"]?.stringValue, sideThreadID.uuidString.lowercased())

        // Steer and queued messages also project canonical citation URLs
        let steerWireMsg = try XCTUnwrap(wireMessages.first(where: { $0["id"]?.stringValue?.hasPrefix("msg-steer-") == true }))
        XCTAssertTrue(steerWireMsg["text"]?.stringValue?.contains("comment=Steer%20note") == true)
        XCTAssertFalse(steerWireMsg["text"]?.stringValue?.contains("turnId=") == true)

        let queuedWireMsg = try XCTUnwrap(wireMessages.first(where: { $0["id"]?.stringValue?.hasPrefix("msg-queued-") == true }))
        XCTAssertTrue(queuedWireMsg["text"]?.stringValue?.contains("prefix=&suffix=") == true)
        XCTAssertFalse(queuedWireMsg["text"]?.stringValue?.contains("turnId=") == true)

        // Persisted desktop record remains untouched
        let stored = await threadStore.thread(id: threadID)
        XCTAssertEqual(stored?.turns[1].userMessage, secondTurnUserText)
        XCTAssertNil(stored?.turns[1].composerContext)

        await router.stopBackgroundWatchers()
    }
}

private final class RelayMockURLProtocol: URLProtocol, @unchecked Sendable {
    enum Outcome: Sendable {
        case status(Int)
        case failure(Error)
    }

    private static let lock = NSLock()
    private static var _recordedStates: [JSONValue] = []
    private static var _outcomes: [Outcome] = []

    static var recordedStates: [JSONValue] {
        lock.lock()
        defer { lock.unlock() }
        return _recordedStates
    }

    static func reset(statusQueue: [Int] = []) {
        reset(outcomes: statusQueue.map { .status($0) })
    }

    static func reset(outcomes: [Outcome]) {
        lock.lock()
        _recordedStates.removeAll()
        _outcomes = outcomes
        lock.unlock()
    }

    override class func canInit(with request: URLRequest) -> Bool { true }
    override class func canonicalRequest(for request: URLRequest) -> URLRequest { request }

    override func startLoading() {
        var bodyData = request.httpBody
        if bodyData == nil, let stream = request.httpBodyStream {
            stream.open()
            var data = Data()
            var buffer = [UInt8](repeating: 0, count: 4096)
            while stream.hasBytesAvailable {
                let read = stream.read(&buffer, maxLength: buffer.count)
                if read > 0 { data.append(buffer, count: read) } else { break }
            }
            stream.close()
            bodyData = data
        }
        Self.lock.lock()
        if let bodyData, let decoded = try? JSONDecoder().decode(JSONValue.self, from: bodyData) {
            Self._recordedStates.append(decoded)
        }
        let outcome: Outcome = Self._outcomes.isEmpty ? .status(200) : Self._outcomes.removeFirst()
        Self.lock.unlock()
        switch outcome {
        case .status(let statusCode):
            let response = HTTPURLResponse(url: request.url!, statusCode: statusCode, httpVersion: nil, headerFields: nil)!
            client?.urlProtocol(self, didReceive: response, cacheStoragePolicy: .notAllowed)
            client?.urlProtocol(self, didLoad: Data("{\"ok\":\(statusCode < 300)}".utf8))
            client?.urlProtocolDidFinishLoading(self)
        case .failure(let error):
            client?.urlProtocol(self, didFailWithError: error)
        }
    }

    override func stopLoading() {}
}

private final class LockedRelayConfigBox: @unchecked Sendable {
    private let lock = NSLock()
    private var config: RelayConfiguration?

    func set(_ value: RelayConfiguration) {
        lock.lock()
        config = value
        lock.unlock()
    }

    func get() -> RelayConfiguration? {
        lock.lock()
        defer { lock.unlock() }
        return config
    }
}

private struct LocalStreamingMockDriver: T3ProviderDriver {
    let kind: T3ProviderKind
    let transportKind: ProviderTransportKind = .jsonRpcStdio
    let session: LocalStreamingMockSession

    func probeHealth(config: ProviderInstanceConfig) async -> ProviderHealthStatus {
        ProviderHealthStatus(provider: kind, isInstalled: true, isAuthenticated: true, transportKind: transportKind)
    }

    func listModels(config: ProviderInstanceConfig, cwd: URL?) async throws -> [ProviderModelDescriptor] {
        [ProviderModelDescriptor(id: "mock", name: "Mock", provider: kind, isDefault: true)]
    }

    func startSession(
        config: ProviderInstanceConfig,
        cwd: URL,
        resumeSessionID: String?,
        runtimeMode: RuntimeMode,
        modelSelection: ModelSelection?
    ) async throws -> any T3ProviderSession {
        session
    }
}

private final class LocalStreamingMockSession: T3ProviderSession, @unchecked Sendable {
    let sessionID: String = "local-stream-session"
    let provider: T3ProviderKind = .codex

    private let lock = NSLock()
    private var deltaHandler: (@Sendable (ProviderStreamDelta) -> Void)?
    private var finishContinuation: CheckedContinuation<Void, Error>?
    private var startedContinuation: CheckedContinuation<Void, Never>?
    private var hasStarted = false
    private var isFinished = false
    private var steeredPrompts: [String] = []

    func steeredPromptsSnapshot() -> [String] {
        lock.withLock { steeredPrompts }
    }

    func waitUntilStarted() async {
        let alreadyStarted = lock.withLock { hasStarted }
        if alreadyStarted { return }
        await withCheckedContinuation { cont in
            lock.withLock {
                if hasStarted {
                    cont.resume()
                } else {
                    startedContinuation = cont
                }
            }
        }
    }

    func emit(_ delta: ProviderStreamDelta) {
        let handler = lock.withLock { deltaHandler }
        handler?(delta)
    }

    func finish() {
        let cont: CheckedContinuation<Void, Error>? = lock.withLock {
            isFinished = true
            let c = finishContinuation
            finishContinuation = nil
            return c
        }
        cont?.resume()
    }

    func sendPrompt(
        _ prompt: String,
        attachments: [ChatAttachment],
        interactionMode: InteractionMode,
        runtimeMode: RuntimeMode,
        modelSelection: ModelSelection?,
        onDelta: @escaping @Sendable (ProviderStreamDelta) -> Void
    ) async throws {
        let startCont: CheckedContinuation<Void, Never>? = lock.withLock {
            deltaHandler = onDelta
            hasStarted = true
            let c = startedContinuation
            startedContinuation = nil
            return c
        }
        startCont?.resume()
        onDelta(.sessionStarted(sessionID: sessionID, metadata: [:]))

        try await withCheckedThrowingContinuation { (cont: CheckedContinuation<Void, Error>) in
            lock.withLock {
                if isFinished {
                    cont.resume()
                } else {
                    finishContinuation = cont
                }
            }
        }
    }

    func steer(_ prompt: String) async throws {
        lock.withLock { steeredPrompts.append(prompt) }
    }
    func interrupt() async throws { finish() }
    func respondToPermission(requestID: String, decision: RuntimeRequestDecision) async throws {}
    func respondToUserInput(requestID: String, answers: [String: [String]]) async throws {}
    func updateModelSelection(_ selection: ModelSelection) async throws {}
    func close() async {}
}

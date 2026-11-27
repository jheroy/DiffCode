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
}

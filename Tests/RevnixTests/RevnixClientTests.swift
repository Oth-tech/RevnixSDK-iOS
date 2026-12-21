import CryptoKit
import Foundation
import XCTest

@testable import Revnix

/// Behavior tests ported from revnix-react's `resilience.test.ts` — that
/// file is the policy spec; these must stay in agreement with it. Each test
/// notes the spec case it mirrors so drift is visible in review.
final class RevnixClientTests: XCTestCase {

    override func setUp() {
        super.setUp()
        StubProtocol.reset()
    }

    func testFlagsReturnsServerMapAndSharesOneRequest() async {
        StubProtocol.respond(
            containing: "/v1/config", status: 200,
            body: #"{"revision":1,"implicitPlacements":[],"flags":{"a":true,"b":"x","c":3}}"#)
        let client = makeClient()
        let first = await client.flags()
        let second = await client.flags()
        XCTAssertEqual(first, ["a": .bool(true), "b": .string("x"), "c": .number(3)])
        XCTAssertEqual(second, first)
        XCTAssertEqual(StubProtocol.requestCount(containing: "/v1/config"), 1)
    }

    func testFlagsEmptyWhenKeyAbsent() async {
        StubProtocol.respond(containing: "/v1/config", status: 200, body: #"{"implicitPlacements":[]}"#)
        let flags = await makeClient().flags()
        XCTAssertEqual(flags, [:])
    }

    func testFlagsEmptyOnServerError() async {
        StubProtocol.respond(containing: "/v1/config", status: 500, body: "{}")
        let flags = await makeClient().flags()
        XCTAssertEqual(flags, [:])
    }

    func testCancelReasonsDecodeAndDropInvalidEntries() async {
        StubProtocol.respond(
            containing: "/v1/config", status: 200,
            body: #"""
                {"implicitPlacements":[],"flags":{"a":true},"cancelReasons":[
                {"id":"too_expensive","label":"It costs too much","placementKey":"cancel_discount"},
                {"id":"other","label":"Something else","placementKey":""},
                {"id":"Bad-Id","label":"Bad id"},
                {"id":"aaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaa","label":"Too long"},
                {"id":"ok\n","label":"Trailing newline"},
                {"id":"empty_label","label":""},
                {"id":"blank_label","label":"   "},
                {"id":"no_label"}]}
                """#)
        let client = makeClient()
        let reasons = await client.cancelReasons()
        XCTAssertEqual(reasons.map(\.id), ["too_expensive", "other"])
        XCTAssertEqual(reasons.map(\.label), ["It costs too much", "Something else"])
        XCTAssertEqual(reasons.map(\.placementKey), ["cancel_discount", nil])
        let flags = await client.flags()
        XCTAssertEqual(flags, ["a": .bool(true)])
        XCTAssertEqual(StubProtocol.requestCount(containing: "/v1/config"), 1)
    }

    func testMalformedCancelReasonsKeepsFlags() async {
        StubProtocol.respond(
            containing: "/v1/config", status: 200,
            body: #"{"implicitPlacements":["app_launch"],"flags":{"a":true},"cancelReasons":{}}"#)
        let client = makeClient()
        let flags = await client.flags()
        XCTAssertEqual(flags, ["a": .bool(true)])
        let reasons = await client.cancelReasons()
        XCTAssertEqual(reasons, [])
    }

    func testCancelReasonsEmptyWhenKeyAbsent() async {
        StubProtocol.respond(containing: "/v1/config", status: 200, body: #"{"implicitPlacements":[]}"#)
        let reasons = await makeClient().cancelReasons()
        XCTAssertEqual(reasons, [])
    }

    func testCancelReasonsEmptyOnServerError() async {
        StubProtocol.respond(containing: "/v1/config", status: 500, body: "{}")
        let reasons = await makeClient().cancelReasons()
        XCTAssertEqual(reasons, [])
    }

    #if canImport(SwiftUI) && canImport(StoreKit)
        func testCancelEventNames() {
            XCTAssertEqual(revnixCancelEventName("started"), "cancel_started")
            XCTAssertEqual(revnixCancelEventName("reason", reasonId: "too_expensive"), "cancel_reason_too_expensive")
            XCTAssertEqual(revnixCancelEventName("saved", reasonId: "other"), "cancel_saved_other")
            XCTAssertEqual(revnixCancelEventName("left", reasonId: "other"), "cancel_left_other")
        }

        func testManageSubscriptionsURL() {
            XCTAssertEqual(
                RevnixStoreKit.manageSubscriptionsURL.absoluteString,
                "https://apps.apple.com/account/subscriptions")
        }
    #endif

    // MARK: - Fixtures

    static let dayMs = 24 * 60 * 60 * 1000

    static let entitlementsBody = """
        {"customerId":"cust_1","cursor":7,"entitlements":[{"entitlementId":"pro","isActive":true,"expiresAt":4102444800000,"sources":[{"kind":"subscription","key":"s1","isActive":true,"expiresAt":4102444800000}]}]}
        """

    static let purchaseBody = """
        {"eventId":"evt_1","seq":9,"duplicate":false,"customerId":"cust_1","transferred":false}
        """

    static let placementBody = """
        {"status":"ok","placementKey":"main","revision":1,"offering":{"offeringId":"off_1","displayName":"Default","packages":[{"packageId":"pkg_1","productId":"pro.monthly"}]}}
        """

    /// Entitlements body with an explicit `expiresAt` (REV-157 grace cases).
    static func entitlementsBody(expiresAt: Int?) -> String {
        let expiry = expiresAt.map { "\($0)" } ?? "null"
        return """
            {"customerId":"cust_1","cursor":5,"entitlements":[{"entitlementId":"pro","isActive":true,"expiresAt":\(expiry),"sources":[]}]}
            """
    }

    func makeClient(
        now: @escaping @Sendable () -> Date = { Date() },
        storage: RevnixStorage = MemoryStorage(),
        timeout: TimeInterval = 10,
        entitlementsTTL: TimeInterval = 30,
        readYourWritesDelays: [TimeInterval] = [0.25, 0.5, 1, 2],
        onDiagnostic: (@Sendable (RevnixDiagnostic) -> Void)? = nil,
        device: DeviceFacts? = RevnixClientTests.fixedDevice,
        onDeferredDeepLink: (@Sendable (URL, DeferredDeepLinkMatch) -> Void)? = nil,
        deviceIntegrity: Bool = false,
        lifecycle: RevnixAppLifecycle = .system
    ) -> RevnixClient {
        let sessionConfig = URLSessionConfiguration.ephemeral
        sessionConfig.protocolClasses = [StubProtocol.self]
        var config = RevnixConfig(
            apiKey: "rvx_pk_test_abc",
            baseURL: URL(string: "https://example.convex.site")!,
            storage: storage,
            timeout: timeout,
            entitlementsTTL: entitlementsTTL,
            readYourWritesDelays: readYourWritesDelays,
            onDiagnostic: onDiagnostic,
            now: now,
            session: URLSession(configuration: sessionConfig),
            device: device,
            onDeferredDeepLink: onDeferredDeepLink,
            lifecycle: lifecycle,
            deviceIntegrity: deviceIntegrity
        )
        config.entitlementKeys = [Self.signingKey.publicKey.derRepresentation.base64EncodedString()]
        return RevnixClient(config)
    }

    static let signingKey = P256.Signing.PrivateKey()

    static func sha256Hex(_ value: String) -> String {
        SHA256.hash(data: Data(value.utf8)).map { String(format: "%02x", $0) }.joined()
    }

    static func signatureHeaders(
        _ body: String, cid: String, apiKey: String = "rvx_pk_test_abc",
        key: P256.Signing.PrivateKey = signingKey,
        signedAt: String = String(Int(Date().timeIntervalSince1970 * 1000))
    ) -> [String: String] {
        let message = "\(signedAt).\(sha256Hex(apiKey)).\(sha256Hex(cid)).\(body)"
        let signature = try! key.signature(for: Data(message.utf8))
        return [
            "Revnix-Signed-At": signedAt,
            "Revnix-Signature": signature.derRepresentation.base64EncodedString(),
        ]
    }

    /// REV-268: a fixed device so the header is deterministic. The storefront
    /// is set explicitly so the client never asks StoreKit under test.
    static let fixedDevice = DeviceFacts(
        platform: "ios", osVersion: "18.1", appVersion: "1.2.10", locale: "en_US",
        currency: "USD", storefront: "USA", model: "iPhone15,3", sandbox: true)

    /// Decode the base64url JSON the client put in X-Revnix-Device.
    static func decodeDeviceHeader(_ header: String) throws -> [String: JSONValue] {
        var base64 = header.replacingOccurrences(of: "-", with: "+")
            .replacingOccurrences(of: "_", with: "/")
        while base64.count % 4 != 0 { base64 += "=" }
        let data = try XCTUnwrap(Data(base64Encoded: base64))
        return try JSONDecoder().decode([String: JSONValue].self, from: data)
    }

    func waitUntil(_ condition: @escaping () -> Bool) async throws {
        for _ in 0..<200 where !condition() {
            try await Task.sleep(nanoseconds: 10_000_000)
        }
        XCTAssertTrue(condition(), "condition never became true")
    }

    func storedEntitlements(_ storage: MemoryStorage, _ cid: String) throws -> [String: Any] {
        let raw = try XCTUnwrap(storage.get("revnix.ent.\(cid)"))
        return try XCTUnwrap(JSONSerialization.jsonObject(with: Data(raw.utf8)) as? [String: Any])
    }

    func restore(_ entry: [String: Any], _ storage: MemoryStorage, _ cid: String) throws {
        let data = try JSONSerialization.data(withJSONObject: entry)
        storage.set("revnix.ent.\(cid)", String(decoding: data, as: UTF8.self))
    }

    func testASignedSnapshotServesOffline() async throws {
        StubProtocol.respondOnce(
            containing: "/entitlements", status: 200, body: Self.entitlementsBody)
        StubProtocol.failWithConnectionError(containing: "/entitlements")
        let client = makeClient(entitlementsTTL: 0)
        _ = try await client.entitlements()

        let served = try await client.entitlements()
        XCTAssertEqual(served.stale, true)
        XCTAssertEqual(served.entitlements.first?.isActive, true)
    }

    func testATamperedBodyIsNotServed() async throws {
        StubProtocol.respondOnce(
            containing: "/entitlements", status: 200,
            body: Self.entitlementsBody(expiresAt: 1))
        StubProtocol.failWithConnectionError(containing: "/entitlements")
        let storage = MemoryStorage()
        let client = makeClient(storage: storage, entitlementsTTL: 0)
        _ = try await client.entitlements()
        let cid = await client.customerId()

        var entry = try storedEntitlements(storage, cid)
        entry["body"] = Self.entitlementsBody
        try restore(entry, storage, cid)

        let cached = await client.cachedEntitlements()
        XCTAssertNil(cached)
        do {
            _ = try await client.entitlements()
            XCTFail("a forged cache must not answer")
        } catch {}
    }

    func testCorrectlyBoundHeadersAreStoredAndServed() async throws {
        StubProtocol.respond(
            containing: "/entitlements", status: 200, body: Self.entitlementsBody,
            headers: Self.signatureHeaders(Self.entitlementsBody, cid: "cust_1"))
        let storage = MemoryStorage()
        storage.set("revnix.customerId", "cust_1")
        let client = makeClient(storage: storage, entitlementsTTL: 0)
        _ = try await client.entitlements()
        XCTAssertNotNil(storage.get("revnix.ent.cust_1"))
        let cached = await client.cachedEntitlements()
        XCTAssertNotNil(cached)
    }

    func testAnIdWithReservedCharactersTravelsAsOneSegmentAndIsCached() async throws {
        StubProtocol.respondOnce(
            containing: "/entitlements", status: 200, body: Self.entitlementsBody)
        StubProtocol.failWithConnectionError(containing: "/entitlements")
        let client = makeClient(entitlementsTTL: 0)
        let id = "josé a/b%"
        await client.identify(id)
        _ = try await client.entitlements()

        let path = try XCTUnwrap(StubProtocol.lastPath(containing: "/entitlements"))
        let segments = path.split(separator: "/")
        XCTAssertEqual(segments.count, 4, path)
        XCTAssertEqual(segments[2].removingPercentEncoding, id, path)
        XCTAssertEqual(segments[3], "entitlements")

        let served = try await client.entitlements()
        XCTAssertEqual(served.stale, true)
        XCTAssertEqual(served.entitlements.first?.isActive, true)
    }

    func testTheKeyHashIgnoresSurroundingWhitespace() async throws {
        let storage = MemoryStorage()
        storage.set("revnix.customerId", "cust_1")
        let sessionConfig = URLSessionConfiguration.ephemeral
        sessionConfig.protocolClasses = [StubProtocol.self]
        var config = RevnixConfig(
            apiKey: " rvx_pk_test_abc\n",
            baseURL: URL(string: "https://example.convex.site/")!,
            storage: storage, entitlementsTTL: 0,
            session: URLSession(configuration: sessionConfig), device: nil, lifecycle: .disabled)
        config.entitlementKeys = [Self.signingKey.publicKey.derRepresentation.base64EncodedString()]
        StubProtocol.respond(
            containing: "/entitlements", status: 200, body: Self.entitlementsBody,
            headers: Self.signatureHeaders(Self.entitlementsBody, cid: "cust_1"))
        let client = RevnixClient(config)
        _ = try await client.entitlements()
        XCTAssertEqual(
            StubProtocol.lastPath(containing: "/entitlements"), "/v1/customers/cust_1/entitlements")
        let cached = await client.cachedEntitlements()
        XCTAssertNotNil(cached)
    }

    func testTamperingAfterAVerifiedReadIsStillRejected() async throws {
        StubProtocol.respond(containing: "/entitlements", status: 200, body: Self.entitlementsBody)
        let storage = MemoryStorage()
        let client = makeClient(storage: storage, entitlementsTTL: 0)
        _ = try await client.entitlements()
        let cid = await client.customerId()
        let verified = await client.cachedEntitlements()
        XCTAssertNotNil(verified)

        var entry = try storedEntitlements(storage, cid)
        entry["body"] = Self.entitlementsBody(expiresAt: nil)
        try restore(entry, storage, cid)
        let tampered = await client.cachedEntitlements()
        XCTAssertNil(tampered)
    }

    func testAMissingSignatureIsRejectedAndNotCached() async throws {
        StubProtocol.signsEntitlements = false
        StubProtocol.respond(containing: "/entitlements", status: 200, body: Self.entitlementsBody)
        let storage = MemoryStorage()
        let client = makeClient(storage: storage, entitlementsTTL: 0)
        do {
            _ = try await client.entitlements()
            XCTFail("expected an unsigned response to be rejected")
        } catch let err as RevnixError {
            XCTAssertEqual(err, .badResponse)
        }
        let cid = await client.customerId()
        XCTAssertNil(storage.get("revnix.ent.\(cid)"))
        XCTAssertNil(storage.get("revnix.entIndex"))
    }

    func testAnUnsignedReadKeepsAndServesTheOlderSignedEntry() async throws {
        StubProtocol.respond(containing: "/entitlements", status: 200, body: Self.entitlementsBody)
        let storage = MemoryStorage()
        let client = makeClient(storage: storage, entitlementsTTL: 0)
        _ = try await client.entitlements()
        let cid = await client.customerId()
        let before = storage.get("revnix.ent.\(cid)")
        XCTAssertNotNil(before)
        StubProtocol.signsEntitlements = false
        StubProtocol.respond(
            containing: "/entitlements", status: 200,
            body: Self.entitlementsBody(expiresAt: nil))
        let served = try await client.entitlements()
        XCTAssertEqual(served.stale, true)
        XCTAssertEqual(served.entitlements.first?.expiresAt, 4_102_444_800_000)
        XCTAssertEqual(storage.get("revnix.ent.\(cid)"), before)
    }

    static let etagA = "\"" + String(repeating: "a", count: 32) + "\""
    static let etagB = "\"" + String(repeating: "b", count: 32) + "\""

    private func primeEtag(_ client: RevnixClient, etag: String? = etagA) async throws -> String {
        let cid = await client.customerId()
        var headers = Self.signatureHeaders(Self.entitlementsBody, cid: cid)
        if let etag { headers["ETag"] = etag }
        StubProtocol.respond(
            containing: "/entitlements", status: 200, body: Self.entitlementsBody, headers: headers)
        _ = try await client.entitlements()
        return cid
    }

    private func assertNoIfNoneMatchOnNextRead(_ client: RevnixClient) async throws {
        let before = StubProtocol.requestCount(containing: "/entitlements")
        _ = try await client.entitlements()
        XCTAssertEqual(StubProtocol.requestCount(containing: "/entitlements"), before + 1)
        XCTAssertNil(StubProtocol.lastHeader("If-None-Match", containing: "/entitlements"))
    }

    func testAStoredEtagIsSentAsIfNoneMatch() async throws {
        let storage = MemoryStorage()
        let client = makeClient(storage: storage, entitlementsTTL: 0)
        let cid = try await primeEtag(client)
        XCTAssertNil(StubProtocol.lastHeader("If-None-Match", containing: "/entitlements"))
        XCTAssertEqual(try storedEntitlements(storage, cid)["etag"] as? String, Self.etagA)
        _ = try await client.entitlements()
        XCTAssertEqual(
            StubProtocol.lastHeader("If-None-Match", containing: "/entitlements"), Self.etagA)
    }

    func testANotModifiedWithAFreshSignatureServesTheStoredBody() async throws {
        let storage = MemoryStorage()
        let client = makeClient(storage: storage, entitlementsTTL: 0)
        let cid = try await primeEtag(client)
        let firstFetchedAt = try XCTUnwrap(try storedEntitlements(storage, cid)["fetchedAt"] as? Int)
        try await Task.sleep(nanoseconds: 20_000_000)
        let signedAt = String(Int(Date().timeIntervalSince1970 * 1000) + 5)
        var headers = Self.signatureHeaders(Self.entitlementsBody, cid: cid, signedAt: signedAt)
        headers["ETag"] = Self.etagA
        StubProtocol.respond(containing: "/entitlements", status: 304, body: "", headers: headers)
        let served = try await client.entitlements()
        XCTAssertEqual(served.stale, false)
        XCTAssertEqual(served.entitlements.first?.entitlementId, "pro")
        let record = try storedEntitlements(storage, cid)
        XCTAssertEqual(record["etag"] as? String, Self.etagA)
        XCTAssertEqual(record["signedAt"] as? String, signedAt)
        XCTAssertGreaterThan(try XCTUnwrap(record["fetchedAt"] as? Int), firstFetchedAt)
        XCTAssertGreaterThan(try XCTUnwrap(served.fetchedAt), firstFetchedAt)
    }

    func testANotModifiedWithABadSignatureDropsTheEtagAndFailsLikeABadlySigned200() async throws {
        let storage = MemoryStorage()
        let client = makeClient(storage: storage, entitlementsTTL: 0)
        let cid = try await primeEtag(client)
        var wrong = Self.signatureHeaders("{}", cid: cid)
        wrong["ETag"] = Self.etagA
        for headers in [wrong, ["ETag": Self.etagA]] {
            try restore(
                try storedEntitlements(storage, cid).merging(["etag": Self.etagA]) { $1 },
                storage, cid)
            let before = try storedEntitlements(storage, cid)
            StubProtocol.respond(containing: "/entitlements", status: 304, body: "", headers: headers)
            let served = try await client.entitlements()
            XCTAssertEqual(served.stale, true)
            var after = try storedEntitlements(storage, cid)
            XCTAssertNil(after.removeValue(forKey: "etag"))
            var expected = before
            expected.removeValue(forKey: "etag")
            XCTAssertEqual(NSDictionary(dictionary: after), NSDictionary(dictionary: expected))
            XCTAssertEqual(StubProtocol.lastHeader("If-None-Match", containing: "/entitlements"), Self.etagA)
            StubProtocol.respond(
                containing: "/entitlements", status: 200, body: Self.entitlementsBody,
                headers: Self.signatureHeaders(Self.entitlementsBody, cid: cid))
            try await assertNoIfNoneMatchOnNextRead(client)
        }
    }

    func testAMalformedEtagIsNotStored() async throws {
        let storage = MemoryStorage()
        let client = makeClient(storage: storage, entitlementsTTL: 0)
        let cid = try await primeEtag(client, etag: "\"abc123\"")
        XCTAssertNil(try storedEntitlements(storage, cid)["etag"])
        try await assertNoIfNoneMatchOnNextRead(client)
    }

    func testAWeakEtagIsStoredAndSentAsReceived() async throws {
        let storage = MemoryStorage()
        let client = makeClient(storage: storage, entitlementsTTL: 0)
        let weak = "W/" + Self.etagA
        let cid = try await primeEtag(client, etag: weak)
        XCTAssertEqual(try storedEntitlements(storage, cid)["etag"] as? String, weak)
        _ = try await client.entitlements()
        XCTAssertEqual(StubProtocol.requestCount(containing: "/entitlements"), 2)
        XCTAssertEqual(StubProtocol.lastHeader("If-None-Match", containing: "/entitlements"), weak)
    }

    func testARotatedEtagReplacesTheStoredOne() async throws {
        let storage = MemoryStorage()
        let client = makeClient(storage: storage, entitlementsTTL: 0)
        let cid = try await primeEtag(client)
        var headers = Self.signatureHeaders(Self.entitlementsBody, cid: cid)
        headers["ETag"] = Self.etagB
        StubProtocol.respond(
            containing: "/entitlements", status: 200, body: Self.entitlementsBody, headers: headers)
        _ = try await client.entitlements()
        XCTAssertEqual(StubProtocol.lastHeader("If-None-Match", containing: "/entitlements"), Self.etagA)
        XCTAssertEqual(try storedEntitlements(storage, cid)["etag"] as? String, Self.etagB)
        _ = try await client.entitlements()
        XCTAssertEqual(StubProtocol.lastHeader("If-None-Match", containing: "/entitlements"), Self.etagB)
    }

    func testANotModifiedWithoutIfNoneMatchStillThrows() async throws {
        StubProtocol.respond(containing: "/offering", status: 304, body: "")
        let client = makeClient()
        do {
            _ = try await client.resolvePlacement("main")
            XCTFail("expected a 304 on a plain request to throw")
        } catch let err as RevnixError {
            XCTAssertEqual(err, .invalid(304, ""))
        }
        XCTAssertEqual(StubProtocol.requestCount(containing: "/offering"), 1)
    }

    func testATamperedStoredBodySendsNoIfNoneMatch() async throws {
        let storage = MemoryStorage()
        let client = makeClient(storage: storage, entitlementsTTL: 0)
        let cid = try await primeEtag(client)
        var record = try storedEntitlements(storage, cid)
        record["body"] = Self.entitlementsBody(expiresAt: nil)
        try restore(record, storage, cid)
        try await assertNoIfNoneMatchOnNextRead(client)
    }

    func testARecordWithoutAnEtagSendsNoIfNoneMatch() async throws {
        let storage = MemoryStorage()
        let client = makeClient(storage: storage, entitlementsTTL: 0)
        let cid = try await primeEtag(client, etag: nil)
        XCTAssertNil(try storedEntitlements(storage, cid)["etag"])
        try await assertNoIfNoneMatchOnNextRead(client)
    }

    private func assertLiveResponseRejected(
        body: (String) -> String = { $0 },
        headers: (String, String) -> [String: String],
        file: StaticString = #filePath, line: UInt = #line
    ) async throws {
        let storage = MemoryStorage()
        let client = makeClient(storage: storage, entitlementsTTL: 0)
        let cid = await client.customerId()
        StubProtocol.respond(containing: "/entitlements", status: 200, body: Self.entitlementsBody)
        _ = try await client.entitlements()
        let before = storage.get("revnix.ent.\(cid)")
        XCTAssertNotNil(before, file: file, line: line)

        let forged = body(Self.entitlementsBody(expiresAt: nil))
        StubProtocol.respond(
            containing: "/entitlements", status: 200, body: forged,
            headers: headers(Self.entitlementsBody(expiresAt: nil), cid))
        let served = try await client.entitlements()
        XCTAssertEqual(served.stale, true, file: file, line: line)
        XCTAssertEqual(served.entitlements.first?.expiresAt, 4_102_444_800_000, file: file, line: line)
        XCTAssertEqual(storage.get("revnix.ent.\(cid)"), before, file: file, line: line)

        let fresh = MemoryStorage()
        fresh.set("revnix.customerId", cid)
        let bare = makeClient(storage: fresh, entitlementsTTL: 0)
        do {
            _ = try await bare.entitlements()
            XCTFail("expected a rejected live response", file: file, line: line)
        } catch let err as RevnixError {
            XCTAssertEqual(err, .badResponse, file: file, line: line)
        }
        XCTAssertNil(fresh.get("revnix.ent.\(cid)"), file: file, line: line)
    }

    func testALiveTamperedBodyIsRejected() async throws {
        try await assertLiveResponseRejected(
            body: { $0.replacingOccurrences(of: "\"cursor\":5", with: "\"cursor\":6") },
            headers: { signed, cid in Self.signatureHeaders(signed, cid: cid) })
    }

    func testALiveSignatureFromAnUnpinnedKeyIsRejected() async throws {
        try await assertLiveResponseRejected(
            headers: { signed, cid in
                Self.signatureHeaders(signed, cid: cid, key: P256.Signing.PrivateKey())
            })
    }

    func testALiveSignatureForAnotherCustomerIsRejected() async throws {
        try await assertLiveResponseRejected(
            headers: { signed, _ in Self.signatureHeaders(signed, cid: "someone_else") })
    }

    func testALiveSignatureForAnotherApiKeyIsRejected() async throws {
        try await assertLiveResponseRejected(
            headers: { signed, cid in
                Self.signatureHeaders(signed, cid: cid, apiKey: "rvx_pk_test_other")
            })
    }

    func testWaitForEntitlementsDoesNotResolveOnAnUnsignedResponse() async throws {
        StubProtocol.respondOnce(
            containing: "/entitlements", status: 200, body: Self.entitlementsBody)
        let client = makeClient(readYourWritesDelays: [0.01, 0.01])
        _ = try await client.entitlements()
        StubProtocol.signsEntitlements = false
        StubProtocol.respond(
            containing: "/entitlements", status: 200,
            body: """
                {"customerId":"cust_1","cursor":9,"entitlements":[{"entitlementId":"pro","isActive":true,"expiresAt":4102444800000,"sources":[]}]}
                """)
        let settled = try await client.waitForEntitlements(seq: 9)
        XCTAssertEqual(settled.cursor, 7)
    }

    func testAFutureFetchedAtCannotExtendTheTTLOrTheOfflineWindow() async throws {
        StubProtocol.respond(containing: "/entitlements", status: 200, body: Self.entitlementsBody)
        let clock = Clock(start: Date())
        let storage = MemoryStorage()
        let client = makeClient(now: { clock.now() }, storage: storage)
        _ = try await client.entitlements()
        let cid = await client.customerId()

        var entry = try storedEntitlements(storage, cid)
        entry["fetchedAt"] = 4_102_444_800_000
        try restore(entry, storage, cid)

        clock.advance(by: 60)
        _ = try await client.entitlements()
        XCTAssertEqual(StubProtocol.requestCount(containing: "/entitlements"), 2)

        entry = try storedEntitlements(storage, cid)
        entry["fetchedAt"] = 4_102_444_800_000
        try restore(entry, storage, cid)
        clock.advance(by: 15 * 24 * 3600)
        StubProtocol.respond(containing: "/entitlements", status: 500, body: #"{"error":"down"}"#)
        let served = try await client.entitlements()
        XCTAssertEqual(served.stale, true)
        XCTAssertEqual(served.entitlements.first?.isActive, false)
    }

    // MARK: - Request timeout (spec: "C7 request timeout")

    func testHungRequestTimesOutRatherThanHanging() async throws {
        StubProtocol.hang(containing: "/placements")
        let client = makeClient(timeout: 0.5)
        do {
            _ = try await client.resolvePlacement("main")
            XCTFail("expected RevnixError.timeout")
        } catch let err as RevnixError {
            XCTAssertEqual(err, .timeout)
            XCTAssertTrue(err.isRetryable)
        }
    }

    // MARK: - Typed errors (spec: "C7 typed errors")

    func testRateLimitCarriesRetryAfterMs() async throws {
        StubProtocol.respond(
            containing: "/placements", status: 429,
            body: #"{"error":"rate limit exceeded"}"#,
            headers: ["Retry-After": "2"])
        let client = makeClient()
        do {
            _ = try await client.resolvePlacement("main")
            XCTFail("expected RevnixError.rateLimited")
        } catch let err as RevnixError {
            XCTAssertEqual(err, .rateLimited(retryAfterMs: 2000))
            XCTAssertEqual(err.retryAfterMs, 2000)
            XCTAssertTrue(err.isRetryable)
        }
    }

    func testRetryAfterAcceptsHTTPDateAndToleratesGarbage() {
        let now = Date(timeIntervalSince1970: 1_000_000)
        let httpDate = "Thu, 01 Jan 1970 00:16:50 GMT"  // == 1_010 s
        XCTAssertEqual(
            RevnixError.parseRetryAfter("2"), 2000)
        XCTAssertEqual(
            RevnixError.parseRetryAfter(
                httpDate, now: Date(timeIntervalSince1970: 1_000)), 10_000)
        XCTAssertNil(RevnixError.parseRetryAfter(nil, now: now))
        XCTAssertNil(RevnixError.parseRetryAfter("not-a-date", now: now))
    }

    func testNetworkFailureIsTypedAsNetworkError() async throws {
        StubProtocol.failWithConnectionError(containing: "/placements")
        let client = makeClient()
        do {
            _ = try await client.resolvePlacement("main")
            XCTFail("expected RevnixError.network")
        } catch let err as RevnixError {
            guard case .network = err else {
                return XCTFail("expected .network, got \(err)")
            }
            XCTAssertTrue(err.isRetryable)
        }
    }

    // MARK: - Entitlement cache (spec: "C7 entitlement cache")

    func testEntitlementsHappyPath() async throws {
        StubProtocol.respond(containing: "/entitlements", status: 200, body: Self.entitlementsBody)
        let client = makeClient()
        let result = try await client.entitlements()
        XCTAssertEqual(result.cursor, 7)
        XCTAssertEqual(result.stale, false)
        XCTAssertEqual(result.entitlements.first?.entitlementId, "pro")
        let entitled = await client.isEntitled("pro")
        XCTAssertTrue(entitled)
        let notEntitled = await client.isEntitled("gold")
        XCTAssertFalse(notEntitled)
    }

    func testFallsBackToCacheWhenNetworkReadFails() async throws {
        StubProtocol.respondOnce(
            containing: "/entitlements", status: 200, body: Self.entitlementsBody)
        StubProtocol.failWithConnectionError(containing: "/entitlements")
        // TTL off so the second read genuinely exercises the offline path.
        let client = makeClient(entitlementsTTL: 0)

        let fresh = try await client.entitlements()
        XCTAssertEqual(fresh.stale, false)
        XCTAssertEqual(fresh.entitlements.first?.entitlementId, "pro")

        // Network is down now → the paying customer is still shown entitled.
        let cached = try await client.entitlements()
        XCTAssertEqual(cached.stale, true)
        XCTAssertEqual(cached.entitlements.first?.isActive, true)
        let entitled = await client.isEntitled("pro")
        XCTAssertTrue(entitled)
    }

    func testTransientFailureServesCacheStale() async throws {
        StubProtocol.respond(containing: "/entitlements", status: 200, body: Self.entitlementsBody)
        // Inject time so the second call is outside the 30 s soft TTL.
        let clock = Clock(start: Date())
        let client = makeClient(now: { clock.now() })
        _ = try await client.entitlements()

        clock.advance(by: 60)
        StubProtocol.respond(containing: "/entitlements", status: 500, body: #"{"error":"boom"}"#)
        let served = try await client.entitlements()
        XCTAssertEqual(served.stale, true)
        XCTAssertEqual(served.entitlements.first?.isActive, true)
    }

    func testCachedEntitlementsReadsCacheWithNoNetworkCall() async throws {
        StubProtocol.respond(containing: "/entitlements", status: 200, body: Self.entitlementsBody)
        let client = makeClient()

        let beforeAnyRead = await client.cachedEntitlements()
        XCTAssertNil(beforeAnyRead)  // nothing cached yet

        _ = try await client.entitlements()  // caches
        let cached = await client.cachedEntitlements()
        XCTAssertEqual(cached?.stale, true)
        XCTAssertEqual(cached?.entitlements.first?.entitlementId, "pro")
        // Only the one live fetch happened.
        XCTAssertEqual(StubProtocol.requestCount(containing: "/entitlements"), 1)
    }

    // MARK: - Local expiry grace (spec: "REV-157 local expiry")

    /// Warm the cache from a live read, then go offline and serve from cache.
    private func cachedServe(
        expiresAt: Int?, storage: RevnixStorage = MemoryStorage()
    ) async throws -> (client: RevnixClient, cached: CustomerEntitlements) {
        StubProtocol.respondOnce(
            containing: "/entitlements", status: 200,
            body: Self.entitlementsBody(expiresAt: expiresAt))
        StubProtocol.failWithConnectionError(containing: "/entitlements")
        let client = makeClient(storage: storage, entitlementsTTL: 0)
        let fresh = try await client.entitlements()
        // The fresh read is authoritative — served verbatim even when the
        // local clock disagrees.
        XCTAssertEqual(fresh.entitlements.first?.isActive, true)
        return (client, try await client.entitlements())
    }

    func testExpiredBeyondGraceServedInactiveFromCache() async throws {
        let nowMs = Int(Date().timeIntervalSince1970 * 1000)
        let (client, cached) = try await cachedServe(expiresAt: nowMs - 5 * Self.dayMs)
        XCTAssertEqual(cached.stale, true)
        XCTAssertEqual(cached.entitlements.first?.isActive, false)
        let entitled = await client.isEntitled("pro")
        XCTAssertFalse(entitled)
    }

    func testExpiredWithinGraceStillActive() async throws {
        let nowMs = Int(Date().timeIntervalSince1970 * 1000)
        // The renewal an offline device cannot see.
        let (client, cached) = try await cachedServe(expiresAt: nowMs - 1 * Self.dayMs)
        XCTAssertEqual(cached.stale, true)
        XCTAssertEqual(cached.entitlements.first?.isActive, true)
        let entitled = await client.isEntitled("pro")
        XCTAssertTrue(entitled)
    }

    func testNoExpiresAtIsUntouched() async throws {
        let (_, cached) = try await cachedServe(expiresAt: nil)
        XCTAssertEqual(cached.entitlements.first?.isActive, true)
    }

    func testCachedEntitlementsAppliesTheSameExpiryEvaluation() async throws {
        let nowMs = Int(Date().timeIntervalSince1970 * 1000)
        let (client, _) = try await cachedServe(expiresAt: nowMs - 5 * Self.dayMs)
        let cached = await client.cachedEntitlements()
        XCTAssertEqual(cached?.entitlements.first?.isActive, false)
    }

    // MARK: - Persisted purchase retry (spec: "C7 persisted purchase retry")

    func testPurchaseRetryQueuePersistsAndDrains() async throws {
        StubProtocol.failWithConnectionError(containing: "/purchases")
        let storage = MemoryStorage()
        let client = makeClient(storage: storage)
        let input = RegisterPurchaseInput(
            source: .apple, token: "orig.1", productId: "pro.monthly",
            transactionId: "txn.1")
        do {
            _ = try await client.registerPurchase(input)
            XCTFail("expected a retryable failure")
        } catch let err as RevnixError {
            XCTAssertTrue(err.isRetryable)
        }
        let queuedCount = await client.pendingPurchaseCount()
        XCTAssertEqual(queuedCount, 1)
        // Persisted under the documented key, keyed source:token:transactionId.
        let raw = storage.get("revnix.pendingPurchases")
        XCTAssertNotNil(raw)
        XCTAssertTrue(raw?.contains("apple:orig.1:txn.1") ?? false)

        // A later launch with connectivity drains the queue (idempotent
        // server-side via the shared purchaseKey). A FRESH client proves the
        // queue survived process death, not just in-memory state.
        StubProtocol.respond(containing: "/purchases", status: 201, body: Self.purchaseBody)
        let relaunched = makeClient(storage: storage)
        let delivered = await relaunched.retryPendingPurchases()
        XCTAssertEqual(delivered, 1)
        let remaining = await relaunched.pendingPurchaseCount()
        XCTAssertEqual(remaining, 0)
    }

    func testSameFailingPurchaseIsNotQueuedTwice() async throws {
        StubProtocol.failWithConnectionError(containing: "/purchases")
        let client = makeClient()
        let input = RegisterPurchaseInput(
            source: .apple, token: "orig.1", productId: "pro.monthly",
            transactionId: "txn.1")
        _ = try? await client.registerPurchase(input)
        _ = try? await client.registerPurchase(input)
        let queuedCount = await client.pendingPurchaseCount()
        XCTAssertEqual(queuedCount, 1)
    }

    func testDeliberatePurchaseRejectionIsNotQueued() async throws {
        StubProtocol.respond(
            containing: "/purchases", status: 409, body: #"{"error":"blocked"}"#)
        let client = makeClient()
        let input = RegisterPurchaseInput(
            source: .apple, token: "orig.2", productId: "pro.monthly",
            transactionId: "txn.2")
        do {
            _ = try await client.registerPurchase(input)
            XCTFail("expected purchaseBlocked")
        } catch let err as RevnixError {
            XCTAssertFalse(err.isRetryable)
        }
        let queuedCount = await client.pendingPurchaseCount()
        XCTAssertEqual(queuedCount, 0)
    }

    // MARK: - Cache fallback discipline (spec: "REV-198 cache fallback discipline")

    func testRevokedKey401IsNotPaperedOverByTheCache() async throws {
        StubProtocol.respondOnce(
            containing: "/entitlements", status: 200, body: Self.entitlementsBody)
        StubProtocol.respond(
            containing: "/entitlements", status: 401, body: #"{"error":"revoked"}"#)
        let client = makeClient(entitlementsTTL: 0)
        _ = try await client.entitlements()  // cached
        do {
            _ = try await client.entitlements()
            XCTFail("expected RevnixError.auth")
        } catch let err as RevnixError {
            XCTAssertEqual(err, .auth(401))
            XCTAssertFalse(err.isRetryable)
        }
    }

    func testIsEntitledAnswersFalseForARevokedKeyEvenWithAnActiveEntitlementCached() async throws {
        StubProtocol.respondOnce(
            containing: "/entitlements", status: 200, body: Self.entitlementsBody)
        StubProtocol.respond(
            containing: "/entitlements", status: 401, body: #"{"error":"revoked"}"#)
        let client = makeClient(entitlementsTTL: 0)
        _ = try await client.entitlements()
        let entitled = await client.isEntitled("pro")
        XCTAssertFalse(entitled)
    }

    func testIsEntitledStillServesTheCacheOnATransientFailure() async throws {
        StubProtocol.respondOnce(
            containing: "/entitlements", status: 200, body: Self.entitlementsBody)
        StubProtocol.respond(
            containing: "/entitlements", status: 500, body: #"{"error":"boom"}"#)
        let client = makeClient(entitlementsTTL: 0)
        _ = try await client.entitlements()
        let entitled = await client.isEntitled("pro")
        XCTAssertTrue(entitled)
    }

    func testUnknownPlacement404IsNotPaperedOverByTheCache() async throws {
        StubProtocol.respondOnce(
            containing: "/placements", status: 200, body: Self.placementBody)
        StubProtocol.respond(
            containing: "/placements", status: 404,
            body: #"{"error":"unknown placement"}"#)
        let storage = MemoryStorage()
        let client = makeClient(storage: storage)
        _ = try await client.resolvePlacement("main")  // cached
        _ = try await client.resolvePlacement("main")
        try await waitUntil { storage.get("revnix.placement.main") == nil }
        do {
            _ = try await client.resolvePlacement("main")
            XCTFail("expected RevnixError.notFound")
        } catch let err as RevnixError {
            XCTAssertEqual(err, .notFound)
            XCTAssertFalse(err.isRetryable)
        }
    }

    func test500StillFallsBackToTheCache() async throws {
        StubProtocol.respondOnce(
            containing: "/entitlements", status: 200, body: Self.entitlementsBody)
        StubProtocol.respond(
            containing: "/entitlements", status: 500, body: #"{"error":"boom"}"#)
        let client = makeClient(entitlementsTTL: 0)
        _ = try await client.entitlements()
        let cached = try await client.entitlements()
        XCTAssertEqual(cached.stale, true)
        XCTAssertEqual(cached.entitlements.first?.isActive, true)
    }

    // MARK: - Offline cache age bound (spec: "REV-198 offline cache age bound")

    func testCacheAgeCeilingServesInactive() async throws {
        StubProtocol.respond(containing: "/entitlements", status: 200, body: Self.entitlementsBody)
        let clock = Clock(start: Date())
        let client = makeClient(now: { clock.now() })
        _ = try await client.entitlements()

        // 15 days later, offline: past the 14-day ceiling → all inactive.
        clock.advance(by: 15 * 24 * 3600)
        StubProtocol.respond(containing: "/entitlements", status: 500, body: #"{"error":"down"}"#)
        let served = try await client.entitlements()
        XCTAssertEqual(served.stale, true)
        XCTAssertEqual(served.entitlements.first?.isActive, false)
    }

    func testWithinTheOfflineWindowItStillGrants() async throws {
        StubProtocol.respond(containing: "/entitlements", status: 200, body: Self.entitlementsBody)
        let clock = Clock(start: Date())
        let client = makeClient(now: { clock.now() })
        _ = try await client.entitlements()

        // 13 days later, offline: inside the 14-day ceiling → still granted.
        clock.advance(by: 13 * 24 * 3600)
        StubProtocol.respond(containing: "/entitlements", status: 500, body: #"{"error":"down"}"#)
        let served = try await client.entitlements()
        XCTAssertEqual(served.stale, true)
        XCTAssertEqual(served.entitlements.first?.isActive, true)
    }

    func testClockRollbackServesInactive() async throws {
        StubProtocol.respond(containing: "/entitlements", status: 200, body: Self.entitlementsBody)
        let clock = Clock(start: Date())
        let client = makeClient(now: { clock.now() })
        _ = try await client.entitlements()

        // Roll the clock back 30 minutes, go offline → all inactive.
        clock.advance(by: -1800)
        StubProtocol.respond(containing: "/entitlements", status: 500, body: #"{"error":"down"}"#)
        let served = try await client.entitlements()
        XCTAssertEqual(served.stale, true)
        XCTAssertEqual(served.entitlements.first?.isActive, false)
    }

    // MARK: - Soft TTL + coalescing (spec: "REV-199 entitlement read TTL")

    func testReadsWithinTTLCostOneRequestAndConcurrentReadsShareOne() async throws {
        StubProtocol.respond(containing: "/entitlements", status: 200, body: Self.entitlementsBody)
        let client = makeClient()

        // Concurrent burst — a screen full of gates → one request.
        async let a = client.isEntitled("pro")
        async let b = client.isEntitled("pro")
        async let c = client.entitlements()
        _ = await a
        _ = await b
        _ = try await c
        XCTAssertEqual(StubProtocol.requestCount(containing: "/entitlements"), 1)

        // Within the TTL → still one.
        _ = try await client.entitlements()
        XCTAssertEqual(StubProtocol.requestCount(containing: "/entitlements"), 1)
    }

    func testTTLZeroRestoresAlwaysFetch() async throws {
        StubProtocol.respond(containing: "/entitlements", status: 200, body: Self.entitlementsBody)
        let client = makeClient(entitlementsTTL: 0)
        _ = try await client.entitlements()
        _ = try await client.entitlements()
        XCTAssertEqual(StubProtocol.requestCount(containing: "/entitlements"), 2)
    }

    /// Regression: `waitForEntitlements` must bypass the soft TTL. Polling
    /// through the TTL re-read the SAME cached snapshot, so the cursor never
    /// advanced and every post-purchase unlock spun until it gave up whenever
    /// a gate had been checked in the preceding 30 s.
    func testWaitForEntitlementsBypassesTheSoftTTL() async throws {
        StubProtocol.respondOnce(
            containing: "/entitlements", status: 200, body: Self.entitlementsBody)
        StubProtocol.respond(
            containing: "/entitlements", status: 200,
            body: """
                {"customerId":"cust_1","cursor":9,"entitlements":[{"entitlementId":"pro","isActive":true,"expiresAt":4102444800000,"sources":[]}]}
                """)
        // Default 30 s TTL stays ON — that is the point of the regression.
        let client = makeClient()
        let first = try await client.entitlements()
        XCTAssertEqual(first.cursor, 7)

        let settled = try await client.waitForEntitlements(seq: 9)
        XCTAssertEqual(settled.cursor, 9)
        XCTAssertEqual(settled.stale, false)
    }

    /// The poll resolves with the LAST read rather than throwing when the
    /// ledger never catches up — a slow ledger is "not unlocked yet", not an
    /// error every caller has to handle.
    func testWaitForEntitlementsReturnsLastReadWhenCursorNeverCatchesUp() async throws {
        StubProtocol.respond(containing: "/entitlements", status: 200, body: Self.entitlementsBody)
        let client = makeClient(readYourWritesDelays: [0.01, 0.01])
        let settled = try await client.waitForEntitlements(seq: 999)
        XCTAssertEqual(settled.cursor, 7)  // never reached 999, still returned
    }

    // MARK: - Paywall config decoding (spec: react `PaywallConfig` templates)

    /// A template-gallery config exercising every new field: a post-expansion
    /// layout ("offer"), light mode, review + offer blocks, footer URLs — and
    /// an unknown key, which Codable must ignore.
    func testPaywallFullTemplateConfigDecodes() async throws {
        StubProtocol.respond(
            containing: "/placements", status: 200,
            body: """
                {"status":"ok","placementKey":"main","revision":3,"offering":{"offeringId":"off_1","displayName":"Default","packages":[{"packageId":"pkg_1","productId":"pro.monthly"}]},"paywall":{"paywallId":"pw_1","name":"Winback","config":{"template":"offer","mode":"light","headline":"Come back","subheadline":"We missed you","features":[{"icon":"star","title":"Everything","description":"All features"}],"ctaLabel":"Claim offer","highlightPackageId":"pkg_1","badgeText":"SAVE 17%","accent":"#6478ff","heroImageUrl":"https://cdn.example/hero.png","review":{"rating":4.8,"quote":"Life-changing","author":"Sam","count":"Join 2M+ users"},"offer":{"strikethroughPrice":"$9.99","urgencyText":"Ends tonight"},"footer":{"showRestore":true,"showTerms":true,"showPrivacy":false,"termsUrl":"https://example.com/terms"},"someFutureField":{"nested":true}}}}
                """)
        let client = makeClient()
        let resolution = try await client.resolvePlacement("main")
        let paywall = try XCTUnwrap(resolution.paywall)
        XCTAssertEqual(paywall.paywallId, "pw_1")
        XCTAssertEqual(paywall.name, "Winback")
        XCTAssertEqual(paywall.config.template, "offer")
        XCTAssertEqual(paywall.config.mode, "light")
        XCTAssertEqual(paywall.config.headline, "Come back")
        XCTAssertEqual(paywall.config.features.first?.icon, "star")
        XCTAssertEqual(paywall.config.review?.rating, 4.8)
        XCTAssertEqual(paywall.config.review?.count, "Join 2M+ users")
        XCTAssertEqual(paywall.config.offer?.strikethroughPrice, "$9.99")
        XCTAssertEqual(paywall.config.offer?.urgencyText, "Ends tonight")
        XCTAssertEqual(paywall.config.footer?.showPrivacy, false)
        XCTAssertEqual(paywall.config.footer?.termsUrl, "https://example.com/terms")
        XCTAssertNil(paywall.config.footer?.privacyUrl)
    }

    /// A pre-expansion config (original "focus" template, no mode/review/
    /// offer/footer) must keep decoding — and a resolution with no paywall
    /// at all still decodes with `paywall == nil`.
    func testLegacyMinimalPaywallConfigStillDecodes() async throws {
        StubProtocol.respondOnce(
            containing: "/placements", status: 200,
            body: """
                {"status":"ok","placementKey":"main","revision":1,"offering":{"offeringId":"off_1","displayName":"Default","packages":[{"packageId":"pkg_1","productId":"pro.monthly"}]},"paywall":{"paywallId":"pw_0","name":"Legacy","config":{"template":"focus","headline":"Go Pro","features":[{"title":"Unlimited"}],"ctaLabel":"Subscribe"}}}
                """)
        StubProtocol.respond(containing: "/placements", status: 200, body: Self.placementBody)
        let client = makeClient()
        let legacy = try await client.resolvePlacement("main")
        let paywall = try XCTUnwrap(legacy.paywall)
        XCTAssertEqual(paywall.config.template, "focus")
        XCTAssertNil(paywall.config.mode)
        XCTAssertEqual(paywall.config.features, [
            PaywallFeature(icon: nil, title: "Unlimited", description: nil)
        ])
        XCTAssertNil(paywall.config.review)
        XCTAssertNil(paywall.config.offer)
        XCTAssertNil(paywall.config.footer)

        // Fixture without a `paywall` key at all.
        let bare = try await makeClient().resolvePlacement("main")
        XCTAssertNil(bare.paywall)
    }

    // MARK: - Experiments (spec: "REV-219 A/B experiments")

    static let experimentPlacementBody = """
        {"status":"ok","placementKey":"main","revision":4,"offering":{"offeringId":"off_2","displayName":"Variant B","packages":[{"packageId":"pkg_2","productId":"pro.annual"}]},"experiment":{"key":"summer-pricing","variantId":"var_b"}}
        """

    /// The resolve carries the customer id (URL-encoded) so the server can
    /// pin a sticky variant, and the assignment decodes off the response.
    func testResolveSendsCustomerIdAndDecodesExperiment() async throws {
        StubProtocol.respond(
            containing: "/placements", status: 200, body: Self.experimentPlacementBody)
        let storage = MemoryStorage()
        // An id with a space proves the query item is percent-encoded.
        storage.set("revnix.customerId", "cust one")
        let client = makeClient(storage: storage)
        let resolution = try await client.resolvePlacement("main")
        XCTAssertEqual(
            resolution.experiment,
            PlacementExperiment(key: "summer-pricing", variantId: "var_b"))
        let path = try XCTUnwrap(StubProtocol.lastPath(containing: "/placements"))
        XCTAssertTrue(path.hasSuffix("/offering?customer=cust%20one"), path)
    }

    func testIdentifyAdoptsIdAndSurvivesCustomerIdCall() async {
        let client = makeClient()
        let adopted = await client.identify("  user_42 ")
        XCTAssertEqual(adopted, "user_42")
        let current = await client.customerId()
        XCTAssertEqual(current, "user_42")
        let minted = await client.logout()
        XCTAssertNotEqual(minted, "user_42")
        let after = await client.customerId()
        XCTAssertEqual(after, minted)
    }

    func testIdentifyIgnoresEmptyAndOverlongIds() async {
        let client = makeClient()
        let anon = await client.customerId()
        let blank = await client.identify("   ")
        let long = await client.identify(String(repeating: "x", count: 201))
        let after = await client.customerId()
        XCTAssertEqual(blank, anon)
        XCTAssertEqual(long, anon)
        XCTAssertEqual(after, anon)
    }

    func testPlacementResolutionDecodesDecisionIdWhenPresentAndNilWhenAbsent() throws {
        let without = try JSONDecoder().decode(
            PlacementResolution.self, from: Data(Self.placementBody.utf8))
        XCTAssertNil(without.decisionId)
        let withId = Self.placementBody.replacingOccurrences(
            of: #""revision":1,"#, with: #""revision":1,"decisionId":"dec_1","#)
        let decoded = try JSONDecoder().decode(PlacementResolution.self, from: Data(withId.utf8))
        XCTAssertEqual(decoded.decisionId, "dec_1")
        let again = try JSONDecoder().decode(
            PlacementResolution.self, from: try JSONEncoder().encode(decoded))
        XCTAssertEqual(again, decoded)
    }

    func testPaywallBeaconsCarryDecisionFieldsOnlyWhenGiven() async throws {
        StubProtocol.respond(containing: "/v1/paywalls/viewed", status: 200, body: "{}")
        StubProtocol.respond(containing: "/v1/paywalls/closed", status: 200, body: "{}")
        StubProtocol.respond(
            containing: "/v1/paywalls/events", status: 200, body: Self.batchResults([201]))
        let client = makeClient()

        let shown = await client.logPaywallDisplay(placementKey: "main", paywallId: "pw_1")
        let viewId = try XCTUnwrap(shown)
        var body = try XCTUnwrap(StubProtocol.lastBody(containing: "/v1/paywalls/viewed"))
        for key in ["decisionId", "priceShown", "screenIndex", "blockId", "durationMs"] {
            XCTAssertFalse(body.contains(key), key)
        }

        await client.logPaywallDisplay(
            placementKey: "main", paywallId: "pw_1", decisionId: "dec_1", priceShown: 4.99)
        body = try XCTUnwrap(StubProtocol.lastBody(containing: "/v1/paywalls/viewed"))
        XCTAssertTrue(body.contains(#""decisionId":"dec_1""#), body)
        XCTAssertTrue(body.contains(#""priceShown":4.99"#), body)

        await client.logPaywallClosed(
            viewId: viewId, placementKey: "main", paywallId: "pw_1", decisionId: "dec_1",
            durationMs: 1500)
        body = try XCTUnwrap(StubProtocol.lastBody(containing: "/v1/paywalls/closed"))
        XCTAssertTrue(body.contains(#""durationMs":1500"#), body)
        XCTAssertTrue(body.contains(#""decisionId":"dec_1""#), body)

        await client.logPaywallDisplay(
            placementKey: "main", paywallId: "pw_1", priceShown: -1, screenIndex: -1,
            durationMs: -1)
        body = try XCTUnwrap(StubProtocol.lastBody(containing: "/v1/paywalls/viewed"))
        for key in ["priceShown", "screenIndex", "durationMs"] {
            XCTAssertFalse(body.contains(key), key)
        }

        await client.logPaywallEvent(
            .restore, viewId: viewId, decisionId: "dec_1", screenIndex: 2, blockId: "blk_1")
        await client.logPaywallEvent(.selected, viewId: viewId, eventId: "plain")
        await client.flushEvents()
        let events = try Self.batchEvents(
            try XCTUnwrap(StubProtocol.lastBody(containing: "/v1/paywalls/events")))
        XCTAssertEqual(events[0]["decisionId"], .string("dec_1"))
        XCTAssertEqual(events[0]["screenIndex"], .number(2))
        XCTAssertEqual(events[0]["blockId"], .string("blk_1"))
        XCTAssertNil(events[1]["decisionId"])
        XCTAssertNil(events[1]["durationMs"])
    }

    func testPaywallDisplayCarriesCappedProductsShown() async throws {
        StubProtocol.respond(containing: "/v1/paywalls/viewed", status: 200, body: "{}")
        let client = makeClient()
        func shown() throws -> [JSONValue]? {
            let raw = try XCTUnwrap(StubProtocol.lastBody(containing: "/v1/paywalls/viewed"))
            let obj = try JSONDecoder().decode([String: JSONValue].self, from: Data(raw.utf8))
            guard case .array(let a)? = obj["productsShown"] else { return nil }
            return a
        }

        await client.logPaywallDisplay(placementKey: "main", paywallId: "pw_1")
        XCTAssertNil(try shown())

        await client.logPaywallDisplay(
            placementKey: "main", paywallId: "pw_1",
            productsShown: [
                RevnixPaywallProductShown(
                    productId: "a", priceLabel: "$4.99", amountMinor: 499, currency: "USD"),
                RevnixPaywallProductShown(productId: "b"),
            ])
        let two = try XCTUnwrap(try shown())
        XCTAssertEqual(
            two,
            [
                .object([
                    "productId": .string("a"), "priceLabel": .string("$4.99"),
                    "amountMinor": .number(499), "currency": .string("USD"),
                ]),
                .object(["productId": .string("b")]),
            ])

        let label = String(repeating: "x", count: 80)
        await client.logPaywallDisplay(
            placementKey: "main", paywallId: "pw_1",
            productsShown: (0..<25).map { RevnixPaywallProductShown(productId: "p\($0)", priceLabel: label) })
        let many = try XCTUnwrap(try shown())
        XCTAssertEqual(many.count, 20)
        guard case .object(let first) = many[0] else { return XCTFail("not an object") }
        XCTAssertEqual(first["priceLabel"], .string(String(repeating: "x", count: 64)))
    }

    func testDecisionIdSurvivesThePendingPurchaseQueue() async throws {
        StubProtocol.failWithConnectionError(containing: "/v1/purchases")
        let client = makeClient()
        let input = RegisterPurchaseInput(
            source: .apple, token: "t", productId: "p", transactionId: "x", decisionId: "dec_9")
        do { _ = try await client.registerPurchase(input) } catch {}
        StubProtocol.respond(containing: "/v1/purchases", status: 200, body: Self.purchaseBody)
        let delivered = await client.retryPendingPurchases()
        XCTAssertEqual(delivered, 1)
        XCTAssertTrue(
            try XCTUnwrap(StubProtocol.lastBody(containing: "/v1/purchases"))
                .contains(#""decisionId":"dec_9""#))
    }

    func testIdentifyStoresIdOnFreshInstall() async {
        let storage = MemoryStorage()
        let client = makeClient(storage: storage)
        _ = await client.identify("user_1")
        XCTAssertEqual(storage.get("revnix.customerId"), "user_1")
    }

    func testRegisterPurchaseSendsDecisionIdOnlyWhenGiven() async throws {
        StubProtocol.respond(containing: "/v1/purchases", status: 200, body: Self.purchaseBody)
        let client = makeClient()
        func input(_ decisionId: String?) -> RegisterPurchaseInput {
            RegisterPurchaseInput(
                source: .apple, token: "t", productId: "p", transactionId: "x",
                decisionId: decisionId)
        }
        try await client.registerPurchase(input(nil))
        XCTAssertFalse(
            try XCTUnwrap(StubProtocol.lastBody(containing: "/v1/purchases"))
                .contains("decisionId"))
        try await client.registerPurchase(input("dec_9"))
        XCTAssertTrue(
            try XCTUnwrap(StubProtocol.lastBody(containing: "/v1/purchases"))
                .contains(#""decisionId":"dec_9""#))
    }

    // MARK: - Device attribute contract (REV-268)

    /// Every resolve carries the device facts, base64url-encoded, with the
    /// three SDK-owned fields added: sdkVersion, installedAt, firstOpen.
    func testResolvePlacementSendsDeviceFactsHeader() async throws {
        StubProtocol.respond(
            containing: "/placements", status: 200, body: Self.placementBody)
        let storage = MemoryStorage()
        let fixedNow = Date(timeIntervalSince1970: 1_700_000_000)
        let client = makeClient(now: { fixedNow }, storage: storage)
        _ = try await client.resolvePlacement("main")
        let header = try XCTUnwrap(
            StubProtocol.lastHeader("X-Revnix-Device", containing: "/placements"))
        let facts = try Self.decodeDeviceHeader(header)
        XCTAssertEqual(facts["platform"], .string("ios"))
        XCTAssertEqual(facts["osVersion"], .string("18.1"))
        XCTAssertEqual(facts["appVersion"], .string("1.2.10"))
        XCTAssertEqual(facts["locale"], .string("en_US"))
        XCTAssertEqual(facts["currency"], .string("USD"))
        XCTAssertEqual(facts["storefront"], .string("USA"))
        XCTAssertEqual(facts["model"], .string("iPhone15,3"))
        XCTAssertEqual(facts["sandbox"], .bool(true))
        XCTAssertEqual(facts["sdkVersion"], .string(RevnixClient.sdkVersion))
        XCTAssertEqual(facts["installedAt"], .number(1_700_000_000_000))
        XCTAssertEqual(facts["firstOpen"], .bool(true))
        XCTAssertEqual(storage.get("revnix.installedAt"), "1700000000000")

        // A later session on the same storage: same install date, no longer
        // the first open.
        let later = makeClient(
            now: { fixedNow.addingTimeInterval(2 * 86_400) }, storage: storage)
        _ = try await later.resolvePlacement("main")
        let second = try Self.decodeDeviceHeader(
            try XCTUnwrap(
                StubProtocol.lastHeader("X-Revnix-Device", containing: "/placements")))
        XCTAssertEqual(second["installedAt"], .number(1_700_000_000_000))
        XCTAssertEqual(second["firstOpen"], .bool(false))
    }

    /// `device: nil` sends nothing — the header is absent, not empty.
    func testDeviceFactsCanBeDisabled() async throws {
        StubProtocol.respond(
            containing: "/placements", status: 200, body: Self.placementBody)
        let client = makeClient(device: nil)
        _ = try await client.resolvePlacement("main")
        XCTAssertNil(StubProtocol.lastHeader("X-Revnix-Device", containing: "/placements"))
    }

    /// `detect()` answers from the running process: a platform name, an OS
    /// version and a locale exist on every Apple platform the tests run on.
    func testDetectFillsProcessFacts() {
        let facts = DeviceFacts.detect()
        XCTAssertEqual(facts.platform, DeviceFacts.platformName)
        XCTAssertNotNil(facts.osVersion)
        XCTAssertNotNil(facts.locale)
        XCTAssertNil(facts.storefront, "storefront is StoreKit's, asked lazily")
    }

    /// `experiment` is null when nothing is running, and absent entirely on
    /// older servers — both must decode to nil.
    func testExperimentNullAndAbsentBothDecodeToNil() async throws {
        StubProtocol.respondOnce(
            containing: "/placements", status: 200,
            body: """
                {"status":"ok","placementKey":"main","revision":1,"offering":{"offeringId":"off_1","displayName":"Default","packages":[]},"experiment":null}
                """)
        StubProtocol.respond(containing: "/placements", status: 200, body: Self.placementBody)
        let client = makeClient()
        let nullCase = try await client.resolvePlacement("main")
        XCTAssertNil(nullCase.experiment)
        let absentCase = try await client.resolvePlacement("main")
        XCTAssertNil(absentCase.experiment)
    }

    /// The assignment must survive the offline fallback — attribution from a
    /// cached resolution has to name the same variant that was served.
    func testExperimentRoundTripsThroughThePlacementCache() async throws {
        StubProtocol.respondOnce(
            containing: "/placements", status: 200, body: Self.experimentPlacementBody)
        StubProtocol.failWithConnectionError(containing: "/placements")
        let client = makeClient()
        _ = try await client.resolvePlacement("main")  // cached
        let cached = try await client.resolvePlacement("main")
        XCTAssertEqual(
            cached.experiment,
            PlacementExperiment(key: "summer-pricing", variantId: "var_b"))
    }

    // MARK: - Raw wire passthrough (bridges that render the paywall themselves)

    static let designedPlacementBody = """
        {"status":"ok","placementKey":"main","revision":5,"offering":{"offeringId":"off_3","displayName":"Designed","packages":[{"packageId":"pkg_3","productId":"pro.yearly"}]},"paywall":{"paywallId":"pw_1","name":"Main","config":{"template":"focus","headline":"Unlock","ctaLabel":"Go","blocks":{"version":1,"layout":"flow","blocks":[{"type":"hologram","spin":3}]},"futureField":"kept"}},"experiment":{"key":"summer-pricing","variantId":"var_b"}}
        """

    /// `paywallJSON` / `experimentJSON` are the wire values untouched: a block
    /// type and a config field this SDK does not know survive there, while the
    /// typed `paywall` still decodes beside them.
    func testRawPaywallAndExperimentSurviveBesideTheTypedViews() async throws {
        StubProtocol.respond(
            containing: "/placements", status: 200, body: Self.designedPlacementBody)
        let client = makeClient()
        let resolution = try await client.resolvePlacement("main")

        XCTAssertEqual(resolution.paywall?.paywallId, "pw_1")
        guard case .object(let paywall)? = resolution.paywallJSON,
            case .object(let config)? = paywall["config"],
            case .object(let blocks)? = config["blocks"],
            case .array(let items)? = blocks["blocks"],
            case .object(let item)? = items.first
        else { return XCTFail("paywallJSON should mirror the wire document") }
        XCTAssertEqual(config["futureField"], .string("kept"))
        XCTAssertEqual(item["type"], .string("hologram"))
        XCTAssertEqual(
            resolution.experimentJSON,
            .object(["key": .string("summer-pricing"), "variantId": .string("var_b")]))
    }

    /// The raw copy is what the offline cache stores, so a cached resolution
    /// hands a bridge the same document the live one did.
    func testRawPaywallRoundTripsThroughThePlacementCache() async throws {
        StubProtocol.respondOnce(
            containing: "/placements", status: 200, body: Self.designedPlacementBody)
        StubProtocol.failWithConnectionError(containing: "/placements")
        let client = makeClient()
        let live = try await client.resolvePlacement("main")
        let cached = try await client.resolvePlacement("main")
        XCTAssertEqual(cached.paywallJSON, live.paywallJSON)
        XCTAssertEqual(cached.experimentJSON, live.experimentJSON)
        XCTAssertEqual(cached.paywall, live.paywall)
    }

    /// A paywall the typed model cannot read (here: no `headline` /
    /// `ctaLabel`, and an experiment missing `variantId`) must not fail the
    /// resolution — the offering and the raw copies still arrive, the typed
    /// views are simply nil. Same rule `PaywallConfig` applies to `blocks`.
    func testUntypeablePaywallStillDeliversTheOfferingAndRawCopies() async throws {
        StubProtocol.respond(
            containing: "/placements", status: 200,
            body: """
                {"status":"ok","placementKey":"main","revision":6,"offering":{"offeringId":"off_4","displayName":"Blocks only","packages":[{"packageId":"pkg_4","productId":"pro.weekly"}]},"paywall":{"paywallId":"pw_2","name":"Next","config":{"template":"canvas","blocks":{"version":2,"layout":"grid","blocks":[]}}},"experiment":{"key":"k"}}
                """)
        let client = makeClient()
        let resolution = try await client.resolvePlacement("main")
        XCTAssertEqual(resolution.offering.offeringId, "off_4")
        XCTAssertNil(resolution.paywall)
        XCTAssertNil(resolution.experiment)
        guard case .object(let paywall)? = resolution.paywallJSON else {
            return XCTFail("raw paywall should survive an untypeable config")
        }
        XCTAssertEqual(paywall["paywallId"], .string("pw_2"))
        XCTAssertEqual(resolution.experimentJSON, .object(["key": .string("k")]))
    }

    /// No paywall and no experiment on the wire → both raw copies are nil,
    /// whether the keys are null or missing.
    func testRawCopiesAreNilWhenTheWireHasNone() async throws {
        StubProtocol.respondOnce(
            containing: "/placements", status: 200,
            body: """
                {"status":"ok","placementKey":"main","revision":1,"offering":{"offeringId":"off_1","displayName":"Default","packages":[]},"paywall":null,"experiment":null}
                """)
        StubProtocol.respond(containing: "/placements", status: 200, body: Self.placementBody)
        let client = makeClient()
        let nullCase = try await client.resolvePlacement("main")
        XCTAssertNil(nullCase.paywallJSON)
        XCTAssertNil(nullCase.experimentJSON)
        let absentCase = try await client.resolvePlacement("main")
        XCTAssertNil(absentCase.paywallJSON)
        XCTAssertNil(absentCase.experimentJSON)
    }

    static func batchResults(_ statuses: [Int]) -> String {
        #"{"results":["# + statuses.map { #"{"status":\#($0)}"# }.joined(separator: ",") + "]}"
    }

    static func batchEvents(_ body: String) throws -> [[String: JSONValue]] {
        try XCTUnwrap(
            JSONDecoder().decode([String: [[String: JSONValue]]].self, from: Data(body.utf8))["events"])
    }

    static func queuedEvents(_ storage: MemoryStorage) throws -> [[String: JSONValue]] {
        guard let raw = storage.get("revnix.eventQueue") else { return [] }
        return try JSONDecoder().decode([[String: JSONValue]].self, from: Data(raw.utf8))
    }

    func testThreeTracksFlushAsOneBatchPost() async throws {
        StubProtocol.respond(
            containing: "/v1/events", status: 200, body: Self.batchResults([201, 201, 201]))
        let storage = MemoryStorage()
        let client = makeClient(storage: storage)
        for name in ["a", "b", "c"] { await client.track(name) }
        try await waitUntil { (try? Self.queuedEvents(storage).count) == 3 }

        await client.flushEvents()

        XCTAssertEqual(StubProtocol.requestCount(containing: "/v1/events"), 1)
        let events = try Self.batchEvents(
            try XCTUnwrap(StubProtocol.lastBody(containing: "/v1/events")))
        XCTAssertEqual(events.map { $0["event"] }, [.string("a"), .string("b"), .string("c")])
        XCTAssertNil(storage.get("revnix.eventQueue"))
    }

    func testPaywallEventsQueueWithAnEventIdAndFlushToTheirOwnRoute() async throws {
        StubProtocol.respond(
            containing: "/v1/paywalls/events", status: 200, body: Self.batchResults([201]))
        let client = makeClient()
        await client.logPaywallEvent(.restore, viewId: "view_1", placementKey: "main")
        XCTAssertEqual(StubProtocol.requestCount(containing: "/v1/paywalls/events"), 0)

        await client.flushEvents()

        let events = try Self.batchEvents(
            try XCTUnwrap(StubProtocol.lastBody(containing: "/v1/paywalls/events")))
        XCTAssertEqual(events.count, 1)
        XCTAssertEqual(events.first?["event"], .string("restore"))
        XCTAssertEqual(events.first?["eventId"], .string("view_1"))
        XCTAssertEqual(StubProtocol.requestCount(containing: "/v1/events"), 0)
    }

    func testRetryableFailureKeepsEventsAndTheNextFlushAfterTheHoldDelivers() async throws {
        StubProtocol.respond(containing: "/v1/events", status: 503, body: #"{"error":"down"}"#)
        let clock = Clock(start: Date())
        let storage = MemoryStorage()
        let client = makeClient(now: { clock.now() }, storage: storage)
        await client.track("a")
        await client.track("b")

        await client.flushEvents()
        XCTAssertEqual(StubProtocol.requestCount(containing: "/v1/events"), 1)
        try await waitUntil { (try? Self.queuedEvents(storage).count) == 2 }

        StubProtocol.respond(
            containing: "/v1/events", status: 200, body: Self.batchResults([201, 201]))
        await client.flushEvents()
        XCTAssertEqual(StubProtocol.requestCount(containing: "/v1/events"), 1, "inside the hold")

        clock.advance(by: 31)
        await client.flushEvents()
        XCTAssertEqual(StubProtocol.requestCount(containing: "/v1/events"), 2)
        let events = try Self.batchEvents(
            try XCTUnwrap(StubProtocol.lastBody(containing: "/v1/events")))
        XCTAssertEqual(events.map { $0["event"] }, [.string("a"), .string("b")])
        XCTAssertNil(storage.get("revnix.eventQueue"))
    }

    func testANonJSONSuccessKeepsTheEvents() async throws {
        StubProtocol.respond(containing: "/v1/events", status: 200, body: "<html>login</html>")
        let storage = MemoryStorage()
        let client = makeClient(storage: storage)
        await client.track("a")

        await client.flushEvents()
        XCTAssertEqual(StubProtocol.requestCount(containing: "/v1/events"), 1)
        try await waitUntil { (try? Self.queuedEvents(storage).count) == 1 }
    }

    func testAFlushTriggeredInsideTheHoldRunsWhenTheHoldEnds() async throws {
        StubProtocol.respond(containing: "/v1/events", status: 503, body: #"{"error":"down"}"#)
        let clock = Clock(start: Date())
        let storage = MemoryStorage()
        storage.set(
            "revnix.eventQueue",
            #"[{"path":"/v1/events","body":{"eventId":"e0","event":"seed"}}]"#)
        let diagnostics = Recorder()
        let client = makeClient(
            now: { clock.now() }, storage: storage,
            onDiagnostic: { diagnostics.record($0.message) })
        try await waitUntil { diagnostics.values.contains { $0.hasPrefix("kept") } }

        StubProtocol.respond(
            containing: "/v1/events", status: 200, body: Self.batchResults([201]))
        clock.advance(by: 29.7)
        await client.flushEvents()
        XCTAssertEqual(StubProtocol.requestCount(containing: "/v1/events"), 1, "inside the hold")
        clock.advance(by: 1)

        try await waitUntil { storage.get("revnix.eventQueue") == nil }
        XCTAssertEqual(StubProtocol.requestCount(containing: "/v1/events"), 2)
    }

    func testARejectedItemIsDroppedWithADiagnosticAndTheRestAreRemoved() async throws {
        StubProtocol.respond(
            containing: "/v1/events", status: 200,
            body: #"{"results":[{"status":201},{"status":400,"error":"bad properties"},{"status":200}]}"#)
        let diagnostics = Recorder()
        let storage = MemoryStorage()
        let client = makeClient(
            storage: storage, onDiagnostic: { diagnostics.record("\($0.op): \($0.message)") })
        for name in ["a", "b", "c"] { await client.track(name, eventId: "id_\(name)") }

        await client.flushEvents()

        XCTAssertNil(storage.get("revnix.eventQueue"))
        let dropped = diagnostics.values.filter { $0.hasPrefix("eventQueue:") }
        XCTAssertEqual(dropped.count, 1, "\(dropped)")
        XCTAssertTrue(dropped.first?.contains("id_b") ?? false, "\(dropped)")
        XCTAssertTrue(dropped.first?.contains("400 bad properties") ?? false, "\(dropped)")
    }

    func testAFullQueueDropsTheOldestEvent() async throws {
        StubProtocol.failWithConnectionError(containing: "/v1/events")
        let storage = MemoryStorage()
        let seeded = (0..<1000).map {
            #"{"path":"/v1/events","body":{"eventId":"e\#($0)","event":"seed"}}"#
        }
        storage.set("revnix.eventQueue", "[" + seeded.joined(separator: ",") + "]")
        let diagnostics = Recorder()
        let client = makeClient(
            storage: storage, onDiagnostic: { diagnostics.record("\($0.op): \($0.message)") })

        await client.track("newest")

        try await waitUntil { storage.get("revnix.eventQueue")?.contains("newest") == true }
        let queued = try Self.queuedEvents(storage)
        XCTAssertEqual(queued.count, 1000)
        guard case .object(let first)? = queued.first?["body"],
            case .object(let last)? = queued.last?["body"]
        else { return XCTFail("queue items should carry a body") }
        XCTAssertEqual(first["eventId"], .string("e1"))
        XCTAssertEqual(last["event"], .string("newest"))
        XCTAssertTrue(diagnostics.values.contains { $0.contains("queue full") })
    }

    func testGoingToTheBackgroundPersistsPendingEventsAtOnce() async throws {
        StubProtocol.failWithConnectionError(containing: "/v1/events")
        let storage = CountingStorage()
        let handler = LifecycleHandler()
        let client = makeClient(
            storage: storage,
            lifecycle: RevnixAppLifecycle { h in
                handler.set(h)
                return { handler.set(nil) }
            })
        try await waitUntil { handler.isSet }
        await client.track("a")
        XCTAssertNil(storage.get("revnix.eventQueue"))

        handler.fire(.background)
        try await Task.sleep(nanoseconds: 200_000_000)
        XCTAssertNotNil(storage.get("revnix.eventQueue"))
    }

    func testABurstOfEventsWritesStorageOnceAndSurvivesIntoANewClient() async throws {
        StubProtocol.failWithConnectionError(containing: "/v1/events")
        let storage = CountingStorage()
        let client = makeClient(storage: storage)
        for i in 0..<50 { await client.track("burst", eventId: "e\(i)") }
        XCTAssertEqual(storage.sets(of: "revnix.eventQueue"), 0)

        try await waitUntil { storage.get("revnix.eventQueue") != nil }
        XCTAssertLessThanOrEqual(storage.sets(of: "revnix.eventQueue"), 2)

        StubProtocol.respond(
            containing: "/v1/events", status: 200,
            body: Self.batchResults(Array(repeating: 201, count: 50)))
        let next = makeClient(storage: storage)
        await next.flushEvents()
        let sent = try Self.batchEvents(
            try XCTUnwrap(StubProtocol.lastBody(containing: "/v1/events")))
        XCTAssertEqual(sent.map { $0["eventId"] }, (0..<50).map { .string("e\($0)") })
        try await waitUntil { storage.get("revnix.eventQueue") == nil }
    }

    static let placementBodyRevision2 = placementBody.replacingOccurrences(
        of: #""revision":1"#, with: #""revision":2"#)

    func testFreshCachedPlacementAnswersWithoutTheNetworkAndRefreshesInTheBackground()
        async throws
    {
        StubProtocol.respond(containing: "/placements", status: 200, body: Self.placementBody)
        let storage = MemoryStorage()
        let client = makeClient(storage: storage, timeout: 5)
        _ = try await client.resolvePlacement("main")

        StubProtocol.hang(containing: "/placements")
        let started = Date()
        let cached = try await client.resolvePlacement("main")
        XCTAssertLessThan(Date().timeIntervalSince(started), 1)
        XCTAssertEqual(cached.revision, 1)

        StubProtocol.respond(
            containing: "/placements", status: 200, body: Self.placementBodyRevision2)
        let stillCached = try await client.resolvePlacement("main")
        XCTAssertEqual(stillCached.revision, 1)
        try await waitUntil {
            storage.get("revnix.placement.main")?.contains(#""revision":2"#) ?? false
        }
        let refreshed = try await client.resolvePlacement("main")
        XCTAssertEqual(refreshed.revision, 2)
    }

    func testARefreshInFlightWhenAttributesChangeIsNotServedCacheFirst() async throws {
        StubProtocol.respond(containing: "/placements", status: 200, body: Self.placementBody)
        StubProtocol.respond(containing: "/attributes", status: 200, body: "{}")
        let clock = Clock(start: Date())
        let storage = MemoryStorage()
        let client = makeClient(now: { clock.now() }, storage: storage)
        _ = try await client.resolvePlacement("main")

        clock.advance(by: 1)
        StubProtocol.respond(
            containing: "/placements", status: 200, body: Self.placementBodyRevision2, delay: 0.3)
        _ = try await client.resolvePlacement("main")
        clock.advance(by: 1)
        try await client.setAttributes(["plan": .string("pro")])
        clock.advance(by: 1)
        try await waitUntil {
            storage.get("revnix.placement.main")?.contains(#""revision":2"#) ?? false
        }

        let revision3 = Self.placementBody.replacingOccurrences(
            of: #""revision":1"#, with: #""revision":3"#)
        StubProtocol.respond(containing: "/placements", status: 200, body: revision3)
        let resolution = try await client.resolvePlacement("main")
        XCTAssertEqual(resolution.revision, 3)
    }

    func testAStaleCachedPlacementGoesToTheNetworkFirst() async throws {
        StubProtocol.respondOnce(containing: "/placements", status: 200, body: Self.placementBody)
        StubProtocol.respond(
            containing: "/placements", status: 200, body: Self.placementBodyRevision2)
        let clock = Clock(start: Date())
        let client = makeClient(now: { clock.now() })
        _ = try await client.resolvePlacement("main")

        clock.advance(by: 25 * 3600)
        let resolution = try await client.resolvePlacement("main")
        XCTAssertEqual(resolution.revision, 2)
        XCTAssertEqual(StubProtocol.requestCount(containing: "/placements"), 2)
    }

    func testPreloadFillsTheCacheSoTheNextResolveSkipsTheNetwork() async throws {
        StubProtocol.respond(containing: "/placements", status: 200, body: Self.placementBody)
        let client = makeClient(timeout: 5)
        await client.preload(["main", "other"])
        XCTAssertEqual(StubProtocol.requestCount(containing: "/placements"), 2)

        StubProtocol.hang(containing: "/placements")
        let started = Date()
        let resolution = try await client.resolvePlacement("main")
        XCTAssertLessThan(Date().timeIntervalSince(started), 1)
        XCTAssertEqual(resolution.offering.offeringId, "off_1")
    }

    func testPaywallImageURLsCollectsOnlyTheFieldsTheRenderersLoad() throws {
        let paywall = try JSONDecoder().decode(
            JSONValue.self,
            from: Data(
                """
                {"config":{"heroImageUrl":"https://cdn.test/hero.png","blocks":{"background":{"color":"#000","image":{"url":"https://cdn.test/bg.png"}},"blocks":[{"type":"image","url":"https://cdn.test/block.png"},{"type":"button","url":"https://cdn.test/not-an-image"},{"type":"stack","children":[{"type":"image","url":"https://cdn.test/nested.png"}]}]}}}
                """.utf8))
        XCTAssertEqual(
            Set(RevnixClient.paywallImageURLs(paywall).map(\.absoluteString)),
            [
                "https://cdn.test/hero.png", "https://cdn.test/bg.png",
                "https://cdn.test/block.png", "https://cdn.test/nested.png",
            ])
    }

    func testPurchaseQueueKeepsTheNewest100() async throws {
        StubProtocol.failWithConnectionError(containing: "/purchases")
        let storage = MemoryStorage()
        let client = makeClient(storage: storage)
        for i in 0...100 {
            _ = try? await client.registerPurchase(
                RegisterPurchaseInput(
                    source: .apple, token: "t\(i)", productId: "pro.monthly",
                    transactionId: "x\(i)"))
        }
        let count = await client.pendingPurchaseCount()
        XCTAssertEqual(count, 100)
        let raw = try XCTUnwrap(storage.get("revnix.pendingPurchases"))
        XCTAssertFalse(raw.contains("apple:t0:x0"))
        XCTAssertTrue(raw.contains("apple:t100:x100"))
    }

    func testQueuedPurchasesOlderThan30DaysAreDroppedAndUnstampedOnesCountAsNew() async throws {
        StubProtocol.failWithConnectionError(containing: "/purchases")
        let clock = Clock(start: Date())
        let nowMs = Int(clock.now().timeIntervalSince1970 * 1000)
        let storage = MemoryStorage()
        storage.set(
            "revnix.pendingPurchases",
            """
            [{"key":"apple:old:1","source":"apple","token":"old","productId":"p","transactionId":"1","queuedAt":\(nowMs - 31 * Self.dayMs)},\
            {"key":"apple:recent:2","source":"apple","token":"recent","productId":"p","transactionId":"2","queuedAt":\(nowMs - Self.dayMs)},\
            {"key":"apple:legacy:3","source":"apple","token":"legacy","productId":"p","transactionId":"3"}]
            """)
        let client = makeClient(now: { clock.now() }, storage: storage)

        let delivered = await client.retryPendingPurchases()
        XCTAssertEqual(delivered, 0)
        XCTAssertEqual(StubProtocol.requestCount(containing: "/purchases"), 2)
        let remaining = await client.pendingPurchaseCount()
        XCTAssertEqual(remaining, 2)
        let raw = try XCTUnwrap(storage.get("revnix.pendingPurchases"))
        XCTAssertFalse(raw.contains("apple:old:1"))
        XCTAssertTrue(raw.contains(#""queuedAt":\#(nowMs)"#), raw)

        clock.advance(by: 31 * 24 * 3600)
        _ = await client.retryPendingPurchases()
        let afterExpiry = await client.pendingPurchaseCount()
        XCTAssertEqual(afterExpiry, 0)
    }

    func testEntitlementsWithACachedSnapshotUseTheShortTimeout() async throws {
        StubProtocol.respond(containing: "/entitlements", status: 200, body: Self.entitlementsBody)
        let client = makeClient(entitlementsTTL: 0)
        _ = try await client.entitlements()
        XCTAssertEqual(StubProtocol.lastTimeout(containing: "/entitlements"), 10)
        _ = try await client.entitlements()
        XCTAssertEqual(StubProtocol.lastTimeout(containing: "/entitlements"), 3)
    }

    // MARK: - Diagnostics (spec: "REV-200 diagnostics")

    func testBackgroundFailureReachesDiagnosticsAndRidesTheNextRequestHeader() async throws {
        let storage = MemoryStorage()
        // A queued purchase from a "previous launch" whose retry will fail.
        storage.set(
            "revnix.pendingPurchases",
            """
            [{"key":"apple:otx-9:tx-9","source":"apple","token":"otx-9","productId":"pro.monthly","transactionId":"tx-9"}]
            """)
        StubProtocol.failWithConnectionError(containing: "/purchases")
        StubProtocol.respond(containing: "/entitlements", status: 200, body: Self.entitlementsBody)

        let events = Recorder()
        let client = makeClient(
            storage: storage, entitlementsTTL: 0,
            onDiagnostic: { events.record($0.op) })

        let delivered = await client.retryPendingPurchases()
        XCTAssertEqual(delivered, 0)
        XCTAssertGreaterThan(events.count, 0)
        // Retryable failure → the item stays queued for the next launch.
        let stillQueued = await client.pendingPurchaseCount()
        XCTAssertEqual(stillQueued, 1)

        // The counter rides the next successful request…
        _ = try await client.entitlements()
        let header = StubProtocol.lastHeader(
            "X-Revnix-Bg-Failures", containing: "/entitlements")
        XCTAssertNotNil(header)
        XCTAssertGreaterThan(Int(header ?? "0") ?? 0, 0)

        // …and is cleared once delivered.
        _ = try await client.entitlements()
        let cleared = StubProtocol.lastHeader(
            "X-Revnix-Bg-Failures", containing: "/entitlements")
        XCTAssertNil(cleared)
    }

    /// The JS spec asserts a throwing `onDiagnostic` cannot take the SDK down.
    /// A Swift diagnostic closure is non-throwing, so that failure mode is
    /// structurally impossible here; what remains testable is that installing
    /// a handler never swallows or alters the error the caller sees.
    func testDiagnosticHandlerNeverMasksTheUnderlyingError() async throws {
        StubProtocol.failWithConnectionError(containing: "/entitlements")
        let events = Recorder()
        let client = makeClient(onDiagnostic: { events.record($0.op) })
        do {
            _ = try await client.entitlements()
            XCTFail("expected RevnixError.network")
        } catch let err as RevnixError {
            guard case .network = err else {
                return XCTFail("expected .network, got \(err)")
            }
        }
    }

    func testDeferredDeepLinkFiresOnceWithURLAndMatch() async throws {
        StubProtocol.respond(
            containing: "/installs", status: 200,
            body: #"{"deferredDeepLink":{"url":"https://example.com/offer","match":"probabilistic"}}"#)
        let events = Recorder()
        let client = makeClient(
            onDeferredDeepLink: { url, match in
                events.record("\(url.absoluteString)|\(match.rawValue)")
            })
        await client.registerInstall()
        XCTAssertEqual(events.count, 1)
        XCTAssertEqual(events.values.first, "https://example.com/offer|probabilistic")
    }

    func testSecondInstallReportAfterLogoutDoesNotRefireTheCallback() async throws {
        StubProtocol.respond(
            containing: "/installs", status: 200,
            body: #"{"deferredDeepLink":{"url":"https://example.com/offer","match":"exact"}}"#)
        let storage = MemoryStorage()
        let events = Recorder()
        let client = makeClient(
            storage: storage, onDeferredDeepLink: { _, _ in events.record("fired") })
        await client.registerInstall()
        _ = await client.logout()
        await client.registerInstall()
        XCTAssertEqual(events.count, 1)
    }

    func testHandlerNotCalledWhenLinkArrivesOnlyOnASecondReportAfterLogout() async throws {
        StubProtocol.respondOnce(containing: "/installs", status: 200, body: "{}")
        StubProtocol.respond(
            containing: "/installs", status: 200,
            body: #"{"deferredDeepLink":{"url":"https://example.com/offer","match":"probabilistic"}}"#)
        let events = Recorder()
        let client = makeClient(onDeferredDeepLink: { _, _ in events.record("fired") })
        await client.registerInstall()
        _ = await client.logout()
        await client.registerInstall()
        XCTAssertEqual(events.count, 0)
    }

    func testRegisterInstallDefaultsPlatformWhenNotPassed() async throws {
        StubProtocol.respond(containing: "/installs", status: 200, body: "{}")
        let client = makeClient()
        await client.registerInstall()
        let body = try XCTUnwrap(StubProtocol.lastBody(containing: "/installs"))
        XCTAssertTrue(body.contains(#""platform":"\#(DeviceFacts.platformName)""#), body)
    }

    func testDeviceIntegrityDefaultOmitsTheField() async throws {
        StubProtocol.respond(containing: "/installs", status: 200, body: "{}")
        let client = makeClient()
        await client.registerInstall()
        let body = try XCTUnwrap(StubProtocol.lastBody(containing: "/installs"))
        XCTAssertFalse(body.contains("integrity"), body)
    }

    func testDeviceIntegrityEnabledButUnsupportedHostStillOmitsTheField() async throws {
        StubProtocol.respond(containing: "/installs", status: 200, body: "{}")
        let events = Recorder()
        let client = makeClient(
            onDiagnostic: { events.record($0.op) }, deviceIntegrity: true)
        await client.registerInstall()
        let body = try XCTUnwrap(StubProtocol.lastBody(containing: "/installs"))
        XCTAssertFalse(body.contains("integrity"), body)
        XCTAssertTrue(events.values.contains("deviceIntegrity"), events.values.description)
    }

    func testDeviceIntegrityEnabledButUnsupportedHostLeavesTheAppleSearchAdsInstallWithoutIt()
        async throws
    {
        StubProtocol.respond(containing: "/installs", status: 200, body: "{}")
        let client = makeClient(deviceIntegrity: true)
        await client.collectAppleSearchAdsAttribution(tokenOverride: { "tok_abc" })
        let body = try XCTUnwrap(StubProtocol.lastBody(containing: "/installs"))
        XCTAssertFalse(body.contains("integrity"), body)
    }

    func testDeviceIntegrityEnabledButUnsupportedHostLeavesSetAttributionWithoutIt() async throws {
        StubProtocol.respond(containing: "/v1/attribution", status: 200, body: "{}")
        let client = makeClient(deviceIntegrity: true)
        await client.setAttribution(provider: "adjust", network: "Facebook Installs")
        let body = try XCTUnwrap(StubProtocol.lastBody(containing: "/v1/attribution"))
        XCTAssertFalse(body.contains("integrity"), body)
    }

    // MARK: - Reinstall device key (MS2)

    /// The Keychain-backed deviceKey rides on the install body but never on
    /// the per-resolve X-Revnix-Device header.
    func testRegisterInstallSendsDeviceKeyInBodyButNotInTheDeviceHeader() async throws {
        StubProtocol.respond(containing: "/installs", status: 200, body: "{}")
        var device = Self.fixedDevice
        device.deviceKey = "dk_test"
        let client = makeClient(device: device)
        await client.registerInstall()
        let body = try XCTUnwrap(StubProtocol.lastBody(containing: "/installs"))
        XCTAssertTrue(body.contains(#""deviceKey":"dk_test""#), body)
        let header = try XCTUnwrap(
            StubProtocol.lastHeader("X-Revnix-Device", containing: "/installs"))
        let facts = try Self.decodeDeviceHeader(header)
        XCTAssertNil(facts["deviceKey"])
    }

    func testRegisterInstallWithoutADeviceKeyOmitsTheField() async throws {
        StubProtocol.respond(containing: "/installs", status: 200, body: "{}")
        let client = makeClient(device: Self.fixedDevice)
        await client.registerInstall()
        let body = try XCTUnwrap(StubProtocol.lastBody(containing: "/installs"))
        XCTAssertFalse(body.contains("deviceKey"), body)
    }

    func testAppleSearchAdsInstallPostAlsoCarriesTheDeviceKey() async throws {
        StubProtocol.respond(
            containing: "/installs", status: 200, body: #"{"appleAttribution":"resolved"}"#)
        var device = Self.fixedDevice
        device.deviceKey = "dk_test"
        let client = makeClient(device: device)
        await client.collectAppleSearchAdsAttribution(tokenOverride: { "tok_abc" })
        let body = try XCTUnwrap(StubProtocol.lastBody(containing: "/installs"))
        XCTAssertTrue(body.contains(#""deviceKey":"dk_test""#), body)
    }

    func testKeychainDeviceKeyMintsOnceAndIsStableAcrossReads() throws {
        let first = DeviceFacts.keychainDeviceKey()
        try XCTSkipIf(first == nil, "no Keychain access in this test runner")
        XCTAssertEqual(first, DeviceFacts.keychainDeviceKey())
    }

    func testNoDeferredDeepLinkOnTheWireNeverCallsTheHandler() async throws {
        StubProtocol.respond(containing: "/installs", status: 200, body: "{}")
        let events = Recorder()
        let client = makeClient(onDeferredDeepLink: { _, _ in events.record("fired") })
        await client.registerInstall()
        XCTAssertEqual(events.count, 0)
    }

    func testResolveDeepLinkUnwrapsAClickTrackingURL() async throws {
        StubProtocol.respond(
            containing: "/links/resolve", status: 200,
            body: #"{"url":"com.voigu.app://promo?utm_source=x","hops":2}"#)
        let client = makeClient()
        let resolved = await client.resolveDeepLink(
            URL(string: "https://click.mailchimp.com/track/abc")!)
        XCTAssertEqual(resolved.absoluteString, "com.voigu.app://promo?utm_source=x")
        let path = try XCTUnwrap(StubProtocol.lastPath(containing: "/links/resolve"))
        XCTAssertEqual(
            path, "/v1/links/resolve?url=https%3A%2F%2Fclick.mailchimp.com%2Ftrack%2Fabc")
    }

    func testResolveDeepLinkFallsBackToInputOnTransportFailure() async throws {
        StubProtocol.failWithConnectionError(containing: "/links/resolve")
        let client = makeClient()
        let input = URL(string: "https://click.mailchimp.com/track/abc")!
        let resolved = await client.resolveDeepLink(input)
        XCTAssertEqual(resolved, input)
    }

    func testResolveDeepLinkSkipsTheRequestForANonHTTPScheme() async throws {
        let client = makeClient()
        let input = URL(string: "com.voigu.app://promo")!
        let resolved = await client.resolveDeepLink(input)
        XCTAssertEqual(resolved, input)
        XCTAssertEqual(StubProtocol.requestCount(containing: "/links/resolve"), 0)
    }

    func testResolveDeepLinkSkipsTheRequestForAnOversizedURL() async throws {
        let client = makeClient()
        let input = URL(string: "https://example.com/" + String(repeating: "a", count: 1025))!
        let resolved = await client.resolveDeepLink(input)
        XCTAssertEqual(resolved, input)
        XCTAssertEqual(StubProtocol.requestCount(containing: "/links/resolve"), 0)
    }

    func testNoHandlerConfiguredNeverCrashes() async throws {
        StubProtocol.respond(
            containing: "/installs", status: 200,
            body: #"{"deferredDeepLink":{"url":"https://example.com/offer","match":"probabilistic"}}"#)
        let client = makeClient()
        await client.registerInstall()
    }

    func testLastDeepLinkIsNilBeforeAnyLinkArrives() async throws {
        let client = makeClient()
        let last = await client.lastDeepLink()
        XCTAssertNil(last)
    }

    func testHandleDeepLinkStoresTheFullURLAndReceivedAt() async throws {
        StubProtocol.respond(
            containing: "/v1/placements/triggered", status: 200,
            body: PreviewTests.triggerBody(placement: "deeplink_open"))
        let clock = Clock(start: Date(timeIntervalSince1970: 1_700_000_000))
        let client = makeClient(now: clock.now)
        let url = URL(string: "https://example.com/promo?utm_source=ig&" + String(repeating: "a", count: 2000))!

        await client.handleDeepLink(url)

        let stored = await client.lastDeepLink()
        let last = try XCTUnwrap(stored)
        XCTAssertEqual(last.url, url)
        XCTAssertEqual(last.receivedAt.timeIntervalSince1970, 1_700_000_000)
    }

    func testALaterDeepLinkOverwritesTheEarlierOne() async throws {
        StubProtocol.respond(
            containing: "/v1/placements/triggered", status: 200,
            body: PreviewTests.triggerBody(placement: "deeplink_open"))
        let client = makeClient()
        await client.handleDeepLink(URL(string: "https://example.com/first")!)
        await client.handleDeepLink(URL(string: "https://example.com/second")!)

        let last = await client.lastDeepLink()
        XCTAssertEqual(last?.url.absoluteString, "https://example.com/second")
    }

    func testAPreviewLinkIsNeverStoredAsTheLastDeepLink() async throws {
        StubProtocol.respond(
            containing: "/v1/paywalls/preview/\(PreviewTests.token)", status: 200,
            body: PreviewTests.previewBody)
        let client = makeClient()
        await client.handleDeepLink(PreviewTests.previewURL)

        let last = await client.lastDeepLink()
        XCTAssertNil(last)
    }

    func testADeliveredDeferredDeepLinkIsStoredAsTheLastDeepLink() async throws {
        StubProtocol.respond(
            containing: "/installs", status: 200,
            body: #"{"deferredDeepLink":{"url":"https://example.com/offer","match":"probabilistic"}}"#)
        let client = makeClient(onDeferredDeepLink: { _, _ in })
        await client.registerInstall()

        let last = await client.lastDeepLink()
        XCTAssertEqual(last?.url.absoluteString, "https://example.com/offer")
    }

    func testMalformedStoredLastDeepLinkReadsAsNil() async throws {
        let storage = MemoryStorage()
        storage.set("revnix.lastDeepLink", "not json")
        let client = makeClient(storage: storage)

        let last = await client.lastDeepLink()
        XCTAssertNil(last)
    }

    func testMalformedDeferredDeepLinkIsIgnoredWithoutFailingTheInstallReport() async throws {
        StubProtocol.respond(
            containing: "/installs", status: 200,
            body: #"{"deferredDeepLink":{"url":"https://example.com/offer","match":"fuzzy"}}"#)
        let storage = MemoryStorage()
        let events = Recorder()
        let client = makeClient(storage: storage, onDeferredDeepLink: { _, _ in events.record("fired") })
        await client.registerInstall()
        XCTAssertEqual(events.count, 0)
        let cid = storage.get("revnix.customerId") ?? ""
        XCTAssertNotNil(storage.get("revnix.installReported.\(cid)"))
    }

    func testResolvedAppleAttributionLatchesAndSkipsASecondRequest() async throws {
        StubProtocol.respond(
            containing: "/installs", status: 200, body: #"{"appleAttribution":"resolved"}"#)
        let client = makeClient()
        await client.collectAppleSearchAdsAttribution(tokenOverride: { "tok_abc" })
        XCTAssertEqual(StubProtocol.requestCount(containing: "/installs"), 1)
        await client.collectAppleSearchAdsAttribution(tokenOverride: { "tok_abc" })
        XCTAssertEqual(StubProtocol.requestCount(containing: "/installs"), 1)
    }

    func testOrganicAppleAttributionLatchesAndSkipsASecondRequest() async throws {
        StubProtocol.respond(
            containing: "/installs", status: 200, body: #"{"appleAttribution":"organic"}"#)
        let client = makeClient()
        await client.collectAppleSearchAdsAttribution(tokenOverride: { "tok_abc" })
        XCTAssertEqual(StubProtocol.requestCount(containing: "/installs"), 1)
        await client.collectAppleSearchAdsAttribution(tokenOverride: { "tok_abc" })
        XCTAssertEqual(StubProtocol.requestCount(containing: "/installs"), 1)
    }

    func testPendingAppleAttributionDoesNotLatchAndRetriesOnTheNextCall() async throws {
        StubProtocol.respond(
            containing: "/installs", status: 200, body: #"{"appleAttribution":"pending"}"#)
        let client = makeClient()
        await client.collectAppleSearchAdsAttribution(tokenOverride: { "tok_abc" })
        XCTAssertEqual(StubProtocol.requestCount(containing: "/installs"), 1)
        await client.collectAppleSearchAdsAttribution(tokenOverride: { "tok_abc" })
        XCTAssertEqual(StubProtocol.requestCount(containing: "/installs"), 2)
    }

    func testAnInstallOlderThan24HoursLatchesWithoutARequest() async throws {
        let storage = MemoryStorage()
        storage.set("revnix.installedAt", "1000")
        let clock = Clock(start: Date(timeIntervalSince1970: 2 * 24 * 3600))
        let client = makeClient(now: clock.now, storage: storage)
        await client.collectAppleSearchAdsAttribution(tokenOverride: { "tok_abc" })
        XCTAssertEqual(StubProtocol.requestCount(containing: "/installs"), 0)
        let cid = storage.get("revnix.customerId") ?? ""
        XCTAssertNotNil(storage.get("revnix.appleSearchAds.\(cid)"))
    }

    func testRequestBodyCarriesCustomerIdAndAttributionToken() async throws {
        StubProtocol.respond(
            containing: "/installs", status: 200, body: #"{"appleAttribution":"pending"}"#)
        let storage = MemoryStorage()
        let client = makeClient(storage: storage)
        await client.collectAppleSearchAdsAttribution(tokenOverride: { "tok_abc" })
        let body = try XCTUnwrap(StubProtocol.lastBody(containing: "/installs"))
        let cid = storage.get("revnix.customerId") ?? ""
        XCTAssertTrue(body.contains(#""customerId":"\#(cid)""#), body)
        XCTAssertTrue(body.contains(#""attributionToken":"tok_abc""#), body)
    }

    func testAnEmptyTokenDoesNotLatch() async throws {
        let storage = MemoryStorage()
        let client = makeClient(storage: storage)
        await client.collectAppleSearchAdsAttribution(tokenOverride: { "" })
        XCTAssertEqual(StubProtocol.requestCount(containing: "/installs"), 0)
        let cid = storage.get("revnix.customerId") ?? ""
        XCTAssertNil(storage.get("revnix.appleSearchAds.\(cid)"))
    }

    func testAnOversizedTokenLatchesWithoutARequest() async throws {
        let client = makeClient()
        await client.collectAppleSearchAdsAttribution(
            tokenOverride: { String(repeating: "a", count: 2049) })
        XCTAssertEqual(StubProtocol.requestCount(containing: "/installs"), 0)
    }

    func testAThrowingTokenProviderDoesNotLatch() async throws {
        struct TokenError: Error {}
        let storage = MemoryStorage()
        let client = makeClient(storage: storage)
        await client.collectAppleSearchAdsAttribution(tokenOverride: { throw TokenError() })
        XCTAssertEqual(StubProtocol.requestCount(containing: "/installs"), 0)
        await client.collectAppleSearchAdsAttribution(tokenOverride: { throw TokenError() })
        XCTAssertEqual(StubProtocol.requestCount(containing: "/installs"), 0)
        let cid = storage.get("revnix.customerId") ?? ""
        XCTAssertNil(storage.get("revnix.appleSearchAds.\(cid)"))
    }

    func testLogAdRevenueSendsPathMethodAndBodyKeys() async throws {
        StubProtocol.respond(containing: "/v1/ad-revenue", status: 200, body: "{}")
        let client = makeClient()
        await client.logAdRevenue(
            revenue: 0.0032, currency: "USD", network: "admob", mediation: "applovin_max",
            adUnit: "unit_1", placement: "interstitial_1", format: "interstitial",
            eventId: "evt_1")
        let path = try XCTUnwrap(StubProtocol.lastPath(containing: "/v1/ad-revenue"))
        XCTAssertEqual(path, "/v1/ad-revenue")
        let method = try XCTUnwrap(StubProtocol.lastMethod(containing: "/v1/ad-revenue"))
        XCTAssertEqual(method, "POST")
        let body = try XCTUnwrap(StubProtocol.lastBody(containing: "/v1/ad-revenue"))
        XCTAssertTrue(body.contains(#""revenue":0.0032"#), body)
        XCTAssertTrue(body.contains(#""currency":"USD""#), body)
        XCTAssertTrue(body.contains(#""network":"admob""#), body)
        XCTAssertTrue(body.contains(#""mediation":"applovin_max""#), body)
        XCTAssertTrue(body.contains(#""adUnit":"unit_1""#), body)
        XCTAssertTrue(body.contains(#""placement":"interstitial_1""#), body)
        XCTAssertTrue(body.contains(#""format":"interstitial""#), body)
        XCTAssertTrue(body.contains(#""eventId":"evt_1""#), body)
    }

    func testLogAdRevenueWithZeroRevenueSendsNoRequest() async throws {
        let client = makeClient()
        await client.logAdRevenue(revenue: 0, currency: "USD")
        XCTAssertEqual(StubProtocol.requestCount(containing: "/v1/ad-revenue"), 0)
    }

    func testTrackSendsPathMethodAndBodyKeys() async throws {
        StubProtocol.respond(containing: "/v1/events", status: 200, body: "{}")
        let client = makeClient()
        await client.track("level_up", properties: ["level": .number(5), "premium": .bool(true)])
        XCTAssertEqual(StubProtocol.requestCount(containing: "/v1/events"), 0)
        await client.flushEvents()
        let path = try XCTUnwrap(StubProtocol.lastPath(containing: "/v1/events"))
        XCTAssertEqual(path, "/v1/events")
        let method = try XCTUnwrap(StubProtocol.lastMethod(containing: "/v1/events"))
        XCTAssertEqual(method, "POST")
        let body = try XCTUnwrap(StubProtocol.lastBody(containing: "/v1/events"))
        XCTAssertTrue(body.hasPrefix(#"{"events":[{"#), body)
        XCTAssertTrue(body.contains(#""event":"level_up""#), body)
        XCTAssertTrue(body.contains(#""level":5"#), body)
        XCTAssertTrue(body.contains(#""premium":true"#), body)
        XCTAssertTrue(body.contains(#""eventId":""#), body)
        XCTAssertTrue(body.contains(#""customerId":""#), body)
    }

    func testTrackWithInvalidEventNameSendsNoRequest() async throws {
        let client = makeClient()
        await client.track("Level Up")
        XCTAssertEqual(StubProtocol.requestCount(containing: "/v1/events"), 0)
    }

    func testSetAttributionSendsPathMethodAndBodyKeys() async throws {
        StubProtocol.respond(containing: "/v1/attribution", status: 200, body: "{}")
        let client = makeClient()
        await client.setAttribution(
            provider: "adjust", network: "Facebook Installs", campaign: "summer_sale")
        let path = try XCTUnwrap(StubProtocol.lastPath(containing: "/v1/attribution"))
        XCTAssertEqual(path, "/v1/attribution")
        let method = try XCTUnwrap(StubProtocol.lastMethod(containing: "/v1/attribution"))
        XCTAssertEqual(method, "POST")
        let body = try XCTUnwrap(StubProtocol.lastBody(containing: "/v1/attribution"))
        XCTAssertTrue(body.contains(#""provider":"adjust""#), body)
        XCTAssertTrue(body.contains(#""network":"Facebook Installs""#), body)
        XCTAssertTrue(body.contains(#""campaign":"summer_sale""#), body)
        XCTAssertFalse(body.contains(#""adGroup""#), body)
        XCTAssertFalse(body.contains(#""creative""#), body)
    }

    func testSetAttributionRepeatSendsNothingButAChangedPayloadSendsAgain() async throws {
        StubProtocol.respond(containing: "/v1/attribution", status: 200, body: "{}")
        let client = makeClient()
        await client.setAttribution(provider: "adjust", network: "Facebook Installs")
        XCTAssertEqual(StubProtocol.requestCount(containing: "/v1/attribution"), 1)

        await client.setAttribution(provider: "adjust", network: "Facebook Installs")
        XCTAssertEqual(StubProtocol.requestCount(containing: "/v1/attribution"), 1)

        await client.setAttribution(provider: "adjust", network: "Google Installs")
        XCTAssertEqual(StubProtocol.requestCount(containing: "/v1/attribution"), 2)
    }

    func testSetPushTokenSendsPathMethodAndBodyKeysThenSkipsARepeat() async throws {
        StubProtocol.respond(containing: "/v1/push-token", status: 200, body: "{}")
        let client = makeClient()
        await client.setPushToken("abc123")
        let path = try XCTUnwrap(StubProtocol.lastPath(containing: "/v1/push-token"))
        XCTAssertEqual(path, "/v1/push-token")
        let method = try XCTUnwrap(StubProtocol.lastMethod(containing: "/v1/push-token"))
        XCTAssertEqual(method, "POST")
        let body = try XCTUnwrap(StubProtocol.lastBody(containing: "/v1/push-token"))
        XCTAssertTrue(body.contains(#""platform":"ios""#), body)
        XCTAssertTrue(body.contains(#""token":"abc123""#), body)
        XCTAssertEqual(StubProtocol.requestCount(containing: "/v1/push-token"), 1)

        await client.setPushToken("abc123")
        XCTAssertEqual(StubProtocol.requestCount(containing: "/v1/push-token"), 1)

        await client.setPushToken("def456")
        XCTAssertEqual(StubProtocol.requestCount(containing: "/v1/push-token"), 2)

        _ = await client.logout()
        await client.setPushToken("def456")
        XCTAssertEqual(StubProtocol.requestCount(containing: "/v1/push-token"), 3)
    }

    func testCheckoutPostsBodyWithCurrentCustomerAndReturnsUrl() async throws {
        StubProtocol.respond(
            containing: "/v1/checkout", status: 200,
            body: #"{"url":"https://checkout.stripe.com/c/pay/cs_1"}"#)
        let client = makeClient()
        let cid = await client.customerId()
        let url = try await client.checkout(
            productId: "pro_monthly",
            successURL: URL(string: "https://example.com/ok")!,
            cancelURL: URL(string: "https://example.com/no")!)
        XCTAssertEqual(url.absoluteString, "https://checkout.stripe.com/c/pay/cs_1")
        XCTAssertEqual(StubProtocol.lastPath(containing: "/v1/checkout"), "/v1/checkout")
        XCTAssertEqual(StubProtocol.lastMethod(containing: "/v1/checkout"), "POST")
        let body = try XCTUnwrap(StubProtocol.lastBody(containing: "/v1/checkout"))
        let json = try XCTUnwrap(
            JSONSerialization.jsonObject(with: Data(body.utf8)) as? [String: String])
        XCTAssertEqual(
            json,
            [
                "customerId": cid, "productId": "pro_monthly",
                "successUrl": "https://example.com/ok",
                "cancelUrl": "https://example.com/no",
            ])
    }

    func testCheckoutRefusesEmptyProductIdBeforeAnyRequest() async throws {
        let client = makeClient()
        do {
            _ = try await client.checkout(
                productId: "",
                successURL: URL(string: "https://example.com/ok")!,
                cancelURL: URL(string: "https://example.com/no")!)
            XCTFail("expected an error")
        } catch let error as RevnixError {
            XCTAssertEqual(error, .invalid(400, "productId, successURL and cancelURL are required"))
        }
        XCTAssertEqual(StubProtocol.requestCount(containing: "/v1/checkout"), 0)
    }

    func testCheckoutSurfacesA409WithTheServerMessage() async throws {
        StubProtocol.respond(
            containing: "/v1/checkout", status: 409,
            body: #"{"error":"This customer already has this plan.","requestId":"r1"}"#)
        let client = makeClient()
        do {
            _ = try await client.checkout(
                productId: "pro_monthly",
                successURL: URL(string: "https://example.com/ok")!,
                cancelURL: URL(string: "https://example.com/no")!)
            XCTFail("expected an error")
        } catch let error as RevnixError {
            XCTAssertEqual(error, .purchaseBlocked("This customer already has this plan."))
        }
    }

    static let webCode = "rvx_web_" + String(repeating: "a1", count: 16)

    func testRedeemWebPurchasePostsTheCodeFromTheOpeningLink() async throws {
        StubProtocol.respond(
            containing: "/v1/web-purchases/redeem", status: 200,
            body: #"{"customerId":"rvx_anon_x","redeemed":true}"#)
        let client = makeClient(readYourWritesDelays: [])
        let cid = await client.customerId()
        let redeemed = try await client.redeemWebPurchase(
            "northwind://open?revnix_web=\(Self.webCode)")
        XCTAssertTrue(redeemed)
        XCTAssertEqual(StubProtocol.lastMethod(containing: "/v1/web-purchases/redeem"), "POST")
        let body = try XCTUnwrap(StubProtocol.lastBody(containing: "/v1/web-purchases/redeem"))
        let json = try XCTUnwrap(
            JSONSerialization.jsonObject(with: Data(body.utf8)) as? [String: String])
        XCTAssertEqual(json, ["customerId": cid, "code": Self.webCode])
    }

    func testRedeemWebPurchaseReadsABareOrEncodedCode() {
        XCTAssertEqual(RevnixClient.webPurchaseCode(" \(Self.webCode) "), Self.webCode)
        let encoded = Self.webCode.replacingOccurrences(of: "_", with: "%5F")
        XCTAssertEqual(
            RevnixClient.webPurchaseCode("https://a.test/o#revnix_web=\(encoded)"), Self.webCode)
        XCTAssertEqual(
            RevnixClient.webPurchaseCode("myapp://open?x=1&revnix_web=\(Self.webCode)&y=2"),
            Self.webCode)
    }

    func testRedeemWebPurchaseWithoutACodeIsFalseAndSendsNothing() async throws {
        let client = makeClient()
        for input in [
            "northwind://open", "northwind://open?revnix_web=cust-1",
            "northwind://open?revnix_web=%E0%A4", "", "rvx_anon_1",
        ] {
            let redeemed = try await client.redeemWebPurchase(input)
            XCTAssertFalse(redeemed, input)
        }
        XCTAssertEqual(StubProtocol.requestCount(containing: "/v1/web-purchases/redeem"), 0)
    }

    func testRedeemWebPurchaseAdoptsTheServersCanonicalId() async throws {
        StubProtocol.respond(
            containing: "/v1/web-purchases/redeem", status: 200,
            body: #"{"customerId":"user-42","redeemed":false}"#)
        let client = makeClient(readYourWritesDelays: [])
        _ = await client.customerId()
        _ = try await client.redeemWebPurchase(Self.webCode)
        let adopted = await client.customerId()
        XCTAssertEqual(adopted, "user-42")
    }

    func testRedeemWebPurchaseSurfacesA409AndKeepsTheCustomer() async throws {
        StubProtocol.respond(
            containing: "/v1/web-purchases/redeem", status: 409,
            body: #"{"error":"This web purchase is already linked to another account."}"#)
        let client = makeClient(readYourWritesDelays: [0.001])
        let before = await client.customerId()
        do {
            _ = try await client.redeemWebPurchase(Self.webCode)
            XCTFail("expected an error")
        } catch let error as RevnixError {
            XCTAssertEqual(
                error, .purchaseBlocked("This web purchase is already linked to another account."))
        }
        XCTAssertEqual(StubProtocol.requestCount(containing: "/v1/web-purchases/redeem"), 1)
        let after = await client.customerId()
        XCTAssertEqual(after, before)
    }

    func testRedeemWebPurchaseRetriesA404OnTheDelaysThenThrows() async throws {
        let notYet = #"{"error":"No web purchase was found for this code."}"#
        StubProtocol.respondOnce(containing: "/v1/web-purchases/redeem", status: 404, body: notYet)
        StubProtocol.respond(
            containing: "/v1/web-purchases/redeem", status: 200,
            body: #"{"customerId":"rvx_anon_x","redeemed":true}"#)
        let later = makeClient(readYourWritesDelays: [0.001, 0.001])
        let redeemed = try await later.redeemWebPurchase(Self.webCode)
        XCTAssertTrue(redeemed)
        XCTAssertEqual(StubProtocol.requestCount(containing: "/v1/web-purchases/redeem"), 2)

        StubProtocol.respond(containing: "/v1/web-purchases/redeem", status: 404, body: notYet)
        let never = makeClient(readYourWritesDelays: [0.001, 0.001])
        do {
            _ = try await never.redeemWebPurchase(Self.webCode)
            XCTFail("expected an error")
        } catch let error as RevnixError {
            XCTAssertEqual(error, .notFound)
        }
        XCTAssertEqual(StubProtocol.requestCount(containing: "/v1/web-purchases/redeem"), 5)
    }

    func testRedeemWebPurchaseWaitsForTheEntitlementsToCoverIt() async throws {
        StubProtocol.respond(
            containing: "/v1/web-purchases/redeem", status: 200,
            body: #"{"customerId":"cust_1","redeemed":true,"seq":9}"#)
        StubProtocol.respondOnce(
            containing: "/entitlements", status: 200, body: Self.entitlementsBody)
        StubProtocol.respond(
            containing: "/entitlements", status: 200,
            body: """
                {"customerId":"cust_1","cursor":9,"entitlements":[{"entitlementId":"pro","isActive":true,"expiresAt":4102444800000,"sources":[]}]}
                """)
        let client = makeClient(readYourWritesDelays: [0.001, 0.001])
        let redeemed = try await client.redeemWebPurchase(Self.webCode)
        XCTAssertTrue(redeemed)
        let cached = await client.cachedEntitlements()
        XCTAssertEqual(cached?.cursor, 9)
    }

    func testSetPushTokenDataOverloadHexEncodes() async throws {
        StubProtocol.respond(containing: "/v1/push-token", status: 200, body: "{}")
        let client = makeClient()
        let deviceToken = Data([0xDE, 0xAD, 0xBE, 0xEF])
        await client.setPushToken(deviceToken)
        let body = try XCTUnwrap(StubProtocol.lastBody(containing: "/v1/push-token"))
        XCTAssertTrue(body.contains(#""token":"deadbeef""#), body)
    }
}

// MARK: - Test plumbing

/// Mutable test clock, thread-safe.
final class Clock: @unchecked Sendable {
    private let lock = NSLock()
    private var current: Date
    init(start: Date) { self.current = start }
    func now() -> Date {
        lock.lock()
        defer { lock.unlock() }
        return current
    }
    func advance(by seconds: TimeInterval) {
        lock.lock()
        defer { lock.unlock() }
        current = current.addingTimeInterval(seconds)
    }
}

final class LifecycleHandler: @unchecked Sendable {
    private let lock = NSLock()
    private var handler: (@Sendable (RevnixAppState) -> Void)?
    func set(_ h: (@Sendable (RevnixAppState) -> Void)?) {
        lock.lock()
        defer { lock.unlock() }
        handler = h
    }
    var isSet: Bool {
        lock.lock()
        defer { lock.unlock() }
        return handler != nil
    }
    func fire(_ state: RevnixAppState) {
        lock.lock()
        let h = handler
        lock.unlock()
        h?(state)
    }
}

final class CountingStorage: RevnixStorage, @unchecked Sendable {
    private let lock = NSLock()
    private let inner = MemoryStorage()
    private var writes: [String: Int] = [:]
    func get(_ key: String) -> String? { inner.get(key) }
    func set(_ key: String, _ value: String) {
        lock.lock()
        writes[key, default: 0] += 1
        lock.unlock()
        inner.set(key, value)
    }
    func remove(_ key: String) { inner.remove(key) }
    func sets(of key: String) -> Int {
        lock.lock()
        defer { lock.unlock() }
        return writes[key] ?? 0
    }
}

/// Thread-safe collector for diagnostic callbacks.
final class Recorder: @unchecked Sendable {
    private let lock = NSLock()
    private var ops: [String] = []
    func record(_ op: String) {
        lock.lock()
        defer { lock.unlock() }
        ops.append(op)
    }
    var count: Int {
        lock.lock()
        defer { lock.unlock() }
        return ops.count
    }
    var values: [String] {
        lock.lock()
        defer { lock.unlock() }
        return ops
    }
}

/// URLProtocol stub: path-substring → canned response, connection error, or a
/// deliberate hang. Records every request so tests can assert call counts and
/// outbound headers.
final class StubProtocol: URLProtocol {
    struct Stub {
        let status: Int
        let body: String
        let headers: [String: String]
        let connectionError: Bool
        let hang: Bool
        var delay: TimeInterval = 0
    }
    struct Recorded {
        let path: String
        let method: String
        let headers: [String: String]
        let body: String
        let timeout: TimeInterval
    }

    private static let lock = NSLock()
    nonisolated(unsafe) private static var stubs: [(substring: String, stub: Stub)] = []
    /// One-shot stubs, matched before the persistent ones (mirrors the JS
    /// spec's `mockResolvedValueOnce` sequencing).
    nonisolated(unsafe) private static var onceStubs: [(substring: String, stub: Stub)] = []
    nonisolated(unsafe) private static var recorded: [Recorded] = []
    nonisolated(unsafe) static var signsEntitlements = true

    static func reset() {
        lock.lock()
        defer { lock.unlock() }
        stubs = []
        onceStubs = []
        recorded = []
        signsEntitlements = true
    }

    static func respond(
        containing substring: String, status: Int, body: String,
        headers: [String: String] = [:], delay: TimeInterval = 0
    ) {
        lock.lock()
        defer { lock.unlock() }
        stubs.removeAll { $0.substring == substring }
        stubs.append(
            (substring,
                Stub(
                    status: status, body: body, headers: headers,
                    connectionError: false, hang: false, delay: delay)))
    }

    static func respondOnce(containing substring: String, status: Int, body: String) {
        lock.lock()
        defer { lock.unlock() }
        onceStubs.append(
            (substring,
                Stub(
                    status: status, body: body, headers: [:],
                    connectionError: false, hang: false)))
    }

    static func failWithConnectionError(containing substring: String) {
        lock.lock()
        defer { lock.unlock() }
        stubs.removeAll { $0.substring == substring }
        stubs.append(
            (substring,
                Stub(
                    status: 0, body: "", headers: [:], connectionError: true,
                    hang: false)))
    }

    /// Never responds — the request timeout is what ends it.
    static func hang(containing substring: String) {
        lock.lock()
        defer { lock.unlock() }
        stubs.removeAll { $0.substring == substring }
        stubs.append(
            (substring,
                Stub(
                    status: 0, body: "", headers: [:], connectionError: false,
                    hang: true)))
    }

    static func requestCount(containing substring: String) -> Int {
        lock.lock()
        defer { lock.unlock() }
        return recorded.filter { $0.path.contains(substring) }.count
    }

    static func paths() -> [String] {
        lock.lock()
        defer { lock.unlock() }
        return recorded.map(\.path)
    }

    /// Header value on the most recent matching request (nil when absent).
    static func lastHeader(_ name: String, containing substring: String) -> String? {
        lock.lock()
        defer { lock.unlock() }
        return recorded.last { $0.path.contains(substring) }?.headers[name]
    }

    /// Path+query of the most recent matching request.
    static func lastPath(containing substring: String) -> String? {
        lock.lock()
        defer { lock.unlock() }
        return recorded.last { $0.path.contains(substring) }?.path
    }

    /// JSON body of the most recent matching request.
    static func lastBody(containing substring: String) -> String? {
        lock.lock()
        defer { lock.unlock() }
        return recorded.last { $0.path.contains(substring) }?.body
    }

    static func lastTimeout(containing substring: String) -> TimeInterval? {
        lock.lock()
        defer { lock.unlock() }
        return recorded.last { $0.path.contains(substring) }?.timeout
    }

    static func lastMethod(containing substring: String) -> String? {
        lock.lock()
        defer { lock.unlock() }
        return recorded.last { $0.path.contains(substring) }?.method
    }

    private static func record(
        path: String, method: String, headers: [String: String], body: String,
        timeout: TimeInterval
    ) {
        lock.lock()
        defer { lock.unlock() }
        recorded.append(
            Recorded(path: path, method: method, headers: headers, body: body, timeout: timeout))
    }

    /// URLSession hands URLProtocol an upload body as a stream, not
    /// `httpBody` — read whichever is present.
    private func capturedBody() -> String {
        if let data = request.httpBody {
            return String(decoding: data, as: UTF8.self)
        }
        guard let stream = request.httpBodyStream else { return "" }
        stream.open()
        defer { stream.close() }
        var data = Data()
        let size = 4096
        let buffer = UnsafeMutablePointer<UInt8>.allocate(capacity: size)
        defer { buffer.deallocate() }
        while stream.hasBytesAvailable {
            let read = stream.read(buffer, maxLength: size)
            if read <= 0 { break }
            data.append(buffer, count: read)
        }
        return String(decoding: data, as: UTF8.self)
    }

    private static func match(_ path: String) -> Stub? {
        lock.lock()
        defer { lock.unlock() }
        if let index = onceStubs.firstIndex(where: { path.contains($0.substring) }) {
            return onceStubs.remove(at: index).stub
        }
        return stubs.first { path.contains($0.substring) }?.stub
    }

    override class func canInit(with request: URLRequest) -> Bool { true }
    override class func canonicalRequest(for request: URLRequest) -> URLRequest {
        request
    }

    override func startLoading() {
        let path = request.url?.path ?? ""
        let wireComponents = request.url.flatMap {
            URLComponents(url: $0, resolvingAgainstBaseURL: false)
        }
        let wirePathAndQuery =
            (wireComponents?.percentEncodedPath ?? path)
            + (wireComponents?.percentEncodedQuery.map { "?\($0)" } ?? "")
        Self.record(
            path: wirePathAndQuery, method: request.httpMethod ?? "",
            headers: request.allHTTPHeaderFields ?? [:], body: capturedBody(),
            timeout: request.timeoutInterval)
        guard let stub = Self.match(path) else {
            client?.urlProtocol(
                self,
                didReceive: HTTPURLResponse(
                    url: request.url!, statusCode: 404, httpVersion: nil,
                    headerFields: nil)!, cacheStoragePolicy: .notAllowed)
            client?.urlProtocol(self, didLoad: Data(#"{"error":"no stub"}"#.utf8))
            client?.urlProtocolDidFinishLoading(self)
            return
        }
        if stub.hang { return }
        if stub.connectionError {
            client?.urlProtocol(
                self, didFailWithError: URLError(.notConnectedToInternet))
            return
        }
        guard stub.delay > 0 else { return deliver(stub) }
        DispatchQueue.global().asyncAfter(deadline: .now() + stub.delay) { self.deliver(stub) }
    }

    private func deliver(_ stub: Stub) {
        var headerFields = stub.headers
        headerFields["Content-Type"] = "application/json"
        let parts = (request.url.flatMap { URLComponents(url: $0, resolvingAgainstBaseURL: false) }?
            .percentEncodedPath ?? "").split(separator: "/")
        if Self.signsEntitlements, stub.status == 200, stub.headers.isEmpty,
            parts.last == "entitlements", parts.count >= 2,
            let cid = parts[parts.count - 2].removingPercentEncoding
        {
            let apiKey = String(
                (request.value(forHTTPHeaderField: "Authorization") ?? "").dropFirst("Bearer ".count)
            ).trimmingCharacters(in: .whitespacesAndNewlines)
            headerFields.merge(
                RevnixClientTests.signatureHeaders(stub.body, cid: cid, apiKey: apiKey)
            ) { $1 }
        }
        client?.urlProtocol(
            self,
            didReceive: HTTPURLResponse(
                url: request.url!, statusCode: stub.status, httpVersion: nil,
                headerFields: headerFields)!,
            cacheStoragePolicy: .notAllowed)
        client?.urlProtocol(self, didLoad: Data(stub.body.utf8))
        client?.urlProtocolDidFinishLoading(self)
    }

    override func stopLoading() {}
}

import CryptoKit
import Foundation
import XCTest

@testable import DeviceCapturePrototype

// MARK: - 网络桩

/// 只用于离线单测：所有 URLSession 请求都由进程内 URLProtocol 应答，绝不联网。
final class R11StubURLProtocol: URLProtocol {
    typealias Handler = (URLRequest) throws -> (HTTPURLResponse, Data)

    private nonisolated(unsafe) static var handler: Handler?
    private nonisolated(unsafe) static var recorded: [URL] = []
    private static let lock = NSLock()

    static func reset() {
        lock.lock()
        defer { lock.unlock() }
        handler = nil
        recorded = []
    }

    static func setHandler(_ newHandler: @escaping Handler) {
        lock.lock()
        defer { lock.unlock() }
        handler = newHandler
    }

    static func recordedURLs() -> [URL] {
        lock.lock()
        defer { lock.unlock() }
        return recorded
    }

    override class func canInit(with request: URLRequest) -> Bool { true }
    override class func canonicalRequest(for request: URLRequest) -> URLRequest { request }

    override func startLoading() {
        Self.lock.lock()
        let currentHandler = Self.handler
        if let url = request.url { Self.recorded.append(url) }
        Self.lock.unlock()

        guard let currentHandler else {
            client?.urlProtocol(self, didFailWithError: URLError(.resourceUnavailable))
            return
        }
        do {
            let (response, data) = try currentHandler(request)
            client?.urlProtocol(self, didReceive: response, cacheStoragePolicy: .notAllowed)
            if !data.isEmpty {
                client?.urlProtocol(self, didLoad: data)
            }
            client?.urlProtocolDidFinishLoading(self)
        } catch {
            client?.urlProtocol(self, didFailWithError: error)
        }
    }

    override func stopLoading() {}
}

private func r11HTTPResponse(
    url: URL,
    statusCode: Int = 200,
    contentLength: Int? = nil,
    contentType: String = "application/json"
) -> HTTPURLResponse {
    var headers: [String: String] = ["Content-Type": contentType]
    if let contentLength { headers["Content-Length"] = "\(contentLength)" }
    return HTTPURLResponse(
        url: url, statusCode: statusCode, httpVersion: "HTTP/1.1",
        headerFields: headers)!
}

// MARK: - 签名 / 打开桩

private enum R11Facts {
    static let invalid = CodeSignatureFacts(
        isValid: false, identifier: nil, teamIdentifier: nil, authorities: [],
        detail: "code object is not signed at all")
    static let wrongTeam = CodeSignatureFacts(
        isValid: true, identifier: "com.mra.devicecontrol.prototype",
        teamIdentifier: "OTHERTEAM1",
        authorities: ["Developer ID Application: 别人 (OTHERTEAM1)"], detail: "ok")
    static let appleDevelopment = CodeSignatureFacts(
        isValid: true, identifier: "com.mra.devicecontrol.prototype",
        teamIdentifier: "6NFD357KL3",
        authorities: ["Apple Development: 刘海峰 (236PF79JKR)"], detail: "ok")
    static let trusted = CodeSignatureFacts(
        isValid: true, identifier: "com.mra.devicecontrol.prototype",
        teamIdentifier: "6NFD357KL3",
        authorities: [
            "Developer ID Application: 刘海峰 (6NFD357KL3)",
            "Developer ID Certification Authority",
            "Apple Root CA"
        ],
        detail: "ok")
}

private struct R11FakeCodeSignVerifier: CodeSignVerifying {
    let facts: CodeSignatureFacts
    func inspect(_ url: URL) throws -> CodeSignatureFacts { facts }
}

private final class R11FakeUpdateOpener: UpdateOpening, @unchecked Sendable {
    private let lock = NSLock()
    private var stored: [URL] = []

    var openedURLs: [URL] {
        lock.lock()
        defer { lock.unlock() }
        return stored
    }

    func open(_ url: URL) throws {
        lock.lock()
        defer { lock.unlock() }
        stored.append(url)
    }
}

// MARK: - Apple 来源桩

private final class R11FakeAppleProvider: AppleSigningProviding, @unchecked Sendable {
    let kind: AppleSigningProviderKind
    private let result: Result<[AppleSignedFirmware], AppleSigningLookupFailure>
    private let delayNanoseconds: UInt64
    private let lock = NSLock()
    private var calls = 0

    init(
        kind: AppleSigningProviderKind,
        result: Result<[AppleSignedFirmware], AppleSigningLookupFailure>,
        delayNanoseconds: UInt64 = 0
    ) {
        self.kind = kind
        self.result = result
        self.delayNanoseconds = delayNanoseconds
    }

    var callCount: Int {
        lock.lock()
        defer { lock.unlock() }
        return calls
    }

    private func noteCall() {
        lock.lock()
        defer { lock.unlock() }
        calls += 1
    }

    func fetch(modelIdentifier: String) async throws -> [AppleSignedFirmware] {
        noteCall()
        if delayNanoseconds > 0 {
            try await Task.sleep(nanoseconds: delayNanoseconds)
        }
        switch result {
        case .success(let firmwares): return firmwares
        case .failure(let failure): throw failure
        }
    }
}

private func r11Firmware(
    _ version: String,
    build: String? = nil,
    signed: Bool = true,
    url: String? = nil
) -> AppleSignedFirmware {
    AppleSignedFirmware(
        version: version,
        build: build,
        ipswURL: url.flatMap(URL.init(string:)),
        isSigned: signed,
        postingDate: nil)
}

// MARK: - 测试

final class R11NetworkExportTests: XCTestCase {
    private var tempDirectory: URL!

    override func setUpWithError() throws {
        tempDirectory = FileManager.default.temporaryDirectory
            .appendingPathComponent("r11d-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(
            at: tempDirectory, withIntermediateDirectories: true)
        R11StubURLProtocol.reset()
    }

    override func tearDownWithError() throws {
        R11StubURLProtocol.reset()
        if let tempDirectory { try? FileManager.default.removeItem(at: tempDirectory) }
    }

    // MARK: - 更新检查：触发与回退

    func testUpdateCheckerInitializationDoesNotTouchNetwork() {
        _ = UpdateChecker(session: makeSession())
        XCTAssertEqual(R11StubURLProtocol.recordedURLs().count, 0,
                       "UpdateChecker 不得在初始化时联网（必须用户主动触发）")
    }

    func testRestorePathDefersUpdateCheckWithoutNetwork() async {
        let checker = UpdateChecker(
            session: makeSession(),
            restorePathActive: { true })
        let result = await checker.checkForUpdate()
        XCTAssertTrue(result.isDeferred)
        XCTAssertNil(result.release)
        XCTAssertTrue(result.attempts.isEmpty)
        XCTAssertEqual(R11StubURLProtocol.recordedURLs().count, 0,
                       "恢复路径上不得发起更新检查请求")
    }

    func testUpdateCheckFallsBackFromCDNToRaw() async throws {
        let manifest = try releaseJSON(version: "2.0.1", sha: validSHA)
        R11StubURLProtocol.setHandler { request in
            guard let url = request.url else { throw URLError(.badURL) }
            if url == UpdateEndpoints.latestCDNURL {
                throw URLError(.cannotConnectToHost)
            }
            return (r11HTTPResponse(url: url, contentLength: manifest.count), manifest)
        }
        let checker = UpdateChecker(session: makeSession())
        let result = await checker.checkForUpdate()
        XCTAssertTrue(result.succeeded)
        XCTAssertFalse(result.isDeferred)
        XCTAssertEqual(result.source, .githubRaw)
        XCTAssertEqual(result.attempts.map(\.source), [.jsDelivrCDN, .githubRaw])
        XCTAssertEqual(result.attempts.map(\.succeeded), [false, true])
        XCTAssertEqual(result.release?.version, "2.0.1")
        XCTAssertEqual(
            R11StubURLProtocol.recordedURLs(),
            [UpdateEndpoints.latestCDNURL, UpdateEndpoints.latestRawURL])
    }

    func testCDNSuccessDoesNotRequestRaw() async throws {
        let manifest = try releaseJSON(version: "2.0.1", sha: validSHA)
        R11StubURLProtocol.setHandler { request in
            guard let url = request.url else { throw URLError(.badURL) }
            return (r11HTTPResponse(url: url, contentLength: manifest.count), manifest)
        }
        let checker = UpdateChecker(session: makeSession())
        let result = await checker.checkForUpdate()
        XCTAssertEqual(result.source, .jsDelivrCDN)
        XCTAssertEqual(R11StubURLProtocol.recordedURLs(), [UpdateEndpoints.latestCDNURL])
        XCTAssertEqual(result.attempts.map(\.source), [.jsDelivrCDN])
    }

    func testThreeUpdateExitsUseExactURLs() {
        XCTAssertEqual(UpdateExitChannel.allCases.count, 3)
        XCTAssertEqual(
            UpdateExitChannel.allCases.map(\.rawValue),
            ["inAppDownload", "baiduPan", "chinaFixForum"])
        XCTAssertNil(UpdateExitChannel.inAppDownload.url)
        XCTAssertEqual(
            UpdateExitChannel.baiduPan.url?.absoluteString,
            "https://pan.baidu.com/s/5yXvXlJ8xyDo2CpldMNrTuw")
        XCTAssertEqual(
            UpdateExitChannel.chinaFixForum.url?.absoluteString,
            "https://www.chinafix.com/space-uid-1285431&do=thread&view=me&from=space.html")
        XCTAssertEqual(
            UpdateExitChannel.manualChannels.compactMap { $0.url?.absoluteString },
            [
                "https://pan.baidu.com/s/5yXvXlJ8xyDo2CpldMNrTuw",
                "https://www.chinafix.com/space-uid-1285431&do=thread&view=me&from=space.html"
            ])
        XCTAssertEqual(
            UpdateEndpoints.latestCDNURL.absoluteString,
            "https://cdn.jsdelivr.net/gh/niubanxian1/Mac-Restore-Assistant@main/latest.json")
        XCTAssertEqual(
            UpdateEndpoints.latestRawURL.absoluteString,
            "https://raw.githubusercontent.com/niubanxian1/Mac-Restore-Assistant/main/latest.json")
    }

    // MARK: - latest.json 模板

    func testLatestJSONTemplateParsesForCurrentVersion() throws {
        let templateURL = try repositoryLatestJSONURL()
        let data = try Data(contentsOf: templateURL)
        let release = try LatestRelease.parse(data: data)
        XCTAssertEqual(release.version, "2.0.0")
        XCTAssertEqual(release.minHelperVersion, "2.0.0")
        XCTAssertNotNil(release.dmgURL)
        XCTAssertFalse(release.hasWellFormedSHA256,
                       "模板必须保留 SHA-256 占位符，发布前人工填写")
        let text = String(decoding: data, as: UTF8.self)
        XCTAssertFalse(text.contains("password"), "模板不得包含秘密")
        XCTAssertFalse(text.contains("token"), "模板不得包含秘密")
    }

    func testPlaceholderSHA256BlocksDownloadBeforeAnyRequest() async throws {
        let templateURL = try repositoryLatestJSONURL()
        let release = try LatestRelease.parse(data: Data(contentsOf: templateURL))
        R11StubURLProtocol.reset()
        let checker = UpdateChecker(session: makeSession())
        do {
            _ = try await checker.download(release, to: tempDirectory)
            XCTFail("SHA-256 占位符必须拒绝下载")
        } catch let error as UpdateCheckError {
            guard case .manifestSHA256Unavailable = error else {
                XCTFail("期望 manifestSHA256Unavailable，实际 \(error)")
                return
            }
        }
        XCTAssertEqual(R11StubURLProtocol.recordedURLs().count, 0,
                       "SHA 无效时不得先发下载请求")
    }

    // MARK: - minHelperVersion 只警告

    func testMinHelperVersionIsWarningOnlyAndNeverBlocks() async throws {
        let release = try makeRelease(sha: validSHA, minHelperVersion: "2.0.0")
        let assessment = UpdateChecker.assess(
            release, currentVersion: "2.0.0", currentHelperVersion: "1.0.8")
        XCTAssertTrue(assessment.isNewer)
        XCTAssertNotNil(assessment.helperWarning)
        XCTAssertFalse(assessment.blocksUpdate, "minHelperVersion 永不阻断更新")
        XCTAssertTrue(assessment.helperWarning?.contains("仅提示") == true)

        // 同样的低 Helper 版本不能阻断实际下载。
        let payload = Data("dmg-bytes-for-old-helper".utf8)
        let downloadRelease = try makeRelease(
            sha: UpdateChecker.sha256Hex(of: payload),
            minHelperVersion: "9.9.9")
        R11StubURLProtocol.setHandler { request in
            guard let url = request.url else { throw URLError(.badURL) }
            return (r11HTTPResponse(
                url: url, contentLength: payload.count,
                contentType: "application/octet-stream"), payload)
        }
        let checker = UpdateChecker(session: makeSession())
        let prepared = try await checker.download(downloadRelease, to: tempDirectory)
        XCTAssertEqual(prepared.version, downloadRelease.version)
    }

    // MARK: - SHA-256 硬校验

    func testDownloadRejectsSHA256MismatchAndRemovesFile() async throws {
        let payload = Data("corrupt-dmg".utf8)
        let claimed = String(repeating: "a", count: 64)
        do {
            _ = try await downloadPrepared(data: payload, shaOverride: claimed)
            XCTFail("SHA-256 不匹配必须拒绝")
        } catch let error as UpdateCheckError {
            guard case .sha256Mismatch(let expected, let actual) = error else {
                XCTFail("期望 sha256Mismatch，实际 \(error)")
                return
            }
            XCTAssertEqual(expected, claimed)
            XCTAssertEqual(actual, UpdateChecker.sha256Hex(of: payload))
        }
        let contents = try FileManager.default.contentsOfDirectory(
            atPath: tempDirectory.path)
        XCTAssertTrue(contents.isEmpty, "校验失败的文件必须删除，不得留在下载目录")
    }

    // MARK: - 下载绝不自动打开；打开需要确认 + 签名

    func testDownloadNeverAutoOpensAndOpenRequiresExplicitConfirmation() async throws {
        let payload = Data("verified-dmg-bytes".utf8)
        let opener = R11FakeUpdateOpener()
        let checker = UpdateChecker(
            session: makeSession(),
            codeSignVerifier: R11FakeCodeSignVerifier(facts: R11Facts.trusted),
            updateOpener: opener,
            downloadDirectory: { self.tempDirectory })
        let release = try makeRelease(sha: UpdateChecker.sha256Hex(of: payload))
        stubDMG(release: release, payload: payload)
        let prepared = try await checker.download(release, to: tempDirectory)

        XCTAssertEqual(opener.openedURLs.count, 0, "下载后绝不能自动打开/安装")

        do {
            try checker.open(prepared, userConfirmed: false)
            XCTFail("未确认时必须拒绝打开")
        } catch let error as UpdateCheckError {
            XCTAssertEqual(error, .explicitConfirmationRequired)
        }
        XCTAssertTrue(opener.openedURLs.isEmpty, "未确认时打开器不得被调用")
    }

    func testDefaultModeAllowsUnsignedAfterDoubleSHAWithWarningOnly() async throws {
        let prepared = try await downloadPrepared()
        let opener = R11FakeUpdateOpener()
        let checker = UpdateChecker(
            session: makeSession(),
            codeSignVerifier: R11FakeCodeSignVerifier(facts: R11Facts.invalid),
            updateOpener: opener)
        XCTAssertFalse(checker.configuration.requireDeveloperIDSignature)
        try checker.open(prepared, userConfirmed: true)
        XCTAssertEqual(opener.openedURLs.count, 1,
                       "P1-1: SHA-256 is the hard gate; signature is warning-only")
    }

    func testOpenRejectsInvalidSignatureWrongTeamAndNonDeveloperID() async throws {
        let prepared = try await downloadPrepared()
        let opener = R11FakeUpdateOpener()

        func checker(_ facts: CodeSignatureFacts) -> UpdateChecker {
            UpdateChecker(
                configuration: UpdateCheckerConfiguration(
                    requireDeveloperIDSignature: true),
                session: makeSession(),
                codeSignVerifier: R11FakeCodeSignVerifier(facts: facts),
                updateOpener: opener)
        }

        do {
            try checker(R11Facts.invalid).open(prepared, userConfirmed: true)
            XCTFail("无效签名必须拒绝")
        } catch let error as UpdateCheckError {
            guard case .signatureVerificationFailed = error else {
                XCTFail("期望 signatureVerificationFailed，实际 \(error)")
                return
            }
        }

        do {
            try checker(R11Facts.wrongTeam).open(prepared, userConfirmed: true)
            XCTFail("Team 不匹配必须拒绝")
        } catch let error as UpdateCheckError {
            guard case .teamIdentifierMismatch(let expected, let actual) = error else {
                XCTFail("期望 teamIdentifierMismatch，实际 \(error)")
                return
            }
            XCTAssertEqual(expected, "6NFD357KL3")
            XCTAssertEqual(actual, "OTHERTEAM1")
        }

        do {
            try checker(R11Facts.appleDevelopment).open(prepared, userConfirmed: true)
            XCTFail("非 Developer ID 必须拒绝")
        } catch let error as UpdateCheckError {
            guard case .notDeveloperIDSigned = error else {
                XCTFail("期望 notDeveloperIDSigned，实际 \(error)")
                return
            }
        }

        XCTAssertTrue(opener.openedURLs.isEmpty, "任何签名失败都不得打开 DMG")
    }

    func testOpenVerifiesSHA256AgainBeforeOpening() async throws {
        let prepared = try await downloadPrepared()
        let handle = try FileHandle(forWritingTo: prepared.fileURL)
        try handle.seekToEnd()
        try handle.write(contentsOf: Data("tampered-after-download".utf8))
        try handle.close()

        let opener = R11FakeUpdateOpener()
        let checker = UpdateChecker(
            session: makeSession(),
            codeSignVerifier: R11FakeCodeSignVerifier(facts: R11Facts.trusted),
            updateOpener: opener)
        do {
            try checker.open(prepared, userConfirmed: true)
            XCTFail("打开前必须再次校验 SHA-256")
        } catch let error as UpdateCheckError {
            guard case .sha256Mismatch = error else {
                XCTFail("期望 sha256Mismatch，实际 \(error)")
                return
            }
        }
        XCTAssertTrue(opener.openedURLs.isEmpty)
    }

    func testOpenWithTrustedFactsOpensExactlyOnce() async throws {
        let prepared = try await downloadPrepared()
        let opener = R11FakeUpdateOpener()
        let checker = UpdateChecker(
            session: makeSession(),
            codeSignVerifier: R11FakeCodeSignVerifier(facts: R11Facts.trusted),
            updateOpener: opener)
        try checker.open(prepared, userConfirmed: true)
        XCTAssertEqual(opener.openedURLs, [prepared.fileURL])
    }

    func testCodeSignParseReadsDeveloperIDAndTeam() {
        let facts = LiveCodeSignVerifier.parse(
            verifyExitCode: 0,
            verifyOutput: "",
            detailOutput: """
            Identifier=com.mra.devicecontrol.prototype
            TeamIdentifier=6NFD357KL3
            Authority=Developer ID Application: 刘海峰 (6NFD357KL3)
            Authority=Developer ID Certification Authority
            """)
        XCTAssertTrue(facts.isValid)
        XCTAssertEqual(facts.identifier, "com.mra.devicecontrol.prototype")
        XCTAssertEqual(facts.teamIdentifier, "6NFD357KL3")
        XCTAssertEqual(facts.authorities.count, 2)
        XCTAssertTrue(facts.isDeveloperID)
        XCTAssertFalse(R11Facts.appleDevelopment.isDeveloperID)
    }

    // MARK: - Apple 签名查询：来源顺序与静默降级

    func testAppleSigningPrefersGDMFAndSkipsFallbacks() async {
        let gdmf = R11FakeAppleProvider(
            kind: .gdmf,
            result: .success([r11Firmware(
                "15.6.1", build: "24G90",
                url: "https://updates.cdn-apple.com/2025SummerFCS/sample.ipsw")]))
        let mesu = R11FakeAppleProvider(
            kind: .mesu,
            result: .success([r11Firmware(
                "15.6.1", url: "https://mesu.apple.com/sample.ipsw")]))
        let ipswMe = R11FakeAppleProvider(
            kind: .ipswMe,
            result: .success([r11Firmware(
                "15.6.1", url: "https://api.ipsw.me/sample.ipsw")]))
        let lookup = AppleSigningLookup(
            providers: [gdmf, mesu, ipswMe], timeout: 1, cache: nil)
        let result = await lookup.lookup(modelIdentifier: "MacBookPro18,3")
        XCTAssertEqual(result.latestSignedVersion, "15.6.1")
        XCTAssertEqual(result.build, "24G90")
        XCTAssertEqual(result.versionSource, .gdmf)
        XCTAssertEqual(result.urlSource, .gdmf)
        XCTAssertEqual(gdmf.callCount, 1)
        XCTAssertEqual(mesu.callCount, 0, "gdmf 成功时不得请求 mesu")
        XCTAssertEqual(ipswMe.callCount, 0, "gdmf 成功时不得请求 ipsw.me")
        XCTAssertEqual(result.attempts.map(\.kind), [.gdmf])
        XCTAssertTrue(result.ipswURLIsAppleOfficialHost)
    }

    func testAppleSigningFallsBackToMESUWhenGDMFFails() async {
        let gdmf = R11FakeAppleProvider(kind: .gdmf, result: .failure(.timeout))
        let mesu = R11FakeAppleProvider(
            kind: .mesu,
            result: .success([r11Firmware(
                "15.6.1", build: "24G90",
                url: "https://updates.cdn-apple.com/sample.ipsw")]))
        let ipswMe = R11FakeAppleProvider(
            kind: .ipswMe,
            result: .success([r11Firmware(
                "15.6.1", url: "https://api.ipsw.me/sample.ipsw")]))
        let lookup = AppleSigningLookup(
            providers: [gdmf, mesu, ipswMe], timeout: 1, cache: nil)
        let result = await lookup.lookup(modelIdentifier: "MacBookPro18,3")
        XCTAssertEqual(result.versionSource, .mesu)
        XCTAssertEqual(result.urlSource, .mesu)
        XCTAssertEqual(result.latestSignedVersion, "15.6.1")
        XCTAssertEqual(ipswMe.callCount, 0, "mesu 成功时不得请求 ipsw.me")
        XCTAssertEqual(result.attempts.map(\.kind), [.gdmf, .mesu])
        XCTAssertFalse(result.attempts[0].succeeded)
        XCTAssertTrue(result.attempts[1].succeeded)
    }

    func testAppleSigningUsesIPSWMeOnlyWhenAppleSourcesUnavailable() async {
        let gdmf = R11FakeAppleProvider(
            kind: .gdmf,
            result: .success([r11Firmware("15.6.1", build: "24G90")]))
        let mesu = R11FakeAppleProvider(kind: .mesu, result: .failure(.httpStatus(503)))
        let ipswMe = R11FakeAppleProvider(
            kind: .ipswMe,
            result: .success([r11Firmware(
                "15.6.1", build: "24G90",
                url: "https://api.ipsw.me/v4/ipsw/sample.ipsw")]))
        let lookup = AppleSigningLookup(
            providers: [gdmf, mesu, ipswMe], timeout: 1, cache: nil)
        let result = await lookup.lookup(modelIdentifier: "MacBookPro18,3")
        XCTAssertEqual(result.versionSource, .gdmf, "版本仍来自首选 Apple 来源")
        XCTAssertEqual(result.urlSource, .ipswMe, "ipsw.me 仅作为直链回退")
        XCTAssertEqual(gdmf.callCount, 1)
        XCTAssertEqual(mesu.callCount, 1)
        XCTAssertEqual(ipswMe.callCount, 1)
        XCTAssertEqual(result.attempts.map(\.kind), [.gdmf, .mesu, .ipswMe])
    }

    func testAppleSigningSelectsLatestSignedVersion() async {
        let provider = R11FakeAppleProvider(
            kind: .gdmf,
            result: .success([
                r11Firmware("15.4"),
                r11Firmware("15.6.1", build: "24G90",
                            url: "https://updates.cdn-apple.com/15_6_1.ipsw"),
                r11Firmware("15.7", signed: false),
                r11Firmware("15.5")
            ]))
        let lookup = AppleSigningLookup(providers: [provider], timeout: 1, cache: nil)
        let result = await lookup.lookup(modelIdentifier: "MacBookPro18,3")
        XCTAssertEqual(result.latestSignedVersion, "15.6.1")
        XCTAssertEqual(result.build, "24G90")
        XCTAssertTrue(result.hasResult)
    }

    func testAppleSigningDegradesSilentlyWhenOffline() async {
        let lookup = AppleSigningLookup(
            providers: [
                R11FakeAppleProvider(kind: .gdmf, result: .failure(.timeout)),
                R11FakeAppleProvider(kind: .mesu, result: .failure(.invalidResponse)),
                R11FakeAppleProvider(kind: .ipswMe, result: .failure(.httpStatus(500)))
            ],
            timeout: 0.5,
            cache: nil)
        let result = await lookup.lookup(modelIdentifier: "MacBookPro18,3")
        XCTAssertFalse(result.hasResult)
        XCTAssertTrue(result.isDegraded)
        XCTAssertNil(result.ipswURL)
        XCTAssertEqual(result.attempts.count, 3)
        XCTAssertEqual(result.attempts.map(\.kind), [.gdmf, .mesu, .ipswMe])
        XCTAssertTrue(result.attempts.allSatisfy { !$0.succeeded })
        XCTAssertTrue(result.message?.contains("静默降级") == true)
    }

    func testAppleSigningFreshCacheIsOfflineFirstAndForceRefreshBypassesIt() async {
        let fresh = CachedAppleSigning(
            modelIdentifier: "MacBookPro18,3",
            latestSignedVersion: "15.6.1",
            build: "24G90",
            ipswURLString: "https://updates.cdn-apple.com/15_6_1.ipsw",
            versionSourceRaw: "gdmf",
            urlSourceRaw: "gdmf",
            savedAt: Date())
        let provider = R11FakeAppleProvider(kind: .gdmf, result: .failure(.timeout))
        let lookup = AppleSigningLookup(
            providers: [provider],
            timeout: 0.5,
            cache: InMemoryAppleSigningCache(entries: [fresh]))

        let cachedResult = await lookup.lookup(modelIdentifier: "MacBookPro18,3")
        XCTAssertTrue(cachedResult.hasResult)
        XCTAssertTrue(cachedResult.isFromCache)
        XCTAssertFalse(cachedResult.isDegraded, "新鲜缓存是正常的离线优先结果")
        XCTAssertTrue(cachedResult.attempts.isEmpty)
        XCTAssertEqual(provider.callCount, 0, "离线优先：新鲜缓存不得联网")
        XCTAssertEqual(cachedResult.latestSignedVersion, "15.6.1")
        XCTAssertTrue(cachedResult.message?.contains("离线优先") == true)

        let refreshed = await lookup.lookup(
            modelIdentifier: "MacBookPro18,3", forceRefresh: true)
        XCTAssertEqual(provider.callCount, 1, "forceRefresh 必须绕过缓存联网")
        XCTAssertTrue(refreshed.isFromCache, "刷新失败时仍退回缓存")
        XCTAssertTrue(refreshed.isDegraded)
    }

    func testAppleSigningUsesStaleCacheWhenOffline() async {
        let cached = CachedAppleSigning(
            modelIdentifier: "MacBookPro18,3",
            latestSignedVersion: "15.6.1",
            build: "24G90",
            ipswURLString: "https://updates.cdn-apple.com/15_6_1.ipsw",
            versionSourceRaw: "gdmf",
            urlSourceRaw: "gdmf",
            savedAt: Date(timeIntervalSince1970: 1_700_000_000))
        let provider = R11FakeAppleProvider(kind: .gdmf, result: .failure(.timeout))
        let lookup = AppleSigningLookup(
            providers: [provider],
            timeout: 0.5,
            cache: InMemoryAppleSigningCache(entries: [cached]))
        let result = await lookup.lookup(modelIdentifier: "MacBookPro18,3")
        XCTAssertTrue(result.hasResult)
        XCTAssertTrue(result.isFromCache)
        XCTAssertTrue(result.isDegraded)
        XCTAssertEqual(provider.callCount, 1, "过期缓存必须先尝试网络")
        XCTAssertEqual(result.attempts.count, 1)
        XCTAssertEqual(result.latestSignedVersion, "15.6.1")
        XCTAssertEqual(result.versionSource, .gdmf)
        XCTAssertEqual(result.ipswURL?.absoluteString, "https://updates.cdn-apple.com/15_6_1.ipsw")
        XCTAssertTrue(result.message?.contains("缓存") == true)
    }

    func testAppleSigningTimeoutIsSilentAndFast() async {
        let slow = R11FakeAppleProvider(
            kind: .gdmf,
            result: .success([r11Firmware("15.6.1")]),
            delayNanoseconds: 5_000_000_000)
        let lookup = AppleSigningLookup(providers: [slow], timeout: 0.05, cache: nil)
        let startedAt = Date()
        let result = await lookup.lookup(modelIdentifier: "MacBookPro18,3")
        let elapsed = Date().timeIntervalSince(startedAt)
        XCTAssertLessThan(elapsed, 2.0, "超时必须快速静默降级")
        XCTAssertFalse(result.hasResult)
        XCTAssertTrue(result.isDegraded)
        XCTAssertEqual(result.attempts.first?.detail, "查询超时")
    }

    func testAppleSigningCopiesOfficialIPSWURL() async {
        let urlText = "https://updates.cdn-apple.com/2025SummerFCS/sample.ipsw"
        let provider = R11FakeAppleProvider(
            kind: .gdmf,
            result: .success([r11Firmware("15.6.1", build: "24G90", url: urlText)]))
        let lookup = AppleSigningLookup(providers: [provider], timeout: 1, cache: nil)
        let result = await lookup.lookup(modelIdentifier: "MacBookPro18,3")
        let writer = MockPasteboardStringWriter()
        XCTAssertTrue(result.copyIPSWURL(using: writer))
        XCTAssertEqual(writer.copied, [urlText])
        XCTAssertTrue(result.latestSignedVersionText.contains("15.6.1"))
        XCTAssertTrue(result.latestSignedVersionText.contains("gdmf"))
    }

    // MARK: - 环境摘要：脱敏与复制

    func testEnvironmentExportRedactsAllIdentifiers() throws {
        let (snapshot, sensitive) = environmentFixture()
        let text = EnvironmentExport.render(snapshot: snapshot, sensitive: sensitive)

        for leaked in [
            "butterfly",
            "牛半仙",
            "MacBook-Pro-de-butterfly",
            "C02XJ0YHJG5H",
            "0000600D1A2B3C4D",
            "600D1A2B3C4D",
            "/Users/",
            "/var/folders/",
            "~/Documents"
        ] {
            XCTAssertFalse(text.contains(leaked), "环境摘要泄漏了敏感值：\(leaked)\n\(text)")
        }

        XCTAssertTrue(text.contains("MRA 环境摘要（已脱敏）"))
        XCTAssertTrue(text.contains("macOS 15.6.1"))
        XCTAssertTrue(text.contains("arm64"))
        XCTAssertTrue(text.contains("2.0.0"))
        XCTAssertTrue(text.contains("/var/run/com.mra.devicecontrol.helper.sock"))
        XCTAssertTrue(text.contains("已授予"))
        XCTAssertTrue(text.contains("AppleT8112USBXHCI"))
        XCTAssertTrue(text.contains("UsbLinkSpeed=480000000 bps"))
        XCTAssertTrue(text.contains("端口位置"))
        XCTAssertTrue(text.contains("USB 速度摘要"))
        XCTAssertTrue(text.contains("<home>"))
        XCTAssertTrue(text.contains("<ECID>"))
        XCTAssertTrue(text.contains("serial="))
        XCTAssertTrue(text.contains("不含完整"))
    }

    func testEnvironmentExportFiltersRecentErrors() {
        let lines = [
            "restore started",
            "restore failed: NAND timeout at /Users/butterfly/Library/Logs/mra.log",
            "normal progress line",
            "error: usb port authorization required"
        ]
        let summary = EnvironmentExport.recentErrorSummary(from: lines)
        XCTAssertEqual(summary.count, 2)
        XCTAssertTrue(summary[0].contains("NAND timeout"))
        XCTAssertTrue(summary[1].contains("authorization"))
    }

    func testEnvironmentExportCopyUsesWriter() {
        let (snapshot, sensitive) = environmentFixture()
        let writer = MockPasteboardStringWriter()
        XCTAssertTrue(EnvironmentExport.copy(
            snapshot: snapshot, sensitive: sensitive, using: writer))
        XCTAssertEqual(writer.copied.count, 1)
        XCTAssertTrue(writer.copied[0].contains("MRA 环境摘要（已脱敏）"))
        XCTAssertFalse(writer.copied[0].contains("butterfly"))
    }

    // MARK: - 工具

    private var validSHA: String { String(repeating: "a", count: 64) }

    private func makeSession() -> URLSession {
        let configuration = URLSessionConfiguration.ephemeral
        configuration.protocolClasses = [R11StubURLProtocol.self]
        configuration.timeoutIntervalForRequest = 3
        configuration.timeoutIntervalForResource = 5
        configuration.requestCachePolicy = .reloadIgnoringLocalCacheData
        configuration.urlCache = nil
        configuration.httpCookieStorage = nil
        configuration.urlCredentialStorage = nil
        return URLSession(configuration: configuration)
    }

    private func releaseJSON(
        version: String = "2.0.1",
        sha: String,
        minHelperVersion: String? = nil,
        dmgURL: String = "https://example.com/MRA-test.dmg"
    ) throws -> Data {
        var payload: [String: Any] = [
            "version": version,
            "notes": "R11 测试用发布说明",
            "dmg": [
                "name": "MRA-\(version).dmg",
                "url": dmgURL,
                "sha256": sha
            ]
        ]
        if let minHelperVersion {
            payload["minHelperVersion"] = minHelperVersion
        }
        return try JSONSerialization.data(withJSONObject: payload)
    }

    private func makeRelease(
        version: String = "2.0.1",
        sha: String,
        minHelperVersion: String? = nil,
        dmgURL: String = "https://example.com/MRA-test.dmg"
    ) throws -> LatestRelease {
        try LatestRelease.parse(data: releaseJSON(
            version: version, sha: sha,
            minHelperVersion: minHelperVersion, dmgURL: dmgURL))
    }

    private func stubDMG(release: LatestRelease, payload: Data) {
        R11StubURLProtocol.setHandler { request in
            guard let url = request.url else { throw URLError(.badURL) }
            guard url.absoluteString == release.dmgURL?.absoluteString else {
                throw URLError(.unsupportedURL)
            }
            return (r11HTTPResponse(
                url: url, contentLength: payload.count,
                contentType: "application/octet-stream"), payload)
        }
    }

    private func downloadPrepared(
        data: Data = Data("verified-dmg-bytes".utf8),
        shaOverride: String? = nil
    ) async throws -> PreparedUpdate {
        let release = try makeRelease(
            sha: shaOverride ?? UpdateChecker.sha256Hex(of: data))
        stubDMG(release: release, payload: data)
        let checker = UpdateChecker(
            session: makeSession(),
            downloadDirectory: { self.tempDirectory })
        return try await checker.download(release, to: tempDirectory)
    }

    private func repositoryLatestJSONURL() throws -> URL {
        let testFile = URL(fileURLWithPath: #filePath)
        let appRoot = testFile
            .deletingLastPathComponent()   // DeviceCapturePrototypeTests
            .deletingLastPathComponent()   // Tests
            .deletingLastPathComponent()   // App
        let candidate = appRoot.appendingPathComponent("Resources/latest.json")
        if FileManager.default.fileExists(atPath: candidate.path) {
            return candidate
        }
        let fallback = URL(fileURLWithPath: FileManager.default.currentDirectoryPath)
            .appendingPathComponent("Resources/latest.json")
        guard FileManager.default.fileExists(atPath: fallback.path) else {
            throw XCTSkip("找不到 App/Resources/latest.json")
        }
        return fallback
    }

    private func environmentFixture() -> (EnvironmentSnapshot, EnvironmentSensitiveInputs) {
        let snapshot = EnvironmentSnapshot(
            capturedAt: Date(timeIntervalSince1970: 1_700_000_000),
            macOSVersion: "macOS 15.6.1 (24G90)",
            architecture: "arm64",
            appVersion: "2.0.0",
            appBuild: "20261115.2329",
            helperVersion: "2.0.0",
            socketPath: "/var/run/com.mra.devicecontrol.helper.sock",
            socketState: .listening,
            fullDiskAccess: .granted,
            recentErrorSummary: [
                "restore failed at /Users/butterfly/Library/Logs/mra.log "
                    + "ECID=0x0000600D1A2B3C4D serial=C02XJ0YHJG5H",
                "tmp /var/folders/ab/T/mra-session.log",
                "host MacBook-Pro-de-butterfly",
                "home ~/Documents/mra.log"
            ],
            connectedPortLocation: "控制器 AppleT8112USBXHCI · 端口 2 · RID 0 · "
                + "USB 位置 0x01100000 / 2",
            usbSpeedSummary: [
                "UsbLinkSpeed=480000000 bps（原始协商字段）",
                "DataRate=480 Mbps"
            ])
        let sensitive = EnvironmentSensitiveInputs(
            userName: "butterfly",
            fullUserName: "牛半仙",
            homeDirectory: "/Users/butterfly",
            hostName: "MacBook-Pro-de-butterfly.local",
            ecid: "0x0000600D1A2B3C4D",
            serial: "C02XJ0YHJG5H")
        return (snapshot, sensitive)
    }
}

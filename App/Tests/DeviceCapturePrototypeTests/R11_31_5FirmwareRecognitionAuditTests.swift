import XCTest
@testable import DeviceCapturePrototype
import Foundation

/// R11.31.5 追加：固件识别全链路独立审计的 4 P1 + 2 P2 回归守卫。
@MainActor
final class R11_31_5FirmwareRecognitionAuditTests: XCTestCase {
    private var roots: [URL] = []

    override func tearDown() {
        for root in roots {
            try? FileManager.default.removeItem(at: root)
        }
        roots.removeAll()
        super.tearDown()
    }

    private func makeRoot(_ label: String) throws -> URL {
        let root = URL(fileURLWithPath: "/Users/Shared")
            .appendingPathComponent("mra-r11315-\(label)-\(UUID().uuidString)",
                                    isDirectory: true)
        try FileManager.default.createDirectory(
            at: root, withIntermediateDirectories: true)
        roots.append(root)
        return root
    }

    private func makeSparse(_ url: URL, size: UInt64 = 10 * 1024 * 1024 + 1)
        throws {
        try FileManager.default.createDirectory(
            at: url.deletingLastPathComponent(),
            withIntermediateDirectories: true)
        _ = FileManager.default.createFile(atPath: url.path, contents: nil)
        let handle = try FileHandle(forWritingTo: url)
        try handle.truncate(atOffset: size)
        try handle.close()
    }

    private func source(_ file: String) throws -> String {
        try String(
            contentsOf: URL(fileURLWithPath: #filePath)
                .deletingLastPathComponent()
                .deletingLastPathComponent()
                .deletingLastPathComponent()
                .appendingPathComponent("Sources/DeviceCapturePrototype/\(file)"),
            encoding: .utf8)
    }

    // MARK: - P1-1 本地兜底不得从 home/~/Library 起扫

    func testLocalFallbackRootsNeverIncludeHomeOrLibrary() async throws {
        let home = try makeRoot("home")
        let userRoot = home.appendingPathComponent(
            "客户固件", isDirectory: true)
        try FileManager.default.createDirectory(
            at: userRoot, withIntermediateDirectories: true)
        try FileManager.default.createDirectory(
            at: home.appendingPathComponent("Library", isDirectory: true),
            withIntermediateDirectories: true)

        let service = FirmwareDiscoveryService()
        var capturedRoots: [URL] = []
        await service.installDiscoveryTestProviders(
            spotlight: { _ in [] },
            localScan: { roots, _ in
                capturedRoots = roots
                return FirmwareLocalScanResult(
                    urls: [], permissionDeniedRoots: [])
            })
        _ = await service.discoverIPSWURLs(
            roots: [userRoot], home: home, minimumByteSize: 0)

        let paths = capturedRoots.map {
            $0.resolvingSymlinksInPath().standardizedFileURL.path
        }
        let homePath = home.resolvingSymlinksInPath().standardizedFileURL.path
        XCTAssertFalse(paths.contains(homePath),
                       "本地兜底不能把整个 ~/ 当成扫描根")
        XCTAssertFalse(paths.contains(homePath + "/Library"),
                       "本地兜底不能扫 ~/Library")
        XCTAssertTrue(paths.contains {
            $0 == homePath + "/Desktop" || $0 == homePath + "/Downloads"
                || $0 == homePath + "/Documents"
        }, "桌面/下载/文稿必须保留：\(paths)")
        XCTAssertTrue(paths.contains(
            userRoot.resolvingSymlinksInPath().standardizedFileURL.path),
                      "用户添加目录必须保留")
    }

    func testDirectScanSkipsSymlinksNoiseDirectoriesAndCancellationAware() throws {
        let root = try makeRoot("scan")
        let real = root.appendingPathComponent("real.ipsw")
        try makeSparse(real)
        // 符号链接指向真实 IPSW：不得计入结果。
        try FileManager.default.createSymbolicLink(
            at: root.appendingPathComponent("link.ipsw"),
            withDestinationURL: real)
        for noise in ["Library", "node_modules", ".git"] {
            try makeSparse(
                root.appendingPathComponent("\(noise)/noise.ipsw"))
        }
        let result = FirmwareDiscoveryService.scanLocalRootsDirectly(
            roots: [root], minimumByteSize: 10 * 1024 * 1024)
        XCTAssertEqual(result.urls.map(\.lastPathComponent), ["real.ipsw"])

        let code = try source("FirmwareDiscoveryService.swift")
        XCTAssertTrue(code.contains("maximumEntries"),
                      "直接扫描必须带条目硬上限")
        XCTAssertTrue(code.contains("isSymbolicLink"),
                      "直接扫描必须跳过符号链接")
        XCTAssertTrue(code.contains("seenDirectories"),
                      "直接扫描必须做目录去重")
        XCTAssertTrue(code.contains("Task.isCancelled"),
                      "直接扫描必须响应取消")
    }

    // MARK: - P1-2 外置盘坏包不得卡死整盘合入

    func testBadPackageDoesNotBlockHydrationFromBecomingIdle() async throws {
        let dir = try makeRoot("cache")
        let cache = IPSWIndexCache(directory: dir)
        let good = dir.appendingPathComponent("good.ipsw")
        let bad = dir.appendingPathComponent("bad.ipsw")
        try makeSparse(good)
        try makeSparse(bad)
        let service = FirmwareIndexMetadataService(
            cache: cache,
            metadataReader: { url in
                if url.lastPathComponent == "bad.ipsw" {
                    throw IPSWMetadataError.cannotRead("corrupt")
                }
                return IPSWMetadataReadResult(
                    validity: .valid,
                    metadata: IPSWMetadata(
                        productTypes: ["Mac14,2"], identities: [],
                        productVersion: "26.1", productBuild: "25B78"),
                    error: nil,
                    fileIdentity: nil,
                    buildManifestSHA256: "abc",
                    wholeFileSHA256: nil)
            })
        service.enqueueHydration(url: good)
        service.enqueueHydration(url: bad)
        await service.waitForIdle()
        XCTAssertTrue(service.isIdle)
        XCTAssertNotNil(service.cachedItem(for: good))
        XCTAssertNil(service.cachedItem(for: bad))
        let code = try source("RestoreWorkspaceModel.swift")
        let start = try XCTUnwrap(
            code.range(of: "private func refreshAfterExternalVolumeHydrationIfReady"))
        let end = try XCTUnwrap(
            code.range(of: "private func removeFirmwarePresentationForUnmountedVolume"))
        let body = String(code[start.lowerBound..<end.lowerBound])
        XCTAssertTrue(body.contains("service.isIdle"),
                      "合入条件必须是补读服务空闲（跳过失败项），而不是每条都命中缓存")
        XCTAssertFalse(body.contains("cachedItem("),
                       "坏包永不入缓存，逐条 cachedItem 检查会永久卡死整盘")
    }

    // MARK: - P1-3 无默认/无历史自动预选最新兼容固件

    func testAutoMatchesNewestCompatibleWhenNoDefaultsOrHistory() {
        let model = "Mac14,2"
        let target = FirmwareTargetIdentity(
            productType: model, machineIdentifier: model,
            deviceClass: "j413ap", boardID: 0x24, chipID: 0x8132,
            provenance: .liveConfirmed)
        func candidate(_ version: String, _ build: String,
                       _ status: HardwareCompatibilityStatus)
            -> FirmwareRecommendationCandidate {
            FirmwareRecommendationCandidate(
                entry: FirmwareLibraryEntry(
                    id: UUID(),
                    url: URL(fileURLWithPath: "/tmp/\(version).ipsw"),
                    state: .available,
                    addedAt: Date(timeIntervalSince1970: 1),
                    lastSeenAt: Date(timeIntervalSince1970: 2),
                    fileIdentity: nil,
                    metadata: IPSWMetadata(
                        productTypes: [model], identities: [],
                        productVersion: version, productBuild: build),
                    validity: .valid,
                    errorMessage: nil,
                    wholeFileSHA256: nil,
                    duplicateEntryIDs: []),
                compatibility: HardwareCompatibility(
                    status: status, message: ""))
        }
        let older = candidate("26.4", "25E241", .compatible)
        let newest = candidate("27.9", "26C99", .compatible)
        let unverified = candidate("27.10", "26C100", .unverified)
        let request = FirmwareRecommendationRequest(
            target: target,
            candidates: [older, newest, unverified],
            modelDefaultCandidateID: nil,
            globalDefaultCandidateID: nil,
            manualCandidateID: nil)
        let recommendation = FirmwareRecommendationEngine().recommend(request)
        XCTAssertNotNil(recommendation,
                        "无默认无历史时必须自动预选最新兼容固件")
        XCTAssertEqual(recommendation?.candidate.id, newest.id)
        XCTAssertEqual(recommendation?.source.rawValue,
                       "firmwareLibraryAutoMatch")
        XCTAssertEqual(recommendation?.tier?.rawValue, 5)
        XCTAssertEqual(recommendation?.requiresManualConfirmation, true)
        XCTAssertTrue(recommendation?.basis.contains("固件库自动匹配") == true)
    }

    // MARK: - P1-4 慢速外置盘超时

    func testMetadataReadTimeoutAllowsSlowExternalDisk() {
        XCTAssertGreaterThanOrEqual(
            IPSWMetadataReader.metadataReadTimeout, 20,
            "慢速 USB/机械盘 16 GB IPSW 在 2 路并发下不能被 8s 误判为损坏")
    }

    // MARK: - P2-1 / P2-2 实时监听与浅扫深度

    func testSpotlightPredicateIsCaseInsensitive() throws {
        let code = try source("FirmwareDiscoveryService.swift")
        XCTAssertTrue(
            code.contains("NSPredicate(format: \"kMDItemFSName LIKE[c] '*.ipsw'\")"),
            "NSMetadataQuery 必须大小写不敏感")
    }

    func testStandardShallowScanDepthCoversThreeLevels() {
        XCTAssertEqual(ExternalVolumeShallowScanLimits.standard.maximumDepth, 3)
        XCTAssertEqual(ExternalVolumeShallowScanLimits.standard.maximumEntries,
                       20_000)
    }
}

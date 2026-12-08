import XCTest
@testable import DeviceCapturePrototype
import Foundation

/// R11.31.4 热修：固件搜索摆脱纯 Spotlight 依赖（本地只读递归兜底）、
/// 外置卷零扫描与权限受限中文提示。
final class R11_31_4FirmwareLocalFallbackTests: XCTestCase {
    private var roots: [URL] = []

    override func tearDown() {
        for root in roots {
            try? FileManager.default.setAttributes(
                [.posixPermissions: 0o755], ofItemAtPath: root.path)
            try? FileManager.default.removeItem(at: root)
        }
        roots.removeAll()
        super.tearDown()
    }

    // MARK: - 夹具

    /// 用 /Users/Shared 下的临时 home，避开系统临时根过滤器。
    private func makeHome() throws -> URL {
        let home = URL(fileURLWithPath: "/Users/Shared")
            .appendingPathComponent(
                "mra-r11314-home-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(
            at: home, withIntermediateDirectories: true)
        roots.append(home)
        return home
    }

    private func makeSparseIPSW(at url: URL, size: UInt64) throws {
        try FileManager.default.createDirectory(
            at: url.deletingLastPathComponent(),
            withIntermediateDirectories: true)
        guard FileManager.default.createFile(
            atPath: url.path, contents: nil) else {
            return XCTFail("cannot create \(url.path)")
        }
        let handle = try FileHandle(forWritingTo: url)
        try handle.truncate(atOffset: size)
        try handle.close()
    }

    private var productionGate: UInt64 {
        FirmwareIPSWSizeGate.productionMinimumByteSize
    }

    private func source(_ file: String) throws -> String {
        let url = URL(fileURLWithPath: #filePath)
            .deletingLastPathComponent()
            .deletingLastPathComponent()
            .deletingLastPathComponent()
            .appendingPathComponent(
                "Sources/DeviceCapturePrototype/\(file)")
        return try String(contentsOf: url, encoding: .utf8)
    }

    // MARK: - 1. Spotlight 为空时仍能发现桌面二级文件夹

    func testLocalFallbackFindsNestedDesktopFolderWhenSpotlightEmpty() async throws {
        let home = try makeHome()
        let nested = home.appendingPathComponent(
            "Desktop/客户资料/主板备份/sample.ipsw")
        try makeSparseIPSW(at: nested, size: productionGate + 1)

        let service = FirmwareDiscoveryService()
        await service.installDiscoveryTestProviders(spotlight: { _ in [] })
        let urls = await service.discoverIPSWURLs(
            roots: [], home: home, minimumByteSize: productionGate)
        XCTAssertTrue(
            urls.contains { $0.path == nested.standardizedFileURL.path },
            "Desktop/a/b/sample.ipsw 必须被直接扫描兜底发现，实际：\(urls)")
        let notice = await service.lastScanNotice
        XCTAssertNil(notice)
    }

    // MARK: - 2. 假小文件仍被 10 MiB 门禁拦截

    func testLocalFallbackRejectsTinyFakeIPSW() async throws {
        let home = try makeHome()
        let tiny = home.appendingPathComponent("Downloads/fake.ipsw")
        try makeSparseIPSW(at: tiny, size: 517)

        let service = FirmwareDiscoveryService()
        await service.installDiscoveryTestProviders(spotlight: { _ in [] })
        let urls = await service.discoverIPSWURLs(
            roots: [], home: home, minimumByteSize: productionGate)
        XCTAssertFalse(urls.contains { $0.path == tiny.path })
    }

    // MARK: - 3. 不扫描外置卷

    func testLocalFallbackRootsExcludeExternalVolumes() throws {
        let home = try makeHome()
        let custom = home.appendingPathComponent("MyFirmware", isDirectory: true)
        try FileManager.default.createDirectory(
            at: custom, withIntermediateDirectories: true)
        let all = FirmwareDiscoveryService.localFallbackRoots(
            home: home,
            userRoots: [
                URL(fileURLWithPath: "/Volumes/ExtFW"),
                URL(fileURLWithPath: "/Volumes/ExtFW/sub"),
                custom,
            ])
        XCTAssertTrue(all.contains { $0.path == custom.path })
        XCTAssertFalse(all.contains { $0.path.hasPrefix("/Volumes") },
                       "外置卷及其子目录一律不得进入本地兜底")
        // macOS 上外置卷挂载点解析后仍可能以 /Volumes 开头；这里同时断言
        // 未解析的原始输入不会被原样放行。
        XCTAssertFalse(all.contains {
            $0.path == "/Volumes/ExtFW" || $0.path == "/Volumes/ExtFW/sub"
        })
    }

    // MARK: - 4. 权限受限给出中文提示（注入 + 真实 EACCES + 模型拼接）

    func testPermissionDeniedSurfacesChineseNotice() async throws {
        let home = try makeHome()
        let service = FirmwareDiscoveryService()
        await service.installDiscoveryTestProviders(
            spotlight: { _ in [] },
            localScan: { _, _ in
                FirmwareLocalScanResult(
                    urls: [], permissionDeniedRoots: ["桌面", "文稿"])
            })
        _ = await service.discoverIPSWURLs(
            roots: [], home: home, minimumByteSize: productionGate)
        let notice = await service.lastScanNotice
        XCTAssertNotNil(notice)
        XCTAssertTrue(notice?.contains("权限") == true)
        XCTAssertTrue(notice?.contains("系统设置") == true)
        XCTAssertTrue(notice?.contains("桌面") == true)

        // 模型层拼接（纯函数）不得把提示吞掉。
        let merged = RestoreWorkspaceModel.firmwareDiscoveryText(
            "扫描完成。 0", notice: notice)
        XCTAssertTrue(merged.contains("权限"))
    }

    func testRealPermissionDeniedDirectoryIsReported() throws {
        let home = try makeHome()
        let locked = home.appendingPathComponent(
            "Documents/上锁目录", isDirectory: true)
        try FileManager.default.createDirectory(
            at: locked, withIntermediateDirectories: true)
        try FileManager.default.setAttributes(
            [.posixPermissions: 0o000], ofItemAtPath: locked.path)
        let result = FirmwareDiscoveryService.scanLocalRootsDirectly(
            roots: [home.appendingPathComponent("Documents", isDirectory: true)],
            minimumByteSize: productionGate)
        try? FileManager.default.setAttributes(
            [.posixPermissions: 0o755], ofItemAtPath: locked.path)
        XCTAssertFalse(result.permissionDeniedRoots.isEmpty,
                       "目录存在但读取被拒必须上报，不得静默返回 0")
        XCTAssertTrue(result.permissionDeniedRoots.contains("上锁目录"))
    }

    // MARK: - 5. 跳过隐藏 / 包 / .Trash

    func testDirectScanSkipsHiddenPackagesAndTrash() throws {
        let home = try makeHome()
        let docs = home.appendingPathComponent("Documents", isDirectory: true)
        let good = docs.appendingPathComponent("real.ipsw")
        try makeSparseIPSW(at: good, size: productionGate + 1)
        try makeSparseIPSW(
            at: docs.appendingPathComponent(".hidden/secret.ipsw"),
            size: productionGate + 1)
        try makeSparseIPSW(
            at: docs.appendingPathComponent("Fake.app/inside.ipsw"),
            size: productionGate + 1)
        try makeSparseIPSW(
            at: docs.appendingPathComponent(".Trash/trash.ipsw"),
            size: productionGate + 1)
        let result = FirmwareDiscoveryService.scanLocalRootsDirectly(
            roots: [docs], minimumByteSize: productionGate)
        XCTAssertEqual(result.urls.map(\.lastPathComponent), ["real.ipsw"])
    }

    // MARK: - 6. mdfind 大小写不敏感 + Spotlight 谓词保持原样

    func testMdfindQueryIsCaseInsensitiveAndSpotlightPredicateUnchanged() throws {
        let text = try source("FirmwareDiscoveryService.swift")
        XCTAssertTrue(text.contains("\"kMDItemFSName == '*.ipsw'c\""),
                      "mdfind 必须大小写不敏感（'c' 后缀）")
        // R11.31.5 P2-1：NSMetadataQuery 也必须大小写不敏感（LIKE[c]）。
        XCTAssertTrue(text.contains(
            "NSPredicate(format: \"kMDItemFSName LIKE[c] '*.ipsw'\")"),
            "NSMetadataQuery 必须使用 LIKE[c] 大小写不敏感谓词")
    }

    // MARK: - 7. Spotlight 与本地兜底按路径去重合并

    func testSpotlightAndLocalFallbackMergeIsDeduped() async throws {
        let home = try makeHome()
        let nested = home.appendingPathComponent(
            "Desktop/a/b/sample.ipsw")
        try makeSparseIPSW(at: nested, size: productionGate + 1)
        let service = FirmwareDiscoveryService()
        await service.installDiscoveryTestProviders(
            spotlight: { _ in [nested] })
        let urls = await service.discoverIPSWURLs(
            roots: [], home: home, minimumByteSize: productionGate)
        XCTAssertEqual(urls.filter { $0.path == nested.path }.count, 1)
    }
}

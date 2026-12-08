import Foundation
import XCTest
@testable import DeviceCapturePrototype

// R11.31.8 Track 2（D5）：旧 schema 预热记录的真实后台自愈。
//
// 覆盖：
// - 旧 index（无 `directoryRestoreVerified` 字段）→ 后台真实校验 → `.verified`；
// - 结构/完整性失败 → 写 false + 具体拒绝原因，绝不写 true、绝不删 bundle；
// - heal 全程不触碰 pending-prewarm.json、不触发解包；
// - Restore 忙碌（`environment.operationBusy`）时跳过且不写；
// - 磁盘记录被替换（buildManifestSHA256 变化）时放弃写回、保留新记录；
// - 并发/重复调用只跑一次且状态稳定；
// - 启动巡检严格顺序含 `legacyVerification` 步骤并真实自愈旧记录。
//
// 全部使用隔离临时根目录，不接触生产缓存、不接触真机、不做真实 Restore。

// MARK: - 隔离根与夹具

private let healIsolatedRoot: URL = {
    let url = FileManager.default.temporaryDirectory
        .appendingPathComponent(
            "mra-r11318-track2-d5-\(ProcessInfo.processInfo.processIdentifier)",
            isDirectory: true)
    try? FileManager.default.createDirectory(
        at: url, withIntermediateDirectories: true)
    return url
}()

private func healSandbox(_ label: String) throws -> URL {
    let url = healIsolatedRoot.appendingPathComponent(
        "\(label)-\(UUID().uuidString)", isDirectory: true)
    try FileManager.default.createDirectory(
        at: url, withIntermediateDirectories: true)
    return url
}

private func healBundleKey(_ seed: Character = "a") -> String {
    "pm-" + String(repeating: String(seed), count: 64)
}

/// 合法的 BuildManifest.plist：非空 `BuildIdentities` 且引用核心 `.dmg` 镜像。
private func healBuildManifestData(
    coreImagePath: String = "Firmware/Core.dmg"
) throws -> Data {
    let manifest: [String: Any] = [
        "BuildIdentities": [
            [
                "Info": [
                    "ProductVersion": "27.1",
                    "ProductBuildVersion": "26B131",
                ],
                "Manifest": [
                    "RestoreDeviceTree": [
                        "Info": ["Path": coreImagePath],
                    ],
                ],
            ],
        ],
    ]
    return try PropertyListSerialization.data(
        fromPropertyList: manifest, format: .xml, options: 0)
}

private func healWritePlist(_ object: Any, to url: URL) throws {
    try FileManager.default.createDirectory(
        at: url.deletingLastPathComponent(),
        withIntermediateDirectories: true)
    let data = try PropertyListSerialization.data(
        fromPropertyList: object, format: .xml, options: 0)
    try data.write(to: url)
}

/// 写入目录恢复所需的客观结构（不含 `.mra-prewarm-manifest.json`）。
@discardableResult
private func healWriteBundleStructure(
    at bundleURL: URL,
    buildManifest: Data,
    coreImagePath: String = "Firmware/Core.dmg",
    includeCoreImage: Bool = true,
    includeBootability: Bool = true,
    restorePlist: [String: Any]? = ["RestoreBehavior": "Erase"]
) throws -> URL {
    let fm = FileManager.default
    try fm.createDirectory(at: bundleURL, withIntermediateDirectories: true)
    try buildManifest.write(
        to: bundleURL.appendingPathComponent("BuildManifest.plist"))
    if includeCoreImage {
        let core = bundleURL.appendingPathComponent(coreImagePath)
        try fm.createDirectory(
            at: core.deletingLastPathComponent(),
            withIntermediateDirectories: true)
        try Data(repeating: 0x41, count: 8192).write(to: core)
    }
    if includeBootability {
        let brain = bundleURL.appendingPathComponent(
            "BootabilityBundle/Restore/Bootability/BootabilityBrain.framework",
            isDirectory: true)
        try fm.createDirectory(at: brain, withIntermediateDirectories: true)
        if let restorePlist {
            try healWritePlist(
                restorePlist,
                to: bundleURL.appendingPathComponent(
                    "BootabilityBundle/Restore/Restore.plist"))
        }
    }
    return bundleURL
}

/// 生成并写入 schema 2 的预热清单（`verifyQuick` 可接受）。
@discardableResult
private func healWritePrewarmManifest(
    bundleURL: URL,
    bundleKey: String,
    sourceIPSWPath: String
) throws -> PrewarmManifest {
    let scan = try PrewarmIntegrityChecker.scanBundle(at: bundleURL)
    let manifest = PrewarmManifest(
        schemaVersion: PrewarmIntegrityChecker.manifestSchemaVersion,
        bundleKey: bundleKey,
        sourceIPSWPath: sourceIPSWPath,
        sourceIPSPSize: 512,
        sourceIPSWSHA256: String(repeating: "a", count: 64),
        sourceIPSWSampleDigest: "sample-digest",
        unpackDuration: 0,
        diskBytes: 0,
        createdAt: Date(timeIntervalSince1970: 1_700_000_000),
        buildManifestSHA256: scan.buildManifestSHA256,
        coreImageBaseline: scan.coreImageBaseline,
        entries: scan.entries)
    try PrewarmIntegrityChecker.writeManifest(manifest, to: bundleURL)
    return manifest
}

private func healRecord(
    manifest: PrewarmManifest,
    ipswPath: String
) -> PrewarmBundleRecord {
    PrewarmBundleRecord(
        bundleKey: manifest.bundleKey,
        ipswPath: ipswPath,
        ipswSize: manifest.sourceIPSPSize,
        ipswSHA256: manifest.sourceIPSWSHA256,
        createdAt: manifest.createdAt,
        unpackDuration: manifest.unpackDuration,
        diskBytes: 0,
        buildManifestSHA256: manifest.buildManifestSHA256)
}

/// 写入 R11.31.6 形态的 index：`directoryRestoreVerified` 等可选字段缺省。
@discardableResult
private func healWriteIndex(
    root: URL,
    records: [PrewarmBundleRecord]
) throws -> Data {
    let encoder = JSONEncoder()
    encoder.outputFormatting = [.sortedKeys]
    let encoded = try encoder.encode(records)
    let recordsObject = try JSONSerialization.jsonObject(with: encoded)
    let file: [String: Any] = [
        "schemaVersion": 1,
        "records": recordsObject,
    ]
    let data = try JSONSerialization.data(
        withJSONObject: file, options: [.sortedKeys])
    try data.write(
        to: root.appendingPathComponent("index.json"), options: .atomic)
    return data
}

private func healReadIndexRecords(root: URL) throws
    -> [PrewarmBundleRecord] {
    let data = try Data(contentsOf: root.appendingPathComponent("index.json"))
    let object = try XCTUnwrap(
        JSONSerialization.jsonObject(with: data) as? [String: Any])
    let records = object["records"] ?? []
    let recordsData = try JSONSerialization.data(withJSONObject: records)
    return try JSONDecoder().decode(
        [PrewarmBundleRecord].self, from: recordsData)
}

private func healIndexBytes(root: URL) throws -> Data {
    try Data(contentsOf: root.appendingPathComponent("index.json"))
}

private struct LegacyHealFixture {
    let root: URL
    let bundleKey: String
    let bundleURL: URL
    let ipswURL: URL
    let manifest: PrewarmManifest
    let record: PrewarmBundleRecord
}

/// 旧 index + 隔离根下真实合法 bundle（结构 + 预热清单 + 索引）。
private func makeLegacyHealFixture(
    root: URL,
    seed: Character = "a"
) throws -> LegacyHealFixture {
    let key = healBundleKey(seed)
    let bundle = root.appendingPathComponent(key, isDirectory: true)
    let buildManifest = try healBuildManifestData()
    try healWriteBundleStructure(at: bundle, buildManifest: buildManifest)
    let ipsw = root.appendingPathComponent(
        "fixtures/UniversalMac_27.1_26B131_Restore.ipsw")
    try FileManager.default.createDirectory(
        at: ipsw.deletingLastPathComponent(),
        withIntermediateDirectories: true)
    try Data(repeating: 0x42, count: 512).write(to: ipsw)
    let manifest = try healWritePrewarmManifest(
        bundleURL: bundle,
        bundleKey: key,
        sourceIPSWPath: ipsw.path)
    let record = healRecord(manifest: manifest, ipswPath: ipsw.path)
    try healWriteIndex(root: root, records: [record])
    return LegacyHealFixture(
        root: root,
        bundleKey: key,
        bundleURL: bundle,
        ipswURL: ipsw,
        manifest: manifest,
        record: record)
}

@MainActor
private func makeHealManager(
    root: URL,
    operationBusy: Bool = false,
    volumeOnline: Bool = true,
    auditStepObserver: (@Sendable (String) -> Void)? = nil
) -> PrewarmBundleManager {
    var environment = PrewarmBundleEnvironment(rootURL: root)
    environment.availableBytes = { _ in 200 * 1024 * 1024 * 1024 }
    environment.operationBusy = { operationBusy }
    environment.volumeIsOnline = { _ in volumeOnline }
    environment.auditStepObserver = auditStepObserver
    // 启动巡检在本文件只用于 D5，不配置 pending 条目；延迟注入 0 保证即时语义。
    environment.pendingRetryDelaySeconds = 0
    return PrewarmBundleManager(environment: environment)
}

private final class HealStringCollector: @unchecked Sendable {
    private let lock = NSLock()
    private var values: [String] = []
    func append(_ value: String) {
        lock.lock(); values.append(value); lock.unlock()
    }
    var snapshot: [String] {
        lock.lock(); defer { lock.unlock() }; return values
    }
}

/// 断言状态为 `.pendingVerification` 并返回原因。
private func healAssertPending(
    _ state: PrewarmVerificationState,
    file: StaticString = #filePath,
    line: UInt = #line
) -> String? {
    guard case .pendingVerification(let reason) = state else {
        XCTFail(
            "期望 .pendingVerification，实际 \(state)", file: file, line: line)
        return nil
    }
    return reason
}

/// 断言状态为 `.rejected` 且原因非空，返回原因。
private func healAssertRejected(
    _ state: PrewarmVerificationState,
    file: StaticString = #filePath,
    line: UInt = #line
) -> String? {
    guard case .rejected(let reason) = state else {
        XCTFail("期望 .rejected，实际 \(state)", file: file, line: line)
        return nil
    }
    XCTAssertFalse(
        reason.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty,
        "拒绝原因必须非空", file: file, line: line)
    return reason
}

// MARK: - D5：旧记录真实自愈

final class R11_31_8LegacyPrewarmHealTests: XCTestCase {

    @MainActor
    func testLegacyIndexWithoutVerificationFieldHealsToVerified() async throws {
        let root = try healSandbox("heal-ok")
        defer { try? FileManager.default.removeItem(at: root) }
        let fixture = try makeLegacyHealFixture(root: root)

        let rawIndex = try XCTUnwrap(
            String(
                data: try healIndexBytes(root: root),
                encoding: .utf8))
        XCTAssertFalse(
            rawIndex.contains("directoryRestoreVerified"),
            "夹具必须是 R11.31.6 旧 schema（无验证字段）：\(rawIndex)")

        let manager = makeHealManager(root: root)
        XCTAssertNotNil(
            healAssertPending(
                manager.verificationState(forIPSWAt: fixture.ipswURL)),
            "旧记录初始必须为待验证，绝不能当作通过")

        let state = await manager.verifyLegacyRecordIfNeeded(
            forIPSWAt: fixture.ipswURL)
        XCTAssertEqual(
            state, .verified,
            "合法旧 bundle 重新验证必须通过：\(manager.lastError ?? "nil")")

        let records = try healReadIndexRecords(root: root)
        XCTAssertEqual(records.count, 1)
        XCTAssertEqual(records[0].directoryRestoreVerified, true,
                       "验证通过必须原子持久化为 true")
        XCTAssertNil(records[0].directoryRestoreRejectionReason,
                     "通过时不得保留拒绝原因")

        manager.refresh()
        XCTAssertEqual(
            manager.verificationState(forIPSWAt: fixture.ipswURL),
            .verified,
            "重新 refresh 后仍必须是 verified（读的是持久化索引）")
    }

    @MainActor
    func testHealFailureMissingBootabilityWritesFalseAndKeepsBundle()
        async throws {
        let root = try healSandbox("heal-missing-bootability")
        defer { try? FileManager.default.removeItem(at: root) }
        let fixture = try makeLegacyHealFixture(root: root)
        try FileManager.default.removeItem(
            at: fixture.bundleURL.appendingPathComponent("BootabilityBundle"))

        let manager = makeHealManager(root: root)
        let state = await manager.verifyLegacyRecordIfNeeded(
            forIPSWAt: fixture.ipswURL)
        let reason = healAssertRejected(state)
        XCTAssertFalse(reason?.isEmpty ?? true)

        let records = try healReadIndexRecords(root: root)
        XCTAssertEqual(records.count, 1)
        XCTAssertEqual(records[0].directoryRestoreVerified, false,
                       "失败必须写 false，绝不写 true")
        XCTAssertFalse(
            (records[0].directoryRestoreRejectionReason ?? "")
                .trimmingCharacters(in: .whitespacesAndNewlines).isEmpty,
            "失败必须写具体拒绝原因")
        XCTAssertTrue(
            FileManager.default.fileExists(atPath: fixture.bundleURL.path),
            "验证失败绝不能删除 bundle")
        XCTAssertFalse(
            FileManager.default.fileExists(
                atPath: root.appendingPathComponent("pending-prewarm.json").path),
            "验证失败不得新增 pending-prewarm.json")
    }

    @MainActor
    func testHealFailureCorruptBuildManifestWritesFalseAndKeepsBundle()
        async throws {
        let root = try healSandbox("heal-corrupt-manifest")
        defer { try? FileManager.default.removeItem(at: root) }
        let fixture = try makeLegacyHealFixture(root: root)
        try Data("not a plist".utf8).write(
            to: fixture.bundleURL.appendingPathComponent("BuildManifest.plist"))

        let manager = makeHealManager(root: root)
        let state = await manager.verifyLegacyRecordIfNeeded(
            forIPSWAt: fixture.ipswURL)
        let reason = healAssertRejected(state)
        XCTAssertTrue(
            reason?.contains(PrewarmDirectoryRestoreValidator
                .codeBuildManifestInvalid) == true,
            "拒绝原因必须带 validator 具体码：\(reason ?? "nil")")

        let records = try healReadIndexRecords(root: root)
        XCTAssertEqual(records[0].directoryRestoreVerified, false)
        XCTAssertTrue(
            FileManager.default.fileExists(atPath: fixture.bundleURL.path))
    }

    @MainActor
    func testHealFailureMissingCoreImageWritesFalseAndKeepsBundle()
        async throws {
        let root = try healSandbox("heal-missing-core")
        defer { try? FileManager.default.removeItem(at: root) }
        let fixture = try makeLegacyHealFixture(root: root)
        try FileManager.default.removeItem(
            at: fixture.bundleURL.appendingPathComponent("Firmware/Core.dmg"))

        let manager = makeHealManager(root: root)
        let state = await manager.verifyLegacyRecordIfNeeded(
            forIPSWAt: fixture.ipswURL)
        let reason = healAssertRejected(state)
        XCTAssertTrue(
            reason?.contains(PrewarmDirectoryRestoreValidator
                .codeCoreImageMissing) == true,
            "拒绝原因必须带 validator 具体码：\(reason ?? "nil")")

        let records = try healReadIndexRecords(root: root)
        XCTAssertEqual(records[0].directoryRestoreVerified, false)
        XCTAssertTrue(
            FileManager.default.fileExists(atPath: fixture.bundleURL.path))
    }

    @MainActor
    func testHealFailureQuickIntegrityMismatchWritesFalse() async throws {
        let root = try healSandbox("heal-quick-fail")
        defer { try? FileManager.default.removeItem(at: root) }
        let fixture = try makeLegacyHealFixture(root: root)
        // 结构校验仍通过（BuildManifest/Bootability/核心镜像都在），但清单外的
        // 未登记文件让 verifyQuick 判为不完整。
        try Data(repeating: 0x43, count: 64).write(
            to: fixture.bundleURL.appendingPathComponent("Unregistered.bin"))

        let manager = makeHealManager(root: root)
        let state = await manager.verifyLegacyRecordIfNeeded(
            forIPSWAt: fixture.ipswURL)
        let reason = healAssertRejected(state)
        XCTAssertTrue(
            reason?.contains("完整性校验") == true,
            "quick 失败必须给出 quick summary：\(reason ?? "nil")")

        let records = try healReadIndexRecords(root: root)
        XCTAssertEqual(records[0].directoryRestoreVerified, false)
        XCTAssertTrue(
            FileManager.default.fileExists(atPath: fixture.bundleURL.path))
    }

    @MainActor
    func testHealNeverTouchesPendingJournal() async throws {
        let root = try healSandbox("heal-pending-untouched")
        defer { try? FileManager.default.removeItem(at: root) }
        let fixture = try makeLegacyHealFixture(root: root)
        let journal = PrewarmPendingJournal(rootURL: root)
        let entry = PrewarmPendingEntry(
            path: root.appendingPathComponent("Other.ipsw").path,
            sourceSize: 123,
            sampleDigest: "digest",
            generation: "g-untouched",
            state: "pending",
            autoAttempts: 0,
            userCancelled: false)
        try journal.upsert(entry)
        let before = try Data(contentsOf: journal.fileURL)

        let manager = makeHealManager(root: root)
        let state = await manager.verifyLegacyRecordIfNeeded(
            forIPSWAt: fixture.ipswURL)
        XCTAssertEqual(state, .verified)

        let after = try Data(contentsOf: journal.fileURL)
        XCTAssertEqual(after, before, "heal 必须逐字节保留 pending-prewarm.json")
        XCTAssertEqual(journal.load().entries, [entry])
    }

    @MainActor
    func testHealSkipsWithoutWriteWhenOperationBusy() async throws {
        let root = try healSandbox("heal-busy")
        defer { try? FileManager.default.removeItem(at: root) }
        let fixture = try makeLegacyHealFixture(root: root)
        let before = try healIndexBytes(root: root)

        let manager = makeHealManager(root: root, operationBusy: true)
        let state = await manager.verifyLegacyRecordIfNeeded(
            forIPSWAt: fixture.ipswURL)
        healAssertPending(state, line: #line)
        XCTAssertEqual(
            try healIndexBytes(root: root), before,
            "活动 Restore 期间必须跳过且绝不写索引")
        XCTAssertFalse(
            try String(
                data: healIndexBytes(root: root),
                encoding: .utf8)?.contains("directoryRestoreVerified") ?? true)
    }

    @MainActor
    func testHealDoesNotOverwriteRecordReplacedOnDisk() async throws {
        let root = try healSandbox("heal-replaced")
        defer { try? FileManager.default.removeItem(at: root) }
        let fixture = try makeLegacyHealFixture(root: root)
        // manager 先加载旧记录到内存，随后索引被外部进程替换（BuildManifest
        // 基线变化）——heal 写回时必须复核身份并放弃，保留新记录。
        let manager = makeHealManager(root: root)

        let replaced = PrewarmBundleRecord(
            bundleKey: fixture.record.bundleKey,
            ipswPath: fixture.record.ipswPath,
            ipswSize: fixture.record.ipswSize,
            ipswSHA256: fixture.record.ipswSHA256,
            createdAt: fixture.record.createdAt,
            unpackDuration: fixture.record.unpackDuration,
            diskBytes: fixture.record.diskBytes,
            buildManifestSHA256: String(repeating: "b", count: 64))
        let replacedBytes = try healWriteIndex(root: root, records: [replaced])

        let state = await manager.verifyLegacyRecordIfNeeded(
            forIPSWAt: fixture.ipswURL)
        healAssertPending(state, line: #line)
        XCTAssertEqual(
            try healIndexBytes(root: root), replacedBytes,
            "身份不符时必须放弃写回，逐字节保留新记录")
        let records = try healReadIndexRecords(root: root)
        XCTAssertEqual(records[0].buildManifestSHA256,
                       String(repeating: "b", count: 64))
        XCTAssertNil(records[0].directoryRestoreVerified,
                     "新记录绝不能被旧验证结果覆盖")
    }

    @MainActor
    func testTerminalStatesAreReturnedWithoutRewrite() async throws {
        let root = try healSandbox("heal-terminal")
        defer { try? FileManager.default.removeItem(at: root) }

        // 已通过记录：直接返回 .verified，不写。
        let verifiedRecord = PrewarmBundleRecord(
            bundleKey: healBundleKey("c"),
            ipswPath: root.appendingPathComponent("Verified.ipsw").path,
            ipswSize: 512,
            ipswSHA256: String(repeating: "a", count: 64),
            createdAt: Date(timeIntervalSince1970: 1_700_000_100),
            unpackDuration: 0,
            diskBytes: 0,
            buildManifestSHA256: String(repeating: "c", count: 64),
            directoryRestoreVerified: true)
        let verifiedRoot = try healSandbox("heal-terminal-verified")
        defer { try? FileManager.default.removeItem(at: verifiedRoot) }
        let verifiedBytes = try healWriteIndex(
            root: verifiedRoot, records: [verifiedRecord])
        let verifiedManager = makeHealManager(root: verifiedRoot)
        let verifiedState = await verifiedManager.verifyLegacyRecordIfNeeded(
            forIPSWAt: URL(fileURLWithPath: verifiedRecord.ipswPath))
        XCTAssertEqual(verifiedState, .verified)
        XCTAssertEqual(try healIndexBytes(root: verifiedRoot), verifiedBytes,
                       ".verified 必须直接返回且不改写索引")

        // 已拒绝记录：保留原因，不重试、不写。
        let rejectedRecord = PrewarmBundleRecord(
            bundleKey: healBundleKey("d"),
            ipswPath: root.appendingPathComponent("Rejected.ipsw").path,
            ipswSize: 512,
            ipswSHA256: String(repeating: "a", count: 64),
            createdAt: Date(timeIntervalSince1970: 1_700_000_200),
            unpackDuration: 0,
            diskBytes: 0,
            buildManifestSHA256: String(repeating: "d", count: 64),
            directoryRestoreVerified: false,
            directoryRestoreRejectionReason: "结构校验失败（测试）")
        let rejectedRoot = try healSandbox("heal-terminal-rejected")
        defer { try? FileManager.default.removeItem(at: rejectedRoot) }
        let rejectedBytes = try healWriteIndex(
            root: rejectedRoot, records: [rejectedRecord])
        let rejectedManager = makeHealManager(root: rejectedRoot)
        let rejectedState = await rejectedManager.verifyLegacyRecordIfNeeded(
            forIPSWAt: URL(fileURLWithPath: rejectedRecord.ipswPath))
        healAssertRejected(rejectedState, line: #line)
        XCTAssertEqual(try healIndexBytes(root: rejectedRoot), rejectedBytes,
                       ".rejected 必须直接返回且不改写索引")

        // 未缓存：直接 .notCached。
        let emptyRoot = try healSandbox("heal-terminal-empty")
        defer { try? FileManager.default.removeItem(at: emptyRoot) }
        let emptyManager = makeHealManager(root: emptyRoot)
        let notCached = await emptyManager.verifyLegacyRecordIfNeeded(
            forIPSWAt: emptyRoot.appendingPathComponent("Nope.ipsw"))
        XCTAssertEqual(notCached, .notCached)
    }

    @MainActor
    func testConcurrentHealCallsRunOnceAndStayStable() async throws {
        let root = try healSandbox("heal-concurrent")
        defer { try? FileManager.default.removeItem(at: root) }
        let fixture = try makeLegacyHealFixture(root: root)
        let manager = makeHealManager(root: root)

        let first = Task { @MainActor in
            await manager.verifyLegacyRecordIfNeeded(
                forIPSWAt: fixture.ipswURL)
        }
        await Task.yield()
        let second = await manager.verifyLegacyRecordIfNeeded(
            forIPSWAt: fixture.ipswURL)
        healAssertPending(second, line: #line)

        let firstState = await first.value
        XCTAssertEqual(firstState, .verified)

        let bytesAfterFirst = try healIndexBytes(root: root)
        let third = await manager.verifyLegacyRecordIfNeeded(
            forIPSWAt: fixture.ipswURL)
        XCTAssertEqual(third, .verified)
        XCTAssertEqual(
            try healIndexBytes(root: root), bytesAfterFirst,
            "第二次/重复调用必须快速返回已有结论，绝不重复写索引")
        let records = try healReadIndexRecords(root: root)
        XCTAssertEqual(records.filter {
            $0.bundleKey == fixture.bundleKey
        }.count, 1)
        XCTAssertEqual(records[0].directoryRestoreVerified, true)
    }

    @MainActor
    func testStartupAuditHealsLegacyRecordInOrderedNewStep() async throws {
        let root = try healSandbox("heal-audit")
        defer { try? FileManager.default.removeItem(at: root) }
        let fixture = try makeLegacyHealFixture(root: root)
        let observer = HealStringCollector()
        let manager = makeHealManager(
            root: root,
            auditStepObserver: { step in observer.append(step) })
        XCTAssertNotNil(
            healAssertPending(
                manager.verificationState(forIPSWAt: fixture.ipswURL)))

        let report = await manager.auditAndHealOnStartup()
        XCTAssertEqual(
            report.order,
            [.restoreOrphans, .cleanup, .legacyVerification, .pending],
            "启动巡检必须严格有序地包含旧记录重新验证步骤：\(report)")
        XCTAssertEqual(observer.snapshot,
                       ["restoreOrphans", "cleanup", "legacyVerification",
                        "pending"])
        XCTAssertEqual(report.legacyVerifiedBundleKeys, [fixture.bundleKey],
                       "启动巡检必须真实自愈旧记录：\(report)")
        XCTAssertEqual(
            manager.verificationState(forIPSWAt: fixture.ipswURL), .verified)
        XCTAssertEqual(
            try healReadIndexRecords(root: root)[0].directoryRestoreVerified,
            true,
            "启动巡检自愈结果必须持久化")
        manager.refresh()
        XCTAssertEqual(
            manager.verificationState(forIPSWAt: fixture.ipswURL), .verified)
    }

    /// 源码约束：heal 不得触发解包 / 删除 / 写清单，重型 I/O 必须在 detached
    /// utility 任务，写回必须重新 loadIndex 并持 EX 锁。
    func testHealSourceContract() throws {
        let appRoot = URL(fileURLWithPath: #filePath)
            .deletingLastPathComponent()
            .deletingLastPathComponent()
            .deletingLastPathComponent()
        let source = try String(
            contentsOf: appRoot.appendingPathComponent(
                "Sources/DeviceCapturePrototype/PrewarmBundleManager.swift"),
            encoding: .utf8)
        let start = try XCTUnwrap(source.range(of: "func verifyLegacyRecordIfNeeded("))
        let end = try XCTUnwrap(
            source.range(
                of: "// MARK: R11.31.7（A3-5）后台别名核验",
                range: start.upperBound..<source.endIndex))
        let region = String(source[start.lowerBound..<end.lowerBound])
        XCTAssertTrue(
            region.contains("Task.detached(priority: .utility)"),
            "重型 I/O 必须在 detached utility 任务")
        XCTAssertTrue(
            region.contains("withStoreLock(mode: .exclusive)"),
            "写回必须持跨进程排他锁")
        XCTAssertTrue(region.contains("loadIndex()"),
                      "写回必须在锁内重新读取索引")
        for banned in ["dittoExtract", "runUnpack", "writeManifest",
                       "removeTree", "beginDelete"] {
            XCTAssertFalse(region.contains(banned),
                           "heal 禁止 \(banned)")
        }
        XCTAssertEqual(
            region.components(separatedBy: "writeIndex(").count - 1, 1,
            "写回只允许一次原子 writeIndex")
    }
}


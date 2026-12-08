import CryptoKit
import Foundation
import XCTest
@testable import DeviceCapturePrototype

// R11.31.8 Track 2（P1 + P2）：启动巡检主线程占用与 pending 首帧避让。
//
// P1：`auditAndHealOnStartup()` 的重型 I/O（verifyQuick / 结构校验 / manifest
// 读取）必须离开 MainActor。本文件用 31MB BuildManifest 的合成 bundle 放大
// 校验成本，并在审计期间每 5ms 采样 MainActor 心跳，断言最大间隔 < 100ms。
//
// P2：`auditPending` 的自动重试在启动时延迟执行（可注入），延迟期间不消耗
// `autoAttempts`、不改 journal；Restore 忙碌时只延期不耗额度。
//
// 全部使用隔离临时根目录，不接触生产缓存、不接触真机、不做真实 Restore。

// MARK: - 隔离根 / 心跳 / 计数器

private let perfIsolatedRoot: URL = {
    let url = FileManager.default.temporaryDirectory
        .appendingPathComponent(
            "mra-r11318-track2-p1-\(ProcessInfo.processInfo.processIdentifier)",
            isDirectory: true)
    try? FileManager.default.createDirectory(
        at: url, withIntermediateDirectories: true)
    return url
}()

private func perfSandbox(_ label: String) throws -> URL {
    let url = perfIsolatedRoot.appendingPathComponent(
        "\(label)-\(UUID().uuidString)", isDirectory: true)
    try FileManager.default.createDirectory(
        at: url, withIntermediateDirectories: true)
    return url
}

private final class PerfCounter: @unchecked Sendable {
    private let lock = NSLock()
    private var storage = 0
    func increment() {
        lock.lock(); storage += 1; lock.unlock()
    }
    var count: Int {
        lock.lock(); defer { lock.unlock() }; return storage
    }
}

/// 单调时钟 MainActor 心跳记录器。
private final class MainActorHeartbeatRecorder: @unchecked Sendable {
    private let lock = NSLock()
    private var lastNanoseconds: UInt64?
    private var maximumGapMilliseconds: Double = 0
    private var beatCount = 0

    func beat() {
        let now = DispatchTime.now().uptimeNanoseconds
        lock.lock()
        if let last = lastNanoseconds, now > last {
            let gap = Double(now - last) / 1_000_000
            if gap > maximumGapMilliseconds {
                maximumGapMilliseconds = gap
            }
        }
        lastNanoseconds = now
        beatCount += 1
        lock.unlock()
    }

    var snapshot: (maximumGapMilliseconds: Double, beatCount: Int) {
        lock.lock()
        defer { lock.unlock() }
        return (maximumGapMilliseconds, beatCount)
    }
}

// MARK: - 合成夹具

private func perfBundleKey(_ index: Int) -> String {
    "pm-" + String(format: "%064x", index + 1)
}

private func perfSha256Hex(_ data: Data) -> String {
    SHA256.hash(data: data).map { String(format: "%02x", $0) }.joined()
}

private func perfWriteIndex(
    root: URL,
    records: [PrewarmBundleRecord]
) throws {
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
}

/// 合成 `count` 个已登记、结构健康（verifyQuick 会完整读 BuildManifest 31MB）
/// 的 bundle。硬链接共享同一份 31MB BuildManifest，磁盘占用只有 31MB，但每次
/// verifyQuick 都要真实哈希 31MB——用最小的磁盘成本放大主线程阻塞。
@discardableResult
private func makePerfRegisteredBundles(
    root: URL,
    count: Int,
    buildManifestBytes: Int,
    writeIndex: Bool = true
) throws -> [String] {
    let fileManager = FileManager.default
    let buildManifest = Data(repeating: 0x41, count: buildManifestBytes)
    let buildManifestSHA256 = perfSha256Hex(buildManifest)
    let coreImage = Data(repeating: 0x42, count: 64 * 1024)

    let template = root.appendingPathComponent(
        ".perf-template", isDirectory: true)
    try fileManager.createDirectory(
        at: template.appendingPathComponent("Firmware", isDirectory: true),
        withIntermediateDirectories: true)
    try buildManifest.write(
        to: template.appendingPathComponent("BuildManifest.plist"))
    try coreImage.write(
        to: template.appendingPathComponent("Firmware/Core.dmg"))

    var records: [PrewarmBundleRecord] = []
    var keys: [String] = []
    for index in 0..<count {
        let key = perfBundleKey(index)
        let bundle = root.appendingPathComponent(key, isDirectory: true)
        try fileManager.createDirectory(
            at: bundle.appendingPathComponent("Firmware", isDirectory: true),
            withIntermediateDirectories: true)
        try fileManager.linkItem(
            at: template.appendingPathComponent("BuildManifest.plist"),
            to: bundle.appendingPathComponent("BuildManifest.plist"))
        try fileManager.linkItem(
            at: template.appendingPathComponent("Firmware/Core.dmg"),
            to: bundle.appendingPathComponent("Firmware/Core.dmg"))
        let entries: [PrewarmManifestEntry] = [
            PrewarmManifestEntry(
                relativePath: "BuildManifest.plist",
                kind: .file,
                size: Int64(buildManifestBytes),
                sha256: String(repeating: "0", count: 64)),
            PrewarmManifestEntry(
                relativePath: "Firmware",
                kind: .directory),
            PrewarmManifestEntry(
                relativePath: "Firmware/Core.dmg",
                kind: .file,
                size: Int64(coreImage.count),
                sha256: String(repeating: "0", count: 64)),
        ]
        // 刻意用空 coreImageBaseline：verifyQuick 只哈希 BuildManifest +
        // 目录清单，不受核心镜像 mtime 影响（契约允许）。
        let manifest = PrewarmManifest(
            schemaVersion: PrewarmIntegrityChecker.manifestSchemaVersion,
            bundleKey: key,
            sourceIPSWPath: root.appendingPathComponent(
                "UniversalMac_27.1_26B\(String(format: "%05d", index))_Restore.ipsw").path,
            sourceIPSPSize: 512,
            sourceIPSWSHA256: String(format: "%064x", 0x1000 + index),
            sourceIPSWSampleDigest: "sample-\(index)",
            unpackDuration: 0,
            diskBytes: 0,
            createdAt: Date(timeIntervalSince1970: 1_700_000_000 + Double(index)),
            buildManifestSHA256: buildManifestSHA256,
            coreImageBaseline: [],
            entries: entries)
        try PrewarmIntegrityChecker.writeManifest(manifest, to: bundle)
        records.append(
            PrewarmBundleRecord(
                bundleKey: key,
                ipswPath: manifest.sourceIPSWPath,
                ipswSize: manifest.sourceIPSPSize,
                ipswSHA256: manifest.sourceIPSWSHA256,
                createdAt: manifest.createdAt,
                unpackDuration: 0,
                diskBytes: 0,
                buildManifestSHA256: buildManifestSHA256,
                directoryRestoreVerified: true))
        keys.append(key)
    }
    try fileManager.removeItem(at: template)
    if writeIndex {
        try perfWriteIndex(root: root, records: records)
    }
    return keys
}

// MARK: - P2 夹具（fake IPSW + 真实解包闭包）

private func perfBuildManifestData() throws -> Data {
    let manifest: [String: Any] = [
        "BuildIdentities": [
            [
                "Info": [
                    "ProductVersion": "27.1",
                    "ProductBuildVersion": "26B131",
                ],
                "Manifest": [
                    "RestoreDeviceTree": [
                        "Info": ["Path": "Firmware/Core.dmg"],
                    ],
                ],
            ],
        ],
    ]
    return try PropertyListSerialization.data(
        fromPropertyList: manifest, format: .xml, options: 0)
}

private func perfWritePlist(_ object: Any, to url: URL) throws {
    try FileManager.default.createDirectory(
        at: url.deletingLastPathComponent(),
        withIntermediateDirectories: true)
    let data = try PropertyListSerialization.data(
        fromPropertyList: object, format: .xml, options: 0)
    try data.write(to: url)
}

/// 在解包目标写入目录恢复所需的客观结构（供 prewarm commit 自校验）。
private func perfInstallBundleContents(
    at destination: URL,
    buildManifest: Data
) throws {
    let fileManager = FileManager.default
    try fileManager.createDirectory(
        at: destination, withIntermediateDirectories: true)
    try buildManifest.write(
        to: destination.appendingPathComponent("BuildManifest.plist"))
    let core = destination.appendingPathComponent("Firmware/Core.dmg")
    try fileManager.createDirectory(
        at: core.deletingLastPathComponent(),
        withIntermediateDirectories: true)
    try Data(repeating: 0x42, count: 16 * 1024).write(to: core)
    try fileManager.createDirectory(
        at: destination.appendingPathComponent(
            "BootabilityBundle/Restore/Bootability/BootabilityBrain.framework",
            isDirectory: true),
        withIntermediateDirectories: true)
    try perfWritePlist(
        ["RestoreBehavior": "Erase"],
        to: destination.appendingPathComponent(
            "BootabilityBundle/Restore/Restore.plist"))
}

/// 生成真实的 zip 形态 IPSW（根含 BuildManifest.plist），供 pending 自动重试。
@discardableResult
private func perfMakeFakeIPSW(
    at ipswURL: URL,
    buildManifest: Data
) throws -> URL {
    let fileManager = FileManager.default
    let staging = perfIsolatedRoot.appendingPathComponent(
        "ipsw-staging-\(UUID().uuidString)", isDirectory: true)
    try fileManager.createDirectory(
        at: staging.appendingPathComponent("Firmware", isDirectory: true),
        withIntermediateDirectories: true)
    try buildManifest.write(
        to: staging.appendingPathComponent("BuildManifest.plist"))
    try Data(repeating: 0x42, count: 4096).write(
        to: staging.appendingPathComponent("Firmware/Core.dmg"))
    try fileManager.createDirectory(
        at: ipswURL.deletingLastPathComponent(),
        withIntermediateDirectories: true)
    try? fileManager.removeItem(at: ipswURL)
    let process = Process()
    process.executableURL = URL(fileURLWithPath: "/usr/bin/ditto")
    process.arguments = ["-c", "-k", staging.path, ipswURL.path]
    try process.run()
    process.waitUntilExit()
    guard process.terminationStatus == 0 else {
        throw NSError(
            domain: "R11_31_8_P2", code: Int(process.terminationStatus),
            userInfo: [NSLocalizedDescriptionKey: "ditto failed"])
    }
    try? fileManager.removeItem(at: staging)
    return ipswURL
}

@MainActor
private func perfWaitUntil(
    timeout: TimeInterval,
    _ condition: () -> Bool
) async -> Bool {
    let deadline = Date().addingTimeInterval(timeout)
    while Date() < deadline {
        if condition() { return true }
        try? await Task.sleep(nanoseconds: 20_000_000)
    }
    return condition()
}

// MARK: - 心跳测量 seam

/// 从 MainActor 调用 auditAndHealOnStartup，并在审计期间每 5ms 采样心跳。
/// 多轮取最优最大间隔，抵消系统调度抖动；修复前每轮都会被同步重活阻塞。
@MainActor
private func measureAuditMainActorGap(
    manager: PrewarmBundleManager,
    attempts: Int = 3
) async -> (
    bestMaximumGap: Double,
    lastBeatCount: Int,
    lastElapsedMilliseconds: Double,
    lastReport: PrewarmStartupAuditReport?
) {
    var bestMaximumGap = Double.infinity
    var lastBeatCount = 0
    var lastElapsedMilliseconds = 0.0
    var lastReport: PrewarmStartupAuditReport?
    for _ in 0..<attempts {
        let recorder = MainActorHeartbeatRecorder()
        let heartbeat = Task(priority: .high) { @MainActor in
            while !Task.isCancelled {
                recorder.beat()
                try? await Task.sleep(nanoseconds: 5_000_000)
            }
        }
        try? await Task.sleep(nanoseconds: 100_000_000)
        let startedAt = DispatchTime.now().uptimeNanoseconds
        let report = await manager.auditAndHealOnStartup()
        lastElapsedMilliseconds =
            Double(DispatchTime.now().uptimeNanoseconds - startedAt) / 1_000_000
        // 让心跳记录到审计结束后的第一个节拍，阻塞区间才会计入最大间隔。
        try? await Task.sleep(nanoseconds: 50_000_000)
        heartbeat.cancel()
        _ = await heartbeat.value
        lastReport = report
        lastBeatCount = recorder.snapshot.beatCount
        bestMaximumGap = min(
            bestMaximumGap, recorder.snapshot.maximumGapMilliseconds)
        if bestMaximumGap < 100 { break }
    }
    return (bestMaximumGap, lastBeatCount, lastElapsedMilliseconds, lastReport)
}

// MARK: - P1：启动巡检移出 MainActor

final class R11_31_8StartupPerformanceTests: XCTestCase {

    /// 31MB BuildManifest × 64 个已登记 bundle（硬链接共享 inode，磁盘 ~31MB）。
    /// 修复前 `auditCleanup` 在 MainActor 串行哈希全部清单，审计期间心跳完全
    /// 停摆（>500ms）；修复后最大心跳间隔必须 < 100ms，且审计仍完整完成。
    ///
    /// 采样最多重复 3 轮，取最优一轮的最大间隔：单轮可能被系统调度抖动污染，
    /// 但只要修复有效，三轮内必然出现 < 100ms 的真实测量；修复前每一轮都
    /// 会因同步阻塞而 > 1s。
    @MainActor
    func testStartupAuditYieldsMainActorDuringHeavyVerification() async throws {
        let root = try perfSandbox("p1-heartbeat")
        defer { try? FileManager.default.removeItem(at: root) }
        let keys = try makePerfRegisteredBundles(
            root: root,
            count: 64,
            buildManifestBytes: 31 * 1024 * 1024)

        var environment = PrewarmBundleEnvironment(rootURL: root)
        environment.availableBytes = { _ in 200 * 1024 * 1024 * 1024 }
        environment.operationBusy = { false }
        environment.volumeIsOnline = { _ in true }
        environment.pendingRetryDelaySeconds = 0
        let manager = PrewarmBundleManager(environment: environment)
        XCTAssertEqual(manager.entries.count, keys.count,
                       "合成 bundle 必须全部已登记")

        let measurement = await measureAuditMainActorGap(manager: manager)
        let bestMaximumGap = measurement.bestMaximumGap
        let lastBeatCount = measurement.lastBeatCount
        let lastElapsedMilliseconds = measurement.lastElapsedMilliseconds

        let report = try XCTUnwrap(measurement.lastReport)
        XCTAssertTrue(report.removedBundleKeys.isEmpty,
                      "健康合成 bundle 不得被删除：\(report)")
        XCTAssertEqual(
            report.order,
            [.restoreOrphans, .cleanup, .legacyVerification, .pending])
        for key in keys {
            XCTAssertTrue(
                FileManager.default.fileExists(
                    atPath: root.appendingPathComponent(key).path),
                "健康合成 bundle 必须保留：\(key)")
        }
        XCTAssertGreaterThanOrEqual(
            lastBeatCount, 5,
            "心跳任务必须至少插入 5 次（实际 \(lastBeatCount) 次）")
        XCTAssertLessThan(
            bestMaximumGap, 100,
            "启动巡检期间 MainActor 最大心跳间隔必须 < 100ms；"
                + "最优 \(bestMaximumGap)ms，"
                + "最后一轮审计耗时 \(lastElapsedMilliseconds)ms")
        XCTAssertGreaterThan(
            lastElapsedMilliseconds, 0,
            "审计必须真实执行完整校验")
    }

    /// 孤儿补登同样必须离开 MainActor：16 个未登记的健康结构 bundle，每个
    /// 31MB BuildManifest，审计期间的 verifyQuick + 结构校验若仍在 MainActor
    /// 会把心跳卡住数百毫秒。修复后最大心跳间隔 < 100ms。
    @MainActor
    func testOrphanAuditYieldsMainActorDuringHeavyVerification() async throws {
        let root = try perfSandbox("p1-orphans")
        defer { try? FileManager.default.removeItem(at: root) }
        let keys = try makePerfRegisteredBundles(
            root: root,
            count: 16,
            buildManifestBytes: 31 * 1024 * 1024,
            writeIndex: false)

        var environment = PrewarmBundleEnvironment(rootURL: root)
        environment.availableBytes = { _ in 200 * 1024 * 1024 * 1024 }
        environment.operationBusy = { false }
        environment.volumeIsOnline = { _ in true }
        environment.pendingRetryDelaySeconds = 0
        let manager = PrewarmBundleManager(environment: environment)
        XCTAssertTrue(manager.entries.isEmpty, "孤儿场景索引必须为空")

        let measurement = await measureAuditMainActorGap(manager: manager)
        let report = try XCTUnwrap(measurement.lastReport)
        XCTAssertEqual(
            Set(report.restoredOrphanBundleKeys), Set(keys),
            "健康孤儿必须全部补登：\(report)")
        XCTAssertTrue(report.removedBundleKeys.isEmpty, "\(report)")
        XCTAssertLessThan(
            measurement.bestMaximumGap, 100,
            "孤儿补登期间 MainActor 最大心跳间隔必须 < 100ms；"
                + "最优 \(measurement.bestMaximumGap)ms，"
                + "最后一轮审计耗时 \(measurement.lastElapsedMilliseconds)ms")
        manager.refresh()
        XCTAssertEqual(manager.entries.count, keys.count)
    }

    // MARK: P2：pending 启动自动恢复避让首帧

    @MainActor
    func testPendingRetryIsDeferredAndJournalUntouchedAtStartup() async throws {
        let root = try perfSandbox("p2-deferred")
        defer { try? FileManager.default.removeItem(at: root) }
        let buildManifest = try perfBuildManifestData()
        let ipsw = try perfMakeFakeIPSW(
            at: root.appendingPathComponent(
                "UniversalMac_27.1_26B131_Restore.ipsw"),
            buildManifest: buildManifest)
        let ipswSize = Int64(
            (try FileManager.default.attributesOfItem(atPath: ipsw.path)[.size]
                as? NSNumber)?.int64Value ?? 0)
        let journal = PrewarmPendingJournal(rootURL: root)
        let entry = PrewarmPendingEntry(
            path: ipsw.path,
            sourceSize: ipswSize,
            sampleDigest: IPSWSampleDigest.digest(of: ipsw) ?? "",
            generation: "g-deferred",
            state: "pending",
            autoAttempts: 0,
            userCancelled: false)
        try journal.upsert(entry)
        let journalBefore = try Data(contentsOf: journal.fileURL)

        let unpackCounter = PerfCounter()
        var environment = PrewarmBundleEnvironment(rootURL: root)
        environment.availableBytes = { _ in 200 * 1024 * 1024 * 1024 }
        environment.operationBusy = { false }
        environment.volumeIsOnline = { _ in true }
        environment.pendingRetryDelaySeconds = 0.2
        environment.runUnpack = { _, destination in
            unpackCounter.increment()
            try perfInstallBundleContents(
                at: destination, buildManifest: buildManifest)
        }
        let manager = PrewarmBundleManager(environment: environment)

        let report = await manager.auditAndHealOnStartup()
        XCTAssertEqual(
            unpackCounter.count, 0,
            "auditAndHealOnStartup 返回时不得立即开始解包（避让首帧）")
        XCTAssertTrue(report.pendingRetriedPaths.isEmpty)
        XCTAssertTrue(report.pendingCompletedPaths.isEmpty)
        XCTAssertTrue(report.pendingDeferredPaths.contains(entry.path),
                      "延迟重试必须登记为延期：\(report)")
        XCTAssertEqual(
            try Data(contentsOf: journal.fileURL), journalBefore,
            "延迟期间 journal 必须逐字节不变")
        let deferredEntry = try XCTUnwrap(
            PrewarmPendingJournal(rootURL: root).load().entries.first)
        XCTAssertEqual(deferredEntry.autoAttempts, 0,
                       "延迟期间绝不提前消耗 autoAttempts")
        XCTAssertEqual(deferredEntry.generation, "g-deferred")
        XCTAssertFalse(deferredEntry.userCancelled)

        let retried = await perfWaitUntil(timeout: 15) {
            unpackCounter.count > 0
                && PrewarmPendingJournal(rootURL: root).load().entries.isEmpty
        }
        XCTAssertTrue(
            retried,
            "延迟到期后必须真实重试并完成；unpack=\(unpackCounter.count) "
                + "entries=\(PrewarmPendingJournal(rootURL: root).load().entries)")
        XCTAssertEqual(unpackCounter.count, 1, "每项启动自动重试上限 1 次")
        XCTAssertTrue(
            PrewarmPendingJournal(rootURL: root).load().entries.isEmpty,
            "完成三条件（发布 + 索引 + 校验）后必须移除 pending 条目")
        manager.refresh()
        XCTAssertEqual(
            manager.verificationState(forIPSWAt: ipsw), .verified,
            "重试产出的缓存必须真实通过校验：\(manager.lastError ?? "nil")")
    }

    @MainActor
    func testPendingRetryDefersWithoutConsumingQuotaWhenRestoreBusy()
        async throws {
        let root = try perfSandbox("p2-busy")
        defer { try? FileManager.default.removeItem(at: root) }
        let buildManifest = try perfBuildManifestData()
        let ipsw = try perfMakeFakeIPSW(
            at: root.appendingPathComponent(
                "UniversalMac_27.1_26B131_Restore.ipsw"),
            buildManifest: buildManifest)
        let ipswSize = Int64(
            (try FileManager.default.attributesOfItem(atPath: ipsw.path)[.size]
                as? NSNumber)?.int64Value ?? 0)
        let journal = PrewarmPendingJournal(rootURL: root)
        let entry = PrewarmPendingEntry(
            path: ipsw.path,
            sourceSize: ipswSize,
            sampleDigest: IPSWSampleDigest.digest(of: ipsw) ?? "",
            generation: "g-busy",
            state: "pending",
            autoAttempts: 0,
            userCancelled: false)
        try journal.upsert(entry)
        let journalBefore = try Data(contentsOf: journal.fileURL)

        let unpackCounter = PerfCounter()
        var environment = PrewarmBundleEnvironment(rootURL: root)
        environment.availableBytes = { _ in 200 * 1024 * 1024 * 1024 }
        environment.operationBusy = { true }
        environment.volumeIsOnline = { _ in true }
        environment.pendingRetryDelaySeconds = 0.2
        environment.runUnpack = { _, destination in
            unpackCounter.increment()
            try perfInstallBundleContents(
                at: destination, buildManifest: buildManifest)
        }
        let manager = PrewarmBundleManager(environment: environment)

        let report = await manager.auditAndHealOnStartup()
        XCTAssertTrue(report.pendingDeferredPaths.contains(entry.path))
        // 等超过注入延迟，确认忙碌状态只延期、绝不后台偷偷重试或耗额度。
        try? await Task.sleep(nanoseconds: 400_000_000)
        XCTAssertEqual(unpackCounter.count, 0,
                       "活动 Restore 期间绝不能开始解包")
        XCTAssertEqual(try Data(contentsOf: journal.fileURL), journalBefore,
                       "忙碌只延期，journal 不得变化")
        let deferredEntry = try XCTUnwrap(
            PrewarmPendingJournal(rootURL: root).load().entries.first)
        XCTAssertEqual(deferredEntry.autoAttempts, 0,
                       "忙碌延期不得消耗自动重试额度")
    }

    /// 注入 0 秒延迟时保留既有「即时重试」语义：这是既有 R11.31.7 测试
    /// 只需加入 `environment.pendingRetryDelaySeconds = 0` 即可继续覆盖的路径。
    @MainActor
    func testZeroDelayRetainsInlineRetrySemantics() async throws {
        let root = try perfSandbox("p2-inline")
        defer { try? FileManager.default.removeItem(at: root) }
        let buildManifest = try perfBuildManifestData()
        let ipsw = try perfMakeFakeIPSW(
            at: root.appendingPathComponent(
                "UniversalMac_27.1_26B131_Restore.ipsw"),
            buildManifest: buildManifest)
        let ipswSize = Int64(
            (try FileManager.default.attributesOfItem(atPath: ipsw.path)[.size]
                as? NSNumber)?.int64Value ?? 0)
        let journal = PrewarmPendingJournal(rootURL: root)
        let entry = PrewarmPendingEntry(
            path: ipsw.path,
            sourceSize: ipswSize,
            sampleDigest: IPSWSampleDigest.digest(of: ipsw) ?? "",
            generation: "g-inline",
            state: "pending",
            autoAttempts: 0,
            userCancelled: false)
        try journal.upsert(entry)

        let unpackCounter = PerfCounter()
        var environment = PrewarmBundleEnvironment(rootURL: root)
        environment.availableBytes = { _ in 200 * 1024 * 1024 * 1024 }
        environment.operationBusy = { false }
        environment.volumeIsOnline = { _ in true }
        environment.pendingRetryDelaySeconds = 0
        environment.runUnpack = { _, destination in
            unpackCounter.increment()
            try perfInstallBundleContents(
                at: destination, buildManifest: buildManifest)
        }
        let manager = PrewarmBundleManager(environment: environment)
        let report = await manager.auditAndHealOnStartup()
        XCTAssertEqual(unpackCounter.count, 1)
        XCTAssertTrue(report.pendingCompletedPaths.contains(ipsw.path),
                      "\(report)")
        XCTAssertTrue(
            PrewarmPendingJournal(rootURL: root).load().entries.isEmpty)
        manager.refresh()
        XCTAssertEqual(
            manager.verificationState(forIPSWAt: ipsw), .verified)
    }

    func testPendingRetryDelayDefaultIsTwoSeconds() {
        let root = FileManager.default.temporaryDirectory
            .appendingPathComponent("mra-r11318-delay-default")
        let environment = PrewarmBundleEnvironment(rootURL: root)
        XCTAssertEqual(environment.pendingRetryDelaySeconds, 2.0,
                       "生产默认延迟必须为 2 秒（避让首帧），测试注入更小值")
    }
}

import AppKit
import Foundation
import XCTest
@testable import DeviceCapturePrototype

/// R11.32A4 Track 1（外置盘/预热后台化 + FirmwareScanCache 锁拆分 +
/// `previous restore failed with exit status 0x100` 精确降级与故障洪峰有界）。
///
/// 全部离线行为测试：临时目录模拟卷、注入卷身份/事件源，不挂载真实磁盘、
/// 不启动真实 mdfind / ditto / helper。
@MainActor
final class R11_32A4Track1StorageAndLogTests: XCTestCase {
    override func setUp() {
        super.setUp()
        RestoreLiveChineseTimeline.shared.reset()
    }

    override func tearDown() {
        RestoreLiveChineseTimeline.shared.reset()
        super.tearDown()
    }

    // MARK: - 1. 0x100 精确降级 / 复合行不误吞 / 下一行真实失败不受影响

    private static let infoSummary =
        "Recovery 启动常规提示：检测到上次恢复未完成（非本次故障）"

    func testExactPreviousRestoreIncompleteNoticeIsInfoOnlyForPrewarmSources() {
        let hexLine =
            "2026-11-06 14:54:37.888 previous restore failed with exit status 0x100"
        let decimalLine =
            "2026-11-06 14:54:37.888 previous restore failed with exit status 256"
        for source in [
            RestoreLiveLogSource.prewarmFramework,
            .prewarmStdout,
            .prewarmStderr,
        ] {
            for line in [hexLine, decimalLine] {
                let translated = RestoreLiveChineseTranslator.translate(
                    line: line, source: source, timestampText: "t")
                XCTAssertEqual(translated?.kind, .info, "\(source) \(line)")
                XCTAssertEqual(translated?.text, Self.infoSummary)
            }
        }
        // cfgutil / 任务模型上下文中的同一行语义不同：必须保持故障分类。
        for source in [RestoreLiveLogSource.cfgutil, .model] {
            let translated = RestoreLiveChineseTranslator.translate(
                line: hexLine, source: source, timestampText: "t")
            XCTAssertEqual(translated?.kind, .fault, "\(source)")
        }
    }

    func testCompoundPreviousRestoreFailuresKeepWholeRawLineAsFault() {
        let compoundLines = [
            "2026-11-06 14:54:37.888 previous restore failed with exit status 0x100 | tss error 0x2D",
            "2026-11-06 14:54:37.888 previous restore failed with exit status 0x100 ramrod firmware update failed",
            "2026-11-06 14:54:37.888 previous restore failed with exit status 0x101",
            "2026-11-06 14:54:37.888 previous restore failed with exit status 0x10",
            "2026-11-06 14:54:37.888 previous restore failed with exit status 0x1000",
            "2026-11-06 14:54:37.888 previous restore failed with exit status 0x100x",
            "2026-11-06 14:54:37.888 leftover previous restore failed with exit status 0x100",
        ]
        let attempt = UUID()
        let store = RestoreLiveChineseTimeline.shared
        for line in compoundLines {
            store.ingest(
                attemptID: attempt, source: .prewarmFramework, line: line)
        }
        let records = store.records(for: attempt)
        XCTAssertEqual(records.count, compoundLines.count)
        XCTAssertTrue(records.allSatisfy { $0.kind == .fault })
        XCTAssertEqual(
            records.compactMap(\.rawOriginalLine), compoundLines,
            "复合行必须保留完整英文原文进入故障分类（不剥离、不截断）")
        XCTAssertFalse(records.contains { $0.kind == .info })
    }

    /// 反例 `fx_fail_compact.log:11-13`：第 11 行历史提示降级为 info 后，
    /// 第 12 行真实失败 `CFError ... ramrod firmware update failed` 仍必须
    /// 保持 fault 且原始英文逐字不变。
    ///
    /// 第 13 行 `RamrodErrorDomain code:7 description:update_madea: ... returned 1`
    /// 按基线 `translate` 规则本就不可判定（不含 `failed`/`refused`/可判定 error），
    /// **不进入中文时间线**；合同要求的是「不改基线分类、不误吞」，因此这里断言
    /// 它既没有被误升级成 fault、也没有被吞进 .info/任何中文摘要或改写原文。
    func testFailureLinesAfterNoticeRemainFaultWithExactRawBytes() {
        let notice =
            "2026-11-06 14:54:37.888 previous restore failed with exit status 0x100"
        let cfError =
            "2026-11-06 14:56:59.282 CFError domain:AMRestoreErrorDomain code:-1 description:ramrod firmware update failed"
        let ramrod =
            "2026-11-06 14:56:59.283 RamrodErrorDomain code:7 description:update_madea: /usr/bin/update_mcdp29xx returned 1"
        let attempt = UUID()
        let store = RestoreLiveChineseTimeline.shared
        for line in [notice, cfError, ramrod] {
            store.ingest(
                attemptID: attempt, source: .prewarmFramework, line: line)
        }
        let records = store.records(for: attempt)
        XCTAssertEqual(
            records.count, 2,
            "基线仅把 notice 与第 12 行真实失败收进时间线；第 13 行按基线不分类")
        XCTAssertEqual(records[0].kind, .info)
        XCTAssertNil(records[0].rawOriginalLine)
        XCTAssertEqual(records[0].chineseText, Self.infoSummary)
        XCTAssertEqual(records[1].kind, .fault)
        XCTAssertEqual(records[1].rawOriginalLine, cfError)
        XCTAssertEqual(records.filter { $0.kind == .fault }.count, 1)
        // 第 13 行不得被误升级成 fault，也不得被 .info/中文摘要吞掉。
        XCTAssertFalse(
            records.contains { $0.rawOriginalLine == ramrod },
            "第 13 行按基线不分类，不得被改写原文或误升级为 fault")
        XCTAssertFalse(
            records.contains {
                $0.chineseText.contains("update_madea")
                    || $0.chineseText.contains("RamrodErrorDomain")
                    || $0.chineseText.contains("returned 1")
            },
            "第 13 行不得被吞进任何中文摘要")
        XCTAssertFalse(
            records.contains {
                $0.kind == .info
                    && ($0.rawOriginalLine != nil
                        || $0.chineseText != Self.infoSummary)
            },
            "info 只允许恰好一条固定中文摘要，绝不携带原文/其他文本")
    }

    // MARK: - 2. 4,000 条故障洪峰：内存严格有界 + 首里程碑 + 首尾故障窗口

    func testFaultFloodMemoryIsStrictlyBoundedAndKeepsHeadTailWindows() {
        let attempt = UUID()
        let store = RestoreLiveChineseTimeline.shared
        // 首条关键里程碑（sequence == 1）必须永久保留。
        store.ingest(
            attemptID: attempt, source: .prewarmFramework,
            line: "Requesting TSS response")
        let floodCount = 12_000
        for index in 0..<floodCount {
            store.ingest(
                attemptID: attempt, source: .prewarmFramework,
                line: "2026-11-06 14:54:02.000 update_mcdp29xx timed out #\(index)")
        }
        let records = store.records(for: attempt)
        XCTAssertLessThanOrEqual(
            records.count, 4_000,
            "连续故障行不得绕过容量上限无限增长，实际 \(records.count)")
        XCTAssertEqual(
            records.first?.chineseText, "正在请求 Apple TSS 签名",
            "首条关键里程碑必须保留")
        let faultTexts = records.compactMap(\.rawOriginalLine)
        XCTAssertTrue(
            faultTexts.contains { $0.hasSuffix("timed out #0") },
            "首部故障摘要窗口必须保留最早故障行")
        XCTAssertTrue(
            faultTexts.contains {
                $0.hasSuffix("timed out #\(self.headWindowLastIndex)")
            },
            "首部故障摘要窗口必须覆盖最早 256 条故障行")
        XCTAssertTrue(
            faultTexts.contains {
                $0.hasSuffix("timed out #\(floodCount - 1)")
            },
            "尾部故障摘要窗口必须保留最新故障行")
        XCTAssertFalse(
            faultTexts.contains { $0.hasSuffix("timed out #6000") },
            "中间故障行允许折叠丢弃，但内存必须严格有界")
        // 序列号保持单调递增，展示顺序不得因折叠而错乱。
        XCTAssertEqual(
            records.map(\.sequence), records.map(\.sequence).sorted())
        // 计数与顺序有界后，reset 必须完全释放。
        store.reset()
        XCTAssertTrue(store.records(for: attempt).isEmpty)
    }

    private var headWindowLastIndex: Int { 255 }

    // MARK: - 3. FirmwareScanCache：后台写盘期间主线程 previewItem 不阻塞

    func testBackgroundCacheWriteNeverBlocksMainThreadRead() async throws {
        let sandbox = try makeTemporaryDirectory("cache-lock")
        defer { try? FileManager.default.removeItem(at: sandbox) }
        let cache = IPSWIndexCache(directory: sandbox)
        let firstKey = makeCacheKey(seed: "first")
        let secondKey = makeCacheKey(seed: "second")
        let first = makeCacheEntry(key: firstKey, filePath: "/tmp/first.ipsw")
        let second = makeCacheEntry(key: secondKey, filePath: "/tmp/second.ipsw")
        XCTAssertTrue(cache.store(first))

        // 后台写盘注入 0.6s 慢速屏障：修复前主线程读会被同一把 NSLock 挡住。
        cache.persistenceBarrier = { Thread.sleep(forTimeInterval: 0.6) }
        let writeFinished = expectation(description: "background store finished")
        DispatchQueue.global(qos: .utility).async {
            XCTAssertTrue(cache.store(second))
            writeFinished.fulfill()
        }
        try? await Task.sleep(nanoseconds: 120_000_000)

        let readStart = Date()
        XCTAssertNotNil(cache.entry(for: secondKey))
        let readDuration = Date().timeIntervalSince(readStart)
        XCTAssertLessThan(
            readDuration, 0.45,
            "后台编码/原子写盘期间 previewItem 的缓存读不得阻塞（实测 \(readDuration)s）")
        let snapshotStart = Date()
        XCTAssertEqual(cache.entryCount, 2)
        XCTAssertEqual(cache.snapshot().count, 2)
        let snapshotDuration = Date().timeIntervalSince(snapshotStart)
        XCTAssertLessThan(snapshotDuration, 0.45, "snapshot 必须在锁外排序/返回")

        await fulfillment(of: [writeFinished], timeout: 5)
        let reloaded = IPSWIndexCache(directory: sandbox)
        XCTAssertEqual(reloaded.entryCount, 2, "慢写完成后磁盘必须已原子落盘")
        XCTAssertNotNil(reloaded.entry(for: secondKey))
    }

    func testOverlappingCacheWritesPersistLatestSnapshot() async {
        let sandbox = try? makeTemporaryDirectory("cache-overlap")
        guard let sandbox else { return XCTFail("sandbox") }
        defer { try? FileManager.default.removeItem(at: sandbox) }
        let cache = IPSWIndexCache(directory: sandbox)
        let firstKey = makeCacheKey(seed: "a")
        let secondKey = makeCacheKey(seed: "b")
        let thirdKey = makeCacheKey(seed: "c")
        XCTAssertTrue(cache.store(makeCacheEntry(
            key: firstKey, filePath: "/tmp/a.ipsw")))

        // 第一次进入写盘临界区的写者被拖慢；第二个写者携带更新快照。
        // 无论两者谁先拿到写盘门，单调代次都保证磁盘最终是「最新快照」。
        let second = makeCacheEntry(key: secondKey, filePath: "/tmp/b.ipsw")
        let third = makeCacheEntry(key: thirdKey, filePath: "/tmp/c.ipsw")
        let barrierCalls = LockedCounter()
        cache.persistenceBarrier = {
            if barrierCalls.incrementReturningPreviousValue() == 0 {
                Thread.sleep(forTimeInterval: 0.3)
            }
        }
        let finished = expectation(description: "both writes")
        finished.expectedFulfillmentCount = 2
        DispatchQueue.global().async {
            _ = cache.store(second)
            finished.fulfill()
        }
        DispatchQueue.global().async {
            _ = cache.store(third)
            finished.fulfill()
        }
        await fulfillment(of: [finished], timeout: 5)
        let reloaded = IPSWIndexCache(directory: sandbox)
        XCTAssertEqual(
            reloaded.entryCount, 3,
            "写盘顺序颠倒时旧快照不得覆盖新快照；磁盘必须是包含三条记录的最终快照")
        XCTAssertNotNil(reloaded.entry(for: thirdKey))
    }

    // MARK: - 4. 目录监听后台化：慢卷 / 同路径连续刷新 / 旧代次丢弃 / 无遗留 FD

    func testSlowVolumeScanKeepsMainThreadResponsiveAndDiscardsStaleGeneration()
        async throws
    {
        let sandbox = try makeTemporaryDirectory("watcher-slow")
        defer { try? FileManager.default.removeItem(at: sandbox) }
        let slowRoot = sandbox.appendingPathComponent(
            "SlowVolume", isDirectory: true)
        let fastRoot = sandbox.appendingPathComponent(
            "FastVolume", isDirectory: true)
        try FileManager.default.createDirectory(
            at: slowRoot, withIntermediateDirectories: true)
        try FileManager.default.createDirectory(
            at: fastRoot, withIntermediateDirectories: true)
        let slowPath = slowRoot.resolvingSymlinksInPath().path
        let gate = DispatchSemaphore(value: 0)
        let entered = LockedFlag()
        let watcher = FirmwareDirectoryWatcher(
            debounceInterval: 0.05,
            recursesSubdirectories: false,
            volumeIdentityProvider: { url in
                let path = url.resolvingSymlinksInPath().path
                if path == slowPath || path.hasPrefix(slowPath + "/") {
                    entered.set()
                    _ = gate.wait(timeout: .now() + 5)
                }
                return FirmwareWatchVolumeIdentity(
                    isRootFileSystem: true,
                    isRemovable: false,
                    isInternal: true,
                    isEjectable: false,
                    mountPoint: URL(fileURLWithPath: "/", isDirectory: true))
            })
        defer { watcher.stop() }

        let started = Date()
        watcher.updateInBackground(roots: [slowRoot])
        XCTAssertLessThan(
            Date().timeIntervalSince(started), 0.2,
            "后台监听重建入口绝不能在主线程等卷属性读取")
        XCTAssertEqual(watcher.watchedDirectories.count, 0)
        XCTAssertEqual(watcher.liveDescriptorCount, 0)

        // 慢卷身份读取仍在后台执行时，主线程必须能继续跑下一次刷新。
        try await waitUntil { entered.isSet }
        watcher.updateInBackground(roots: [fastRoot])
        var ticked = false
        Task { @MainActor in ticked = true }
        try await waitUntil { ticked }

        gate.signal()
        gate.signal()
        let fastPath = fastRoot.resolvingSymlinksInPath().path
        try await waitUntil {
            watcher.isSettled
                && watcher.watchedDirectories.map(\.path) == [fastPath]
        }
        XCTAssertEqual(
            watcher.watchedDirectories.map(\.path), [fastPath],
            "旧挂载代次的慢卷枚举结果必须被丢弃")
        XCTAssertEqual(watcher.liveDescriptorCount, 1)
        try await waitUntil {
            watcher.openedDescriptorCount == watcher.closedDescriptorCount + 1
        }
        watcher.stop()
        try await waitUntil {
            watcher.openedDescriptorCount == watcher.closedDescriptorCount
        }
        XCTAssertEqual(watcher.liveDescriptorCount, 0, "停止后不得遗留 O_EVTONLY FD")
    }

    func testRapidSamePathRefreshCreatesNoDuplicateWatcherOrLeakedDescriptor()
        async throws
    {
        let sandbox = try makeTemporaryDirectory("watcher-rapid")
        defer { try? FileManager.default.removeItem(at: sandbox) }
        let root = sandbox.appendingPathComponent(
            "FirmwareRoot", isDirectory: true)
        try FileManager.default.createDirectory(
            at: root, withIntermediateDirectories: true)
        let watcher = FirmwareDirectoryWatcher(
            debounceInterval: 0.01,
            recursesSubdirectories: false,
            volumeIdentityProvider: { _ in
                FirmwareWatchVolumeIdentity(
                    isRootFileSystem: true,
                    isRemovable: false,
                    isInternal: true,
                    isEjectable: false,
                    mountPoint: URL(fileURLWithPath: "/", isDirectory: true))
            })
        defer { watcher.stop() }

        // 同路径卸载重挂 / 连续刷新：旧代次监听必须丢弃，不产生重复监听。
        for _ in 0..<6 {
            watcher.updateInBackground(roots: [root])
        }
        let standardized = root.resolvingSymlinksInPath().path
        try await waitUntil {
            watcher.isSettled
                && watcher.watchedDirectories.map(\.path) == [standardized]
        }
        XCTAssertEqual(
            watcher.watchedDirectories.count, 1,
            "同路径连续刷新不得注册重复监听")
        XCTAssertEqual(watcher.liveDescriptorCount, 1)
        try await waitUntil {
            watcher.openedDescriptorCount == watcher.closedDescriptorCount + 1
        }
        watcher.stop()
        try await waitUntil {
            watcher.openedDescriptorCount == watcher.closedDescriptorCount
        }
        XCTAssertEqual(watcher.liveDescriptorCount, 0)
    }

    func testAsyncUpdateNeverOpensDescriptorForExternalVolume() async throws {
        let sandbox = try makeTemporaryDirectory("watcher-external")
        defer { try? FileManager.default.removeItem(at: sandbox) }
        let externalRoot = sandbox.appendingPathComponent(
            "ExternalDisk", isDirectory: true)
        try FileManager.default.createDirectory(
            at: externalRoot, withIntermediateDirectories: true)
        let marker = externalRoot.resolvingSymlinksInPath().path
        let watcher = FirmwareDirectoryWatcher(
            debounceInterval: 0.01,
            recursesSubdirectories: true,
            volumeIdentityProvider: { url in
                let path = url.resolvingSymlinksInPath().path
                if path == marker || path.hasPrefix(marker + "/") {
                    return FirmwareWatchVolumeIdentity(
                        isRootFileSystem: false,
                        isRemovable: true,
                        isInternal: false,
                        isEjectable: true,
                        mountPoint: URL(
                            fileURLWithPath: "/Volumes/ExternalDisk",
                            isDirectory: true))
                }
                return FirmwareWatchVolumeIdentity(
                    isRootFileSystem: true,
                    isRemovable: false,
                    isInternal: true,
                    isEjectable: false,
                    mountPoint: URL(fileURLWithPath: "/", isDirectory: true))
            })
        defer { watcher.stop() }

        watcher.updateInBackground(roots: [externalRoot])
        try await waitUntil { watcher.isSettled }
        XCTAssertTrue(watcher.watchedDirectories.isEmpty)
        XCTAssertEqual(watcher.liveDescriptorCount, 0)
        XCTAssertEqual(
            watcher.openedDescriptorCount, 0,
            "外置卷后台监听路径不得打开任何 O_EVTONLY 描述符")
    }

    /// 兼容入口保持同步语义（冻结单测依赖）：显式目录必须在返回时已可诊断。
    func testCompatibilitySyncUpdateStillRegistersAndClosesDescriptors() throws {
        let sandbox = try makeTemporaryDirectory("watcher-sync")
        defer { try? FileManager.default.removeItem(at: sandbox) }
        let watcher = FirmwareDirectoryWatcher(
            recursesSubdirectories: false,
            volumeIdentityProvider: { _ in
                FirmwareWatchVolumeIdentity(
                    isRootFileSystem: true,
                    isRemovable: false,
                    isInternal: true,
                    isEjectable: false,
                    mountPoint: URL(fileURLWithPath: "/", isDirectory: true))
            })
        watcher.update(roots: [sandbox])
        XCTAssertEqual(watcher.watchedDirectories.count, 1)
        XCTAssertEqual(watcher.liveDescriptorCount, 1)
        watcher.stop()
        XCTAssertEqual(watcher.liveDescriptorCount, 0)
    }

    // MARK: - 5. 挂盘通知主线程可应答（慢 /Volumes 枚举不得占用主线程）

    func testMountNotificationDoesNotBlockMainThreadOnSlowVolumeEnumeration()
        async throws
    {
        let sandbox = try makeTemporaryDirectory("monitor-mount")
        defer { try? FileManager.default.removeItem(at: sandbox) }
        let home = sandbox.appendingPathComponent("Home", isDirectory: true)
        let volume = sandbox.appendingPathComponent(
            "Volumes/FirmwareUSB", isDirectory: true)
        for directory in [home, volume] {
            try FileManager.default.createDirectory(
                at: directory, withIntermediateDirectories: true)
        }
        let center = NotificationCenter()
        let monitor = FirmwareRealtimeMonitor(
            debounceInterval: 0.05,
            home: home,
            workspaceCenter: center)
        let stub = Track1SpotlightStub()
        monitor.metadataObserverFactory = { stub }
        monitor.externalVolumeEligibilityProvider = { _ in false }
        monitor.spotlightIndexDisabledProvider = { _ in nil }
        let slow = LockedFlag()
        let entered = LockedFlag()
        let gate = DispatchSemaphore(value: 0)
        monitor.mountedVolumeRootsProvider = {
            if slow.isSet {
                entered.set()
                _ = gate.wait(timeout: .now() + 5)
            }
            return [volume]
        }
        defer { monitor.stop() }

        let mounted = expectation(description: "mount refresh")
        var reasons: [String] = []
        monitor.onRefreshNeeded = { [weak monitor] in
            let reason = monitor?.lastRefreshReason ?? ""
            reasons.append(reason)
            if reason == "mount" { mounted.fulfill() }
        }
        monitor.start(roots: [])
        // 让启动阶段的异步卷快照先落地。
        try? await Task.sleep(nanoseconds: 120_000_000)

        slow.set()
        let postStart = Date()
        center.post(
            name: NSWorkspace.didMountNotification,
            object: nil,
            userInfo: [NSWorkspace.volumeURLUserInfoKey: volume])
        XCTAssertLessThan(
            Date().timeIntervalSince(postStart), 0.3,
            "挂盘通知处理绝不能在主线程同步枚举 /Volumes")
        // 后台枚举被慢卷阻塞时，主线程仍能处理新的主线程任务。
        try await waitUntil { entered.isSet }
        var ticked = false
        Task { @MainActor in ticked = true }
        try await waitUntil { ticked }
        slow.set(false)
        gate.signal()
        gate.signal()
        gate.signal()
        await fulfillment(of: [mounted], timeout: 5)
        XCTAssertEqual(monitor.lastRefreshReason, "mount")
        XCTAssertEqual(reasons.filter { $0 == "mount" }.count, 1)
    }

    func testRapidMountThenUnmountCoalescesToLatestReason() async throws {
        let sandbox = try makeTemporaryDirectory("monitor-coalesce")
        defer { try? FileManager.default.removeItem(at: sandbox) }
        let home = sandbox.appendingPathComponent("Home", isDirectory: true)
        let volume = sandbox.appendingPathComponent(
            "Volumes/FirmwareUSB", isDirectory: true)
        for directory in [home, volume] {
            try FileManager.default.createDirectory(
                at: directory, withIntermediateDirectories: true)
        }
        let center = NotificationCenter()
        let monitor = FirmwareRealtimeMonitor(
            debounceInterval: 0.1,
            home: home,
            workspaceCenter: center)
        monitor.metadataObserverFactory = { Track1SpotlightStub() }
        monitor.externalVolumeEligibilityProvider = { _ in false }
        monitor.spotlightIndexDisabledProvider = { _ in nil }
        var mounted = [volume]
        monitor.mountedVolumeRootsProvider = { mounted }
        defer { monitor.stop() }

        var reasons: [String] = []
        let refreshed = expectation(description: "coalesced refresh")
        monitor.onRefreshNeeded = { [weak monitor] in
            let reason = monitor?.lastRefreshReason ?? ""
            reasons.append(reason)
            if reason == "unmount" { refreshed.fulfill() }
        }
        monitor.start(roots: [])
        center.post(
            name: NSWorkspace.didMountNotification,
            object: nil,
            userInfo: [NSWorkspace.volumeURLUserInfoKey: volume])
        mounted = []
        center.post(
            name: NSWorkspace.didUnmountNotification,
            object: nil,
            userInfo: [NSWorkspace.volumeURLUserInfoKey: volume])
        await fulfillment(of: [refreshed], timeout: 5)
        XCTAssertEqual(monitor.lastRefreshReason, "unmount",
                       "同一防抖窗口内的连续挂盘/卸盘必须折叠为最新原因")
        XCTAssertEqual(reasons.filter { $0 == "unmount" }.count, 1)
        XCTAssertFalse(reasons.contains("mount"))
    }

    // MARK: - 6. PrewarmBundleManager：同步/异步外置索引发现等价

    func testSyncAndAsyncExternalDiscoveryAreEquivalentIncludingIndexRecovery()
        async throws
    {
        let sandbox = try makeTemporaryDirectory("prewarm-equivalence")
        defer { try? FileManager.default.removeItem(at: sandbox) }
        let internalRoot = sandbox.appendingPathComponent(
            "Internal", isDirectory: true)
        let externalRoot = sandbox.appendingPathComponent(
            "ExtRoot", isDirectory: true)
        let portableRoot = sandbox.appendingPathComponent(
            "OtherRoot", isDirectory: true)
        for directory in [internalRoot, externalRoot, portableRoot] {
            try FileManager.default.createDirectory(
                at: directory, withIntermediateDirectories: true)
        }
        let directKey = makeValidBundleKey(seed: "d")
        let portableKey = makeValidBundleKey(seed: "9")
        try makeValidExternalBundle(
            at: externalRoot.appendingPathComponent(
                directKey, isDirectory: true),
            bundleKey: directKey)
        try makeValidExternalBundle(
            at: portableRoot.appendingPathComponent(
                portableKey, isDirectory: true),
            bundleKey: portableKey)

        let volumeUUID = "UUID-R1132A4"
        let descriptor = PrewarmManagedRootDescriptor(
            volumeUUID: volumeUUID,
            relativePath: "ExtRoot",
            displayName: "测试外置预热盘")
        let rootObject = makeExternalRoot(
            url: externalRoot,
            mountPoint: sandbox,
            volumeUUID: volumeUUID)
        // 外置索引引用「另一相对目录」下的同一卷 bundle：只有实现携带
        // 「卷 UUID + 相对路径」恢复逻辑时才能发现（同步版旧行为）。
        let portableRecord = PrewarmBundleRecord(
            bundleKey: portableKey,
            ipswPath: "/Volumes/FirmwareUSB/UniversalMac_27.1_26B131_Restore.ipsw",
            ipswSize: 1024,
            ipswSHA256: String(repeating: "a", count: 64),
            createdAt: Date(timeIntervalSince1970: 1_700_000_000),
            unpackDuration: 0,
            diskBytes: 0,
            buildManifestSHA256: String(repeating: "b", count: 64),
            storageLocationKind: .externalVolume,
            managedRoot: PrewarmManagedRootDescriptor(
                volumeUUID: volumeUUID,
                relativePath: "OtherRoot",
                displayName: "测试外置预热盘"))
        try writeExternalIndexFile(
            root: externalRoot,
            volumeUUID: volumeUUID,
            managedRootRelativePath: "ExtRoot",
            records: [portableRecord])

        var environment = PrewarmBundleEnvironment(rootURL: internalRoot)
        environment.availableBytes = { _ in 200 * 1024 * 1024 * 1024 }
        environment.operationBusy = { false }
        environment.volumeIsOnline = { _ in true }
        environment.externalRootStateProvider = {
            .active(root: rootObject, descriptor: descriptor)
        }

        let syncManager = PrewarmBundleManager(environment: environment)
        syncManager.refresh()
        let asyncManager = PrewarmBundleManager(
            environment: environment, deferInitialRefresh: true)
        await asyncManager.refreshAsync()

        let syncKeys = Set(syncManager.entries.map(\.bundleKey))
        let asyncKeys = Set(asyncManager.entries.map(\.bundleKey))
        XCTAssertEqual(
            syncKeys, Set([directKey, portableKey]),
            "同步发现必须包含目录直扫与外置索引可携带恢复的 bundle")
        XCTAssertEqual(
            asyncKeys, syncKeys,
            "异步发现必须与同步发现完全等价（含外置索引恢复），实际 \(asyncKeys)")
        XCTAssertEqual(
            asyncManager.entries, syncManager.entries,
            "同步/异步外置发现结果（含顺序与占用统计）必须逐字段等价")
    }

    func testDeferredInitialRefreshNeverScansSynchronously() async throws {
        let sandbox = try makeTemporaryDirectory("prewarm-deferred")
        defer { try? FileManager.default.removeItem(at: sandbox) }
        let internalRoot = sandbox.appendingPathComponent(
            "Internal", isDirectory: true)
        try FileManager.default.createDirectory(
            at: internalRoot, withIntermediateDirectories: true)
        let providerCalls = LockedCounter()
        let providerOnMain = LockedFlag()
        var environment = PrewarmBundleEnvironment(rootURL: internalRoot)
        environment.availableBytes = { _ in 200 * 1024 * 1024 * 1024 }
        environment.operationBusy = { false }
        environment.volumeIsOnline = { _ in true }
        environment.externalRootStateProvider = {
            providerCalls.increment()
            if Thread.isMainThread { providerOnMain.set() }
            return .notConfigured
        }
        let manager = PrewarmBundleManager(
            environment: environment, deferInitialRefresh: true)
        // 初始化只组装内存快照：同步阶段零索引读取 / 零外置根发现。
        XCTAssertTrue(manager.entries.isEmpty)
        XCTAssertEqual(providerCalls.value, 0, "初始化不得同步扫盘")
        await manager.refreshAsync()
        XCTAssertGreaterThan(providerCalls.value, 0)
        XCTAssertFalse(providerOnMain.isSet, "refreshAsync 的卷发现必须在后台")
    }

    func testEnqueuePrewarmDoesNotRefreshSynchronously() async throws {
        let sandbox = try makeTemporaryDirectory("prewarm-enqueue")
        defer { try? FileManager.default.removeItem(at: sandbox) }
        let internalRoot = sandbox.appendingPathComponent(
            "Internal", isDirectory: true)
        try FileManager.default.createDirectory(
            at: internalRoot, withIntermediateDirectories: true)
        let ipsw = sandbox.appendingPathComponent(
            "UniversalMac_27.1_26B131_Restore.ipsw")
        try Data(repeating: 0x11, count: 2048).write(to: ipsw)
        let providerCalls = LockedCounter()
        let providerOnMain = LockedFlag()
        var environment = PrewarmBundleEnvironment(rootURL: internalRoot)
        environment.availableBytes = { _ in 200 * 1024 * 1024 * 1024 }
        environment.operationBusy = { true }
        environment.volumeIsOnline = { _ in true }
        environment.runUnpack = { _, _ in
            throw PrewarmBundleError.unpackFailed("测试不需要真正解包")
        }
        environment.externalRootStateProvider = {
            providerCalls.increment()
            if Thread.isMainThread { providerOnMain.set() }
            return .notConfigured
        }
        let manager = PrewarmBundleManager(
            environment: environment, deferInitialRefresh: true)
        let decision = manager.enqueuePrewarm(ipswURL: ipsw)
        // 入队同步阶段绝不能触发 refresh()（provider 调用只能来自后台刷新）。
        XCTAssertEqual(providerCalls.value, 0, "入队路径禁止同步 refresh()")
        XCTAssertEqual(decision, .queued)
        // 索引 stat 签名变化会投递一次后台刷新；它必须在非主线程执行。
        try await waitUntil(timeout: 5) { providerCalls.value > 0 }
        XCTAssertFalse(providerOnMain.isSet, "后台刷新不得在主线程序列化执行")
    }

    // MARK: - Helpers：临时目录 / 轮询

    private func makeTemporaryDirectory(_ label: String) throws -> URL {
        let url = FileManager.default.temporaryDirectory
            .appendingPathComponent(
                "R1132A4-\(label)-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(
            at: url, withIntermediateDirectories: true)
        return url
    }

    private func waitUntil(
        timeout: TimeInterval = 5,
        file: StaticString = #filePath,
        line: UInt = #line,
        _ condition: @MainActor () -> Bool
    ) async throws {
        let deadline = Date().addingTimeInterval(timeout)
        while Date() < deadline {
            if condition() { return }
            try await Task.sleep(nanoseconds: 10_000_000)
        }
        XCTFail("Timed out waiting for condition", file: file, line: line)
    }

    // MARK: - Helpers：缓存夹具

    private func makeCacheKey(seed: String) -> IPSWIndexCacheKey {
        IPSWIndexCacheKey(
            volumeUUID: "vol-\(seed)",
            volumeName: "Volume-\(seed)",
            totalCapacity: 500_000_000_000,
            relativePath: "Firmware/\(seed).ipsw",
            fileSize: 4_096,
            mtimeNs: 123_456)
    }

    private func makeCacheEntry(
        key: IPSWIndexCacheKey,
        filePath: String
    ) -> IPSWIndexCacheEntry {
        IPSWIndexCacheEntry(
            key: key,
            filePath: filePath,
            metadata: IPSWMetadata(
                productTypes: ["Mac14,2"],
                identities: [
                    IPSWBuildIdentity(
                        deviceClass: "j413ap",
                        boardID: 0x24,
                        chipID: 0x8132)
                ],
                productVersion: "27.1",
                productBuild: "26B131"),
            buildManifestSHA256: String(repeating: "c", count: 64))
    }

    // MARK: - Helpers：外置预热夹具

    private func makeValidBundleKey(seed: Character) -> String {
        "pm-" + String(repeating: String(seed), count: 64)
    }

    private func makeExternalRoot(
        url: URL,
        mountPoint: URL,
        volumeUUID: String
    ) -> ExternalPrewarmRoot {
        ExternalPrewarmRoot(
            url: url,
            filesystem: .apfs,
            mountPoint: mountPoint.path,
            marker: ExternalPrewarmMarker(
                createdAt: Date(timeIntervalSince1970: 1),
                filesystem: .apfs),
            markerPath: url.appendingPathComponent(
                ".mra-external-prewarm.json").path)
    }

    /// 构造一个通过 `PrewarmIntegrityChecker.verifyQuick` 的最小外部 bundle。
    private func makeValidExternalBundle(
        at bundleURL: URL,
        bundleKey: String
    ) throws {
        let fm = FileManager.default
        try fm.createDirectory(at: bundleURL, withIntermediateDirectories: true)
        let buildManifest = try buildManifestData()
        try buildManifest.write(
            to: bundleURL.appendingPathComponent("BuildManifest.plist"))
        let coreImage = bundleURL.appendingPathComponent(
            "Firmware/Core.dmg")
        try fm.createDirectory(
            at: coreImage.deletingLastPathComponent(),
            withIntermediateDirectories: true)
        try Data(repeating: 0x41, count: 8_192).write(to: coreImage)
        let brain = bundleURL.appendingPathComponent(
            "BootabilityBundle/Restore/Bootability/BootabilityBrain.framework",
            isDirectory: true)
        try fm.createDirectory(at: brain, withIntermediateDirectories: true)
        let scan = try PrewarmIntegrityChecker.scanBundle(at: bundleURL)
        let manifest = PrewarmManifest(
            schemaVersion: PrewarmIntegrityChecker.manifestSchemaVersion,
            bundleKey: bundleKey,
            sourceIPSWPath:
                "/Volumes/FirmwareUSB/UniversalMac_27.1_26B131_Restore.ipsw",
            sourceIPSPSize: 1_024,
            sourceIPSWSHA256: String(repeating: "a", count: 64),
            sourceIPSWSampleDigest: "sample-digest",
            unpackDuration: 0,
            diskBytes: 0,
            createdAt: Date(timeIntervalSince1970: 1_700_000_000),
            buildManifestSHA256: scan.buildManifestSHA256,
            coreImageBaseline: scan.coreImageBaseline,
            entries: scan.entries)
        try PrewarmIntegrityChecker.writeManifest(manifest, to: bundleURL)
    }

    private func buildManifestData() throws -> Data {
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

    private func writeExternalIndexFile(
        root: URL,
        volumeUUID: String,
        managedRootRelativePath: String,
        records: [PrewarmBundleRecord]
    ) throws {
        let encodedRecords = try JSONEncoder().encode(records)
        let recordsObject = try JSONSerialization.jsonObject(
            with: encodedRecords)
        let object: [String: Any] = [
            "schemaVersion": 1,
            "volumeUUID": volumeUUID,
            "managedRootRelativePath": managedRootRelativePath,
            "records": recordsObject,
        ]
        let data = try JSONSerialization.data(
            withJSONObject: object, options: [.sortedKeys])
        try data.write(
            to: root.appendingPathComponent("index.json"), options: .atomic)
    }
}

// MARK: - 测试替身 / 小工具

@MainActor
private final class Track1SpotlightStub: FirmwareRealtimeMetadataObserving {
    var onChange: (() -> Void)?
    private(set) var startedScopes: [[URL]] = []
    private(set) var updatedScopes: [[URL]] = []

    func start(scopes: [URL]) {
        startedScopes.append(scopes)
    }

    func updateScopes(_ scopes: [URL]) {
        updatedScopes.append(scopes)
    }

    func stop() {}
}

private final class LockedFlag: @unchecked Sendable {
    private let lock = NSLock()
    private var value = false

    var isSet: Bool {
        lock.lock(); defer { lock.unlock() }
        return value
    }

    func set(_ newValue: Bool = true) {
        lock.lock()
        value = newValue
        lock.unlock()
    }
}

private final class LockedCounter: @unchecked Sendable {
    private let lock = NSLock()
    private var count = 0

    var value: Int {
        lock.lock(); defer { lock.unlock() }
        return count
    }

    func increment() {
        lock.lock()
        count += 1
        lock.unlock()
    }

    /// 返回自增前的值（首调用为 0）。
    func incrementReturningPreviousValue() -> Int {
        lock.lock(); defer { lock.unlock() }
        let previous = count
        count += 1
        return previous
    }
}

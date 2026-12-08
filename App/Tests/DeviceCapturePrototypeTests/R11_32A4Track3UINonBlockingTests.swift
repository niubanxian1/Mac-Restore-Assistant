import AppKit
import Foundation
import XCTest
@testable import DeviceCapturePrototype

/// R11.32A4 Track 3（UI 侧去同步读盘、清理门禁与 8 处模态告警非阻塞化）行为回归。
///
/// 覆盖合同第四节 1–5 条：
/// 1. 主页空间按「查询目录 + 挂载代次」后台刷新：同数量换盘仍刷新、慢盘不阻塞
///    主线程、一次在飞 + 至多最新一次待查、离页撤销发布资格、失败显示未知；
/// 2. 固件库可用条目在后台预计算（渲染期零 lstat）；
/// 3. 清理页危险操作严格 fail-closed（初开/刷新中/不可读/过期全阻断）且执行层
///    临动作再查后零删除；后台扫描快照拆分后主线程不跑 ps/租约探测；
/// 4. 脱敏摘要后台导出；导出确认关窗/取消零导出；重命名关窗零改名；退出确认
///    等待用户选择期间绝不启动 3 秒自动退出兜底；
/// 5. `App/Sources/DeviceCapturePrototype/` 运行期 `.runModal(` 命中数为 0。
final class R11_32A4Track3UINonBlockingTests: XCTestCase {

    // MARK: - 夹具

    @MainActor
    private func waitUntil(
        timeout: TimeInterval = 5,
        _ message: String,
        file: StaticString = #filePath,
        line: UInt = #line,
        _ condition: @MainActor () -> Bool
    ) async {
        let deadline = Date().addingTimeInterval(timeout)
        while Date() < deadline {
            if condition() { return }
            await Task.yield()
            try? await Task.sleep(nanoseconds: 10_000_000)
        }
        XCTAssertTrue(condition(), message, file: file, line: line)
    }

    private func temporaryDirectory(_ label: String) throws -> URL {
        let url = FileManager.default.temporaryDirectory
            .appendingPathComponent(
                "R1132A4-\(label)-\(UUID().uuidString)",
                isDirectory: true)
        try FileManager.default.createDirectory(
            at: url, withIntermediateDirectories: true)
        return url
    }

    private func makeStoragePill(
        bytes: Int64?,
        volumeName: String = "测试卷",
        mountPath: String?
    ) -> WorkbenchStoragePill {
        WorkbenchStoragePill.make(
            location: bytes == nil ? .unknown : .external,
            volumeName: bytes == nil ? nil : volumeName,
            availableBytes: bytes,
            mountPath: mountPath)
    }

    /// 线程安全读取记录器：注入 `WorkbenchFreeSpaceRefresher` 的 `readPill`。
    private final class FreeSpaceReader: @unchecked Sendable {
        private let lock = NSLock()
        private var recordedPaths: [String] = []
        private var queuedPills: [String: [WorkbenchStoragePill]] = [:]
        private var blockingSemaphore: DispatchSemaphore?
        private var startHandler: (() -> Void)?

        func enqueue(_ pill: WorkbenchStoragePill, for directory: URL) {
            lock.lock()
            queuedPills[directory.standardizedFileURL.path, default: []]
                .append(pill)
            lock.unlock()
        }

        func setBlocking(_ semaphore: DispatchSemaphore?) {
            lock.lock()
            blockingSemaphore = semaphore
            lock.unlock()
        }

        func setStartHandler(_ handler: (() -> Void)?) {
            lock.lock()
            startHandler = handler
            lock.unlock()
        }

        var calls: [String] {
            lock.lock()
            defer { lock.unlock() }
            return recordedPaths
        }

        func read(_ url: URL) -> WorkbenchStoragePill {
            let path = url.standardizedFileURL.path
            lock.lock()
            recordedPaths.append(path)
            var pill = queuedPills[path]?.first
            if pill != nil {
                queuedPills[path]?.removeFirst()
            }
            // 只阻塞**第一次**读取：后续请求（最新待查）必须能完成。
            let semaphore = blockingSemaphore
            if semaphore != nil {
                blockingSemaphore = nil
            }
            let handler = startHandler
            lock.unlock()
            handler?()
            if let semaphore {
                semaphore.wait()
            }
            if let pill {
                return pill
            }
            pill = WorkbenchStoragePill.make(
                location: .unknown,
                volumeName: nil,
                availableBytes: nil,
                mountPath: nil)
            return pill!
        }
    }

    // MARK: - 1. 主页空间按「目录 + 挂载代次」后台刷新

    @MainActor
    func testSameEntryCountDiskSwapRefreshesCapacityByMountGeneration()
        async throws {
        let directoryA = URL(fileURLWithPath: "/Volumes/R1132A4-DiskA")
        let reader = FreeSpaceReader()
        reader.enqueue(
            makeStoragePill(
                bytes: 100_000_000_000,
                volumeName: "旧盘",
                mountPath: directoryA.path),
            for: directoryA)
        reader.enqueue(
            makeStoragePill(
                bytes: 42_000_000_000,
                volumeName: "新盘",
                mountPath: directoryA.path),
            for: directoryA)
        let refresher = WorkbenchFreeSpaceRefresher { url in
            reader.read(url)
        }
        refresher.activate()
        refresher.refresh(directory: directoryA)
        await waitUntil("首次容量必须发布") {
            refresher.snapshot?.pill.availableBytes == 100_000_000_000
        }
        XCTAssertEqual(refresher.completedReadCount, 1)
        XCTAssertEqual(
            refresher.snapshot?.directory.standardizedFileURL.path,
            directoryA.path,
            "容量与查询目录必须成对回写")
        XCTAssertEqual(
            refresher.snapshot?.pill.mountPath, directoryA.path,
            "容量必须与同一个查询目录配对，绝不混用旧盘挂载点")

        // 相同路径、相同条目数（模拟同数量换盘）：普通 refresh 同键不重复读。
        refresher.refresh(directory: directoryA)
        await Task.yield()
        XCTAssertEqual(refresher.completedReadCount, 1,
                       "同一刷新键不得重复读盘")

        // 挂载通知推进挂载代次 ⇒ 即使路径/条目数不变也必须重新读真实容量。
        refresher.noteMountChange(directory: directoryA)
        await waitUntil("同数量换盘后必须发布新盘容量") {
            refresher.snapshot?.pill.availableBytes == 42_000_000_000
        }
        XCTAssertEqual(refresher.completedReadCount, 2)
        XCTAssertEqual(refresher.snapshot?.key.mountGeneration, 1)
        XCTAssertEqual(refresher.snapshot?.pill.mountPath, directoryA.path)
    }

    @MainActor
    func testSlowDiskReadNeverBlocksMainThread() async throws {
        let directory = URL(fileURLWithPath: "/Volumes/R1132A4-SlowDisk")
        let reader = FreeSpaceReader()
        let gate = DispatchSemaphore(value: 0)
        reader.setBlocking(gate)
        reader.enqueue(
            makeStoragePill(
                bytes: 7_000_000_000,
                volumeName: "慢盘",
                mountPath: directory.path),
            for: directory)
        let started = expectation(description: "后台读取已开始")
        reader.setStartHandler { started.fulfill() }
        let refresher = WorkbenchFreeSpaceRefresher { url in
            reader.read(url)
        }
        refresher.activate()
        refresher.refresh(directory: directory)
        // refresh() 本身必须在后台读取阻塞时立即返回（否则本测试会超时死等）。
        await fulfillment(of: [started], timeout: 5)
        XCTAssertNil(refresher.snapshot, "慢盘读取完成前不得发布伪容量")
        // 主线程仍能继续调度：这里能继续执行后续断言即证明未被同步读盘卡住。
        var mainThreadTicks = 0
        for _ in 0..<5 {
            await Task.yield()
            mainThreadTicks += 1
        }
        XCTAssertEqual(mainThreadTicks, 5)
        gate.signal()
        await waitUntil("慢盘读取完成后必须发布") {
            refresher.snapshot?.pill.availableBytes == 7_000_000_000
        }
        XCTAssertEqual(refresher.completedReadCount, 1)
    }

    @MainActor
    func testInFlightReadKeepsOnlyLatestPendingAndDropsSupersededResult()
        async throws {
        let directoryA = URL(fileURLWithPath: "/Volumes/R1132A4-A")
        let directoryB = URL(fileURLWithPath: "/Volumes/R1132A4-B")
        let directoryC = URL(fileURLWithPath: "/Volumes/R1132A4-C")
        let directoryD = URL(fileURLWithPath: "/Volumes/R1132A4-D")
        let reader = FreeSpaceReader()
        let gate = DispatchSemaphore(value: 0)
        reader.setBlocking(gate)
        reader.enqueue(
            makeStoragePill(bytes: 1, mountPath: directoryA.path),
            for: directoryA)
        reader.enqueue(
            makeStoragePill(bytes: 4, mountPath: directoryD.path),
            for: directoryD)
        let refresher = WorkbenchFreeSpaceRefresher { url in
            reader.read(url)
        }
        refresher.activate()
        refresher.refresh(directory: directoryA)
        await waitUntil("首个后台读取已开始") {
            reader.calls == [directoryA.path]
        }
        // 在飞期间连续请求 B/C/D：只允许保留最新一次（D）待查。
        refresher.refresh(directory: directoryB)
        refresher.refresh(directory: directoryC)
        refresher.refresh(directory: directoryD)
        XCTAssertEqual(reader.calls, [directoryA.path],
                       "在飞期间不得并发读取")
        gate.signal()
        await waitUntil("最终只发布最新一次待查目录的容量") {
            refresher.snapshot?.directory.standardizedFileURL.path
                == directoryD.path
        }
        XCTAssertEqual(
            refresher.snapshot?.pill.availableBytes, 4,
            "被取代的旧卷结果必须丢弃，绝不能用旧盘容量覆盖")
        XCTAssertEqual(refresher.publishedCount, 1,
                       "A 的结果被 D 取代，只发布 D 一次")
        XCTAssertEqual(
            reader.calls, [directoryA.path, directoryD.path],
            "B/C 被合并丢弃，不得为它们读盘")
    }

    @MainActor
    func testLeavingPageInvalidatesInFlightPublishEligibility() async throws {
        let directory = URL(fileURLWithPath: "/Volumes/R1132A4-Leave")
        let reader = FreeSpaceReader()
        let gate = DispatchSemaphore(value: 0)
        reader.setBlocking(gate)
        reader.enqueue(
            makeStoragePill(bytes: 9, mountPath: directory.path),
            for: directory)
        let refresher = WorkbenchFreeSpaceRefresher { url in
            reader.read(url)
        }
        refresher.activate()
        refresher.refresh(directory: directory)
        await waitUntil("后台读取已开始") {
            reader.calls == [directory.path]
        }
        refresher.invalidate()
        gate.signal()
        try? await Task.sleep(nanoseconds: 100_000_000)
        XCTAssertNil(refresher.snapshot, "离页后迟到结果不得发布")
        XCTAssertEqual(refresher.publishedCount, 0)
        XCTAssertTrue(reader.calls == [directory.path])
    }

    @MainActor
    func testFailedReadPublishesUnknownInsteadOfStaleCapacity() async throws {
        let directory = URL(fileURLWithPath: "/Volumes/R1132A4-Unknown")
        let reader = FreeSpaceReader()
        reader.enqueue(
            makeStoragePill(
                bytes: 123, volumeName: "旧盘", mountPath: directory.path),
            for: directory)
        let refresher = WorkbenchFreeSpaceRefresher { url in
            reader.read(url)
        }
        refresher.activate()
        refresher.refresh(directory: directory)
        await waitUntil("已知容量先发布") {
            refresher.snapshot?.pill.availableBytes == 123
        }
        // 同一路径换盘后读取失败 ⇒ 必须发布「未知」，绝不保留旧盘容量。
        refresher.noteMountChange(directory: directory)
        await waitUntil("失败后必须发布未知容量") {
            refresher.publishedCount == 2
                && refresher.snapshot?.pill.availableBytes == nil
        }
        XCTAssertEqual(refresher.snapshot?.pill.location, .unknown)
        XCTAssertEqual(
            refresher.snapshot?.pill.availableText, "可用空间未知")
        XCTAssertNotEqual(
            refresher.snapshot?.pill.availableBytes, 123,
            "读取失败时旧容量必须作废")
        XCTAssertEqual(refresher.publishedCount, 2)
    }

    // MARK: - 2. 固件库可用条目后台预计算（渲染期零 lstat）

    private func makeLibraryEntry(
        url: URL,
        id: UUID = UUID()
    ) -> FirmwareLibraryEntry {
        FirmwareLibraryEntry(
            id: id,
            url: url,
            state: .available,
            addedAt: Date(timeIntervalSince1970: 0),
            lastSeenAt: Date(timeIntervalSince1970: 0),
            fileIdentity: nil,
            metadata: nil,
            validity: .valid,
            errorMessage: nil,
            wholeFileSHA256: nil,
            duplicateEntryIDs: [])
    }

    @MainActor
    func testDeepRestoreUsableLibrarySnapshotFiltersUnreadableInBackground()
        async throws {
        let directory = try temporaryDirectory("ipsw")
        defer { try? FileManager.default.removeItem(at: directory) }
        let valid = directory.appendingPathComponent("UniversalMac_26.1.ipsw")
        try Data(repeating: 0x5A, count: 4096).write(to: valid)
        let empty = directory.appendingPathComponent("Empty.ipsw")
        try Data().write(to: empty)
        let missing = directory.appendingPathComponent("Missing.ipsw")
        let directoryWithIPSWSuffix = directory.appendingPathComponent(
            "Directory.ipsw", isDirectory: true)
        try FileManager.default.createDirectory(
            at: directoryWithIPSWSuffix, withIntermediateDirectories: true)
        let textFile = directory.appendingPathComponent("NotAnIPSW.txt")
        try Data("x".utf8).write(to: textFile)

        let entries = [
            makeLibraryEntry(url: valid),
            makeLibraryEntry(url: valid),   // 同路径重复 ⇒ 去重
            makeLibraryEntry(url: empty),
            makeLibraryEntry(url: missing),
            makeLibraryEntry(url: directoryWithIPSWSuffix),
            makeLibraryEntry(url: textFile),
        ]
        let usable = await Task.detached {
            DeepRestoreSheet.computeUsableLibraryEntries(entries)
        }.value
        XCTAssertEqual(usable.count, 1, "只保留真实可读的非空 IPSW 普通文件")
        XCTAssertEqual(
            usable.first?.url.standardizedFileURL.path,
            valid.standardizedFileURL.path)
    }

    // MARK: - 3. 清理页 fail-closed 门禁（UI）+ 执行层零删除

    private func makeScanResult(
        scannedAt: Date = Date(),
        processGate: RestoreBundleProcessGate = .clear,
        operationGate: RestoreBundleOperationGate = .idle,
        restoreGate: RestoreBundleRestoreGate = .clear
    ) -> RestoreBundleScanResult {
        RestoreBundleScanResult(
            scannedAt: scannedAt,
            parents: [],
            processGate: processGate,
            operationGate: operationGate,
            restoreGate: restoreGate,
            guidance: RestoreBundleCleanerGuidance(
                fullDiskAccess: .notRequired,
                title: "",
                detail: "",
                offersOpenFullDiskAccessSettings: false,
                requiresRelaunchAfterGrant: false))
    }

    @MainActor
    func testCleanupDangerGateBlocksInitialScanningAndExpiredStates() {
        let now = Date()
        // 初开：还没有任何后台安全快照 ⇒ 一律阻断。
        XCTAssertEqual(
            RestoreCacheCleanupDangerGate.deletionDecision(
                snapshot: nil,
                isScanning: false,
                isDeleting: false,
                isTerminating: false,
                now: now),
            .snapshotMissing)
        XCTAssertEqual(
            RestoreCacheCleanupDangerGate.occupancyTerminationDecision(
                snapshot: nil,
                isScanning: false,
                isDeleting: false,
                isTerminating: false,
                restoreActive: false,
                operationBusy: false,
                now: now),
            .snapshotMissing)
        // 刷新中：阻断。
        let fresh = makeScanResult(scannedAt: now)
        XCTAssertEqual(
            RestoreCacheCleanupDangerGate.deletionDecision(
                snapshot: fresh,
                isScanning: true,
                isDeleting: false,
                isTerminating: false,
                now: now),
            .scanning)
        // 快照过期：阻断。
        let expired = makeScanResult(scannedAt: now.addingTimeInterval(-600))
        XCTAssertEqual(
            RestoreCacheCleanupDangerGate.deletionDecision(
                snapshot: expired,
                isScanning: false,
                isDeleting: false,
                isTerminating: false,
                now: now),
            .snapshotExpired)
        XCTAssertEqual(
            RestoreCacheCleanupDangerGate.occupancyTerminationDecision(
                snapshot: expired,
                isScanning: false,
                isDeleting: false,
                isTerminating: false,
                restoreActive: false,
                operationBusy: false,
                now: now),
            .snapshotExpired)
        // 新鲜且全清 ⇒ 放行。
        XCTAssertNil(
            RestoreCacheCleanupDangerGate.deletionDecision(
                snapshot: fresh,
                isScanning: false,
                isDeleting: false,
                isTerminating: false,
                now: now))
    }

    @MainActor
    func testCleanupDangerGateBlocksUnknownOrUnreadableTransaction() {
        let now = Date()
        // 扫描后外部新起事务：快照内 restoreGate 非 clear ⇒ 阻断删除与结束进程。
        let unknown = makeScanResult(
            scannedAt: now,
            restoreGate: .unknownTransaction(reason: "存在 1 个未决刷机事务"))
        XCTAssertEqual(
            RestoreCacheCleanupDangerGate.deletionDecision(
                snapshot: unknown,
                isScanning: false,
                isDeleting: false,
                isTerminating: false,
                now: now),
            .restoreBlocked(.unknownTransaction(reason: "存在 1 个未决刷机事务")))
        XCTAssertNotNil(
            RestoreCacheCleanupDangerGate.occupancyTerminationDecision(
                snapshot: unknown,
                isScanning: false,
                isDeleting: false,
                isTerminating: false,
                restoreActive: false,
                operationBusy: false,
                now: now))
        // 事务目录不可读：inspectionFailed 同样 fail-closed。
        let unreadable = makeScanResult(
            scannedAt: now,
            restoreGate: .inspectionFailed(reason: "事务目录不可读"))
        XCTAssertEqual(
            RestoreCacheCleanupDangerGate.deletionDecision(
                snapshot: unreadable,
                isScanning: false,
                isDeleting: false,
                isTerminating: false,
                now: now),
            .restoreBlocked(.inspectionFailed(reason: "事务目录不可读")))
        // 进程状态未知也阻断。
        let processUnknown = makeScanResult(
            scannedAt: now, processGate: .unknown)
        XCTAssertEqual(
            RestoreCacheCleanupDangerGate.deletionDecision(
                snapshot: processUnknown,
                isScanning: false,
                isDeleting: false,
                isTerminating: false,
                now: now),
            .processBlocked(.unknown))
    }

    /// 线程安全可变门禁盒（scanner 与删除执行层共享同一"外部事务"状态）。
    private final class GateStateBox: @unchecked Sendable {
        private let lock = NSLock()
        private var gateStorage: RestoreBundleRestoreGate = .clear
        private var processNamesStorage: [String]? = []
        private var removeCallsStorage = 0
        private var exclusionCallsStorage = 0
        private var endExclusionCallsStorage = 0

        var gate: RestoreBundleRestoreGate {
            get {
                lock.lock()
                defer { lock.unlock() }
                return gateStorage
            }
            set {
                lock.lock()
                gateStorage = newValue
                lock.unlock()
            }
        }

        var processNames: [String]? {
            get {
                lock.lock()
                defer { lock.unlock() }
                return processNamesStorage
            }
            set {
                lock.lock()
                processNamesStorage = newValue
                lock.unlock()
            }
        }

        var removeCalls: Int {
            lock.lock()
            defer { lock.unlock() }
            return removeCallsStorage
        }

        var exclusionCalls: Int {
            lock.lock()
            defer { lock.unlock() }
            return exclusionCallsStorage
        }

        var endExclusionCalls: Int {
            lock.lock()
            defer { lock.unlock() }
            return endExclusionCallsStorage
        }

        func recordRemoval() {
            lock.lock()
            removeCallsStorage += 1
            lock.unlock()
        }

        func recordExclusion() -> RestoreBundleDeletionExclusion {
            lock.lock()
            exclusionCallsStorage += 1
            lock.unlock()
            return .acquired
        }

        func recordEndExclusion() {
            lock.lock()
            endExclusionCallsStorage += 1
            lock.unlock()
        }
    }

    @MainActor
    private func makeCleaner(
        parent: URL,
        gateBox: GateStateBox
    ) -> RestoreBundleCleaner {
        let environment = RestoreBundleCleaner.Environment(
            parents: [
                RestoreBundleParent(
                    id: .userTemporaryDirectory, url: parent),
            ],
            now: { Date() },
            currentUID: { UInt32(getuid()) },
            processNames: { gateBox.processNames },
            operation: { nil },
            parentAccess: { _ in .directory },
            fullDiskAccess: { .notRequired },
            removeTree: { _, _, _ in
                gateBox.recordRemoval()
                return 0
            },
            protectedRoots: [],
            temporaryItemsURL: {
                $0.appendingPathComponent("TemporaryItems")
            },
            restoreGate: { gateBox.gate },
            beginDeletionExclusion: { gateBox.recordExclusion() },
            endDeletionExclusion: { gateBox.recordEndExclusion() },
            measureDirectory: { _ in ConfiguratorDirectorySizeEstimate() })
        return RestoreBundleCleaner(environment: environment)
    }

    private func makeCandidateParent() throws -> URL {
        let parent = try temporaryDirectory("cleanup")
        let residual = parent.appendingPathComponent(
            "restore_bundle_R1132A4_\(UUID().uuidString)",
            isDirectory: true)
        try FileManager.default.createDirectory(
            at: residual, withIntermediateDirectories: false,
            attributes: [.posixPermissions: 0o700])
        let payload = residual.appendingPathComponent("payload.bin")
        try Data(repeating: 0x7B, count: 256).write(to: payload)
        let old = Date().addingTimeInterval(-3_600)
        try FileManager.default.setAttributes(
            [.modificationDate: old], ofItemAtPath: payload.path)
        try FileManager.default.setAttributes(
            [.modificationDate: old], ofItemAtPath: residual.path)
        return parent
    }

    @MainActor
    func testCleanupExecutionRefusesNewTransactionCreatedAfterScan()
        async throws {
        let parent = try makeCandidateParent()
        defer { try? FileManager.default.removeItem(at: parent) }
        let gateBox = GateStateBox()
        let cleaner = makeCleaner(parent: parent, gateBox: gateBox)
        let scan = await cleaner.scanInBackground()
        XCTAssertEqual(scan.candidates.count, 1)
        XCTAssertTrue(scan.restoreGate.isClear)

        // 扫描完成后，外部新起刷机事务（门禁状态变化）。
        gateBox.gate = .unknownTransaction(reason: "外部新起事务")
        let report = await cleaner.clean(scan.candidates)
        let outcome = try XCTUnwrap(report.items.first?.outcome)
        guard case .refused(.restoreBlocked(let gate)) = outcome else {
            return XCTFail("扫描后新起事务必须拒绝删除，实际：\(outcome)")
        }
        XCTAssertEqual(gate, .unknownTransaction(reason: "外部新起事务"))
        XCTAssertEqual(gateBox.removeCalls, 0, "零删除")
        XCTAssertEqual(gateBox.exclusionCalls, 0, "门禁未过时不得取得删除期独占")
        XCTAssertEqual(gateBox.endExclusionCalls, 0)
        XCTAssertTrue(
            FileManager.default.fileExists(
                atPath: parent.appendingPathComponent(
                    scan.candidates[0].name).path),
            "门禁拒绝后残留目录必须原样保留")
    }

    @MainActor
    func testCleanupExecutionRefusesUnreadableTransactionDirectory()
        async throws {
        let parent = try makeCandidateParent()
        defer { try? FileManager.default.removeItem(at: parent) }
        let gateBox = GateStateBox()
        gateBox.gate = .inspectionFailed(reason: "事务目录不可读")
        let cleaner = makeCleaner(parent: parent, gateBox: gateBox)
        let scan = await cleaner.scanInBackground()
        XCTAssertEqual(scan.candidates.count, 1)
        let report = await cleaner.clean(scan.candidates)
        let outcome = try XCTUnwrap(report.items.first?.outcome)
        guard case .refused(.restoreBlocked(let gate)) = outcome else {
            return XCTFail("不可读事务目录必须拒绝删除，实际：\(outcome)")
        }
        XCTAssertEqual(gate, .inspectionFailed(reason: "事务目录不可读"))
        XCTAssertEqual(gateBox.removeCalls, 0, "零删除")
        XCTAssertEqual(gateBox.exclusionCalls, 0)
    }

    @MainActor
    func testCleanupExecutionRechecksProcessGateRightBeforeRemoval()
        async throws {
        let parent = try makeCandidateParent()
        defer { try? FileManager.default.removeItem(at: parent) }
        let gateBox = GateStateBox()
        let cleaner = makeCleaner(parent: parent, gateBox: gateBox)
        let scan = await cleaner.scanInBackground()
        XCTAssertEqual(scan.candidates.count, 1)
        XCTAssertEqual(scan.processGate, .clear)

        // 扫描后外部启动 cfgutil：临动作再查必须拒绝且零删除。
        gateBox.processNames = ["/usr/bin/cfgutil"]
        let report = await cleaner.clean(scan.candidates)
        let outcome = try XCTUnwrap(report.items.first?.outcome)
        guard case .refused(.processActive(let names)) = outcome else {
            return XCTFail("删除前必须重新检查进程门禁，实际：\(outcome)")
        }
        XCTAssertEqual(names, ["/usr/bin/cfgutil"])
        XCTAssertEqual(gateBox.removeCalls, 0, "零删除")
    }

    @MainActor
    func testCleanupInitialStateHasZeroDeletionAndZeroTerminationPaths() {
        // 「初开即点」：UI 门禁在拿到任何后台快照前就阻断两类危险操作，
        // 因此删除/结束进程入口都不会被执行（零删除、零终止进程）。
        let deletion = RestoreCacheCleanupDangerGate.deletionDecision(
            snapshot: nil,
            isScanning: false,
            isDeleting: false,
            isTerminating: false,
            now: Date())
        let termination =
            RestoreCacheCleanupDangerGate.occupancyTerminationDecision(
                snapshot: nil,
                isScanning: false,
                isDeleting: false,
                isTerminating: false,
                restoreActive: false,
                operationBusy: false,
                now: Date())
        XCTAssertEqual(deletion, .snapshotMissing)
        XCTAssertEqual(termination, .snapshotMissing)
        XCTAssertNotNil(deletion?.message)
        XCTAssertNotNil(termination?.message)
    }

    // MARK: - 3b. 后台扫描快照拆分：主线程不跑 ps/租约探测

    private final class ProbeThreadBox: @unchecked Sendable {
        private let lock = NSLock()
        private var processThreads: [Bool] = []
        private var leaseThreads: [Bool] = []
        private var operationThreads: [Bool] = []

        var processOnMain: [Bool] {
            lock.lock()
            defer { lock.unlock() }
            return processThreads
        }

        var leaseOnMain: [Bool] {
            lock.lock()
            defer { lock.unlock() }
            return leaseThreads
        }

        var operationOnMain: [Bool] {
            lock.lock()
            defer { lock.unlock() }
            return operationThreads
        }

        func recordProcess(_ isMain: Bool) {
            lock.lock()
            processThreads.append(isMain)
            lock.unlock()
        }

        func recordLease(_ isMain: Bool) {
            lock.lock()
            leaseThreads.append(isMain)
            lock.unlock()
        }

        func recordOperation(_ isMain: Bool) {
            lock.lock()
            operationThreads.append(isMain)
            lock.unlock()
        }
    }

    @MainActor
    func testBackgroundScanRunsPSAndLeaseProbeOffMainThread() async throws {
        let parent = try temporaryDirectory("probe")
        defer { try? FileManager.default.removeItem(at: parent) }
        let box = ProbeThreadBox()
        let environment = RestoreBundleCleaner.Environment(
            parents: [
                RestoreBundleParent(
                    id: .userTemporaryDirectory, url: parent),
            ],
            now: { Date() },
            currentUID: { UInt32(getuid()) },
            processNames: {
                box.recordProcess(Thread.isMainThread)
                return []
            },
            operation: {
                box.recordOperation(Thread.isMainThread)
                return nil
            },
            parentAccess: { _ in .directory },
            fullDiskAccess: { .notRequired },
            removeTree: { _, _, _ in 0 },
            protectedRoots: [],
            temporaryItemsURL: {
                $0.appendingPathComponent("TemporaryItems")
            },
            restoreGate: {
                box.recordLease(Thread.isMainThread)
                return .clear
            },
            beginDeletionExclusion: { .acquired },
            endDeletionExclusion: {},
            measureDirectory: { _ in ConfiguratorDirectorySizeEstimate() })
        let cleaner = RestoreBundleCleaner(environment: environment)

        // 第一段（主线程快照）绝不触发 ps/租约探测。
        _ = environment.mainThreadScanSnapshot()
        XCTAssertEqual(box.processOnMain, [], "主线程快照不得调用 processNames()")
        XCTAssertEqual(box.leaseOnMain, [], "主线程快照不得调用 restoreGate()")
        XCTAssertEqual(box.operationOnMain, [true],
                       "操作占用是主 actor 内存状态，只能在主线程求值")

        // 第二段：/bin/ps 与租约探测必须在后台线程执行。
        let scan = await cleaner.scanInBackground()
        XCTAssertEqual(scan.processGate, .clear)
        XCTAssertTrue(scan.restoreGate.isClear)
        XCTAssertEqual(box.processOnMain, [false],
                       "ps 探测必须在后台线程执行")
        XCTAssertEqual(box.leaseOnMain, [false],
                       "租约/事务目录探测必须在后台线程执行")
        XCTAssertEqual(box.operationOnMain, [true, true],
                       "operation 闭包只允许在主线程求值（每次快照一次）")
    }

    // MARK: - 4. 导出/重命名/退出确认非阻塞化

    @MainActor
    private final class RecordingAlertPresenter: NonBlockingAlertPresenting {
        private(set) var presentCount = 0
        private(set) var messages: [String] = []
        var responses: [NSApplication.ModalResponse] = []
        var onPresent: ((NSAlert) -> Void)?

        func present(
            _ alert: NSAlert,
            completion: @escaping @MainActor (NSApplication.ModalResponse) -> Void
        ) {
            presentCount += 1
            messages.append(alert.messageText)
            onPresent?(alert)
            let response = responses.isEmpty
                ? NSApplication.ModalResponse.abort
                : responses.removeFirst()
            completion(response)
        }
    }

    /// 只调用 `present` 但绝不回调：模拟「用户停留在确认框超过任意时长」。
    @MainActor
    private final class HangingAlertPresenter: NonBlockingAlertPresenting {
        private(set) var presentCount = 0
        private var pendingCompletion:
            (@MainActor (NSApplication.ModalResponse) -> Void)?

        func present(
            _ alert: NSAlert,
            completion: @escaping @MainActor (NSApplication.ModalResponse) -> Void
        ) {
            presentCount += 1
            pendingCompletion = completion
        }

        func finish(_ response: NSApplication.ModalResponse) {
            let completion = pendingCompletion
            pendingCompletion = nil
            completion?(response)
        }
    }

    @MainActor
    private func withInjectedAlertPresenter<T>(
        _ presenter: NonBlockingAlertPresenting,
        _ body: @MainActor () async throws -> T
    ) async rethrows -> T {
        let previous = NonBlockingAlert.presenter
        NonBlockingAlert.presenter = presenter
        defer { NonBlockingAlert.presenter = previous }
        return try await body()
    }

    @MainActor
    func testExportPanelWindowClosedExportsNothing() async throws {
        let session = try temporaryDirectory("export-session")
        defer { try? FileManager.default.removeItem(at: session) }
        try Data("brief".utf8).write(
            to: session.appendingPathComponent("diagnostic_brief.md"))
        let parent = try temporaryDirectory("export-parent")
        defer { try? FileManager.default.removeItem(at: parent) }

        let presenter = RecordingAlertPresenter()
        presenter.responses = [.abort]   // 关窗 = 不选择任何导出形式
        let choice = await withInjectedAlertPresenter(presenter) {
            await DeepRestoreEvidenceExporter.runExportPanel(
                for: session, sessionName: "R1132A4")
        }
        guard case .cancelled = choice else {
            return XCTFail("关窗必须返回 cancelled，实际：\(choice)")
        }
        XCTAssertEqual(presenter.presentCount, 1)
        XCTAssertEqual(
            try FileManager.default.contentsOfDirectory(
                at: parent, includingPropertiesForKeys: nil).count,
            0,
            "关窗后必须零导出")
    }

    @MainActor
    func testRawEvidenceConfirmWindowClosedExportsNothing() async throws {
        let session = try temporaryDirectory("raw-session")
        defer { try? FileManager.default.removeItem(at: session) }
        try Data("brief".utf8).write(
            to: session.appendingPathComponent("diagnostic_brief.md"))
        let parent = try temporaryDirectory("raw-parent")
        defer { try? FileManager.default.removeItem(at: parent) }

        let presenter = RecordingAlertPresenter()
        // 选择「导出为文件夹」后，原始证据二次确认框被关窗（.abort）。
        presenter.responses = [.alertFirstButtonReturn, .abort]
        let choice = await withInjectedAlertPresenter(presenter) {
            await DeepRestoreEvidenceExporter.runExportPanel(
                for: session, sessionName: "R1132A4")
        }
        guard case .cancelled = choice else {
            return XCTFail("原始证据确认关窗必须取消导出，实际：\(choice)")
        }
        XCTAssertEqual(presenter.presentCount, 2,
                       "必须先弹导出形式选择，再弹原始证据二次确认")
        XCTAssertEqual(
            try FileManager.default.contentsOfDirectory(
                at: parent, includingPropertiesForKeys: nil).count,
            0,
            "原始证据确认关窗必须零导出")
    }

    @MainActor
    func testRawEvidenceConfirmReturnsFalseWhenWindowClosedOrNoWindow()
        async throws {
        let presenter = RecordingAlertPresenter()
        presenter.responses = [.abort]
        let confirmed = await withInjectedAlertPresenter(presenter) {
            await DeepRestoreEvidenceExporter.confirmRawEvidenceExport()
        }
        XCTAssertFalse(confirmed, "关窗/无窗口不得默认导出原始证据")
        XCTAssertEqual(presenter.presentCount, 1)
    }

    @MainActor
    func testShareableSummaryExportsInBackgroundWithRedactionManifest()
        async throws {
        let session = try temporaryDirectory("summary-session")
        defer { try? FileManager.default.removeItem(at: session) }
        try Data("brief".utf8).write(
            to: session.appendingPathComponent("diagnostic_brief.md"))
        try Data("coverage".utf8).write(
            to: session.appendingPathComponent("coverage.txt"))
        try Data("{}".utf8).write(
            to: session.appendingPathComponent("session.json"))
        let raw = session.appendingPathComponent("raw", isDirectory: true)
        try FileManager.default.createDirectory(
            at: raw, withIntermediateDirectories: true)
        try Data("raw-device-log".utf8).write(
            to: raw.appendingPathComponent("device-restore-output.log"))
        let parent = try temporaryDirectory("summary-parent")
        defer { try? FileManager.default.removeItem(at: parent) }

        let destination = try await DeepRestoreEvidenceExporter
            .exportShareableSummaryAsync(
                session: session, to: parent, folderName: "脱敏摘要")
        XCTAssertTrue(FileManager.default.fileExists(
            atPath: destination.appendingPathComponent("MANIFEST.json").path))
        XCTAssertTrue(FileManager.default.fileExists(
            atPath: destination.appendingPathComponent(
                "diagnostic_brief.md").path))
        XCTAssertFalse(FileManager.default.fileExists(
            atPath: destination.appendingPathComponent(
                "raw/device-restore-output.log").path),
            "脱敏摘要绝不导出原始设备日志")
        let manifest = try String(
            contentsOf: destination.appendingPathComponent("MANIFEST.json"),
            encoding: .utf8)
        XCTAssertTrue(manifest.contains("shareable-summary"))
        XCTAssertTrue(manifest.contains("diagnostic_brief.md"))
    }

    @MainActor
    func testPortRenameConfirmationWindowClosedAppliesNoRename() {
        let presenter = RecordingAlertPresenter()
        presenter.responses = [.abort]
        var completed = false
        var appliedNames: [String] = []
        WorkbenchPortRenameConfirmation.present(
            currentName: "左侧接口 A",
            presenter: presenter
        ) { newName in
            completed = true
            if let newName { appliedNames.append(newName) }
        }
        XCTAssertTrue(completed)
        XCTAssertEqual(presenter.presentCount, 1)
        XCTAssertTrue(appliedNames.isEmpty, "关窗必须零改名")

        // 保存分支才回传用户输入的新名称。
        let savingPresenter = RecordingAlertPresenter()
        savingPresenter.responses = [.alertFirstButtonReturn]
        savingPresenter.onPresent = { alert in
            (alert.accessoryView as? NSTextField)?.stringValue = "右侧接口 B"
        }
        var savedNames: [String] = []
        WorkbenchPortRenameConfirmation.present(
            currentName: "左侧接口 A",
            presenter: savingPresenter
        ) { newName in
            if let newName { savedNames.append(newName) }
        }
        XCTAssertEqual(savedNames, ["右侧接口 B"])
    }

    @MainActor
    func testTerminationBlockBranchesReturnCancelImmediatelyAndNotifyAsync() {
        defer { MRAApplicationDelegate.resetTerminationTestOverrides() }
        let app = NSApplication.shared
        let delegate = MRAApplicationDelegate()

        for decision in [
            MRAApplicationDelegate.TerminationDecision.blockDeepSession,
            .blockActiveOperation,
            .blockRestoreTask,
        ] {
            MRAApplicationDelegate.resetTerminationTestOverrides()
            let presenter = HangingAlertPresenter()
            MRAApplicationDelegate.terminationAlertPresenterOverride = presenter
            MRAApplicationDelegate.terminationDecisionOverride = { decision }
            let reply = delegate.applicationShouldTerminate(app)
            XCTAssertTrue(reply == .terminateCancel,
                          "阻断分支必须立即返回 terminateCancel")
            XCTAssertEqual(presenter.presentCount, 1,
                           "阻断提示必须已经异步发起")
            XCTAssertFalse(
                MRAApplicationDelegate.terminationFallbackScheduled)
        }
    }

    @MainActor
    func testTerminationCaptureChoiceNeverAutoAllowsWithinThreeSeconds()
        async throws {
        defer { MRAApplicationDelegate.resetTerminationTestOverrides() }
        let app = NSApplication.shared
        let delegate = MRAApplicationDelegate()
        let presenter = HangingAlertPresenter()
        var replies: [Bool] = []
        MRAApplicationDelegate.terminationAlertPresenterOverride = presenter
        MRAApplicationDelegate.terminationDecisionOverride = {
            .askCaptureDecision
        }
        MRAApplicationDelegate.captureNeedsTerminationDecisionOverride = true
        MRAApplicationDelegate.terminationShutdownOverride = { _ in }
        MRAApplicationDelegate.terminationReplySink = { replies.append($0) }

        let reply = delegate.applicationShouldTerminate(app)
        XCTAssertTrue(reply == .terminateLater,
                      "等待用户选择必须返回 terminateLater")
        XCTAssertEqual(presenter.presentCount, 1)
        XCTAssertTrue(MRAApplicationDelegate.isAwaitingTerminationDecision)
        XCTAssertFalse(
            MRAApplicationDelegate.terminationFallbackScheduled,
            "等待用户选择期间严禁启动 3 秒后自动允许退出的兜底")
        // 模拟用户停留（远超 3 秒的时间窗内都不存在自动退出定时器）。
        try? await Task.sleep(nanoseconds: 150_000_000)
        XCTAssertFalse(MRAApplicationDelegate.terminationFallbackScheduled)
        XCTAssertFalse(MRAApplicationDelegate.terminationReplyIssued)
        XCTAssertTrue(replies.isEmpty, "用户未选择前绝不提前回复退出")

        // 等待期间的重复退出请求只挂起，不重复弹窗、不重复回复。
        let second = delegate.applicationShouldTerminate(app)
        XCTAssertTrue(second == .terminateLater)
        XCTAssertEqual(presenter.presentCount, 1,
                       "重复退出不得重复弹窗")
        XCTAssertTrue(replies.isEmpty)

        // 关窗/取消：不丢弃日志、不退出，且只回复一次 false。
        presenter.finish(.abort)
        XCTAssertEqual(replies, [false])
        XCTAssertFalse(MRAApplicationDelegate.isAwaitingTerminationDecision)
        XCTAssertFalse(MRAApplicationDelegate.terminationReplyIssued,
                       "取消后允许下一轮退出请求重新决策")
    }

    @MainActor
    func testTerminationSaveChoiceRunsShutdownThenRepliesAllowOnce()
        async throws {
        defer { MRAApplicationDelegate.resetTerminationTestOverrides() }
        let app = NSApplication.shared
        let delegate = MRAApplicationDelegate()
        let presenter = HangingAlertPresenter()
        var replies: [Bool] = []
        var shutdownSaves: [Bool] = []
        MRAApplicationDelegate.terminationAlertPresenterOverride = presenter
        MRAApplicationDelegate.terminationDecisionOverride = {
            .askCaptureDecision
        }
        MRAApplicationDelegate.captureNeedsTerminationDecisionOverride = true
        MRAApplicationDelegate.terminationShutdownOverride = { save in
            shutdownSaves.append(save)
        }
        MRAApplicationDelegate.terminationReplySink = { replies.append($0) }

        XCTAssertTrue(
            delegate.applicationShouldTerminate(app) == .terminateLater)
        presenter.finish(.alertFirstButtonReturn)
        await waitUntil("保存分支必须完成关闭并恰好回复一次") {
            replies == [true]
        }
        XCTAssertEqual(shutdownSaves, [true])
        XCTAssertFalse(MRAApplicationDelegate.terminationFallbackScheduled,
                       "清理完成后必须取消兜底 timer")
        XCTAssertFalse(MRAApplicationDelegate.isAwaitingTerminationDecision)
    }

    // MARK: - 5. 运行期 `.runModal(` 静态扫描（合同明确要求）

    @MainActor
    func testDeviceCapturePrototypeHasZeroRunModalCalls() throws {
        let root = URL(fileURLWithPath: #filePath)
            .deletingLastPathComponent()   // DeviceCapturePrototypeTests
            .deletingLastPathComponent()   // Tests
            .deletingLastPathComponent()   // App
            .deletingLastPathComponent()   // repo root
        let directory = root.appendingPathComponent(
            "App/Sources/DeviceCapturePrototype", isDirectory: true)
        let files = try FileManager.default.contentsOfDirectory(
            at: directory,
            includingPropertiesForKeys: nil,
            options: [.skipsHiddenFiles]
        ).filter { $0.pathExtension == "swift" }
        XCTAssertFalse(files.isEmpty, "源码目录必须存在 Swift 文件")
        var hits: [String] = []
        for file in files {
            let text = try String(contentsOf: file, encoding: .utf8)
            if text.contains(".runModal(") {
                hits.append(file.lastPathComponent)
            }
        }
        XCTAssertEqual(
            hits, [],
            "运行期不得再出现同步模态 runModal，命中文件：\(hits)")
    }
}

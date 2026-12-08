import Darwin
import Foundation
import XCTest

@testable import DeviceCapturePrototype

/// R11.31.11 Track C：Configurator 清理异步后台化 + 外置预热盘设置页 UX 修正。
///
/// 覆盖四组需求：
/// 1. 重型目录树递归删除必须离开主线程（`Task.detached(.userInitiated)`，
///    用 `Thread.isMainThread == false` 断言真实文件移除原语）；
/// 2. 异步入口严格保留 R11.31.10 全部门禁：活跃进程（含
///    `mra-deep-restore-helper`）、恢复租约/在制事务/UNKNOWN、删除期独占、
///    `TemporaryItems` 未知项保留；
/// 3. 同一清理器的并发二次触发被防重入拒绝；
/// 4. 外置预热盘设置页：在线时不再出现「尚未校验」矛盾文案、启用成功默认把
///    后续新增预热写到外置盘（`.externalNewOnly`，仍可手动取消）、迁移按钮
///    置灰时给出可读原因。
///
/// 全部用例只使用临时目录夹具与注入闭包：不接触真实 Configurator 容器、真实
/// 租约路径、真实外置卷或任何设备。
@MainActor
final class R11_31_11AsyncConfiguratorCleanupTests: XCTestCase {
    // MARK: - 源码定位（只用于 UI 装配契约的源码检查）

    private var appRoot: URL {
        URL(fileURLWithPath: #filePath)
            .deletingLastPathComponent() // DeviceCapturePrototypeTests
            .deletingLastPathComponent() // Tests
            .deletingLastPathComponent() // App
    }

    private var sourceRoot: URL {
        appRoot.appendingPathComponent("Sources/DeviceCapturePrototype")
    }

    private func source(_ name: String) throws -> String {
        try String(
            contentsOf: sourceRoot.appendingPathComponent(name),
            encoding: .utf8)
    }

    // MARK: - 线程安全记录器

    /// 记录删除原语执行时的线程，并可在后台作业中阻塞以验证防重入。
    private final class RemovalRecorder: @unchecked Sendable {
        private let lock = NSLock()
        private var mainThreadFlagsValue: [Bool] = []
        private var startedValue = 0
        private var releaseSignal: DispatchSemaphore?

        var mainThreadFlags: [Bool] {
            lock.lock()
            defer { lock.unlock() }
            return mainThreadFlagsValue
        }

        var startedCount: Int {
            lock.lock()
            defer { lock.unlock() }
            return startedValue
        }

        func recordStartOnCurrentThread() {
            lock.lock()
            mainThreadFlagsValue.append(Thread.isMainThread)
            startedValue += 1
            lock.unlock()
        }

        /// 让注入的删除原语在后台线程阻塞，直到测试显式放行。
        func installBlockingGate() -> DispatchSemaphore {
            let gate = DispatchSemaphore(value: 0)
            lock.lock()
            releaseSignal = gate
            lock.unlock()
            return gate
        }

        func waitForRelease(timeout: TimeInterval = 20) {
            lock.lock()
            let gate = releaseSignal
            lock.unlock()
            _ = gate?.wait(timeout: .now() + timeout)
        }

        func release() {
            lock.lock()
            let gate = releaseSignal
            releaseSignal = nil
            lock.unlock()
            gate?.signal()
        }
    }

    // MARK: - 夹具

    private func makeTemporaryDirectory(
        _ label: String = "R1131_11"
    ) throws -> URL {
        let url = FileManager.default.temporaryDirectory
            .appendingPathComponent(
                "\(label)-\(UUID().uuidString)",
                isDirectory: true)
        try FileManager.default.createDirectory(
            at: url,
            withIntermediateDirectories: true,
            attributes: [.posixPermissions: 0o700])
        addTeardownBlock {
            try? FileManager.default.removeItem(at: url)
        }
        return url
    }

    private func setModificationTimes(root: URL, age: TimeInterval) {
        let oldDate = Date().addingTimeInterval(-age)
        if let enumerator = FileManager.default.enumerator(
            at: root,
            includingPropertiesForKeys: [.contentModificationDateKey],
            options: [.skipsHiddenFiles]) {
            for case let child as URL in enumerator {
                try? FileManager.default.setAttributes(
                    [.modificationDate: oldDate],
                    ofItemAtPath: child.path)
            }
        }
        try? FileManager.default.setAttributes(
            [.modificationDate: oldDate],
            ofItemAtPath: root.path)
    }

    private func makeResidualDirectory(
        in parent: URL,
        name: String,
        age: TimeInterval = 3600,
        files: [String: Data] = [:]
    ) throws -> URL {
        let url = parent.appendingPathComponent(name, isDirectory: true)
        try FileManager.default.createDirectory(
            at: url,
            withIntermediateDirectories: false,
            attributes: [.posixPermissions: 0o700])
        for (relativePath, data) in files {
            let file = url.appendingPathComponent(relativePath)
            try FileManager.default.createDirectory(
                at: file.deletingLastPathComponent(),
                withIntermediateDirectories: true,
                attributes: [.posixPermissions: 0o700])
            try data.write(to: file)
        }
        setModificationTimes(root: url, age: age)
        return url
    }

    private func parent(
        _ id: RestoreBundleParentID,
        _ url: URL
    ) -> RestoreBundleParent {
        RestoreBundleParent(id: id, url: url)
    }

    private func makeEnvironment(
        parents: [RestoreBundleParent],
        now: @escaping () -> Date = { Date() },
        currentUID: @escaping () -> UInt32 = { UInt32(getuid()) },
        processNames: @escaping () -> [String]? = { [] },
        operation: @escaping () -> String? = { nil },
        parentAccess: @escaping (URL) -> RestoreBundleParentAccess = {
            RestoreBundlePOSIX.liveParentAccess($0)
        },
        fullDiskAccess: @escaping () -> RestoreBundleFullDiskAccessState = {
            .notRequired
        },
        removeTree: @escaping (URL, UInt64, UInt64) throws -> Int64 = {
            url, device, inode in
            try RestoreBundleTreeRemoval.remove(
                at: url,
                expectedDevice: device,
                expectedInode: inode)
        },
        protectedRoots: [URL] = [],
        temporaryItemsURL: @escaping (URL) -> URL = {
            $0.appendingPathComponent(
                "TemporaryItemsUnderTest",
                isDirectory: true)
        },
        restoreGate: @escaping () -> RestoreBundleRestoreGate = { .clear },
        beginDeletionExclusion: @escaping () -> RestoreBundleDeletionExclusion = {
            .acquired
        },
        endDeletionExclusion: @escaping () -> Void = {},
        measureDirectory: @escaping (URL) -> ConfiguratorDirectorySizeEstimate = {
            RestoreBundlePOSIX.estimateDirectorySize(at: $0)
        }
    ) -> RestoreBundleCleaner.Environment {
        RestoreBundleCleaner.Environment(
            parents: parents,
            now: now,
            currentUID: currentUID,
            processNames: processNames,
            operation: operation,
            parentAccess: parentAccess,
            fullDiskAccess: fullDiskAccess,
            removeTree: removeTree,
            protectedRoots: protectedRoots,
            temporaryItemsURL: temporaryItemsURL,
            restoreGate: restoreGate,
            beginDeletionExclusion: beginDeletionExclusion,
            endDeletionExclusion: endDeletionExclusion,
            measureDirectory: measureDirectory)
    }

    /// 轮询等待后台作业开始（期间让出 MainActor，绝不阻塞主线程）。
    private func waitUntil(
        timeout: TimeInterval = 15,
        _ condition: () -> Bool
    ) async -> Bool {
        let deadline = Date().addingTimeInterval(timeout)
        while Date() < deadline {
            if condition() { return true }
            await Task.yield()
            try? await Task.sleep(nanoseconds: 1_000_000)
        }
        return condition()
    }

    // MARK: - 1. 异步删除在非主线程执行真实文件移除

    /// `deleteAsync` 的递归删除必须在后台线程执行，且真实移除目录树。
    func testDeleteAsyncRemovesTreeOffMainThread() async throws {
        let parentURL = try makeTemporaryDirectory("R1131_11AsyncMain")
        let bundle = try makeResidualDirectory(
            in: parentURL,
            name: "restore_bundle_async_main",
            files: [
                "payload.bin": Data(repeating: 0x5A, count: 4_096),
                "nested/inner.bin": Data(repeating: 0x11, count: 512),
            ])
        let recorder = RemovalRecorder()
        let cleaner = RestoreBundleCleaner(
            environment: makeEnvironment(
                parents: [parent(.userTemporaryDirectory, parentURL)],
                removeTree: { url, device, inode in
                    recorder.recordStartOnCurrentThread()
                    return try RestoreBundleTreeRemoval.remove(
                        at: url,
                        expectedDevice: device,
                        expectedInode: inode)
                }))
        let candidates = cleaner.scan().candidates
        XCTAssertEqual(candidates.count, 1)

        let report = await cleaner.deleteAsync(candidates: candidates)

        XCTAssertEqual(report.deletedItems.count, 1)
        XCTAssertGreaterThan(report.reclaimedBytes, 0)
        XCTAssertFalse(
            FileManager.default.fileExists(atPath: bundle.path),
            "异步删除必须真实移除目录树")
        XCTAssertEqual(recorder.mainThreadFlags, [false],
                       "重型递归删除绝不能在主线程执行：\(recorder.mainThreadFlags)")
    }

    /// `deleteSingleAsync` 与批量入口共用同一后台删除原语。
    func testDeleteSingleAsyncRemovesTreeOffMainThread() async throws {
        let parentURL = try makeTemporaryDirectory("R1131_11AsyncSingle")
        let bundle = try makeResidualDirectory(
            in: parentURL,
            name: "restore_bundle_async_single",
            files: ["blob.bin": Data(repeating: 0x22, count: 1_024)])
        let recorder = RemovalRecorder()
        let cleaner = RestoreBundleCleaner(
            environment: makeEnvironment(
                parents: [parent(.userTemporaryDirectory, parentURL)],
                removeTree: { url, device, inode in
                    recorder.recordStartOnCurrentThread()
                    return try RestoreBundleTreeRemoval.remove(
                        at: url,
                        expectedDevice: device,
                        expectedInode: inode)
                }))
        let candidate = try XCTUnwrap(cleaner.scan().candidates.first)

        let item = await cleaner.deleteSingleAsync(candidate)

        XCTAssertEqual(item.candidate.name, candidate.name)
        guard case .deleted = item.outcome else {
            return XCTFail("单删必须删除成功：\(item.outcome)")
        }
        XCTAssertFalse(FileManager.default.fileExists(atPath: bundle.path))
        XCTAssertEqual(recorder.mainThreadFlags, [false])
    }

    // MARK: - 2. 异步入口保留进程门禁（含 mra-deep-restore-helper）

    /// 活跃进程（尤其 `mra-deep-restore-helper`）必须让异步入口同样拒绝删除。
    func testDeleteAsyncKeepsActiveProcessGateIncludingDeepRestoreHelper()
        async throws {
        for processPath in [
            "/usr/local/bin/mra-deep-restore-helper",
            "/usr/local/bin/cfgutil",
            "/Applications/Apple Configurator.app/Contents/MacOS/Apple Configurator",
            "/Applications/Apple Configurator.app/Contents/MacOS/SmartHubService",
        ] {
            let parentURL = try makeTemporaryDirectory("R1131_11AsyncProc")
            let bundle = try makeResidualDirectory(
                in: parentURL,
                name: "restore_bundle_async_process",
                files: ["x.bin": Data("x".utf8)])
            let cleaner = RestoreBundleCleaner(
                environment: makeEnvironment(
                    parents: [parent(.userTemporaryDirectory, parentURL)],
                    processNames: { [processPath] }))
            let candidates = cleaner.scan().candidates
            XCTAssertEqual(candidates.count, 1)

            let report = await cleaner.deleteAsync(candidates: candidates)
            XCTAssertTrue(report.deletedItems.isEmpty)
            XCTAssertEqual(
                report.items.first?.outcome,
                .refused(.processActive(names: [processPath])),
                "异步入口必须保留进程门禁：\(processPath)")
            XCTAssertTrue(FileManager.default.fileExists(atPath: bundle.path))
        }
    }

    /// 进程表无法确定（nil）时异步入口同样 fail-closed。
    func testDeleteAsyncKeepsProcessUnknownGate() async throws {
        let parentURL = try makeTemporaryDirectory("R1131_11AsyncProcUnknown")
        let bundle = try makeResidualDirectory(
            in: parentURL,
            name: "restore_bundle_async_process_unknown",
            files: ["x.bin": Data("x".utf8)])
        let cleaner = RestoreBundleCleaner(
            environment: makeEnvironment(
                parents: [parent(.userTemporaryDirectory, parentURL)],
                processNames: { nil }))
        let report = await cleaner.deleteAsync(
            candidates: cleaner.scan().candidates)
        XCTAssertEqual(
            report.items.first?.outcome,
            .refused(.processStateUnknown))
        XCTAssertTrue(FileManager.default.fileExists(atPath: bundle.path))
    }

    // MARK: - 3. 异步入口保留租约 / UNKNOWN / 独占门禁

    /// 活跃租约、在制事务、UNKNOWN、探测失败：异步入口一律拒绝删除。
    func testDeleteAsyncKeepsRestoreGateForEveryUnsafeState() async throws {
        let gates: [RestoreBundleRestoreGate] = [
            .leaseActive(reason: "lease"),
            .transactionInProgress(reason: "marker"),
            .unknownTransaction(reason: "unknown"),
            .inspectionFailed(reason: "unreadable"),
        ]
        for gate in gates {
            let parentURL = try makeTemporaryDirectory("R1131_11AsyncGate")
            let bundle = try makeResidualDirectory(
                in: parentURL,
                name: "restore_bundle_async_restore_gate",
                files: ["x.bin": Data("x".utf8)])
            let cleaner = RestoreBundleCleaner(
                environment: makeEnvironment(
                    parents: [parent(.userTemporaryDirectory, parentURL)],
                    restoreGate: { gate }))
            let report = await cleaner.deleteAsync(
                candidates: cleaner.scan().candidates)
            XCTAssertEqual(
                report.items.first?.outcome,
                .refused(.restoreBlocked(gate)),
                "恢复门禁必须在异步入口生效：\(gate)")
            XCTAssertTrue(FileManager.default.fileExists(atPath: bundle.path))
        }
    }

    /// 无法取得删除期独占（Restore 租约）时异步入口拒绝且不调用删除原语。
    func testDeleteAsyncKeepsDeletionExclusionGate() async throws {
        let parentURL = try makeTemporaryDirectory("R1131_11AsyncExclusion")
        let bundle = try makeResidualDirectory(
            in: parentURL,
            name: "restore_bundle_async_exclusion",
            files: ["x.bin": Data("x".utf8)])
        var endCount = 0
        let cleaner = RestoreBundleCleaner(
            environment: makeEnvironment(
                parents: [parent(.userTemporaryDirectory, parentURL)],
                removeTree: { _, _, _ in
                    XCTFail("独占失败时绝不能调用删除原语")
                    return 0
                },
                beginDeletionExclusion: {
                    .failed(reason: "restore running")
                },
                endDeletionExclusion: { endCount += 1 }))
        let report = await cleaner.deleteAsync(
            candidates: cleaner.scan().candidates)
        XCTAssertEqual(
            report.items.first?.outcome,
            .refused(
                .deletionExclusionUnavailable(reason: "restore running")))
        XCTAssertEqual(endCount, 0)
        XCTAssertTrue(FileManager.default.fileExists(atPath: bundle.path))
    }

    /// 批量异步删除只取得一次独占，删除结束后释放。
    func testDeleteAsyncHoldsExclusionAroundBackgroundRemoval() async throws {
        let parentURL = try makeTemporaryDirectory("R1131_11AsyncHold")
        for name in [
            "restore_bundle_async_hold_a",
            "restore_bundle_async_hold_b",
        ] {
            _ = try makeResidualDirectory(
                in: parentURL,
                name: name,
                files: ["x.bin": Data("x".utf8)])
        }
        var beginCount = 0
        var endCount = 0
        let cleaner = RestoreBundleCleaner(
            environment: makeEnvironment(
                parents: [parent(.userTemporaryDirectory, parentURL)],
                beginDeletionExclusion: {
                    beginCount += 1
                    return .acquired
                },
                endDeletionExclusion: { endCount += 1 }))
        let report = await cleaner.deleteAsync(
            candidates: cleaner.scan().candidates)
        XCTAssertEqual(report.deletedItems.count, 2)
        XCTAssertEqual(beginCount, 1)
        XCTAssertEqual(endCount, 1)
    }

    // MARK: - 4. 异步入口保留 TemporaryItems 未知项保护

    /// `TemporaryItems` 内未知条目必须保留；已知残留由异步入口安全删除。
    func testDeleteAsyncKeepsTemporaryItemsUnknownEntriesProtected()
        async throws {
        let dataTmp = try makeTemporaryDirectory("R1131_11AsyncTempItems")
        let temporaryItems = dataTmp.appendingPathComponent(
            "TemporaryItemsUnderTest",
            isDirectory: true)
        try FileManager.default.createDirectory(
            at: temporaryItems,
            withIntermediateDirectories: false,
            attributes: [.posixPermissions: 0o700])
        let uuidName = UUID().uuidString
        let knownResidual = try makeResidualDirectory(
            in: temporaryItems,
            name: uuidName,
            files: ["restore.obj": Data(repeating: 0xCD, count: 256)])
        let unknown = try makeResidualDirectory(
            in: temporaryItems,
            name: "OwnerNotes",
            files: ["note.txt": Data("keep me".utf8)])
        let cleaner = RestoreBundleCleaner(
            environment: makeEnvironment(
                parents: [
                    parent(.configuratorDeviceServiceTmp, dataTmp),
                ]))
        let scan = cleaner.scan()
        XCTAssertEqual(scan.candidates.map(\.name), [uuidName])
        XCTAssertTrue(
            scan.protectedTemporaryItems.contains { $0.name == "OwnerNotes" })

        let report = await cleaner.deleteAsync(candidates: scan.candidates)

        XCTAssertEqual(report.deletedItems.count, 1)
        XCTAssertFalse(
            FileManager.default.fileExists(atPath: knownResidual.path),
            "可识别残留必须由异步入口删除")
        XCTAssertTrue(
            FileManager.default.fileExists(atPath: unknown.path),
            "TemporaryItems 未知条目必须保留")
        XCTAssertTrue(
            FileManager.default.fileExists(atPath: temporaryItems.path))
        XCTAssertTrue(FileManager.default.fileExists(atPath: dataTmp.path))
    }

    /// 手工构造的未知类型/错误容器候选即使走异步入口也绝不删除。
    func testDeleteAsyncRejectsHandcraftedUnsafeTemporaryItemsCandidates()
        async throws {
        let dataTmp = try makeTemporaryDirectory("R1131_11AsyncHandcrafted")
        let temporaryItems = dataTmp.appendingPathComponent(
            "TemporaryItemsUnderTest",
            isDirectory: true)
        try FileManager.default.createDirectory(
            at: temporaryItems,
            withIntermediateDirectories: false,
            attributes: [.posixPermissions: 0o700])
        let known = try makeResidualDirectory(
            in: temporaryItems,
            name: UUID().uuidString,
            files: ["x": Data("x".utf8)])
        let cleaner = RestoreBundleCleaner(
            environment: makeEnvironment(
                parents: [
                    parent(.configuratorDeviceServiceTmp, dataTmp),
                ]))
        let source = try XCTUnwrap(cleaner.scan().candidates.first)
        var unknownKind = source
        unknownKind.kind = .temporaryItemsUnknownProtected
        let unknownItem = await cleaner.deleteSingleAsync(unknownKind)
        XCTAssertEqual(unknownItem.outcome, .refused(.unsafeCandidate))

        var wrongContainer = source
        wrongContainer.containerURL = dataTmp
        let wrongItem = await cleaner.deleteSingleAsync(wrongContainer)
        XCTAssertEqual(wrongItem.outcome, .refused(.unsafeCandidate))
        XCTAssertTrue(FileManager.default.fileExists(atPath: known.path))
    }

    // MARK: - 5. 并发二次触发防重入

    /// 同一清理器在首个后台删除尚未完成时，第二次触发必须被显式拒绝。
    func testConcurrentSecondAsyncDeletionIsRejectedByReentrancyGuard()
        async throws {
        let parentURL = try makeTemporaryDirectory("R1131_11AsyncReentrant")
        let bundle = try makeResidualDirectory(
            in: parentURL,
            name: "restore_bundle_async_reentrant",
            files: ["payload.bin": Data(repeating: 0x7B, count: 2_048)])
        let recorder = RemovalRecorder()
        let releaseGate = recorder.installBlockingGate()
        let cleaner = RestoreBundleCleaner(
            environment: makeEnvironment(
                parents: [parent(.userTemporaryDirectory, parentURL)],
                removeTree: { url, device, inode in
                    recorder.recordStartOnCurrentThread()
                    // 让首个删除停在后台线程，模拟 131 GB 目录树的长时间删除。
                    _ = releaseGate.wait(timeout: .now() + 20)
                    return try RestoreBundleTreeRemoval.remove(
                        at: url,
                        expectedDevice: device,
                        expectedInode: inode)
                }))
        let candidates = cleaner.scan().candidates
        XCTAssertEqual(candidates.count, 1)

        let first = Task { await cleaner.deleteAsync(candidates: candidates) }
        let started = await waitUntil { recorder.startedCount == 1 }
        XCTAssertTrue(started, "首个异步删除必须已在后台开始")

        let second = await cleaner.deleteAsync(candidates: candidates)
        XCTAssertEqual(
            second.items.first?.outcome,
            .refused(.cleanupInProgress),
            "并发二次触发必须被防重入拒绝")
        XCTAssertTrue(second.deletedItems.isEmpty)

        recorder.release()
        let firstReport = await first.value
        XCTAssertEqual(firstReport.deletedItems.count, 1)
        XCTAssertFalse(FileManager.default.fileExists(atPath: bundle.path))
    }

    // MARK: - 6. 清理页异步装配契约（源码检查）

    func testCleanupViewUsesAsyncDeletionWithReentrancyAndProgress() throws {
        let view = try source("RestoreCacheCleanupView.swift")
        // 单删/一键清理必须走异步入口（同一清理器实例 + await）。
        XCTAssertTrue(view.contains("await cleaner.clean(candidates)"))
        XCTAssertTrue(view.contains("Task { @MainActor in"))
        // 防重入状态、进度与刷新互斥。
        XCTAssertTrue(view.contains("isDeleting"))
        XCTAssertTrue(view.contains("guard !isDeleting"))
        XCTAssertTrue(view.contains("isScanning || isDeleting"))
        XCTAssertTrue(view.contains("r11-cache-deleting-progress"))
        XCTAssertTrue(view.contains("后台"))
        // 既有稳定 identifier / 区块契约保持。
        XCTAssertTrue(view.contains("r10-cache-refresh"))
        XCTAssertTrue(view.contains("r10-cache-batch-delete"))
        XCTAssertTrue(view.contains("r10-cache-row-delete-"))
        XCTAssertTrue(view.contains("PrewarmBundleCleanupSection()"))

        let cleaner = try source("RestoreBundleCleaner.swift")
        XCTAssertTrue(cleaner.contains("func deleteAsync("))
        XCTAssertTrue(
            cleaner.contains("candidates: [RestoreBundleCandidate]"))
        XCTAssertTrue(cleaner.contains("func deleteSingleAsync("))
        XCTAssertTrue(
            cleaner.contains("Task.detached(priority: .userInitiated)"))
        XCTAssertTrue(cleaner.contains("case cleanupInProgress"))
        // R11.31.10 全部门禁仍在异步路径复用。
        XCTAssertTrue(cleaner.contains("mra-deep-restore-helper"))
        XCTAssertTrue(cleaner.contains("O_NOFOLLOW"))
        XCTAssertTrue(cleaner.contains("beginDeletionExclusion"))
        XCTAssertTrue(cleaner.contains("leaseHeldIndicator"))
        XCTAssertTrue(cleaner.contains("TemporaryItems"))
    }

    // MARK: - 7. 外置预热盘设置页 UX

    /// 外置盘在线时不得再显示「尚未校验」默认占位（与「在线」矛盾）。
    func testExternalVolumeOnlineNeverShowsUnvalidatedPlaceholder() throws {
        let onlineIdle = ExternalPrewarmStatusPresentation.displayed(
            .idle,
            isExternalVolumeOnline: true)
        XCTAssertEqual(
            onlineIdle,
            .active,
            "在线时应显示已启用/在线校验状态，而不是未校验占位")
        XCTAssertFalse(onlineIdle.statusText.contains("尚未校验"))
        XCTAssertTrue(onlineIdle.statusText.contains("已启用"))

        let offlineIdle = ExternalPrewarmStatusPresentation.displayed(
            .idle,
            isExternalVolumeOnline: false)
        XCTAssertEqual(offlineIdle, .idle)
        XCTAssertTrue(offlineIdle.statusText.contains("尚未校验"))
        XCTAssertFalse(offlineIdle.isSuccess)

        // 校验中/失败状态不被在线状态覆盖（绝不伪造成功）。
        XCTAssertEqual(
            ExternalPrewarmStatusPresentation.displayed(
                .validating,
                isExternalVolumeOnline: true),
            .validating)
        let fallback = ExternalPrewarmValidationStatus.fallback(.markerInvalid)
        XCTAssertEqual(
            ExternalPrewarmStatusPresentation.displayed(
                fallback,
                isExternalVolumeOnline: true),
            fallback)

        // 设置页必须经投影生成状态文案，而不是直接展示原始 `.idle`。
        let view = try source("R11ExternalPrewarmSettingsView.swift")
        XCTAssertTrue(
            view.contains("ExternalPrewarmStatusPresentation.displayed"))
        XCTAssertTrue(view.contains("displayedStatus.statusText"))
    }

    /// 点「使用」成功启用外置盘后，后续新增预热默认写外置盘（仍可手动取消）。
    func testUsingExternalRootAdoptsExternalWritePolicy() async throws {
        let activeDecision = ExternalPrewarmDecision.active(
            try makeExternalRoot())
        XCTAssertTrue(activeDecision.isActive)
        XCTAssertEqual(
            ExternalPrewarmWritePolicyAdoption.writePolicy(
                after: activeDecision),
            .externalNewOnly,
            "成功启用外置盘后必须默认把后续新增预热写外置受管根")
        XCTAssertEqual(
            ExternalPrewarmWritePolicyAdoption.writePolicy(
                after: .fallbackOfficial(.markerInvalid)),
            .internalDefault,
            "校验失败必须保持内置，绝不写入不可用卷")
        XCTAssertEqual(
            ExternalPrewarmWritePolicyAdoption.writePolicy(
                after: .disabled(.disabledByUser)),
            .internalDefault)

        // 底层存储契约不变：仍走既有 UserDefaults key 与枚举。
        let suiteName = "r11-31-11-writepolicy-\(UUID().uuidString)"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suiteName))
        defer { defaults.removePersistentDomain(forName: suiteName) }
        ExternalPrewarmPreferences.saveWritePolicy(
            ExternalPrewarmWritePolicyAdoption.writePolicy(
                after: activeDecision),
            to: defaults)
        XCTAssertEqual(
            ExternalPrewarmPreferences.loadWritePolicy(from: defaults),
            .externalNewOnly)
        ExternalPrewarmPreferences.saveWritePolicy(.internalDefault, to: defaults)
        XCTAssertEqual(
            ExternalPrewarmPreferences.loadWritePolicy(from: defaults),
            .internalDefault,
            "用户手动取消勾选后必须能切回内置")

        // 设置页在“使用”成功分支装配同一策略并显式写盘。
        let view = try source("R11ExternalPrewarmSettingsView.swift")
        XCTAssertTrue(
            view.contains("ExternalPrewarmWritePolicyAdoption.writePolicy"))
        XCTAssertTrue(view.contains("saveWritePolicy"))
        XCTAssertTrue(view.contains("externalWritePolicyRaw = policy.rawValue"))
        XCTAssertTrue(view.contains("externalNewOnly"))
    }

    /// 迁移按钮置灰时必须给出与真实原因一致的可读小字。
    func testMigrationBlockedReasonsExplainDisabledButtonWithVisibleCopy()
        throws {
        let ready = ExternalPrewarmMigrationAvailability.evaluate(
            isExternalVolumeOnline: true,
            isBusy: false,
            isMigrating: false,
            internalPrewarmCount: 2)
        XCTAssertTrue(ready.canMigrate)
        XCTAssertNil(ready.blockedReason)

        let busy = ExternalPrewarmMigrationAvailability.evaluate(
            isExternalVolumeOnline: true,
            isBusy: true,
            isMigrating: false,
            internalPrewarmCount: 2)
        XCTAssertFalse(busy.canMigrate)
        XCTAssertTrue(
            busy.blockedReason?.contains("预热队列或刷机进行中") == true,
            "忙碌原因必须可读：\(busy.blockedReason ?? "nil")")
        XCTAssertTrue(busy.blockedReason?.contains("完成后可点击迁移") == true)

        let migrating = ExternalPrewarmMigrationAvailability.evaluate(
            isExternalVolumeOnline: true,
            isBusy: true,
            isMigrating: true,
            internalPrewarmCount: 2)
        XCTAssertFalse(migrating.canMigrate)
        XCTAssertTrue(migrating.blockedReason?.contains("正在迁移") == true)

        let offline = ExternalPrewarmMigrationAvailability.evaluate(
            isExternalVolumeOnline: false,
            isBusy: false,
            isMigrating: false,
            internalPrewarmCount: 2)
        XCTAssertFalse(offline.canMigrate)
        XCTAssertTrue(
            offline.blockedReason?.contains("不在线") == true,
            "离线原因必须可读：\(offline.blockedReason ?? "nil")")

        let empty = ExternalPrewarmMigrationAvailability.evaluate(
            isExternalVolumeOnline: true,
            isBusy: false,
            isMigrating: false,
            internalPrewarmCount: 0)
        XCTAssertFalse(empty.canMigrate)
        XCTAssertTrue(empty.blockedReason?.contains("没有可迁移") == true)

        // 设置页把置灰原因渲染成按钮下方小字。
        let view = try source("R11ExternalPrewarmSettingsView.swift")
        XCTAssertTrue(
            view.contains("ExternalPrewarmMigrationAvailability.evaluate"))
        XCTAssertTrue(view.contains("migrationAvailability.blockedReason"))
        XCTAssertTrue(
            view.contains("r11-external-prewarm-migrate-blocked"))
        XCTAssertTrue(view.contains("canMigrate"))
    }

    // MARK: - 工具

    private func makeExternalRoot() throws -> ExternalPrewarmRoot {
        let root = try makeTemporaryDirectory("R1131_11ExternalRoot")
        let marker = ExternalPrewarmMarker(
            createdAt: Date(timeIntervalSince1970: 1),
            filesystem: .apfs)
        return ExternalPrewarmRoot(
            url: root,
            filesystem: .apfs,
            mountPoint: root.deletingLastPathComponent().path,
            marker: marker,
            markerPath: ExternalPrewarmStore.markerURL(root).path)
    }
}

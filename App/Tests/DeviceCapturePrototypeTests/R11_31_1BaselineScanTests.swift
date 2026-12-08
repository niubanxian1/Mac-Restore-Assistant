import AppKit
import Foundation
import XCTest

@testable import DeviceCapturePrototype

/// R11.31.1 Track B：
/// - B1「同型号正常刷机参考耗时 00:00」根因修复（三级回退 + 展示层门禁）；
/// - B2 启动时对已挂载外置固件盘补一次一次性零句柄浅扫（刷机避让、幂等）。
///
/// 所有真实副作用均可注入：卷枚举 / 浅扫 / busy / metadata reader / cache
/// 全部使用桩或临时目录，绝不真实挂载卷、绝不扫描真实大目录。
@MainActor
final class R11_31_1BaselineScanTests: XCTestCase {
    private var temporaryRoots: [URL] = []

    override func tearDown() {
        for root in temporaryRoots {
            try? FileManager.default.removeItem(at: root)
        }
        temporaryRoots.removeAll()
        super.tearDown()
    }

    // MARK: - B1-1 耗时回退三级链路

    func testRestoreDurationFallbackChainOnlyAcceptsPositiveValues() {
        let confirmed = Date(timeIntervalSince1970: 1_700_000_000)
        let started = confirmed.addingTimeInterval(10)
        let finished = confirmed.addingTimeInterval(310)

        // 1) 只有 processWallDurationSeconds。
        XCTAssertEqual(
            GoldenBaselineDuration.restoreDuration(
                processWallDurationSeconds: 240,
                finishedAt: nil,
                processStartedAt: nil,
                userConfirmedAt: nil) ?? -1,
            240, accuracy: 0.001)

        // 2) 只有 finishedAt - processStartedAt。
        XCTAssertEqual(
            GoldenBaselineDuration.restoreDuration(
                processWallDurationSeconds: nil,
                finishedAt: finished,
                processStartedAt: started,
                userConfirmedAt: confirmed) ?? -1,
            300, accuracy: 0.001)

        // 3) 只有 finishedAt - userConfirmedAt（真机终态差值缺失时的兜底）。
        XCTAssertEqual(
            GoldenBaselineDuration.restoreDuration(
                processWallDurationSeconds: nil,
                finishedAt: finished,
                processStartedAt: nil,
                userConfirmedAt: confirmed) ?? -1,
            310, accuracy: 0.001)

        // 0 / 非有限值必须被跳过，继续回退到下一级，绝不返回 0。
        XCTAssertEqual(
            GoldenBaselineDuration.restoreDuration(
                processWallDurationSeconds: 0,
                finishedAt: finished,
                processStartedAt: started,
                userConfirmedAt: confirmed) ?? -1,
            300, accuracy: 0.001)
        XCTAssertEqual(
            GoldenBaselineDuration.restoreDuration(
                processWallDurationSeconds: .nan,
                finishedAt: finished,
                processStartedAt: nil,
                userConfirmedAt: confirmed) ?? -1,
            310, accuracy: 0.001)

        // 全部缺失 / 全为 0 / 时间倒挂 → nil（绝不把缺失当成 0 秒）。
        XCTAssertNil(GoldenBaselineDuration.restoreDuration(
            processWallDurationSeconds: nil,
            finishedAt: nil,
            processStartedAt: nil,
            userConfirmedAt: nil))
        XCTAssertNil(GoldenBaselineDuration.restoreDuration(
            processWallDurationSeconds: 0,
            finishedAt: confirmed,
            processStartedAt: confirmed,
            userConfirmedAt: confirmed))
        XCTAssertNil(GoldenBaselineDuration.restoreDuration(
            processWallDurationSeconds: -12,
            finishedAt: confirmed.addingTimeInterval(-5),
            processStartedAt: confirmed,
            userConfirmedAt: confirmed))
    }

    func testManifestUsesFallbackChainAndNeverWritesZero() throws {
        let sanitizer = GoldenBaselineSanitizer(hostname: "mra-test-host")
        let capturedAt = Date(timeIntervalSince1970: 1_790_000_000)
        let start = Date(timeIntervalSince1970: 1_770_000_000)

        // A) 真机终态 userConfirmed → outcomeConfirmed 差值为 0（同一时间点），
        // 必须回退到 finishedAt - userConfirmedAt = 240，而不是写 0。
        let zeroGapTask = makeSnapshot(
            lifecycle: makeLifecycle(
                userConfirmed: start, outcomeConfirmed: start),
            userConfirmedAt: start,
            finishedAt: start.addingTimeInterval(240))
        let zeroGap = try GoldenBaselinePackageBuilder.build(
            task: zeroGapTask, modelIdentifier: "Mac14,2", tier: .standard,
            records: [], sanitizer: sanitizer, capturedAt: capturedAt)
        XCTAssertEqual(
            try XCTUnwrap(zeroGap.manifest.totalDurationSeconds),
            240, accuracy: 0.001,
            "终态差值缺失时必须回退 finishedAt - userConfirmedAt")

        // B) 只有 processWallDurationSeconds：优先使用进程墙钟。
        let wallTask = makeSnapshot(
            lifecycle: makeLifecycle(
                userConfirmed: start, outcomeConfirmed: start,
                processWallSeconds: 180),
            userConfirmedAt: start,
            finishedAt: start.addingTimeInterval(240))
        let wall = try GoldenBaselinePackageBuilder.build(
            task: wallTask, modelIdentifier: "Mac14,2", tier: .standard,
            records: [], sanitizer: sanitizer, capturedAt: capturedAt)
        XCTAssertEqual(
            try XCTUnwrap(wall.manifest.totalDurationSeconds),
            180, accuracy: 0.001)

        // C) 全部缺失：manifest 必须写 null，绝不写 0。
        let missingTask = makeSnapshot(
            lifecycle: makeLifecycle(
                userConfirmed: start, outcomeConfirmed: start),
            userConfirmedAt: start,
            finishedAt: nil)
        let missing = try GoldenBaselinePackageBuilder.build(
            task: missingTask, modelIdentifier: "Mac14,2", tier: .standard,
            records: [], sanitizer: sanitizer, capturedAt: capturedAt)
        XCTAssertNil(missing.manifest.totalDurationSeconds)
        let contents = try missing.fileContents()
        let manifestText = try XCTUnwrap(contents["manifest.json"])
        let object = try XCTUnwrap(
            try JSONSerialization.jsonObject(
                with: Data(manifestText.utf8)) as? [String: Any])
        XCTAssertTrue(
            object["totalDurationSeconds"] is NSNull,
            "缺失耗时必须显式写 null：\(manifestText)")
        XCTAssertFalse(
            manifestText.contains("\"totalDurationSeconds\" : 0"),
            "manifest 绝不写 0 秒：\(manifestText)")
        XCTAssertFalse(
            manifestText.contains("\"totalDurationSeconds\" : 0.0"))
    }

    func testStoreDiffSummaryUsesProcessWallFallbackInsteadOfZero() throws {
        let store = try makeStore()
        try store.installFixtureBaseline(modelIdentifier: "Mac14,2")
        let start = Date(timeIntervalSince1970: 1_770_000_000)
        let task = makeSnapshot(
            model: "Mac14,2",
            outcome: .failure,
            lifecycle: makeLifecycle(
                userConfirmed: start, outcomeConfirmed: start,
                processWallSeconds: 120),
            userConfirmedAt: start,
            finishedAt: start.addingTimeInterval(300))
        store.handleTerminalTask(task)
        let diff = try XCTUnwrap(store.lastDiffSummary)
        XCTAssertEqual(
            try XCTUnwrap(diff.actualDurationSeconds), 120, accuracy: 0.001,
            "差异摘要必须复用同一三级回退，不得因终态差值为 0 而写 0")
        XCTAssertEqual(try XCTUnwrap(diff.expectedDurationSeconds), 264,
                       accuracy: 0.001)
    }

    // MARK: - B1-2 展示层：nil / 0 绝不显示 00:00

    func testListAndDiffDisplayOmitZeroDuration() {
        // 设置列表：nil / 0 / 负数显示 —，正数正常显示。
        XCTAssertEqual(GoldenBaselineDuration.listDisplayText(for: nil), "—")
        XCTAssertEqual(GoldenBaselineDuration.listDisplayText(for: 0), "—")
        XCTAssertEqual(GoldenBaselineDuration.listDisplayText(for: -30), "—")
        XCTAssertEqual(GoldenBaselineDuration.listDisplayText(for: 264), "04:24")

        let nilItem = makeListItem(totalDurationSeconds: nil)
        let zeroItem = makeListItem(totalDurationSeconds: 0)
        let positiveItem = makeListItem(totalDurationSeconds: 264)
        XCTAssertEqual(nilItem.baselineDurationDisplayText, "—")
        XCTAssertEqual(zeroItem.baselineDurationDisplayText, "—")
        XCTAssertNotEqual(zeroItem.baselineDurationDisplayText, "00:00")
        XCTAssertEqual(positiveItem.baselineDurationDisplayText, "04:24")

        // 差异卡：无正数基准耗时时省略「正常耗时 / 本次偏差」。
        let noBaseline = makeDiff(expected: nil, actual: 188)
        XCTAssertFalse(noBaseline.displayLines.contains {
            $0.contains("正常耗时")
        })
        XCTAssertNil(noBaseline.durationDeltaSeconds)
        let zeroBaseline = makeDiff(expected: 0, actual: 188)
        XCTAssertFalse(zeroBaseline.displayLines.contains {
            $0.contains("正常耗时")
        })
        XCTAssertFalse(zeroBaseline.displayLines.contains {
            $0.contains("00:00")
        })
        let positiveBaseline = makeDiff(expected: 264, actual: 188)
        XCTAssertTrue(positiveBaseline.displayLines.contains {
            $0.contains("正常耗时：04:24")
        })
        XCTAssertTrue(positiveBaseline.displayLines.contains {
            $0.contains("本次偏差")
        })
        XCTAssertEqual(positiveBaseline.durationDeltaSeconds ?? 0, -76,
                       accuracy: 0.001)
    }

    // MARK: - B2-1 启动浅扫：过滤 / 深度 / 零 watcher

    func testStartupScanScansEligibleMountedVolumesOnceWithoutWatchers()
        async throws {
        let base = try makeBase()
        let home = try makeDirectory(base.appendingPathComponent("Home"))
        let volumes = try makeDirectory(
            base.appendingPathComponent("Volumes"))
        let eligible = try makeDirectory(
            volumes.appendingPathComponent("FirmwareUSB"))
        let network = try makeDirectory(
            volumes.appendingPathComponent("NetworkShare"))
        let readOnly = try makeDirectory(
            volumes.appendingPathComponent("ReadOnlyDMG"))
        let timeMachine = try makeDirectory(
            volumes.appendingPathComponent("TimeMachine"))
        let hidden = try makeDirectory(
            volumes.appendingPathComponent(".HiddenVolume"))
        try Data("tm".utf8).write(
            to: timeMachine.appendingPathComponent("Backups.backupdb"))

        // R11.31.5 P2-2：深度 ≤ 3 的目录树：Root / A / A/B / A/B/C 内 IPSW
        // 可见；系统、隐藏目录内的 IPSW 必须被过滤。
        let rootIPSW = eligible.appendingPathComponent("Root.ipsw")
        try Data("ipsw".utf8).write(to: rootIPSW)
        let a = try makeDirectory(eligible.appendingPathComponent("A"))
        let shallowIPSW = a.appendingPathComponent("Shallow.ipsw")
        try Data("ipsw".utf8).write(to: shallowIPSW)
        let ab = try makeDirectory(a.appendingPathComponent("B"))
        let deepIPSW = ab.appendingPathComponent("Deep.ipsw")
        try Data("ipsw".utf8).write(to: deepIPSW)
        let abc = try makeDirectory(ab.appendingPathComponent("C"))
        try Data("ipsw".utf8).write(
            to: abc.appendingPathComponent("TooDeep.ipsw"))
        let spotlight = try makeDirectory(
            eligible.appendingPathComponent(".Spotlight-V100"))
        try Data("ipsw".utf8).write(
            to: spotlight.appendingPathComponent("Spotlight.ipsw"))
        let system = try makeDirectory(eligible.appendingPathComponent("System"))
        try Data("ipsw".utf8).write(
            to: system.appendingPathComponent("System.ipsw"))

        let recorder = R11311BScanRecorder()
        let monitor = makeMonitor(base: base, home: home)
        defer { monitor.stop() }
        monitor.mountedVolumeRootsProvider = {
            [eligible, network, readOnly, timeMachine, hidden]
        }
        let valuesByVolume: [String: FirmwareVolumeResourceValues] = [
            "FirmwareUSB": FirmwareVolumeResourceValues(
                isLocal: true, isReadOnly: false,
                volumeName: "FirmwareUSB", totalCapacity: 128_000_000_000),
            "NetworkShare": FirmwareVolumeResourceValues(
                isLocal: false, isReadOnly: false,
                volumeName: "NetworkShare", totalCapacity: 0),
            "ReadOnlyDMG": FirmwareVolumeResourceValues(
                isLocal: true, isReadOnly: true,
                volumeName: "ReadOnlyDMG", totalCapacity: 0),
            "TimeMachine": FirmwareVolumeResourceValues(
                isLocal: true, isReadOnly: false,
                volumeName: "Backups", totalCapacity: 0),
            ".HiddenVolume": FirmwareVolumeResourceValues(
                isLocal: true, isReadOnly: false,
                volumeName: ".HiddenVolume", totalCapacity: 0),
        ]
        monitor.externalVolumeEligibilityProvider = { volume in
            guard let values = valuesByVolume[volume.lastPathComponent]
            else { return false }
            return ExternalVolumeScanPolicy.isEligibleVolume(
                volume,
                values: values,
                rootContains: { url, marker in
                    url.lastPathComponent == "TimeMachine"
                        && marker == "Backups.backupdb"
                })
        }
        monitor.externalVolumeScanner = { volumeRoot in
            recorder.recordScan(volumeRoot)
            return ExternalVolumeShallowScanner.scan(
                volumeRoot: volumeRoot,
                forbiddenPath: { _ in false })
        }
        monitor.watcherRootsDidUpdateRecorder = { roots, _ in
            recorder.recordWatcherRoots(roots)
        }
        let scanned = expectation(description: "startup shallow scan")
        monitor.onExternalVolumeScanned = { volume, urls in
            recorder.recordScannedCallback(volume: volume, urls: urls)
            if !urls.isEmpty { scanned.fulfill() }
        }

        monitor.start(roots: [])
        await fulfillment(of: [scanned], timeout: 5)

        // 只扫描通过 R11.31 过滤规则的卷；网络 / 只读 / TM / 隐藏卷一律跳过。
        XCTAssertEqual(recorder.scanVolumeNames, ["FirmwareUSB"])
        let result = try XCTUnwrap(
            monitor.externalVolumeScanResult(for: eligible))
        let names = Set(result.map(\.lastPathComponent))
        XCTAssertEqual(
            names,
            ["Root.ipsw", "Shallow.ipsw", "Deep.ipsw", "TooDeep.ipsw"],
            "R11.31.5 起允许根目录 + 最多 3 层子目录")
        XCTAssertTrue(names.contains("TooDeep.ipsw"))
        XCTAssertFalse(names.contains("Spotlight.ipsw"))
        XCTAssertFalse(names.contains("System.ipsw"))

        XCTAssertEqual(monitor.startupExternalVolumeScanCount, 1)
        XCTAssertEqual(recorder.scannedCallbackVolumes, ["FirmwareUSB"])

        // 同一条启动浅扫管线复用 R11.31 硬上限：条目封顶后立刻截断。
        let cappedRecorder = R11311BScanRecorder()
        let cappedMonitor = makeMonitor(base: base, home: home)
        defer { cappedMonitor.stop() }
        cappedMonitor.mountedVolumeRootsProvider = { [eligible] }
        cappedMonitor.externalVolumeEligibilityProvider = { _ in true }
        cappedMonitor.externalVolumeScanner = { volumeRoot in
            let result = ExternalVolumeShallowScanner.scan(
                volumeRoot: volumeRoot,
                limits: ExternalVolumeShallowScanLimits(
                    maximumDepth: 2,
                    maximumEntries: 3,
                    maximumIPSWs: 1_024),
                forbiddenPath: { _ in false })
            cappedRecorder.recordScan(volumeRoot)
            cappedRecorder.recordScanResult(result)
            return result
        }
        let cappedScanned = expectation(description: "capped startup scan")
        cappedMonitor.onExternalVolumeScanned = { _, _ in
            cappedScanned.fulfill()
        }
        cappedMonitor.start(roots: [])
        await fulfillment(of: [cappedScanned], timeout: 5)
        XCTAssertEqual(cappedMonitor.startupExternalVolumeScanCount, 1)
        XCTAssertTrue(cappedRecorder.lastScanTruncated,
                      "启动浅扫必须遵守条目硬上限并标记截断")
        XCTAssertEqual(cappedRecorder.lastVisitedEntryCount, 3)
        XCTAssertLessThanOrEqual(
            cappedMonitor.externalVolumeScanResult(for: eligible)?.count ?? 0,
            3)

        // 幂等：updateRoots / 再次补跑 / 前台自愈都不得触发第二次启动浅扫。
        monitor.updateRoots([home])
        monitor.runDeferredStartupExternalVolumeScanIfNeeded()
        try await Task.sleep(nanoseconds: 120_000_000)
        XCTAssertEqual(recorder.scanCount, 1,
                       "启动浅扫只允许执行一次")
        XCTAssertEqual(monitor.startupExternalVolumeScanCount, 1)

        // 零 watcher / 零 O_EVTONLY：任何兜底监听根都不得包含外置卷。
        let eligiblePath = eligible.standardizedFileURL.path
        let watchedPaths = recorder.watcherRoots.flatMap { $0 }
            .map(\.standardizedFileURL.path)
        XCTAssertFalse(watchedPaths.contains {
            $0 == eligiblePath || $0.hasPrefix(eligiblePath + "/")
        }, "外置卷绝不注册 DispatchSource watcher（零 O_EVTONLY）")

        // 扫描完成后枚举器 / 任务必须全部释放。
        XCTAssertEqual(monitor.externalVolumeScanInFlightCount, 0)
        XCTAssertEqual(monitor.externalVolumeScanTaskCount, 0)
    }

    // MARK: - B2-2 启动浅扫写入指纹缓存

    func testStartupScanWritesFingerprintCacheThroughHydration() async throws {
        let base = try makeBase()
        let home = try makeDirectory(base.appendingPathComponent("Home"))
        let volume = try makeDirectory(
            base.appendingPathComponent("Volumes/FirmwareUSB"))
        let first = volume.appendingPathComponent("Root.ipsw")
        try Data("ipsw-one".utf8).write(to: first)
        let sub = try makeDirectory(volume.appendingPathComponent("Sub"))
        let second = sub.appendingPathComponent("Nested.ipsw")
        try Data("ipsw-two".utf8).write(to: second)

        let recorder = R11311BScanRecorder()
        let monitor = makeMonitor(base: base, home: home)
        defer { monitor.stop() }
        monitor.mountedVolumeRootsProvider = { [volume] }
        monitor.externalVolumeEligibilityProvider = { _ in true }
        monitor.externalVolumeScanner = { volumeRoot in
            recorder.recordScan(volumeRoot)
            return ExternalVolumeShallowScanner.scan(
                volumeRoot: volumeRoot,
                forbiddenPath: { _ in false })
        }

        let spy = R11311BMetadataReadSpy(metadata: makeMetadata())
        let cache = IPSWIndexCache(
            directory: base.appendingPathComponent("cache"))
        let service = FirmwareIndexMetadataService(
            cache: cache, metadataReader: spy.read)
        let hydrated = expectation(description: "hydration writes cache")
        hydrated.expectedFulfillmentCount = 2
        hydrated.assertForOverFulfill = true
        service.onMetadataHydrated = { _ in hydrated.fulfill() }
        monitor.onExternalVolumeScanned = { scannedVolume, urls in
            recorder.recordScannedCallback(
                volume: scannedVolume, urls: urls)
            for url in urls {
                _ = service.previewItem(
                    for: url, volumeRoot: scannedVolume)
            }
        }

        monitor.start(roots: [])
        await fulfillment(of: [hydrated], timeout: 5)
        await service.waitForIdle()

        XCTAssertEqual(recorder.scanCount, 1)
        XCTAssertEqual(cache.entryCount, 2, "启动浅扫结果必须写入指纹缓存")
        XCTAssertEqual(spy.callCount, 2, "每个路径只允许一次 metadata 解压")
        XCTAssertEqual(monitor.externalVolumeScanInFlightCount, 0)
        XCTAssertEqual(monitor.externalVolumeScanTaskCount, 0)
    }

    // MARK: - B2-3 刷机 busy 延后、空闲补跑且只跑一次

    func testStartupScanDefersWhileBusyAndRunsOnceWhenIdle() async throws {
        let base = try makeBase()
        let home = try makeDirectory(base.appendingPathComponent("Home"))
        let volume = try makeDirectory(
            base.appendingPathComponent("Volumes/FirmwareUSB"))
        let recorder = R11311BScanRecorder()
        let monitor = makeMonitor(base: base, home: home)
        defer { monitor.stop() }
        var restoreBusy = true
        monitor.startupVolumeScanBusyProvider = { restoreBusy }
        monitor.mountedVolumeRootsProvider = { [volume] }
        monitor.externalVolumeEligibilityProvider = { _ in true }
        monitor.externalVolumeScanner = { volumeRoot in
            recorder.recordScan(volumeRoot)
            return ExternalVolumeShallowScanResult.empty(
                volumeRoot: volumeRoot)
        }
        monitor.watcherRootsDidUpdateRecorder = { roots, _ in
            recorder.recordWatcherRoots(roots)
        }
        let scanned = expectation(description: "deferred startup scan")
        monitor.onExternalVolumeScanned = { scannedVolume, urls in
            recorder.recordScannedCallback(
                volume: scannedVolume, urls: urls)
            scanned.fulfill()
        }

        monitor.start(roots: [])
        // 刷机 / 诊断 busy：绝不扫盘，只置延后标记。
        try await Task.sleep(nanoseconds: 120_000_000)
        XCTAssertEqual(recorder.scanCount, 0, "busy 期间绝不执行启动浅扫")
        XCTAssertEqual(monitor.startupExternalVolumeScanCount, 0)
        XCTAssertTrue(monitor.hasPendingStartupExternalVolumeScan)

        let watcherCallsBeforeIdle = recorder.watcherUpdateCount
        restoreBusy = false
        monitor.runDeferredStartupExternalVolumeScanIfNeeded()
        await fulfillment(of: [scanned], timeout: 5)

        XCTAssertEqual(recorder.scanCount, 1, "空闲后必须补跑一次启动浅扫")
        XCTAssertEqual(monitor.startupExternalVolumeScanCount, 1)
        XCTAssertFalse(monitor.hasPendingStartupExternalVolumeScan)
        XCTAssertEqual(
            recorder.watcherUpdateCount, watcherCallsBeforeIdle,
            "启动浅扫绝不注册任何 watcher（零 O_EVTONLY）")

        // 再次补跑 / updateRoots / pause-resume 都不得重复浅扫。
        monitor.runDeferredStartupExternalVolumeScanIfNeeded()
        monitor.updateRoots([home])
        monitor.pause()
        monitor.resume()
        try await Task.sleep(nanoseconds: 150_000_000)
        XCTAssertEqual(recorder.scanCount, 1,
                       "启动浅扫在幂等 guard 下只跑一次")
        XCTAssertEqual(monitor.startupExternalVolumeScanCount, 1)
    }

    // MARK: - B2-4 启动浅扫与 mount 事件管线去重

    func testStartupScanAndMountEventShareSingleScanAndSingleRead()
        async throws {
        let base = try makeBase()
        let home = try makeDirectory(base.appendingPathComponent("Home"))
        let volume = try makeDirectory(
            base.appendingPathComponent("Volumes/FirmwareUSB"))
        let ipsw = volume.appendingPathComponent("UniversalMac.ipsw")
        try Data("ipsw".utf8).write(to: ipsw)

        let recorder = R11311BScanRecorder()
        let center = NotificationCenter()
        let monitor = makeMonitor(base: base, home: home, center: center)
        defer { monitor.stop() }
        monitor.mountedVolumeRootsProvider = { [volume] }
        monitor.externalVolumeEligibilityProvider = { _ in true }
        monitor.externalVolumeScanner = { volumeRoot in
            recorder.recordScan(volumeRoot)
            return ExternalVolumeShallowScanner.scan(
                volumeRoot: volumeRoot,
                forbiddenPath: { _ in false })
        }
        let spy = R11311BMetadataReadSpy(metadata: makeMetadata())
        let cache = IPSWIndexCache(
            directory: base.appendingPathComponent("cache"))
        let service = FirmwareIndexMetadataService(
            cache: cache, metadataReader: spy.read)
        let hydrated = expectation(description: "startup hydration")
        service.onMetadataHydrated = { _ in hydrated.fulfill() }
        monitor.onExternalVolumeScanned = { scannedVolume, urls in
            recorder.recordScannedCallback(
                volume: scannedVolume, urls: urls)
            for url in urls {
                _ = service.previewItem(
                    for: url, volumeRoot: scannedVolume)
            }
        }
        let mountedRefresh = expectation(description: "mount refresh")
        monitor.onRefreshNeeded = { [weak monitor] in
            if monitor?.lastRefreshReason == "mount" {
                mountedRefresh.fulfill()
            }
        }

        monitor.start(roots: [])
        await fulfillment(of: [hydrated], timeout: 5)
        await service.waitForIdle()
        XCTAssertEqual(recorder.scanCount, 1)
        XCTAssertEqual(cache.entryCount, 1)
        XCTAssertEqual(spy.callCount, 1)

        // 启动浅扫已完成该卷；随后的 didMount 事件不得重复扫描/解压。
        center.post(
            name: NSWorkspace.didMountNotification,
            object: nil,
            userInfo: [NSWorkspace.volumeURLUserInfoKey: volume])
        await fulfillment(of: [mountedRefresh], timeout: 5)
        // 同一路径再次进入补读队列也必须命中去重（同一路径只解压一次）。
        _ = service.previewItem(for: ipsw, volumeRoot: volume)
        await service.waitForIdle()

        XCTAssertEqual(recorder.scanCount, 1,
                       "启动浅扫与 mount 事件必须共用同一次卷扫描")
        XCTAssertEqual(recorder.scannedCallbackVolumes, ["FirmwareUSB"],
                       "同一路径只允许一次固件库刷新回调")
        XCTAssertEqual(spy.callCount, 1,
                       "同一路径只允许解压一次 metadata")
        XCTAssertEqual(cache.entryCount, 1)
    }

    // MARK: - Fixtures

    private func makeBase() throws -> URL {
        let base = FileManager.default.temporaryDirectory
            .appendingPathComponent(
                "R11311BS-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(
            at: base, withIntermediateDirectories: true)
        temporaryRoots.append(base)
        return base
    }

    private func makeDirectory(_ url: URL) throws -> URL {
        try FileManager.default.createDirectory(
            at: url, withIntermediateDirectories: true)
        return url
    }

    private func makeMonitor(
        base: URL,
        home: URL,
        center: NotificationCenter = NotificationCenter()
    ) -> FirmwareRealtimeMonitor {
        let stub = R11311BSpotlightStub()
        let monitor = FirmwareRealtimeMonitor(
            debounceInterval: 0.05,
            home: home,
            workspaceCenter: center)
        monitor.metadataObserverFactory = { stub }
        monitor.spotlightIndexDisabledProvider = { _ in nil }
        return monitor
    }

    private func makeStore() throws -> GoldenBaselineStore {
        GoldenBaselineStore(
            localRoot: try makeBase(),
            builtinRoot: try makeBase(),
            sanitizer: GoldenBaselineSanitizer(hostname: "mra-test-host"),
            now: { Date(timeIntervalSince1970: 1_780_000_000) })
    }

    private func makeLifecycle(
        userConfirmed: Date,
        outcomeConfirmed: Date?,
        processWallSeconds: TimeInterval? = nil
    ) -> RestoreLifecycleTimes {
        var times = RestoreLifecycleTimes(
            userConfirmed: RestoreLifecycleTimePoint(
                wallTime: userConfirmed, monotonicNanoseconds: 1_000_000_000))
        if let outcomeConfirmed {
            times.outcomeConfirmed = RestoreLifecycleTimePoint(
                wallTime: outcomeConfirmed,
                monotonicNanoseconds: 3_000_000_000)
        }
        if let processWallSeconds {
            let startNs: UInt64 = 2_000_000_000
            times.processLaunched = RestoreLifecycleTimePoint(
                wallTime: userConfirmed,
                monotonicNanoseconds: startNs)
            times.processExited = RestoreLifecycleTimePoint(
                wallTime: userConfirmed.addingTimeInterval(processWallSeconds),
                monotonicNanoseconds: startNs
                    + UInt64((processWallSeconds * 1_000_000_000).rounded()))
        }
        return times
    }

    private func makeSnapshot(
        attemptID: UUID = UUID(),
        model: String = "Mac14,2",
        outcome: RestoreOutcome = .success,
        lifecycle: RestoreLifecycleTimes,
        userConfirmedAt: Date,
        processStartedAt: Date? = nil,
        finishedAt: Date?
    ) -> RestoreTaskSnapshot {
        var snapshot = RestoreTaskSnapshot(
            id: attemptID, attemptID: attemptID,
            target: RestoreTarget(
                ecid: 0x0012682E0CFB401E,
                canonicalHex: "0012682E0CFB401E",
                productType: model, deviceClass: "MacBookAir10,1",
                boardID: 0x24, chipID: 0x6001, locationID: "00100000",
                connectionGeneration: 1, portKey: "port-a",
                portDisplayName: "左侧上方", mode: .dfu,
                displayName: "MacBook Air"),
            ipswURL: URL(fileURLWithPath: "/tmp/\(model).ipsw"),
            ipswIdentity: nil, firmwareLibraryEntryID: nil,
            buildManifestSHA256: "", wholeFileSHA256: nil,
            rawOutputDirectory: nil, metadata: nil,
            compatibility: HardwareCompatibility(
                status: .unverified, message: ""),
            rlmStatus: .notRequested, rlmOwnership: .notRequested,
            rlmFinalizedAt: nil, rlmDrainDurationSeconds: nil,
            rlmRawLogURL: nil,
            rawPersistencePolicy: RestoreRawPersistencePolicy(
                autoSaveDefault: false, saveThisRun: false,
                destinationDirectory: "", autoMonitorEnabled: false,
                spaceWarningThresholdBytes: nil, retentionPolicy: "none"),
            rawEvidenceStatus: .notRequested,
            lifecycle: lifecycle,
            attemptStage: .outcomeConfirmed,
            userConfirmedAt: userConfirmedAt, phase: .terminal,
            outcome: outcome,
            stepText: "正在写入系统镜像（ASR 42%）",
            failureText: outcome == .success
                ? "" : "ASR restore failed: input/output error")
        snapshot.processStartedAt = processStartedAt
        snapshot.finishedAt = finishedAt
        return snapshot
    }

    private func makeListItem(
        totalDurationSeconds: TimeInterval?
    ) -> GoldenBaselineListItem {
        GoldenBaselineListItem(
            modelIdentifier: "Mac14,2",
            tier: .standard,
            source: .local,
            productVersion: "26.0.1",
            productBuild: "24A348",
            totalDurationSeconds: totalDurationSeconds,
            capturedAt: Date(timeIntervalSince1970: 1_780_000_000),
            logScope: .memoryTail,
            directoryURL: URL(fileURLWithPath: "/tmp/baseline"))
    }

    private func makeDiff(
        expected: TimeInterval?,
        actual: TimeInterval?
    ) -> BaselineDiffSummary {
        BaselineDiffSummary(
            modelIdentifier: "Mac14,2",
            tier: .standard,
            lastPassedMilestone: "已收到 Apple TSS 签名响应",
            interruptionMilestone: "正在写入系统镜像（ASR 42%）",
            expectedNextStep: "正在封印系统卷",
            actualDurationSeconds: actual,
            expectedDurationSeconds: expected,
            failureText: "ASR restore failed: input/output error")
    }

    private func makeMetadata(
        version: String = "27.0",
        build: String = "26A428"
    ) -> IPSWMetadata {
        IPSWMetadata(
            productTypes: ["Mac14,2"],
            identities: [
                IPSWBuildIdentity(
                    deviceClass: "j413ap", boardID: 0x24, chipID: 0x8132)
            ],
            productVersion: version,
            productBuild: build)
    }
}

// MARK: - Test doubles

private final class R11311BScanRecorder: @unchecked Sendable {
    private let lock = NSLock()
    private var scanVolumePaths: [String] = []
    private var scannedVolumes: [String] = []
    private var watcherRootUpdates: [[URL]] = []
    private var lastScanTruncatedFlag = false
    private var lastScanVisitedEntryCount = 0

    func recordScan(_ volumeRoot: URL) {
        lock.lock()
        defer { lock.unlock() }
        scanVolumePaths.append(
            volumeRoot.resolvingSymlinksInPath().standardizedFileURL.path)
    }

    func recordScannedCallback(volume: URL, urls: [URL]) {
        lock.lock()
        defer { lock.unlock() }
        // 只记录非空浅扫结果；空数组是卸载 / 清空回调，不参与去重断言。
        guard !urls.isEmpty,
              !scannedVolumes.contains(volume.lastPathComponent) else {
            return
        }
        scannedVolumes.append(volume.lastPathComponent)
    }

    func recordWatcherRoots(_ roots: [URL]) {
        lock.lock()
        defer { lock.unlock() }
        watcherRootUpdates.append(roots)
    }

    func recordScanResult(_ result: ExternalVolumeShallowScanResult) {
        lock.lock()
        defer { lock.unlock() }
        lastScanTruncatedFlag = result.truncated
        lastScanVisitedEntryCount = result.visitedEntryCount
    }

    var scanCount: Int {
        lock.lock()
        defer { lock.unlock() }
        return scanVolumePaths.count
    }

    var scanVolumeNames: [String] {
        lock.lock()
        defer { lock.unlock() }
        return scanVolumePaths.map {
            URL(fileURLWithPath: $0).lastPathComponent
        }
    }

    var scannedCallbackVolumes: [String] {
        lock.lock()
        defer { lock.unlock() }
        return scannedVolumes
    }

    var watcherRoots: [[URL]] {
        lock.lock()
        defer { lock.unlock() }
        return watcherRootUpdates
    }

    var watcherUpdateCount: Int {
        lock.lock()
        defer { lock.unlock() }
        return watcherRootUpdates.count
    }

    var lastScanTruncated: Bool {
        lock.lock()
        defer { lock.unlock() }
        return lastScanTruncatedFlag
    }

    var lastVisitedEntryCount: Int {
        lock.lock()
        defer { lock.unlock() }
        return lastScanVisitedEntryCount
    }
}

private final class R11311BMetadataReadSpy: @unchecked Sendable {
    private let lock = NSLock()
    private var count = 0
    private let metadata: IPSWMetadata?

    init(metadata: IPSWMetadata?) {
        self.metadata = metadata
    }

    var callCount: Int {
        lock.lock()
        defer { lock.unlock() }
        return count
    }

    func read(_ url: URL) throws -> IPSWMetadataReadResult {
        lock.lock()
        count += 1
        lock.unlock()
        guard let metadata else {
            return IPSWMetadataReadResult(
                validity: .invalid,
                metadata: nil,
                error: "fixture invalid")
        }
        let identity = try? IPSWMetadataReader.fileIdentity(
            url: url, buildManifestSHA256: "fixture-manifest")
        return IPSWMetadataReadResult(
            validity: .valid,
            metadata: metadata,
            error: nil,
            fileIdentity: identity,
            buildManifestSHA256: "fixture-manifest")
    }
}

@MainActor
private final class R11311BSpotlightStub: FirmwareRealtimeMetadataObserving {
    var onChange: (() -> Void)?

    func start(scopes: [URL]) {}

    func updateScopes(_ scopes: [URL]) {}

    func stop() {}
}

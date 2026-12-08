import AppKit
import Foundation
import XCTest

@testable import DeviceCapturePrototype

/// R11.25-1 固件全局实时追踪与状态自愈。
///
/// 真实 `NSMetadataQuery` 用可注入的事件源桩替代，避免依赖本机 Spotlight
/// 索引状态；目录事件、挂载事件、存储层重定位全部使用临时目录，不触碰
/// 真实固件、不发送任何设备指令。
@MainActor
final class FirmwareRealtimeTrackingR1125Tests: XCTestCase {
    // MARK: - 1. 常驻事件订阅 + 统一防抖

    func testDefaultDebounceAndInitialStateMatchContract() {
        let monitor = FirmwareRealtimeMonitor(
            workspaceCenter: NotificationCenter())
        XCTAssertGreaterThanOrEqual(monitor.debounceInterval, 1.5)
        XCTAssertLessThanOrEqual(monitor.debounceInterval, 2.0)
        XCTAssertEqual(monitor.lastRefreshReason, "none")
        XCTAssertNil(monitor.unindexedVolumeNotice)
        XCTAssertFalse(monitor.isPaused)
        monitor.stop()
    }

    func testSpotlightEventsAreDebouncedIntoSingleRefresh() async throws {
        let harness = try makeHarness()
        defer { harness.cleanup() }
        var reasons: [String] = []
        let refreshed = expectation(description: "spotlight refresh")
        harness.monitor.onRefreshNeeded = { [monitor = harness.monitor] in
            reasons.append(monitor.lastRefreshReason)
            refreshed.fulfill()
        }

        harness.monitor.start(roots: [harness.root])

        XCTAssertEqual(harness.stub.startCount, 1)
        let scopes = try XCTUnwrap(harness.stub.startedScopes.last)
        XCTAssertTrue(scopes.contains {
            $0.standardizedFileURL.path
                == harness.root.standardizedFileURL.path
        })

        // 连续 5 次 Spotlight 事件必须合并为一次防抖刷新。
        for _ in 0..<5 {
            harness.stub.fire()
        }
        await fulfillment(of: [refreshed], timeout: 3)
        try await Task.sleep(nanoseconds: 250_000_000)

        XCTAssertEqual(
            reasons.filter { $0 == "spotlight" }.count,
            1,
            "重复 Spotlight 事件必须合并为一次刷新")
    }

    func testMountAndUnmountNotificationsRecomputeScopesAndRefresh() async throws {
        let harness = try makeHarness()
        defer { harness.cleanup() }
        let volume = harness.base
            .appendingPathComponent("ExternalVolume", isDirectory: true)
        try FileManager.default.createDirectory(
            at: volume,
            withIntermediateDirectories: true)
        var mountedVolumes = [volume]
        harness.monitor.mountedVolumeRootsProvider = { mountedVolumes }
        harness.monitor.start(roots: [harness.root])
        XCTAssertEqual(harness.monitor.lastRefreshReason, "none")

        var reasons: [String] = []
        let mounted = expectation(description: "mount refresh")
        harness.monitor.onRefreshNeeded = { [monitor = harness.monitor] in
            reasons.append(monitor.lastRefreshReason)
            if monitor.lastRefreshReason == "mount" { mounted.fulfill() }
        }
        harness.center.post(
            name: NSWorkspace.didMountNotification,
            object: nil,
            userInfo: [NSWorkspace.volumeURLUserInfoKey: volume])
        await fulfillment(of: [mounted], timeout: 3)

        XCTAssertEqual(reasons.filter { $0 == "mount" }.count, 1)
        XCTAssertTrue(
            harness.stub.updatedScopes.last?.contains {
                $0.standardizedFileURL.path
                    == volume.standardizedFileURL.path
            } == true,
            "插盘后 Spotlight 作用域必须包含新挂载卷")

        mountedVolumes = []
        let unmounted = expectation(description: "unmount refresh")
        harness.monitor.onRefreshNeeded = { [monitor = harness.monitor] in
            reasons.append(monitor.lastRefreshReason)
            if monitor.lastRefreshReason == "unmount" { unmounted.fulfill() }
        }
        harness.center.post(
            name: NSWorkspace.didUnmountNotification,
            object: nil,
            userInfo: [NSWorkspace.volumeURLUserInfoKey: volume])
        await fulfillment(of: [unmounted], timeout: 3)

        XCTAssertEqual(reasons.filter { $0 == "unmount" }.count, 1)
        XCTAssertFalse(
            harness.stub.updatedScopes.last?.contains {
                $0.standardizedFileURL.path
                    == volume.standardizedFileURL.path
            } == true,
            "拔盘后 Spotlight 作用域不得再包含已卸载卷")
    }

    func testDirectoryFallbackRefreshesWhenSpotlightIsUnavailable() async throws {
        let harness = try makeHarness()
        defer { harness.cleanup() }
        var reasons: [String] = []
        let refreshed = expectation(description: "dispatch source fallback")
        harness.monitor.onRefreshNeeded = { [monitor = harness.monitor] in
            reasons.append(monitor.lastRefreshReason)
            refreshed.fulfill()
        }

        harness.monitor.start(roots: [harness.root])
        XCTAssertGreaterThan(
            harness.monitor.fallbackWatchedDirectoryCount,
            0,
            "DispatchSource 兜底必须实际监听目录")
        try Data("new-firmware".utf8).write(
            to: harness.root.appendingPathComponent("Dropped.ipsw"))

        await fulfillment(of: [refreshed], timeout: 5)
        XCTAssertEqual(reasons.first, "root")
        XCTAssertEqual(harness.monitor.lastRefreshReason, "root")
    }

    func testConfiguredDirectoryWatcherStillDeliversEvents() async throws {
        let base = try temporaryBase()
        defer { try? FileManager.default.removeItem(at: base) }
        let watcher = FirmwareDirectoryWatcher(debounceInterval: 0.15)
        defer { watcher.stop() }
        let changed = expectation(description: "watcher event")
        watcher.onChange = { changed.fulfill() }
        watcher.update(roots: [base])
        XCTAssertEqual(watcher.watchedDirectories.count, 1)
        try Data("watcher".utf8).write(
            to: base.appendingPathComponent("Watched.ipsw"))
        await fulfillment(of: [changed], timeout: 5)
    }

    // MARK: - 2. Restore 挂起 / 恢复

    func testPauseSuppressesEventsAndResumeRescansOnceThenResubscribes() async throws {
        let harness = try makeHarness()
        defer { harness.cleanup() }
        var reasons: [String] = []
        harness.monitor.onRefreshNeeded = { [monitor = harness.monitor] in
            reasons.append(monitor.lastRefreshReason)
        }
        harness.monitor.start(roots: [harness.root])

        harness.monitor.pause()
        XCTAssertTrue(harness.monitor.isPaused)
        XCTAssertGreaterThanOrEqual(harness.stub.stopCount, 1)

        // 挂起期间 Spotlight / 目录事件都不得产生扫盘。
        harness.stub.fire()
        try Data("while-paused".utf8).write(
            to: harness.root.appendingPathComponent("Paused.ipsw"))
        try await Task.sleep(nanoseconds: 300_000_000)
        XCTAssertTrue(reasons.isEmpty, "Restore 挂起期间不得触发任何重扫")

        var resumeCount = 0
        let resumed = expectation(description: "resume rescan")
        harness.monitor.onRefreshNeeded = { [monitor = harness.monitor] in
            reasons.append(monitor.lastRefreshReason)
            if monitor.lastRefreshReason == "foreground" {
                resumeCount += 1
                resumed.fulfill()
            }
        }
        harness.monitor.resume()
        await fulfillment(of: [resumed], timeout: 3)
        try await Task.sleep(nanoseconds: 200_000_000)

        XCTAssertFalse(harness.monitor.isPaused)
        XCTAssertEqual(resumeCount, 1, "resume 只补扫一次")
        XCTAssertGreaterThanOrEqual(
            harness.stub.startCount, 2, "resume 必须恢复 Spotlight 订阅")

        // 恢复后事件重新生效。
        let afterResume = expectation(description: "spotlight after resume")
        harness.monitor.onRefreshNeeded = { [monitor = harness.monitor] in
            if monitor.lastRefreshReason == "spotlight" {
                afterResume.fulfill()
            }
        }
        harness.stub.fire()
        await fulfillment(of: [afterResume], timeout: 3)
        XCTAssertEqual(resumeCount, 1)
    }

    // MARK: - 3. 前台 stat 自愈

    func testForegroundQuickVerifyStatsPathsAndSchedulesSingleRescan() async throws {
        let harness = try makeHarness()
        defer { harness.cleanup() }
        let ipsw = harness.root.appendingPathComponent("Foreground.ipsw")
        try Data("firmware-bytes".utf8).write(to: ipsw)
        let identity = try IPSWMetadataReader.fileIdentity(
            url: ipsw,
            buildManifestSHA256: IPSWMetadataReader.sha256Hex(
                Data("manifest".utf8)))
        let entry = FirmwareLibraryEntry(
            id: UUID(),
            url: ipsw,
            state: .available,
            addedAt: Date(),
            lastSeenAt: Date(),
            fileIdentity: identity,
            metadata: nil,
            validity: .valid,
            errorMessage: nil,
            wholeFileSHA256: nil,
            duplicateEntryIDs: [],
            accessState: nil)

        var reasons: [String] = []
        harness.monitor.onRefreshNeeded = { [monitor = harness.monitor] in
            reasons.append(monitor.lastRefreshReason)
        }
        harness.monitor.start(roots: [harness.root])

        XCTAssertFalse(
            harness.monitor.quickVerifyIndexedPaths([entry]),
            "文件仍在时必须只做 stat 且不触发重扫")
        try await Task.sleep(nanoseconds: 150_000_000)
        XCTAssertFalse(reasons.contains("foreground"))

        var foregroundCount = 0
        let foreground = expectation(description: "foreground rescan")
        harness.monitor.onRefreshNeeded = { [monitor = harness.monitor] in
            reasons.append(monitor.lastRefreshReason)
            if monitor.lastRefreshReason == "foreground" {
                foregroundCount += 1
                foreground.fulfill()
            }
        }
        // 文件被移走 / 删除：前台 stat 自愈应立即判需要重扫。
        try FileManager.default.removeItem(at: ipsw)
        XCTAssertTrue(harness.monitor.quickVerifyIndexedPaths([entry]))
        await fulfillment(of: [foreground], timeout: 3)
        XCTAssertEqual(foregroundCount, 1)

        // 已标记 missing 的条目不参与 stat，避免无意义重扫。
        var missing = entry
        missing.state = .missing
        XCTAssertFalse(harness.monitor.quickVerifyIndexedPaths([missing]))

        // Restore 挂起期间只报告需要重扫，不安排扫盘。
        harness.monitor.pause()
        var pausedPristine = entry
        pausedPristine.state = .available
        XCTAssertTrue(
            harness.monitor.quickVerifyIndexedPaths([pausedPristine]))
        try await Task.sleep(nanoseconds: 200_000_000)
        XCTAssertEqual(foregroundCount, 1)
    }

    // MARK: - 4. 未登记目录拖入 / 移动后同 ID 与偏好

    func testDraggedIntoUnregisteredDirectoryRelocatesEntryAndKeepsPreference() async throws {
        // 注意：`FirmwareLibraryStore` 会按生产安全规则丢弃系统临时目录内的
        // discoveredURLs，因此这条真实发现路径必须使用非临时目录。
        let base = try sharedDiscoveryBase()
        defer { cleanupSharedDiscoveryBase(base) }
        let libraryDirectory = base
            .appendingPathComponent("Library", isDirectory: true)
        let droppedDirectory = base
            .appendingPathComponent("Dropped", isDirectory: true)
        for directory in [libraryDirectory, droppedDirectory] {
            try FileManager.default.createDirectory(
                at: directory,
                withIntermediateDirectories: true)
        }
        let original = libraryDirectory.appendingPathComponent("Firmware.ipsw")
        try Data("dragged-content".utf8).write(to: original)
        let loader = R1125FirmwareMetadataLoader(
            metadata: makeMetadata(version: "27.0", build: "26A428"))
        let store = FirmwareLibraryStore(
            indexURL: base.appendingPathComponent("library.json"),
            metadataLoader: loader.load)

        let initial = try await store.addDirectory(libraryDirectory)
        let entry = try XCTUnwrap(initial.entries.first)
        let reference = FirmwareReference(entry: entry)

        // 用户把 IPSW 拖到未登记的目录并改名；实时监控在事件后把发现到的
        // URL 交给固件库（等价于 Spotlight 结果 -> refresh discoveredURLs）。
        let moved = droppedDirectory.appendingPathComponent("Renamed.ipsw")
        try FileManager.default.moveItem(at: original, to: moved)
        let result = try await store.refresh(discoveredURLs: [moved])

        XCTAssertEqual(result.relocatedEntryIDs, [entry.id])
        XCTAssertEqual(result.entries.count, 1)
        let relocated = try XCTUnwrap(
            result.entries.first { $0.id == entry.id })
        XCTAssertEqual(
            relocated.url.standardizedFileURL,
            moved.standardizedFileURL)
        XCTAssertEqual(relocated.state, .available)

        // 偏好引用不因移动而报废：同一 entryID + 内容身份不变 ⇒ 可用。
        let resolution = await store.revalidateReference(reference)
        XCTAssertEqual(resolution.state, .available)
        XCTAssertEqual(resolution.entry?.id, entry.id)
        XCTAssertEqual(
            resolution.entry?.url.standardizedFileURL,
            moved.standardizedFileURL)
        XCTAssertTrue(resolution.isUsable)
    }

    // MARK: - 5. 拔盘立即离线 / 插盘补扫恢复

    func testUnmountMarksOfflineAndRemountRestoresSameEntry() async throws {
        let base = try temporaryBase()
        defer { try? FileManager.default.removeItem(at: base) }
        let volume = base.appendingPathComponent(
            "Volumes/FirmwareUSB", isDirectory: true)
        try FileManager.default.createDirectory(
            at: volume,
            withIntermediateDirectories: true)
        let ipsw = volume.appendingPathComponent("UniversalMac.ipsw")
        try Data("usb-firmware".utf8).write(to: ipsw)
        let loader = R1125FirmwareMetadataLoader(
            metadata: makeMetadata(version: "27.0", build: "26A428"))
        let store = FirmwareLibraryStore(
            indexURL: base.appendingPathComponent("library.json"),
            metadataLoader: loader.load)
        let initial = try await store.addDirectory(volume)
        let entry = try XCTUnwrap(initial.entries.first)

        let stub = R1125SpotlightStub()
        let center = NotificationCenter()
        let monitor = FirmwareRealtimeMonitor(
            debounceInterval: 0.05,
            home: base.appendingPathComponent("Home", isDirectory: true),
            workspaceCenter: center)
        monitor.metadataObserverFactory = { stub }
        monitor.mountedVolumeRootsProvider = { [volume] }
        monitor.spotlightIndexDisabledProvider = { _ in nil }
        defer { monitor.stop() }
        monitor.start(roots: [])

        let unmounted = expectation(description: "unmount refresh")
        monitor.onRefreshNeeded = { [weak monitor] in
            guard monitor?.lastRefreshReason == "unmount" else { return }
            unmounted.fulfill()
        }
        // 拔盘：卷目录消失（此处用移动到卷外模拟），并收到系统卸载通知。
        let detached = base.appendingPathComponent(
            "DetachedUSB", isDirectory: true)
        try FileManager.default.moveItem(at: volume, to: detached)
        center.post(
            name: NSWorkspace.didUnmountNotification,
            object: nil,
            userInfo: [NSWorkspace.volumeURLUserInfoKey: volume])
        await fulfillment(of: [unmounted], timeout: 3)

        let offline = try await store.refresh()
        XCTAssertEqual(
            offline.entries.first { $0.id == entry.id }?.state,
            .missing,
            "拔盘后同一条目必须立即变为离线而不是消失")

        let mounted = expectation(description: "mount refresh")
        monitor.onRefreshNeeded = { [weak monitor] in
            guard monitor?.lastRefreshReason == "mount" else { return }
            mounted.fulfill()
        }
        monitor.mountedVolumeRootsProvider = { [volume] }
        try FileManager.default.moveItem(at: detached, to: volume)
        center.post(
            name: NSWorkspace.didMountNotification,
            object: nil,
            userInfo: [NSWorkspace.volumeURLUserInfoKey: volume])
        await fulfillment(of: [mounted], timeout: 3)

        let restored = try await store.refresh()
        let restoredEntry = try XCTUnwrap(
            restored.entries.first { $0.id == entry.id })
        XCTAssertEqual(restoredEntry.state, .available)
        XCTAssertEqual(
            restoredEntry.url.standardizedFileURL,
            ipsw.standardizedFileURL,
            "插盘后必须恢复原条目而不是新建一条")
    }

    // MARK: - 6. 多副本 .ambiguous

    func testMultipleCopiesBecomeAmbiguousWithoutAutoSelection() async throws {
        let base = try temporaryBase()
        defer { try? FileManager.default.removeItem(at: base) }
        let originalDirectory = base
            .appendingPathComponent("Original", isDirectory: true)
        let copyA = base.appendingPathComponent("CopyA", isDirectory: true)
        let copyB = base.appendingPathComponent("CopyB", isDirectory: true)
        for directory in [originalDirectory, copyA, copyB] {
            try FileManager.default.createDirectory(
                at: directory,
                withIntermediateDirectories: true)
        }
        let original = originalDirectory.appendingPathComponent("Firmware.ipsw")
        try Data("duplicate-content".utf8).write(to: original)
        let loader = R1125FirmwareMetadataLoader(
            metadata: makeMetadata(version: "27.0", build: "26A428"))
        let store = FirmwareLibraryStore(
            indexURL: base.appendingPathComponent("library.json"),
            metadataLoader: loader.load)
        let initial = try await store.addDirectory(originalDirectory)
        let entryID = try XCTUnwrap(initial.entries.first?.id)

        try FileManager.default.copyItem(
            at: original,
            to: copyA.appendingPathComponent("Firmware.ipsw"))
        try FileManager.default.copyItem(
            at: original,
            to: copyB.appendingPathComponent("Firmware.ipsw"))
        try FileManager.default.removeItem(at: original)

        let result = try await store.refresh(
            additionalDirectories: [copyA, copyB])
        let entries = await store.allEntries()
        let originalEntry = try XCTUnwrap(
            entries.first { $0.id == entryID })

        XCTAssertEqual(result.ambiguousEntryIDs, [entryID])
        XCTAssertEqual(originalEntry.state, .ambiguous)
        XCTAssertFalse(originalEntry.isRestoreEligible)
        XCTAssertEqual(
            originalEntry.url.standardizedFileURL,
            original.standardizedFileURL,
            "多副本时绝不自动选中任何一个副本")
        XCTAssertEqual(
            entries.filter { $0.state == .available }.count,
            2,
            "两份副本仍作为独立条目存在，作为恢复入口")
    }

    // MARK: - 7. 系统目录 / 废纸篓 / iCloud 占位拦截

    func testForbiddenLocationsAndICloudPlaceholdersAreBlocked() async throws {
        XCTAssertTrue(isForbiddenFirmwareDiscoveryRoot(
            URL(fileURLWithPath: "/")))
        for path in ["/System", "/Library", "/private", "/System/Volumes"] {
            XCTAssertTrue(
                isForbiddenFirmwareDiscoveryRoot(
                    URL(fileURLWithPath: path)),
                path)
        }
        for path in [
            "/Users/any/.Trash/UniversalMac.ipsw",
            "/System/Library/CoreServices/UniversalMac.ipsw",
            "/private/var/tmp/UniversalMac.ipsw",
            "/Library/Updates/UniversalMac.ipsw",
        ] {
            XCTAssertTrue(
                isForbiddenFirmwareDiscoveryPath(
                    URL(fileURLWithPath: path)),
                path)
        }
        XCTAssertTrue(isICloudPlaceholderName("UniversalMac.ipsw.icloud"))
        XCTAssertTrue(isIPSWCandidateName("UniversalMac.ipsw.icloud"))

        let base = try temporaryBase()
        defer { try? FileManager.default.removeItem(at: base) }
        let home = base.appendingPathComponent("Home", isDirectory: true)
        try FileManager.default.createDirectory(
            at: home,
            withIntermediateDirectories: true)

        // 作用域展开绝不收系统 / 私有目录。
        let scopes = FirmwareDiscoveryService.expandedRoots(
            [
                URL(fileURLWithPath: "/System"),
                URL(fileURLWithPath: "/Library"),
                URL(fileURLWithPath: "/Users/any/.Trash", isDirectory: true),
            ],
            home: home,
            mountedVolumes: [
                URL(fileURLWithPath: "/System/Volumes/Preboot")
            ])
        XCTAssertFalse(scopes.contains {
            isForbiddenFirmwareDiscoveryRoot($0)
        })
        XCTAssertTrue(scopes.contains {
            $0.standardizedFileURL.path == home.standardizedFileURL.path
        })

        // 实时监控的作用域同样过滤，并继续保留 home。
        let stub = R1125SpotlightStub()
        let monitor = FirmwareRealtimeMonitor(
            debounceInterval: 0.05,
            home: home,
            workspaceCenter: NotificationCenter())
        monitor.metadataObserverFactory = { stub }
        monitor.mountedVolumeRootsProvider = { [] }
        monitor.spotlightIndexDisabledProvider = { _ in nil }
        defer { monitor.stop() }
        monitor.start(roots: [
            URL(fileURLWithPath: "/System"),
            base.appendingPathComponent("Firmware", isDirectory: true),
        ])
        let subscribedScopes = try XCTUnwrap(stub.startedScopes.last)
        XCTAssertFalse(subscribedScopes.contains {
            isForbiddenFirmwareDiscoveryRoot($0)
        })
        XCTAssertTrue(subscribedScopes.contains {
            $0.standardizedFileURL.path == home.standardizedFileURL.path
        })

        // iCloud 占位文件不得作为可恢复固件；系统目录的 discoveredURLs 被丢弃。
        let firmwareDirectory = base.appendingPathComponent(
            "Firmware", isDirectory: true)
        try FileManager.default.createDirectory(
            at: firmwareDirectory,
            withIntermediateDirectories: true)
        let placeholder = firmwareDirectory.appendingPathComponent(
            "UniversalMac.ipsw.icloud")
        try Data("placeholder".utf8).write(to: placeholder)
        let trashDirectory = base.appendingPathComponent(
            ".Trash", isDirectory: true)
        try FileManager.default.createDirectory(
            at: trashDirectory,
            withIntermediateDirectories: true)
        let trashed = trashDirectory.appendingPathComponent("Hidden.ipsw")
        try Data("trashed".utf8).write(to: trashed)

        let loader = R1125FirmwareMetadataLoader(
            metadata: makeMetadata(version: "27.0", build: "26A428"))
        let store = FirmwareLibraryStore(
            indexURL: base.appendingPathComponent("library.json"),
            metadataLoader: loader.load)
        _ = try await store.addDirectory(firmwareDirectory)
        let result = try await store.refresh(discoveredURLs: [
            trashed,
            URL(fileURLWithPath: "/System/Library/CoreServices/Fake.ipsw"),
        ])
        let cloudEntry = try XCTUnwrap(result.entries.first {
            $0.url.standardizedFileURL == placeholder.standardizedFileURL
        })
        XCTAssertEqual(cloudEntry.state, .invalid)
        XCTAssertEqual(cloudEntry.accessState, .cloudNotDownloaded)
        XCTAssertFalse(cloudEntry.isRestoreEligible)
        XCTAssertFalse(result.entries.contains {
            $0.url.lastPathComponent == "Hidden.ipsw"
        })
        XCTAssertFalse(result.entries.contains {
            $0.url.path.contains("/System/")
        })
    }

    // MARK: - 8. 未启用 Spotlight 外置卷提示

    func testUnindexedExternalVolumeRaisesNonBlockingNoticeOnly() async throws {
        let base = try temporaryBase()
        defer { try? FileManager.default.removeItem(at: base) }
        let volumeA = base.appendingPathComponent(
            "VolumeA", isDirectory: true)
        let volumeB = base.appendingPathComponent(
            "VolumeB", isDirectory: true)
        for volume in [volumeA, volumeB] {
            try FileManager.default.createDirectory(
                at: volume,
                withIntermediateDirectories: true)
        }
        var mountedVolumes = [volumeA, volumeB]
        let stub = R1125SpotlightStub()
        let monitor = FirmwareRealtimeMonitor(
            debounceInterval: 0.05,
            home: base.appendingPathComponent("Home", isDirectory: true),
            workspaceCenter: NotificationCenter())
        monitor.metadataObserverFactory = { stub }
        monitor.mountedVolumeRootsProvider = { mountedVolumes }
        monitor.spotlightIndexDisabledProvider = { volume in
            volume.lastPathComponent == "VolumeA"
        }
        defer { monitor.stop() }

        let noticed = expectation(description: "unindexed notice")
        monitor.onUnindexedVolumeNoticeUpdated = { noticed.fulfill() }
        monitor.start(roots: [])
        await fulfillment(of: [noticed], timeout: 3)

        let notice = try XCTUnwrap(monitor.unindexedVolumeNotice)
        XCTAssertTrue(notice.contains("VolumeA"))
        XCTAssertFalse(notice.contains("VolumeB"))

        // 卷未启用索引只是非阻塞提示，监控仍保持可用（回调照常触发）。
        mountedVolumes = [volumeB]
        let cleared = expectation(description: "notice cleared")
        monitor.onUnindexedVolumeNoticeUpdated = { cleared.fulfill() }
        monitor.refreshUnindexedVolumeNotice()
        await fulfillment(of: [cleared], timeout: 3)
        XCTAssertNil(monitor.unindexedVolumeNotice)
    }

    // MARK: - Helpers

    private func makeHarness() throws -> R1125Harness {
        let base = try temporaryBase()
        let root = base.appendingPathComponent("Watched", isDirectory: true)
        let home = base.appendingPathComponent("Home", isDirectory: true)
        for directory in [root, home] {
            try FileManager.default.createDirectory(
                at: directory,
                withIntermediateDirectories: true)
        }
        let stub = R1125SpotlightStub()
        let center = NotificationCenter()
        let monitor = FirmwareRealtimeMonitor(
            debounceInterval: 0.05,
            home: home,
            workspaceCenter: center)
        monitor.metadataObserverFactory = { stub }
        monitor.mountedVolumeRootsProvider = { [] }
        monitor.spotlightIndexDisabledProvider = { _ in nil }
        return R1125Harness(
            base: base,
            root: root,
            home: home,
            stub: stub,
            center: center,
            monitor: monitor)
    }

    private func temporaryBase() throws -> URL {
        let base = FileManager.default.temporaryDirectory
            .appendingPathComponent(
                "FirmwareRealtimeR1125-\(UUID().uuidString)",
                isDirectory: true)
        try FileManager.default.createDirectory(
            at: base,
            withIntermediateDirectories: true)
        return base
    }

    /// 生产发现路径（mdfind -> refresh(discoveredURLs:)）会丢弃系统临时目录，
    /// 因此该场景使用 `/Users/Shared`（生产默认扫描根之一）下的独立临时目录。
    private func sharedDiscoveryBase() throws -> URL {
        let parent = URL(
            fileURLWithPath: "/Users/Shared/MRA_108_UI3_R1125_TEST_SCRATCH",
            isDirectory: true)
        try FileManager.default.createDirectory(
            at: parent,
            withIntermediateDirectories: true)
        let base = parent.appendingPathComponent(
            "R1125-\(UUID().uuidString)",
            isDirectory: true)
        try FileManager.default.createDirectory(
            at: base,
            withIntermediateDirectories: true)
        return base
    }

    private func cleanupSharedDiscoveryBase(_ base: URL) {
        try? FileManager.default.removeItem(at: base)
        let parent = base.deletingLastPathComponent()
        let remaining = try? FileManager.default.contentsOfDirectory(
            atPath: parent.path)
        if remaining?.isEmpty == true {
            try? FileManager.default.removeItem(at: parent)
        }
    }

    private func makeMetadata(
        version: String,
        build: String
    ) -> IPSWMetadata {
        IPSWMetadata(
            productTypes: ["Mac14,2"],
            identities: [
                IPSWBuildIdentity(
                    deviceClass: "j413ap",
                    boardID: 0x24,
                    chipID: 0x8132)
            ],
            productVersion: version,
            productBuild: build)
    }
}

// MARK: - Test doubles

@MainActor
private final class R1125SpotlightStub: FirmwareRealtimeMetadataObserving {
    var onChange: (() -> Void)?
    private(set) var startedScopes: [[URL]] = []
    private(set) var updatedScopes: [[URL]] = []
    private(set) var startCount = 0
    private(set) var stopCount = 0

    func start(scopes: [URL]) {
        startCount += 1
        startedScopes.append(scopes)
    }

    func updateScopes(_ scopes: [URL]) {
        updatedScopes.append(scopes)
    }

    func stop() {
        stopCount += 1
    }

    func fire() {
        onChange?()
    }
}

private final class R1125FirmwareMetadataLoader {
    private let metadata: IPSWMetadata?

    init(metadata: IPSWMetadata?) {
        self.metadata = metadata
    }

    func load(url: URL) throws -> IPSWMetadataReadResult {
        let data = try Data(contentsOf: url)
        guard let metadata else {
            return IPSWMetadataReadResult(
                validity: .invalid,
                metadata: nil,
                error: "No fixture metadata")
        }
        let manifestSHA256 = IPSWMetadataReader.sha256Hex(data)
        let identity = try IPSWMetadataReader.fileIdentity(
            url: url,
            buildManifestSHA256: manifestSHA256)
        return IPSWMetadataReadResult(
            validity: .valid,
            metadata: metadata,
            error: nil,
            fileIdentity: identity,
            buildManifestSHA256: manifestSHA256,
            wholeFileSHA256: nil)
    }
}

private struct R1125Harness {
    let base: URL
    let root: URL
    let home: URL
    let stub: R1125SpotlightStub
    let center: NotificationCenter
    let monitor: FirmwareRealtimeMonitor

    @MainActor
    func cleanup() {
        monitor.stop()
        try? FileManager.default.removeItem(at: base)
    }
}

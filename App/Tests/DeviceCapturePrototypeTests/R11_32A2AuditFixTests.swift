import Foundation
import XCTest
@testable import DeviceCapturePrototype

/// R11.32A2 双审计合并终稿回归测试（Fix 1–7 真行为）。
final class R11_32A2AuditFixTests: XCTestCase {
    private let baseWallTime = Date(timeIntervalSince1970: 1_770_000_000)
    private let baseUptime: TimeInterval = 1_000


    // MARK: - 夹具

    private func temporaryDirectory(_ label: String) throws -> URL {
        let url = FileManager.default.temporaryDirectory
            .appendingPathComponent(
                "R1132A2-\(label)-\(UUID().uuidString)",
                isDirectory: true)
        try FileManager.default.createDirectory(
            at: url, withIntermediateDirectories: true)
        return url
    }

    private func write(_ text: String, to url: URL) throws {
        try Data(text.utf8).write(to: url)
    }

    private func fixtureURL() -> URL {
        URL(fileURLWithPath: #filePath)
            .deletingLastPathComponent()
            .appendingPathComponent(
                "Fixtures/ioreg-applehpm-owner-mac-m1max.txt")
    }

    private func makeLivePort(
        controller: String = "1000005fe",
        portNumber: Int = 1,
        rid: Int = 0,
        portLocation: String? = nil,
        parentPortType: String? = "USB-C"
    ) -> LiveHostPort {
        LiveHostPort(
            controller: controller,
            portNumber: portNumber,
            rid: rid,
            link: HostPortLink(
                portLocation: portLocation,
                parentPortTypeDescription: parentPortType))
    }

    @MainActor
    private func makeModel(
        hostModel: String,
        layout: BuiltInLayout?,
        ports: [PortCalibrationEntry],
        livePorts: [LiveHostPort]
    ) -> DeviceControlModel {
        let document = CalibrationDocument(
            models: [], ports: ports, selectedPort: ports.first?.physicalPort ?? "")
        let store = CalibrationStore(
            testingDocument: document,
            hostModel: hostModel,
            builtInLayout: layout)
        return DeviceControlModel(
            calibration: store,
            livePorts: livePorts,
            startLiveWork: false)
    }

    private func point(_ seconds: TimeInterval) -> RestoreLifecycleTimePoint {
        RestoreLifecycleClock.now(
            wallTime: baseWallTime.addingTimeInterval(seconds),
            systemUptime: baseUptime + seconds)
    }

    private func makeTarget() -> RestoreTarget {
        RestoreTarget(
            ecid: 1, canonicalHex: "0000000000000001",
            productType: "Mac16,8", deviceClass: "j614sap",
            boardID: 4, chipID: 0x6040, locationID: "01100000",
            connectionGeneration: 1, portKey: "port-a",
            portDisplayName: "左侧下方", mode: .dfu,
            displayName: "Mac16,8")
    }

    private func makeTask(
        outcome: RestoreOutcome?,
        finishedAt: Date?
    ) -> RestoreTaskSnapshot {
        let lifecycle = RestoreLifecycleTimes(userConfirmed: point(0))
        var snapshot = RestoreTaskSnapshot(
            id: UUID(), attemptID: UUID(),
            target: makeTarget(),
            ipswURL: URL(fileURLWithPath: "/tmp/x.ipsw"),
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
            attemptStage: outcome == nil ? .processRunning : .completed,
            userConfirmedAt: lifecycle.userConfirmed.wallTime,
            phase: outcome == nil ? .restoreActivityObserved : .terminal,
            outcome: outcome,
            stepText: "")
        snapshot.overallFraction = 1.0
        snapshot.finishedAt = finishedAt
        return snapshot
    }

    // MARK: - Fix 1：RSD 守卫 / 假成功 / 分行

    func testFix1StructuredTerminalFailureJSONNeverResolves() {
        let clock = TestClock(0)
        let guardUnit = RSDDeadWaitGuard(
            configuration: .init(graceSeconds: 0.05),
            nowNanoseconds: { clock.now() })
        XCTAssertEqual(
            guardUnit.ingest("Finished RestoreOS Restore Phase: Successful"),
            .successSignal)
        XCTAssertEqual(
            guardUnit.ingest("Changing state from 'Restoring' to 'Transitioning'"),
            .transitionSignal)
        XCTAssertEqual(
            guardUnit.ingest("RestoreOS mode device disconnected"),
            .graceStarted)
        XCTAssertEqual(
            guardUnit.ingest(
                #"{"event":"terminal","status":"Failed","terminal":true}"#),
            .failureSignal,
            "结构化终态失败 JSON 必须识别为失败")
        clock.advance(seconds: 1)
        XCTAssertEqual(guardUnit.evaluate(), .notTriggered)
        XCTAssertFalse(guardUnit.isCompleted)
    }

    func testFix1BroadFrameworkErrorDoesNotPoisonGuard() {
        let clock = TestClock(0)
        let guardUnit = RSDDeadWaitGuard(
            configuration: .init(graceSeconds: 0.05),
            nowNanoseconds: { clock.now() })
        XCTAssertEqual(
            guardUnit.ingest("framework note error: transient retryable thing"),
            .ignored,
            "非终态 error: 行不得永久毒化守卫")
        XCTAssertEqual(
            guardUnit.ingest("Finished RestoreOS Restore Phase: Successful"),
            .successSignal)
        XCTAssertEqual(
            guardUnit.ingest("Changing state from 'Restoring' to 'Transitioning'"),
            .transitionSignal)
        XCTAssertEqual(
            guardUnit.ingest("Failed to create ecid key for RSD device"),
            .graceStarted)
        clock.advance(seconds: 1)
        XCTAssertEqual(guardUnit.evaluate(), .completed)
    }

    @MainActor
    func testFix1CancelOrFailureTerminalNeverAuthoritativeSuccess() {
        let cancelled = PrewarmEngineRouting.rsdGuardResolution(
            resolved: true,
            cancelRequested: true,
            forcedKillRequested: false,
            terminalStatus: nil)
        XCTAssertFalse(cancelled.authoritative)
        XCTAssertTrue(cancelled.note?.contains("未按成功收口") == true)

        let failed = PrewarmEngineRouting.rsdGuardResolution(
            resolved: true,
            cancelRequested: false,
            forcedKillRequested: false,
            terminalStatus: "Failed")
        XCTAssertFalse(failed.authoritative)
        XCTAssertTrue(failed.note?.contains("未按成功收口") == true)

        let unconfirmed = PrewarmEngineRouting.rsdGuardResolution(
            resolved: true,
            cancelRequested: false,
            forcedKillRequested: false,
            terminalStatus: nil)
        XCTAssertTrue(unconfirmed.authoritative)
        XCTAssertEqual(
            unconfirmed.note,
            "RestoreOS 写入成功，已跳过 RSD 10 分钟等待（终态未由 helper 回调确认）")

        let confirmed = PrewarmEngineRouting.rsdGuardResolution(
            resolved: true,
            cancelRequested: false,
            forcedKillRequested: false,
            terminalStatus: "Successful")
        XCTAssertTrue(confirmed.authoritative)
        XCTAssertEqual(
            confirmed.note, "RestoreOS 写入成功，已跳过 RSD 10 分钟等待")
    }

    @MainActor
    func testFix1GuardResolutionClearsFailureSnapshot() {
        var snapshot = RestoreOutputSnapshot()
        snapshot.sawFailure = true
        snapshot.failureText = "restore failed"
        PrewarmEngineRouting.applyRSDGuardResolution(
            &snapshot, note: "note")
        XCTAssertFalse(snapshot.sawFailure)
        XCTAssertTrue(snapshot.failureText.isEmpty)
        XCTAssertEqual(snapshot.overallFraction, 1.0)
        XCTAssertTrue(snapshot.sawSuccessSummary)
        XCTAssertTrue(snapshot.terminalSummarySeen)
    }

    func testFix1RawLineDecoderSupportsCRLFAndCROnly() {
        let decoder = PrewarmRawLineDecoder()
        XCTAssertEqual(
            decoder.append(
                Data("a\r\nb\rc\nd\n".utf8), stream: .stdout),
            ["a", "b", "c", "d"])
        XCTAssertEqual(
            decoder.append(Data("e\r".utf8), stream: .stdout).count, 0)
        XCTAssertEqual(
            decoder.append(Data("\nf\n".utf8), stream: .stdout),
            ["e", "f"])
    }

    func testFix1DeepSessionBridgeTerminatesOwnChild() async throws {
        let directory = try temporaryDirectory("rsd-bridge")
        defer { try? FileManager.default.removeItem(at: directory) }
        let log = directory.appendingPathComponent("helper.log")
        try write(
            "Finished RestoreOS Restore Phase: Successful\r\n"
                + "Changing state from 'Restoring' to 'Transitioning'\n"
                + "RestoreOS mode device disconnected\n",
            to: log)
        let terminated = expectation(description: "terminateChild")
        let bridge = DeepRestoreRSDGuardBridge(
            logURL: log,
            configuration: .init(graceSeconds: 0.1),
            pollNanoseconds: 20_000_000,
            terminateChild: { terminated.fulfill() })
        // 直接喂入真实日志字节，避免轮询任务在测试结束后继续占用
        // cooperative 线程池（该行为已由生产 session 的 start/finish 覆盖）。
        bridge.ingest(Data(
            "Finished RestoreOS Restore Phase: Successful\r\n"
                .utf8))
        bridge.ingest(Data(
            ("Changing state from 'Restoring' to 'Transitioning'\n"
                + "RestoreOS mode device disconnected\n").utf8))
        await fulfillment(of: [terminated], timeout: 3)
        XCTAssertTrue(bridge.isCompleted)
        bridge.finish()
    }

    // MARK: - Fix 2：MobileDeviceUpdater / 路径白名单 / 租约门禁

    @MainActor
    func testFix2SystemMobileDeviceUpdaterNeverBlocksCleanup() {
        let gate = RestoreBundleCleaner.evaluateProcessGate([
            "/System/Library/PrivateFrameworks/MobileDevice.framework/Versions/A/Resources/MobileDeviceUpdater.app/Contents/MacOS/MobileDeviceUpdater",
        ])
        XCTAssertEqual(gate, .clear)
    }

    @MainActor
    func testFix2ConfiguratorServicePathWhitelist() {
        let appPath = "/Applications/Apple Configurator.app/Contents/MacOS/DeviceService"
        XCTAssertEqual(
            RestoreBundleCleaner.evaluateProcessGate([appPath]),
            .active(names: [appPath]))
        XCTAssertEqual(
            RestoreBundleCleaner.evaluateProcessGate([
                "/usr/libexec/DeviceService",
            ]),
            .clear,
            "同名但不在 Apple Configurator.app 内的进程不得锁死清理")
    }

    @MainActor
    func testFix2OccupancyTerminatorRejectsPathsAndHonorsLeaseGate() async {
        XCTAssertFalse(ConfiguratorOccupancyTerminator
            .isApprovedXPCProcessPath("/tmp/DeviceService"))
        XCTAssertTrue(ConfiguratorOccupancyTerminator
            .isApprovedXPCProcessPath(
                "/Applications/Apple Configurator.app/Contents/MacOS/DeviceService"))

        var terminated: [pid_t] = []
        let report = await ConfiguratorOccupancyTerminator
            .terminateWhitelistedProcesses(
                appLister: { _ in [] },
                processLister: {
                    [ConfiguratorOccupancyProcess(
                        pid: 4242,
                        executableName: "deviceservice",
                        displayName: "DeviceService",
                        executablePath: "/Applications/Apple Configurator.app/Contents/MacOS/DeviceService")]
                },
                termSender: { pid in terminated.append(pid); return true },
                restoreGate: { .leaseActive(reason: "test lease") })
        XCTAssertTrue(report.failures.contains { $0.contains("恢复门禁阻断") })
        XCTAssertTrue(terminated.isEmpty)

        let ok = await ConfiguratorOccupancyTerminator
            .terminateWhitelistedProcesses(
                appLister: { _ in [] },
                processLister: {
                    [ConfiguratorOccupancyProcess(
                        pid: 4242,
                        executableName: "deviceservice",
                        displayName: "DeviceService",
                        executablePath: "/Applications/Apple Configurator.app/Contents/MacOS/DeviceService")]
                },
                termSender: { pid in terminated.append(pid); return true },
                restoreGate: { .clear })
        XCTAssertEqual(ok.terminatedXPC, ["DeviceService"])
        XCTAssertEqual(terminated, [4242])
    }

    // MARK: - Fix 3：Firmware / PersonalizedBundle_* 精确盘点与选择性删除

    @MainActor
    func testFix3ExtraCacheSelectiveDeleteNeverTouchesBlueprints() async throws {
        let home = try temporaryDirectory("extra-home")
        let tmp = try temporaryDirectory("extra-tmp")
        defer {
            try? FileManager.default.removeItem(at: home)
            try? FileManager.default.removeItem(at: tmp)
        }
        let group = home.appendingPathComponent(
            "Library/Group Containers/K36BKF7T3D.group.com.apple.configurator",
            isDirectory: true)
        let firmware = group.appendingPathComponent(
            "Library/Caches/Firmware", isDirectory: true)
        let blueprints = group.appendingPathComponent(
            "Library/Blueprints", isDirectory: true)
        try FileManager.default.createDirectory(
            at: firmware, withIntermediateDirectories: true)
        try FileManager.default.createDirectory(
            at: blueprints, withIntermediateDirectories: true)
        try Data(repeating: 0x01, count: 4096)
            .write(to: firmware.appendingPathComponent("fw.ipsw"))
        try Data(repeating: 0x02, count: 1024)
            .write(to: blueprints.appendingPathComponent("blueprint.bin"))

        let personalized = tmp.appendingPathComponent(
            "PersonalizedBundle_ABC", isDirectory: true)
        try FileManager.default.createDirectory(
            at: personalized, withIntermediateDirectories: true)
        try Data(repeating: 0x03, count: 2048)
            .write(to: personalized.appendingPathComponent("payload.bin"))

        // R11.32A3（P1-4）：600s 冷却门禁要求夹具真实“旧于 600s”。
        // 这里把目录与文件 mtime 统一回拨 1 小时，避免新建文件被正确拒绝。
        let old = Date().addingTimeInterval(-3600)
        for url in [firmware, blueprints, personalized,
                    firmware.appendingPathComponent("fw.ipsw"),
                    blueprints.appendingPathComponent("blueprint.bin"),
                    personalized.appendingPathComponent("payload.bin")] {
            try? FileManager.default.setAttributes(
                [.modificationDate: old], ofItemAtPath: url.path)
        }

        let environment = RestoreBundleCleaner.Environment(
            parents: [],
            now: { Date() },
            currentUID: { UInt32(getuid()) },
            processNames: { [] },
            operation: { nil },
            parentAccess: { _ in .directory },
            fullDiskAccess: { .notRequired },
            removeTree: { url, device, inode in
                try RestoreBundleTreeRemoval.remove(
                    at: url, expectedDevice: device, expectedInode: inode)
            },
            protectedRoots: [],
            temporaryItemsURL: { $0.appendingPathComponent("Nothing") },
            restoreGate: { .clear },
            beginDeletionExclusion: { .acquired },
            endDeletionExclusion: {},
            measureDirectory: {
                RestoreBundlePOSIX.estimateDirectorySize(at: $0)
            },
            configuratorFirmwareCacheURL: firmware,
            personalizedBundleRoot: tmp)
        let cleaner = RestoreBundleCleaner(environment: environment)
        let scan = await cleaner.scanExtraCaches()
        XCTAssertEqual(scan.items(for: .configuratorFirmware).count, 1)
        XCTAssertEqual(scan.items(for: .personalizedBundle).count, 1)
        XCTAssertGreaterThan(
            scan.totalBytes(for: .configuratorFirmware), 0)

        let firmwareItem = try XCTUnwrap(
            scan.items(for: .configuratorFirmware).first)
        let report = await cleaner.deleteExtraCachesAsync([firmwareItem])
        XCTAssertEqual(report.deletedCount, 1)
        XCTAssertFalse(FileManager.default.fileExists(atPath: firmware.path))
        XCTAssertTrue(FileManager.default.fileExists(atPath: blueprints.path),
                      "Blueprints 绝不能被触碰")
        XCTAssertTrue(FileManager.default.fileExists(atPath: personalized.path),
                      "未勾选的 PersonalizedBundle 绝不能被删除")

        let personalizedItem = try XCTUnwrap(
            scan.items(for: .personalizedBundle).first)
        let second = await cleaner.deleteExtraCachesAsync([personalizedItem])
        XCTAssertEqual(second.deletedCount, 1)
        XCTAssertFalse(FileManager.default.fileExists(atPath: personalized.path))
        XCTAssertTrue(FileManager.default.fileExists(atPath: blueprints.path))
    }

    // MARK: - Fix 4：一键绑定与 syntheticDefault 控制门禁

    @MainActor
    func testFix4QuickBindUsesLiveEvidenceAndBindsLocation() throws {
        let live = makeLivePort(
            portLocation: "01100000", parentPortType: "USB-C")
        let row = PortCalibrationEntry(
            physicalPort: "S1",
            location: "",
            label: "左侧接口",
            rid: "0",
            side: "左侧",
            controller: nil,
            portNumber: 1,
            isEnabled: true,
            origin: .builtInVerified)
        let device = ObservedDevice(
            id: "dev1",
            ecid: "0000000000000001",
            mode: .dfu,
            locationID: "01100000",
            product: "Apple Mobile Device (DFU Mode)",
            serial: "ECID:1")
        let target = UnassignedDFUTarget(device: device, reason: .locationEmpty)
        let projection = UnassignedDFUBindingPresentation.card(
            targets: [target],
            livePorts: [live],
            candidatePorts: [row],
            calibrationPorts: [row],
            blockedReasonKey: nil)
        let quick = try XCTUnwrap(projection.targets.first?.quickBindOption)
        XCTAssertEqual(quick.physicalPort, "S1")

        var ports = [row]
        XCTAssertTrue(UnassignedDFULocationBinding.bind(
            location: "01100000",
            toExistingPhysicalPort: "S1",
            in: &ports))
        XCTAssertEqual(ports.first?.location, "01100000")
        XCTAssertEqual(
            PortAssociationResolver.resolve(
                locationID: "01100000",
                calibratedPorts: ports,
                livePorts: [live]),
            live.id)
    }

    func testFix4SyntheticDefaultRemainsControlIneligible() {
        XCTAssertFalse(PortBindingOrigin.syntheticDefault.isControlEligible)
        let row = PortCalibrationEntry(
            physicalPort: "left1",
            location: "00100000",
            label: "左侧上方",
            rid: "0",
            side: "左侧",
            origin: .syntheticDefault)
        XCTAssertFalse(row.origin?.isControlEligible ?? true)
    }

    // MARK: - Fix 5：MagSafe 过滤 / A2485 绿灯 / 矛盾文案

    func testFix5MagSafeNeverEntersLivePortsOrFilteredParser() throws {
        let text = try String(contentsOf: fixtureURL(), encoding: .utf8)
        let filtered = HostPortDataPortFilter.parseUSBDataPorts(text)
        let live = HostPortReader.parse(text)
        XCTAssertEqual(filtered.count, 3,
                       "A2485 fixture 只有 3 个 USB-C 数据口")
        XCTAssertEqual(live.count, 3)
        for port in filtered {
            XCTAssertFalse(port.portNumber == 0)
        }
        XCTAssertFalse(
            live.contains { $0.link?.parentPortTypeDescription?
                .localizedCaseInsensitiveContains("MagSafe") == true })
    }

    func testFix5A2485BuiltInIsGreen() {
        let database = BuiltInCalibration.load().database
        let layout = database["MacBookPro18,2"]
        XCTAssertEqual(layout?.partial, false)
        XCTAssertEqual(layout?.skippedSlots, [])
        XCTAssertEqual(layout?.slots.count, 3)
    }

    @MainActor
    func testFix5BuiltInIgnoresSyntheticDefaultOrigin() {
        let layout = BuiltInLayout(
            displayName: "A2485",
            sourceFile: "test",
            slots: [
                BuiltInSlot(
                    slot: "S3",
                    face: "LEFT",
                    portNumber: 1,
                    rid: 0,
                    binding: "MacBookPro18,2|AppleHPMDevice|1|0",
                    physicalName: "左侧上方",
                    defaultLocation: "00100000"),
            ],
            partial: false,
            skippedSlots: [],
            generatedAt: "test")
        let synthetic = PortCalibrationEntry(
            physicalPort: "left2",
            location: "00100000",
            label: "左侧下方",
            rid: "0",
            side: "左侧",
            controller: nil,
            portNumber: 1,
            isEnabled: true,
            origin: .syntheticDefault)
        let live = makeLivePort(portLocation: "00100000")
        let model = makeModel(
            hostModel: "MacBookPro18,2",
            layout: layout,
            ports: [synthetic],
            livePorts: [live])
        let discovery = model.hostPortDiscovery
        let entry = discovery.entries.first { $0.id == live.id }
        XCTAssertEqual(entry?.allOrigins, [.builtInVerified])
        XCTAssertNotEqual(entry?.origin, nil)
        let combined = discovery.entries.flatMap(\.allOrigins)
        XCTAssertFalse(
            combined.contains(.builtInVerified)
                && combined.contains(.syntheticDefault),
            "内置已验证与合成默认行不得同时进入同一端口来源")
    }

    // MARK: - Fix 6：A1-2 / A1-5

    @MainActor
    func testFix6ObservedDeviceGatedWhenObservationFailed() {
        let live = makeLivePort()
        let row = PortCalibrationEntry(
            physicalPort: "p1",
            location: "00100000",
            label: "p1",
            rid: "0",
            side: "左侧",
            controller: nil,
            portNumber: 1,
            isEnabled: true,
            origin: .userPersisted)
        let model = makeModel(
            hostModel: "MacBookPro18,2",
            layout: nil,
            ports: [row],
            livePorts: [live])
        let device = ObservedDevice(
            id: "dev1",
            ecid: "1",
            mode: .dfu,
            locationID: "00100000",
            product: "Apple Mobile Device (DFU Mode)",
            serial: "ECID:1")
        model.applyObservationResult(.success([device]), now: Date())
        XCTAssertNotNil(model.observedDevice(for: live))
        model.applyObservationResult(.failed("timeout"), now: Date())
        model.applyObservationResult(.failed("timeout"), now: Date())
        XCTAssertNil(model.observedDevice(for: live),
                     "观察失败期间绝不能返回「当前设备」")
        let retained = model.retainedObservationStatusText(for: live)
        XCTAssertTrue(retained?.contains("上次观测") == true)
        XCTAssertTrue(retained?.contains("已过期") == true)
    }

    func testFix6TerminalElapsedFrozenAtFinishedAt() {
        let finishedAt = baseWallTime.addingTimeInterval(12)
        let task = makeTask(outcome: .success, finishedAt: finishedAt)
        let first = RestoreLiveProgressProjection.make(
            task: task,
            snapshot: RestoreProgressSnapshot(),
            now: point(100))
        let second = RestoreLiveProgressProjection.make(
            task: task,
            snapshot: RestoreProgressSnapshot(),
            now: point(500))
        XCTAssertEqual(first?.elapsedSeconds, second?.elapsedSeconds)
        XCTAssertEqual(first?.elapsedSeconds, 12)
    }

    // MARK: - Fix 7：save() 防覆盖未来版本/损坏文件

    @MainActor
    func testFix7SaveRefusesFutureVersionPreservingBytes() throws {
        let directory = try temporaryDirectory("save-future")
        defer { try? FileManager.default.removeItem(at: directory) }
        let file = directory.appendingPathComponent("calibration.json")
        let original = Data(
            #"{"models":[],"ports":[],"selectedPort":"","schemaVersion":3}"#.utf8)
        try original.write(to: file)
        let store = CalibrationStore(
            startupFileURL: file,
            layoutProvider: {
                (["MacBookPro18,2": BuiltInLayout(
                    displayName: "x", sourceFile: "x", slots: [],
                    partial: false, skippedSlots: [], generatedAt: "x")],
                 [], [], "MacBookPro18,2")
            })
        XCTAssertFalse(store.save())
        XCTAssertEqual(try Data(contentsOf: file), original)
        guard case .futureVersion = store.fileLoadState else {
            return XCTFail("expected futureVersion, got \(store.fileLoadState)")
        }
    }

    @MainActor
    func testFix7SaveRefusesCorruptFileAndReportsCorruptLoadError() throws {
        let directory = try temporaryDirectory("save-corrupt")
        defer { try? FileManager.default.removeItem(at: directory) }
        let file = directory.appendingPathComponent("calibration.json")
        let original = Data("{not-json".utf8)
        try original.write(to: file)
        let store = CalibrationStore(
            startupFileURL: file,
            layoutProvider: { ([:], [], [], "MacBookPro18,2") })
        XCTAssertTrue(store.loadError.contains("损坏"),
                      "损坏文件不得被描述为「尚无可载入的保存文件」")
        XCTAssertFalse(store.save())
        XCTAssertEqual(try Data(contentsOf: file), original)
    }

    // MARK: - 补充修补 1：Debug USB 状态撕裂

    func testSupplement1DebugUSBNeverShowsDFU() {
        let device = ObservedDevice(
            id: "debug",
            ecid: nil,
            mode: .connected,
            locationID: "00100000",
            product: "Debug USB",
            serial: "",
            productID: 0x1881)
        let display = ObservedModeDisplay.resolve(device)
        XCTAssertEqual(display, .connectedDebugUSB)
        XCTAssertFalse(display.badgeText.contains("DFU 模式"))
        XCTAssertEqual(display.badgeText, "已连接 · Debug USB")
        XCTAssertFalse(display.isDFUTone)
        XCTAssertTrue(display.isConnectedTone)
        XCTAssertEqual(display.modeFieldText, "已连接")
        XCTAssertEqual(
            PortRailMicroStatus.label(
                portKey: "p",
                target: nil,
                observedMode: .connected,
                primary: nil,
                secondary: nil),
            "已连接")
    }

    func testSupplement1DFUAndRecoveryModesMatchFourSurfaces() {
        let dfu = ObservedDevice(
            id: "dfu", ecid: "1", mode: .dfu,
            locationID: "00100000",
            product: "Apple Mobile Device (DFU Mode)",
            serial: "", productID: 0x1227)
        let portDFU = ObservedDevice(
            id: "port", ecid: "1", mode: .dfu,
            locationID: "00100000",
            product: "Port DFU", serial: "", productID: 0xF014)
        let recovery = ObservedDevice(
            id: "rec", ecid: "1", mode: .recovery,
            locationID: "00100000",
            product: "Apple Mobile Device (Recovery Mode)",
            serial: "", productID: 0x1281)

        XCTAssertEqual(ObservedModeDisplay.resolve(dfu), .dfu)
        XCTAssertEqual(ObservedModeDisplay.resolve(dfu).badgeText, "DFU 模式")
        XCTAssertTrue(ObservedModeDisplay.resolve(dfu).isDFUTone)
        XCTAssertEqual(ObservedModeDisplay.resolve(portDFU), .portDFU)
        XCTAssertEqual(ObservedModeDisplay.resolve(portDFU).badgeText, "Port DFU")
        XCTAssertEqual(ObservedModeDisplay.resolve(recovery), .recovery)
        XCTAssertEqual(ObservedModeDisplay.resolve(recovery).badgeText, "恢复模式")
        XCTAssertTrue(ObservedModeDisplay.resolve(recovery).isRecoveryTone)
        XCTAssertEqual(
            PortRailMicroStatus.label(
                portKey: "p", target: nil, observedMode: .dfu,
                primary: nil, secondary: nil),
            "DFU · 就绪")
    }

    @MainActor
    func testSupplement1QuickCardHintsForConnectedAndUnassignedDFU() {
        let connected = PortQuickRestoreCardPlanner.make(
            selectedPortKey: "p1",
            observedECID: nil,
            targets: [],
            primary: nil,
            secondary: nil,
            canStartSecondary: false,
            observedMode: .connected)
        XCTAssertTrue(connected.idleHint?.contains("普通已连接态") == true)
        XCTAssertFalse(connected.showsPortBindingShortcut)

        let unassigned = PortQuickRestoreCardPlanner.make(
            selectedPortKey: "p1",
            observedECID: "0000000000000001",
            targets: [],
            primary: nil,
            secondary: nil,
            canStartSecondary: false,
            observedMode: .dfu)
        XCTAssertTrue(unassigned.idleHint?.contains("尚未归属到本口") == true)
        XCTAssertTrue(unassigned.showsPortBindingShortcut)
    }

    // MARK: - 补充修补 2：未知机型 / 多 DeviceClass 放行

    private func metadata(
        productTypes: [String] = ["Mac16,7", "Mac16,8"],
        identities: [(String?, Int?, Int?)]
    ) -> IPSWMetadata {
        IPSWMetadata(
            productTypes: productTypes,
            identities: identities.map {
                IPSWBuildIdentity(
                    deviceClass: $0.0, boardID: $0.1, chipID: $0.2)
            },
            productVersion: "26.1",
            productBuild: "25B78")
    }

    func testSupplement2HardwarePairAllowsUnknownModelAndMultipleClasses() {
        let manifest = metadata(identities: [
            ("Mac16,7", 4, 0x6040),
            ("Mac16,8", 4, 0x6040),
        ])
        let target = RestoreTargetIdentity(
            productType: nil, deviceClass: nil,
            boardID: 4, chipID: 0x6040)
        let compatibility = IPSWCompatibilityEvaluator.evaluate(
            metadata: manifest, target: target)
        XCTAssertEqual(compatibility.status, .compatible)
        XCTAssertTrue(
            RestoreStartCompatibilityGate.allowsStart(
                compatibility: compatibility,
                manualConfirmationEligible: false))
    }

    func testSupplement2OnlyECIDNeedsManualConfirmation() {
        let manifest = metadata(identities: [("Mac16,8", 4, 0x6040)])
        let target = RestoreTargetIdentity(
            productType: nil, deviceClass: nil,
            boardID: nil, chipID: nil)
        let compatibility = IPSWCompatibilityEvaluator.evaluate(
            metadata: manifest, target: target)
        XCTAssertEqual(compatibility.status, .unverified)
        XCTAssertFalse(
            RestoreStartCompatibilityGate.allowsStart(
                compatibility: compatibility,
                manualConfirmationEligible: false))
        XCTAssertTrue(
            RestoreStartCompatibilityGate.allowsStart(
                compatibility: compatibility,
                manualConfirmationEligible: true))
    }

    func testSupplement2CrossPlatformAndMissingPairStayIncompatible() {
        let t2Target = RestoreTargetIdentity(
            productType: "iBridge2,1", deviceClass: nil,
            boardID: 4, chipID: 0x8012)
        let asiManifest = metadata(identities: [("Mac16,8", 4, 0x6040)])
        XCTAssertEqual(
            IPSWCompatibilityEvaluator.evaluate(
                metadata: asiManifest, target: t2Target).status,
            .incompatible)
        XCTAssertFalse(
            RestoreStartCompatibilityGate.allowsStart(
                compatibility: HardwareCompatibility(
                    status: .incompatible, message: ""),
                manualConfirmationEligible: true))

        let mismatched = RestoreTargetIdentity(
            productType: nil, deviceClass: nil,
            boardID: 9, chipID: 0x6040)
        XCTAssertEqual(
            IPSWCompatibilityEvaluator.evaluate(
                metadata: asiManifest, target: mismatched).status,
            .incompatible)
    }

    func testSupplement2HardwarePairOutranksMisMappedProductType() {
        let manifest = metadata(
            productTypes: ["Mac16,7"],
            identities: [("Mac16,7", 4, 0x6040)])
        let target = RestoreTargetIdentity(
            productType: "Mac16,8", deviceClass: nil,
            boardID: 4, chipID: 0x6040)
        XCTAssertEqual(
            IPSWCompatibilityEvaluator.evaluate(
                metadata: manifest, target: target).status,
            .compatible,
            "CPID/BDID 精确命中时必须优先于静态表 ProductType")
    }

    // MARK: - 补充修补 3：Apple 签名探测重试

    private final class SequencedSigningTransport:
        AppleSigningReachabilityTransport, @unchecked Sendable {
        private let lock = NSLock()
        private var outcomes: [AppleSigningProbeOutcome]
        private(set) var callCount = 0

        init(_ outcomes: [AppleSigningProbeOutcome]) {
            self.outcomes = outcomes
        }

        func probe(timeout: TimeInterval) async -> AppleSigningProbeOutcome {
            lock.lock(); defer { lock.unlock() }
            callCount += 1
            return outcomes.isEmpty
                ? .reachable
                : outcomes.removeFirst()
        }
    }

    @MainActor
    func testSupplement3SigningRetryThenReachable() async {
        let transport = SequencedSigningTransport([.timedOut, .reachable])
        let model = AppleSigningReachability(
            transport: transport, isFixture: false)
        await model.refresh()
        XCTAssertEqual(transport.callCount, 2)
        XCTAssertEqual(model.state, .reachable)
        XCTAssertTrue(model.helpText.contains("不锁死刷机按钮"))
    }

    @MainActor
    func testSupplement3TwoTimeoutsUnreachableWithoutGatingRestore() async {
        let transport = SequencedSigningTransport([.timedOut, .timedOut])
        let model = AppleSigningReachability(
            transport: transport, isFixture: false)
        await model.refresh()
        XCTAssertEqual(model.state, .unreachable(
            reason: "签名网络超时"))
        XCTAssertEqual(transport.callCount, 2)
        // 签名探测只做网络指示：不参与 restore 启动门禁。
        let compatible = HardwareCompatibility(
            status: .compatible, message: "")
        XCTAssertTrue(
            RestoreStartCompatibilityGate.allowsStart(
                compatibility: compatible,
                manualConfirmationEligible: false))
    }

    // MARK: - 测试时钟

    private final class TestClock: @unchecked Sendable {
        private let lock = NSLock()
        private var nanoseconds: UInt64

        init(_ value: UInt64) { nanoseconds = value }

        func now() -> UInt64 {
            lock.lock(); defer { lock.unlock() }
            return nanoseconds
        }

        func advance(seconds: TimeInterval) {
            lock.lock()
            nanoseconds &+= UInt64(seconds * 1_000_000_000)
            lock.unlock()
        }
    }
}

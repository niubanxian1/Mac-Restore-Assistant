import XCTest
@testable import DeviceCapturePrototype
import Foundation

/// R11.31（工单 A）：分层结构化脱敏「正常刷机基准包」回归守卫。
@MainActor
final class R11_31GoldenBaselineTests: XCTestCase {
    private var roots: [URL] = []

    override func tearDown() {
        for root in roots {
            try? FileManager.default.removeItem(at: root)
        }
        roots.removeAll()
        RestoreLiveChineseTimeline.shared.reset()
        super.tearDown()
    }

    private func makeRoot() -> URL {
        let url = FileManager.default.temporaryDirectory
            .appendingPathComponent("mra-r1131-\(UUID().uuidString)",
                                    isDirectory: true)
        try? FileManager.default.createDirectory(
            at: url, withIntermediateDirectories: true)
        roots.append(url)
        return url
    }

    private func makeStore(
        local: URL? = nil,
        builtin: URL? = nil
    ) -> GoldenBaselineStore {
        GoldenBaselineStore(
            localRoot: local ?? makeRoot(),
            builtinRoot: builtin ?? makeRoot(),
            sanitizer: GoldenBaselineSanitizer(hostname: "mra-test-host"),
            now: { Date(timeIntervalSince1970: 1_780_000_000) })
    }

    // MARK: - 任务夹具

    private func task(
        attemptID: UUID = UUID(),
        model: String = "Mac14,2",
        outcome: RestoreOutcome = .success,
        outputTail: [String] = [],
        rawDirectory: String? = nil,
        metadata: IPSWMetadata? = nil,
        durationSeconds: TimeInterval = 240
    ) -> RestoreTaskSnapshot {
        let start = Date(timeIntervalSince1970: 1_770_000_000)
        let end = start.addingTimeInterval(durationSeconds)
        var lifecycle = RestoreLifecycleTimes(
            userConfirmed: RestoreLifecycleClock.now(wallTime: start))
        lifecycle.processLaunched = RestoreLifecycleClock.now(wallTime: start)
        lifecycle.outcomeConfirmed = RestoreLifecycleClock.now(wallTime: end)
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
            rawOutputDirectory: nil, metadata: metadata,
            compatibility: HardwareCompatibility(status: .unverified, message: ""),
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
            userConfirmedAt: start, phase: .terminal,
            outcome: outcome, stepText: "正在写入系统镜像（ASR 42%）",
            failureText: outcome == .success ? "" : "ASR restore failed: input/output error")
        snapshot.finishedAt = end
        snapshot.cfgutilOutputTail = outputTail
        if let rawDirectory {
            snapshot.rawArchive = RestoreArchiveRecord(
                archiveID: "archive-\(attemptID.uuidString)",
                taskID: attemptID,
                attemptID: attemptID,
                directoryPath: rawDirectory,
                manifestPath: rawDirectory + "/manifest.json",
                manifestSHA256: "",
                outcome: .success,
                modelFamilyKey: model,
                publishedAt: end,
                directorySyncLevel: .full,
                localStagingRetained: false,
                baselineEligible: true)
        }
        return snapshot
    }

    private func metadata(
        version: String = "26.0.1", build: String = "24A348"
    ) -> IPSWMetadata {
        IPSWMetadata(
            productTypes: ["Mac14,2"], identities: [],
            productVersion: version, productBuild: build)
    }

    // MARK: - 脱敏

    func testSanitizerMasksAllSensitiveForms() {
        let sanitizer = GoldenBaselineSanitizer(hostname: "mra-test-host")
        let raw = """
        ECID: 0012682E0CFB401E ecid=0x0012682E0CFB401E
        decimal 445566778899001122
        Serial Number: C02XK1234567
        UUID: 123E4567-E89B-12D3-A456-426614174000
        UDID 1234567890abcdef1234567890abcdef12345678
        path /Users/example-user/Library/Logs/restore.log
        host mra-test-host.local mra-test-host
        mac 3C:22:FB:11:22:33
        email foo.bar@example.com
        """
        let masked = sanitizer.sanitize(raw)
        for secret in [
            "0012682E0CFB401E", "445566778899001122", "C02XK1234567",
            "123E4567-E89B-12D3-A456-426614174000",
            "1234567890abcdef1234567890abcdef12345678",
            "example-user", "mra-test-host",
            "3C:22:FB:11:22:33", "foo.bar@example.com",
        ] {
            XCTAssertFalse(
                masked.localizedCaseInsensitiveContains(secret),
                "sanitizer leaked \(secret)\n\(masked)")
        }
        XCTAssertTrue(sanitizer.leaks(in: masked).isEmpty,
                      "sanitized text still trips red-team: \(sanitizer.leaks(in: masked))")
    }

    func testRedTeamGateFailClosedOnRawLeaks() {
        let sanitizer = GoldenBaselineSanitizer(hostname: "mra-test-host")
        let failures = sanitizer.validateForWrite(contents: [
            "manifest.json": "{\"model\":\"Mac14,2\"}",
            "milestones.json": "[]",
            "sanitized_restore.log":
                "ECID: 0012682E0CFB401E /Users/someone/x 3C:22:FB:11:22:33",
        ])
        XCTAssertFalse(failures.isEmpty, "gate must fail closed on leaked content")
        XCTAssertTrue(failures.joined().contains("ECID"))

        let clean = sanitizer.validateForWrite(contents: [
            "manifest.json": "{\"model\":\"Mac14,2\"}",
            "milestones.json": "[]",
            "sanitized_restore.log": "正在写入系统镜像（ASR 42%）",
        ])
        XCTAssertTrue(clean.isEmpty)
    }

    // MARK: - 只成功、只留一份、原子写

    func testFailureCanceledUnknownWriteNothing() {
        let store = makeStore()
        for outcome in [RestoreOutcome.failure, .canceled, .unknown] {
            store.handleTerminalTask(task(model: "Mac14,2", outcome: outcome))
        }
        let modelDirectory = store.paths.localRoot
            .appendingPathComponent("Mac14,2", isDirectory: true)
        XCTAssertFalse(
            FileManager.default.fileExists(atPath: modelDirectory.path),
            "non-success outcomes must never write a baseline")
        XCTAssertFalse(store.lastCaptureMessage.contains("已建立"))
    }

    func testSuccessWritesSinglePackagePerModelAndTier() throws {
        let store = makeStore()
        let one = task(model: "Mac14,2", outputTail: [
            "cfgutil 2.21 · started owned restore process",
            "Step=Progress restoreActivity=RestoreOS",
        ])
        let first = try store.captureSynchronouslyForTesting(task: one)
        let second = try store.captureSynchronouslyForTesting(
            task: task(model: "Mac14,2", outputTail: ["second run"]))
        XCTAssertEqual(first, second, "one directory per model/tier")
        let tierDirectory = store.paths.localRoot
            .appendingPathComponent("Mac14,2/standard", isDirectory: true)
        let entries = try FileManager.default.contentsOfDirectory(
            atPath: tierDirectory.path)
        XCTAssertEqual(Set(entries), [
            "manifest.json", "milestones.json", "sanitized_restore.log",
        ])
        let parentEntries = try FileManager.default.contentsOfDirectory(
            atPath: tierDirectory.deletingLastPathComponent().path)
        XCTAssertEqual(parentEntries, ["standard"],
                       "no temp directories may remain")
    }

    func testMemoryTailScopeWhenRawLogNotSaved() throws {
        let store = makeStore()
        let package = try store.captureSynchronouslyForTesting(
            task: task(model: "Mac14,2", outputTail: ["tail line"]))
        let manifestURL = package.appendingPathComponent("manifest.json")
        let data = try Data(contentsOf: manifestURL)
        let decoder = JSONDecoder()
        decoder.dateDecodingStrategy = .iso8601
        let manifest = try decoder.decode(GoldenBaselineManifest.self, from: data)
        XCTAssertEqual(manifest.logScope, .memoryTail)
        XCTAssertTrue(manifest.sanitationVerified)
        XCTAssertEqual(manifest.tier, .standard)

        // 有原始日志归档且双流完整 → full_raw（R11.31.3：缺流算 partial_raw）
        let rawDirectory = makeRoot()
        try "raw stdout line".write(
            to: rawDirectory.appendingPathComponent("stdout.raw"),
            atomically: true, encoding: .utf8)
        try "raw stderr line".write(
            to: rawDirectory.appendingPathComponent("stderr.raw"),
            atomically: true, encoding: .utf8)
        let full = try store.captureSynchronouslyForTesting(
            task: task(model: "Mac14,2", rawDirectory: rawDirectory.path))
        let fullData = try Data(
            contentsOf: full.appendingPathComponent("manifest.json"))
        let fullManifest = try decoder.decode(
            GoldenBaselineManifest.self, from: fullData)
        XCTAssertEqual(fullManifest.logScope, .fullRaw)
    }

    func testSanitizedArtifactsContainNoSecrets() throws {
        let store = makeStore()
        let directory = try store.captureSynchronouslyForTesting(task: task(
            model: "Mac14,2",
            outputTail: [
                "ECID: 0012682E0CFB401E",
                "/Users/example-user/Library/Logs",
                "3C:22:FB:11:22:33 foo.bar@example.com mra-test-host",
            ]))
        let contents = try String(
            contentsOf: directory.appendingPathComponent("sanitized_restore.log"),
            encoding: .utf8)
        XCTAssertFalse(contents.contains("0012682E0CFB401E"))
        XCTAssertFalse(contents.contains("example-user"))
        XCTAssertFalse(contents.contains("3C:22:FB:11:22:33"))
        XCTAssertFalse(contents.contains("foo.bar@example.com"))
        XCTAssertTrue(contents.contains("<redacted"))
    }

    // MARK: - 双层查找与徽章

    func testDoubleLayerLookupPrefersLocalThenBuiltin() throws {
        let local = makeRoot()
        let builtin = makeRoot()
        let store = makeStore(local: local, builtin: builtin)

        // 仅内置 → builtin
        let builtinStore = GoldenBaselineStore(
            localRoot: local, builtinRoot: builtin,
            sanitizer: GoldenBaselineSanitizer(hostname: "h"),
            now: Date.init)
        try builtinStore.installFixtureBaseline(modelIdentifier: "Mac14,2")
        // 上面写入 local；把它挪到 builtin 以模拟内置回退。
        try FileManager.default.moveItem(
            at: local.appendingPathComponent("Mac14,2"),
            to: builtin.appendingPathComponent("Mac14,2"))
        let builtinOnly = makeStore(local: local, builtin: builtin)
        let availability = builtinOnly.availability(
            modelIdentifier: "Mac14,2")
        XCTAssertEqual(availability.source, .builtin)
        XCTAssertTrue(availability.isLoaded)

        // 本机自采加入后 → local 优先
        _ = try builtinOnly.captureSynchronouslyForTesting(
            task: task(model: "Mac14,2"))
        let localAvailability = builtinOnly.availability(
            modelIdentifier: "Mac14,2")
        XCTAssertEqual(localAvailability.source, .local)
        XCTAssertTrue(localAvailability.badgeText?.contains("已装载") == true)
        XCTAssertTrue(localAvailability.badgeText?.contains("标准") == true)
    }

    func testAvailabilityMissingState() {
        let store = makeStore()
        let availability = store.availability(modelIdentifier: "Mac99,9")
        XCTAssertFalse(availability.isLoaded)
        XCTAssertNil(availability.badgeText)
    }

    // MARK: - 差异定位

    func testBaselineDiffLocatesLastMilestoneAndNextStep() {
        let store = makeStore()
        try? store.installFixtureBaseline(modelIdentifier: "Mac14,2")
        RestoreLiveChineseTimeline.shared.reset()
        let attempt = UUID()
        let timeline = RestoreLiveChineseTimeline.shared
        timeline.ingest(
            attemptID: attempt, source: .prewarmStdout,
            line: "Recovery mode device connected")
        timeline.ingest(
            attemptID: attempt, source: .prewarmStdout,
            line: "Requesting TSS response")
        let failed = task(
            attemptID: attempt, model: "Mac14,2", outcome: .failure,
            durationSeconds: 188)
        store.handleTerminalTask(failed)
        guard let diff = store.lastDiffSummary else {
            return XCTFail("expected a diff summary")
        }
        XCTAssertEqual(diff.lastPassedMilestone, "正在请求 Apple TSS 签名")
        XCTAssertEqual(diff.expectedNextStep, "已收到 Apple TSS 签名响应")
        XCTAssertEqual(diff.expectedDurationSeconds, 264)
        XCTAssertEqual(diff.durationDeltaSeconds ?? 0, -76, accuracy: 0.6)
        XCTAssertTrue(diff.lines.contains { $0.contains("同型号正常下一步") })
    }

    // MARK: - 管理列表

    func testListDeleteExport() throws {
        let store = makeStore()
        _ = try store.captureSynchronouslyForTesting(task: task(model: "Mac14,2"))
        let items = store.listPackages()
        XCTAssertEqual(items.count, 1)
        XCTAssertEqual(items.first?.modelIdentifier, "Mac14,2")

        let exportParent = makeRoot()
        let exportURL = exportParent.appendingPathComponent(
            "GoldenBaseline_Mac14,2_standard", isDirectory: true)
        let exported = store.exportPackage(
            modelIdentifier: "Mac14,2", tier: .standard, to: exportURL)
        XCTAssertNotNil(exported)
        XCTAssertTrue(FileManager.default.fileExists(
            atPath: exported!.appendingPathComponent("manifest.json").path))

        XCTAssertTrue(store.deletePackage(
            modelIdentifier: "Mac14,2", tier: .standard))
        XCTAssertTrue(store.listPackages().isEmpty)
    }

    // MARK: - 后台建档

    func testBackgroundCaptureCompletesAndVerifies() async {
        let store = makeStore()
        store.handleTerminalTask(task(
            model: "Mac14,2",
            outputTail: ["Recovery mode device connected"]))
        await store.waitForPendingCaptures()
        XCTAssertEqual(store.availability(modelIdentifier: "Mac14,2").source,
                       .local)
        XCTAssertFalse(store.lastCaptureFailed,
                       store.lastCaptureMessage)
    }
}

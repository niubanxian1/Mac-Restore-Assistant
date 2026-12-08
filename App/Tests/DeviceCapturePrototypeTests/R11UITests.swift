import CryptoKit
import Foundation
import XCTest
@testable import DeviceCapturePrototype

/// R11 Agent C：外部预热根 / 结束后被动观察 / 睡眠断言 / 提示音 /
/// 固件拖放导入 / 进度策略 / 五态展示的聚焦契约测试。
///
/// 全部离线：不连接真实设备、不执行 Restore、不写用户目录（临时沙盒内），
/// 提示音与废纸篓动作使用注入实现，绝不真实发声/移动文件。
final class R11UITests: XCTestCase {
    private var sandbox: URL!

    override func setUpWithError() throws {
        sandbox = FileManager.default.temporaryDirectory
            .appendingPathComponent(
                "r11-c-\(UUID().uuidString)",
                isDirectory: true)
        try FileManager.default.createDirectory(
            at: sandbox,
            withIntermediateDirectories: true)
    }

    override func tearDownWithError() throws {
        if let sandbox {
            try? FileManager.default.removeItem(at: sandbox)
        }
    }

    // MARK: - 通用工具

    private var sourceRoot: URL {
        URL(fileURLWithPath: #filePath)
            .deletingLastPathComponent() // DeviceCapturePrototypeTests
            .deletingLastPathComponent() // Tests
            .deletingLastPathComponent() // App
            .appendingPathComponent("Sources/DeviceCapturePrototype")
    }

    private func source(_ name: String) throws -> String {
        try String(
            contentsOf: sourceRoot.appendingPathComponent(name),
            encoding: .utf8)
    }

    private func sha256Hex(_ data: Data) -> String {
        SHA256.hash(data: data)
            .map { String(format: "%02x", $0) }
            .joined()
    }

    private func validBuildManifestData() -> Data {
        Data(
            """
            <?xml version="1.0" encoding="UTF-8"?>
            <!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">
            <plist version="1.0">
            <dict>
              <key>ProductVersion</key><string>15.0</string>
              <key>ProductBuildVersion</key><string>24A335</string>
              <key>SupportedProductTypes</key><array><string>Mac15,3</string></array>
              <key>BuildIdentities</key>
              <array>
                <dict>
                  <key>ApChipID</key><integer>24577</integer>
                  <key>ApBoardID</key><integer>14</integer>
                  <key>Info</key><dict><key>DeviceClass</key><string>mac</string></dict>
                </dict>
              </array>
            </dict>
            </plist>
            """.utf8)
    }

    private func makeStoredZIP(
        named name: String,
        entries: [(String, Data)]
    ) throws -> URL {
        let url = sandbox.appendingPathComponent(name)
        let writer = ZipStoreWriter()
        try writer.write(
            entries: entries.map {
                ZipEntrySpec(
                    pathInZip: $0.0,
                    fileURL: nil,
                    data: $0.1,
                    storedSHA256: nil)
            },
            to: url)
        return url
    }

    private func requireZipCLI() throws {
        guard FileManager.default.isExecutableFile(atPath: "/usr/bin/zip") else {
            throw XCTSkip("zip CLI is not available")
        }
    }

    private func makeValidIPSW(named name: String = "valid.ipsw") throws -> URL {
        try makeStoredZIP(
            named: name,
            entries: [
                ("BuildManifest.plist", validBuildManifestData()),
                ("Payload/Core.dmg", Data(repeating: 0x5A, count: 2048)),
            ])
    }

    private func externalEnvironment(
        filesystem: String = "apfs",
        isLocal: Bool = true,
        isReadOnly: Bool = false,
        volumeAvailable: Bool = true
    ) -> ExternalPrewarmEnvironment {
        var environment = ExternalPrewarmEnvironment.production()
        environment.volumeFacts = { _ in
            guard volumeAvailable else { return nil }
            return ExternalPrewarmVolumeFacts(
                filesystemTypeName: filesystem,
                mountPoint: "/Volumes/R11Test",
                isReadOnly: isReadOnly,
                isLocal: isLocal)
        }
        return environment
    }

    private func externalRootPath(_ name: String = "prewarm-root") -> String {
        sandbox.appendingPathComponent(name, isDirectory: true).path
    }

    // MARK: - 1. 外部预热根

    func testExternalRootRejectsExFATAndFAT32WithExplicitReason() {
        for (filesystem, expectedIssue) in [
            ("exfat", ExternalPrewarmIssue.filesystemUnsupported),
            ("msdos", .filesystemUnsupported),
            ("smbfs", .volumeNotLocal),
        ] {
            let root = externalRootPath("reject-\(filesystem)")
            let configuration = ExternalPrewarmConfiguration(
                enabled: true,
                rootPath: root)
            let decision = ExternalPrewarmStore.prepare(
                configuration: configuration,
                environment: externalEnvironment(filesystem: filesystem))
            XCTAssertEqual(decision.issue, expectedIssue, filesystem)
            XCTAssertFalse(decision.isActive, filesystem)
            XCTAssertTrue(decision.usesOfficialCfgutil, filesystem)
            XCTAssertTrue(
                decision.statusText.contains("APFS")
                    || decision.statusText.contains("网络卷"),
                "reason must be explicit: \(decision.statusText)")
            XCTAssertFalse(
                FileManager.default.fileExists(atPath: root),
                "rejected volume must not create the root dir")
        }
    }

    func testExternalRootAcceptsAPFSAndWritesNoFollowMarker() throws {
        let root = externalRootPath()
        let configuration = ExternalPrewarmConfiguration(
            enabled: true,
            rootPath: root)
        let environment = externalEnvironment()
        let decision = ExternalPrewarmStore.prepare(
            configuration: configuration,
            markerCreatedAt: Date(timeIntervalSince1970: 1_700_000_000),
            environment: environment)
        let activeRoot = try XCTUnwrap(decision.activeRoot)
        XCTAssertEqual(activeRoot.filesystem, .apfs)
        XCTAssertEqual(activeRoot.url.standardizedFileURL.path,
                       URL(fileURLWithPath: root).standardizedFileURL.path)
        let markerPath = ExternalPrewarmStore.markerURL(activeRoot.url).path
        XCTAssertTrue(FileManager.default.fileExists(atPath: markerPath))
        XCTAssertEqual(activeRoot.marker.schemaVersion, 1)

        let revalidated = ExternalPrewarmStore.evaluate(
            configuration: configuration,
            environment: environment)
        XCTAssertEqual(revalidated.activeRoot?.marker, activeRoot.marker)

        // 第二次 prepare 必须幂等，不重写标记。
        let second = ExternalPrewarmStore.prepare(
            configuration: configuration,
            markerCreatedAt: Date(timeIntervalSince1970: 1_800_000_000),
            environment: environment)
        XCTAssertEqual(
            second.activeRoot?.marker.createdAt,
            activeRoot.marker.createdAt)
    }

    func testExternalRootUnavailableOrUnmountedFallsBackToOfficial() {
        let root = externalRootPath("volume-not-mounted").appending("/root")
        let configuration = ExternalPrewarmConfiguration(
            enabled: true,
            rootPath: root)
        let decision = ExternalPrewarmStore.prepare(
            configuration: configuration,
            environment: externalEnvironment(volumeAvailable: false))
        XCTAssertEqual(decision.issue, .volumeUnavailableOrUnmounted)
        XCTAssertFalse(decision.isActive)
        XCTAssertTrue(decision.usesOfficialCfgutil)
        XCTAssertTrue(decision.statusText.contains("官方 cfgutil"))

        let disabled = ExternalPrewarmStore.prepare(
            configuration: ExternalPrewarmConfiguration(enabled: false, rootPath: root))
        XCTAssertEqual(disabled.issue, .disabledByUser)
        let unconfigured = ExternalPrewarmStore.prepare(
            configuration: ExternalPrewarmConfiguration(enabled: true, rootPath: nil))
        XCTAssertEqual(unconfigured.issue, .notConfigured)
    }

    func testExternalRootRefusesSymlinkRootAndMarker() throws {
        let realRoot = sandbox.appendingPathComponent("real-root", isDirectory: true)
        try FileManager.default.createDirectory(
            at: realRoot,
            withIntermediateDirectories: true)
        let link = sandbox.appendingPathComponent("root-link", isDirectory: true)
        try FileManager.default.createSymbolicLink(
            atPath: link.path,
            withDestinationPath: realRoot.path)
        let decision = ExternalPrewarmStore.prepare(
            configuration: ExternalPrewarmConfiguration(
                enabled: true,
                rootPath: link.path),
            environment: externalEnvironment())
        XCTAssertEqual(decision.issue, .rootIsSymlink)
        XCTAssertFalse(decision.isActive)

        // marker 是符号链接：同样拒绝且不跟随。
        let markerTarget = sandbox.appendingPathComponent("marker-target.json")
        try Data("{}".utf8).write(to: markerTarget)
        let markerLink = ExternalPrewarmStore.markerURL(realRoot)
        try FileManager.default.createSymbolicLink(
            atPath: markerLink.path,
            withDestinationPath: markerTarget.path)
        let markerDecision = ExternalPrewarmStore.prepare(
            configuration: ExternalPrewarmConfiguration(
                enabled: true,
                rootPath: realRoot.path),
            environment: externalEnvironment())
        XCTAssertEqual(markerDecision.issue, .markerIsSymlink)
        XCTAssertFalse(markerDecision.isActive)
    }

    func testExternalPrewarmNeverAutomaticallyDeletesFirmware() throws {
        XCTAssertFalse(ExternalPrewarmRetentionPolicy.allowsAutomaticFirmwareDeletion)
        XCTAssertFalse(ExternalPrewarmRetentionPolicy.deletesFirmwareOnDisable)
        XCTAssertFalse(ExternalPrewarmRetentionPolicy.deletesFirmwareOnVolumeChange)
        let decision = ExternalPrewarmRetentionPolicy.firmwareDeletionDecision(
            for: sandbox.appendingPathComponent("firmware.ipsw"))
        XCTAssertFalse(decision.isAllowed)
        XCTAssertEqual(decision.reason?.isEmpty, false)
        let text = try source("ExternalPrewarmStore.swift")
        XCTAssertFalse(text.contains("removeItem("))
        XCTAssertFalse(text.contains("trashItem("))
        XCTAssertFalse(text.contains("unlink("))
    }

    func testExternalPrewarmBuildManifestBindingHook() throws {
        let configuration = ExternalPrewarmConfiguration(
            enabled: true,
            rootPath: externalRootPath())
        let environment = externalEnvironment()
        let prepared = ExternalPrewarmStore.prepare(
            configuration: configuration,
            environment: environment)
        let root = try XCTUnwrap(prepared.activeRoot)
        let manifest = validBuildManifestData()
        let digest = sha256Hex(manifest)
        let ipswURL = sandbox.appendingPathComponent("binding.ipsw")

        let bound = ExternalPrewarmStore.bindBuildManifest(
            ipswURL: ipswURL,
            expectedBuildManifestSHA256: digest,
            activeRoot: root,
            provider: { _ in manifest })
        XCTAssertEqual(bound.binding?.buildManifestSHA256, digest)

        let mismatch = ExternalPrewarmStore.bindBuildManifest(
            ipswURL: ipswURL,
            expectedBuildManifestSHA256: String(repeating: "0", count: 64),
            activeRoot: root,
            provider: { _ in manifest })
        XCTAssertEqual(mismatch, .fallbackOfficial(.buildManifestMismatch))

        let invalidHash = ExternalPrewarmStore.bindBuildManifest(
            ipswURL: ipswURL,
            expectedBuildManifestSHA256: "not-a-sha",
            activeRoot: root,
            provider: { _ in manifest })
        XCTAssertEqual(invalidHash, .fallbackOfficial(.buildManifestUnavailable))

        let noRoot = ExternalPrewarmStore.bindBuildManifest(
            ipswURL: ipswURL,
            expectedBuildManifestSHA256: digest,
            activeRoot: nil,
            provider: { _ in manifest })
        XCTAssertEqual(noRoot, .fallbackOfficial(.disabledByUser))

        let routing = ExternalPrewarmStore.routingDecision(
            configuration: configuration,
            ipswURL: ipswURL,
            expectedBuildManifestSHA256: digest,
            environment: environment,
            provider: { _ in manifest })
        XCTAssertTrue(routing.usesExternalPrewarm)
        XCTAssertNil(routing.officialFallbackReason)

        let routingMismatch = ExternalPrewarmStore.routingDecision(
            configuration: configuration,
            ipswURL: ipswURL,
            expectedBuildManifestSHA256: String(repeating: "a", count: 64),
            environment: environment,
            provider: { _ in manifest })
        XCTAssertFalse(routingMismatch.usesExternalPrewarm)
        XCTAssertEqual(
            routingMismatch.officialFallbackReason,
            ExternalPrewarmIssue.buildManifestMismatch.message)
    }

    // MARK: - 2. Restore 后被动端口观察

    func testPostRestoreObserverIsPassiveAndNeverUsesCoordinator() throws {
        let text = try source("PostRestoreObservation.swift")
        XCTAssertFalse(text.contains("ActiveOperationCoordinator"))
        XCTAssertFalse(text.contains("Process("))
        XCTAssertFalse(text.contains("executableURL"))
        XCTAssertTrue(text.contains("isPassiveObservationOnly"))
        XCTAssertTrue(text.contains("sendsDeviceCommands = false"))
        XCTAssertTrue(text.contains("cancel()"))
    }

    func testPostRestoreStateMachineRecordsTransitionsWithoutLocking() {
        let base = Date(timeIntervalSince1970: 1_700_000_000)
        var state = PostRestoreObservationState(
            configuration: PostRestoreObservationConfiguration(
                windowSeconds: 10,
                pollIntervalSeconds: 0.1,
                maximumSamples: 10),
            startedAt: base)
        let dfu = PostRestorePortObservation(
            portKey: "AppleHPM:1",
            displayName: "AppleHPM",
            mode: .dfu,
            ecid: "0011223344")
        state.record(.success([dfu], at: base))
        state.record(.success([dfu], at: base.addingTimeInterval(1)))
        state.record(.failure("ioreg failed", at: base.addingTimeInterval(2)))
        var connected = dfu
        connected = PostRestorePortObservation(
            portKey: connected.portKey,
            displayName: connected.displayName,
            mode: .connected,
            ecid: connected.ecid)
        state.record(.success([connected], at: base.addingTimeInterval(3)))

        let summary = state.summary(
            finishedAt: base.addingTimeInterval(4),
            finishReason: .windowElapsed)
        XCTAssertEqual(summary.sampleCount, 4)
        XCTAssertEqual(summary.failedReadCount, 1)
        XCTAssertEqual(summary.transitions.count, 2)
        XCTAssertEqual(summary.transitions[0].kind, .appeared)
        XCTAssertEqual(summary.transitions[1].kind, .modeChanged)
        XCTAssertEqual(summary.transitions[1].fromMode, .dfu)
        XCTAssertEqual(summary.transitions[1].toMode, .connected)
        XCTAssertEqual(summary.finalPorts.map(\.mode), [.connected])
        XCTAssertTrue(summary.statusText.contains("被动端口观察结束"))
    }

    func testPostRestoreObserverFinishesAtSampleLimit() async {
        let base = Date(timeIntervalSince1970: 1_700_000_000)
        let port = PostRestorePortObservation(
            portKey: "port-a",
            displayName: "Port A",
            mode: .recovery)
        let reader = SequencePortReader(reads: [
            [port], [port], [port], [port],
        ])
        var nowOffset: TimeInterval = 0
        let observer = PostRestoreObservation(
            configuration: PostRestoreObservationConfiguration(
                windowSeconds: 10,
                pollIntervalSeconds: 0.1,
                maximumSamples: 3),
            environment: .init(
                readPorts: { date in
                    .success(reader.next(), at: date)
                },
                nap: { _ in },
                now: {
                    defer { nowOffset += 0.25 }
                    return base.addingTimeInterval(nowOffset)
                }))
        let summary = await observer.run()
        XCTAssertEqual(summary.finishReason, .sampleLimitReached)
        XCTAssertEqual(summary.sampleCount, 3)
        XCTAssertEqual(summary.transitions.count, 1)
        XCTAssertEqual(observer.currentSummary(), summary)
    }

    func testPostRestoreObserverIsCancellable() async {
        let observer = PostRestoreObservation(
            configuration: PostRestoreObservationConfiguration(
                windowSeconds: 60,
                pollIntervalSeconds: 1,
                maximumSamples: 100),
            environment: .init(
                readPorts: { date in .success([], at: date) },
                nap: { _ in
                    try await Task.sleep(nanoseconds: 1_000_000_000)
                },
                now: { Date() }))
        let task = observer.start()
        observer.cancel()
        let summary = await task.value
        XCTAssertEqual(summary.finishReason, .cancelled)
        XCTAssertTrue(summary.wasCancelled)
        XCTAssertFalse(observer.isRunning)
        XCTAssertTrue(observer.isCancelled)
    }

    // MARK: - 3. 睡眠断言

    func testSleepAssertionIsIdempotentAndSessionBound() {
        let probe = SleepProbe()
        let assertion = RestoreSleepAssertion(environment: probe.environment())
        let first = UUID()
        let second = UUID()

        XCTAssertEqual(assertion.begin(sessionID: first), .began)
        XCTAssertEqual(assertion.begin(sessionID: first), .alreadyActive)
        XCTAssertEqual(assertion.begin(sessionID: second),
                       .rejectedOtherSession(activeSessionID: first))
        XCTAssertEqual(probe.beginCalls, 1)
        XCTAssertEqual(probe.liveTokenCount, 1)
        XCTAssertTrue(assertion.isActive)
        XCTAssertEqual(assertion.activeSession, first)

        XCTAssertEqual(assertion.end(sessionID: second),
                       .sessionMismatch(activeSessionID: first))
        XCTAssertEqual(probe.endCalls, 0)
        XCTAssertEqual(assertion.end(), .ended)
        XCTAssertEqual(assertion.end(), .notActive)
        XCTAssertEqual(probe.endCalls, 1)
        XCTAssertEqual(probe.liveTokenCount, 0)
        XCTAssertFalse(assertion.isActive)

        let diagnostics = assertion.diagnostics
        XCTAssertEqual(diagnostics.beginCallCount, 1)
        XCTAssertEqual(diagnostics.endCallCount, 1)
        XCTAssertEqual(diagnostics.completedSessionCount, 1)
        XCTAssertEqual(diagnostics.liveTokenCount, 0)
    }

    func testSleepAssertionDeinitDoesNotLeakToken() {
        let probe = SleepProbe()
        var assertion: RestoreSleepAssertion? = RestoreSleepAssertion(
            environment: probe.environment())
        _ = assertion?.begin(sessionID: UUID())
        XCTAssertEqual(probe.liveTokenCount, 1)
        assertion = nil
        XCTAssertEqual(probe.endCalls, 1)
        XCTAssertEqual(probe.liveTokenCount, 0)
    }

    func testSleepAssertionUnavailableAndProductionOptions() {
        let environment = RestoreSleepAssertion.Environment(
            beginActivity: { _, _ in nil },
            endActivity: { _ in })
        let assertion = RestoreSleepAssertion(environment: environment)
        XCTAssertEqual(assertion.begin(sessionID: UUID()), .unavailable)
        XCTAssertFalse(assertion.isActive)
        XCTAssertEqual(assertion.diagnostics.beginCallCount, 0)

        XCTAssertTrue(
            RestoreSleepAssertion.activityOptions.contains(.userInitiated))
        XCTAssertTrue(
            RestoreSleepAssertion.activityOptions.contains(.idleSystemSleepDisabled))
    }

    // MARK: - 4. 提示音

    func testDFUArrivalSoundDebouncesWithinThreeSeconds() throws {
        let base = Date(timeIntervalSince1970: 1_700_000_000)
        var policy = RestoreAlertSoundPolicy()
        let first = policy.decide(event: .dfuArrival, now: base)
        XCTAssertTrue(first.isPlay)
        XCTAssertEqual(
            try XCTUnwrap(first.playedVolume),
            0.55,
            accuracy: 0.0001)
        XCTAssertTrue(
            policy.decide(event: .dfuArrival, now: base.addingTimeInterval(1))
                .isPlay == false)
        if case .suppressed(_, let reason) = policy.decide(
            event: .dfuArrival,
            now: base.addingTimeInterval(2)) {
            XCTAssertEqual(reason, .debounced)
        } else {
            XCTFail("expected debounced suppression")
        }
        XCTAssertTrue(
            policy.decide(event: .dfuArrival, now: base.addingTimeInterval(3.5))
                .isPlay)
    }

    func testFailureAndLeafStallSoundPlaysOncePerSession() {
        let base = Date(timeIntervalSince1970: 1_700_000_000)
        var policy = RestoreAlertSoundPolicy()
        XCTAssertTrue(policy.decide(event: .failure, now: base).isPlay)
        XCTAssertFalse(
            policy.decide(event: .failure, now: base.addingTimeInterval(30))
                .isPlay)
        if case .suppressed(_, let reason) = policy.decide(
            event: .failure,
            now: base.addingTimeInterval(60)) {
            XCTAssertEqual(reason, .alreadyPlayedThisSession)
        } else {
            XCTFail("expected once-per-session suppression")
        }
        policy.beginSession()
        XCTAssertTrue(
            policy.decide(event: .failure, now: base.addingTimeInterval(90)).isPlay)
    }

    func testAlertVolumeClampedAndMutePrecedence() {
        var settings = RestoreAlertSoundSettings.default
        settings.dfuArrival.volume = 5
        settings.success.volume = -1
        settings.failure.volume = .nan
        settings = settings.sanitized()
        XCTAssertEqual(settings.dfuArrival.volume, 1)
        XCTAssertEqual(settings.success.volume, 0)
        XCTAssertEqual(settings.failure.volume, 0)

        var policy = RestoreAlertSoundPolicy(settings: settings)
        settings.isMuted = true
        policy.settings = settings
        if case .suppressed(_, let reason) = policy.decide(
            event: .success,
            now: Date(timeIntervalSince1970: 10)) {
            XCTAssertEqual(reason, .totalMute)
        } else {
            XCTFail("mute must win over all events")
        }

        var disabledSettings = RestoreAlertSoundSettings.default
        disabledSettings.failure.isEnabled = false
        var disabledPolicy = RestoreAlertSoundPolicy(settings: disabledSettings)
        if case .suppressed(_, let reason) = disabledPolicy.decide(
            event: .failure,
            now: Date(timeIntervalSince1970: 20)) {
            XCTAssertEqual(reason, .eventDisabled)
        } else {
            XCTFail("disabled event must not play")
        }
    }

    func testAlertPreviewBypassesMuteButHonorsVolume() {
        var settings = RestoreAlertSoundSettings.default
        settings.isMuted = true
        settings.success.volume = 0.25
        let policy = RestoreAlertSoundPolicy(settings: settings)
        let preview = policy.preview(event: .success)
        XCTAssertTrue(preview.isPlay)
        XCTAssertEqual(preview.playedVolume ?? -1, 0.25, accuracy: 0.0001)
    }

    @MainActor
    func testAlertStorePersistsSettingsAndClampsPlayerVolume() throws {
        let suiteName = "r11-alert-\(UUID().uuidString)"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suiteName))
        defer { defaults.removePersistentDomain(forName: suiteName) }
        let recorder = PlaybackRecorder()
        let player = RestoreAlertSounds.PlaybackEnvironment { name, volume in
            recorder.plays.append((name, volume))
            return true
        }
        let store = RestoreAlertSounds(defaults: defaults, environment: player)
        store.setMuted(false)
        store.setVolume(5, for: .dfuArrival)
        let decision = store.play(
            .dfuArrival,
            now: Date(timeIntervalSince1970: 1_700_000_000))
        XCTAssertTrue(decision.isPlay)
        XCTAssertEqual(recorder.plays.count, 1)
        XCTAssertEqual(recorder.plays[0].1, 1.0)

        let reloaded = RestoreAlertSounds(defaults: defaults, environment: player)
        XCTAssertEqual(reloaded.settings[.dfuArrival].volume, 1)
        XCTAssertFalse(reloaded.settings.isMuted)

        store.setMuted(true)
        XCTAssertFalse(store.play(.success, now: Date()).isPlay)
        let preview = store.preview(.success)
        XCTAssertTrue(preview.isPlay)
    }

    // MARK: - 5. 固件拖放导入

    func testValidIPSWDropIsAcceptedWithBuildManifestDigest() throws {
        let url = try makeValidIPSW()
        let result = FirmwareDropImport.inspect(url: url)
        let candidate = try XCTUnwrap(result.candidate)
        XCTAssertTrue(result.isAccepted)
        XCTAssertEqual(candidate.fileName, "valid.ipsw")
        XCTAssertEqual(candidate.zipEntryCount, 2)
        XCTAssertFalse(candidate.isZIP64)
        XCTAssertEqual(
            candidate.buildManifestSHA256,
            sha256Hex(validBuildManifestData()))
        XCTAssertGreaterThan(candidate.buildManifestByteCount, 0)
    }

    func testBadExtensionAndNonZIPAreRejectedWithReason() throws {
        let textFile = sandbox.appendingPathComponent("notes.txt")
        try Data("hello".utf8).write(to: textFile)
        XCTAssertEqual(
            FirmwareDropImport.inspect(url: textFile).rejection?.reason,
            .unsupportedExtension)

        let empty = sandbox.appendingPathComponent("empty.ipsw")
        try Data().write(to: empty)
        XCTAssertEqual(
            FirmwareDropImport.inspect(url: empty).rejection?.reason,
            .emptyFile)

        let garbage = sandbox.appendingPathComponent("garbage.ipsw")
        try Data(repeating: 0, count: 256).write(to: garbage)
        let garbageReason = FirmwareDropImport.inspect(url: garbage).rejection?.reason
        XCTAssertTrue(
            garbageReason == .endOfCentralDirectoryMissing
                || garbageReason == .notAZIPArchive,
            "unexpected reason: \(String(describing: garbageReason))")

        let missing = sandbox.appendingPathComponent("missing.ipsw")
        XCTAssertEqual(
            FirmwareDropImport.inspect(url: missing).rejection?.reason,
            .notAFirmwareFile)
    }

    func testIPSWWithoutBuildManifestIsRejected() throws {
        let url = try makeStoredZIP(
            named: "no-manifest.ipsw",
            entries: [("Payload/Core.dmg", Data(repeating: 0x11, count: 512))])
        let rejection = try XCTUnwrap(
            FirmwareDropImport.inspect(url: url).rejection)
        XCTAssertEqual(rejection.reason, .buildManifestMissing)
        XCTAssertTrue(rejection.message.contains("BuildManifest.plist"))
    }

    func testIPSWWithDuplicateBuildManifestIsRejected() throws {
        let manifest = validBuildManifestData()
        let url = try makeStoredZIP(
            named: "duplicate.ipsw",
            entries: [
                ("BuildManifest.plist", manifest),
                ("BuildManifest.plist", manifest),
            ])
        XCTAssertEqual(
            FirmwareDropImport.inspect(url: url).rejection?.reason,
            .duplicateBuildManifest)
    }

    func testIPSWWithInvalidBuildManifestIsRejected() throws {
        let url = try makeStoredZIP(
            named: "bad-plist.ipsw",
            entries: [("BuildManifest.plist", Data("not a plist".utf8))])
        XCTAssertEqual(
            FirmwareDropImport.inspect(url: url).rejection?.reason,
            .buildManifestInvalid)
    }

    func testTruncatedIPSWIsRejected() throws {
        let valid = try makeValidIPSW(named: "source.ipsw")
        let data = try Data(contentsOf: valid)
        let truncated = sandbox.appendingPathComponent("truncated.ipsw")
        try data.prefix(data.count - 10).write(to: truncated)
        let reason = FirmwareDropImport.inspect(url: truncated).rejection?.reason
        XCTAssertTrue(
            reason == .endOfCentralDirectoryMissing
                || reason == .centralDirectoryTruncated,
            "unexpected reason: \(String(describing: reason))")
    }

    func testSymlinkIPSWIsRejectedWithoutFollowing() throws {
        let valid = try makeValidIPSW(named: "real.ipsw")
        let link = sandbox.appendingPathComponent("link.ipsw")
        try FileManager.default.createSymbolicLink(
            atPath: link.path,
            withDestinationPath: valid.path)
        XCTAssertEqual(
            FirmwareDropImport.inspect(url: link).rejection?.reason,
            .symbolLinkRefused)
    }

    func testDeflatedIPSWIsReadable() throws {
        try requireZipCLI()
        let directory = sandbox.appendingPathComponent(
            "deflate-src",
            isDirectory: true)
        try FileManager.default.createDirectory(
            at: directory,
            withIntermediateDirectories: true)
        let manifestURL = directory.appendingPathComponent("BuildManifest.plist")
        try validBuildManifestData().write(to: manifestURL)
        let archive = sandbox.appendingPathComponent("deflated.zip")
        let process = Process()
        process.executableURL = URL(fileURLWithPath: "/usr/bin/zip")
        process.arguments = [
            "-j", "-q", archive.path, manifestURL.path,
        ]
        try process.run()
        process.waitUntilExit()
        guard process.terminationStatus == 0 else {
            throw XCTSkip("zip CLI failed with \(process.terminationStatus)")
        }
        let ipsw = sandbox.appendingPathComponent("deflated.ipsw")
        try FileManager.default.moveItem(at: archive, to: ipsw)
        let result = FirmwareDropImport.inspect(url: ipsw)
        XCTAssertTrue(
            result.isAccepted,
            "deflated IPSW rejected: \(String(describing: result.rejection?.reason))")
    }

    func testTrashActionIsExplicitNonDestructiveAndRefusesUnsafeTargets() throws {
        let valid = try makeValidIPSW(named: "trash-ok.ipsw")
        XCTAssertTrue(FirmwareDropImport.trashDecision(for: valid).isAllowed)

        let textFile = sandbox.appendingPathComponent("bad.txt")
        try Data("x".utf8).write(to: textFile)
        XCTAssertFalse(FirmwareDropImport.trashDecision(for: textFile).isAllowed)

        let directory = sandbox.appendingPathComponent("dir.ipsw", isDirectory: true)
        try FileManager.default.createDirectory(
            at: directory,
            withIntermediateDirectories: true)
        XCTAssertFalse(FirmwareDropImport.trashDecision(for: directory).isAllowed)

        let link = sandbox.appendingPathComponent("trash-link.ipsw")
        try FileManager.default.createSymbolicLink(
            atPath: link.path,
            withDestinationPath: valid.path)
        guard case .refused(let reason, _) = FirmwareDropImport.trashDecision(for: link) else {
            return XCTFail("symlink trash must be refused")
        }
        XCTAssertEqual(reason, .symbolLinkRefused)

        var trashed: URL?
        let injected = FirmwareDropImport.moveRejectedPackageToTrash(valid) { url in
            trashed = url
            return URL(fileURLWithPath: "/tmp/Trash/injected.ipsw")
        }
        XCTAssertEqual(injected.outcome, .moved)
        XCTAssertEqual(trashed, valid)
        XCTAssertTrue(FileManager.default.fileExists(atPath: valid.path),
                      "injected trash must not delete the source")
        XCTAssertFalse(FirmwareDropImport.automaticallyExecutesRestore)
        XCTAssertFalse(FirmwareDropImport.automaticallyDeletesPackages)

        let text = try source("FirmwareDropImport.swift")
        XCTAssertFalse(text.contains("removeItem("))
        XCTAssertEqual(
            text.components(separatedBy: "trashItem(").count - 1,
            1,
            "only the explicit trash API may call trashItem")
    }

    // MARK: - 6. 进度策略

    func testModeWeightsMatchProductContract() {
        XCTAssertEqual(RestoreProgressWeights.mRestore.preparation, 0.10, accuracy: 0.0001)
        XCTAssertEqual(RestoreProgressWeights.mRestore.execution, 0.80, accuracy: 0.0001)
        XCTAssertEqual(RestoreProgressWeights.mRestore.finalization, 0.10, accuracy: 0.0001)
        XCTAssertEqual(RestoreProgressWeights.reviveOrT2.preparation, 0.20, accuracy: 0.0001)
        XCTAssertEqual(RestoreProgressWeights.reviveOrT2.execution, 0.65, accuracy: 0.0001)
        XCTAssertEqual(RestoreProgressWeights.reviveOrT2.finalization, 0.15, accuracy: 0.0001)
        for mode in RestoreProgressMode.allCases {
            XCTAssertEqual(
                RestoreProgressWeights.weights(for: mode).total, 1, accuracy: 0.0001)
        }
        XCTAssertEqual(
            RestoreProgressWeights.weights(for: .mRestore),
            .mRestore)
        XCTAssertEqual(
            RestoreProgressWeights.weights(for: .reviveOrT2),
            .reviveOrT2)
    }

    func testPrewarmStartsAtPreparationAndProgressIsMonotonic() {
        let base = Date(timeIntervalSince1970: 1_700_000_000)
        var policy = RestoreProgressPolicy(mode: .mRestore, prewarmEnabled: true)
        XCTAssertTrue(policy.startsAtPreparation)
        policy.start(now: base)
        XCTAssertEqual(policy.overallFraction, 0)
        XCTAssertEqual(policy.stage, .preparation)
        XCTAssertEqual(policy.displayPercent, 0)

        XCTAssertTrue(policy.update(stage: .preparation, stageFraction: 0.5, now: base))
        XCTAssertEqual(policy.overallFraction ?? -1, 0.05, accuracy: 0.0001)
        // 同一个阶段回退：整体进度单调不回退。
        XCTAssertTrue(policy.update(stage: .preparation, stageFraction: 0.2, now: base))
        XCTAssertEqual(policy.overallFraction ?? -1, 0.05, accuracy: 0.0001)
        XCTAssertTrue(policy.update(stage: .execution, stageFraction: 0.5, now: base))
        XCTAssertEqual(policy.overallFraction ?? -1, 0.50, accuracy: 0.0001)
        XCTAssertFalse(policy.update(stage: .preparation, stageFraction: 1, now: base))
        XCTAssertEqual(policy.stage, .execution)

        let nonPrewarm = RestoreProgressPolicy(mode: .reviveOrT2)
        XCTAssertFalse(nonPrewarm.startsAtPreparation)
    }

    func testProgressIsCappedAt99UntilAuthoritativeSuccess() {
        let base = Date(timeIntervalSince1970: 1_700_000_000)
        var policy = RestoreProgressPolicy(mode: .mRestore)
        policy.start(now: base)
        policy.update(stage: .finalization, stageFraction: 1, now: base)
        XCTAssertEqual(policy.overallFraction ?? -1, 1, accuracy: 0.0001)
        XCTAssertEqual(policy.displayPercent, 99)
        XCTAssertNil(policy.terminal)

        var nonAuthoritative = policy
        nonAuthoritative.finish(.success, authoritativeSuccess: false, now: base)
        XCTAssertEqual(nonAuthoritative.displayPercent, 99)
        XCTAssertFalse(nonAuthoritative.isAuthoritativeSuccess)

        var authoritative = RestoreProgressPolicy(mode: .mRestore)
        authoritative.start(now: base)
        authoritative.update(stage: .finalization, stageFraction: 1, now: base)
        authoritative.finish(.success, authoritativeSuccess: true, now: base)
        XCTAssertEqual(authoritative.displayPercent, 100)
        XCTAssertTrue(authoritative.isAuthoritativeSuccess)
        XCTAssertEqual(authoritative.terminal, .success)
    }

    func testFailureAndCancelFreezeProgress() {
        let base = Date(timeIntervalSince1970: 1_700_000_000)
        var failure = RestoreProgressPolicy(mode: .mRestore)
        failure.start(now: base)
        failure.update(stage: .execution, stageFraction: 0.25, now: base)
        let frozenFraction = failure.overallFraction
        failure.finish(.failure, now: base.addingTimeInterval(1))
        XCTAssertTrue(failure.isFrozen)
        XCTAssertEqual(failure.overallFraction, frozenFraction)
        XCTAssertFalse(
            failure.update(stage: .execution, stageFraction: 0.9,
                           now: base.addingTimeInterval(2)))
        XCTAssertEqual(failure.overallFraction, frozenFraction)
        XCTAssertEqual(failure.terminal, .failure)
        XCTAssertEqual(failure.terminalAt, base.addingTimeInterval(1))

        var cancelled = RestoreProgressPolicy(mode: .reviveOrT2)
        cancelled.start(now: base)
        cancelled.update(stage: .preparation, stageFraction: 0.5, now: base)
        let cancelledFraction = cancelled.overallFraction
        cancelled.finish(.cancelled, now: base.addingTimeInterval(2))
        XCTAssertTrue(cancelled.isFrozen)
        XCTAssertEqual(cancelled.overallFraction, cancelledFraction)
        cancelled.observeASR(percent: 50, now: base.addingTimeInterval(3))
        XCTAssertNil(cancelled.asrPercent)
    }

    func testASRETARequiresFivePercentAndFiveSecondDebounce() {
        let base = Date(timeIntervalSince1970: 1_700_000_000)
        var policy = RestoreProgressPolicy(mode: .mRestore)
        policy.start(now: base)
        policy.observeASR(percent: 4, now: base)
        XCTAssertEqual(policy.asrETAState(at: base.addingTimeInterval(10)), .unavailable)
        XCTAssertNil(policy.asrETASeconds(at: base.addingTimeInterval(10)))

        policy.observeASR(percent: 5, now: base.addingTimeInterval(1))
        XCTAssertEqual(
            policy.asrETAState(at: base.addingTimeInterval(2)),
            .debouncing(remainingSeconds: 4))
        policy.observeASR(percent: 20, now: base.addingTimeInterval(3))
        XCTAssertEqual(
            policy.asrETAState(at: base.addingTimeInterval(4)),
            .debouncing(remainingSeconds: 2))
        let eta = policy.asrETASeconds(at: base.addingTimeInterval(6))
        let unwrapped = eta ?? -1
        // (20-5)% / 5s = 3%/s；剩余 80% → ~26.7s。
        XCTAssertEqual(unwrapped, 26.666, accuracy: 0.5)
        policy.finish(.success, authoritativeSuccess: true, now: base.addingTimeInterval(7))
        XCTAssertNil(policy.asrETASeconds(at: base.addingTimeInterval(8)))
    }

    func testLeafStallAmberAndSilentHeartbeatNotices() {
        let base = Date(timeIntervalSince1970: 1_700_000_000)
        var policy = RestoreProgressPolicy(mode: .mRestore)
        policy.start(now: base)
        policy.update(stage: .execution, stageFraction: 0.2, now: base)
        policy.noteLeafActivity(now: base)

        XCTAssertNil(policy.leafStallSeconds(at: base.addingTimeInterval(29)))
        let stall = policy.leafStallSeconds(at: base.addingTimeInterval(31))
        XCTAssertEqual(stall ?? 0, 31, accuracy: 0.001)

        let early = policy.notices(at: base.addingTimeInterval(16))
        XCTAssertTrue(early.contains { $0.kind == .silentHeartbeat })
        XCTAssertEqual(
            early.first { $0.kind == .silentHeartbeat }?.severity,
            .info)
        XCTAssertFalse(early.contains { $0.kind == .leafStallAmber })

        let late = policy.notices(at: base.addingTimeInterval(31))
        XCTAssertEqual(
            late.first { $0.kind == .silentHeartbeat }?.severity,
            .amber)
        XCTAssertEqual(
            late.first { $0.kind == .leafStallAmber }?.severity,
            .amber)
        XCTAssertTrue(
            late.first { $0.kind == .leafStallAmber }?.text.contains("31") == true)
    }

    func testProgressAnchorsAreOrderedAndNavigable() {
        let base = Date(timeIntervalSince1970: 1_700_000_000)
        var policy = RestoreProgressPolicy(mode: .mRestore)
        policy.start(now: base)
        policy.update(stage: .execution, stageFraction: 0.1, now: base)
        policy.observeASR(percent: 6, now: base)
        policy.noteLeafActivity(now: base)
        policy.update(stage: .finalization, stageFraction: 0.1, now: base)
        policy.finish(.success, authoritativeSuccess: true, now: base)

        let kinds = policy.anchors.map(\.kind)
        XCTAssertEqual(
            kinds,
            [.preparation, .execution, .asr, .leafActivity, .finalization, .terminal])
        XCTAssertEqual(policy.currentAnchorIndex, policy.anchors.count - 1)
        XCTAssertEqual(policy.nextAnchorIndex(after: nil), 0)
        XCTAssertEqual(policy.nextAnchorIndex(after: 0), 1)
        XCTAssertEqual(policy.nextAnchorIndex(after: policy.anchors.count - 1), nil)
        XCTAssertEqual(policy.previousAnchorIndex(before: nil), policy.anchors.count - 1)
        XCTAssertEqual(policy.previousAnchorIndex(before: 0), nil)
        XCTAssertEqual(
            RestoreProgressPolicy.nextAnchorIndex(after: 3, count: 4), nil)
        XCTAssertEqual(
            RestoreProgressPolicy.previousAnchorIndex(before: 0, count: 4), nil)
    }

    // MARK: - 7. 五态展示契约

    func testFiveStatesEachHaveExactlyOneSolidPrimary() {
        let context = R11StateContext()
        for state in R11WorkflowState.allCases {
            let presentation = R11StatePresenter.presentation(
                for: state,
                context: context)
            XCTAssertTrue(
                presentation.hasExactlyOnePrimaryAction,
                "\(state) must have exactly one primary action")
            XCTAssertNotNil(presentation.primaryAction)
            XCTAssertEqual(presentation.preservesUnderlyingState, true)
            XCTAssertFalse(presentation.title.isEmpty)
            XCTAssertFalse(presentation.message.isEmpty)
        }
        XCTAssertEqual(R11WorkflowState.allCases.count, 5)
    }

    func testDisabledActionsExposeInlineReasons() throws {
        let presentation = R11StatePresenter.presentation(
            for: .idle,
            context: R11StateContext())
        let dfuAction = try XCTUnwrap(
            presentation.actions.first { $0.kind == .enterDFU })
        XCTAssertFalse(dfuAction.isEnabled)
        XCTAssertEqual(dfuAction.disabledReason?.isEmpty, false)
        XCTAssertGreaterThanOrEqual(presentation.inlineDisabledReasons.count, 2)

        let text = try source("R11StateViews.swift")
        XCTAssertTrue(text.contains("Text(L10n.t(reason))"))
        XCTAssertTrue(text.contains("r11-disabled-reason-"))
        XCTAssertFalse(text.contains(".help("))
    }

    func testT2ShowsBridgeOSBannerInAllStates() {
        var context = R11StateContext()
        context.isT2 = true
        for state in R11WorkflowState.allCases {
            let presentation = R11StatePresenter.presentation(
                for: state,
                context: context)
            XCTAssertEqual(presentation.banner, .bridgeOS, "\(state)")
        }
    }

    func testPortLevelDFUEntryIsRetainedInEveryState() {
        let entry = R11PortDFUEntry(
            portKey: "AppleHPM:2",
            controllerName: "AppleHPM",
            portNumber: 2,
            rid: 7)
        var context = R11StateContext()
        context.port = entry
        for state in R11WorkflowState.allCases {
            let presentation = R11StatePresenter.presentation(
                for: state,
                context: context)
            XCTAssertEqual(presentation.dfuEntry, entry, "\(state)")
            XCTAssertTrue(presentation.dfuEntryRetained, "\(state)")
        }
    }

    func testSheetUsesExplicitCloseAndNoKeyboardDefaultAction() throws {
        var context = R11StateContext()
        context.isSheet = true
        let presentation = R11StatePresenter.presentation(
            for: .executing,
            context: context)
        XCTAssertTrue(presentation.showsExplicitClose)
        XCTAssertEqual(presentation.closeTitle, "×")

        let text = try source("R11StateViews.swift")
        XCTAssertTrue(text.contains("r11-sheet-close"))
        XCTAssertTrue(text.contains("xmark"))
        XCTAssertTrue(text.contains("\"×\""))
        XCTAssertFalse(text.contains("keyboardShortcut"))
        XCTAssertFalse(text.contains(".defaultAction"))
        XCTAssertTrue(text.contains("R11PrimaryActionButtonStyle"))
    }

    func testExecutingStateKeepsUnderlyingTaskAndGatesCancel() throws {
        var context = R11StateContext()
        context.isSheet = false
        context.hasUnderlyingTask = true
        context.isCancellable = false
        let presentation = R11StatePresenter.presentation(
            for: .executing,
            context: context)
        XCTAssertTrue(presentation.preservesUnderlyingState)
        XCTAssertEqual(presentation.primaryAction?.kind, .viewProgress)
        let cancel = try XCTUnwrap(
            presentation.actions.first { $0.kind == .cancelRestore })
        XCTAssertFalse(cancel.isEnabled)
        XCTAssertTrue(cancel.requiresConfirmation)
        XCTAssertTrue(cancel.isDestructive)
        XCTAssertEqual(cancel.disabledReason?.isEmpty, false)

        let text = try source("R11StateViews.swift")
        XCTAssertTrue(text.contains("关闭此面板不会终止或清除底层 Restore 任务。"))
    }

    func testDfuStateGatesStartRestoreWithReason() throws {
        var context = R11StateContext()
        context.canStart = false
        context.startDisabledReason = "目标尚未通过启动前检查。"
        context.canEnterDFU = false
        context.enterDFUDisabledReason = "端口正被其他会话占用。"
        context.port = R11PortDFUEntry(
            portKey: "AppleHPM:1",
            controllerName: "AppleHPM",
            portNumber: 1,
            rid: 4)
        let presentation = R11StatePresenter.presentation(
            for: .dfu,
            context: context)
        let start = try XCTUnwrap(
            presentation.actions.first { $0.kind == .startRestore })
        XCTAssertTrue(start.isPrimary)
        XCTAssertFalse(start.isEnabled)
        XCTAssertEqual(start.disabledReason, "目标尚未通过启动前检查。")
        let enterDFU = try XCTUnwrap(
            presentation.actions.first { $0.kind == .enterDFU })
        XCTAssertFalse(enterDFU.isEnabled)
        XCTAssertEqual(enterDFU.disabledReason, "端口正被其他会话占用。")
    }
}

// MARK: - 测试替身

private final class SequencePortReader {
    private let reads: [[PostRestorePortObservation]]
    private var index = 0
    private let lock = NSLock()

    init(reads: [[PostRestorePortObservation]]) {
        self.reads = reads
    }

    func next() -> [PostRestorePortObservation] {
        lock.lock()
        defer { lock.unlock() }
        let value = reads[min(index, reads.count - 1)]
        index += 1
        return value
    }
}

private final class SleepProbe {
    var beginCalls = 0
    var endCalls = 0
    var tokens: [NSObject] = []

    var liveTokenCount: Int { tokens.count }

    func environment() -> RestoreSleepAssertion.Environment {
        RestoreSleepAssertion.Environment(
            beginActivity: { _, _ in
                self.beginCalls += 1
                let token = NSObject()
                self.tokens.append(token)
                return token
            },
            endActivity: { token in
                self.endCalls += 1
                self.tokens.removeAll { $0 === token }
            })
    }
}

private final class PlaybackRecorder {
    var plays: [(String, Double)] = []
}

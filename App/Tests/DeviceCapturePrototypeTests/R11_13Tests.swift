import XCTest
@testable import DeviceCapturePrototype

final class R11_13Tests: XCTestCase {
    func testPrewarmUIProgressUsesHelperStagesNotCfgutil() {
        let tracker = PrewarmUIProgressTracker()
        let dfu = tracker.ingest(
            "<DFU Device 0x1>: operation 2 progress 99")
        XCTAssertEqual(dfu?.stepText, "第 1/4 步：DFU 引导传输")
        XCTAssertEqual(dfu?.overallFraction ?? 0, 0.0796, accuracy: 0.0001)
        let transition = tracker.ingest(
            "Changing state from 'Restoring' to 'Transitioning'")
        XCTAssertEqual(transition?.overallFraction, 0.09)
        let recovery = tracker.ingest("Recovery mode device connected")
        XCTAssertEqual(recovery?.overallFraction, 0.11)
    }

    func testPrewarmTrackerReplaysRealSequenceMonotonically() {
        let tracker = PrewarmUIProgressTracker()
        let lines = [
            "Requesting TSS response",
            "<DFU Device 0x1>: operation 2 progress 99",
            "DFU succeeded",
            "Recovery mode device connected",
            "Requesting TSS response",
            "<Restore Device 0x1>: operation 13 progress 21",
            "<Restore Device 0x1>: operation 80 progress 100",
            "<Restore Device 0x1>: operation 78 progress 62",
            "<Restore Device 0x1>: operation 78 progress 100",
            "Using bootability bundle",
            "seal_system_volume",
            "BootedOS mode device connected",
            #"{"event":"callback","status":"Successful"}"#,
        ]
        var fractions: [Double] = []
        var titles: [String] = []
        for line in lines {
            if let update = tracker.ingest(line) {
                titles.append(update.stepText)
                if let fraction = update.overallFraction { fractions.append(fraction) }
            }
        }
        XCTAssertEqual(titles.first, "第 1/4 步：DFU 引导传输")
        XCTAssertTrue(titles.contains("第 2/4 步：切入恢复环境"))
        XCTAssertTrue(titles.contains("第 3/4 步：写入系统镜像"))
        XCTAssertTrue(titles.contains("第 4/4 步：固件写入与系统收尾"))
        XCTAssertFalse(titles.contains("DFU 传输 62%"))
        XCTAssertEqual(fractions, fractions.sorted())
        XCTAssertTrue(fractions.contains { abs($0 - 0.234) < 0.0001 })
        XCTAssertTrue(fractions.contains { abs($0 - 0.5872) < 0.0001 })
        XCTAssertTrue(fractions.contains { abs($0 - 0.61) < 0.0001 })
        XCTAssertEqual(fractions.last, 0.98)
    }

    func testInterruptedNoTerminalClassifiesAsCanceled() {
        XCTAssertEqual(
            PrewarmOutcomeClassification.restoreOutcome(
                status: .noTerminal, interrupted: true,
                exitCode: 143, finalReason: "STOPPED_BY_SIGNAL",
                finalInterrupted: true, finalTerminal: false),
            .canceled)
        XCTAssertEqual(
            PrewarmOutcomeClassification.restoreOutcome(
                status: .noTerminal, interrupted: false),
            .unknown)
    }

    func testProgressPercentMatchesBarFraction() {
        XCTAssertEqual(RestoreProgressPercent.text(for: 0.5), "50%")
        XCTAssertEqual(RestoreProgressPercent.text(for: 0), "0%")
        XCTAssertEqual(RestoreProgressPercent.text(for: 1), "100%")
        XCTAssertEqual(RestoreProgressPercent.text(for: nil), "—")
    }

    func testPrewarmCompatibilityGateRejectsOnlyKnown27Plus() {
        XCTAssertEqual(PrewarmCompatibility.status(productVersion: "15.7"), .supported)
        XCTAssertEqual(PrewarmCompatibility.status(productVersion: "26.6"), .supported)
        XCTAssertEqual(PrewarmCompatibility.status(productVersion: "27.2.1"), .supported)
        XCTAssertEqual(PrewarmCompatibility.status(productVersion: nil),
                       .unknown(reason: "固件版本未知，暂不启用预热"))
        XCTAssertEqual(PrewarmCompatibility.status(productVersion: "28.0"),
                       .unsupported(reason: "macOS 28 预热通道待真机验证，本次使用官方 cfgutil"))
        for bad in ["", "27beta", "26.bad", "26..1", "beta", "26."] {
            guard case .unknown = PrewarmCompatibility.status(productVersion: bad) else {
                return XCTFail("expected unknown for \(bad)")
            }
        }
    }

    func testCancelClassificationRequires143SignalReason() {
        XCTAssertEqual(PrewarmOutcomeClassification.restoreOutcome(
            status: .noTerminal, interrupted: true,
            exitCode: 143, finalReason: "STOPPED_BY_SIGNAL",
            finalInterrupted: true, finalTerminal: false), .canceled)
        XCTAssertEqual(PrewarmOutcomeClassification.restoreOutcome(
            status: .noTerminal, interrupted: true,
            exitCode: 143, finalReason: "TERMINAL_TIMEOUT"), .unknown)
        XCTAssertEqual(PrewarmOutcomeClassification.restoreOutcome(
            status: .noTerminal, interrupted: true, exitCode: nil), .unknown)
        XCTAssertEqual(PrewarmOutcomeClassification.restoreOutcome(
            status: .protocolError, interrupted: true,
            exitCode: 143, finalReason: "STOPPED_BY_SIGNAL"), .unknown)
    }

    func testPrewarmRequestPassesOriginalIPSWPath() {
        let request = PrewarmRestoreRequest(
            helperURL: URL(fileURLWithPath: "/tmp/helper"),
            bundleURL: URL(fileURLWithPath: "/tmp/bundle"),
            originalIPSWPath: URL(fileURLWithPath: "/tmp/UniversalMac_27.2.1.ipsw"),
            logURL: URL(fileURLWithPath: "/tmp/helper.log"),
            outputDirectoryURL: URL(fileURLWithPath: "/tmp/out"),
            sessionSaltHex: String(repeating: "0", count: 32),
            expectedFingerprint: String(repeating: "a", count: 64),
            cpid: 0x8112, bdid: 0x28,
            confirmErase: true)
        XCTAssertTrue(request.arguments.contains("--original-ipsw-path"))
        XCTAssertTrue(request.arguments.contains("/tmp/UniversalMac_27.2.1.ipsw"))
    }

    func testEffectiveFractionPrefersRealStageOverZeroOverall() {
        XCTAssertEqual(RestoreProgressPercent.effectiveFraction(
            overall: 0, stage: 0.495), 0.495)
        XCTAssertEqual(RestoreProgressPercent.text(for:
            RestoreProgressPercent.effectiveFraction(
                overall: 0, stage: 0.495)), "50%")
        XCTAssertEqual(RestoreProgressPercent.effectiveFraction(
            overall: nil, stage: 0.5), 0.5)
        XCTAssertEqual(RestoreProgressPercent.effectiveFraction(
            overall: 0.7, stage: 0.5), 0.7)
        XCTAssertEqual(RestoreProgressPercent.effectiveFraction(
            overall: 0, stage: 0), 0)
        XCTAssertNil(RestoreProgressPercent.effectiveFraction(
            overall: nil, stage: nil))
    }
}

@MainActor
final class R11_13_2EntranceTests: XCTestCase {
    func testFirmwareLibraryPrewarmEligibilityRejects27AndUnknownNames() throws {
        let root = FileManager.default.temporaryDirectory
            .appendingPathComponent("r1132-elig-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        let manager = PrewarmBundleManager()
        for name in [
            "UniversalMac_28.0_27A100_Restore.ipsw",
            "UniversalMac_beta_26B131_Restore.ipsw",
        ] {
            let url = root.appendingPathComponent(name)
            try Data("fixture".utf8).write(to: url)
            XCTAssertEqual(manager.prewarmEligibility(for: url),
                           .versionUnsupported)
            XCTAssertFalse(manager.canPrewarm(ipswURL: url))
        }
        let ok = root.appendingPathComponent(
            "UniversalMac_26.6_25G100_Restore.ipsw")
        try Data("fixture".utf8).write(to: ok)
        XCTAssertEqual(manager.prewarmEligibility(for: ok), .eligible)
        let macOS27 = root.appendingPathComponent(
            "UniversalMac_27.2.1_26B131_Restore.ipsw")
        try Data("fixture".utf8).write(to: macOS27)
        XCTAssertEqual(manager.prewarmEligibility(for: macOS27), .eligible)
    }

    func testDeepRoutingVersionParserRejects27AndUnknown() {
        XCTAssertEqual(
            PrewarmCompatibility.productVersion(
                fromIPSWFileName: "UniversalMac_27.2.1_26B131_Restore.ipsw"),
            "27.2.1")
        XCTAssertTrue(PrewarmCompatibility.status(
            productVersion: PrewarmCompatibility.productVersion(
                fromIPSWFileName: "UniversalMac_27.2.1_26B131_Restore.ipsw"))
            .allowsPrewarm)
        XCTAssertNil(PrewarmCompatibility.productVersion(
            fromIPSWFileName: "restore_bundle_abc"))
        XCTAssertFalse(PrewarmCompatibility.status(productVersion: nil)
            .allowsPrewarm)
    }
}

@MainActor
final class R11_13_3ForceOfficialTests: XCTestCase {
    func testForceOfficialBlocksPrewarmQueue() {
        let key = "ui.forceOfficialCfgutilOnly"
        let previous = UserDefaults.standard.object(forKey: key)
        UserDefaults.standard.set(true, forKey: key)
        defer {
            if let previous {
                UserDefaults.standard.set(previous, forKey: key)
            } else {
                UserDefaults.standard.removeObject(forKey: key)
            }
        }
        let manager = PrewarmBundleManager()
        let url = FileManager.default.temporaryDirectory
            .appendingPathComponent(
                "UniversalMac_26.6_25G100_Restore.ipsw")
        try? Data("fixture".utf8).write(to: url)
        manager.enqueuePrewarm(ipswURL: url)
        XCTAssertTrue(manager.queuedPrewarmPaths.isEmpty)
        XCTAssertTrue(manager.lastError?.contains("强制官方") == true)
        try? FileManager.default.removeItem(at: url)
    }
}

@MainActor
final class R11_14_3Tests: XCTestCase {
    func testProductionAdapterCarriesFinalSignalFields() {
        let outcome = PrewarmRestoreOutcome(
            status: .noTerminal,
            fallbackSuggested: false,
            terminalStatus: nil,
            exitCode: 143,
            interrupted: true,
            malformedLineCount: 0,
            asyncRestoreStarted: true,
            bundleUnchanged: nil,
            diagnostics: ["HELPER_FINAL:STOPPED_BY_SIGNAL"],
            finalReason: "STOPPED_BY_SIGNAL",
            finalInterrupted: true,
            finalTerminal: false)
        XCTAssertEqual(
            PrewarmEngineRouting.classification(for: outcome),
            .canceled)
    }

    func testProgressDisplayTextForPrewarmAndCfgutil() {
        XCTAssertEqual(
            RestoreProgressDisplayText.portLine(overall: 0.8042, stage: nil),
            "Restore 80%")
        XCTAssertEqual(
            RestoreProgressDisplayText.overviewLine(overall: 0.8042, stage: nil),
            "整体 80%")
        XCTAssertEqual(
            RestoreProgressDisplayText.portLine(overall: nil, stage: 0.495),
            "Restore 50%")
        XCTAssertEqual(
            RestoreProgressDisplayText.overviewLine(overall: nil, stage: 0.495),
            "本阶段 50% · 整体未知")
    }

    func testSuccessTerminalFractionIsOne() {
        XCTAssertEqual(
            RestoreProgressDisplayText.terminalFraction(
                for: .success, current: 0.98), 1.0)
        XCTAssertEqual(
            RestoreProgressDisplayText.terminalFraction(
                for: .unknown, current: 0.98), 0.98)
    }

    func testLateProgressCannotRegressFromOne() {
        XCTAssertTrue(RestoreProgressDisplayText.ignoresLateProgress(
            outcome: .success, currentFraction: 1.0))
        XCTAssertFalse(RestoreProgressDisplayText.ignoresLateProgress(
            outcome: nil, currentFraction: 0.98))
        XCTAssertEqual(
            RestoreProgressDisplayText.terminalFraction(for: .success, current: 1.0),
            1.0)
    }

    func testFailureSummaryRedactorRemovesPrivateValues() {
        let text = """
        ECID: 0012682E0CFB401E
        MixedECID: 0x0012682e0CfB401e
        ECID decimal: \(UInt64("0012682E0CFB401E", radix: 16) ?? 0)
        Serial: C02ABC123XYZ
        "Serial Number" = "DEMO123456"
        {"SerialNumber":"DEMO123456"}
        device=0x0012682e0CfB401e
        {"ECID":"0x0012682e0CfB401e"}
        Log: /Users/example-user/Library/Logs/run.log
        SpaceLog: /Users/Repair Tech/Logs/run.log
        Model: Mac14,2
        """
        let redacted = FailureSummaryRedactor.redact(
            text, ecidCanonicalHex: "0012682E0CFB401E")
        XCTAssertFalse(redacted.contains("0012682E0CFB401E"))
        XCTAssertFalse(redacted.lowercased().contains("0x0012682e0cfb401e"))
        XCTAssertFalse(redacted.contains("C02ABC123XYZ"))
        XCTAssertFalse(redacted.contains("DEMO123456"))
        XCTAssertFalse(redacted.contains("/Users/example-user"))
        XCTAssertFalse(redacted.contains("/Users/Repair Tech"))
        XCTAssertFalse(redacted.contains(" Tech/Logs"))
        XCTAssertTrue(redacted.contains("/Users/[REDACTED]"))
        XCTAssertTrue(redacted.contains("Mac14,2"))
        XCTAssertTrue(redacted.contains(#""SerialNumber":"[REDACTED]""#))
        XCTAssertFalse(redacted.contains(#"[REDACTED]"""#))
    }
}

final class R11_14_6ChineseLiveLogTests: XCTestCase {
    override func setUp() {
        super.setUp()
        RestoreLiveChineseTimeline.shared.reset()
    }

    func testA2485FourTimeoutsSurviveThousandCallbacks() {
        let store = RestoreLiveChineseTimeline.shared
        let attempt = UUID()
        let timeoutLines = [
            "2026-11-26 10:00:01.000 update_mcdp29xx timed out",
            "2026-11-26 10:00:02.000 update_mcdp29xx timed out",
            "2026-11-26 10:00:03.000 update_mcdp29xx timed out",
            "2026-11-26 10:00:04.000 update_mcdp29xx timed out",
        ]
        for line in timeoutLines {
            store.ingest(attemptID: attempt, source: .cfgutil, line: line)
        }
        store.ingest(attemptID: attempt, source: .cfgutil,
                     line: "not personalizing")
        store.ingest(attemptID: attempt, source: .cfgutil,
                     line: "error=0")
        store.ingest(attemptID: attempt, source: .cfgutil,
                     line: #"{"event":"callback","error":3}"#)
        for index in 0..<1000 {
            store.ingest(attemptID: attempt, source: .cfgutil,
                         line: #"{"event":"callback","sequence":\#(index)}"#)
        }
        let records = store.records(for: attempt)
        let faults = records.filter { $0.kind == .fault }
        XCTAssertEqual(faults.count, 5)
        XCTAssertEqual(faults.filter {
            $0.rawOriginalLine?.contains("update_mcdp29xx timed out") == true
        }.count, 4)
        XCTAssertTrue(records.contains {
            $0.rawOriginalLine?.contains("2026-11-26 10:00:01.000") == true
        })
        XCTAssertFalse(records.contains {
            $0.chineseText.contains("请求 Apple TSS 签名")
        })
    }

    func testPreciseMilestoneTranslations() {
        let store = RestoreLiveChineseTimeline.shared
        let attempt = UUID()
        let lines: [(String, String)] = [
            ("Requesting TSS response", "正在请求 Apple TSS 签名"),
            ("Recovery mode device connected", "设备已进入恢复模式（Recovery）"),
            ("ASR RESTORE PROGRESS: 54", "正在写入系统镜像（ASR 54%）"),
            ("BootedOS mode device connected", "已检测到设备启动（BootedOS）"),
        ]
        for (raw, expected) in lines {
            store.ingest(attemptID: attempt, source: .prewarmFramework, line: raw)
            XCTAssertEqual(store.records(for: attempt).last?.chineseText, expected)
        }
        store.recordSuccess(attemptID: attempt)
        XCTAssertEqual(store.records(for: attempt).last?.chineseText, "Restore 已完成")
    }

    func testStderrAndAttemptIsolation() {
        let store = RestoreLiveChineseTimeline.shared
        let a = UUID(), b = UUID()
        store.ingest(attemptID: a, source: .prewarmStderr,
                     line: "stderr failed code=7")
        store.ingest(attemptID: b, source: .cfgutil,
                     line: "Requesting TSS response")
        XCTAssertTrue(store.records(for: a).contains {
            $0.source == .prewarmStderr && $0.kind == .fault
        })
        XCTAssertFalse(store.records(for: b).contains { $0.kind == .fault })
        XCTAssertTrue(store.records(for: b).allSatisfy { $0.attemptID == b })
    }

    func testCopyAlwaysReturnsOriginalEnglishPreview() {
        let raw = ["line one", "line two", "error: 0"]
        let chinese = RestoreLiveChineseTimeline.shared.records(for: UUID())
        XCTAssertEqual(
            RestoreLiveChineseTimeline.copyText(
                mode: "中文简略", rawTail: raw, records: chinese),
            raw.joined(separator: "\n"))
        XCTAssertEqual(
            RestoreLiveChineseTimeline.copyText(
                mode: "原始英文", rawTail: raw, records: chinese),
            raw.joined(separator: "\n"))
    }
    func testWaitingAndConfigurationTimeoutsAreNotFaults() {
        let store = RestoreLiveChineseTimeline.shared
        let attempt = UUID()
        store.ingest(attemptID: attempt, source: .prewarmStdout,
                     line: #"{"event":"waiting","timeoutSeconds":3600,"drainTimeoutSeconds":5}"#)
        XCTAssertFalse(store.records(for: attempt).contains { $0.kind == .fault })
        XCTAssertTrue(store.records(for: attempt).contains {
            $0.chineseText == "正在等待设备完成恢复"
        })
        store.ingest(attemptID: attempt, source: .cfgutil,
                     line: #"{"event":"callback","error":0}"#)
        XCTAssertFalse(store.records(for: attempt).contains { $0.kind == .fault })
    }

    func testFailedCallbackIsFaultWithRawLine() {
        let store = RestoreLiveChineseTimeline.shared
        let attempt = UUID()
        let line = #"{"event":"callback","status":"Failed","error":0}"#
        store.ingest(attemptID: attempt, source: .prewarmFramework, line: line)
        let fault = store.records(for: attempt).first { $0.kind == .fault }
        XCTAssertNotNil(fault)
        XCTAssertEqual(fault?.rawOriginalLine, line)
    }

    func testRecordSuccessOnEmptyBucketIsIdempotent() {
        let store = RestoreLiveChineseTimeline.shared
        let attempt = UUID()
        store.recordSuccess(attemptID: attempt)
        store.recordSuccess(attemptID: attempt)
        XCTAssertEqual(
            store.records(for: attempt).filter { $0.chineseText == "Restore 已完成" }.count,
            1)
    }

    func testProgressBucketUsesStableStageKey() {
        let store = RestoreLiveChineseTimeline.shared
        let attempt = UUID()
        for pct in [11, 12, 13, 20] {
            store.ingest(attemptID: attempt, source: .prewarmFramework,
                         line: "ASR RESTORE PROGRESS: \(pct)")
        }
        let progress = store.records(for: attempt).filter {
            $0.chineseText.contains("正在写入系统镜像")
        }
        XCTAssertEqual(progress.count, 2)
        XCTAssertTrue(progress.first?.chineseText.contains("11%") == true)
        XCTAssertTrue(progress.last?.chineseText.contains("20%") == true)
    }

    func testPrewarmFallbackReasonEntersTimeline() {
        let store = RestoreLiveChineseTimeline.shared
        let attempt = UUID()
        store.ingest(
            attemptID: attempt, source: .model,
            line: "通道回退：已自动切回官方 cfgutil（原因：预热前置校验失败）")
        let record = store.records(for: attempt).last
        XCTAssertEqual(record?.kind, .milestone)
        XCTAssertTrue(record?.chineseText.contains("通道回退") == true)
        XCTAssertTrue(record?.chineseText.contains("官方 cfgutil") == true)
    }

    func testReviveArgsNeverContainLocalIPSWFlag() {
        let request = CfgutilRestoreRequest(
            taskID: UUID(),
            executableURL: URL(fileURLWithPath: "/tmp/cfgutil"),
            ipswURL: URL(fileURLWithPath: "/tmp/local.ipsw"),
            targetECID: 0x0012682E0CFB401E,
            canonicalECID: "0012682E0CFB401E",
            targetCPID: 0x8112,
            operation: .revive,
            outputDirectory: URL(fileURLWithPath: "/tmp/out"))
        XCTAssertTrue(request.arguments.contains("revive"))
        XCTAssertFalse(request.arguments.contains("-I"))
        XCTAssertFalse(request.arguments.contains("/tmp/local.ipsw"))
    }

    func testFirmwareScanSkipsSystemAndPackageDirectories() {
        XCTAssertFalse(FirmwareDirectoryScanPolicy.shouldDescend(
            name: ".Spotlight-V100", isHidden: true, isPackage: false,
            pathExtension: "", depth: 0))
        XCTAssertFalse(FirmwareDirectoryScanPolicy.shouldDescend(
            name: "Xcode.app", isHidden: false, isPackage: true,
            pathExtension: "app", depth: 0))
        XCTAssertFalse(FirmwareDirectoryScanPolicy.shouldDescend(
            name: "Frameworks", isHidden: false, isPackage: false,
            pathExtension: "framework", depth: 0))
        XCTAssertTrue(FirmwareDirectoryScanPolicy.shouldDescend(
            name: "Firmware", isHidden: false, isPackage: false,
            pathExtension: "", depth: 0))
    }

    func testFirmwareScanDepthIsCappedAtThree() {
        XCTAssertTrue(FirmwareDirectoryScanPolicy.shouldDescend(
            name: "L1", isHidden: false, isPackage: false,
            pathExtension: "", depth: 2))
        XCTAssertFalse(FirmwareDirectoryScanPolicy.shouldDescend(
            name: "L2", isHidden: false, isPackage: false,
            pathExtension: "", depth: 3))
        XCTAssertEqual(FirmwareDirectoryScanPolicy.maximumDepth, 3)
    }

    func testExternalVolumePathIsNotRejectedByDiscoveryGuard() {
        XCTAssertFalse(isForbiddenFirmwareDiscoveryRoot(
            URL(fileURLWithPath: "/Volumes/ExternalSSD")))
        XCTAssertFalse(isForbiddenFirmwareDiscoveryRoot(
            URL(fileURLWithPath: "/Volumes/ExternalSSD/IPSW")))
        XCTAssertFalse(isForbiddenFirmwareDiscoveryPath(
            URL(fileURLWithPath: "/Volumes/ExternalSSD/IPSW/firmware.ipsw")))
        XCTAssertTrue(isForbiddenFirmwareDiscoveryRoot(
            URL(fileURLWithPath: "/")))
    }

    func testOp78FirstCycleDoesNotJumpToNinetySix() {
        let tracker = PrewarmUIProgressTracker()
        _ = tracker.ingest("<Restore Device 0x1>: operation 13 progress 100")
        let first = tracker.ingest(
            "<Restore Device 0x1>: operation 78 progress 100")
        XCTAssertEqual(first?.overallFraction ?? 0, 0.61, accuracy: 0.0001)
        for _ in 0..<5 {
            _ = tracker.ingest("Sent image successfully")
            _ = tracker.ingest(
                "<Restore Device 0x1>: operation 78 progress 100")
        }
        let capped = tracker.ingest(
            "<Restore Device 0x1>: operation 78 progress 100")
        XCTAssertLessThanOrEqual(capped?.overallFraction ?? 1, 0.91)
    }

    @MainActor
    func testExplicitBootabilityFallbackReasonWins() {
        let reason = RestoreWorkspaceModel.resolvedPrewarmFallbackReason(
            managerError: "预热包缺少 BootabilityBundle，已自动回退官方 cfgutil 完整 IPSW。",
            snapshotFailure: "预热 Restore 结束")
        XCTAssertTrue(reason.contains("BootabilityBundle"))
        XCTAssertTrue(reason.contains("官方 cfgutil"))
        RestoreLiveChineseTimeline.shared.ingest(
            attemptID: UUID(), source: .model,
            line: "通道回退：已自动切回官方 cfgutil（原因：\(reason)）")
    }

    func testDeepConfirmationBindingNeverReadsMetadataSynchronously() throws {
        let root = URL(fileURLWithPath: #filePath)
            .deletingLastPathComponent()
            .deletingLastPathComponent()
            .deletingLastPathComponent()
        let session = try String(contentsOf: root.appendingPathComponent(
            "Sources/DeviceCapturePrototype/DeepRestoreSession.swift"))
        let start = try XCTUnwrap(session.range(of: "var confirmationBinding"))
        let end = try XCTUnwrap(session.range(
            of: "private func firmwareIdentityForBinding", range: start.upperBound..<session.endIndex))
        let binding = String(session[start.lowerBound..<end.lowerBound])
        XCTAssertFalse(binding.contains("IPSWMetadataReader.read"))
        XCTAssertFalse(binding.contains("waitUntilExit"))
        let sheet = try String(contentsOf: root.appendingPathComponent(
            "Sources/DeviceCapturePrototype/DeepRestoreSheet.swift"))
        let bodyStart = try XCTUnwrap(sheet.range(of: "var body: some View"))
        let bodyEnd = try XCTUnwrap(sheet.range(
            of: "private var header", range: bodyStart.upperBound..<sheet.endIndex))
        let body = String(sheet[bodyStart.lowerBound..<bodyEnd.lowerBound])
        XCTAssertFalse(body.contains("IPSWMetadataReader.read"))
        XCTAssertFalse(body.contains("waitUntilExit"))
    }

    func testCfgutilStepIsCleanedAndDeduplicatedButFaultsAreNot() {
        let store = RestoreLiveChineseTimeline.shared
        let attempt = UUID()
        for _ in 0..<50 {
            store.ingest(
                attemptID: attempt, source: .cfgutil,
                line: #"2026-11-27 10:00:00.000 Step = "第 2/4 步：正在下载系统";"#)
        }
        let steps = store.records(for: attempt).filter {
            $0.chineseText.contains("正在下载系统")
        }
        XCTAssertEqual(steps.count, 1)
        XCTAssertEqual(steps.first?.chineseText, "第 2/4 步：正在下载系统")
        XCTAssertFalse(steps.first?.chineseText.contains("Step = ") == true)

        for index in 0..<4 {
            store.ingest(
                attemptID: attempt, source: .cfgutil,
                line: "2026-11-27 10:00:0\(index).000 update_mcdp29xx timed out")
        }
        XCTAssertEqual(
            store.records(for: attempt).filter {
                $0.kind == .fault && $0.rawOriginalLine?.contains("timed out") == true
            }.count,
            4)
    }

    func testDeepReviveRequestUsesReviveConfirmationOnly() {
        var request = DeepRestoreHelperRequest(
            helperURL: URL(fileURLWithPath: "/tmp/helper"),
            ipswURL: URL(fileURLWithPath: "/tmp/firmware.ipsw"),
            logURL: URL(fileURLWithPath: "/tmp/helper.log"),
            outputDirectoryURL: URL(fileURLWithPath: "/tmp/out"),
            sessionSaltHex: String(repeating: "0", count: 32),
            fingerprint: String(repeating: "a", count: 64),
            cpid: 0x8112, bdid: 0x28,
            drainTimeoutSeconds: 5,
            operation: .eraseRestore)
        request.operation = .revive
        XCTAssertTrue(request.arguments.contains("--mode"))
        XCTAssertTrue(request.arguments.contains("revive"))
        XCTAssertTrue(request.arguments.contains("--confirm-revive"))
        XCTAssertFalse(request.arguments.contains("--confirm-erase-restore"))
    }

    func testReviveThreeStageProgressIsMonotonic() {
        let tracker = PrewarmUIProgressTracker(revive: true)
        let first = tracker.ingest("Recovery mode device connected")
        XCTAssertEqual(first?.stepText, "第 1/3 步：DFU 引导与恢复模式")
        let second = tracker.ingest(
            "<Restore Device 0x1>: operation 80 progress 50")
        XCTAssertEqual(second?.stepText, "第 2/3 步：更新系统固件与引导")
        let third = tracker.ingest("BootedOS mode device connected")
        XCTAssertEqual(third?.stepText, "第 3/3 步：等待设备启动")
        XCTAssertLessThanOrEqual(first?.overallFraction ?? 1, second?.overallFraction ?? 0)
        XCTAssertLessThanOrEqual(second?.overallFraction ?? 1, third?.overallFraction ?? 0)
    }

    func testKnownProbeNoiseIsNotFault() {
        let store = RestoreLiveChineseTimeline.shared
        let attempt = UUID()
        let noise = [
            "command device request for 'getenv radio-error' failed: 2008",
            "command device request for 'set_spin_on_panic default' failed: 2008",
            "command device request for 'getenv ramdisk-delay' failed: 2008",
            "devicerequest failed: 0xe000404f",
            "AMAuthInstallApImg4FindProperty: failed to find property tag",
        ]
        for line in noise {
            store.ingest(attemptID: attempt, source: .prewarmFramework, line: line)
        }
        XCTAssertTrue(store.records(for: attempt).isEmpty)
        store.ingest(attemptID: attempt, source: .prewarmFramework,
                     line: "AMRestorePerformRestore failed")
        XCTAssertEqual(store.records(for: attempt).last?.kind, .fault)
    }

    func testPrewarmDeviceLeaseIsPerIdentity() {
        let a = PrewarmDeviceLease(fingerprint: String(repeating: "a", count: 64))
        let a2 = PrewarmDeviceLease(fingerprint: String(repeating: "a", count: 64))
        let b = PrewarmDeviceLease(fingerprint: String(repeating: "b", count: 64))
        defer { a.release(); a2.release(); b.release() }
        XCTAssertTrue(a.acquire())
        XCTAssertFalse(a2.acquire())
        XCTAssertTrue(b.acquire())
    }

    @MainActor
    func testCoordinatorAllowsTwoDistinctSessionsAndOnlyEndsOwn() {
        let coordinator = ActiveOperationCoordinator()
        let first = coordinator.begin(
            kind: .standardRestore,
            ecidCanonicalHex: "0011223344556677",
            cpid: 0x8112, bdid: 0x28,
            payload: .bridgeOSOnline, portDescription: "A")
        let second = coordinator.begin(
            kind: .standardRestore,
            ecidCanonicalHex: "0088776655443322",
            cpid: 0x8112, bdid: 0x28,
            payload: .bridgeOSOnline, portDescription: "B")
        XCTAssertNotNil(first)
        XCTAssertNotNil(second)
        XCTAssertTrue(coordinator.isBusy)
        coordinator.end(id: first?.id)
        XCTAssertTrue(coordinator.isBusy)
        coordinator.end(id: second?.id)
        XCTAssertFalse(coordinator.isBusy)
    }

    func testMainCompletionDoesNotWriteSecondaryRecordSuccess() throws {
        let root = URL(fileURLWithPath: #filePath)
            .deletingLastPathComponent().deletingLastPathComponent()
            .deletingLastPathComponent()
        let source = try String(contentsOf: root.appendingPathComponent(
            "Sources/DeviceCapturePrototype/RestoreWorkspaceModel.swift"))
        XCTAssertFalse(source.contains("recordSuccess(attemptID: secondaryID)"))
    }

    func testDeepSheetUsesObservedModelAndInlineScroll() throws {
        let root = URL(fileURLWithPath: #filePath)
            .deletingLastPathComponent().deletingLastPathComponent()
            .deletingLastPathComponent()
        let sheet = try String(contentsOf: root.appendingPathComponent(
            "Sources/DeviceCapturePrototype/DeepRestoreSheet.swift"))
        XCTAssertTrue(sheet.contains("@ObservedObject private var model: DeepRestoreSessionModel"))
        XCTAssertFalse(sheet.contains("@StateObject private var model: DeepRestoreSessionModel"))
        XCTAssertTrue(sheet.contains("if inline {\n                ScrollView"))
        XCTAssertTrue(sheet.contains("if !inline {\n                Button(L10n.t(\"关闭\"))"))
    }

    func testReviveProgressUsesRealOperationRanges() {
        let tracker = PrewarmUIProgressTracker(revive: true)
        let op80 = tracker.ingest("<Restore Device 0x1>: operation 80 progress 100")
        XCTAssertLessThanOrEqual(op80?.overallFraction ?? 1, 0.45)
        let op18 = tracker.ingest("<Restore Device 0x1>: operation 18 progress 100")
        XCTAssertEqual(op18?.overallFraction ?? 0, 0.65, accuracy: 0.0001)
        let done = tracker.ingest("Finished RestoreOS Restore Phase: Successful")
        XCTAssertEqual(done?.overallFraction ?? 0, 0.92, accuracy: 0.0001)
        let booted = tracker.ingest("BootedOS mode device connected")
        XCTAssertEqual(booted?.overallFraction ?? 0, 0.98, accuracy: 0.0001)
    }

    func testSentImageDoesNotInflateOp78() {
        let tracker = PrewarmUIProgressTracker()
        _ = tracker.ingest("<Restore Device 0x1>: operation 13 progress 100")
        for _ in 0..<20 {
            _ = tracker.ingest("Sent image successfully")
            _ = tracker.ingest("<Restore Device 0x1>: operation 78 progress 20")
        }
        XCTAssertLessThan(tracker.ingest(
            "<Restore Device 0x1>: operation 78 progress 20")?.overallFraction ?? 1,
            0.91)
    }

    func testDeepTokenFreezesBeforeDialogAndConsumesOnlyFrozenBinding() {
        let source = try! String(contentsOf: URL(fileURLWithPath: #filePath)
            .deletingLastPathComponent().deletingLastPathComponent()
            .deletingLastPathComponent()
            .appendingPathComponent("Sources/DeviceCapturePrototype/DeepRestoreSheet.swift"))
        let show = source.range(of: "showEraseConfirm = true")!.lowerBound
        let freeze = source.range(of: "model.freezeConfirmationToken()", range: source.startIndex..<show)!
        XCTAssertLessThan(freeze.lowerBound, show)
        XCTAssertTrue(source.contains("consumeFrozenConfirmationAndStart()"))
        XCTAssertFalse(source.contains("if model.armSecondConfirmation()"))
    }

    func testExplicitTerminalFlagStillRequiresKnownStatus() {
        let source = try! String(contentsOf: URL(fileURLWithPath: #filePath)
            .deletingLastPathComponent().deletingLastPathComponent()
            .deletingLastPathComponent()
            .appendingPathComponent("Helpers/MRADeepRestoreHelper/main.m"))
        XCTAssertTrue(source.contains("if (!status) { return NO; }"))
        XCTAssertTrue(source.contains("if (hasExplicit && !explicitValue) { return NO; }"))
        XCTAssertTrue(source.contains("TARGET_STATE_NOT_RESTORABLE"))
        XCTAssertTrue(source.contains("AMBIGUOUS_MODE_ARGUMENT"))
    }

    func testStableDeviceKeyProducesSameLeasePathAcrossSessions() {
        let a = PrewarmDeviceLease(
            fingerprint: String(repeating: "a", count: 64),
            stableDeviceKey: "0011223344556677")
        let b = PrewarmDeviceLease(
            fingerprint: String(repeating: "b", count: 64),
            stableDeviceKey: "0011223344556677")
        let c = PrewarmDeviceLease(
            fingerprint: String(repeating: "c", count: 64),
            stableDeviceKey: "0088776655443322")
        XCTAssertEqual(a.path, b.path)
        XCTAssertNotEqual(a.path, c.path)
        defer { a.release(); b.release(); c.release() }
        XCTAssertTrue(a.acquire())
        XCTAssertFalse(b.acquire())
        XCTAssertTrue(c.acquire())
    }

    func testCompositeProbeAndRealFailureRemainsFault() {
        let store = RestoreLiveChineseTimeline.shared
        let attempt = UUID()
        store.ingest(
            attemptID: attempt, source: .prewarmFramework,
            line: "command device request for 'getenv radio-error' failed: 2008; AMRestorePerformRestore failed")
        let record = store.records(for: attempt).last
        XCTAssertEqual(record?.kind, .fault)
        XCTAssertTrue(record?.rawOriginalLine?.contains("AMRestorePerformRestore failed") == true)
    }

    @MainActor
    func testSharedCoordinatorKeepsBAliveAfterAEnds() {
        let coordinator = ActiveOperationCoordinator()
        let a = coordinator.begin(
            kind: .standardRestore,
            ecidCanonicalHex: "0011223344556677",
            cpid: 0x8112, bdid: 0x28,
            payload: .bridgeOSOnline, portDescription: "A")
        let b = coordinator.begin(
            kind: .standardRestore,
            ecidCanonicalHex: "0088776655443322",
            cpid: 0x8112, bdid: 0x28,
            payload: .bridgeOSOnline, portDescription: "B")
        coordinator.end(id: a?.id)
        XCTAssertTrue(coordinator.isBusy)
        coordinator.end(id: b?.id)
        XCTAssertFalse(coordinator.isBusy)
    }

    func testPrewarmFallbackWhitelistRejectsLeaseAndIdentity() {
        func outcome(_ status: PrewarmRestoreOutcome.Status,
                     _ diagnostics: [String]) -> PrewarmRestoreOutcome {
            PrewarmRestoreOutcome(
                status: status, fallbackSuggested: false, terminalStatus: nil,
                exitCode: 2, interrupted: false, malformedLineCount: 0,
                asyncRestoreStarted: false, bundleUnchanged: nil,
                diagnostics: diagnostics)
        }
        XCTAssertFalse(outcome(.refused, ["LEASE_BUSY"]).preDeviceFallbackAllowed)
        XCTAssertFalse(outcome(.refused, ["HELPER_REFUSED:FINGERPRINT_MISMATCH"]).preDeviceFallbackAllowed)
        XCTAssertFalse(outcome(.refused, ["HELPER_REFUSED:MULTIPLE_DEVICES"]).preDeviceFallbackAllowed)
        XCTAssertTrue(outcome(.refused, ["HELPER_REFUSED:PREWARM_BUNDLE_NOT_FOUND"]).preDeviceFallbackAllowed)
        XCTAssertTrue(outcome(.bundleInvalid, []).preDeviceFallbackAllowed)
        XCTAssertFalse(outcome(.timedOut, []).preDeviceFallbackAllowed)
        XCTAssertFalse(outcome(.protocolError, []).preDeviceFallbackAllowed)
    }

    func testNewProbeNoiseAndOperation78BatchLabels() {
        let store = RestoreLiveChineseTimeline.shared
        store.reset()
        let attempt = UUID()
        for line in [
            "_copyDeviceProperty() failed for MPN",
            "Failed to create ECID key for RSD device",
        ] {
            store.ingest(attemptID: attempt, source: .prewarmFramework, line: line)
        }
        XCTAssertTrue(store.records(for: attempt).isEmpty)
        store.ingest(attemptID: attempt, source: .prewarmFramework,
                     line: "<Restore Device 0x1>: operation 78 progress 100")
        store.ingest(attemptID: attempt, source: .prewarmFramework,
                     line: "<Restore Device 0x1>: operation 78 progress 10")
        let texts = store.records(for: attempt).map(\.chineseText)
        XCTAssertTrue(texts.contains { $0.contains("第 2 批") }, "\(texts)")
        store.ingest(attemptID: attempt, source: .prewarmFramework,
                     line: "State is now set to error: 0x1234")
        XCTAssertEqual(store.records(for: attempt).last?.kind, .fault)
        XCTAssertTrue(store.records(for: attempt).last?.chineseText.contains("30–60") == true)
    }

    func testDeepProgressLocksOneHundredAfterSuccessfulTerminal() {
        let source = try! String(contentsOf: URL(fileURLWithPath: #filePath)
            .deletingLastPathComponent().deletingLastPathComponent()
            .deletingLastPathComponent()
            .appendingPathComponent("Sources/DeviceCapturePrototype/DeepRestoreSession.swift"))
        XCTAssertTrue(source.contains("overallFraction = deviceResult == .success ? 1.0"))
        let sheet = try! String(contentsOf: URL(fileURLWithPath: #filePath)
            .deletingLastPathComponent().deletingLastPathComponent()
            .deletingLastPathComponent()
            .appendingPathComponent("Sources/DeviceCapturePrototype/DeepRestoreSheet.swift"))
        XCTAssertTrue(sheet.contains("ProgressView(value: model.overallFraction)"))
        XCTAssertTrue(sheet.contains(".disabled(model.phase.isBusy)"))
    }

    func testPrewarmFallbackWhitelistSubsetAndNewCodes() {
        func outcome(_ reasons: [String]) -> PrewarmRestoreOutcome {
            PrewarmRestoreOutcome(
                status: .refused, fallbackSuggested: false, terminalStatus: nil,
                exitCode: 2, interrupted: false, malformedLineCount: 0,
                asyncRestoreStarted: false, bundleUnchanged: nil,
                diagnostics: reasons)
        }
        let newCodes = [
            "PREWARM_BUNDLE_SYMLINK", "PREWARM_BUNDLE_UNREADABLE",
            "DEFAULT_OPTIONS_UNAVAILABLE", "ENABLE_FILE_LOGGING_FAILED",
            "REGISTRATION_FAILED",
        ]
        for code in newCodes {
            XCTAssertTrue(outcome(["HELPER_REFUSED:\(code)"])
                .preDeviceFallbackAllowed, code)
        }
        XCTAssertFalse(outcome([
            "HELPER_REFUSED:PREWARM_BUNDLE_NOT_FOUND",
            "HELPER_REFUSED:SOMETHING_UNKNOWN",
        ]).preDeviceFallbackAllowed)
        XCTAssertFalse(outcome(["HELPER_REFUSED:PREWARM_BUNDLE_NOT_READABLE"])
            .preDeviceFallbackAllowed)
        XCTAssertFalse(outcome(["HELPER_REFUSED:PREWARM_BUNDLE_CHANGED"])
            .preDeviceFallbackAllowed)
    }

    func testCompositeFaultsSurviveProbeAndOp78Rewriting() {
        let store = RestoreLiveChineseTimeline.shared
        store.reset()
        let attempt = UUID()
        let composite = "_copyDeviceProperty() failed for MPN | ASR checkpoint failed"
        store.ingest(attemptID: attempt, source: .prewarmFramework, line: composite)
        XCTAssertEqual(store.records(for: attempt).last?.kind, .fault)
        XCTAssertEqual(store.records(for: attempt).last?.rawOriginalLine, composite)
        let op78Fault = "operation 78 progress 40 | State is now set to error: 9"
        store.ingest(attemptID: attempt, source: .prewarmFramework, line: op78Fault)
        XCTAssertEqual(store.records(for: attempt).last?.kind, .fault)
        XCTAssertEqual(store.records(for: attempt).last?.rawOriginalLine, op78Fault)
    }

    func testOperation78PercentThrottleKeepsTwentyPercentSteps() {
        let store = RestoreLiveChineseTimeline.shared
        store.reset()
        let attempt = UUID()
        for pct in [0, 5, 10, 20, 35, 40, 60, 80, 100] {
            store.ingest(attemptID: attempt, source: .prewarmFramework,
                         line: "<Restore Device 0x1>: operation 78 progress \(pct)")
        }
        let texts = store.records(for: attempt).map(\.chineseText)
        XCTAssertEqual(texts.count, 6, "\(texts)")
        for pct in [0, 20, 40, 60, 80, 100] {
            XCTAssertTrue(texts.contains { $0.contains("· \(pct)%") }, "\(pct) \(texts)")
        }
        store.ingest(attemptID: attempt, source: .prewarmFramework,
                     line: "<Restore Device 0x1>: operation 78 progress 10")
        XCTAssertTrue(store.records(for: attempt).last?.chineseText.contains("第 2 批") == true)
    }

    func testPinnedFailurePolicyPriority() {
        let portA = "S3", portB = "S4"
        func candidate(_ id: UUID, _ port: String) -> RestorePinnedFailureCandidate {
            RestorePinnedFailureCandidate(
                id: id, attemptID: id, outcome: .failure, portKey: port)
        }
        let a = candidate(UUID(), portA)
        let b = candidate(UUID(), portB)
        let resolvedA = RestorePinnedFailurePolicy.resolve(
            viewedTaskID: nil, viewedPortKey: portA, selectedPortKey: portA,
            finished: [a, b], runningTaskIDs: [], runningPortKeys: [portB])
        XCTAssertEqual(resolvedA?.id, a.id)
        let hidden = RestorePinnedFailurePolicy.resolve(
            viewedTaskID: b.id, viewedPortKey: nil, selectedPortKey: portA,
            finished: [a, b], runningTaskIDs: [b.id], runningPortKeys: [portB])
        XCTAssertNil(hidden)
        let samePort = RestorePinnedFailurePolicy.resolve(
            viewedTaskID: a.id, viewedPortKey: nil, selectedPortKey: portA,
            finished: [a], runningTaskIDs: [UUID()], runningPortKeys: [portA])
        XCTAssertNil(samePort)
    }

    func testPrewarmBadgeRespectsSwitchAndForceOfficial() {
        XCTAssertTrue(DeepRestoreSessionModel.shouldShowPrewarmBadge(
            enabled: true, forceOfficial: false, cpid: 0x8132,
            productVersion: "26.1", hasBundle: true))
        XCTAssertFalse(DeepRestoreSessionModel.shouldShowPrewarmBadge(
            enabled: false, forceOfficial: false, cpid: 0x8132,
            productVersion: "26.1", hasBundle: true))
        XCTAssertFalse(DeepRestoreSessionModel.shouldShowPrewarmBadge(
            enabled: true, forceOfficial: true, cpid: 0x8132,
            productVersion: "26.1", hasBundle: true))
        XCTAssertFalse(DeepRestoreSessionModel.shouldShowPrewarmBadge(
            enabled: true, forceOfficial: false, cpid: 0x8012,
            productVersion: "26.1", hasBundle: true))
        XCTAssertFalse(DeepRestoreSessionModel.shouldShowPrewarmBadge(
            enabled: true, forceOfficial: false, cpid: nil,
            productVersion: "26.1", hasBundle: true))
        XCTAssertFalse(DeepRestoreSessionModel.shouldShowPrewarmBadge(
            enabled: true, forceOfficial: false, cpid: 0,
            productVersion: "26.1", hasBundle: true))
    }

    func testProbeStrippingKeepsCompositeFaultsAndAsrProgress() {
        let store = RestoreLiveChineseTimeline.shared
        store.reset()
        let attempt = UUID()
        let cases: [(String, RestoreLiveLogKind)] = [
            ("_copyDeviceProperty() failed for MPN | device response timeout", .fault),
            ("Failed to create ECID key for RSD device | {\"error\":42}", .fault),
            ("_copyDeviceProperty() failed for MPN | ASR restore progress: 40", .progress),
            ("ASR checkpoint failed", .fault),
            ("operation 78 progress 40 | State is now set to error: 9", .fault),
        ]
        for (line, kind) in cases {
            store.ingest(attemptID: attempt, source: .prewarmFramework, line: line)
            let record = store.records(for: attempt).last
            XCTAssertEqual(record?.kind, kind, line)
            if kind == .fault {
                XCTAssertEqual(record?.rawOriginalLine, line)
            } else {
                XCTAssertTrue(record?.chineseText.contains("40%") == true, line)
            }
        }
        let countBefore = store.records(for: attempt).count
        store.ingest(attemptID: attempt, source: .prewarmFramework,
                     line: "_copyDeviceProperty() failed for MPN")
        XCTAssertEqual(store.records(for: attempt).count, countBefore)
    }

    func testActiveTaskRouteSelectsViewedSecondary() {
        let a = UUID()
        let b = UUID()
        let route = RestoreActiveTaskRoutePolicy.resolve(
            viewedTaskID: b,
            primaryID: a, primaryAttemptID: a,
            secondaryID: b, secondaryAttemptID: b)
        XCTAssertEqual(route?.attemptID, b)
        XCTAssertEqual(route?.isPrimary, false)
        let byAttempt = RestoreActiveTaskRoutePolicy.resolve(
            viewedTaskID: b,
            primaryID: a, primaryAttemptID: a,
            secondaryID: UUID(), secondaryAttemptID: b)
        XCTAssertEqual(byAttempt?.attemptID, b)
        XCTAssertEqual(byAttempt?.isPrimary, false)
        XCTAssertNil(RestoreActiveTaskRoutePolicy.resolve(
            viewedTaskID: UUID(),
            primaryID: a, primaryAttemptID: a,
            secondaryID: b, secondaryAttemptID: b))
    }

    func testDebugUSB1881EnrichesDFUIdentityFromCfgutilHint() {
        let base = ObservedDevice(
            id: "usb:02100000", ecid: nil, mode: .connected,
            locationID: "02100000", product: "Debug USB", serial: "0")
        var device = base
        device.productID = 0x1881
        let hint = TargetModelReadOnlyResolver.Hint(
            modelIdentifier: "Mac16,12",
            ecid: "0x000259C92653801C",
            locationID: "02100000",
            bootedState: "DFU")
        let enriched = TargetModelReadOnlyResolver.enrich(
            [device], hints: [hint])[0]
        XCTAssertEqual(enriched.mode, .dfu)
        XCTAssertEqual(enriched.ecid, "0x000259C92653801C")
        XCTAssertEqual(enriched.chipID, 0x8132)
        XCTAssertEqual(enriched.boardID, 0x2C)
        XCTAssertEqual(RepairCodeCatalog.aNumber(
            cpid: enriched.chipID, bdid: enriched.boardID), "A3240")
        var booted = base
        booted.productID = 0x1881
        let bootedHint = TargetModelReadOnlyResolver.Hint(
            modelIdentifier: "Mac16,12", ecid: "0x000259C92653801C",
            locationID: "02100000", bootedState: "BootedOS")
        let notDFU = TargetModelReadOnlyResolver.enrich(
            [booted], hints: [bootedHint])[0]
        XCTAssertEqual(notDFU.mode, .connected)
        let noStateHint = TargetModelReadOnlyResolver.Hint(
            modelIdentifier: "Mac16,12", ecid: "0x000259C92653801C",
            locationID: "02100000", bootedState: nil)
        XCTAssertEqual(TargetModelReadOnlyResolver.enrich(
            [booted], hints: [noStateHint])[0].mode, .connected)
    }

    func testDFUParserRejectsSmallTopLevelChipIDAndUsesSerial() {
        XCTAssertEqual(DFUUSBIdentityParser.field(
            topLevelRaw: "0x22", serial: "CPID:8132 BDID:2C", label: "CPID"),
            0x8132)
        XCTAssertEqual(DFUUSBIdentityParser.field(
            topLevelRaw: nil, serial: "CPID:8132 BDID:2C", label: "BDID"),
            0x2C)
    }

    func testPortNamingStoreRoundTripAndDebouncerAndThreshold() {
        let suite = "R1122-" + UUID().uuidString
        let defaults = UserDefaults(suiteName: suite)!
        defer { defaults.removePersistentDomain(forName: suite) }
        XCTAssertNil(PortNamingStore.name(for: "S3", defaults: defaults))
        PortNamingStore.setName("  左侧口  ", for: "S3", defaults: defaults)
        XCTAssertEqual(PortNamingStore.name(for: "S3", defaults: defaults), "左侧口")
        PortNamingStore.setName(nil, for: "S3", defaults: defaults)
        XCTAssertNil(PortNamingStore.name(for: "S3", defaults: defaults))
        PortNamingStore.setStartupDefaultKey("S4", defaults: defaults)
        XCTAssertEqual(PortNamingStore.startupDefaultKey(defaults: defaults), "S4")

        var debouncer = USBHotplugDebouncer(interval: 0.15)
        let t0 = Date(timeIntervalSince1970: 100)
        XCTAssertTrue(debouncer.accept(at: t0))
        XCTAssertFalse(debouncer.accept(at: t0.addingTimeInterval(0.05)))
        XCTAssertTrue(debouncer.accept(at: t0.addingTimeInterval(0.2)))

        XCTAssertTrue(DiskSpaceThreshold.isLow(availableBytes: 29_000_000_000))
        XCTAssertFalse(DiskSpaceThreshold.isLow(availableBytes: 30_000_000_000))
        XCTAssertFalse(DiskSpaceThreshold.isLow(availableBytes: nil))
    }

    func testPortCardFormatterAndDiscoveryRoots() {
        XCTAssertEqual(
            PortCardFormatter.modelAndANumber(model: "Mac16,12", aNumber: "A3240"),
            "Mac16,12 · A3240")
        XCTAssertEqual(
            PortCardFormatter.identityLine(
                ecid: "0x000259C92653801C", chipID: 0x8132, boardID: 0x2C),
            "ECID …801C · 0x8132/0x002C")
        let roots = FirmwareDiscoveryService.expandedRoots(
            [URL(fileURLWithPath: "/Users/Shared/MRA")],
            home: URL(fileURLWithPath: "/Users/test"),
            mountedVolumes: [URL(fileURLWithPath: "/Volumes/Ext")])
        XCTAssertTrue(roots.contains { $0.path == "/Users/Shared" })
        XCTAssertTrue(roots.contains { $0.path == "/Volumes/Ext" })
    }

    func testDFU1881WindowRecheckPolicy() {
        let t0: TimeInterval = 1_000
        XCTAssertTrue(DFU1881RecheckPolicy.isInsideWindow(
            now: t0 + 5, clickedAt: t0, windowSeconds: 15))
        XCTAssertFalse(DFU1881RecheckPolicy.isInsideWindow(
            now: t0 + 16, clickedAt: t0, windowSeconds: 15))
        XCTAssertTrue(DFU1881RecheckPolicy.shouldRecheck(
            productID: 0x1881, ecid: "0x123", alreadyRechecked: false,
            insideWindow: true))
        XCTAssertFalse(DFU1881RecheckPolicy.shouldRecheck(
            productID: 0x1881, ecid: "0x123", alreadyRechecked: true,
            insideWindow: true))
        XCTAssertFalse(DFU1881RecheckPolicy.shouldRecheck(
            productID: 0x1881, ecid: nil, alreadyRechecked: false,
            insideWindow: true))
        XCTAssertFalse(DFU1881RecheckPolicy.shouldRecheck(
            productID: 0x1227, ecid: "0x123", alreadyRechecked: false,
            insideWindow: true))
        let now = Date(timeIntervalSince1970: t0)
        XCTAssertFalse(DFU1881RecheckPolicy.allowsIdleRetry(
            lastQueried: now, now: now.addingTimeInterval(2)))
        XCTAssertTrue(DFU1881RecheckPolicy.allowsIdleRetry(
            lastQueried: now, now: now.addingTimeInterval(31)))
    }

    func testPortIdentitySummaryAndFirmwareMatch() {
        let summary = PortIdentitySummary.make(
            modelIdentifier: "Mac16,12", chipID: 0x8132, boardID: 0x2C,
            ecid: "0x000259C92653801C", mode: "DFU")
        XCTAssertEqual(summary.modelAndANumber, "Mac16,12 · A3240")
        XCTAssertEqual(summary.ecid, "0x000259C92653801C")
        XCTAssertEqual(summary.cpidBDID, "0x8132/0x002C")
        XCTAssertEqual(summary.mode, "DFU")
        XCTAssertTrue(PortDeviceOverviewLogic.matchedFirmware(
            entries: [], modelIdentifier: "Mac16,12").isEmpty)
        XCTAssertTrue(PortDeviceOverviewLogic.recentHistory(
            records: [], ecid: "0x1").isEmpty)
    }

}

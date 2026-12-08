import AppKit
import Foundation
import XCTest

@testable import DeviceCapturePrototype

/// R11.31.3（Track A / task-10）：发布隐私与基准包安全回归。
///
/// 覆盖：P0-1 生产源清除实机 ECID；P0-2 脱敏器 3 类漏检 + 导出前门禁；
/// P0-3 导出不误删同名目录且保留完整保存面板 URL；P1-6 校准器不猜测私有路径；
/// P1-7 截断/缺流如实标注「部分原始日志」；P2-1 亚秒耗时绝不显示 00:00；
/// P1-4 基准列表异步刷新且 View 渲染期不读盘。
@MainActor
final class R11_31_3PrivacyTests: XCTestCase {
    private var roots: [URL] = []

    override func tearDown() {
        for root in roots {
            try? FileManager.default.removeItem(at: root)
        }
        roots.removeAll()
        RestoreLiveChineseTimeline.shared.reset()
        super.tearDown()
    }

    // MARK: - 夹具

    private func makeRoot() -> URL {
        let url = FileManager.default.temporaryDirectory
            .appendingPathComponent("mra-r11313-\(UUID().uuidString)",
                                    isDirectory: true)
        try? FileManager.default.createDirectory(
            at: url, withIntermediateDirectories: true)
        roots.append(url)
        return url
    }

    private func makeStore(local: URL? = nil) -> GoldenBaselineStore {
        GoldenBaselineStore(
            localRoot: local ?? makeRoot(),
            builtinRoot: makeRoot(),
            sanitizer: GoldenBaselineSanitizer(hostname: "mra-test-host"),
            now: { Date(timeIntervalSince1970: 1_780_000_000) })
    }

    private func task(
        model: String = "Mac14,2",
        outputTail: [String] = [],
        rawDirectory: String? = nil
    ) -> RestoreTaskSnapshot {
        let attempt = UUID()
        let start = Date(timeIntervalSince1970: 1_770_000_000)
        let end = start.addingTimeInterval(240)
        var lifecycle = RestoreLifecycleTimes(
            userConfirmed: RestoreLifecycleClock.now(wallTime: start))
        lifecycle.processLaunched = RestoreLifecycleClock.now(wallTime: start)
        lifecycle.outcomeConfirmed = RestoreLifecycleClock.now(wallTime: end)
        var snapshot = RestoreTaskSnapshot(
            id: attempt, attemptID: attempt,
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
            userConfirmedAt: start, phase: .terminal,
            outcome: .success,
            stepText: "正在写入系统镜像（ASR 42%）",
            failureText: "")
        snapshot.finishedAt = end
        snapshot.cfgutilOutputTail = outputTail
        if let rawDirectory {
            snapshot.rawArchive = RestoreArchiveRecord(
                archiveID: "archive-\(attempt.uuidString)",
                taskID: attempt, attemptID: attempt,
                directoryPath: rawDirectory,
                manifestPath: rawDirectory + "/manifest.json",
                manifestSHA256: "", outcome: .success,
                modelFamilyKey: model, publishedAt: end,
                directorySyncLevel: .full, localStagingRetained: false,
                baselineEligible: true)
        }
        return snapshot
    }

    private func sourceFile(_ name: String, file: StaticString = #filePath)
        throws -> String {
        let app = URL(fileURLWithPath: "\(file)")
            .deletingLastPathComponent()   // DeviceCapturePrototypeTests
            .deletingLastPathComponent()   // Tests
            .deletingLastPathComponent()   // App
        let url = app
            .appendingPathComponent("Sources/DeviceCapturePrototype")
            .appendingPathComponent(name)
        return try String(contentsOf: url, encoding: .utf8)
    }

    private func workspaceSourceRoot(file: StaticString = #filePath) -> URL {
        URL(fileURLWithPath: "\(file)")
            .deletingLastPathComponent()
            .deletingLastPathComponent()
            .deletingLastPathComponent()
            .appendingPathComponent("Sources", isDirectory: true)
    }

    // MARK: - P0-1 生产源不得含实机 ECID

    func testP01ProductionSourcesContainNoCapturedECID() throws {
        // R11.31.4（P1-1）：实机 ECID 全文与 11 位前缀都必须绝迹。
        // 只擦全文而保留同族前缀，仍会泄露同一台设备的高位 ECID。
        let realECID = "0012682E0CFB401E"
        let capturedPrefix = "0012682E0CFB4"
        let root = workspaceSourceRoot()
        XCTAssertEqual(
            root.lastPathComponent, "Sources",
            "扫描范围必须是整个 App/Sources：\(root.path)")
        var scanned = 0
        var fullHits: [String] = []
        var prefixHits: [String] = []
        let enumerator = FileManager.default.enumerator(
            at: root, includingPropertiesForKeys: [.isRegularFileKey])
        while let url = enumerator?.nextObject() as? URL {
            guard url.pathExtension == "swift" else { continue }
            scanned += 1
            let text = try String(contentsOf: url, encoding: .utf8)
                .uppercased()
            if text.contains(realECID) {
                fullHits.append(url.lastPathComponent)
            }
            if text.contains(capturedPrefix) {
                prefixHits.append(url.lastPathComponent)
            }
        }
        XCTAssertGreaterThan(scanned, 100, "应扫描全部生产源文件")
        XCTAssertTrue(
            fullHits.isEmpty,
            "生产源仍含实机 ECID \(realECID)：\(fullHits)")
        XCTAssertTrue(
            prefixHits.isEmpty,
            "生产源仍含实机 ECID 前缀 \(capturedPrefix)：\(prefixHits)")

        // 明显合成的假 ID 必须已接入两个主要夹具入口。
        let models = try sourceFile("Models.swift")
        XCTAssertTrue(models.contains("0000000000000001"))
        let uiFixture = try sourceFile("UIFixture.swift")
        XCTAssertTrue(uiFixture.contains("0000000000000001"))
        XCTAssertTrue(
            uiFixture.contains("0000000000000002"),
            "多目标夹具必须使用纯合成 ECID")
        let minimalWorkbench = try sourceFile("MinimalWorkbenchView.swift")
        XCTAssertTrue(minimalWorkbench.contains("0000000000000001"))
    }

    // MARK: - P2-1 恢复页渲染期零同步 fileExists

    func testP21RestoreWorkspaceRenderBodyHasNoSynchronousFileExists() throws {
        // R11.31.4（P2-1）：渲染期只允许读 @State 异步快照；唯一的同步
        // fileExists 必须留在 RawOutputDirectoryProbe 的后台 Task 内。
        let source = try sourceFile("FirmwareRestoreWorkspaceView.swift")
        let probeMarker = "enum RawOutputDirectoryProbe"
        let probeRange = try XCTUnwrap(
            source.range(of: probeMarker),
            "应保留 RawOutputDirectoryProbe 异步探测入口")
        let probeTail = source[probeRange.lowerBound...]
        let probeEnd = try XCTUnwrap(
            probeTail.range(of: "\n}\n"),
            "RawOutputDirectoryProbe 应有完整类型定义")
        let probe = probeTail[..<probeEnd.upperBound]
        XCTAssertTrue(
            probe.contains("Task.detached"),
            "RawOutputDirectoryProbe 必须在后台 Task 内做存在性探测")
        XCTAssertTrue(
            probe.contains("fileExists"))

        let renderSource = source.replacingOccurrences(
            of: String(probe), with: "")
        XCTAssertFalse(
            renderSource.contains("FileManager.default.fileExists"),
            "恢复页渲染区不得出现同步 FileManager.fileExists")
        XCTAssertFalse(
            renderSource.contains(".disabled(!FileManager"),
            "按钮禁用必须基于异步 @State 快照")
        let asyncProbeUses = source.components(
            separatedBy: "await RawOutputDirectoryProbe.exists").count - 1
        XCTAssertGreaterThanOrEqual(
            asyncProbeUses, 3,
            "三处「打开原始日志目录」都必须走异步快照：\(asyncProbeUses)")
        XCTAssertTrue(
            source.contains("rawOutputDirectoryExists"),
            "@State 快照字典必须保留")
    }

    // MARK: - P0-2 脱敏器 3 类漏检

    private let hyphenUDID = "00008112-0012682E0CFB401E"
    private let plistSerial = "C02XK1234567"
    private let jsonECID = "0x0012682E0CFB401E"

    func testP02SanitizerMasksNewLeakForms() {
        let sanitizer = GoldenBaselineSanitizer(hostname: "mra-test-host")
        let raw = """
        UDID \(hyphenUDID)
        <key>IOPlatformSerialNumber</key>
        <string>\(plistSerial)</string>
        IOPlatformSerialNumber = "\(plistSerial)"
        {"ecid": "\(jsonECID)", "ECID": "0012682E0CFB401E", "Ecid": "0x0012682e0cfb401e"}
        """
        let masked = sanitizer.sanitize(raw)
        XCTAssertFalse(masked.contains(hyphenUDID))
        XCTAssertFalse(masked.contains(plistSerial))
        XCTAssertFalse(masked.localizedCaseInsensitiveContains("0012682e0cfb401e"))
        XCTAssertTrue(masked.contains("<redacted"))
        XCTAssertTrue(
            sanitizer.leaks(in: masked).isEmpty,
            "脱敏后仍触发红队：\(sanitizer.leaks(in: masked))"
        )
    }

    func testP02RedTeamDetectsEachNewLeakForm() {
        let sanitizer = GoldenBaselineSanitizer(hostname: "mra-test-host")
        let cases: [(String, String, String)] = [
            ("hyphen-udid", "UDID \(hyphenUDID)", "UDID"),
            ("plist-serial",
             "<key>IOPlatformSerialNumber</key><string>\(plistSerial)</string>",
             "IOPlatformSerialNumber"),
            ("plist-serial-assignment",
             "IOPlatformSerialNumber = \"\(plistSerial)\"",
             "IOPlatformSerialNumber"),
            ("json-ecid", "{\"ecid\": \"\(jsonECID)\"}", "JSON ECID"),
        ]
        for (label, text, expected) in cases {
            let findings = sanitizer.leaks(in: text)
            XCTAssertFalse(findings.isEmpty, "\(label) 未被红队检出")
            XCTAssertTrue(
                findings.contains { $0.contains(expected) },
                "\(label) 检出标签不符：\(findings)")
            let failures = sanitizer.validateForWrite(
                contents: ["sanitized_restore.log": text])
            XCTAssertFalse(failures.isEmpty, "\(label) 未被拒写")
        }
    }

    func testP02ExportRefusesUnsanitizedExistingPackage() throws {
        let store = makeStore()
        let package = try store.captureSynchronouslyForTesting(
            task: task(outputTail: ["tail line"]))
        // 模拟旧版本留下的未脱敏包。
        try "UDID \(hyphenUDID) ECID: 0012682E0CFB401E".write(
            to: package.appendingPathComponent("sanitized_restore.log"),
            atomically: true, encoding: .utf8)
        let destination = makeRoot().appendingPathComponent(
            "ExportedBaseline", isDirectory: true)
        let exported = store.exportPackage(
            modelIdentifier: "Mac14,2", tier: .standard, to: destination)
        XCTAssertNil(exported, "未脱敏旧包必须拒绝导出")
        XCTAssertTrue(store.lastCaptureMessage.contains("拒绝导出"),
                      store.lastCaptureMessage)
        XCTAssertFalse(FileManager.default.fileExists(atPath: destination.path))
    }

    // MARK: - P0-3 导出不误删同名目录

    func testP03ExportToExactURLKeepsUnrelatedSameNameDirectory() throws {
        let store = makeStore()
        _ = try store.captureSynchronouslyForTesting(task: task())
        let parent = makeRoot()
        let unrelated = parent.appendingPathComponent(
            "GoldenBaseline_Mac14,2_standard", isDirectory: true)
        try FileManager.default.createDirectory(
            at: unrelated, withIntermediateDirectories: true)
        let sentinel = unrelated.appendingPathComponent("用户数据.txt")
        try "keep".write(to: sentinel, atomically: true, encoding: .utf8)

        let destination = parent.appendingPathComponent(
            "我的导出", isDirectory: true)
        let exported = store.exportPackage(
            modelIdentifier: "Mac14,2", tier: .standard, to: destination)
        XCTAssertEqual(exported?.standardizedFileURL,
                       destination.standardizedFileURL)
        XCTAssertTrue(FileManager.default.fileExists(
            atPath: destination.appendingPathComponent("manifest.json").path))
        XCTAssertTrue(FileManager.default.fileExists(atPath: sentinel.path),
                      "无关同名目录不得被删除")
        XCTAssertFalse(store.lastCaptureMessage.contains("失败"),
                       store.lastCaptureMessage)
        let leftovers = try FileManager.default.contentsOfDirectory(
            atPath: parent.path)
        XCTAssertFalse(leftovers.contains { $0.hasPrefix(".tmp-export") },
                       "导出临时目录不得残留：\(leftovers)")
    }

    func testP03ExportOverwritesExplicitlyChosenExistingURL() throws {
        let store = makeStore()
        _ = try store.captureSynchronouslyForTesting(task: task())
        let parent = makeRoot()
        let destination = parent.appendingPathComponent(
            "GoldenBaseline_Mac14,2_standard", isDirectory: true)
        try FileManager.default.createDirectory(
            at: destination, withIntermediateDirectories: true)
        let stale = destination.appendingPathComponent("stale.txt")
        try "stale".write(to: stale, atomically: true, encoding: .utf8)
        let exported = store.exportPackage(
            modelIdentifier: "Mac14,2", tier: .standard, to: destination)
        XCTAssertNotNil(exported)
        XCTAssertTrue(FileManager.default.fileExists(
            atPath: destination.appendingPathComponent("manifest.json").path))
        XCTAssertFalse(FileManager.default.fileExists(atPath: stale.path),
                       "用户显式选择的完整 URL 应被原子替换")
    }

    func testP03ViewKeepsFullSavePanelURLAndRefreshesList() throws {
        let views = try sourceFile("GoldenBaselineViews.swift")
        XCTAssertTrue(views.contains("let destination = panel.url"),
                      "保存面板必须保留完整 url")
        XCTAssertFalse(views.contains("deletingLastPathComponent"),
                       "不得丢弃用户选择文件名后再拼默认目录")
        XCTAssertTrue(views.contains("refreshPackages"),
                      "View 应在 .task/动作后异步刷新列表")
        XCTAssertTrue(views.contains(".task"))
        XCTAssertFalse(views.contains("listPackages()"),
                       "View body 渲染期不得同步读盘")
        XCTAssertFalse(views.contains("store.listPackages"),
                       "View 渲染期不得同步读盘")
    }

    // MARK: - P1-6 校准器不猜测私有路径

    func testP16CalibrationLauncherRequiresUserSelectedPath() throws {
        let suite = "mra-r11313-launcher-\(UUID().uuidString)"
        let defaults = UserDefaults(suiteName: suite)!
        defer { defaults.removePersistentDomain(forName: suite) }
        // 没有任何保存路径：即使某默认位置存在文件也不猜测。
        XCTAssertNil(CalibrationToolLauncher.resolvedAppURL(
            environment: [:], defaults: defaults, fileExists: { _ in true }))
        // 有保存路径：允许使用。
        let saved = "/Users/someone/Hardware Preview B.1.app"
        defaults.set(saved, forKey: CalibrationToolLauncher.savedAppPathKey)
        let resolved = CalibrationToolLauncher.resolvedAppURL(
            environment: [:], defaults: defaults, fileExists: { _ in true })
        XCTAssertEqual(resolved?.path, saved)
        XCTAssertTrue(CalibrationToolLauncher.missingAppMessage.contains("手动选择"))

        let launcher = try sourceFile("CalibrationToolLauncher.swift")
        XCTAssertFalse(launcher.contains("deepseek-harness"),
                       "不得硬编码作者工作区路径")
        XCTAssertFalse(launcher.contains("example-user"),
                       "不得按作者账户名拼回退路径")
        XCTAssertFalse(launcher.contains("defaultRelativePath"))
    }

    func testP16AdoptUserSelectedAppPersistsPath() throws {
        let suite = "mra-r11313-launcher2-\(UUID().uuidString)"
        let defaults = UserDefaults(suiteName: suite)!
        defer { defaults.removePersistentDomain(forName: suite) }
        let app = makeRoot().appendingPathComponent("Calibration.app")
        try FileManager.default.createDirectory(
            at: app, withIntermediateDirectories: true)
        let launcher = CalibrationToolLauncher()
        launcher.adoptUserSelectedApp(app, defaults: defaults)
        XCTAssertEqual(launcher.lastAppPath, app.path)
        let resolved = CalibrationToolLauncher.resolvedAppURL(
            environment: [:], defaults: defaults,
            fileExists: { FileManager.default.fileExists(atPath: $0) })
        XCTAssertEqual(resolved?.path, app.path)
    }

    // MARK: - P1-7 截断/缺流如实标注

    func testP17FullRawOnlyWhenBothStreamsComplete() throws {
        let sanitizer = GoldenBaselineSanitizer(hostname: "mra-test-host")
        let directory = makeRoot()
        try "stdout line".write(
            to: directory.appendingPathComponent("stdout.raw"),
            atomically: true, encoding: .utf8)
        try "stderr line".write(
            to: directory.appendingPathComponent("stderr.raw"),
            atomically: true, encoding: .utf8)
        let artifacts = try GoldenBaselinePackageBuilder.build(
            task: task(rawDirectory: directory.path),
            modelIdentifier: "Mac14,2", tier: .standard,
            records: [], sanitizer: sanitizer,
            capturedAt: Date(timeIntervalSince1970: 1_780_000_000))
        XCTAssertEqual(artifacts.manifest.logScope, .fullRaw)
        XCTAssertEqual(artifacts.manifest.logScope.title, "完整原始日志")
        let capture = try XCTUnwrap(artifacts.manifest.rawLogCapture)
        XCTAssertEqual(capture.stdoutBytes, 11)
        XCTAssertEqual(capture.stderrBytes, 11)
        XCTAssertFalse(capture.truncated)
        XCTAssertFalse(capture.missingAnyStream)
    }

    func testP17TruncatedOrMissingStreamIsPartialRaw() throws {
        let sanitizer = GoldenBaselineSanitizer(hostname: "mra-test-host")
        let capturedAt = Date(timeIntervalSince1970: 1_780_000_000)

        // 缺 stderr 流 → partialRaw。
        let missing = makeRoot()
        try "only stdout".write(
            to: missing.appendingPathComponent("stdout.raw"),
            atomically: true, encoding: .utf8)
        let missingArtifacts = try GoldenBaselinePackageBuilder.build(
            task: task(rawDirectory: missing.path),
            modelIdentifier: "Mac14,2", tier: .standard,
            records: [], sanitizer: sanitizer, capturedAt: capturedAt)
        XCTAssertEqual(missingArtifacts.manifest.logScope, .partialRaw)
        XCTAssertEqual(missingArtifacts.manifest.logScope.title, "部分原始日志")
        let missingCapture = try XCTUnwrap(
            missingArtifacts.manifest.rawLogCapture)
        XCTAssertTrue(missingCapture.missingAnyStream)
        XCTAssertNil(missingCapture.stderrBytes)

        // stdout 超 2 MiB 截断 → partialRaw，并记录原始字节长度与截断标记。
        let truncated = makeRoot()
        let big = Data(repeating: UInt8(ascii: "a"), count: 2 * 1024 * 1024 + 64)
        try big.write(to: truncated.appendingPathComponent("stdout.raw"))
        try "stderr line".write(
            to: truncated.appendingPathComponent("stderr.raw"),
            atomically: true, encoding: .utf8)
        let truncatedArtifacts = try GoldenBaselinePackageBuilder.build(
            task: task(rawDirectory: truncated.path),
            modelIdentifier: "Mac14,2", tier: .standard,
            records: [], sanitizer: sanitizer, capturedAt: capturedAt)
        XCTAssertEqual(truncatedArtifacts.manifest.logScope, .partialRaw)
        let truncatedCapture = try XCTUnwrap(
            truncatedArtifacts.manifest.rawLogCapture)
        XCTAssertTrue(truncatedCapture.stdoutTruncated)
        XCTAssertTrue(truncatedCapture.truncated)
        XCTAssertEqual(truncatedCapture.stdoutBytes, big.count)

        // manifest 如实序列化 partial_raw 与字节标记。
        let contents = try truncatedArtifacts.fileContents()
        let manifestText = try XCTUnwrap(contents["manifest.json"])
        XCTAssertTrue(manifestText.contains("partial_raw"), manifestText)
        XCTAssertTrue(manifestText.contains("stdoutBytes"), manifestText)
    }

    func testP17SettingsListShowsHonestLogScopeTitle() throws {
        let store = makeStore()
        _ = try store.captureSynchronouslyForTesting(task: task())
        let item = try XCTUnwrap(store.listPackages().first)
        XCTAssertEqual(item.logScopeDisplayText, "内存尾部（未保存原始日志）")
        XCTAssertEqual(GoldenBaselineLogScope.partialRaw.rawValue, "partial_raw")
    }

    // MARK: - P2-1 亚秒耗时

    func testP21SubSecondDurationNeverShowsZeroZero() {
        XCTAssertEqual(GoldenBaselineDuration.displayText(for: 0.4), "<1s")
        XCTAssertEqual(GoldenBaselineDuration.displayText(for: 0.05), "<1s")
        XCTAssertNil(GoldenBaselineDuration.displayText(for: 0))
        XCTAssertNil(GoldenBaselineDuration.displayText(for: -0.4))
        XCTAssertNil(GoldenBaselineDuration.displayText(for: nil))
        XCTAssertEqual(GoldenBaselineDuration.displayText(for: 1.2), "00:01")
        XCTAssertEqual(GoldenBaselineDuration.listDisplayText(for: 0.4), "<1s")

        let diff = BaselineDiffSummary(
            modelIdentifier: "Mac14,2", tier: .standard,
            lastPassedMilestone: nil, interruptionMilestone: nil,
            expectedNextStep: nil,
            actualDurationSeconds: 0.2, expectedDurationSeconds: 0.4,
            failureText: "")
        XCTAssertFalse(diff.displayLines.contains { $0.contains("00:00") },
                       "\(diff.displayLines)")
        XCTAssertTrue(diff.displayLines.contains { $0.contains("<1s") },
                      "\(diff.displayLines)")
        XCTAssertEqual(BaselineDiffSummary.durationText(0.4), "<1s")
    }

    // MARK: - P1-4 列表异步刷新 + 纯函数排序

    func testP14PackageListPublishesAfterAsyncRefresh() async throws {
        let store = makeStore()
        XCTAssertTrue(store.packages.isEmpty)
        _ = try store.captureSynchronouslyForTesting(task: task())
        await store.refreshPackages()
        XCTAssertEqual(store.packages.map(\.modelIdentifier), ["Mac14,2"])
        XCTAssertTrue(store.deletePackage(
            modelIdentifier: "Mac14,2", tier: .standard))
        await store.refreshPackages()
        XCTAssertTrue(store.packages.isEmpty)
    }

    func testP14SortedPackageItemsPureFunction() {
        let items = ["MacBookPro18,2", "Mac14,2", "Mac14,2"].enumerated().map {
            index, model in
            GoldenBaselineListItem(
                modelIdentifier: model,
                tier: index == 2 ? .deep : .standard,
                source: .local,
                productVersion: nil, productBuild: nil,
                totalDurationSeconds: nil,
                capturedAt: Date(timeIntervalSince1970: 1_780_000_000),
                logScope: .memoryTail,
                directoryURL: URL(fileURLWithPath: "/tmp/\(index)"))
        }
        let sorted = GoldenBaselineStore.sortedPackageItems(items)
        XCTAssertEqual(sorted.map { $0.modelIdentifier + "/" + $0.tier.rawValue }, [
            "Mac14,2/standard", "Mac14,2/deep", "MacBookPro18,2/standard",
        ])
    }
}

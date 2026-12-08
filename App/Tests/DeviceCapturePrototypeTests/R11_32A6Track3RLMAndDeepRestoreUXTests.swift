import Foundation
import XCTest
@testable import DeviceCapturePrototype

/// R11.32A6 Track 3（RLM 页内三分栏 / 中文简略 / 一键清空 + 深度诊断门禁解耦 / 双模式日志预览）
/// 行为回归。
///
/// 覆盖执行合同 §四.3 全部条目：
/// 1. RLM 页内三段切换 + 三个子页接线 + 两个低频折叠区 + 就绪绿灯/清空本次标识；
/// 2. `LogPreviewFormatter` NDJSON → 中文简略、首行过滤元信息中性灰零假红、按行缓存有界、模式过滤；
/// 3. 「清空本次」可用性投影（采集中/可清空/已保存/无日志）与视图复位接线；
/// 4. `requiresPrefatoryConfirmation` 门禁真行为：Revive 无勾选走完 freeze → 确认弹窗 →
///    consume → start；Restore 无勾选阻断且拒绝 freeze/consume；切换 operation 旧确认失效；
/// 5. 深度诊断有界内存环形缓冲（400 行 / 单行 512 字符 / attemptID 隔离复位）与切行 carry；
/// 6. `DeepRestoreSheet` 双模式预览源码零同步读盘、导出链路未新增写入口。
///
/// 全部离线：不启动真实子进程、不连接设备、不枚举 USB、不读真实日志。
@MainActor
final class R11_32A6Track3RLMAndDeepRestoreUXTests: XCTestCase {

    private var root: URL!

    override func setUp() {
        super.setUp()
        MainActor.assumeIsolated {
            ActiveOperationCoordinator.shared.resetForTesting()
        }
        root = FileManager.default.temporaryDirectory
            .appendingPathComponent("r11-32a6-track3-\(UUID().uuidString)", isDirectory: true)
        try? FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
    }

    override func tearDown() {
        if let root { try? FileManager.default.removeItem(at: root) }
        root = nil
        super.tearDown()
    }

    // MARK: - 源码读取（沿用既有源码级契约断言风格）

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

    private func slice(
        _ text: String,
        from start: String,
        to end: String
    ) throws -> String {
        let startRange = try XCTUnwrap(
            text.range(of: start), "切片起点缺失：\(start)")
        let endRange = try XCTUnwrap(
            text.range(of: end, range: startRange.upperBound..<text.endIndex),
            "切片终点缺失：\(end)")
        return String(text[startRange.lowerBound..<endRange.lowerBound])
    }

    // MARK: - 夹具（复用既有 Fake 环境，只读不落真机）

    private func board(_ ecid: String) -> DeepRestoreDeviceIdentity {
        DeepRestoreDeviceIdentity(
            ecidCanonicalHex: ecid, cpid: 0x6001, bdid: 0x000A, mode: .dfu)
    }

    private func makeFirmware() throws -> URL {
        let url = root.appendingPathComponent("UniversalMac_15.6.1_24G90_Restore.ipsw")
        try Data("fake-ipsw".utf8).write(to: url)
        return url
    }

    private func makeLease() -> RestoreProcessLease {
        RestoreProcessLease(
            lockURL: root.appendingPathComponent("track3.lease"),
            requiresProtectedParent: false,
            launchGrace: 0,
            checkOrphanCfgutil: false)
    }

    private func makeModel(
        runner: FakeDeepRestoreHelper
    ) -> (DeepRestoreSessionModel, FakeDeepRestoreEnvironment) {
        let device = board("0011223344556677")
        let environment = FakeDeepRestoreEnvironment(
            helperURL: root.appendingPathComponent("mra-deep-restore-helper"),
            sessionRoot: root.appendingPathComponent("sessions", isDirectory: true),
            runner: runner,
            lease: makeLease(),
            devices: [device])
        return (DeepRestoreSessionModel(environment: environment), environment)
    }

    private func waitUntil(
        timeout: TimeInterval = 5,
        _ condition: () -> Bool
    ) async {
        let deadline = Date().addingTimeInterval(timeout)
        while Date() < deadline {
            if condition() { return }
            try? await Task.sleep(nanoseconds: 20_000_000)
        }
    }

    private func waitForIdle(_ model: DeepRestoreSessionModel) async {
        await waitUntil { !model.phase.isBusy }
        // 让收尾的后台归档任务有一步落地机会（不读盘，仅避免拆目录竞态）。
        try? await Task.sleep(nanoseconds: 80_000_000)
    }

    // MARK: - 1. RLM 页内三分栏

    func testRLMPageHasThreeSectionsInContractOrderWithLiveDefault() {
        XCTAssertEqual(
            RLMDiagnosticsPageSection.allCases,
            [.liveCapture, .history, .baseline])
        XCTAssertEqual(
            RLMDiagnosticsPageSection.allCases.map(\.title),
            ["RLM 实时采集", "深度诊断记录", "黄金基准"])
        XCTAssertEqual(RLMDiagnosticsPageSection.defaultSection, .liveCapture)
    }

    func testRLMPageWiresSectionsCollapsedBlocksAndReadinessLamp() throws {
        let view = try source("LogCaptureWorkspaceView.swift")
        // 页内三段切换条 + 三个子页。
        XCTAssertTrue(view.contains("rlm-page-sections"))
        XCTAssertTrue(view.contains("switch pageSection"))
        XCTAssertTrue(view.contains("DeepRestoreHistorySection()"))
        XCTAssertTrue(view.contains("GoldenBaselineWorkspaceSection()"))
        // 低频区块默认收起（初始 false）。
        XCTAssertTrue(view.contains("DisclosureGroup(L10n.t(\"历史日志分析\")"))
        XCTAssertTrue(view.contains("DisclosureGroup(L10n.t(\"日志与导出设置\")"))
        XCTAssertTrue(view.contains("@State private var showImportSection = false"))
        XCTAssertTrue(view.contains("@State private var showAdvancedSettings = false"))
        XCTAssertTrue(view.contains("rlm-import-section"))
        XCTAssertTrue(view.contains("rlm-export-settings"))
        // 就绪绿灯：异步探测 + 点按重检，body 零同步 I/O。
        XCTAssertTrue(view.contains("RLMReadinessProbe.run("))
        XCTAssertTrue(view.contains("rawLogDirectory: preferences.rawLogDirectory"))
        XCTAssertTrue(view.contains("autoMonitorEnabled: preferences.autoMonitorEnabled"))
        XCTAssertTrue(view.contains("rlm-readiness-lamp"))
        XCTAssertTrue(view.contains(".task {"), "就绪检测必须走 .task 异步路径")
        // 一键清空。
        XCTAssertTrue(view.contains("清空本次"))
        XCTAssertTrue(view.contains("rlm-clear-session"))
        // 冻结的 5 个 rlm-* 标识与预览底色保持不变。
        for identifier in [
            "rlm-control-header", "rlm-telemetry-bar", "rlm-error-clue-bar",
            "rlm-preview-filter", "rlm-bottom-actions",
        ] {
            XCTAssertTrue(view.contains(identifier), "旧标识丢失：\(identifier)")
        }
        XCTAssertTrue(view.contains("Color(nsColor: .textBackgroundColor)"))
        XCTAssertTrue(view.contains("在 Finder 中打开原始目录"))
    }

    func testRLMPageBodyHasNoSynchronousDiskRead() throws {
        let view = try source("LogCaptureWorkspaceView.swift")
        let body = try slice(
            view,
            from: "var body: some View {",
            to: ".onAppear { capture.setPreviewVisible(true) }")
        XCTAssertTrue(body.contains("GoldenBaselineWorkspaceSection()"))
        for forbidden in [
            "Data(contentsOf:", "String(contentsOf:", "FileManager",
            "FileHandle", "read(upToCount",
        ] {
            XCTAssertFalse(body.contains(forbidden), "RLM 页 body 不得同步读盘：\(forbidden)")
        }
    }

    // MARK: - 2. 预览三段切换与 LogPreviewFormatter

    func testPreviewDisplayModesDefaultChineseAndSemantics() {
        XCTAssertEqual(RLMPreviewDisplayMode.defaultMode, .chinese)
        XCTAssertEqual(
            RLMPreviewDisplayMode.allCases.map(\.title),
            ["中文简略", "仅看报错", "原始原文"])
        XCTAssertTrue(RLMPreviewDisplayMode.chinese.usesChineseText)
        XCTAssertFalse(RLMPreviewDisplayMode.chinese.showsOnlyErrors)
        XCTAssertTrue(RLMPreviewDisplayMode.errors.showsOnlyErrors)
        XCTAssertFalse(RLMPreviewDisplayMode.errors.usesChineseText)
        XCTAssertFalse(RLMPreviewDisplayMode.raw.showsOnlyErrors)
        XCTAssertFalse(RLMPreviewDisplayMode.raw.usesChineseText)
    }

    func testFormatterParsesNDJSONIntoChineseBriefAndKeepsRawBytes() throws {
        let formatter = LogPreviewFormatter()
        let line = #"{"timestamp":"2026-12-07 10:00:00.123456+0800","eventMessage":"RestoreOS restore finished","processImagePath":"/usr/libexec/MobileDeviceService","subsystem":"com.apple.MobileDevice","messageType":"Info"}"#
        let rows = formatter.rows(for: [line])
        XCTAssertEqual(rows.count, 1)
        let row = try XCTUnwrap(rows.first)
        // 原文逐字节保留（不改 previewLines 语义）。
        XCTAssertEqual(row.rawOriginalLine, line)
        // 时间解析。
        XCTAssertEqual(row.timestampText, "2026-12-07 10:00:00")
        // 中文简略 = 进程 + 消息。
        XCTAssertTrue(row.chineseText.contains("MobileDeviceService"),
                      "中文简略必须带事件来源：\(row.chineseText)")
        XCTAssertTrue(row.chineseText.contains("RestoreOS restore finished"),
                      "中文简略必须带事件内容：\(row.chineseText)")
        XCTAssertFalse(row.isErrorLine)
        XCTAssertFalse(row.isCaptureMetadataLine)
        // 中文模式显示「时间 + 中文简略」，原文模式逐字节原文。
        XCTAssertTrue(formatter.displayText(for: row, displayMode: .chinese)
            .hasPrefix("2026-12-07 10:00:00"))
        XCTAssertEqual(
            formatter.displayText(for: row, displayMode: .raw), line)
    }

    func testFormatterMarksCaptureMetadataNeutralGrayWithZeroFalseRed() throws {
        // 首行 `Filtering the log data using "` 即使内含 RamrodErrorDomain，
        // 也必须按中性灰元信息渲染，绝不标红。
        let metadata = #"Filtering the log data using "subsystem == \"com.apple.defaults\" OR eventMessage CONTAINS \"RamrodErrorDomain\"""#
        XCTAssertTrue(LogErrorClueClassifier.isCaptureMetadataLine(metadata))
        let metadataRow = LogPreviewFormatter.parsedLine(from: metadata)
        XCTAssertTrue(metadataRow.isCaptureMetadataLine)
        XCTAssertFalse(metadataRow.isErrorLine, "采集元信息行不得假红")
        XCTAssertTrue(metadataRow.chineseText.contains("采集元信息"))

        // 真实报错行仍然命中并标红。
        let errorLine = #"{"timestamp":"2026-12-07 10:00:01.000+0800","eventMessage":"RamrodErrorDomain code 0x8 failed","processImagePath":"/usr/libexec/MobileDeviceService"}"#
        let errorRow = LogPreviewFormatter.parsedLine(from: errorLine)
        XCTAssertTrue(errorRow.isErrorLine)
        XCTAssertFalse(errorRow.isCaptureMetadataLine)
        XCTAssertTrue(errorRow.chineseText.hasPrefix("报错"))

        // 视图侧：元信息行用中性灰（tertiaryLabelColor），报错行才用 systemRed。
        let view = try source("LogCaptureWorkspaceView.swift")
        let color = try slice(
            view,
            from: "private func previewRowColor(",
            to: "private var previewTitle")
        XCTAssertTrue(color.contains("row.isCaptureMetadataLine"))
        XCTAssertTrue(color.contains("Color(nsColor: .tertiaryLabelColor)"))
        XCTAssertTrue(color.contains("Color(nsColor: .systemRed)"))
        let tertiaryIndex = try XCTUnwrap(
            color.range(of: "tertiaryLabelColor")).lowerBound
        let redIndex = try XCTUnwrap(color.range(of: "systemRed")).lowerBound
        XCTAssertLessThan(tertiaryIndex, redIndex, "元信息必须先于报错判定（零假红）")
    }

    func testFormatterCachesPerLineAndStaysBounded() {
        let formatter = LogPreviewFormatter()
        let lines = (0..<10).map {
            #"{"timestamp":"2026-12-07 10:00:0\#($0).000+0800","eventMessage":"tick \#($0)"}"#
        }
        _ = formatter.rows(for: lines)
        let firstParseCount = formatter.parseCount
        XCTAssertEqual(formatter.cachedLineCount, 10)
        _ = formatter.rows(for: lines)
        XCTAssertEqual(formatter.parseCount, firstParseCount,
                       "同一原文行必须命中按行缓存，不得重复解析")
        // 有界：超过缓存上限整体丢弃，绝不无界增长。
        let many = (0..<(LogPreviewFormatter.maximumCachedLines + 500))
            .map { "line-\($0)" }
        _ = formatter.rows(for: many)
        XCTAssertLessThanOrEqual(
            formatter.cachedLineCount, LogPreviewFormatter.maximumCachedLines)
    }

    func testFormatterFiltersOnlyErrorsAndPreservesRawOrder() throws {
        let formatter = LogPreviewFormatter()
        let lines = [
            #"{"timestamp":"2026-12-07 10:00:00.000+0800","eventMessage":"normal boot step"}"#,
            #"{"timestamp":"2026-12-07 10:00:01.000+0800","eventMessage":"I2C timeout on port 3"}"#,
            #"{"timestamp":"2026-12-07 10:00:02.000+0800","eventMessage":"waiting for device"}"#,
        ]
        // 默认中文简略：三行全显示。
        XCTAssertEqual(formatter.rows(for: lines).count, 3)
        // 仅看报错：只留超时行，且显示原文（便于排障）。
        let errors = formatter.rows(for: lines, displayMode: .errors)
        XCTAssertEqual(errors.count, 1)
        XCTAssertEqual(errors.first?.rawOriginalLine, lines[1])
        XCTAssertEqual(
            formatter.displayText(for: try XCTUnwrap(errors.first), displayMode: .errors),
            lines[1])
        // 原始原文：逐字节、保序、保索引。
        let raw = formatter.rows(for: lines, displayMode: .raw)
        XCTAssertEqual(raw.map(\.rawOriginalLine), lines)
        XCTAssertEqual(raw.map(\.id), [0, 1, 2])
        // 搜索词在三种模式下都生效。
        XCTAssertEqual(formatter.rows(for: lines, searchText: "timeout").count, 1)
    }

    // MARK: - 3. 显眼「清空本次」

    func testClearSessionAvailabilityMatrix() {
        let capturing = RLMClearSessionAvailability.make(
            isCapturing: true, canDiscardUnsavedSession: true, hasPreviewContent: true)
        XCTAssertFalse(capturing.isEnabled)
        XCTAssertTrue(capturing.disabledReason.contains("先停止采集"))

        let finishedUnsaved = RLMClearSessionAvailability.make(
            isCapturing: false, canDiscardUnsavedSession: true, hasPreviewContent: true)
        XCTAssertTrue(finishedUnsaved.isEnabled)
        XCTAssertTrue(finishedUnsaved.disabledReason.isEmpty)

        let saved = RLMClearSessionAvailability.make(
            isCapturing: false, canDiscardUnsavedSession: false, hasPreviewContent: true)
        XCTAssertFalse(saved.isEnabled)
        XCTAssertTrue(saved.disabledReason.contains("已保存"))

        let nothing = RLMClearSessionAvailability.make(
            isCapturing: false, canDiscardUnsavedSession: false, hasPreviewContent: false)
        XCTAssertFalse(nothing.isEnabled)
        XCTAssertTrue(nothing.disabledReason.contains("没有可清空"))
    }

    func testClearSessionActionResetsPreviewThroughExistingDiscardPath() throws {
        let view = try source("LogCaptureWorkspaceView.swift")
        XCTAssertTrue(view.contains("clearAvailability.isEnabled"))
        XCTAssertTrue(view.contains("capture.canDiscardUnsavedSession"))
        XCTAssertTrue(view.contains("capture.discardUnsavedSession()"),
                      "一键清空必须走既有作废链路，不自建删除")
        XCTAssertTrue(view.contains("previewMode = .defaultMode"))
        XCTAssertTrue(view.contains("searchText = \"\""))
    }

    // MARK: - 4. 深度诊断门禁解耦（真行为）

    func testRequiresPrefatoryConfirmationIsOperationScopedSingleSource() async throws {
        let runner = FakeDeepRestoreHelper(attachedDevice: board("0011223344556677"))
        let (model, _) = makeModel(runner: runner)
        XCTAssertEqual(model.operation, .eraseRestore)
        XCTAssertTrue(model.requiresPrefatoryConfirmation)
        model.operation = .revive
        XCTAssertFalse(model.requiresPrefatoryConfirmation)

        // `eraseConfirmed` 属性名与默认值 false 保持不变；会话层按 operation 条件化；
        // performStart 使用的是冻结时的 operation（绝不被运行期可变属性翻转）。
        let session = try source("DeepRestoreSession.swift")
        XCTAssertTrue(session.contains("var eraseConfirmed = false"))
        XCTAssertTrue(session.contains("var requiresPrefatoryConfirmation: Bool"))
        XCTAssertTrue(session.contains("operation.requiresPrefatoryConfirmation"))
        XCTAssertTrue(session.contains("if requiresPrefatoryConfirmation {"))
        XCTAssertTrue(session.contains("!frozenOperation.requiresPrefatoryConfirmation || eraseConfirmed"))
        // 视图层绝不代填确认位。
        let sheet = try source("DeepRestoreSheet.swift")
        XCTAssertFalse(sheet.contains("model.eraseConfirmed = true"),
                       "视图层严禁程序化置位抹盘确认")
        XCTAssertTrue(sheet.contains("if model.requiresPrefatoryConfirmation {"))
        XCTAssertTrue(sheet.contains("deep-restore-erase-confirm"))
    }

    func testReviveWithoutPrefatoryConfirmationReachesFreezeDialogAndStart() async throws {
        let device = board("0011223344556677")
        let runner = FakeDeepRestoreHelper(attachedDevice: device)
        let (model, _) = makeModel(runner: runner)
        model.operation = .revive
        model.firmwareURL = try makeFirmware()
        model.refreshPreflight()

        XCTAssertFalse(model.eraseConfirmed, "保资料 Revive 不得要求前置勾选")
        XCTAssertTrue(model.canStart, "无勾选的 Revive 必须可开始：\(model.blockReason)")
        XCTAssertEqual(model.blockReason, "")

        // 主按钮：冻结令牌 → （确认弹窗）→ consume 二次确认 → start。
        XCTAssertTrue(model.freezeConfirmationToken(), "Revive 必须能武装确认弹窗")
        XCTAssertNotNil(model.frozenConfirmationToken)
        XCTAssertTrue(model.frozenTokenSummary?.contains("保资料 Revive") == true,
                      "确认弹窗必须展示保资料 Revive 语义")
        XCTAssertTrue(model.consumeFrozenConfirmationAndStart())
        await waitUntil { runner.runCount == 1 }
        XCTAssertEqual(runner.runCount, 1, "Revive 无前置勾选也必须真正启动")
        let request = try XCTUnwrap(runner.lastRequest)
        XCTAssertEqual(request.operation, .revive)
        XCTAssertTrue(request.arguments.contains("--confirm-revive"))
        XCTAssertFalse(request.arguments.contains("--confirm-erase-restore"))
        await waitForIdle(model)
    }

    func testEraseRestoreWithoutPrefatoryConfirmationStaysBlockedAndRejectsFreeze() async throws {
        let runner = FakeDeepRestoreHelper(attachedDevice: board("0011223344556677"))
        let (model, _) = makeModel(runner: runner)
        model.operation = .eraseRestore
        model.firmwareURL = try makeFirmware()
        model.refreshPreflight()

        XCTAssertTrue(model.requiresPrefatoryConfirmation)
        XCTAssertFalse(model.eraseConfirmed)
        XCTAssertFalse(model.canStart, "未勾选抹盘确认的 Restore 必须阻断")
        XCTAssertTrue(model.blockReason.contains("需要勾选抹盘确认"))
        // freeze 需要武装第二道确认 → canStart false 时拒绝。
        XCTAssertFalse(model.freezeConfirmationToken())
        XCTAssertNil(model.frozenConfirmationToken)
        XCTAssertFalse(model.consumeFrozenConfirmationAndStart())
        try? await Task.sleep(nanoseconds: 120_000_000)
        XCTAssertEqual(runner.runCount, 0, "未确认抹盘时绝不允许真正 Restore")
    }

    func testEraseRestoreWithPrefatoryConfirmationStillStarts() async throws {
        let runner = FakeDeepRestoreHelper(attachedDevice: board("0011223344556677"))
        let (model, _) = makeModel(runner: runner)
        model.operation = .eraseRestore
        model.firmwareURL = try makeFirmware()
        model.eraseConfirmed = true
        model.refreshPreflight()

        XCTAssertTrue(model.canStart, "勾选后抹盘 Restore 必须恢复可开始：\(model.blockReason)")
        XCTAssertTrue(model.freezeConfirmationToken())
        XCTAssertTrue(model.consumeFrozenConfirmationAndStart())
        await waitUntil { runner.runCount == 1 }
        XCTAssertEqual(runner.runCount, 1)
        let request = try XCTUnwrap(runner.lastRequest)
        XCTAssertEqual(request.operation, .eraseRestore)
        XCTAssertTrue(request.arguments.contains("--confirm-erase-restore"))
        XCTAssertFalse(request.arguments.contains("--confirm-revive"))
        await waitForIdle(model)
    }

    func testSwitchingOperationInvalidatesPreviousConfirmation() async throws {
        let runner = FakeDeepRestoreHelper(attachedDevice: board("0011223344556677"))
        let (model, _) = makeModel(runner: runner)
        model.operation = .eraseRestore
        model.firmwareURL = try makeFirmware()
        model.eraseConfirmed = true
        model.refreshPreflight()
        XCTAssertTrue(model.freezeConfirmationToken())
        XCTAssertNotNil(model.frozenConfirmationToken)
        XCTAssertTrue(model.secondConfirmationArmed)

        // 切换 operation：旧勾选与旧冻结令牌一律失效（保留既有 didSet 语义）。
        model.operation = .revive
        XCTAssertEqual(model.operation, .revive)
        XCTAssertFalse(model.eraseConfirmed)
        XCTAssertNil(model.frozenConfirmationToken)
        XCTAssertFalse(model.secondConfirmationArmed)
        XCTAssertFalse(model.consumeFrozenConfirmationAndStart())
        try? await Task.sleep(nanoseconds: 120_000_000)
        XCTAssertEqual(runner.runCount, 0)
    }

    // MARK: - 5. 有界内存日志环形缓冲

    func testMemoryLogBufferIsBoundedPerLineAndAttemptIsolated() {
        let attemptA = UUID()
        var buffer = DeepRestoreMemoryLogBuffer(attemptID: attemptA)
        for index in 0..<1_000 {
            buffer.append(rawLine: "line-\(index)", timestamp: Date())
        }
        XCTAssertEqual(
            buffer.snapshot.lines.count,
            DeepRestoreMemoryLogBuffer.maximumLines,
            "环形缓冲不得超过 400 行")
        XCTAssertEqual(buffer.snapshot.lines.count, 400)
        XCTAssertEqual(buffer.snapshot.lines.first?.rawOriginalLine, "line-600")
        XCTAssertEqual(buffer.snapshot.lines.last?.rawOriginalLine, "line-999")
        for line in buffer.snapshot.lines {
            XCTAssertLessThanOrEqual(
                line.rawOriginalLine.count,
                DeepRestoreMemoryLogBuffer.maximumCharactersPerLine)
            XCTAssertEqual(line.attemptID, attemptA)
        }

        // 单行上限 512 字符，超长行截断且保留行首。
        let long = String(repeating: "x", count: 900)
        buffer.append(rawLine: long, timestamp: Date())
        let bounded = buffer.snapshot.lines.last
        XCTAssertEqual(bounded?.rawOriginalLine.count, 512)
        XCTAssertTrue(bounded?.rawOriginalLine.hasSuffix("…") == true)

        // 按 attemptID 隔离复位：换代即清空，旧行绝不串到新会话。
        let attemptB = UUID()
        buffer.begin(attemptID: attemptB)
        XCTAssertTrue(buffer.snapshot.lines.isEmpty)
        XCTAssertEqual(buffer.snapshot.attemptID, attemptB)
        buffer.append(rawLine: "b-only", timestamp: Date())
        XCTAssertEqual(buffer.snapshot.lines.map(\.rawOriginalLine), ["b-only"])
        XCTAssertEqual(buffer.snapshot.lines.first?.attemptID, attemptB)
    }

    func testMemoryLogSplitLinesCarriesPartialTailAndBounds() {
        let first = DeepRestoreMemoryLogBuffer.splitLines(
            carry: "", chunk: Data("alpha\r\nbeta\ngamma".utf8))
        XCTAssertEqual(first.lines, ["alpha", "beta"], "CRLF 必须归一化并丢弃未完尾行")
        XCTAssertEqual(first.carry, "gamma")

        let second = DeepRestoreMemoryLogBuffer.splitLines(
            carry: first.carry, chunk: Data("delta\n".utf8))
        XCTAssertEqual(second.lines, ["gammadelta"], "跨块尾行必须续接")
        XCTAssertEqual(second.carry, "")

        // 单块超过上限只保留最后 400 行。
        let many = (0..<1_000).map { "row-\($0)" }.joined(separator: "\n") + "\n"
        let chunk = DeepRestoreMemoryLogBuffer.splitLines(
            carry: "", chunk: Data(many.utf8))
        XCTAssertEqual(chunk.lines.count, 400)
        XCTAssertEqual(chunk.lines.first, "row-600")
        XCTAssertEqual(chunk.lines.last, "row-999")
    }

    func testMemoryLogChineseBriefReusesTranslatorWithHonestFallback() {
        XCTAssertEqual(
            DeepRestoreMemoryLogBuffer.chineseBrief(
                for: "2026-12-07 10:00:00.000 requesting tss response",
                timestampText: "2026-12-07 10:00:00"),
            "正在请求 Apple TSS 签名",
            "必须复用既有中文时间线翻译器（单一真源）")
        let fallback = DeepRestoreMemoryLogBuffer.chineseBrief(
            for: "<Restore Device 0x1>: some unmapped vendor chatter",
            timestampText: "2026-12-07 10:00:00")
        XCTAssertTrue(fallback.hasPrefix("设备日志（未分类）："),
                      "未命中已知里程碑时必须如实标注，不伪造中文结论")
        XCTAssertTrue(fallback.contains("unmapped vendor chatter"))
    }

    func testNewSessionStartsWithEmptyMemoryLogSnapshot() async throws {
        let runner = FakeDeepRestoreHelper(attachedDevice: board("0011223344556677"))
        let (model, _) = makeModel(runner: runner)
        XCTAssertTrue(model.memoryLogSnapshot.isEmpty)
        XCTAssertNil(model.memoryLogSnapshot.attemptID)
        XCTAssertEqual(model.memoryLogSnapshot.lines, [])
    }

    // MARK: - 6. DeepRestoreSheet 双模式预览（零同步读盘）

    func testDeepRestoreSheetMemoryPreviewHasNoSyncDiskRead() throws {
        XCTAssertEqual(DeepRestoreLogPreviewMode.defaultMode, .chinese)
        XCTAssertEqual(
            DeepRestoreLogPreviewMode.allCases.map(\.title),
            ["中文简略", "原始原文"])
        let sheet = try source("DeepRestoreSheet.swift")
        XCTAssertTrue(sheet.contains("deep-restore-log-mode"))
        XCTAssertTrue(sheet.contains("deep-restore-memory-log"))
        XCTAssertTrue(sheet.contains("model.memoryLogSnapshot"))
        // 导出链路保持不变：既有证据导出入口仍在，未新增第二套导出写入口。
        XCTAssertTrue(sheet.contains("导出证据副本"))
        XCTAssertTrue(sheet.contains("打开证据目录"))
        // body 切片零同步读盘。
        let body = try slice(
            sheet, from: "var body: some View", to: "private var header")
        for forbidden in [
            "contentsOf", "FileHandle", "read(upToCount", "FileManager", "Data(",
        ] {
            XCTAssertFalse(body.contains(forbidden),
                           "深诊弹窗 body 不得同步读盘：\(forbidden)")
        }
        // 预览切换不得新增导出写入口（raw/derived/brief 三链路保持唯一）。
        XCTAssertFalse(sheet.contains("derivedLog"))
        // 视图结构体内不得出现任何同步读盘 API（环境类注释不在契约范围）。
        let viewStart = try XCTUnwrap(sheet.range(of: "struct DeepRestoreSheet: View"))
        let viewSection = String(sheet[viewStart.lowerBound...])
        for forbidden in ["Data(contentsOf:", "String(contentsOf:", "FileHandle"] {
            XCTAssertFalse(viewSection.contains(forbidden),
                           "深诊弹窗视图不得同步读盘：\(forbidden)")
        }
    }
}

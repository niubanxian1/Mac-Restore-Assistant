import AppKit
import XCTest
@testable import DeviceCapturePrototype

/// R11.31.11 Track A（先红后绿）：原生 AppKit 实时日志视图回归。
///
/// 真机证据：M6 macOS 27 主线程 82% CPU 采样卡在 SwiftUI
/// `ScrollView + LazyVStack + ForEach(Text.textSelection) + onScrollGeometryChange`
/// 的布局/命中测试风暴。本文件锁定以下契约：
/// 1. 生产源码的 `UI3LiveLogView` / `restoreLiveOutputSection` 不再逐行渲染
///    SwiftUI `Text`，也不再使用滚动几何反馈环或主异步 `scrollTo`；
/// 2. 中文模式按 fault / info / 普通三态着色，fault 附缩进原始英文行；
/// 3. 原始英文模式完整保留有界尾部，> 4,000 行有界截取；
/// 4. 同签名重复更新幂等（零重写），Coordinator 直接早退；
/// 5. 4,000 行高频灌入在毫秒预算内完成且保持增量追加；
/// 6. 自动滚底在「底部 → 上滚离开 → 手动回到底部」三态间切换正确。
@MainActor
final class R11_31_11NativeLiveLogTests: XCTestCase {

    // MARK: - 源码读取

    private var appRoot: URL {
        URL(fileURLWithPath: #filePath)
            .deletingLastPathComponent()
            .deletingLastPathComponent()
            .deletingLastPathComponent()
    }

    private func readSource(_ relative: String) throws -> String {
        try String(
            contentsOf: appRoot.appendingPathComponent(relative),
            encoding: .utf8)
    }

    private func slice(
        _ text: String,
        from start: String,
        to end: String
    ) throws -> String {
        let startRange = try XCTUnwrap(
            text.range(of: start), "缺少片段起点：\(start)")
        let endRange = try XCTUnwrap(
            text.range(of: end, range: startRange.upperBound..<text.endIndex),
            "缺少片段终点：\(end)")
        return String(text[startRange.upperBound..<endRange.lowerBound])
    }

    // MARK: - 夹具

    private func makeRecord(
        attemptID: UUID,
        sequence: UInt64,
        kind: RestoreLiveLogKind,
        chinese: String,
        raw: String? = nil,
        timestamp: String = "2026-01-01 00:00:00.000"
    ) -> RestoreLiveLogRecord {
        RestoreLiveLogRecord(
            id: UUID(),
            attemptID: attemptID,
            source: .cfgutil,
            sequence: sequence,
            timestampText: timestamp,
            kind: kind,
            chineseText: chinese,
            rawOriginalLine: raw)
    }

    private func makeRenderer(
        fontSize: CGFloat = 11.5
    ) -> RestoreLiveLogTextRenderer {
        RestoreLiveLogTextRenderer(style: .init(fontSize: fontSize))
    }

    private func foregroundColor(
        in renderer: RestoreLiveLogTextRenderer,
        containedIn needle: String,
        file: StaticString = #filePath,
        line: UInt = #line
    ) -> NSColor? {
        let text = renderer.textStorage.string as NSString
        let range = text.range(of: needle)
        guard range.location != NSNotFound else {
            XCTFail("找不到渲染文本：\(needle)", file: file, line: line)
            return nil
        }
        return renderer.textStorage.attribute(
            .foregroundColor, at: range.location, effectiveRange: nil) as? NSColor
    }

    // MARK: - 1. 源码守卫：两处 SwiftUI 日志 ForEach 与滚动反馈环必须消失

    func testUI3LiveLogViewNoLongerRendersSwiftUILineRows() throws {
        let view = try readSource(
            "Sources/DeviceCapturePrototype/FirmwareRestoreWorkspaceView.swift")
        let ui3 = try slice(
            view,
            from: "private struct UI3LiveLogView: View",
            to: "private struct FirmwareLibraryBatchPanel: View")

        XCTAssertTrue(
            ui3.contains("RestoreLiveLogTextView("),
            "UI3LiveLogView 必须整体嵌入原生 RestoreLiveLogTextView")
        for banned in [
            "LazyVStack",
            ".textSelection(.enabled)",
            "onScrollGeometryChange",
            "DispatchQueue.main.async",
            "proxy.scrollTo",
            "ScrollView {",
            "Text(record.",
            "Text(line",
        ] {
            XCTAssertFalse(
                ui3.contains(banned),
                "UI3LiveLogView 不得再包含逐行 SwiftUI 渲染/滚动反馈环：\(banned)")
        }
    }

    func testRestoreLiveOutputSectionNoLongerRendersSwiftUILineRows() throws {
        let view = try readSource(
            "Sources/DeviceCapturePrototype/FirmwareRestoreWorkspaceView.swift")
        let section = try slice(
            view,
            from: "private var restoreLiveOutputSection: some View",
            to: "private var preparationCancelInset")

        XCTAssertTrue(
            section.contains("RestoreLiveLogTextView("),
            "restoreLiveOutputSection 必须同步替换为原生 RestoreLiveLogTextView")
        for banned in [
            "LazyVStack",
            ".textSelection(.enabled)",
            "onScrollGeometryChange",
            "ScrollViewReader",
            "DispatchQueue.main.async",
            "ForEach(",
            "ScrollView {",
        ] {
            XCTAssertFalse(
                section.contains(banned),
                "restoreLiveOutputSection 不得再包含逐行 SwiftUI 渲染：\(banned)")
        }
    }

    func testUI3LiveLogWrapperKeepsHeaderPickerCountIdentifiersAndCopy() throws {
        let view = try readSource(
            "Sources/DeviceCapturePrototype/FirmwareRestoreWorkspaceView.swift")
        let ui3 = try slice(
            view,
            from: "private struct UI3LiveLogView: View",
            to: "private struct FirmwareLibraryBatchPanel: View")

        for token in [
            "实时日志预览",
            "非完整原始日志",
            "ui3-log-mode-picker",
            "ui3-log-header",
            "ui3-log-copy-preview",
            "ui3-log-return-bottom",
            "restore-live-output",
            "复制原始预览",
            "task.cfgutilOutputTail",
            "task.cfgutilOutputSequence",
        ] {
            XCTAssertTrue(ui3.contains(token), "UI3 日志壳缺少既有契约：\(token)")
        }
        XCTAssertTrue(
            ui3.contains("mode == .chinese")
                && ui3.contains("chineseRecords.count"),
            "必须保留中英文模式与行数计数")
    }

    func testNativeViewSourceUsesAppKitPrimitivesAndBansFeedbackLoop() throws {
        let source = try readSource(
            "Sources/DeviceCapturePrototype/RestoreLiveLogTextView.swift")
        for token in [
            "NSViewRepresentable",
            "NSScrollView",
            "NSTextView",
            "NSTextStorage",
            "isEditable = false",
            "isSelectable = true",
            "postsBoundsChangedNotifications = true",
            "NSView.boundsDidChangeNotification",
            ".textBackgroundColor",
            ".labelColor",
            ".secondaryLabelColor",
            ".controlAccentColor",
            "maximumLineCount = 4_000",
            "回到底部",
        ] {
            XCTAssertTrue(source.contains(token), "原生日志视图缺少契约：\(token)")
        }
        XCTAssertFalse(
            source.contains("onScrollGeometryChange"),
            "原生视图禁止 SwiftUI 滚动几何反馈环")
        XCTAssertFalse(
            source.contains("proxy.scrollTo"),
            "原生视图禁止 ScrollViewProxy 自动滚底")
        XCTAssertFalse(
            source.contains("DispatchQueue.main.async"),
            "原生视图禁止主队列异步滚动风暴")
        XCTAssertFalse(
            source.contains("LazyVStack"),
            "原生视图不得回退到 SwiftUI 逐行渲染")
    }

    // MARK: - 2. 中文三态属性色 + fault 缩进原始行

    func testChineseModeMapsFaultInfoNormalColorsAndIndentsRawFaultLine() {
        let attemptID = UUID()
        let records = [
            makeRecord(
                attemptID: attemptID, sequence: 1, kind: .milestone,
                chinese: "开始恢复"),
            makeRecord(
                attemptID: attemptID, sequence: 2, kind: .info,
                chinese: "恢复模式常规探测"),
            makeRecord(
                attemptID: attemptID, sequence: 3, kind: .fault,
                chinese: "故障：设备异常",
                raw: "AMRestoreErrorDomain code 2"),
            makeRecord(
                attemptID: attemptID, sequence: 4, kind: .progress,
                chinese: "正在写入 42%"),
        ]
        let renderer = makeRenderer()
        XCTAssertTrue(
            renderer.render(.chinese(records: records)),
            "首帧必须写入 NSTextStorage")

        let text = renderer.textStorage.string
        XCTAssertTrue(text.contains("2026-01-01 00:00:00.000  开始恢复"))
        XCTAssertTrue(text.contains("2026-01-01 00:00:00.000  故障：设备异常"))
        XCTAssertTrue(
            text.contains("\n    AMRestoreErrorDomain code 2"),
            "fault 记录必须附 4 空格缩进的原始英文行")

        let normalColor = foregroundColor(in: renderer, containedIn: "开始恢复")
        let infoColor = foregroundColor(in: renderer, containedIn: "恢复模式常规探测")
        let faultColor = foregroundColor(in: renderer, containedIn: "故障：设备异常")
        XCTAssertEqual(normalColor, NSColor.labelColor)
        XCTAssertEqual(infoColor, NSColor.secondaryLabelColor)
        XCTAssertEqual(faultColor, NSColor.controlAccentColor)
        XCTAssertNotEqual(faultColor, normalColor)
        XCTAssertNotEqual(infoColor, normalColor)
        XCTAssertNotEqual(faultColor, infoColor)
    }

    // MARK: - 3. 原始英文模式：有界尾部、4000 行截取

    func testRawModePreservesBoundedTailAndClampsOverflow() {
        let renderer = makeRenderer()
        let lines = (0..<240).map { "cfgutil line \($0)" }
        XCTAssertTrue(
            renderer.render(.raw(lines: lines, sequence: 240)),
            "首帧必须写入")
        XCTAssertEqual(
            renderer.textStorage.string,
            lines.joined(separator: "\n"),
            "原始英文模式必须逐字节保留有界尾部")

        let overflow = (0..<4_200).map { "raw-\($0)" }
        XCTAssertTrue(
            renderer.render(.raw(lines: overflow, sequence: 4_200)),
            "溢出批次必须触发有界重建")
        let rendered = renderer.textStorage.string
            .components(separatedBy: "\n")
        XCTAssertEqual(
            rendered.count,
            RestoreLiveLogNativeContent.maximumLineCount,
            "超过 4,000 行必须截取到有界预算")
        XCTAssertEqual(rendered.first, "raw-200")
        XCTAssertEqual(rendered.last, "raw-4199")
        XCTAssertFalse(rendered.contains("raw-0"))
    }

    func testEmptyContentRendersPlaceholderThenRealLinesReplaceIt() {
        let renderer = makeRenderer()
        renderer.render(
            .raw(lines: [], sequence: 0, placeholder: "等待 cfgutil 输出…"))
        XCTAssertEqual(renderer.textStorage.string, "等待 cfgutil 输出…")
        renderer.render(.raw(lines: ["ready"], sequence: 1))
        XCTAssertEqual(renderer.textStorage.string, "ready")
    }

    // MARK: - 4. 幂等与 Coordinator 早退

    func testSameSignatureUpdateIsIdempotentWithoutRewrite() {
        let attemptID = UUID()
        let records = [
            makeRecord(
                attemptID: attemptID, sequence: 1, kind: .milestone,
                chinese: "开始恢复"),
            makeRecord(
                attemptID: attemptID, sequence: 2, kind: .progress,
                chinese: "正在写入 20%"),
        ]
        let renderer = makeRenderer()
        let snapshot = RestoreLiveLogSnapshot.chinese(records: records)
        XCTAssertTrue(renderer.render(snapshot))
        let length = renderer.textStorage.length
        let string = renderer.textStorage.string
        let writes = renderer.writePassCount

        XCTAssertFalse(
            renderer.render(snapshot),
            "同签名重复更新必须早退且零重写")
        XCTAssertEqual(renderer.writePassCount, writes)
        XCTAssertEqual(renderer.earlyOutCount, 1)
        XCTAssertEqual(renderer.textStorage.length, length)
        XCTAssertEqual(renderer.textStorage.string, string)
    }

    func testCoordinatorSkipsUpdateNSViewWhenSignatureUnchanged() {
        let attemptID = UUID()
        let records = [
            makeRecord(
                attemptID: attemptID, sequence: 1, kind: .milestone,
                chinese: "开始恢复"),
        ]
        let snapshot = RestoreLiveLogSnapshot.chinese(records: records)
        let coordinator = RestoreLiveLogTextView(snapshot: snapshot)
            .makeCoordinator()
        let view = RestoreLiveLogNativeView(style: .init())

        coordinator.apply(snapshot: snapshot, to: view)
        let writes = view.renderer.writePassCount
        XCTAssertGreaterThan(writes, 0)

        coordinator.apply(snapshot: snapshot, to: view)
        coordinator.apply(snapshot: snapshot, to: view)
        XCTAssertEqual(coordinator.skippedUpdateCount, 2)
        XCTAssertEqual(
            view.renderer.writePassCount, writes,
            "签名未变化的 updateNSView 不得再触碰 NSTextStorage")
    }

    func testModeSwitchWithSameSequenceForcesRerender() {
        let renderer = makeRenderer()
        let raw = RestoreLiveLogSnapshot.raw(lines: ["raw line"], sequence: 1)
        renderer.render(raw)
        let chinese = RestoreLiveLogSnapshot.chinese(records: [])
        XCTAssertTrue(
            renderer.render(chinese),
            "模式切换即使序号/数量相同也必须重建")
        XCTAssertTrue(renderer.textStorage.string.isEmpty)
    }

    // MARK: - 5. 4,000 行高频灌入：毫秒预算 + 增量追加

    func testFourThousandLineBurstCompletesWithinBudgetUsingIncrementalAppend() {
        let renderer = makeRenderer()
        var lines: [String] = []
        let clock = ContinuousClock()
        let elapsed = clock.measure {
            for batch in 0..<40 {
                lines.append(contentsOf: (0..<100).map {
                    "burst line \(batch * 100 + $0) payload"
                })
                renderer.render(
                    .raw(lines: lines, sequence: UInt64(lines.count)))
            }
        }

        XCTAssertEqual(renderer.renderedLineCount, 4_000)
        XCTAssertEqual(
            renderer.textStorage.string.components(separatedBy: "\n").count,
            4_000)
        XCTAssertEqual(
            renderer.fullRebuildCount, 1,
            "只有首帧可全量重建，后续必须增量追加")
        XCTAssertGreaterThanOrEqual(renderer.appendPassCount, 39)
        XCTAssertLessThan(
            elapsed, .milliseconds(2_500),
            "4,000 行高频灌入必须在合理毫秒预算内完成（实测 \(elapsed)）")
    }

    // MARK: - 6. 自动滚底三态

    func testBottomFollowPolicyThreeStateTransitions() {
        var policy = RestoreLiveLogBottomFollowPolicy()
        XCTAssertEqual(RestoreLiveLogBottomFollowPolicy.tolerance, 36)
        XCTAssertTrue(policy.isFollowingBottom)
        XCTAssertTrue(policy.shouldAutoScrollOnContentChange())

        policy.update(distanceToBottom: 4)
        XCTAssertTrue(policy.isFollowingBottom, "底部 36pt 容差内保持跟随")

        policy.update(distanceToBottom: 240)
        XCTAssertFalse(policy.isFollowingBottom, "上滚离开底部必须暂停自动滚底")
        XCTAssertFalse(policy.shouldAutoScrollOnContentChange())

        policy.update(distanceToBottom: 35)
        XCTAssertTrue(policy.isFollowingBottom, "回到 36pt 容差内必须恢复跟随")

        policy.update(distanceToBottom: 200)
        XCTAssertFalse(policy.isFollowingBottom)
        policy.requestReturnToBottom()
        XCTAssertTrue(policy.isFollowingBottom, "点击回到底部必须恢复跟随")
    }

    func testNativeViewThreeStateFollowAndReturnButton() {
        let view = RestoreLiveLogNativeView(
            style: .init(),
            returnBottomAccessibilityIdentifier: "ui3-log-return-bottom")
        view.frame = NSRect(x: 0, y: 0, width: 420, height: 300)
        view.scrollView.frame = NSRect(x: 0, y: 0, width: 420, height: 300)
        view.scrollView.contentView.setBoundsSize(
            NSSize(width: 420, height: 300))

        let lines = (0..<120).map { "native line \($0)" }
        view.update(snapshot: .raw(lines: lines, sequence: 120))
        XCTAssertTrue(view.isFollowingBottom)
        XCTAssertFalse(view.isReturnBottomVisible)
        XCTAssertLessThanOrEqual(
            view.distanceToBottom,
            RestoreLiveLogBottomFollowPolicy.tolerance,
            "初始内容必须自动滚到底部")
        XCTAssertGreaterThan(
            view.textView.frame.height,
            view.scrollView.contentView.bounds.height,
            "文档高度必须大于可视区域，才可验证上滚离开")

        // 用户主动上滚离开底部。
        view.scrollView.contentView.setBoundsOrigin(.zero)
        view.clipViewBoundsDidChange()
        XCTAssertFalse(view.isFollowingBottom)
        XCTAssertTrue(view.isReturnBottomVisible)
        XCTAssertGreaterThan(
            view.distanceToBottom,
            RestoreLiveLogBottomFollowPolicy.tolerance)

        let autoScrolls = view.autoScrollRequestCount
        view.update(
            snapshot: .raw(lines: lines + ["native line 120"], sequence: 121))
        XCTAssertFalse(view.isFollowingBottom)
        XCTAssertEqual(
            view.autoScrollRequestCount, autoScrolls,
            "离开底部后内容更新不得抢滚动")

        view.performReturnToBottom()
        XCTAssertTrue(view.isFollowingBottom)
        XCTAssertGreaterThan(view.autoScrollRequestCount, autoScrolls)
        XCTAssertFalse(view.isReturnBottomVisible)
        XCTAssertLessThanOrEqual(
            view.distanceToBottom,
            RestoreLiveLogBottomFollowPolicy.tolerance,
            "点击回到底部后必须贴底")
    }

    // MARK: - 7. 原生只读、可选、等宽与自适应主题

    func testNativeTextViewIsReadOnlySelectableMonospacedAndAdaptive() {
        let view = RestoreLiveLogNativeView(
            style: .init(fontSize: 11.5),
            returnBottomAccessibilityIdentifier: "ui3-log-return-bottom")
        XCTAssertFalse(view.textView.isEditable)
        XCTAssertTrue(view.textView.isSelectable)
        XCTAssertEqual(view.textView.font?.pointSize, 11.5)
        XCTAssertTrue(view.scrollView.contentView.postsBoundsChangedNotifications)
        XCTAssertEqual(view.scrollView.backgroundColor, NSColor.textBackgroundColor)
        XCTAssertEqual(view.returnBottomButton.accessibilityIdentifier(),
                       "ui3-log-return-bottom")
        XCTAssertEqual(view.renderer.style.fontSize, 11.5)
    }

    /// 回归守卫：渲染器必须写入 `NSTextView` 自己的 textStorage，
    /// 否则原生视图永远显示空白（先红后绿期间真实踩过的缺陷）。
    func testRendererWritesIntoTextViewTextStorage() {
        let view = RestoreLiveLogNativeView(style: .init(fontSize: 11.5))
        view.update(snapshot: .raw(lines: ["wired line"], sequence: 1))
        XCTAssertTrue(view.renderer.textStorage === view.textView.textStorage)
        XCTAssertEqual(view.textView.string, "wired line")
    }
}

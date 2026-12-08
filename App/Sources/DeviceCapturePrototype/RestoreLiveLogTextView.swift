import AppKit
import SwiftUI

// MARK: - 内容模型

/// R11.31.11 Track A：原生日志视图的两种内容模式。
enum RestoreLiveLogDisplayMode: String, CaseIterable, Sendable {
    case chinese
    case raw
}

/// 单条原生渲染行（纯数据投影，不依赖 SwiftUI 视图树）。
struct RestoreLiveLogNativeLine: Equatable, Sendable {
    enum Tone: Equatable, Sendable {
        case normal
        case info
        case fault
        /// `.fault` 记录附带的原始英文行（缩进 + 弱化色）。
        case faultDetail
        case placeholder
    }

    let text: String
    let tone: Tone

    init(_ text: String, tone: Tone = .normal) {
        self.text = text
        self.tone = tone
    }
}

/// 内容签名：SwiftUI 每帧只计算它。签名未变化时 `Coordinator` 直接早退，
/// 不触碰 `NSTextStorage`，从而彻底切断「更新 → 布局 → 滚动 → 再更新」反馈环。
struct RestoreLiveLogContentSignature: Equatable, Sendable {
    let mode: RestoreLiveLogDisplayMode
    let sequence: UInt64
    let count: Int
    let headToken: String
    let tailToken: String
}

/// 一次原生渲染的内容快照。
struct RestoreLiveLogSnapshot: Equatable, Sendable {
    var mode: RestoreLiveLogDisplayMode
    var sequence: UInt64
    var records: [RestoreLiveLogRecord]
    var rawLines: [String]
    var placeholder: String?

    init(
        mode: RestoreLiveLogDisplayMode,
        sequence: UInt64 = 0,
        records: [RestoreLiveLogRecord] = [],
        rawLines: [String] = [],
        placeholder: String? = nil
    ) {
        self.mode = mode
        self.sequence = sequence
        self.records = records
        self.rawLines = rawLines
        self.placeholder = placeholder
    }

    static func chinese(
        records: [RestoreLiveLogRecord],
        placeholder: String? = nil
    ) -> RestoreLiveLogSnapshot {
        RestoreLiveLogSnapshot(
            mode: .chinese,
            sequence: records.last?.sequence ?? 0,
            records: records,
            placeholder: placeholder)
    }

    static func raw(
        lines: [String],
        sequence: UInt64,
        placeholder: String? = nil
    ) -> RestoreLiveLogSnapshot {
        RestoreLiveLogSnapshot(
            mode: .raw,
            sequence: sequence,
            rawLines: lines,
            placeholder: placeholder)
    }

    var itemCount: Int {
        switch mode {
        case .chinese: return records.count
        case .raw: return rawLines.count
        }
    }

    /// 签名只做 O(1) 首/末行投影，绝不枚举全量内容。
    var signature: RestoreLiveLogContentSignature {
        let emptyToken = placeholder ?? ""
        switch mode {
        case .chinese:
            let head = records.first.map {
                "\($0.sequence)|\($0.kind.rawValue)|\($0.chineseText)"
            } ?? emptyToken
            let tail = records.last.map {
                "\($0.sequence)|\($0.kind.rawValue)|\($0.chineseText)|\($0.rawOriginalLine ?? "")"
            } ?? emptyToken
            return RestoreLiveLogContentSignature(
                mode: mode,
                sequence: records.last?.sequence ?? sequence,
                count: records.count,
                headToken: head,
                tailToken: tail)
        case .raw:
            return RestoreLiveLogContentSignature(
                mode: mode,
                sequence: sequence,
                count: rawLines.count,
                headToken: rawLines.first ?? emptyToken,
                tailToken: rawLines.last ?? emptyToken)
        }
    }
}

/// 快照 → 原生行投影。4,000 行是单次渲染的硬上界（有界截取，绝不无限增长）。
enum RestoreLiveLogNativeContent {
    static let maximumLineCount = 4_000

    static func lines(
        for snapshot: RestoreLiveLogSnapshot
    ) -> [RestoreLiveLogNativeLine] {
        var lines: [RestoreLiveLogNativeLine]
        switch snapshot.mode {
        case .chinese:
            lines = snapshot.records.flatMap { record -> [RestoreLiveLogNativeLine] in
                let text = record.timestampText + "  " + record.chineseText
                let tone: RestoreLiveLogNativeLine.Tone
                switch record.kind {
                case .fault: tone = .fault
                case .info: tone = .info
                case .milestone, .progress: tone = .normal
                }
                var block = [RestoreLiveLogNativeLine(text, tone: tone)]
                if record.kind == .fault,
                   let raw = record.rawOriginalLine,
                   !raw.isEmpty {
                    block.append(RestoreLiveLogNativeLine(
                        "    " + raw, tone: .faultDetail))
                }
                return block
            }
        case .raw:
            lines = snapshot.rawLines.map { RestoreLiveLogNativeLine($0) }
        }
        if lines.count > maximumLineCount {
            lines = Array(lines.suffix(maximumLineCount))
        }
        if lines.isEmpty,
           let placeholder = snapshot.placeholder,
           !placeholder.isEmpty {
            return [RestoreLiveLogNativeLine(placeholder, tone: .placeholder)]
        }
        return lines
    }

    /// 增量投影：只投影 `startIndex` 之后的新记录/新原始行。
    static func lines(
        for snapshot: RestoreLiveLogSnapshot,
        startingAt startIndex: Int
    ) -> [RestoreLiveLogNativeLine] {
        switch snapshot.mode {
        case .chinese:
            let records = snapshot.records
            guard startIndex < records.count else { return [] }
            return lines(for: RestoreLiveLogSnapshot(
                mode: .chinese,
                records: Array(records[startIndex...]))).filter {
                    $0.tone != .placeholder
                }
        case .raw:
            guard startIndex < snapshot.rawLines.count else { return [] }
            return snapshot.rawLines[startIndex...].map {
                RestoreLiveLogNativeLine($0)
            }
        }
    }
}

// MARK: - 底部跟随状态

/// 自动滚底开关。36pt 容差：只有用户主动上滚离开底部时才暂停自动滚底；
/// 滚回底部或点击「回到底部」立即恢复。纯状态机，可无窗口单测。
struct RestoreLiveLogBottomFollowPolicy: Equatable {
    static let tolerance: CGFloat = 36

    private(set) var isFollowingBottom = true

    mutating func update(distanceToBottom: CGFloat) {
        isFollowingBottom = distanceToBottom <= Self.tolerance
    }

    mutating func requestReturnToBottom() {
        isFollowingBottom = true
    }

    func shouldAutoScrollOnContentChange() -> Bool {
        isFollowingBottom
    }
}

// MARK: - 原生 NSTextStorage 渲染器

/// 负责 `NSTextStorage` 的单次拼装与增量追加：
/// - 首帧 / 模式切换 / 尾部滚动 → 一次 `setAttributedString` 全量重建；
/// - 追加型更新 → 只 `append` 新增行，绝不重建已有内容；
/// - 同签名重复更新 → 直接早退（零写入）。
@MainActor
final class RestoreLiveLogTextRenderer {
    struct Style: Equatable {
        var fontSize: CGFloat = 11.5
        /// 原始英文模式的行色（`.normal` = labelColor，`.info` = secondaryLabelColor）。
        var rawLineTone: RestoreLiveLogNativeLine.Tone = .normal

        init(
            fontSize: CGFloat = 11.5,
            rawLineTone: RestoreLiveLogNativeLine.Tone = .normal
        ) {
            self.fontSize = fontSize
            self.rawLineTone = rawLineTone
        }
    }

    let textStorage: NSTextStorage
    let style: Style

    private(set) var lastSignature: RestoreLiveLogContentSignature?
    private(set) var renderedLineCount = 0
    private(set) var writePassCount = 0
    private(set) var earlyOutCount = 0
    private(set) var fullRebuildCount = 0
    private(set) var appendPassCount = 0
    private(set) var lastRenderWasFullRebuild = true
    private var renderedItemCount = 0

    private let font: NSFont
    private let paragraphStyle: NSParagraphStyle

    init(
        style: Style = Style(),
        textStorage: NSTextStorage = NSTextStorage()
    ) {
        self.style = style
        self.textStorage = textStorage
        self.font = NSFont.monospacedSystemFont(
            ofSize: style.fontSize, weight: .regular)
        let paragraph = NSMutableParagraphStyle()
        paragraph.lineSpacing = 1
        self.paragraphStyle = paragraph
    }

    /// 渲染一帧；返回是否真正改写了 `NSTextStorage`。
    @discardableResult
    func render(_ snapshot: RestoreLiveLogSnapshot) -> Bool {
        let signature = snapshot.signature
        if signature == lastSignature {
            earlyOutCount += 1
            return false
        }

        let canAppend = lastSignature != nil
            && signature.mode == lastSignature?.mode
            && signature.headToken == lastSignature?.headToken
            && snapshot.itemCount > renderedItemCount
        if canAppend {
            let newLines = RestoreLiveLogNativeContent.lines(
                for: snapshot, startingAt: renderedItemCount)
            if renderedLineCount + newLines.count <= RestoreLiveLogNativeContent.maximumLineCount {
                appendLines(newLines[...])
                renderedLineCount += newLines.count
                renderedItemCount = snapshot.itemCount
                lastRenderWasFullRebuild = false
                appendPassCount += 1
            } else {
                // 故障洪峰：故障记录还会附原始英文行（1 条记录 → 2 行），
                // 追加会越过硬上界，退化为一次全量重建；只投影一次，避免
                // 重复 flatMap 4,000+ 记录造成的白屏卡顿。
                let rebuiltLines = RestoreLiveLogNativeContent.lines(
                    for: snapshot)
                rebuild(lines: rebuiltLines)
                renderedLineCount = rebuiltLines.count
                renderedItemCount = snapshot.itemCount
                lastRenderWasFullRebuild = true
                fullRebuildCount += 1
            }
        } else {
            let lines = RestoreLiveLogNativeContent.lines(for: snapshot)
            rebuild(lines: lines)
            renderedLineCount = lines.count
            renderedItemCount = snapshot.itemCount
            lastRenderWasFullRebuild = true
            fullRebuildCount += 1
        }
        lastSignature = signature
        writePassCount += 1
        return true
    }

    static func color(for tone: RestoreLiveLogNativeLine.Tone) -> NSColor {
        switch tone {
        case .fault: return NSColor.controlAccentColor
        case .info: return NSColor.secondaryLabelColor
        case .placeholder: return NSColor.secondaryLabelColor
        case .faultDetail: return NSColor.labelColor.withAlphaComponent(0.70)
        case .normal: return NSColor.labelColor
        }
    }

    // MARK: - 写入原语

    private func attributes(
        for tone: RestoreLiveLogNativeLine.Tone
    ) -> [NSAttributedString.Key: Any] {
        [
            .font: font,
            .foregroundColor: Self.color(for: tone),
            .paragraphStyle: paragraphStyle,
        ]
    }

    private func attributedString(
        for lines: [RestoreLiveLogNativeLine]
    ) -> NSAttributedString {
        guard let first = lines.first else { return NSAttributedString() }
        // 原始英文模式全量同色：单次拼装整串，避免逐行生成大量属性 run。
        if lines.allSatisfy({ $0.tone == first.tone }) {
            return NSAttributedString(
                string: lines.map(\.text).joined(separator: "\n"),
                attributes: attributes(for: first.tone))
        }
        let result = NSMutableAttributedString()
        for (index, line) in lines.enumerated() {
            if index > 0 {
                result.append(NSAttributedString(
                    string: "\n", attributes: attributes(for: line.tone)))
            }
            result.append(NSAttributedString(
                string: line.text, attributes: attributes(for: line.tone)))
        }
        return result
    }

    private func rebuild(lines: [RestoreLiveLogNativeLine]) {
        textStorage.beginEditing()
        textStorage.setAttributedString(attributedString(for: lines))
        textStorage.endEditing()
    }

    private func appendLines(
        _ newLines: ArraySlice<RestoreLiveLogNativeLine>
    ) {
        guard !newLines.isEmpty else { return }
        textStorage.beginEditing()
        var prefix = textStorage.length > 0 ? "\n" : ""
        for line in newLines {
            textStorage.append(NSAttributedString(
                string: prefix + line.text,
                attributes: attributes(for: line.tone)))
            prefix = "\n"
        }
        textStorage.endEditing()
    }
}

// MARK: - 原生 AppKit 日志视图

/// `NSScrollView + NSTextView` 只读日志：
/// - 原生框选、Cmd+C、滚轮、深浅色自适应（全部使用系统动态色）；
/// - `clipView` 的 `boundsDidChangeNotification` 驱动自动滚底开关；
/// - 绝不创建逐行 SwiftUI `Text`，也不使用 SwiftUI 滚动几何反馈环。
@MainActor
final class RestoreLiveLogNativeView: NSView {
    let scrollView: NSScrollView
    let textView: NSTextView
    /// 直接写入 `NSTextView` 自身的 `NSTextStorage`，保证渲染器输出就是屏幕内容。
    private(set) var renderer: RestoreLiveLogTextRenderer!
    let returnBottomButton: NSButton

    private(set) var followPolicy = RestoreLiveLogBottomFollowPolicy()
    private(set) var autoScrollRequestCount = 0
    private var isLayingOut = false

    var isFollowingBottom: Bool { followPolicy.isFollowingBottom }

    var isReturnBottomVisible: Bool { !returnBottomButton.isHidden }

    var distanceToBottom: CGFloat {
        let contentHeight = textView.frame.height
        let visibleBottom = scrollView.contentView.bounds.maxY
        return max(0, contentHeight - visibleBottom)
    }

    init(
        style: RestoreLiveLogTextRenderer.Style = RestoreLiveLogTextRenderer.Style(),
        returnBottomAccessibilityIdentifier: String? = nil
    ) {
        self.scrollView = NSScrollView(frame: .zero)
        self.textView = NSTextView(frame: .zero)
        self.returnBottomButton = NSButton(
            title: L10n.t("回到底部"), target: nil, action: nil)
        super.init(frame: .zero)
        let textStorage = textView.textStorage ?? NSTextStorage()
        self.renderer = RestoreLiveLogTextRenderer(
            style: style, textStorage: textStorage)
        configure(
            returnBottomAccessibilityIdentifier: returnBottomAccessibilityIdentifier)
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) {
        fatalError("RestoreLiveLogNativeView 只支持代码创建")
    }

    deinit {
        NotificationCenter.default.removeObserver(self)
    }

    // MARK: - 内容更新

    /// 由 `RestoreLiveLogTextView.Coordinator` 在签名变化时调用。
    func update(snapshot: RestoreLiveLogSnapshot) {
        let didWrite = renderer.render(snapshot)
        guard didWrite else { return }
        refreshDocumentLayout(extraPass: renderer.lastRenderWasFullRebuild)
        updateReturnBottomVisibility()
        if followPolicy.shouldAutoScrollOnContentChange() {
            autoScrollRequestCount += 1
            scrollToBottom(needsLayout: false)
        }
    }

    // MARK: - 滚动

    func scrollToBottom(needsLayout: Bool = true) {
        if needsLayout {
            refreshDocumentLayout()
        }
        let contentHeight = textView.frame.height
        let visibleHeight = scrollView.contentView.bounds.height
        let targetY = max(0, contentHeight - visibleHeight)
        scrollView.contentView.setBoundsOrigin(NSPoint(x: 0, y: targetY))
        scrollView.reflectScrolledClipView(scrollView.contentView)
        followPolicy.update(distanceToBottom: distanceToBottom)
    }

    /// 同步计算 NSTextView 文档高度后再滚动，避免「先滚旧高度、再长高」
    /// 造成的滚底竞态；宽度未布局时延后到 `layout()`。
    private func refreshDocumentLayout(extraPass: Bool = false) {
        let clipWidth = scrollView.contentView.bounds.width
        let width = max(clipWidth > 0 ? clipWidth : bounds.width, 1)
        guard width >= 40 else { return }
        if abs(textView.frame.width - width) > 0.5 {
            textView.frame.size.width = width
        }
        guard let layoutManager = textView.layoutManager,
              let container = textView.textContainer else { return }
        container.containerSize = NSSize(
            width: width, height: CGFloat.greatestFiniteMagnitude)
        // `textStorage` 被整体替换后的首个 ensureLayout 可能仍返回旧 usedRect；
        // 连续两次 ensureLayout 才能拿到最新布局高度（AppKit 布局惰性刷新）。
        layoutManager.ensureLayout(for: container)
        if extraPass {
            layoutManager.ensureLayout(for: container)
        }
        let used = layoutManager.usedRect(for: container)
        let minimumHeight = scrollView.contentView.bounds.height
        let targetHeight: CGFloat
        if used.height > 0 {
            targetHeight = max(
                ceil(used.height) + textView.textContainerInset.height * 2,
                minimumHeight)
        } else {
            targetHeight = max(textView.frame.height, minimumHeight)
        }
        if abs(textView.frame.height - targetHeight) > 0.5 {
            textView.frame = NSRect(
                x: 0, y: 0, width: width, height: targetHeight)
        }
    }

    /// `clipView` bounds 通知入口（也供无窗口单测直接驱动三态切换）。
    func clipViewBoundsDidChange() {
        followPolicy.update(distanceToBottom: distanceToBottom)
        updateReturnBottomVisibility()
    }

    func performReturnToBottom() {
        followPolicy.requestReturnToBottom()
        autoScrollRequestCount += 1
        scrollToBottom()
        updateReturnBottomVisibility()
    }

    @objc
    private func clipViewBoundsDidChangeNotification(_ notification: Notification) {
        clipViewBoundsDidChange()
    }

    @objc
    private func returnBottomButtonClicked(_ sender: Any?) {
        performReturnToBottom()
    }

    // MARK: - 布局

    override func layout() {
        guard !isLayingOut else { return }
        isLayingOut = true
        defer { isLayingOut = false }
        super.layout()

        scrollView.frame = bounds
        refreshDocumentLayout()
        returnBottomButton.sizeToFit()
        let buttonSize = returnBottomButton.frame.size
        returnBottomButton.frame = NSRect(
            x: max(8, bounds.width - buttonSize.width - 10),
            y: 10,
            width: buttonSize.width,
            height: buttonSize.height)

        if followPolicy.isFollowingBottom, renderer.renderedLineCount > 0 {
            scrollToBottom()
        }
    }

    override func viewDidMoveToWindow() {
        super.viewDidMoveToWindow()
        guard window != nil,
              followPolicy.isFollowingBottom,
              renderer.renderedLineCount > 0 else { return }
        scrollToBottom()
    }

    // MARK: - 私有配置

    private func updateReturnBottomVisibility() {
        let shouldShow = !followPolicy.isFollowingBottom
            && renderer.renderedLineCount > 0
        returnBottomButton.isHidden = !shouldShow
    }

    private func configure(returnBottomAccessibilityIdentifier: String?) {
        scrollView.hasVerticalScroller = true
        scrollView.hasHorizontalScroller = false
        scrollView.autohidesScrollers = true
        scrollView.drawsBackground = true
        scrollView.backgroundColor = NSColor.textBackgroundColor
        scrollView.borderType = .noBorder
        scrollView.autoresizingMask = [.width, .height]
        scrollView.frame = bounds

        textView.minSize = NSSize(width: 0, height: 0)
        textView.maxSize = NSSize(
            width: CGFloat.greatestFiniteMagnitude,
            height: CGFloat.greatestFiniteMagnitude)
        textView.isVerticallyResizable = true
        textView.isHorizontallyResizable = false
        textView.autoresizingMask = [.width]
        textView.isEditable = false
        textView.isSelectable = true
        textView.isRichText = false
        textView.drawsBackground = false
        textView.textContainerInset = NSSize(width: 8, height: 8)
        textView.textContainer?.lineFragmentPadding = 0
        textView.textContainer?.widthTracksTextView = true
        textView.textContainer?.containerSize = NSSize(
            width: 0, height: CGFloat.greatestFiniteMagnitude)
        textView.font = NSFont.monospacedSystemFont(
            ofSize: renderer.style.fontSize, weight: .regular)
        textView.isAutomaticQuoteSubstitutionEnabled = false
        textView.isAutomaticDashSubstitutionEnabled = false
        textView.isAutomaticTextReplacementEnabled = false
        textView.isAutomaticSpellingCorrectionEnabled = false
        textView.isContinuousSpellCheckingEnabled = false
        textView.usesFindBar = true
        textView.frame = NSRect(x: 0, y: 0, width: 600, height: 0)
        scrollView.documentView = textView
        addSubview(scrollView)

        returnBottomButton.bezelStyle = .rounded
        returnBottomButton.controlSize = .small
        returnBottomButton.font = .systemFont(ofSize: 11, weight: .medium)
        returnBottomButton.target = self
        returnBottomButton.action = #selector(returnBottomButtonClicked(_:))
        returnBottomButton.isHidden = true
        if let identifier = returnBottomAccessibilityIdentifier {
            returnBottomButton.setAccessibilityIdentifier(identifier)
        }
        addSubview(returnBottomButton)

        scrollView.contentView.postsBoundsChangedNotifications = true
        NotificationCenter.default.addObserver(
            self,
            selector: #selector(clipViewBoundsDidChangeNotification(_:)),
            name: NSView.boundsDidChangeNotification,
            object: scrollView.contentView)
    }
}

// MARK: - SwiftUI 包装

/// R11.31.11 Track A：实时日志统一入口。
///
/// `Coordinator` 维护内容签名（mode + sequence + count + 首/末行令牌），
/// 签名无变化的 `updateNSView` 直接早退，不做任何 `NSTextStorage` 写入。
struct RestoreLiveLogTextView: NSViewRepresentable {
    let snapshot: RestoreLiveLogSnapshot
    var fontSize: CGFloat = 11.5
    var rawLineTone: RestoreLiveLogNativeLine.Tone = .normal
    var returnBottomAccessibilityIdentifier: String? = nil

    func makeCoordinator() -> Coordinator {
        Coordinator()
    }

    func makeNSView(context: Context) -> RestoreLiveLogNativeView {
        let view = RestoreLiveLogNativeView(
            style: RestoreLiveLogTextRenderer.Style(
                fontSize: fontSize, rawLineTone: rawLineTone),
            returnBottomAccessibilityIdentifier:
                returnBottomAccessibilityIdentifier)
        context.coordinator.apply(snapshot: snapshot, to: view)
        return view
    }

    func updateNSView(
        _ nsView: RestoreLiveLogNativeView,
        context: Context
    ) {
        context.coordinator.apply(snapshot: snapshot, to: nsView)
    }

    @MainActor
    final class Coordinator {
        private var lastSignature: RestoreLiveLogContentSignature?
        private(set) var skippedUpdateCount = 0

        func apply(
            snapshot: RestoreLiveLogSnapshot,
            to view: RestoreLiveLogNativeView
        ) {
            let signature = snapshot.signature
            if signature == lastSignature {
                skippedUpdateCount += 1
                return
            }
            lastSignature = signature
            view.update(snapshot: snapshot)
        }
    }
}

import Foundation

/// R11.31（工单 A）：「正常刷机基准包」唯一存储与查表入口。
///
/// - 双层目录：本机自采优先（`AppSupportLocations.directory()/GoldenBaselines`），
///   软件内置回退（`.app/Contents/Resources/GoldenBaselines`）；
/// - 仅 `outcome == .success` 才在 `Task.detached(priority: .utility)` 后台脱敏并
///   原子替换该型号该档唯一目录；失败/取消/UNKNOWN 一律丢弃候选；
/// - 读取命中后供主页徽章、快捷卡参考耗时与报错后 `BaselineDiffSummary` 使用。
@MainActor
final class GoldenBaselineStore: ObservableObject {
    static let shared = GoldenBaselineStore()

    /// 目录布局：<root>/<ModelID>/<tier>/{manifest.json,milestones.json,sanitized_restore.log}
    struct Paths: Sendable {
        let localRoot: URL
        let builtinRoot: URL

        func directory(model: String, tier: GoldenBaselineTier, root: URL) -> URL {
            root
                .appendingPathComponent(model, isDirectory: true)
                .appendingPathComponent(tier.rawValue, isDirectory: true)
        }
    }

    @Published private(set) var revision: UInt64 = 0
    @Published private(set) var lastDiffSummary: BaselineDiffSummary?
    @Published private(set) var lastCaptureMessage = ""
    @Published private(set) var lastCaptureFailed = false
    /// P1-4：设置页列表的内存已发布状态；渲染期只读这里，绝不读盘。
    @Published private(set) var packages: [GoldenBaselineListItem] = []

    let paths: Paths
    let sanitizer: GoldenBaselineSanitizer
    private let nowProvider: () -> Date
    private var availabilityCache: [String: GoldenBaselineAvailability] = [:]
    private var capturedAttemptIDs: Set<UUID> = []
    private var captureTasks: [UUID: Task<Void, Never>] = [:]

    init(
        localRoot: URL? = nil,
        builtinRoot: URL? = nil,
        sanitizer: GoldenBaselineSanitizer = GoldenBaselineSanitizer(),
        now: @escaping () -> Date = Date.init
    ) {
        let local = localRoot
            ?? AppSupportLocations.directory()
                .appendingPathComponent("GoldenBaselines", isDirectory: true)
        let builtin = builtinRoot
            ?? (Bundle.main.resourceURL?
                .appendingPathComponent("GoldenBaselines", isDirectory: true)
                ?? URL(fileURLWithPath: "/nonexistent/GoldenBaselines"))
        paths = Paths(localRoot: local, builtinRoot: builtin)
        self.sanitizer = sanitizer
        self.nowProvider = now
    }

    // MARK: - 双层查找

    func availability(
        modelIdentifier: String?,
        tier: GoldenBaselineTier = .standard
    ) -> GoldenBaselineAvailability {
        guard let model = normalizedModel(modelIdentifier) else {
            return GoldenBaselineAvailability(
                modelIdentifier: "", tier: tier, source: nil,
                totalDurationSeconds: nil)
        }
        let key = model + "/" + tier.rawValue + "#\(revision)"
        if let cached = availabilityCache[key] { return cached }
        let result: GoldenBaselineAvailability
        if let package = load(modelIdentifier: model, tier: tier) {
            result = GoldenBaselineAvailability(
                modelIdentifier: model,
                tier: tier,
                source: package.source,
                totalDurationSeconds: package.manifest.totalDurationSeconds)
        } else {
            result = GoldenBaselineAvailability(
                modelIdentifier: model, tier: tier, source: nil,
                totalDurationSeconds: nil)
        }
        availabilityCache[key] = result
        return result
    }

    /// 双层查找顺序：本机自采优先，其次软件内置回退。
    func load(
        modelIdentifier: String,
        tier: GoldenBaselineTier
    ) -> GoldenBaselinePackage? {
        guard let model = normalizedModel(modelIdentifier) else { return nil }
        for (root, source) in [
            (paths.localRoot, GoldenBaselineSource.local),
            (paths.builtinRoot, GoldenBaselineSource.builtin),
        ] {
            let directory = paths.directory(
                model: model, tier: tier, root: root)
            if let package = Self.readPackage(
                at: directory, source: source) {
                return package
            }
        }
        return nil
    }

    func listPackages() -> [GoldenBaselineListItem] {
        Self.sortedPackageItems(Self.scanPackages(paths: paths))
    }

    /// P1-4：异步读盘并发布到内存状态（`.task` / 导出 / 删除后调用）。
    func refreshPackages() async {
        let paths = self.paths
        let items = await Task.detached(priority: .utility) {
            GoldenBaselineStore.scanPackages(paths: paths)
        }.value
        packages = Self.sortedPackageItems(items)
    }

    /// 纯函数：机型升序 → 档位（标准在前）→ 来源。
    nonisolated static func sortedPackageItems(
        _ items: [GoldenBaselineListItem]
    ) -> [GoldenBaselineListItem] {
        items.sorted { lhs, rhs in
            if lhs.modelIdentifier != rhs.modelIdentifier {
                return lhs.modelIdentifier < rhs.modelIdentifier
            }
            if lhs.tier != rhs.tier {
                return lhs.tier.sortOrder < rhs.tier.sortOrder
            }
            return lhs.source.rawValue < rhs.source.rawValue
        }
    }

    nonisolated private static func scanPackages(
        paths: Paths
    ) -> [GoldenBaselineListItem] {
        var items: [GoldenBaselineListItem] = []
        for (root, source) in [
            (paths.localRoot, GoldenBaselineSource.local),
            (paths.builtinRoot, GoldenBaselineSource.builtin),
        ] {
            guard let models = try? FileManager.default.contentsOfDirectory(
                at: root, includingPropertiesForKeys: [.isDirectoryKey],
                options: [.skipsHiddenFiles]) else { continue }
            for modelURL in models.sorted(by: { $0.lastPathComponent < $1.lastPathComponent }) {
                let model = modelURL.lastPathComponent
                for tier in GoldenBaselineTier.allCases {
                    let directory = paths.directory(
                        model: model, tier: tier, root: root)
                    guard let package = Self.readPackage(
                        at: directory, source: source) else { continue }
                    items.append(GoldenBaselineListItem(
                        modelIdentifier: model,
                        tier: tier,
                        source: source,
                        productVersion: package.manifest.productVersion,
                        productBuild: package.manifest.productBuild,
                        totalDurationSeconds:
                            package.manifest.totalDurationSeconds,
                        capturedAt: package.manifest.capturedAt,
                        logScope: package.manifest.logScope,
                        directoryURL: directory,
                        rawLogCapture: package.manifest.rawLogCapture))
                }
            }
        }
        return items
    }

    @discardableResult
    func deletePackage(
        modelIdentifier: String,
        tier: GoldenBaselineTier
    ) -> Bool {
        guard let model = normalizedModel(modelIdentifier) else { return false }
        let directory = paths.directory(
            model: model, tier: tier, root: paths.localRoot)
        // F3：删除前严格校验目标目录位于 localRoot 之下（绝不跨根删除）。
        guard isStrictlyInsideLocalRoot(directory) else {
            lastCaptureMessage = "删除失败：目标路径不在基准根目录内。"
            return false
        }
        guard FileManager.default.fileExists(atPath: directory.path) else {
            return false
        }
        do {
            try FileManager.default.removeItem(at: directory)
            bumpRevision()
            return true
        } catch {
            lastCaptureMessage = "删除失败：\(error.localizedDescription)"
            return false
        }
    }

    /// 一键导出：目标必须是用户显式选择的**完整 URL**（含文件名）。
    ///
    /// - 导出前对现有包三文件跑一次脱敏门禁，旧未脱敏包一律拒绝导出；
    /// - 先写同父目录临时目录并复核，只有用户显式选择的完整 URL 已存在时
    ///   才 `replaceItemAt` 原子替换；绝不 `removeItem` 删除任何无关目录。
    @discardableResult
    func exportPackage(
        modelIdentifier: String,
        tier: GoldenBaselineTier,
        to destinationURL: URL
    ) -> URL? {
        guard let model = normalizedModel(modelIdentifier),
              let package = load(modelIdentifier: model, tier: tier) else {
            lastCaptureMessage = "导出失败：未找到该型号基准包。"
            return nil
        }
        let destination = destinationURL.standardizedFileURL
        let parent = destination.deletingLastPathComponent()
        let sourcePath = package.directoryURL.standardizedFileURL.path
        let destinationPrefix = destination.path.hasSuffix("/")
            ? destination.path : destination.path + "/"
        if destination.path == sourcePath
            || sourcePath.hasPrefix(destinationPrefix) {
            lastCaptureMessage = "拒绝导出：目标会覆盖基准包自身。"
            return nil
        }
        // P0-2：旧包导出前强制再过一次脱敏门禁（fail-closed）。
        guard let sourceContents = Self.packageFileContents(
            at: package.directoryURL) else {
            lastCaptureMessage = "拒绝导出：基准包缺少 manifest.json / milestones.json / sanitized_restore.log。"
            return nil
        }
        let preflight = sanitizer.validateForWrite(contents: sourceContents)
        guard preflight.isEmpty else {
            lastCaptureMessage = "拒绝导出：现有基准包未通过脱敏校验（"
                + preflight.joined(separator: "；")
                + "）。请删除该包后重新采集。"
            return nil
        }
        let fileManager = FileManager.default
        do {
            try fileManager.createDirectory(
                at: parent, withIntermediateDirectories: true)
            let temporary = parent.appendingPathComponent(
                ".tmp-export-\(UUID().uuidString)", isDirectory: true)
            try? fileManager.removeItem(at: temporary)
            try fileManager.copyItem(at: package.directoryURL, to: temporary)
            defer { try? fileManager.removeItem(at: temporary) }
            guard let copied = Self.packageFileContents(at: temporary) else {
                lastCaptureMessage = "拒绝导出：复制后的基准包三文件不完整。"
                return nil
            }
            let failures = sanitizer.validateForWrite(contents: copied)
            guard failures.isEmpty else {
                lastCaptureMessage = "拒绝导出：基准包未通过脱敏校验（"
                    + failures.joined(separator: "；") + "）。"
                return nil
            }
            if fileManager.fileExists(atPath: destination.path) {
                // 用户已在保存面板确认覆盖该完整 url：原子替换。
                _ = try fileManager.replaceItemAt(
                    destination, withItemAt: temporary)
            } else {
                try fileManager.moveItem(at: temporary, to: destination)
            }
            lastCaptureMessage = "已导出到 \(destination.path)"
            return destination
        } catch {
            lastCaptureMessage = "导出失败：\(error.localizedDescription)"
            return nil
        }
    }

    nonisolated private static func packageFileContents(
        at directory: URL
    ) -> [String: String]? {
        let names = [
            "manifest.json", "milestones.json", "sanitized_restore.log",
        ]
        var contents: [String: String] = [:]
        for name in names {
            guard let text = try? String(
                contentsOf: directory.appendingPathComponent(name),
                encoding: .utf8) else { return nil }
            contents[name] = text
        }
        return contents
    }

    // MARK: - 终态处理

    /// 由 `RestoreWorkspaceModel` 在终态落盘后调用。
    /// success → 后台脱敏建档；failure/canceled/unknown → 只计算差异，不写任何文件。
    func handleTerminalTask(_ task: RestoreTaskSnapshot) {
        guard let model = normalizedModel(task.target.productType) else {
            return
        }
        guard task.outcome == .success else {
            publishDiff(task: task, model: model)
            return
        }
        guard !capturedAttemptIDs.contains(task.attemptID) else { return }
        capturedAttemptIDs.insert(task.attemptID)
        let records = RestoreLiveChineseTimeline.shared
            .records(for: task.attemptID)
        let sanitizer = self.sanitizer
        let now = nowProvider()
        let destination = paths.directory(
            model: model, tier: .standard, root: paths.localRoot)
        // F3：写前严格校验目标目录位于 localRoot 之下。
        guard isStrictlyInsideLocalRoot(destination) else {
            lastCaptureFailed = true
            lastCaptureMessage = "基准包未写入（fail-closed）：目标路径不在基准根目录内。"
            return
        }
        let taskKey = task.attemptID
        lastCaptureMessage = "正在后台脱敏并建立 \(model) 标准基准…"
        lastCaptureFailed = false
        captureTasks[taskKey] = Task.detached(priority: .utility) {
            do {
                let artifacts = try GoldenBaselinePackageBuilder.build(
                    task: task, modelIdentifier: model, tier: .standard,
                    records: records, sanitizer: sanitizer, capturedAt: now)
                try GoldenBaselineDirectoryWriter.write(
                    artifacts, to: destination)
                await MainActor.run {
                    GoldenBaselineStore.shared.didCapture(
                        attemptID: taskKey, model: model,
                        artifacts: artifacts)
                }
            } catch {
                await MainActor.run {
                    GoldenBaselineStore.shared.lastCaptureFailed = true
                    GoldenBaselineStore.shared.lastCaptureMessage =
                        "基准包未写入（fail-closed）：\(error.localizedDescription)"
                }
            }
        }
    }

    /// 测试 / 截图夹具：同步执行同一脱敏与原子写管线（不进入后台任务）。
    @discardableResult
    func captureSynchronouslyForTesting(
        task: RestoreTaskSnapshot,
        records: [RestoreLiveLogRecord] = []
    ) throws -> URL {
        guard let model = normalizedModel(task.target.productType) else {
            throw GoldenBaselineError.missingModelIdentifier
        }
        let destination = paths.directory(
            model: model, tier: .standard, root: paths.localRoot)
        guard isStrictlyInsideLocalRoot(destination) else {
            throw GoldenBaselineError.writeFailed("目标路径不在基准根目录内")
        }
        let artifacts = try GoldenBaselinePackageBuilder.build(
            task: task, modelIdentifier: model, tier: .standard,
            records: records, sanitizer: sanitizer, capturedAt: nowProvider())
        try GoldenBaselineDirectoryWriter.write(artifacts, to: destination)
        bumpRevision()
        return destination
    }

    /// 测试 / 截图夹具：直接安装一份内置样式基准（内容仍走真实脱敏门禁）。
    @discardableResult
    func installFixtureBaseline(
        modelIdentifier: String,
        tier: GoldenBaselineTier = .standard,
        productVersion: String? = "26.0.1",
        productBuild: String? = "24A348",
        totalDurationSeconds: TimeInterval = 264
    ) throws -> URL {
        let model = normalizedModel(modelIdentifier) ?? modelIdentifier
        let destination = paths.directory(
            model: model, tier: tier, root: paths.localRoot)
        guard isStrictlyInsideLocalRoot(destination) else {
            throw GoldenBaselineError.writeFailed("目标路径不在基准根目录内")
        }
        let manifest = GoldenBaselineManifest(
            schemaVersion: 1,
            modelIdentifier: model,
            chipID: 0x6001,
            boardID: 0x24,
            tier: tier,
            productVersion: productVersion,
            productBuild: productBuild,
            totalDurationSeconds: totalDurationSeconds,
            capturedAt: nowProvider(),
            logScope: .memoryTail,
            sanitationVerified: true,
            sanitizerVersion: GoldenBaselineSanitizer.version)
        let milestones = [
            GoldenBaselineMilestone(
                id: "m1", sequence: 1, timestampText: "00:00:03",
                kind: "milestone", title: "设备已进入恢复模式（Recovery）"),
            GoldenBaselineMilestone(
                id: "m2", sequence: 2, timestampText: "00:00:41",
                kind: "milestone", title: "正在请求 Apple TSS 签名"),
            GoldenBaselineMilestone(
                id: "m3", sequence: 3, timestampText: "00:01:08",
                kind: "milestone", title: "已收到 Apple TSS 签名响应"),
            GoldenBaselineMilestone(
                id: "m4", sequence: 4, timestampText: "00:02:52",
                kind: "milestone", title: "正在封印系统卷"),
            GoldenBaselineMilestone(
                id: "m5", sequence: 5, timestampText: "00:03:54",
                kind: "milestone", title: "已检测到设备启动（BootedOS）"),
        ]
        let log = "R11.31 fixture baseline for \(model) (\(tier.rawValue))"
        let artifacts = GoldenBaselineArtifacts(
            manifest: manifest, milestones: milestones,
            sanitizedLog: sanitizer.sanitize(log))
        try GoldenBaselineDirectoryWriter.write(artifacts, to: destination)
        bumpRevision()
        return destination
    }

    /// 测试 / 截图夹具：注入一条同型号差异摘要（不依赖真实刷机）。
    func installFixtureDiff(_ summary: BaselineDiffSummary) {
        lastDiffSummary = summary
        objectWillChange.send()
    }

    func clearDisplayedDiff() {
        guard lastDiffSummary != nil else { return }
        lastDiffSummary = nil
        objectWillChange.send()
    }

    /// 测试辅助：等待所有后台建档任务结束。
    func waitForPendingCaptures() async {
        let tasks = Array(captureTasks.values)
        for task in tasks { await task.value }
    }

    // MARK: - 私有

    private func didCapture(
        attemptID: UUID,
        model: String,
        artifacts: GoldenBaselineArtifacts
    ) {
        captureTasks[attemptID] = nil
        bumpRevision()
        lastCaptureFailed = false
        lastCaptureMessage = "已建立 \(model) 标准基准（"
            + artifacts.manifest.logScope.title + "）"
    }

    private func publishDiff(task: RestoreTaskSnapshot, model: String) {
        guard let package = load(modelIdentifier: model, tier: .standard)
                ?? load(modelIdentifier: model, tier: .deep) else {
            return
        }
        let records = RestoreLiveChineseTimeline.shared
            .records(for: task.attemptID)
        let actualTitles = records
            .filter { $0.kind == .milestone }
            .map(\.chineseText)
        var passedCount = 0
        for milestone in package.milestones {
            if actualTitles.contains(milestone.title) {
                passedCount += 1
            } else {
                break
            }
        }
        let lastPassed = passedCount > 0
            ? package.milestones[passedCount - 1].title
            : nil
        let expectedNext = passedCount < package.milestones.count
            ? package.milestones[passedCount].title
            : nil
        let interruption = task.stepText.isEmpty
            ? (task.failureText.isEmpty ? nil : sanitizer.sanitize(task.failureText))
            : sanitizer.sanitize(task.stepText)
        // R11.31.1B（B1）：三级回退且只接受正数；缺失时摘要省略耗时与偏差。
        let actual = GoldenBaselineDuration.restoreDuration(of: task)
        lastDiffSummary = BaselineDiffSummary(
            modelIdentifier: model,
            tier: package.manifest.tier,
            lastPassedMilestone: lastPassed,
            interruptionMilestone: interruption,
            expectedNextStep: expectedNext,
            actualDurationSeconds: actual,
            expectedDurationSeconds: GoldenBaselineDuration.positive(
                package.manifest.totalDurationSeconds),
            failureText: sanitizer.sanitize(task.failureText))
        objectWillChange.send()
    }

    private func bumpRevision() {
        revision &+= 1
        availabilityCache.removeAll()
        objectWillChange.send()
    }

    /// F3：模型标识是**单层目录名**；任何路径分隔、穿越片段、控制字符、
    /// 点开头或空串一律拒绝（fail-closed），绝不让它参与路径拼接。
    private func normalizedModel(_ value: String?) -> String? {
        let trimmed = (value ?? "").trimmingCharacters(
            in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return nil }
        guard !trimmed.contains("/"),
              !trimmed.contains("\\"),
              !trimmed.contains(".."),
              !trimmed.hasPrefix("."),
              trimmed.rangeOfCharacter(from: .controlCharacters) == nil,
              trimmed.rangeOfCharacter(from: .newlines) == nil else {
            return nil
        }
        return trimmed
    }

    /// F3：目标目录必须**严格**位于 `paths.localRoot` 之下。
    ///
    /// 先 `standardizedFileURL` 归一化（解析 `.` / `..` / 重复分隔符），再要求
    /// 规范化后的前缀命中 `localRoot.path + "/"`，防止落盘/删除越界。
    private func isStrictlyInsideLocalRoot(_ url: URL) -> Bool {
        let rootPath = paths.localRoot.standardizedFileURL.path
        let root = rootPath.hasSuffix("/") ? rootPath : rootPath + "/"
        let target = url.standardizedFileURL.path
        return target.hasPrefix(root) && target != rootPath
    }

    nonisolated private static func readPackage(
        at directory: URL,
        source: GoldenBaselineSource
    ) -> GoldenBaselinePackage? {
        let manifestURL = directory.appendingPathComponent("manifest.json")
        let milestonesURL = directory.appendingPathComponent("milestones.json")
        let logURL = directory.appendingPathComponent("sanitized_restore.log")
        let decoder = JSONDecoder()
        decoder.dateDecodingStrategy = .iso8601
        guard let manifestData = try? Data(contentsOf: manifestURL),
              let manifest = try? decoder.decode(
                GoldenBaselineManifest.self, from: manifestData),
              let milestonesData = try? Data(contentsOf: milestonesURL),
              let milestones = try? decoder.decode(
                [GoldenBaselineMilestone].self, from: milestonesData) else {
            return nil
        }
        let log = (try? String(contentsOf: logURL, encoding: .utf8)) ?? ""
        return GoldenBaselinePackage(
            manifest: manifest,
            milestones: milestones,
            sanitizedLog: log,
            directoryURL: directory,
            source: source)
    }
}

// MARK: - 建档管线（可单测的纯构建 + 原子写）

enum GoldenBaselineError: LocalizedError {
    case missingModelIdentifier
    case sanitizerRejected(String)
    case writeFailed(String)

    var errorDescription: String? {
        switch self {
        case .missingModelIdentifier:
            return "缺少机型标识，无法建立基准"
        case .sanitizerRejected(let reason):
            return "脱敏红队校验未通过，已拒写：\(reason)"
        case .writeFailed(let reason):
            return "写入失败：\(reason)"
        }
    }
}

struct GoldenBaselineArtifacts: Sendable {
    let manifest: GoldenBaselineManifest
    let milestones: [GoldenBaselineMilestone]
    let sanitizedLog: String

    func fileContents() throws -> [String: String] {
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.prettyPrinted, .sortedKeys]
        encoder.dateEncodingStrategy = .iso8601
        let manifestData = try encoder.encode(manifest)
        let milestoneData = try encoder.encode(milestones)
        return [
            "manifest.json": Self.manifestJSONText(
                manifest, encoded: manifestData),
            "milestones.json": String(data: milestoneData, encoding: .utf8) ?? "[]",
            "sanitized_restore.log": sanitizedLog,
        ]
    }

    /// R11.31.1B（B1）：`totalDurationSeconds` 缺失时必须显式写 `null`，
    /// 绝不允许落成 `0`（避免展示层再次出现「参考耗时 00:00」）。
    /// `JSONEncoder` 对 `nil` 可选值默认省略键，这里补成显式 `null`。
    private static func manifestJSONText(
        _ manifest: GoldenBaselineManifest,
        encoded data: Data
    ) -> String {
        let fallback = String(data: data, encoding: .utf8) ?? "{}"
        guard manifest.totalDurationSeconds == nil,
              var object = (try? JSONSerialization.jsonObject(with: data))
                as? [String: Any] else {
            return fallback
        }
        object["totalDurationSeconds"] = NSNull()
        guard let normalized = try? JSONSerialization.data(
            withJSONObject: object,
            options: [.prettyPrinted, .sortedKeys]) else {
            return fallback
        }
        return String(data: normalized, encoding: .utf8) ?? fallback
    }
}

enum GoldenBaselinePackageBuilder {
    /// 构建标准档基准包：标准档只保留大阶段性里程碑；原始日志范围如实标注。
    static func build(
        task: RestoreTaskSnapshot,
        modelIdentifier: String,
        tier: GoldenBaselineTier,
        records: [RestoreLiveLogRecord],
        sanitizer: GoldenBaselineSanitizer,
        capturedAt: Date
    ) throws -> GoldenBaselineArtifacts {
        let rawLog = readRawLog(task: task)
        let logScope = rawLog.scope
        let logText: String
        if let rawText = rawLog.text {
            logText = sanitizer.sanitize(rawText)
        } else {
            let tail = task.cfgutilOutputTail.joined(separator: "\n")
            logText = sanitizer.sanitize(
                tail.isEmpty
                    ? "（未保存原始日志；仅内存尾部，长度 0。）"
                    : tail)
        }
        let milestones = makeMilestones(
            records: records, tier: tier, sanitizer: sanitizer)
        let manifest = GoldenBaselineManifest(
            schemaVersion: 1,
            modelIdentifier: modelIdentifier,
            chipID: task.target.chipID,
            boardID: task.target.boardID,
            tier: tier,
            productVersion: task.metadata?.productVersion,
            productBuild: task.metadata?.productBuild,
            totalDurationSeconds: GoldenBaselineDuration.restoreDuration(
                of: task),
            capturedAt: capturedAt,
            logScope: logScope,
            sanitationVerified: false,
            sanitizerVersion: GoldenBaselineSanitizer.version,
            rawLogCapture: rawLog.capture)

        // 落盘前二次校验（fail-closed）：manifest/milestones/log 全部扫描。
        let provisional = GoldenBaselineArtifacts(
            manifest: manifest, milestones: milestones,
            sanitizedLog: logText)
        let contents = try provisional.fileContents()
        let failures = sanitizer.validateForWrite(contents: contents)
        if !failures.isEmpty {
            throw GoldenBaselineError.sanitizerRejected(
                failures.joined(separator: "；"))
        }
        let verified = GoldenBaselineManifest(
            schemaVersion: manifest.schemaVersion,
            modelIdentifier: manifest.modelIdentifier,
            chipID: manifest.chipID,
            boardID: manifest.boardID,
            tier: manifest.tier,
            productVersion: manifest.productVersion,
            productBuild: manifest.productBuild,
            totalDurationSeconds: manifest.totalDurationSeconds,
            capturedAt: manifest.capturedAt,
            logScope: manifest.logScope,
            sanitationVerified: true,
            sanitizerVersion: manifest.sanitizerVersion,
            rawLogCapture: manifest.rawLogCapture)
        return GoldenBaselineArtifacts(
            manifest: verified,
            milestones: milestones,
            sanitizedLog: logText)
    }

    private static func makeMilestones(
        records: [RestoreLiveLogRecord],
        tier: GoldenBaselineTier,
        sanitizer: GoldenBaselineSanitizer
    ) -> [GoldenBaselineMilestone] {
        let selected: [RestoreLiveLogRecord]
        switch tier {
        case .standard:
            // 标准档：只保留大阶段里程碑（去掉高频进度行）。
            selected = records.filter { $0.kind == .milestone }
        case .deep:
            selected = records
        }
        let cap = tier == .deep ? 400 : 120
        return selected.prefix(cap).enumerated().map { index, record in
            GoldenBaselineMilestone(
                id: String(format: "m%04d", index + 1),
                sequence: index + 1,
                timestampText: record.timestampText,
                kind: record.kind.rawValue,
                title: sanitizer.sanitize(record.chineseText))
        }
    }

    /// 原始日志读取上限 2 MiB（与导出标注一致）。
    static let rawLogByteLimit = 2 * 1024 * 1024

    struct RawLogRead {
        let text: String?
        let scope: GoldenBaselineLogScope
        let capture: GoldenBaselineRawLogCapture
    }

    /// P1-7：如实记录 stdout/stderr 字节长度与截断/缺失标记。
    /// 仅双流都存在且都未截断才算「完整原始日志」。
    private static func readRawLog(task: RestoreTaskSnapshot) -> RawLogRead {
        guard let directory = task.rawArchive?.directoryPath else {
            return RawLogRead(
                text: nil, scope: .memoryTail,
                capture: GoldenBaselineRawLogCapture(
                    stdoutBytes: nil, stderrBytes: nil,
                    stdoutPresent: false, stderrPresent: false,
                    stdoutTruncated: false, stderrTruncated: false))
        }
        let base = URL(fileURLWithPath: directory)
        let stdout = readStream(base.appendingPathComponent("stdout.raw"))
        let stderr = readStream(base.appendingPathComponent("stderr.raw"))
        let capture = GoldenBaselineRawLogCapture(
            stdoutBytes: stdout?.bytes, stderrBytes: stderr?.bytes,
            stdoutPresent: stdout != nil, stderrPresent: stderr != nil,
            stdoutTruncated: stdout?.truncated ?? false,
            stderrTruncated: stderr?.truncated ?? false)

        var pieces: [String] = []
        if let text = stdout?.text, !text.isEmpty { pieces.append(text) }
        if let text = stderr?.text, !text.isEmpty { pieces.append(text) }
        let scope: GoldenBaselineLogScope
        if stdout != nil, stderr != nil, !capture.truncated {
            scope = .fullRaw
        } else if stdout != nil || stderr != nil {
            scope = .partialRaw
        } else {
            scope = .memoryTail
        }
        return RawLogRead(
            text: pieces.isEmpty ? nil : pieces.joined(separator: "\n"),
            scope: scope, capture: capture)
    }

    private static func readStream(
        _ url: URL
    ) -> (text: String, bytes: Int, truncated: Bool)? {
        guard FileManager.default.fileExists(atPath: url.path),
              let data = try? Data(contentsOf: url) else { return nil }
        let truncated = data.count > rawLogByteLimit
        let picked = truncated ? data.prefix(rawLogByteLimit) : data
        return (
            String(decoding: picked, as: UTF8.self),
            data.count,
            truncated)
    }
}

/// 目录原子写：写临时目录 → `replaceItemAt` 替换该型号该档唯一目录。
enum GoldenBaselineDirectoryWriter {
    static func write(
        _ artifacts: GoldenBaselineArtifacts,
        to destination: URL,
        fileManager: FileManager = .default
    ) throws {
        let parent = destination.deletingLastPathComponent()
        try fileManager.createDirectory(
            at: parent, withIntermediateDirectories: true)
        let temporary = parent.appendingPathComponent(
            ".tmp-\(UUID().uuidString)", isDirectory: true)
        try fileManager.createDirectory(
            at: temporary, withIntermediateDirectories: true)
        do {
            for (name, text) in try artifacts.fileContents() {
                try text.write(
                    to: temporary.appendingPathComponent(name),
                    atomically: true, encoding: .utf8)
            }
            if fileManager.fileExists(atPath: destination.path) {
                _ = try fileManager.replaceItemAt(
                    destination, withItemAt: temporary)
            } else {
                try fileManager.moveItem(at: temporary, to: destination)
            }
        } catch {
            try? fileManager.removeItem(at: temporary)
            throw GoldenBaselineError.writeFailed(error.localizedDescription)
        }
    }
}

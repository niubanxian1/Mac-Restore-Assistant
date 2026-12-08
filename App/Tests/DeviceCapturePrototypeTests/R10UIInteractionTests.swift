import XCTest
@testable import DeviceCapturePrototype

/// R10 预热 UI 的源代码/状态契约测试。
///
/// 这些测试只读取本仓库源码与 L10n 资源，不启动界面、不连接设备、不执行刷机，
/// 因此可以在无真实设备的 CI/软件验证环境稳定运行。
final class R10UIInteractionTests: XCTestCase {
    private var appRoot: URL {
        URL(fileURLWithPath: #filePath)
            .deletingLastPathComponent() // DeviceCapturePrototypeTests
            .deletingLastPathComponent() // Tests
            .deletingLastPathComponent() // App
    }

    private var sourceRoot: URL {
        appRoot.appendingPathComponent("Sources/DeviceCapturePrototype")
    }

    private func source(_ name: String) throws -> String {
        try String(
            contentsOf: sourceRoot.appendingPathComponent(name),
            encoding: .utf8)
    }

    private func lproj(_ code: String) throws -> String {
        try String(
            contentsOf: appRoot.appendingPathComponent(
                "Resources/l10n/\(code).lproj/Localizable.strings"),
            encoding: .utf8)
    }

    private func withLanguage(_ code: String, _ body: () -> Void) {
        let defaults = UserDefaults.standard
        let prior = defaults.object(forKey: LanguageStore.storageKey)
        defer {
            if let prior {
                defaults.set(prior, forKey: LanguageStore.storageKey)
            } else {
                defaults.removeObject(forKey: LanguageStore.storageKey)
            }
        }
        defaults.set(code, forKey: LanguageStore.storageKey)
        body()
    }

    // MARK: - 1. 内联预热：小原生 spinner、无进度条、禁止重复

    func testInlinePrewarmUsesSmallNativeSpinnerOnly() throws {
        let workspace = try source("FirmwareRestoreWorkspaceView.swift")
        XCTAssertTrue(workspace.contains("private struct FirmwarePrewarmControl"))
        XCTAssertTrue(workspace.contains("FirmwarePrewarmControl("))
        XCTAssertTrue(workspace.contains("ProgressView()"))
        XCTAssertTrue(workspace.contains(".controlSize(.mini)"))
        XCTAssertTrue(workspace.contains("L10n.t(\"预热中…\")"))
        // 预热过程中绝不能出现复杂的进度条/百分比控件。
        XCTAssertFalse(
            workspace.contains("ProgressView(value:"),
            "prewarm UI must not render a determinate progress bar")
        // 运行中分支只有一个 spinner + 文案，且没有可点击的重复预热按钮。
        let runningBranch = try XCTUnwrap(
            workspace.range(of: "if isRunning {").map {
                workspace[$0.lowerBound...].prefix(400)
            })
        XCTAssertTrue(runningBranch.contains("ProgressView()"))
        XCTAssertTrue(runningBranch.contains("预热中…"))
        XCTAssertFalse(runningBranch.contains("L10n.t(\"预热\")"))
    }

    func testPrewarmButtonIsGatedByEngineSwitchAndAppleSiliconTarget() throws {
        let workspace = try source("FirmwareRestoreWorkspaceView.swift")
        XCTAssertTrue(workspace.contains("PrewarmEnginePreferences.enabledKey"))
        XCTAssertTrue(workspace.contains("prewarmEngineEnabled"))
        XCTAssertTrue(workspace.contains("allowsPrewarm("))
        // T2 与 Revive 走官方 cfgutil：目标芯片 0x8012 时不显示预热入口。
        XCTAssertTrue(
            workspace.contains(
                "if target.chipID == 0x8012 { return false }"))
        // R11.2：不再因元数据身份缺失隐藏按钮；T2 仍由 0x8012 拦截，
        // 最终资格仍由 manager 的 prewarmEligibility 决定。
        XCTAssertTrue(workspace.contains("prewarmEligibility(for:"))
        XCTAssertTrue(workspace.contains("if target.chipID == 0x8012 { return false }"))
    }

    // MARK: - 2. 校验通过后的绿色徽标 + 内联释放

    func testVerifiedBadgeAndInlineReleaseWiring() throws {
        let workspace = try source("FirmwareRestoreWorkspaceView.swift")
        XCTAssertTrue(workspace.contains("verifyBundleIntegrity("))
        XCTAssertTrue(workspace.contains("L10n.t(\"已预热\")"))
        XCTAssertTrue(workspace.contains("L10n.t(\"校验失败\")"))
        XCTAssertTrue(workspace.contains("visual.stateSuccess"))
        XCTAssertTrue(workspace.contains("removeAsync(bundleKey: record.bundleKey)"))
        XCTAssertTrue(
            workspace.contains("r10-prewarm-release-"),
            "prewarmed row must expose an inline release action")
        // 完成后只显示绿色指示 + 徽标 + 释放，不再显示进度条。
        XCTAssertFalse(workspace.contains("ProgressView(value:"))
    }

    // MARK: - 3. 设置页总控：开关、存储路径、在访达中显示、全部释放、范围文案

    func testSettingsPrewarmTotalControlSection() throws {
        let settings = try source("PrewarmEngineSettingsView.swift")
        XCTAssertTrue(
            settings.contains(
                "@AppStorage(PrewarmEnginePreferences.enabledKey)"))
        XCTAssertTrue(settings.contains("PrewarmEnginePreferences.defaultEnabled"))
        XCTAssertTrue(settings.contains("storageRootURL"))
        XCTAssertTrue(settings.contains("L10n.t(\"在访达中显示\")"))
        XCTAssertTrue(
            settings.contains("activateFileViewerSelecting([url])"),
            "Finder reveal must use NSWorkspace on the storage root")
        XCTAssertTrue(settings.contains("removeAllAsync()"))
        XCTAssertTrue(settings.contains("L10n.t(\"释放全部\")"))
        XCTAssertTrue(settings.contains("verifyBundleIntegrity("))
        XCTAssertTrue(settings.contains("r10-prewarm-verify-"))
        XCTAssertTrue(settings.contains("prewarm.totalBytes"))
        XCTAssertTrue(settings.contains("prewarm.entries"))
        XCTAssertTrue(
            settings.contains(
                "仅加速 M 系列抹盘 Restore，Revive 与 T2 仍走官方 cfgutil"),
            "scope copy must be exact")

        // 设置页真实装配了总控区块。
        let preferences = try source("FirmwarePreferencesSettingsView.swift")
        XCTAssertTrue(
            preferences.contains(
                "PrewarmEngineSettingsView(palette: palette, contrast: contrast)"))
    }

    func testPrewarmEnginePreferencesKeyIsStable() {
        XCTAssertEqual(
            PrewarmEnginePreferences.enabledKey,
            "ui.prewarmEngineEnabled")
        XCTAssertTrue(PrewarmEnginePreferences.defaultEnabled)
    }

    // MARK: - 4. 缓存页两区块：Configurator 残留 vs 预热包（默认不勾选、独立释放）

    func testCacheCleanupSplitsConfiguratorAndPrewarmSections() throws {
        let cleanup = try source("RestoreCacheCleanupView.swift")
        XCTAssertTrue(
            cleanup.contains(
                "Configurator 临时目录残留（restore_bundle_*）"))
        XCTAssertTrue(cleanup.contains("PrewarmBundleCleanupSection()"))
        XCTAssertTrue(cleanup.contains("cleaner.clean(candidates)"))
        XCTAssertTrue(cleanup.contains("r10-cache-row-delete-"))
        XCTAssertTrue(cleanup.contains("r10-cache-batch-delete"))
        XCTAssertTrue(cleanup.contains("r10-cache-refresh"))
        // 预热区块独立定义，默认不勾选。
        let prewarm = try source("PrewarmEngineSettingsView.swift")
        XCTAssertTrue(prewarm.contains("struct PrewarmBundleCleanupSection"))
        XCTAssertTrue(
            prewarm.contains("showsPrewarmBundles = false"),
            "prewarm bundle list must default to unchecked")
        XCTAssertTrue(prewarm.contains("r10-cache-prewarm-toggle"))
        XCTAssertTrue(prewarm.contains("r10-cache-prewarm-release-all"))
        XCTAssertTrue(prewarm.contains("removeAllAsync()"))
    }

    func testConfiguratorCleanupNeverDeletesPrewarmBundles() throws {
        let cleanup = try source("RestoreCacheCleanupView.swift")
        guard let start = cleanup.range(of: "private func performDeletion()") else {
            return XCTFail("missing performDeletion")
        }
        guard let end = cleanup.range(
            of: "private func statusText(",
            range: start.lowerBound..<cleanup.endIndex)
        else {
            return XCTFail("missing statusText after performDeletion")
        }
        let body = cleanup[start.lowerBound..<end.lowerBound]
        // 区块一（Configurator）的删除路径只允许调用 RestoreBundleCleaner。
        XCTAssertTrue(body.contains("cleaner.clean(candidates)"))
        XCTAssertFalse(body.contains("PrewarmBundleManager"))
        XCTAssertFalse(body.contains("removeAll()"))
        XCTAssertFalse(body.contains("remove(bundleKey:"))
        // 预热释放只出现在预热区块中。
        XCTAssertTrue(cleanup.contains("PrewarmBundleCleanupSection()"))
    }

    // MARK: - 5. 删除过时的 Configurator 三选项 UI 与孤儿文案

    func testObsoleteConfiguratorButtonBehaviorOptionsRemoved() throws {
        let reset = try source("ConfiguratorReset.swift")
        let scanner = try source("ConfiguratorStorageScanner.swift")
        let l10n = try source("L10n.swift")
        for text in [reset, scanner, l10n] {
            XCTAssertFalse(text.contains("主界面按钮行为"))
            XCTAssertFalse(text.contains("ConfiguratorSettingsView"))
        }
        XCTAssertFalse(l10n.contains("\"重置级别\""))
        XCTAssertFalse(l10n.contains("\"最高级别 · 默认\""))
        // 主界面不再重新引入 Configurator 按钮（只允许既有的模型/帮助文案）。
        XCTAssertFalse(
            reset.contains("ConfiguratorSettingsView(model: model)"))
        // 不得为了删除设置而破坏只读存储盘点入口。
        XCTAssertTrue(
            scanner.contains("ConfiguratorStorageReadOnlyView"))
    }

    // MARK: - 6. 存储盘点/清理页的关闭按钮（不依赖 ESC）

    func testStorageInventoryHasVisibleCloseButton() throws {
        let scanner = try source("ConfiguratorStorageScanner.swift")
        XCTAssertTrue(scanner.contains("@Environment(\\.dismiss)"))
        XCTAssertTrue(scanner.contains("dismiss()"))
        XCTAssertTrue(scanner.contains("r10-storage-close"))
        XCTAssertTrue(scanner.contains("keyboardShortcut(.cancelAction)"))
        XCTAssertTrue(scanner.contains("systemName: \"xmark\""))
    }

    // MARK: - 7. macOS 15 基线：不引入未保护的 macOS 26 专用 API

    func testPrewarmUIStaysMacOS15Safe() throws {
        let files = [
            "PrewarmEngineSettingsView.swift",
            "RestoreCacheCleanupView.swift",
            "FirmwareRestoreWorkspaceView.swift",
            "FirmwarePreferencesSettingsView.swift",
            "ConfiguratorStorageScanner.swift",
            "ConfiguratorReset.swift",
        ]
        for name in files {
            let text = try source(name)
            for forbidden in [
                "glassEffect", "GlassEffectContainer", "scrollEdgeEffect",
                "buttonStyle(.glass)", ".glassProminentButton",
            ] {
                XCTAssertFalse(
                    text.contains(forbidden),
                    "\(name) must not use unguarded macOS 26 API \(forbidden)")
            }
            if text.contains("#available(macOS 26") == false {
                XCTAssertFalse(
                    text.contains("macOS 26"),
                    "\(name) references macOS 26 without availability guard")
            }
        }
        // 部署基线仍是 macOS 15。
        let package = try String(
            contentsOf: appRoot.appendingPathComponent("Package.swift"),
            encoding: .utf8)
        XCTAssertTrue(package.contains(".macOS(.v15)"))
    }

    // MARK: - 8. 四语 L10n：新键必须翻译且落盘到 4 个 .lproj

    func testPrewarmKeysTranslateInFourLanguages() {
        let keys = [
            "预热刷机引擎",
            "启用预热刷机引擎",
            "仅加速 M 系列抹盘 Restore，Revive 与 T2 仍走官方 cfgutil",
            "预热",
            "预热中…",
            "已预热",
            "校验中…",
            "校验失败",
            "验证",
            "释放",
            "释放全部",
            "Configurator 临时目录残留（restore_bundle_*）",
            "刷新占用",
            "可删除",
            "冷却中（剩余 ",
            "进程占用：",
            "永久删除全部可删除项…",
            "MRA 预热包（可选）",
            "独立释放",
            "默认不勾选。Configurator 的批量删除永远不会删除 MRA 预热包；只有本区块的独立释放会删除解包副本，原始 IPSW 不受影响。",
        ]
        for code in ["zh-Hant", "en", "ja", "ko"] {
            withLanguage(code) {
                for key in keys {
                    let translated = L10n.t(key)
                    XCTAssertFalse(translated.isEmpty, "\(code): \(key)")
                    XCTAssertNotEqual(
                        translated,
                        key,
                        "\(code) missing L10n map translation for \(key)")
                }
            }
        }
        withLanguage("zh-Hans") {
            XCTAssertEqual(L10n.t("预热刷机引擎"), "预热刷机引擎")
        }
    }

    func testPrewarmKeysExistInAllFourLocalizableStrings() throws {
        let keys = [
            "预热刷机引擎",
            "启用预热刷机引擎",
            "仅加速 M 系列抹盘 Restore，Revive 与 T2 仍走官方 cfgutil",
            "预热中…",
            "已预热",
            "释放",
            "Configurator 临时目录残留（restore_bundle_*）",
            "刷新占用",
            "可删除",
            "MRA 预热包（可选）",
            "独立释放",
        ]
        for code in ["en", "zh-Hant", "ja", "ko"] {
            let text = try lproj(code)
            for key in keys {
                XCTAssertTrue(
                    text.contains("\"\(key)\" ="),
                    "\(code).lproj missing key \(key)")
            }
            // 不允许出现重复键（本地化文件必须可直接被 plutil 接受）。
            for key in keys {
                let occurrences = text.components(
                    separatedBy: "\"\(key)\" =").count - 1
                XCTAssertLessThanOrEqual(
                    occurrences,
                    1,
                    "\(code).lproj duplicate key \(key)")
            }
        }
    }

    func testReleaseAllRequiresConfirmationAndUsesAsyncAPI() throws {
        let settings = try source("PrewarmEngineSettingsView.swift")
        XCTAssertTrue(settings.contains("confirmationDialog"))
        XCTAssertTrue(settings.contains("ReleaseAllConfirm"))
        XCTAssertTrue(settings.contains("removeAllAsync"))
        XCTAssertTrue(settings.contains("removeAsync"))
        XCTAssertFalse(settings.contains("prewarm.removeAll()"))
        XCTAssertFalse(settings.contains("prewarm.remove(bundleKey:"))
        let inline = try source("FirmwareRestoreWorkspaceView.swift")
        XCTAssertTrue(inline.contains("removeAsync"))
        XCTAssertFalse(inline.contains("prewarm.remove(bundleKey:"))
    }
}

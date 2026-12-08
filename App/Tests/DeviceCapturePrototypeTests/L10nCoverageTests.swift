import XCTest
@testable import DeviceCapturePrototype

final class L10nCoverageTests: XCTestCase {
    @MainActor func testLegacySystemPreferenceMigratesToChinese() {
        let defaults = UserDefaults.standard
        let prior = defaults.object(forKey: LanguageStore.storageKey)
        defer { if let prior { defaults.set(prior, forKey: LanguageStore.storageKey) } else { defaults.removeObject(forKey: LanguageStore.storageKey) } }
        defaults.set("system", forKey: LanguageStore.storageKey)
        let store = LanguageStore()
        XCTAssertEqual(store.mode, "zh-Hans")
        XCTAssertEqual(L10n.code(), "zh-Hans")
        XCTAssertFalse(LanguageStore.supportedModes.contains("system"))
    }

    /// R11.28: every string this stage changed or added must not fall back to
    /// Chinese in en / ja / ko. `L10n.t` returns the source string when a key is
    /// missing, so `!= source` is the fallback detector for those three.
    ///
    /// zh-Hant is checked separately: several of these strings are legitimately
    /// identical in Traditional and Simplified (e.g. `智能早停（2.3s）`), so the
    /// meaningful zh-Hant assertion is "resolves to a non-empty translation"
    /// plus exact checks on the strings that really do differ.
    func testR11_28ChangedStringsTranslateInAllSupportedLanguages() {
        let defaults = UserDefaults.standard
        let prior = defaults.object(forKey: "ui.languageMode")
        defer { if let prior { defaults.set(prior, forKey: "ui.languageMode") } else { defaults.removeObject(forKey: "ui.languageMode") } }
        let sources = [
            "智能早停（2.3s）",
            "推荐 · 默认 · 先重启再进 DFU",
            "推荐 · 默认：点一次「进入 DFU」会先重启（先发 1 次 0x105），等待 4.0 秒完成重启与 PD 重握手，再向同一冻结点发 1 次 0x106；整轮最多 2 条命令。",
            "四档均最多发送 2 次 VDM 指令，目标端口冻结，共用 15.0 秒被动观察上限。",
            "默认档点一次「进入 DFU」会先发 1 次 0x105 重启，再发 0x106；四档都最多 2 条命令，主界面按钮保持唯一，不新增主按钮。",
            "重置刷机环境",
            "重置中…",
            "免管理员密码：正常退出并重新打开 Apple Configurator，温和重启苹果设备识别代理，只清理 Configurator 缓存。",
            "已刷新苹果设备识别并重启 Configurator",
            "重置刷机环境失败：请重试或手动重启 Apple Configurator",
        ]
        for code in ["en", "ja", "ko"] {
            defaults.set(code, forKey: "ui.languageMode")
            for source in sources {
                XCTAssertNotEqual(L10n.t(source), source, "\(code) fell back to Chinese: \(source)")
            }
        }

        defaults.set("zh-Hant", forKey: "ui.languageMode")
        for source in sources {
            XCTAssertFalse(L10n.t(source).isEmpty, "zh-Hant returned empty: \(source)")
        }
        let zhHantDiffering = [
            "推荐 · 默认 · 先重启再进 DFU":
                "推薦 · 預設 · 先重新啟動再進 DFU",
            "四档均最多发送 2 次 VDM 指令，目标端口冻结，共用 15.0 秒被动观察上限。":
                "四檔均最多傳送 2 次 VDM 指令，目標連接埠凍結，共用 15.0 秒被動觀察上限。",
            "重置刷机环境": "重置刷機環境",
        ]
        for (source, expected) in zhHantDiffering {
            XCTAssertEqual(L10n.t(source), expected, "zh-Hant mismatch: \(source)")
        }
    }

    /// R11.29: the timing chip and ready-line copy must not fall back to Chinese.
    func testR11_29ChipAndReadyLineTranslateInAllSupportedLanguages() {
        let defaults = UserDefaults.standard
        let prior = defaults.object(forKey: "ui.languageMode")
        defer { if let prior { defaults.set(prior, forKey: "ui.languageMode") } else { defaults.removeObject(forKey: "ui.languageMode") } }
        for code in ["en", "ja", "ko"] {
            defaults.set(code, forKey: "ui.languageMode")
            for source in ["当前时序：", "打开设置并定位到「DFU 时序策略」"] {
                XCTAssertNotEqual(L10n.t(source), source, "\(code) fell back: \(source)")
            }
            XCTAssertNotEqual(L10n.readyPortDetail("左侧上方"),
                              "就绪 · 目标端口已锁定",
                              "\(code) ready detail fell back")
        }
        defaults.set("zh-Hant", forKey: "ui.languageMode")
        XCTAssertEqual(L10n.readyPortDetail("左侧上方"), "就緒 · 目標連接埠已鎖定")
        XCTAssertEqual(L10n.t("当前时序："), "目前時序：")
    }

    /// R11.29: the short ready line must be un-truncatable in a single line.
    func testR11_29ReadyLineIsShortEnoughForOneLine() {
        let detail = L10n.readyPortDetail("左侧上方")
        XCTAssertLessThanOrEqual(detail.count, 18,
                                 "ready line must stay short: \(detail)")
        XCTAssertFalse(detail.hasSuffix("…"), detail)
        XCTAssertFalse(detail.hasSuffix("..."), detail)
    }

    /// R11.28: the retired copy must be gone from the view, not just unused.
    func testR11_28RetiredCopyIsNoLongerReferenced() throws {
        let repoRoot = URL(fileURLWithPath: #filePath)
            .deletingLastPathComponent()   // DeviceCapturePrototypeTests
            .deletingLastPathComponent()   // Tests
            .deletingLastPathComponent()   // App
            .deletingLastPathComponent()   // repo root
        let view = repoRoot
            .appendingPathComponent("App/Sources/DeviceCapturePrototype/WorkbenchAppearanceSettingsView.swift")
        let text = try String(contentsOf: view, encoding: .utf8)
        XCTAssertFalse(text.contains("三档都最多发送 2 次 0x106"))
        XCTAssertFalse(text.contains("只影响「进入 DFU」第一枪后等待第二枪的窗口"))
        XCTAssertFalse(text.contains("M4/全状态推荐"))
        XCTAssertTrue(text.contains("四档均最多发送 2 次 VDM 指令"))
    }

    func testPortSwitchFeedbackTranslatesInFiveLanguages() {
        let defaults = UserDefaults.standard
        let prior = defaults.object(forKey: "ui.languageMode")
        defer { if let prior { defaults.set(prior, forKey: "ui.languageMode") } else { defaults.removeObject(forKey: "ui.languageMode") } }
        let expected = ["zh-Hans": "操作目标已切换", "zh-Hant": "操作目標已切換", "en": "Operation target changed", "ja": "操作対象を変更", "ko": "작업 대상 변경"]
        for (code, title) in expected {
            defaults.set(code, forKey: "ui.languageMode")
            XCTAssertTrue(L10n.t("操作目标已切换：右侧").contains(title), code)
            if code != "zh-Hans" { XCTAssertNotEqual(L10n.t("采集会话不会被清空；执行时使用当前端口/控制器/RID。"), "采集会话不会被清空；执行时使用当前端口/控制器/RID。", code) }
        }
    }

    func testSentUnconfirmedDetailInAllLanguages() {
        let defaults = UserDefaults.standard
        let old = defaults.object(forKey: "ui.languageMode")
        defer { if let old { defaults.set(old, forKey: "ui.languageMode") } else { defaults.removeObject(forKey: "ui.languageMode") } }
        let source = "Helper 已提交请求；设备是否进入目标模式未确认。未知结果"
        for code in ["zh-Hant", "en", "ja", "ko"] {
            defaults.set(code, forKey: "ui.languageMode")
            let output = L10n.t(source)
            XCTAssertFalse(output.contains("设备是否进入"), code)
            XCTAssertFalse(output.contains("未知结果"), code)
        }
    }

    func testDFUResultShownInScreenshotHasCompleteTranslation() {
        let defaults = UserDefaults.standard
        let prior = defaults.object(forKey: "ui.languageMode")
        defer { if let prior { defaults.set(prior, forKey: "ui.languageMode") } else { defaults.removeObject(forKey: "ui.languageMode") } }
        let title = "后端确认提交 · 结果未确认"
        let detail = "已尝试 2/2；后端调用 2/2；后端确认提交 2/2；不认定设备成功。"
        let expected = ["en": "Backend submitted · result unconfirmed", "ja": "バックエンドが送信を確認・結果未確認", "ko": "백엔드 전송 확인 · 결과 미확인", "zh-Hant": "後端確認提交 · 結果未確認"]
        for (code, translated) in expected {
            defaults.set(code, forKey: "ui.languageMode")
            XCTAssertEqual(L10n.t(title), translated, code)
            XCTAssertFalse(L10n.t(detail).contains("后端"), code)
            XCTAssertFalse(L10n.t(detail).contains("已尝试"), code)
            XCTAssertTrue(L10n.t(detail).contains("2/2"), code)
        }
    }

    func testModelCalibrationCoreKeysDoNotFallBackToChinese() {
        let keys = ["模型校准", "布局槽位", "按槽位校准", "全部槽位已完成", "确认映射", "校准完成"]
        let original = UserDefaults.standard.string(forKey: LanguageStore.storageKey)
        defer { UserDefaults.standard.set(original, forKey: LanguageStore.storageKey) }
        for code in ["en", "zh-Hant", "ja", "ko"] {
            UserDefaults.standard.set(code, forKey: LanguageStore.storageKey)
            for key in keys {
                XCTAssertNotEqual(L10n.t(key), key, "\(code) missing model-calibration translation for \(key)")
            }
        }
    }

    func testLogWorkspaceCoreKeysDoNotFallBackToChinese() {
        let keys = [
            "日志抓取", "RLM 日志", "自动监控 Restore 开始", "开始采集", "停止采集",
            "实时日志预览", "自动滚动", "暂停预览", "复制预览",
            "历史日志分析", "导入历史 .log…", "保存原始日志", "丢弃本次日志",
            "导出 .log…", "导出本次证据包", "证据包另存为…", "取消导出",
            "原始日志导出", "证据包导出", "复制原始日志", "生成诊断附件",
            "封装 ZIP", "验证 ZIP", "当前阶段工作量无法可靠计算",
            "采集中（离线模拟）", "采集中（真实日志）", "已停止，等待保存",
            "证据包已生成并校验。", "导出已取消；原始日志保留。"
        ]
        let original = UserDefaults.standard.string(forKey: LanguageStore.storageKey)
        defer {
            if let original { UserDefaults.standard.set(original, forKey: LanguageStore.storageKey) }
            else { UserDefaults.standard.removeObject(forKey: LanguageStore.storageKey) }
        }
        for code in ["en", "zh-Hant", "ja", "ko"] {
            UserDefaults.standard.set(code, forKey: LanguageStore.storageKey)
            for key in keys {
                XCTAssertNotEqual(
                    L10n.t(key),
                    key,
                    "\(code) missing log-workspace translation for \(key)")
            }
        }
    }


    func testG3G4UnifiedRestoreKeysTranslateInAllSupportedLanguages() {
        let keys = [
            "设备最近结果", "导出原始日志…", "保存本次 Restore 原始日志",
            "只作用于下一次 Restore；关闭时不创建 raw/Staging 副本。",
            "固件准备完成，可启动此设备。",
            "固件准备完成，可启动此设备；另一台继续运行。",
            "当前无法启动此设备的 Restore", "设备 · 固件准备", "设备身份",
            "设备的固件草稿", "为此设备选择 IPSW…", "设备的日志策略",
            "原始日志按当前保存设置写入此任务自己的目录；本任务不启动独立 RLM 采集。",
            "开始此设备的 Restore…",
            "此设备拥有独立 ECID、端口、固件、进程、取消与结果；请确认后启动。",
            "另一台正在使用独立 RLM 日志，此设备将被拒绝启动。",
            "设备 · Restore 进行中", "设备与固件", "执行状态",
            "取消此设备的 Restore…",
            "为这台设备选择的固件只保存为独立草稿；另一台运行时也可手动启动，两台独立执行，不自动排队或重试。",
            "取消对象已变化，取消未执行。",
            "次任务引擎句柄已释放，取消未送达；请等待终态或使用强杀。",
            "正在取消次任务：已发送中断信号，等待进程退出…",
            "强杀对象已变化或尚未请求取消，强杀未执行。",
            "已对次任务发送强制结束信号。",
            "当前任务已结束或不可取消，取消未执行。",
            "取消已请求，正在等待进程退出…",
            "强杀不可用：任务已结束、未请求取消或进程已退出。",
            "次任务仍未退出，可使用强制结束。",
            "正在取消：已发送中断信号，等待进程退出…",
            "强制结束次任务…",
        ]
        let original = UserDefaults.standard.string(forKey: LanguageStore.storageKey)
        defer {
            if let original { UserDefaults.standard.set(original, forKey: LanguageStore.storageKey) }
            else { UserDefaults.standard.removeObject(forKey: LanguageStore.storageKey) }
        }
        for code in ["en", "zh-Hant", "ja", "ko"] {
            UserDefaults.standard.set(code, forKey: LanguageStore.storageKey)
            for key in keys {
                XCTAssertNotEqual(L10n.t(key), key,
                    "\(code) missing unified-restore translation for \(key)")
            }
        }
    }

    func testLanguageSwitchDoesNotChangeFeedbackSemantic() {
        let feedback = ControlFeedback(title: "恢复模式进行中", detail: "", tone: .working, semantic: .requestSent)
        XCTAssertEqual(feedback.semantic, .requestSent)
        UserDefaults.standard.set("en", forKey: LanguageStore.storageKey)
        XCTAssertEqual(feedback.semantic, .requestSent)
        UserDefaults.standard.set("zh-Hans", forKey: LanguageStore.storageKey)
    }

    func testConfiguratorResetSafetyKeysTranslateInAllSupportedLanguages() {
        let keys = [
            "安全深度重置 Configurator",
            "清理缓存并重启 Configurator",
            "只读盘点",
            "精确清理",
            "备份 Application Support",
            "置前当前窗口",
            "无匹配",
            "跳过",
        ]
        let original = UserDefaults.standard.string(forKey: LanguageStore.storageKey)
        defer {
            if let original { UserDefaults.standard.set(original, forKey: LanguageStore.storageKey) }
            else { UserDefaults.standard.removeObject(forKey: LanguageStore.storageKey) }
        }
        for code in ["en", "zh-Hant", "ja", "ko"] {
            UserDefaults.standard.set(code, forKey: LanguageStore.storageKey)
            for key in keys {
                XCTAssertNotEqual(
                    L10n.t(key),
                    key,
                    "\(code) missing Configurator safety translation for \(key)")
            }
        }
    }

    func testConfiguratorReadOnlyStorageKeysTranslateInAllLanguages() {
        let keys = [
            "Configurator 存储只读盘点",
            "仅扫描明确的 Configurator Group Container、App Container、用户缓存和临时目录；不扫描整个 /var/folders、IPSW、Blueprints、客户数据或未知目录。",
            "刷新只读盘点",
            "相关进程",
            "部分系统区域无法枚举；已知值不会显示为 0 B。",
            "等待只读盘点…",
            "清理 Configurator 数据",
            "待白名单核验授权",
            "本页只读。不会删除、移动或写入 Configurator 容器、缓存、Blueprints 或其他用户文件。",
            "已排除",
            "个 Reference Lab、Blueprints、IPSW 或未知类型条目。",
            "扫描完成",
            "部分权限受限",
            "部分可读",
            "扫描失败",
            "目录不存在",
            "权限受限，无法枚举内部占用",
            "已成功扫描 · 0 B",
            "内容大小：",
            "磁盘占用：",
            "运行中",
            "未运行",
            "未知",
            "磁盘",
            "已知至少",
        ]
        let original = UserDefaults.standard.string(
            forKey: LanguageStore.storageKey)
        defer {
            if let original {
                UserDefaults.standard.set(
                    original,
                    forKey: LanguageStore.storageKey)
            } else {
                UserDefaults.standard.removeObject(
                    forKey: LanguageStore.storageKey)
            }
        }
        for code in ["en", "zh-Hant", "ja", "ko"] {
            UserDefaults.standard.set(
                code,
                forKey: LanguageStore.storageKey)
            for key in keys {
                XCTAssertNotNil(
                    L10n.batch13[code]?[key],
                    "\(code) missing explicit Configurator storage translation for \(key)")
                XCTAssertFalse(
                    L10n.t(key).isEmpty,
                    "\(code) returned an empty Configurator storage translation for \(key)")
            }
        }
    }

    func testIdentityAndPanoramaKeysTranslateInAllSupportedLanguages() {
        let keys = [
            "A 型号未知",
            "身份冲突",
            "当前无身份证据",
            "识别状态",
            "设备类别",
            "机型标识符",
            "物理归属未证实",
            "原始 USB 拓扑",
            "物理端口待确认",
            "选中端口",
            "端口已连接 · 设备身份未读取",
            "Helper 已安装 · 调用未授权",
            "Helper 可用 · 签名授权通过",
            "同端口只读 USB 全景",
        ]
        let original = UserDefaults.standard.string(forKey: LanguageStore.storageKey)
        defer {
            if let original { UserDefaults.standard.set(original, forKey: LanguageStore.storageKey) }
            else { UserDefaults.standard.removeObject(forKey: LanguageStore.storageKey) }
        }
        for code in ["en", "zh-Hant", "ja", "ko"] {
            UserDefaults.standard.set(code, forKey: LanguageStore.storageKey)
            for key in keys {
                XCTAssertNotEqual(
                    L10n.t(key),
                    key,
                    "\(code) missing identity/panorama translation for \(key)")
            }
        }
    }

    func testUSBConnectionTimingKeysTranslateInAllSupportedLanguages() {
        let keys = [
            "USB 时序观察",
            "设备控制调用不可用",
            "接口与设备",
            "Mac DFU · 型号待确认",
            "Mac Recovery · 型号待确认",
            "Mac 已连接 · 型号待确认",
            "Mac 未知模式 · 型号待确认",
            "未知模式",
            "当前：",
            "次",
            "controller + PortNumber + RID + USB location 精确校准一致",
            "USB location 未获可信端口归属",
            "未检测到目标 Mac",
            "端口链路有连接；未枚举到目标设备",
            "当前没有目标设备",
            "当前观察未知",
            "USB 设备已连接 · 身份待识别",
            "当前未检测到目标设备",
            "观察不完整；缺失区间不计算精确次数",
            "复制当前口时序",
            "清零当前口统计",
            "最近 10 条真实出现/消失",
            "当前未见可归属于此口的 USB 设备",
            "最近 60 秒端口再出现：",
            "同机重枚举：未知",
            "最近 USB 系统通知：",
            "同模式再枚举",
            "模式改变",
            "未归属 USB 时序（最近 10 条）",
        ]
        let original = UserDefaults.standard.string(forKey: LanguageStore.storageKey)
        defer {
            if let original { UserDefaults.standard.set(original, forKey: LanguageStore.storageKey) }
            else { UserDefaults.standard.removeObject(forKey: LanguageStore.storageKey) }
        }
        for code in ["en", "zh-Hant", "ja", "ko"] {
            UserDefaults.standard.set(code, forKey: LanguageStore.storageKey)
            for key in keys {
                XCTAssertNotEqual(
                    L10n.t(key),
                    key,
                    "\(code) missing USB timing translation for \(key)")
            }
        }
    }

    func testFirmwareRestoreCoreKeysTranslateInAllSupportedLanguages() {
        let keys = [
            "固件与恢复",
            "Restore 目标",
            "本地 IPSW",
            "选择本地 IPSW…",
            "选择固件文件夹…",
            "确认擦除数据并恢复…",
            "当前任务",
            "整体进度：未知",
            "暂无恢复任务",
            "请求取消恢复",
            "强制结束无响应进程…",
            "打开本次原始日志目录",
            "确认抹除并恢复？",
            "抹除并恢复",
            "固件库",
            "刷新固件库",
            "恢复自动推荐",
            "校验完整 IPSW SHA-256…",
            "未选择固件来源",
            "系统自动推荐",
            "用户手动选择",
            "已验证恢复记录",
            "用户显式默认",
            "本地元数据推断",
            "需人工确认",
            "无法读取",
            "iCloud 未下载",
            "已确认 DFU，可继续准备 Restore",
            "操作端口：",
            "目标已选中；请选择本地 IPSW。",
            "准备此目标",
            "该物理端口已确认出现 DFU；尚无可唯一归属的 Restore 目标，请等待观察刷新。",
            "关闭提示",
            "端口身份待确认",
        ]
        let original = UserDefaults.standard.string(forKey: LanguageStore.storageKey)
        defer {
            if let original { UserDefaults.standard.set(original, forKey: LanguageStore.storageKey) }
            else { UserDefaults.standard.removeObject(forKey: LanguageStore.storageKey) }
        }
        for code in ["en", "zh-Hant", "ja", "ko"] {
            UserDefaults.standard.set(code, forKey: LanguageStore.storageKey)
            for key in keys {
                XCTAssertNotEqual(
                    L10n.t(key),
                    key,
                    "\(code) missing firmware/restore translation for \(key)")
            }
        }
    }

    /// UI-1：左栏遥测与状态药丸新增键必须四语齐备（不含 zh-Hans 源文）。
    func testUI1TelemetryKeysTranslateInAllSupportedLanguages() {
        let keys = ["未获取", "正常", "端口遥测", "只读"]
        let original = UserDefaults.standard.string(
            forKey: LanguageStore.storageKey)
        defer {
            if let original {
                UserDefaults.standard.set(
                    original,
                    forKey: LanguageStore.storageKey)
            } else {
                UserDefaults.standard.removeObject(
                    forKey: LanguageStore.storageKey)
            }
        }
        for code in ["en", "zh-Hant", "ja", "ko"] {
            UserDefaults.standard.set(
                code,
                forKey: LanguageStore.storageKey)
            for key in keys {
                XCTAssertNotEqual(
                    L10n.t(key),
                    key,
                    "\(code) missing UI-1 translation for \(key)")
            }
        }
    }

    /// UI-2：统一准备态新增文案必须四语齐备（不含 zh-Hans 源文）。
    func testUI2UnifiedPreparationKeysTranslateInAllSupportedLanguages() {
        let keys = [
            "当前生效固件", "手动选择 IPSW…", "搜索 IPSW…", "IPSW 文件",
            "版本 / Build", "兼容性", "来源", "手动选择", "机型默认",
            "全局默认", "上次选择", "开始 Restore…", "当前无法开始 Restore",
            "默认固件不可用", "请重新选择 IPSW，或恢复自动推荐。",
            "已有两个 Restore 任务在执行。", "兼容", "不兼容", "未验证",
            "有效", "无效", "固件库为空。", "没有匹配的 IPSW。",
            "Restore 会抹除目标 Mac 上的数据。本工具不会自动开始，也不会检测到设备后自动刷机。",
        ]
        let original = UserDefaults.standard.string(
            forKey: LanguageStore.storageKey)
        defer {
            if let original {
                UserDefaults.standard.set(
                    original, forKey: LanguageStore.storageKey)
            } else {
                UserDefaults.standard.removeObject(
                    forKey: LanguageStore.storageKey)
            }
        }
        for code in ["en", "zh-Hant", "ja", "ko"] {
            UserDefaults.standard.set(code, forKey: LanguageStore.storageKey)
            for key in keys {
                XCTAssertNotEqual(
                    L10n.t(key),
                    key,
                    "\(code) missing UI-2 translation for \(key)")
            }
        }
    }

    func testUI3UnifiedRunningKeysTranslateInAllSupportedLanguages() {
        let keys = [
            "实时日志预览",
            "cfgutil 内存尾部 · 非完整原始日志",
            "回到底部",
            "复制当前预览",
            "已复制当前预览",
            "仅展示有界内存尾部；完整原始日志请使用 Raw 保存/归档导出。",
            "任务详情",
            "复制完整 attempt UUID",
            "主任务",
            "第二任务",
            "正在取消",
            "进行中",
            "已执行",
            "强制结束…",
            "打开原始日志目录",
            "正在取消：已发送中断信号，等待进程退出…",
            "Restore 启动准备中；cfgutil 尚未确认运行。",
            "Restore 正在执行；取消入口保持可见。",
            "执行耗时",
            "失败阶段：",
            "未提供更多失败原因。",
            "取消已确认；任务已结束。",
            "底层未给出可判定的终态；请以原始日志与归档为准。",
            "任务已完成。",
            "本次未保存完整原始日志。",
            "正在写入原始证据与历史记录，导出暂不可用。",
            "返回准备",
            "当前没有可展示的 Restore 任务。",
            "取消 Restore…",
            "尚未启动",
            "原始日志说明",
            "正在整理原始日志，稍后可导出。",
            "任务已结束，请返回准备态确认后重新开始。",
            "兼容性未验证，缺少：",
            "；不能开始 Restore。",
            "兼容性未验证，不能开始 Restore；请检查固件与设备身份。",
            "Restore 未能启动，请检查目标设备与固件兼容性。",
            "目标已变化，未启动 Restore。",
            "正在扫描本地 IPSW…",
            "仅看报错",
            "尚未选择固件；请从下方固件库选择。",
            "参考上次成功",
            "同 ECID 同固件",
            "正在解压/校验固件，首次进度更新可能需要数分钟…",
            "清除失效默认",
            "查看全部",
            "命中报错",
            "终端预览",
            "在 Finder 中打开原始目录",
            "仅基于日志原文关键词归类，不替代实测诊断",
            "设为本机型默认",
            "设为全局默认",
            "在 Finder 中显示",
            "复制十六进制",
            "复制十进制",
            "复制失败摘要",
            "Restore 完成提示音",
            "近 1 分钟变化",
            "归属冲突",
            "异常 · 过流",
            "扫描完成。",
            "添加目录…",
            "重新扫描",
            "启动时自动扫描本机 IPSW",
            "已添加的固件目录",
            "添加固件文件夹…",
            "固件扫描已取消。",
            "Restore 进行中，自动固件扫描已延后。",
            "扫描完成（部分目录受权限或上限限制）。",
            "已移除固件目录；文件本身未删除。",
        ]
        let original = UserDefaults.standard.string(
            forKey: LanguageStore.storageKey)
        defer {
            if let original {
                UserDefaults.standard.set(
                    original, forKey: LanguageStore.storageKey)
            } else {
                UserDefaults.standard.removeObject(
                    forKey: LanguageStore.storageKey)
            }
        }
        for code in ["en", "zh-Hant", "ja", "ko"] {
            UserDefaults.standard.set(code, forKey: LanguageStore.storageKey)
            for key in keys {
                XCTAssertNotEqual(
                    L10n.t(key),
                    key,
                    "\(code) missing UI-3 translation for \(key)")
            }
        }
    }

    /// 深度诊断 Restore：深度模式入口、面板与会话新增文案必须四语齐备（不含 zh-Hans 源文）。
    func testDeepRestoreKeysTranslateInAllSupportedLanguages() {
        let keys = [
            "确认对当前这一个目标抹盘执行？",
            "抹盘并开始诊断",
            "目标已变化，确认失效，请重新核对后再试。",
            "当前没有可确认的唯一目标。",
            "该操作会抹除该设备上的全部数据，且本机无法中止底层恢复。",
            "深度诊断 Restore（仅抹盘）",
            "用于故障板深度诊断：通过独立签名子进程开启设备端文件日志，捕获完整 restore output。本版只开放抹盘 Restore，不提供 Revive。",
            "唯一目标设备",
            "未发现处于 DFU/恢复模式的设备。",
            "选择 IPSW…",
            "抹盘风险：该操作会擦除设备上的全部数据，无法撤销，且本机无法中止底层恢复。请先确认已备份并得到用户授权。",
            "我确认对该设备执行抹盘 Restore，并已知悉数据将被清除",
            "开始深度诊断 Restore…",
            "设备结果",
            "回调数",
            "打开证据目录",
            "导出证据副本",
            "导出失败，可重试；原始证据未被改动。",
            "已导出证据副本。",
            "成功（设备终态 Successful）",
            "失败（设备终态 Failed）",
            "未知（无设备终态）",
            "设备拓扑已变化，抹盘确认已失效，请重新核对。",
            "诊断进程正在运行。",
            "检出多台 DFU/恢复设备；深度模式只允许唯一目标。",
            "设备指纹不可用，已禁用开始。",
            "无法可靠取得设备 ECID，已禁用开始。",
            "请选择本地 IPSW 文件。",
            "所选 IPSW 不可用或不是有效的本地固件。",
            "需要勾选抹盘确认后才能开始。",
            "当前无法开始。",
            "需要再次确认对当前这一个目标抹盘执行。",
            "确认绑定的目标已变化，请重新确认。",
            "正在取得互斥并复核设备…",
            "检测到上一次诊断子进程仍在运行（PID ",
            "）；已拒绝开始。",
            "诊断所有者记录不可读；已拒接开始以防并发抹盘。",
            "已有刷机或诊断任务在进行中。",
            "无法取得刷机互斥：",
            "无法写入在制标记，已拒绝开始。",
            "检测到 Apple Configurator / cfgutil 恢复任务占用，已拒绝。",
            "复核失败：设备身份或数量已变化，确认已失效。",
            "前置条件不再成立。",
            "无法创建会话证据目录：",
            "诊断进程已启动；设备可能仍在恢复。",
            "子进程拒绝执行：",
            "停止诊断进程",
            "停止只会结束本机诊断进程；设备可能仍在恢复，请以子进程最终退出的设备结果为准。",
            "已请求停止诊断进程；等待进程退出，设备可能仍在恢复。",
            "设备已报告 Successful；诊断进程随后被停止，设备成功结果仍保留。",
            "设备已报告 Successful。",
            "设备已报告 Failed；诊断进程随后被停止，设备失败结果仍保留。",
            "设备已报告 Failed。",
            "已中断，设备结果未知。",
            "以独立签名子进程开启设备端文件日志，仅用于故障板定位；只开放抹盘 Restore。",
            "被动监听模式仍是默认入口；深度模式不会自动触发。",
        ]
        let original = UserDefaults.standard.string(forKey: LanguageStore.storageKey)
        defer {
            if let original {
                UserDefaults.standard.set(original, forKey: LanguageStore.storageKey)
            } else {
                UserDefaults.standard.removeObject(forKey: LanguageStore.storageKey)
            }
        }
        for code in ["en", "zh-Hant", "ja", "ko"] {
            UserDefaults.standard.set(code, forKey: LanguageStore.storageKey)
            for key in keys {
                XCTAssertNotEqual(
                    L10n.t(key),
                    key,
                    "\(code) missing deep-restore translation for \(key)")
            }
        }
    }

    /// Helper 授权失败诊断：headline/guidance 与「打开系统设置」按钮必须四语齐备（不含 zh-Hans 源文）。
    func testHelperAuthorizationLaunchFailureIsTranslated() {
        let keys = ["无法启动管理命令。",
                    "请确认 App 完整、未被子进程限制拦截，然后重试；仍失败请重新安装候选包。"]
        let original = UserDefaults.standard.string(forKey: "ui.languageMode")
        defer { UserDefaults.standard.set(original, forKey: "ui.languageMode") }
        for code in ["zh-Hant", "en", "ja", "ko"] {
            UserDefaults.standard.set(code, forKey: "ui.languageMode")
            for key in keys {
                XCTAssertNotEqual(L10n.t(key), key, "\(code) 缺少翻译: \(key)")
            }
        }
    }

    func testHelperAuthorizationKeysTranslateInAllSupportedLanguages() {
        let keys = [
            "App 正从只读的临时位置运行（App Translocation），系统不会弹出授权对话框。",
            "请把 App 拖到「应用程序」文件夹后再打开，然后重试安装 Helper。",
            "App 不在「应用程序」文件夹，部分 macOS 版本会拒绝安装特权 Helper。",
            "请把 App 移动到 /Applications 后重新打开，再执行安装。",
            "App 内缺少 Helper 管理脚本，安装命令无法执行。",
            "App 可能被裁剪或复制不完整；请使用完整的候选包重新安装。",
            "已取消管理员授权，管理命令未完成。",
            "需要安装或修复 Helper 时，请重新点击并在系统对话框中输入管理员密码。",
            "系统拒绝了本 App 的自动化（Apple Events）授权，因此不会出现密码框。",
            "请到「系统设置 → 隐私与安全性 → 自动化」允许本 App 控制「系统事件」，然后重试。",
            "系统安全策略拒绝了本次授权请求。",
            "请到「系统设置 → 隐私与安全性」检查自动化/App 管理授权，或在「登录项与扩展」中批准后重试。",
            "Helper 已登记，但仍需你在系统设置中批准。",
            "请到「系统设置 → 通用 → 登录项与扩展」批准本 App 的后台项，然后回到这里点「重新检测」。",
            "管理命令失败，未自动重试。",
            "请查看下方输出尾部；如为权限相关，请检查「系统设置 → 隐私与安全性」与「登录项与扩展」。",
            "等待系统授权超时，已停止等待。",
            "授权对话框可能被其它窗口遮挡或未出现。请先把 App 置于前台，确认「系统设置 → 隐私与安全性」允许后重试；本机不会在后台继续执行管理命令。",
            "已有管理操作进行中。",
            "正在请求系统授权，请在弹出的系统对话框中确认。",
            "Helper 授权失败", "好", "失败摘要：", "阶段：", "错误码：",
            "请等待当前操作结束；若长时间无响应，请回到本页重新检测。",
            "当前 Helper 状态不提供该管理动作。",
            "请先点「重新检测」让状态刷新，再选择可用动作。",
            "未配置命令执行器，无法执行管理命令。",
            "这是包装/测试构建的限制；请使用正式候选包。",
            "打开系统设置",
        ]
        let original = UserDefaults.standard.string(forKey: LanguageStore.storageKey)
        defer {
            if let original {
                UserDefaults.standard.set(original, forKey: LanguageStore.storageKey)
            } else {
                UserDefaults.standard.removeObject(forKey: LanguageStore.storageKey)
            }
        }
        for code in ["en", "zh-Hant", "ja", "ko"] {
            UserDefaults.standard.set(code, forKey: LanguageStore.storageKey)
            for key in keys {
                XCTAssertNotEqual(
                    L10n.t(key),
                    key,
                    "\(code) missing helper-authorization translation for \(key)")
            }
        }
    }

    /// Deep-R3：历史记录区、简报与异常退出说明新增文案必须四语齐备（不含 zh-Hans 源文）。
    func testDeepR3KeysTranslateInAllSupportedLanguages() {
        let keys = [
            "固件库暂无可用的本地 IPSW；请用下方按钮手动选择。",
            "请选择固件库中的 IPSW",
            "已自动继承「固件与恢复」界面当前选中的固件。",
            "深度诊断记录",
            "暂无深度诊断会话。深度诊断结束后会自动出现在这里。",
            "查看简报",
            "导出副本",
            "导出失败；原始证据未改动。",
            "已导出副本。",
            "诊断简报",
            "上一次诊断子进程可能尚在启动；已拒绝开始以防并发抹盘。",
            "已启动，正在等待设备终态（最长 ",
            " 秒）…",
            "原因：等待设备终态超时（未收到 Successful/Failed）。",
            "原因：诊断进程被停止（SIGTERM）。",
            "原因：前置校验拒绝，未发起 Restore。",
            "原因：框架或符号不可用。",
            "原因：子进程异常退出（可能有崩溃）。",
            "退出码：",
            "终态原因：",
            "最后回调：",
            "提示：真实抹盘 Restore 可能仍在设备上继续；请以设备实际状态为准，勿立即重试。",
        ]
        // 「 秒）…」的 zh-Hant 与 ja 和简体源文逐字节相同（「秒」与全角括号在三种文字里
        // 写法一致，这是正确的译法）；该片段只对 en/ko 断言差异，四种语言仍断言非空。
        let identicalInSomeLanguages: Set<String> = [" 秒）…"]
        let original = UserDefaults.standard.string(forKey: LanguageStore.storageKey)
        defer {
            if let original {
                UserDefaults.standard.set(original, forKey: LanguageStore.storageKey)
            } else {
                UserDefaults.standard.removeObject(forKey: LanguageStore.storageKey)
            }
        }
        for code in ["en", "ja", "ko"] {
            UserDefaults.standard.set(code, forKey: LanguageStore.storageKey)
            for key in keys where code != "ja" || !identicalInSomeLanguages.contains(key) {
                XCTAssertNotEqual(
                    L10n.t(key),
                    key,
                    "\(code) missing Deep-R3 translation for \(key)")
            }
        }
        UserDefaults.standard.set("zh-Hant", forKey: LanguageStore.storageKey)
        for key in keys where !identicalInSomeLanguages.contains(key) {
            XCTAssertNotEqual(
                L10n.t(key),
                key,
                "zh-Hant missing Deep-R3 translation for \(key)")
        }
        for code in ["zh-Hant", "en", "ja", "ko"] {
            UserDefaults.standard.set(code, forKey: LanguageStore.storageKey)
            for key in keys {
                XCTAssertFalse(
                    L10n.t(key).isEmpty,
                    "\(code) empty Deep-R3 translation for \(key)")
            }
        }
        // 「共 N 次」在调用点已把数字展开进 source；用实际形态断言动态计数标签。
        for code in ["zh-Hant", "en", "ja", "ko"] {
            UserDefaults.standard.set(code, forKey: LanguageStore.storageKey)
            XCTAssertNotEqual(
                L10n.t("共 12 次"),
                "共 12 次",
                "\(code) missing Deep-R3 session-count label")
        }
    }

    /// Deep-R4：导出面板反馈、进度/遥测、阶段文案与导出面板错误说明必须四语齐备。
    func testDeepR4KeysTranslateInAllSupportedLanguages() {
        let keys = [
            "已导出：",
            "导出位置：",
            "已运行 ",
            "枚举设备与前置校验",
            "已发起 Restore，等待框架解包与设备终态",
            "等待设备终态（框架解包/刷写中）",
            "正在停止诊断进程",
            "收尾并归档证据",
            "选择导出形式：独立文件夹，或单个 ZIP。默认位置为桌面，且不会覆盖原始会话目录。",
            "导出为文件夹…",
            "导出为 ZIP…",
            "导出到此文件夹",
            "选择导出位置（默认桌面）。会在其中新建一个独立文件夹。",
            "导出证据 ZIP",
            "导出未完成",
            "导出目标不能位于原始会话目录内；请选择桌面或其它位置。",
            "找不到会话目录，可能已被移动或删除。",
            "ZIP 打包失败（exit ",
            "）。",
            "复制失败：",
        ]
        // 「）。」是拼接片段：zh-Hant 与 ja 的全角句号、括号与简体源文逐字节相同
        // （两种文字里这就是正确写法）；只对 en/ko 断言差异，四种语言仍断言非空。
        let identicalInSomeLanguages: Set<String> = ["）。"]
        let original = UserDefaults.standard.string(forKey: LanguageStore.storageKey)
        defer {
            if let original {
                UserDefaults.standard.set(original, forKey: LanguageStore.storageKey)
            } else {
                UserDefaults.standard.removeObject(forKey: LanguageStore.storageKey)
            }
        }
        for code in ["en", "ja", "ko"] {
            UserDefaults.standard.set(code, forKey: LanguageStore.storageKey)
            for key in keys where code != "ja" || !identicalInSomeLanguages.contains(key) {
                XCTAssertNotEqual(
                    L10n.t(key),
                    key,
                    "\(code) missing Deep-R4 translation for \(key)")
            }
        }
        UserDefaults.standard.set("zh-Hant", forKey: LanguageStore.storageKey)
        for key in keys where !identicalInSomeLanguages.contains(key) {
            XCTAssertNotEqual(
                L10n.t(key),
                key,
                "zh-Hant missing Deep-R4 translation for \(key)")
        }
        for code in ["zh-Hant", "en", "ja", "ko"] {
            UserDefaults.standard.set(code, forKey: LanguageStore.storageKey)
            for key in keys {
                XCTAssertFalse(
                    L10n.t(key).isEmpty,
                    "\(code) empty Deep-R4 translation for \(key)")
            }
        }
    }

    func testDeepR51KeysTranslateInAllSupportedLanguages() {
        let keys = ["设备恢复中，无法中止",
                    "诊断所有者记录写入失败，已中止本次会话（未发起 Restore）。",
                    "证据写入不完整："]
        let original = UserDefaults.standard.string(forKey: "ui.languageMode")
        defer { UserDefaults.standard.set(original, forKey: "ui.languageMode") }
        for code in ["zh-Hant", "en", "ja", "ko"] {
            UserDefaults.standard.set(code, forKey: "ui.languageMode")
            for key in keys {
                XCTAssertNotEqual(L10n.t(key), key, "\(code) missing: \(key)")
            }
        }
    }

    func testR7FirstRunKeysTranslateInAllSupportedLanguages() {
        let keys = ["首次使用：安装并授权", "安装并授权", "安装完成，开始使用",
                    "需要安装组件并授权后才能使用完整功能。",
                    "需要在系统设置中批准一次。",
                    "已为你打开对应的系统设置页面。完成批准后切回本 App，会自动继续。"]
        let original = UserDefaults.standard.string(forKey: LanguageStore.storageKey)
        defer {
            if let original {
                UserDefaults.standard.set(original, forKey: LanguageStore.storageKey)
            } else {
                UserDefaults.standard.removeObject(forKey: LanguageStore.storageKey)
            }
        }
        for code in ["zh-Hant", "en", "ja", "ko"] {
            UserDefaults.standard.set(code, forKey: LanguageStore.storageKey)
            for key in keys {
                XCTAssertNotEqual(L10n.t(key), key, "\(code) missing: \(key)")
            }
        }
    }

    func testR72LegacyLifecycleKeysTranslate() {
        let keys = ["升级并授权", "修复并授权", "重新检测",
                    "检测到旧版组件，将原地升级。",
                    "检测到组件异常或残留，将修复后授权。",
                    "需要升级组件并授权后才能使用完整功能。",
                    "组件异常或残留，需要修复并授权后才能使用完整功能。"]
        let original = UserDefaults.standard.string(forKey: LanguageStore.storageKey)
        defer {
            if let original {
                UserDefaults.standard.set(original, forKey: LanguageStore.storageKey)
            } else {
                UserDefaults.standard.removeObject(forKey: LanguageStore.storageKey)
            }
        }
        for code in ["zh-Hant", "en", "ja", "ko"] {
            UserDefaults.standard.set(code, forKey: LanguageStore.storageKey)
            for key in keys {
                XCTAssertNotEqual(L10n.t(key), key, "\(code) missing: \(key)")
            }
        }
    }

    /// R11.24：DFU 第一阶段实验通道（默认关闭的 opt-in 通道）新增静态文案
    /// 必须四语齐备；关闭开关时这些文案不参与渲染，但仍需与其余界面一致。
    func testDFUExperimentChannelKeysTranslateInAllLanguages() {
        let keys = [
            "Arm 0（基线 1.5s）",
            "Arm 1（纯时序 2.3s）",
            "Arm 2（重启并进入 DFU · 实验）",
            "DFU 实验通道",
            "启用 DFU 第一阶段实验通道（Arm 0 / Arm 1 / Arm 2）",
            "实验通道已开启：左栏显示 Arm 0 / Arm 1 / Arm 2 菜单，普通「进入 DFU」保持不变。",
            "执行 Arm 2 实验？",
            "将先对当前选定端口执行 1 次真实重启（0x105）",
            "确认后：重启该端口 1 次 → 等待同口重连 → 最多发送 2 次 0x106 → 被动观察至多 15.0 秒。不会切换端口，也不会补第 3 枪。",
            "继续", "复制日志", "已复制", "已重连 · 即将发送 0x106",
            "Arm 2 需要显式授权后才会先发送 1 次重启（0x105）；本次未发送任何请求。",
            "本通道最多发送 2 次 0x106；固定目标端口，不换口、不广播、不补枪。",
            "重启请求（0x105）已发送；等待同一端口断连后重新枚举。不会换口、不会重复重启、不会广播。",
            "确认成功", "失败", "无法判定",
        ]
        let original = UserDefaults.standard.string(forKey: LanguageStore.storageKey)
        defer {
            if let original {
                UserDefaults.standard.set(original, forKey: LanguageStore.storageKey)
            } else {
                UserDefaults.standard.removeObject(forKey: LanguageStore.storageKey)
            }
        }
        for code in ["zh-Hant", "en", "ja", "ko"] {
            UserDefaults.standard.set(code, forKey: LanguageStore.storageKey)
            for key in keys {
                XCTAssertNotEqual(
                    L10n.t(key), key,
                    "\(code) missing DFU experiment translation for \(key)")
            }
        }
    }
}

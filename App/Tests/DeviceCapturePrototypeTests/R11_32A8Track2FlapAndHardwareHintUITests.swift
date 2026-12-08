import Foundation
import XCTest
@testable import DeviceCapturePrototype

/// R11.32A8 Track 2 行为回归：
/// - 英雄卡高频闪断告警纯投影（`>= 2 次/分` 可见、`< 2` 收敛、文案逐字）；
/// - 确认撤销原因（闪断重连 vs 目标变化/断开）冻结文案逐字；
/// - 快捷卡失败横幅的「端口 + ECID」严格归属（端口 A 失败不显示在端口 B、
///   同口换不同 ECID 后旧失败自动隐藏、用户关闭只影响本次那一任务）；
/// - 本轮新增冻结中文文案在 `en` / `ja` / `ko` / `zh-Hant` 四语均命中翻译、
///   不静默回落简体中文（Wave 2 补齐 `L10n.swift` 词条后转绿）。
///
/// 全部断言均为真实函数调用：不渲染窗口、不跑 IOKit、不发起任何设备命令，
/// 不依赖源码字符串扫描，也不含任何跳过用例。
final class R11_32A8Track2FlapAndHardwareHintUITests: XCTestCase {

    // MARK: - 夹具

    /// 语言模式是 `L10n.code()` 的唯一读取来源；每个用例后恢复原值。
    private func withLanguage(_ code: String, _ body: () -> Void) {
        let defaults = UserDefaults.standard
        let key = LanguageStore.storageKey
        let prior = defaults.object(forKey: key)
        defer {
            if let prior {
                defaults.set(prior, forKey: key)
            } else {
                defaults.removeObject(forKey: key)
            }
        }
        defaults.set(code, forKey: key)
        body()
    }

    private func makeTarget(
        portKey: String?,
        canonicalHex: String = "0012682E0CFB401E",
        connectionGeneration: UInt64 = 1
    ) -> RestoreTarget {
        RestoreTarget(
            ecid: 0x0012682E0CFB401E,
            canonicalHex: canonicalHex,
            productType: "Mac16,8",
            deviceClass: "j614sap",
            boardID: 0x04,
            chipID: 0x6040,
            locationID: "01100000",
            connectionGeneration: connectionGeneration,
            portKey: portKey,
            portDisplayName: "左侧下方",
            mode: .dfu,
            displayName: "Mac16,8",
            machineIdentifier: "Mac16,8")
    }

    private func makeTask(
        portKey: String? = "port-a",
        canonicalHex: String = "0012682E0CFB401E",
        outcome: RestoreOutcome = .failure,
        operation: RestoreOperation = .restore,
        connectionGeneration: UInt64 = 1
    ) -> RestoreTaskSnapshot {
        let start = Date(timeIntervalSince1970: 1_770_000_000)
        var lifecycle = RestoreLifecycleTimes(
            userConfirmed: RestoreLifecycleClock.now(wallTime: start))
        lifecycle.processLaunched = RestoreLifecycleClock.now(
            wallTime: start, systemUptime: 1_000)
        lifecycle.processExited = RestoreLifecycleClock.now(
            wallTime: start.addingTimeInterval(240),
            systemUptime: 1_240)
        var snapshot = RestoreTaskSnapshot(
            id: UUID(), attemptID: UUID(),
            target: makeTarget(
                portKey: portKey,
                canonicalHex: canonicalHex,
                connectionGeneration: connectionGeneration),
            ipswURL: URL(fileURLWithPath: "/tmp/UniversalMac_26.1_25B78_Restore.ipsw"),
            ipswIdentity: nil, firmwareLibraryEntryID: nil,
            buildManifestSHA256: "", wholeFileSHA256: nil,
            rawOutputDirectory: nil, metadata: nil,
            compatibility: HardwareCompatibility(
                status: .unverified, message: ""),
            operation: operation,
            rlmStatus: .notRequested, rlmOwnership: .notRequested,
            rlmFinalizedAt: nil, rlmDrainDurationSeconds: nil,
            rlmRawLogURL: nil,
            rawPersistencePolicy: RestoreRawPersistencePolicy(
                autoSaveDefault: false, saveThisRun: false,
                destinationDirectory: "", autoMonitorEnabled: false,
                spaceWarningThresholdBytes: nil, retentionPolicy: "none"),
            rawEvidenceStatus: .notRequested,
            lifecycle: lifecycle,
            attemptStage: .completed,
            userConfirmedAt: start, phase: .terminal,
            outcome: outcome)
        snapshot.finishedAt = start.addingTimeInterval(240)
        return snapshot
    }

    /// 本轮新增、由 Track 2 UI 渲染的冻结中文原文（Wave 2 据此补 L10n 四语，
    /// 键名与原文逐字一致；`%@` 为动态次数占位符）。
    private var r11_32A8FrozenCopy: [String] {
        [
            // 英雄卡高频闪断告警（模板；zh-Hans 渲染为
            // 「连接不稳定 · 近 1 分钟变化 N 次」）。
            PortFlapWarningPresentation.textTemplate,
            // 快捷卡失败结果条 + 撤销提示条按钮 / 文案。
            "上次恢复失败",
            "上次唤醒失败",
            "切深度诊断",
            "刷新目标并重试",
            QuickRestoreRevocationCopy.flappingDetailTemplate,
            QuickRestoreRevocationReason.flappingReconnect(
                recentChangesPerMinute: 2).bannerTitle,
            QuickRestoreRevocationReason.targetChangedOrDisconnected.bannerTitle,
            QuickRestoreRevocationReason.targetChangedOrDisconnected.bannerDetail,
            // 深诊「故障定位结论」4 行卡。
            "故障定位结论",
            "最后下发组件：",
            "总线与复位特征：",
            "已观察到重连回 Recovery",
            "未观察到重连回 Recovery",
            "建议排查顺序",
            "工程边界说明：",
        ]
    }

    // MARK: - 1. 英雄卡高频闪断告警：阈值 0 / 1 / 2 / 3 与文案

    func testFlapWarningPresentationThresholdsAndCopy() {
        // 0 / 1 次：不可见，且没有任何文案（恢复稳定自动收敛）。
        for count in [0, 1] {
            let hidden = PortFlapWarningPresentation.make(
                recentChangesPerMinute: count)
            XCTAssertFalse(hidden.isVisible, "\(count) 次/分不得显示闪断告警")
            XCTAssertNil(hidden.text, "\(count) 次/分不得产生文案")
            XCTAssertNil(hidden.localizedText, "不可见时渲染文案必须为 nil")
            XCTAssertEqual(hidden.recentChangesPerMinute, count)
        }
        // 负值（异常输入）同样必须不可见，绝不因负数绕过阈值。
        let negative = PortFlapWarningPresentation.make(
            recentChangesPerMinute: -1)
        XCTAssertFalse(negative.isVisible)
        XCTAssertNil(negative.text)

        // 2 / 3 次：可见，且文案与次数逐字一致。
        let two = PortFlapWarningPresentation.make(
            recentChangesPerMinute: 2)
        XCTAssertTrue(two.isVisible)
        XCTAssertEqual(two.text, "连接不稳定 · 近 1 分钟变化 2 次")
        let three = PortFlapWarningPresentation.make(
            recentChangesPerMinute: 3)
        XCTAssertTrue(three.isVisible)
        XCTAssertEqual(three.text, "连接不稳定 · 近 1 分钟变化 3 次")

        // 阈值常量与 Equatable 语义。
        XCTAssertEqual(
            PortFlapWarningPresentation.minimumVisibleChangesPerMinute, 2)
        XCTAssertEqual(
            two,
            PortFlapWarningPresentation.make(recentChangesPerMinute: 2))
        XCTAssertNotEqual(two, three)
        XCTAssertNotEqual(two, PortFlapWarningPresentation.make(
            recentChangesPerMinute: 1))

        // zh-Hans 渲染文案必须与冻结源串逐字一致。
        withLanguage("zh-Hans") {
            XCTAssertEqual(two.localizedText, two.text)
            XCTAssertEqual(three.localizedText, three.text)
        }
    }

    // MARK: - 2. 确认撤销原因：两分支冻结文案逐字

    func testQuickRestoreRevocationReasonCopy() {
        let flapping = QuickRestoreRevocationReason.flappingReconnect(
            recentChangesPerMinute: 2)
        XCTAssertEqual(
            flapping.bannerTitle, "该口刚发生闪断重连，确认已撤销")
        XCTAssertEqual(
            flapping.bannerDetail,
            "近 1 分钟连接变化 2 次，请先检查线材或接口接触，再点「刷新目标并重试」。")
        let otherCount = QuickRestoreRevocationReason.flappingReconnect(
            recentChangesPerMinute: 5)
        XCTAssertEqual(
            otherCount.bannerDetail,
            "近 1 分钟连接变化 5 次，请先检查线材或接口接触，再点「刷新目标并重试」。")

        let changed = QuickRestoreRevocationReason.targetChangedOrDisconnected
        XCTAssertEqual(
            changed.bannerTitle, "目标已变化或已断开，确认已撤销")
        XCTAssertEqual(
            changed.bannerDetail,
            "设备状态已更新或已更换目标，请核对当前设备后点「刷新目标并重试」。")

        // 两分支必须可区分（分类错误会让用户误判线材 / 换机）。
        XCTAssertNotEqual(flapping, changed)
        XCTAssertNotEqual(
            flapping,
            QuickRestoreRevocationReason.flappingReconnect(
                recentChangesPerMinute: 3))
        XCTAssertEqual(
            flapping,
            QuickRestoreRevocationReason.flappingReconnect(
                recentChangesPerMinute: 2))

        // zh-Hans 渲染入口必须与冻结正文逐字一致（模板格式化不丢字/不多字）。
        withLanguage("zh-Hans") {
            XCTAssertEqual(
                QuickRestoreRevocationCopy.titleText(for: flapping),
                flapping.bannerTitle)
            XCTAssertEqual(
                QuickRestoreRevocationCopy.detailText(for: flapping),
                flapping.bannerDetail)
            XCTAssertEqual(
                QuickRestoreRevocationCopy.detailText(for: otherCount),
                otherCount.bannerDetail)
            XCTAssertEqual(
                QuickRestoreRevocationCopy.titleText(for: changed),
                changed.bannerTitle)
            XCTAssertEqual(
                QuickRestoreRevocationCopy.detailText(for: changed),
                changed.bannerDetail)
        }
    }

    // MARK: - 3. 快捷卡失败横幅：端口 + ECID 严格归属（防串台）

    func testFailureBannerOwnershipIsPortAndECIDScoped() {
        let ecidA = "0012682E0CFB401E"
        let failedA = makeTask(
            portKey: "port-a", canonicalHex: ecidA, outcome: .failure)
        let deviceA = QuickRestoreFailureCurrentDevice(
            portKey: "port-a", ecid: ecidA)

        // 本口本机失败：命中。
        XCTAssertEqual(
            QuickRestoreFailureBannerPolicy.recentFailureTask(
                primary: failedA,
                secondary: nil,
                currentDevice: deviceA)?.id,
            failedA.id)

        // 端口 A 的失败绝不显示在端口 B（跨口串台 = P1）。
        XCTAssertNil(
            QuickRestoreFailureBannerPolicy.recentFailureTask(
                primary: failedA,
                secondary: nil,
                currentDevice: QuickRestoreFailureCurrentDevice(
                    portKey: "port-b", ecid: ecidA)),
            "端口 A 的失败不得跨到端口 B 显示")

        // 同口换不同 ECID 的机器：旧失败必须自动隐藏。
        XCTAssertNil(
            QuickRestoreFailureBannerPolicy.recentFailureTask(
                primary: failedA,
                secondary: nil,
                currentDevice: QuickRestoreFailureCurrentDevice(
                    portKey: "port-a",
                    ecid: "0000000000000002")),
            "同口换不同 ECID 后旧失败不得继续冒充当前设备")

        // 当前设备身份不可确认 / 端口未知：fail-closed，一律不显示。
        XCTAssertNil(QuickRestoreFailureBannerPolicy.recentFailureTask(
            primary: failedA, secondary: nil, currentDevice: nil))
        XCTAssertNil(QuickRestoreFailureBannerPolicy.recentFailureTask(
            primary: failedA,
            secondary: nil,
            currentDevice: QuickRestoreFailureCurrentDevice(
                portKey: "port-a", ecid: nil)))
        XCTAssertNil(QuickRestoreFailureBannerPolicy.recentFailureTask(
            primary: failedA,
            secondary: nil,
            currentDevice: QuickRestoreFailureCurrentDevice(
                portKey: "  ", ecid: ecidA)))
        // 任务本身没有端口键（旧记录）：不能猜测归属。
        XCTAssertNil(QuickRestoreFailureBannerPolicy.recentFailureTask(
            primary: makeTask(portKey: nil, outcome: .failure),
            secondary: nil,
            currentDevice: deviceA))

        // 只有 `outcome == .failure` 才进入失败横幅。
        for outcome in [RestoreOutcome.success, .canceled, .unknown] {
            XCTAssertNil(
                QuickRestoreFailureBannerPolicy.recentFailureTask(
                    primary: makeTask(
                        portKey: "port-a",
                        canonicalHex: ecidA,
                        outcome: outcome),
                    secondary: nil,
                    currentDevice: deviceA),
                "\(outcome.rawValue) 终态不得进入失败横幅")
        }

        // ECID 大小写不敏感（同一台机器的规范化差异不得导致横幅消失）。
        XCTAssertNotNil(
            QuickRestoreFailureBannerPolicy.recentFailureTask(
                primary: makeTask(
                    portKey: "port-a",
                    canonicalHex: "0012682e0cfb401e",
                    outcome: .failure),
                secondary: nil,
                currentDevice: deviceA))

        // 同口同机闪断重连（连接代次自增）后，旧失败仍属于本机，不得消失——
        // 这正是 2006 断连回来核对卡点的场景；只有换机（ECID 变化）才隐藏。
        XCTAssertNotNil(
            QuickRestoreFailureBannerPolicy.recentFailureTask(
                primary: makeTask(
                    portKey: "port-a",
                    canonicalHex: ecidA,
                    outcome: .failure,
                    connectionGeneration: 7),
                secondary: nil,
                currentDevice: deviceA),
            "同口同机闪断重连后旧失败必须仍可见")

        // 主任务无失败时，第二任务的失败终态仍可在同口同机命中。
        let failedSecondary = makeTask(
            portKey: "port-a", canonicalHex: ecidA, outcome: .failure)
        let successPrimary = makeTask(
            portKey: "port-a", canonicalHex: ecidA, outcome: .success)
        XCTAssertEqual(
            QuickRestoreFailureBannerPolicy.recentFailureTask(
                primary: successPrimary,
                secondary: failedSecondary,
                currentDevice: deviceA)?.id,
            failedSecondary.id)
    }

    func testFailureBannerDismissAndPresentationCopy() {
        let ecidA = "0012682E0CFB401E"
        let failed = makeTask(
            portKey: "port-a", canonicalHex: ecidA, outcome: .failure)
        let deviceA = QuickRestoreFailureCurrentDevice(
            portKey: "port-a", ecid: ecidA)

        // 未关闭：可渲染，标题按操作类型区分。
        let presentation = QuickRestoreFailureBannerPolicy.bannerPresentation(
            primary: failed,
            secondary: nil,
            currentDevice: deviceA,
            dismissedTaskID: nil)
        XCTAssertEqual(presentation?.taskID, failed.id)
        XCTAssertEqual(presentation?.titleText, "上次恢复失败")

        let reviveFailed = makeTask(
            portKey: "port-a",
            canonicalHex: ecidA,
            outcome: .failure,
            operation: .revive)
        XCTAssertEqual(
            QuickRestoreFailureBannerPolicy.bannerPresentation(
                primary: reviveFailed,
                secondary: nil,
                currentDevice: deviceA,
                dismissedTaskID: nil)?.titleText,
            "上次唤醒失败")

        // 本次用户关闭该任务：只收起这一条，不删历史、不影响其它任务。
        XCTAssertNil(
            QuickRestoreFailureBannerPolicy.bannerPresentation(
                primary: failed,
                secondary: nil,
                currentDevice: deviceA,
                dismissedTaskID: failed.id),
            "用户已关闭的失败横幅不得再次弹出")
        XCTAssertNotNil(
            QuickRestoreFailureBannerPolicy.bannerPresentation(
                primary: failed,
                secondary: nil,
                currentDevice: deviceA,
                dismissedTaskID: UUID()),
            "关闭其它任务不得误伤本条失败横幅")

        // 换口 / 换机时即使未关闭也不得显示（与归属判定同口径）。
        XCTAssertNil(
            QuickRestoreFailureBannerPolicy.bannerPresentation(
                primary: failed,
                secondary: nil,
                currentDevice: QuickRestoreFailureCurrentDevice(
                    portKey: "port-b", ecid: ecidA),
                dismissedTaskID: nil))
    }

    // MARK: - 4. 本轮新增冻结中文：四语非回退

    /// `L10n.t` 对缺失键回退中文源串，因此 en / ja / ko / zh-Hant 下
    /// `!= source` 即「命中翻译且未静默回落简体」。zh-Hans 必须原样返回。
    func testR11_32A8FrozenChineseCopyTranslatesInAllLanguages() {
        for code in ["en", "ja", "ko", "zh-Hant"] {
            withLanguage(code) {
                for source in r11_32A8FrozenCopy {
                    XCTAssertNotEqual(
                        L10n.t(source), source,
                        "\(code) 下本轮新增冻结文案静默回落简体中文：\(source)")
                }
                // 动态文案（次数由 `%@` 模板填入）在四语下也必须离开简体中文。
                let flap = PortFlapWarningPresentation.make(
                    recentChangesPerMinute: 2)
                XCTAssertNotEqual(
                    flap.localizedText, flap.text,
                    "\(code) 下英雄卡闪断文案未翻译")
                let flapping = QuickRestoreRevocationReason.flappingReconnect(
                    recentChangesPerMinute: 2)
                XCTAssertNotEqual(
                    QuickRestoreRevocationCopy.detailText(for: flapping),
                    flapping.bannerDetail,
                    "\(code) 下闪断撤销详情未翻译")
            }
        }

        withLanguage("zh-Hans") {
            for source in r11_32A8FrozenCopy {
                XCTAssertEqual(
                    L10n.t(source), source,
                    "zh-Hans 必须原样返回源串：\(source)")
            }
            let flap = PortFlapWarningPresentation.make(
                recentChangesPerMinute: 2)
            XCTAssertEqual(flap.localizedText, flap.text)
            let flapping = QuickRestoreRevocationReason.flappingReconnect(
                recentChangesPerMinute: 2)
            XCTAssertEqual(
                QuickRestoreRevocationCopy.detailText(for: flapping),
                flapping.bannerDetail)
        }
    }

    // MARK: - 5. Track 1 诊断投影中由 Track 2 UI 渲染的静态冻结文案：四语非回退

    /// Track 2 的快捷卡 2 行提示与深诊 4 行卡会原样渲染 Track 1
    /// `RestoreFailureHardwareDiagnosis` 的静态字段。这里用**真实 analyze 调用**
    /// 取回这些字段（不硬编码 Track 1 文案），断言四语均命中翻译、不回落简体。
    ///
    /// 动态拼接字段（`quickHeadline` / `busBehaviorSummary`）由 Wave 2 以替换
    /// token 方式补齐，另见交付报告清单；本用例只钉静态键，保证可转绿。
    func testTrack1DiagnosisRenderedStaticCopyTranslatesInAllLanguages() throws {
        let lines = [
            "[15:31:02.1010] Sending firmware (1 of 12) Ap,RestoreDCP1_t600xdcp_restore.img4",
            "[15:31:03.2200] Sending firmware (2 of 12) Ap,RestoreDCP2_t600xdcp_restore.img4",
            "[15:31:04.5300] libusbrestore error:2006",
            "[15:31:04.5330] 0xe00002ed (kIOReturnNotResponding): device did not respond",
            "[15:31:07.9000] Recovery mode device connected",
        ]
        let diagnosis = try XCTUnwrap(
            RestoreFailureHardwareDiagnosis.analyze(
                logLines: lines,
                failureText: ""),
            "A2442 2006 日志必须命中硬件卡点诊断")
        XCTAssertEqual(diagnosis.subsystem, .displayCoprocessor)
        XCTAssertTrue(diagnosis.reconnectedToRecovery)

        var staticCopy: [String] = [
            diagnosis.subsystemTitle,
            diagnosis.quickActionHint,
            diagnosis.confidenceBoundaryNote,
        ]
        staticCopy.append(contentsOf: diagnosis.deepTroubleshootingSteps)
        XCTAssertFalse(staticCopy.isEmpty)

        for code in ["en", "ja", "ko", "zh-Hant"] {
            withLanguage(code) {
                for source in staticCopy {
                    XCTAssertNotEqual(
                        L10n.t(source), source,
                        "\(code) 下 Track 1 诊断静态文案静默回落简体：\(source)")
                }
            }
        }
        withLanguage("zh-Hans") {
            for source in staticCopy {
                XCTAssertEqual(
                    L10n.t(source), source,
                    "zh-Hans 必须原样返回源串：\(source)")
            }
        }
    }
}

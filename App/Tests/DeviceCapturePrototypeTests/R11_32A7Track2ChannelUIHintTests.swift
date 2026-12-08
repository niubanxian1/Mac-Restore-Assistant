import Foundation
import XCTest
@testable import DeviceCapturePrototype

/// R11.32A7 Track 2 行为回归：英雄卡纯 CC / 主动线提示的展示接线、
/// Intel + T2 快捷恢复卡固件绑定与只读 bridgeOS 投影、主页 T2 快捷恢复
/// 联网路由，以及本轮新增冻结中文文案的四语非回退。
///
/// 全部断言均为纯投影 / 纯状态机 / 真实函数调用：不渲染窗口、不跑 IOKit、
/// 不发起任何设备命令，也不依赖源码字符串扫描。
final class R11_32A7Track2ChannelUIHintTests: XCTestCase {

    // MARK: - 夹具

    /// 本轮新增、由 Track 2 UI 渲染的冻结中文原文（Wave 2 据此补 L10n 四语，
    /// 键名与原文逐字一致；测试只消费翻译结果）。
    private let r11_32A7FrozenCopy = [
        "主动线",
        "当前主动雷雳线仅激活 CC、未拉起 USB2，若已触发 DFU 请拔插一次或换用普通被动 USB-C 数据线。",
        "当前线缆仅激活 CC、未拉起 USB2（常见于雷雳 3/4/5 线或纯充电线），若已触发 DFU 请拔插一次或换用普通被动 USB-C 数据线。",
        "当前有任务在运行，T2 联网恢复暂不支持并行",
    ]

    private func makeTarget(
        portKey: String = "port-a",
        canonicalHex: String = "0012682E0CFB401E",
        productType: String? = "MacBookPro15,1",
        deviceClass: String? = "j680ap",
        boardID: Int? = 0x04,
        chipID: Int? = 0x8012,
        connectionGeneration: UInt64 = 1,
        mode: ObservedDeviceMode = .dfu
    ) -> RestoreTarget {
        RestoreTarget(
            ecid: 0x0012682E0CFB401E,
            canonicalHex: canonicalHex,
            productType: productType,
            deviceClass: deviceClass,
            boardID: boardID,
            chipID: chipID,
            locationID: "01100000",
            connectionGeneration: connectionGeneration,
            portKey: portKey,
            portDisplayName: "左侧下方",
            mode: mode,
            displayName: productType ?? "MacBookPro15,1")
    }

    private func makeFirmwareEntry(_ fileName: String) -> FirmwareLibraryEntry {
        FirmwareLibraryEntry(
            id: UUID(),
            url: URL(fileURLWithPath: "/tmp/" + fileName),
            state: .available,
            addedAt: Date(timeIntervalSince1970: 1_770_000_000),
            lastSeenAt: Date(timeIntervalSince1970: 1_770_000_000),
            fileIdentity: nil,
            metadata: nil,
            validity: .unverified,
            errorMessage: nil,
            wholeFileSHA256: nil,
            duplicateEntryIDs: [],
            accessState: nil)
    }

    private func makeIdentity(path: String) -> IPSWFileIdentity {
        IPSWFileIdentity(
            canonicalRealpath: path,
            dev: 1,
            ino: 2,
            sizeBytes: 3,
            mtimeNs: 4,
            ctimeNs: 5,
            buildManifestSHA256: "test-manifest-sha256")
    }

    private func makeDraft(
        fileName: String = "iBridge2,7_26.1_25B78_Restore.ipsw",
        ecid: String = "0012682E0CFB401E",
        connectionGeneration: UInt64 = 1,
        withIdentity: Bool = true,
        validity: IPSWFileValidity = .valid,
        compatibility: HardwareCompatibility = HardwareCompatibility(
            status: .compatible, message: ""),
        invalidation: RestoreFirmwareDraftInvalidation? = nil
    ) -> RestoreFirmwareDraft {
        let url = URL(fileURLWithPath: "/tmp/" + fileName)
        return RestoreFirmwareDraft(
            id: UUID(),
            stablePortKey: "port-a",
            deviceECID: ecid,
            connectionGeneration: connectionGeneration,
            locationID: "01100000",
            deviceDisplayName: "MacBookPro15,1",
            ipswURL: url,
            libraryEntryID: nil,
            fileIdentity: withIdentity ? makeIdentity(path: url.path) : nil,
            productVersion: "26.1",
            productBuild: "25B78",
            validity: validity,
            compatibility: compatibility,
            createdAt: Date(timeIntervalSince1970: 1_770_000_000),
            updatedAt: Date(timeIntervalSince1970: 1_770_000_000),
            invalidation: invalidation)
    }

    // MARK: - 1. 快捷卡固件绑定：T2 拒绝 UniversalMac，非 T2 与现网一致

    func testFirmwareBindingRejectsUniversalMacOnlyForT2Target() {
        let target = makeTarget()
        let universal = makeFirmwareEntry(
            "UniversalMac_26.1_25B78_Restore.ipsw")
        let bridge = makeFirmwareEntry(
            "iBridge2,7_26.1_25B78_Restore.ipsw")

        // T2 目标 + UniversalMac 草稿 → 必须 nil（界面固定展示在线 bridgeOS）。
        XCTAssertNil(
            PortQuickRestoreFirmwareBinding.entry(
                target: target,
                draftIPSWURL: universal.url,
                entries: [universal],
                targetIsT2: true),
            "T2 目标绝不允许把 UniversalMac_* 固件绑定为本地草稿")

        // 同一草稿在非 T2 目标（默认参数与显式 false）仍正常返回。
        XCTAssertEqual(
            PortQuickRestoreFirmwareBinding.entry(
                target: target,
                draftIPSWURL: universal.url,
                entries: [universal])?.url,
            universal.url,
            "默认参数必须保持既有非 T2 行为")
        XCTAssertEqual(
            PortQuickRestoreFirmwareBinding.entry(
                target: target,
                draftIPSWURL: universal.url,
                entries: [universal],
                targetIsT2: false)?.url,
            universal.url,
            "显式非 T2 目标行为不得改变")

        // T2 目标 + 本地 iBridge 草稿 → 正常返回（本地池非空时可用）。
        XCTAssertEqual(
            PortQuickRestoreFirmwareBinding.entry(
                target: target,
                draftIPSWURL: bridge.url,
                entries: [bridge],
                targetIsT2: true)?.url,
            bridge.url,
            "T2 的本地 iBridge 草稿必须正常绑定")

        // 无目标 / 无草稿：保持既有 nil 语义，绝不全局兜底。
        XCTAssertNil(
            PortQuickRestoreFirmwareBinding.entry(
                target: nil,
                draftIPSWURL: bridge.url,
                entries: [bridge],
                targetIsT2: true))
        XCTAssertNil(
            PortQuickRestoreFirmwareBinding.entry(
                target: target,
                draftIPSWURL: nil,
                entries: [bridge],
                targetIsT2: true))
        // 草稿 URL 不在条目列表中 → 仍然 nil。
        XCTAssertNil(
            PortQuickRestoreFirmwareBinding.entry(
                target: target,
                draftIPSWURL: universal.url,
                entries: [bridge],
                targetIsT2: false))
    }

    // MARK: - 2. T2 固件菜单纯投影：全分支

    func testT2FirmwareMenuPresentationCoversAllBranches() {
        // T2 + 空池：禁用菜单、隐藏箭头、隐藏预热徽章（只读在线 bridgeOS）。
        let t2Empty = T2FirmwareMenuPresentation.make(
            isT2Target: true, visibleFirmwareEntryCount: 0)
        XCTAssertTrue(t2Empty.isDisabled)
        XCTAssertFalse(t2Empty.isChevronVisible)
        XCTAssertFalse(t2Empty.isPrewarmVisible)

        // T2 + 本地 iBridge 池：可用、显示箭头、显示预热徽章。
        let t2Local = T2FirmwareMenuPresentation.make(
            isT2Target: true, visibleFirmwareEntryCount: 1)
        XCTAssertFalse(t2Local.isDisabled)
        XCTAssertTrue(t2Local.isChevronVisible)
        XCTAssertTrue(t2Local.isPrewarmVisible)

        // 非 T2 + 空池：与现网一致（投影不因空池禁用；禁用只来自无目标/运行中）。
        let appleSiliconEmpty = T2FirmwareMenuPresentation.make(
            isT2Target: false, visibleFirmwareEntryCount: 0)
        XCTAssertFalse(appleSiliconEmpty.isDisabled)
        XCTAssertTrue(appleSiliconEmpty.isChevronVisible)
        XCTAssertTrue(appleSiliconEmpty.isPrewarmVisible)

        // 非 T2 + 多个条目：与现网一致。
        let appleSiliconFilled = T2FirmwareMenuPresentation.make(
            isT2Target: false, visibleFirmwareEntryCount: 2)
        XCTAssertFalse(appleSiliconFilled.isDisabled)
        XCTAssertTrue(appleSiliconFilled.isChevronVisible)
        XCTAssertTrue(appleSiliconFilled.isPrewarmVisible)

        // 等值语义：只有三个布尔字段参与投影。
        XCTAssertEqual(
            t2Empty,
            T2FirmwareMenuPresentation.make(
                isT2Target: true, visibleFirmwareEntryCount: 0))
        XCTAssertNotEqual(t2Empty, t2Local)
    }

    // MARK: - 3. 主页 T2 快捷恢复路由：全分支

    func testQuickRestoreRoutePolicyCoversAllBranches() {
        let t2 = makeTarget()
        let appleSilicon = makeTarget(
            productType: "Mac16,8",
            deviceClass: "j614sap",
            boardID: 0x04,
            chipID: 0x6040)

        // T2 无合法本地 BridgeOS 草稿 → 联网路径。
        XCTAssertEqual(
            QuickRestoreRoutePolicy.route(
                target: t2, hasValidLocalBridgeOSDraft: false),
            .t2Online)
        // T2 有合法本地 iBridge 草稿 → 保持原本地 IPSW 冻结确认路径。
        XCTAssertEqual(
            QuickRestoreRoutePolicy.route(
                target: t2, hasValidLocalBridgeOSDraft: true),
            .localIPSW)
        // Apple Silicon 任何情况 → 本地 IPSW 路径。
        XCTAssertEqual(
            QuickRestoreRoutePolicy.route(
                target: appleSilicon, hasValidLocalBridgeOSDraft: false),
            .localIPSW)
        XCTAssertEqual(
            QuickRestoreRoutePolicy.route(
                target: appleSilicon, hasValidLocalBridgeOSDraft: true),
            .localIPSW)
        // 无目标 → 本地 IPSW 路径（由调用方先 toast 拒绝，路由本身不猜）。
        XCTAssertEqual(
            QuickRestoreRoutePolicy.route(
                target: nil, hasValidLocalBridgeOSDraft: false),
            .localIPSW)
        XCTAssertEqual(
            QuickRestoreRoutePolicy.route(
                target: nil, hasValidLocalBridgeOSDraft: true),
            .localIPSW)
        // T2 判定只看 CPID，不依赖机型字符串是否可解析。
        let t2WithoutIdentity = makeTarget(
            productType: nil, deviceClass: nil, boardID: nil)
        XCTAssertEqual(
            QuickRestoreRoutePolicy.route(
                target: t2WithoutIdentity, hasValidLocalBridgeOSDraft: false),
            .t2Online)
    }

    // MARK: - 4. 「合法本地 BridgeOS/iBridge 草稿」判定

    func testLocalBridgeOSDraftValidationOnlyAcceptsValidT2IBridge() {
        let t2 = makeTarget()

        // 合法 T2 本地 iBridge 草稿：同 ECID + 文件身份 + 有效 + 兼容。
        XCTAssertTrue(
            QuickRestoreRoutePolicy.hasValidLocalBridgeOSDraft(
                target: t2, draft: makeDraft()),
            "同机、已校验的 iBridge 草稿必须保留本地 IPSW 路径")

        // UniversalMac（Apple Silicon 固件）不是合法本地 BridgeOS。
        XCTAssertFalse(
            QuickRestoreRoutePolicy.hasValidLocalBridgeOSDraft(
                target: t2,
                draft: makeDraft(
                    fileName: "UniversalMac_26.1_25B78_Restore.ipsw")))
        // 换机（ECID 不一致）不得劫持。
        XCTAssertFalse(
            QuickRestoreRoutePolicy.hasValidLocalBridgeOSDraft(
                target: t2,
                draft: makeDraft(ecid: "00008103-001D39003660801E")))
        // 已失效草稿不得走本地路径。
        XCTAssertFalse(
            QuickRestoreRoutePolicy.hasValidLocalBridgeOSDraft(
                target: t2,
                draft: makeDraft(invalidation: .fileChanged)))
        // 无冻结文件身份（未校验）不得冒充合法草稿。
        XCTAssertFalse(
            QuickRestoreRoutePolicy.hasValidLocalBridgeOSDraft(
                target: t2, draft: makeDraft(withIdentity: false)))
        // 无效固件 / 明确不兼容固件不得走本地路径。
        XCTAssertFalse(
            QuickRestoreRoutePolicy.hasValidLocalBridgeOSDraft(
                target: t2, draft: makeDraft(validity: .invalid)))
        XCTAssertFalse(
            QuickRestoreRoutePolicy.hasValidLocalBridgeOSDraft(
                target: t2,
                draft: makeDraft(compatibility: HardwareCompatibility(
                    status: .incompatible, message: "CPU 不兼容"))))
        // Apple Silicon 目标即使草稿是 iBridge 也不走「T2 本地」语义。
        let appleSilicon = makeTarget(
            productType: "Mac16,8", deviceClass: "j614sap", chipID: 0x6040)
        XCTAssertFalse(
            QuickRestoreRoutePolicy.hasValidLocalBridgeOSDraft(
                target: appleSilicon, draft: makeDraft()))
        // 无目标 / 无草稿。
        XCTAssertFalse(
            QuickRestoreRoutePolicy.hasValidLocalBridgeOSDraft(
                target: nil, draft: makeDraft()))
        XCTAssertFalse(
            QuickRestoreRoutePolicy.hasValidLocalBridgeOSDraft(
                target: t2, draft: nil))
    }

    // MARK: - 4b. 「主选本地 BridgeOS IPSW」判定（合同 §三.3 括号分支）

    func testMainSelectedBridgeOSIPSWValidationOnlyAcceptsT2IBridge() {
        let t2 = makeTarget()
        let bridgeURL = URL(
            fileURLWithPath: "/tmp/iBridge2,7_26.1_25B78_Restore.ipsw")
        let universalURL = URL(
            fileURLWithPath: "/tmp/UniversalMac_26.1_25B78_Restore.ipsw")
        let identity = makeIdentity(path: bridgeURL.path)

        // T2 主选目标 + 已校验 iBridge 主选固件 → 合法本地路径。
        XCTAssertTrue(
            QuickRestoreRoutePolicy.hasValidMainSelectedBridgeOSIPSW(
                target: t2,
                isMainSelectedTarget: true,
                firmwareURL: bridgeURL,
                fileIdentity: identity))
        // 不是主任务选中目标时，freezeRestoreConfirmation 不会读全局固件。
        XCTAssertFalse(
            QuickRestoreRoutePolicy.hasValidMainSelectedBridgeOSIPSW(
                target: t2,
                isMainSelectedTarget: false,
                firmwareURL: bridgeURL,
                fileIdentity: identity))
        // UniversalMac（Apple Silicon）主选固件不是合法本地 BridgeOS。
        XCTAssertFalse(
            QuickRestoreRoutePolicy.hasValidMainSelectedBridgeOSIPSW(
                target: t2,
                isMainSelectedTarget: true,
                firmwareURL: universalURL,
                fileIdentity: makeIdentity(path: universalURL.path)))
        // 无冻结文件身份（未校验）/ 无主选固件。
        XCTAssertFalse(
            QuickRestoreRoutePolicy.hasValidMainSelectedBridgeOSIPSW(
                target: t2,
                isMainSelectedTarget: true,
                firmwareURL: bridgeURL,
                fileIdentity: nil))
        XCTAssertFalse(
            QuickRestoreRoutePolicy.hasValidMainSelectedBridgeOSIPSW(
                target: t2,
                isMainSelectedTarget: true,
                firmwareURL: nil,
                fileIdentity: identity))
        // 非 T2 目标不适用「T2 本地 BridgeOS」语义。
        let appleSilicon = makeTarget(
            productType: "Mac16,8", deviceClass: "j614sap", chipID: 0x6040)
        XCTAssertFalse(
            QuickRestoreRoutePolicy.hasValidMainSelectedBridgeOSIPSW(
                target: appleSilicon,
                isMainSelectedTarget: true,
                firmwareURL: bridgeURL,
                fileIdentity: identity))
        XCTAssertFalse(
            QuickRestoreRoutePolicy.hasValidMainSelectedBridgeOSIPSW(
                target: nil,
                isMainSelectedTarget: true,
                firmwareURL: bridgeURL,
                fileIdentity: identity))
    }

    // MARK: - 5. 本轮新增冻结中文文案：四语非回退

    /// `L10n.t` 对缺失键回退中文源串，因此 en / ja / ko / zh-Hant 下
    /// `!= source` 即「命中翻译且未静默回落简体」。zh-Hans 必须原样返回。
    func testR11_32A7FrozenChineseCopyTranslatesInAllLanguages() {
        let defaults = UserDefaults.standard
        let prior = defaults.object(forKey: "ui.languageMode")
        defer {
            if let prior {
                defaults.set(prior, forKey: "ui.languageMode")
            } else {
                defaults.removeObject(forKey: "ui.languageMode")
            }
        }

        for code in ["en", "ja", "ko", "zh-Hant"] {
            defaults.set(code, forKey: "ui.languageMode")
            for source in r11_32A7FrozenCopy {
                XCTAssertNotEqual(
                    L10n.t(source), source,
                    "\(code) 下本轮新增冻结文案静默回落简体中文：\(source)")
            }
        }

        defaults.set("zh-Hans", forKey: "ui.languageMode")
        for source in r11_32A7FrozenCopy {
            XCTAssertEqual(
                L10n.t(source), source,
                "zh-Hans 必须原样返回源串：\(source)")
        }
    }
}

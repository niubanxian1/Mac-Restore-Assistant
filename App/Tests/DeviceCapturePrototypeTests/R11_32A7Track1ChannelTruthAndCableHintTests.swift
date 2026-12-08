import Foundation
import RestoreLogEngine
import XCTest
@testable import DeviceCapturePrototype

/// R11.32A7（Track 1）：四路通道灯真相修复、纯 CC 线缆引导与 T2 草稿跨平台拦截。
///
/// 覆盖合同 §二.1 / §二.2 / §二.3 / §二.5：
/// - `TransportsActive` 已提供时 `usb2`/`usb3` 严格只认真值数组（禁止跨分支
///   `superSpeedActive` 反推），`.notProvided` 保留旧兜底推断；
/// - 雷雳通道 `CIO` 令牌识别；
/// - `PortCableTransportHint.evaluate` 双源并集与全部静默边界；
/// - T2（`chipID == 0x8012`）面对 `UniversalMac_*` 固件库绝不自动准备草稿。
///
/// 全部用例真实调用被测函数（禁止源码字符串假测试），不含任何跳过用例。
/// 本阶段只落盘、不构建不运行：测试状态 UNVERIFIED。
@MainActor
final class R11_32A7Track1ChannelTruthAndCableHintTests: XCTestCase {

    // MARK: - §二.1 四路通道灯真相

    private let portIdentity = RuntimePortIdentity(
        controller: "r11-32a7-track1", portNumber: 1)

    private func channelSnapshot(
        _ link: HostPortLink
    ) -> PortChannelDisplaySnapshot {
        PortChannelSnapshotBuilder.snapshot(
            identity: portIdentity,
            link: link,
            sampledInterval: nil)
    }

    private func connectedLink(
        activeTransports: [String],
        superSpeedActive: Bool? = nil,
        details: [HostPortActiveTransport] = []
    ) -> HostPortLink {
        HostPortLink(
            connectionActive: true,
            connectionCount: 1,
            superSpeedActive: superSpeedActive,
            transportsActive: activeTransports,
            transportsActiveState: .provided(activeTransports),
            activeTransportDetails: details)
    }

    /// `TransportsActive = ("CC")` + `superSpeedActive = false` + 已连接：
    /// 纯 CC 未拉起 USB2 时，USB2/USB3 必须都是「已读未活跃」，不得虚亮。
    func testPureCCWithSuperSpeedFalseKeepsUSBChannelsReadInactive() {
        let snapshot = channelSnapshot(connectedLink(
            activeTransports: ["CC"],
            superSpeedActive: false))

        XCTAssertEqual(snapshot.linkState, .connected)
        XCTAssertEqual(snapshot.ccConnectionDetection, .active)
        XCTAssertEqual(snapshot.usb2, .readInactive,
                       "仅含 CC 时不得由 superSpeedActive=false 反推 USB2 活跃")
        XCTAssertEqual(snapshot.usb3, .readInactive)
        XCTAssertEqual(snapshot.thunderbolt, .readInactive)
    }

    /// `TransportsActive = ("CC")` + `superSpeedActive = true` + 已连接：
    /// 有 `TransportsActive` 真值时绝不跨分支用 `superSpeedActive` 反推 USB3。
    func testProvidedTransportsNeverBackfillUSBChannelsFromSuperSpeedFlag() {
        let snapshot = channelSnapshot(connectedLink(
            activeTransports: ["CC"],
            superSpeedActive: true))

        XCTAssertEqual(snapshot.ccConnectionDetection, .active)
        XCTAssertEqual(snapshot.usb2, .readInactive,
                       "superSpeedActive=true 且无 USB2 令牌时不得点亮 USB2")
        XCTAssertEqual(snapshot.usb3, .readInactive,
                       "禁止跨分支 || link.superSpeedActive == true 反推 USB3")
        XCTAssertEqual(snapshot.thunderbolt, .readInactive)
    }

    /// `TransportsActive = ("CC", "USB2")` → 只有 USB2 活跃。
    func testProvidedUSB2TokenLightsUSB2Only() {
        let snapshot = channelSnapshot(connectedLink(
            activeTransports: ["CC", "USB2"],
            superSpeedActive: true))

        XCTAssertEqual(snapshot.ccConnectionDetection, .active)
        XCTAssertEqual(snapshot.usb2, .active)
        XCTAssertEqual(snapshot.usb3, .readInactive)
        XCTAssertEqual(snapshot.thunderbolt, .readInactive)
    }

    /// `TransportsActive = ("CC", "CIO")` → 雷雳活跃（`CIO` 与槽位能力口径一致）。
    func testCIOActiveTransportLightsThunderbolt() {
        let snapshot = channelSnapshot(connectedLink(
            activeTransports: ["CC", "CIO"]))

        XCTAssertEqual(snapshot.ccConnectionDetection, .active)
        XCTAssertEqual(snapshot.thunderbolt, .active,
                       "TransportsActive 含 CIO 必须识别为雷雳活跃")
        XCTAssertEqual(snapshot.usb2, .readInactive)
        XCTAssertEqual(snapshot.usb3, .readInactive)
    }

    /// `ActiveTransportDetails` 名称含 `CIO` 时同样识别为雷雳活跃。
    func testCIOActiveTransportDetailLightsThunderbolt() {
        let snapshot = channelSnapshot(connectedLink(
            activeTransports: ["CC"],
            details: [activeTransport("CIO")]))

        XCTAssertEqual(snapshot.thunderbolt, .active,
                       "ActiveTransportDetails 含 CIO 必须识别为雷雳活跃")
    }

    /// `TransportsActive == .notProvided` 时保留既有 `superSpeedActive` 兜底推断，
    /// 确保不提供该字段的既有 fixture/单测 100% 兼容。
    func testNotProvidedTransportsPreserveLegacySuperSpeedFallback() {
        let legacyFalse = HostPortLink(
            connectionActive: true,
            connectionCount: 1,
            superSpeedActive: false)
        XCTAssertEqual(legacyFalse.transportsActiveState, .notProvided)

        let falseSnapshot = channelSnapshot(legacyFalse)
        XCTAssertEqual(falseSnapshot.ccConnectionDetection, .active)
        XCTAssertEqual(falseSnapshot.usb2, .active,
                       "未提供 TransportsActive 时 superSpeedActive=false 的旧兜底必须保留")
        XCTAssertEqual(falseSnapshot.usb3, .readInactive)

        var legacyTrue = legacyFalse
        legacyTrue.superSpeedActive = true
        let trueSnapshot = channelSnapshot(legacyTrue)
        XCTAssertEqual(trueSnapshot.usb2, .readInactive)
        XCTAssertEqual(trueSnapshot.usb3, .active,
                       "未提供 TransportsActive 时 superSpeedActive=true 的旧兜底必须保留")
    }

    // MARK: - §二.2 纯 CC 线缆引导（双源并集）

    private func activeTransport(_ name: String) -> HostPortActiveTransport {
        HostPortActiveTransport(
            name: name,
            dataRateDescription: nil,
            linkRateDescription: nil,
            superspeedSignalingDescription: nil,
            tunneled: nil,
            dataRoleDescription: nil,
            trmStateDescription: nil)
    }

    private func cableLink(
        connected: Bool,
        activeCable: Bool?,
        activeTransports: [String] = ["CC"],
        transportsActiveState: HostPortListReadState? = nil,
        details: [HostPortActiveTransport] = []
    ) -> HostPortLink {
        HostPortLink(
            connectionActive: connected,
            connectionCount: connected ? 1 : 0,
            activeCable: activeCable,
            transportsActive: activeTransports,
            transportsActiveState:
                transportsActiveState ?? .provided(activeTransports),
            activeTransportDetails: details)
    }

    /// 纯 CC + 主动线：返回 ccOnlyNoUSB2 与主动线冻结原文。
    func testPureCCActiveCableShowsBadgeAndActiveCableHint() {
        let hint = PortCableTransportHint.evaluate(
            link: cableLink(connected: true, activeCable: true),
            hasObservedUSBDevice: false)

        XCTAssertEqual(hint.kind, .ccOnlyNoUSB2(isActiveCable: true))
        XCTAssertEqual(hint.cableBadgeText, "主动线")
        XCTAssertEqual(
            hint.hintText,
            "主动雷雳线仅激活 CC、未拉起 USB2 · 若已触发 DFU 请拔插一次或换用普通 USB-C 线")
    }

    /// 纯 CC + 被动线：返回 ccOnlyNoUSB2 与被动线冻结原文，且无主动线徽标。
    func testPureCCPassiveCableShowsPassiveHintWithoutBadge() {
        let hint = PortCableTransportHint.evaluate(
            link: cableLink(connected: true, activeCable: false),
            hasObservedUSBDevice: false)

        XCTAssertEqual(hint.kind, .ccOnlyNoUSB2(isActiveCable: false))
        XCTAssertNil(hint.cableBadgeText)
        XCTAssertEqual(
            hint.hintText,
            "仅激活 CC、未拉起 USB2 · 若已触发 DFU 请拔插一次或换用普通 USB-C 线")
    }

    /// `("CC", "CIO")` 雷雳场景：必须静默（不误报「仅 CC 未拉起 USB2」）。
    func testCIOThunderboltKeepsCableHintSilent() {
        let hint = PortCableTransportHint.evaluate(
            link: cableLink(
                connected: true,
                activeCable: true,
                activeTransports: ["CC", "CIO"]),
            hasObservedUSBDevice: false)

        XCTAssertEqual(hint.kind, .none)
        XCTAssertNil(hint.hintText)
        XCTAssertEqual(hint.cableBadgeText, "主动线",
                       "主动线徽标与纯 CC 提示相互独立，仍须标示")
    }

    /// `TransportsActive` 含 `DisplayPort`（DP Alt Mode 显示器）：必须静默。
    func testDisplayPortTransportKeepsCableHintSilent() {
        let hint = PortCableTransportHint.evaluate(
            link: cableLink(
                connected: true,
                activeCable: false,
                activeTransports: ["CC", "DisplayPort"]),
            hasObservedUSBDevice: false)

        XCTAssertEqual(hint.kind, .none)
        XCTAssertNil(hint.hintText)
    }

    /// `ActiveTransportDetails` 含 DisplayPort / DP：同样必须静默。
    func testDisplayPortDetailKeepsCableHintSilent() {
        let displayPortHint = PortCableTransportHint.evaluate(
            link: cableLink(
                connected: true,
                activeCable: false,
                details: [activeTransport("DisplayPort")]),
            hasObservedUSBDevice: false)
        XCTAssertEqual(displayPortHint.kind, .none)
        XCTAssertNil(displayPortHint.hintText)

        let dpHint = PortCableTransportHint.evaluate(
            link: cableLink(
                connected: true,
                activeCable: false,
                details: [activeTransport("DP")]),
            hasObservedUSBDevice: false)
        XCTAssertEqual(dpHint.kind, .none)
        XCTAssertNil(dpHint.hintText)
    }

    /// 已识别 USB 设备：纯 CC 提示必须静默（避免与已识别设备自相矛盾）。
    func testObservedUSBDeviceKeepsCableHintSilent() {
        let hint = PortCableTransportHint.evaluate(
            link: cableLink(connected: true, activeCable: true),
            hasObservedUSBDevice: true)

        XCTAssertEqual(hint.kind, .none)
        XCTAssertNil(hint.hintText)
        XCTAssertEqual(hint.cableBadgeText, "主动线",
                       "徽标只由已连接 + 主动线决定，与是否识别 USB 设备无关")
    }

    /// 未连接且 `activeCable == true`：主动线徽标绝不残留。
    func testDisconnectedActiveCableHasNoBadgeAndNoHint() {
        let hint = PortCableTransportHint.evaluate(
            link: cableLink(connected: false, activeCable: true),
            hasObservedUSBDevice: false)

        XCTAssertNil(hint.cableBadgeText)
        XCTAssertEqual(hint.kind, .none)
        XCTAssertNil(hint.hintText)
    }

    /// `TransportsActive` 未提供（`.notProvided`）：无真值证据，纯 CC 提示必须静默。
    func testNotProvidedTransportsKeepsCableHintSilent() {
        let hint = PortCableTransportHint.evaluate(
            link: cableLink(
                connected: true,
                activeCable: false,
                transportsActiveState: .notProvided),
            hasObservedUSBDevice: false)

        XCTAssertEqual(hint.kind, .none)
        XCTAssertNil(hint.hintText)
    }

    /// 无链路事实：返回全空提示，绝不猜任何线缆结论。
    func testNilLinkProducesEmptyCableHint() {
        let hint = PortCableTransportHint.evaluate(
            link: nil,
            hasObservedUSBDevice: false)

        XCTAssertEqual(hint.kind, .none)
        XCTAssertNil(hint.cableBadgeText)
        XCTAssertNil(hint.hintText)
    }

    // MARK: - §二.3 + §二.5 T2 草稿跨平台拦截

    /// T2（`chipID == 0x8012`）面对仅含 `UniversalMac_*` 的固件库：
    /// `autoPrepareDraft(for:)` 必须返回 `false`，且草稿保持 `nil`。
    ///
    /// 夹具刻意让该条目的元数据与 T2 身份精确匹配（`IPSWCompatibilityEvaluator`
    /// 返回 `.compatible`、`firmwarePlatformRejection` 返回 `nil`）：旧实现会把
    /// 它自动绑定成草稿，新实现必须由 `UniversalMac_*` 文件名拦截阻断，
    /// 从而形成真实红→绿回归。
    func testT2TargetNeverAutoPreparesUniversalMacFirmware() async throws {
        let root = try makeWorkspaceRoot()
        defer { try? FileManager.default.removeItem(at: root) }
        let ipswURL = try makeIPSW(
            named: "UniversalMac_15.6.1_24G90_Restore.ipsw", in: root)
        let metadata = IPSWMetadata(
            productTypes: ["MacBookPro16,1"],
            identities: [
                IPSWBuildIdentity(
                    deviceClass: "j152f", boardID: 0x24, chipID: 0x8012)
            ],
            productVersion: "15.6.1",
            productBuild: "24G90")
        let reader = makeMetadataReader(metadata: metadata)
        let model = makeRestoreModel(root: root, reader: reader)
        let target = makeTarget(
            canonicalHex: "0000000000ABC001",
            productType: "MacBookPro16,1",
            deviceClass: "j152f",
            boardID: 0x24,
            chipID: 0x8012,
            machineIdentifier: "MacBookPro16,1")

        await model.loadFirmware(url: ipswURL)
        let entry = try XCTUnwrap(
            model.firmwareLibraryEntries.first,
            "固件库必须收录夹具条目")
        XCTAssertTrue(entry.isRestoreEligible)
        XCTAssertTrue(T2LocalFirmwarePolicy.isUniversalMacEntry(entry),
                      "夹具必须是 UniversalMac_* 条目")

        // 证明该条目能通过旧「平台 / 精确兼容性」过滤，只能被本轮 T2 拦截阻断。
        let compatibility = IPSWCompatibilityEvaluator.evaluate(
            metadata: metadata,
            target: RestoreTargetIdentity(
                productType: target.productType,
                deviceClass: target.deviceClass,
                boardID: target.boardID,
                chipID: target.chipID))
        XCTAssertEqual(compatibility.status, .compatible,
                       "夹具必须在旧过滤下被视为可用，才能证明本轮拦截生效")
        XCTAssertNil(model.firmwarePlatformRejection(
            for: target, metadata: metadata, url: ipswURL))

        let prepared = await model.autoPrepareDraft(for: target)
        XCTAssertFalse(prepared, "T2 目标不得自动准备 UniversalMac_* 草稿")
        XCTAssertNil(model.firmwareDraft(for: target))
        XCTAssertNil(model.firmwareDraftStatus(for: target))
    }

    /// 对照组：非 T2（Apple Silicon）目标仍可正常自动准备 `UniversalMac_*` 草稿，
    /// 证明双拦截只作用于 T2，不会误伤正常自动选择路径。
    func testAppleSiliconTargetStillAutoPreparesUniversalMacFirmware() async throws {
        let root = try makeWorkspaceRoot()
        defer { try? FileManager.default.removeItem(at: root) }
        let ipswURL = try makeIPSW(
            named: "UniversalMac_14.0_23A344_Restore.ipsw", in: root)
        let metadata = IPSWMetadata(
            productTypes: ["Mac14,2"],
            identities: [
                IPSWBuildIdentity(
                    deviceClass: "j413ap", boardID: 0x24, chipID: 0x8132)
            ],
            productVersion: "14.0",
            productBuild: "23A344")
        let reader = makeMetadataReader(metadata: metadata)
        let model = makeRestoreModel(root: root, reader: reader)
        let target = makeTarget(
            canonicalHex: "0000000000ABC002",
            productType: "Mac14,2",
            deviceClass: "j413ap",
            boardID: 0x24,
            chipID: 0x8132,
            machineIdentifier: "Mac14,2")

        await model.loadFirmware(url: ipswURL)
        XCTAssertFalse(model.firmwareLibraryEntries.isEmpty)

        let prepared = await model.autoPrepareDraft(for: target)
        XCTAssertTrue(prepared, "非 T2 目标的正常自动准备不得被 T2 拦截误伤")
        let draft = try XCTUnwrap(model.firmwareDraft(for: target))
        XCTAssertEqual(draft.validity, .valid)
        XCTAssertEqual(draft.compatibility.status, .compatible)
    }

    /// 对照组：T2 目标的合法本地 BridgeOS（`iBridge*`）固件仍可自动准备，
    /// 证明 `UniversalMac_*` 拦截不会误伤 T2 自身的本地 BridgeOS 路径。
    func testT2TargetStillAutoPreparesLocalBridgeOSFirmware() async throws {
        let root = try makeWorkspaceRoot()
        defer { try? FileManager.default.removeItem(at: root) }
        let ipswURL = try makeIPSW(
            named: "iBridge2,1_15.6.1_24G90_Restore.ipsw", in: root)
        let metadata = IPSWMetadata(
            productTypes: ["iBridge2,1"],
            identities: [
                IPSWBuildIdentity(
                    deviceClass: "ibridge2,1", boardID: 0x24, chipID: 0x8012)
            ],
            productVersion: "15.6.1",
            productBuild: "24G90")
        let reader = makeMetadataReader(metadata: metadata)
        let model = makeRestoreModel(root: root, reader: reader)
        let target = makeTarget(
            canonicalHex: "0000000000ABC003",
            productType: "iBridge2,1",
            deviceClass: "ibridge2,1",
            boardID: 0x24,
            chipID: 0x8012,
            machineIdentifier: "iBridge2,1")

        await model.loadFirmware(url: ipswURL)
        let entry = try XCTUnwrap(model.firmwareLibraryEntries.first)
        XCTAssertFalse(T2LocalFirmwarePolicy.isUniversalMacEntry(entry),
                       "本地 BridgeOS 固件不是 UniversalMac_* 条目")

        let prepared = await model.autoPrepareDraft(for: target)
        XCTAssertTrue(prepared, "T2 的合法本地 BridgeOS 固件不得被误拦截")
        XCTAssertNotNil(model.firmwareDraft(for: target))
    }

    // MARK: - 工具

    private func makeWorkspaceRoot() throws -> URL {
        let root = FileManager.default.temporaryDirectory
            .appendingPathComponent(
                "R11_32A7Track1-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(
            at: root, withIntermediateDirectories: true)
        return root
    }

    private func makeIPSW(named name: String, in root: URL) throws -> URL {
        let url = root.appendingPathComponent(name)
        try Data("r11-32a7-track1-fixture".utf8).write(to: url)
        return url
    }

    private func makeMetadataReader(
        metadata: IPSWMetadata
    ) -> (URL) throws -> IPSWMetadataReadResult {
        { url in
            IPSWMetadataReadResult(
                validity: .valid,
                metadata: metadata,
                error: nil,
                fileIdentity: try? IPSWMetadataReader.fileIdentity(
                    url: url,
                    buildManifestSHA256: "r11-32a7-fixture-manifest"),
                buildManifestSHA256: "r11-32a7-fixture-manifest")
        }
    }

    private func makeRestoreModel(
        root: URL,
        reader: @escaping (URL) throws -> IPSWMetadataReadResult
    ) -> RestoreWorkspaceModel {
        let library = FirmwareLibraryStore(
            indexURL: root.appendingPathComponent(
                "library-\(UUID().uuidString).json"),
            metadataLoader: reader)
        return RestoreWorkspaceModel(
            capture: R1132A7Track1FakeCapture(state: .idle),
            outputRoot: root,
            maximumSnapshotAge: 15,
            heartbeatPollInterval: 0.005,
            observationHeartbeat: nil,
            metadataReader: reader,
            cfgutilURL: URL(fileURLWithPath: "/usr/bin/true"),
            firmwareLibrary: library,
            stablePortKeyProvider: { target in
                "r11-32a7-track1|" + target.canonicalHex
            },
            processLease: RestoreProcessLease(
                lockURL: root.appendingPathComponent(
                    "lease-\(UUID().uuidString).lock"),
                checkOrphanCfgutil: false),
            secondaryEngineFactory: { CfgutilRestoreEngine() })
    }

    private func makeTarget(
        canonicalHex: String,
        productType: String,
        deviceClass: String,
        boardID: Int,
        chipID: Int,
        machineIdentifier: String
    ) -> RestoreTarget {
        RestoreTarget(
            ecid: UInt64(canonicalHex, radix: 16) ?? 0,
            canonicalHex: canonicalHex,
            productType: productType,
            deviceClass: deviceClass,
            boardID: boardID,
            chipID: chipID,
            locationID: "01100000",
            connectionGeneration: 1,
            portKey: "01100000",
            portDisplayName: "端口-01100000",
            mode: .dfu,
            displayName: machineIdentifier,
            machineIdentifier: machineIdentifier)
    }
}

@MainActor
private final class R1132A7Track1FakeCapture: RestoreCaptureLifecycle {
    var state: CaptureState
    var currentRawLogURL: URL? =
        URL(fileURLWithPath: "/tmp/r11-32a7-track1-rlm.log")

    init(state: CaptureState) {
        self.state = state
    }

    func start(preCaptureContext: String?, automatic: Bool) {
        state = .recording
    }

    func stop() {
        state = .finalizing
    }
}

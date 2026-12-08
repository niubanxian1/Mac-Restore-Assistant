// R11_32A_TrackA2Tests.swift
// MRA R11.32A — Track A2 行为回归：
//   A2-1 发现与控制硬隔离 + 阻断合成默认行进控制链
//   A2-2 带版本增量校准 Schema 与原子持久化
//   A2-3 三态校准灯（partial / noModel 琥珀，冲突优先于绿，拓扑不可用灰）
//   A2-4 两步 10 秒插线校准向导
//
// 红线：无真实 USB 设备、无 GUI、无设备指令；只读写临时目录。

import XCTest
@testable import DeviceCapturePrototype
import Foundation
import MRAHelperProtocol

@MainActor
final class R11_32A_TrackA2Tests: XCTestCase {

    // MARK: - Fixtures

    private struct HostDatabase: Decodable {
        let hosts: [String: BuiltInLayout]
    }

    private var sourceRoot: URL {
        URL(fileURLWithPath: #filePath)
            .deletingLastPathComponent() // DeviceCapturePrototypeTests
            .deletingLastPathComponent() // Tests
            .deletingLastPathComponent() // App
            .appendingPathComponent("Sources/DeviceCapturePrototype")
    }

    private func builtInDatabase() throws -> [String: BuiltInLayout] {
        let data = try Data(
            contentsOf: sourceRoot.appendingPathComponent("builtin-calibrations.json"))
        return try JSONDecoder().decode(HostDatabase.self, from: data).hosts
    }

    private func layout(_ host: String) throws -> BuiltInLayout {
        try XCTUnwrap(try builtInDatabase()[host], "内置校准缺少 \(host)")
    }

    private func temporaryDirectory(_ tag: String) throws -> URL {
        let directory = FileManager.default.temporaryDirectory
            .appendingPathComponent("r1132a-a2-\(tag)-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(
            at: directory, withIntermediateDirectories: true)
        return directory
    }

    private func makeStartupStore(
        host: String,
        layout: BuiltInLayout?,
        fileURL: URL
    ) -> CalibrationStore {
        let database = layout.map { [host: $0] } ?? [:]
        return CalibrationStore(startupFileURL: fileURL) {
            (database: database, shared: [], notes: [], host: host)
        }
    }

    private func makeModel(
        store: CalibrationStore,
        live: [LiveHostPort],
        helperAvailable: Bool = true
    ) -> DeviceControlModel {
        let history = FileManager.default.temporaryDirectory
            .appendingPathComponent("r1132a-a2-hist-\(UUID().uuidString).json")
        return DeviceControlModel(
            calibration: store,
            livePorts: live,
            helperAvailable: helperAvailable,
            persistPortSelection: false,
            startLiveWork: false,
            historyURL: history)
    }

    private func live(_ triples: [(controller: String, portNumber: Int, rid: Int)]) -> [LiveHostPort] {
        triples.map { LiveHostPort(controller: $0.controller,
                                   portNumber: $0.portNumber,
                                   rid: $0.rid) }
    }

    private func prettyJSON<T: Encodable>(_ value: T) throws -> Data {
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.prettyPrinted, .sortedKeys]
        return try encoder.encode(value)
    }

    private func waitUntil(
        _ description: String,
        timeout: TimeInterval = 3,
        _ condition: () -> Bool
    ) async {
        let deadline = Date().addingTimeInterval(timeout)
        while !condition() {
            if Date() > deadline {
                XCTFail("timed out waiting for: \(description)")
                return
            }
            try? await Task.sleep(nanoseconds: 5_000_000)
        }
    }

    // =========================================================================
    // MARK: - A2-1 发现与控制硬隔离
    // =========================================================================

    /// 合同 A2-1 第 1 条：同一组 RID 对照 —— 新宿主首次启动（`syntheticDefault`，
    /// 不可控）vs 旧用户已校准（`userPersisted`，可控）。
    func testSyntheticDefaultOnFirstLaunchIsNotControllableWhileUserPersistedIs() throws {
        // ---- 场景 1：新宿主首次启动，没有校准文件 → 合成默认行。同一组 RID。
        let freshDirectory = try temporaryDirectory("first-launch")
        defer { try? FileManager.default.removeItem(at: freshDirectory) }
        let freshURL = freshDirectory.appendingPathComponent("calibration.json")
        let freshStore = makeStartupStore(host: "MacBookPro99,9", layout: nil, fileURL: freshURL)
        XCTAssertEqual(freshStore.fileLoadState, .noFile)
        XCTAssertFalse(FileManager.default.fileExists(atPath: freshURL.path))
        XCTAssertFalse(freshStore.ports.isEmpty)
        XCTAssertTrue(freshStore.ports.allSatisfy { $0.origin == .syntheticDefault },
                      "首次启动无内置布局时必须是 syntheticDefault：\(freshStore.ports.map { $0.origin?.rawValue ?? "nil" })")

        let sameRIDLive = live([
            ("100000aaa", 1, 0),
            ("100000bbb", 2, 1),
            ("100000ccc", 3, 2),
        ])
        let freshModel = makeModel(store: freshStore, live: sameRIDLive)
        for port in sameRIDLive {
            XCTAssertFalse(freshModel.isMapped(port),
                           "syntheticDefault 严禁参与控制解析：\(port.id)")
            XCTAssertNil(freshModel.legacyRIDCustom(for: port),
                         "legacyRIDCustom 必须排除合成默认行：\(port.id)")
            XCTAssertNil(freshModel.calibrationEntry(for: port))
        }
        XCTAssertTrue(freshModel.selectedLiveKey.isEmpty,
                      "合成默认行不得被自动选为控制目标")
        XCTAssertNil(freshModel.selectedLivePort)
        XCTAssertFalse(freshModel.canControl, "新宿主开箱不可控")
        // 启动选择里「仅按 RID 命中」的旧兼容分支同样必须拒绝合成默认行。
        XCTAssertNil(freshModel.resolvePortSelection(
            preferred: "left2", matched: sameRIDLive),
            "启动选择分支严禁按 RID 命中合成默认行")
        XCTAssertTrue(freshModel.mappingNote.contains("合成默认行不参与控制解析"),
                      "必须显式提示边界，实际：\(freshModel.mappingNote)")
        // 发现列表里仍能看到它们（可看状态/来源），但都不可控。
        let freshDiscovery = freshModel.hostPortDiscovery
        XCTAssertGreaterThan(freshDiscovery.syntheticDefaultCount, 0)
        XCTAssertEqual(freshDiscovery.controlEligibleCount, 0)
        XCTAssertTrue(freshDiscovery.note?.contains("合成默认行") == true)

        // ---- 场景 2：旧用户已校准文件（userPersisted）→ 同一组 RID 可控。
        let userDirectory = try temporaryDirectory("user-persisted")
        defer { try? FileManager.default.removeItem(at: userDirectory) }
        let userURL = userDirectory.appendingPathComponent("calibration.json")
        let userDocument = CalibrationDocument(
            models: [],
            ports: [
                PortCalibrationEntry(physicalPort: "left1", location: "00100000",
                                     label: "左侧上方", rid: "0", side: "左侧",
                                     controller: "100000aaa", portNumber: 1),
                PortCalibrationEntry(physicalPort: "left2", location: "01100000",
                                     label: "左侧下方", rid: "1", side: "左侧",
                                     controller: "100000bbb", portNumber: 2),
                PortCalibrationEntry(physicalPort: "right1", location: "02100000",
                                     label: "右侧", rid: "2", side: "右侧",
                                     controller: "100000ccc", portNumber: 3),
            ],
            selectedPort: sameRIDLive[0].id)
        try prettyJSON(userDocument).write(to: userURL, options: .atomic)
        let userStore = makeStartupStore(host: "MacBookPro99,9", layout: nil, fileURL: userURL)
        XCTAssertEqual(userStore.fileLoadState, .loaded(version: CalibrationSchema.currentVersion))
        XCTAssertTrue(userStore.ports.allSatisfy { $0.origin == .userPersisted },
                      "旧用户持久化绑定不能被误判为合成默认行")

        let userModel = makeModel(store: userStore, live: sameRIDLive)
        for port in sameRIDLive {
            XCTAssertTrue(userModel.isMapped(port), "旧用户绑定继续按兼容规则工作：\(port.id)")
            XCTAssertTrue(userModel.isPortEnabled(port))
        }
        XCTAssertEqual(userModel.selectedLiveKey, sameRIDLive[0].id)
        XCTAssertTrue(userModel.canControl, "同一组 RID + 用户持久化绑定必须可控")
        // 反例：同一组 RID 在「合成默认行」上不可控，在「用户持久化绑定」上可控。
        XCTAssertNotEqual(freshModel.canControl, userModel.canControl)
    }

    /// 未知机型开箱零弹窗拦路：发现列表平铺可读物理口，可看状态/来源/改备注。
    func testUnknownHostDiscoveryFlattensReadablePortsWithoutBlocking() throws {
        let directory = try temporaryDirectory("unknown-host")
        defer { try? FileManager.default.removeItem(at: directory) }
        let store = makeStartupStore(host: "MacBookPro99,9", layout: nil,
                                     fileURL: directory.appendingPathComponent("calibration.json"))
        let livePorts = live([
            ("1000005fe", 1, 0),
            ("1000005e9", 4, 3),
            ("1000005c1", 2, 1),
        ])
        let model = makeModel(store: store, live: livePorts)
        let discovery = model.hostPortDiscovery

        XCTAssertTrue(discovery.isHostModelIdentified,
                      "hw.model 可读即为已识别宿主；「内置库无该机型」是另一回事")
        XCTAssertFalse(discovery.hasUsableHostLayout)
        XCTAssertEqual(discovery.hostModel, "MacBookPro99,9")
        XCTAssertTrue(discovery.entries.contains { $0.isLive },
                      "未知机型也必须平铺当前可读物理口")
        XCTAssertEqual(discovery.entries.filter(\.isLive).count, livePorts.count)
        XCTAssertTrue(discovery.entries.allSatisfy { !$0.controlEligible },
                      "未完成校准前，未知机型端口绝不进入控制")
        XCTAssertTrue(discovery.note?.contains("未知机型") == true)
        // 可看状态（链路事实缺失时诚实显示未知，不伪造已连接）。
        XCTAssertTrue(discovery.entries.allSatisfy { $0.statusText == "状态未知" })
        // 可改备注（既有 rename 入口，不弹窗、不发指令）。
        let target = livePorts[0]
        model.renamePort(target, to: "工位 A 中口")
        defer { model.resetPortName(target) }
        XCTAssertEqual(model.label(for: target), "工位 A 中口")
        XCTAssertFalse(model.canControl)
    }

    /// 不同 controller 同 PortNumber 必须附根/控制器区分；同时平铺内置布局里
    /// 没有 RID 的原生槽位（如 Mac mini M4 前置口形态），且标注不可控制。
    func testDiscoveryDistinguishesSamePortNumberAcrossControllersAndNoRIDNativePorts() throws {
        let directory = try temporaryDirectory("discovery-shape")
        defer { try? FileManager.default.removeItem(at: directory) }
        let customLayout = BuiltInLayout(
            displayName: "Mac mini 测试布局",
            sourceFile: "test-builtin.json",
            slots: [
                BuiltInSlot(slot: "R1", face: "REAR", portNumber: 4, rid: 3,
                            binding: "MacMiniTest,1|AppleHPMDeviceHALType3|4|3",
                            physicalName: "背面左"),
                BuiltInSlot(slot: "R2", face: "REAR", portNumber: 1, rid: 0,
                            binding: "MacMiniTest,1|AppleHPMDeviceHALType3|1|0",
                            physicalName: "背面中"),
                BuiltInSlot(slot: "R3", face: "REAR", portNumber: 2, rid: 1,
                            binding: "MacMiniTest,1|AppleHPMDeviceHALType3|2|1",
                            physicalName: "背面右"),
                // Mac mini M4 前置「无 RID 原生 IOPort」形态：只有 PortNumber、
                // 没有 RID。只可展示，绝不可作为控制目标。
                BuiltInSlot(slot: "F1", face: "FRONT", portNumber: 5, rid: nil,
                            binding: "", physicalName: "正面接口 1"),
            ],
            partial: true,
            skippedSlots: ["F1"],
            generatedAt: "test")
        let store = makeStartupStore(
            host: "MacMiniTest,1", layout: customLayout,
            fileURL: directory.appendingPathComponent("calibration.json"))
        let livePorts = live([
            ("1000005e9", 4, 3),
            ("1000005c1", 2, 1),
            ("1000005fe", 1, 0),
            ("1000005aa", 1, 0), // 与上一个同 PortNumber/RID，不同 controller/根
        ])
        let model = makeModel(store: store, live: livePorts)
        let discovery = model.hostPortDiscovery

        let sameNumberEntries = discovery.entries.filter {
            $0.isLive && $0.portNumber == 1
        }
        XCTAssertEqual(sameNumberEntries.count, 2)
        for entry in sameNumberEntries {
            XCTAssertNotNil(entry.controller)
            XCTAssertNotNil(entry.controllerDistinction,
                            "不同 controller 同 PortNumber 必须附根/控制器区分")
            XCTAssertTrue(entry.controllerDistinction?.contains("同端口号 1") == true)
        }
        let noRIDEntry = try XCTUnwrap(discovery.entries.first { $0.physicalPort == "F1" })
        XCTAssertFalse(noRIDEntry.isAddressable, "无 RID 槽位不可寻址")
        XCTAssertNil(noRIDEntry.rid)
        XCTAssertFalse(noRIDEntry.controlEligible)
        XCTAssertTrue(noRIDEntry.controlBlockReason?.contains("RID") == true)
        XCTAssertEqual(noRIDEntry.origin, .builtInVerified)
        XCTAssertEqual(noRIDEntry.availability, .builtInOnly)
        XCTAssertEqual(discovery.nonAddressableCount, 1)
        XCTAssertTrue(discovery.note?.contains("无 RID") == true)
    }

    /// 已禁用口绝不借发现列表重入控制：发现列表照常展示（看状态），
    /// 但控制入口继续拒绝。
    func testDisabledPortStaysListedButNeverReentersControl() throws {
        let directory = try temporaryDirectory("disabled")
        defer { try? FileManager.default.removeItem(at: directory) }
        let url = directory.appendingPathComponent("calibration.json")
        var document = CalibrationDocument(
            models: [],
            ports: [
                PortCalibrationEntry(physicalPort: "left1", location: "00100000",
                                     label: "左侧上方", rid: "0", side: "左侧",
                                     controller: "100000aaa", portNumber: 1,
                                     isEnabled: false),
                PortCalibrationEntry(physicalPort: "left2", location: "01100000",
                                     label: "左侧下方", rid: "1", side: "左侧",
                                     controller: "100000bbb", portNumber: 2),
            ],
            selectedPort: "")
        document.ports[0].origin = .userPersisted
        try prettyJSON(document).write(to: url, options: .atomic)
        let store = makeStartupStore(host: "MacBookPro99,9", layout: nil, fileURL: url)
        let livePorts = live([("100000aaa", 1, 0), ("100000bbb", 2, 1)])
        let model = makeModel(store: store, live: livePorts)

        XCTAssertFalse(model.isPortEnabled(livePorts[0]))
        XCTAssertFalse(model.orderedDisplayPorts.contains { $0.id == livePorts[0].id },
                       "已禁用口不得出现在启用的展示端口列表里")
        model.selectPort(livePorts[0])
        XCTAssertNotEqual(model.selectedLiveKey, livePorts[0].id,
                          "已禁用口不得被选为控制目标")
        XCTAssertEqual(model.feedback.title, "未选择端口")

        let discovery = model.hostPortDiscovery
        let disabledEntry = try XCTUnwrap(discovery.entries.first {
            $0.isLive && $0.id == livePorts[0].id
        })
        XCTAssertTrue(disabledEntry.isLive, "发现列表仍应展示该口（可看状态）")
        XCTAssertFalse(disabledEntry.isEnabled)
        XCTAssertFalse(disabledEntry.controlEligible)
        XCTAssertTrue(disabledEntry.controlBlockReason?.contains("停用") == true)
        XCTAssertEqual(discovery.disabledCount, 1)
    }

    /// 责任边界：`PortAssociationResolver` 只做观察归属；合成默认行可用于
    /// 观察归因，但绝不因此获得控制资格（控制门禁在控制入口执行）。
    func testResolverRemainsObservationOnlyAndControlGateStaysAtEntry() throws {
        let directory = try temporaryDirectory("resolver-boundary")
        defer { try? FileManager.default.removeItem(at: directory) }
        let store = makeStartupStore(host: "MacBookPro99,9", layout: nil,
                                     fileURL: directory.appendingPathComponent("calibration.json"))
        let livePorts = live([("100000aaa", 1, 0)])
        // syntheticDefault 行仍有 location 00100000：观察归属可用（只读）。
        XCTAssertEqual(
            PortAssociationResolver.resolve(
                locationID: "0x00100000",
                calibratedPorts: store.ports,
                livePorts: livePorts),
            livePorts[0].id,
            "resolver 只负责观察归属，不因来源是合成默认行而失效")
        let model = makeModel(store: store, live: livePorts)
        // 同一个口：观察归属成功，但控制入口仍拒绝。
        XCTAssertFalse(model.isMapped(livePorts[0]),
                       "观察归属成功绝不等于控制资格")
        XCTAssertFalse(model.canControl)
    }

    // =========================================================================
    // MARK: - A2-2 带版本增量 Schema 与原子持久化
    // =========================================================================

    /// 旧格式（无新字段 / 无 schemaVersion）必须能读，`side` / `label` 原值不丢，
    /// 未识别扩展数据读取保留、写回原样。
    func testLegacyFormatAndUnknownExtensionDataRoundTrip() throws {
        let identifier = UUID().uuidString
        let legacyJSON = """
        {
          "models": [],
          "ports": [
            {
              "id": "\(identifier)",
              "physicalPort": "left1",
              "location": "0x00100000",
              "label": "左侧上方",
              "rid": "0",
              "side": "左侧",
              "isEnabled": true,
              "futureVendorField": { "a": 1, "b": ["x", "y"] },
              "anotherUnknown": "keep-me"
            }
          ],
          "selectedPort": "left1",
          "futureDocumentField": 42
        }
        """
        let decoded = try JSONDecoder().decode(
            CalibrationDocument.self, from: Data(legacyJSON.utf8))
        XCTAssertEqual(decoded.schemaVersion, CalibrationSchema.legacyUnversionedVersion,
                       "无版本字段必须按 v1 读取，绝不当作损坏")
        XCTAssertEqual(decoded.ports.count, 1)
        let entry = try XCTUnwrap(decoded.ports.first)
        XCTAssertEqual(entry.side, "左侧", "side 必须保留原值")
        XCTAssertEqual(entry.label, "左侧上方", "label 必须保留原值")
        XCTAssertEqual(entry.location, "0x00100000", "location 必须保留原值（不在读取时改写）")
        XCTAssertEqual(entry.extensionData["anotherUnknown"], .string("keep-me"))
        if case .object(let vendor)? = entry.extensionData["futureVendorField"] {
            XCTAssertEqual(vendor["a"], .int(1))
        } else {
            XCTFail("未识别扩展数据必须原样保留，实际：\(entry.extensionData)")
        }
        XCTAssertEqual(decoded.extensionData["futureDocumentField"], .int(42))

        // A2-2 新字段：zone / order / busCapability / stableSlotID / rootFingerprint。
        var upgraded = decoded
        var upgradedPorts = upgraded.ports
        upgradedPorts[0].zone = .left
        upgradedPorts[0].order = 7
        upgradedPorts[0].busCapability = .thunderbolt
        upgradedPorts[0].stableSlotID = "slot/left1"
        upgradedPorts[0].rootFingerprint = CalibrationRootFingerprint(
            hostModel: "MacBookPro18,2", stableRootPath: "builtin/test.json")
        upgradedPorts[0].origin = .userPersisted
        upgraded.ports = upgradedPorts
        upgraded.schemaVersion = CalibrationSchema.currentVersion

        let encoded = try JSONEncoder().encode(upgraded)
        let again = try JSONDecoder().decode(CalibrationDocument.self, from: encoded)
        let roundTrip = try XCTUnwrap(again.ports.first)
        XCTAssertEqual(roundTrip.side, "左侧")
        XCTAssertEqual(roundTrip.label, "左侧上方")
        XCTAssertEqual(roundTrip.zone, .left)
        XCTAssertEqual(roundTrip.order, 7)
        XCTAssertEqual(roundTrip.busCapability, .thunderbolt)
        XCTAssertEqual(roundTrip.stableSlotID, "slot/left1")
        XCTAssertEqual(roundTrip.rootFingerprint?.text,
                       "v2|MacBookPro18,2|builtin/test.json")
        XCTAssertEqual(roundTrip.origin, .userPersisted)
        XCTAssertEqual(roundTrip.extensionData["anotherUnknown"], .string("keep-me"),
                       "写回必须保留未识别扩展数据")
        if case .object(let vendor)? = roundTrip.extensionData["futureVendorField"] {
            XCTAssertEqual(vendor["a"], .int(1))
        } else {
            XCTFail("写回后扩展数据丢失")
        }
        XCTAssertEqual(again.extensionData["futureDocumentField"], .int(42))
    }

    /// 已存在但损坏的校准文件：保留原文件，严禁以默认模板回写。
    func testCorruptCalibrationFileIsNeverOverwrittenWithDefaults() throws {
        let directory = try temporaryDirectory("corrupt")
        defer { try? FileManager.default.removeItem(at: directory) }
        let url = directory.appendingPathComponent("calibration.json")
        let corruptBytes = Data("{ \"ports\": \"not-an-array\", \"selectedPort\": ".utf8)
        try corruptBytes.write(to: url, options: .atomic)

        let store = makeStartupStore(host: "MacBookPro99,9", layout: nil, fileURL: url)
        guard case .corrupt = store.fileLoadState else {
            return XCTFail("损坏文件必须被识别为 corrupt，实际：\(store.fileLoadState)")
        }
        XCTAssertTrue(store.fileLoadState.isPersistenceBlocked)
        XCTAssertTrue(store.fileLoadState.blockedReason?.contains("损坏") == true)
        XCTAssertFalse(store.ports.isEmpty, "内存里仍可展示默认行，但绝不落盘")

        // 任何一条落盘路径都必须被阻止，原文件字节保持不变。
        XCTAssertFalse(store.save(), "损坏文件不得被默认模板覆盖")
        let first = try XCTUnwrap(store.ports.first)
        XCTAssertTrue(store.setPortEnabled(entryID: first.id, enabled: false))
        store.selectedPort = "left1"
        XCTAssertFalse(store.save())
        XCTAssertEqual(try Data(contentsOf: url), corruptBytes,
                       "损坏校准文件被改写（默认模板回写）")
        XCTAssertTrue(store.saveMessage.contains("损坏")
                      || store.saveMessage.contains("阻止"),
                      "必须给出阻止说明，实际：\(store.saveMessage)")
        XCTAssertFalse(store.lastSaveVerified)
    }

    /// 未来版本的校准文件：只读保留，严禁降级覆盖；精确校准绿灯不得点亮。
    func testFutureVersionCalibrationFileIsReadOnlyAndNeverDowngraded() throws {
        let directory = try temporaryDirectory("future")
        defer { try? FileManager.default.removeItem(at: directory) }
        let url = directory.appendingPathComponent("calibration.json")
        let future = Data("""
        {
          "schemaVersion": 999,
          "models": [],
          "ports": [],
          "selectedPort": "",
          "futureOnly": { "v": 999 }
        }
        """.utf8)
        try future.write(to: url, options: .atomic)

        let store = makeStartupStore(host: "MacBookPro99,9",
                                     layout: nil,
                                     fileURL: url)
        XCTAssertEqual(store.fileLoadState,
                       .futureVersion(found: 999, supported: CalibrationSchema.currentVersion))
        XCTAssertTrue(store.fileLoadState.isPersistenceBlocked)
        XCTAssertFalse(store.save(), "未来版本文件不得被降级覆盖")
        XCTAssertEqual(try Data(contentsOf: url), future)

        // 本机校准写盘失败 → 不得点亮精确校准绿灯。
        let model = makeModel(store: store, live: [])
        let completeLayout = BuiltInLayout(
            displayName: "本机校准", sourceFile: "", slots: [
                BuiltInSlot(slot: "S3", face: "LEFT", portNumber: 1, rid: 0,
                            binding: "MacBookPro18,2|AppleHPMDevice|1|0",
                            physicalName: "左侧上方"),
            ], partial: false, skippedSlots: [], generatedAt: "test")
        store.applyInAppCalibration(layout: completeLayout,
                                    displayName: "本机校准", complete: true)
        XCTAssertNotEqual(model.hostCalibrationLampState, .calibrated,
                          "写盘校验失败时不得点亮精确校准绿灯")
        XCTAssertFalse(store.saveMessage.contains("已保存"))
    }

    /// 原子提交点：临时文件 + 回读校验成功后才替换正式文件。
    func testAtomicSaveVerifiesReadBackBeforeCommitting() throws {
        let directory = try temporaryDirectory("atomic")
        defer { try? FileManager.default.removeItem(at: directory) }
        let url = directory.appendingPathComponent("calibration.json")
        let store = makeStartupStore(host: "MacBookPro99,9", layout: nil, fileURL: url)
        XCTAssertTrue(store.save(), "首次落盘应成功：\(store.saveMessage)")
        XCTAssertTrue(store.lastSaveVerified)
        let committed = try Data(contentsOf: url)
        let decoded = try JSONDecoder().decode(CalibrationDocument.self, from: committed)
        XCTAssertEqual(decoded.schemaVersion, CalibrationSchema.currentVersion)
        XCTAssertNotNil(decoded.rootFingerprint, "落盘必须写入版本+宿主型号+稳定根路径指纹")
        XCTAssertFalse(decoded.rootFingerprint?.text.contains("100000") == true,
                       "运行期 controller registry ID 绝不进入根指纹")

        // 注入回读校验失败 → 拒绝提交，正式文件字节不变。
        store.ports.append(PortCalibrationEntry(
            physicalPort: "right9", location: "", label: "测试端口",
            rid: "9", side: "右侧"))
        store.saveVerificationOverride = { _ in false }
        XCTAssertFalse(store.save(), "回读校验失败必须拒绝提交")
        XCTAssertFalse(store.lastSaveVerified)
        XCTAssertEqual(try Data(contentsOf: url), committed,
                       "回读校验失败时正式文件被改写")
        let leftovers = try FileManager.default.contentsOfDirectory(
            atPath: directory.path).filter { $0.contains(".tmp-") }
        XCTAssertTrue(leftovers.isEmpty, "临时文件必须清理，实际：\(leftovers)")

        // 去掉注入后恢复正常原子提交。
        store.saveVerificationOverride = nil
        XCTAssertTrue(store.save())
        XCTAssertTrue(store.lastSaveVerified)
        let reloaded = try JSONDecoder().decode(
            CalibrationDocument.self, from: Data(contentsOf: url))
        XCTAssertTrue(reloaded.ports.contains { $0.physicalPort == "right9" })
    }

    /// 缺文件 ≠ 损坏：reload 后必须保持首次启动状态并允许正常落盘。
    func testReloadWithoutFileKeepsFirstLaunchStateAndAllowsSaving() throws {
        let directory = try temporaryDirectory("reload-nofile")
        defer { try? FileManager.default.removeItem(at: directory) }
        let url = directory.appendingPathComponent("calibration.json")
        let store = makeStartupStore(host: "MacBookPro99,9", layout: nil, fileURL: url)
        XCTAssertEqual(store.fileLoadState, .noFile)
        store.reload()
        XCTAssertEqual(store.fileLoadState, .noFile,
                       "缺文件必须保持 noFile，绝不标记 corrupt")
        XCTAssertTrue(store.save(), "缺文件时首次落盘必须允许：\(store.saveMessage)")
        XCTAssertTrue(FileManager.default.fileExists(atPath: url.path))
    }

    /// Mac mini 3 项既有回归（未改模板迁移 / 用户定制不覆盖 / 00100000 后中口映射）
    /// 在 A2 改动后必须继续成立。
    func testMacMiniThreeBaselineRegressionsStillHold() throws {
        let miniLayout = try layout("Mac18,5")
        // (1) 未改模板在 Mac mini 上迁移为 R1/R2/R3，R2 的 00100000 保留。
        let migrateDirectory = try temporaryDirectory("mini-migrate")
        defer { try? FileManager.default.removeItem(at: migrateDirectory) }
        let migrateURL = migrateDirectory.appendingPathComponent("calibration.json")
        try prettyJSON(CalibrationDocument.initial).write(to: migrateURL, options: .atomic)
        let migrated = makeStartupStore(
            host: "Mac18,5", layout: miniLayout, fileURL: migrateURL)
        XCTAssertEqual(migrated.ports.map(\.physicalPort), ["R1", "R2", "R3"])
        XCTAssertEqual(migrated.ports.first { $0.physicalPort == "R2" }?.location,
                       "00100000")

        // (2) 用户定制行绝不覆盖。
        let customDirectory = try temporaryDirectory("mini-custom")
        defer { try? FileManager.default.removeItem(at: customDirectory) }
        let customURL = customDirectory.appendingPathComponent("calibration.json")
        var customDocument = CalibrationDocument.initial
        customDocument.ports[1].controller = "CustomHPM"
        let customBytes = try prettyJSON(customDocument)
        try customBytes.write(to: customURL, options: .atomic)
        let custom = makeStartupStore(
            host: "Mac18,5", layout: miniLayout, fileURL: customURL)
        XCTAssertEqual(custom.ports.map(\.physicalPort),
                       customDocument.ports.map(\.physicalPort))
        XCTAssertEqual(custom.ports.map(\.label), customDocument.ports.map(\.label))

        // (3) 00100000 唯一解析到 Mac mini 背面中（R2 = PortNumber 1 / RID 0）。
        let livePorts = live([
            ("1000005fe", 1, 0),
            ("1000005e9", 4, 3),
            ("1000005c1", 2, 1),
        ])
        XCTAssertEqual(
            PortAssociationResolver.resolve(
                locationID: "0x00100000",
                calibratedPorts: migrated.ports,
                livePorts: livePorts),
            "1000005fe:1")
    }

    // =========================================================================
    // MARK: - A2-3 三态校准灯
    // =========================================================================

    /// `partial: true`（Mac16,10）必须亮琥珀灯，文案「已匹配内置布局，部分口待核对」。
    func testPartialBuiltInLayoutLightsAmber() throws {
        let partialLayout = try layout("Mac16,10")
        XCTAssertTrue(partialLayout.partial, "夹具必须是 partial 内置记录")
        let directory = try temporaryDirectory("partial-lamp")
        defer { try? FileManager.default.removeItem(at: directory) }
        let store = makeStartupStore(
            host: "Mac16,10", layout: partialLayout,
            fileURL: directory.appendingPathComponent("calibration.json"))
        let livePorts = live([
            ("1000005e9", 4, 3),
            ("1000005fe", 1, 0),
            ("1000005c1", 2, 1),
        ])
        let model = makeModel(store: store, live: livePorts)
        XCTAssertFalse(model.hostLayoutMappingConflict)
        XCTAssertFalse(model.hasCompleteVerifiedHostCalibration,
                       "partial 内置记录不得算「完整验证命中」")
        XCTAssertEqual(model.hostCalibrationLampState, .partialBuiltInLayout)
        XCTAssertEqual(model.hostCalibrationLampState.color, "orange")
        XCTAssertEqual(model.hostCalibrationLampState.level, .amber)
        XCTAssertTrue(model.hostCalibrationLampState.text.contains("部分口待核对"))
        XCTAssertNotEqual(model.hostCalibrationLampState, .calibrated)
    }

    /// `.noModel`（无模型但开箱可用）由灰改琥珀。
    func testNoModelLightsAmberInsteadOfGray() throws {
        let directory = try temporaryDirectory("no-model")
        defer { try? FileManager.default.removeItem(at: directory) }
        let store = makeStartupStore(
            host: "MacBookPro99,9", layout: nil,
            fileURL: directory.appendingPathComponent("calibration.json"))
        let model = makeModel(store: store, live: live([("100000aaa", 1, 0)]))
        XCTAssertEqual(model.hostModelCalibrationKind, .uncalibrated)
        XCTAssertEqual(model.hostCalibrationLampState, .noModel)
        XCTAssertEqual(model.hostCalibrationLampState.color, "orange",
                       "A2-3：.noModel 由灰改琥珀")
        XCTAssertEqual(model.hostCalibrationLampState.level, .amber)
        XCTAssertEqual(model.hostCalibrationLampState.text, "无模型")
        XCTAssertEqual(model.hostCalibrationLampHelp, model.hostCalibrationLampState.help)
    }

    /// 布局冲突始终优先于绿灯（即使内置记录本身是完整验证命中）。
    func testLayoutConflictOverridesGreenLamp() throws {
        let completeLayout = try layout("Mac18,5")
        XCTAssertFalse(completeLayout.partial)
        let directory = try temporaryDirectory("conflict-lamp")
        defer { try? FileManager.default.removeItem(at: directory) }
        let conflictURL = directory.appendingPathComponent("calibration.json")
        let conflictDocument = CalibrationDocument(
            models: [],
            ports: [
                PortCalibrationEntry(physicalPort: "left1", location: "00100000",
                                     label: "左侧上方", rid: "9", side: "左侧",
                                     controller: "1000005e9", portNumber: 1),
                PortCalibrationEntry(physicalPort: "left2", location: "01100000",
                                     label: "左侧下方", rid: "10", side: "左侧",
                                     controller: "1000005fe", portNumber: 2),
                PortCalibrationEntry(physicalPort: "right1", location: "02100000",
                                     label: "右侧", rid: "11", side: "右侧",
                                     controller: "1000005c1", portNumber: 4),
            ],
            selectedPort: "")
        try prettyJSON(conflictDocument).write(to: conflictURL, options: .atomic)
        let store = makeStartupStore(host: "Mac18,5", layout: completeLayout,
                                     fileURL: conflictURL)
        // 读到与内置记录不一致的 PortNumber/RID 映射 → 布局冲突。
        let conflictingLive = live([
            ("1000005e9", 1, 9),
            ("1000005fe", 2, 10),
            ("1000005c1", 4, 11),
        ])
        let model = makeModel(store: store, live: conflictingLive)
        XCTAssertTrue(model.hostLayoutMappingConflict)
        XCTAssertEqual(model.hostCalibrationLampState, .layoutNeedsReview)
        XCTAssertEqual(model.hostCalibrationLampState.color, "orange")
        XCTAssertEqual(model.hostCalibrationLampState.level, .amber)
        XCTAssertNotEqual(model.hostCalibrationLampState, .calibrated,
                          "布局冲突始终优先于绿灯")
    }

    /// 宿主端口拓扑读取不可用 → 灰灯（读取失败 ≠ 空集合，也不冒充校准结论）。
    func testTopologyReadFailureLightsGray() async throws {
        let directory = try temporaryDirectory("topology-gray")
        defer { try? FileManager.default.removeItem(at: directory) }
        let store = makeStartupStore(
            host: "Mac18,5", layout: try layout("Mac18,5"),
            fileURL: directory.appendingPathComponent("calibration.json"))
        let model = makeModel(store: store, live: live([("1000005fe", 1, 0)]))
        model.hostPortReadHandler = { .failed("ioreg timeout") }
        await model.refreshPortsIfSafeForReadOnlyPolling()
        if case .failed = model.hostPortReadState {
            // expected
        } else {
            return XCTFail("注入读失败必须落到 .failed，实际：\(model.hostPortReadState)")
        }
        XCTAssertEqual(model.hostCalibrationLampState, .topologyUnavailable)
        XCTAssertEqual(model.hostCalibrationLampState.color, "gray")
        XCTAssertEqual(model.hostCalibrationLampState.level, .gray)
        XCTAssertTrue(model.hostPortDiscovery.portReadUnavailable)
    }

    // =========================================================================
    // MARK: - A2-4 两步 10 秒插线校准向导
    // =========================================================================

    private func wizardSlots(_ count: Int) -> [CalibrationSlotDraft] {
        (0..<count).map { index in
            CalibrationSlotDraft(id: "S\(index + 1)", face: "RIGHT",
                                 label: "槽位 \(index + 1)", zone: .right, order: index)
        }
    }

    func testFormalTemplateFamiliesAndDynamicSlotCounts() {
        XCTAssertEqual(CalibrationFormTemplate.formalFamilies.count, 5,
                       "合同要求 5 套正式模板族群")
        XCTAssertEqual(CalibrationFormTemplate.formalTemplates.count, 7,
                       "5 族群含 Mac mini 与 Mac Pro 变体共 7 个正式模板")
        XCTAssertEqual(CalibrationFormTemplate.allCases.count, 8,
                       "正式模板 + 自定义")

        let macBook3 = CalibrationFormTemplate.macBookLeftRight.slots(externalPortCount: 3)
        XCTAssertEqual(macBook3.map(\.face), ["LEFT", "LEFT", "RIGHT"])
        XCTAssertEqual(CalibrationFormTemplate.macBookLeftRight.slots(externalPortCount: 2)
            .map(\.face), ["LEFT", "RIGHT"])

        let mini5 = CalibrationFormTemplate.macMiniFrontRear.slots(externalPortCount: 5)
        XCTAssertEqual(mini5.count, 5, "槽位数按实测对外口数动态生成")
        XCTAssertEqual(mini5.filter { $0.face == "REAR" }.count, 3)
        XCTAssertEqual(mini5.filter { $0.face == "FRONT" }.count, 2)
        XCTAssertEqual(CalibrationFormTemplate.macMiniRearOnly.slots(externalPortCount: 3)
            .map(\.face), ["REAR", "REAR", "REAR"])

        let studio = CalibrationFormTemplate.macStudioFrontRear.slots(externalPortCount: 6)
        XCTAssertEqual(studio.filter { $0.face == "FRONT" }.count, 2)
        XCTAssertEqual(studio.filter { $0.face == "REAR" }.count, 4)

        let iMac = CalibrationFormTemplate.iMacRearSingle.slots(externalPortCount: 4)
        XCTAssertEqual(iMac.count, 4)
        XCTAssertTrue(iMac.allSatisfy { $0.coordinateNote?.contains("镜像") == true },
                      "iMac 背面单侧必须带「面对屏幕/面对背面」坐标镜像说明")

        let tower = CalibrationFormTemplate.macProTowerTopRear.slots(externalPortCount: 3)
        XCTAssertEqual(tower.filter { $0.face == "TOP" }.count, 2)
        XCTAssertEqual(tower.filter { $0.face == "REAR" }.count, 1)
        let rack = CalibrationFormTemplate.macProRackFrontRear.slots(externalPortCount: 3)
        XCTAssertEqual(rack.filter { $0.face == "FRONT" }.count, 2)
        XCTAssertEqual(rack.filter { $0.face == "REAR" }.count, 1)

        XCTAssertTrue(CalibrationFormTemplate.custom.slots(externalPortCount: 5).isEmpty)
        XCTAssertTrue(CalibrationFormTemplate.macBookLeftRight
            .slots(externalPortCount: 0).isEmpty)
    }

    /// 修掉「读失败等于空集合」歧义：读失败不得采空基线、也不得当作已插入。
    func testWizardReadFailureIsNotTreatedAsEmptyBaseline() async {
        let port = CalibrationPortObservation(
            id: "c:1", controller: "c", portNumber: 1, rid: 0,
            connected: false, transports: ["CC", "USB2"], physicalRoot: "hpm:c")
        let source = FailingCalibrationObservationSource(
            ports: [port], connected: [], failureReason: "ioreg timeout")
        let session = InAppCalibrationSession(
            slots: wizardSlots(1), source: source,
            form: .macBookLeftRight)
        await session.startSlot()
        XCTAssertEqual(session.step, .idle, "读失败不得进入等待插线")
        XCTAssertFalse(session.lastReadSucceeded)
        XCTAssertEqual(session.lastReadFailureReason, "ioreg timeout")
        XCTAssertTrue(session.statusMessage.contains("读取失败"))
        XCTAssertTrue(session.statusMessage.contains("空集合"))
        XCTAssertTrue(session.baseline.isEmpty)

        // 恢复读取后正常采基线，证明失败没有被缓存成空集结论。
        source.failureReason = nil
        await session.startSlot()
        XCTAssertEqual(session.step, .waitingForInsert)
        XCTAssertTrue(session.lastReadSucceeded)
        XCTAssertTrue(session.statusMessage.contains("已采基线"))
    }

    /// 纯 PD 仅可确认物理连接，严禁据此生成 USB location 或 RID；
    /// 保存后保持部分布局（琥珀灯）。
    func testWizardPurePDOnlyConfirmsPhysicalConnectionWithoutUSBLocatorRID() async throws {
        let purePD = CalibrationPortObservation(
            id: "c:1", controller: "c", portNumber: 1, rid: 0,
            connected: false, transports: ["CC"], physicalRoot: "hpm:c",
            usbLocation: nil, hasUSBDataEvidence: false)
        let source = SimulatedCalibrationObservationSource(ports: [purePD])
        let session = InAppCalibrationSession(
            slots: wizardSlots(1), source: source)
        await session.startSlot()
        source.setConnected("c:1", true)
        await session.detectChange()
        XCTAssertEqual(session.step, .waitingForRemoval)
        XCTAssertTrue(session.candidate?.isPurePDConnection == true)
        source.setConnected("c:1", false)
        await session.confirmRemoved()
        XCTAssertEqual(session.step, .readyToConfirm)
        await session.confirmMapping()
        XCTAssertTrue(session.isComplete)
        XCTAssertTrue(session.purePDOnlySlotIDs.contains("S1"))
        XCTAssertFalse(session.canSaveExact,
                       "纯 PD 只确认物理连接，不能算精确校准")

        let layout = session.makeLayout(hostModel: "MacTest,1", displayName: "自定义布局")
        let slot = try XCTUnwrap(layout.slots.first)
        XCTAssertNil(slot.rid, "纯 PD 严禁生成 RID")
        XCTAssertNil(slot.defaultLocation, "纯 PD 严禁生成 USB location")
        XCTAssertTrue(layout.partial)
        XCTAssertTrue(layout.skippedSlots.contains("槽位 1"))

        let directory = try temporaryDirectory("pure-pd")
        defer { try? FileManager.default.removeItem(at: directory) }
        let store = makeStartupStore(
            host: "MacTest,1", layout: nil,
            fileURL: directory.appendingPathComponent("calibration.json"))
        store.applyInAppCalibration(layout: layout, displayName: "自定义布局",
                                    complete: session.canSaveExact)
        let model = makeModel(store: store, live: [])
        XCTAssertNotEqual(model.hostCalibrationLampState, .calibrated)
        XCTAssertEqual(model.hostCalibrationLampState.level, .amber,
                       "跳过/仅 PD 槽位保存后必须保持琥珀灯")
    }

    /// 跳过坏口允许保存部分布局并保持琥珀灯。
    func testWizardSkippedBadPortSavesPartialLayoutAndStaysAmber() async throws {
        let ports = [
            CalibrationPortObservation(
                id: "c:1", controller: "c", portNumber: 1, rid: 0,
                connected: false, transports: ["CC", "USB3"], physicalRoot: "hpm:c",
                usbLocation: "00100000", hasUSBDataEvidence: true),
        ]
        let source = SimulatedCalibrationObservationSource(ports: ports)
        let session = InAppCalibrationSession(slots: wizardSlots(2), source: source)
        await session.startSlot()
        source.setConnected("c:1", true)
        await session.detectChange()
        source.setConnected("c:1", false)
        await session.confirmRemoved()
        await session.confirmMapping()
        // 第 2 个槽位（坏口）直接跳过。
        await session.skipSlot()
        XCTAssertTrue(session.isComplete)
        XCTAssertFalse(session.canSaveExact)
        let layout = session.makeLayout(hostModel: "MacTest,1", displayName: "自定义布局")
        XCTAssertTrue(layout.partial)
        XCTAssertEqual(layout.skippedSlots, ["槽位 2"])

        let directory = try temporaryDirectory("skipped")
        defer { try? FileManager.default.removeItem(at: directory) }
        let store = makeStartupStore(
            host: "MacTest,1", layout: nil,
            fileURL: directory.appendingPathComponent("calibration.json"))
        store.applyInAppCalibration(layout: layout, displayName: "自定义布局",
                                    complete: session.canSaveExact)
        XCTAssertEqual(store.adoptedOverlay?.source, .customLayout)
        let model = makeModel(store: store, live: [])
        XCTAssertEqual(model.hostCalibrationLampState.level, .amber,
                       "跳过后保存必须保持琥珀灯（不得绿灯）")
    }

    /// 10 秒监听窗口：超时保持待确认，绝不真实等待 10 秒。
    func testWizardWindowTimeoutStaysPendingWithoutWaitingTenSeconds() async {
        let source = SimulatedCalibrationObservationSource(ports: [])
        let session = InAppCalibrationSession(slots: wizardSlots(1), source: source)
        session.listeningWindowSeconds = 0.15
        session.pollIntervalSeconds = 0.02
        let started = Date()
        await session.beginListeningForCurrentSlot()
        let elapsed = Date().timeIntervalSince(started)
        XCTAssertEqual(session.windowOutcome, .timedOut)
        XCTAssertEqual(session.step, .waitingForInsert, "超时保持待确认")
        XCTAssertTrue(session.statusMessage.contains("监听窗口结束"))
        XCTAssertLessThan(elapsed, 3, "窗口必须可注入，禁止真实等待 10 秒")
        XCTAssertFalse(session.isListening)
    }

    /// CC/USB 事件唤醒重采样：窗口内唯一新增被立即识别；同一次插线只记一次。
    func testWizardWindowFindsUniqueInsertionAndRecordsItOnce() async {
        let port = CalibrationPortObservation(
            id: "c:1", controller: "c", portNumber: 1, rid: 0,
            connected: false, transports: ["CC", "USB2"], physicalRoot: "hpm:c",
            usbLocation: "01100000", hasUSBDataEvidence: true)
        let source = SimulatedCalibrationObservationSource(ports: [port])
        let session = InAppCalibrationSession(slots: wizardSlots(1), source: source)
        session.listeningWindowSeconds = 2
        session.pollIntervalSeconds = 0.02

        let listening = Task { await session.beginListeningForCurrentSlot() }
        await waitUntil("窗口开始监听") { session.isListening }
        source.setConnected("c:1", true)
        session.notifyHostEvent(.usbDevice)
        session.notifyHostEvent(.ccConnection)
        await waitUntil("唯一新增被发现") { session.candidate != nil }
        await listening.value

        XCTAssertEqual(session.step, .waitingForRemoval)
        XCTAssertEqual(session.candidate?.portNumber, 1)
        XCTAssertEqual(session.windowOutcome, .candidateFound)
        XCTAssertEqual(session.hostEventWakeCount, 2,
                       "CC 与 USB 事件都必须触发唤醒重采样")
        XCTAssertEqual(session.lastHostEvent, .ccConnection)
        // 同一次插线只记一次：重复事件不会覆盖或产生第二个候选。
        let duplicate = session.evaluateInsertion(.success([CalibrationPortObservation(
            id: "c:1", controller: "c", portNumber: 1, rid: 0,
            connected: true, transports: ["CC", "USB2"], physicalRoot: "hpm:c",
            usbLocation: "01100000", hasUSBDataEvidence: true)]))
        if case .duplicateInsertion = duplicate {
            // expected
        } else {
            XCTFail("同一次插线必须识别为重复，实际：\(duplicate)")
        }
        XCTAssertEqual(session.associations.count, 0, "未确认前不得写入映射")
    }

    /// 两口同时变化 / 不同根同号 / 未拔出：全部保持待确认。
    func testWizardAmbiguousChangesStayPending() async {
        let portA = CalibrationPortObservation(
            id: "a:1", controller: "a", portNumber: 1, rid: 0,
            connected: false, transports: ["CC", "USB2"], physicalRoot: "hpm:a",
            hasUSBDataEvidence: true)
        let portB = CalibrationPortObservation(
            id: "b:1", controller: "b", portNumber: 1, rid: 1,
            connected: false, transports: ["CC", "USB2"], physicalRoot: "hpm:b",
            hasUSBDataEvidence: true)
        let source = SimulatedCalibrationObservationSource(ports: [portA, portB])
        let session = InAppCalibrationSession(slots: wizardSlots(1), source: source)
        await session.startSlot()
        // 两口同时变化（且同 PortNumber 跨 controller/物理根）→ 保持待确认。
        source.setConnected("a:1", true)
        source.setConnected("b:1", true)
        await session.detectChange()
        XCTAssertEqual(session.step, .waitingForInsert)
        XCTAssertNil(session.candidate)
        XCTAssertTrue(session.statusMessage.contains("跨控制器")
                      || session.statusMessage.contains("多个端口变化"),
                      "实际：\(session.statusMessage)")
        if case .pending = session.windowOutcome {
            // expected
        } else {
            XCTFail("歧义必须保持 pending，实际：\(session.windowOutcome)")
        }

        // 单口变化但同次还有移除（重新插拔/未拔出）→ 保持待确认。
        let session2Source = SimulatedCalibrationObservationSource(
            ports: [portA, portB, CalibrationPortObservation(
                id: "c:2", controller: "c", portNumber: 2, rid: 2,
                connected: false, transports: ["CC", "USB2"],
                physicalRoot: "hpm:c", hasUSBDataEvidence: true)])
        let session2 = InAppCalibrationSession(
            slots: wizardSlots(1), source: session2Source)
        session2Source.setConnected("a:1", true)
        await session2.startSlot()
        session2Source.setConnected("a:1", false)
        session2Source.setConnected("c:2", true)
        await session2.detectChange()
        XCTAssertEqual(session2.step, .waitingForInsert)
        XCTAssertTrue(session2.statusMessage.contains("移除")
                      || session2.statusMessage.contains("插拔"),
                      "实际：\(session2.statusMessage)")

        // 已发现候选但探针未拔出 → 保持等待移除。
        let single = SimulatedCalibrationObservationSource(ports: [portA])
        let session3 = InAppCalibrationSession(slots: wizardSlots(1), source: single)
        await session3.startSlot()
        single.setConnected("a:1", true)
        await session3.detectChange()
        XCTAssertEqual(session3.step, .waitingForRemoval)
        await session3.confirmRemoved()
        XCTAssertEqual(session3.step, .waitingForRemoval)
        XCTAssertTrue(session3.statusMessage.contains("仍检测到"))
    }

    /// 已映射槽位的同号跨根端口：保持待确认，绝不静默覆盖已有映射。
    func testWizardSamePortNumberAcrossPhysicalRootsStaysPending() async {
        let portA = CalibrationPortObservation(
            id: "a:1", controller: "a", portNumber: 1, rid: 0,
            connected: false, transports: ["CC", "USB2"], physicalRoot: "hpm:a",
            hasUSBDataEvidence: true)
        let portB = CalibrationPortObservation(
            id: "b:1", controller: "b", portNumber: 1, rid: 1,
            connected: false, transports: ["CC", "USB2"], physicalRoot: "hpm:b",
            hasUSBDataEvidence: true)
        let source = SimulatedCalibrationObservationSource(ports: [portA, portB])
        let session = InAppCalibrationSession(slots: wizardSlots(2), source: source)
        await session.startSlot()
        source.setConnected("a:1", true)
        await session.detectChange()
        source.setConnected("a:1", false)
        await session.confirmRemoved()
        await session.confirmMapping()
        XCTAssertEqual(session.associations["S1"]?.portNumber, 1)
        // 下一个槽位：同 PortNumber 但不同 controller/物理根 → 待确认。
        await session.startSlot()
        source.setConnected("b:1", true)
        await session.detectChange()
        XCTAssertEqual(session.step, .waitingForInsert)
        XCTAssertTrue(session.statusMessage.contains("另一物理根"),
                      "实际：\(session.statusMessage)")
        XCTAssertEqual(session.associations.count, 1, "不得静默新增第二个同号映射")
    }

    /// 完整 USB 数据证据的正常校准仍可保存为精确校准（正向对照）。
    func testWizardCompleteUSBEvidenceSavesExactCalibration() async throws {
        let observations = (1...3).map { index in
            CalibrationPortObservation(
                id: "c:\(index)", controller: "c", portNumber: index, rid: index - 1,
                connected: false, transports: ["CC", "USB2", "USB3"],
                physicalRoot: "hpm:c",
                usbLocation: String(format: "%02d100000", index),
                hasUSBDataEvidence: true)
        }
        let source = SimulatedCalibrationObservationSource(ports: observations)
        let session = InAppCalibrationSession(slots: wizardSlots(3), source: source)
        for observation in observations {
            await session.startSlot()
            source.setConnected(observation.id, true)
            await session.detectChange()
            source.setConnected(observation.id, false)
            await session.confirmRemoved()
            await session.confirmMapping()
        }
        XCTAssertTrue(session.isComplete)
        XCTAssertTrue(session.canSaveExact)
        XCTAssertTrue(session.purePDOnlySlotIDs.isEmpty)
        let layout = session.makeLayout(hostModel: "MacTest,1", displayName: "本机校准")
        XCTAssertFalse(layout.partial)
        XCTAssertEqual(layout.slots.compactMap(\.rid), [0, 1, 2])

        let directory = try temporaryDirectory("exact")
        defer { try? FileManager.default.removeItem(at: directory) }
        let store = makeStartupStore(
            host: "MacTest,1", layout: nil,
            fileURL: directory.appendingPathComponent("calibration.json"))
        store.applyInAppCalibration(layout: layout, displayName: "本机校准",
                                    complete: session.canSaveExact)
        let model = makeModel(store: store, live: [])
        XCTAssertTrue(model.hasCompleteVerifiedHostCalibration)
        XCTAssertEqual(model.hostCalibrationLampState, .calibrated,
                       "本机完成全部口精确校准必须绿灯")
    }

    // =========================================================================
    // MARK: - 越界/冻结资产自检（行为测试不替代，但此处只验证 A2 未依赖禁用 API）
    // =========================================================================

    func testSyntheticDefaultOriginTextsAreExplicit() {
        XCTAssertEqual(PortBindingOrigin.syntheticDefault.displayText, "合成默认行")
        XCTAssertEqual(PortBindingOrigin.builtInVerified.displayText, "内置已验证")
        XCTAssertEqual(PortBindingOrigin.userPersisted.displayText, "用户持久化绑定")
        XCTAssertFalse(PortBindingOrigin.syntheticDefault.isControlEligible)
        XCTAssertTrue(PortBindingOrigin.builtInVerified.isControlEligible)
        XCTAssertTrue(PortBindingOrigin.userPersisted.isControlEligible)
    }
}

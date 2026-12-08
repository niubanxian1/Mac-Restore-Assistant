// R11_31_6ControllerMismatchFixTests.swift
// MRA R11.31.6 — 内置 / 同步端口 `controller` 类名污染导致实机「检测到未归属」回归测试（先红后绿）。
//
// 根因：`CalibrationStore.defaultPorts(for:)` 把 builtin `slot.binding` 的第 2 段
// 驱动类名（AppleHPMDeviceHALType3 / AppleHPMDevice）写进了
// `PortCalibrationEntry.controller`；而真实 `HostPortTextParser.parse` 产出的
// `LiveHostPort.controller` 是运行时十六进制 IORegistry ID（如 1000005fe），
// 于是 `entry.controller == nil || entry.controller == live.controller` 永远为 false，
// 即使 location / RID / portNumber 全对也会被判「未归属」。
//
// 本文件全部通过真实 `ioreg` 文本经 `HostPortTextParser.parse(...)` 构造
// LiveHostPort（不使用手写类名 mock），覆盖 T1–T6。
//
// 红线：无硬件、无 GUI、无设备指令；仅读写临时目录。

import XCTest
@testable import DeviceCapturePrototype
import MRAHelperCore
import Foundation

@MainActor
final class R11_31_6ControllerMismatchFixTests: XCTestCase {

    // MARK: - 内置布局夹具（读取仓库内 builtin-calibrations.json）

    private struct HostDatabase: Decodable {
        let hosts: [String: BuiltInLayout]
    }

    private var builtinDatabase: [String: BuiltInLayout] {
        get throws {
            let sourceRoot = URL(fileURLWithPath: #filePath)
                .deletingLastPathComponent() // DeviceCapturePrototypeTests
                .deletingLastPathComponent() // Tests
                .deletingLastPathComponent() // App
                .appendingPathComponent("Sources/DeviceCapturePrototype")
            let data = try Data(contentsOf: sourceRoot.appendingPathComponent("builtin-calibrations.json"))
            return try JSONDecoder().decode(HostDatabase.self, from: data).hosts
        }
    }

    private func layout(_ host: String) throws -> BuiltInLayout {
        try XCTUnwrap(try builtinDatabase[host], "内置校准缺少 \(host)")
    }

    private func makeStore(
        host: String,
        layout: BuiltInLayout?,
        fileURL: URL
    ) -> CalibrationStore {
        let database = layout.map { [host: $0] } ?? [:]
        return CalibrationStore(startupFileURL: fileURL) {
            (database: database, shared: [], notes: [], host: host)
        }
    }

    private func temporaryCalibrationURL(_ tag: String) throws -> (url: URL, directory: URL) {
        let directory = FileManager.default.temporaryDirectory
            .appendingPathComponent("r11316-\(tag)-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        return (directory.appendingPathComponent("calibration.json"), directory)
    }

    // MARK: - 真实 ioreg 文本 → LiveHostPort

    /// 生成真实格式的 `ioreg -r -c AppleHPM -l` 文本：每个控制器节点
    /// `+-o AppleHPMARMI2C  <class AppleHPMARMI2C, id 0x<hex>, ...>` + RID，
    /// 子节点 AppleHPMDevice/Port 携带 PortNumber（parser 必须忽略 Device 自身 id）。
    private func ioregText(_ entries: [(id: String, rid: Int, portNumber: Int)]) -> String {
        entries.map { entry in
            """
            +-o AppleHPMARMI2C  <class AppleHPMARMI2C, id 0x\(entry.id), registered, matched, active, busy 0 (1 ms), retain 8>
              | {
              |   "RID" = \(entry.rid)
              | }
              +-o AppleHPMDevice@3F  <class AppleHPMDeviceHALType3, id 0x\(entry.id)01, registered, matched, active, busy 0 (1 ms), retain 8>
                +-o Port-USB-C@1  <class AppleTCControllerType10, id 0x\(entry.id)02, registered, matched, active, busy 0 (1 ms), retain 8>
                  | {
                  |   "PortNumber" = \(entry.portNumber)
                  |   "ParentBuiltInPortTypeDescription" = "USB-C"
                  | }
            """
        }.joined(separator: "\n")
    }

    private func livePorts(from text: String) -> [LiveHostPort] {
        HostPortTextParser.parse(text).map { LiveHostPort($0) }
    }

    /// Mac18,5（Mac mini M6）三个真实十六进制控制器：
    /// R1 = P4/RID3、R2 = P1/RID0（00100000）、R3 = P2/RID1。
    private func macMiniLivePorts() -> [LiveHostPort] {
        livePorts(from: ioregText([
            (id: "1000005fe", rid: 0, portNumber: 1),
            (id: "1000005e9", rid: 3, portNumber: 4),
            (id: "1000005c1", rid: 1, portNumber: 2),
        ]))
    }

    /// MacBookPro18,2：S3 = P1/RID0、S4 = P2/RID1、S5 = P3/RID2。
    private func macBookProLivePorts() -> [LiveHostPort] {
        livePorts(from: ioregText([
            (id: "1000005fe", rid: 0, portNumber: 1),
            (id: "1000005e9", rid: 1, portNumber: 2),
            (id: "1000005c1", rid: 2, portNumber: 3),
        ]))
    }

    private func freshReadState() -> HostPortReadState {
        .success(at: Date())
    }

    private func dfuDevice(location: String, ecid: String = "0012682E0CFB401E") -> ObservedDevice {
        ObservedDevice(
            id: "ecid:\(ecid)",
            ecid: ecid,
            mode: .dfu,
            locationID: location,
            product: "Apple Mobile Device (DFU Mode)",
            serial: "ECID:\(ecid)")
    }

    private func entry(_ slot: String, in ports: [PortCalibrationEntry]) -> PortCalibrationEntry? {
        ports.first { $0.physicalPort == slot }
    }

    private func normalized(_ value: String) -> String {
        value.trimmingCharacters(in: .whitespacesAndNewlines)
            .replacingOccurrences(of: "0x", with: "", options: .caseInsensitive)
            .uppercased()
    }

    /// 断言某个 USB location 唯一解析到指定物理槽位（R2 等）。
    private func assertUniqueResolution(
        location: String,
        expectedSlot: String,
        store: CalibrationStore,
        live: [LiveHostPort],
        host: String,
        file: StaticString = #filePath,
        line: UInt = #line
    ) throws {
        let resolved = PortAssociationResolver.resolve(
            locationID: location,
            calibratedPorts: store.ports,
            livePorts: live)
        let resolvedID = try XCTUnwrap(resolved, "\(host) \(location) 必须唯一解析", file: file, line: line)
        let expected = try XCTUnwrap(
            entry(expectedSlot, in: store.ports), "缺少 \(expectedSlot)", file: file, line: line)
        let expectedLive = try XCTUnwrap(
            live.first {
                $0.portNumber == expected.portNumber
                    && $0.rid == Int(expected.rid)
            },
            "\(expectedSlot) 缺少对应 live port", file: file, line: line)
        XCTAssertEqual(resolvedID, expectedLive.id, "\(host) \(location) 应解析到 \(expectedSlot)", file: file, line: line)
    }

    // MARK: - T1 Mac18,5 首次启动 / 迁移后真机归属

    func testT1MacMiniDefaultPortsResolveToR2OnRealHexRegistryID() throws {
        let (url, directory) = try temporaryCalibrationURL("t1")
        defer { try? FileManager.default.removeItem(at: directory) }
        // 不预置文件：走首次启动 defaultPorts 路径。
        let store = makeStore(host: "Mac18,5", layout: try layout("Mac18,5"), fileURL: url)
        let live = macMiniLivePorts()
        XCTAssertEqual(live.count, 3, "ioreg 解析必须得到 3 个真实控制器")

        // 契约 A：内置行不得写入驱动类名 controller。
        for row in store.ports {
            XCTAssertNil(row.controller, "内置端口行 \(row.physicalPort) 不得写入 controller 类名：\(row.controller ?? "nil")")
            XCTAssertNotNil(row.portNumber, "内置端口行必须保留 portNumber")
        }
        XCTAssertEqual(store.ports.map(\.physicalPort).sorted(), ["R1", "R2", "R3"])

        try assertUniqueResolution(location: "00100000", expectedSlot: "R2", store: store, live: live, host: "Mac18,5")
        // 其它两个真实控制器也必须能被 (portNumber, rid) 唯一识别（同 location 为空时不误判）。
        let r1 = try XCTUnwrap(entry("R1", in: store.ports))
        let r1Live = try XCTUnwrap(live.first { $0.portNumber == r1.portNumber && $0.rid == Int(r1.rid) })
        XCTAssertEqual(r1Live.controller, "1000005e9", "live controller 必须来自 ioreg 十六进制 ID")

        let targets = UnassignedDFUDiagnosis.targets(
            devices: [dfuDevice(location: "00100000")],
            livePorts: live,
            calibrationPorts: store.ports,
            portReadState: freshReadState())
        XCTAssertTrue(targets.isEmpty, "真机唯一归属后不得出现「未归属」提示：\(targets.map(\.reason))")
    }

    // MARK: - T2 MacBookPro18,2 首次启动真机归属

    func testT2MacBookProDefaultPortsResolveAllLocationsOnRealHexRegistryID() throws {
        let (url, directory) = try temporaryCalibrationURL("t2")
        defer { try? FileManager.default.removeItem(at: directory) }
        let store = makeStore(host: "MacBookPro18,2",
                              layout: try layout("MacBookPro18,2"),
                              fileURL: url)
        let live = macBookProLivePorts()
        XCTAssertEqual(live.count, 3)

        for row in store.ports {
            XCTAssertNil(row.controller, "内置行 \(row.physicalPort) 不得写入类名 controller")
        }
        XCTAssertEqual(store.ports.map(\.physicalPort).sorted(), ["S3", "S4", "S5"])

        try assertUniqueResolution(location: "00100000", expectedSlot: "S3", store: store, live: live, host: "MacBookPro18,2")
        try assertUniqueResolution(location: "01100000", expectedSlot: "S4", store: store, live: live, host: "MacBookPro18,2")
        try assertUniqueResolution(location: "02100000", expectedSlot: "S5", store: store, live: live, host: "MacBookPro18,2")

        let targets = UnassignedDFUDiagnosis.targets(
            devices: [
                dfuDevice(location: "00100000", ecid: "0012682E0CFB401E"),
                dfuDevice(location: "01100000", ecid: "0012682E0CFB402E"),
                dfuDevice(location: "02100000", ecid: "0012682E0CFB403E"),
            ],
            livePorts: live,
            calibrationPorts: store.ports,
            portReadState: freshReadState())
        XCTAssertTrue(targets.isEmpty, "三个端口唯一归属后不得出现未归属：\(targets.map(\.reason))")
    }

    // MARK: - T3 已落盘 R11.31.5 脏 controller 启动自愈

    func testT3StartupHealsPersistedDriverClassNameControllerForBothHosts() throws {
        // Mac18,5：R11.31.4 / R11.31.5 写盘的 AppleHPMDeviceHALType3
        let (miniURL, miniDir) = try temporaryCalibrationURL("t3-mini")
        defer { try? FileManager.default.removeItem(at: miniDir) }
        let miniLayout = try layout("Mac18,5")
        let dirtyMini = CalibrationDocument(
            models: [],
            ports: Self.dirtyRows(layout: miniLayout, controller: "AppleHPMDeviceHALType3"),
            selectedPort: "R2")
        try JSONEncoder.prettyMRA.encode(dirtyMini).write(to: miniURL)
        let miniStore = makeStore(host: "Mac18,5", layout: miniLayout, fileURL: miniURL)
        for row in miniStore.ports {
            XCTAssertNil(row.controller, "启动自愈必须清除 \(row.physicalPort) 的类名 controller")
        }
        let persistedMini = try JSONDecoder().decode(
            CalibrationDocument.self, from: Data(contentsOf: miniURL))
        XCTAssertFalse(
            persistedMini.ports.contains { ($0.controller ?? "").hasPrefix("AppleHPM") },
            "脏 controller 必须持久化清除，实际：\(persistedMini.ports.compactMap(\.controller))")
        XCTAssertTrue(miniStore.saveMessage.contains("清除") || miniStore.saveMessage.contains("修复"),
                      "自愈必须给出清晰 saveMessage，实际：\(miniStore.saveMessage)")
        try assertUniqueResolution(location: "00100000", expectedSlot: "R2",
                                   store: miniStore, live: macMiniLivePorts(), host: "Mac18,5")

        // MacBookPro18,2：AppleHPMDevice
        let (proURL, proDir) = try temporaryCalibrationURL("t3-pro")
        defer { try? FileManager.default.removeItem(at: proDir) }
        let proLayout = try layout("MacBookPro18,2")
        let dirtyPro = CalibrationDocument(
            models: [],
            ports: Self.dirtyRows(layout: proLayout, controller: "AppleHPMDevice"),
            selectedPort: "S3")
        try JSONEncoder.prettyMRA.encode(dirtyPro).write(to: proURL)
        let proStore = makeStore(host: "MacBookPro18,2", layout: proLayout, fileURL: proURL)
        for row in proStore.ports {
            XCTAssertNil(row.controller, "启动自愈必须清除 \(row.physicalPort) 的类名 controller")
        }
        try assertUniqueResolution(location: "00100000", expectedSlot: "S3",
                                   store: proStore, live: macBookProLivePorts(), host: "MacBookPro18,2")
    }

    private static func dirtyRows(layout: BuiltInLayout, controller: String) -> [PortCalibrationEntry] {
        CalibrationStore.defaultPorts(for: layout).map { row in
            var dirty = row
            dirty.controller = controller
            return dirty
        }
    }

    // MARK: - T4 合法十六进制 controller 保留不误清

    func testT4ValidHexRegistryControllerIsPreservedByStartupHealing() throws {
        let (url, directory) = try temporaryCalibrationURL("t4")
        defer { try? FileManager.default.removeItem(at: directory) }
        let miniLayout = try layout("Mac18,5")
        var rows = try CalibrationStore.defaultPorts(for: miniLayout)
        let r2Index = try XCTUnwrap(rows.firstIndex { $0.physicalPort == "R2" })
        rows[r2Index].controller = "1000005fe" // 合法十六进制 IORegistry ID（用户手动保存）
        let doc = CalibrationDocument(models: [], ports: rows, selectedPort: "R2")
        try JSONEncoder.prettyMRA.encode(doc).write(to: url)

        let store = makeStore(host: "Mac18,5", layout: miniLayout, fileURL: url)
        XCTAssertEqual(store.ports[r2Index].controller, "1000005fe",
                       "合法十六进制 controller 不得被自愈清空")
        // 该行仍应参与精确匹配（live controller == 1000005fe）。
        let live = macMiniLivePorts()
        let row = store.ports[r2Index]
        let liveRow = try XCTUnwrap(live.first {
            $0.portNumber == row.portNumber && $0.rid == Int(row.rid)
        })
        let resolved = PortAssociationResolver.resolve(
            locationID: row.location,
            calibratedPorts: store.ports,
            livePorts: live)
        XCTAssertEqual(resolved, liveRow.id, "合法 hex controller 行必须可解析")
    }

    // MARK: - T5 下游匹配：resolvePortSelection / calibrationEntry / isPortEnabled / portsSynced / apply

    func testT5ControllerNilWithPortNumberMatchesDownstreamLookups() throws {
        let (url, directory) = try temporaryCalibrationURL("t5")
        defer { try? FileManager.default.removeItem(at: directory) }
        let miniLayout = try layout("Mac18,5")
        let store = makeStore(host: "Mac18,5", layout: miniLayout, fileURL: url)
        let live = macMiniLivePorts()
        let model = DeviceControlModel(
            calibration: store,
            livePorts: live,
            persistPortSelection: false,
            startLiveWork: false)

        // 1) 默认选中 R2（controller == nil 且 portNumber != nil）。
        let selected = model.resolvePortSelection(preferred: "R2", matched: live)
        let r2 = try XCTUnwrap(entry("R2", in: store.ports))
        let r2Live = try XCTUnwrap(live.first { $0.portNumber == r2.portNumber && $0.rid == Int(r2.rid) })
        XCTAssertEqual(selected, r2Live.id, "preferred R2 必须按 (portNumber, rid) 唯一解析")
        XCTAssertNil(model.resolvePortSelection(preferred: "", matched: live),
                     "空 preferred 下多端口不得按列表顺序猜测")

        // 2) calibrationEntry(for:) 必须命中 controller==nil 的内置行。
        let matchedEntry = try XCTUnwrap(model.calibrationEntry(for: r2Live),
                                        "controller==nil + portNumber 必须命中内置行")
        XCTAssertEqual(matchedEntry.physicalPort, "R2")

        // 3) isPortEnabled：停用 R2 后该端口必须隐藏（不改写 builtInSlot 逻辑）。
        XCTAssertTrue(model.isPortEnabled(r2Live))
        store.ports[store.ports.firstIndex { $0.physicalPort == "R2" }!].isEnabled = false
        XCTAssertFalse(model.isPortEnabled(r2Live), "停用行必须隐藏")
        store.ports[store.ports.firstIndex { $0.physicalPort == "R2" }!].isEnabled = true
        XCTAssertTrue(model.isPortEnabled(r2Live))

        // 4) portsSynced：用户已绑定 location 但改过 physicalPort 名（R11.31.5 旧文件）
        //    必须按 (portNumber, rid) 保留 location，且不重复保留 untouched。
        var renamed = try CalibrationStore.defaultPorts(for: miniLayout)
        for index in renamed.indices {
            renamed[index].controller = nil
            renamed[index].physicalPort = "用户端口-\(renamed[index].physicalPort)"
        }
        renamed[0].location = "0A100000" // R1（P4/RID3）
        renamed[2].location = "0A120000" // R3（P2/RID1）
        let synced = CalibrationStore.portsSynced(
            from: miniLayout, existing: renamed, mergeUnmatched: true)
        XCTAssertEqual(synced.count, 3, "去重后不得重复保留 untouched 行，实际：\(synced.map(\.physicalPort))")
        XCTAssertEqual(try entry("R1", in: synced)?.location, "0A100000", "(portNumber,rid) 必须保留用户 location")
        XCTAssertEqual(try entry("R3", in: synced)?.location, "0A120000")
        XCTAssertEqual(try entry("R2", in: synced)?.location, "00100000", "未绑定行采用槽位默认 location")

        // 5) applyInAppCalibration 后保留 R1/R3 用户已绑定 location。
        let (applyURL, applyDir) = try temporaryCalibrationURL("t5-apply")
        defer { try? FileManager.default.removeItem(at: applyDir) }
        try JSONEncoder.prettyMRA.encode(
            CalibrationDocument(models: [], ports: renamed, selectedPort: "R2")
        ).write(to: applyURL)
        let applyStore = makeStore(host: "Mac18,5", layout: miniLayout, fileURL: applyURL)
        applyStore.applyInAppCalibration(layout: miniLayout, displayName: "Mac mini M6", complete: true)
        XCTAssertEqual(try entry("R1", in: applyStore.ports)?.location, "0A100000",
                       "applyInAppCalibration 后必须保留 R1 用户 location")
        XCTAssertEqual(try entry("R3", in: applyStore.ports)?.location, "0A120000")
        for row in applyStore.ports {
            XCTAssertNil(row.controller, "apply 后内置行 controller 必须为 nil：\(row.physicalPort)")
        }
    }

    // MARK: - T7 跨重启旧十六进制 controller 运行时自愈与 fail-closed（契约 B2）

    /// 旧开机写入的十六进制 controller（如 1000004a1）在重启后失效；
    /// applyDiscoveredPorts 收到本次开机的真实 livePorts 时必须自愈。
    func testT7StaleHexControllerIsReconciledAtRuntimeAndStaysFailClosedWhenAmbiguous() throws {
        // ---- 场景 1：唯一 (portNumber, rid) 命中 → 清空旧 controller 并落盘。
        let (url, directory) = try temporaryCalibrationURL("t7-heal")
        defer { try? FileManager.default.removeItem(at: directory) }
        let miniLayout = try layout("Mac18,5")
        var staleRows = try CalibrationStore.defaultPorts(for: miniLayout)
        let r2Index = try XCTUnwrap(staleRows.firstIndex { $0.physicalPort == "R2" })
        staleRows[r2Index].controller = "1000004a1" // 上次开机的 IORegistry ID
        staleRows[r2Index].location = "00100000"
        staleRows[r2Index].portNumber = 1
        staleRows[r2Index].rid = "0"
        try JSONEncoder.prettyMRA.encode(
            CalibrationDocument(models: [], ports: staleRows, selectedPort: "R2")
        ).write(to: url)

        let store = makeStore(host: "Mac18,5", layout: miniLayout, fileURL: url)
        XCTAssertEqual(store.ports[r2Index].controller, "1000004a1", "旧 hex controller 启动时不在 known live 列表，先保留")
        let model = DeviceControlModel(
            calibration: store,
            livePorts: [],
            persistPortSelection: false,
            startLiveWork: false)

        let newLive = livePorts(from: ioregText([
            (id: "1000005e9", rid: 0, portNumber: 1), // 本次开机新 ID
            (id: "1000005fe", rid: 3, portNumber: 4),
            (id: "1000005c1", rid: 1, portNumber: 2),
        ]))
        model.applyDiscoveredPorts(newLive, persistCalibration: true)

        XCTAssertNil(store.ports[r2Index].controller,
                     "旧开机十六进制 controller 必须在上报新 livePorts 时自愈清空")
        XCTAssertEqual(store.ports[r2Index].rid, "0", "自愈必须保留 rid")
        XCTAssertEqual(store.ports[r2Index].portNumber, 1, "自愈必须保留 portNumber")
        XCTAssertEqual(store.ports[r2Index].location, "00100000", "自愈必须保留 location")
        XCTAssertEqual(store.ports[r2Index].physicalPort, "R2", "自愈必须保留 physicalPort")
        XCTAssertEqual(store.ports[r2Index].label, "背面中", "自愈必须保留 label")
        // 落盘：磁盘上 controller 必须已是 nil。
        let saved = try JSONDecoder().decode(
            CalibrationDocument.self, from: Data(contentsOf: url))
        XCTAssertNil(try XCTUnwrap(saved.ports.first { $0.physicalPort == "R2" }).controller,
                     "persistCalibration == true 时必须把自愈结果落盘")
        try assertUniqueResolution(location: "00100000", expectedSlot: "R2",
                                   store: store, live: newLive, host: "Mac18,5")

        // ---- 场景 2：同一 (portNumber, rid) 命中两个不同 controller → fail-closed 不清空。
        let (ambiguousURL, ambiguousDir) = try temporaryCalibrationURL("t7-ambiguous")
        defer { try? FileManager.default.removeItem(at: ambiguousDir) }
        let ambiguousStore = makeStore(host: "Mac18,5", layout: miniLayout, fileURL: ambiguousURL)
        var ambiguousRows = ambiguousStore.ports
        let ambiguousIndex = try XCTUnwrap(ambiguousRows.firstIndex { $0.physicalPort == "R2" })
        ambiguousRows[ambiguousIndex].controller = "1000004a1"
        ambiguousRows[ambiguousIndex].portNumber = 1
        ambiguousRows[ambiguousIndex].rid = "0"
        ambiguousStore.ports = ambiguousRows
        let ambiguousModel = DeviceControlModel(
            calibration: ambiguousStore,
            livePorts: [],
            persistPortSelection: false,
            startLiveWork: false)
        let ambiguousLive = livePorts(from: ioregText([
            (id: "1000005e9", rid: 0, portNumber: 1),
            (id: "1000005aa", rid: 0, portNumber: 1),
        ]))
        ambiguousModel.applyDiscoveredPorts(ambiguousLive, persistCalibration: true)
        XCTAssertEqual(ambiguousStore.ports[ambiguousIndex].controller, "1000004a1",
                       "livePorts 中 (portNumber, rid) 命中多个时 fail-closed，绝不清空旧 controller")

        // ---- 场景 3：controller 在本次 livePorts 中命中 → 保留原样不清空。
        let (liveURL, liveDir) = try temporaryCalibrationURL("t7-live")
        defer { try? FileManager.default.removeItem(at: liveDir) }
        let liveStore = makeStore(host: "Mac18,5", layout: miniLayout, fileURL: liveURL)
        var liveRows = liveStore.ports
        let liveIndex = try XCTUnwrap(liveRows.firstIndex { $0.physicalPort == "R2" })
        liveRows[liveIndex].controller = "1000005e9"
        liveRows[liveIndex].portNumber = 1
        liveRows[liveIndex].rid = "0"
        liveStore.ports = liveRows
        let liveModel = DeviceControlModel(
            calibration: liveStore,
            livePorts: [],
            persistPortSelection: false,
            startLiveWork: false)
        liveModel.applyDiscoveredPorts(
            livePorts(from: ioregText([(id: "1000005e9", rid: 0, portNumber: 1)])),
            persistCalibration: true)
        XCTAssertEqual(liveStore.ports[liveIndex].controller, "1000005e9",
                       "本次开机仍有效的 controller 必须保留")
    }

    // MARK: - T6 双控制器同 (portNumber, rid) 仍 fail-closed

    func testT6DuplicatePortNumberAndRIDAcrossControllersStaysFailClosed() throws {
        let (url, directory) = try temporaryCalibrationURL("t6")
        defer { try? FileManager.default.removeItem(at: directory) }
        let miniLayout = try layout("Mac18,5")
        let store = makeStore(host: "Mac18,5", layout: miniLayout, fileURL: url)

        // 两个不同十六进制 controller，但相同 portNumber=1 / rid=0。
        let ambiguousLive = livePorts(from: ioregText([
            (id: "1000005fe", rid: 0, portNumber: 1),
            (id: "1000005aa", rid: 0, portNumber: 1),
        ]))
        XCTAssertEqual(ambiguousLive.count, 2)

        let resolved = PortAssociationResolver.resolve(
            locationID: "00100000",
            calibratedPorts: store.ports,
            livePorts: ambiguousLive)
        XCTAssertNil(resolved, "同一 (portNumber, rid) 命中多个 live port 时必须 fail-closed")

        let reason = UnassignedDFUDiagnosis.reason(
            for: dfuDevice(location: "00100000"),
            livePorts: ambiguousLive,
            calibrationPorts: store.ports,
            portReadState: freshReadState())
        XCTAssertEqual(reason, .ambiguousLivePort, "歧义必须显式报 ambiguousLivePort，绝不猜测")
    }
}

// MARK: - 兼容便捷编码器（仅测试内使用）

private extension JSONEncoder {
    static var prettyMRA: JSONEncoder {
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.prettyPrinted, .sortedKeys]
        return encoder
    }
}

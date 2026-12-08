import XCTest
@testable import DeviceCapturePrototype
import Foundation

/// R11.31.4 A1–A4 — Mac mini M4/M6 rear port naming, REAR ordering, built-in
/// default calibration rows and the adaptive location map.
@MainActor
final class R11_31_4MacMiniLayoutTests: XCTestCase {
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

    private var builtinJSONURL: URL {
        sourceRoot.appendingPathComponent("builtin-calibrations.json")
    }

    private var contentViewURL: URL {
        sourceRoot.appendingPathComponent("ContentView.swift")
    }

    private func database() throws -> [String: BuiltInLayout] {
        let data = try Data(contentsOf: builtinJSONURL)
        return try JSONDecoder().decode(HostDatabase.self, from: data).hosts
    }

    private func layout(_ host: String) throws -> BuiltInLayout {
        let hosts = try database()
        return try XCTUnwrap(hosts[host], "内置校准缺少 \(host)")
    }

    private func prettyJSON<T: Encodable>(_ value: T) throws -> Data {
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.prettyPrinted, .sortedKeys]
        return try encoder.encode(value)
    }

    private func temporaryCalibrationURL() throws -> (url: URL, directory: URL) {
        let directory = FileManager.default.temporaryDirectory
            .appendingPathComponent("r11314-a-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        return (directory.appendingPathComponent("calibration.json"), directory)
    }

    private func makeStartupStore(host: String,
                                  layout: BuiltInLayout?,
                                  fileURL: URL) -> CalibrationStore {
        let database = layout.map { [host: $0] } ?? [:]
        return CalibrationStore(startupFileURL: fileURL) {
            (database: database, shared: [], notes: [], host: host)
        }
    }

    private func rearSlot(_ layout: BuiltInLayout, _ slot: String) throws -> BuiltInSlot {
        try XCTUnwrap(layout.slots.first { $0.slot == slot })
    }

    // MARK: - A1: Mac mini rear physical naming / default location

    func testMacMiniM6AndM4RearSlotsCarryOwnerConfirmedPhysicalNames() throws {
        let hosts = try database()
        for host in ["Mac18,5", "Mac16,10"] {
            let mini = try XCTUnwrap(hosts[host], host)
            let r1 = try rearSlot(mini, "R1")
            let r2 = try rearSlot(mini, "R2")
            let r3 = try rearSlot(mini, "R3")
            XCTAssertEqual(r1.face, "REAR", host)
            XCTAssertEqual(r2.face, "REAR", host)
            XCTAssertEqual(r3.face, "REAR", host)
            XCTAssertEqual(r1.physicalName, "背面左", host)
            XCTAssertEqual(r2.physicalName, "背面中", host)
            XCTAssertEqual(r3.physicalName, "背面右", host)
            // Owner-confirmed real-device mapping: R2 = PortNumber 1 / RID 0.
            XCTAssertEqual(r1.portNumber, 4, host)
            XCTAssertEqual(r1.rid, 3, host)
            XCTAssertEqual(r2.portNumber, 1, host)
            XCTAssertEqual(r2.rid, 0, host)
            XCTAssertEqual(r3.portNumber, 2, host)
            XCTAssertEqual(r3.rid, 1, host)
        }
    }

    func testOnlyMacMiniM6RearMiddleCarriesDefaultLocation() throws {
        let hosts = try database()
        let m6 = try XCTUnwrap(hosts["Mac18,5"])
        XCTAssertEqual(try rearSlot(m6, "R2").defaultLocation, "00100000")
        XCTAssertNil(try rearSlot(m6, "R1").defaultLocation)
        XCTAssertNil(try rearSlot(m6, "R3").defaultLocation)
        // No other slot in the whole built-in database may invent a location.
        for (host, layout) in hosts {
            for slot in layout.slots where slot.defaultLocation != nil {
                XCTAssertEqual(host, "Mac18,5", host)
                XCTAssertEqual(slot.slot, "R2", host)
                XCTAssertEqual(slot.defaultLocation, "00100000", host)
            }
        }
        // The bundled resource (what the app actually loads at runtime) must
        // carry the same owner-confirmed data.
        let bundled = BuiltInCalibration.load().database
        for host in ["Mac18,5", "Mac16,10"] {
            XCTAssertEqual(bundled[host]?.slots.first { $0.slot == "R2" }?.physicalName,
                           "背面中", host)
        }
        XCTAssertEqual(bundled["Mac18,5"]?.slots.first { $0.slot == "R2" }?.defaultLocation,
                       "00100000")
        // Existing laptop/layout data is unchanged by this change.
        let pro = try XCTUnwrap(hosts["MacBookPro18,2"])
        XCTAssertEqual(try rearSlot(pro, "S3").physicalName, "左侧上方")
        XCTAssertEqual(try rearSlot(pro, "S4").physicalName, "左侧下方")
        XCTAssertEqual(try rearSlot(pro, "S5").physicalName, "右侧")
    }

    func testLegacyJSONWithoutDefaultLocationStillDecodes() throws {
        let json = """
        {"hosts": {"Legacy,1": {"displayName": "legacy", "sourceFile": "f.zip",
        "slots": [{"slot": "R1", "face": "REAR", "portNumber": 4, "rid": 3,
        "binding": "Legacy,1|AppleHPMDeviceHALType3|4|3", "physicalName": "背面左"}],
        "partial": false, "skippedSlots": [], "generatedAt": ""}}}
        """
        let decoded = try JSONDecoder().decode(HostDatabase.self, from: Data(json.utf8))
        let slot = try XCTUnwrap(decoded.hosts["Legacy,1"]?.slots.first)
        XCTAssertNil(slot.defaultLocation)
        XCTAssertEqual(slot.physicalName, "背面左")
    }

    // MARK: - A2: REAR ordering left → middle → right

    func testMacMiniDisplayPortOrderIsRearLeftMiddleRight() throws {
        let mini = try layout("Mac18,5")
        let store = CalibrationStore(
            testingDocument: CalibrationDocument(models: [], ports: [], selectedPort: ""),
            hostModel: "Mac18,5",
            builtInLayout: mini)
        let live = [
            LiveHostPort(controller: "AppleHPMDeviceHALType3", portNumber: 1, rid: 0),
            LiveHostPort(controller: "AppleHPMDeviceHALType3", portNumber: 2, rid: 1),
            LiveHostPort(controller: "AppleHPMDeviceHALType3", portNumber: 4, rid: 3),
        ]
        let model = DeviceControlModel(calibration: store, livePorts: live, startLiveWork: false)
        XCTAssertEqual(model.orderedDisplayPorts.map { model.label(for: $0) },
                       ["背面左", "背面中", "背面右"])
    }

    func testMacBookProDisplayPortOrderHasNoRegression() throws {
        let pro = try layout("MacBookPro18,2")
        let store = CalibrationStore(
            testingDocument: CalibrationDocument(models: [], ports: [], selectedPort: ""),
            hostModel: "MacBookPro18,2",
            builtInLayout: pro)
        let live = [
            LiveHostPort(controller: "AppleHPMDevice", portNumber: 3, rid: 2),
            LiveHostPort(controller: "AppleHPMDevice", portNumber: 1, rid: 0),
            LiveHostPort(controller: "AppleHPMDevice", portNumber: 2, rid: 1),
        ]
        let model = DeviceControlModel(calibration: store, livePorts: live, startLiveWork: false)
        XCTAssertEqual(model.orderedDisplayPorts.map { model.label(for: $0) },
                       ["左侧上方", "左侧下方", "右侧"])
    }

    func testRearCandidateBindingOrderIsLeftMiddleRight() throws {
        let (url, directory) = try temporaryCalibrationURL()
        defer { try? FileManager.default.removeItem(at: directory) }
        let store = makeStartupStore(host: "Mac18,5", layout: try layout("Mac18,5"), fileURL: url)
        XCTAssertEqual(store.ports.map(\.label), ["背面左", "背面中", "背面右"])
        XCTAssertEqual(UnassignedDFULocationBinding.candidates(in: store.ports).map(\.label),
                       ["背面左", "背面中", "背面右"])
    }

    // MARK: - A3: built-in default ports + legacy template migration

    func testDefaultPortsForMacMiniM6UseRealRearSlots() throws {
        let ports = CalibrationStore.defaultPorts(for: try layout("Mac18,5"))
        XCTAssertEqual(ports.map(\.label), ["背面左", "背面中", "背面右"])
        XCTAssertEqual(ports.map(\.physicalPort), ["R1", "R2", "R3"])
        XCTAssertEqual(ports.map(\.rid), ["3", "0", "1"])
        XCTAssertEqual(ports.map(\.portNumber), [4, 1, 2])
        XCTAssertEqual(ports.map(\.side), ["背面", "背面", "背面"])
        // R11.31.6：内置行不再把驱动类名写进 controller（类名与真实十六进制
        // IORegistry ID 永不相等，会导真实机「检测到未归属」）。保留 portNumber / rid。
        XCTAssertEqual(ports.map(\.controller), [nil, nil, nil],
                       "内置端口 controller 必须为 nil，由 (portNumber, rid) 唯一匹配")
        XCTAssertEqual(ports[1].location, "00100000")
        XCTAssertEqual(ports[0].location, "")
        XCTAssertEqual(ports[2].location, "")
        XCTAssertFalse(ports.contains { $0.physicalPort == "left1" || $0.physicalPort == "left2" })
    }

    func testFirstLaunchOnMacMiniUsesBuiltInRearDefaultsWithoutCalibrationFile() throws {
        let (url, directory) = try temporaryCalibrationURL()
        defer { try? FileManager.default.removeItem(at: directory) }
        let store = makeStartupStore(host: "Mac18,5", layout: try layout("Mac18,5"), fileURL: url)
        XCTAssertEqual(store.ports.map(\.label), ["背面左", "背面中", "背面右"])
        XCTAssertEqual(store.ports.map(\.physicalPort), ["R1", "R2", "R3"])
        XCTAssertEqual(store.ports.first { $0.physicalPort == "R2" }?.location, "00100000")
        XCTAssertTrue(store.ports.allSatisfy { $0.side == "背面" })
        XCTAssertTrue(store.ports.allSatisfy { !$0.physicalPort.hasPrefix("left") })
        XCTAssertFalse(store.selectedPort.isEmpty)
        XCTAssertTrue(store.ports.contains { $0.physicalPort == store.selectedPort })
    }

    func testUntouchedLegacyTemplateMigratesToHostRearSlotsAndSaves() throws {
        let (url, directory) = try temporaryCalibrationURL()
        defer { try? FileManager.default.removeItem(at: directory) }
        let legacy = try prettyJSON(CalibrationDocument.initial)
        try legacy.write(to: url, options: .atomic)

        let store = makeStartupStore(host: "Mac18,5", layout: try layout("Mac18,5"), fileURL: url)
        XCTAssertEqual(store.ports.map(\.label), ["背面左", "背面中", "背面右"])
        XCTAssertEqual(store.ports.first { $0.physicalPort == "R2" }?.location, "00100000")

        let saved = try JSONDecoder().decode(CalibrationDocument.self,
                                             from: Data(contentsOf: url))
        XCTAssertEqual(saved.ports.map(\.label), ["背面左", "背面中", "背面右"])
        XCTAssertFalse(saved.ports.contains { $0.physicalPort == "left2" })
        XCTAssertTrue(saved.ports.contains { $0.physicalPort == store.selectedPort })
    }

    func testUserCustomizedLegacyRowsAreNeverOverwritten() throws {
        // R11.31.5：旧模板判定只看「未做真实控制口绑定」的旧笔记本槽位；
        // 仅改 label/location 的行仍按 Owner 契约视为旧模板并自动迁移
        // （见 testShuffledLegacyTemplateWithEmptyOrStaleLocationsMigrates）。
        // 真正的用户自定义边界是 controller / portNumber / 自定义槽位。
        let mutations: [(String, (inout CalibrationDocument) -> Void)] = [
            ("controller", { $0.ports[1].controller = "CustomController" }),
            ("portNumber", { $0.ports[1].portNumber = 99 }),
            ("customSlot", { $0.ports[1].physicalPort = "S3" }),
            ("customSide", { $0.ports[1].side = "背面" }),
        ]
        for (name, mutate) in mutations {
            let (url, directory) = try temporaryCalibrationURL()
            defer { try? FileManager.default.removeItem(at: directory) }
            var document = CalibrationDocument.initial
            mutate(&document)
            let data = try prettyJSON(document)
            try data.write(to: url, options: .atomic)

            let store = makeStartupStore(host: "Mac18,5", layout: try layout("Mac18,5"), fileURL: url)
            XCTAssertEqual(store.ports.map(\.physicalPort), document.ports.map(\.physicalPort), name)
            XCTAssertEqual(store.ports.map(\.label), document.ports.map(\.label), name)
            if name == "controller" {
                // R11.31.6（契约 B）：非十六进制 controller（如 CustomController）属于
                // 类名残留，启动自愈会清为 nil 并落盘一次；槽位 / label / 顺序仍不迁移。
                let saved = try JSONDecoder().decode(
                    CalibrationDocument.self, from: Data(contentsOf: url))
                XCTAssertNil(saved.ports[1].controller,
                             "非十六进制 controller 必须被自愈清空")
                XCTAssertEqual(saved.ports.map(\.physicalPort),
                               document.ports.map(\.physicalPort),
                               "controller 自愈不得触发槽位迁移")
            } else {
                let after = try Data(contentsOf: url)
                XCTAssertEqual(after, data, "\(name) 用户自定义行被启动迁移覆盖")
            }
        }
    }

    func testNonRearHostKeepsUntouchedLegacyTemplate() throws {
        let (url, directory) = try temporaryCalibrationURL()
        defer { try? FileManager.default.removeItem(at: directory) }
        let legacy = try prettyJSON(CalibrationDocument.initial)
        try legacy.write(to: url, options: .atomic)
        // A laptop layout has no REAR slot, so the legacy default template must
        // not be rewritten into its slots.
        let store = makeStartupStore(host: "MacBookPro18,2",
                                     layout: try layout("MacBookPro18,2"), fileURL: url)
        XCTAssertEqual(store.ports.map(\.physicalPort), ["left2", "left1", "right1"])
        let after = try Data(contentsOf: url)
        XCTAssertEqual(after, legacy)
    }

    func testLocation00100000ResolvesToRearMiddleOnMacMiniM6() throws {
        let (url, directory) = try temporaryCalibrationURL()
        defer { try? FileManager.default.removeItem(at: directory) }
        let store = makeStartupStore(host: "Mac18,5", layout: try layout("Mac18,5"), fileURL: url)
        let live = [
            LiveHostPort(controller: "AppleHPMDeviceHALType3", portNumber: 4, rid: 3),
            LiveHostPort(controller: "AppleHPMDeviceHALType3", portNumber: 1, rid: 0),
            LiveHostPort(controller: "AppleHPMDeviceHALType3", portNumber: 2, rid: 1),
        ]
        let resolved = PortAssociationResolver.resolve(
            locationID: "0x00100000",
            calibratedPorts: store.ports,
            livePorts: live)
        XCTAssertEqual(resolved, "AppleHPMDeviceHALType3:1")
        let entry = try XCTUnwrap(store.ports.first { $0.location == "00100000" })
        XCTAssertEqual(entry.physicalPort, "R2")
        XCTAssertEqual(entry.label, "背面中")
        XCTAssertEqual(entry.rid, "0")
    }

    // MARK: - R11.31.5: legacy template painless migration

    private func legacyRow(_ physicalPort: String, location: String,
                           label: String, rid: String, side: String)
        -> PortCalibrationEntry {
        PortCalibrationEntry(physicalPort: physicalPort, location: location,
                             label: label, rid: rid, side: side)
    }

    /// 旧版 calibration.json：顺序打乱、location 为空或旧值、无真实控制口绑定，
    /// Mac mini 覆盖升级时必须无痛自动迁移为背面左/中/右。
    func testShuffledLegacyTemplateWithEmptyOrStaleLocationsMigrates() throws {
        let staleLocations = ["", "01200000", "0x02100000"]
        for stale in staleLocations {
            let (url, directory) = try temporaryCalibrationURL()
            defer { try? FileManager.default.removeItem(at: directory) }
            var document = CalibrationDocument.initial
            document.ports = [
                legacyRow("right1", location: stale, label: "右侧",
                          rid: "2", side: "右侧"),
                legacyRow("left1", location: "", label: "左侧上方",
                          rid: "0", side: "左侧"),
                legacyRow("left2", location: "01100000",
                          label: "左侧下方", rid: "1", side: "左侧"),
            ]
            try prettyJSON(document).write(to: url, options: .atomic)

            let store = makeStartupStore(
                host: "Mac18,5", layout: try layout("Mac18,5"), fileURL: url)
            XCTAssertEqual(store.ports.map(\.label),
                           ["背面左", "背面中", "背面右"],
                           "stale=\(stale) 旧模板未迁移")
            XCTAssertEqual(store.ports.map(\.physicalPort),
                           ["R1", "R2", "R3"])
            XCTAssertEqual(store.ports.first { $0.physicalPort == "R2" }?.location,
                           "00100000", "stale=\(stale)")
            XCTAssertTrue(store.ports.contains {
                $0.physicalPort == store.selectedPort
            })
            let saved = try JSONDecoder().decode(
                CalibrationDocument.self, from: Data(contentsOf: url))
            XCTAssertEqual(saved.ports.map(\.physicalPort), ["R1", "R2", "R3"])

            let live = [
                LiveHostPort(controller: "AppleHPMDeviceHALType3",
                             portNumber: 4, rid: 3),
                LiveHostPort(controller: "AppleHPMDeviceHALType3",
                             portNumber: 1, rid: 0),
                LiveHostPort(controller: "AppleHPMDeviceHALType3",
                             portNumber: 2, rid: 1),
            ]
            XCTAssertEqual(PortAssociationResolver.resolve(
                locationID: "0x00100000",
                calibratedPorts: store.ports,
                livePorts: live), "AppleHPMDeviceHALType3:1")
        }
    }

    /// 只要任意一行填过真实控制口或自定义槽位/侧面，就绝不覆盖。
    func testUserBoundOrCustomRowsAreNeverMigratedUnderRelaxedRule() throws {
        let mutations: [(String, (inout CalibrationDocument) -> Void)] = [
            ("controller", { $0.ports[0].controller = "CustomHPM" }),
            ("portNumber", { $0.ports[0].portNumber = 9 }),
            ("customSlot", { $0.ports[0].physicalPort = "S3" }),
            ("customSide", { $0.ports[0].side = "背面" }),
        ]
        for (name, mutate) in mutations {
            let (url, directory) = try temporaryCalibrationURL()
            defer { try? FileManager.default.removeItem(at: directory) }
            var document = CalibrationDocument.initial
            document.ports = [
                legacyRow("left2", location: "", label: "左侧下方",
                          rid: "1", side: "左侧"),
                legacyRow("right1", location: "01200000", label: "右侧",
                          rid: "2", side: "右侧"),
                legacyRow("left1", location: "", label: "左侧上方",
                          rid: "0", side: "左侧"),
            ]
            mutate(&document)
            let data = try prettyJSON(document)
            try data.write(to: url, options: .atomic)

            let store = makeStartupStore(
                host: "Mac18,5", layout: try layout("Mac18,5"), fileURL: url)
            XCTAssertEqual(store.ports.map(\.physicalPort),
                           document.ports.map(\.physicalPort), name)
            XCTAssertEqual(store.ports.map(\.label),
                           document.ports.map(\.label), name)
            XCTAssertEqual(store.ports.map(\.location),
                           document.ports.map(\.location), name)
            if name == "controller" {
                // R11.31.6（契约 B）：CustomHPM 为非十六进制类名残留 → 自愈清 nil 并落盘一次；
                // 用户自定义槽位 / location 一律不迁移。
                let saved = try JSONDecoder().decode(
                    CalibrationDocument.self, from: Data(contentsOf: url))
                XCTAssertNil(saved.ports[0].controller, "非十六进制 controller 必须被自愈清空")
                XCTAssertEqual(saved.ports.map(\.physicalPort),
                               document.ports.map(\.physicalPort),
                               "controller 自愈不得触发槽位迁移")
            } else {
                XCTAssertEqual(try Data(contentsOf: url), data,
                               "\(name) 用户自定义行被迁移覆盖")
            }
        }
    }

    /// 「模型校准」保存后，端口校准表与绑定候选必须立即同步为真实槽位，
    /// 同时保留用户已绑定的非空 location。
    func testApplyInAppCalibrationSynchronizesPortTableAndCandidates() throws {
        let (url, directory) = try temporaryCalibrationURL()
        defer { try? FileManager.default.removeItem(at: directory) }
        let mini = try layout("Mac18,5")
        let store = makeStartupStore(host: "Mac18,5", layout: mini, fileURL: url)
        var ports = store.ports
        let r2 = try XCTUnwrap(ports.firstIndex { $0.physicalPort == "R2" })
        ports[r2].location = "0A100000"
        store.ports = ports

        store.applyInAppCalibration(
            layout: mini, displayName: "本机校准", complete: true)

        XCTAssertEqual(store.ports.map(\.physicalPort), ["R1", "R2", "R3"])
        XCTAssertEqual(store.ports.map(\.label),
                       ["背面左", "背面中", "背面右"])
        XCTAssertEqual(store.ports.first { $0.physicalPort == "R2" }?.location,
                       "0A100000", "用户已绑定 location 必须保留")
        XCTAssertFalse(store.ports.contains { $0.physicalPort.hasPrefix("left") })
        XCTAssertEqual(
            UnassignedDFULocationBinding.candidates(in: store.ports)
                .map(\.label),
            ["背面左", "背面中", "背面右"])
        XCTAssertTrue(store.ports.contains {
            $0.physicalPort == store.selectedPort
        })
        let saved = try JSONDecoder().decode(
            CalibrationDocument.self, from: Data(contentsOf: url))
        XCTAssertEqual(saved.ports.map(\.physicalPort), ["R1", "R2", "R3"])
    }

    /// 套用导入布局后端口校准表同样同步（笔记本旧三口 → 真实 S3/S4/S5）。
    func testApplyImportedLayoutSynchronizesPortTable() throws {
        let (url, directory) = try temporaryCalibrationURL()
        defer { try? FileManager.default.removeItem(at: directory) }
        let laptop = try layout("MacBookPro18,2")
        let legacy = try prettyJSON(CalibrationDocument.initial)
        try legacy.write(to: url, options: .atomic)
        let overlay = AdoptedCalibrationOverlay(
            source: .importedPack,
            sourceHostModel: "MacBookPro18,2",
            sourceFile: nil,
            displayName: "导入布局",
            layout: laptop,
            savedAt: ISO8601DateFormatter().string(from: Date()))
        try prettyJSON(overlay).write(
            to: directory.appendingPathComponent("adopted-layout.json"),
            options: .atomic)

        let store = makeStartupStore(
            host: "MacBookPro18,2", layout: laptop, fileURL: url)
        XCTAssertEqual(store.ports.map(\.physicalPort),
                       ["left2", "left1", "right1"],
                       "笔记本旧模板不应在启动时迁移")
        store.applyImportedLayout()
        XCTAssertEqual(store.ports.map(\.physicalPort), ["S3", "S4", "S5"])
        XCTAssertEqual(store.ports.map(\.label),
                       ["左侧上方", "左侧下方", "右侧"])
        XCTAssertEqual(store.ports.map(\.portNumber), [1, 2, 3])
        XCTAssertEqual(
            UnassignedDFULocationBinding.candidates(in: store.ports)
                .map(\.label),
            ["左侧上方", "左侧下方", "右侧"])
        let saved = try JSONDecoder().decode(
            CalibrationDocument.self, from: Data(contentsOf: url))
        XCTAssertEqual(saved.ports.map(\.physicalPort), ["S3", "S4", "S5"])
    }

    // MARK: - A4: adaptive LocationMapView source contract

    func testLocationMapViewAdaptsToRearPortsWithoutHardcodedLeftRightLoop() throws {
        let source = try String(contentsOf: contentViewURL, encoding: .utf8)
        let start = try XCTUnwrap(source.range(of: "struct LocationMapView"))
        let end = try XCTUnwrap(source.range(of: "struct HelperEnvironmentView"))
        let view = String(source[start.lowerBound..<end.lowerBound])

        XCTAssertFalse(view.contains("ForEach([\"左侧\", \"右侧\"]"),
                       "LocationMapView 仍写死左右两列")
        XCTAssertTrue(view.contains("\"背面\""), "LocationMapView 缺少背面分支")
        let left = try XCTUnwrap(view.range(of: "背面左"))
        let middle = try XCTUnwrap(view.range(of: "背面中"))
        let right = try XCTUnwrap(view.range(of: "背面右"))
        XCTAssertLessThan(left.lowerBound, middle.lowerBound)
        XCTAssertLessThan(middle.lowerBound, right.lowerBound)
        // The rear card must keep the four facts required by the map.
        XCTAssertTrue(view.contains("physicalPort"))
        XCTAssertTrue(view.contains("RID"))
        XCTAssertTrue(view.contains("location"))
        XCTAssertTrue(view.contains("槽位"))
    }
}

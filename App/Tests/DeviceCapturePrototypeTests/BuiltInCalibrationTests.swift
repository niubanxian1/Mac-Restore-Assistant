import XCTest
@testable import DeviceCapturePrototype
import Foundation

@MainActor
final class BuiltInCalibrationTests: XCTestCase {
    func testCurrentHostExactLayoutSlots() throws {
        let host = BuiltInCalibration.currentHostModel()
        // P0-5：隔离 / 非目标主机上内置校准数据可能不存在，显式跳过而不是崩溃。
        guard host == "MacBookPro18,2" else {
            throw XCTSkip("当前主机 \(host) 不是内置校准夹具目标 MacBookPro18,2")
        }
        let loaded = BuiltInCalibration.load()
        guard let layout = loaded.database[host] else {
            throw XCTSkip("当前环境未能加载主机 \(host) 的内置校准数据")
        }
        XCTAssertEqual(layout.displayName, "M1 Pro MacBook Pro A2485 16英寸")
        XCTAssertEqual(layout.slots.map(\.slot), ["S3", "S4", "S5"])
        XCTAssertEqual(layout.slots.map(\.portNumber), [1, 2, 3])
        XCTAssertEqual(layout.slots.map(\.rid), [0, 1, 2])
    }

    func testLiveHPMBindingMatchesArchivedPortAndRIDNotControllerID() throws {
        let live = HostPortReader.read()
        // P0-5：无真实 IOKit / 隔离环境下安全跳过，不再崩溃。
        guard live.count >= 3 else {
            throw XCTSkip("当前环境无 3 个真实 AppleHPM 端口，跳过实机端口匹配")
        }
        let host = BuiltInCalibration.currentHostModel()
        guard let layout = BuiltInCalibration.load().database[host] else {
            throw XCTSkip("当前环境缺少主机 \(host) 的内置校准数据")
        }
        // Runtime controller IDs are not in the archive; matching is by
        // PortNumber + RID and does not depend on controller persistence.
        let matches = live.compactMap { p in
            layout.slots.first { $0.portNumber == p.portNumber && $0.rid == p.rid }
        }
        XCTAssertEqual(Set(matches.map(\.slot)), Set(["S3", "S4", "S5"]))
        XCTAssertFalse(live.contains { $0.controller.isEmpty })
    }

    func testCustomCalibrationFileIsNotOverwrittenByBuiltinLoad() throws {
        let store = CalibrationStore()
        guard store.builtInLayout != nil else {
            throw XCTSkip("当前环境无内置校准数据，跳过自定义校准文件保护检查")
        }
        // P0-5：隔离 / 全新目录下尚无自定义校准文件，显式跳过而不是强制解包崩溃。
        guard let before = try? Data(contentsOf: calibrationURL()) else {
            throw XCTSkip("尚无自定义校准文件（\(calibrationURL().path)），跳过保护检查")
        }
        let customCount = store.ports.count
        _ = CalibrationStore()
        guard let after = try? Data(contentsOf: calibrationURL()) else {
            XCTFail("自定义校准文件在二次加载后消失")
            return
        }
        XCTAssertEqual(before, after)
        XCTAssertEqual(store.ports.count, customCount)
    }

    private func calibrationURL() -> URL {
        FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask)[0]
            .appendingPathComponent("MRA_DeviceCapture_Prototype/calibration.json")
    }
}

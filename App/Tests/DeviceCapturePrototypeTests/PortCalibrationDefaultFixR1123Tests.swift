import XCTest
@testable import DeviceCapturePrototype
import Foundation

/// R11.23 subagent 3 — built-in left1 USB location fix and unassigned
/// DFU/Recovery binding to an existing physical port row.
@MainActor
final class PortCalibrationDefaultFixR1123Tests: XCTestCase {
    private func makeTemporaryCalibrationFile() throws -> (url: URL, directory: URL) {
        let directory = FileManager.default.temporaryDirectory
            .appendingPathComponent("r1123-sub3-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        return (directory.appendingPathComponent("calibration.json"), directory)
    }

    private func left1(in ports: [PortCalibrationEntry]) -> PortCalibrationEntry? {
        ports.first { $0.physicalPort == "left1" }
    }

    private func makeModel(ports: [PortCalibrationEntry],
                           url: URL) -> DeviceControlModel {
        let store = CalibrationStore(
            testingDocument: CalibrationDocument(
                models: [], ports: ports, selectedPort: "left2"),
            fileURL: url)
        return DeviceControlModel(
            calibration: store, livePorts: [], startLiveWork: false)
    }

    // MARK: - Task 1: built-in default left1 location

    func testBuiltInDefaultLeft1LocationIs00100000() {
        let defaults = CalibrationDocument.initial.ports
        XCTAssertEqual(
            Set(defaults.map(\.location)),
            Set(["00100000", "01100000", "02100000"]))
        XCTAssertFalse(defaults.contains { $0.location == "01200000" })

        let defaultLeft1 = left1(in: defaults)
        XCTAssertEqual(defaultLeft1?.location, "00100000")
        XCTAssertEqual(defaultLeft1?.rid, "0")
        XCTAssertEqual(defaultLeft1?.label, "左侧上方")
        XCTAssertEqual(defaultLeft1?.side, "左侧")
        XCTAssertEqual(CalibrationDocument.initial.selectedPort, "left2")
    }

    func testBuiltInDefaultLocationsStaySideAligned() {
        let defaults = CalibrationDocument.initial.ports
        XCTAssertEqual(
            defaults.first { $0.physicalPort == "left2" }?.location,
            "01100000")
        XCTAssertEqual(
            defaults.first { $0.physicalPort == "right1" }?.location,
            "02100000")
        // 001/011/021 share the same trailing "100000" shape and differ only by
        // the physical-side nibble.
        for entry in defaults {
            XCTAssertEqual(entry.location.count, 8)
            XCTAssertEqual(entry.location, entry.location.uppercased())
            XCTAssertTrue(entry.location.hasSuffix("100000"))
        }
    }

    // MARK: - Task 2/3: binding an unassigned location to an existing row

    func testBindingUnassignedLocationToExistingLeft1PreservesRIDAndAppendsNoDFURow() throws {
        let (url, directory) = try makeTemporaryCalibrationFile()
        defer { try? FileManager.default.removeItem(at: directory) }
        let store = CalibrationStore(
            testingDocument: CalibrationDocument.initial, fileURL: url)
        let model = DeviceControlModel(
            calibration: store, livePorts: [], startLiveWork: false)

        let originalLeft1 = try XCTUnwrap(left1(in: store.ports))
        let countBefore = store.ports.count

        XCTAssertTrue(model.bindUnassignedDFULocation(
            "03100000", toExistingPhysicalPort: "left1"))

        let boundLeft1 = try XCTUnwrap(left1(in: store.ports))
        XCTAssertEqual(boundLeft1.id, originalLeft1.id)
        XCTAssertEqual(boundLeft1.location, "03100000")
        XCTAssertEqual(boundLeft1.rid, "0")
        XCTAssertEqual(boundLeft1.label, originalLeft1.label)
        XCTAssertEqual(boundLeft1.side, originalLeft1.side)

        // No synthetic row is appended for the newly bound location.
        XCTAssertEqual(store.ports.count, countBefore)
        XCTAssertFalse(store.ports.contains { $0.physicalPort.hasPrefix("dfu-") })

        // The binding went through the existing CalibrationStore.save() path.
        let persisted = try JSONDecoder().decode(
            CalibrationDocument.self, from: Data(contentsOf: url))
        let persistedLeft1 = try XCTUnwrap(left1(in: persisted.ports))
        XCTAssertEqual(persistedLeft1.location, "03100000")
        XCTAssertEqual(persistedLeft1.rid, "0")
        XCTAssertEqual(persisted.ports.count, countBefore)
        XCTAssertFalse(persisted.ports.contains { $0.physicalPort.hasPrefix("dfu-") })
    }

    func testBindingReplacesStaleDFUPlaceholderWhileNormalizingLocation() throws {
        let (url, directory) = try makeTemporaryCalibrationFile()
        defer { try? FileManager.default.removeItem(at: directory) }
        let placeholder = PortCalibrationEntry(
            physicalPort: "dfu-AB120000", location: "AB120000",
            label: "未归属 DFU", rid: "", side: "左侧")
        let model = makeModel(
            ports: CalibrationDocument.initial.ports + [placeholder], url: url)
        let store = model.calibration
        let countBefore = store.ports.count

        XCTAssertTrue(model.bindUnassignedDFULocation(
            "0xab120000", toExistingPhysicalPort: "left1"))

        // The stale placeholder is removed, not duplicated.
        XCTAssertEqual(store.ports.count, countBefore - 1)
        XCTAssertFalse(store.ports.contains { $0.physicalPort.hasPrefix("dfu-") })
        let boundLeft1 = try XCTUnwrap(left1(in: store.ports))
        XCTAssertEqual(boundLeft1.location, "AB120000")
        XCTAssertEqual(boundLeft1.rid, "0")
    }

    func testCandidateExistingPortsExcludeSyntheticPlaceholdersAndUseBenchOrder() throws {
        let (url, directory) = try makeTemporaryCalibrationFile()
        defer { try? FileManager.default.removeItem(at: directory) }
        let placeholder = PortCalibrationEntry(
            physicalPort: "dfu-03100000", location: "03100000",
            label: "未归属 DFU", rid: "", side: "左侧")
        let model = makeModel(
            ports: CalibrationDocument.initial.ports + [placeholder], url: url)

        let candidates = model.candidateExistingPortsForUnassignedLocation
        XCTAssertEqual(candidates.map(\.physicalPort), ["left1", "left2", "right1"])
        XCTAssertFalse(candidates.contains { $0.physicalPort.hasPrefix("dfu-") })
        XCTAssertEqual(candidates.first { $0.physicalPort == "left1" }?.rid, "0")
    }

    func testBindingFailsClosedWhenSlotMissingOrLocationAlreadyClaimed() throws {
        let (url, directory) = try makeTemporaryCalibrationFile()
        defer { try? FileManager.default.removeItem(at: directory) }
        let model = makeModel(
            ports: CalibrationDocument.initial.ports, url: url)
        let store = model.calibration
        let before = store.ports

        XCTAssertFalse(model.bindUnassignedDFULocation(
            "03100000", toExistingPhysicalPort: "right9"))
        XCTAssertEqual(store.ports, before)

        XCTAssertFalse(model.bindUnassignedDFULocation(
            "", toExistingPhysicalPort: "left1"))
        XCTAssertEqual(store.ports, before)

        // left2 already claims 01100000; rebinding it to left1 would make the
        // location resolver ambiguous, so it must fail without touching rows.
        XCTAssertFalse(model.bindUnassignedDFULocation(
            "01100000", toExistingPhysicalPort: "left1"))
        XCTAssertEqual(store.ports, before)
    }

    // MARK: - Task 3: the default fix never overwrites saved user calibration

    func testUserSavedCustomLeft1LocationIsNotOverwrittenByDefaultFix() throws {
        let (url, directory) = try makeTemporaryCalibrationFile()
        defer { try? FileManager.default.removeItem(at: directory) }
        let customPorts = [
            PortCalibrationEntry(
                physicalPort: "left1", location: "01230000",
                label: "左侧上方", rid: "0", side: "左侧"),
            PortCalibrationEntry(
                physicalPort: "left2", location: "01100000",
                label: "左侧下方", rid: "1", side: "左侧"),
            PortCalibrationEntry(
                physicalPort: "right1", location: "02100000",
                label: "右侧", rid: "2", side: "右侧"),
        ]
        let saver = CalibrationStore(
            testingDocument: CalibrationDocument(
                models: [], ports: customPorts, selectedPort: "left1"),
            fileURL: url)
        saver.save()
        let savedBytes = try Data(contentsOf: url)

        // Re-open with the fixed built-in defaults but reload the saved file: the
        // user's custom location and RID must win and the file must not change.
        let reopened = CalibrationStore(
            testingDocument: CalibrationDocument.initial, fileURL: url)
        reopened.reload()

        XCTAssertEqual(reopened.ports.count, customPorts.count)
        let reopenedLeft1 = try XCTUnwrap(left1(in: reopened.ports))
        XCTAssertEqual(reopenedLeft1.location, "01230000")
        XCTAssertEqual(reopenedLeft1.rid, "0")
        XCTAssertNotEqual(reopenedLeft1.location, "00100000")
        XCTAssertEqual(try Data(contentsOf: url), savedBytes)
        XCTAssertFalse(reopened.ports.contains { $0.physicalPort.hasPrefix("dfu-") })
    }
}

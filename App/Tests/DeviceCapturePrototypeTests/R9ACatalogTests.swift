import XCTest
@testable import DeviceCapturePrototype

final class R9ACatalogTests: XCTestCase {
    func testCatalogCoverageAndUniqueUnsignedPairs() {
        let catalog = MacDeviceCatalog.builtIn
        XCTAssertEqual(catalog.records.count, 81)
        XCTAssertEqual(catalog.t2Records.count, 16)
        XCTAssertEqual(catalog.appleSiliconRecords.count, 65)
        XCTAssertTrue(catalog.duplicatePairs.isEmpty)
        XCTAssertTrue(catalog.records.allSatisfy {
            $0.restoreType == .bridgeOSOnline
                ? $0.cpid == 0x8012
                : true
        })
        XCTAssertTrue(catalog.t2Records.allSatisfy {
            $0.cpid == 0x8012 && $0.restoreType == .bridgeOSOnline
        })
        XCTAssertTrue(catalog.records.contains {
            $0.cpid == 0x8152 && $0.identifier.hasPrefix("Mac18,")
        }, "M5/M6 Mac18 rows must remain in the full catalog")
        XCTAssertFalse(catalog.records.contains { $0.identifier == "ADP3,2" })
    }

    func testUInt32NormalizationAndLayer3() {
        XCTAssertEqual(MacDeviceCatalog.normalize(0x8012), UInt32(0x8012))
        XCTAssertNil(MacDeviceCatalog.normalize(-1))
        XCTAssertEqual(
            MacDeviceCatalog.pair(cpid: 0x8012, bdid: 0x10)?.0,
            UInt32(0x8012))
        XCTAssertEqual(
            MacDeviceCatalog.builtIn.lookup(cpid: 0x8012, bdid: 0xFFFF),
            .unrecordedT2(cpid: 0x8012, bdid: 0xFFFF))
        XCTAssertEqual(
            MacDeviceCatalog.builtIn.lookup(cpid: 0x9999, bdid: 0x1),
            .unrecordedAppleSilicon(cpid: 0x9999, bdid: 0x1))
    }

    func testT2AndAppleSiliconLookupIsExact() {
        let catalog = MacDeviceCatalog.builtIn
        XCTAssertEqual(catalog.record(cpid: 0x8012, bdid: 0x3A)?.identifier,
                       "MacBookPro16,1")
        XCTAssertEqual(catalog.record(cpid: 0x6031, bdid: 0x44)?.identifier,
                       "Mac15,8")
        XCTAssertNil(catalog.record(cpid: 0x8012, bdid: 0xFFFF))
    }

    func testLayer2ParsesManifestAndDeduplicatesDeviceClasses() throws {
        let manifest: [String: Any] = [
            "BuildIdentities": [
                ["ApChipID": 0x6031, "ApBoardID": 0x44,
                 "Info": ["DeviceClass": "Mac15,8"]],
                ["ApChipID": 0x6031, "ApBoardID": 0x44,
                 "Info": ["DeviceClass": "mac15,8"]],
                ["ApChipID": 0x8012, "ApBoardID": 0x0E,
                 "Info": ["DeviceClass": "iBridge2,14"]],
            ],
        ]
        let records = IPSWBuildManifestCatalog.parse(manifest)
        XCTAssertEqual(records.count, 2)
        XCTAssertTrue(records.contains {
            $0.cpid == 0x6031 && $0.bdid == 0x44
                && $0.deviceClass == "mac15,8"
        })
        XCTAssertTrue(records.contains {
            $0.cpid == 0x8012 && $0.bdid == 0x0E
        })
    }

    func testLayer2ReadsSingleMemberFixtureAndCaches() throws {
        let root = FileManager.default.temporaryDirectory
            .appendingPathComponent("r9a-ipsw-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: root) }
        let manifestURL = root.appendingPathComponent("BuildManifest.plist")
        let plist: [String: Any] = [
            "BuildIdentities": [[
                "ApChipID": 0x6031, "ApBoardID": 0x44,
                "Info": ["DeviceClass": "Mac15,8"],
            ]],
        ]
        let data = try PropertyListSerialization.data(
            fromPropertyList: plist, format: .xml, options: 0)
        try data.write(to: manifestURL)
        let archiveURL = root.appendingPathComponent("fixture.ipsw")
        let zip = Process()
        zip.executableURL = URL(fileURLWithPath: "/usr/bin/zip")
        zip.arguments = ["-q", archiveURL.path, "BuildManifest.plist"]
        zip.currentDirectoryURL = root
        XCTAssertNoThrow(try zip.run())
        zip.waitUntilExit()
        XCTAssertEqual(zip.terminationStatus, 0)
        IPSWBuildManifestCatalog.resetForTesting()
        let first = try IPSWBuildManifestCatalog.read(url: archiveURL)
        let second = try IPSWBuildManifestCatalog.read(url: archiveURL)
        XCTAssertEqual(first.count, 1)
        XCTAssertEqual(first, second)
        XCTAssertEqual(first.first?.cpid, 0x6031)
        XCTAssertEqual(first.first?.bdid, 0x44)
    }
}

extension R9ACatalogTests {
    func testM1ThroughM4ArePresentAndM5M6NotDropped() {
        let families = Dictionary(
            grouping: MacDeviceCatalog.builtIn.appleSiliconRecords,
            by: \.chipFamily)
        for m in ["M1", "M2", "M3", "M4", "M5", "M6"] {
            XCTAssertFalse(
                families.filter { $0.key.contains(m) }.isEmpty, m)
        }
    }
}

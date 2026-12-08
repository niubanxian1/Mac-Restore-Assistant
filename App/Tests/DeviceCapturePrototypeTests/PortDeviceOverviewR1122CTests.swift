import Foundation
import XCTest
@testable import DeviceCapturePrototype

/// R11.22C：端口概览卡片纯逻辑。只覆盖格式化、固件匹配摘要、
/// 历史按 ECID 过滤与默认折叠常量；不渲染 SwiftUI，不触达真实设备。
final class PortDeviceOverviewR1122CTests: XCTestCase {

    // MARK: - HPM / PD 卡片格式化

    func testHPMStatusFallsBackWhenNoObservationDataExists() {
        let snapshot = PortHPMStatusSnapshot.make(
            overcurrentCount: nil,
            powerRole: nil,
            attribution: nil,
            linkSpeedBps: nil,
            link: nil)

        XCTAssertEqual(snapshot.hpmText, "未获取")
        XCTAssertEqual(snapshot.powerRoleText, "未获取")
        XCTAssertEqual(snapshot.linkSpeedText, "—")
        XCTAssertEqual(snapshot.pdContractText, "未获取")
        XCTAssertNil(snapshot.pdContractNote)
    }

    func testHPMStatusFormatsNormalOvercurrentAndPowerRole() {
        XCTAssertEqual(PortOverviewFormat.hpmState(overcurrentCount: 0), "正常")
        XCTAssertEqual(
            PortOverviewFormat.hpmState(overcurrentCount: 2),
            "异常 · 过流 2")
        XCTAssertEqual(
            PortOverviewFormat.hpmState(overcurrentCount: -1),
            "未获取")
        XCTAssertEqual(PortOverviewFormat.powerRole(.source), "Source")
        XCTAssertEqual(PortOverviewFormat.powerRole(.sink), "Sink")
        XCTAssertEqual(PortOverviewFormat.powerRole(nil), "未获取")

        let snapshot = PortHPMStatusSnapshot.make(
            overcurrentCount: 2,
            powerRole: .source,
            attribution: .notProvided,
            linkSpeedBps: nil,
            link: nil)
        XCTAssertEqual(snapshot.hpmText, "异常 · 过流 2")
        XCTAssertEqual(snapshot.powerRoleText, "Source")
    }

    func testPDContractFormatsProfileVoltageAndMaxCurrent() {
        let contract = PanoramaPowerContract(
            portNumber: 2,
            portType: "USB-C",
            sourceName: "USB-PD",
            voltageMillivolts: 20_000,
            maxCurrentMilliamps: 5_000,
            maxPowerMilliwatts: 100_000,
            capturedAt: Date(timeIntervalSince1970: 0))

        XCTAssertEqual(
            PortOverviewFormat.pdContract(.unique(contract)),
            "USB-PD · 20.0 V / 5.0 A / 100.0 W")
        XCTAssertNotNil(PortOverviewFormat.pdContractNote(.unique(contract)))

        XCTAssertEqual(PortOverviewFormat.pdContract(.conflicting), "归属冲突")
        XCTAssertEqual(PortOverviewFormat.pdContract(.notUSBCOwned), "非 USB-C")
        XCTAssertEqual(PortOverviewFormat.pdContract(.notProvided), "未获取")
        XCTAssertNil(PortOverviewFormat.pdContractNote(.conflicting))

        let partial = PanoramaPowerContract(
            portNumber: 2,
            portType: "USB-C",
            sourceName: nil,
            voltageMillivolts: nil,
            maxCurrentMilliamps: nil,
            maxPowerMilliwatts: 60_000,
            capturedAt: Date(timeIntervalSince1970: 0))
        XCTAssertEqual(
            PortOverviewFormat.pdContract(.unique(partial)),
            "USB-PD · — / — / 60.0 W")
    }

    func testLinkSpeedPrefersNegotiatedBitsPerSecondAndRejectsCapabilityText() {
        var link = HostPortLink()
        link.dataRateDescription = "5 Gb/s"
        XCTAssertEqual(
            PortOverviewFormat.linkSpeed(
                linkSpeedBps: 10_000_000_000, link: link),
            "10 Gb/s")
        XCTAssertEqual(
            PortOverviewFormat.linkSpeed(linkSpeedBps: nil, link: link),
            "5 Gb/s")

        link.dataRateDescription = "up to 40 Gb/s"
        XCTAssertEqual(
            PortOverviewFormat.linkSpeed(linkSpeedBps: nil, link: link),
            "—")
        XCTAssertEqual(
            PortOverviewFormat.linkSpeed(linkSpeedBps: nil, link: nil),
            "—")
    }

    // MARK: - 固件 / 预热卡片

    func testFirmwareSummaryEmptyState() {
        let rows = PortFirmwareSummary.rows(matched: []) { _ in false }
        XCTAssertTrue(rows.isEmpty)
        XCTAssertEqual(PortFirmwareSummary.emptyText, "未匹配到该机型的本地 IPSW")
        XCTAssertTrue(
            PortFirmwareSummary.emptyHint(modelIdentifier: nil)
                .contains("机型未知"))
        XCTAssertTrue(
            PortFirmwareSummary.emptyHint(modelIdentifier: "Mac16,12")
                .contains("Mac16,12"))
    }

    func testFirmwareSummaryNonEmptyShowsMatchedIPSWAndPrewarmStatus() {
        let entry = firmwareEntry(
            productTypes: ["Mac16,12"],
            version: "26.2",
            build: "25C56")

        XCTAssertEqual(
            PortDeviceOverviewLogic.matchedFirmware(
                entries: [entry], modelIdentifier: "Mac16,12").count,
            1)
        XCTAssertTrue(
            PortDeviceOverviewLogic.matchedFirmware(
                entries: [entry], modelIdentifier: "Mac14,2").isEmpty)
        XCTAssertTrue(
            PortDeviceOverviewLogic.matchedFirmware(
                entries: [entry], modelIdentifier: nil).isEmpty)

        let prewarmed = PortFirmwareSummary.rows(matched: [entry]) { _ in true }
        XCTAssertEqual(prewarmed.count, 1)
        XCTAssertEqual(
            prewarmed[0].fileName,
            "UniversalMac_26.2_25C56_Restore.ipsw")
        XCTAssertEqual(prewarmed[0].versionAndBuild, "26.2 (25C56)")
        XCTAssertTrue(prewarmed[0].isPrewarmed)
        XCTAssertEqual(prewarmed[0].prewarmText, "已预热")

        let notPrewarmed = PortFirmwareSummary.rows(matched: [entry]) { _ in false }
        XCTAssertEqual(notPrewarmed.count, 1)
        XCTAssertFalse(notPrewarmed[0].isPrewarmed)
        XCTAssertEqual(notPrewarmed[0].prewarmText, "未预热")
    }

    // MARK: - 最近恢复历史

    func testRecentHistoryFiltersByECIDAndSortsNewestFirst() {
        let older = historyRecord(
            ecid: "0x00000000000000A1",
            userConfirmedAt: 100)
        let newer = historyRecord(
            ecid: "0x00000000000000a1",
            userConfirmedAt: 300)
        let other = historyRecord(
            ecid: "0x00000000000000B2",
            userConfirmedAt: 500)

        let filtered = PortDeviceOverviewLogic.recentHistory(
            records: [older, other, newer],
            ecid: "0x00000000000000A1",
            limit: 5)
        XCTAssertEqual(filtered.count, 2)
        XCTAssertEqual(filtered.map(\.taskID), [newer.taskID, older.taskID])
        XCTAssertEqual(
            filtered.map(\.deviceECID),
            ["0x00000000000000a1", "0x00000000000000A1"])

        XCTAssertTrue(
            PortDeviceOverviewLogic.recentHistory(
                records: [older], ecid: nil).isEmpty)
        XCTAssertTrue(
            PortDeviceOverviewLogic.recentHistory(
                records: [older], ecid: "").isEmpty)
        XCTAssertEqual(
            PortDeviceOverviewLogic.recentHistory(
                records: [older, newer],
                ecid: "0x00000000000000a1",
                limit: 1).count,
            1)
    }

    // MARK: - 布局默认值

    func testUSBTreeDefaultsToCollapsed() {
        XCTAssertFalse(PortOverviewLayout.usbTreeExpandedByDefault)
        XCTAssertEqual(PortOverviewLayout.firmwareRowLimit, 4)
        XCTAssertEqual(PortOverviewLayout.historyRowLimit, 5)
    }

    // MARK: - Fixtures

    private func metadata(
        productTypes: [String],
        version: String?,
        build: String?
    ) -> IPSWMetadata {
        IPSWMetadata(
            productTypes: productTypes,
            identities: [
                IPSWBuildIdentity(
                    deviceClass: "j514s",
                    boardID: 0x2C,
                    chipID: 0x8132)
            ],
            productVersion: version,
            productBuild: build)
    }

    private func firmwareEntry(
        productTypes: [String],
        version: String?,
        build: String?
    ) -> FirmwareLibraryEntry {
        let name = ["UniversalMac", version, build, "Restore"]
            .compactMap { $0 }
            .joined(separator: "_")
        return FirmwareLibraryEntry(
            id: UUID(),
            url: URL(fileURLWithPath: "/tmp/\(name).ipsw"),
            state: .available,
            addedAt: Date(timeIntervalSince1970: 0),
            lastSeenAt: Date(timeIntervalSince1970: 0),
            fileIdentity: nil,
            metadata: metadata(
                productTypes: productTypes,
                version: version,
                build: build),
            validity: .valid,
            errorMessage: nil,
            wholeFileSHA256: nil,
            duplicateEntryIDs: [])
    }

    private func historyRecord(
        ecid: String?,
        userConfirmedAt seconds: TimeInterval
    ) -> RestoreHistoryRecord {
        let taskID = UUID()
        let confirmed = RestoreLifecycleTimePoint(
            wallTime: Date(timeIntervalSince1970: seconds),
            monotonicNanoseconds: UInt64(max(0, seconds) * 1_000_000_000))
        return RestoreHistoryRecord(
            taskID: taskID,
            attemptID: taskID,
            operationType: .restore,
            deviceDisplayName: "Synthetic Mac",
            modelFamilyKey: ModelFamilyKey(rawValue: "Mac16,12"),
            hardwareBindingKey: HardwareBindingKey(
                productType: "Mac16,12",
                deviceClass: "j514s",
                boardID: 0x2C,
                chipID: 0x8132),
            stablePortKey: "synthetic-host|controller:2",
            firmwareLibraryEntryID: nil,
            firmwareFileName: "UniversalMac_26.2_25C56_Restore.ipsw",
            ipswIdentity: nil,
            productVersion: "26.2",
            productBuild: "25C56",
            deviceECID: ecid,
            lifecycle: RestoreLifecycleTimes(userConfirmed: confirmed),
            outcome: .success,
            errorClassification: .none,
            exitCode: 0,
            terminationReason: .exit,
            cancellationRequested: false,
            sentSignals: [],
            rawPersistencePolicy: RestoreRawPersistencePolicy(
                autoSaveDefault: false,
                saveThisRun: false,
                destinationDirectory: "/tmp/mra-history",
                autoMonitorEnabled: false,
                spaceWarningThresholdBytes: nil,
                retentionPolicy: "manual"),
            rawEvidenceStatus: .notRequested,
            rlmStatus: .notRequested,
            rlmOwnership: .notRequested,
            rlmFinalizedAt: nil,
            rlmDrainDurationSeconds: nil,
            recordSource: .nativeV1703Verified,
            verificationComplete: true)
    }
}

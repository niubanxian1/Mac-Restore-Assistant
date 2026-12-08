import XCTest
@testable import DeviceCapturePrototype

@MainActor
final class R9AOperationTests: XCTestCase {
    private func snapshot(
        _ coordinator: ActiveOperationCoordinator,
        ecid: String = "0123456789ABCDEF",
        payload: RestorePayload = .bridgeOSOnline
    ) -> ActiveOperationCoordinator.SessionSnapshot? {
        coordinator.begin(
            kind: .t2OnlineRevive,
            ecidCanonicalHex: ecid,
            cpid: 0x8012,
            bdid: 0x0E,
            payload: payload,
            portDescription: "T2 port",
            now: Date(timeIntervalSince1970: 1))
    }

    func testOneSlotAndImmutableSnapshot() {
        let coordinator = ActiveOperationCoordinator()
        defer { coordinator.resetForTesting() }
        let first = snapshot(coordinator)
        XCTAssertNotNil(first)
        XCTAssertTrue(coordinator.isBusy)
        let second = snapshot(coordinator, ecid: "1111111111111111")
        XCTAssertNotNil(second)
        XCTAssertTrue(coordinator.isBusy)
        coordinator.end(id: first?.id)
        XCTAssertTrue(coordinator.isBusy)
        coordinator.end(id: second?.id)
        XCTAssertFalse(coordinator.isBusy)
        XCTAssertNotNil(snapshot(coordinator, ecid: "1111111111111111"))
    }

    func testTOCTOURejectsMutatedIdentityOrPayload() {
        let coordinator = ActiveOperationCoordinator()
        defer { coordinator.resetForTesting() }
        let session = snapshot(coordinator)
        XCTAssertNotNil(session)
        guard let session else { return }
        XCTAssertTrue(coordinator.matchesForLaunch(
            session,
            ecidCanonicalHex: "0123456789ABCDEF",
            cpid: 0x8012,
            bdid: 0x0E,
            payload: .bridgeOSOnline,
            portDescription: "T2 port"))
        XCTAssertFalse(coordinator.matchesForLaunch(
            session,
            ecidCanonicalHex: "0123456789ABCDEF",
            cpid: 0x8012,
            bdid: 0x0E,
            payload: .localIPSW(
                url: URL(fileURLWithPath: "/tmp/x.ipsw"),
                contentDigest: "digest"),
            portDescription: "T2 port"))
        XCTAssertFalse(coordinator.matchesForLaunch(
            session,
            ecidCanonicalHex: "1111111111111111",
            cpid: 0x8012,
            bdid: 0x0E,
            payload: .bridgeOSOnline,
            portDescription: "T2 port"))
    }

    func testTerminationPolicyBlocksCoordinatorBusy() {
        XCTAssertEqual(
            MRAApplicationDelegate.TerminationPolicy.decide(
                deepSessionActive: false,
                restoreTaskActive: false,
                captureNeedsDecision: false,
                coordinatorBusy: true),
            .blockActiveOperation)
        XCTAssertEqual(
            MRAApplicationDelegate.TerminationPolicy.decide(
                deepSessionActive: false,
                restoreTaskActive: false,
                captureNeedsDecision: false,
                coordinatorBusy: false),
            .allowNow)
    }

    func testPayloadModesAreDisjoint() {
        let local = RestorePayload.localIPSW(
            url: URL(fileURLWithPath: "/tmp/a.ipsw"), contentDigest: "abc")
        XCTAssertFalse(local.isOnline)
        XCTAssertEqual(local.localURL?.path, "/tmp/a.ipsw")
        XCTAssertEqual(local.contentDigest, "abc")
        XCTAssertTrue(RestorePayload.bridgeOSOnline.isOnline)
        XCTAssertNil(RestorePayload.bridgeOSOnline.localURL)
    }
}

extension R9AOperationTests {
    func testT2DestructiveCopyTranslatesInFourLanguages() {
        let defaults = UserDefaults.standard
        let prior = defaults.object(forKey: "ui.languageMode")
        defer {
            if let prior { defaults.set(prior, forKey: "ui.languageMode") }
            else { defaults.removeObject(forKey: "ui.languageMode") }
        }
        let source = "联网恢复会抹除目标 Mac 内部 SSD 全部数据并销毁加密密钥，完成后需要联网重装 macOS。此操作不可撤销。"
        for code in ["zh-Hant", "en", "ja", "ko"] {
            defaults.set(code, forKey: "ui.languageMode")
            XCTAssertNotEqual(L10n.t(source), source, code)
        }
        defaults.set("en", forKey: "ui.languageMode")
        XCTAssertTrue(L10n.t(source).contains("erases"))
        XCTAssertTrue(L10n.t(source).contains("encryption keys"))
    }

    func testRestoreModeAndT2LabelsArePresent() throws {
        let root = URL(fileURLWithPath: #filePath)
            .deletingLastPathComponent()
            .deletingLastPathComponent()
            .deletingLastPathComponent()
        let view = try String(
            contentsOf: root.appendingPathComponent(
                "Sources/DeviceCapturePrototype/FirmwareRestoreWorkspaceView.swift"),
            encoding: .utf8)
        for token in [
            "restore-mode-picker", "t2-online-card", "t2-online-revive",
            "t2-online-restore", "t2-local-bridgeos-override",
            "restore-selected-firmware-compact", "其他不兼容固件",
            "deep-restore-inline",
        ] {
            XCTAssertTrue(view.contains(token), token)
        }
        XCTAssertFalse(view.contains(".sheet(isPresented: $showDeepRestore)"))
    }
}

import XCTest
import Foundation
@testable import DeviceCapturePrototype

/// R7.2：系统里存在旧版/残留 Helper 时的完整生命周期（升级 / 卸载 / 修复）。
///
/// 这些用例直接执行**仓库里的真实安装/卸载脚本**（非模拟），
/// 使用临时受管路径 + MRA_TEST_HARNESS=1，因此不需要 root，也不碰系统路径。
final class LegacyHelperLifecycleTests: XCTestCase {
    private var root: URL!
    private var appRoot: URL {
        URL(fileURLWithPath: #filePath)
            .deletingLastPathComponent().deletingLastPathComponent()
            .deletingLastPathComponent()
    }

    override func setUpWithError() throws {
        root = FileManager.default.temporaryDirectory
            .appendingPathComponent("legacy-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
    }

    override func tearDownWithError() throws {
        if let root { try? FileManager.default.removeItem(at: root) }
    }

    // MARK: - 夹具

    private struct Layout {
        let helper: URL
        let backend: URL
        let plist: URL
        let socket: URL
        let record: URL
        var label: String = "com.mra.devicecontrol.helper"
        var environment: [String: String] {
            // 独立 label：测试绝不触碰（也不依赖）本机真实的 launchd 服务。
            ["HELPER_DST": helper.path,
             "BACKEND_DST": backend.path,
             "PLIST_DST": plist.path,
             "SOCKET": socket.path,
             "RECORD_DIR": record.path,
             "LABEL": label,
             "MRA_TEST_HARNESS": "1"]
        }
    }

    private func makeLayout() throws -> Layout {
        let dst = root.appendingPathComponent("PrivilegedHelperTools", isDirectory: true)
        try FileManager.default.createDirectory(at: dst, withIntermediateDirectories: true)
        let label = "com.mra.devicecontrol.helper.test-\(UUID().uuidString.prefix(8))"
        return Layout(
            helper: dst.appendingPathComponent("com.mra.devicecontrol.helper"),
            backend: dst.appendingPathComponent("com.mra.direct_rid_dfu"),
            plist: root.appendingPathComponent("com.mra.devicecontrol.helper.plist"),
            socket: root.appendingPathComponent("com.mra.devicecontrol.helper.sock"),
            record: root.appendingPathComponent("record", isDirectory: true),
            label: label)
    }

    /// 旧版安装：内容是"任意旧哈希"，与当前包不一致。
    private func installLegacyFixture(_ layout: Layout, complete: Bool = true) throws {
        try Data("LEGACY-HELPER-0.2.0-PAYLOAD".utf8).write(to: layout.helper)
        if complete {
            try Data("LEGACY-BACKEND-0.2.0-PAYLOAD".utf8).write(to: layout.backend)
            let template = try String(
                contentsOf: appRoot.appendingPathComponent("com.mra.devicecontrol.helper.plist"),
                encoding: .utf8)
            let plist = template.replacingOccurrences(
                of: "com.mra.devicecontrol.helper", with: layout.label)
            try Data(plist.utf8).write(to: layout.plist)
        }
    }

    private func run(
        _ script: URL,
        layout: Layout,
        extra: [String] = [],
        extraEnvironment: [String: String] = [:]
    ) throws -> (code: Int32, output: String) {
        let process = Process()
        process.executableURL = URL(fileURLWithPath: "/bin/bash")
        process.arguments = [script.path] + extra
        var env = ProcessInfo.processInfo.environment
        for (k, v) in layout.environment { env[k] = v }
        for (k, v) in extraEnvironment { env[k] = v }
        process.environment = env
        let pipe = Pipe()
        process.standardOutput = pipe
        process.standardError = pipe
        try process.run()
        let data = (try? pipe.fileHandleForReading.readDataToEndOfFile()) ?? Data()
        process.waitUntilExit()
        return (process.terminationStatus, String(decoding: data, as: UTF8.self))
    }

    // MARK: - 1. 旧哈希 Helper 的一键卸载

    func testUninstallRemovesLegacyHashInstall() throws {
        let layout = try makeLayout()
        try installLegacyFixture(layout)
        let script = appRoot.appendingPathComponent("uninstall-mra-device-control.sh")
        let result = try run(script, layout: layout)
        XCTAssertEqual(result.code, 0, result.output)
        XCTAssertTrue(result.output.contains("EXISTING_INSTALL=UNKNOWN_VERSION"), result.output)
        XCTAssertTrue(result.output.contains("NOTE_UNKNOWN_VERSION_ALLOWED=YES"), result.output)
        XCTAssertTrue(result.output.contains("DELETE_VERIFY_OK"), result.output)
        XCTAssertFalse(FileManager.default.fileExists(atPath: layout.helper.path))
        XCTAssertFalse(FileManager.default.fileExists(atPath: layout.backend.path))
        XCTAssertFalse(FileManager.default.fileExists(atPath: layout.plist.path))
    }

    // MARK: - 2. 半安装残留（缺 backend/plist）的一键清理

    func testUninstallCleansHalfInstalledResidue() throws {
        let layout = try makeLayout()
        try installLegacyFixture(layout, complete: false)
        XCTAssertFalse(FileManager.default.fileExists(atPath: layout.backend.path))
        let script = appRoot.appendingPathComponent("uninstall-mra-device-control.sh")
        let result = try run(script, layout: layout)
        XCTAssertEqual(result.code, 0, result.output)
        XCTAssertTrue(result.output.contains("INCOMPLETE_SET=backend-missing"), result.output)
        XCTAssertTrue(result.output.contains("DELETE_VERIFY_OK"), result.output)
        XCTAssertFalse(FileManager.default.fileExists(atPath: layout.helper.path))
    }

    // MARK: - 3. 旧哈希安装场景：安装脚本不得被哈希 pin 卡死

    func testInstallClassifiesLegacyInstallWithoutAbort() throws {
        let layout = try makeLayout()
        try installLegacyFixture(layout)
        let script = appRoot.appendingPathComponent("install-mra-device-control.sh")
        let result = try run(
            script, layout: layout, extra: [],
            extraEnvironment: ["MRA_CLASSIFY_ONLY": "1"])
        // 关键回归：不得出现 STOP_UNKNOWN_VERSION / die_preflight 拒绝覆盖。
        XCTAssertFalse(result.output.contains("STOP_UNKNOWN_VERSION"), result.output)
        XCTAssertFalse(result.output.contains("INSTALL_ABORT: installed hashes"), result.output)
        XCTAssertTrue(
            result.output.contains("EXISTING_INSTALL=UNKNOWN_VERSION")
                || result.output.contains("EXISTING_INSTALL=KNOWN")
                || result.output.contains("EXISTING_INSTALL=INCOMPLETE"),
            result.output)
    }

    func testInstallClassifiesHalfInstallWithoutAbort() throws {
        let layout = try makeLayout()
        try installLegacyFixture(layout, complete: false)
        let script = appRoot.appendingPathComponent("install-mra-device-control.sh")
        let result = try run(
            script, layout: layout, extra: [],
            extraEnvironment: ["MRA_CLASSIFY_ONLY": "1"])
        XCTAssertFalse(result.output.contains("STOP_UNKNOWN_VERSION"), result.output)
        XCTAssertTrue(result.output.contains("EXISTING_INSTALL=INCOMPLETE"), result.output)
        XCTAssertTrue(result.output.contains("EXISTING_MISSING=backend"), result.output)
    }

    // MARK: - 4. 脚本源码级约束（防止回退）

    func testScriptsNeverGateOnExistingVersionHashes() throws {
        let install = try String(
            contentsOf: appRoot.appendingPathComponent("install-mra-device-control.sh"),
            encoding: .utf8)
        let uninstall = try String(
            contentsOf: appRoot.appendingPathComponent("uninstall-mra-device-control.sh"),
            encoding: .utf8)
        for text in [install, uninstall] {
            XCTAssertFalse(text.contains("refusing to overwrite"), "不得因旧版哈希拒绝升级")
            XCTAssertFalse(text.contains("No files were deleted."), "不得因旧版哈希拒绝卸载")
        }
        // 待安装载荷仍然必须 pin 校验（安全不能放松）
        XCTAssertTrue(install.contains("candidate-helper"))
        XCTAssertTrue(install.contains("candidate-backend"))
    }

    // MARK: - 5. 四种状态的按钮语义

    @MainActor
    func testFourStateButtonSemantics() {
        XCTAssertEqual(FirstRunSetupAction.decide(kind: .notInstalled), .install)
        XCTAssertEqual(FirstRunSetupAction.decide(kind: .knownLegacy), .upgrade)
        XCTAssertEqual(FirstRunSetupAction.decide(kind: .backendNeedsUpdate), .upgrade)
        XCTAssertEqual(FirstRunSetupAction.decide(kind: .mixedKnown), .repair)
        XCTAssertEqual(FirstRunSetupAction.decide(kind: .currentUnhealthy), .repair)
        XCTAssertEqual(FirstRunSetupAction.decide(kind: .currentHealthy), .verifyOnly)

        XCTAssertEqual(FirstRunSetupAction.upgrade.buttonTitle, L10n.t("升级并授权"))
        XCTAssertEqual(FirstRunSetupAction.upgrade.stateHint, L10n.t("检测到旧版组件，将原地升级。"))
        XCTAssertEqual(FirstRunSetupAction.repair.buttonTitle, L10n.t("修复并授权"))
        XCTAssertEqual(FirstRunSetupAction.repair.stateHint,
                       L10n.t("检测到组件异常或残留，将修复后授权。"))
        XCTAssertNil(FirstRunSetupAction.install.stateHint)
    }

    @MainActor
    func testCoordinatorExposesLegacyRecommendedAction() async {
        var performed: [HelperManagementAction] = []
        var kind: HelperEnvironmentKind = .knownLegacy
        let coordinator = FirstRunSetupCoordinator(dependencies: .init(
            currentKind: { kind },
            perform: { performed.append($0); kind = .currentHealthy },
            authorizationFailure: { nil },
            redetect: {},
            verifyDeepHelper: { true },
            verifyHandshake: { true },
            openSettings: { _ in false },
            openApplicationsFolder: {},
            lastManagementFailureSummary: { nil },
            lastManagementFullLog: { "" },
            requestActivationObserver: { _ in NSObject() },
            removeObserver: { _ in }))
        await coordinator.silentCheck()
        XCTAssertEqual(coordinator.recommendedAction, FirstRunSetupAction.upgrade)
        await coordinator.installAndAuthorize()
        XCTAssertEqual(performed, [.upgrade])
        XCTAssertTrue(coordinator.isReady)
    }
}

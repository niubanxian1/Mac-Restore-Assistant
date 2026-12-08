import XCTest
import Foundation
@testable import DeviceCapturePrototype

/// R7.3：Hardened Runtime 授权 entitlement、真实失败信息、Translocation 诚实引导。
final class FirstRunDiagnosticsTests: XCTestCase {
    private var appRoot: URL {
        URL(fileURLWithPath: #filePath)
            .deletingLastPathComponent().deletingLastPathComponent()
            .deletingLastPathComponent()
    }

    /// R11.31.4（P2-4）：隔离/无本机证书环境不得把「缺少签名身份」误报为产品失败。
    /// codesign 找不到开发证书时，安装脚本会在签名预检阶段如实中止；这是环境
    /// 缺失，必须以 XCTSkip 显式跳过并说明原因，而不是 fail。
    private func skipWhenSigningIdentityUnavailable(
        _ output: String,
        file: StaticString = #filePath,
        line: UInt = #line
    ) throws {
        for marker in ["no identity found", "App signature verification failed"] {
            if output.localizedCaseInsensitiveContains(marker) {
                throw XCTSkip(
                    "本机没有可用的 Apple Development 证书（命中「\(marker)」）；"
                        + "跳过签名依赖用例，不视为产品回归",
                    file: file, line: line)
            }
        }
    }

    // MARK: - 1. entitlements / Info.plist

    func testEntitlementsFileContainsAppleEvents() throws {
        let url = appRoot.appendingPathComponent(
            "entitlements/MRA-DeviceCapturePrototype.entitlements")
        let text = try String(contentsOf: url, encoding: .utf8)
        XCTAssertTrue(text.contains("com.apple.security.automation.apple-events"), text)
        XCTAssertTrue(text.contains("<true/>"))
    }

    func testInfoPlistHasAppleEventsUsageDescription() throws {
        let url = appRoot.appendingPathComponent("Info.plist")
        let data = try Data(contentsOf: url)
        let plist = try XCTUnwrap(
            PropertyListSerialization.propertyList(from: data, format: nil) as? [String: Any])
        let description = plist["NSAppleEventsUsageDescription"] as? String
        XCTAssertNotNil(description)
        XCTAssertFalse(description?.isEmpty ?? true)
    }

    func testBuildScriptSignsWithEntitlementsAndGatesThem() throws {
        let script = try String(
            contentsOf: appRoot.deletingLastPathComponent()
                .appendingPathComponent("scripts/build_ui_candidate_shell.sh"),
            encoding: .utf8)
        XCTAssertTrue(script.contains("--entitlements"))
        XCTAssertTrue(script.contains("com.apple.security.automation.apple-events"))
        XCTAssertTrue(script.contains("NSAppleEventsUsageDescription"))
    }

    /// 打包产物（可选）：真实签名后的 entitlements 必须包含 Apple Events。
    func testPackagedAppEntitlementsContainAppleEvents() throws {
        guard let path = ProcessInfo.processInfo.environment["MRA_PACKAGED_APP"],
              !path.isEmpty else {
            throw XCTSkip("MRA_PACKAGED_APP 未设置：跳过打包产物 entitlements 校验")
        }
        let process = Process()
        process.executableURL = URL(fileURLWithPath: "/usr/bin/codesign")
        process.arguments = ["-d", "--entitlements", "-", path]
        let pipe = Pipe()
        process.standardOutput = pipe
        process.standardError = pipe
        try process.run()
        let data = (try? pipe.fileHandleForReading.readDataToEndOfFile()) ?? Data()
        process.waitUntilExit()
        let text = String(decoding: data, as: UTF8.self)
        XCTAssertTrue(text.contains("com.apple.security.automation.apple-events"), text)
    }

    // MARK: - 2. 管理命令失败必须给出真实 exit + stderr

    func testManagementFailureSummaryShowsExitCodeAndStderr() {
        let result = CommandResult(
            exitCode: 3,
            stdout: "checking\nSTOP_UNKNOWN_VERSION",
            stderr: "permission denied\nmissing backend\n")
        let summary = HelperManagementDiagnostics.summary(result)
        XCTAssertTrue(summary.contains("exit=(3)"), summary)
        XCTAssertTrue(summary.contains("missing backend"), summary)
        XCTAssertTrue(summary.contains("STOP_UNKNOWN_VERSION"), summary)
    }

    // MARK: - 3. Translocation 不得走系统设置文案

    @MainActor
    func testTranslocatedFailureGuidesToApplicationsNotSystemSettings() async {
        var openedSettings = 0
        var openedApplications = 0
        let failure = HelperAuthorizationFailure(
            kind: .translocated,
            headline: "App 正从临时隔离路径运行",
            guidance: "",
            settingsURL: URL(string: "x-apple.systempreferences:com.apple.preference.security"),
            detail: "")
        let coordinator = FirstRunSetupCoordinator(dependencies: .init(
            currentKind: { .notInstalled },
            perform: { _ in },
            authorizationFailure: { failure },
            redetect: {},
            verifyDeepHelper: { true },
            verifyHandshake: { true },
            openSettings: { _ in openedSettings += 1; return true },
            openApplicationsFolder: { openedApplications += 1 },
            lastManagementFailureSummary: { "exit=(1) · stderr: quarantined" },
            lastManagementFullLog: { "full" },
            requestActivationObserver: { _ in NSObject() },
            removeObserver: { _ in }))

        await coordinator.installAndAuthorize()
        guard case .needsRelocation = coordinator.phase else {
            return XCTFail("translocated 应为 needsRelocation: \(coordinator.phase)")
        }
        XCTAssertEqual(openedSettings, 0, "Translocation 绝不应打开系统设置")
        XCTAssertFalse(coordinator.autoOpenedSettings)
        coordinator.openApplicationsFolder()
        XCTAssertEqual(openedApplications, 1)
    }

    @MainActor
    func testSettingsClaimOnlyWhenOpenSucceeds() async {
        func make(openResult: Bool) -> FirstRunSetupCoordinator {
            let failure = HelperAuthorizationFailure(
                kind: .requiresApproval,
                headline: "需要批准后台项",
                guidance: "",
                settingsURL: URL(string: "x-apple.systempreferences:com.apple.LoginItems-Settings.extension"),
                detail: "")
            return FirstRunSetupCoordinator(dependencies: .init(
                currentKind: { .notInstalled },
                perform: { _ in },
                authorizationFailure: { failure },
                redetect: {},
                verifyDeepHelper: { true },
                verifyHandshake: { true },
                openSettings: { _ in openResult },
                openApplicationsFolder: {},
                lastManagementFailureSummary: { nil },
            lastManagementFullLog: { "" },
                requestActivationObserver: { _ in NSObject() },
                removeObserver: { _ in }))
        }
        let opened = make(openResult: true)
        await opened.installAndAuthorize()
        XCTAssertTrue(opened.autoOpenedSettings, "打开成功才可提示已打开")

        let failed = make(openResult: false)
        await failed.installAndAuthorize()
        XCTAssertFalse(failed.autoOpenedSettings, "打开失败绝不可谎称已打开")
    }

    // MARK: - 4. 安装脚本必须清除已安装副本的 quarantine

    func testInstallScriptClearsQuarantineOnInstalledPayloads() throws {
        let script = try String(
            contentsOf: appRoot.appendingPathComponent("install-mra-device-control.sh"),
            encoding: .utf8)
        XCTAssertTrue(script.contains("clear_installed_quarantine"))
        XCTAssertTrue(script.contains("com.apple.quarantine"))
        // 拷贝前仍必须做载荷 pin 校验（不能被 quarantine 清理削弱）
        XCTAssertTrue(script.contains("candidate-helper"))
        XCTAssertTrue(script.contains("candidate-backend"))
    }


    // MARK: - 5. R7.4 GUI 隔离属性 + 脚本错误分类

    /// 真实脚本：带 quarantine 的临时载荷 + 无 TTY + GUI 批准标志 ⇒ 不得再中止。
    func testGuiApprovedQuarantineBypassesTTYWithoutTTY() throws {
        let scriptURL = appRoot.appendingPathComponent("install-mra-device-control.sh")
        let script = try String(contentsOf: scriptURL, encoding: .utf8)
        XCTAssertTrue(script.contains("MRA_GUI_APPROVED_QUARANTINE"))
        XCTAssertTrue(script.contains("GUI_APPROVED_QUARANTINE=YES"))
        // CLI 无参数路径仍保留 TTY 保护（不得删掉原提示）
        XCTAssertTrue(script.contains("quarantine present and no TTY for confirmation"))
    }

    /// 脚本级实跑：真实脚本 + 带 quarantine 的候选载荷 + 显式无 TTY + GUI 标志。
    /// 目标：命中 quarantine 分支后，不再因“无 TTY”中止；同时 pin 仍然生效。
    func testInstallerSkipsTTYAbortWhenGuiApproved() throws {
        func makeFakeApp(quarantine: Bool, tamperHelper: Bool) throws -> URL {
            let root = FileManager.default.temporaryDirectory
                .appendingPathComponent("r74-\(UUID().uuidString)", isDirectory: true)
            let app = root.appendingPathComponent("Fake.app", isDirectory: true)
            let resources = app.appendingPathComponent("Contents/Resources")
            let macos = app.appendingPathComponent("Contents/MacOS")
            try FileManager.default.createDirectory(at: resources, withIntermediateDirectories: true)
            try FileManager.default.createDirectory(at: macos, withIntermediateDirectories: true)
            let helper = resources.appendingPathComponent("mra-helper")
            try FileManager.default.copyItem(
                at: appRoot.appendingPathComponent("Resources/mra-helper"), to: helper)
            if tamperHelper {
                let handle = try FileHandle(forWritingTo: helper)
                try handle.seekToEnd()
                try handle.write(contentsOf: Data([0x00]))
                try handle.close()
            }
            try FileManager.default.copyItem(
                at: appRoot.appendingPathComponent("Resources/direct_rid_dfu"),
                to: resources.appendingPathComponent("direct_rid_dfu"))
            try FileManager.default.copyItem(
                at: appRoot.appendingPathComponent("Resources/mra-helper"),
                to: macos.appendingPathComponent("DeviceCapturePrototype"))
            try FileManager.default.copyItem(
                at: appRoot.appendingPathComponent("Info.plist"),
                to: app.appendingPathComponent("Contents/Info.plist"))
            if quarantine {
                for name in ["mra-helper", "direct_rid_dfu"] {
                    _ = try? Process.run(
                        URL(fileURLWithPath: "/usr/bin/xattr"),
                        arguments: ["-w", "com.apple.quarantine", "0081;00000000;MRA;",
                                    resources.appendingPathComponent(name).path])
                }
            }
            // P0-1 要求 App TeamIdentifier 必须匹配；测试用本机真实开发证书签名，
            // 没有可用证书时由调用方跳过（绝不放宽生产校验）。
            let identity = ProcessInfo.processInfo.environment["MRA_TEST_CODESIGN_IDENTITY"]
                ?? "Apple Development: liuhaifeng2001522@gmail.com (236PF79JKR)"
            _ = try? Process.run(URL(fileURLWithPath: "/usr/bin/codesign"),
                                 arguments: ["--force", "--sign", identity, "--deep", app.path])
            return app
        }

        func runInstaller(app: URL) throws -> String {
            let root = app.deletingLastPathComponent()
            let dst = root.appendingPathComponent("PHT", isDirectory: true)
            try FileManager.default.createDirectory(at: dst, withIntermediateDirectories: true)
            let process = Process()
            process.executableURL = URL(fileURLWithPath: "/bin/bash")
            process.arguments = [appRoot.appendingPathComponent("install-mra-device-control.sh").path]
            var env = ProcessInfo.processInfo.environment
            env["HELPER_DST"] = dst.appendingPathComponent("com.mra.devicecontrol.helper").path
            env["BACKEND_DST"] = dst.appendingPathComponent("com.mra.direct_rid_dfu").path
            env["PLIST_DST"] = root.appendingPathComponent("com.mra.devicecontrol.helper.plist").path
            env["SOCKET"] = root.appendingPathComponent("s.sock").path
            env["RECORD_DIR"] = root.appendingPathComponent("rec").path
            env["MRA_APP_DIR"] = app.path
            env["MRA_GUI_APPROVED_QUARANTINE"] = "1"
            env["MRA_TEST_HARNESS"] = "1"
            env["LABEL"] = "com.mra.devicecontrol.helper.test-\(UUID().uuidString.prefix(6))"
            process.environment = env
            process.standardInput = FileHandle.nullDevice
            let pipe = Pipe()
            process.standardOutput = pipe
            process.standardError = pipe
            try process.run()
            let data = (try? pipe.fileHandleForReading.readDataToEndOfFile()) ?? Data()
            process.waitUntilExit()
            defer { try? FileManager.default.removeItem(at: root) }
            return String(decoding: data, as: UTF8.self)
        }

        // 1) 带 quarantine + GUI 批准 + 无 TTY ⇒ 不得再以“无 TTY”中止
        let approved = try runInstaller(app: try makeFakeApp(quarantine: true, tamperHelper: false))
        try skipWhenSigningIdentityUnavailable(approved)
        if approved.contains("TeamIdentifier mismatch") {
            throw XCTSkip("本机没有可用的 Apple Development 证书，跳过 TeamIdentifier 依赖用例")
        }
        XCTAssertFalse(approved.contains("no TTY for confirmation"),
                       "GUI 批准后不得因无 TTY 中止: \(approved)")
        XCTAssertTrue(approved.contains("GUI_APPROVED_QUARANTINE=YES"),
                      "应命中 GUI 批准分支: \(approved)")
        XCTAssertTrue(approved.contains("HASH candidate-helper"), approved)

        // 2) 载荷被篡改 ⇒ pin 仍然生效（在 quarantine 之前就拒绝）
        let tampered = try runInstaller(app: try makeFakeApp(quarantine: true, tamperHelper: true))
        try skipWhenSigningIdentityUnavailable(tampered)
        XCTAssertTrue(tampered.contains("candidate-helper hash mismatch"), tampered)
        XCTAssertFalse(tampered.contains("GUI_APPROVED_QUARANTINE=YES"), tampered)
    }

    /// 脚本非零退出必须归类为失败（展示 exit+stderr），不得归为 needsApproval。
    @MainActor
    func testScriptFailureIsNotClassifiedAsNeedsApproval() async {
        var openedSettings = 0
        let failure = HelperAuthorizationFailure(
            kind: .failed,
            headline: "管理命令失败",
            guidance: "",
            settingsURL: URL(string: "x-apple.systempreferences:com.apple.preference.security"),
            detail: "INSTALL_ABORT: quarantine present and no TTY for confirmation")
        let coordinator = FirstRunSetupCoordinator(dependencies: .init(
            currentKind: { .notInstalled },
            perform: { _ in },
            authorizationFailure: { failure },
            redetect: {},
            verifyDeepHelper: { true },
            verifyHandshake: { true },
            openSettings: { _ in openedSettings += 1; return true },
            openApplicationsFolder: {},
            lastManagementFailureSummary: {
                "exit=(1) · stderr: INSTALL_ABORT: quarantine present and no TTY"
            },
            lastManagementFullLog: { "exit=(1) · stderr: INSTALL_ABORT: quarantine present" },
            requestActivationObserver: { _ in NSObject() },
            removeObserver: { _ in }))
        await coordinator.installAndAuthorize()
        guard case .failed(let message) = coordinator.phase else {
            return XCTFail("脚本失败必须为 failed: \(coordinator.phase)")
        }
        XCTAssertTrue(message.contains("INSTALL_ABORT") || message.contains("失败"))
        XCTAssertEqual(openedSettings, 0, "脚本错误绝不应打开系统设置")
        XCTAssertFalse(coordinator.autoOpenedSettings)
        XCTAssertTrue(coordinator.failureFullLog.contains("exit=(1)"))
    }
}

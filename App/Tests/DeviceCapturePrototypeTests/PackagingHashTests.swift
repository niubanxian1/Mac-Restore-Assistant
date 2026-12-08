import XCTest
import Foundation
import CryptoKit
@testable import DeviceCapturePrototype

/// R7.1：安装载荷哈希必须与安装脚本 / 运行时清单完全一致。
/// 这是对 `INSTALL_ABORT: candidate-helper hash mismatch` 的离线回归门禁。
final class PackagingHashTests: XCTestCase {
    private var appRoot: URL {
        URL(fileURLWithPath: #filePath)
            .deletingLastPathComponent()   // Tests/DeviceCapturePrototypeTests
            .deletingLastPathComponent()   // Tests
            .deletingLastPathComponent()   // App
    }

    private func sha256(_ url: URL) throws -> String {
        let data = try Data(contentsOf: url)
        return SHA256.hash(data: data).map { String(format: "%02x", $0) }.joined()
    }

    private func expected(_ name: String, in script: URL) throws -> String {
        let text = try String(contentsOf: script, encoding: .utf8)
        for line in text.split(separator: "\n") {
            let trimmed = line.trimmingCharacters(in: .whitespaces)
            guard trimmed.hasPrefix(name + "=\""), trimmed.hasSuffix("\"") else { continue }
            return String(trimmed.dropFirst(name.count + 2).dropLast())
        }
        throw XCTSkip("\(script.lastPathComponent) 中没有 \(name)")
    }

    /// 仓库内源载荷 == 安装脚本期望 == 卸载脚本期望。
    func testInstallScriptPinsMatchRepositoryPayloads() throws {
        let helper = appRoot.appendingPathComponent("Resources/mra-helper")
        let backend = appRoot.appendingPathComponent("Resources/direct_rid_dfu")
        let install = appRoot.appendingPathComponent("install-mra-device-control.sh")
        let uninstall = appRoot.appendingPathComponent("uninstall-mra-device-control.sh")

        let helperHash = try sha256(helper)
        let backendHash = try sha256(backend)
        XCTAssertEqual(helperHash, try expected("EXPECTED_HELPER", in: install))
        XCTAssertEqual(backendHash, try expected("EXPECTED_BACKEND", in: install))
        XCTAssertEqual(helperHash, try expected("EXPECTED_HELPER", in: uninstall))
        XCTAssertEqual(backendHash, try expected("EXPECTED_BACKEND", in: uninstall))
    }

    /// 运行时清单（KnownHelperManifest）与真实载荷一致：否则状态会被误判为“旧版/未知”。
    func testKnownHelperManifestMatchesPayloads() throws {
        let helperHash = try sha256(appRoot.appendingPathComponent("Resources/mra-helper"))
        let backendHash = try sha256(appRoot.appendingPathComponent("Resources/direct_rid_dfu"))
        XCTAssertEqual(KnownHelperManifest.expectedCurrentHelperSHA256, helperHash)
        XCTAssertEqual(KnownHelperManifest.expectedCurrentBackendSHA256, backendHash)
        XCTAssertEqual(KnownHelperManifest.currentTriplet.helperSHA256, helperHash)
        XCTAssertEqual(KnownHelperManifest.currentTriplet.backendSHA256, backendHash)
    }

    /// 打包后的 .app（若提供路径）必须仍然满足同一约束——这是构建门禁的镜像检查。
    func testPackagedAppPayloadsMatchBundledInstallScript() throws {
        guard let path = ProcessInfo.processInfo.environment["MRA_PACKAGED_APP"],
              !path.isEmpty else {
            throw XCTSkip("MRA_PACKAGED_APP 未设置：跳过打包产物校验")
        }
        let app = URL(fileURLWithPath: path)
        let resources = app.appendingPathComponent("Contents/Resources")
        let script = resources.appendingPathComponent(
            "helper-management/install-mra-device-control.sh")
        let helperActual = try sha256(resources.appendingPathComponent("mra-helper"))
        let backendActual = try sha256(resources.appendingPathComponent("direct_rid_dfu"))
        XCTAssertEqual(helperActual, try expected("EXPECTED_HELPER", in: script))
        XCTAssertEqual(backendActual, try expected("EXPECTED_BACKEND", in: script))
    }

    /// 卸载 Helper 后重开 App：根部闸门必须显示「安装并授权」，而不是主界面。
    @MainActor
    func testUninstalledHelperShowsOnboardingGate() async {
        XCTAssertTrue(FirstRunRootGate.showsOnboarding(isReady: false, bypassesOnboarding: false))
        XCTAssertFalse(FirstRunRootGate.showsOnboarding(isReady: true, bypassesOnboarding: false))
        XCTAssertFalse(FirstRunRootGate.showsOnboarding(isReady: false, bypassesOnboarding: true))
        XCTAssertEqual(FirstRunSetupAction.decide(kind: .notInstalled), .install)

        var performed: [HelperManagementAction] = []
        let coordinator = FirstRunSetupCoordinator(dependencies: .init(
            currentKind: { .notInstalled },
            perform: { performed.append($0) },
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
        if case .needsInstall = coordinator.phase {} else {
            XCTFail("卸载后应为待安装状态: \(coordinator.phase)")
        }
        XCTAssertTrue(FirstRunRootGate.showsOnboarding(
            isReady: coordinator.isReady, bypassesOnboarding: false))
        XCTAssertTrue(performed.isEmpty, "静默检查不得自动安装")
    }
}

import Foundation
import XCTest
@testable import DeviceCapturePrototype

/// R11.31.19b（P0 实机升级死锁回归）：
/// 本机已安装 R11.31.18 的旧 helper（3ad5d7…）+ 当前 backend/plist 时，
/// 首屏必须识别为「已知旧版 → 升级并授权」，或至少提供可执行的修复动作；
/// 绝不允许出现「按钮显示修复，但点击返回『当前 Helper 状态不提供该管理动作』」。
@MainActor
final class R11_31_19bHelperUpgradeDeadlockTests: XCTestCase {
    private var root: URL!

    override func setUpWithError() throws {
        root = FileManager.default.temporaryDirectory
            .appendingPathComponent("r113119b-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
    }

    override func tearDownWithError() throws {
        if let root { try? FileManager.default.removeItem(at: root) }
    }

    private func destinations() -> HelperDestinations {
        HelperDestinations(
            helper: root.appendingPathComponent("helper"),
            backend: root.appendingPathComponent("backend"),
            plist: root.appendingPathComponent("plist"),
            socket: root.appendingPathComponent("sock"),
            logDirectory: root.appendingPathComponent("logs", isDirectory: true),
            packageDirectory: root)
    }

    private func makeScripts() throws {
        for name in ["install-mra-device-control.sh", "uninstall-mra-device-control.sh"] {
            let url = root.appendingPathComponent(name)
            try Data("#!/bin/sh\nexit 0\n".utf8).write(to: url)
            try FileManager.default.setAttributes(
                [.posixPermissions: 0o755], ofItemAtPath: url.path)
        }
    }

    private func model(
        _ io: MockHelperEnvironmentIO,
        _ exec: MockHelperCommandExecutor
    ) throws -> HelperEnvironmentModel {
        try makeScripts()
        let made = HelperEnvironmentModel(
            destinations: destinations(), io: io, executor: exec,
            requireExecutor: true)
        made.appPathOverride = "/Applications/MRA.app"
        return made
    }

    private let legacyHelper =
        "3ad5d7fe711e02ff5f24ee9310a8d16525f9ac00e495a79e82bb2d460749986e"

    // MARK: - 本机真实升级状态

    func testInstalledR113118TripletIsKnownLegacyAndUpgradeable() async throws {
        // 1) 清单必须把本机实际安装的三元组认定为已知旧版。
        XCTAssertTrue(KnownHelperManifest.isKnownLegacyTriplet(
            helper: legacyHelper,
            backend: KnownHelperManifest.expectedCurrentBackendSHA256,
            plist: KnownHelperManifest.expectedCurrentPlistSHA256),
            "本机 3ad5d7 + 当前 backend/plist 必须被识别为已知旧版")

        // 2) 首屏状态：已知旧版 → 升级并授权，动作必须被执行而不是被门禁拒绝。
        let io = MockHelperEnvironmentIO()
        io.files = [
            destinations().helper.path: (legacyHelper, "6NFD357KL3", "签名有效"),
            destinations().backend.path: (
                KnownHelperManifest.expectedCurrentBackendSHA256, "6NFD357KL3", "签名有效"),
            destinations().plist.path: (
                KnownHelperManifest.expectedCurrentPlistSHA256, nil, "N/A"),
        ]
        io.launchctl = "state = running\npid = 339"
        io.socketIsListening = true
        let exec = MockHelperCommandExecutor()
        let model = try model(io, exec)
        model.redetect()

        XCTAssertEqual(model.snapshot.kind, .knownLegacy)
        XCTAssertTrue(model.snapshot.allowedActions.contains(.upgrade))
        let action = FirstRunSetupAction.resolve(
            kind: model.snapshot.kind,
            allowedActions: model.snapshot.allowedActions)
        XCTAssertEqual(action, .upgrade)
        XCTAssertEqual(action.buttonTitle, "升级并授权")

        await model.perform(.upgrade)
        XCTAssertEqual(exec.runs.count, 1)
        XCTAssertEqual(
            exec.runs.first?.executable.lastPathComponent,
            "install-mra-device-control.sh")
        XCTAssertNil(model.authorizationFailure,
                     "升级动作不得返回「当前 Helper 状态不提供该管理动作」")
    }

    func testLegacyHelperWithMixedCompanionStillOffersUpgrade() async throws {
        // 旧 helper + 未知/混合的伴随文件也不得掉进"检测未完成"死胡同。
        let io = MockHelperEnvironmentIO()
        io.files = [
            destinations().helper.path: (legacyHelper, "6NFD357KL3", "签名有效"),
            destinations().backend.path: (
                KnownHelperManifest.knownLegacyBackendSHA256[0], "6NFD357KL3", "签名有效"),
        ]
        let exec = MockHelperCommandExecutor()
        let model = try model(io, exec)
        model.redetect()
        XCTAssertEqual(model.snapshot.kind, .knownLegacy)
        XCTAssertTrue(model.snapshot.allowedActions.contains(.upgrade))
    }

    // MARK: - 无法归类时的修复出口

    func testDetectFailedOffersExecutableRepair() async throws {
        // 已知文件但组合无法归类：helper 当前 + backend 旧版 2a00 + plist 当前。
        let io = MockHelperEnvironmentIO()
        io.files = [
            destinations().helper.path: (
                KnownHelperManifest.expectedCurrentHelperSHA256, "6NFD357KL3", "签名有效"),
            destinations().backend.path: (
                KnownHelperManifest.knownLegacyBackendSHA256[0], "6NFD357KL3", "签名有效"),
            destinations().plist.path: (
                KnownHelperManifest.expectedCurrentPlistSHA256, nil, "N/A"),
        ]
        let exec = MockHelperCommandExecutor()
        let model = try model(io, exec)
        model.redetect()

        XCTAssertEqual(model.snapshot.kind, .detectFailed)
        XCTAssertTrue(model.snapshot.allowedActions.contains(.repair),
                      "无法归类的受管文件必须提供修复动作")
        let action = FirstRunSetupAction.resolve(
            kind: model.snapshot.kind,
            allowedActions: model.snapshot.allowedActions)
        XCTAssertEqual(action, .repair)

        await model.perform(.repair)
        XCTAssertEqual(exec.runs.count, 1,
                       "修复动作必须真正调用安装脚本")
        XCTAssertNil(model.authorizationFailure)
    }

    func testResolveNeverReturnsAnActionOutsideAllowedSet() {
        let kinds: [HelperEnvironmentKind] = [
            .notInstalled, .currentHealthy, .currentUnhealthy, .knownLegacy,
            .backendNeedsUpdate, .unknown, .mixedKnown, .detectFailed,
        ]
        let allowedSets: [[HelperManagementAction]] = [
            [], [.install, .redetect], [.upgrade, .uninstall, .redetect],
            [.repair, .uninstall, .redetect], [.redetect, .uninstall],
        ]
        for kind in kinds {
            for allowed in allowedSets {
                let resolved = FirstRunSetupAction.resolve(
                    kind: kind, allowedActions: allowed)
                if let management = resolved.managementAction {
                    XCTAssertTrue(
                        allowed.isEmpty || allowed.contains(management),
                        "kind=\(kind) allowed=\(allowed) resolved=\(resolved) 越界")
                }
            }
        }
        // 没有任何管理动作被允许时必须退回重新检测，而不是展示不可执行按钮。
        XCTAssertEqual(
            FirstRunSetupAction.resolve(
                kind: .detectFailed, allowedActions: [.redetect]),
            .redetect)
        XCTAssertNil(FirstRunSetupAction.redetect.managementAction)
    }

    /// 本机实测（不安装、不授权、只读）：仅在显式开启时运行。
    /// 用真实 /Library 载荷验证「已知旧版必须可升级」，而不是只跑 mock。
    func testLiveInstalledLegacyPayloadIsUpgradeableOnThisMac() throws {
        guard ProcessInfo.processInfo.environment["MRA_LIVE_HELPER_UPGRADE_CHECK"] == "1" else {
            throw XCTSkip("MRA_LIVE_HELPER_UPGRADE_CHECK 未设置：跳过本机只读实测")
        }
        let dest = HelperDestinations.system
        let io = LiveHelperEnvironmentIO()
        guard FileManager.default.fileExists(atPath: dest.helper.path) else {
            throw XCTSkip("本机未安装 Helper")
        }
        let helperSHA = try io.sha256(of: dest.helper)
        let model = HelperEnvironmentModel(destinations: dest, io: io)
        model.redetect()
        print("LIVE_HELPER_KIND=\(model.snapshot.kind) ACTIONS=\(model.snapshot.allowedActions)")
        guard KnownHelperManifest.classifyHelper(sha256: helperSHA) == .knownLegacy else {
            throw XCTSkip("本机 helper 不是已知旧版：\(helperSHA)")
        }
        XCTAssertEqual(model.snapshot.kind, .knownLegacy)
        XCTAssertTrue(model.snapshot.allowedActions.contains(.upgrade))
        XCTAssertFalse(model.snapshot.allowedActions.contains(.install))
        let resolved = FirstRunSetupAction.resolve(
            kind: model.snapshot.kind,
            allowedActions: model.snapshot.allowedActions)
        XCTAssertEqual(resolved, .upgrade)
        XCTAssertEqual(resolved.buttonTitle, "升级并授权")
    }

    // MARK: - 首屏协调器

    private func makeCoordinator(
        kind: HelperEnvironmentKind,
        allowed: [HelperManagementAction],
        performed: @escaping (HelperManagementAction) -> Void
    ) -> FirstRunSetupCoordinator {
        var current = kind
        let deps = FirstRunSetupCoordinator.Dependencies(
            currentKind: { current },
            currentAllowedActions: { allowed },
            perform: { action in
                performed(action)
                current = .currentHealthy
            },
            authorizationFailure: { nil },
            redetect: {},
            verifyDeepHelper: { true },
            verifyHandshake: { true },
            openSettings: { _ in true },
            openApplicationsFolder: {},
            lastManagementFailureSummary: { nil },
            lastManagementFullLog: { "" },
            requestActivationObserver: { _ in NSObject() },
            removeObserver: { _ in })
        return FirstRunSetupCoordinator(dependencies: deps)
    }

    func testFirstScreenRepairForDetectFailedIsExecuted() async {
        var performed: [HelperManagementAction] = []
        let coordinator = makeCoordinator(
            kind: .detectFailed,
            allowed: [.repair, .uninstall, .redetect],
            performed: { performed.append($0) })
        await coordinator.silentCheck()
        XCTAssertEqual(coordinator.recommendedAction, .repair)
        await coordinator.installAndAuthorize()
        XCTAssertEqual(performed, [.repair],
                       "首屏「修复并授权」必须真正执行，而不是被门禁拒绝")
        if case .ready = coordinator.phase {} else {
            XCTFail("修复成功后应进入 ready，实际 \(coordinator.phase)")
        }
    }

    func testFirstScreenDoesNotExecuteUnallowedRepair() async {
        var performed: [HelperManagementAction] = []
        let coordinator = makeCoordinator(
            kind: .detectFailed,
            allowed: [.redetect],
            performed: { performed.append($0) })
        await coordinator.silentCheck()
        XCTAssertEqual(coordinator.recommendedAction, .redetect)
        await coordinator.installAndAuthorize()
        XCTAssertTrue(performed.isEmpty,
                      "没有允许的管理动作时绝不调用 perform()")
        if case .failed(let message) = coordinator.phase {
            XCTAssertTrue(message.contains("重新检测"), message)
        } else {
            XCTFail("应提示重新检测，实际 \(coordinator.phase)")
        }
    }
}

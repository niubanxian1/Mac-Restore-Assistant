import XCTest
import Foundation
@testable import DeviceCapturePrototype

/// R7：首次一键安装授权、切回自动续跑、静默直进、覆盖升级只修变更。
@MainActor
final class FirstRunSetupTests: XCTestCase {
    private final class Recorder {
        var performed: [HelperManagementAction] = []
        var openedSettings: [URL?] = []
        var observers = 0
        var removed = 0
        var activationHandler: (() -> Void)?
    }

    private func makeCoordinator(
        kinds: [HelperEnvironmentKind],
        failure: HelperAuthorizationFailure? = nil,
        handshake: Bool = true,
        deep: Bool = true,
        recorder: Recorder
    ) -> FirstRunSetupCoordinator {
        // 模型：安装前 = kinds.first；perform 成功后 = kinds.last（更接近真实状态迁移）。
        var current = kinds.first ?? .notInstalled
        var installAttempted = false
        let afterInstall = kinds.last ?? .currentHealthy
        let deps = FirstRunSetupCoordinator.Dependencies(
            currentKind: { current },
            perform: { action in
                recorder.performed.append(action)
                installAttempted = true
                if failure == nil { current = afterInstall }
            },
            authorizationFailure: { failure },
            // 用户在系统设置里批准后，重新检测会显示「已安装且健康」。
            redetect: {
                if installAttempted { current = afterInstall }
            },
            verifyDeepHelper: { deep },
            verifyHandshake: { handshake },
            openSettings: { download in
                recorder.openedSettings.append(download)
                return true
            },
            openApplicationsFolder: {},
            lastManagementFailureSummary: { nil },
            lastManagementFullLog: { "" },
            requestActivationObserver: { handler in
                recorder.observers += 1
                recorder.activationHandler = handler
                return NSObject()
            },
            removeObserver: { _ in recorder.removed += 1 })
        return FirstRunSetupCoordinator(dependencies: deps)
    }

    // 1) 首次打开：一键完成安装 + 授权 + 校验
    func testFirstRunSingleButtonCompletesInstall() async {
        let recorder = Recorder()
        let coordinator = makeCoordinator(
            kinds: [.notInstalled, .currentHealthy, .currentHealthy],
            recorder: recorder)
        await coordinator.silentCheck()
        XCTAssertTrue(Self.isNeedsInstall(coordinator.phase))
        await coordinator.installAndAuthorize()
        XCTAssertEqual(recorder.performed, [.install])
        XCTAssertTrue(Self.isReady(coordinator.phase))
        XCTAssertTrue(coordinator.isReady)
        coordinator.finish()
        XCTAssertTrue(coordinator.isReady)
    }

    // 2) 需要系统设置批准：打开设置 → 切回 App 自动续跑完成
    func testNeedsApprovalThenActivationAutoContinues() async {
        let recorder = Recorder()
        let failure = HelperAuthorizationFailure(
            kind: .requiresApproval,
            headline: "需要批准后台项",
            guidance: "",
            settingsURL: URL(string: "x-apple.systempreferences:com.apple.LoginItems-Settings.extension"),
            detail: "")
        let coordinator = makeCoordinator(
            kinds: [.notInstalled, .currentHealthy, .currentHealthy],
            failure: failure,
            recorder: recorder)
        await coordinator.installAndAuthorize()
        guard case .needsSystemApproval = coordinator.phase else {
            return XCTFail("应为待批准状态: \(coordinator.phase)")
        }
        XCTAssertEqual(recorder.openedSettings.count, 1)
        XCTAssertEqual(recorder.observers, 1)
        // 用户切回 App（已批准）
        recorder.activationHandler?()
        for _ in 0..<200 where !Self.isReady(coordinator.phase) {
            await Task.yield()
        }
        XCTAssertTrue(Self.isReady(coordinator.phase))
        XCTAssertTrue(coordinator.isReady)
    }

    // 3) 再次打开：全部可用 ⇒ 静默直进，不显示安装引导
    func testRelaunchSilentPassThrough() async {
        let recorder = Recorder()
        let coordinator = makeCoordinator(
            kinds: [.currentHealthy, .currentHealthy],
            recorder: recorder)
        await coordinator.silentCheck()
        XCTAssertTrue(Self.isReady(coordinator.phase))
        XCTAssertTrue(coordinator.isReady)
        XCTAssertTrue(recorder.performed.isEmpty, "静默检查不得触发安装")
        XCTAssertTrue(recorder.openedSettings.isEmpty)
    }

    // 4) 覆盖升级：只修变更组件（旧版→upgrade，不整包重装）
    func testUpgradeOnlyRepairsChangedComponents() async {
        let recorder = Recorder()
        let coordinator = makeCoordinator(
            kinds: [.knownLegacy, .currentHealthy, .currentHealthy],
            recorder: recorder)
        await coordinator.installAndAuthorize()
        XCTAssertEqual(recorder.performed, [.upgrade])
        XCTAssertTrue(Self.isReady(coordinator.phase))
        // 纯决策层：健康状态不需要任何管理动作
        XCTAssertNil(FirstRunSetupAction.decide(kind: .currentHealthy).managementAction)
        XCTAssertEqual(FirstRunSetupAction.decide(kind: .mixedKnown), .repair)
        XCTAssertEqual(FirstRunSetupAction.decide(kind: .backendNeedsUpdate), .upgrade)
    }

    // 5) 就绪但深诊组件/握手失败 ⇒ 明确失败，不假装成功
    func testVerificationFailureIsNotSuccess() async {
        let recorder = Recorder()
        let coordinator = makeCoordinator(
            kinds: [.currentHealthy, .currentHealthy],
            handshake: false,
            recorder: recorder)
        await coordinator.installAndAuthorize()
        guard case .failed = coordinator.phase else {
            return XCTFail("应为失败状态: \(coordinator.phase)")
        }
        XCTAssertFalse(coordinator.isReady)
    }

    // 6) 安装完成但服务未就绪 ⇒ 不谎报"安装完成"
    func testInstalledButNotHealthyIsFailureNotApproval() async {
        let recorder = Recorder()
        let coordinator = makeCoordinator(
            kinds: [.notInstalled, .currentUnhealthy],
            recorder: recorder)
        await coordinator.installAndAuthorize()
        guard case .failed = coordinator.phase else {
            return XCTFail("安装后服务不健康必须为 failed: \(coordinator.phase)")
        }
        XCTAssertFalse(coordinator.isReady)
    }

    // 7) 抹盘 Restore 二次确认不受安装授权影响（安全边界回归）
    func testRestoreConfirmationIsIndependentFromOnboarding() {
        // 安装授权只作用于 Helper/深诊组件；深度 Restore 仍要求第二道确认。
        let model = DeepRestoreSessionModel(environment: FailingEnvironment())
        XCTAssertFalse(model.canStart)
        XCTAssertFalse(model.stopIsExitOnly)
        // 未选固件/未勾选抹盘确认时，绝不进入可开始状态。
        XCTAssertNil(model.firmwareURL)
        XCTAssertFalse(model.eraseConfirmed)
    }

    private static func isNeedsInstall(_ phase: FirstRunSetupCoordinator.Phase) -> Bool {
        if case .needsInstall = phase { return true }
        return false
    }

    private static func isReady(_ phase: FirstRunSetupCoordinator.Phase) -> Bool {
        if case .ready = phase { return true }
        return false
    }

    private final class FailingEnvironment: DeepRestoreSessionEnvironment {
        var helperURL = URL(fileURLWithPath: "/nonexistent")
        var sessionRoot = URL(fileURLWithPath: "/tmp/r7-none")
        var runner: DeepRestoreHelperExecuting = NoopRunner()
        var lease = RestoreProcessLease(
            lockURL: URL(fileURLWithPath: "/tmp/r7-none.lease"),
            requiresProtectedParent: false, launchGrace: 0, checkOrphanCfgutil: false)
        func currentDevices() -> [DeepRestoreDeviceIdentity] { [] }
        func externalRestoreBusy() -> Bool { false }
        func isUsableIPSW(_ url: URL) -> Bool { false }
        func isHelperProcessAlive(_ pid: Int32) -> Bool { false }
        func wholeFileSHA256(for url: URL) -> String? { nil }
    }

    private final class NoopRunner: DeepRestoreHelperExecuting {
        func run(
            request: DeepRestoreHelperRequest,
            onEvent: @escaping (DeepRestoreHelperEvent) -> Void,
            onChildLaunched: @escaping (Int32) -> Void
        ) async -> DeepRestoreHelperOutcome {
            DeepRestoreHelperOutcome(
                exit: .unknown, terminalDeviceResult: nil, interrupted: false,
                logFilePath: "", logBytes: 0, callbackCount: 0,
                duplicateTerminalCount: 0, malformedLineCount: 0,
                events: [], stderrTail: "")
        }
        func probe(request: DeepRestoreProbeRequest) async -> (exit: Int32, output: String) {
            (1, "{}")
        }
        func terminateChild() {}
        func isChildRunning() -> Bool { false }
        func resetCancelLatch() {}
    }
}

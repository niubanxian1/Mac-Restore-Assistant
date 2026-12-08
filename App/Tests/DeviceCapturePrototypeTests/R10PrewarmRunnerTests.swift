import XCTest
import Foundation
@testable import DeviceCapturePrototype

/// R10 预热 Restore runner 的离线契约测试。
///
/// 这些用例不接触真机、不枚举 USB、不 dlopen MobileDevice.framework：
/// - runner / 资格 / 参数解析用例使用 fake helper 脚本（真实 `Process` 通道）；
/// - 真实 helper 的纯拒绝路径只在 `MRA_R10_HELPER_PATH` 提供时驱动，
///   未提供时明确 skip 并记录原因；
/// - 没有任何用例发起真实 Restore。
final class R10PrewarmRunnerTests: XCTestCase {
    private var root: URL!
    private let salt = "00112233445566778899aabbccddeeff"
    private let fingerprint = "bd6389a0be8370c77c2ff33e38f0aaa2965c9e3d5a8c408d9638b85c81293d35"

    override func setUpWithError() throws {
        root = FileManager.default.temporaryDirectory
            .appendingPathComponent("r10-prewarm-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
    }

    override func tearDownWithError() throws {
        if let root {
            try? FileManager.default.removeItem(at: root)
        }
    }

    // MARK: - 资格 / 参数

    func testEligibilityAllowsAppleSiliconEraseRestoreForStandardAndDeep() {
        // Apple Silicon 抹盘 Restore：标准与深度诊断两条路径都允许。
        XCTAssertTrue(PrewarmRestoreEligibility.allows(
            cpid: 0x8112, operation: .restore, isDeep: true))
        XCTAssertTrue(PrewarmRestoreEligibility.allows(
            cpid: 0x8112, operation: .restore, isDeep: false))
        XCTAssertTrue(PrewarmRestoreEligibility.allows(
            cpid: 0x6001, operation: .restore, isDeep: true))
        XCTAssertTrue(PrewarmRestoreEligibility.allows(
            cpid: 0x6001, operation: .restore, isDeep: false))

        // Revive：任何 CPID、任何工作区模式都不允许。
        XCTAssertTrue(PrewarmRestoreEligibility.allows(
            cpid: 0x8112, operation: .revive, isDeep: true))
        XCTAssertTrue(PrewarmRestoreEligibility.allows(
            cpid: 0x8112, operation: .revive, isDeep: false))
        XCTAssertFalse(PrewarmRestoreEligibility.allows(
            cpid: 0x8012, operation: .revive, isDeep: true))
        XCTAssertFalse(PrewarmRestoreEligibility.allows(
            cpid: 0x8012, operation: .revive, isDeep: false))

        // T2（0x8012）不是 Apple Silicon：标准/深度都拒绝。
        XCTAssertFalse(PrewarmRestoreEligibility.allows(
            cpid: 0x8012, operation: .restore, isDeep: true))
        XCTAssertFalse(PrewarmRestoreEligibility.allows(
            cpid: 0x8012, operation: .restore, isDeep: false))

        // 未识别 CPID fail-closed。
        XCTAssertFalse(PrewarmRestoreEligibility.allows(
            cpid: 0, operation: .restore, isDeep: true))
        XCTAssertFalse(PrewarmRestoreEligibility.allows(
            cpid: 0, operation: .restore, isDeep: false))
    }

    func testRequestArgumentsUsePrewarmMarkerWithoutIPSWFileIdentity() throws {
        let bundle = try makeBundle()
        let output = try makeOutputDirectory()
        let request = makeRequest(
            helper: URL(fileURLWithPath: "/bin/echo"),
            bundle: bundle,
            output: output,
            terminalTimeout: 60,
            drainTimeout: 2)

        let arguments = request.arguments
        XCTAssertEqual(arguments.first, "run")
        let modeIndex = try XCTUnwrap(arguments.firstIndex(of: "--mode"))
        XCTAssertEqual(arguments[modeIndex + 1], "erase-restore")
        let markerIndex = try XCTUnwrap(arguments.firstIndex(of: "--prewarm-bundle"))
        XCTAssertEqual(arguments[markerIndex + 1], bundle.path + "/")
        XCTAssertTrue(arguments.contains("--confirm-erase-restore"))

        // 目录不是 IPSW 文件：不得出现 --ipsw，也不得传任何文件身份参数。
        XCTAssertFalse(arguments.contains("--ipsw"))
        XCTAssertFalse(arguments.contains { $0.hasPrefix("--expected-ipsw") })
        // helper 契约与工作区模式无关：标准抹盘 Restore 复用同一参数表，不存在
        // 任何 deep-only 标记。
        XCTAssertFalse(arguments.contains { $0.lowercased().contains("deep") })

        // 隐私：argv 只有指纹，没有原始 ECID。
        XCTAssertTrue(arguments.contains("--expected-fingerprint"))
        XCTAssertTrue(arguments.contains(fingerprint))
        XCTAssertFalse(arguments.contains { $0.uppercased().contains("ECID") })
    }

    func testCancelBeforeLaunchIsLatchedAndPreventsHelperRun() async throws {
        let bundle = try makeBundle()
        let output = try makeOutputDirectory()
        let helper = try makeFakeHelper(lines: [])
        let runner = PrewarmRestoreRunner()
        runner.terminateChild()
        let outcome = await runner.run(
            request: makeRequest(helper: helper, bundle: bundle, output: output))
        XCTAssertEqual(outcome.status, .refused)
        XCTAssertTrue(outcome.diagnostics.contains {
            $0.contains("CANCEL_REQUESTED_BEFORE_LAUNCH")
        })
    }

    // MARK: - 终态语义

    func testTerminalSuccessfulIsTheOnlySuccessPath() async throws {
        let bundle = try makeBundle()
        let output = try makeOutputDirectory()
        let helper = try makeFakeHelper(lines: [
            #"{"event":"prewarm_mode","mode":"erase-restore","restoreStartedIsNotSuccess":true}"#,
            #"{"event":"prewarm_bundle","isDirectory":true,"isSymlink":false,"readable":true}"#,
            #"{"event":"restore_started","asyncResult":1}"#,
            #"{"event":"callback","seq":8,"status":"Restoring","operation":"Restore","logType":0,"bytes":0}"#,
            #"{"event":"terminal","seq":9,"status":"Successful","terminal":true}"#,
            #"{"event":"prewarm_bundle_result","unchanged":true,"readOnlyConsumed":true}"#,
            #"{"event":"final","deviceResult":"success","reason":"TERMINAL_OBSERVED","bundleUnchanged":true}"#,
        ])
        let outcome = await PrewarmRestoreRunner().run(
            request: makeRequest(helper: helper, bundle: bundle, output: output))

        XCTAssertTrue(outcome.succeeded)
        XCTAssertEqual(outcome.status, .succeeded)
        XCTAssertEqual(outcome.terminalStatus, "Successful")
        XCTAssertFalse(outcome.fallbackSuggested)
        XCTAssertEqual(outcome.bundleUnchanged, true)
        XCTAssertTrue(outcome.asyncRestoreStarted)
    }

    func testNonTerminalSuccessfulEventCannotBecomeSuccess() async throws {
        let bundle = try makeBundle()
        let output = try makeOutputDirectory()
        let helper = try makeFakeHelper(lines: [
            #"{"event":"terminal","seq":1,"status":"Successful","terminal":false}"#,
            #"{"event":"final","deviceResult":"success","reason":"TERMINAL_OBSERVED"}"#,
        ])
        let outcome = await PrewarmRestoreRunner().run(
            request: makeRequest(helper: helper, bundle: bundle, output: output))
        XCTAssertFalse(outcome.succeeded)
        XCTAssertNotEqual(outcome.status, .succeeded)
    }

    func testTerminateEscalatesToSIGKILL() async throws {
        let bundle = try makeBundle()
        let output = try makeOutputDirectory()
        let helper = root.appendingPathComponent("term-ignoring-helper.sh")
        try Data("#!/bin/sh\ntrap '' TERM\nwhile true; do sleep 1; done\n".utf8)
            .write(to: helper)
        try FileManager.default.setAttributes(
            [.posixPermissions: 0o755], ofItemAtPath: helper.path)
        let runner = PrewarmRestoreRunner()
        let started = Date()
        let task = Task {
            await runner.run(request: makeRequest(
                helper: helper, bundle: bundle, output: output,
                terminalTimeout: 30))
        }
        try await Task.sleep(nanoseconds: 300_000_000)
        runner.terminateChild()
        _ = await task.value
        XCTAssertLessThan(Date().timeIntervalSince(started), 3,
                          "SIGTERM-ignoring helper must be SIGKILLed")
    }

    func testFallbackOnlyBeforeRestoreStarted() {
        let preDevice = PrewarmRestoreOutcome(
            status: .refused, fallbackSuggested: true, terminalStatus: nil,
            exitCode: 2, interrupted: false, malformedLineCount: 0,
            asyncRestoreStarted: false, bundleUnchanged: nil,
            diagnostics: ["HELPER_REFUSED:PREWARM_BUNDLE_NOT_FOUND"])
        XCTAssertTrue(preDevice.preDeviceFallbackAllowed)
        let afterStart = PrewarmRestoreOutcome(
            status: .protocolError, fallbackSuggested: true, terminalStatus: nil,
            exitCode: 0, interrupted: false, malformedLineCount: 0,
            asyncRestoreStarted: true, bundleUnchanged: nil,
            diagnostics: [])
        XCTAssertFalse(afterStart.preDeviceFallbackAllowed)
        XCTAssertFalse(PrewarmFallbackPolicy.shouldRetryOfficial(
            preDeviceFallbackAllowed: afterStart.preDeviceFallbackAllowed,
            isCurrent: true, launchPermitted: true))
    }

    func testOversizedJSONLLineIsBoundedAndDoesNotKillTerminal() async throws {
        let bundle = try makeBundle()
        let output = try makeOutputDirectory()
        let helper = root.appendingPathComponent(
            "oversized-line-helper-\(UUID().uuidString).sh")
        let script = """
        #!/bin/sh
        head -c 1100000 /dev/zero | tr '\\0' x
        printf '\\n'
        sleep 0.2
        printf '%s\\n' '{"event":"terminal","seq":2,"status":"Successful","terminal":true}'
        printf '%s\\n' '{"event":"final","deviceResult":"success","reason":"TERMINAL_OBSERVED"}'
        exit 0
        """
        try Data(script.utf8).write(to: helper)
        try FileManager.default.setAttributes(
            [.posixPermissions: 0o755], ofItemAtPath: helper.path)
        let outcome = await PrewarmRestoreRunner().run(
            request: makeRequest(
                helper: helper, bundle: bundle, output: output,
                terminalTimeout: 15))
        XCTAssertGreaterThan(outcome.malformedLineCount, 0)
        XCTAssertEqual(outcome.terminalStatus, "Successful")
    }

    func testAsyncRestoreStartedWithoutTerminalIsNotSuccess() async throws {
        let bundle = try makeBundle()
        let output = try makeOutputDirectory()
        let helper = try makeFakeHelper(lines: [
            #"{"event":"restore_started","asyncResult":1}"#,
        ])
        let outcome = await PrewarmRestoreRunner().run(
            request: makeRequest(helper: helper, bundle: bundle, output: output))

        XCTAssertFalse(outcome.succeeded)
        XCTAssertNotEqual(outcome.status, .succeeded)
        XCTAssertTrue(outcome.asyncRestoreStarted)
        // 退出 0 却没有终态：helper 契约被违反，绝不当成成功。
        XCTAssertEqual(outcome.status, .protocolError)
        XCTAssertFalse(outcome.preDeviceFallbackAllowed,
                       "restore_started 之后绝不能建议回退第二次擦除")
    }

    func testStructuredStoppedBySignalExit143IsUserCancel() async throws {
        let bundle = try makeBundle()
        let output = try makeOutputDirectory()
        let helper = try makeFakeHelper(lines: [
            #"{"event":"restore_started","asyncResult":1}"#,
            #"{"event":"final","interrupted":true,"reason":"STOPPED_BY_SIGNAL","terminal":false}"#,
        ], exitCode: 143)
        let outcome = await PrewarmRestoreRunner().run(
            request: makeRequest(helper: helper, bundle: bundle, output: output))
        XCTAssertTrue(outcome.interrupted)
        XCTAssertEqual(outcome.finalReason, "STOPPED_BY_SIGNAL")
        XCTAssertEqual(PrewarmOutcomeClassification.restoreOutcome(
            status: outcome.status, interrupted: outcome.interrupted,
            exitCode: outcome.exitCode, finalReason: outcome.finalReason,
            finalInterrupted: outcome.finalInterrupted,
            finalTerminal: outcome.finalTerminal),
            .canceled)
    }

    func testUncaughtSIGTERMWithSignalFinalIsUserCancel() async throws {
        let bundle = try makeBundle()
        let output = try makeOutputDirectory()
        let helper = try makeFakeHelper(lines: [
            #"{"event":"restore_started","asyncResult":1}"#,
            #"{"event":"final","interrupted":true,"reason":"STOPPED_BY_SIGNAL","terminal":false}"#,
        ], terminateWithSignal: Int(SIGTERM))
        let outcome = await PrewarmRestoreRunner().run(
            request: makeRequest(helper: helper, bundle: bundle, output: output))
        XCTAssertTrue(outcome.interrupted)
        XCTAssertEqual(outcome.exitCode, SIGTERM)
        XCTAssertEqual(PrewarmOutcomeClassification.restoreOutcome(
            status: outcome.status, interrupted: outcome.interrupted,
            exitCode: outcome.exitCode, finalReason: outcome.finalReason,
            finalInterrupted: outcome.finalInterrupted,
            finalTerminal: outcome.finalTerminal),
            .canceled, "\(outcome)")
    }

    func testUncaughtSIGINTWithSignalFinalIsCanceledNotRefused() async throws {
        let bundle = try makeBundle()
        let output = try makeOutputDirectory()
        let helper = try makeFakeHelper(lines: [
            #"{"event":"restore_started","asyncResult":1}"#,
            #"{"event":"final","interrupted":true,"reason":"STOPPED_BY_SIGNAL","terminal":false}"#,
        ], terminateWithSignal: Int(SIGINT))
        let outcome = await PrewarmRestoreRunner().run(
            request: makeRequest(helper: helper, bundle: bundle, output: output))
        XCTAssertEqual(outcome.status, .noTerminal)
        XCTAssertEqual(PrewarmOutcomeClassification.restoreOutcome(
            status: outcome.status, interrupted: outcome.interrupted,
            exitCode: outcome.exitCode, finalReason: outcome.finalReason,
            finalInterrupted: outcome.finalInterrupted,
            finalTerminal: outcome.finalTerminal), .canceled)
    }

    func testBareSIGINTWithoutFinalStaysUnknownNotRefused() async throws {
        let bundle = try makeBundle()
        let output = try makeOutputDirectory()
        let helper = try makeFakeHelper(lines: [], terminateWithSignal: Int(SIGINT))
        let outcome = await PrewarmRestoreRunner().run(
            request: makeRequest(helper: helper, bundle: bundle, output: output))
        XCTAssertEqual(outcome.status, .noTerminal)
        XCTAssertEqual(PrewarmOutcomeClassification.restoreOutcome(
            status: outcome.status, interrupted: outcome.interrupted,
            exitCode: outcome.exitCode, finalReason: outcome.finalReason,
            finalInterrupted: outcome.finalInterrupted,
            finalTerminal: outcome.finalTerminal), .unknown)
    }

    func testIllegalSignalFinalDoesNotBecomeCanceled() async throws {
        for line in [
            #"{"event":"final","interrupted":false,"reason":"STOPPED_BY_SIGNAL","terminal":false}"#,
            #"{"event":"final","interrupted":true,"reason":"STOPPED_BY_SIGNAL","terminal":true}"#,
        ] {
            let bundle = try makeBundle()
            let output = try makeOutputDirectory()
            let helper = try makeFakeHelper(
                lines: [line], terminateWithSignal: Int(SIGTERM))
            let outcome = await PrewarmRestoreRunner().run(
                request: makeRequest(helper: helper, bundle: bundle, output: output))
            XCTAssertNotEqual(PrewarmOutcomeClassification.restoreOutcome(
                status: outcome.status, interrupted: outcome.interrupted,
                exitCode: outcome.exitCode, finalReason: outcome.finalReason,
                finalInterrupted: outcome.finalInterrupted,
                finalTerminal: outcome.finalTerminal), .canceled, line)
        }
    }

    func testBareExit143WithoutSignalFinalStaysUnknown() async throws {
        let bundle = try makeBundle()
        let output = try makeOutputDirectory()
        let helper = try makeFakeHelper(lines: [
            #"{"event":"restore_started","asyncResult":1}"#,
        ], exitCode: 143)
        let outcome = await PrewarmRestoreRunner().run(
            request: makeRequest(helper: helper, bundle: bundle, output: output))
        XCTAssertEqual(PrewarmOutcomeClassification.restoreOutcome(
            status: outcome.status, interrupted: outcome.interrupted,
            exitCode: outcome.exitCode, finalReason: outcome.finalReason),
            .unknown)
    }

    func testTerminalFailedIsNotSuccessAndDoesNotSuggestFallback() async throws {
        let bundle = try makeBundle()
        let output = try makeOutputDirectory()
        let helper = try makeFakeHelper(lines: [
            #"{"event":"restore_started","asyncResult":1}"#,
            #"{"event":"terminal","seq":12,"status":"Failed","terminal":true}"#,
            #"{"event":"final","deviceResult":"failure","reason":"TERMINAL_OBSERVED"}"#,
        ], exitCode: 3)
        let outcome = await PrewarmRestoreRunner().run(
            request: makeRequest(helper: helper, bundle: bundle, output: output))

        XCTAssertFalse(outcome.succeeded)
        XCTAssertEqual(outcome.status, .deviceFailed)
        XCTAssertEqual(outcome.terminalStatus, "Failed")
        // 设备已经尝试过擦除 Restore：不能建议盲目回退再发起第二次。
        XCTAssertFalse(outcome.fallbackSuggested)
        XCTAssertFalse(outcome.preDeviceFallbackAllowed)
    }

    func testRefusedHelperSuggestsFallback() async throws {
        let bundle = try makeBundle()
        let output = try makeOutputDirectory()
        let helper = try makeFakeHelper(lines: [
            #"{"event":"refused","reason":"FRAMEWORK_VERSION_UNVERIFIED"}"#,
        ], exitCode: 2)
        let outcome = await PrewarmRestoreRunner().run(
            request: makeRequest(helper: helper, bundle: bundle, output: output))

        XCTAssertFalse(outcome.succeeded)
        XCTAssertEqual(outcome.status, .refused)
        XCTAssertTrue(outcome.fallbackSuggested)
        XCTAssertTrue(outcome.preDeviceFallbackAllowed)
        XCTAssertTrue(outcome.diagnostics.contains {
            $0.contains("FRAMEWORK_VERSION_UNVERIFIED")
        })
    }

    func testInvalidBundleIntegritySignalSuggestsFallback() async throws {
        let bundle = try makeBundle()
        let output = try makeOutputDirectory()
        let helper = try makeFakeHelper(lines: [
            #"{"event":"prewarm_bundle","isDirectory":false,"isSymlink":false}"#,
            #"{"event":"refused","reason":"PREWARM_BUNDLE_INVALID"}"#,
        ], exitCode: 2)
        let outcome = await PrewarmRestoreRunner().run(
            request: makeRequest(helper: helper, bundle: bundle, output: output))

        XCTAssertFalse(outcome.succeeded)
        XCTAssertEqual(outcome.status, .bundleInvalid)
        XCTAssertTrue(outcome.fallbackSuggested)
    }

    func testReadOnlyConsumptionViolationSuggestsFallback() async throws {
        let bundle = try makeBundle()
        let output = try makeOutputDirectory()
        let helper = try makeFakeHelper(lines: [
            #"{"event":"prewarm_bundle","isDirectory":true,"isSymlink":false}"#,
            #"{"event":"prewarm_bundle_result","unchanged":false,"readOnlyConsumed":false}"#,
            #"{"event":"refused","reason":"PREWARM_BUNDLE_NOT_READ_ONLY"}"#,
        ], exitCode: 2)
        let outcome = await PrewarmRestoreRunner().run(
            request: makeRequest(helper: helper, bundle: bundle, output: output))

        XCTAssertFalse(outcome.succeeded)
        XCTAssertEqual(outcome.status, .bundleInvalid)
        XCTAssertTrue(outcome.fallbackSuggested)
        XCTAssertEqual(outcome.bundleUnchanged, false)
    }

    // MARK: - 只读 bundle

    func testRunnerDoesNotModifyPrewarmBundle() async throws {
        let bundle = try makeBundle(files: [
            "BuildManifest.plist": #"{"BuildIdentities":[]}"#,
            "Restore.plist": "<plist/>",
            "Firmware/AllFlash.cfg": "cfg",
        ])
        let before = try bundleFileSnapshot(bundle)
        let output = try makeOutputDirectory()
        let argumentsFile = root.appendingPathComponent("recorded-arguments.txt")
        let helper = try makeFakeHelper(lines: [
            #"{"event":"prewarm_bundle","isDirectory":true,"isSymlink":false}"#,
            #"{"event":"restore_started","asyncResult":1}"#,
            #"{"event":"terminal","seq":2,"status":"Successful","terminal":true}"#,
            #"{"event":"prewarm_bundle_result","unchanged":true,"readOnlyConsumed":true}"#,
            #"{"event":"final","deviceResult":"success","reason":"TERMINAL_OBSERVED","bundleUnchanged":true}"#,
        ], recordArgumentsAt: argumentsFile)

        let request = makeRequest(helper: helper, bundle: bundle, output: output)
        let outcome = await PrewarmRestoreRunner().run(request: request)
        XCTAssertTrue(outcome.succeeded)

        // runner 不写 bundle：文件集合、路径与内容必须逐一相等。
        XCTAssertEqual(try bundleFileSnapshot(bundle), before)
        // fake helper 确实拿到了预解压目录标记（证明消费的是目录而不是 IPSW）。
        let recorded = try String(contentsOf: argumentsFile, encoding: .utf8)
        let recordedArguments = recorded.split(separator: "\n").map(String.init)
        XCTAssertEqual(recordedArguments.first, "run")
        let markerIndex = try XCTUnwrap(recordedArguments.firstIndex(of: "--prewarm-bundle"))
        XCTAssertEqual(recordedArguments[markerIndex + 1], bundle.path + "/")
        XCTAssertFalse(recordedArguments.contains("--ipsw"))
    }

    func testSymlinkBundleIsRejectedBeforeProcessLaunch() async throws {
        let target = try makeBundle()
        let link = root.appendingPathComponent("bundle-link", isDirectory: true)
        try FileManager.default.createSymbolicLink(at: link, withDestinationURL: target)
        let output = try makeOutputDirectory()
        let argumentsFile = root.appendingPathComponent("should-not-exist.txt")
        let helper = try makeFakeHelper(lines: [], recordArgumentsAt: argumentsFile)

        let outcome = await PrewarmRestoreRunner().run(
            request: makeRequest(helper: helper, bundle: link, output: output))

        XCTAssertFalse(outcome.succeeded)
        XCTAssertEqual(outcome.status, .bundleInvalid)
        XCTAssertTrue(outcome.fallbackSuggested)
        XCTAssertFalse(FileManager.default.fileExists(atPath: argumentsFile.path))
    }

    func testMissingEraseConfirmationIsRefusedBeforeProcessLaunch() async throws {
        let bundle = try makeBundle()
        let output = try makeOutputDirectory()
        let argumentsFile = root.appendingPathComponent("should-not-exist.txt")
        let helper = try makeFakeHelper(lines: [], recordArgumentsAt: argumentsFile)

        let outcome = await PrewarmRestoreRunner().run(
            request: makeRequest(
                helper: helper, bundle: bundle, output: output, confirmErase: false))

        XCTAssertFalse(outcome.succeeded)
        XCTAssertEqual(outcome.status, .refused)
        XCTAssertTrue(outcome.fallbackSuggested)
        XCTAssertFalse(FileManager.default.fileExists(atPath: argumentsFile.path))
    }

    func testT2CPIDIsRefusedBeforeProcessLaunch() async throws {
        let bundle = try makeBundle()
        let output = try makeOutputDirectory()
        let argumentsFile = root.appendingPathComponent("should-not-exist.txt")
        let helper = try makeFakeHelper(lines: [], recordArgumentsAt: argumentsFile)

        let outcome = await PrewarmRestoreRunner().run(
            request: makeRequest(
                helper: helper, bundle: bundle, output: output, cpid: 0x8012))

        XCTAssertFalse(outcome.succeeded)
        XCTAssertEqual(outcome.status, .refused)
        XCTAssertTrue(outcome.fallbackSuggested)
        XCTAssertFalse(FileManager.default.fileExists(atPath: argumentsFile.path))
    }

    func testMissingHelperSuggestsFallback() async throws {
        let bundle = try makeBundle()
        let output = try makeOutputDirectory()
        let missing = root.appendingPathComponent("no-such-helper")
        let outcome = await PrewarmRestoreRunner().run(
            request: makeRequest(helper: missing, bundle: bundle, output: output))

        XCTAssertFalse(outcome.succeeded)
        XCTAssertEqual(outcome.status, .helperUnavailable)
        XCTAssertTrue(outcome.fallbackSuggested)
    }

    // MARK: - 终态后的有界退出

    func testRunnerDoesNotWaitLongAfterTerminal() async throws {
        let bundle = try makeBundle()
        let output = try makeOutputDirectory()
        // 终态后 helper 故意挂住 60 s：runner 必须只等 drainTimeout + 1 s。
        let helper = try makeFakeHelper(lines: [
            #"{"event":"restore_started","asyncResult":1}"#,
            #"{"event":"terminal","seq":3,"status":"Successful","terminal":true}"#,
        ], trailingSleep: 60)

        let started = Date()
        let outcome = await PrewarmRestoreRunner().run(
            request: makeRequest(
                helper: helper, bundle: bundle, output: output,
                terminalTimeout: 60, drainTimeout: 0.2))
        let elapsed = Date().timeIntervalSince(started)

        XCTAssertLessThan(elapsed, 6.0)
        XCTAssertTrue(outcome.succeeded)
        XCTAssertTrue(outcome.diagnostics.contains {
            $0.contains("TERMINATED_AFTER_TERMINAL")
        })
    }

    func testTimeoutWithoutTerminalLeavesDeviceUnknownAndDoesNotSuggestFallback() async throws {
        let bundle = try makeBundle()
        let output = try makeOutputDirectory()
        let helper = try makeFakeHelper(lines: [
            #"{"event":"restore_started","asyncResult":1}"#,
        ], trailingSleep: 60)

        let started = Date()
        let outcome = await PrewarmRestoreRunner().run(
            request: makeRequest(
                helper: helper, bundle: bundle, output: output,
                terminalTimeout: 0.3, drainTimeout: 0.2))
        let elapsed = Date().timeIntervalSince(started)

        XCTAssertLessThan(elapsed, 6.0)
        XCTAssertFalse(outcome.succeeded)
        XCTAssertEqual(outcome.status, .timedOut)
        XCTAssertFalse(outcome.fallbackSuggested)
        XCTAssertFalse(outcome.preDeviceFallbackAllowed)
    }

    // MARK: - 真实 helper 的纯拒绝契约（无真机、无 Restore）

    func testBuiltHelperRejectsPrewarmWithoutEraseConfirmation() throws {
        let helper = try requireBuiltHelper()
        let bundle = try makeBundle()
        let output = try makeOutputDirectory()
        let result = try runHelper(helper, arguments: helperArguments(
            bundle: bundle, output: output, extra: []))

        XCTAssertEqual(result.code, 2, result.stdout)
        XCTAssertEqual(refusedReason(result.stdout), "MISSING_ERASE_CONFIRMATION")
    }

    func testBuiltHelperRejectsT2PrewarmBeforeFramework() throws {
        let helper = try requireBuiltHelper()
        let bundle = try makeBundle()
        let output = try makeOutputDirectory()
        let result = try runHelper(helper, arguments: helperArguments(
            bundle: bundle, output: output, cpid: "0x8012",
            extra: ["--confirm-erase-restore"]))

        XCTAssertEqual(result.code, 2, result.stdout)
        XCTAssertEqual(refusedReason(result.stdout), "PREWARM_T2_NOT_SUPPORTED")
        XCTAssertTrue(jsonObjects(result.stdout).contains { object in
            object["event"] as? String == "prewarm_ineligible"
        })
    }

    func testBuiltHelperRejectsSymlinkPrewarmBundle() throws {
        let helper = try requireBuiltHelper()
        let target = try makeBundle()
        let link = root.appendingPathComponent("built-helper-bundle-link", isDirectory: true)
        try FileManager.default.createSymbolicLink(at: link, withDestinationURL: target)
        let output = try makeOutputDirectory()
        let result = try runHelper(helper, arguments: helperArguments(
            bundle: link, output: output, extra: ["--confirm-erase-restore"]))

        XCTAssertEqual(result.code, 2, result.stdout)
        XCTAssertEqual(refusedReason(result.stdout), "PREWARM_BUNDLE_SYMLINK")
    }

    func testBuiltHelperRejectsLogPathInsidePrewarmBundle() throws {
        let helper = try requireBuiltHelper()
        let bundle = try makeBundle()
        let output = try makeOutputDirectory()
        let logInsideBundle = bundle.appendingPathComponent("helper-should-not-write.log")
        var arguments = helperArguments(bundle: bundle, output: output,
                                        extra: ["--confirm-erase-restore"])
        let logIndex = try XCTUnwrap(arguments.firstIndex(of: "--log-path"))
        arguments[logIndex + 1] = logInsideBundle.path
        let result = try runHelper(helper, arguments: arguments)

        XCTAssertEqual(result.code, 2, result.stdout)
        XCTAssertEqual(refusedReason(result.stdout), "PREWARM_BUNDLE_NOT_READ_ONLY")
        XCTAssertFalse(FileManager.default.fileExists(atPath: logInsideBundle.path))
    }

    /// 预解压模式必须跳过 IPSW 文件大小/整包 SHA 校验；用不可加载的
    /// `--framework-path` 停在框架阶段，绝不枚举 USB、绝不发起 Restore。
    /// 该参数形态同时就是标准抹盘 Restore 的调用形态：helper 契约不依赖
    /// 深度诊断模式，标准与深度两条路径复用同一 `run --mode erase-restore`。
    func testBuiltHelperSkipsIPSWIdentityAndStopsAtFrameworkGateForPrewarmBundle() throws {
        let helper = try requireBuiltHelper()
        let bundle = try makeBundle(files: [
            "BuildManifest.plist": #"{"BuildIdentities":[]}"#,
            "Restore.plist": "<plist/>",
        ])
        let before = try bundleFileSnapshot(bundle)
        let output = try makeOutputDirectory()
        let missingFramework = root.appendingPathComponent("no-such-framework").path
        let result = try runHelper(helper, arguments: helperArguments(
            bundle: bundle, output: output,
            extra: [
                "--confirm-erase-restore",
                "--framework-path", missingFramework,
                "--expected-ipsw-size", "123456789",
                "--expected-ipsw-sha256",
                "0000000000000000000000000000000000000000000000000000000000000000",
            ]))

        XCTAssertEqual(result.code, 5, result.stdout)
        let events = jsonObjects(result.stdout)
        XCTAssertEqual(refusedReason(result.stdout), "FRAMEWORK_NOT_LOADABLE")
        XCTAssertFalse(events.contains { object in
            (object["event"] as? String) == "refused"
                && (object["reason"] as? String)?.hasPrefix("IPSW_") == true
        })
        XCTAssertTrue(events.contains { object in
            object["event"] as? String == "prewarm_ipsw_identity_ignored"
        })
        let bundleEvent = try XCTUnwrap(events.first { object in
            object["event"] as? String == "prewarm_bundle"
        })
        XCTAssertEqual(bundleEvent["isDirectory"] as? Bool, true)
        XCTAssertEqual(bundleEvent["isSymlink"] as? Bool, false)
        XCTAssertEqual(bundleEvent["ipswSizeValidation"] as? String, "skipped")
        XCTAssertEqual(bundleEvent["ipswDigestValidation"] as? String, "skipped")
        // 真实 helper 只读消费：拒绝路径上 bundle 内容不变。
        XCTAssertEqual(try bundleFileSnapshot(bundle), before)
    }

    /// 缺省标记时旧 IPSW 文件路径必须完全保持原语义（不出现预解压分支）。
    func testBuiltHelperLegacyIPSWBehaviorIsUnchanged() throws {
        let helper = try requireBuiltHelper()
        let output = try makeOutputDirectory()
        let missingIPSW = root.appendingPathComponent("missing.ipsw").path
        let missingArgs = [
            "run", "--mode", "erase-restore",
            "--ipsw", missingIPSW,
            "--log-path", output.appendingPathComponent("helper.log").path,
            "--output-dir", output.path,
            "--session-salt", salt,
            "--expected-fingerprint", fingerprint,
            "--expected-cpid", "0x8112",
            "--expected-bdid", "0x0028",
            "--confirm-erase-restore",
        ]
        let missing = try runHelper(helper, arguments: missingArgs)
        XCTAssertEqual(missing.code, 2, missing.stdout)
        XCTAssertEqual(refusedReason(missing.stdout), "IPSW_MISSING")

        // 存在但大小与声明不符：旧路径仍必须拒绝（预解压标记不能影响它）。
        let ipsw = root.appendingPathComponent("small.ipsw")
        try Data("not-an-ipsw".utf8).write(to: ipsw)
        var mismatchArgs = missingArgs
        let ipswIndex = try XCTUnwrap(mismatchArgs.firstIndex(of: "--ipsw"))
        mismatchArgs[ipswIndex + 1] = ipsw.path
        mismatchArgs.append(contentsOf: ["--expected-ipsw-size", "999999999"])
        let mismatch = try runHelper(helper, arguments: mismatchArgs)
        XCTAssertEqual(mismatch.code, 2, mismatch.stdout)
        XCTAssertEqual(refusedReason(mismatch.stdout), "IPSW_SIZE_CHANGED")
    }

    func testRealHelperRejectsBuildManifestMismatchBeforeDevice() throws {
        let helper = try requireBuiltHelper()
        let bundle = try makeBundle()
        let output = try makeOutputDirectory()
        var args = helperArguments(
            bundle: bundle, output: output,
            extra: ["--confirm-erase-restore",
                    "--expected-prewarm-build-manifest-sha256",
                    String(repeating: "0", count: 64)])
        let result = try runHelper(helper, arguments: args)
        XCTAssertEqual(result.code, 2, result.stdout)
        XCTAssertEqual(
            refusedReason(result.stdout),
            "PREWARM_BUILD_MANIFEST_MISMATCH")
    }

    // MARK: - Fixtures

    private func makeBundle(
        files: [String: String] = ["BuildManifest.plist": "{}"]
    ) throws -> URL {
        let bundle = root.appendingPathComponent("bundle", isDirectory: true)
        try FileManager.default.createDirectory(
            at: bundle, withIntermediateDirectories: true)
        for (name, contents) in files {
            let url = bundle.appendingPathComponent(name)
            try FileManager.default.createDirectory(
                at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
            try Data(contents.utf8).write(to: url)
        }
        return bundle
    }

    private func makeOutputDirectory() throws -> URL {
        let output = root.appendingPathComponent("output", isDirectory: true)
        try FileManager.default.createDirectory(
            at: output, withIntermediateDirectories: true)
        return output
    }

    private func makeRequest(
        helper: URL,
        bundle: URL,
        output: URL,
        terminalTimeout: TimeInterval = 5,
        drainTimeout: TimeInterval = 2,
        cpid: UInt32 = 0x8112,
        confirmErase: Bool = true
    ) -> PrewarmRestoreRequest {
        PrewarmRestoreRequest(
            helperURL: helper,
            bundleURL: bundle,
            logURL: output.appendingPathComponent("helper.log"),
            outputDirectoryURL: output,
            sessionSaltHex: salt,
            expectedFingerprint: fingerprint,
            cpid: cpid,
            bdid: 0x0028,
            terminalTimeout: terminalTimeout,
            drainTimeout: drainTimeout,
            confirmErase: confirmErase)
    }

    private func makeFakeHelper(
        lines: [String],
        exitCode: Int = 0,
        trailingSleep: TimeInterval? = nil,
        recordArgumentsAt: URL? = nil,
        terminateWithSignal: Int? = nil
    ) throws -> URL {
        var script = "#!/bin/sh\n"
        if let recordArgumentsAt {
            script += "printf '%s\\n' \"$@\" > \(shellQuote(recordArgumentsAt.path))\n"
        }
        if !lines.isEmpty {
            script += "cat <<'MRA_JSONL_EOF'\n"
            script += lines.joined(separator: "\n") + "\n"
            script += "MRA_JSONL_EOF\n"
        }
        if let trailingSleep {
            // exec 让 shell 自身变成 sleep：runner 的 SIGTERM 能直接结束它，
            // 不会留下持有 stdout 管道的孙进程。
            script += "exec /bin/sleep \(String(format: "%.2f", trailingSleep))\n"
        }
        if let terminateWithSignal {
            script += "sleep 0.05\nkill -\(terminateWithSignal) $$\n"
        } else {
            script += "exit \(exitCode)\n"
        }
        let url = root.appendingPathComponent("fake-helper-\(UUID().uuidString).sh")
        try Data(script.utf8).write(to: url)
        try FileManager.default.setAttributes(
            [.posixPermissions: 0o755], ofItemAtPath: url.path)
        return url
    }

    private func bundleFileSnapshot(_ bundle: URL) throws -> [String: Data] {
        var snapshot: [String: Data] = [:]
        let enumerator = FileManager.default.enumerator(
            at: bundle,
            includingPropertiesForKeys: [.isRegularFileKey],
            options: [])
        while let url = enumerator?.nextObject() as? URL {
            var isDirectory: ObjCBool = false
            guard FileManager.default.fileExists(
                atPath: url.path, isDirectory: &isDirectory),
                !isDirectory.boolValue else { continue }
            let relative = url.path.replacingOccurrences(
                of: bundle.path + "/", with: "")
            snapshot[relative] = try Data(contentsOf: url)
        }
        return snapshot
    }

    private func shellQuote(_ value: String) -> String {
        "'" + value.replacingOccurrences(of: "'", with: "'\\''") + "'"
    }

    // MARK: - 真实 helper 启动器

    private func requireBuiltHelper() throws -> String {
        guard let path = ProcessInfo.processInfo
            .environment["MRA_R10_HELPER_PATH"],
            FileManager.default.isExecutableFile(atPath: path) else {
            throw XCTSkip(
                "MRA_R10_HELPER_PATH 未设置：跳过真实 helper 预热拒绝契约（未编译 helper）")
        }
        return path
    }

    private func helperArguments(
        bundle: URL,
        output: URL,
        cpid: String = "0x8112",
        extra: [String]
    ) -> [String] {
        [
            "run", "--mode", "erase-restore",
            "--prewarm-bundle", bundle.path,
            "--log-path", output.appendingPathComponent("helper.log").path,
            "--output-dir", output.path,
            "--session-salt", salt,
            "--expected-fingerprint", fingerprint,
            "--expected-cpid", cpid,
            "--expected-bdid", "0x0028",
        ] + extra
    }

    private func runHelper(
        _ helper: String, arguments: [String]
    ) throws -> (code: Int32, stdout: String, stderr: String) {
        let process = Process()
        process.executableURL = URL(fileURLWithPath: helper)
        process.arguments = arguments
        let stdout = Pipe()
        let stderr = Pipe()
        process.standardOutput = stdout
        process.standardError = stderr
        process.standardInput = FileHandle.nullDevice
        try process.run()
        var stdoutData = Data()
        var stderrData = Data()
        let group = DispatchGroup()
        group.enter()
        DispatchQueue.global().async {
            stdoutData = (try? stdout.fileHandleForReading.readToEnd()) ?? Data()
            group.leave()
        }
        group.enter()
        DispatchQueue.global().async {
            stderrData = (try? stderr.fileHandleForReading.readToEnd()) ?? Data()
            group.leave()
        }
        group.wait()
        process.waitUntilExit()
        return (
            process.terminationStatus,
            String(decoding: stdoutData, as: UTF8.self),
            String(decoding: stderrData, as: UTF8.self))
    }

    private func jsonObjects(_ text: String) -> [[String: Any]] {
        text.split(separator: "\n").compactMap { line in
            guard let data = String(line).data(using: .utf8),
                  let object = try? JSONSerialization.jsonObject(with: data)
                    as? [String: Any] else { return nil }
            return object
        }
    }

    private func refusedReason(_ stdout: String) -> String? {
        jsonObjects(stdout).first { object in
            object["event"] as? String == "refused"
        }?["reason"] as? String
    }
}

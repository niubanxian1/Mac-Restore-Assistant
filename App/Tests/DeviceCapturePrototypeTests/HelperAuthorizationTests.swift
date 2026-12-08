import XCTest
import Foundation
@testable import DeviceCapturePrototype

/// 收口轮回归：公开仓库地址、Helper 授权失败的可见诊断、框架路径回退。
final class HelperAuthorizationTests: XCTestCase {

    // MARK: - 1. 公开仓库地址

    /// About 页必须指向唯一公开仓库，且不得出现旧仓库或私有交接库地址。
    func testAboutPageUsesOnlyThePublicRepository() throws {
        XCTAssertEqual(
            AboutSoftwareInfo.githubURL.absoluteString,
            "https://github.com/niubanxian1/Mac-Restore-Assistant")
        XCTAssertEqual(
            AboutSoftwareInfo.licenseURL.absoluteString,
            "https://github.com/niubanxian1/Mac-Restore-Assistant/blob/main/LICENSE")
        // 许可证链接必须与仓库同源，不能指到别处。
        XCTAssertTrue(AboutSoftwareInfo.licenseURL.absoluteString
            .hasPrefix("https://github.com/niubanxian1/Mac-Restore-Assistant/"))
    }

    /// 源码与本地化文件里不得残留旧仓库地址或私有交接库地址。
    ///
    /// 只匹配"URL 形态"的地址，避免把 Handoff（系统功能名）、版本号等
    /// 正常词误判；本测试文件自身也被排除。
    func testNoLegacyOrPrivateRepositoryAddressRemains() throws {
        let testFile = URL(fileURLWithPath: #filePath)
        let appRoot = testFile
            .deletingLastPathComponent()
            .deletingLastPathComponent()
            .deletingLastPathComponent()
        var offenders: [String] = []
        let forbidden = [
            "github.com/niubanxian1/MacBook",
            "github.com/niubanxian1/MRA",
            "github.com/niubanxian1/Mac-Restore-Assistant-Source",
            "gitlab.com/",
            "gitee.com/",
            "/dfu/MRA_",
            "MRA_1.0.6_RC_WORK",
            "MRA_108_UI3_WORKTREE"
        ]
        let enumerator = FileManager.default.enumerator(
            at: appRoot, includingPropertiesForKeys: nil)
        while let url = enumerator?.nextObject() as? URL {
            if url.standardizedFileURL == testFile.standardizedFileURL { continue }
            // 测试夹具会用真实工作区路径，不属于产品源码；只审计随 App 发布的目录。
            if url.path.contains("/Tests/") { continue }
            let ext = url.pathExtension
            guard ["swift", "strings", "plist"].contains(ext) else { continue }
            guard let text = try? String(contentsOf: url, encoding: .utf8) else { continue }
            for needle in forbidden where text.contains(needle) {
                offenders.append("\(url.lastPathComponent): \(needle)")
            }
        }
        XCTAssertTrue(offenders.isEmpty, "发现旧/私有仓库地址: \(offenders)")
    }

    /// 任何本地化文件都不得内置仓库 URL（避免四语文案各写一份过期地址）。
    func testLocalizedStringsDoNotEmbedRepositoryURLs() throws {
        let appRoot = URL(fileURLWithPath: #filePath)
            .deletingLastPathComponent()
            .deletingLastPathComponent()
            .deletingLastPathComponent()
        let l10nRoot = appRoot.appendingPathComponent("Resources/l10n")
        guard let locales = try? FileManager.default.contentsOfDirectory(
            at: l10nRoot, includingPropertiesForKeys: nil) else {
            XCTFail("missing l10n resources")
            return
        }
        for locale in locales where locale.pathExtension == "lproj" {
            let file = locale.appendingPathComponent("Localizable.strings")
            guard let text = try? String(contentsOf: file, encoding: .utf8) else { continue }
            XCTAssertFalse(text.contains("github.com"),
                           "\(locale.lastPathComponent) 不应内置仓库 URL")
        }
    }

    // MARK: - 2. 授权失败必须可见且可操作

    func testClassificationMatrixCoversEveryFailureShape() {
        let cases: [(String, Int32, HelperAuthorizationFailureKind)] = [
            ("execution error: User canceled. (-128)", 1, .cancelled),
            ("Not authorized to send Apple events to System Events. (-1743)", 1, .automationDenied),
            ("osascript: Operation not permitted", 1, .automationDenied),
            ("helper item must be approved in System Settings", 1, .requiresApproval),
            ("something unexpected happened", 7, .failed)
        ]
        for (stderr, code, expected) in cases {
            let result = CommandResult(exitCode: code, stdout: "", stderr: stderr)
            let failure = HelperAuthorizationDiagnosis.classify(result: result)
            let unwrapped = failure
            XCTAssertEqual(unwrapped?.kind, expected, "stderr=\(stderr)")
            XCTAssertFalse(unwrapped?.headline.isEmpty ?? true, "headline must not be empty")
            XCTAssertFalse(unwrapped?.guidance.isEmpty ?? true, "guidance must not be empty")
        }
        // 成功没有诊断。
        XCTAssertNil(HelperAuthorizationDiagnosis.classify(
            result: CommandResult(exitCode: 0, stdout: "OK", stderr: "")))
    }

    func testPreflightRejectsOnlyTranslocationAndReadOnlyMounts() {
        let translocated = HelperAuthorizationDiagnosis.preflight(
            appPath: "/private/var/folders/x/AppTranslocation/ABC/d/App.app",
            helperScriptExists: true)
        XCTAssertEqual(translocated?.kind, .translocated)
        XCTAssertFalse(translocated?.guidance.isEmpty ?? true)

        // 只读挂载卷（DMG）必须拦截并提示拖出。
        let mounted = HelperAuthorizationDiagnosis.preflight(
            appPath: "/Volumes/MRA Installer/MRA.app", helperScriptExists: true)
        XCTAssertEqual(mounted?.kind, .notInApplications)
        XCTAssertTrue(mounted?.guidance.contains("应用程序") ?? false)

        // 桌面 / 下载 / 任意自定义目录一律放行（用户要求放宽）。
        for allowed in ["/Users/someone/Desktop/MRA.app",
                        "/Users/someone/Downloads/MRA.app",
                        "/Users/Shared/custom/dir/MRA.app",
                        "/Applications/MRA.app"] {
            XCTAssertNil(HelperAuthorizationDiagnosis.preflight(
                appPath: allowed, helperScriptExists: true),
                "不应拦截正常目录: \(allowed)")
        }

        let missingScript = HelperAuthorizationDiagnosis.preflight(
            appPath: "/Applications/App.app", helperScriptExists: false)
        XCTAssertEqual(missingScript?.kind, .scriptMissing)

        XCTAssertNil(HelperAuthorizationDiagnosis.preflight(
            appPath: "/Applications/App.app", helperScriptExists: true))
    }

    @MainActor
    func testEveryFailedAuthorizationSurfacesAVisibleActionableMessage() async throws {
        forceSimplifiedChinese()
        let sandbox = try makeSandbox()
        let executor = MockHelperCommandExecutor()
        let model = makeModel(sandbox: sandbox, executor: executor)

        for stderr in ["User canceled. (-128)",
                       "Not authorized to send Apple events. (-1743)",
                       "helper requires approval"] {
            executor.handler = { _ in CommandResult(exitCode: 1, stdout: "", stderr: stderr) }
            await model.perform(.install, quarantineConfirmed: true)
            let failure = try XCTUnwrap(model.authorizationFailure, "stderr=\(stderr)")
            XCTAssertFalse(failure.headline.isEmpty)
            XCTAssertFalse(failure.guidance.isEmpty)
            XCTAssertFalse(model.managementMessage.isEmpty,
                           "失败必须明文展示，禁止静默：\(stderr)")
            XCTAssertEqual(model.managementMessage, failure.displayText)
        }

        // 成功路径不产生诊断，但仍然有可见结论。
        executor.handler = { _ in CommandResult(exitCode: 0, stdout: "done", stderr: "") }
        await model.perform(.install, quarantineConfirmed: true)
        XCTAssertNil(model.authorizationFailure)
        XCTAssertFalse(model.managementMessage.isEmpty)
    }

    @MainActor
    func testTimeoutProducesVisibleReasonInsteadOfHanging() async throws {
        forceSimplifiedChinese()
        let sandbox = try makeSandbox()
        let executor = MockHelperCommandExecutor()
        // 子进程阻塞 4 秒；超时 1 秒必须**按时返回**，而不是等子进程结束（评审 F1）。
        executor.handler = { _ in
            Thread.sleep(forTimeInterval: 4)
            return CommandResult(exitCode: 0, stdout: "", stderr: "")
        }
        let model = makeModel(sandbox: sandbox, executor: executor)
        model.authorizationTimeoutSeconds = 1
        let started = Date()
        await model.perform(.install, quarantineConfirmed: true)
        let elapsed = Date().timeIntervalSince(started)
        XCTAssertLessThan(elapsed, 3.0, "超时未真正生效：等待了 \(elapsed)s")
        XCTAssertEqual(model.authorizationFailure?.kind, .timedOut)
        XCTAssertTrue(model.managementMessage.contains("超时"))
        XCTAssertFalse(model.isBusy, "超时后必须解除忙碌状态，界面不能永久空白")
        // 评审 Blocking 2：超时后不得立即允许第二次特权动作。
        XCTAssertTrue(model.requiresReconciliation)
        let runsBefore = executor.runs.count
        await model.perform(.install, quarantineConfirmed: true)
        XCTAssertEqual(executor.runs.count, runsBefore, "未对账前不得发起新的管理命令")
        XCTAssertTrue(model.managementMessage.contains("对账"))
        // 显式「重新检测」解除阻断。
        model.redetect()
        XCTAssertFalse(model.requiresReconciliation)
    }

    @MainActor
    func testTranslocatedAppIsRejectedBeforeAnyDialog() async throws {
        forceSimplifiedChinese()
        let sandbox = try makeSandbox()
        let executor = MockHelperCommandExecutor()
        let model = makeModel(sandbox: sandbox, executor: executor)
        model.appPathOverride =
            "/private/var/folders/x/AppTranslocation/ABC/d/App.app"
        await model.perform(.install, quarantineConfirmed: true)
        XCTAssertEqual(model.authorizationFailure?.kind, .translocated)
        XCTAssertTrue(model.managementMessage.contains("App Translocation"))
        XCTAssertTrue(executor.runs.isEmpty, "前置检查失败不得执行任何命令")
    }

    // MARK: - 3. MobileDevice.framework 双路径回退

    /// 源码必须声明系统卷与 Apple cryptex 两个真实位置。
    func testHelperDeclaresBothFrameworkLocations() throws {
        let source = URL(fileURLWithPath: #filePath)
            .deletingLastPathComponent()
            .deletingLastPathComponent()
            .deletingLastPathComponent()
            .appendingPathComponent("Helpers/MRADeepRestoreHelper/main.m")
        let text = try String(contentsOf: source, encoding: .utf8)
        XCTAssertTrue(text.contains(
            "/System/Library/PrivateFrameworks/MobileDevice.framework/Versions/A/MobileDevice"))
        XCTAssertTrue(text.contains(
            "/Library/Apple/System/Library/PrivateFrameworks/MobileDevice.framework/Versions/A/MobileDevice"))
        XCTAssertTrue(text.contains("frameworkSearchPaths"))
    }

    /// 真实子进程在框架不可用时必须优雅失败：不崩溃、原因明确。
    func testRealHelperFailsGracefullyWhenFrameworkMissing() throws {
        guard let helperPath = ProcessInfo.processInfo.environment["MRA_DEEP_HELPER_PATH"],
              FileManager.default.isExecutableFile(atPath: helperPath) else {
            throw XCTSkip("MRA_DEEP_HELPER_PATH 未设置：跳过真实子进程框架回退用例")
        }
        func run(_ arguments: [String]) throws -> (code: Int32, out: String) {
            let process = Process()
            process.executableURL = URL(fileURLWithPath: helperPath)
            process.arguments = arguments
            let pipe = Pipe()
            process.standardOutput = pipe
            process.standardError = Pipe()
            try process.run()
            let data = (try? pipe.fileHandleForReading.readToEnd()) ?? Data()
            process.waitUntilExit()
            return (process.terminationStatus, String(decoding: data, as: UTF8.self))
        }

        let probe = try run(["probe", "--timeout", "1",
                             "--framework-path", "/nonexistent/MobileDevice"])
        XCTAssertEqual(probe.code, 5, probe.out)
        XCTAssertTrue(probe.out.contains("\"symbolsResolved\":0"), probe.out)

        let ipsw = FileManager.default.temporaryDirectory
            .appendingPathComponent("framework-fallback-\(UUID().uuidString).ipsw")
        try Data("fake".utf8).write(to: ipsw)
        defer { try? FileManager.default.removeItem(at: ipsw) }
        let restore = try run([
            "run", "--mode", "erase-restore",
            "--ipsw", ipsw.path,
            "--log-path", "/tmp/mra-framework-fallback.log",
            "--output-dir", FileManager.default.temporaryDirectory.path,
            "--session-salt", "00112233445566778899aabbccddeeff",
            "--expected-fingerprint",
            "bd6389a0be8370c77c2ff33e38f0aaa2965c9e3d5a8c408d9638b85c81293d35",
            "--expected-cpid", "0x6001", "--expected-bdid", "0x000A",
            "--confirm-erase-restore",
            "--framework-path", "/nonexistent/MobileDevice"
        ])
        XCTAssertEqual(restore.code, 5, restore.out)
        XCTAssertTrue(restore.out.contains("\"event\":\"framework_unavailable\""), restore.out)
        XCTAssertTrue(restore.out.contains("FRAMEWORK_NOT_LOADABLE"), restore.out)
        XCTAssertTrue(restore.out.contains("\"event\":\"final\""), restore.out)
        XCTAssertTrue(restore.out.contains("\"deviceResult\":\"unknown\""), restore.out)
    }

    @MainActor
    func testUninstallIsNeverBlockedByAppLocation() async throws {
        forceSimplifiedChinese()
        let sandbox = try makeSandbox()
        let executor = MockHelperCommandExecutor()
        // 卸载场景：Helper 已安装，动作只允许 uninstall/redetect。
        let io = MockHelperEnvironmentIO()
        io.macos = "macOS 26.1"
        io.minOS = "26.0"
        io.files = [
            sandbox.appendingPathComponent("helper").path:
                (KnownHelperManifest.expectedCurrentHelperSHA256, "6NFD357KL3", "签名有效"),
            sandbox.appendingPathComponent("backend").path:
                (KnownHelperManifest.expectedCurrentBackendSHA256, "6NFD357KL3", "签名有效"),
            sandbox.appendingPathComponent("plist").path:
                (KnownHelperManifest.expectedCurrentPlistSHA256, nil, "N/A"),
        ]
        io.launchctl = "state = running\npid = 1"
        io.socketIsListening = true
        let destinations = HelperDestinations(
            helper: sandbox.appendingPathComponent("helper"),
            backend: sandbox.appendingPathComponent("backend"),
            plist: sandbox.appendingPathComponent("plist"),
            socket: sandbox.appendingPathComponent("socket"),
            logDirectory: sandbox.appendingPathComponent("logs", isDirectory: true),
            packageDirectory: sandbox.appendingPathComponent(
                "helper-management", isDirectory: true))
        let model = HelperEnvironmentModel(
            destinations: destinations, io: io, executor: executor, requireExecutor: true)
        // 关键：App 不在 /Applications，但卸载仍然必须执行。
        model.appPathOverride = "/Users/someone/Desktop/MRA.app"
        model.redetect()
        XCTAssertTrue(model.snapshot.allowedActions.contains(.uninstall))
        await model.perform(.uninstall, quarantineConfirmed: true)
        XCTAssertNil(model.authorizationFailure, "卸载不应产生授权诊断：\(model.managementMessage)")
        XCTAssertEqual(executor.runs.count, 1, "卸载不得被位置前置检查拦截")
        XCTAssertEqual(executor.runs.first?.executable.lastPathComponent,
                       "uninstall-mra-device-control.sh")
    }

    @MainActor
    func testInProgressMessageIsVisibleBeforeTheWait() async throws {
        forceSimplifiedChinese()
        let sandbox = try makeSandbox()
        let executor = MockHelperCommandExecutor()
        let started = expectation(description: "handler entered")
        executor.handler = { _ in
            started.fulfill()
            Thread.sleep(forTimeInterval: 1)
            return CommandResult(exitCode: 0, stdout: "", stderr: "")
        }
        let model = makeModel(sandbox: sandbox, executor: executor)
        let task = Task { await model.perform(.install, quarantineConfirmed: true) }
        await fulfillment(of: [started], timeout: 2)
        XCTAssertFalse(model.managementMessage.isEmpty,
                       "等待授权期间界面必须有进行中文案（评审 F2）")
        XCTAssertTrue(model.isBusy)
        await task.value
    }

    // MARK: - 夹具

    /// 诊断文案断言依赖简体中文回退，先固定语言避免被其它用例污染。
    private func forceSimplifiedChinese() {
        UserDefaults.standard.set("zh-Hans", forKey: "ui.languageMode")
    }

    @MainActor
    private func makeSandbox() throws -> URL {
        let root = FileManager.default.temporaryDirectory
            .appendingPathComponent("helper-auth-\(UUID().uuidString)", isDirectory: true)
        let package = root.appendingPathComponent("helper-management", isDirectory: true)
        try FileManager.default.createDirectory(at: package, withIntermediateDirectories: true)
        for name in ["install-mra-device-control.sh", "uninstall-mra-device-control.sh"] {
            try Data("#!/bin/sh\nexit 0\n".utf8)
                .write(to: package.appendingPathComponent(name))
        }
        return root
    }

    @MainActor
    private func makeModel(
        sandbox: URL,
        executor: MockHelperCommandExecutor
    ) -> HelperEnvironmentModel {
        let destinations = HelperDestinations(
            helper: sandbox.appendingPathComponent("helper"),
            backend: sandbox.appendingPathComponent("backend"),
            plist: sandbox.appendingPathComponent("plist"),
            socket: sandbox.appendingPathComponent("socket"),
            logDirectory: sandbox.appendingPathComponent("logs", isDirectory: true),
            packageDirectory: sandbox.appendingPathComponent(
                "helper-management", isDirectory: true))
        let io = MockHelperEnvironmentIO()
        io.macos = "macOS 26.1"
        io.minOS = "26.0"
        let model = HelperEnvironmentModel(
            destinations: destinations,
            io: io,
            executor: executor,
            requireExecutor: true)
        model.appPathOverride = "/Applications/MRA.app"
        model.redetect()
        return model
    }
}

import Foundation
import XCTest
@testable import DeviceCapturePrototype

final class R11_31_16FirstLaunchWindowFrontTests: XCTestCase {
    func testPolicyNeverYieldsWithoutVisibleAuthorizationPrompt() {
        XCTAssertFalse(
            FirstLaunchAuthorizationWindowGuardPolicy
                .shouldYieldWindowToAuthorizationPrompt(
                    authorizationPromptVisible: false))
        XCTAssertTrue(
            FirstLaunchAuthorizationWindowGuardPolicy
                .shouldYieldWindowToAuthorizationPrompt(
                    authorizationPromptVisible: true))
    }

    func testBeginDeferralDoesNotBlindlyOrderBack() throws {
        let source = try guardSource()
        let begin = try functionBody(named: "beginDeferralIfNeeded", in: source)
        XCTAssertFalse(begin.contains("sendWindowsBehindAuthorizationPrompt"),
                       "启动瞬间无可见授权窗时绝不压底/反激活")
        XCTAssertTrue(begin.contains("pollAuthorizationPrompt"))
    }

    func testPollYieldsOnlyInsideVisiblePromptBranch() throws {
        let source = try guardSource()
        let poll = try functionBody(named: "pollAuthorizationPrompt", in: source)
        guard let yield = poll.range(of: "shouldYieldWindowToAuthorizationPrompt"),
              let send = poll.range(of: "sendWindowsBehindAuthorizationPrompt") else {
            return XCTFail("poll 缺少策略判断或退让调用")
        }
        XCTAssertLessThan(yield.lowerBound, send.lowerBound)
        XCTAssertTrue(poll.contains("authorizationPromptVisible: promptVisible"))
        XCTAssertTrue(poll.contains("isActivelyYieldingToAuthorizationPrompt = true"))
    }

    func testAppDelegateAsyncFrontPreservesSilentCaptureProtection() throws {
        let source = try guardSource()
        let didFinish = try functionBody(named: "applicationDidFinishLaunching", in: source)
        XCTAssertTrue(didFinish.contains("MRA_UI_SILENT_CAPTURE"))
        XCTAssertTrue(didFinish.contains("DispatchQueue.main.async"))
        XCTAssertTrue(didFinish.contains("!FirstLaunchAuthorizationWindowGuard"))
        XCTAssertTrue(didFinish.contains("isActivelyYieldingToAuthorizationPrompt"))
        XCTAssertTrue(didFinish.contains("makeKeyAndOrderFront"))
    }

    private func guardSource() throws -> String {
        let root = URL(fileURLWithPath: #filePath)
            .deletingLastPathComponent()
            .deletingLastPathComponent()
            .deletingLastPathComponent()
            .deletingLastPathComponent()
        return try String(contentsOf: root.appendingPathComponent(
            "App/Sources/DeviceCapturePrototype/FirstLaunchAuthorizationWindowGuard.swift"))
    }

    private func functionBody(named name: String, in source: String) throws -> String {
        guard let signature = source.range(of: "func \(name)(") else {
            throw NSError(domain: "test", code: 1)
        }
        guard let end = source.range(of: "\n    }", range: signature.upperBound..<source.endIndex) else {
            throw NSError(domain: "test", code: 2)
        }
        return String(source[signature.lowerBound..<end.upperBound])
    }
}

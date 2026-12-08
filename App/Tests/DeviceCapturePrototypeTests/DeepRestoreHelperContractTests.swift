import XCTest
import Foundation
@testable import DeviceCapturePrototype

/// 深度模式子进程契约测试。
///
/// 这些用例不接触真机：
/// - 指纹跨语言一致性用**独立算出的常量**断言（Python 侧独立计算后写死），
///   证明 App 与 Objective-C 子进程对同一 (盐, ECID) 得到相同指纹。
/// - 真实子进程只在 `MRA_DEEP_HELPER_PATH` 提供时驱动其 `selftest-verification`
///   （纯表驱动，不 dlopen、不碰设备）；未提供时明确 skip 并记录原因。
/// - 静态审计保证只有 `App/Helpers/**` 可以引用 MobileDevice / dlopen。
final class DeepRestoreHelperContractTests: XCTestCase {
    /// 由独立实现（Python hashlib）算出的期望值，不是从本仓库代码复制。
    func testFingerprintMatchesIndependentReference() throws {
        let salt = try XCTUnwrap(DeepRestoreIdentity.data(hex: "00112233445566778899aabbccddeeff"))
        // board A: ECID 0x0011223344556677, CPID 0x6001, BDID 0x000A
        XCTAssertEqual(
            DeepRestoreIdentity.fingerprint(salt: salt, ecidCanonicalHex: "0011223344556677"),
            "bd6389a0be8370c77c2ff33e38f0aaa2965c9e3d5a8c408d9638b85c81293d35")
        // board B: ECID 0x0088776655443322
        XCTAssertEqual(
            DeepRestoreIdentity.fingerprint(salt: salt, ecidCanonicalHex: "0088776655443322"),
            "5307c9da8755aa494195d7ae40636a269237d4572f6be24f9455c3ab41494522")
    }

    /// 值级脱敏必须覆盖同一 ECID 的全部字面形态。
    func testValueLevelRedactionCoversEveryCanonicalForm() throws {
        let ecid = "0011223344556677"
        let decimal = String(UInt64(ecid, radix: 16) ?? 0)
        let text = """
        ECID: \(ecid)
        ecid=\(ecid)
        0x\(ecid)
        \(decimal)
        \(String(UInt64(ecid, radix: 16) ?? 0, radix: 8))
        """
        let redacted = DeepRestorePrivacy.redactArtifacts(
            text,
            ecidCanonicalHexes: [ecid],
            sessionSaltHex: "00112233445566778899aabbccddeeff",
            fingerprints: [])
        XCTAssertFalse(redacted.contains(ecid))
        XCTAssertFalse(redacted.contains(ecid.uppercased()))
        XCTAssertFalse(redacted.contains(decimal))
        XCTAssertTrue(redacted.contains("[REDACTED]"))
    }

    /// 只有 `App/Helpers/**` 可以引用 MobileDevice.framework 或 dlopen。
    func testOnlyHelperDirectoryReferencesPrivateFramework() throws {
        let testFile = URL(fileURLWithPath: #filePath)
        let appRoot = testFile
            .deletingLastPathComponent()   // DeviceCapturePrototypeTests
            .deletingLastPathComponent()   // Tests
            .deletingLastPathComponent()   // App
        let sources = appRoot.appendingPathComponent("Sources", isDirectory: true)
        let forbidden = ["dlopen", "MobileDevice.framework", "AMRestorableDevice"]
        var offenders: [String] = []
        let enumerator = FileManager.default.enumerator(
            at: sources, includingPropertiesForKeys: nil)
        while let url = enumerator?.nextObject() as? URL {
            guard url.pathExtension == "swift" else { continue }
            guard let text = try? String(contentsOf: url, encoding: .utf8) else { continue }
            // 只审计真实调用/链接，不把注释里对私有框架的说明当成引用。
            let codeLines = text
                .components(separatedBy: "\n")
                .map { $0.trimmingCharacters(in: .whitespaces) }
                .filter { !$0.hasPrefix("//") && !$0.hasPrefix("///")
                          && !$0.hasPrefix("*") && !$0.hasPrefix("/*") }
            let code = codeLines.joined(separator: "\n")
            for needle in forbidden where code.contains(needle) {
                offenders.append("\(url.lastPathComponent): \(needle)")
            }
        }
        XCTAssertTrue(offenders.isEmpty, "私有框架引用只能出现在 App/Helpers: \(offenders)")
    }

    func testOriginalIPSWArgumentValidationWhenHelperAvailable() throws {
        guard let helperPath = ProcessInfo.processInfo.environment["MRA_DEEP_HELPER_PATH"],
              FileManager.default.isExecutableFile(atPath: helperPath) else {
            throw XCTSkip("MRA_DEEP_HELPER_PATH 未设置：跳过 original-ipsw 参数校验")
        }
        let work = FileManager.default.temporaryDirectory
            .appendingPathComponent("deep-original-ipsw-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: work, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: work) }
        let bundle = work.appendingPathComponent("bundle", isDirectory: true)
        try FileManager.default.createDirectory(at: bundle, withIntermediateDirectories: true)
        let valid = work.appendingPathComponent("valid.ipsw")
        try Data("ipsw".utf8).write(to: valid)

        func run(_ extra: [String]) throws -> (code: Int32, output: String) {
            let process = Process()
            process.executableURL = URL(fileURLWithPath: helperPath)
            process.arguments = [
                "run", "--mode", "erase-restore",
                "--prewarm-bundle", bundle.path,
                "--log-path", work.appendingPathComponent("helper.log").path,
                "--output-dir", work.path,
                "--session-salt", "00112233445566778899aabbccddeeff",
                "--expected-fingerprint", String(repeating: "a", count: 64),
                "--expected-cpid", "0x8112",
                "--expected-bdid", "0x0028",
                "--confirm-erase-restore"
            ] + extra
            let pipe = Pipe()
            process.standardOutput = pipe
            process.standardError = Pipe()
            try process.run()
            let data = (try? pipe.fileHandleForReading.readToEnd()) ?? Data()
            process.waitUntilExit()
            return (process.terminationStatus, String(decoding: data, as: UTF8.self))
        }

        let empty = try run(["--original-ipsw-path", ""])
        XCTAssertEqual(empty.code, 2, empty.output)
        XCTAssertTrue(empty.output.contains("INVALID_ORIGINAL_IPSW"), empty.output)

        let missing = try run(["--original-ipsw-path"])
        XCTAssertEqual(missing.code, 2, missing.output)
        XCTAssertTrue(missing.output.contains("INVALID_ORIGINAL_IPSW"), missing.output)

        let device = try run(["--original-ipsw-path", "/dev/null"])
        XCTAssertEqual(device.code, 2, device.output)
        XCTAssertTrue(device.output.contains("INVALID_ORIGINAL_IPSW"), device.output)

        let omitted = try run([])
        XCTAssertFalse(omitted.output.contains("INVALID_ORIGINAL_IPSW"), omitted.output)

        let validResult = try run(["--original-ipsw-path", valid.path])
        XCTAssertFalse(validResult.output.contains("INVALID_ORIGINAL_IPSW"), validResult.output)
    }

    /// 真实子进程的表驱动校验（无 dlopen、无设备）。未提供路径时明确 skip。
    func testRealHelperVerificationMatrixWhenAvailable() throws {
        guard let helperPath = ProcessInfo.processInfo.environment["MRA_DEEP_HELPER_PATH"],
              FileManager.default.isExecutableFile(atPath: helperPath) else {
            throw XCTSkip("MRA_DEEP_HELPER_PATH 未设置：跳过真实子进程矩阵（离线构建未编译 helper）")
        }
        let salt = "00112233445566778899aabbccddeeff"
        let fingerprintA = "bd6389a0be8370c77c2ff33e38f0aaa2965c9e3d5a8c408d9638b85c81293d35"
        let work = FileManager.default.temporaryDirectory
            .appendingPathComponent("deep-helper-contract-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: work, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: work) }

        func table(_ json: String, name: String) throws -> String {
            let url = work.appendingPathComponent(name)
            try Data(json.utf8).write(to: url)
            return url.path
        }
        let empty = try table("[]", name: "empty.json")
        let two = try table("""
        [{"ecid":"0011223344556677","cpid":24577,"bdid":10,"state":2},
         {"ecid":"0088776655443322","cpid":24577,"bdid":10,"state":2}]
        """, name: "two.json")
        let boardA = try table(
            #"[{"ecid":"0011223344556677","cpid":24577,"bdid":10,"state":2}]"#,
            name: "a.json")
        let boardB = try table(
            #"[{"ecid":"0088776655443322","cpid":24577,"bdid":10,"state":2}]"#,
            name: "b.json")

        func run(_ devices: String, fingerprint: String = fingerprintA,
                 cpid: String = "0x6001", bdid: String = "0x000A")
            throws -> (code: Int32, line: String) {
            let process = Process()
            process.executableURL = URL(fileURLWithPath: helperPath)
            process.arguments = [
                "selftest-verification",
                "--devices", devices,
                "--expected-fingerprint", fingerprint,
                "--expected-cpid", cpid,
                "--expected-bdid", bdid,
                "--session-salt", salt
            ]
            let pipe = Pipe()
            process.standardOutput = pipe
            process.standardError = Pipe()
            try process.run()
            let data = (try? pipe.fileHandleForReading.readToEnd()) ?? Data()
            process.waitUntilExit()
            return (process.terminationStatus,
                    String(decoding: data, as: UTF8.self).trimmingCharacters(in: .whitespacesAndNewlines))
        }

        let accepted = try run(boardA)
        XCTAssertEqual(accepted.code, 0, accepted.line)
        XCTAssertTrue(accepted.line.contains(#""accepted":true"#))

        for (label, result, reason) in [
            ("empty", try run(empty), "NO_DEVICES"),
            ("two", try run(two), "MULTIPLE_DEVICES"),
            ("swapped", try run(boardB), "FINGERPRINT_MISMATCH"),
            ("cpid", try run(boardA, cpid: "0x8112"), "CPID_MISMATCH"),
            ("bdid", try run(boardA, bdid: "0x0011"), "BDID_MISMATCH")
        ] {
            XCTAssertEqual(result.code, 2, "\(label): \(result.line)")
            XCTAssertTrue(result.line.contains(reason), "\(label): \(result.line)")
        }
    }
    func testReviveGuardSelftestWhenHelperAvailable() throws {
        guard let helperPath = ProcessInfo.processInfo.environment["MRA_DEEP_HELPER_PATH"],
              FileManager.default.isExecutableFile(atPath: helperPath) else {
            throw XCTSkip("MRA_DEEP_HELPER_PATH 未设置")
        }
        let work = FileManager.default.temporaryDirectory
            .appendingPathComponent("revive-guard-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: work, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: work) }
        let ipsw = work.appendingPathComponent("fixture.ipsw")
        try Data("fixture".utf8).write(to: ipsw)
        let process = Process()
        process.executableURL = URL(fileURLWithPath: helperPath)
        process.arguments = ["selftest-revive-guard", "--ipsw", ipsw.path]
        let pipe = Pipe()
        process.standardOutput = pipe
        process.standardError = Pipe()
        try process.run()
        let data = (try? pipe.fileHandleForReading.readToEnd()) ?? Data()
        process.waitUntilExit()
        let output = String(decoding: data, as: UTF8.self)
        XCTAssertEqual(process.terminationStatus, 0, output)
        XCTAssertTrue(output.contains(#""passed":true"#), output)
    }

    func testMatchByIdentitySelectsOneAmongTwoDevicesWhenHelperAvailable() throws {
        guard let helperPath = ProcessInfo.processInfo.environment["MRA_DEEP_HELPER_PATH"],
              FileManager.default.isExecutableFile(atPath: helperPath) else {
            throw XCTSkip("MRA_DEEP_HELPER_PATH 未设置")
        }
        let salt = "00112233445566778899aabbccddeeff"
        let work = FileManager.default.temporaryDirectory
            .appendingPathComponent("match-identity-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: work, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: work) }
        let rows = """
        [{"ecid":"0011223344556677","cpid":33042,"bdid":40,"state":2},
         {"ecid":"0088776655443322","cpid":33042,"bdid":40,"state":2}]
        """
        let table = work.appendingPathComponent("devices.json")
        try Data(rows.utf8).write(to: table)
        func run(_ fingerprint: String, _ flag: Bool) throws -> (Int32, String) {
            let p = Process()
            p.executableURL = URL(fileURLWithPath: helperPath)
            p.arguments = ["selftest-verification", "--devices", table.path,
                           "--expected-fingerprint", fingerprint,
                           "--expected-cpid", "0x8112", "--expected-bdid", "0x0028",
                           "--session-salt", salt] + (flag ? ["--match-by-identity"] : [])
            let pipe = Pipe(); p.standardOutput = pipe; p.standardError = Pipe()
            try p.run()
            let data = (try? pipe.fileHandleForReading.readToEnd()) ?? Data()
            p.waitUntilExit()
            return (p.terminationStatus, String(decoding: data, as: UTF8.self))
        }
        let matched = try run("bd6389a0be8370c77c2ff33e38f0aaa2965c9e3d5a8c408d9638b85c81293d35", true)
        XCTAssertEqual(matched.0, 0, matched.1)
        let multiple = try run("bd6389a0be8370c77c2ff33e38f0aaa2965c9e3d5a8c408d9638b85c81293d35", false)
        XCTAssertEqual(multiple.0, 2, multiple.1)
        XCTAssertTrue(multiple.1.contains("MULTIPLE_DEVICES"), multiple.1)
    }

    func testMatchByIdentityRejectsZeroAndDuplicateMatches() throws {
        guard let helperPath = ProcessInfo.processInfo.environment["MRA_DEEP_HELPER_PATH"],
              FileManager.default.isExecutableFile(atPath: helperPath) else {
            throw XCTSkip("MRA_DEEP_HELPER_PATH 未设置")
        }
        let work = FileManager.default.temporaryDirectory
            .appendingPathComponent("match-edge-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: work, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: work) }
        func run(_ json: String, fingerprint: String) throws -> (Int32, String) {
            let table = work.appendingPathComponent("devices.json")
            try Data(json.utf8).write(to: table)
            let p = Process()
            p.executableURL = URL(fileURLWithPath: helperPath)
            p.arguments = ["selftest-verification", "--devices", table.path,
                           "--expected-fingerprint", fingerprint,
                           "--expected-cpid", "0x8112", "--expected-bdid", "0x0028",
                           "--session-salt", "00112233445566778899aabbccddeeff",
                           "--match-by-identity"]
            let pipe = Pipe(); p.standardOutput = pipe; p.standardError = Pipe()
            try p.run()
            let data = (try? pipe.fileHandleForReading.readToEnd()) ?? Data()
            p.waitUntilExit()
            return (p.terminationStatus, String(decoding: data, as: UTF8.self))
        }
        let fpA = "bd6389a0be8370c77c2ff33e38f0aaa2965c9e3d5a8c408d9638b85c81293d35"
        let fpB = "5307c9da8755aa494195d7ae40636a269237d4572f6be24f9455c3ab41494522"
        let none = try run("""
        [{"ecid":"0088776655443322","cpid":33042,"bdid":40,"state":2}]
        """, fingerprint: fpA)
        XCTAssertEqual(none.0, 2, none.1)
        let duplicate = try run("""
        [{"ecid":"0011223344556677","cpid":33042,"bdid":40,"state":2},
         {"ecid":"0011223344556677","cpid":33042,"bdid":40,"state":2}]
        """, fingerprint: fpA)
        XCTAssertEqual(duplicate.0, 2, duplicate.1)
        XCTAssertTrue(duplicate.1.contains("DUPLICATE_MATCHING_TARGET"), duplicate.1)
        _ = fpB
    }

    func testSecondTargetReviveIsNoLongerHardRejected() throws {
        let root = URL(fileURLWithPath: #filePath)
            .deletingLastPathComponent().deletingLastPathComponent()
            .deletingLastPathComponent()
        let source = try String(contentsOf: root.appendingPathComponent(
            "Sources/DeviceCapturePrototype/RestoreWorkspaceModel.swift"))
        XCTAssertFalse(source.contains("第二台暂不支持 Revive 保资料"))
        XCTAssertTrue(source.contains("beginSecondaryRestoreAfterConfirmation(\n            targetID: targetID, operation: operation)"))
    }

    func testDuplicateModeArgumentsFailClosedWhenHelperAvailable() throws {
        guard let helperPath = ProcessInfo.processInfo.environment["MRA_DEEP_HELPER_PATH"],
              FileManager.default.isExecutableFile(atPath: helperPath) else {
            throw XCTSkip("MRA_DEEP_HELPER_PATH 未设置")
        }
        let p = Process()
        p.executableURL = URL(fileURLWithPath: helperPath)
        p.arguments = ["run", "--mode", "erase-restore", "--mode", "erase-restore",
                       "--confirm-erase-restore"]
        let pipe = Pipe(); p.standardOutput = pipe; p.standardError = Pipe()
        try p.run()
        let data = (try? pipe.fileHandleForReading.readToEnd()) ?? Data()
        p.waitUntilExit()
        XCTAssertEqual(p.terminationStatus, 2)
        XCTAssertTrue(String(decoding: data, as: UTF8.self).contains("AMBIGUOUS_MODE_ARGUMENT"))
    }

}

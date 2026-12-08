import XCTest
import Foundation
@testable import DeviceCapturePrototype
import RestoreLogEngine

/// R4 收口回归：导出面板、运行遥测、默认固件内容身份与清除、简报降噪与元数据。
final class DeepRestoreR4Tests: XCTestCase {
    private var root: URL!

    override func setUpWithError() throws {
        root = FileManager.default.temporaryDirectory
            .appendingPathComponent("r4-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
    }

    override func tearDownWithError() throws {
        if let root { try? FileManager.default.removeItem(at: root) }
    }

    private func makeSession(_ name: String = "20261122-131112-39a9f440") throws -> URL {
        let dir = root.appendingPathComponent(name, isDirectory: true)
        try FileManager.default.createDirectory(
            at: dir.appendingPathComponent("raw"), withIntermediateDirectories: true)
        try Data("# brief\n".utf8).write(to: dir.appendingPathComponent("diagnostic_brief.md"))
        try Data("{}".utf8).write(to: dir.appendingPathComponent("session-result.json"))
        try Data("raw-body\n".utf8)
            .write(to: dir.appendingPathComponent("raw/device-restore-output.log"))
        return dir
    }

    // MARK: - #1 导出证据副本

    func testExportFolderCopiesEvidenceAndNeverTouchesSource() async throws {
        let session = try makeSession()
        let out = root.appendingPathComponent("Desktop", isDirectory: true)
        try FileManager.default.createDirectory(at: out, withIntermediateDirectories: true)

        let destination = try await DeepRestoreEvidenceExporter.exportFolder(
            session: session, to: out, folderName: "export-1")
        XCTAssertTrue(FileManager.default.fileExists(
            atPath: destination.appendingPathComponent("diagnostic_brief.md").path))
        XCTAssertTrue(FileManager.default.fileExists(
            atPath: destination.appendingPathComponent("raw/device-restore-output.log").path))
        XCTAssertTrue(FileManager.default.fileExists(
            atPath: session.appendingPathComponent("diagnostic_brief.md").path))

        // 同名第二次导出必须另开目录，绝不覆盖。
        let second = try await DeepRestoreEvidenceExporter.exportFolder(
            session: session, to: out, folderName: "export-1")
        XCTAssertNotEqual(destination.path, second.path)
        XCTAssertEqual(second.lastPathComponent, "export-1-2")
    }

    func testExportRefusesDestinationInsideSession() async throws {
        let session = try makeSession()
        do {
            _ = try await DeepRestoreEvidenceExporter.exportFolder(
                session: session, to: session.appendingPathComponent("raw"))
            XCTFail("导出到会话内部必须被拒绝")
        } catch {
            XCTAssertEqual(
                (error as? DeepRestoreEvidenceExporter.ExportError)?.errorDescription,
                DeepRestoreEvidenceExporter.ExportError.destinationInsideSession.errorDescription)
        }
        XCTAssertTrue(DeepRestoreEvidenceExporter.isInsideSession(
            session.appendingPathComponent("raw/x"), session: session))
        XCTAssertFalse(DeepRestoreEvidenceExporter.isInsideSession(
            root.appendingPathComponent("Desktop"), session: session))
    }

    func testExportZipCreatesArchiveOutsideSession() async throws {
        let session = try makeSession()
        let target = root.appendingPathComponent("MRA-deep.zip")
        let zip = try await DeepRestoreEvidenceExporter.exportZip(session: session, to: target)
        XCTAssertTrue(FileManager.default.fileExists(atPath: zip.path))
        let size = (try? FileManager.default.attributesOfItem(atPath: zip.path)[.size])
            as? NSNumber
        XCTAssertGreaterThan(size?.intValue ?? 0, 0)
    }

    /// 默认导出位置必须是桌面（用户要求），否则退回主目录。
    func testDefaultExportDirectoryPrefersDesktop() {
        let url = DeepRestoreEvidenceExporter.defaultDirectory()
        let desktop = FileManager.default.homeDirectoryForCurrentUser
            .appendingPathComponent("Desktop", isDirectory: true)
        var isDirectory: ObjCBool = false
        if FileManager.default.fileExists(atPath: desktop.path, isDirectory: &isDirectory),
           isDirectory.boolValue {
            XCTAssertEqual(url.standardizedFileURL.path, desktop.standardizedFileURL.path)
        } else {
            XCTAssertEqual(url.path, FileManager.default.homeDirectoryForCurrentUser.path)
        }
    }

    // MARK: - #2 运行遥测

    @MainActor
    func testTelemetryFormattingAndLiveLogSize() throws {
        XCTAssertEqual(DeepRestoreSessionModel.elapsedText(0), "00:00")
        XCTAssertEqual(DeepRestoreSessionModel.elapsedText(125), "02:05")
        XCTAssertEqual(DeepRestoreSessionModel.logSizeText(0), "0.0 KB")
        XCTAssertEqual(DeepRestoreSessionModel.logSizeText(645_704), "630.6 KB")

        // 实时大小来自 helper 日志文件，而不是回调 LogData 的 0B。
        let session = try makeSession()
        let helperLog = session.appendingPathComponent("helper/device-restore-output.log")
        try FileManager.default.createDirectory(
            at: helperLog.deletingLastPathComponent(), withIntermediateDirectories: true)
        try Data(repeating: 0x41, count: 4096).write(to: helperLog)
        XCTAssertEqual(DeepRestoreEvidenceIO.fileSize(helperLog), 4096)
    }

    // MARK: - #3 默认固件：内容身份 + 清除作用域

    private func identity(
        path: String = "/Users/x/Desktop/a.ipsw",
        ino: UInt64 = 1,
        size: UInt64 = 1000,
        ctime: Int64 = 10,
        manifest: String = String(repeating: "b", count: 64)
    ) -> IPSWFileIdentity {
        IPSWFileIdentity(
            canonicalRealpath: path, dev: 16, ino: ino, sizeBytes: size,
            mtimeNs: 5, ctimeNs: ctime, buildManifestSHA256: manifest)
    }

    /// 实机复现：设置全局默认后立即报「文件身份已变化」——
    /// 实际是 ctime/ino 等元数据漂移，内容完全相同。
    func testGlobalDefaultSurvivesMetadataDrift() {
        let bound = identity(ino: 1, ctime: 10)
        let rescanned = identity(ino: 99, ctime: 7777)
        XCTAssertTrue(rescanned.hasSameContentIdentity(as: bound))
        // 内容真变了才应拒绝。
        XCTAssertFalse(identity(size: 1001).hasSameContentIdentity(as: bound))
        XCTAssertFalse(identity(manifest: String(repeating: "c", count: 64))
            .hasSameContentIdentity(as: bound))
    }

    func testPreferenceIssueScopeSelection() {
        // 作用域决定「清除失效默认」清哪一项；none 时不显示红框。
        XCTAssertEqual(
            RestoreWorkspaceModel.PreferenceIssueScope(rawValue: "both"), .both)
        XCTAssertEqual(
            RestoreWorkspaceModel.PreferenceIssueScope(rawValue: "global"), .global)
        XCTAssertEqual(
            RestoreWorkspaceModel.PreferenceIssueScope(rawValue: "model"), .model)
        XCTAssertNil(RestoreWorkspaceModel.PreferenceIssueScope(rawValue: "unknown"))
    }

    // MARK: - #4 简报降噪与元数据

    /// 忠实还原实机会话 20261122-131112 的结构：4 轮重试 + exit status: 0 刷屏 +
    /// IODualSPIWriter 刷屏 + CHECKPOINT BEGIN/END；关键错误必须完整保留。
    func testBriefKeepsRetriesAndDropsNOise() throws {
        let raw = root.appendingPathComponent("restore.log")
        var lines: [String] = []
        func stamp(_ t: String, _ text: String) -> String { "[\(t)-GMT]{5>7}\(text)" }

        lines.append(stamp("00:31:12.0698", " CHECKPOINT BEGIN: FIRMWARE:[0x1308] update_madea"))
        lines.append(stamp("00:31:12.0700", " restore-step-ids = {0x11031308:1}"))
        lines.append(stamp("00:31:12.0701", " restore-step-names = {0x11031308:update_madea}"))
        for i in 0..<40 {
            lines.append("-[IODualSPIWriter readDataAtOffset:ofLength:intoBuffer:]: inputs[\(i)] = 0x\(i)")
        }
        for round in 1...4 {
            lines.append(stamp(String(format: "00:3%d:12.1000", round), " entering update_madea"))
            lines.append(stamp(String(format: "00:3%d:13.0000", round), " executable /usr/bin/update_mcdp29xx"))
            lines.append(stamp(String(format: "00:3%d:14.0000", round), " error: Could not find device"))
            lines.append(stamp(String(format: "00:3%d:15.0000", round), " exit status: 0"))
            lines.append(stamp(String(format: "00:3%d:16.0000", round), " exit status: 1"))
        }
        lines.append(stamp("00:32:12.0881", " CHECKPOINT FAILURE:(FAILURE:-1) FIRMWARE:[0x1308] update_madea"))
        lines.append(stamp("00:32:12.0912", " CFError domain:RamrodErrorDomain code:7 description:update_madea: /usr/bin/update_mcdp29xx returned 1"))
        lines.append(stamp("00:32:12.1000", " Restore failed (result = -1)"))

        let body = lines.joined(separator: "\n") + "\n"
        let text = "==== device restore output ====\n" + body
            + "==== end of device restore output ====\n"
        try Data(text.utf8).write(to: raw)

        let metrics = try DiagnosticLogBuilder.build(
            fromRaw: raw, to: root.appendingPathComponent("diag.log"))
        let deep = try DeviceRestoreOutputParser.parse(url: raw)
        let coverage = """
        IPSW_NAME=UniversalMac_26.6_25G72_Restore.1.ipsw
        MACHINE_MODEL=MacBookPro17,1
        SESSION_FINGERPRINT=cc252b62f93881c7c3d184c0173cf7d75337815c0638edc33e3824777c066320
        """
        let brief = try DiagnosticBriefBuilder.build(
            rawURL: raw, metrics: metrics, coverageText: coverage, deepCoverage: deep)

        // 4 轮重试的末行错误与退出码必须都在。
        XCTAssertEqual(brief.components(separatedBy: "Could not find device").count - 1, 4,
                       "4 轮 Could not find device 必须全保留")
        XCTAssertEqual(brief.components(separatedBy: "exit status: 1").count - 1, 4,
                       "4 轮 exit status: 1 必须全保留")
        // 刷屏行必须被过滤。
        XCTAssertFalse(brief.contains("exit status: 0"))
        XCTAssertFalse(brief.contains("IODualSPIWriter"))
        XCTAssertFalse(brief.contains("restore-step-ids"))
        XCTAssertFalse(brief.contains("CHECKPOINT BEGIN"))
        // 元数据：IPSW 名、机型、脱敏指纹可见；原始 ECID 不可见。
        XCTAssertTrue(brief.contains("UniversalMac_26.6_25G72_Restore.1.ipsw"))
        XCTAssertTrue(brief.contains("MacBookPro17,1"))
        XCTAssertTrue(brief.contains("CC252B62F938"))
        // 耗时可由文件日志时间戳算出（00:31:12 → 00:32:12 = 60s 级别）。
        XCTAssertTrue(brief.contains("01:00") || brief.contains("00:60"),
                      "总耗时不应 UNVERIFIED: \(brief.prefix(600))")
        XCTAssertLessThanOrEqual(Data(brief.utf8).count, DiagnosticBriefBuilder.maximumBytes)
    }
}

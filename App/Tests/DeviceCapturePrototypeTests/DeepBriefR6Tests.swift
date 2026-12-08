import XCTest
import Foundation
@testable import DeviceCapturePrototype

/// R6：简报引擎（优先级/重试压缩/耗时/脱敏）与导出分享边界的离线回归。
final class DeepBriefR6Tests: XCTestCase {
    private let startMarker = "==== device restore output ===="
    private let endMarker = "==== end of device restore output ===="

    // MARK: - 夹具：A2485 四轮重试（脱敏合成，非真实客户数据）

    private func a2485Body(rounds: Int = 4) -> [String] {
        var lines: [String] = []
        lines.append("[00:37:38.0000-GMT]{5>7} State Machine Dump, status:RUNNING - [state:DFU remaining-cycles:2] -> [state:Recovery remaining-cycles:2] -> [state:RestoreOS remaining-cycles:1]")
        lines.append("[00:38:49.0000-GMT]{5>7} Finished DFU Restore Phase: Successful")
        lines.append("[00:39:20.0000-GMT]{5>7} entering Recovery")
        for index in 1...rounds {
            let minute = 40 + index
            lines.append(String(format: "[00:%02d:04.0000-GMT]{5>7} CHECKPOINT BEGIN: FIRMWARE:[0x1308] update_madea", minute))
            lines.append(String(format: "[00:%02d:04.1000-GMT]{5>7} executing /usr/bin/update_mcdp29xx", minute))
            lines.append(String(format: "[00:%02d:05.0000-GMT]{5>7} waiting for child to exit", minute))
            lines.append(String(format: "[00:%02d:05.1000-GMT]{5>7} child exited", minute))
            lines.append(String(format: "[00:%02d:05.2000-GMT]{5>7} error: Could not find device", minute))
            lines.append(String(format: "[00:%02d:05.3000-GMT]{5>7} exit status: 0", minute))
            lines.append(String(format: "[00:%02d:05.4000-GMT]{5>7} exit status: 1", minute))
            lines.append(String(format: "[00:%02d:05.5000-GMT]{5>7} Wrote updater output to /tmp/updater_output-47706366-492B-49C9-8783-590CE77FB37C", minute))
            lines.append(String(format: "[00:%02d:05.6000-GMT]{5>7} sock 16: connected to [fe80::90b5:b8ff:fe2c:b63a%%anri30]:49162", minute))
        }
        lines.append("[00:42:05.0000-GMT]{5>7} CHECKPOINT FAILURE:(FAILURE:-1) FIRMWARE:[0x1308] update_madea [0]D(update_madea: /usr/bin/update_mcdp29xx returned 1)")
        lines.append("[00:42:05.1000-GMT]{5>7} 0: RamrodErrorDomain/7: update_madea: /usr/bin/update_mcdp29xx returned 1")
        lines.append("[00:42:05.2000-GMT]{5>7} CHECKPOINT FAILURE:(FAILURE:-1) (null):[0x0635] update_device_firmware")
        lines.append("[00:42:05.3000-GMT]{5>7} CHECKPOINT FAILURE:(FAILURE:-1) RESTORED:[0x067B] perform_restore_installing")
        lines.append("[00:42:05.4000-GMT]{5>7} CFError domain:AMRestoreErrorDomain code:-1 description:failed to update device firmware")
        lines.append("[00:42:05.5000-GMT]{5>7} update_tcon: SUCCESS")
        lines.append("[00:42:05.6000-GMT]{5>7} CHECKPOINT END: FIRMWARE:[0x1308] update_madea")
        lines.append("[00:42:05.7000-GMT]{5>7} -[IODualSPIWriter writeData]: ok")
        return lines
    }

    private func compose(
        body: [String],
        deviceResult: String = "failure",
        helperExit: Int = 3
    ) -> String {
        let session = DeepBriefComposer.SessionInfo(
            startedAt: Date(timeIntervalSince1970: 1_800_000_000),
            finishedAt: Date(timeIntervalSince1970: 1_800_000_293),
            fingerprint: "537e142d6fba9d4e7c8b1a2f3d4e5f60718293a4b5c6d7e8f9012345678abcde",
            ipswName: "UniversalMac_27.0_26A428_Restore.ipsw",
            model: "MacBookPro18,2",
            cpid: "0x6001",
            bdid: "0x000A",
            deviceResult: deviceResult,
            helperExit: helperExit)
        let host = (id: "0x1308", name: "update_madea", startLine: 3549,
                    startDate: Date(timeIntervalSince1970: 1_800_000_000),
                    failLine: 3690,
                    failDate: Date(timeIntervalSince1970: 1_800_000_121))
        return DeepBriefComposer.compose(
            blockText: body.joined(separator: "\n"),
            startLine: 3613,
            session: session,
            updaterTextPresent: true,
            blockBytes: body.joined(separator: "\n").utf8.count,
            blockLines: body.count,
            blockCount: 1,
            closure: "complete",
            hostCheckpoint: host)
    }

    // MARK: - 1. 四轮闭环

    func testFourRoundClosureKeepsAllRoundsAndErrors() {
        let brief = compose(body: a2485Body())
        XCTAssertLessThanOrEqual(Data(brief.utf8).count, 32_768)
        // 4 轮重试：共 N 次 + 首轮 + 末轮完整
        XCTAssertTrue(brief.contains("共 4 次"), brief.prefix(2000).description)
        XCTAssertTrue(brief.contains("Could not find device"))
        XCTAssertTrue(brief.contains("exit status: 1"))
        XCTAssertFalse(brief.contains("exit status: 0"))
        // 原始行号
        XCTAssertTrue(brief.contains("L3614") || brief.contains("L3615"), brief.prefix(2500).description)
        // 域错误链与最内层
        XCTAssertTrue(brief.contains("RamrodErrorDomain"))
        XCTAssertTrue(brief.contains("AMRestoreErrorDomain"))
        XCTAssertTrue(brief.contains("0x0635") && brief.contains("0x067B"))
        // 噪声排除
        XCTAssertFalse(brief.contains("withError:"))
        XCTAssertFalse(brief.contains("waiting for child to exit"))
        XCTAssertFalse(brief.contains("newfs_apfs"))
        // 时间线覆盖到 RestoreOS 首败（不得停在首败之前）
        XCTAssertTrue(brief.contains("RestoreOS"))
        XCTAssertTrue(brief.contains("DFU"))
        XCTAssertTrue(brief.contains("Recovery"))
    }

    // MARK: - 2. 耗时与元数据

    func testDurationsAndMetadata() {
        let brief = compose(body: a2485Body())
        // 会话总耗时 293s
        XCTAssertTrue(brief.contains("293s"), brief.prefix(1200).description)
        // 主机观测 checkpoint 耗时 121.0s
        XCTAssertTrue(brief.contains("121.0s"))
        // 设备端 BEGIN→FAILURE：必须给出可复算的秒数（具体值取决于夹具轮次）
        XCTAssertTrue(brief.contains("设备端 BEGIN→FAILURE 耗时:"),
                      brief.prefix(2000).description)
        XCTAssertNotNil(brief.range(of: #"BEGIN→FAILURE 耗时: \d+\.\d{2}s"#,
                                    options: .regularExpression))
        XCTAssertTrue(brief.contains("raw/device-restore-output.log"))
        XCTAssertFalse(brief.contains("logs/restore.log"))
        XCTAssertTrue(brief.contains("captured_in_device_restore_output"))
        XCTAssertTrue(brief.contains("UPDATER_TEXT_PRESENT"))
    }

    // MARK: - 3. 脱敏

    func testFinalRedactionCoversIdentifiersAndPaths() {
        let brief = compose(body: a2485Body())
        XCTAssertFalse(brief.contains("47706366-492B-49C9-8783-590CE77FB37C"), "UUID 未脱敏")
        XCTAssertFalse(brief.contains("fe80::"), "链路本地 IPv6 未脱敏")
        XCTAssertFalse(brief.contains("/Users/"), "用户路径未脱敏")
        // 固定系统命令路径必须保留
        XCTAssertTrue(brief.contains("/usr/bin/update_mcdp29xx"))
    }

    func testRedactionHandlesECIDFormsAndUsernames() {
        let text = """
        ECID: 0x000469023A9A801E
        ECID=469023A9A801E
        000469023A9A801E
        /Users/someone/Library/Logs/x.log
        serial: C02ABCDEFGHI
        1241358200897566
        sock 16: connected to [fe80::90b5:b8ff:fe2c:b63a%anri30]:49162
        Wrote updater output to /tmp/updater_output-47706366-492B-49C9-8783-590CE77FB37C
        """
        let redacted = DeepBriefRedaction.apply(text)
        XCTAssertFalse(redacted.contains("469023A9A801E"))
        XCTAssertFalse(redacted.contains("/Users/"))
        XCTAssertTrue(redacted.contains("ECID=<REDACTED>"))
        XCTAssertTrue(redacted.contains("<home>/Library/Logs/x.log"))
        XCTAssertTrue(redacted.contains("serial=<REDACTED>"))
        XCTAssertTrue(redacted.contains("<link-local-ipv6>"))
        XCTAssertTrue(redacted.contains("<tmp>/updater_output-<REDACTED_UUID>"))
        XCTAssertFalse(redacted.contains("fe80::"))
        XCTAssertFalse(redacted.contains("47706366-492B"))
    }

    // MARK: - 4. 跨故障夹具

    func testCrossFaultFixturesStayBoundedAndKeepTerminal() {
        let cases: [(String, [String], String)] = [
            ("nand continue", ["[00:10:00.0000-GMT]{5>7} CHECKPOINT BEGIN: FIRMWARE:[0x1308] update_madea",
                               "[00:10:01.0000-GMT]{5>7} update_NAND_firmware: CONTINUE",
                               "[00:10:02.0000-GMT]{5>7} exit status: 75",
                               "[00:12:05.0000-GMT]{5>7} CHECKPOINT FAILURE:(FAILURE:-1) FIRMWARE:[0x1308] update_madea"], "nand-continue"),
            ("sep fail", ["[00:10:00.0000-GMT]{5>7} CHECKPOINT BEGIN: FIRMWARE:[0x1302] update_sep",
                          "[00:10:30.0000-GMT]{5>7} error: Could not find device",
                          "[00:10:31.0000-GMT]{5>7} exit status: 1",
                          "[00:10:40.0000-GMT]{5>7} CHECKPOINT FAILURE:(FAILURE:-1) FIRMWARE:[0x1302] update_sep"], "sep"),
            ("pmu tcon", ["[00:10:00.0000-GMT]{5>7} CHECKPOINT BEGIN: FIRMWARE:[0x1303] update_pmu",
                          "[00:10:01.0000-GMT]{5>7} update_tcon: FAILED",
                          "[00:10:05.0000-GMT]{5>7} CHECKPOINT FAILURE:(FAILURE:-1) FIRMWARE:[0x1303] update_pmu"], "pmu"),
            ("asr io", ["[00:10:00.0000-GMT]{5>7} ASR I/O error on /dev/disk5",
                        "[00:10:05.0000-GMT]{5>7} CHECKPOINT FAILURE:(FAILURE:-1) RESTORED:[0x067B] perform_restore_installing"], "asr"),
            ("host only 4013", ["[00:10:00.0000-GMT]{5>7} host observed error 4013"], "host4013")
        ]
        for (label, body, _) in cases {
            let brief = compose(body: body)
            XCTAssertLessThanOrEqual(Data(brief.utf8).count, 32_768, label)
            XCTAssertTrue(brief.contains("最终设备结果"), label)
            XCTAssertTrue(brief.contains("helperExit"), label)
            XCTAssertFalse(brief.contains("withError:"), label)
        }
    }

    func testMultiAndTruncatedBlocksStillCompose() {
        // 多块 + 截断块：合成器只处理传入的正文，覆盖统计由调用方给出。
        let body = a2485Body(rounds: 2) + ["<…>"]
        let brief = compose(body: body)
        XCTAssertLessThanOrEqual(Data(brief.utf8).count, 32_768)
        XCTAssertTrue(brief.contains("blocks=1"))
        XCTAssertTrue(brief.contains("closure=`complete`"))
    }

    // MARK: - 5. 导出分享边界

    func testShareableExportExcludesLocalOnlyAndLabelsLevels() async throws {
        let root = FileManager.default.temporaryDirectory
            .appendingPathComponent("r6-export-\(UUID().uuidString)", isDirectory: true)
        let session = root.appendingPathComponent("session", isDirectory: true)
        try FileManager.default.createDirectory(
            at: session.appendingPathComponent("raw"), withIntermediateDirectories: true)
        try FileManager.default.createDirectory(
            at: session.appendingPathComponent("derived"), withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: root) }
        try Data("brief".utf8).write(to: session.appendingPathComponent("diagnostic_brief.md"))
        try Data("coverage".utf8).write(to: session.appendingPathComponent("coverage.txt"))
        try Data("{}".utf8).write(to: session.appendingPathComponent("session-result.json"))
        try Data("{}".utf8).write(to: session.appendingPathComponent("session.json"))
        try Data("RAW".utf8).write(to: session.appendingPathComponent("raw/device-restore-output.log"))
        try Data("DERIVED".utf8).write(to: session.appendingPathComponent("derived/diagnostic.log"))
        try Data().write(to: session.appendingPathComponent("LogData.bin"))

        let out = root.appendingPathComponent("out", isDirectory: true)
        try FileManager.default.createDirectory(at: out, withIntermediateDirectories: true)
        let shareable = try DeepRestoreEvidenceExporter.exportShareableSummary(
            session: session, to: out, folderName: "share")
        XCTAssertFalse(FileManager.default.fileExists(
            atPath: shareable.appendingPathComponent("raw/device-restore-output.log").path))
        XCTAssertFalse(FileManager.default.fileExists(
            atPath: shareable.appendingPathComponent("derived/diagnostic.log").path))
        let manifest = try String(
            contentsOf: shareable.appendingPathComponent("MANIFEST.json"), encoding: .utf8)
        XCTAssertTrue(manifest.contains("\"includesRawDeviceLogs\" : false"))
        XCTAssertTrue(manifest.contains("fileSharingLevels"))
        XCTAssertTrue(manifest.contains("\"product\""))
        XCTAssertFalse(manifest.contains("RAW"))

        // 全量导出：只保留一份权威 raw + 记录 helper 映射与级别
        let full = try await DeepRestoreEvidenceExporter.exportFolder(
            session: session, to: out, folderName: "full")
        XCTAssertTrue(FileManager.default.fileExists(
            atPath: full.appendingPathComponent("raw/device-restore-output.log").path))
        XCTAssertFalse(FileManager.default.fileExists(
            atPath: full.appendingPathComponent("helper/device-restore-output.log").path))
        XCTAssertFalse(FileManager.default.fileExists(
            atPath: full.appendingPathComponent("LogData.bin").path), "0 字节文件不导出")
        let fullManifest = try String(
            contentsOf: full.appendingPathComponent("MANIFEST.json"), encoding: .utf8)
        XCTAssertTrue(fullManifest.contains("local-only"))
        XCTAssertTrue(fullManifest.contains("helperRawLogMapping"))
        XCTAssertTrue(fullManifest.contains("LogData.bin: 0 bytes"))
    }

    // MARK: - 6. 实机产物离线回放（只读；不把日志放进仓库）

    func testReplayRealArtifactWhenProvided() throws {
        guard let dir = ProcessInfo.processInfo.environment["MRA_DEEP_BRIEF_REPLAY_DIR"],
              !dir.isEmpty else {
            throw XCTSkip("MRA_DEEP_BRIEF_REPLAY_DIR 未设置：跳过实机产物回放")
        }
        let raw = URL(fileURLWithPath: dir).appendingPathComponent("raw/device-restore-output.log")
        let text = try String(contentsOf: raw, encoding: .utf8)
        let parsed = DeviceRestoreOutputParser.parse(data: Data(text.utf8))
        let block = try XCTUnwrap(parsed.blocks.first)
        let lines = text.split(separator: "\n", omittingEmptySubsequences: false)
        let body = lines[block.startLine..<(block.endLine ?? lines.count) - 1]
            .joined(separator: "\n")
        let brief = DeepBriefComposer.compose(
            blockText: body,
            startLine: block.startLine,
            session: .init(
                startedAt: Date(timeIntervalSince1970: 1_800_000_000),
                finishedAt: Date(timeIntervalSince1970: 1_800_000_293),
                fingerprint: nil, ipswName: nil, model: nil, cpid: nil, bdid: nil,
                deviceResult: "failure", helperExit: 3),
            updaterTextPresent: body.localizedCaseInsensitiveContains("update_mcdp29xx"),
            blockBytes: block.bodyByteCount,
            blockLines: block.bodyLineCount,
            blockCount: parsed.blockCount,
            closure: block.closure.rawValue,
            hostCheckpoint: nil)
        let bytes = Data(brief.utf8).count
        print("R6_REPLAY_BRIEF_BYTES=\(bytes)")
        print("R6_REPLAY_BLOCK_BYTES=\(block.bodyByteCount) LINES=\(block.bodyLineCount)")
        XCTAssertLessThanOrEqual(bytes, 32_768)
        XCTAssertTrue(brief.contains("Could not find device"))
        XCTAssertTrue(brief.contains("exit status: 1"))
        XCTAssertTrue(brief.contains("RamrodErrorDomain"))
        XCTAssertFalse(brief.contains("fe80::"))
        XCTAssertFalse(brief.contains("/tmp/updater_output-"))
    }
}

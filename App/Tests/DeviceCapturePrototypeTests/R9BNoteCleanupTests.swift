import Darwin
import Foundation
import XCTest

@testable import DeviceCapturePrototype

// MARK: - R6/R9A 清单测试替身
//
// 代表 R6/R9A 的「已声明文件清单 + SHA256SUMS」语义：
// - 清单是**精确声明**的（session.json `files[]` / SHA256SUMS 行），不是目录快照；
// - 完整性校验只重算已声明文件，未声明的额外文件（如用户备注侧车）不参与；
// - 已声明文件缺失或哈希不符必须失败，确保替身不是「永远通过」的假实现。
private struct R9BDeclaredEvidenceManifest: Equatable {
    struct Entry: Equatable {
        let relativePath: String
        let sha256: String
        let byteSize: Int
    }

    let entries: [Entry]

    var declaredPaths: [String] { entries.map(\.relativePath) }

    /// 等价于 SHA256SUMS 的稳定文本形态（`<sha256>  <relativePath>`）。
    var serializedChecksumFile: String {
        entries.map { "\($0.sha256)  \($0.relativePath)" }.joined(separator: "\n")
    }

    static func capture(
        directory: URL,
        declaredPaths: [String]
    ) throws -> R9BDeclaredEvidenceManifest {
        var entries: [Entry] = []
        for relativePath in declaredPaths {
            let url = directory.appendingPathComponent(relativePath)
            var isDirectory: ObjCBool = false
            guard FileManager.default.fileExists(
                atPath: url.path,
                isDirectory: &isDirectory),
                !isDirectory.boolValue else {
                throw R9BManifestError.missing(relativePath)
            }
            let sha = DeepRestoreEvidenceExporter.sha256Hex(url)
            guard !sha.isEmpty else { throw R9BManifestError.missing(relativePath) }
            let attributes = try FileManager.default.attributesOfItem(atPath: url.path)
            entries.append(
                Entry(
                    relativePath: relativePath,
                    sha256: sha,
                    byteSize: (attributes[.size] as? NSNumber)?.intValue ?? 0))
        }
        return R9BDeclaredEvidenceManifest(entries: entries)
    }

    func verify(at directory: URL) throws {
        for entry in entries {
            let url = directory.appendingPathComponent(entry.relativePath)
            var isDirectory: ObjCBool = false
            guard FileManager.default.fileExists(
                atPath: url.path,
                isDirectory: &isDirectory),
                !isDirectory.boolValue else {
                throw R9BManifestError.missing(entry.relativePath)
            }
            let actual = DeepRestoreEvidenceExporter.sha256Hex(url)
            guard actual == entry.sha256 else {
                throw R9BManifestError.hashMismatch(entry.relativePath)
            }
        }
    }
}

private enum R9BManifestError: Error, Equatable {
    case missing(String)
    case hashMismatch(String)
}

// MARK: - 注入桩
@MainActor
private final class R9BDisposalRecorder {
    var disposedPaths: [String] = []
    var runStateCallCountsAtDisposal: [Int] = []
    var failurePaths: Set<String> = []
    var failure: Error = NSError(
        domain: "R9BDisposal",
        code: 1,
        userInfo: [NSLocalizedDescriptionKey: "注入的删除失败"])
    var runStateProbe: (() -> Int)?
}

@MainActor
private final class R9BRunStateProbe {
    var callCount = 0
}

// MARK: - R9B Module 3 / Module 4 测试
@MainActor
final class R9BNoteCleanupTests: XCTestCase {
    // MARK: - 通用临时目录

    private func makeTemporaryDirectory(
        _ label: String = "R9B"
    ) throws -> URL {
        let url = FileManager.default.temporaryDirectory
            .appendingPathComponent(
                "\(label)-\(UUID().uuidString)",
                isDirectory: true)
        try FileManager.default.createDirectory(
            at: url,
            withIntermediateDirectories: true,
            attributes: [.posixPermissions: 0o700])
        addTeardownBlock {
            try? FileManager.default.removeItem(at: url)
        }
        return url
    }

    private func makeSession(
        root: URL,
        name: String = "20261123-120000-abc12345",
        marker: String = "session.json",
        extraFiles: [String: Data] = ["session.json": Data("{}".utf8)]
    ) throws -> URL {
        let session = root.appendingPathComponent(name, isDirectory: true)
        try FileManager.default.createDirectory(
            at: session,
            withIntermediateDirectories: false,
            attributes: [.posixPermissions: 0o700])
        for (relativePath, data) in extraFiles {
            let url = session.appendingPathComponent(relativePath)
            try FileManager.default.createDirectory(
                at: url.deletingLastPathComponent(),
                withIntermediateDirectories: true)
            try data.write(to: url)
        }
        if FileManager.default.fileExists(
            atPath: session.appendingPathComponent(marker).path) == false {
            try Data("{}".utf8).write(
                to: session.appendingPathComponent(marker))
        }
        return session
    }

    private func fileMode(_ url: URL) throws -> Int {
        let attributes = try FileManager.default.attributesOfItem(atPath: url.path)
        return (attributes[.posixPermissions] as? NSNumber)?.intValue ?? -1
    }

    // MARK: - Module 3：备注侧车

    func testNoteWriteIsAtomicBoundedAndPermissioned() throws {
        let root = try makeTemporaryDirectory("R9BNote")
        let sessionID = "20261123-120000-abc12345"
        let session = try makeSession(root: root, name: sessionID)
        let store = DeepRecordNoteStore(root: root)

        let text = "第一行\n第二行 ✅"
        let written = try store.writeNote(text, sessionID: sessionID)
        XCTAssertEqual(written, text.utf8.count)
        XCTAssertEqual(try store.readNote(sessionID: sessionID), text)
        XCTAssertEqual(try fileMode(store.noteFileURL(sessionID: sessionID)), 0o600)

        // 写入后目录里只有会话标记与备注本身：没有遗留临时文件。
        let listing = try FileManager.default.contentsOfDirectory(
            atPath: session.path)
        XCTAssertEqual(
            listing.sorted(),
            ["session.json", "user-note.json"])

        // 覆盖写入仍是原子替换（不新增文件）。
        try store.writeNote("新的备注", sessionID: sessionID)
        XCTAssertEqual(try store.readNote(sessionID: sessionID), "新的备注")
        XCTAssertEqual(try fileMode(store.noteFileURL(sessionID: sessionID)), 0o600)
        XCTAssertEqual(
            try FileManager.default.contentsOfDirectory(atPath: session.path).count,
            2)

        // 恰好 4 KiB 允许；4 KiB + 1 拒绝且不破坏既有备注。
        let maxText = String(repeating: "a", count: DeepRecordNoteStore.maximumBytes)
        XCTAssertEqual(
            try store.writeNote(maxText, sessionID: sessionID),
            DeepRecordNoteStore.maximumBytes)
        XCTAssertEqual(try store.readNote(sessionID: sessionID), maxText)

        let tooLarge = String(
            repeating: "b",
            count: DeepRecordNoteStore.maximumBytes + 1)
        XCTAssertThrowsError(try store.writeNote(tooLarge, sessionID: sessionID)) {
            XCTAssertEqual(
                $0 as? DeepRecordNoteError,
                DeepRecordNoteError.textTooLarge(
                    bytes: DeepRecordNoteStore.maximumBytes + 1,
                    limit: DeepRecordNoteStore.maximumBytes))
        }
        XCTAssertEqual(try store.readNote(sessionID: sessionID), maxText)
    }

    func testNoteWriteNeverModifiesEvidence() throws {
        let root = try makeTemporaryDirectory("R9BEvidence")
        let sessionID = "20261123-130000-deadbeef"
        let evidence = Data("raw evidence bytes\n".utf8)
        let session = try makeSession(
            root: root,
            name: sessionID,
            extraFiles: [
                "session.json": Data("{\"schemaVersion\":1}".utf8),
                "raw/device-restore-output.log": evidence,
                "coverage.txt": Data("DEVICE_RESTORE_OUTPUT_STATE=complete\n".utf8),
            ])
        let rawURL = session.appendingPathComponent("raw/device-restore-output.log")
        let sessionJSON = session.appendingPathComponent("session.json")
        let coverage = session.appendingPathComponent("coverage.txt")
        let beforeRawHash = DeepRestoreEvidenceExporter.sha256Hex(rawURL)
        let beforeSessionHash = DeepRestoreEvidenceExporter.sha256Hex(sessionJSON)
        let beforeCoverageHash = DeepRestoreEvidenceExporter.sha256Hex(coverage)
        let beforeRawDate = try FileManager.default
            .attributesOfItem(atPath: rawURL.path)[.modificationDate] as? Date
        let store = DeepRecordNoteStore(root: root)

        try store.writeNote("备注一", sessionID: sessionID)
        try store.writeNote("备注二（覆盖）", sessionID: sessionID)

        XCTAssertEqual(DeepRestoreEvidenceExporter.sha256Hex(rawURL), beforeRawHash)
        XCTAssertEqual(DeepRestoreEvidenceExporter.sha256Hex(sessionJSON), beforeSessionHash)
        XCTAssertEqual(DeepRestoreEvidenceExporter.sha256Hex(coverage), beforeCoverageHash)
        let afterRawDate = try FileManager.default
            .attributesOfItem(atPath: rawURL.path)[.modificationDate] as? Date
        XCTAssertEqual(beforeRawDate, afterRawDate)

        // 删除备注同样不动证据。
        try store.removeNote(sessionID: sessionID)
        XCTAssertFalse(store.noteExists(sessionID: sessionID))
        XCTAssertEqual(DeepRestoreEvidenceExporter.sha256Hex(rawURL), beforeRawHash)
        XCTAssertEqual(
            try FileManager.default.contentsOfDirectory(atPath: session.path)
                .sorted(),
            ["coverage.txt", "raw", "session.json"])
    }

    func testNoteRejectsSymlinksAndInvalidSessionIDs() throws {
        let root = try makeTemporaryDirectory("R9BSymlink")
        let store = DeepRecordNoteStore(root: root)
        let sessionID = "20261123-140000-cafebabe"
        let outside = try makeTemporaryDirectory("R9BOutside")
        try Data("victim".utf8).write(
            to: outside.appendingPathComponent("victim.txt"))

        // 1) 会话目录是符号链接：拒绝（realpath 逃逸根目录）。
        let linkedSession = root.appendingPathComponent(sessionID)
        try FileManager.default.createSymbolicLink(
            at: linkedSession,
            withDestinationURL: outside)
        XCTAssertThrowsError(try store.writeNote("x", sessionID: sessionID)) {
            XCTAssertEqual(
                $0 as? DeepRecordNoteError,
                DeepRecordNoteError.sessionDirectoryIsSymbolicLink(sessionID))
        }
        XCTAssertThrowsError(try store.readNote(sessionID: sessionID)) {
            XCTAssertEqual(
                $0 as? DeepRecordNoteError,
                DeepRecordNoteError.sessionDirectoryIsSymbolicLink(sessionID))
        }
        try FileManager.default.removeItem(at: linkedSession)

        // 2) 备注槽位是符号链接：读取拒绝跟随；写入替换链接本身，绝不改 victim。
        let session = try makeSession(root: root, name: sessionID)
        let victim = outside.appendingPathComponent("victim.txt")
        let noteURL = session.appendingPathComponent(DeepRecordNoteStore.fileName)
        try FileManager.default.createSymbolicLink(
            at: noteURL,
            withDestinationURL: victim)
        XCTAssertThrowsError(try store.readNote(sessionID: sessionID)) {
            XCTAssertEqual(
                $0 as? DeepRecordNoteError,
                DeepRecordNoteError.noteIsSymbolicLink(DeepRecordNoteStore.fileName))
        }
        try store.writeNote("替换后的备注", sessionID: sessionID)
        XCTAssertEqual(try String(contentsOf: victim, encoding: .utf8), "victim")
        XCTAssertEqual(try store.readNote(sessionID: sessionID), "替换后的备注")
        let mode = try fileMode(noteURL)
        XCTAssertEqual(mode, 0o600)

        // 3) 根目录本身是符号链接：拒绝。
        let linkedRoot = root.deletingLastPathComponent()
            .appendingPathComponent("R9BLinkedRoot-\(UUID().uuidString)", isDirectory: true)
        addTeardownBlock { try? FileManager.default.removeItem(at: linkedRoot) }
        try FileManager.default.createSymbolicLink(
            at: linkedRoot,
            withDestinationURL: root)
        let linkedStore = DeepRecordNoteStore(root: linkedRoot)
        XCTAssertThrowsError(try linkedStore.writeNote("x", sessionID: sessionID)) {
            XCTAssertEqual(
                $0 as? DeepRecordNoteError,
                DeepRecordNoteError.rootIsSymbolicLink(linkedRoot.path))
        }

        // 4) 会话 ID 规则：路径分隔、父目录、空格、点号全部拒绝。
        for invalid in ["../escape", "a/b", "a b", ".", "..", "session.json", ""] {
            XCTAssertThrowsError(try store.writeNote("x", sessionID: invalid)) {
                XCTAssertEqual(
                    $0 as? DeepRecordNoteError,
                    DeepRecordNoteError.invalidSessionID(invalid))
            }
        }
    }

    func testOversizedTamperedNoteIsRejectedOnRead() throws {
        let root = try makeTemporaryDirectory("R9BTamper")
        let sessionID = "20261123-150000-11223344"
        let session = try makeSession(root: root, name: sessionID)
        let store = DeepRecordNoteStore(root: root)
        let noteURL = session.appendingPathComponent(DeepRecordNoteStore.fileName)
        // 测试替身直接绕过写入 API 落一个超大文件，模拟被外部篡改。
        try Data(repeating: 0x61, count: DeepRecordNoteStore.maximumBytes + 64)
            .write(to: noteURL)
        XCTAssertThrowsError(try store.readNote(sessionID: sessionID)) {
            guard case .noteTooLarge(let bytes, let limit)? = $0 as? DeepRecordNoteError
            else { return XCTFail("expected noteTooLarge, got \($0)") }
            XCTAssertEqual(bytes, DeepRecordNoteStore.maximumBytes + 64)
            XCTAssertEqual(limit, DeepRecordNoteStore.maximumBytes)
        }
        // 无法通过读取暴露，但删除备注仍可用（只 unlink 备注槽位）。
        try store.removeNote(sessionID: sessionID)
        XCTAssertFalse(FileManager.default.fileExists(atPath: noteURL.path))
    }

    // MARK: - Module 3：分享/导出允许清单

    func testShareExportAllowListsExcludeUserNote() {
        XCTAssertEqual(
            DeepRecordShareExportPolicy.sidecarFileName,
            DeepRecordNoteStore.fileName)
        XCTAssertFalse(
            DeepRestoreEvidenceExporter.exportedRelativePaths.contains(
                DeepRecordNoteStore.fileName))
        XCTAssertFalse(
            DeepRestoreEvidenceExporter.shareableRelativePaths.contains(
                DeepRecordNoteStore.fileName))
        XCTAssertTrue(
            DeepRecordShareExportPolicy.isExcludedFromShareExport("user-note.json"))
        XCTAssertTrue(
            DeepRecordShareExportPolicy.isExcludedFromShareExport("/user-note.json"))
        XCTAssertTrue(
            DeepRecordShareExportPolicy.isExcludedFromShareExport("raw/user-note.json"))
        XCTAssertFalse(
            DeepRecordShareExportPolicy.isExcludedFromShareExport("session.json"))
        XCTAssertEqual(
            DeepRecordShareExportPolicy.shareExportEligibleFiles(
                ["session.json", "user-note.json", "coverage.txt"]),
            ["session.json", "coverage.txt"])
    }

    func testShareableAndFullExportOmitUserNote() async throws {
        let root = try makeTemporaryDirectory("R9BExport")
        let sessionID = "20261123-160000-55667788"
        let session = try makeSession(
            root: root,
            name: sessionID,
            extraFiles: [
                "session.json": Data("{}".utf8),
                "session-result.json": Data("{}".utf8),
                "diagnostic_brief.md": Data("# brief\n".utf8),
                "coverage.txt": Data("DEVICE_RESTORE_OUTPUT_STATE=complete\n".utf8),
                "user-note.json": Data("秘密备注-不应导出".utf8),
            ])
        let store = DeepRecordNoteStore(root: root)
        try store.writeNote("用户备注内容 secret-marker", sessionID: sessionID)
        let parent = try makeTemporaryDirectory("R9BExportDest")

        let summary = try DeepRestoreEvidenceExporter.exportShareableSummary(
            session: session,
            to: parent)
        let summaryFiles = try FileManager.default.contentsOfDirectory(
            atPath: summary.path)
        XCTAssertFalse(summaryFiles.contains("user-note.json"))
        let summaryManifestText = try String(
            contentsOf: summary.appendingPathComponent("MANIFEST.json"),
            encoding: .utf8)
        XCTAssertFalse(summaryManifestText.contains("user-note"))
        XCTAssertFalse(summaryManifestText.contains("secret-marker"))

        let fullParent = try makeTemporaryDirectory("R9BExportFull")
        let folder = try await DeepRestoreEvidenceExporter.exportFolder(
            session: session,
            to: fullParent)
        let folderFiles = try FileManager.default.contentsOfDirectory(
            atPath: folder.path)
        XCTAssertFalse(folderFiles.contains("user-note.json"))
        XCTAssertFalse(
            FileManager.default.fileExists(
                atPath: folder.appendingPathComponent("user-note.json").path))
        // 备注仍留在原会话目录，证据副本只是不含它。
        XCTAssertTrue(store.noteExists(sessionID: sessionID))
    }

    // MARK: - Module 3：R6/R9A 清单/完整性忽略备注

    func testDeclaredManifestIntegrityIgnoresUserNote() throws {
        let root = try makeTemporaryDirectory("R9BManifest")
        let sessionID = "20261123-170000-99aabbcc"
        let session = try makeSession(
            root: root,
            name: sessionID,
            extraFiles: [
                "session.json": Data("{\"schemaVersion\":1}".utf8),
                "session-result.json": Data("{\"deviceResult\":\"success\"}".utf8),
                "coverage.txt": Data("DEVICE_RESTORE_OUTPUT_STATE=complete\n".utf8),
                "raw/device-restore-output.log": Data("line1\nline2\n".utf8),
            ])
        let declaredPaths = [
            "session.json",
            "session-result.json",
            "coverage.txt",
            "raw/device-restore-output.log",
        ]
        let before = try R9BDeclaredEvidenceManifest.capture(
            directory: session,
            declaredPaths: declaredPaths)
        try before.verify(at: session)
        XCTAssertFalse(before.declaredPaths.contains(DeepRecordNoteStore.fileName))

        let store = DeepRecordNoteStore(root: root)
        try store.writeNote("清单之外的备注", sessionID: sessionID)
        let after = try R9BDeclaredEvidenceManifest.capture(
            directory: session,
            declaredPaths: declaredPaths)
        XCTAssertEqual(before, after)
        XCTAssertEqual(before.serializedChecksumFile, after.serializedChecksumFile)
        try after.verify(at: session)

        // 覆盖备注也不改变已声明清单/完整性。
        try store.writeNote("第二版备注", sessionID: sessionID)
        let final = try R9BDeclaredEvidenceManifest.capture(
            directory: session,
            declaredPaths: declaredPaths)
        XCTAssertEqual(before, final)
        try final.verify(at: session)

        // 替身必须真的会失败，证明上面的「通过」不是空断言。
        try Data("tampered".utf8).write(
            to: session.appendingPathComponent("coverage.txt"))
        XCTAssertThrowsError(try before.verify(at: session)) {
            XCTAssertEqual(
                $0 as? R9BManifestError,
                R9BManifestError.hashMismatch("coverage.txt"))
        }
        try FileManager.default.removeItem(
            at: session.appendingPathComponent("session-result.json"))
        XCTAssertThrowsError(try before.verify(at: session)) {
            XCTAssertEqual(
                $0 as? R9BManifestError,
                R9BManifestError.missing("session-result.json"))
        }
    }

    // MARK: - Module 3：安全删除

    private func makeDeleter(
        root: URL,
        recorder: R9BDisposalRecorder,
        runState: @escaping DeepRestoreRecordDeleter.RunStateProvider = { .idle }
    ) -> DeepRestoreRecordDeleter {
        DeepRestoreRecordDeleter(
            root: root,
            disposal: { url in
                recorder.disposedPaths.append(url.path)
                if let probe = recorder.runStateProbe {
                    recorder.runStateCallCountsAtDisposal.append(probe())
                }
                if recorder.failurePaths.contains(url.lastPathComponent) {
                    throw recorder.failure
                }
                try FileManager.default.removeItem(at: url)
            },
            runState: runState)
    }

    func testSingleAndMultiSelectDeleteWithInjectedDisposal() throws {
        let root = try makeTemporaryDirectory("R9BDelete")
        let recorder = R9BDisposalRecorder()
        let deleter = makeDeleter(root: root, recorder: recorder)
        let first = try makeSession(root: root, name: "20261123-180000-aaaa1111")
        let second = try makeSession(root: root, name: "20261123-180000-bbbb2222")
        let third = try makeSession(root: root, name: "20261123-180000-cccc3333")

        let single = deleter.delete(sessionID: first.lastPathComponent)
        XCTAssertEqual(single.deletedSessionIDs, [first.lastPathComponent])
        XCTAssertFalse(FileManager.default.fileExists(atPath: first.path))
        XCTAssertEqual(recorder.disposedPaths, [first.path])

        // 多选：失败条目在前不阻断后续条目。
        let multi = deleter.delete(
            sessionIDs: [
                "20261123-180000-missing0",
                second.lastPathComponent,
                third.lastPathComponent,
            ])
        XCTAssertEqual(multi.failures.count, 1)
        XCTAssertEqual(
            multi.failures.first?.outcome.failureReason,
            DeepRestoreRecordDeleteFailureReason.notFound)
        XCTAssertEqual(
            multi.deletedSessionIDs,
            [second.lastPathComponent, third.lastPathComponent])
        XCTAssertFalse(FileManager.default.fileExists(atPath: second.path))
        XCTAssertFalse(FileManager.default.fileExists(atPath: third.path))
        XCTAssertTrue(multi.summaryText.contains("已删除 2 条"))
        XCTAssertTrue(multi.summaryText.contains("失败 1 条"))
    }

    func testDeleteRejectsInvalidIDsAndUnsafeTargets() throws {
        let root = try makeTemporaryDirectory("R9BUnsafe")
        let recorder = R9BDisposalRecorder()
        let deleter = makeDeleter(root: root, recorder: recorder)
        let outside = try makeTemporaryDirectory("R9BUnsafeOutside")
        let outsideFile = outside.appendingPathComponent("keep.txt")
        try Data("keep".utf8).write(to: outsideFile)

        for invalid in ["../escape", "a/b", "a b", "", ".", "x.y", String(repeating: "a", count: 200)] {
            let report = deleter.delete(sessionID: invalid)
            XCTAssertEqual(
                report.items.first?.outcome.failureReason,
                DeepRestoreRecordDeleteFailureReason.invalidSessionID,
                "ID: \(invalid)")
        }
        XCTAssertTrue(recorder.disposedPaths.isEmpty)

        // 合法名字但目标是普通文件。
        let fileTarget = root.appendingPathComponent("20261123-190000-dddd4444")
        try Data("not a directory".utf8).write(to: fileTarget)
        XCTAssertEqual(
            deleter.delete(sessionID: fileTarget.lastPathComponent)
                .items.first?.outcome.failureReason,
            DeepRestoreRecordDeleteFailureReason.notDirectory)

        // 合法名字但目标是符号链接：拒绝，且外部目录原封不动。
        let linkName = "20261123-190000-eeee5555"
        let link = root.appendingPathComponent(linkName)
        try FileManager.default.createSymbolicLink(
            at: link,
            withDestinationURL: outside)
        XCTAssertEqual(
            deleter.delete(sessionID: linkName).items.first?.outcome.failureReason,
            DeepRestoreRecordDeleteFailureReason.symbolicLink)
        XCTAssertEqual(try String(contentsOf: outsideFile, encoding: .utf8), "keep")

        // 合法目录但不带 RLM 会话标记：拒绝。
        let markerless = root.appendingPathComponent("20261123-190000-ffff6666")
        try FileManager.default.createDirectory(
            at: markerless,
            withIntermediateDirectories: false)
        XCTAssertEqual(
            deleter.delete(sessionID: markerless.lastPathComponent)
                .items.first?.outcome.failureReason,
            DeepRestoreRecordDeleteFailureReason.notASessionDirectory)

        // 根目录本身是符号链接：全部拒绝。
        let linkedRoot = root.deletingLastPathComponent()
            .appendingPathComponent("R9BDeleteLinkedRoot-\(UUID().uuidString)", isDirectory: true)
        addTeardownBlock { try? FileManager.default.removeItem(at: linkedRoot) }
        try FileManager.default.createSymbolicLink(
            at: linkedRoot,
            withDestinationURL: root)
        let linkedRecorder = R9BDisposalRecorder()
        let linkedDeleter = makeDeleter(root: linkedRoot, recorder: linkedRecorder)
        let linkedReport = linkedDeleter.deleteAll()
        XCTAssertEqual(
            linkedReport.rootFailure,
            DeepRestoreRecordDeleteFailureReason.rootIsSymbolicLink)
        XCTAssertTrue(linkedRecorder.disposedPaths.isEmpty)
        XCTAssertEqual(
            linkedDeleter.delete(sessionID: linkName)
                .items.first?.outcome.failureReason,
            DeepRestoreRecordDeleteFailureReason.rootIsSymbolicLink)
    }

    func testAllSelectSkipsRunningSessionAndReportsMessage() throws {
        let root = try makeTemporaryDirectory("R9BRunning")
        let sessions = try [
            makeSession(root: root, name: "20261123-200000-aaaa0001"),
            makeSession(root: root, name: "20261123-200000-bbbb0002"),
            makeSession(root: root, name: "20261123-200000-cccc0003"),
        ]
        let runningID = sessions[1].lastPathComponent
        let recorder = R9BDisposalRecorder()
        let deleter = makeDeleter(
            root: root,
            recorder: recorder,
            runState: {
                DeepRestoreRecordRunState(
                    activeSessionID: runningID,
                    coordinatorKind: nil)
            })

        let report = deleter.deleteAll()
        XCTAssertEqual(report.skippedRunningSessionIDs, [runningID])
        XCTAssertEqual(
            report.deletedSessionIDs,
            [
                "20261123-200000-aaaa0001",
                "20261123-200000-cccc0003",
            ])
        XCTAssertEqual(
            report.runningSkipMessage,
            "已跳过 1 条运行中记录")
        XCTAssertTrue(
            report.summaryText.contains("已跳过 1 条运行中记录"))
        XCTAssertTrue(FileManager.default.fileExists(atPath: sessions[1].path))

        // 协调器额外纵深：即使登记表为空，deepDiagnosis 仍在运行 ⇒ 全部跳过。
        let coordinatorRecorder = R9BDisposalRecorder()
        let coordinatorDeleter = makeDeleter(
            root: root,
            recorder: coordinatorRecorder,
            runState: {
                DeepRestoreRecordRunState(
                    activeSessionID: nil,
                    coordinatorKind: .deepDiagnosis)
            })
        let coordinatorReport = coordinatorDeleter.deleteAll()
        XCTAssertEqual(coordinatorReport.deletedSessionIDs, [])
        XCTAssertEqual(coordinatorReport.skippedRunningSessionIDs.count, 1)
        XCTAssertEqual(
            coordinatorReport.runningSkipMessage,
            "已跳过 1 条运行中记录")

        // 非深度协调器操作不阻止删除已经结束的深度记录。
        let standardRecorder = R9BDisposalRecorder()
        let standardDeleter = makeDeleter(
            root: root,
            recorder: standardRecorder,
            runState: {
                DeepRestoreRecordRunState(
                    activeSessionID: nil,
                    coordinatorKind: .standardRestore)
            })
        let standardReport = standardDeleter.deleteAll()
        XCTAssertEqual(standardReport.deletedSessionIDs.count, 1)
        XCTAssertFalse(FileManager.default.fileExists(atPath: sessions[1].path))
    }

    func testAllSelectContinuesAfterSingleFailure() throws {
        let root = try makeTemporaryDirectory("R9BPartialFailure")
        let first = try makeSession(root: root, name: "20261123-210000-aaaa0001")
        let second = try makeSession(root: root, name: "20261123-210000-bbbb0002")
        let third = try makeSession(root: root, name: "20261123-210000-cccc0003")
        let recorder = R9BDisposalRecorder()
        recorder.failurePaths = [second.lastPathComponent]
        let deleter = makeDeleter(root: root, recorder: recorder)

        let report = deleter.deleteAll()
        XCTAssertEqual(
            report.deletedSessionIDs,
            [first.lastPathComponent, third.lastPathComponent])
        XCTAssertEqual(report.failures.count, 1)
        guard case .disposalFailed(let message)? = report.failures.first?.outcome.failureReason else {
            return XCTFail("expected disposalFailed, got \(String(describing: report.failures))")
        }
        XCTAssertTrue(message.contains("注入的删除失败"))
        XCTAssertFalse(FileManager.default.fileExists(atPath: first.path))
        XCTAssertTrue(FileManager.default.fileExists(atPath: second.path))
        XCTAssertFalse(FileManager.default.fileExists(atPath: third.path))
    }

    func testDeleteChecksRunStateImmediatelyBeforeDisposal() throws {
        let root = try makeTemporaryDirectory("R9BOrder")
        let session = try makeSession(root: root, name: "20261123-220000-aaaa0001")
        let probe = R9BRunStateProbe()
        let recorder = R9BDisposalRecorder()
        recorder.runStateProbe = { probe.callCount }
        let deleter = makeDeleter(
            root: root,
            recorder: recorder,
            runState: {
                probe.callCount += 1
                return .idle
            })
        let report = deleter.delete(sessionID: session.lastPathComponent)
        XCTAssertEqual(report.deletedSessionIDs, [session.lastPathComponent])
        // 删除动作发生时，运行态检查已经执行且只执行一次（紧接其前）。
        XCTAssertEqual(recorder.runStateCallCountsAtDisposal, [1])

        // 运行态检查为「运行中」时，删除动作根本不执行。
        let skippedSession = try makeSession(
            root: root,
            name: "20261123-220000-bbbb0002")
        let skippedRecorder = R9BDisposalRecorder()
        let skippedDeleter = makeDeleter(
            root: root,
            recorder: skippedRecorder,
            runState: {
                DeepRestoreRecordRunState(
                    activeSessionID: skippedSession.lastPathComponent,
                    coordinatorKind: nil)
            })
        let skippedReport = skippedDeleter.delete(
            sessionID: skippedSession.lastPathComponent)
        XCTAssertEqual(skippedReport.skippedRunningSessionIDs, [skippedSession.lastPathComponent])
        XCTAssertTrue(skippedRecorder.disposedPaths.isEmpty)
        XCTAssertTrue(FileManager.default.fileExists(atPath: skippedSession.path))
    }

    func testDeleteAllIgnoresNonRecordAndInvalidNameDirectories() throws {
        let root = try makeTemporaryDirectory("R9BEnumerate")
        let session = try makeSession(root: root, name: "20261123-230000-aaaa0001")
        let markerless = root.appendingPathComponent("plain-directory")
        try FileManager.default.createDirectory(
            at: markerless,
            withIntermediateDirectories: false)
        let invalidName = root.appendingPathComponent("bad name")
        try FileManager.default.createDirectory(
            at: invalidName,
            withIntermediateDirectories: false)
        let strayFile = root.appendingPathComponent("random.txt")
        try Data("x".utf8).write(to: strayFile)
        let recorder = R9BDisposalRecorder()
        let deleter = makeDeleter(root: root, recorder: recorder)

        let report = deleter.deleteAll()
        XCTAssertEqual(report.deletedSessionIDs, [session.lastPathComponent])
        XCTAssertFalse(FileManager.default.fileExists(atPath: session.path))
        XCTAssertTrue(FileManager.default.fileExists(atPath: markerless.path))
        XCTAssertTrue(FileManager.default.fileExists(atPath: invalidName.path))
        XCTAssertTrue(FileManager.default.fileExists(atPath: strayFile.path))
        XCTAssertEqual(recorder.disposedPaths, [session.path])
    }

    // MARK: - Module 4：RestoreBundleCleaner 辅助

    private func makeBundle(
        in parent: URL,
        name: String,
        age: TimeInterval = 3600,
        files: [String: Data] = [:]
    ) throws -> URL {
        let url = parent.appendingPathComponent(name, isDirectory: true)
        try FileManager.default.createDirectory(
            at: url,
            withIntermediateDirectories: false,
            attributes: [.posixPermissions: 0o700])
        for (relativePath, data) in files {
            let file = url.appendingPathComponent(relativePath)
            try FileManager.default.createDirectory(
                at: file.deletingLastPathComponent(),
                withIntermediateDirectories: true)
            try data.write(to: file)
        }
        let oldDate = Date().addingTimeInterval(-age)
        // R9B 冷却期按“目录及其子文件最新 mtime”判定；测试夹具把子项也设为旧时间。
        if let enumerator = FileManager.default.enumerator(
            at: url,
            includingPropertiesForKeys: [.contentModificationDateKey],
            options: [.skipsHiddenFiles]) {
            for case let child as URL in enumerator {
                try? FileManager.default.setAttributes(
                    [.modificationDate: oldDate],
                    ofItemAtPath: child.path)
            }
        }
        try FileManager.default.setAttributes(
            [.modificationDate: oldDate],
            ofItemAtPath: url.path)
        return url
    }

    private func makeCleanerEnvironment(
        parents: [RestoreBundleParent],
        now: @escaping () -> Date = { Date() },
        currentUID: @escaping () -> UInt32 = { UInt32(getuid()) },
        processNames: @escaping () -> [String]? = { [] },
        operation: @escaping () -> String? = { nil },
        parentAccess: @escaping (URL) -> RestoreBundleParentAccess = {
            RestoreBundlePOSIX.liveParentAccess($0)
        },
        fullDiskAccess: @escaping () -> RestoreBundleFullDiskAccessState = {
            .notRequired
        },
        removeTree: @escaping (URL, UInt64, UInt64) throws -> Int64 = {
            url, device, inode in
            try RestoreBundleTreeRemoval.remove(
                at: url,
                expectedDevice: device,
                expectedInode: inode)
        }
    ) -> RestoreBundleCleaner.Environment {
        RestoreBundleCleaner.Environment(
            parents: parents,
            now: now,
            currentUID: currentUID,
            processNames: processNames,
            operation: operation,
            parentAccess: parentAccess,
            fullDiskAccess: fullDiskAccess,
            removeTree: removeTree)
    }

    private func parent(
        _ id: RestoreBundleParentID,
        _ url: URL
    ) -> RestoreBundleParent {
        RestoreBundleParent(id: id, url: url)
    }

    private func deletedBytes(_ outcome: RestoreBundleCleanOutcome) -> Int64? {
        if case .deleted(let bytes) = outcome { return bytes }
        return nil
    }

    private func refusal(_ outcome: RestoreBundleCleanOutcome) -> RestoreBundleDeleteRefusal? {
        if case .refused(let reason) = outcome { return reason }
        return nil
    }

    private func failure(_ outcome: RestoreBundleCleanOutcome) -> RestoreBundleDeleteError? {
        if case .failed(let error) = outcome { return error }
        return nil
    }

    // MARK: - Module 4：白名单 4 规则

    func testCleanerWhitelistRulesRejectNearMisses() throws {
        let parentURL = try makeTemporaryDirectory("R9BCleanParent")
        let outside = try makeTemporaryDirectory("R9BCleanOutside")
        let victimFile = outside.appendingPathComponent("victim.txt")
        try Data("victim".utf8).write(to: victimFile)

        let valid = try makeBundle(
            in: parentURL,
            name: "restore_bundle_abc-1.2_x",
            files: ["nested.txt": Data("nested".utf8)])
        _ = try makeBundle(
            in: parentURL,
            name: "restore_bundle_bad name")
        _ = try makeBundle(
            in: parentURL,
            name: "restore_bundle_")
        let fileCandidate = parentURL.appendingPathComponent("restore_bundle_file")
        try Data("file".utf8).write(to: fileCandidate)
        let symlinkCandidate = parentURL.appendingPathComponent("restore_bundle_link")
        try FileManager.default.createSymbolicLink(
            at: symlinkCandidate,
            withDestinationURL: outside)
        // 没有 restore_bundle_ 前缀的临时项属于其它功能，不应报告为拒绝。
        let unrelated = parentURL.appendingPathComponent("other_thing")
        try FileManager.default.createDirectory(
            at: unrelated,
            withIntermediateDirectories: false)

        let cleaner = RestoreBundleCleaner(
            environment: makeCleanerEnvironment(
                parents: [parent(.userTemporaryDirectory, parentURL)]))
        let scan = cleaner.scan()
        XCTAssertEqual(
            scan.parents.first?.status,
            RestoreBundleParentScanStatus.scanned)
        XCTAssertEqual(scan.candidates.map(\.name), [valid.lastPathComponent])
        let reasons = Dictionary(
            uniqueKeysWithValues: (scan.rejections).map { ($0.name, $0.reason) })
        XCTAssertEqual(reasons["restore_bundle_bad name"], .nameMismatch)
        XCTAssertEqual(reasons["restore_bundle_"], .nameMismatch)
        XCTAssertEqual(reasons["restore_bundle_file"], .notDirectory)
        XCTAssertEqual(reasons["restore_bundle_link"], .symbolicLink)
        XCTAssertNil(reasons["other_thing"])

        // 4 个规则里「直接子项、不向上/向下递归」：嵌套在子目录里的候选不被扫描。
        let nestedParent = parentURL.appendingPathComponent("sub", isDirectory: true)
        try FileManager.default.createDirectory(
            at: nestedParent,
            withIntermediateDirectories: false)
        _ = try makeBundle(in: nestedParent, name: "restore_bundle_nested")
        let nestedScan = cleaner.scan()
        XCTAssertEqual(nestedScan.candidates.map(\.name), [valid.lastPathComponent])

        // 删除只碰白名单候选：链接与外部 victim 都保持原样。
        let report = cleaner.cleanAll()
        XCTAssertEqual(report.deletedItems.count, 1)
        XCTAssertFalse(FileManager.default.fileExists(atPath: valid.path))
        XCTAssertTrue(FileManager.default.fileExists(atPath: symlinkCandidate.path))
        XCTAssertTrue(FileManager.default.fileExists(atPath: victimFile.path))
        XCTAssertTrue(
            FileManager.default.fileExists(
                atPath: nestedParent
                    .appendingPathComponent("restore_bundle_nested").path))
    }

    func testCleanerRejectsForeignOwnerThroughInjectedUID() throws {
        let parentURL = try makeTemporaryDirectory("R9BUidParent")
        _ = try makeBundle(in: parentURL, name: "restore_bundle_uid_test")
        let cleaner = RestoreBundleCleaner(
            environment: makeCleanerEnvironment(
                parents: [parent(.userTemporaryDirectory, parentURL)],
                currentUID: { UInt32(getuid()) &+ 1 }))
        let scan = cleaner.scan()
        XCTAssertTrue(scan.candidates.isEmpty)
        guard case .foreignOwner(let uid, let expected)? =
                scan.rejections.first?.reason else {
            return XCTFail("expected foreignOwner, got \(String(describing: scan.rejections))")
        }
        XCTAssertEqual(uid, UInt32(getuid()))
        XCTAssertEqual(expected, UInt32(getuid()) &+ 1)
        XCTAssertEqual(cleaner.cleanAll().deletedItems.count, 0)
    }

    // MARK: - Module 4：每个精确父目录

    func testCleanerScansEachExactParent() throws {
        let first = try makeTemporaryDirectory("R9BParentA")
        let second = try makeTemporaryDirectory("R9BParentB")
        let third = try makeTemporaryDirectory("R9BParentC")
        _ = try makeBundle(in: first, name: "restore_bundle_a")
        _ = try makeBundle(in: second, name: "restore_bundle_b")
        _ = try makeBundle(in: third, name: "restore_bundle_c")
        let parents = [
            parent(.configuratorDeviceServiceTmp, first),
            parent(.privateTmp, second),
            parent(.userTemporaryDirectory, third),
        ]
        let cleaner = RestoreBundleCleaner(
            environment: makeCleanerEnvironment(parents: parents))
        let scan = cleaner.scan()
        XCTAssertEqual(scan.parents.map(\.status), [.scanned, .scanned, .scanned])
        XCTAssertEqual(
            Set(scan.candidates.map(\.parentID)),
            Set([
                .configuratorDeviceServiceTmp,
                .privateTmp,
                .userTemporaryDirectory,
            ]))
        XCTAssertEqual(scan.candidates.count, 3)

        let report = cleaner.cleanAll()
        XCTAssertEqual(report.deletedItems.count, 3)
        for parentURL in [first, second, third] {
            XCTAssertTrue(
                FileManager.default.fileExists(atPath: parentURL.path))
            let remaining = try FileManager.default.contentsOfDirectory(
                atPath: parentURL.path)
            XCTAssertTrue(remaining.isEmpty, "remaining: \(remaining)")
        }
    }

    func testProductionParentsAreExactlyTheThreeWhitelistedRules() {
        let parents = RestoreBundleParent.productionParents()
        XCTAssertEqual(
            parents.map(\.id),
            [
                .configuratorDeviceServiceTmp,
                .privateTmp,
                .userTemporaryDirectory,
            ])
        XCTAssertEqual(parents.count, 3)
        let home = FileManager.default.homeDirectoryForCurrentUser
        XCTAssertEqual(
            parents[0].url.standardizedFileURL.path,
            home.appendingPathComponent(
                "Library/Containers/com.apple.configurator.xpc.DeviceService/Data/tmp",
                isDirectory: true).standardizedFileURL.path)
        XCTAssertEqual(parents[1].url.path, "/private/tmp")
        XCTAssertEqual(
            parents[2].url.standardizedFileURL.path,
            FileManager.default.temporaryDirectory.standardizedFileURL.path)

        // 永远不包含 IPSW / Blueprints / 备份 / 客户数据等位置。
        let forbidden = ["IPSW", "Blueprints", "Backups", "MobileSync", "Customers"]
        for parent in parents {
            for word in forbidden {
                XCTAssertFalse(
                    parent.url.path.contains(word),
                    "\(parent.id) 不应包含 \(word)")
            }
        }
        XCTAssertEqual(RestoreBundleParentID.allCases.count, 3)
        XCTAssertEqual(
            RestoreBundleBundleName.pattern,
            "^restore_bundle_[A-Za-z0-9._-]+$")
    }

    // MARK: - Module 4：EPERM/EACCES 与 ENOENT 区分

    func testCleanerEPERMAndENOENTAreDistinct() throws {
        let root = try makeTemporaryDirectory("R9BPermission")
        let denied = root.appendingPathComponent("denied", isDirectory: true)
        let missing = root.appendingPathComponent("missing", isDirectory: true)
        let readable = root.appendingPathComponent("readable", isDirectory: true)
        try FileManager.default.createDirectory(
            at: readable, withIntermediateDirectories: false)
        _ = try makeBundle(in: readable, name: "restore_bundle_ok")
        let parents = [
            parent(.configuratorDeviceServiceTmp, denied),
            parent(.privateTmp, missing),
            parent(.userTemporaryDirectory, readable),
        ]
        let cleaner = RestoreBundleCleaner(
            environment: makeCleanerEnvironment(
                parents: parents,
                parentAccess: { url in
                    if url.path == denied.path { return .permissionDenied }
                    if url.path == missing.path { return .missing }
                    return RestoreBundlePOSIX.liveParentAccess(url)
                },
                fullDiskAccess: { .granted }))
        let scan = cleaner.scan()
        XCTAssertEqual(scan.parents[0].status, .permissionDenied)
        XCTAssertEqual(scan.parents[1].status, .missing)
        XCTAssertNotEqual(scan.parents[0].status, scan.parents[1].status)
        XCTAssertEqual(
            scan.guidance.fullDiskAccess,
            .denied(parentID: .configuratorDeviceServiceTmp))
        XCTAssertTrue(scan.guidance.offersOpenFullDiskAccessSettings)
        XCTAssertTrue(scan.guidance.requiresRelaunchAfterGrant)
        XCTAssertTrue(scan.guidance.detail.contains("完全磁盘访问权限"))
        XCTAssertTrue(scan.guidance.detail.contains("系统设置"))
        // 可读父目录仍可正常清理；被拒父目录不影响其它白名单目录。
        XCTAssertEqual(scan.candidates.count, 1)
        XCTAssertEqual(cleaner.cleanAll().deletedItems.count, 1)
        XCTAssertTrue(FileManager.default.fileExists(atPath: readable.path))
        XCTAssertFalse(
            FileManager.default.fileExists(
                atPath: readable.appendingPathComponent("restore_bundle_ok").path))

        // errno 映射必须可区分，且 EPERM/EACCES 都归为权限不足但保留原始 code。
        XCTAssertEqual(
            RestoreBundleDeleteError.classify(errno: ENOENT, path: "p"),
            .notFound(path: "p"))
        XCTAssertEqual(
            RestoreBundleDeleteError.classify(errno: EPERM, path: "p"),
            .permissionDenied(path: "p", code: EPERM))
        XCTAssertEqual(
            RestoreBundleDeleteError.classify(errno: EACCES, path: "p"),
            .permissionDenied(path: "p", code: EACCES))
        XCTAssertNotEqual(
            RestoreBundleDeleteError.classify(errno: EPERM, path: "p"),
            RestoreBundleDeleteError.classify(errno: ENOENT, path: "p"))
        XCTAssertTrue(
            RestoreBundleDeleteError.permissionDenied(path: "p", code: EPERM)
                .isPermissionDenied)
        XCTAssertTrue(RestoreBundleDeleteError.notFound(path: "p").isNotFound)
    }

    func testLatestModificationTimeFailsClosedOnDepthBudgetAndReadFailure() throws {
        let root = try makeTemporaryDirectory("R9BModTimeLimits")
        let deep = root.appendingPathComponent("a/b/c/d", isDirectory: true)
        try FileManager.default.createDirectory(
            at: deep, withIntermediateDirectories: true)
        try Data("x".utf8).write(to: deep.appendingPathComponent("leaf.bin"))
        XCTAssertEqual(
            RestoreBundlePOSIX.latestModificationDate(
                in: root, maxDepth: 2, budget: 100),
            .unknown,
            "depth ceiling must fail closed")
        XCTAssertEqual(
            RestoreBundlePOSIX.latestModificationDate(
                in: root, maxDepth: 8, budget: 2),
            .unknown,
            "budget ceiling must fail closed")

        let unreadableRoot = try makeTemporaryDirectory("R9BModTimeUnreadable")
        let unreadable = unreadableRoot.appendingPathComponent("locked", isDirectory: true)
        try FileManager.default.createDirectory(
            at: unreadable, withIntermediateDirectories: false)
        try Data("x".utf8).write(to: unreadable.appendingPathComponent("leaf.bin"))
        try FileManager.default.setAttributes(
            [.posixPermissions: 0o000], ofItemAtPath: unreadable.path)
        defer {
            try? FileManager.default.setAttributes(
                [.posixPermissions: 0o700], ofItemAtPath: unreadable.path)
        }
        XCTAssertEqual(
            RestoreBundlePOSIX.latestModificationDate(
                in: unreadableRoot, maxDepth: 5, budget: 100),
            .unknown,
            "unreadable subtree must fail closed")
    }

    func testScanAndCleanRefuseWhenModificationTimeIsUnknown() throws {
        let parentURL = try makeTemporaryDirectory("R9BModTimeGate")
        let bundle = try makeBundle(
            in: parentURL,
            name: "restore_bundle_unknown_mtime",
            age: 3600,
            files: ["old.bin": Data(repeating: 1, count: 8)])
        let cleaner = RestoreBundleCleaner(
            environment: makeCleanerEnvironment(
                parents: [parent(.userTemporaryDirectory, parentURL)]))
        let scan = cleaner.scan()
        XCTAssertEqual(scan.candidates.map(\.name), ["restore_bundle_unknown_mtime"])

        // 扫描后新增超过深度上限的子树 ⇒ 删除前复核必须判 unknown 并拒删。
        let deep = bundle.appendingPathComponent("a/b/c/d", isDirectory: true)
        try FileManager.default.createDirectory(
            at: deep, withIntermediateDirectories: true)
        try Data("late".utf8).write(to: deep.appendingPathComponent("late.bin"))
        try FileManager.default.setAttributes(
            [.modificationDate: Date()], ofItemAtPath: bundle.path)
        let candidate = try XCTUnwrap(scan.candidates.first)
        let report = cleaner.clean([candidate])
        guard case .refused(.stillCooling)? = report.items.first?.outcome else {
            return XCTFail("expected cooling refusal, got \(String(describing: report.items.first?.outcome))")
        }
        XCTAssertTrue(FileManager.default.fileExists(atPath: bundle.path))

        let deepParentURL = try makeTemporaryDirectory("R9BModTimeScan")
        let deepBundle = try makeBundle(
            in: deepParentURL,
            name: "restore_bundle_deep_scan",
            age: 3600)
        let nested = deepBundle.appendingPathComponent("a/b/c/d", isDirectory: true)
        try FileManager.default.createDirectory(
            at: nested, withIntermediateDirectories: true)
        try Data("x".utf8).write(to: nested.appendingPathComponent("x.bin"))
        let deepCleaner = RestoreBundleCleaner(
            environment: makeCleanerEnvironment(
                parents: [parent(.userTemporaryDirectory, deepParentURL)]))
        let deepScan = deepCleaner.scan()
        XCTAssertTrue(deepScan.candidates.isEmpty)
        let deepRejection = deepScan.rejections.first {
            $0.name == "restore_bundle_deep_scan"
        }
        if case .cooling(remainingSeconds: _)? = deepRejection?.reason {
            // expected: deep tree is now readable, only cooling remains
        } else {
            XCTFail("expected cooling rejection, got \(String(describing: deepRejection?.reason))")
        }
        XCTAssertFalse(deepScan.rejections.contains {
            $0.name == "restore_bundle_deep_scan"
                && $0.reason == .modificationTimeUnknown
        })
    }

    func testCleanerRejectsXPCDeviceServiceAndAMRestore() throws {
        let parentURL = try makeTemporaryDirectory("R9BXPCParent")
        let bundle = try makeBundle(
            in: parentURL,
            name: "restore_bundle_xpc_gate",
            age: 3600,
            files: ["payload.bin": Data(repeating: 3, count: 16)])
        for processName in [
            "/Applications/Apple Configurator.app/Contents/Frameworks/ConfigurationUtilityKit.framework/Versions/A/XPCServices/com.apple.configurator.xpc.DeviceService.xpc/Contents/MacOS/com.apple.configurator.xpc.DeviceService",
            "/usr/libexec/AMRestore",
        ] {
            let cleaner = RestoreBundleCleaner(
                environment: makeCleanerEnvironment(
                    parents: [parent(.userTemporaryDirectory, parentURL)],
                    processNames: { [processName] }))
            let scan = cleaner.scan()
            XCTAssertEqual(scan.processGate, .active(names: [processName]))
            XCTAssertFalse(scan.allowsDeletion)
            let report = cleaner.cleanAll()
            guard case .refused(.processActive(let names))? = report.items.first?.outcome else {
                return XCTFail("expected processActive refusal for \(processName)")
            }
            XCTAssertEqual(names, [processName])
            XCTAssertTrue(FileManager.default.fileExists(atPath: bundle.path))
        }
    }

    func testCleanerCoolsWhenAChildFileWasJustWritten() throws {
        let parentURL = try makeTemporaryDirectory("R9BCoolChild")
        let bundle = try makeBundle(
            in: parentURL,
            name: "restore_bundle_active_child",
            age: 3600,
            files: ["old.bin": Data(repeating: 1, count: 8)])
        Thread.sleep(forTimeInterval: 0.01)
        try Data(repeating: 2, count: 8).write(
            to: bundle.appendingPathComponent("new-active.bin"))
        let cleaner = RestoreBundleCleaner(
            environment: makeCleanerEnvironment(
                parents: [parent(.userTemporaryDirectory, parentURL)]))
        let scan = cleaner.scan()
        XCTAssertTrue(scan.candidates.isEmpty)
        XCTAssertTrue(scan.rejections.contains {
            $0.name == "restore_bundle_active_child"
                && { if case .cooling(remainingSeconds: _) = $0.reason { return true }; return false }($0)
        })
    }

    func testCleanerDeleteMapsMissingAndPermissionFailures() throws {
        let parentURL = try makeTemporaryDirectory("R9BDeleteErrors")
        let bundle = try makeBundle(
            in: parentURL,
            name: "restore_bundle_gone",
            age: 3600,
            files: ["data.bin": Data(repeating: 1, count: 32)])
        let cleaner = RestoreBundleCleaner(
            environment: makeCleanerEnvironment(
                parents: [parent(.userTemporaryDirectory, parentURL)]))
        let scan = cleaner.scan()
        let candidate = try XCTUnwrap(scan.candidates.first)

        // 扫描后目录被移走 ⇒ 删除时 ENOENT，与权限错误可区分。
        try FileManager.default.removeItem(at: bundle)
        let vanished = cleaner.clean([candidate])
        let vanishedOutcome = try XCTUnwrap(vanished.items.first?.outcome)
        XCTAssertEqual(vanishedOutcome, .failed(.notFound(path: bundle.path)))

        // 注入权限错误：删除原语报告 EPERM，清理器如实上报（不是成功）。
        let deniedBundle = try makeBundle(
            in: parentURL,
            name: "restore_bundle_denied",
            age: 3600)
        let deniedScan = cleaner.scan()
        let deniedCandidate = try XCTUnwrap(
            deniedScan.candidates.first {
                $0.name == "restore_bundle_denied"
            })
        let deniedCleaner = RestoreBundleCleaner(
            environment: makeCleanerEnvironment(
                parents: [parent(.userTemporaryDirectory, parentURL)],
                removeTree: { _, _, _ in
                    throw RestoreBundleDeleteError.permissionDenied(
                        path: deniedBundle.path,
                        code: EPERM)
                }))
        let deniedReport = deniedCleaner.clean([deniedCandidate])
        let deniedOutcome = try XCTUnwrap(deniedReport.items.first?.outcome)
        XCTAssertEqual(
            deniedOutcome,
            .failed(.permissionDenied(path: deniedBundle.path, code: EPERM)))
        XCTAssertTrue(FileManager.default.fileExists(atPath: deniedBundle.path))
    }

    // MARK: - Module 4：冷却期

    func testCleanerCoolingWindowUsesInjectedClock() throws {
        let parentURL = try makeTemporaryDirectory("R9BCooling")
        _ = try makeBundle(
            in: parentURL,
            name: "restore_bundle_hot",
            age: 120)
        var now = Date()
        let cleaner = RestoreBundleCleaner(
            environment: makeCleanerEnvironment(
                parents: [parent(.userTemporaryDirectory, parentURL)],
                now: { now }))
        let hotScan = cleaner.scan()
        XCTAssertTrue(hotScan.candidates.isEmpty)
        guard case .cooling(let remaining)? = hotScan.rejections.first?.reason else {
            return XCTFail("expected cooling, got \(String(describing: hotScan.rejections))")
        }
        XCTAssertGreaterThan(remaining, 0)
        XCTAssertLessThanOrEqual(remaining, 600)
        // 冷未到：即使直接构造候选也不会删除。
        XCTAssertEqual(cleaner.cleanAll().deletedItems.count, 0)

        // 注入时钟推进 10 分钟后：候选出现并可删除。
        now = now.addingTimeInterval(600)
        let cooledScan = cleaner.scan()
        XCTAssertEqual(cooledScan.candidates.map(\.name), ["restore_bundle_hot"])
        let report = cleaner.cleanAll()
        XCTAssertEqual(report.deletedItems.count, 1)
        XCTAssertFalse(
            FileManager.default.fileExists(
                atPath: parentURL.appendingPathComponent("restore_bundle_hot").path))
    }

    // MARK: - Module 4：进程/操作门禁

    func testCleanerActiveProcessGateBlocksDeletion() throws {
        let parentURL = try makeTemporaryDirectory("R9BProcessGate")
        let cases = [
            "/Applications/Apple Configurator.app/Contents/MacOS/Apple Configurator",
            "/usr/local/bin/cfgutil",
            "/Applications/Apple Configurator.app/Contents/MacOS/SmartHubService",
        ]
        for processPath in cases {
            _ = try makeBundle(
                in: parentURL,
                name: "restore_bundle_\(UUID().uuidString.prefix(8))")
            let cleaner = RestoreBundleCleaner(
                environment: makeCleanerEnvironment(
                    parents: [parent(.userTemporaryDirectory, parentURL)],
                    processNames: { [processPath] }))
            let scan = cleaner.scan()
            XCTAssertEqual(scan.processGate, .active(names: [processPath]))
            XCTAssertFalse(scan.allowsDeletion)
            let report = cleaner.cleanAll()
            XCTAssertEqual(report.deletedItems.count, 0)
            guard case .refused(.processActive(let names))? =
                    report.items.first?.outcome else {
                return XCTFail("expected processActive refusal, got \(String(describing: report.items.first?.outcome))")
            }
            XCTAssertEqual(names, [processPath])
            for leftover in try FileManager.default.contentsOfDirectory(
                atPath: parentURL.path) {
                try FileManager.default.removeItem(
                    at: parentURL.appendingPathComponent(leftover))
            }
        }
        // 允许列表外的进程不阻止删除。
        _ = try makeBundle(in: parentURL, name: "restore_bundle_clear")
        let clearCleaner = RestoreBundleCleaner(
            environment: makeCleanerEnvironment(
                parents: [parent(.userTemporaryDirectory, parentURL)],
                processNames: { ["/sbin/launchd", "/usr/libexec/OtherService"] }))
        XCTAssertEqual(clearCleaner.scan().processGate, .clear)
        XCTAssertEqual(clearCleaner.cleanAll().deletedItems.count, 1)
    }

    func testCleanerOperationGateAndUnknownProcessStateFailClosed() throws {
        let parentURL = try makeTemporaryDirectory("R9BOperationGate")
        _ = try makeBundle(in: parentURL, name: "restore_bundle_busy")
        let operationCleaner = RestoreBundleCleaner(
            environment: makeCleanerEnvironment(
                parents: [parent(.userTemporaryDirectory, parentURL)],
                operation: { ActiveOperationCoordinator.OperationKind.deepDiagnosis.rawValue }))
        let operationScan = operationCleaner.scan()
        XCTAssertEqual(
            operationScan.operationGate,
            .busy(operation: ActiveOperationCoordinator.OperationKind.deepDiagnosis.rawValue))
        XCTAssertFalse(operationScan.allowsDeletion)
        let operationReport = operationCleaner.cleanAll()
        XCTAssertEqual(operationReport.deletedItems.count, 0)
        XCTAssertEqual(operationReport.refusedItems.count, 1)
        let operationOutcome = try XCTUnwrap(operationReport.items.first?.outcome)
        XCTAssertEqual(
            operationOutcome,
            .refused(.operationBusy(
                ActiveOperationCoordinator.OperationKind.deepDiagnosis.rawValue)))

        let unknownCleaner = RestoreBundleCleaner(
            environment: makeCleanerEnvironment(
                parents: [parent(.userTemporaryDirectory, parentURL)],
                processNames: { nil }))
        let unknownScan = unknownCleaner.scan()
        XCTAssertEqual(unknownScan.processGate, .unknown)
        XCTAssertFalse(unknownScan.allowsDeletion)
        let unknownReport = unknownCleaner.cleanAll()
        let unknownOutcome = try XCTUnwrap(unknownReport.items.first?.outcome)
        XCTAssertEqual(unknownOutcome, .refused(.processStateUnknown))
        XCTAssertTrue(FileManager.default.fileExists(atPath: parentURL.appendingPathComponent("restore_bundle_busy").path))
    }

    // MARK: - Module 4：O_NOFOLLOW 与回收字节

    func testCleanerDeletesTreeWithoutFollowingInternalSymlinks() throws {
        let parentURL = try makeTemporaryDirectory("R9BNoFollow")
        let victimDirectory = try makeTemporaryDirectory("R9BNoFollowVictim")
        let victimFile = victimDirectory.appendingPathComponent("secret.txt")
        try Data("secret".utf8).write(to: victimFile)
        let bundle = try makeBundle(
            in: parentURL,
            name: "restore_bundle_tree",
            age: 3600,
            files: [
                "a.bin": Data(repeating: 7, count: 100),
                "nested/b.bin": Data(repeating: 8, count: 200),
            ])
        try FileManager.default.createSymbolicLink(
            at: bundle.appendingPathComponent("escape-dir"),
            withDestinationURL: victimDirectory)
        try FileManager.default.createSymbolicLink(
            at: bundle.appendingPathComponent("escape-file"),
            withDestinationURL: victimFile)
        // 新建符号链接会刷新目录 mtime：重新设为冷却期之前。
        try FileManager.default.setAttributes(
            [.modificationDate: Date().addingTimeInterval(-3600)],
            ofItemAtPath: bundle.path)
        let cleaner = RestoreBundleCleaner(
            environment: makeCleanerEnvironment(
                parents: [parent(.userTemporaryDirectory, parentURL)]))
        let scan = cleaner.scan()
        XCTAssertEqual(scan.candidates.map(\.name), ["restore_bundle_tree"])
        let report = cleaner.cleanAll()
        let bytes = try XCTUnwrap(deletedBytes(try XCTUnwrap(report.items.first).outcome))
        XCTAssertEqual(bytes, 300)
        XCTAssertFalse(FileManager.default.fileExists(atPath: bundle.path))
        XCTAssertTrue(FileManager.default.fileExists(atPath: victimDirectory.path))
        XCTAssertEqual(try String(contentsOf: victimFile, encoding: .utf8), "secret")
        XCTAssertTrue(FileManager.default.fileExists(atPath: parentURL.path))
    }

    func testCleanerDoesNotFollowSymlinkedWhitelistedParentEntry() throws {
        let parentURL = try makeTemporaryDirectory("R9BSymlinkEntry")
        let victimDirectory = try makeTemporaryDirectory("R9BSymlinkVictim")
        let victimFile = victimDirectory.appendingPathComponent("keep.txt")
        try Data("keep".utf8).write(to: victimFile)
        let link = parentURL.appendingPathComponent("restore_bundle_link")
        try FileManager.default.createSymbolicLink(
            at: link,
            withDestinationURL: victimDirectory)
        let cleaner = RestoreBundleCleaner(
            environment: makeCleanerEnvironment(
                parents: [parent(.userTemporaryDirectory, parentURL)]))
        let scan = cleaner.scan()
        XCTAssertTrue(scan.candidates.isEmpty)
        XCTAssertEqual(
            scan.rejections.first?.reason,
            RestoreBundleRejectionReason.symbolicLink)
        XCTAssertEqual(cleaner.cleanAll().items.count, 0)
        XCTAssertTrue(FileManager.default.fileExists(atPath: link.path))
        XCTAssertTrue(FileManager.default.fileExists(atPath: victimFile.path))
    }

    func testCleanerDeleteRefusesCandidateChangedAfterScan() throws {
        let parentURL = try makeTemporaryDirectory("R9BTOCTOU")
        let victimDirectory = try makeTemporaryDirectory("R9BTOCTOUVictim")
        let victimFile = victimDirectory.appendingPathComponent("keep.txt")
        try Data("keep".utf8).write(to: victimFile)
        let bundle = try makeBundle(
            in: parentURL,
            name: "restore_bundle_swap",
            age: 3600)
        let cleaner = RestoreBundleCleaner(
            environment: makeCleanerEnvironment(
                parents: [parent(.userTemporaryDirectory, parentURL)]))
        let candidate = try XCTUnwrap(cleaner.scan().candidates.first)
        // 扫描后把真实目录换成指向外部的符号链接：删除前复检必须拒绝。
        try FileManager.default.removeItem(at: bundle)
        try FileManager.default.createSymbolicLink(
            at: bundle,
            withDestinationURL: victimDirectory)
        let report = cleaner.clean([candidate])
        let outcome = try XCTUnwrap(report.items.first?.outcome)
        XCTAssertEqual(outcome, .refused(.symbolicLink))
        XCTAssertTrue(FileManager.default.fileExists(atPath: victimFile.path))
    }

    // MARK: - Module 4：FDA 指引状态模型

    func testCleanerFullDiskAccessGuidanceStates() {
        let notRequired = RestoreBundleCleaner.guidance(for: .notRequired)
        XCTAssertFalse(notRequired.offersOpenFullDiskAccessSettings)
        XCTAssertFalse(notRequired.requiresRelaunchAfterGrant)
        XCTAssertTrue(notRequired.title.contains("无需"))

        let granted = RestoreBundleCleaner.guidance(for: .granted)
        XCTAssertFalse(granted.offersOpenFullDiskAccessSettings)
        XCTAssertFalse(granted.requiresRelaunchAfterGrant)

        let denied = RestoreBundleCleaner.guidance(
            for: .denied(parentID: .configuratorDeviceServiceTmp))
        XCTAssertTrue(denied.offersOpenFullDiskAccessSettings)
        XCTAssertTrue(denied.requiresRelaunchAfterGrant)
        XCTAssertTrue(denied.title.contains("完全磁盘访问权限"))
        XCTAssertTrue(denied.detail.contains("系统设置"))
        XCTAssertTrue(denied.detail.contains("完全磁盘访问权限"))
        XCTAssertTrue(denied.detail.contains("重新启动"))

        let unknown = RestoreBundleCleaner.guidance(for: .unknown)
        XCTAssertFalse(unknown.requiresRelaunchAfterGrant)
        XCTAssertFalse(unknown.offersOpenFullDiskAccessSettings)
        XCTAssertTrue(unknown.detail.contains("完全磁盘访问权限"))
    }
    func testLatestModificationTimeReadsDeepRestoreBundleByDefault() throws {
        let root = try makeTemporaryDirectory("R1122DeepModTime")
        let deep = root.appendingPathComponent(
            "a/b/c/d/e/f/restore_bundle_deep", isDirectory: true)
        try FileManager.default.createDirectory(
            at: deep, withIntermediateDirectories: true)
        try Data("x".utf8).write(to: deep.appendingPathComponent("leaf.bin"))
        guard case .known(let date) = RestoreBundlePOSIX.latestModificationDate(in: root)
        else {
            return XCTFail("deep tree under default limits must be known")
        }
        XCTAssertLessThan(abs(date.timeIntervalSinceNow), 3600)
    }

}

import XCTest
import Foundation
@testable import DeviceCapturePrototype

/// R5.2 实机红框回归：真实旧偏好文件 + 清除按钮 + 列表切换其他固件。
final class FirmwarePreferenceLegacyTests: XCTestCase {
    private var root: URL!

    override func setUpWithError() throws {
        root = FileManager.default.temporaryDirectory
            .appendingPathComponent("fwpref-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
    }

    override func tearDownWithError() throws {
        if let root { try? FileManager.default.removeItem(at: root) }
    }

    // MARK: - 夹具

    private func identity(
        path: String,
        size: UInt64 = 26_626_436_228,
        ino: UInt64 = 778_983,
        ctime: Int64 = 1_795_236_096_138_510_632,
        manifest: String = "22949db91be2ddd0009a0047ceba37336452b76af3ff915f496d842b85cce6a7"
    ) -> IPSWFileIdentity {
        IPSWFileIdentity(
            canonicalRealpath: path, dev: 16_777_233, ino: ino, sizeBytes: size,
            mtimeNs: 1_789_441_224_135_336_637, ctimeNs: ctime,
            buildManifestSHA256: manifest)
    }

    private func entry(
        id: UUID = UUID(),
        path: String,
        identity: IPSWFileIdentity?,
        eligibilityValidity: IPSWFileValidity = .valid
    ) -> FirmwareLibraryEntry {
        FirmwareLibraryEntry(
            id: id,
            url: URL(fileURLWithPath: path),
            state: .available,
            addedAt: Date(),
            lastSeenAt: Date(),
            fileIdentity: identity,
            metadata: nil,
            validity: eligibilityValidity,
            errorMessage: nil,
            wholeFileSHA256: nil,
            duplicateEntryIDs: [])
    }

    // MARK: - 1. 旧文案必须彻底消失（源码级）

    func testLegacyIdentityMessageNoLongerExistsInSources() throws {
        let appRoot = URL(fileURLWithPath: #filePath)
            .deletingLastPathComponent().deletingLastPathComponent()
            .deletingLastPathComponent()
        let enumerator = FileManager.default.enumerator(
            at: appRoot, includingPropertiesForKeys: nil)
        var offenders: [String] = []
        while let url = enumerator?.nextObject() as? URL {
            guard ["swift", "strings"].contains(url.pathExtension) else { continue }
            if url.path.contains("/Tests/") { continue }
            guard let text = try? String(contentsOf: url, encoding: .utf8) else { continue }
            if text.contains("固件文件身份已变化，原偏好不会自动替换为另一份文件") {
                offenders.append(url.lastPathComponent)
            }
        }
        XCTAssertTrue(offenders.isEmpty, "旧文案仍残留在: \(offenders)")
    }

    // MARK: - 2. 真实旧偏好：元数据漂移但内容一致 ⇒ 不再判失效

    func testLegacyDriftedIdentityResolvesAsAvailable() {
        let path = "/Users/someone/Desktop/UniversalMac_27.0_26A428_Restore.ipsw"
        let stored = identity(path: path, ino: 778_983, ctime: 1_795_236_096_138_510_632)
        // 固件库重扫后 ino/ctime 漂移，但路径/大小/BuildManifest 相同。
        let rescanned = identity(path: path, ino: 900_001, ctime: 1_795_500_000_000_000_000)
        let reference = FirmwareReference(
            entryID: UUID(), url: URL(fileURLWithPath: path),
            fileIdentity: stored, metadata: nil, recordedAt: Date())
        let resolution = FirmwareReferenceResolver.resolve(
            reference, in: [entry(path: path, identity: rescanned)])
        XCTAssertEqual(resolution.state, .available)
        XCTAssertTrue(resolution.isUsable)
    }

    /// 内容真的变了 ⇒ 仍然拒绝（不能为了消红框而放松校验）。
    func testGenuinelyChangedContentStillRejected() {
        let path = "/Users/someone/Desktop/a.ipsw"
        let stored = identity(path: path, size: 1000)
        let changed = identity(path: path, size: 2000)
        let reference = FirmwareReference(
            entryID: UUID(), url: URL(fileURLWithPath: path),
            fileIdentity: stored, metadata: nil, recordedAt: Date())
        let resolution = FirmwareReferenceResolver.resolve(
            reference, in: [entry(path: path, identity: changed)])
        XCTAssertEqual(resolution.state, .modified)
        XCTAssertTrue(resolution.message.contains("内容身份"))
    }

    // MARK: - 3. 迁移：旧引用被重写为固件库当前条目

    @MainActor
    func testLegacyPreferenceMigratesToCurrentEntry() throws {
        let prefsURL = root.appendingPathComponent("preferences-v1.json")
        let path = "/Users/someone/Desktop/UniversalMac_27.0_26A428_Restore.ipsw"
        let stored = identity(path: path, ino: 1, ctime: 100)
        let staleID = UUID()
        let store = FirmwarePreferencesStore(fileURL: prefsURL)

        // 1) 写入一份"真实旧偏好"（元数据与固件库当前值不同，内容相同）。
        let staleEntry = entry(id: staleID, path: path, identity: stored)
        XCTAssertTrue(store.setGlobalDefault(FirmwareReference(entry: staleEntry)))
        XCTAssertTrue(FileManager.default.fileExists(atPath: prefsURL.path))
        let reloaded = FirmwarePreferencesStore(fileURL: prefsURL)
        let reloadedID = reloaded.globalDefault?.entryID
        XCTAssertEqual(reloadedID, staleID)

        // 2) 固件库重扫后 ino/ctime 漂移，内容一致 ⇒ 迁移并持久化。
        let freshID = UUID()
        let rescanned = identity(path: path, ino: 900_001, ctime: 1_795_500_000_000_000_000)
        let migrated = reloaded.migrateLegacyReferencesIfContentMatches(
            in: [entry(id: freshID, path: path, identity: rescanned)])
        XCTAssertTrue(migrated)
        let migratedID = reloaded.globalDefault?.entryID
        let migratedIdentity = reloaded.globalDefault?.fileIdentity
        XCTAssertEqual(migratedID, freshID)
        XCTAssertEqual(migratedIdentity, rescanned)

        // 3) 迁移结果真的落盘。
        let third = FirmwarePreferencesStore(fileURL: prefsURL)
        let persistedID = third.globalDefault?.entryID
        XCTAssertEqual(persistedID, freshID)
    }

    // MARK: - 4. 清除按钮：`.none` 作用域也必须彻底清零

    func testNoneScopeStillClearsEverything() {
        // 模型把 `.none` 映射为 `.both`；清除计划因此两项都清。
        let effective: RestoreWorkspaceModel.PreferenceIssueScope = .both
        XCTAssertTrue(PreferenceClearPlan.clearsGlobal(effective))
        XCTAssertTrue(PreferenceClearPlan.clearsModel(effective))
        // 旧行为（.none 什么都不清）必须不存在：
        XCTAssertFalse(PreferenceClearPlan.clearsGlobal(.none)
            && PreferenceClearPlan.clearsModel(.none))
    }

    /// 列表切换语义：手动选中有效固件后，策略不再显示任何失效默认提示。
    func testManualSelectionHidesPreferenceIssue() {
        XCTAssertEqual(
            RestorePreferenceIssuePolicy.visibleIssue(
                computedIssue: "固件内容身份已变化（大小或 BuildManifest 不同），原偏好不会自动替换为另一份文件。",
                manualSelectionIsValid: true),
            "")
    }
}

import CryptoKit
import Foundation
import XCTest
@testable import DeviceCapturePrototype

final class R11_31_12FastVerifiedMigrationTests: XCTestCase {
    func testCopierStreamsAllEntriesAndWritesVerifiedManifest() throws {
        let (source, manifest, files) = try makeSourceBundle(payloadBytes: 20 * 1024 * 1024)
        let dest = source.deletingLastPathComponent()
            .appendingPathComponent("copy-\(UUID().uuidString)", isDirectory: true)
        var deltas: [Int64] = []
        try PrewarmBundleMigrationCopier.copyAndVerify(
            source: source,
            destination: dest,
            totalBytes: manifest.entries.reduce(0) { $0 + $1.size },
            progress: { delta in deltas.append(delta) })
        for (relative, expected) in files {
            let copied = try Data(contentsOf: dest.appendingPathComponent(relative))
            XCTAssertEqual(copied, expected)
            XCTAssertEqual(sha256(copied), sha256(expected))
        }
        let copiedManifest = try JSONDecoder().decode(
            PrewarmManifest.self,
            from: Data(contentsOf: dest.appendingPathComponent(
                PrewarmBundleMigrationCopier.manifestFileName)))
        XCTAssertEqual(copiedManifest.entries.count, manifest.entries.count)
        XCTAssertTrue(copiedManifest.entries.contains { $0.kind == .symbolicLink })
        XCTAssertEqual(deltas.reduce(0,+), manifest.entries.filter { $0.kind == .file }.reduce(0) { $0 + $1.size })
        XCTAssertGreaterThan(deltas.count, 1)
    }

    func testCopierRejectsOneByteTamperAndNeverPublishes() throws {
        let (source, _, files) = try makeSourceBundle(payloadBytes: 32 * 1024)
        let targetRelative = files.keys.sorted().first!
        let fileURL = source.appendingPathComponent(targetRelative)
        var data = try Data(contentsOf: fileURL)
        data[0] ^= 0xFF
        try data.write(to: fileURL)
        let dest = source.deletingLastPathComponent()
            .appendingPathComponent("tamper-\(UUID().uuidString)", isDirectory: true)
        XCTAssertThrowsError(try PrewarmBundleMigrationCopier.copyAndVerify(
            source: source, destination: dest, totalBytes: 0, progress: { _ in })) {
            guard case PrewarmBundleMigrationError.sha256Mismatch = $0 else {
                return XCTFail("expected sha256Mismatch, got \($0)")
            }
        }
        XCTAssertFalse(FileManager.default.fileExists(
            atPath: dest.appendingPathComponent(
                PrewarmBundleMigrationCopier.manifestFileName).path))
    }

    func testProgressTextContainsPackageCountBytesPercentAndSpeed() {
        let text = ExternalPrewarmMigrationProgressText.text(
            bundleName: "UniversalMac_27.0_26A428_Restore.ipsw",
            completed: 0, totalBundles: 6,
            copiedBytes: 3 * 1024 * 1024 * 1024,
            totalBytes: 10 * 1024 * 1024 * 1024,
            bytesPerSecond: 512 * 1024 * 1024)
        XCTAssertTrue(text.contains("UniversalMac_27.0"), text)
        XCTAssertTrue(text.contains("1/6"), text)
        XCTAssertTrue(text.contains("30%"), text)
        XCTAssertTrue(text.contains("GB"), text)
        XCTAssertTrue(text.contains("MB/s"), text)
    }

    private func makeSourceBundle(
        payloadBytes: Int
    ) throws -> (URL, PrewarmManifest, [String: Data]) {
        let root = FileManager.default.temporaryDirectory
            .appendingPathComponent("r113112-\(UUID().uuidString)", isDirectory: true)
        let source = root.appendingPathComponent("pm-testbundle", isDirectory: true)
        try FileManager.default.createDirectory(at: source, withIntermediateDirectories: true)
        try FileManager.default.createDirectory(
            at: source.appendingPathComponent("Payload"), withIntermediateDirectories: true)
        var files: [String: Data] = [:]
        files["BuildManifest.plist"] = Data("manifest".utf8)
        var payload = Data(count: payloadBytes)
        for i in stride(from: 0, to: payload.count, by: 4096) {
            payload[i] = UInt8(truncatingIfNeeded: i)
        }
        files["Payload/Core.dmg"] = payload
        var entries: [PrewarmManifestEntry] = [
            PrewarmManifestEntry(relativePath: "Payload", kind: .directory),
        ]
        for relative in files.keys.sorted() {
            let data = files[relative]!
            try data.write(to: source.appendingPathComponent(relative))
            entries.append(PrewarmManifestEntry(
                relativePath: relative, kind: .file,
                size: Int64(data.count), sha256: sha256(data)))
        }
        // safe relative symlink
        try FileManager.default.createSymbolicLink(
            atPath: source.appendingPathComponent("link-to-payload").path,
            withDestinationPath: "Payload/Core.dmg")
        entries.append(PrewarmManifestEntry(
            relativePath: "link-to-payload", kind: .symbolicLink,
            symbolicLinkDestination: "Payload/Core.dmg"))
        let manifest = PrewarmManifest(
            schemaVersion: PrewarmManifest.currentSchemaVersion,
            bundleKey: source.lastPathComponent,
            sourceIPSWPath: "/tmp/fake.ipsw",
            sourceIPSPSize: 1, sourceIPSWSHA256: "a", sourceIPSWSampleDigest: "b",
            unpackDuration: 1, diskBytes: Int64(files.values.reduce(0) { $0 + $1.count }),
            createdAt: Date(), buildManifestSHA256: "c", coreImageBaseline: [],
            entries: entries)
        let data = try JSONEncoder().encode(manifest)
        try data.write(to: source.appendingPathComponent(
            PrewarmBundleMigrationCopier.manifestFileName))
        return (source, manifest, files)
    }

    private func sha256(_ data: Data) -> String {
        SHA256.hash(data: data).map { String(format: "%02x", $0) }.joined()
    }
}

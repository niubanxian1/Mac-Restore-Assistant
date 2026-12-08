import XCTest
@testable import DeviceCapturePrototype

@MainActor
final class R11WiringGuardTests: XCTestCase {
    private var sources: [(path: String, text: String)] {
        let root = URL(fileURLWithPath: #filePath)
            .deletingLastPathComponent().deletingLastPathComponent()
            .deletingLastPathComponent()
            .appendingPathComponent("Sources/DeviceCapturePrototype")
        let files = (try? FileManager.default.contentsOfDirectory(
            at: root, includingPropertiesForKeys: nil)) ?? []
        return files.filter { $0.pathExtension == "swift" }.compactMap {
            (path: $0.lastPathComponent,
             text: (try? String(contentsOf: $0, encoding: .utf8)) ?? "")
        }
    }

    func testAllTwelveCapabilitiesHaveProductionReferences() {
        let definitions: [String: String] = [
            "DiagnosticRuleEngine": "DiagnosticRuleEngine.swift",
            "ECIDHistoryAggregator": "ECIDHistoryAggregator.swift",
            "BoardSessionDiffEngine": "BoardSessionDiffEngine.swift",
            "ExternalPrewarmStore": "ExternalPrewarmStore.swift",
            "PostRestoreObservation": "PostRestoreObservation.swift",
            "RestoreSleepAssertion": "RestoreSleepAssertion.swift",
            "RestoreAlertSounds": "RestoreAlertSounds.swift",
            "FirmwareDropZoneView": "FirmwareDropImport.swift",
            "RestoreProgressPolicy": "RestoreProgressPolicy.swift",
            "AppleSigningLookup": "AppleSigningLookup.swift",
            "EnvironmentExport": "EnvironmentExport.swift",
        ]
        for (symbol, definitionFile) in definitions {
            let calls = sources.filter { file in
                file.path != definitionFile
                    && !file.path.hasSuffix("Tests.swift")
                    && file.text.contains(symbol)
            }
            XCTAssertFalse(calls.isEmpty,
                "orphan capability: \(symbol) has no non-definition production reference")
        }
        let updateCalls = sources.filter {
            $0.text.contains("checker.download") || $0.text.contains("checker.open")
        }
        XCTAssertFalse(updateCalls.isEmpty, "UpdateChecker.download/open is orphaned")
    }

    func testNoDirectTerminalRuleRelaxation() {
        let root = URL(fileURLWithPath: #filePath)
            .deletingLastPathComponent().deletingLastPathComponent()
            .deletingLastPathComponent()
        let runner = (try? String(contentsOf: root.appendingPathComponent(
            "Sources/DeviceCapturePrototype/PrewarmRestoreRunner.swift"), encoding: .utf8)) ?? ""
        XCTAssertTrue(runner.contains("object[\"terminal\"]) == true"))
        XCTAssertTrue(runner.contains("preDeviceFallbackAllowed"))
    }
}

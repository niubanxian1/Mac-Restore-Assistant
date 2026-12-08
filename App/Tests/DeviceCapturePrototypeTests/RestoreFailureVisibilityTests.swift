import XCTest
import Foundation
@testable import DeviceCapturePrototype

/// 真实故障（任务 7E64BDA9）的两条回归：
/// 1. IPSW 身份预检不得因**元数据**变化拒绝启动；
/// 2. 失败后「设备最近结果」必须能持久给出摘要/阶段/错误码。
final class RestoreFailureVisibilityTests: XCTestCase {

    // MARK: - 1. 内容身份 vs 元数据

    private func identity(
        path: String = "/Users/x/Desktop/UniversalMac_26.6_25G72_Restore.1.ipsw",
        dev: UInt64 = 16_777_233,
        ino: UInt64 = 778_616,
        size: UInt64 = 19_772_077_142,
        mtime: Int64 = 1_785_648_419_765_344_620,
        ctime: Int64 = 1_794_907_559_192_967_253,
        manifest: String = "3e0c8a53f94faa7d3a34dd9dba2ca12e3db7db14d23275aa209e37ef4ada201a"
    ) -> IPSWFileIdentity {
        IPSWFileIdentity(
            canonicalRealpath: path, dev: dev, ino: ino, sizeBytes: size,
            mtimeNs: mtime, ctimeNs: ctime, buildManifestSHA256: manifest)
    }

    /// 真实案例：只有 dev/ino/mtime/ctime 变化（复制、移动、写扩展属性、iCloud 同步），
    /// 内容完全一致 —— 必须判定为同一份固件，不得阻止 cfgutil 启动。
    func testMetadataOnlyDriftIsNotAContentChange() {
        let bound = identity()
        let drifted = identity(
            dev: 16_777_234, ino: 900_001,
            mtime: bound.mtimeNs + 1_000_000, ctime: bound.ctimeNs + 5_000_000)
        XCTAssertTrue(drifted.hasSameContentIdentity(as: bound))
        XCTAssertNil(drifted.contentDiffDescription(comparedTo: bound))
        // 漂移仍要能被记录（用于日志，不用于判定）。
        XCTAssertFalse(drifted.metadataDriftDescription(comparedTo: bound).isEmpty)
    }

    /// 大小变化 = 文件被替换/截断，必须拒绝。
    func testSizeChangeBlocksStart() {
        let bound = identity()
        let changed = identity(size: bound.sizeBytes + 1)
        XCTAssertFalse(changed.hasSameContentIdentity(as: bound))
        XCTAssertTrue(changed.contentDiffDescription(comparedTo: bound)?.contains("大小") ?? false)
    }

    /// BuildManifest 变化 = 另一份固件，必须拒绝。
    func testManifestChangeBlocksStart() {
        let bound = identity()
        let changed = identity(manifest: String(repeating: "a", count: 64))
        XCTAssertFalse(changed.hasSameContentIdentity(as: bound))
        XCTAssertTrue(changed.contentDiffDescription(comparedTo: bound)?
            .contains("BuildManifest") ?? false)
    }

    /// 路径变化也属于内容身份（用户选了另一个文件）。
    func testPathChangeBlocksStart() {
        let bound = identity()
        let changed = identity(path: "/Users/x/Downloads/other.ipsw")
        XCTAssertFalse(changed.hasSameContentIdentity(as: bound))
    }

    // MARK: - 2. 失败原因持久可见

    func testSuccessHasNoPersistentFailureBlock() {
        XCTAssertNil(RestoreFailurePresentation.failure(
            outcome: .success, failureText: "", stage: "启动前",
            terminationReason: .unknown))
        XCTAssertNil(RestoreFailurePresentation.failure(
            outcome: nil, failureText: "", stage: "", terminationReason: .unknown))
    }

    func testPreflightFailureKeepsSummaryStageAndCode() {
        let unwrapped = RestoreFailurePresentation.failure(
            outcome: .failure,
            failureText: "启动前 IPSW 内容身份与已绑定元数据不一致，cfgutil 未启动。",
            stage: "启动前",
            terminationReason: .unknown)
        XCTAssertNotNil(unwrapped)
        XCTAssertEqual(unwrapped?.summary,
                       "启动前 IPSW 内容身份与已绑定元数据不一致，cfgutil 未启动。")
        XCTAssertFalse(unwrapped?.summaryIsFallback ?? true)
        XCTAssertFalse(unwrapped?.stage.isEmpty ?? true)
        XCTAssertFalse(unwrapped?.errorCode.isEmpty ?? true)
    }

    /// 阶段必须映射为可翻译标签，绝不把 Swift 枚举名直接显示给用户。
    func testStageNeverShowsRawEnumName() {
        // 覆盖所有真实枚举 case × 两种进程状态，任何输出都不得是原始枚举名。
        for stage in [PendingRestoreAttemptStage.validatingPreflight,
                      .readyToLaunch, .processLaunching, .processRunning,
                      .outcomeConfirmed, .finalizingEvidence, .completed] {
            for started in [false, true] {
                let text = RestoreFailurePresentation.localizedStage(stage, processStarted: started)
                XCTAssertFalse(text.isEmpty)
                XCTAssertFalse(text.contains("_"), "不得出现 ENUM_CASE 形态: \(text)")
                XCTAssertFalse(text.lowercased().contains("process"),
                               "不得直接暴露枚举名: \(text)")
                XCTAssertTrue(["启动前", "已启动", "收尾", "运行中"].contains(text), text)
            }
        }
    }

    /// 没有 failureText 时也不能显示空白：必须有兜底摘要与 unknown 码。
    func testFailureWithoutTextStillShowsSomething() {
        let failure = RestoreFailurePresentation.failure(
            outcome: .failure, failureText: "   ", stage: "",
            terminationReason: .unknown)
        XCTAssertTrue(failure?.summaryIsFallback ?? false)
        XCTAssertFalse(failure?.summary.isEmpty ?? true)
        XCTAssertEqual(failure?.errorCode, RestoreTerminationReason.unknown.rawValue)
    }
}

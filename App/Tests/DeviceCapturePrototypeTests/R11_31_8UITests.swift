import Foundation
import XCTest
@testable import DeviceCapturePrototype

/// R11.31.8 Track 1：外置预热盘的诚实成功反馈 + 固件行/准备区状态一致性。
///
/// 全部是确定性、离线的契约测试：
/// - D2：`ExternalPrewarmFeedback` 纯函数必须给出稳定可断言文案；成功时明确
///   「仅资格/标记」并显示内部预热缓存根，失败时使用 `ExternalPrewarmIssue.message`
///   中文文案而不是枚举 token；设置页必须有稳定 accessibility identifier 且常驻
///   显示内部存储位置。
/// - D8：`FirmwarePrewarmRowStatus.make` 必须走 `PrewarmVerificationState.from(record:)`，
///   `directoryRestoreVerified == nil` 只能显示「待验证」，绝不再冒充「已验证」；
///   准备区/任务状态区必须直接可见 `prewarmFallbackReason`，不能只藏在折叠的
///   「任务详情」里；行快照刷新令牌语义保持不变。
///
/// 不启动真实设备动作、不读写真实预热缓存目录、不启动 GUI。
@MainActor
final class R11_31_8UITests: XCTestCase {

    // MARK: - 源码读取

    private func root() -> URL {
        URL(fileURLWithPath: #filePath)
            .deletingLastPathComponent()
            .deletingLastPathComponent()
            .deletingLastPathComponent()
    }

    private func source(_ relative: String) throws -> String {
        try String(
            contentsOf: root().appendingPathComponent(relative),
            encoding: .utf8)
    }

    private func slice(
        _ text: String,
        from start: String,
        to end: String
    ) throws -> String {
        let startRange = try XCTUnwrap(
            text.range(of: start), "缺少片段起点：\(start)")
        let endRange = try XCTUnwrap(
            text.range(of: end, range: startRange.upperBound..<text.endIndex),
            "缺少片段终点：\(end)")
        return String(text[startRange.upperBound..<endRange.lowerBound])
    }

    // MARK: - 夹具

    private func makeRecord(
        bundleKey: String = "pm-" + String(repeating: "a", count: 64),
        directoryRestoreVerified: Bool? = nil,
        rejectionReason: String? = nil
    ) -> PrewarmBundleRecord {
        var record = PrewarmBundleRecord(
            bundleKey: bundleKey,
            ipswPath: "/tmp/UniversalMac_26.1_25B78_Restore.ipsw",
            ipswSize: 15_400_000_000,
            ipswSHA256: String(repeating: "b", count: 64),
            createdAt: Date(timeIntervalSince1970: 1),
            unpackDuration: 1,
            diskBytes: 256,
            buildManifestSHA256: String(repeating: "c", count: 64))
        record.directoryRestoreVerified = directoryRestoreVerified
        record.directoryRestoreRejectionReason = rejectionReason
        return record
    }

    private var internalStorageRoot: URL {
        URL(
            fileURLWithPath:
                "/Users/test/Library/Caches/com.mra.devicecontrol/PrewarmBundles",
            isDirectory: true)
    }

    private func activeExternalDecision() -> ExternalPrewarmDecision {
        ExternalPrewarmDecision.active(ExternalPrewarmRoot(
            url: URL(
                fileURLWithPath: "/Volumes/MRA-Prewarm",
                isDirectory: true),
            filesystem: .apfs,
            mountPoint: "/Volumes/MRA-Prewarm",
            marker: ExternalPrewarmMarker(
                createdAt: Date(timeIntervalSince1970: 1),
                filesystem: .apfs),
            markerPath: "/Volumes/MRA-Prewarm/.mra-external-prewarm.json"))
    }

    private func containsHanCharacters(_ text: String) -> Bool {
        text.range(
            of: "[\\u4e00-\\u9fff]",
            options: .regularExpression) != nil
    }

    // MARK: - D8.1 固件行状态 = 冻结契约投影

    func testNilVerificationRowIsPendingAndNeverVerified() {
        let status = FirmwarePrewarmRowStatus.make(
            record: makeRecord(),
            productVersion: "26.1",
            integrityVerified: true)

        XCTAssertEqual(status.kind, .pendingVerification)
        XCTAssertEqual(
            status.title, PrewarmVerificationState
                .pendingVerification(reason: "").titleText)
        XCTAssertEqual(status.title, "已有缓存 · 待验证")
        XCTAssertTrue(
            status.reason?.contains("历史缓存尚未重新验证") == true,
            "待验证行必须给出历史缓存未重新验证的原因：\(status.reason ?? "nil")")
        XCTAssertFalse(
            status.title.contains("已验证"),
            "directoryRestoreVerified=nil 绝不能再显示“已验证”")
        XCTAssertTrue(
            status.hasUsableRecord,
            "待验证缓存仍然真实存在，必须保留释放入口")
    }

    func testVerifiedRowIsDirectoryRestoreReady() {
        let status = FirmwarePrewarmRowStatus.make(
            record: makeRecord(directoryRestoreVerified: true),
            productVersion: "26.1",
            integrityVerified: true)

        XCTAssertEqual(status.kind, .directoryRestoreReady)
        XCTAssertEqual(status.title, "已预热 · 目录恢复可用")
        XCTAssertEqual(
            status.title, PrewarmVerificationState.verified.titleText,
            "行标题必须与冻结契约共用同一文案")
        XCTAssertNil(status.reason)
        XCTAssertTrue(status.hasUsableRecord)
    }

    func testRejectedRowIsOfficialOnlyWithContractReason() {
        let rejection = "预热包缺少 BuildManifest.plist，已拒绝目录恢复。"
        let status = FirmwarePrewarmRowStatus.make(
            record: makeRecord(
                directoryRestoreVerified: false,
                rejectionReason: rejection),
            productVersion: "26.1",
            integrityVerified: true)

        XCTAssertEqual(status.kind, .officialOnly)
        XCTAssertEqual(status.title, "已缓存 · 仅官方 cfgutil")
        XCTAssertEqual(status.reason, rejection)
        XCTAssertTrue(status.hasUsableRecord)
    }

    func testNoRecordRowIsIdleAndFailureStatesRemain() {
        let idle = FirmwarePrewarmRowStatus.make(
            record: nil,
            productVersion: "26.1",
            integrityVerified: nil)
        XCTAssertEqual(idle.kind, .idle)
        XCTAssertEqual(idle.title, "未预热")
        XCTAssertFalse(idle.hasUsableRecord)

        let failed = FirmwarePrewarmRowStatus.make(
            record: nil,
            productVersion: "26.1",
            integrityVerified: nil,
            prewarmError: "解包 IPSW 失败：ditto 退出 1")
        XCTAssertEqual(failed.kind, .failure)
        XCTAssertEqual(failed.reason, "解包 IPSW 失败：ditto 退出 1")
        XCTAssertTrue(failed.isFailure)

        let ineligible = FirmwarePrewarmRowStatus.make(
            record: nil,
            productVersion: nil,
            integrityVerified: nil,
            eligibilityReason: "固件版本未知，暂不启用预热")
        XCTAssertEqual(ineligible.kind, .unsupported)
        XCTAssertEqual(ineligible.reason, "固件版本未知，暂不启用预热")
        XCTAssertTrue(ineligible.isFailure)
    }

    func testPendingRecordWithIntegrityFailureStaysVisibleFailure() {
        let status = FirmwarePrewarmRowStatus.make(
            record: makeRecord(),
            productVersion: "26.1",
            integrityVerified: false)
        XCTAssertEqual(status.kind, .failure)
        XCTAssertEqual(status.title, "校验失败")
        XCTAssertTrue(status.isFailure)
    }

    func testPendingRecordWithUnsupportedVersionStaysOfficialOnly() {
        // 版本本身不允许目录恢复时，即使记录存在也只能走官方 cfgutil，
        // 且仍需展示版本原因（不得借“待验证”掩盖版本不兼容）。
        let status = FirmwarePrewarmRowStatus.make(
            record: makeRecord(),
            productVersion: "18.0",
            integrityVerified: true)
        XCTAssertEqual(status.kind, .officialOnly)
        XCTAssertEqual(status.title, "已缓存 · 仅官方 cfgutil")
        XCTAssertTrue(
            status.reason?.contains("未验证的 macOS 主版本") == true,
            "版本不支持时必须保留版本原因：\(status.reason ?? "nil")")
    }

    func testRowSnapshotKeySemanticsUnchanged() {
        // D8.3：不得改变 (bundleKey, directoryRestoreVerified, generation) 刷新语义。
        var record = makeRecord(bundleKey: "pm-key")
        let nilKey = FirmwarePrewarmRowSnapshotKey(
            record: record, generation: 1)
        XCTAssertEqual(nilKey.bundleKey, "pm-key")
        XCTAssertFalse(nilKey.directoryRestoreVerified)
        XCTAssertEqual(nilKey.generation, 1)

        record.directoryRestoreVerified = true
        let trueKey = FirmwarePrewarmRowSnapshotKey(
            record: record, generation: 1)
        XCTAssertNotEqual(
            nilKey, trueKey,
            "directoryRestoreVerified 变化必须刷新行快照")
        XCTAssertNotEqual(
            nilKey,
            FirmwarePrewarmRowSnapshotKey(
                record: makeRecord(bundleKey: "pm-key"), generation: 2),
            "generation 变化必须刷新行快照")
        XCTAssertNotEqual(
            nilKey,
            FirmwarePrewarmRowSnapshotKey(
                record: makeRecord(bundleKey: "pm-other"), generation: 1),
            "bundleKey 变化必须刷新行快照")
    }

    // MARK: - D8.2 准备区/任务状态区直接可见回退原因

    func testPrewarmFallbackReasonIsVisibleOutsideCollapsedTaskDetails() throws {
        let view = try source(
            "Sources/DeviceCapturePrototype/FirmwareRestoreWorkspaceView.swift")

        // 准备区（devicePreparationLayout + canceledPreparationLayout）必须
        // 直接读取并显示回退原因，而不是只在折叠的「任务详情」里。
        let preparation = try slice(
            view,
            from: "private func prepPrewarmFallbackReason(",
            to: "/// UI-3.1")
        XCTAssertTrue(
            preparation.contains("prewarmFallbackReason"),
            "准备区必须解析并显示 prewarmFallbackReason")
        XCTAssertTrue(
            preparation.contains("prewarmFallbackNotice("),
            "devicePreparationLayout 必须直接插入回退提示")
        XCTAssertTrue(
            preparation.contains("预热回退"),
            "准备区必须直接显示「预热回退：原因」")
        XCTAssertTrue(
            preparation.contains("r11-31-8-prewarm-fallback"),
            "准备区回退提示必须有稳定 accessibility identifier")

        // 取消后的只读准备态（成功自动回准备 / CANCELED 回准备）同样可见。
        let canceledPreparation = try slice(
            view,
            from: "private func canceledPreparationLayout(",
            to: "private var restoreModePicker")
        XCTAssertTrue(
            canceledPreparation.contains("prewarmFallbackNotice("),
            "取消后的只读准备态必须直接插入回退提示")

        // 运行/终态任务状态区（非折叠）顶部同样必须可见。
        let taskHeader = try slice(
            view,
            from: "private func ui3IdentityHeader(",
            to: "private func ui3IsPrimary(")
        XCTAssertTrue(
            taskHeader.contains("task.prewarmFallbackReason"),
            "任务状态区必须读取 task.prewarmFallbackReason")
        XCTAssertTrue(taskHeader.contains("预热回退"))
        XCTAssertTrue(taskHeader.contains("r11-31-8-prewarm-fallback"))

        // 既有折叠详情/原始日志投影保留，不允许为了“可见”而删掉既有投影。
        let details = try slice(
            view,
            from: "private func ui3TaskDetails(",
            to: "private func ui3StateBadge(")
        XCTAssertTrue(
            details.contains("通道回退"),
            "既有任务详情投影不得被删除或改写")
    }

    // MARK: - D2 设置页：成功反馈、常驻存储位置与稳定 identifier

    func testExternalPrewarmSettingsHasStableAccessibilityIdentifiers() throws {
        let view = try source(
            "Sources/DeviceCapturePrototype/R11ExternalPrewarmSettingsView.swift")
        for identifier in [
            "r11-external-prewarm-feedback",
            "r11-external-prewarm-storage",
            "r11-external-prewarm-validate",
            "r11-external-prewarm-status",
        ] {
            XCTAssertTrue(
                view.contains("\"\(identifier)\""),
                "外置预热设置缺少稳定 identifier：\(identifier)")
        }
    }

    func testExternalPrewarmSettingsAlwaysShowsInternalStorageRoot() throws {
        let view = try source(
            "Sources/DeviceCapturePrototype/R11ExternalPrewarmSettingsView.swift")
        // 常驻显示内部存储位置：不依赖点击“使用”，也不依赖 feedback 是否为空。
        XCTAssertTrue(
            view.contains("PrewarmBundleManager.shared.storageRootURL"),
            "设置页必须读取 PrewarmBundleManager.storageRootURL 展示内部缓存位置")
        XCTAssertTrue(
            view.contains("内部预热缓存"),
            "设置页必须用中文说明预热缓存固定在内部")
    }

    func testExternalPrewarmSuccessFeedbackIsNeverCleared() throws {
        let view = try source(
            "Sources/DeviceCapturePrototype/R11ExternalPrewarmSettingsView.swift")
        let start = try XCTUnwrap(
            view.range(of: "private func validateAndSave()"),
            "缺少 validateAndSave")
        let body = String(view[start.lowerBound...])
        XCTAssertFalse(
            body.contains("feedback = \"\""),
            "成功 .active 分支不得再清空 feedback")
        XCTAssertTrue(
            body.contains("status = .validating"),
            "校验中必须有显式状态（不得只有成功/失败两态）")
        XCTAssertTrue(
            body.contains("ExternalPrewarmValidationStatus.from(decision)"),
            "校验结果必须投影为显式状态")
        XCTAssertTrue(
            view.contains("ExternalPrewarmFeedback.text"),
            "校验结果必须统一经 ExternalPrewarmFeedback 生成文案")
        XCTAssertFalse(
            body.contains("\\(issue)"),
            "失败文案不得直接插值枚举 token")
    }

    func testExternalPrewarmFailureFeedbackUsesIssueMessageNotEnumToken() throws {
        let view = try source(
            "Sources/DeviceCapturePrototype/R11ExternalPrewarmSettingsView.swift")
        XCTAssertFalse(
            view.contains("\\(issue)"),
            "整份设置页源码不得出现 \"\\(issue)\" 枚举 token 插值")
        XCTAssertTrue(view.contains("enum ExternalPrewarmFeedback"))
        XCTAssertTrue(view.contains("enum ExternalPrewarmValidationStatus"))
    }

    // MARK: - D2 纯函数：成功/失败/校验中文案

    func testActiveFeedbackDeclaresQualificationOnlyAndInternalCache() {
        let text = ExternalPrewarmFeedback.text(
            for: activeExternalDecision(),
            storageRootURL: internalStorageRoot)

        XCTAssertFalse(text.isEmpty, "成功启用后必须有稳定可断言反馈")
        XCTAssertTrue(text.contains("外部预热根已启用（仅资格/标记）"), text)
        XCTAssertTrue(text.contains("预热缓存始终在内部"), text)
        XCTAssertTrue(
            text.contains(internalStorageRoot.path),
            "成功反馈必须显示内部预热缓存路径：\(text)")
        XCTAssertFalse(
            text.contains("已承接"),
            "外置盘不承接预热数据，不得暗示已迁移")
        XCTAssertFalse(text.contains("预热缓存已迁移"))
    }

    func testFailureFeedbackIsChineseIssueMessageWithoutRawToken() {
        let issues: [ExternalPrewarmIssue] = [
            .volumeReadOnly,
            .filesystemUnsupported,
            .rootPathMissing,
            .markerInvalid,
        ]
        for issue in issues {
            let text = ExternalPrewarmFeedback.text(
                for: .fallbackOfficial(issue),
                storageRootURL: internalStorageRoot)
            XCTAssertEqual(
                text, issue.message,
                "失败文案必须直接使用 ExternalPrewarmIssue.message")
            XCTAssertTrue(containsHanCharacters(text), text)
            XCTAssertFalse(
                text.contains(issue.rawValue),
                "不得把枚举 token 显示给用户：\(text)")
            XCTAssertFalse(text.contains("fallbackOfficial"), text)
        }

        let disabled = ExternalPrewarmFeedback.text(
            for: ExternalPrewarmValidationStatus.disabled(.disabledByUser),
            storageRootURL: internalStorageRoot)
        XCTAssertEqual(disabled, ExternalPrewarmIssue.disabledByUser.message)
    }

    func testValidatingAndIdleFeedbackStates() {
        XCTAssertNil(
            ExternalPrewarmFeedback.text(
                for: .idle, storageRootURL: internalStorageRoot),
            "未校验时不应伪造 feedback 文案")

        let validating = ExternalPrewarmFeedback.text(
            for: .validating, storageRootURL: internalStorageRoot)
        XCTAssertNotNil(validating)
        XCTAssertTrue(validating?.isEmpty == false)
        XCTAssertTrue(
            validating.map(containsHanCharacters) == true,
            "校验中状态必须是可读中文：\(validating ?? "nil")")

        let idle = ExternalPrewarmValidationStatus.idle
        XCTAssertFalse(idle.isBusy)
        XCTAssertFalse(idle.isSuccess)
        XCTAssertNil(idle.issue)
    }

    func testValidationStatusMapsDecisionWithoutUpgradingSuccess() {
        XCTAssertEqual(
            ExternalPrewarmValidationStatus.from(activeExternalDecision()),
            .active)
        XCTAssertEqual(
            ExternalPrewarmValidationStatus.from(
                .fallbackOfficial(.volumeReadOnly)),
            .fallback(.volumeReadOnly))
        XCTAssertEqual(
            ExternalPrewarmValidationStatus.from(.disabled(.notConfigured)),
            .disabled(.notConfigured))

        let validating = ExternalPrewarmValidationStatus.validating
        XCTAssertTrue(validating.isBusy)
        XCTAssertFalse(validating.isSuccess)
        XCTAssertTrue(
            ExternalPrewarmValidationStatus.active.isSuccess,
            "只有真实 .active 决策才允许成功态")
        XCTAssertEqual(
            ExternalPrewarmValidationStatus.fallback(.markerInvalid).issue,
            .markerInvalid)
    }
}

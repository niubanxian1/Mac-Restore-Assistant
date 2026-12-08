import AppKit
import Foundation
import MRAHelperProtocol

// MARK: - 粘贴板（字符串）

/// 复制字符串的最小抽象；生产用 NSPasteboard，测试用内存桩。
protocol PasteboardStringWriting {
    func copy(_ string: String) -> Bool
}

struct AppKitPasteboardStringWriter: PasteboardStringWriting {
    func copy(_ string: String) -> Bool {
        let board = NSPasteboard.general
        board.clearContents()
        return board.setString(string, forType: .string)
    }
}

final class MockPasteboardStringWriter: PasteboardStringWriting {
    private(set) var copied: [String] = []
    var shouldFail = false

    func copy(_ string: String) -> Bool {
        if shouldFail { return false }
        copied.append(string)
        return true
    }
}

// MARK: - 环境摘要模型

enum EnvironmentSocketState: String, Equatable, Sendable {
    case listening
    case notListening
    case unknown

    var text: String {
        switch self {
        case .listening: return "存在并监听"
        case .notListening: return "未监听/不存在"
        case .unknown: return "未知"
        }
    }
}

enum EnvironmentPlaceholder {
    static let home = "<home>"
    static let user = "<user>"
    static let host = "<host>"
    static let ecid = "<ECID>"
    static let serial = "<serial>"
    static let volume = "<volume>"
    static let redacted = "[REDACTED]"
}

/// 可分享的环境事实。这里**只允许**放已经脱敏或本身不敏感的事实；
/// 完整 ECID / 序列号 / 用户名 / 主机名只存在于 `EnvironmentSensitiveInputs`。
struct EnvironmentSnapshot: Equatable, Sendable {
    var capturedAt: Date
    var macOSVersion: String
    var architecture: String
    var appVersion: String
    var appBuild: String?
    var helperVersion: String?
    var socketPath: String?
    var socketState: EnvironmentSocketState
    var fullDiskAccess: RestoreBundleFullDiskAccessState
    var recentErrorSummary: [String]
    var connectedPortLocation: String?
    var usbSpeedSummary: [String]
}

/// 只参与脱敏、绝不进入输出的敏感输入。
struct EnvironmentSensitiveInputs: Equatable, Sendable {
    var userName: String?
    var fullUserName: String?
    var homeDirectory: String?
    var hostName: String?
    var ecid: String?
    var serial: String?

    static func collect(
        ecid: String? = nil,
        serial: String? = nil
    ) -> EnvironmentSensitiveInputs {
        EnvironmentSensitiveInputs(
            userName: ProcessInfo.processInfo.environment["USER"] ?? NSUserName(),
            fullUserName: NSFullUserName(),
            homeDirectory: NSHomeDirectory(),
            hostName: ProcessInfo.processInfo.hostName,
            ecid: ecid,
            serial: serial)
    }
}

// MARK: - 环境摘要导出

/// R11 环境摘要：用户主动“复制/导出”的诊断文本。
///
/// 硬约束：
/// 1. 任何输出都先经过**值级脱敏**（用户名/全名/主机名/主目录/ECID/序列号），
///    再经过 `DeepBriefRedaction` 的正则兜底（`/Users/<name>`、16+ 位十六进制、
///    `serial=`、`/tmp`、`/var/folders`）。
/// 2. **绝不包含完整标识符**：ECID、序列号一律替换为占位符，不保留前/后缀。
/// 3. 用户主目录与用户路径替换为 `<home>`；`/Volumes/<name>` 替换为 `<volume>`；
///    系统固定路径（如 `/var/run/...` socket）保留，仅用于排障。
/// 4. 只读取本机信息，不联网、不打开设备、不写设备。
enum EnvironmentExport {
    static let formatVersion = "environment-export.v1"
    static let maximumRecentErrorLines = 6
    static let maximumErrorLineLength = 300
    static let maximumUSBSummaryLines = 12

    // MARK: 渲染

    static func render(
        snapshot: EnvironmentSnapshot,
        sensitive: EnvironmentSensitiveInputs
    ) -> String {
        var lines: [String] = []
        lines.append("# MRA 环境摘要（已脱敏）")
        lines.append("")
        lines.append("> 本摘要用于排障交流，不含完整设备标识符与用户身份信息。")
        lines.append("> 原始日志不包含在本摘要中。")
        lines.append("")
        lines.append("- 格式: `\(formatVersion)`")
        lines.append("- 生成时间: \(timestamp(snapshot.capturedAt))")
        lines.append("")
        lines.append("## 系统")
        lines.append("- macOS: \(redact(snapshot.macOSVersion, sensitive: sensitive))")
        lines.append("- 架构: \(redact(snapshot.architecture, sensitive: sensitive))")
        lines.append("")
        lines.append("## 应用与 Helper")
        var appLine = "- App 版本: \(redact(snapshot.appVersion, sensitive: sensitive))"
        if let build = snapshot.appBuild, !build.isEmpty {
            appLine += "（build \(redact(build, sensitive: sensitive))）"
        }
        lines.append(appLine)
        lines.append("- Helper 版本: \(redact(snapshot.helperVersion ?? "未获取", sensitive: sensitive))")
        let socketText = [snapshot.socketState.text, snapshot.socketPath]
            .compactMap { $0 }
            .joined(separator: " · ")
        lines.append("- Helper socket: \(redact(socketText, sensitive: sensitive))")
        lines.append("- 完全磁盘访问权限(FDA): \(fullDiskAccessText(snapshot.fullDiskAccess))")
        lines.append("")
        lines.append("## 连接端口")
        if let location = snapshot.connectedPortLocation, !location.isEmpty {
            lines.append("- 端口位置: \(redact(location, sensitive: sensitive))")
        } else {
            lines.append("- 端口位置: 未连接或未获取")
        }
        if snapshot.usbSpeedSummary.isEmpty {
            lines.append("- USB 速度摘要: 未连接或未获取（不推断速率）")
        } else {
            lines.append("- USB 速度摘要（原始链路字段，不构成实测速率结论）:")
            for line in capped(snapshot.usbSpeedSummary, maximum: maximumUSBSummaryLines) {
                lines.append("  - \(redact(line, sensitive: sensitive))")
            }
        }
        lines.append("")
        lines.append("## 最近错误摘要")
        if snapshot.recentErrorSummary.isEmpty {
            lines.append("- 无可用错误摘要")
        } else {
            for line in capped(
                snapshot.recentErrorSummary,
                maximum: maximumRecentErrorLines
            ) {
                lines.append("- \(redact(truncate(line, maximum: maximumErrorLineLength), sensitive: sensitive))")
            }
        }
        lines.append("")
        lines.append("## 隐私处理")
        lines.append("- 已移除/替换: 用户名、用户全名、主机名、用户主目录与用户路径、完整 ECID、序列号。")
        lines.append("- 设备标识只以占位符出现，摘要中不含完整 ECID / 序列号 / 用户名 / 主机名。")
        lines.append("- 系统固定路径（例如 `/var/run/...` 的 Helper socket）保留用于定位环境问题。")
        return deepRedaction(lines.joined(separator: "\n"))
    }

    @discardableResult
    static func copy(
        snapshot: EnvironmentSnapshot,
        sensitive: EnvironmentSensitiveInputs = .collect(),
        using writer: PasteboardStringWriting
    ) -> Bool {
        writer.copy(render(snapshot: snapshot, sensitive: sensitive))
    }

    /// UI 直接调用的一步复制（系统粘贴板）。
    @discardableResult
    static func copyToPasteboard(
        snapshot: EnvironmentSnapshot,
        sensitive: EnvironmentSensitiveInputs = .collect()
    ) -> Bool {
        copy(
            snapshot: snapshot,
            sensitive: sensitive,
            using: AppKitPasteboardStringWriter())
    }

    /// “导出字符串”的显式命名（与 `render` 同义），便于 UI/CLI 复用。
    static func exportString(
        snapshot: EnvironmentSnapshot,
        sensitive: EnvironmentSensitiveInputs = .collect()
    ) -> String {
        render(snapshot: snapshot, sensitive: sensitive)
    }

    // MARK: 脱敏

    /// 值级 + 正则两级脱敏。公开给同一模块内的其它摘要复用。
    static func redact(
        _ text: String,
        sensitive: EnvironmentSensitiveInputs
    ) -> String {
        guard !text.isEmpty else { return text }
        var value = text
        // 先做值级替换，保留 <home> / <ECID> 这类有语义的占位符；
        // 最后再用正则兜底，防止“调用方忘了传敏感值”时泄漏。
        if let home = normalizedHome(sensitive.homeDirectory) {
            value = value.replacingOccurrences(of: home, with: EnvironmentPlaceholder.home)
        }
        for (literal, placeholder) in sensitiveLiterals(sensitive) {
            value = value.replacingOccurrences(of: literal, with: placeholder)
        }
        value = redactTildePaths(value)
        value = redactVolumePaths(value)
        return deepRedaction(value)
    }

    /// 正则兜底：复用 R6 简报最终脱敏层，保证 `/Users/...`、16+ 位十六进制、
    /// `serial=`、临时目录等形态不因值级输入缺失而泄漏。
    private static func deepRedaction(_ text: String) -> String {
        DeepBriefRedaction.apply(text)
    }

    static func sensitiveLiterals(
        _ sensitive: EnvironmentSensitiveInputs
    ) -> [(String, String)] {
        var pairs: [(String, String)] = []
        func add(_ raw: String?, placeholder: String) {
            guard let trimmed = raw?.trimmingCharacters(in: .whitespacesAndNewlines),
                  trimmed.count >= 2 else { return }
            pairs.append((trimmed, placeholder))
            let lower = trimmed.lowercased()
            if lower != trimmed { pairs.append((lower, placeholder)) }
        }
        add(sensitive.fullUserName, placeholder: EnvironmentPlaceholder.user)
        add(sensitive.userName, placeholder: EnvironmentPlaceholder.user)
        add(sensitive.hostName, placeholder: EnvironmentPlaceholder.host)
        if let host = sensitive.hostName,
           let dot = host.firstIndex(of: "."), dot != host.startIndex {
            add(String(host[host.startIndex..<dot]), placeholder: EnvironmentPlaceholder.host)
        }
        add(sensitive.serial, placeholder: EnvironmentPlaceholder.serial)
        add(sensitive.ecid, placeholder: EnvironmentPlaceholder.ecid)
        if let ecid = sensitive.ecid {
            for form in DeepRestorePrivacy.canonicalForms(ecidCanonicalHex: ecid) {
                pairs.append((form, EnvironmentPlaceholder.ecid))
            }
        }
        var seen = Set<String>()
        return pairs
            .filter { seen.insert($0.0).inserted }
            .sorted { $0.0.count > $1.0.count }
    }

    private static func normalizedHome(_ raw: String?) -> String? {
        guard var home = raw?.trimmingCharacters(in: .whitespacesAndNewlines),
              home.count >= 2 else { return nil }
        while home.count > 1, home.hasSuffix("/") { home.removeLast() }
        return home
    }

    private static func redactTildePaths(_ text: String) -> String {
        replace(
            text,
            pattern: #"~/[^\s"']+"#,
            template: EnvironmentPlaceholder.home + "/…")
    }

    private static func redactVolumePaths(_ text: String) -> String {
        replace(
            text,
            pattern: #"/Volumes/[^/\s"']+"#,
            template: EnvironmentPlaceholder.volume)
    }

    private static func replace(_ text: String, pattern: String, template: String) -> String {
        guard let regex = try? NSRegularExpression(pattern: pattern) else { return text }
        let range = NSRange(text.startIndex..., in: text)
        return regex.stringByReplacingMatches(
            in: text, range: range, withTemplate: template)
    }

    // MARK: 展示工具

    static func fullDiskAccessText(_ state: RestoreBundleFullDiskAccessState) -> String {
        switch state {
        case .granted: return "已授予"
        case .denied: return "被拒绝或未授予"
        case .notRequired: return "不需要"
        case .unknown: return "未知（无法判定）"
        }
    }

    private static func timestamp(_ date: Date) -> String {
        let formatter = ISO8601DateFormatter()
        formatter.formatOptions = [.withInternetDateTime]
        return formatter.string(from: date)
    }

    private static func truncate(_ text: String, maximum: Int) -> String {
        guard text.count > maximum else { return text }
        return String(text.prefix(maximum)) + "…"
    }

    private static func capped(_ values: [String], maximum: Int) -> [String] {
        values.count <= maximum ? values : Array(values.prefix(maximum))
    }

    // MARK: 本机事实采集（只读）

    /// 采集本机环境事实。`helperVersion` 由调用方从现有 Helper 快照传入；
    /// 连接设备 / 端口来自 `DeviceObserver` / `HostPortReader` 已有的只读模型。
    static func liveSnapshot(
        helperVersion: String?,
        socketPath: String? = mraHelperSocketPath,
        connectedDevice: ObservedDevice? = nil,
        hostPort: LiveHostPort? = nil,
        recentErrors: [String] = [],
        now: Date = Date()
    ) -> EnvironmentSnapshot {
        let socketURL = socketPath.map { URL(fileURLWithPath: $0) }
        let socketState: EnvironmentSocketState
        if let socketURL {
            socketState = LiveHelperEnvironmentIO().socketListening(at: socketURL)
                ? .listening
                : .notListening
        } else {
            socketState = .unknown
        }
        let info = Bundle.main.infoDictionary ?? [:]
        return EnvironmentSnapshot(
            capturedAt: now,
            macOSVersion: ProcessInfo.processInfo.operatingSystemVersionString,
            architecture: currentArchitecture(),
            appVersion: (info["CFBundleShortVersionString"] as? String) ?? "未获取",
            appBuild: info["CFBundleVersion"] as? String,
            helperVersion: helperVersion,
            socketPath: socketPath,
            socketState: socketState,
            fullDiskAccess: RestoreBundlePOSIX.liveFullDiskAccessState(),
            recentErrorSummary: recentErrorSummary(from: recentErrors),
            connectedPortLocation: portLocationText(
                device: connectedDevice, port: hostPort),
            usbSpeedSummary: usbSpeedSummary(
                device: connectedDevice, port: hostPort))
    }

    static func currentArchitecture() -> String {
        #if arch(arm64)
        return "arm64"
        #elseif arch(x86_64)
        return "x86_64"
        #else
        return "未获取"
        #endif
    }

    /// 最近错误摘要：调用方给近期日志行，这里只取错误行、限量、限长。
    static func recentErrorSummary(
        from lines: [String],
        maximumLines: Int = maximumRecentErrorLines
    ) -> [String] {
        let candidates = lines.suffix(5_000)
            .map { $0.trimmingCharacters(in: .whitespacesAndNewlines) }
            .filter { !$0.isEmpty && LogErrorClueClassifier.isErrorLine($0) }
        return Array(candidates.suffix(maximumLines))
            .map { truncate($0, maximum: maximumErrorLineLength) }
    }

    // MARK: 连接端口 / USB 速度（只陈述读到的字段）

    static func portLocationText(
        device: ObservedDevice?,
        port: LiveHostPort?
    ) -> String? {
        var parts: [String] = []
        if let port {
            parts.append("控制器 \(port.controller) · 端口 \(port.portNumber) · RID \(port.rid)")
            if let location = port.link?.portLocation, !location.isEmpty {
                parts.append("PortLocation \(location)")
            }
        }
        if let device {
            if !device.locationID.isEmpty {
                parts.append("USB 位置 \(device.locationID)")
            }
            if let topology = device.topologyPath, !topology.isEmpty {
                parts.append("拓扑 \(topology)")
            }
            if let hub = device.hubName, !hub.isEmpty {
                parts.append("Hub \(hub)")
            }
        }
        return parts.isEmpty ? nil : parts.joined(separator: " · ")
    }

    /// USB 速度摘要只保留读到的原始字段；不把枚举值换算成“实测速率”，也不下结论。
    static func usbSpeedSummary(
        device: ObservedDevice?,
        port: LiveHostPort?
    ) -> [String] {
        var lines: [String] = []
        if let device {
            if let bps = device.linkSpeedBps {
                lines.append("UsbLinkSpeed=\(bps) bps（原始协商字段）")
            }
            if let speed = device.deviceSpeed {
                lines.append("Device Speed 原始枚举=\(speed)")
            }
            if let speed = device.usbSpeed {
                lines.append("USBSpeed 原始枚举=\(speed)")
            }
            if let type = device.usbPortType {
                lines.append("USBSpeedPortType=\(type)")
            }
        }
        if let link = port?.link {
            if let value = link.dataRateDescription, !value.isEmpty {
                lines.append("DataRate=\(value)")
            }
            if let value = link.linkRateDescription, !value.isEmpty {
                lines.append("LinkRate=\(value)")
            }
            if let value = link.cableSpeed, !value.isEmpty {
                lines.append("CableSpeed=\(value)")
            }
            if let value = link.superspeedSignaling, !value.isEmpty {
                lines.append("SuperSpeedSignaling=\(value)")
            }
            if let active = link.superSpeedActive {
                lines.append("SuperSpeedActive=\(active)")
            }
            for transport in link.activeTransportDetails {
                var text = "活动传输=\(transport.name)"
                if let value = transport.dataRateDescription, !value.isEmpty {
                    text += "（DataRate \(value)）"
                }
                if let value = transport.linkRateDescription, !value.isEmpty {
                    text += "（LinkRate \(value)）"
                }
                lines.append(text)
            }
        }
        return Array(lines.prefix(maximumUSBSummaryLines))
    }
}

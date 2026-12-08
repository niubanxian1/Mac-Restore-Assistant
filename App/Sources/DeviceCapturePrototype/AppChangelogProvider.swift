import Foundation

/// R11.32A6（Track 1）：版本更新日志只读提供者。
///
/// 唯一真源是仓库根 `CHANGELOG.md`（target 内有一份字节一致的副本，由
/// `App/Package.swift` 的 `.copy("CHANGELOG.md")` 打进 App 资源）。
/// 读取顺序：`Bundle.main` → `Bundle.module` → 内置摘要。
/// 解析失败、资源缺失、编码异常一律回退内置摘要：绝不崩溃、绝不写盘、
/// 绝不在 `body` 里做耗时工作（调用方只在 `.sheet`/`.task` 里取一次）。
public struct AppChangelogEntry: Identifiable, Equatable, Sendable {
    public let id: String
    public let version: String
    public let date: String
    public let highlights: [String]

    public init(
        id: String,
        version: String,
        date: String,
        highlights: [String]
    ) {
        self.id = id
        self.version = version
        self.date = date
        self.highlights = highlights
    }
}

public enum AppChangelogProvider {
    /// 内置摘要（资源读取失败时的最后兜底；与 `CHANGELOG.md` 同口径的精简版）。
    static let builtinFallbackMarkdown = """
    # 牛半仙 Mac 维修辅助工具 · 版本更新日志

    ## R11.32A6 · 2026-12-07
    - 日志采集 V3 谓词精准瘦身：空载样本噪音约 -94%、真实刷机样本约 -64%，设备报错一行不少。
    - 修掉日志预览首行假红；发 DFU / 重启 / 恢复前，非 Apple 外设或外接显示器先软确认（默认取消）。
    - 日志与诊断页增加 RLM 就绪绿灯、一键清空与中文简略预览；外接 Hub 支持只读子行与简略模式。
    - 保资料 Revive 去掉多余前置勾选；设置新增只读「版本与更新日志」。

    ## R11.32A5 · 2026-12-07
    - 预热失败原因透出、Configurator 清理过程透明化、实测 USB 高速通道灯全链路。

    ## R11.32A4 · 2026-12-07
    - 主线程彩虹圈清零、日志误标红修复。

    ## R11.32A3 · 2026-12-06
    - 全量 P1 清零、恢复链路与清理保护收口、测试包补齐。
    """

    /// 当前展示用的 Markdown 原文。读取不到资源时返回内置摘要。
    public static func markdown() -> String {
        if let url = changelogURL(),
           let text = try? String(contentsOf: url, encoding: .utf8),
           !text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
            return text
        }
        return builtinFallbackMarkdown
    }

    /// 解析后的倒序条目。文件解析不出任何条目时回退内置摘要再解析一次。
    public static func entries() -> [AppChangelogEntry] {
        let parsed = parse(markdown())
        if !parsed.isEmpty { return parsed }
        return parse(builtinFallbackMarkdown)
    }

    /// 资源定位：宿主 App → SPM 资源包 → nil。
    static func changelogURL() -> URL? {
        if let url = Bundle.main.url(
            forResource: "CHANGELOG", withExtension: "md") {
            return url
        }
        if let url = Bundle.module.url(
            forResource: "CHANGELOG", withExtension: "md") {
            return url
        }
        return nil
    }

    /// 严格解析：`## <version> · <date>` 开头一个版本块，`- ` 开头为一条亮点。
    /// 无法识别的行忽略；永不抛错。
    static func parse(_ markdown: String) -> [AppChangelogEntry] {
        var entries: [AppChangelogEntry] = []
        var version: String?
        var date = ""
        var highlights: [String] = []

        func flush() {
            guard let currentVersion = version else { return }
            entries.append(AppChangelogEntry(
                id: currentVersion,
                version: currentVersion,
                date: date,
                highlights: highlights))
            version = nil
            date = ""
            highlights = []
        }

        for rawLine in markdown.split(
            omittingEmptySubsequences: false, whereSeparator: { $0.isNewline }) {
            let line = String(rawLine)
                .trimmingCharacters(in: .whitespaces)
            if line.hasPrefix("## ") {
                flush()
                let header = String(line.dropFirst(3))
                    .trimmingCharacters(in: .whitespaces)
                let parts = header.split(
                    separator: "·", maxSplits: 1,
                    omittingEmptySubsequences: false)
                let parsedVersion = parts.first.map {
                    String($0).trimmingCharacters(in: .whitespaces)
                } ?? ""
                guard !parsedVersion.isEmpty else { continue }
                version = parsedVersion
                date = parts.count > 1
                    ? String(parts[1]).trimmingCharacters(in: .whitespaces)
                    : ""
            } else if line.hasPrefix("- "), version != nil {
                let highlight = String(line.dropFirst(2))
                    .trimmingCharacters(in: .whitespaces)
                if !highlight.isEmpty {
                    highlights.append(highlight)
                }
            }
        }
        flush()
        return entries
    }
}

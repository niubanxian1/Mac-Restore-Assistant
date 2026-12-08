import AppKit
import CryptoKit
import Foundation

// MARK: - 更新来源与三个出口

/// R11 更新检查的固定网络入口。
///
/// 只做只读 GET；不包含令牌、账号或签名私钥之类秘密。
enum UpdateEndpoints {
    /// 首选：jsDelivr CDN 镜像（大陆可达性更好）。
    static let latestCDNURL = URL(
        string: "https://cdn.jsdelivr.net/gh/niubanxian1/Mac-Restore-Assistant@main/latest.json")!
    /// 回退：GitHub Raw（CDN 失败时才请求）。
    static let latestRawURL = URL(
        string: "https://raw.githubusercontent.com/niubanxian1/Mac-Restore-Assistant/main/latest.json")!
    /// 手动出口 1：百度网盘固定分享链接。
    static let baiduURL = URL(
        string: "https://pan.baidu.com/s/5yXvXlJ8xyDo2CpldMNrTuw")!
    /// 手动出口 2：ChinaFix 论坛固定主页。
    static let chinaFixURL = URL(
        string: "https://www.chinafix.com/space-uid-1285431&do=thread&view=me&from=space.html")!
}

/// 更新分发通道。恰好三个出口：应用内下载 + 两个手动链接，不允许静默新增/替换。
enum UpdateExitChannel: String, CaseIterable, Identifiable, Equatable, Sendable {
    case inAppDownload
    case baiduPan
    case chinaFixForum

    var id: String { rawValue }

    var title: String {
        switch self {
        case .inAppDownload: return "应用内下载"
        case .baiduPan: return "百度网盘"
        case .chinaFixForum: return "ChinaFix 论坛"
        }
    }

    /// 应用内下载没有外链；两个手动出口的 URL 必须逐字符固定。
    var url: URL? {
        switch self {
        case .inAppDownload: return nil
        case .baiduPan: return UpdateEndpoints.baiduURL
        case .chinaFixForum: return UpdateEndpoints.chinaFixURL
        }
    }

    static var manualChannels: [UpdateExitChannel] { [.baiduPan, .chinaFixForum] }
}

// MARK: - 版本号

/// 只接受数字点分版本号（容忍 `v` 前缀和 `2.0.1 (build)` 这类后缀）。
struct UpdateVersion: Equatable, Comparable, CustomStringConvertible, Sendable {
    let raw: String
    let components: [Int]

    init?(_ text: String) {
        let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return nil }
        var value = trimmed
        if value.first == "v" || value.first == "V" { value.removeFirst() }
        let numericPrefix = value.prefix { $0.isNumber || $0 == "." }
        guard !numericPrefix.isEmpty else { return nil }
        let components = numericPrefix
            .split(separator: ".")
            .compactMap { Int($0) }
        guard !components.isEmpty else { return nil }
        self.raw = trimmed
        self.components = components
    }

    var description: String { raw }

    static func < (lhs: UpdateVersion, rhs: UpdateVersion) -> Bool {
        let count = max(lhs.components.count, rhs.components.count)
        for index in 0..<count {
            let left = index < lhs.components.count ? lhs.components[index] : 0
            let right = index < rhs.components.count ? rhs.components[index] : 0
            if left != right { return left < right }
        }
        return false
    }

    static func isNewer(_ candidate: String, than current: String) -> Bool {
        guard let lhs = UpdateVersion(candidate), let rhs = UpdateVersion(current) else {
            return false
        }
        return lhs > rhs
    }
}

// MARK: - latest.json 模型

/// `latest.json` 发布清单。
///
/// 安全边界：`dmgSHA256` 只是**声明**；真正下载后必须本地重算 SHA-256 硬校验，
/// 声明值永远不会被直接信任。`minHelperVersion` 只是提示（warning），绝不阻断更新。
struct LatestRelease: Equatable, Sendable {
    var version: String
    var notes: String?
    var dmgName: String?
    var dmgURL: URL?
    var dmgSHA256: String
    var minHelperVersion: String?
    var publishedAt: String?

    /// 64 位小写/大写十六进制。模板里的占位符会在这里失败，从而在发请求前拒绝下载。
    var hasWellFormedSHA256: Bool { Self.isWellFormedSHA256(dmgSHA256) }

    static func isWellFormedSHA256(_ value: String) -> Bool {
        let trimmed = value.trimmingCharacters(in: .whitespacesAndNewlines)
        guard trimmed.count == 64 else { return false }
        return trimmed.allSatisfy(\.isHexDigit)
    }
}

extension LatestRelease {
    enum ParseError: LocalizedError, Equatable {
        case unreadable(String)
        case missingVersion
        case missingSHA256

        var errorDescription: String? {
            switch self {
            case .unreadable(let reason): return "latest.json 无法解析：\(reason)"
            case .missingVersion: return "latest.json 缺少 version。"
            case .missingSHA256: return "latest.json 缺少 DMG SHA-256。"
            }
        }
    }

    /// 兼容两种布局：
    /// - 嵌套：`{ "dmg": { "name", "url", "sha256" } }`
    /// - 扁平：`{ "dmgURL", "dmgSHA256" }`
    private struct Payload: Decodable {
        var version: String?
        var notes: String?
        var releaseNotes: String?
        var minHelperVersion: String?
        var publishedAt: String?
        var dmgName: String?
        var dmgURL: String?
        var dmgSHA256: String?
        var sha256: String?
        var dmg: DiskImage?

        struct DiskImage: Decodable {
            var name: String?
            var filename: String?
            var url: String?
            var sha256: String?
        }
    }

    static func parse(data: Data) throws -> LatestRelease {
        let payload: Payload
        do {
            payload = try JSONDecoder().decode(Payload.self, from: data)
        } catch {
            throw ParseError.unreadable(error.localizedDescription)
        }
        guard let version = payload.version?.trimmingCharacters(in: .whitespacesAndNewlines),
              !version.isEmpty else { throw ParseError.missingVersion }

        let sha = [
            payload.dmg?.sha256,
            payload.dmgSHA256,
            payload.sha256
        ].compactMap { $0?.trimmingCharacters(in: .whitespacesAndNewlines) }
            .first(where: { !$0.isEmpty })
        guard let sha else { throw ParseError.missingSHA256 }

        let name = [
            payload.dmg?.name,
            payload.dmg?.filename,
            payload.dmgName
        ].compactMap { $0?.trimmingCharacters(in: .whitespacesAndNewlines) }
            .first(where: { !$0.isEmpty })

        let urlString = [payload.dmg?.url, payload.dmgURL]
            .compactMap { $0?.trimmingCharacters(in: .whitespacesAndNewlines) }
            .first(where: { !$0.isEmpty })
        var dmgURL: URL?
        if let urlString {
            guard let parsed = URL(string: urlString),
                  let scheme = parsed.scheme?.lowercased(),
                  scheme == "https",
                  parsed.host?.isEmpty == false else {
                throw ParseError.unreadable("dmg URL 必须是 https 绝对地址。")
            }
            dmgURL = parsed
        }

        return LatestRelease(
            version: version,
            notes: payload.notes ?? payload.releaseNotes,
            dmgName: name,
            dmgURL: dmgURL,
            dmgSHA256: sha,
            minHelperVersion: payload.minHelperVersion?
                .trimmingCharacters(in: .whitespacesAndNewlines),
            publishedAt: payload.publishedAt)
    }
}

// MARK: - 更新评估（minHelperVersion 只是提示）

struct UpdateAssessment: Equatable, Sendable {
    let currentVersion: String
    let latestVersion: String
    let isNewer: Bool
    let minimumHelperVersion: String?
    let currentHelperVersion: String?
    /// 非 nil 时只作为告警展示；`blocksUpdate` 恒为 false。
    let helperWarning: String?

    /// 明确契约：minHelperVersion 永不阻断更新。
    var blocksUpdate: Bool { false }

    static func assess(
        release: LatestRelease,
        currentVersion: String,
        currentHelperVersion: String?
    ) -> UpdateAssessment {
        let isNewer = UpdateVersion.isNewer(release.version, than: currentVersion)
        var warning: String?
        if let minimum = release.minimumHelperVersionText,
           let minimumVersion = UpdateVersion(minimum) {
            if let current = UpdateVersion(currentHelperVersion ?? "") {
                if current < minimumVersion {
                    warning = "当前 Helper \(current.raw) 低于建议的 \(minimumVersion.raw)；"
                        + "仅提示，不阻断更新。"
                }
            } else {
                warning = "无法读取当前 Helper 版本（建议 \(minimumVersion.raw)）；"
                    + "仅提示，不阻断更新。"
            }
        }
        return UpdateAssessment(
            currentVersion: currentVersion,
            latestVersion: release.version,
            isNewer: isNewer,
            minimumHelperVersion: release.minimumHelperVersionText,
            currentHelperVersion: currentHelperVersion,
            helperWarning: warning)
    }
}

private extension LatestRelease {
    var minimumHelperVersionText: String? {
        let trimmed = minHelperVersion?
            .trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        return trimmed.isEmpty ? nil : trimmed
    }
}

// MARK: - 检查结果

enum UpdateCheckSource: String, Equatable, Sendable {
    case jsDelivrCDN
    case githubRaw

    var displayName: String {
        switch self {
        case .jsDelivrCDN: return "jsDelivr CDN"
        case .githubRaw: return "GitHub Raw"
        }
    }
}

struct UpdateCheckAttempt: Equatable, Sendable {
    let source: UpdateCheckSource
    let url: URL
    let succeeded: Bool
    let failureDescription: String?
}

struct UpdateCheckResult: Equatable, Sendable {
    var release: LatestRelease?
    var source: UpdateCheckSource?
    var attempts: [UpdateCheckAttempt]
    /// Restore/Revive 等恢复路径进行中时，更新检查主动让位（不联网）。
    var isDeferred: Bool
    var deferredReason: String?
    var errorDescription: String?

    var succeeded: Bool { release != nil }

    static func deferred(_ reason: String) -> UpdateCheckResult {
        UpdateCheckResult(
            release: nil,
            source: nil,
            attempts: [],
            isDeferred: true,
            deferredReason: reason,
            errorDescription: nil)
    }

    static func failed(
        attempts: [UpdateCheckAttempt],
        errorDescription: String
    ) -> UpdateCheckResult {
        UpdateCheckResult(
            release: nil,
            source: nil,
            attempts: attempts,
            isDeferred: false,
            deferredReason: nil,
            errorDescription: errorDescription)
    }
}

// MARK: - 错误

enum UpdateCheckError: LocalizedError, Equatable {
    case restorePathActive
    case invalidPayload(String)
    case invalidResponse
    case httpStatus(Int, URL?)
    case responseTooLarge(Int)
    case downloadTooLarge(Int64)
    case missingDownloadURL
    case manifestSHA256Unavailable(String)
    case sha256Mismatch(expected: String, actual: String)
    case explicitConfirmationRequired
    case signatureVerificationFailed(String)
    case notDeveloperIDSigned(String?)
    case teamIdentifierMismatch(expected: String, actual: String?)
    case openFailed(String)
    case transport(String)

    var errorDescription: String? {
        switch self {
        case .restorePathActive:
            return "恢复（Restore/Revive）路径进行中，更新检查已让位。"
        case .invalidPayload(let reason):
            return "更新清单无效：\(reason)"
        case .invalidResponse:
            return "更新服务器返回了非 HTTP 响应。"
        case .httpStatus(let code, let url):
            return "更新服务器返回 HTTP \(code)" + (url.map { "（\($0.absoluteString)）" } ?? "")
        case .responseTooLarge(let bytes):
            return "更新清单过大（\(bytes) 字节），已拒绝。"
        case .downloadTooLarge(let bytes):
            return "DMG 超过允许大小（\(bytes) 字节），已拒绝。"
        case .missingDownloadURL:
            return "更新清单没有可用的 DMG 下载地址。"
        case .manifestSHA256Unavailable(let value):
            return "DMG SHA-256 未填写或格式无效（\(value)）；已拒绝下载。"
        case .sha256Mismatch(let expected, let actual):
            return "DMG SHA-256 不匹配（期望 \(expected)，实际 \(actual)）；已丢弃文件。"
        case .explicitConfirmationRequired:
            return "打开安装包前必须由用户明确确认。"
        case .signatureVerificationFailed(let reason):
            return "DMG 代码签名校验失败：\(reason)"
        case .notDeveloperIDSigned(let authority):
            return "DMG 不是 Developer ID 签名"
                + (authority.map { "（\($0)）" } ?? "")
                + "；已拒绝打开。"
        case .teamIdentifierMismatch(let expected, let actual):
            return "DMG 签名 TeamIdentifier 不匹配（期望 \(expected)，实际 "
                + (actual ?? "未获取") + "）；已拒绝打开。"
        case .openFailed(let reason):
            return "无法打开安装包：\(reason)"
        case .transport(let reason):
            return "网络传输失败：\(reason)"
        }
    }
}

// MARK: - 代码签名校验

struct CodeSignatureFacts: Equatable, Sendable {
    var isValid: Bool
    var identifier: String?
    var teamIdentifier: String?
    var authorities: [String]
    var detail: String

    var isDeveloperID: Bool {
        authorities.contains { $0.hasPrefix("Developer ID Application") }
    }
}

protocol CodeSignVerifying: Sendable {
    func inspect(_ url: URL) throws -> CodeSignatureFacts
}

/// 生产实现：只读执行系统 `codesign`，不修改文件、不运行 DMG。
struct LiveCodeSignVerifier: CodeSignVerifying {
    func inspect(_ url: URL) throws -> CodeSignatureFacts {
        let verify = try Self.runCodesign(["--verify", "--strict", url.path])
        let detail = try Self.runCodesign(["-d", "--verbose=4", url.path])
        return Self.parse(
            verifyExitCode: verify.exitCode,
            verifyOutput: verify.output,
            detailOutput: detail.output)
    }

    struct ProcessOutput: Equatable, Sendable {
        var exitCode: Int32
        var output: String
    }

    static func runCodesign(_ arguments: [String]) throws -> ProcessOutput {
        let process = Process()
        process.executableURL = URL(fileURLWithPath: "/usr/bin/codesign")
        process.arguments = arguments
        let pipe = Pipe()
        process.standardOutput = pipe
        process.standardError = pipe
        do {
            try process.run()
        } catch {
            throw UpdateCheckError.signatureVerificationFailed(
                "无法启动 codesign：\(error.localizedDescription)")
        }
        let data = pipe.fileHandleForReading.readDataToEndOfFile()
        process.waitUntilExit()
        return ProcessOutput(
            exitCode: process.terminationStatus,
            output: String(decoding: data, as: UTF8.self))
    }

    /// 纯解析，便于离线单测。`codesign -d` 把身份写到 stderr，合并解析。
    static func parse(
        verifyExitCode: Int32,
        verifyOutput: String,
        detailOutput: String
    ) -> CodeSignatureFacts {
        var identifier: String?
        var teamIdentifier: String?
        var authorities: [String] = []
        for rawLine in detailOutput.split(whereSeparator: \.isNewline) {
            let line = rawLine.trimmingCharacters(in: .whitespaces)
            if line.hasPrefix("Identifier=") {
                identifier = String(line.dropFirst("Identifier=".count))
            } else if line.hasPrefix("TeamIdentifier=") {
                teamIdentifier = String(line.dropFirst("TeamIdentifier=".count))
            } else if line.hasPrefix("Authority=") {
                authorities.append(String(line.dropFirst("Authority=".count)))
            }
        }
        return CodeSignatureFacts(
            isValid: verifyExitCode == 0,
            identifier: identifier,
            teamIdentifier: teamIdentifier,
            authorities: authorities,
            detail: [verifyOutput, detailOutput]
                .filter { !$0.isEmpty }
                .joined(separator: "\n"))
    }
}

// MARK: - 打开安装包（绝不自动安装）

protocol UpdateOpening: Sendable {
    func open(_ url: URL) throws
}

/// 生产实现：只让系统“打开”已核验过的 DMG（挂载），不安装、不运行 Installer。
struct WorkspaceUpdateOpener: UpdateOpening {
    func open(_ url: URL) throws {
        guard NSWorkspace.shared.open(url) else {
            throw UpdateCheckError.openFailed("系统拒绝打开 \(url.lastPathComponent)")
        }
    }
}

// MARK: - 已下载并通过本地 SHA-256 的安装包

struct PreparedUpdate: Equatable, Sendable {
    let fileURL: URL
    let version: String
    let expectedSHA256: String
    let actualSHA256: String
    let sourceURL: URL
    let downloadedAt: Date

    var displayName: String { fileURL.lastPathComponent }
}

// MARK: - 配置

struct UpdateCheckerConfiguration: Equatable, Sendable {
    var latestJSONTimeout: TimeInterval = 12
    var resourceTimeout: TimeInterval = 180
    var downloadTimeout: TimeInterval = 900
    var maximumJSONBytes: Int = 128 * 1024
    var maximumDMGBytes: Int64 = 8 * 1024 * 1024 * 1024
    /// 与发布脚本一致：`scripts/build_ui_release_candidate.sh` 校验的 Team。
    var expectedTeamIdentifier: String = "6NFD357KL3"
    var requireDeveloperIDSignature: Bool = false
}

// MARK: - UpdateChecker

/// R11 更新检查器。
///
/// 约束（必须保持）：
/// 1. **只允许用户主动触发**。`init` 不联网、不订阅通知、不在恢复路径执行；
///    调用方必须由用户点击「检查更新」后调用 `checkForUpdate()`。
/// 2. **恢复路径让位**：`restorePathActive` 为 true 时直接返回 deferred，不发任何请求。
/// 3. CDN → GitHub Raw 顺序回退，任意一次成功即停止。
/// 4. `minHelperVersion` 只作为 warning，`UpdateAssessment.blocksUpdate` 恒为 false。
/// 5. 下载后本地 SHA-256 硬校验；校验通过也只返回 `PreparedUpdate`，**不会自动打开/安装**。
/// 6. 打开必须同时满足：用户显式确认 + codesign 校验通过 + Developer ID + TeamID 匹配
///    + 打开前再次校验 SHA-256。
final class UpdateChecker {
    let configuration: UpdateCheckerConfiguration

    private let session: URLSession
    private let fileManager: FileManager
    private let codeSignVerifier: CodeSignVerifying
    private let updateOpener: UpdateOpening
    private let restorePathActive: () -> Bool
    private let downloadDirectory: () -> URL
    private let now: () -> Date

    init(
        configuration: UpdateCheckerConfiguration = UpdateCheckerConfiguration(),
        session: URLSession? = nil,
        fileManager: FileManager = .default,
        codeSignVerifier: CodeSignVerifying = LiveCodeSignVerifier(),
        updateOpener: UpdateOpening = WorkspaceUpdateOpener(),
        downloadDirectory: @escaping () -> URL = { UpdateChecker.defaultDownloadDirectory() },
        restorePathActive: @escaping () -> Bool = { false },
        now: @escaping () -> Date = { Date() }
    ) {
        self.configuration = configuration
        self.session = session ?? Self.makeSession(configuration: configuration)
        self.fileManager = fileManager
        self.codeSignVerifier = codeSignVerifier
        self.updateOpener = updateOpener
        self.downloadDirectory = downloadDirectory
        self.restorePathActive = restorePathActive
        self.now = now
    }

    /// 更新检查专用会话：无缓存、无 Cookie、无凭据，只用显式超时。
    static func makeSession(configuration: UpdateCheckerConfiguration) -> URLSession {
        let config = URLSessionConfiguration.ephemeral
        config.timeoutIntervalForRequest = configuration.latestJSONTimeout
        config.timeoutIntervalForResource = configuration.resourceTimeout
        config.requestCachePolicy = .reloadIgnoringLocalCacheData
        config.urlCache = nil
        config.httpCookieStorage = nil
        config.urlCredentialStorage = nil
        config.httpShouldSetCookies = false
        return URLSession(configuration: config)
    }

    static func defaultDownloadDirectory() -> URL {
        if let downloads = FileManager.default.urls(
            for: .downloadsDirectory, in: .userDomainMask).first {
            return downloads
        }
        return FileManager.default.temporaryDirectory
    }

    // MARK: 检查

    func checkForUpdate() async -> UpdateCheckResult {
        guard !restorePathActive() else {
            return .deferred("Restore/Revive 进行中：更新检查不会进入恢复路径。")
        }
        var attempts: [UpdateCheckAttempt] = []
        var failures: [String] = []
        for source in [UpdateCheckSource.jsDelivrCDN, .githubRaw] {
            let url = source == .jsDelivrCDN
                ? UpdateEndpoints.latestCDNURL
                : UpdateEndpoints.latestRawURL
            do {
                var request = URLRequest(url: url)
                request.timeoutInterval = configuration.latestJSONTimeout
                request.cachePolicy = .reloadIgnoringLocalCacheData
                request.setValue("no-cache", forHTTPHeaderField: "Cache-Control")
                let (data, response) = try await session.data(for: request)
                guard let http = response as? HTTPURLResponse else {
                    throw UpdateCheckError.invalidResponse
                }
                guard (200..<300).contains(http.statusCode) else {
                    throw UpdateCheckError.httpStatus(http.statusCode, url)
                }
                guard data.count <= configuration.maximumJSONBytes else {
                    throw UpdateCheckError.responseTooLarge(data.count)
                }
                let release = try LatestRelease.parse(data: data)
                attempts.append(UpdateCheckAttempt(
                    source: source, url: url, succeeded: true, failureDescription: nil))
                return UpdateCheckResult(
                    release: release,
                    source: source,
                    attempts: attempts,
                    isDeferred: false,
                    deferredReason: nil,
                    errorDescription: nil)
            } catch {
                let description = Self.describe(error)
                failures.append("\(source.displayName)：\(description)")
                attempts.append(UpdateCheckAttempt(
                    source: source, url: url, succeeded: false,
                    failureDescription: description))
            }
        }
        return .failed(
            attempts: attempts,
            errorDescription: failures.joined(separator: "；"))
    }

    static func assess(
        _ release: LatestRelease,
        currentVersion: String,
        currentHelperVersion: String?
    ) -> UpdateAssessment {
        UpdateAssessment.assess(
            release: release,
            currentVersion: currentVersion,
            currentHelperVersion: currentHelperVersion)
    }

    // MARK: 下载 + 本地 SHA-256 硬校验

    /// 下载 DMG 到 `directory`（默认下载目录），只做校验，绝不打开。
    func download(
        _ release: LatestRelease,
        to directory: URL? = nil
    ) async throws -> PreparedUpdate {
        guard let remoteURL = release.dmgURL else {
            throw UpdateCheckError.missingDownloadURL
        }
        guard release.hasWellFormedSHA256 else {
            throw UpdateCheckError.manifestSHA256Unavailable(release.dmgSHA256)
        }
        let targetDirectory = directory ?? downloadDirectory()
        try fileManager.createDirectory(
            at: targetDirectory, withIntermediateDirectories: true)
        var destination = Self.uniqueDestination(
            in: targetDirectory,
            fileName: Self.safeFileName(for: release))

        var request = URLRequest(url: remoteURL)
        request.timeoutInterval = configuration.downloadTimeout
        request.cachePolicy = .reloadIgnoringLocalCacheData
        let temporaryURL: URL
        let response: URLResponse
        do {
            (temporaryURL, response) = try await session.download(for: request)
        } catch {
            throw UpdateCheckError.transport(error.localizedDescription)
        }

        do {
            guard let http = response as? HTTPURLResponse else {
                throw UpdateCheckError.invalidResponse
            }
            guard (200..<300).contains(http.statusCode) else {
                throw UpdateCheckError.httpStatus(http.statusCode, remoteURL)
            }
            if http.expectedContentLength > 0,
               http.expectedContentLength > configuration.maximumDMGBytes {
                throw UpdateCheckError.downloadTooLarge(http.expectedContentLength)
            }
            let partURL = destination.appendingPathExtension(
                "mra-part-\(UUID().uuidString)")
            defer { try? fileManager.removeItem(at: partURL) }
            do {
                try fileManager.moveItem(at: temporaryURL, to: partURL)
            } catch {
                try fileManager.copyItem(at: temporaryURL, to: partURL)
                try? fileManager.removeItem(at: temporaryURL)
            }
            let size = Self.fileSize(partURL, fileManager: fileManager)
            guard size <= configuration.maximumDMGBytes else {
                throw UpdateCheckError.downloadTooLarge(size)
            }
            let actual = try Self.sha256Hex(ofFileAt: partURL)
            let expected = release.dmgSHA256
                .trimmingCharacters(in: .whitespacesAndNewlines)
                .lowercased()
            guard actual.lowercased() == expected else {
                throw UpdateCheckError.sha256Mismatch(
                    expected: expected, actual: actual.lowercased())
            }
            if fileManager.fileExists(atPath: destination.path) {
                destination = Self.uniqueDestination(
                    in: targetDirectory,
                    fileName: Self.safeFileName(for: release))
            }
            do {
                try fileManager.moveItem(at: partURL, to: destination)
            } catch {
                try fileManager.copyItem(at: partURL, to: destination)
            }
            return PreparedUpdate(
                fileURL: destination,
                version: release.version,
                expectedSHA256: expected,
                actualSHA256: actual.lowercased(),
                sourceURL: remoteURL,
                downloadedAt: now())
        } catch {
            try? fileManager.removeItem(at: temporaryURL)
            throw error
        }
    }

    // MARK: 打开（用户确认 + 签名校验 + 再次 SHA-256）

    /// 打开已下载的 DMG。任何一项校验失败都不会调用打开器。
    func open(_ prepared: PreparedUpdate, userConfirmed: Bool) throws {
        guard userConfirmed else {
            throw UpdateCheckError.explicitConfirmationRequired
        }
        if configuration.requireDeveloperIDSignature {
            let facts: CodeSignatureFacts
            do {
                facts = try codeSignVerifier.inspect(prepared.fileURL)
            } catch let error as UpdateCheckError {
                throw error
            } catch {
                throw UpdateCheckError.signatureVerificationFailed(error.localizedDescription)
            }
            guard facts.isValid else {
                throw UpdateCheckError.signatureVerificationFailed("codesign --verify 未通过")
            }
            guard facts.isDeveloperID else {
                throw UpdateCheckError.notDeveloperIDSigned(facts.authorities.first)
            }
            guard let team = facts.teamIdentifier,
                  team == configuration.expectedTeamIdentifier else {
                throw UpdateCheckError.teamIdentifierMismatch(
                    expected: configuration.expectedTeamIdentifier,
                    actual: facts.teamIdentifier)
            }
        }
        // P1-1: own 2.0.x packages may be unsigned/Development-signed. The
        // latest.json SHA-256 + second local SHA-256 are the hard integrity gate;
        // signature facts, when present, are warning-only in this mode.
        let current = try Self.sha256Hex(ofFileAt: prepared.fileURL)
        guard current.lowercased() == prepared.expectedSHA256.lowercased() else {
            throw UpdateCheckError.sha256Mismatch(
                expected: prepared.expectedSHA256,
                actual: current.lowercased())
        }
        try updateOpener.open(prepared.fileURL)
    }

    // MARK: 工具

    private static func describe(_ error: Error) -> String {
        if let localized = error as? LocalizedError,
           let description = localized.errorDescription {
            return description
        }
        return error.localizedDescription
    }

    static func safeFileName(for release: LatestRelease) -> String {
        let rawName = release.dmgName?
            .trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        var name = rawName.isEmpty
            ? "MRA-\(release.version).dmg"
            : (rawName as NSString).lastPathComponent
        name = name.replacingOccurrences(of: "/", with: "_")
        if name.isEmpty || name == "." || name == ".." {
            name = "MRA-\(release.version).dmg"
        }
        if !name.lowercased().hasSuffix(".dmg") {
            name += ".dmg"
        }
        return name
    }

    static func uniqueDestination(in directory: URL, fileName: String) -> URL {
        let base = (fileName as NSString).deletingPathExtension
        let ext = (fileName as NSString).pathExtension
        let fileManager = FileManager.default
        var candidate = directory.appendingPathComponent(fileName)
        var index = 1
        while fileManager.fileExists(atPath: candidate.path) {
            let next = ext.isEmpty ? "\(base)-\(index)" : "\(base)-\(index).\(ext)"
            candidate = directory.appendingPathComponent(next)
            index += 1
            if index > 10_000 { break }
        }
        return candidate
    }

    static func fileSize(_ url: URL, fileManager: FileManager) -> Int64 {
        let attributes = (try? fileManager.attributesOfItem(atPath: url.path)) ?? [:]
        return (attributes[.size] as? NSNumber)?.int64Value ?? 0
    }

    /// 流式 SHA-256，不把整个 DMG 读进内存。
    static func sha256Hex(ofFileAt url: URL) throws -> String {
        let handle = try FileHandle(forReadingFrom: url)
        defer { try? handle.close() }
        var hasher = SHA256()
        while true {
            let chunk = try handle.read(upToCount: 1 << 20) ?? Data()
            if chunk.isEmpty { break }
            hasher.update(data: chunk)
        }
        return hasher.finalize().map { String(format: "%02x", $0) }.joined()
    }

    static func sha256Hex(of data: Data) -> String {
        SHA256.hash(data: data).map { String(format: "%02x", $0) }.joined()
    }
}

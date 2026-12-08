import Foundation

// MARK: - 来源

/// Apple 签名查询来源。顺序即回退顺序：gdmf → mesu → ipsw.me（仅回退）。
enum AppleSigningProviderKind: String, CaseIterable, Equatable, Sendable {
    case gdmf
    case mesu
    case ipswMe

    var displayName: String {
        switch self {
        case .gdmf: return "gdmf"
        case .mesu: return "mesu"
        case .ipswMe: return "ipsw.me"
        }
    }

    /// gdmf / mesu 是 Apple 自己的服务；ipsw.me 只是第三方回退索引。
    var isAppleService: Bool { self != .ipswMe }
}

// MARK: - 网络入口

/// Apple 签名查询的只读 GET 入口。
///
/// 说明（保持诚实）：
/// - gdmf 是 Apple 官方软件查询服务，提供“当前签名版本 + Build”，通常不含
///   per-device IPSW 直链，所以 URL 可能需要后续来源补齐；
/// - mesu 是 Apple Mobile Asset 服务，提供完整的资产目录（含 Apple CDN 直链）；
/// - ipsw.me 仅在前两者都拿不到“版本 + 直链”时回退，绝不优先使用。
struct AppleSigningEndpoints: Equatable, Sendable {
    var gdmfURL = URL(string: "https://gdmf.apple.com/v2/pmv")!
    var mesuURL = URL(
        string: "https://mesu.apple.com/assets/com_apple_MobileAsset_MacSoftwareUpdate/com_apple_MobileAsset_MacSoftwareUpdate.xml")!
    /// 后接 `<modelIdentifier>?type=ipsw`。
    var ipswMeDeviceBase = "https://api.ipsw.me/v4/device"

    func ipswMeURL(modelIdentifier: String) -> URL? {
        URL(string: "\(ipswMeDeviceBase)/\(modelIdentifier)?type=ipsw")
    }
}

/// Apple / Apple CDN 主机判定。只用于展示“官方直链”标识，不作为信任依据。
enum AppleIPSWURL {
    static let officialHostSuffixes = ["apple.com", "cdn-apple.com"]

    static func isAppleHost(_ url: URL?) -> Bool {
        guard let host = url?.host?.lowercased(), !host.isEmpty else { return false }
        return officialHostSuffixes.contains { suffix in
            host == suffix || host.hasSuffix("." + suffix)
        }
    }
}

// MARK: - 记录

struct AppleSignedFirmware: Equatable, Sendable {
    var version: String
    var build: String?
    var ipswURL: URL?
    var isSigned: Bool
    var postingDate: Date?
}

// MARK: - 提供者协议

protocol AppleSigningProviding: Sendable {
    var kind: AppleSigningProviderKind { get }
    func fetch(modelIdentifier: String) async throws -> [AppleSignedFirmware]
}

// MARK: - 错误

enum AppleSigningLookupFailure: Error, Equatable, LocalizedError {
    case timeout
    case invalidResponse
    case httpStatus(Int)
    case invalidPayload(String)
    case providerUnavailable(String)

    var errorDescription: String? {
        switch self {
        case .timeout: return "查询超时"
        case .invalidResponse: return "非 HTTP 响应"
        case .httpStatus(let code): return "HTTP \(code)"
        case .invalidPayload(let reason): return "响应无法解析：\(reason)"
        case .providerUnavailable(let reason): return "来源不可用：\(reason)"
        }
    }
}

// MARK: - 超时包装（静默降级依赖它）

enum AppleSigningTimeout {
    static func run<T: Sendable>(
        seconds: TimeInterval,
        operation: @escaping @Sendable () async throws -> T
    ) async throws -> T {
        guard seconds > 0 else { return try await operation() }
        return try await withThrowingTaskGroup(of: T.self) { group in
            group.addTask { try await operation() }
            group.addTask {
                try await Task.sleep(nanoseconds: UInt64(seconds * 1_000_000_000))
                throw AppleSigningLookupFailure.timeout
            }
            defer { group.cancelAll() }
            guard let value = try await group.next() else {
                throw AppleSigningLookupFailure.timeout
            }
            return value
        }
    }
}

// MARK: - HTTP 工具

private enum AppleSigningHTTP {
    static func get(
        _ url: URL,
        session: URLSession,
        timeout: TimeInterval,
        accept: String
    ) async throws -> Data {
        var request = URLRequest(url: url)
        request.timeoutInterval = timeout
        request.cachePolicy = .reloadIgnoringLocalCacheData
        request.httpMethod = "GET"
        request.setValue(accept, forHTTPHeaderField: "Accept")
        let (data, response) = try await session.data(for: request)
        guard let http = response as? HTTPURLResponse else {
            throw AppleSigningLookupFailure.invalidResponse
        }
        guard (200..<300).contains(http.statusCode) else {
            throw AppleSigningLookupFailure.httpStatus(http.statusCode)
        }
        return data
    }
}

private enum AppleSigningDate {
    static func parse(_ raw: Any?) -> Date? {
        guard let text = raw as? String, !text.isEmpty else { return nil }
        let formatter = ISO8601DateFormatter()
        formatter.formatOptions = [.withInternetDateTime, .withFractionalSeconds]
        if let date = formatter.date(from: text) { return date }
        formatter.formatOptions = [.withInternetDateTime]
        return formatter.date(from: text)
    }
}

// MARK: - gdmf（首选）

/// Apple 软件查询服务。文档：`https://gdmf.apple.com/v2/pmv`。
/// 只读取 `PublicAssetSets` / `AssetSets` 下的 macOS 列表，按 SupportedDevices 过滤机型。
struct GDMFSigningProvider: AppleSigningProviding {
    var kind: AppleSigningProviderKind { .gdmf }

    let session: URLSession
    var endpoints = AppleSigningEndpoints()
    var requestTimeout: TimeInterval = 6

    func fetch(modelIdentifier: String) async throws -> [AppleSignedFirmware] {
        let data = try await AppleSigningHTTP.get(
            endpoints.gdmfURL, session: session, timeout: requestTimeout,
            accept: "application/json")
        return try GDMFParser.parse(
            data: data, modelIdentifier: modelIdentifier, now: Date())
    }
}

enum GDMFParser {
    static let assetSetKeys = ["PublicAssetSets", "AssetSets"]
    static let osKeys = ["macOS", "Mac"]

    static func parse(
        data: Data,
        modelIdentifier: String,
        now: Date
    ) throws -> [AppleSignedFirmware] {
        guard let root = try? JSONSerialization.jsonObject(with: data) as? [String: Any] else {
            throw AppleSigningLookupFailure.invalidPayload("gdmf JSON 结构无效")
        }
        // 优先“Public”普通用户可升级的版本；只有 Public 为空时才看 MDM AssetSets。
        for assetSetKey in assetSetKeys {
            guard let assetSet = root[assetSetKey] as? [String: Any] else { continue }
            var records: [AppleSignedFirmware] = []
            for osKey in osKeys {
                guard let entries = assetSet[osKey] as? [[String: Any]] else { continue }
                for entry in entries {
                    guard let version = entry["ProductVersion"] as? String,
                          !version.isEmpty else { continue }
                    let supported = entry["SupportedDevices"] as? [String] ?? []
                    guard supported.isEmpty
                            || supported.contains(where: {
                                $0.caseInsensitiveCompare(modelIdentifier) == .orderedSame
                            }) else { continue }
                    let expiration = AppleSigningDate.parse(entry["ExpirationDate"])
                    let signed = expiration.map { $0 > now } ?? true
                    records.append(AppleSignedFirmware(
                        version: version,
                        build: entry["Build"] as? String,
                        ipswURL: nil,
                        isSigned: signed,
                        postingDate: AppleSigningDate.parse(entry["PostingDate"])))
                }
            }
            if !records.isEmpty { return records }
        }
        return []
    }
}

// MARK: - mesu（次选）

/// Apple Mobile Asset 服务资产目录。只读取资产版本与绝对直链，不下载资产。
struct MESUSigningProvider: AppleSigningProviding {
    var kind: AppleSigningProviderKind { .mesu }

    let session: URLSession
    var endpoints = AppleSigningEndpoints()
    var requestTimeout: TimeInterval = 6

    func fetch(modelIdentifier: String) async throws -> [AppleSignedFirmware] {
        let data = try await AppleSigningHTTP.get(
            endpoints.mesuURL, session: session, timeout: requestTimeout,
            accept: "application/xml, application/json, */*")
        return try MESUParser.parse(data: data, modelIdentifier: modelIdentifier)
    }
}

enum MESUParser {
    static func parse(data: Data, modelIdentifier: String) throws -> [AppleSignedFirmware] {
        let root = try object(from: data)
        let assets = (root["Assets"] as? [[String: Any]])
            ?? (root["AssetSets"] as? [[String: Any]])
            ?? []
        var records: [AppleSignedFirmware] = []
        for asset in assets {
            let version = (asset["OSVersion"] as? String)
                ?? (asset["ProductVersion"] as? String)
                ?? (asset["Version"] as? String)
            guard let version, !version.isEmpty else { continue }
            let models = (asset["SupportedDeviceModels"] as? [String])
                ?? (asset["SupportedDevices"] as? [String])
                ?? (asset["DeviceModels"] as? [String])
                ?? []
            guard models.isEmpty
                    || models.contains(where: {
                        $0.caseInsensitiveCompare(modelIdentifier) == .orderedSame
                    }) else { continue }
            let base = (asset["__BaseURL"] as? String) ?? (asset["BaseURL"] as? String)
            let relative = (asset["__RelativePath"] as? String)
                ?? (asset["RelativePath"] as? String)
            let url = absoluteURL(base: base, relative: relative)
            records.append(AppleSignedFirmware(
                version: version,
                build: (asset["Build"] as? String) ?? (asset["BuildVersion"] as? String),
                ipswURL: url,
                isSigned: true,
                postingDate: AppleSigningDate.parse(asset["PostingDate"])))
        }
        return records
    }

    private static func object(from data: Data) throws -> [String: Any] {
        if let plist = try? PropertyListSerialization.propertyList(
            from: data, options: [], format: nil) as? [String: Any] {
            return plist
        }
        if let json = try? JSONSerialization.jsonObject(with: data) as? [String: Any] {
            return json
        }
        throw AppleSigningLookupFailure.invalidPayload("mesu 资产目录无法解析")
    }

    private static func absoluteURL(base: String?, relative: String?) -> URL? {
        guard let base, !base.isEmpty else { return nil }
        guard let relative, !relative.isEmpty else { return URL(string: base) }
        let separator = base.hasSuffix("/") ? "" : "/"
        return URL(string: base + separator + relative)
    }
}

// MARK: - ipsw.me（仅回退）

/// 第三方索引。只有在 Apple 自身来源无法给出“版本 + 官方直链”时才请求。
struct IPSWMeSigningProvider: AppleSigningProviding {
    var kind: AppleSigningProviderKind { .ipswMe }

    let session: URLSession
    var endpoints = AppleSigningEndpoints()
    var requestTimeout: TimeInterval = 6

    private struct Payload: Decodable {
        struct Firmware: Decodable {
            var version: String
            var buildid: String?
            var url: String?
            var signed: Bool?
        }
        var firmwares: [Firmware]
    }

    func fetch(modelIdentifier: String) async throws -> [AppleSignedFirmware] {
        guard let url = endpoints.ipswMeURL(modelIdentifier: modelIdentifier) else {
            throw AppleSigningLookupFailure.invalidPayload("机型标识无法构造 ipsw.me URL")
        }
        let data = try await AppleSigningHTTP.get(
            url, session: session, timeout: requestTimeout,
            accept: "application/json")
        let payload: Payload
        do {
            payload = try JSONDecoder().decode(Payload.self, from: data)
        } catch {
            throw AppleSigningLookupFailure.invalidPayload("ipsw.me JSON 无法解析")
        }
        return payload.firmwares.map { firmware in
            AppleSignedFirmware(
                version: firmware.version,
                build: firmware.buildid,
                ipswURL: firmware.url.flatMap(URL.init(string:)),
                isSigned: firmware.signed ?? false,
                postingDate: nil)
        }
    }
}

// MARK: - 缓存（离线优先）

struct CachedAppleSigning: Codable, Equatable, Sendable {
    var modelIdentifier: String
    var latestSignedVersion: String
    var build: String?
    var ipswURLString: String?
    var versionSourceRaw: String?
    var urlSourceRaw: String?
    var savedAt: Date
}

protocol AppleSigningCaching: AnyObject {
    func load(modelIdentifier: String) -> CachedAppleSigning?
    func save(_ entry: CachedAppleSigning)
}

/// 磁盘缓存：只写 Application Support 下自己的 JSON，失败全部静默。
final class FileAppleSigningCache: AppleSigningCaching {
    private let directory: URL
    private let fileManager: FileManager
    private let lock = NSLock()
    static let fileName = "apple-signing-cache.json"

    init(
        directory: URL = AppSupportLocations.directory(),
        fileManager: FileManager = .default
    ) {
        self.directory = directory
        self.fileManager = fileManager
    }

    private var fileURL: URL {
        directory.appendingPathComponent(Self.fileName, isDirectory: false)
    }

    func load(modelIdentifier: String) -> CachedAppleSigning? {
        lock.lock()
        defer { lock.unlock() }
        guard let data = try? Data(contentsOf: fileURL),
              let entries = try? JSONDecoder().decode([CachedAppleSigning].self, from: data) else {
            return nil
        }
        return entries.first {
            $0.modelIdentifier.caseInsensitiveCompare(modelIdentifier) == .orderedSame
        }
    }

    func save(_ entry: CachedAppleSigning) {
        lock.lock()
        defer { lock.unlock() }
        var entries: [CachedAppleSigning] = []
        if let data = try? Data(contentsOf: fileURL),
           let decoded = try? JSONDecoder().decode([CachedAppleSigning].self, from: data) {
            entries = decoded
        }
        entries.removeAll {
            $0.modelIdentifier.caseInsensitiveCompare(entry.modelIdentifier) == .orderedSame
        }
        entries.append(entry)
        entries = Array(entries.suffix(20))
        guard let data = try? JSONEncoder().encode(entries) else { return }
        try? fileManager.createDirectory(at: directory, withIntermediateDirectories: true)
        try? data.write(to: fileURL, options: [.atomic])
        try? fileManager.setAttributes(
            [.posixPermissions: 0o600], ofItemAtPath: fileURL.path)
    }
}

final class InMemoryAppleSigningCache: AppleSigningCaching {
    private var entries: [String: CachedAppleSigning]
    private let lock = NSLock()

    init(entries: [CachedAppleSigning] = []) {
        var map: [String: CachedAppleSigning] = [:]
        for entry in entries {
            map[entry.modelIdentifier.lowercased()] = entry
        }
        self.entries = map
    }

    func load(modelIdentifier: String) -> CachedAppleSigning? {
        lock.lock()
        defer { lock.unlock() }
        return entries[modelIdentifier.lowercased()]
    }

    func save(_ entry: CachedAppleSigning) {
        lock.lock()
        defer { lock.unlock() }
        entries[entry.modelIdentifier.lowercased()] = entry
    }
}

// MARK: - 查询结果

struct AppleSigningAttempt: Equatable, Sendable {
    let kind: AppleSigningProviderKind
    let succeeded: Bool
    let detail: String
}

struct AppleSigningLookupResult: Equatable, Sendable {
    var modelIdentifier: String?
    var latestSignedVersion: String?
    var build: String?
    var ipswURL: URL?
    var ipswURLIsAppleOfficialHost: Bool
    var versionSource: AppleSigningProviderKind?
    var urlSource: AppleSigningProviderKind?
    var isFromCache: Bool
    /// 超时/失败/缺直链时静默降级；调用方照常显示“已连接”与恢复入口。
    var isDegraded: Bool
    var attempts: [AppleSigningAttempt]
    var message: String?

    var hasResult: Bool { latestSignedVersion != nil }
    var canCopyIPSWURL: Bool { ipswURL != nil }
    var copyableIPSWURLText: String? { ipswURL?.absoluteString }

    static func unavailable(
        modelIdentifier: String?,
        attempts: [AppleSigningAttempt],
        message: String
    ) -> AppleSigningLookupResult {
        AppleSigningLookupResult(
            modelIdentifier: modelIdentifier,
            latestSignedVersion: nil,
            build: nil,
            ipswURL: nil,
            ipswURLIsAppleOfficialHost: false,
            versionSource: nil,
            urlSource: nil,
            isFromCache: false,
            isDegraded: true,
            attempts: attempts,
            message: message)
    }
}

// MARK: - 展示 / 复制

extension AppleSigningLookupResult {
    var latestSignedVersionText: String {
        guard let latestSignedVersion else { return "最新签名版本：未获取" }
        var text = "最新签名版本：\(latestSignedVersion)"
        if let build, !build.isEmpty { text += "（\(build)）" }
        if let versionSource { text += " · 来源 \(versionSource.displayName)" }
        if isFromCache { text += " · 离线缓存" }
        return text
    }

    var ipswURLLine: String {
        guard let ipswURL else { return "Apple 官方 IPSW：未获取" }
        let badge = ipswURLIsAppleOfficialHost ? "官方 Apple 直链" : "非 Apple 主机"
        var line = "Apple 官方 IPSW：\(ipswURL.absoluteString)（\(badge)"
        if let urlSource { line += " · 来源 \(urlSource.displayName)" }
        return line + "）"
    }

    /// 只复制 URL 文本，不打开、不下载。
    @discardableResult
    func copyIPSWURL(using writer: PasteboardStringWriting) -> Bool {
        guard let text = copyableIPSWURLText, !text.isEmpty else { return false }
        return writer.copy(text)
    }

    /// UI 直接调用的一步复制（系统粘贴板）。
    @discardableResult
    func copyIPSWURLToPasteboard() -> Bool {
        copyIPSWURL(using: AppKitPasteboardStringWriter())
    }
}

// MARK: - 查询器

/// 只读的 Apple 签名查询。
///
/// 契约：
/// 1. **离线优先**：先读本地缓存作为“最后已知”，查询成功再覆盖缓存；
/// 2. 来源顺序固定 `gdmf → mesu → ipsw.me`，ipsw.me 仅在首选来源失败时调用；
/// 3. 任何超时 / 网络失败 / 解析失败都**静默降级**（不抛错、不阻塞 UI、不影响 DFU/Restore）；
/// 4. 只做 GET，不打开设备、不写设备、不下载 IPSW。
final class AppleSigningLookup {
    private let providers: [AppleSigningProviding]
    private let timeout: TimeInterval
    private let cache: AppleSigningCaching?
    private let cacheValidity: TimeInterval
    private let now: () -> Date

    init(
        providers: [AppleSigningProviding],
        timeout: TimeInterval = 8,
        cache: AppleSigningCaching? = nil,
        cacheValidity: TimeInterval = 24 * 60 * 60,
        now: @escaping () -> Date = { Date() }
    ) {
        self.providers = providers
        self.timeout = timeout
        self.cache = cache
        self.cacheValidity = cacheValidity
        self.now = now
    }

    static func live(
        cacheDirectory: URL? = nil,
        timeout: TimeInterval = 8,
        cacheValidity: TimeInterval = 24 * 60 * 60
    ) -> AppleSigningLookup {
        let config = URLSessionConfiguration.ephemeral
        config.timeoutIntervalForRequest = timeout
        config.timeoutIntervalForResource = timeout
        config.requestCachePolicy = .reloadIgnoringLocalCacheData
        config.urlCache = nil
        config.httpCookieStorage = nil
        config.urlCredentialStorage = nil
        config.httpShouldSetCookies = false
        let session = URLSession(configuration: config)
        let endpoints = AppleSigningEndpoints()
        return AppleSigningLookup(
            providers: [
                GDMFSigningProvider(session: session, endpoints: endpoints,
                                    requestTimeout: timeout),
                MESUSigningProvider(session: session, endpoints: endpoints,
                                    requestTimeout: timeout),
                IPSWMeSigningProvider(session: session, endpoints: endpoints,
                                      requestTimeout: timeout)
            ],
            timeout: timeout,
            cache: FileAppleSigningCache(
                directory: cacheDirectory ?? AppSupportLocations.directory()),
            cacheValidity: cacheValidity)
    }

    static var providerOrderDescription: String {
        AppleSigningProviderKind.allCases.map(\.displayName).joined(separator: " → ")
    }

    /// 查询连接机型的“当前最新已签名版本 + 官方 IPSW 直链”。
    ///
    /// 离线优先：本地缓存未过期时**完全不联网**直接返回；缓存缺失/过期才按
    /// gdmf → mesu → ipsw.me 顺序查询。用户可传 `forceRefresh: true` 强制刷新。
    /// 返回值为非 throwing：失败即静默降级状态。
    func lookup(
        modelIdentifier: String,
        forceRefresh: Bool = false
    ) async -> AppleSigningLookupResult {
        let model = modelIdentifier.trimmingCharacters(in: .whitespacesAndNewlines)
        guard Self.isPlausibleModelIdentifier(model) else {
            return .unavailable(
                modelIdentifier: model.isEmpty ? nil : model,
                attempts: [],
                message: "机型标识无效或缺失：已跳过 Apple 签名查询。")
        }

        // 1) 离线优先：新鲜缓存直接返回，不打扰 Apple 服务、不阻塞 UI。
        if !forceRefresh,
           let cached = cache?.load(modelIdentifier: model),
           isFresh(cached) {
            return cachedResult(
                model: model,
                cached: cached,
                isDegraded: false,
                attempts: [],
                message: "本地缓存（离线优先）；如需最新签名信息请强制刷新。")
        }

        var attempts: [AppleSigningAttempt] = []
        var versionRecord: AppleSignedFirmware?
        var versionSource: AppleSigningProviderKind?
        var resolvedURL: URL?
        var urlSource: AppleSigningProviderKind?

        for provider in providers {
            if versionRecord != nil, resolvedURL != nil { break }
            do {
                let firmwares = try await AppleSigningTimeout.run(seconds: timeout) {
                    try await provider.fetch(modelIdentifier: model)
                }
                let signed = firmwares.filter(\.isSigned)
                guard !signed.isEmpty else {
                    attempts.append(AppleSigningAttempt(
                        kind: provider.kind, succeeded: false,
                        detail: "无已签名记录"))
                    continue
                }
                attempts.append(AppleSigningAttempt(
                    kind: provider.kind, succeeded: true,
                    detail: "\(signed.count) 条已签名记录"))
                if versionRecord == nil, let latest = Self.latestSigned(in: signed) {
                    versionRecord = latest
                    versionSource = provider.kind
                }
                if resolvedURL == nil,
                   let wanted = versionRecord?.version,
                   let matched = signed.first(where: {
                       $0.version == wanted && $0.ipswURL != nil
                   }),
                   let url = matched.ipswURL {
                    resolvedURL = url
                    urlSource = provider.kind
                }
            } catch {
                attempts.append(AppleSigningAttempt(
                    kind: provider.kind, succeeded: false,
                    detail: Self.describe(error)))
            }
        }

        if let versionRecord {
            let result = AppleSigningLookupResult(
                modelIdentifier: model,
                latestSignedVersion: versionRecord.version,
                build: versionRecord.build,
                ipswURL: resolvedURL,
                ipswURLIsAppleOfficialHost: AppleIPSWURL.isAppleHost(resolvedURL),
                versionSource: versionSource,
                urlSource: urlSource,
                isFromCache: false,
                isDegraded: resolvedURL == nil,
                attempts: attempts,
                message: resolvedURL == nil
                    ? "已获取最新签名版本，但未取得官方 IPSW 直链（不影响恢复功能）。"
                    : nil)
            if let cache {
                cache.save(CachedAppleSigning(
                    modelIdentifier: model,
                    latestSignedVersion: versionRecord.version,
                    build: versionRecord.build,
                    ipswURLString: resolvedURL?.absoluteString,
                    versionSourceRaw: versionSource?.rawValue,
                    urlSourceRaw: urlSource?.rawValue,
                    savedAt: now()))
            }
            return result
        }

        // 2) 查询失败：退回上次缓存（可能已过期），静默降级。
        if let cached = cache?.load(modelIdentifier: model) {
            return cachedResult(
                model: model,
                cached: cached,
                isDegraded: true,
                attempts: attempts,
                message: "离线或查询失败：显示上次缓存的签名信息；不影响恢复功能。")
        }

        return .unavailable(
            modelIdentifier: model,
            attempts: attempts,
            message: "离线或 Apple 签名查询失败：已静默降级，不影响恢复功能。")
    }

    // MARK: 工具

    private func isFresh(_ cached: CachedAppleSigning) -> Bool {
        guard cacheValidity > 0 else { return false }
        return now().timeIntervalSince(cached.savedAt) <= cacheValidity
    }

    private func cachedResult(
        model: String,
        cached: CachedAppleSigning,
        isDegraded: Bool,
        attempts: [AppleSigningAttempt],
        message: String
    ) -> AppleSigningLookupResult {
        let cachedURL = cached.ipswURLString.flatMap(URL.init(string:))
        return AppleSigningLookupResult(
            modelIdentifier: model,
            latestSignedVersion: cached.latestSignedVersion,
            build: cached.build,
            ipswURL: cachedURL,
            ipswURLIsAppleOfficialHost: AppleIPSWURL.isAppleHost(cachedURL),
            versionSource: cached.versionSourceRaw.flatMap(AppleSigningProviderKind.init),
            urlSource: cached.urlSourceRaw.flatMap(AppleSigningProviderKind.init),
            isFromCache: true,
            isDegraded: isDegraded,
            attempts: attempts,
            message: message)
    }

    static func isPlausibleModelIdentifier(_ value: String) -> Bool {
        guard !value.isEmpty, value.count <= 40 else { return false }
        let pattern = #"^[A-Za-z][A-Za-z0-9]*(,[0-9]{1,4})?$"#
        return value.range(of: pattern, options: .regularExpression) != nil
    }

    /// 只从“已签名”记录里挑最高版本；同版本按 PostingDate 取较新。
    static func latestSigned(in firmwares: [AppleSignedFirmware]) -> AppleSignedFirmware? {
        firmwares.filter(\.isSigned).max { lhs, rhs in
            if lhs.version == rhs.version {
                return (lhs.postingDate ?? .distantPast)
                    < (rhs.postingDate ?? .distantPast)
            }
            guard let left = UpdateVersion(lhs.version),
                  let right = UpdateVersion(rhs.version) else {
                return lhs.version < rhs.version
            }
            return left < right
        }
    }

    private static func describe(_ error: Error) -> String {
        if let localized = error as? LocalizedError,
           let description = localized.errorDescription {
            return description
        }
        return error.localizedDescription
    }
}

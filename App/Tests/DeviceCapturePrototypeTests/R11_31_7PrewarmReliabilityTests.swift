import CryptoKit
import Foundation
import XCTest
@testable import DeviceCapturePrototype

// R11.31.7 Track A：预热可靠性测试。
//
// 覆盖：A1 私有框架精准门禁（helper 侧用 clang 编译真实 main.m 的 harness 做
// 行为断言）、A2 客观结构校验/路由/严格回退、A3 跨进程锁 + 后台别名绑定、
// A4 只读 refresh + 启动巡检三步 + pending 原子日志。
//
// 本文件不接触真机、不 dlopen 私有框架、不做真实 Restore。

// MARK: - 通用测试工具

private let testRoot: URL = {
    let url = FileManager.default.temporaryDirectory
        .appendingPathComponent(
            "mra-r11317-tests-\(ProcessInfo.processInfo.processIdentifier)",
            isDirectory: true)
    try? FileManager.default.createDirectory(
        at: url, withIntermediateDirectories: true)
    return url
}()

private func makeSandbox(_ label: String = "sandbox") throws -> URL {
    let url = testRoot.appendingPathComponent(
        "\(label)-\(UUID().uuidString)", isDirectory: true)
    try FileManager.default.createDirectory(
        at: url, withIntermediateDirectories: true)
    return url
}

private func makeValidBundleKey(_ seed: Character = "a") -> String {
    "pm-" + String(repeating: String(seed), count: 64)
}

private func sha256Hex(_ data: Data) -> String {
    SHA256.hash(data: data).map { String(format: "%02x", $0) }.joined()
}

private final class Counter: @unchecked Sendable {
    private let lock = NSLock()
    private var storage = 0
    func increment() {
        lock.lock(); storage += 1; lock.unlock()
    }
    var count: Int {
        lock.lock(); defer { lock.unlock() }; return storage
    }
    func reset() {
        lock.lock(); storage = 0; lock.unlock()
    }
}

private final class StringCollector: @unchecked Sendable {
    private let lock = NSLock()
    private var values: [String] = []
    func append(_ value: String) {
        lock.lock(); values.append(value); lock.unlock()
    }
    var snapshot: [String] {
        lock.lock(); defer { lock.unlock() }; return values
    }
}

private let appSourceRoot: URL = URL(fileURLWithPath: #filePath)
    .deletingLastPathComponent()
    .deletingLastPathComponent()
    .deletingLastPathComponent()

private func sourceText(_ relativePath: String) throws -> String {
    try String(contentsOf: appSourceRoot.appendingPathComponent(relativePath),
               encoding: .utf8)
}

private func sourceRegion(
    _ relativePath: String,
    from marker: String,
    to endMarker: String
) throws -> String {
    let source = try sourceText(relativePath)
    let start = try XCTUnwrap(source.range(of: marker))
    let end = try XCTUnwrap(source.range(of: endMarker, range: start.upperBound..<source.endIndex))
    return String(source[start.lowerBound..<end.lowerBound])
}

private func writePlistObject(_ object: Any, to url: URL) throws {
    try FileManager.default.createDirectory(
        at: url.deletingLastPathComponent(),
        withIntermediateDirectories: true)
    let data = try PropertyListSerialization.data(
        fromPropertyList: object, format: .xml, options: 0)
    try data.write(to: url)
}

private func buildManifestData(
    coreImagePath: String = "Firmware/Core.dmg",
    emptyIdentities: Bool = false,
    extraIdentity: [String: Any]? = nil
) throws -> Data {
    var identities: [[String: Any]] = []
    if !emptyIdentities {
        var identity: [String: Any] = [
            "Info": ["ProductVersion": "27.1", "ProductBuildVersion": "26B131"],
            "Manifest": [
                "RestoreDeviceTree": [
                    "Info": ["Path": coreImagePath],
                ],
            ],
        ]
        if let extraIdentity {
            identity["Manifest"] = extraIdentity
        }
        identities = [identity]
    }
    let manifest: [String: Any] = ["BuildIdentities": identities]
    return try PropertyListSerialization.data(
        fromPropertyList: manifest, format: .xml, options: 0)
}

private struct BundleFixture {
    let bundleURL: URL
    let buildManifestData: Data
    let buildManifestSHA256: String
}

/// 写入目录恢复所需的客观结构（不含 `.mra-prewarm-manifest.json`）。
@discardableResult
private func writeBundleStructure(
    at bundleURL: URL,
    buildManifest: Data,
    coreImagePath: String = "Firmware/Core.dmg",
    includeCoreImage: Bool = true,
    includeBootability: Bool = true,
    restorePlist: [String: Any]? = ["RestoreBehavior": "Erase"],
    bootabilitySymlinkTarget: String? = nil
) throws -> BundleFixture {
    let fm = FileManager.default
    try fm.createDirectory(at: bundleURL, withIntermediateDirectories: true)
    try buildManifest.write(
        to: bundleURL.appendingPathComponent("BuildManifest.plist"))
    if includeCoreImage {
        let core = bundleURL.appendingPathComponent(coreImagePath)
        try fm.createDirectory(
            at: core.deletingLastPathComponent(),
            withIntermediateDirectories: true)
        try Data(repeating: 0x41, count: 8192).write(to: core)
    }
    if includeBootability {
        let brain = bundleURL.appendingPathComponent(
            "BootabilityBundle/Restore/Bootability/BootabilityBrain.framework",
            isDirectory: true)
        try fm.createDirectory(at: brain, withIntermediateDirectories: true)
        if let restorePlist {
            try writePlistObject(
                restorePlist,
                to: bundleURL.appendingPathComponent(
                    "BootabilityBundle/Restore/Restore.plist"))
        }
        if let bootabilitySymlinkTarget {
            try fm.createSymbolicLink(
                atPath: bundleURL.appendingPathComponent(
                    "BootabilityBundle/EscapeLink").path,
                withDestinationPath: bootabilitySymlinkTarget)
        }
    }
    return BundleFixture(
        bundleURL: bundleURL,
        buildManifestData: buildManifest,
        buildManifestSHA256: sha256Hex(buildManifest))
}

/// 在 bundle 内写入可被 `verifyQuick` 接受的预热清单（schema 2）。
@discardableResult
private func writePrewarmManifest(
    bundleURL: URL,
    bundleKey: String,
    sourceIPSWPath: String,
    sourceIPSPSize: Int64 = 1024,
    sourceIPSWSHA256: String = String(repeating: "a", count: 64),
    sampleDigest: String = "sample-digest",
    createdAt: Date = Date(timeIntervalSince1970: 1_700_000_000)
) throws -> PrewarmManifest {
    let scan = try PrewarmIntegrityChecker.scanBundle(at: bundleURL)
    let manifest = PrewarmManifest(
        schemaVersion: PrewarmIntegrityChecker.manifestSchemaVersion,
        bundleKey: bundleKey,
        sourceIPSWPath: sourceIPSWPath,
        sourceIPSPSize: sourceIPSPSize,
        sourceIPSWSHA256: sourceIPSWSHA256,
        sourceIPSWSampleDigest: sampleDigest,
        unpackDuration: 0,
        diskBytes: 0,
        createdAt: createdAt,
        buildManifestSHA256: scan.buildManifestSHA256,
        coreImageBaseline: scan.coreImageBaseline,
        entries: scan.entries)
    try PrewarmIntegrityChecker.writeManifest(manifest, to: bundleURL)
    return manifest
}

private func makeRecord(
    manifest: PrewarmManifest,
    ipswPath: String,
    linkedIPSWPaths: [String]? = nil,
    verified: Bool? = nil,
    rejectionReason: String? = nil
) -> PrewarmBundleRecord {
    PrewarmBundleRecord(
        bundleKey: manifest.bundleKey,
        ipswPath: ipswPath,
        ipswSize: manifest.sourceIPSPSize,
        ipswSHA256: manifest.sourceIPSWSHA256,
        createdAt: manifest.createdAt,
        unpackDuration: manifest.unpackDuration,
        diskBytes: 0,
        buildManifestSHA256: manifest.buildManifestSHA256,
        linkedIPSWPaths: linkedIPSWPaths,
        directoryRestoreVerified: verified,
        directoryRestoreRejectionReason: rejectionReason)
}

private func writeIndex(root: URL, records: [PrewarmBundleRecord]) throws {
    let encoder = JSONEncoder()
    encoder.outputFormatting = [.sortedKeys]
    let encoded = try encoder.encode(records)
    let recordsObject = try JSONSerialization.jsonObject(with: encoded)
    let file: [String: Any] = [
        "schemaVersion": 1,
        "records": recordsObject,
    ]
    let data = try JSONSerialization.data(
        withJSONObject: file, options: [.sortedKeys])
    try data.write(to: root.appendingPathComponent("index.json"), options: .atomic)
}

private func runDitto(_ arguments: [String]) throws {
    let process = Process()
    process.executableURL = URL(fileURLWithPath: "/usr/bin/ditto")
    process.arguments = arguments
    try process.run()
    process.waitUntilExit()
    if process.terminationStatus != 0 {
        throw NSError(
            domain: "R11_31_7", code: Int(process.terminationStatus),
            userInfo: [NSLocalizedDescriptionKey: "ditto failed: \(arguments)"])
    }
}

/// 生成一个真实的 zip 形态 IPSW（根含 BuildManifest.plist），
/// 供别名绑定的 BuildManifest 提取使用。
@discardableResult
private func makeFakeIPSW(
    at ipswURL: URL,
    buildManifest: Data,
    fillerBytes: Int = 0
) throws -> URL {
    let fm = FileManager.default
    let staging = testRoot.appendingPathComponent(
        "ipsw-staging-\(UUID().uuidString)", isDirectory: true)
    try fm.createDirectory(
        at: staging.appendingPathComponent("Firmware"),
        withIntermediateDirectories: true)
    try buildManifest.write(
        to: staging.appendingPathComponent("BuildManifest.plist"))
    try Data(repeating: 0x42, count: 4096).write(
        to: staging.appendingPathComponent("Firmware/Core.dmg"))
    if fillerBytes > 0 {
        // 不可压缩随机填充：让 zip 体积足够大，采样窗口之外存在可改字节。
        var rng = SystemRandomNumberGenerator()
        var filler = [UInt8](repeating: 0, count: fillerBytes)
        for index in filler.indices {
            filler[index] = UInt8.random(in: 0...255, using: &rng)
        }
        try Data(filler).write(
            to: staging.appendingPathComponent("Filler.bin"))
    }
    try fm.createDirectory(
        at: ipswURL.deletingLastPathComponent(),
        withIntermediateDirectories: true)
    try? fm.removeItem(at: ipswURL)
    try runDitto(["-c", "-k", staging.path, ipswURL.path])
    return ipswURL
}

private func installBundleContents(
    at destination: URL,
    buildManifest: Data,
    includeBootability: Bool = true
) throws {
    _ = try writeBundleStructure(
        at: destination,
        buildManifest: buildManifest,
        includeBootability: includeBootability)
}

@MainActor
private func makeManager(
    root: URL,
    unpack: ((URL, URL) throws -> Void)? = nil,
    wholeHashCounter: Counter? = nil,
    volumeOnline: Bool = true
) -> PrewarmBundleManager {
    var environment = PrewarmBundleEnvironment(rootURL: root)
    environment.availableBytes = { _ in 200 * 1024 * 1024 * 1024 }
    environment.operationBusy = { false }
    environment.volumeIsOnline = { _ in volumeOnline }
    if let unpack {
        environment.runUnpack = unpack
    }
    if let wholeHashCounter {
        environment.computeWholeSHA256 = { url in
            wholeHashCounter.increment()
            return try PrewarmIntegrityChecker.sha256(ofFileAt: url)
        }
    }
    return PrewarmBundleManager(environment: environment)
}

@MainActor
private func makePrewarmedManager(
    root: URL,
    includeBootability: Bool = true,
    wholeHashCounter: Counter? = nil
) async throws -> (
    manager: PrewarmBundleManager,
    record: PrewarmBundleRecord,
    ipswURL: URL,
    buildManifest: Data
) {
    let manifest = try buildManifestData()
    let ipsw = try makeFakeIPSW(
        at: root.appendingPathComponent(
            "UniversalMac_27.1_26B131_Restore.ipsw"),
        buildManifest: manifest)
    let manager = makeManager(
        root: root,
        unpack: { _, destination in
            try installBundleContents(
                at: destination,
                buildManifest: manifest,
                includeBootability: includeBootability)
        },
        wholeHashCounter: wholeHashCounter)
    guard let record = await manager.prewarm(ipswURL: ipsw) else {
        throw NSError(
            domain: "R11_31_7", code: 1,
            userInfo: [NSLocalizedDescriptionKey:
                "fixture prewarm failed: \(manager.lastError ?? "nil")"])
    }
    return (manager, record, ipsw, manifest)
}

private func withPrewarmEnabled<T>(_ body: () throws -> T) rethrows -> T {
    let defaults = UserDefaults.standard
    let oldEnabled = defaults.object(forKey: PrewarmEnginePreferences.enabledKey)
    let oldForce = defaults.object(forKey: "ui.forceOfficialCfgutilOnly")
    let oldAuto = defaults.object(forKey: "ui.autoPrewarmOnRestore")
    defaults.set(true, forKey: PrewarmEnginePreferences.enabledKey)
    defaults.set(false, forKey: "ui.forceOfficialCfgutilOnly")
    defaults.set(false, forKey: "ui.autoPrewarmOnRestore")
    defer {
        if let oldEnabled {
            defaults.set(oldEnabled, forKey: PrewarmEnginePreferences.enabledKey)
        } else {
            defaults.removeObject(forKey: PrewarmEnginePreferences.enabledKey)
        }
        if let oldForce {
            defaults.set(oldForce, forKey: "ui.forceOfficialCfgutilOnly")
        } else {
            defaults.removeObject(forKey: "ui.forceOfficialCfgutilOnly")
        }
        if let oldAuto {
            defaults.set(oldAuto, forKey: "ui.autoPrewarmOnRestore")
        } else {
            defaults.removeObject(forKey: "ui.autoPrewarmOnRestore")
        }
    }
    return try body()
}

private func withPrewarmEnabledAsync<T>(
    _ body: () async throws -> T
) async rethrows -> T {
    let defaults = UserDefaults.standard
    let oldEnabled = defaults.object(forKey: PrewarmEnginePreferences.enabledKey)
    let oldForce = defaults.object(forKey: "ui.forceOfficialCfgutilOnly")
    let oldAuto = defaults.object(forKey: "ui.autoPrewarmOnRestore")
    defaults.set(true, forKey: PrewarmEnginePreferences.enabledKey)
    defaults.set(false, forKey: "ui.forceOfficialCfgutilOnly")
    defaults.set(false, forKey: "ui.autoPrewarmOnRestore")
    defer {
        if let oldEnabled {
            defaults.set(oldEnabled, forKey: PrewarmEnginePreferences.enabledKey)
        } else {
            defaults.removeObject(forKey: PrewarmEnginePreferences.enabledKey)
        }
        if let oldForce {
            defaults.set(oldForce, forKey: "ui.forceOfficialCfgutilOnly")
        } else {
            defaults.removeObject(forKey: "ui.forceOfficialCfgutilOnly")
        }
        if let oldAuto {
            defaults.set(oldAuto, forKey: "ui.autoPrewarmOnRestore")
        } else {
            defaults.removeObject(forKey: "ui.autoPrewarmOnRestore")
        }
    }
    return try await body()
}

// MARK: - helper 侧 harness（编译真实 main.m 后直接调用生产函数）

/// 把真实 `MRADeepRestoreHelper/main.m` 编译成可执行 harness：
/// `-Dmain=mra_helper_main` 重命名生产入口，再由 harness 提供测试 main。
/// 这是行为测试而不是源码字符串比对——测的就是生产的那份实现。
private final class HelperHarness {
    static let shared = HelperHarness()

    private let lock = NSLock()
    private var cached: Result<URL, Error>?

    func binary() throws -> URL {
        lock.lock()
        defer { lock.unlock() }
        if let cached {
            return try cached.get()
        }
        do {
            let url = try build()
            cached = .success(url)
            return url
        } catch {
            cached = .failure(error)
            throw error
        }
    }

    private func build() throws -> URL {
        let fm = FileManager.default
        let dir = testRoot.appendingPathComponent(
            "helper-harness", isDirectory: true)
        try fm.createDirectory(at: dir, withIntermediateDirectories: true)
        let source = appSourceRoot.appendingPathComponent(
            "Helpers/MRADeepRestoreHelper/main.m")
        let harnessSource = dir.appendingPathComponent("harness.m")
        let object = dir.appendingPathComponent("main.o")
        let binary = dir.appendingPathComponent("mra-helper-harness")
        let harnessCode = #"""
        #import <Foundation/Foundation.h>

        extern NSString *mraFrameworkVersionForLoadedPath(NSString *loadedPath);
        extern BOOL mraFrameworkVersionIsAllowlisted(NSString *version);
        extern NSArray<NSString *> *mraFrameworkAllowlist(void);
        extern BOOL mraDefaultRestoreOptionsAreValid(
            NSDictionary *defaults, NSString **reason);
        extern BOOL mraEffectiveRestoreOptionsAreValid(
            NSDictionary *options, BOOL reviveMode, NSString **reason);

        static NSDictionary *decodeDictionary(NSString *json) {
            if (!json.length) { return nil; }
            NSData *data = [json dataUsingEncoding:NSUTF8StringEncoding];
            id object = [NSJSONSerialization JSONObjectWithData:data
                                                        options:0
                                                          error:NULL];
            return [object isKindOfClass:[NSDictionary class]] ? object : nil;
        }

        int main(int argc, const char *argv[]) {
            @autoreleasepool {
                NSString *mode = argc > 1 ? @(argv[1]) : @"";
                if ([mode isEqualToString:@"version"]) {
                    NSString *path = argc > 2 ? @(argv[2]) : nil;
                    printf("%s\n", mraFrameworkVersionForLoadedPath(path).UTF8String);
                    return 0;
                }
                if ([mode isEqualToString:@"allowlist"]) {
                    NSString *version = argc > 2 ? @(argv[2]) : @"";
                    printf("%s\n",
                           mraFrameworkVersionIsAllowlisted(version) ? "YES" : "NO");
                    return 0;
                }
                if ([mode isEqualToString:@"allowlist-all"]) {
                    NSArray *values = [mraFrameworkAllowlist() sortedArrayUsingSelector:
                        @selector(compare:)];
                    printf("%s\n", [[values componentsJoinedByString:@","] UTF8String]);
                    return 0;
                }
                if ([mode isEqualToString:@"defaults"]) {
                    NSDictionary *options = decodeDictionary(argc > 2 ? @(argv[2]) : @"");
                    NSString *reason = nil;
                    BOOL ok = mraDefaultRestoreOptionsAreValid(options, &reason);
                    printf("{\"valid\":%s,\"reason\":\"%s\"}\n",
                           ok ? "true" : "false",
                           reason ? reason.UTF8String : "");
                    return ok ? 0 : 1;
                }
                if ([mode isEqualToString:@"effective"]) {
                    NSDictionary *options = decodeDictionary(argc > 2 ? @(argv[2]) : @"");
                    BOOL revive = argc > 3 && strcmp(argv[3], "1") == 0;
                    NSString *reason = nil;
                    BOOL ok = mraEffectiveRestoreOptionsAreValid(
                        options, revive, &reason);
                    printf("{\"valid\":%s,\"reason\":\"%s\"}\n",
                           ok ? "true" : "false",
                           reason ? reason.UTF8String : "");
                    return ok ? 0 : 1;
                }
                return 2;
            }
        }
        """#
        try harnessCode.write(
            to: harnessSource, atomically: true, encoding: .utf8)
        try runTool(
            "/usr/bin/clang",
            ["-fobjc-arc", "-O0", "-Dmain=mra_helper_main",
             "-c", source.path, "-o", object.path])
        try runTool(
            "/usr/bin/clang",
            ["-fobjc-arc", "-O0",
             harnessSource.path, object.path,
             "-framework", "Foundation", "-framework", "CoreFoundation",
             "-o", binary.path])
        return binary
    }

    func run(_ arguments: [String]) throws -> (
        status: Int32, stdout: String, stderr: String
    ) {
        let url = try binary()
        let process = Process()
        process.executableURL = url
        process.arguments = arguments
        let out = Pipe()
        let err = Pipe()
        process.standardOutput = out
        process.standardError = err
        try process.run()
        let outData = out.fileHandleForReading.readDataToEndOfFile()
        let errData = err.fileHandleForReading.readDataToEndOfFile()
        process.waitUntilExit()
        return (
            process.terminationStatus,
            String(decoding: outData, as: UTF8.self),
            String(decoding: errData, as: UTF8.self))
    }
}

private func runTool(_ path: String, _ arguments: [String]) throws {
    let process = Process()
    process.executableURL = URL(fileURLWithPath: path)
    process.arguments = arguments
    let err = Pipe()
    process.standardError = err
    process.standardOutput = FileHandle.nullDevice
    try process.run()
    let errData = err.fileHandleForReading.readDataToEndOfFile()
    process.waitUntilExit()
    guard process.terminationStatus == 0 else {
        throw NSError(
            domain: "R11_31_7", code: Int(process.terminationStatus),
            userInfo: [NSLocalizedDescriptionKey:
                "\(path) failed: " + String(decoding: errData, as: UTF8.self)])
    }
}

// MARK: - 跨进程锁持有者（真实第二个进程持 flock）

private final class LockHolderProcess {
    private let process = Process()
    private let outPipe = Pipe()
    private(set) var path = ""

    init(lockPath: String) throws {
        let binary = try LockHolderProcess.binary()
        path = lockPath
        process.executableURL = binary
        process.arguments = [lockPath]
        process.standardOutput = outPipe
        process.standardError = FileHandle.nullDevice
        try process.run()
        let handle = outPipe.fileHandleForReading
        let deadline = Date().addingTimeInterval(5)
        var buffer = Data()
        while Date() < deadline {
            let chunk = handle.availableData
            if chunk.isEmpty { break }
            buffer.append(chunk)
            if buffer.contains(0x0A) { break }
        }
        guard String(decoding: buffer, as: UTF8.self)
            .contains("READY") else {
            process.terminate()
            throw NSError(
                domain: "R11_31_7", code: 1,
                userInfo: [NSLocalizedDescriptionKey: "lock holder failed to start"])
        }
    }

    func stop() {
        process.terminate()
        process.waitUntilExit()
    }

    deinit { stop() }

    private static let lock = NSLock()
    private static var cached: Result<URL, Error>?

    static func binary() throws -> URL {
        lock.lock()
        defer { lock.unlock() }
        if let cached { return try cached.get() }
        do {
            let dir = testRoot.appendingPathComponent(
                "lock-holder", isDirectory: true)
            try FileManager.default.createDirectory(
                at: dir, withIntermediateDirectories: true)
            let source = dir.appendingPathComponent("holder.c")
            let binary = dir.appendingPathComponent("lock-holder")
            let code = #"""
            #include <fcntl.h>
            #include <stdio.h>
            #include <sys/file.h>
            #include <unistd.h>

            int main(int argc, char **argv) {
                if (argc < 2) { return 2; }
                int fd = open(argv[1], O_CREAT | O_RDWR, 0600);
                if (fd < 0) { perror("open"); return 3; }
                if (flock(fd, LOCK_EX | LOCK_NB) != 0) {
                    perror("flock");
                    return 4;
                }
                printf("READY\n");
                fflush(stdout);
                for (;;) { pause(); }
                return 0;
            }
            """#
            try code.write(to: source, atomically: true, encoding: .utf8)
            try runTool(
                "/usr/bin/clang",
                ["-O0", source.path, "-o", binary.path])
            cached = .success(binary)
            return binary
        } catch {
            cached = .failure(error)
            throw error
        }
    }
}

// MARK: - 测试替身

@MainActor
private final class FixedOutcomeRunner: PrewarmRestoreExecuting, @unchecked Sendable {
    var onLine: (@Sendable (String) -> Void)?
    var onProcessLaunched: (@Sendable () -> Void)?
    var onStderrLine: (@Sendable (String) -> Void)?
    let outcome: PrewarmRestoreOutcome
    private(set) var runCount = 0

    init(outcome: PrewarmRestoreOutcome) {
        self.outcome = outcome
    }

    func run(request: PrewarmRestoreRequest) async -> PrewarmRestoreOutcome {
        runCount += 1
        try? Data("prewarm log\n".utf8).write(to: request.logURL)
        return outcome
    }

    func terminateChild() {}
}

@MainActor
private final class FallbackSpyEngine: RestoreEngineRunning, @unchecked Sendable {
    var isRunning = false
    var cancellationGraceExpired = false
    private(set) var runCount = 0
    private(set) var recordedOperation: RestoreOperation?

    func run(
        request: CfgutilRestoreRequest,
        launchPermitted: @escaping @MainActor () -> Bool,
        onUpdate: (@MainActor (RestoreOutputSnapshot) -> Void)?
    ) async -> CfgutilRestoreRunResult {
        runCount += 1
        recordedOperation = request.operation
        return CfgutilRestoreRunResult(
            outcome: .success, exitCode: 0, stdoutURL: nil, stderrURL: nil,
            stdoutSHA256: "", stderrSHA256: "", tailComplete: true,
            cancellationRequested: false, forcedKill: false,
            snapshot: RestoreOutputSnapshot(),
            lifecycle: RestoreLifecycleTimes(
                userConfirmed: RestoreLifecycleClock.now()),
            sentSignals: [], rawEvidence: .notSavedByChoice)
    }

    func cancel() {}
    func forceKill() {}
}

// MARK: - 测试类

final class R11_31_7PrewarmReliabilityTests: XCTestCase {
    override class func tearDown() {
        try? FileManager.default.removeItem(at: testRoot)
        super.tearDown()
    }

    // MARK: A1 框架版本派生 / 白名单 / 选项门禁

    func testFrameworkVersionDerivedFromBothFrameworkLayouts() throws {
        let sandbox = try makeSandbox("framework-layouts")
        // 布局 1：.../MobileDevice.framework/Versions/A/MobileDevice
        // 只有 Versions/A/Resources/Info.plist（需回落）。
        let layout1 = sandbox.appendingPathComponent("A", isDirectory: true)
        let load1 = layout1.appendingPathComponent(
            "MobileDevice.framework/Versions/A/MobileDevice")
        try writePlistObject(
            ["CFBundleVersion": "1860.60.7"],
            to: layout1.appendingPathComponent(
                "MobileDevice.framework/Versions/A/Resources/Info.plist"))
        // 布局 2：.../MobileDevice.framework/MobileDevice
        // 优先读 frameworkRoot/Resources/Info.plist。
        let layout2 = sandbox.appendingPathComponent("B", isDirectory: true)
        let load2 = layout2.appendingPathComponent(
            "MobileDevice.framework/MobileDevice")
        try writePlistObject(
            ["CFBundleVersion": "1860.60.7"],
            to: layout2.appendingPathComponent(
                "MobileDevice.framework/Resources/Info.plist"))

        let harness = HelperHarness.shared
        let v1 = try harness.run(["version", load1.path])
        let v2 = try harness.run(["version", load2.path])
        XCTAssertEqual(v1.status, 0, v1.stderr)
        XCTAssertEqual(v1.stdout.trimmingCharacters(in: .whitespacesAndNewlines),
                       "1860.60.7")
        XCTAssertEqual(v2.status, 0, v2.stderr)
        XCTAssertEqual(v2.stdout.trimmingCharacters(in: .whitespacesAndNewlines),
                       "1860.60.7")
    }

    func testFrameworkVersionUnknownFailsClosed() throws {
        let sandbox = try makeSandbox("framework-unknown")
        let harness = HelperHarness.shared

        // 无路径 / 空路径 / 不含 .framework 的路径。
        for path in ["", sandbox.appendingPathComponent("nope").path] {
            let result = try harness.run(["version", path])
            XCTAssertEqual(
                result.stdout.trimmingCharacters(in: .whitespacesAndNewlines),
                "UNKNOWN", "路径 \(path) 必须 fail-closed 返回 UNKNOWN")
        }
        // .framework 存在但 Info.plist 缺失。
        let noPlist = sandbox.appendingPathComponent(
            "X/MobileDevice.framework/Versions/A/MobileDevice")
        try FileManager.default.createDirectory(
            at: noPlist.deletingLastPathComponent(),
            withIntermediateDirectories: true)
        XCTAssertEqual(
            try harness.run(["version", noPlist.path]).stdout
                .trimmingCharacters(in: .whitespacesAndNewlines),
            "UNKNOWN")
        // Info.plist 非 plist / CFBundleVersion 非字符串 / 空字符串。
        let cases: [(String, Data)] = [
            ("garbage", Data("not a plist".utf8)),
            ("number", try PropertyListSerialization.data(
                fromPropertyList: ["CFBundleVersion": 1860],
                format: .xml, options: 0)),
            ("empty", try PropertyListSerialization.data(
                fromPropertyList: ["CFBundleVersion": ""],
                format: .xml, options: 0)),
        ]
        for (index, testCase) in cases.enumerated() {
            let base = sandbox.appendingPathComponent(
                "Y\(index)/MobileDevice.framework/Versions/A/MobileDevice")
            let plist = sandbox.appendingPathComponent(
                "Y\(index)/MobileDevice.framework/Versions/A/Resources/Info.plist")
            try FileManager.default.createDirectory(
                at: plist.deletingLastPathComponent(),
                withIntermediateDirectories: true)
            try testCase.1.write(to: plist)
            XCTAssertEqual(
                try harness.run(["version", base.path]).stdout
                    .trimmingCharacters(in: .whitespacesAndNewlines),
                "UNKNOWN", "用例 \(testCase.0) 必须 fail-closed")
        }
    }

    func testFrameworkAllowlistUsesExactEqualityOnly() throws {
        let harness = HelperHarness.shared
        let expectedAllowlist = try harness.run(["allowlist-all"])
        XCTAssertEqual(
            expectedAllowlist.stdout.trimmingCharacters(in: .whitespacesAndNewlines),
            "1860.1.5,1860.60.7",
            "白名单固定为 1860.60.7 / 1860.1.5，逐项精确相等")

        XCTAssertEqual(
            try harness.run(["allowlist", "1860.60.7"]).stdout
                .trimmingCharacters(in: .whitespacesAndNewlines), "YES")
        XCTAssertEqual(
            try harness.run(["allowlist", "1860.1.5"]).stdout
                .trimmingCharacters(in: .whitespacesAndNewlines), "YES")
        for rejected in [
            "1860.60.8", "1860.60", "1860.60.70", " 1860.60.7",
            "1860.60.7 ", "1860.60.7-beta", "", "UNKNOWN",
        ] {
            let result = try harness.run(["allowlist", rejected])
            XCTAssertEqual(
                result.stdout.trimmingCharacters(in: .whitespacesAndNewlines),
                "NO", "\(rejected.debugDescription) 绝不能被白名单接受")
        }
    }

    func testDefaultAndEffectiveOptionTypeGatesFailClosed() throws {
        let harness = HelperHarness.shared
        let validDefaults = #"""
        {"AllowUntetheredRestore":false,"AutoBootDelay":0,
         "CreateFilesystemPartitions":false,
         "DisableUserAuthentication":true,"FlashNOR":true,
         "InstallDiags":true,"MinimumBatteryVoltage":0,
         "RestoreBootArgs":"rd=md0 -progress -restore",
         "ShouldRestoreSystemImage":true,"SystemPartitionSize":0,
         "UpdateBaseband":true}
        """#
        let defaultsOK = try harness.run(["defaults", validDefaults])
        XCTAssertEqual(defaultsOK.status, 0, defaultsOK.stdout)
        XCTAssertTrue(defaultsOK.stdout.contains("\"valid\":true"))

        // FlashNOR 类型错误 ⇒ 必须拒绝。
        let badType = #"""
        {"AllowUntetheredRestore":false,"FlashNOR":"yes"}
        """#
        let badTypeResult = try harness.run(["defaults", badType])
        XCTAssertNotEqual(badTypeResult.status, 0)
        XCTAssertTrue(badTypeResult.stdout.contains("\"valid\":false"))

        // 最终生效选项：RestoreBundlePath 缺失 / 相对路径 ⇒ 必须拒绝。
        let missingBundle = #"{"AuthInstallRestoreBehavior":"Erase","RestoreBehavior":"Erase"}"#
        let missingResult = try harness.run(["effective", missingBundle, "0"])
        XCTAssertNotEqual(missingResult.status, 0)
        XCTAssertTrue(missingResult.stdout.contains("\"valid\":false"))

        let relativeBundle = #"""
        {"RestoreBundlePath":"relative/dir/","AuthInstallRestoreBehavior":"Erase",
         "RestoreBehavior":"Erase","SystemPartitionSize":0}
        """#
        let relativeResult = try harness.run(["effective", relativeBundle, "0"])
        XCTAssertNotEqual(relativeResult.status, 0)

        let goodBundle = #"""
        {"RestoreBundlePath":"/tmp/mra-prewarm-fixture/",
         "AuthInstallRestoreBehavior":"Erase","RestoreBehavior":"Erase",
         "SystemPartitionSize":0,"FlashNOR":true}
        """#
        let goodResult = try harness.run(["effective", goodBundle, "0"])
        XCTAssertEqual(goodResult.status, 0, goodResult.stdout)
        XCTAssertTrue(goodResult.stdout.contains("\"valid\":true"))
    }

    func testProductionHelperNeverEmitsFrameworkVerifiedOrAutoAddsOverride() throws {
        let mainSource = try sourceText("Helpers/MRADeepRestoreHelper/main.m")
        XCTAssertFalse(
            mainSource.contains("framework_version_verified"),
            "helper 任何路径都不得输出 framework_version_verified")
        XCTAssertEqual(
            mainSource.components(separatedBy: "\"--allow-unverified-framework\"").count - 1,
            1,
            "生产路径只允许 containsObject 识别覆盖参数，绝不自动追加")
        XCTAssertFalse(mainSource.contains("appendObject:@\"--allow-unverified-framework\""))
        XCTAssertTrue(mainSource.contains("selftest-framework-gate"))
        XCTAssertTrue(mainSource.contains("mraFrameworkVersionForLoadedPath"))

        let runnerSource = try sourceText(
            "Sources/DeviceCapturePrototype/PrewarmRestoreRunner.swift")
        XCTAssertFalse(runnerSource.contains("--allow-unverified-framework"))
        let routingSource = try sourceText(
            "Sources/DeviceCapturePrototype/PrewarmEngineRouting.swift")
        XCTAssertFalse(routingSource.contains("--allow-unverified-framework"))
    }

    func testReviveGuardKeepsAll26ChecksAndAppliesTwice() throws {
        let mainSource = try sourceText("Helpers/MRADeepRestoreHelper/main.m")
        var names: [String] = []
        let regex = try NSRegularExpression(
            pattern: #"guardPass\(@"([^"]+)""#)
        let range = NSRange(mainSource.startIndex..<mainSource.endIndex,
                            in: mainSource)
        regex.enumerateMatches(in: mainSource, range: range) { match, _, _ in
            guard let match,
                  let nameRange = Range(match.range(at: 1), in: mainSource) else {
                return
            }
            names.append(String(mainSource[nameRange]))
        }
        let unique = Set(names)
        XCTAssertEqual(unique.count, 26,
                       "Revive 既有 26 项 guardPass 必须一项不少：\(unique.sorted())")
        XCTAssertEqual(names.count, 26, "每个 guardPass 只定义一次，不得重复合并")
        // runEraseRestore 内必须有两次 validateReviveOptions 调用（预检 + 调用前）。
        let region = try sourceRegion(
            "Helpers/MRADeepRestoreHelper/main.m",
            from: "static int runEraseRestore(",
            to: "static int runSelftestReviveGuard(")
        let callCount = region.components(
            separatedBy: "validateReviveOptions(options").count - 1
        XCTAssertEqual(callCount, 2,
                       "防误擦双次检查必须保留（预检 + 调用前各一次）")
    }

    func testSelftestFrameworkGatePassesOnThisMachineWithoutVerifiedEvent() throws {
        let sandbox = try makeSandbox("helper-binary")
        let source = appSourceRoot.appendingPathComponent(
            "Helpers/MRADeepRestoreHelper/main.m")
        let binary = sandbox.appendingPathComponent("mra-deep-restore-helper")
        try runTool(
            "/usr/bin/clang",
            ["-fobjc-arc", "-O0", source.path,
             "-framework", "Foundation", "-framework", "CoreFoundation",
             "-o", binary.path])
        let process = Process()
        process.executableURL = binary
        process.arguments = ["selftest-framework-gate"]
        let out = Pipe()
        process.standardOutput = out
        process.standardError = FileHandle.nullDevice
        try process.run()
        let data = out.fileHandleForReading.readDataToEndOfFile()
        process.waitUntilExit()
        let stdout = String(decoding: data, as: UTF8.self)
        XCTAssertEqual(process.terminationStatus, 0,
                       "selftest-framework-gate 必须 rc=0：\(stdout)")
        XCTAssertFalse(stdout.contains("framework_version_verified"))
        XCTAssertTrue(stdout.contains("selftest_framework_gate"), stdout)
        XCTAssertTrue(stdout.contains("1860.60.7"), stdout)

        // probe 只读探测同样不得输出任何「版本已验证」事件。
        let probe = Process()
        probe.executableURL = binary
        probe.arguments = ["probe"]
        let probePipe = Pipe()
        probe.standardOutput = probePipe
        probe.standardError = FileHandle.nullDevice
        try probe.run()
        let probeData = probePipe.fileHandleForReading.readDataToEndOfFile()
        probe.waitUntilExit()
        let probeOut = String(decoding: probeData, as: UTF8.self)
        XCTAssertEqual(probe.terminationStatus, 0, probeOut)
        XCTAssertFalse(probeOut.contains("framework_version_verified"))
        XCTAssertTrue(probeOut.contains("1860.60.7"), probeOut)
    }

    func testHelperSourcePassesClangSyntaxOnly() throws {
        let source = appSourceRoot.appendingPathComponent(
            "Helpers/MRADeepRestoreHelper/main.m")
        try runTool(
            "/usr/bin/clang",
            ["-fobjc-arc", "-fsyntax-only", source.path])
    }

    // MARK: A2 结构校验

    func testValidatorAcceptsBundleWithAllFiveChecks() throws {
        let sandbox = try makeSandbox("validator-ok")
        let bundle = sandbox.appendingPathComponent("bundle", isDirectory: true)
        let manifest = try buildManifestData()
        _ = try writeBundleStructure(at: bundle, buildManifest: manifest)
        // 内部符号链接（指向 bundle 内文件）不得逃逸，必须通过。
        try FileManager.default.createSymbolicLink(
            atPath: bundle.appendingPathComponent(
                "BootabilityBundle/InternalLink").path,
            withDestinationPath: "Restore/Restore.plist")
        let result = PrewarmDirectoryRestoreValidator.validate(
            bundleURL: bundle, productVersion: "27.1")
        XCTAssertEqual(result, .verified, result.summary)
    }

    func testValidatorRejectsInvalidBuildManifest() throws {
        let sandbox = try makeSandbox("validator-manifest")
        let bundle = sandbox.appendingPathComponent("bundle", isDirectory: true)
        _ = try writeBundleStructure(
            at: bundle, buildManifest: try buildManifestData())
        try Data("garbage".utf8).write(
            to: bundle.appendingPathComponent("BuildManifest.plist"))
        XCTAssertEqual(
            PrewarmDirectoryRestoreValidator.validate(
                bundleURL: bundle, productVersion: "27.1").rejectionCode,
            PrewarmDirectoryRestoreValidator.codeBuildManifestInvalid)
        // BuildIdentities 为空同样拒绝。
        try buildManifestData(emptyIdentities: true).write(
            to: bundle.appendingPathComponent("BuildManifest.plist"))
        XCTAssertEqual(
            PrewarmDirectoryRestoreValidator.validate(
                bundleURL: bundle, productVersion: "27.1").rejectionCode,
            PrewarmDirectoryRestoreValidator.codeBuildManifestInvalid)
    }

    func testValidatorRejectsBootabilityBrainSymlink() throws {
        let sandbox = try makeSandbox("validator-brain")
        let bundle = sandbox.appendingPathComponent("bundle", isDirectory: true)
        let real = sandbox.appendingPathComponent("real-brain", isDirectory: true)
        try FileManager.default.createDirectory(
            at: real, withIntermediateDirectories: true)
        _ = try writeBundleStructure(
            at: bundle, buildManifest: try buildManifestData(),
            includeBootability: true)
        let brain = bundle.appendingPathComponent(
            "BootabilityBundle/Restore/Bootability/BootabilityBrain.framework")
        try FileManager.default.removeItem(at: brain)
        try FileManager.default.createSymbolicLink(
            atPath: brain.path, withDestinationPath: real.path)
        XCTAssertEqual(
            PrewarmDirectoryRestoreValidator.validate(
                bundleURL: bundle, productVersion: "27.1").rejectionCode,
            PrewarmDirectoryRestoreValidator.codeBootabilityBrainInvalid)
    }

    func testValidatorRejectsMissingRestorePlist() throws {
        let sandbox = try makeSandbox("validator-plist")
        let bundle = sandbox.appendingPathComponent("bundle", isDirectory: true)
        _ = try writeBundleStructure(
            at: bundle, buildManifest: try buildManifestData(),
            includeBootability: true)
        try FileManager.default.removeItem(
            at: bundle.appendingPathComponent(
                "BootabilityBundle/Restore/Restore.plist"))
        XCTAssertEqual(
            PrewarmDirectoryRestoreValidator.validate(
                bundleURL: bundle, productVersion: "27.1").rejectionCode,
            PrewarmDirectoryRestoreValidator.codeRestorePlistInvalid)
        // 非 plist 内容同样拒绝。
        try Data("<not-a-plist".utf8).write(
            to: bundle.appendingPathComponent(
                "BootabilityBundle/Restore/Restore.plist"))
        XCTAssertEqual(
            PrewarmDirectoryRestoreValidator.validate(
                bundleURL: bundle, productVersion: "27.1").rejectionCode,
            PrewarmDirectoryRestoreValidator.codeRestorePlistInvalid)
    }

    func testValidatorRejectsMissingReferencedCoreImage() throws {
        let sandbox = try makeSandbox("validator-core")
        let bundle = sandbox.appendingPathComponent("bundle", isDirectory: true)
        let manifest = try buildManifestData(
            coreImagePath: "Firmware/DoesNotExist.dmg")
        _ = try writeBundleStructure(at: bundle, buildManifest: manifest)
        XCTAssertEqual(
            PrewarmDirectoryRestoreValidator.validate(
                bundleURL: bundle, productVersion: "27.1").rejectionCode,
            PrewarmDirectoryRestoreValidator.codeCoreImageMissing)
    }

    func testValidatorRejectsSymlinkEscapingBundleRoot() throws {
        let sandbox = try makeSandbox("validator-escape")
        let bundle = sandbox.appendingPathComponent("bundle", isDirectory: true)
        let outside = sandbox.appendingPathComponent("outside.txt")
        try Data("outside".utf8).write(to: outside)
        _ = try writeBundleStructure(
            at: bundle,
            buildManifest: try buildManifestData(),
            bootabilitySymlinkTarget: outside.path)
        XCTAssertEqual(
            PrewarmDirectoryRestoreValidator.validate(
                bundleURL: bundle, productVersion: "27.1").rejectionCode,
            PrewarmDirectoryRestoreValidator.codeSymlinkEscapesBundle)
    }

    func testValidatorRejectsVersionNotEligibleForDirectoryRestore() throws {
        let sandbox = try makeSandbox("validator-version")
        let bundle = sandbox.appendingPathComponent("bundle", isDirectory: true)
        _ = try writeBundleStructure(
            at: bundle, buildManifest: try buildManifestData())
        for version in ["16.0", "28.1", nil] {
            XCTAssertEqual(
                PrewarmDirectoryRestoreValidator.validate(
                    bundleURL: bundle, productVersion: version).rejectionCode,
                PrewarmDirectoryRestoreValidator.codeVersionNotEligible,
                "版本 \(String(describing: version)) 不得走目录恢复")
        }
        // 12/13/14 是「需结构校验」合法候选：结构通过后应 verified。
        for version in ["12.6", "13.7", "14.2"] {
            XCTAssertEqual(
                PrewarmDirectoryRestoreValidator.validate(
                    bundleURL: bundle, productVersion: version),
                .verified)
        }
    }

    func testDirectoryRestoreStatusContractAlignment() {
        for version in ["12.0", "13.1", "14.9"] {
            XCTAssertEqual(
                PrewarmCompatibility.directoryRestoreStatus(
                    productVersion: version),
                .requiresStructureValidation(
                    reason: "macOS \(version.split(separator: ".").first!) 需通过预热包结构校验后才可目录恢复，否则使用官方 cfgutil"))
        }
        for version in ["15.0", "26.1", "27.1"] {
            XCTAssertEqual(
                PrewarmCompatibility.directoryRestoreStatus(
                    productVersion: version), .supported)
        }
        XCTAssertEqual(
            PrewarmCompatibility.directoryRestoreStatus(
                productVersion: "16.0"),
            .unsupported(reason: "未验证的 macOS 主版本，本次使用官方 cfgutil"))
        XCTAssertEqual(
            PrewarmCompatibility.directoryRestoreStatus(productVersion: nil),
            .unknown(reason: "固件版本未知，暂不启用预热"))
    }

    // MARK: A2 路由

    @MainActor
    func testRoutingOnlyTrustsVerifiedBoundRecord() async throws {
        let root = try makeSandbox("routing-verified")
        let fixture = try await makePrewarmedManager(root: root)
        XCTAssertEqual(fixture.record.directoryRestoreVerified, true)
        await withPrewarmEnabledAsync {
            let decision = await PrewarmEngineRouting.resolveRouting(
                ipswURL: fixture.ipswURL,
                cpid: 0x8112,
                operation: .restore,
                isDeep: false,
                expectedBuildManifestSHA256: fixture.record.buildManifestSHA256,
                productVersion: "27.1",
                manager: fixture.manager)
            XCTAssertTrue(decision.usesPrewarm, "\(decision)")
            XCTAssertEqual(decision.cause, .prewarmReady)
            XCTAssertNil(decision.preStartFallbackReason)
        }
    }

    @MainActor
    func testRoutingRejectsUnverifiedBoundRecord() async throws {
        let root = try makeSandbox("routing-unverified")
        let fixture = try await makePrewarmedManager(root: root)
        var unverified = fixture.record
        unverified.directoryRestoreVerified = false
        unverified.directoryRestoreRejectionReason = "BOOTABILITY_BRAIN_INVALID"
        try writeIndex(root: root, records: [unverified])
        fixture.manager.refresh()
        try await withPrewarmEnabledAsync {
            let decision = await PrewarmEngineRouting.resolveRouting(
                ipswURL: fixture.ipswURL,
                cpid: 0x8112,
                operation: .restore,
                isDeep: false,
                expectedBuildManifestSHA256: unverified.buildManifestSHA256,
                productVersion: "27.1",
                manager: fixture.manager)
            XCTAssertFalse(decision.usesPrewarm)
            if case .recordNotVerified(let detail) = decision.cause {
                XCTAssertTrue(detail.contains("directoryRestoreVerified"), detail)
            } else {
                XCTFail("未验证记录必须走 .recordNotVerified，实际 \(decision.cause)")
            }
            let reason = try XCTUnwrap(decision.preStartFallbackReason)
            XCTAssertTrue(reason.contains("结构校验"), reason)
        }
    }

    @MainActor
    func testRoutingNeverUsesLegacyWeakSampleMatchAndNeverHashesWholePackage() async throws {
        let root = try makeSandbox("routing-legacy")
        let wholeHash = Counter()
        let fixture = try await makePrewarmedManager(
            root: root, wholeHashCounter: wholeHash)
        wholeHash.reset()
        // 把 IPSW 移到另一个目录（同内容、同大小、同采样），旧实现会三段弱采样命中。
        let movedDirectory = try makeSandbox("routing-moved")
        let moved = movedDirectory.appendingPathComponent(
            fixture.ipswURL.lastPathComponent)
        try FileManager.default.moveItem(at: fixture.ipswURL, to: moved)

        await withPrewarmEnabledAsync {
            XCTAssertNil(fixture.manager.indexedRecord(forIPSWAt: moved),
                         "移动后的路径不得解析为已绑定记录")
            let legacyCountBefore = fixture.manager.legacyMovedMatchInvocationCount
            let decision = await PrewarmEngineRouting.resolveRouting(
                ipswURL: moved,
                cpid: 0x8112,
                operation: .restore,
                isDeep: false,
                expectedBuildManifestSHA256: fixture.record.buildManifestSHA256,
                productVersion: "27.1",
                manager: fixture.manager)
            XCTAssertFalse(decision.usesPrewarm)
            XCTAssertEqual(decision.cause, .cacheMissing)
            XCTAssertEqual(
                fixture.manager.legacyMovedMatchInvocationCount,
                legacyCountBefore,
                "路由/点击路径绝不能再调用 legacyMovedMatch 三段弱采样")
            XCTAssertEqual(wholeHash.count, 0,
                           "路由路径绝不内联计算整包 SHA-256")
        }
    }

    // MARK: A2 12/13/14 直点恢复守卫

    @MainActor
    func testRouting12_13_14DirectoryRestoreRequiresVerifiedRecord() async throws {
        for version in ["12.6", "13.7", "14.2"] {
            let root = try makeSandbox("routing-legacy-version")
            let key = makeValidBundleKey("9")
            let bundle = root.appendingPathComponent(key, isDirectory: true)
            let manifestData = try buildManifestData()
            _ = try writeBundleStructure(
                at: bundle, buildManifest: manifestData)
            let ipsw = root.appendingPathComponent(
                "UniversalMac_\(version)_26B131_Restore.ipsw")
            try Data(repeating: 0x44, count: 2048).write(to: ipsw)
            let manifest = try writePrewarmManifest(
                bundleURL: bundle,
                bundleKey: key,
                sourceIPSWPath: ipsw.path)
            var record = makeRecord(
                manifest: manifest, ipswPath: ipsw.path, verified: true)
            try writeIndex(root: root, records: [record])
            let manager = makeManager(root: root)
            try await withPrewarmEnabledAsync {
                let allowed = await PrewarmEngineRouting.resolveRouting(
                    ipswURL: ipsw,
                    cpid: 0x8112,
                    operation: .restore,
                    isDeep: false,
                    expectedBuildManifestSHA256: record.buildManifestSHA256,
                    productVersion: version,
                    manager: manager)
                XCTAssertTrue(
                    allowed.usesPrewarm,
                    "12/13/14 且结构校验通过的记录必须允许目录恢复：\(version) \(allowed)")
                XCTAssertEqual(allowed.cause, .prewarmReady)

                record.directoryRestoreVerified = false
                record.directoryRestoreRejectionReason =
                    "BOOTABILITY_BRAIN_INVALID"
                try writeIndex(root: root, records: [record])
                manager.refresh()
                let rejected = await PrewarmEngineRouting.resolveRouting(
                    ipswURL: ipsw,
                    cpid: 0x8112,
                    operation: .restore,
                    isDeep: false,
                    expectedBuildManifestSHA256: record.buildManifestSHA256,
                    productVersion: version,
                    manager: manager)
                XCTAssertFalse(
                    rejected.usesPrewarm,
                    "12/13/14 结构校验未通过的记录必须直点官方 cfgutil：\(version)")
                guard case .recordNotVerified = rejected.cause else {
                    return XCTFail("期望 .recordNotVerified，实际 \(rejected.cause)")
                }
            }
        }
    }

    // MARK: A2 调用前严格回退

    func testPreDeviceFallbackRejectsAllSixForbiddenClasses() {
        func outcome(
            status: PrewarmRestoreOutcome.Status,
            terminal: String? = nil,
            asyncStarted: Bool = false,
            interrupted: Bool = false,
            diagnostics: [String] = [],
            finalTerminal: Bool? = nil
        ) -> PrewarmRestoreOutcome {
            PrewarmRestoreOutcome(
                status: status, fallbackSuggested: true,
                terminalStatus: terminal, exitCode: 2, interrupted: interrupted,
                malformedLineCount: 0, asyncRestoreStarted: asyncStarted,
                bundleUnchanged: nil, diagnostics: diagnostics,
                finalReason: nil, finalInterrupted: nil,
                finalTerminal: finalTerminal)
        }
        let forbidden: [(String, PrewarmRestoreOutcome)] = [
            ("已调用 restore_started", outcome(
                status: .refused, asyncStarted: true,
                diagnostics: ["HELPER_REFUSED:PREWARM_BUNDLE_NOT_FOUND"])),
            ("超时", outcome(status: .timedOut, asyncStarted: true)),
            ("信号中断", outcome(
                status: .noTerminal, interrupted: true,
                diagnostics: ["INTERRUPTED"])),
            ("协议中断", outcome(
                status: .protocolError,
                diagnostics: ["EXIT_ZERO_WITHOUT_TERMINAL"])),
            ("终态失败", outcome(
                status: .deviceFailed, terminal: "Failed")),
            ("UNKNOWN 终态", outcome(status: .noTerminal)),
            ("final 声明 terminal", outcome(
                status: .refused,
                diagnostics: ["HELPER_REFUSED:PREWARM_BUNDLE_NOT_FOUND"],
                finalTerminal: true)),
        ]
        for (name, value) in forbidden {
            XCTAssertFalse(value.preDeviceFallbackAllowed,
                           "\(name) 绝不允许二次启动 cfgutil")
        }
    }

    func testPreDeviceFallbackAllowsOnlyWhitelistedPreCallRefusal() {
        func outcome(
            status: PrewarmRestoreOutcome.Status,
            diagnostics: [String]
        ) -> PrewarmRestoreOutcome {
            PrewarmRestoreOutcome(
                status: status, fallbackSuggested: true, terminalStatus: nil,
                exitCode: 2, interrupted: false, malformedLineCount: 0,
                asyncRestoreStarted: false, bundleUnchanged: nil,
                diagnostics: diagnostics)
        }
        XCTAssertTrue(outcome(
            status: .refused,
            diagnostics: ["HELPER_REFUSED:PREWARM_BUNDLE_NOT_FOUND"])
            .preDeviceFallbackAllowed)
        XCTAssertTrue(outcome(
            status: .frameworkError,
            diagnostics: ["HELPER_REFUSED:FRAMEWORK_NOT_LOADABLE"])
            .preDeviceFallbackAllowed)
        XCTAssertTrue(outcome(status: .bundleInvalid, diagnostics: [])
            .preDeviceFallbackAllowed)
        XCTAssertFalse(outcome(
            status: .refused, diagnostics: ["HELPER_REFUSED:LEASE_BUSY"])
            .preDeviceFallbackAllowed)
        XCTAssertFalse(outcome(
            status: .refused, diagnostics: ["HELPER_REFUSED:FINGERPRINT_MISMATCH"])
            .preDeviceFallbackAllowed)
        XCTAssertFalse(outcome(
            status: .refused,
            diagnostics: ["HELPER_REFUSED:TARGET_STATE_NOT_RESTORABLE"])
            .preDeviceFallbackAllowed)
        XCTAssertFalse(outcome(status: .succeeded, diagnostics: [])
            .preDeviceFallbackAllowed)
    }

    @MainActor
    func testEngineFallsBackExactlyOnceOnlyForPreDeviceRefusal() async throws {
        let root = try makeSandbox("engine-fallback")
        let helper = root.appendingPathComponent("helper")
        try Data("#!/bin/sh\nexit 0\n".utf8).write(to: helper)
        try FileManager.default.setAttributes(
            [.posixPermissions: 0o755], ofItemAtPath: helper.path)
        let bundle = root.appendingPathComponent("bundle", isDirectory: true)
        try FileManager.default.createDirectory(
            at: bundle, withIntermediateDirectories: true)
        let request = CfgutilRestoreRequest(
            taskID: UUID(),
            executableURL: URL(fileURLWithPath: "/usr/bin/true"),
            ipswURL: root.appendingPathComponent("fake.ipsw"),
            targetECID: 1, canonicalECID: "0x0000000000000001",
            targetCPID: 0x8112, operation: .restore, outputDirectory: nil)

        let fallbackSpy = FallbackSpyEngine()
        let runner = FixedOutcomeRunner(outcome: PrewarmRestoreOutcome(
            status: .refused, fallbackSuggested: true, terminalStatus: nil,
            exitCode: 2, interrupted: false, malformedLineCount: 0,
            asyncRestoreStarted: false, bundleUnchanged: nil,
            diagnostics: ["HELPER_REFUSED:PREWARM_BUNDLE_NOT_FOUND"]))
        let engine = PrewarmRestoreEngine(
            helperURL: helper, bundleURL: bundle, outputDirectory: nil,
            targetCPID: 0x8112, targetBDID: 0x28,
            expectedBuildManifestSHA256: "", runner: runner,
            fallbackEngine: fallbackSpy)
        _ = await engine.run(
            request: request, launchPermitted: { true }, onUpdate: nil)
        XCTAssertEqual(fallbackSpy.runCount, 1,
                       "明确调用前拒绝允许按原操作回退一次")
        XCTAssertEqual(fallbackSpy.recordedOperation, .restore)

        // 已调用 restore_started 的同款拒绝：绝不允许回退。
        let forbiddenRunner = FixedOutcomeRunner(outcome: PrewarmRestoreOutcome(
            status: .refused, fallbackSuggested: true, terminalStatus: nil,
            exitCode: 2, interrupted: false, malformedLineCount: 0,
            asyncRestoreStarted: true, bundleUnchanged: nil,
            diagnostics: ["HELPER_REFUSED:PREWARM_BUNDLE_NOT_FOUND"]))
        let fallbackSpy2 = FallbackSpyEngine()
        let forbiddenEngine = PrewarmRestoreEngine(
            helperURL: helper, bundleURL: bundle, outputDirectory: nil,
            targetCPID: 0x8112, targetBDID: 0x28,
            expectedBuildManifestSHA256: "", runner: forbiddenRunner,
            fallbackEngine: fallbackSpy2)
        _ = await forbiddenEngine.run(
            request: request, launchPermitted: { true }, onUpdate: nil)
        XCTAssertEqual(fallbackSpy2.runCount, 0,
                       "已调用 restore_started 后严禁二次启动")
        XCTAssertFalse(forbiddenEngine.lastPreDeviceFallbackAllowed)

        // launchPermitted 已失效（取消）：即使 runner 明确拒绝也不回退。
        let fallbackSpy3 = FallbackSpyEngine()
        let runner3 = FixedOutcomeRunner(outcome: PrewarmRestoreOutcome(
            status: .refused, fallbackSuggested: true, terminalStatus: nil,
            exitCode: 2, interrupted: false, malformedLineCount: 0,
            asyncRestoreStarted: false, bundleUnchanged: nil,
            diagnostics: ["HELPER_REFUSED:PREWARM_BUNDLE_NOT_FOUND"]))
        let engine3 = PrewarmRestoreEngine(
            helperURL: helper, bundleURL: bundle, outputDirectory: nil,
            targetCPID: 0x8112, targetBDID: 0x28,
            expectedBuildManifestSHA256: "", runner: runner3,
            fallbackEngine: fallbackSpy3)
        var permit = true
        _ = await engine3.run(
            request: request,
            launchPermitted: {
                defer { permit = false }
                return permit
            },
            onUpdate: nil)
        XCTAssertEqual(fallbackSpy3.runCount, 0,
                       "启动后 launchPermitted 失效绝不允许二次启动")
    }

    // MARK: A3 锁

    @MainActor
    func testExclusiveStoreLockBlocksReadsAndWrites() async throws {
        let root = try makeSandbox("lock-busy")
        let fixture = try await makePrewarmedManager(root: root)
        let lockURL = PrewarmLockFiles.storeLockURL(rootURL: root)
        let holder = try PrewarmFileLock.acquire(
            at: lockURL, mode: .exclusive)
        defer { holder.release() }

        XCTAssertNil(
            PrewarmCacheReadGuard.begin(rootURL: root),
            "排他锁被持有时共享读必须立即失败，绝不无锁运行")
        let verifyResult = await fixture.manager.verifyBundleIntegrity(
            bundleKey: fixture.record.bundleKey)
        XCTAssertFalse(verifyResult, "排他锁被持有时校验必须失败")
        // R11.32A5（合同 §二.1）取代旧「另一任务清理」笼统文案：真实争用现在
        // 使用结构化文案；仅更新文案断言，安全断言（verifyResult=false）不变。
        XCTAssertTrue(
            fixture.manager.lastError?.contains("另一任务") == true
                && fixture.manager.lastError?.contains("暂不能校验") == true,
            fixture.manager.lastError ?? "nil")

        let unpackCounter = Counter()
        let manager2 = makeManager(
            root: root,
            unpack: { _, _ in unpackCounter.increment() })
        let prewarmResult = await manager2.prewarm(ipswURL: fixture.ipswURL)
        XCTAssertNil(prewarmResult)
        XCTAssertEqual(unpackCounter.count, 0, "拿不到共享锁时绝不启动解包")
        // 合同 §二.1：真实争用文案已结构化（不再冒用笼统「清理」旧串）。
        XCTAssertTrue(
            manager2.lastError?.contains("另一任务") == true
                && manager2.lastError?.contains("已安全中止") == true,
            manager2.lastError ?? "nil")

        XCTAssertFalse(fixture.manager.remove(bundleKey: fixture.record.bundleKey),
                       "排他锁被持有时删除必须拒绝")
        // 合同 §二.1：删除拒绝路径同样只断言「另一任务」结构化语义；
        // 安全断言（remove=false 且 bundle 仍在）保持不变。
        XCTAssertTrue(
            fixture.manager.lastError?.contains("另一任务") == true,
            fixture.manager.lastError ?? "nil")
        XCTAssertTrue(
            FileManager.default.fileExists(
                atPath: root.appendingPathComponent(
                    fixture.record.bundleKey).path))
    }

    func testStoreLockRejectsSymlinkAndNeverLivesInsideBundle() throws {
        let root = try makeSandbox("lock-symlink")
        let target = root.appendingPathComponent("target-file")
        try Data("x".utf8).write(to: target)
        let lockURL = PrewarmLockFiles.storeLockURL(rootURL: root)
        try FileManager.default.createSymbolicLink(
            atPath: lockURL.path, withDestinationPath: target.path)
        XCTAssertThrowsError(
            try PrewarmFileLock.acquire(at: lockURL, mode: .exclusive)
        ) { error in
            XCTAssertEqual(error as? PrewarmLockError,
                           .symbolicLink(lockURL.path))
        }
        XCTAssertEqual(lockURL.lastPathComponent, ".prewarm-store.lock")
        XCTAssertFalse(lockURL.path.contains("/pm-"),
                       "锁文件绝不能落入 pm-* 缓存目录")
        // 去掉符号链接后，真实锁文件只能出现在根目录。
        try FileManager.default.removeItem(at: lockURL)
        let bundle = root.appendingPathComponent(
            makeValidBundleKey("a"), isDirectory: true)
        try FileManager.default.createDirectory(
            at: bundle, withIntermediateDirectories: true)
        let handle = try PrewarmFileLock.acquire(
            at: lockURL, mode: .shared)
        handle.release()
        let bundleNames = try FileManager.default.contentsOfDirectory(
            atPath: bundle.path)
        XCTAssertTrue(bundleNames.isEmpty,
                      "锁文件只能位于预热根，绝不能落在 pm-* 目录内：\(bundleNames)")
    }

    @MainActor
    func testAuditDoesNotDeleteWhenAnotherProcessHoldsExclusiveLock() async throws {
        let root = try makeSandbox("lock-audit-child")
        let lockURL = PrewarmLockFiles.storeLockURL(rootURL: root)
        let corruptKey = makeValidBundleKey("c")
        try FileManager.default.createDirectory(
            at: root.appendingPathComponent(corruptKey),
            withIntermediateDirectories: true)
        try Data("corrupt".utf8).write(
            to: root.appendingPathComponent(corruptKey).appendingPathComponent(
                "stray.bin"))
        let holder = try LockHolderProcess(lockPath: lockURL.path)
        defer { holder.stop() }

        let manager = makeManager(root: root)
        let report = await manager.auditAndHealOnStartup()
        XCTAssertNotNil(report.cleanupSkippedReason,
                        "另一进程持有 EX 锁时必须跳过全部删除：\(report)")
        XCTAssertTrue(
            FileManager.default.fileExists(
                atPath: root.appendingPathComponent(corruptKey).path),
            "另一进程持锁时不得删除任何缓存目录")
        XCTAssertTrue(
            report.cleanupSkippedReason?.contains("锁") == true,
            report.cleanupSkippedReason ?? "nil")
    }

    @MainActor
    func testTempLockBusySkipsOrphanTempCleanup() throws {
        let tempRoot = try makeSandbox("temp-lock")
        let orphan = tempRoot.appendingPathComponent(
            "MRA-Prewarm-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(
            at: orphan, withIntermediateDirectories: true)
        let lockURL = PrewarmLockFiles.tempLockURL(tempRoot: tempRoot)
        let holder = try PrewarmFileLock.acquire(at: lockURL, mode: .exclusive)
        PrewarmEngineRouting.cleanupOrphanPrewarmDirectories(
            tempRootOverride: tempRoot)
        XCTAssertTrue(FileManager.default.fileExists(atPath: orphan.path),
                      "临时锁被持有时绝不删除孤儿目录")
        holder.release()
        PrewarmEngineRouting.cleanupOrphanPrewarmDirectories(
            tempRootOverride: tempRoot)
        XCTAssertFalse(FileManager.default.fileExists(atPath: orphan.path),
                       "拿到临时锁后才允许清理")
    }

    // MARK: A3 别名绑定

    @MainActor
    func testEnqueueHitsExistingRecordWithoutWholePackageHash() async throws {
        let root = try makeSandbox("alias-hit")
        let counter = Counter()
        let fixture = try await makePrewarmedManager(
            root: root, wholeHashCounter: counter)
        counter.reset()
        let decision = fixture.manager.enqueuePrewarm(ipswURL: fixture.ipswURL)
        XCTAssertEqual(
            decision, .alreadyPrewarmed(bundleKey: fixture.record.bundleKey))
        XCTAssertFalse(decision.occupiesPrewarmQueue)
        XCTAssertEqual(counter.count, 0,
                       "命中已有记录绝不同步做整包 SHA-256")
    }

    @MainActor
    func testAliasCandidateQueuedWithoutDittoOrSynchronousWholeHash() async throws {
        let root = try makeSandbox("alias-bind")
        let wholeHash = Counter()
        let unpack = Counter()
        let manifest = try buildManifestData()
        let ipswA = try makeFakeIPSW(
            at: root.appendingPathComponent(
                "A/UniversalMac_27.1_26B131_Restore.ipsw"),
            buildManifest: manifest)
        let manager = makeManager(
            root: root,
            unpack: { _, destination in
                unpack.increment()
                try installBundleContents(
                    at: destination, buildManifest: manifest)
            },
            wholeHashCounter: wholeHash)
        let prewarmed = await manager.prewarm(ipswURL: ipswA)
        let record = try XCTUnwrap(
            prewarmed,
            "fixture prewarm: \(manager.lastError ?? "nil")")
        XCTAssertEqual(record.directoryRestoreVerified, true)
        unpack.reset()
        wholeHash.reset()

        let ipswB = try makeSandbox("alias-b")
            .appendingPathComponent("UniversalMac_27.1_26B131_Restore.ipsw")
        try FileManager.default.copyItem(at: ipswA, to: ipswB)
        let decision = manager.enqueuePrewarm(ipswURL: ipswB)
        guard case .queuedForAliasVerification(let candidateKey) = decision else {
            return XCTFail("大小+采样命中必须返回 .queuedForAliasVerification，实际 \(decision)")
        }
        XCTAssertEqual(candidateKey, record.bundleKey)
        XCTAssertEqual(unpack.count, 0, "别名绑定 0 次 ditto")
        XCTAssertEqual(wholeHash.count, 0, "同步入队路径不做整包 SHA-256")

        await manager.awaitAliasVerificationsForTesting()
        manager.refresh()
        let bound = try XCTUnwrap(manager.indexedRecord(forIPSWAt: ipswB))
        XCTAssertEqual(bound.bundleKey, record.bundleKey)
        XCTAssertTrue(
            bound.allIPSWPaths.contains(ipswB.path), "\(bound.allIPSWPaths)")
        XCTAssertEqual(unpack.count, 0, "别名绑定全过程 0 次 ditto")
        XCTAssertEqual(wholeHash.count, 1,
                       "整包 SHA-256 只允许在后台别名核验中执行一次")

        // 原路径 A 删除后 B 仍可用（索引同时登记主路径与全部别名路径）。
        try FileManager.default.removeItem(at: ipswA)
        let afterRemoval = try XCTUnwrap(manager.indexedRecord(forIPSWAt: ipswB))
        XCTAssertEqual(afterRemoval.bundleKey, record.bundleKey)

        // B 作为本次选中的原始 IPSW 路径传给 helper。
        let request = PrewarmRestoreRequest(
            helperURL: root.appendingPathComponent("helper"),
            bundleURL: root.appendingPathComponent(record.bundleKey),
            originalIPSWPath: ipswB,
            logURL: root.appendingPathComponent("log"),
            outputDirectoryURL: root,
            sessionSaltHex: String(repeating: "a", count: 32),
            expectedFingerprint: String(repeating: "b", count: 64),
            cpid: 0x8112, bdid: 0x28,
            expectedBuildManifestSHA256: record.buildManifestSHA256)
        XCTAssertTrue(request.arguments.contains(ipswB.path))
        let originalIndex = try XCTUnwrap(
            request.arguments.firstIndex(of: "--original-ipsw-path"))
        XCTAssertEqual(request.arguments[originalIndex + 1], ipswB.path)
    }

    @MainActor
    func testAliasBindingRejectsWholeHashMismatchWithoutDitto() async throws {
        let root = try makeSandbox("alias-mismatch")
        let manifest = try buildManifestData()
        let ipswA = try makeFakeIPSW(
            at: root.appendingPathComponent(
                "A/UniversalMac_27.1_26B131_Restore.ipsw"),
            buildManifest: manifest,
            fillerBytes: 4 * 1024 * 1024)
        let manager = makeManager(
            root: root,
            unpack: { _, destination in
                try installBundleContents(
                    at: destination, buildManifest: manifest)
            })
        let prewarmed = await manager.prewarm(ipswURL: ipswA)
        let record = try XCTUnwrap(prewarmed)
        let ipswB = try makeSandbox("alias-mismatch-b")
            .appendingPathComponent("UniversalMac_27.1_26B131_Restore.ipsw")
        try FileManager.default.copyItem(at: ipswA, to: ipswB)
        // 修改采样窗口之外的字节：大小与采样一致，但整包 SHA-256 不同。
        var data = try Data(contentsOf: ipswB)
        XCTAssertGreaterThan(data.count, 3 * 1024 * 1024)
        // 采样窗口 = 头 1MB / 中 1MB / 尾 1MB；1/3 偏移落在窗口之外。
        data[data.count / 3] ^= 0xFF
        try data.write(to: ipswB)
        let decision = manager.enqueuePrewarm(ipswURL: ipswB)
        guard case .queuedForAliasVerification = decision else {
            return XCTFail("采样相同应进入后台核验，实际 \(decision)")
        }
        await manager.awaitAliasVerificationsForTesting()
        let aliasError = manager.lastError ?? ""
        manager.refresh()
        XCTAssertNil(manager.indexedRecord(forIPSWAt: ipswB),
                     "整包 SHA-256 不一致时绝不允许绑定别名")
        XCTAssertEqual(record.allIPSWPaths.count, 1)
        XCTAssertTrue(
            aliasError.contains("SHA-256")
                || aliasError.contains("哈希")
                || aliasError.contains("别名核验失败"),
            aliasError.isEmpty ? "nil" : aliasError)
    }

    @MainActor
    func testReleaseAliasClearsAllPathsForBundleKey() async throws {
        let root = try makeSandbox("alias-release")
        let fixture = try await makePrewarmedManager(root: root)
        let ipswB = try makeSandbox("alias-release-b")
            .appendingPathComponent(fixture.ipswURL.lastPathComponent)
        try FileManager.default.copyItem(at: fixture.ipswURL, to: ipswB)
        guard case .queuedForAliasVerification = fixture.manager.enqueuePrewarm(
            ipswURL: ipswB) else {
            return XCTFail("expected alias verification queue")
        }
        await fixture.manager.awaitAliasVerificationsForTesting()
        fixture.manager.refresh()
        XCTAssertNotNil(fixture.manager.indexedRecord(forIPSWAt: ipswB))
        XCTAssertTrue(fixture.manager.releaseAlias(ipswPath: ipswB.path))
        fixture.manager.refresh()
        XCTAssertNil(fixture.manager.indexedRecord(forIPSWAt: ipswB),
                     "释放任一别名必须同步清理该 bundleKey 全部路径")
        XCTAssertNil(fixture.manager.indexedRecord(forIPSWAt: fixture.ipswURL),
                     "释放任一别名必须同步清理该 bundleKey 全部路径")
        XCTAssertTrue(
            FileManager.default.fileExists(
                atPath: root.appendingPathComponent(
                    fixture.record.bundleKey).path),
            "释放别名只清索引，不删缓存目录")
    }

    @MainActor
    func testIndexWriteFailureAfterDeletionReportsRepairNeeded() async throws {
        let root = try makeSandbox("index-repair")
        let fixture = try await makePrewarmedManager(root: root)
        // 让 index.json 的父路径不可写：把 "blocked" 变成普通文件。
        try Data("blocked".utf8).write(
            to: root.appendingPathComponent("blocked"))
        var environment = PrewarmBundleEnvironment(rootURL: root)
        environment.indexFileName = "blocked/index.json"
        environment.availableBytes = { _ in 200 * 1024 * 1024 * 1024 }
        environment.operationBusy = { false }
        let manager = PrewarmBundleManager(environment: environment)
        // R11.31.10 D-01：索引不可读时 fail-closed，绝不先删目录再假成功。
        XCTAssertFalse(manager.remove(bundleKey: fixture.record.bundleKey))
        let message = manager.lastError ?? ""
        XCTAssertTrue(message.contains("拒绝删除"), message)
        XCTAssertTrue(message.contains("记录保留"), message)
        XCTAssertTrue(
            FileManager.default.fileExists(
                atPath: root.appendingPathComponent(
                    fixture.record.bundleKey).path),
            "索引不可读时必须保留缓存目录与记录")
    }

    // MARK: A4 refresh / 巡检 / pending

    @MainActor
    func testRefreshIsReadOnlyAndNeverCleansTempDirectories() async throws {
        let root = try makeSandbox("refresh-readonly")
        let fixture = try await makePrewarmedManager(root: root)
        let tempDir = root.appendingPathComponent(
            ".tmp-refresh-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(
            at: tempDir, withIntermediateDirectories: true)
        let beforeEntries = fixture.manager.entries
        let beforePaths = fixture.manager.indexedIPSWPaths
        fixture.manager.refresh()
        XCTAssertTrue(FileManager.default.fileExists(atPath: tempDir.path),
                      "普通 refresh() 必须纯只读，绝不删除 .tmp-*")
        XCTAssertEqual(fixture.manager.entries, beforeEntries)
        XCTAssertEqual(fixture.manager.indexedIPSWPaths, beforePaths)
    }

    @MainActor
    func testAuditRestoresHealthyOrphanWithoutDeleting() async throws {
        let root = try makeSandbox("audit-orphan")
        let key = makeValidBundleKey("d")
        let bundle = root.appendingPathComponent(key, isDirectory: true)
        let manifestData = try buildManifestData()
        _ = try writeBundleStructure(
            at: bundle, buildManifest: manifestData)
        let sourceIPSW = root.appendingPathComponent(
            "UniversalMac_27.1_26B131_Restore.ipsw")
        try Data(repeating: 0x43, count: 512).write(to: sourceIPSW)
        let manifest = try writePrewarmManifest(
            bundleURL: bundle,
            bundleKey: key,
            sourceIPSWPath: sourceIPSW.path)
        XCTAssertTrue(
            PrewarmIntegrityChecker.verifyQuick(
                bundleURL: bundle,
                record: makeRecord(manifest: manifest,
                                   ipswPath: sourceIPSW.path)).isValid)
        try writeIndex(root: root, records: [])

        let manager = makeManager(root: root)
        let report = await manager.auditAndHealOnStartup()
        XCTAssertTrue(report.restoredOrphanBundleKeys.contains(key), "\(report)")
        XCTAssertTrue(FileManager.default.fileExists(atPath: bundle.path),
                      "恢复孤儿只补登索引，绝不删除")
        manager.refresh()
        let restored = try XCTUnwrap(manager.indexedRecord(forIPSWAt: sourceIPSW))
        XCTAssertEqual(restored.bundleKey, key)
        XCTAssertEqual(restored.directoryRestoreVerified, true,
                       "健康孤儿补登时必须完成结构校验")
    }

    @MainActor
    func testAuditDeletesConfirmedCorruptAndInactiveTempButKeepsActiveTemp() async throws {
        let root = try makeSandbox("audit-cleanup")
        let corruptKey = makeValidBundleKey("e")
        let corrupt = root.appendingPathComponent(corruptKey, isDirectory: true)
        try FileManager.default.createDirectory(
            at: corrupt, withIntermediateDirectories: true)
        try Data("not a bundle".utf8).write(
            to: corrupt.appendingPathComponent("stray.bin"))
        try writeIndex(root: root, records: [])

        let deadTemp = root.appendingPathComponent(
            ".tmp-dead-\(UUID().uuidString)", isDirectory: true)
        let activeTemp = root.appendingPathComponent(
            ".tmp-active-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(
            at: deadTemp, withIntermediateDirectories: true)
        try FileManager.default.createDirectory(
            at: activeTemp, withIntermediateDirectories: true)
        PrewarmTempRegistry.shared.markActive(activeTemp.lastPathComponent)
        defer {
            PrewarmTempRegistry.shared.markInactive(activeTemp.lastPathComponent)
        }

        let manager = makeManager(root: root)
        let report = await manager.auditAndHealOnStartup()
        XCTAssertTrue(report.removedBundleKeys.contains(corruptKey), "\(report)")
        XCTAssertTrue(report.removedTempDirectoryNames.contains(
            deadTemp.lastPathComponent), "\(report)")
        XCTAssertFalse(FileManager.default.fileExists(atPath: corrupt.path))
        XCTAssertFalse(FileManager.default.fileExists(atPath: deadTemp.path))
        XCTAssertTrue(FileManager.default.fileExists(atPath: activeTemp.path),
                      "活动 .tmp-* 绝不能被巡检删除")
    }

    @MainActor
    func testAuditSkipsCleanupWhenIndexUnreadable() async throws {
        let root = try makeSandbox("audit-index")
        let corruptKey = makeValidBundleKey("f")
        try FileManager.default.createDirectory(
            at: root.appendingPathComponent(corruptKey),
            withIntermediateDirectories: true)
        try Data("garbage".utf8).write(
            to: root.appendingPathComponent("index.json"))
        let manager = makeManager(root: root)
        let report = await manager.auditAndHealOnStartup()
        XCTAssertNotNil(report.cleanupSkippedReason)
        XCTAssertTrue(
            report.cleanupSkippedReason?.contains("索引") == true,
            report.cleanupSkippedReason ?? "nil")
        XCTAssertTrue(
            FileManager.default.fileExists(
                atPath: root.appendingPathComponent(corruptKey).path),
            "索引不可读时绝不删除")
    }

    @MainActor
    func testAuditReportsStepsInStrictOrder() async throws {
        let root = try makeSandbox("audit-order")
        let observer = StringCollector()
        var environment = PrewarmBundleEnvironment(rootURL: root)
        environment.availableBytes = { _ in 200 * 1024 * 1024 * 1024 }
        environment.operationBusy = { false }
        environment.auditStepObserver = { step in observer.append(step) }
        let manager = PrewarmBundleManager(environment: environment)
        let report = await manager.auditAndHealOnStartup()
        // R11.31.8：新增 legacyVerification 步（cleanup 之后、pending 之前）。
        XCTAssertEqual(
            report.order,
            [.restoreOrphans, .cleanup, .legacyVerification, .pending])
        XCTAssertEqual(
            observer.snapshot,
            ["restoreOrphans", "cleanup", "legacyVerification", "pending"],
            "启动巡检必须严格有序且顺序固定")
    }

    @MainActor
    func testStartupKickoffIsSingleAsyncTrigger() async throws {
        let root = try makeSandbox("kickoff")
        let observer = StringCollector()
        var environment = PrewarmBundleEnvironment(rootURL: root)
        environment.availableBytes = { _ in 200 * 1024 * 1024 * 1024 }
        environment.operationBusy = { false }
        environment.auditStepObserver = { step in observer.append(step) }
        let manager = PrewarmBundleManager(environment: environment)
        PrewarmStartupMaintenance.resetForTesting()
        defer { PrewarmStartupMaintenance.resetForTesting() }
        let first = PrewarmStartupMaintenance.kickoff(manager: manager)
        let second = PrewarmStartupMaintenance.kickoff(manager: manager)
        XCTAssertNotNil(first, "首次启动必须异步触发巡检")
        XCTAssertNil(second, "重复 onAppear 不得重复巡检")
        await first?.value
        XCTAssertEqual(
            observer.snapshot,
            ["restoreOrphans", "cleanup", "legacyVerification", "pending"])
        XCTAssertNotNil(PrewarmStartupMaintenance.lastReport)

        let contentView = try sourceText(
            "Sources/DeviceCapturePrototype/ContentView.swift")
        XCTAssertTrue(contentView.contains("PrewarmStartupMaintenance.kickoff()"))
    }

    func testPendingJournalAtomicWriteSchemaAndFsync() throws {
        let root = try makeSandbox("pending-write")
        let fsyncObserver = StringCollector()
        let journal = PrewarmPendingJournal(
            rootURL: root,
            fsyncObserver: { kind in fsyncObserver.append(kind) })
        let entry = PrewarmPendingEntry(
            path: "/tmp/UniversalMac_27.1_26B131_Restore.ipsw",
            sourceSize: 123,
            sampleDigest: "digest",
            generation: "g1",
            state: "pending",
            autoAttempts: 0,
            userCancelled: false)
        try journal.save([entry])
        XCTAssertEqual(fsyncObserver.snapshot, ["file", "parent"],
                       "pending 原子写必须 fsync 文件与父目录")
        let raw = try Data(contentsOf: journal.fileURL)
        let object = try XCTUnwrap(
            JSONSerialization.jsonObject(with: raw) as? [String: Any])
        XCTAssertEqual(object["schemaVersion"] as? Int, 1)
        let entries = try XCTUnwrap(object["entries"] as? [[String: Any]])
        XCTAssertEqual(entries.count, 1)
        XCTAssertEqual(
            Set(entries[0].keys),
            ["path", "sourceSize", "sampleDigest", "generation",
             "state", "autoAttempts", "userCancelled"])
        let loaded = journal.load()
        XCTAssertNil(loaded.corruptBackupPath)
        XCTAssertEqual(loaded.entries, [entry])
    }

    func testPendingCorruptFileIsPreservedAsCorrupt() throws {
        let root = try makeSandbox("pending-corrupt")
        let journal = PrewarmPendingJournal(rootURL: root)
        try Data("this is not json".utf8).write(to: journal.fileURL)
        let loaded = journal.load()
        XCTAssertNotNil(loaded.corruptBackupPath)
        XCTAssertTrue(loaded.entries.isEmpty)
        XCTAssertFalse(loaded.issues.isEmpty)
        XCTAssertFalse(FileManager.default.fileExists(
            atPath: journal.fileURL.path))
        XCTAssertTrue(FileManager.default.fileExists(
            atPath: journal.corruptBackupURL.path),
            "损坏 JSON 必须保留为 .corrupt，绝不静默丢弃")
        XCTAssertEqual(
            try Data(contentsOf: journal.corruptBackupURL),
            Data("this is not json".utf8))
    }

    func testPendingAutoAttemptQuotaPersistedBeforeRetry() throws {
        let root = try makeSandbox("pending-quota")
        let journal = PrewarmPendingJournal(rootURL: root)
        let entry = PrewarmPendingEntry(
            path: "/tmp/a.ipsw", sourceSize: 1, sampleDigest: "d",
            generation: "gen-1", state: "pending", autoAttempts: 0,
            userCancelled: false)
        try journal.upsert(entry)
        XCTAssertTrue(journal.consumeAutoAttempt(
            path: entry.path, generation: entry.generation))
        // 额度必须在重试前持久化：新实例从磁盘读到的就是 1。
        let reloaded = PrewarmPendingJournal(rootURL: root).load().entries
        XCTAssertEqual(reloaded.first?.autoAttempts, 1)
        XCTAssertFalse(journal.consumeAutoAttempt(
            path: entry.path, generation: entry.generation),
            "自动重试额度上限 1 次")
        XCTAssertFalse(journal.consumeAutoAttempt(
            path: entry.path, generation: "other-generation"),
            "代次不符不得消耗额度")
    }

    func testPendingCancelPersistedAndOldGenerationIgnored() throws {
        let root = try makeSandbox("pending-cancel")
        let journal = PrewarmPendingJournal(rootURL: root)
        let entry = PrewarmPendingEntry(
            path: "/tmp/cancel.ipsw", sourceSize: 1, sampleDigest: "d",
            generation: "old", state: "pending", autoAttempts: 0,
            userCancelled: false)
        try journal.upsert(entry)
        try journal.markUserCancelled(path: entry.path)
        let reloaded = PrewarmPendingJournal(rootURL: root).load().entries
        XCTAssertEqual(reloaded.first?.userCancelled, true,
                       "取消必须持久化")
        XCTAssertFalse(journal.consumeAutoAttempt(
            path: entry.path, generation: "old"))

        // 新一代次（用户重新入队）不被旧取消影响。
        var fresh = entry
        fresh.generation = "new"
        fresh.userCancelled = false
        fresh.autoAttempts = 0
        try journal.upsert(fresh)
        XCTAssertTrue(journal.consumeAutoAttempt(
            path: entry.path, generation: "new"),
            "旧代次的取消绝不能阻塞新代次")
    }

    @MainActor
    func testPendingOfflineOrBusyDefersWithoutConsumingQuota() async throws {
        let root = try makeSandbox("pending-offline")
        let journal = PrewarmPendingJournal(rootURL: root)
        let entry = PrewarmPendingEntry(
            path: root.appendingPathComponent(
                "UniversalMac_27.1_26B131_Restore.ipsw").path,
            sourceSize: 1, sampleDigest: "d",
            generation: "g-offline", state: "pending", autoAttempts: 0,
            userCancelled: false)
        try journal.upsert(entry)
        let manager = makeManager(root: root, volumeOnline: false)
        let report = await manager.auditAndHealOnStartup()
        XCTAssertTrue(report.pendingDeferredPaths.contains(entry.path), "\(report)")
        XCTAssertEqual(
            PrewarmPendingJournal(rootURL: root)
                .load().entries.first?.autoAttempts, 0,
            "卷离线只延期，绝不消耗重试额度")
        XCTAssertFalse(report.pendingCompletedPaths.contains(entry.path))
    }

    @MainActor
    func testPendingCompletionRequiresPublishIndexAndVerify() async throws {
        let root = try makeSandbox("pending-complete")
        let manifest = try buildManifestData()
        let ipsw = try makeFakeIPSW(
            at: root.appendingPathComponent(
                "staging/UniversalMac_27.1_26B131_Restore.ipsw"),
            buildManifest: manifest)
        let moved = root.appendingPathComponent(
            "UniversalMac_27.1_26B131_Restore.ipsw")
        try FileManager.default.moveItem(at: ipsw, to: moved)
        let journal = PrewarmPendingJournal(rootURL: root)
        let entry = PrewarmPendingEntry(
            path: moved.path,
            sourceSize: Int64((try? FileManager.default.attributesOfItem(
                atPath: moved.path)[.size] as? Int64) ?? 0),
            sampleDigest: IPSWSampleDigest.digest(of: moved) ?? "",
            generation: "g-complete", state: "pending", autoAttempts: 0,
            userCancelled: false)
        try journal.upsert(entry)

        var environment = PrewarmBundleEnvironment(rootURL: root)
        environment.availableBytes = { _ in 200 * 1024 * 1024 * 1024 }
        environment.operationBusy = { false }
        // R11.31.8：启动 pending 默认避让首帧；本用例验证即时重试语义，注入 0 延迟。
        environment.pendingRetryDelaySeconds = 0
        environment.runUnpack = { _, destination in
            try installBundleContents(
                at: destination, buildManifest: manifest)
        }
        let manager = PrewarmBundleManager(environment: environment)
        let report = await manager.auditAndHealOnStartup()
        XCTAssertTrue(report.pendingCompletedPaths.contains(moved.path), "\(report)")
        XCTAssertTrue(PrewarmPendingJournal(rootURL: root).load().entries.isEmpty,
                      "发布 + 写索引 + verify 全部通过后才允许移除 pending 条目")
        manager.refresh()
        let record = try XCTUnwrap(manager.indexedRecord(forIPSWAt: moved))
        XCTAssertTrue(FileManager.default.fileExists(
            atPath: root.appendingPathComponent(record.bundleKey).path))
    }

    @MainActor
    func testWholePackageHashOnlyHappensInBackgroundAliasVerification() throws {
        // 源码约束：同步入队路径绝不出现整包哈希调用。
        let source = try sourceText(
            "Sources/DeviceCapturePrototype/PrewarmBundleManager.swift")
        let enqueueRegion = try sourceRegion(
            "Sources/DeviceCapturePrototype/PrewarmBundleManager.swift",
            from: "func enqueuePrewarm(",
            to: "func clearPrewarmError(")
        for banned in ["sha256(ofFileAt:", "computeWholeSHA256", "IPSWMetadataReader"] {
            XCTAssertFalse(enqueueRegion.contains(banned),
                           "同步入队路径禁止 \(banned)")
        }
        XCTAssertTrue(source.contains("computeWholeSHA256"))
    }
}

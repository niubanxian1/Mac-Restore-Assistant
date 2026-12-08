// mra-deep-restore-helper — MRA 标准 / 深度诊断抹盘 Restore 的独立签名子进程。
//
// 设计边界（不要放宽）：
//   * 只有本可执行文件可以 dlopen MobileDevice.framework；MRA 主进程不得 dlopen。
//   * 只实现抹盘 Restore（erase-restore）。不存在其它恢复行为的分支。
//   * 原始 ECID 绝不出现在 stdout、argv、JSON 或任何写出的文件里；
//     只输出「会话盐 + ECID」派生的 SHA-256 指纹。
//   * 缺少 --confirm-erase-restore 时在接触框架之前就 fail-closed 退出 2。
//   * 只对通过 (指纹, CPID, BDID) 校验的那一个设备对象发起一次 Restore。
//
// 调用路径完全沿用已跑通的 PoC（/Users/Shared/MRA_MD_LOG_POC/mra_md_poc.m）：
//   AMRestoreEnableFileLogging(path) / AMRestoreSetLogLevel(7)
//   AMRestorableDeviceCopyDefaultRestoreOptions()
//   options[RestoreBundlePath] = CFString(local path)，不设 OriginalPathOverride
//   options[AuthInstallRestoreBehavior] = "Erase"、options[RestoreBehavior] = "Erase"
//   AMRestorableDeviceRestore(device, options, callback, context)
//   void callback(void *device, CFDictionaryRef event, void *context)
//
// 退出码：0=设备终态 Successful；3=设备终态 Failed；4=无终态（设备结果未知）；
//         2=前置校验拒绝（未发起 Restore）；5=框架/ABI 错误；143=收到 SIGTERM。
//
// 预解压目录模式（R10，`run --prewarm-bundle <dir>`，仅抹盘 Restore）：
//   * RestoreBundlePath 直接指向预解压目录；不要求也绝不执行 IPSW 文件大小 /
//     整包 SHA-256 / 三段采样校验（目录不是 IPSW 文件）。
//   * 目录必须是绝对路径、已存在的真实目录、非符号链接，且日志 / 输出目录 /
//     租约路径都不得位于目录内（helper 绝不允许向 bundle 写入）。
//   * 只读消费由「Restore 前后元数据快照一致」证明，并在 JSONL 中显式报告。
//   * 该标记不要求也不检查"深度诊断"模式：标准抹盘 Restore 与深度诊断
//     Restore 复用同一条 `run --mode erase-restore` 契约，两者都允许使用。
//   * 只有回调终态 status=Successful 才允许退出 0；restore_started 的
//     asyncResult 永远不是完成信号。终态后只保留短有界刷盘窗口即退出，
//     绝不等待 terminalTimeout 的剩余预算。
//   * 仅适用于 Apple Silicon（M 系列）抹盘 Restore；CPID 0x8012（T2）拒绝。
//     不存在 Revive / T2 的预解压语义。

#import <Foundation/Foundation.h>

static char gMraTempBundleLink[PATH_MAX];
static void mraCleanupTempBundleLink(void) {
    if (gMraTempBundleLink[0]) {
        unlink(gMraTempBundleLink);
        gMraTempBundleLink[0] = '\0';
    }
}

#import <CoreFoundation/CoreFoundation.h>
#import <CommonCrypto/CommonDigest.h>
#include <dirent.h>
#include <dlfcn.h>
#include <math.h>
#include <pthread.h>
#include <errno.h>
#include <fcntl.h>
#include <signal.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <unistd.h>
#include <sys/stat.h>

// MARK: - 框架符号

typedef void (*MDNotifyCallback)(void *device, uint32_t event, void *context);
typedef int (*MDEnableFileLogging)(const char *path);
typedef int (*MDSetLogLevel)(int level);
typedef int (*MDRegister)(MDNotifyCallback callback, void *context, CFTypeRef *error);
typedef int (*MDUnregister)(int token);
typedef uint32_t (*MDGetState)(void *device);
typedef uint64_t (*MDGetECID)(void *device);
typedef uint32_t (*MDGetChipID)(void *device);
typedef uint32_t (*MDGetBoardID)(void *device);
typedef CFDictionaryRef (*MDCopyOptions)(void);
// PoC 已跑通的四参数形态：x0=device, x1=options, x2=callback, x3=context。
typedef int (*MDRestore)(void *device, CFDictionaryRef options, void *callback, void *context);

// MobileDevice.framework 在 macOS 上有两个合法位置：系统卷，以及 Apple
// cryptex 挂载的 /Library/Apple/System/Library/...（较新系统上常见）。
// 逐个尝试，全部失败时报出完整的搜索路径，绝不猜测、绝不崩溃。
static const char *kFrameworkCandidates[] = {
    "/System/Library/PrivateFrameworks/MobileDevice.framework/Versions/A/MobileDevice",
    "/Library/Apple/System/Library/PrivateFrameworks/MobileDevice.framework/Versions/A/MobileDevice",
    "/System/Library/PrivateFrameworks/MobileDevice.framework/MobileDevice",
    "/Library/Apple/System/Library/PrivateFrameworks/MobileDevice.framework/MobileDevice",
};
static const size_t kFrameworkCandidateCount =
    sizeof(kFrameworkCandidates) / sizeof(kFrameworkCandidates[0]);

/// 最近一次成功加载的框架路径（诊断用；不含设备信息）。
static const char *gLoadedFrameworkPath = NULL;

static NSArray<NSString *> *frameworkSearchPaths(void);

static struct {
    void *handle;
    MDEnableFileLogging enableFileLogging;
    MDSetLogLevel setLogLevel;
    MDRegister registerNotifications;
    MDUnregister unregisterNotifications;
    MDGetState getState;
    MDGetECID getECID;
    MDGetChipID getChipID;
    MDGetBoardID getBoardID;
    MDCopyOptions copyOptions;
    MDRestore restore;
} g;

static volatile sig_atomic_t gStopRequested = 0;
static volatile sig_atomic_t gFatalSignal = 0;

/// 只有 SIGTERM/SIGINT 代表"用户请求停止"；崩溃类信号必须区分出来，
/// 绝不能把 SIGSEGV/SIGBUS 误报成用户停止（P1-3）。
static void onSignal(int sig) {
    (void)sig;
    gStopRequested = 1; // async-signal-safe：只置标志，绝不做任何 I/O。
}

static void onFatalSignal(int sig) {
    gFatalSignal = sig;
    // 崩溃类信号只记录并立刻退出，避免在异常状态继续驱动框架。
    _exit(128 + sig);
}

// 框架回调可能来自多个线程：状态修改与 JSON 输出都必须串行化（P1-3）。
static pthread_mutex_t gEmitLock = PTHREAD_MUTEX_INITIALIZER;
static pthread_mutex_t gStateLock = PTHREAD_MUTEX_INITIALIZER;
/// LogData 文件写入与关闭必须同一把锁：避免并发写与 fclose 后的 use-after-close。
static pthread_mutex_t gLogDataLock = PTHREAD_MUTEX_INITIALIZER;
static volatile int gCallbacksClosed = 0;
/// restore 调用后框架仍可能在异步运行：此时绝不允许 CFRelease 活动对象。
static int gRestoreInFlight = 0;

// MARK: - JSONL 输出（stdout 无缓冲）

static void emit(NSDictionary *object) {
    pthread_mutex_lock(&gEmitLock);
    NSError *error = nil;
    NSData *data = [NSJSONSerialization dataWithJSONObject:object
                                                   options:NSJSONWritingSortedKeys
                                                     error:&error];
    if (!data) {
        fputs("{\"event\":\"internal\",\"reason\":\"json-encode-failed\"}\n", stdout);
        fflush(stdout);
        pthread_mutex_unlock(&gEmitLock);
        return;
    }
    fwrite(data.bytes, 1, data.length, stdout);
    fputc('\n', stdout);
    fflush(stdout);
    pthread_mutex_unlock(&gEmitLock);
}

static void emitRefused(NSString *reason) {
    emit(@{ @"event": @"refused", @"reason": reason ?: @"UNKNOWN" });
}

// MARK: - 校验（run 与 selftest 共用的唯一实现）

struct dev_entry {
    uint64_t ecid;
    uint32_t cpid;
    uint32_t bdid;
    uint32_t state;
};

typedef NS_ENUM(int, VerifyResult) {
    VerifyAccepted = 0,
    VerifyNoDevices,
    VerifyMultipleDevices,
    VerifyFingerprintMismatch,
    VerifyCPIDMismatch,
    VerifyBDIDMismatch,
    VerifyDuplicateMatchingTarget,
};

static NSString *verifyReason(VerifyResult result) {
    switch (result) {
        case VerifyAccepted: return @"ACCEPTED";
        case VerifyNoDevices: return @"NO_DEVICES";
        case VerifyMultipleDevices: return @"MULTIPLE_DEVICES";
        case VerifyFingerprintMismatch: return @"FINGERPRINT_MISMATCH";
        case VerifyCPIDMismatch: return @"CPID_MISMATCH";
        case VerifyBDIDMismatch: return @"BDID_MISMATCH";
        case VerifyDuplicateMatchingTarget: return @"DUPLICATE_MATCHING_TARGET";
    }
    return @"UNKNOWN";
}

/// 指纹 = SHA-256(盐 ‖ ECID 的小端 8 字节)，小写十六进制。
/// App 侧 `DeepRestoreIdentity.fingerprint` 逐字节一致。
static void fingerprintFor(uint64_t ecid,
                           const uint8_t *salt,
                           size_t saltLength,
                           char out[65]) {
    uint8_t buffer[16 + 8];
    if (saltLength > 16) { saltLength = 16; }
    memcpy(buffer, salt, saltLength);
    // arm64 为小端：直接写入本机表示即「ECID 小端 8 字节」，与 App 侧一致。
    memcpy(buffer + 16, &ecid, 8);
    unsigned char digest[CC_SHA256_DIGEST_LENGTH];
    CC_SHA256(buffer, (CC_LONG)(16 + 8), digest);
    for (int index = 0; index < CC_SHA256_DIGEST_LENGTH; index++) {
        sprintf(out + index * 2, "%02x", digest[index]);
    }
    out[64] = '\0';
}

/// 文件 SHA-256（小写十六进制）。用于 IPSW 内容身份复核。
static BOOL sha256OfFile(NSString *path, char out[65]) {
    int fd = open(path.fileSystemRepresentation, O_RDONLY | O_CLOEXEC | O_NOFOLLOW);
    if (fd < 0) { return NO; }
    CC_SHA256_CTX context;
    CC_SHA256_Init(&context);
    uint8_t buffer[1 << 20];
    ssize_t readBytes = 0;
    while ((readBytes = read(fd, buffer, sizeof(buffer))) > 0) {
        CC_SHA256_Update(&context, buffer, (CC_LONG)readBytes);
    }
    close(fd);
    if (readBytes < 0) { return NO; }
    unsigned char digest[CC_SHA256_DIGEST_LENGTH];
    CC_SHA256_Final(digest, &context);
    for (int index = 0; index < CC_SHA256_DIGEST_LENGTH; index++) {
        sprintf(out + index * 2, "%02x", digest[index]);
    }
    out[64] = '\0';
    return YES;
}

/// 采样内容摘要：文件头 / 中间 / 尾部各 1 MiB 的 SHA-256（R5.1 起为三段）。
/// 在不解包 19.8 GB IPSW 的前提下，能检出"同大小但内容被替换"的情况。
static BOOL sampledDigestOfFile(NSString *path, char out[65]) {
    int fd = open(path.fileSystemRepresentation, O_RDONLY | O_CLOEXEC | O_NOFOLLOW);
    if (fd < 0) { return NO; }
    struct stat info;
    if (fstat(fd, &info) != 0) { close(fd); return NO; }
    const size_t chunk = 1 << 20;
    uint8_t *buffer = malloc(chunk);
    if (!buffer) { close(fd); return NO; }
    CC_SHA256_CTX context;
    CC_SHA256_Init(&context);
    off_t tailOffset = info.st_size > (off_t)chunk ? info.st_size - (off_t)chunk : 0;
    off_t middleOffset = info.st_size > (off_t)chunk
        ? (info.st_size - (off_t)chunk) / 2 : 0;
    // 顺序固定：头 → 中 → 尾，与 Swift `IPSWSampleDigest` 完全一致。
    off_t offsets[3] = { 0, middleOffset, tailOffset };
    BOOL ok = YES;
    for (int index = 0; index < 3; index++) {
        ssize_t got = pread(fd, buffer, chunk, offsets[index]);
        if (got > 0) {
            CC_SHA256_Update(&context, buffer, (CC_LONG)got);
        } else if (got < 0) {
            ok = NO;
            break;
        }
    }
    free(buffer);
    close(fd);
    if (!ok) { return NO; }
    unsigned char digest[CC_SHA256_DIGEST_LENGTH];
    CC_SHA256_Final(digest, &context);
    for (int index = 0; index < CC_SHA256_DIGEST_LENGTH; index++) {
        sprintf(out + index * 2, "%02x", digest[index]);
    }
    out[64] = '\0';
    return YES;
}

// MARK: - 预解压 bundle（R10，只读消费）

/// 预解压目录的只读事实。全部来自 lstat / opendir / stat，不读取文件内容。
struct prewarm_bundle_facts {
    BOOL absolute;
    BOOL exists;
    BOOL isDirectory;
    BOOL isSymlink;
    BOOL readable;
    BOOL buildManifestPresent;
    BOOL buildManifestReadable;
    char buildManifestSHA256[65];
    unsigned long long entryCount;
    unsigned long long totalBytes;
    char snapshot[65];
};

/// 路径比较用：优先 realpath 自身；文件尚不存在时解析父目录，避免把
/// /tmp 这类符号链接前缀误判成"目录之外"。
static NSString *resolveComparablePath(NSString *path) {
    NSString *standard = path.stringByStandardizingPath;
    const char *resolved = realpath(standard.fileSystemRepresentation, NULL);
    if (resolved) {
        NSString *result = @(resolved);
        free((void *)resolved);
        return result;
    }
    NSString *parent = standard.stringByDeletingLastPathComponent;
    if (parent.length == 0) { return standard; }
    const char *resolvedParent = realpath(parent.fileSystemRepresentation, NULL);
    if (resolvedParent) {
        NSString *result = [@(resolvedParent)
            stringByAppendingPathComponent:standard.lastPathComponent];
        free((void *)resolvedParent);
        return result;
    }
    return standard;
}

/// child 是否等于 parent 或位于 parent 之内（阻止日志/输出写进预解压目录）。
static BOOL pathIsInside(NSString *child, NSString *parent) {
    if (child.length == 0 || parent.length == 0) { return NO; }
    NSString *resolvedChild = resolveComparablePath(child);
    NSString *resolvedParent = resolveComparablePath(parent);
    if ([resolvedChild isEqualToString:resolvedParent]) { return YES; }
    NSString *prefix = [resolvedParent hasSuffix:@"/"]
        ? resolvedParent : [resolvedParent stringByAppendingString:@"/"];
    return [resolvedChild hasPrefix:prefix];
}

static NSString *stringFromDirentName(const char *name) {
    NSString *text = [[NSString alloc] initWithBytes:name
                                              length:strlen(name)
                                            encoding:NSUTF8StringEncoding];
    if (!text) {
        text = [[NSString alloc] initWithBytes:name
                                        length:strlen(name)
                                      encoding:NSISOLatin1StringEncoding];
    }
    return text ?: @"?";
}

/// 递归枚举 bundle 元数据（不跟随符号链接、不打开文件内容）。
/// 记录 = 相对路径 | 是否目录 | 是否符号链接 | mtime 秒 | mtime 纳秒 | 大小。
static BOOL walkPrewarmBundle(NSString *root,
                              NSString *relativePrefix,
                              NSMutableArray<NSString *> *records,
                              unsigned long long *entryCount,
                              unsigned long long *totalBytes) {
    NSString *directoryPath = relativePrefix.length
        ? [root stringByAppendingPathComponent:relativePrefix] : root;
    DIR *directory = opendir(directoryPath.fileSystemRepresentation);
    if (!directory) { return NO; }
    BOOL ok = YES;
    struct dirent *entry = NULL;
    while ((entry = readdir(directory)) != NULL) {
        const char *name = entry->d_name;
        if (strcmp(name, ".") == 0 || strcmp(name, "..") == 0) { continue; }
        NSString *nameText = stringFromDirentName(name);
        NSString *relative = relativePrefix.length
            ? [relativePrefix stringByAppendingPathComponent:nameText] : nameText;
        NSString *fullPath = [root stringByAppendingPathComponent:relative];
        struct stat info;
        if (lstat(fullPath.fileSystemRepresentation, &info) != 0) {
            ok = NO;
            break;
        }
        BOOL isDirectory = S_ISDIR(info.st_mode) ? YES : NO;
        BOOL isSymlink = S_ISLNK(info.st_mode) ? YES : NO;
        *entryCount += 1;
        unsigned long long size = (unsigned long long)info.st_size;
        if (!isDirectory) { *totalBytes += size; }
        [records addObject:[NSString stringWithFormat:@"%s|%d|%d|%lld|%lld|%llu",
                            relative.UTF8String ?: "?",
                            isDirectory ? 1 : 0,
                            isSymlink ? 1 : 0,
                            (long long)info.st_mtimespec.tv_sec,
                            (long long)info.st_mtimespec.tv_nsec,
                            size]];
        // 只有真实目录才递归；符号链接即使指向目录也不跟随。
        if (isDirectory) {
            if (!walkPrewarmBundle(root, relative, records, entryCount, totalBytes)) {
                ok = NO;
                break;
            }
        }
    }
    closedir(directory);
    return ok;
}

/// 目录元数据快照：条目数、总字节、以及排序后逐条元数据的 SHA-256。
/// 用于证明 Restore 前后 bundle 未被写入（不读取任何文件内容）。
static BOOL snapshotBundleDirectory(NSString *root,
                                    unsigned long long *entryCount,
                                    unsigned long long *totalBytes,
                                    char out[65]) {
    NSMutableArray<NSString *> *records = [NSMutableArray array];
    unsigned long long count = 0;
    unsigned long long bytes = 0;
    if (!walkPrewarmBundle(root, @"", records, &count, &bytes)) { return NO; }
    [records sortUsingSelector:@selector(compare:)];
    CC_SHA256_CTX context;
    CC_SHA256_Init(&context);
    for (NSString *record in records) {
        const char *utf8 = record.UTF8String;
        if (!utf8) { return NO; }
        CC_SHA256_Update(&context, utf8, (CC_LONG)strlen(utf8));
        CC_SHA256_Update(&context, "\n", 1);
    }
    unsigned char digest[CC_SHA256_DIGEST_LENGTH];
    CC_SHA256_Final(digest, &context);
    for (int index = 0; index < CC_SHA256_DIGEST_LENGTH; index++) {
        sprintf(out + index * 2, "%02x", digest[index]);
    }
    out[64] = '\0';
    *entryCount = count;
    *totalBytes = bytes;
    return YES;
}

/// 校验 --prewarm-bundle 路径：存在、真实目录、非符号链接、可读、可快照。
/// 返回 NO 时 facts 仍带有已观察到的字段，调用方据此给出精确拒绝原因。
static BOOL inspectPrewarmBundle(NSString *path, struct prewarm_bundle_facts *facts) {
    memset(facts, 0, sizeof(*facts));
    facts->absolute = (path.length > 0 && path.isAbsolutePath) ? YES : NO;
    struct stat info;
    if (lstat(path.fileSystemRepresentation, &info) != 0) {
        facts->exists = NO;
        return NO;
    }
    facts->exists = YES;
    facts->isSymlink = S_ISLNK(info.st_mode) ? YES : NO;
    facts->isDirectory = S_ISDIR(info.st_mode) ? YES : NO;
    facts->readable = access(path.fileSystemRepresentation, R_OK | X_OK) == 0 ? YES : NO;
    NSString *manifestPath = [path stringByAppendingPathComponent:@"BuildManifest.plist"];
    facts->buildManifestPresent =
        [[NSFileManager defaultManager] fileExistsAtPath:manifestPath] ? YES : NO;
    if (facts->buildManifestPresent) {
        facts->buildManifestReadable = sha256OfFile(manifestPath, facts->buildManifestSHA256);
    }
    if (!facts->isDirectory || facts->isSymlink || !facts->readable) { return NO; }
    return snapshotBundleDirectory(path,
                                   &facts->entryCount,
                                   &facts->totalBytes,
                                   facts->snapshot);
}

static NSString *prewarmSnapshotText(const char *snapshot) {
    return snapshot[0] ? @(snapshot) : @"UNKNOWN";
}

static void emitPrewarmBundle(const struct prewarm_bundle_facts *facts) {
    emit(@{ @"event": @"prewarm_bundle",
            @"path": @"<session>",
            @"absolute": @(facts->absolute),
            @"isDirectory": @(facts->isDirectory),
            @"isSymlink": @(facts->isSymlink),
            @"readable": @(facts->readable),
            @"buildManifestPresent": @(facts->buildManifestPresent),
            @"buildManifestReadable": @(facts->buildManifestReadable),
            @"buildManifestSHA256": facts->buildManifestSHA256[0]
                ? @(facts->buildManifestSHA256) : @"UNKNOWN",
            @"entryCount": @(facts->entryCount),
            @"totalBytes": @(facts->totalBytes),
            @"metadataSnapshot": prewarmSnapshotText(facts->snapshot),
            @"ipswSizeValidation": @"skipped",
            @"ipswDigestValidation": @"skipped",
            @"restoreBundlePathKind": @"prewarm-directory" });
}

/// 唯一的目标校验：必须恰好一个条目，且三项全部一致。
static VerifyResult verifyDeviceTable(const struct dev_entry *entries,
                                      size_t count,
                                      const uint8_t *salt,
                                      size_t saltLength,
                                      const char *expectedFingerprint,
                                      uint32_t expectedCPID,
                                      uint32_t expectedBDID,
                                      BOOL matchByIdentity,
                                      size_t *matchedIndex) {
    if (count == 0) { return VerifyNoDevices; }
    if (matchByIdentity) {
        NSUInteger matches = 0;
        size_t chosen = 0;
        for (size_t index = 0; index < count; index++) {
            char actual[65];
            fingerprintFor(entries[index].ecid, salt, saltLength, actual);
            if (strcmp(actual, expectedFingerprint) == 0
                && entries[index].cpid == expectedCPID
                && entries[index].bdid == expectedBDID) {
                matches += 1;
                chosen = index;
            }
        }
        if (matches == 0) { return VerifyFingerprintMismatch; }
        if (matches > 1) { return VerifyDuplicateMatchingTarget; }
        if (matchedIndex) { *matchedIndex = chosen; }
        return VerifyAccepted;
    }
    if (count > 1) { return VerifyMultipleDevices; }
    char actual[65];
    fingerprintFor(entries[0].ecid, salt, saltLength, actual);
    if (strcmp(actual, expectedFingerprint) != 0) { return VerifyFingerprintMismatch; }
    if (entries[0].cpid != expectedCPID) { return VerifyCPIDMismatch; }
    if (entries[0].bdid != expectedBDID) { return VerifyBDIDMismatch; }
    if (matchedIndex) { *matchedIndex = 0; }
    return VerifyAccepted;
}

// MARK: - 参数

static NSData *dataFromHex(NSString *hex) {
    NSMutableData *data = [NSMutableData data];
    for (NSUInteger index = 0; index + 1 < hex.length; index += 2) {
        NSString *pair = [hex substringWithRange:NSMakeRange(index, 2)];
        unsigned int value = 0;
        if (![[NSScanner scannerWithString:pair] scanHexInt:&value]) { return nil; }
        uint8_t byte = (uint8_t)value;
        [data appendBytes:&byte length:1];
    }
    return data;
}

static BOOL parseUInt32(NSString *text, uint32_t *out) {
    if (text.length == 0) { return NO; }
    NSString *trimmed = [text hasPrefix:@"0x"] || [text hasPrefix:@"0X"]
        ? [text substringFromIndex:2] : text;
    unsigned long long value = 0;
    NSScanner *scanner = [NSScanner scannerWithString:trimmed];
    if (![scanner scanHexLongLong:&value] || !scanner.isAtEnd) { return NO; }
    *out = (uint32_t)value;
    return YES;
}

/// ECID 既接受数字，也接受十六进制字符串（不含任何日志输出）。
static uint64_t ecidValue(id raw) {
    if (!raw) { return 0; }
    if ([raw isKindOfClass:[NSNumber class]]) { return [raw unsignedLongLongValue]; }
    if ([raw isKindOfClass:[NSString class]]) {
        NSString *text = [raw hasPrefix:@"0x"] || [raw hasPrefix:@"0X"]
            ? [raw substringFromIndex:2] : raw;
        unsigned long long value = 0;
        NSScanner *scanner = [NSScanner scannerWithString:text];
        if ([scanner scanHexLongLong:&value] && scanner.isAtEnd) { return (uint64_t)value; }
    }
    return 0;
}

static NSString *valueFor(NSArray<NSString *> *args, NSString *flag) {
    NSUInteger index = [args indexOfObject:flag];
    if (index == NSNotFound || index + 1 >= args.count) { return nil; }
    return args[index + 1];
}

// MARK: - 运行期状态

typedef struct {
    void *device;      // 通过校验的设备对象（CFRetain 后长期持有）
    BOOL terminal;
    int terminalKind;  // 1=Successful, 2=Failed
    int duplicateTerminals;
    int callbackCount;
    char lastStatus[64];
    char lastOperation[64];
    int lastLogType;
} RunState;

static RunState gRun;
static FILE *gLogDataFile = NULL;

static void copyCString(char *destination, size_t size, NSString *source) {
    if (!size) { return; }
    destination[0] = '\0';
    if (!source) { return; }
    snprintf(destination, size, "%s", source.UTF8String ?: "");
}

/// Read an explicit terminal bit if the framework version provides one.
/// Returns NO when no explicit key exists; the caller then applies the
/// status/operation/payload terminal rule below.
static BOOL explicitTerminalFlag(NSDictionary *event, BOOL *value) {
    if (![event isKindOfClass:[NSDictionary class]]) { return NO; }
    NSArray<NSString *> *keys = @[
        @"terminal", @"Terminal", @"isTerminal", @"IsTerminal",
        @"terminalEvent", @"TerminalEvent", @"restoreComplete",
        @"RestoreComplete", @"restoreEnded", @"RestoreEnded"
    ];
    for (NSString *key in keys) {
        id raw = event[key];
        if ([raw isKindOfClass:[NSNumber class]]) {
            if (value) { *value = [raw boolValue]; }
            return YES;
        }
    }
    return NO;
}

/// Terminal semantics are deliberately stricter than status string equality:
/// a non-terminal `Status=Successful/Failed` must not latch the device result.
/// * explicit terminal bit wins when present;
/// * otherwise only a real terminal-status callback with no sub-operation and
///   no LogData payload is accepted (the observed framework terminal shape).
static BOOL isTerminalRestoreCallback(NSDictionary *event,
                                      NSString *status,
                                      NSString *operation,
                                      size_t bytes) {
    BOOL explicitValue = NO;
    BOOL hasExplicit = explicitTerminalFlag(event, &explicitValue);
    if (!status) { return NO; }
    BOOL statusTerminal =
        [status caseInsensitiveCompare:@"Successful"] == NSOrderedSame
        || [status caseInsensitiveCompare:@"Failed"] == NSOrderedSame;
    if (!statusTerminal) { return NO; }
    if (hasExplicit && !explicitValue) { return NO; }
    if (bytes != 0) { return NO; }
    // Only the proven no-sub-operation + no-LogData shape is terminal.
    // A Status=Successful/Failed carrying an Operation is a sub-operation,
    // not the restore terminal; fail closed.
    return operation.length == 0;
}

static void restoreCallback(void *device, CFDictionaryRef event, void *context) {
    (void)device;
    (void)context;
    if (!event) { return; }
    NSString *status = nil;
    NSString *operation = nil;
    int logType = -1;
    CFStringRef statusRef = (CFStringRef)CFDictionaryGetValue(event, CFSTR("Status"));
    CFStringRef operationRef = (CFStringRef)CFDictionaryGetValue(event, CFSTR("Operation"));
    CFNumberRef logTypeRef = (CFNumberRef)CFDictionaryGetValue(event, CFSTR("LogDataType"));
    CFDataRef logData = (CFDataRef)CFDictionaryGetValue(event, CFSTR("LogData"));
    if (statusRef && CFGetTypeID(statusRef) == CFStringGetTypeID()) {
        status = [NSString stringWithString:(__bridge NSString *)statusRef];
    }
    if (operationRef && CFGetTypeID(operationRef) == CFStringGetTypeID()) {
        operation = [NSString stringWithString:(__bridge NSString *)operationRef];
    }
    if (logTypeRef && CFGetTypeID(logTypeRef) == CFNumberGetTypeID()) {
        CFNumberGetValue(logTypeRef, kCFNumberIntType, &logType);
    }
    size_t bytes = (logData && CFGetTypeID(logData) == CFDataGetTypeID())
        ? (size_t)CFDataGetLength(logData) : 0;

    pthread_mutex_lock(&gStateLock);
    gRun.callbackCount += 1;
    copyCString(gRun.lastStatus, sizeof(gRun.lastStatus), status);
    copyCString(gRun.lastOperation, sizeof(gRun.lastOperation), operation);
    gRun.lastLogType = logType;
    long long callbackIndex = (long long)gRun.callbackCount;
    pthread_mutex_unlock(&gStateLock);

    // LogData 原文只追加到文件，不解码、不进 JSON。
    // B3: 持锁检查"未关闭"再写，主线程关闭时在同一把锁内置标志并置空指针。
    if (bytes > 0) {
        pthread_mutex_lock(&gLogDataLock);
        if (!gCallbacksClosed && gLogDataFile != NULL) {
            fwrite(CFDataGetBytePtr(logData), 1, bytes, gLogDataFile);
            fflush(gLogDataFile);
        }
        pthread_mutex_unlock(&gLogDataLock);
    }

    BOOL terminal = isTerminalRestoreCallback(
        (__bridge NSDictionary *)event, status, operation, bytes);
    emit(@{ @"event": @"callback",
            @"seq": @(callbackIndex),
            @"status": status ?: @"-",
            @"operation": operation ?: @"-",
            @"logType": @(logType),
            @"bytes": @(bytes),
            @"terminal": @(terminal) });

    if (!terminal) { return; }
    pthread_mutex_lock(&gStateLock);
    if (gRun.terminal) {
        // 首个终态锁定；后来的终态只计数并保留为证据，不重复释放、不改写结果。
        gRun.duplicateTerminals += 1;
        pthread_mutex_unlock(&gStateLock);
        emit(@{ @"event": @"terminal_superseded",
                @"seq": @(gRun.callbackCount),
                @"status": status ?: @"-" });
        return;
    }
    gRun.terminal = YES;
    gRun.terminalKind = [status caseInsensitiveCompare:@"Successful"] == NSOrderedSame ? 1 : 2;
    pthread_mutex_unlock(&gStateLock);
    emit(@{ @"event": @"terminal",
            @"seq": @(gRun.callbackCount),
            @"status": status ?: @"-",
            @"terminal": @YES });
}

// MARK: - 框架装载

static BOOL loadFramework(NSString *overridePath) {
    // 显式 --framework-path 表示"只用这一条路径"，用于离线验证失败分支；
    // 未指定时才按系统真实顺序回退。
    NSMutableArray<NSString *> *candidates = [NSMutableArray array];
    if (overridePath.length) {
        [candidates addObject:overridePath];
    } else {
        [candidates addObjectsFromArray:frameworkSearchPaths()];
    }

    NSString *lastError = nil;
    for (NSString *candidate in candidates) {
        g.handle = dlopen(candidate.fileSystemRepresentation, RTLD_NOW);
        if (g.handle) {
            gLoadedFrameworkPath = strdup(candidate.fileSystemRepresentation);
            fprintf(stderr, "framework loaded: %s\n", candidate.UTF8String);
            break;
        }
        lastError = @(dlerror() ?: "unknown");
    }
    if (!g.handle) {
        fprintf(stderr, "dlopen failed on all candidates: %s\n",
                lastError.UTF8String ?: "unknown");
        return NO;
    }
    g.enableFileLogging = (MDEnableFileLogging)dlsym(g.handle, "AMRestoreEnableFileLogging");
    g.setLogLevel = (MDSetLogLevel)dlsym(g.handle, "AMRestoreSetLogLevel");
    g.registerNotifications = (MDRegister)dlsym(g.handle, "AMRestorableDeviceRegisterForNotifications");
    g.unregisterNotifications = (MDUnregister)dlsym(g.handle, "AMRestorableDeviceUnregisterForNotifications");
    g.getState = (MDGetState)dlsym(g.handle, "AMRestorableDeviceGetState");
    g.getECID = (MDGetECID)dlsym(g.handle, "AMRestorableDeviceGetECID");
    g.getChipID = (MDGetChipID)dlsym(g.handle, "AMRestorableDeviceGetChipID");
    g.getBoardID = (MDGetBoardID)dlsym(g.handle, "AMRestorableDeviceGetBoardID");
    g.copyOptions = (MDCopyOptions)dlsym(g.handle, "AMRestorableDeviceCopyDefaultRestoreOptions");
    g.restore = (MDRestore)dlsym(g.handle, "AMRestorableDeviceRestore");
    return g.enableFileLogging && g.setLogLevel && g.registerNotifications
        && g.unregisterNotifications && g.getState && g.getECID && g.getChipID
        && g.getBoardID && g.copyOptions && g.restore;
}

// R11.31.7（A1）：私有框架版本门禁的唯一实现。**必须**从实际 dlopen 成功的
// 路径向上找到首个 `.framework` 目录，再读该 bundle 的 Info.plist；绝不猜测
// 固定系统路径，也绝不在 probe / 覆盖参数里输出任何「版本已验证」标记。
// 这两个函数刻意保持外部可见（非 static），供离线测试 harness 直接链接调用。
NSArray<NSString *> *mraFrameworkAllowlist(void) {
    return @[ @"1860.60.7", @"1860.1.5" ];
}

/// 白名单是**精确相等**，绝不前缀 / 通配符匹配。
BOOL mraFrameworkVersionIsAllowlisted(NSString *version) {
    if (![version isKindOfClass:[NSString class]] || version.length == 0) {
        return NO;
    }
    for (NSString *allowed in mraFrameworkAllowlist()) {
        if ([version isEqualToString:allowed]) { return YES; }
    }
    return NO;
}

/// 从实际 dlopen 成功的加载路径向上回溯，找到首个以 `.framework` 结尾的
/// 目录；两种合法布局都支持：
///   .../MobileDevice.framework/Versions/A/MobileDevice
///   .../MobileDevice.framework/MobileDevice
static NSString *mraFrameworkRootForLoadedPath(NSString *loadedPath) {
    if (![loadedPath isKindOfClass:[NSString class]] || loadedPath.length == 0) {
        return nil;
    }
    NSString *standard = loadedPath.stringByStandardizingPath;
    if (![standard hasPrefix:@"/"] || [standard isEqualToString:@"/"]) {
        return nil;
    }
    NSArray<NSString *> *components = [standard componentsSeparatedByString:@"/"];
    NSInteger frameworkIndex = -1;
    for (NSInteger index = (NSInteger)components.count - 1; index >= 0; index--) {
        if ([components[index] hasSuffix:@".framework"]) {
            frameworkIndex = index;
            break;
        }
    }
    if (frameworkIndex < 0) { return nil; }
    NSArray<NSString *> *rootComponents = [components subarrayWithRange:
        NSMakeRange(0, (NSUInteger)frameworkIndex + 1)];
    NSString *root = [rootComponents componentsJoinedByString:@"/"];
    if (root.length <= 1) { return nil; }
    return root;
}

/// 读取 Info.plist 的 CFBundleVersion。解析失败 / 非字符串 / 空都必须返回 nil。
static NSString *mraVersionFromInfoPlist(NSString *plistPath) {
    if (![plistPath isKindOfClass:[NSString class]] || plistPath.length == 0) {
        return nil;
    }
    NSData *data = [NSData dataWithContentsOfFile:plistPath];
    if (!data) { return nil; }
    id plist = [NSPropertyListSerialization propertyListWithData:data
                                                        options:NSPropertyListImmutable
                                                         format:NULL
                                                          error:NULL];
    if (![plist isKindOfClass:[NSDictionary class]]) { return nil; }
    id value = ((NSDictionary *)plist)[@"CFBundleVersion"];
    if (![value isKindOfClass:[NSString class]]) { return nil; }
    NSString *version = (NSString *)value;
    if (version.length == 0) { return nil; }
    return version;
}

NSString *mraFrameworkVersionForLoadedPath(NSString *loadedPath) {
    NSString *root = mraFrameworkRootForLoadedPath(loadedPath);
    if (!root) { return @"UNKNOWN"; }
    NSString *candidates[2] = {
        [root stringByAppendingPathComponent:@"Resources/Info.plist"],
        [root stringByAppendingPathComponent:@"Versions/A/Resources/Info.plist"],
    };
    for (int index = 0; index < 2; index++) {
        NSString *version = mraVersionFromInfoPlist(candidates[index]);
        if (version) { return version; }
    }
    return @"UNKNOWN";
}

static NSString *frameworkVersion(void) {
    return mraFrameworkVersionForLoadedPath(
        gLoadedFrameworkPath ? @(gLoadedFrameworkPath) : nil);
}

static NSArray<NSString *> *frameworkSearchPaths(void) {
    NSMutableArray<NSString *> *paths = [NSMutableArray array];
    for (size_t index = 0; index < kFrameworkCandidateCount; index++) {
        [paths addObject:@(kFrameworkCandidates[index])];
    }
    return paths;
}

// MARK: - 设备枚举

static void notificationCallback(void *device, uint32_t event, void *context) {
    (void)event;
    NSMutableArray<NSValue *> *devices = (__bridge NSMutableArray<NSValue *> *)context;
    if (device && devices) {
        if (![devices containsObject:[NSValue valueWithPointer:device]]) {
            [devices addObject:[NSValue valueWithPointer:device]];
        }
    }
}

/// 排空 run loop `seconds`，让通知回调把当前设备收集完。
static void drainRunLoop(double seconds) {
    NSDate *deadline = [NSDate dateWithTimeIntervalSinceNow:seconds];
    while ([deadline timeIntervalSinceNow] > 0) {
        @autoreleasepool {
            [[NSRunLoop currentRunLoop] runMode:NSDefaultRunLoopMode
                                     beforeDate:[NSDate dateWithTimeIntervalSinceNow:0.05]];
        }
        if (gStopRequested) { return; }
    }
}

// MARK: - selftest-verification

static int runSelftestVerification(NSArray<NSString *> *args) {
    NSString *devicesPath = valueFor(args, @"--devices");
    NSString *expectedFingerprint = valueFor(args, @"--expected-fingerprint");
    NSString *expectedCPID = valueFor(args, @"--expected-cpid");
    NSString *expectedBDID = valueFor(args, @"--expected-bdid");
    NSString *saltHex = valueFor(args, @"--session-salt");
    if (!devicesPath || !expectedFingerprint || !expectedCPID || !expectedBDID || !saltHex) {
        emitRefused(@"MISSING_ARGUMENT");
        return 2;
    }
    NSData *salt = dataFromHex(saltHex);
    uint32_t cpid = 0, bdid = 0;
    if (salt.length != 16 || !parseUInt32(expectedCPID, &cpid) || !parseUInt32(expectedBDID, &bdid)) {
        emitRefused(@"INVALID_ARGUMENT");
        return 2;
    }
    NSData *raw = [NSData dataWithContentsOfFile:devicesPath];
    if (!raw) {
        emitRefused(@"DEVICE_TABLE_UNREADABLE");
        return 2;
    }
    NSArray *table = [NSJSONSerialization JSONObjectWithData:raw options:0 error:nil];
    if (![table isKindOfClass:[NSArray class]]) {
        emitRefused(@"DEVICE_TABLE_INVALID");
        return 2;
    }
    NSUInteger count = table.count;
    NSMutableData *entries = [NSMutableData dataWithLength:sizeof(struct dev_entry) * MAX(count, (NSUInteger)1)];
    struct dev_entry *buffer = (struct dev_entry *)entries.mutableBytes;
    for (NSUInteger index = 0; index < count; index++) {
        NSDictionary *row = table[index];
        if (![row isKindOfClass:[NSDictionary class]]) {
            emitRefused(@"DEVICE_TABLE_INVALID");
            return 2;
        }
        buffer[index].ecid = ecidValue(row[@"ecid"]);
        buffer[index].cpid = [row[@"cpid"] unsignedIntValue];
        buffer[index].bdid = [row[@"bdid"] unsignedIntValue];
        buffer[index].state = [row[@"state"] unsignedIntValue];
    }
    size_t matched = 0;
    BOOL matchByIdentity = [args containsObject:@"--match-by-identity"];
    VerifyResult result = verifyDeviceTable(buffer, count, salt.bytes, salt.length,
                                            expectedFingerprint.UTF8String, cpid, bdid,
                                            matchByIdentity, &matched);
    char actual[65];
    if (count == 1) {
        fingerprintFor(buffer[0].ecid, salt.bytes, salt.length, actual);
    } else {
        actual[0] = '\0';
    }
    emit(@{ @"event": @"verification",
            @"accepted": (result == VerifyAccepted) ? @YES : @NO,
            @"reason": verifyReason(result),
            @"deviceCount": @(count),
            @"fingerprintMatched": (count == 1 && strcmp(actual, expectedFingerprint.UTF8String) == 0) ? @YES : @NO,
            @"cpidMatched": (count == 1 && buffer[0].cpid == cpid) ? @YES : @NO,
            @"bdidMatched": (count == 1 && buffer[0].bdid == bdid) ? @YES : @NO });
    return result == VerifyAccepted ? 0 : 2;
}

// MARK: - probe

static int runProbe(NSArray<NSString *> *args) {
    double timeout = 2.0;
    NSString *timeoutText = valueFor(args, @"--timeout");
    if (timeoutText) { timeout = MAX(0.1, timeoutText.doubleValue); }
    if (!loadFramework(valueFor(args, @"--framework-path"))) {
        emit(@{ @"event": @"hello",
                @"frameworkVersion": frameworkVersion(),
                @"symbolsResolved": @(0),
                @"symbolsMissing": @(10),
                @"probeOnly": @YES });
        return 5;
    }
    int missing = 0;
    if (!g.enableFileLogging) { missing++; }
    if (!g.setLogLevel) { missing++; }
    if (!g.registerNotifications) { missing++; }
    if (!g.getECID) { missing++; }
    if (!g.restore) { missing++; }
    // 只报告本工具实际使用的符号子集；它不是 PoC 的 12 符号清单，避免夸大。
    emit(@{ @"event": @"hello",
            @"frameworkVersion": frameworkVersion(),
            @"symbolTable": @"erase-restore-subset",
            @"symbolsChecked": @(10),
            @"symbolsResolved": @(10 - missing),
            @"symbolsMissing": @(missing),
            @"probeOnly": @YES });
    (void)timeout;
    return 0;
}

// MARK: - run


// MARK: - R11.16 local prewarm Revive guards

static NSString *bundlePathWithTrailingSlash(NSString *path) {
    NSString *standard = path.stringByStandardizingPath;
    while (standard.length > 1 && [standard hasSuffix:@"/"]) {
        standard = [standard substringToIndex:standard.length - 1];
    }
    if (standard.length > 1 && ![standard hasSuffix:@"/"]) {
        standard = [standard stringByAppendingString:@"/"];
    }
    return standard;
}

static NSString *reviveBootArgs(void) {
    return @"rd=md0 nand-enable-reformat=1 -progress -restore";
}

static NSDictionary *mdkDefaultRestoreOptions(void) {
    return @{
        @"AllowUntetheredRestore": @NO,
        @"AutoBootDelay": @0,
        @"DisableUserAuthentication": @YES,
        @"FlashNOR": @YES,
        @"InstallDiags": @YES,
        @"MinimumBatteryVoltage": @0,
        @"RestoreBootArgs": reviveBootArgs(),
        @"ShouldRestoreSystemImage": @YES,
        @"SystemPartitionSize": @0,
        @"UpdateBaseband": @YES,
    };
}

static void mergeMissingMDKDefaults(NSMutableDictionary *options) {
    NSDictionary *defaults = mdkDefaultRestoreOptions();
    NSMutableArray *added = [NSMutableArray array];
    for (NSString *key in defaults) {
        if (options[key] == nil) {
            options[key] = defaults[key];
            [added addObject:key];
        }
    }
    emit(@{ @"event": @"revive_mdk_defaults_merged",
            @"addedKeys": [added sortedArrayUsingSelector:@selector(compare:)] });
}

static BOOL cfBooleanIsFalse(CFTypeRef value) {
    if (!value || CFGetTypeID(value) != CFBooleanGetTypeID()) { return NO; }
    return CFBooleanGetValue((CFBooleanRef)value) ? NO : YES;
}

// MARK: - R11.31.7（A1）默认选项类型门禁
//
// 与版本门禁一样，这里也是 run 与 selftest-framework-gate 共用的唯一实现：
//   * 默认选项必须是 CFDictionary；
//   * 关键默认键若存在，CF 类型必须与契约一致（布尔/数字/字符串）；
//   * 最终生效选项必须包含绝对 RestoreBundlePath 与合法的行为字符串。
// 任何失败都 fail-closed（DEFAULT_OPTIONS_UNAVAILABLE），绝不带病 Restore。

/// 已知键的期望 CF 类型。未列出的键不检查（保留框架未来扩展空间）。
static NSDictionary<NSString *, NSNumber *> *mraOptionTypeRules(void) {
    CFTypeID boolean = CFBooleanGetTypeID();
    CFTypeID number = CFNumberGetTypeID();
    CFTypeID string = CFStringGetTypeID();
    return @{
        @"AutoBootDelay": @(number),
        @"AllowUntetheredRestore": @(boolean),
        @"BootImageType": @(string),
        @"CreateFilesystemPartitions": @(boolean),
        @"DFUFileType": @(string),
        @"DisableUserAuthentication": @(boolean),
        @"FlashNOR": @(boolean),
        @"InstallDiags": @(boolean),
        @"KernelCacheType": @(string),
        @"MinimumBatteryVoltage": @(number),
        @"NORImageType": @(string),
        @"RestoreBootArgs": @(string),
        @"ShouldRestoreSystemImage": @(boolean),
        @"SystemImageType": @(string),
        @"SystemPartitionSize": @(number),
        @"UpdateBaseband": @(boolean),
    };
}

static BOOL mraValidateOptionTypes(NSDictionary *options, NSString **reason) {
    NSDictionary<NSString *, NSNumber *> *rules = mraOptionTypeRules();
    for (NSString *key in rules) {
        id value = options[key];
        if (value == nil) { continue; }
        CFTypeID expected = (CFTypeID)rules[key].unsignedLongValue;
        CFTypeRef raw = (__bridge CFTypeRef)value;
        if (!raw || CFGetTypeID(raw) != expected) {
            if (reason) {
                *reason = [NSString stringWithFormat:
                    @"选项 %@ 的类型不符合契约", key];
            }
            return NO;
        }
    }
    return YES;
}

/// 默认选项门禁：非空字典 + 关键键类型 + 可用的 RestoreBootArgs。
BOOL mraDefaultRestoreOptionsAreValid(
    NSDictionary *defaults, NSString **reason
) {
    if (![defaults isKindOfClass:[NSDictionary class]] || defaults.count == 0) {
        if (reason) { *reason = @"默认选项缺失或为空"; }
        return NO;
    }
    if (!mraValidateOptionTypes(defaults, reason)) { return NO; }
    id bootArgs = defaults[@"RestoreBootArgs"];
    if (![bootArgs isKindOfClass:[NSString class]]
        || ((NSString *)bootArgs).length == 0) {
        if (reason) { *reason = @"默认 RestoreBootArgs 缺失或为空"; }
        return NO;
    }
    id createPartitions = defaults[@"CreateFilesystemPartitions"];
    if (createPartitions == nil) {
        if (reason) { *reason = @"默认 CreateFilesystemPartitions 缺失"; }
        return NO;
    }
    return YES;
}

/// 最终生效选项门禁：绝对 RestoreBundlePath、行为字符串、已知键类型。
/// reviveMode 时额外要求与 Revive 防误擦契约一致（保留既有含义）。
BOOL mraEffectiveRestoreOptionsAreValid(
    NSDictionary *options, BOOL reviveMode, NSString **reason
) {
    if (![options isKindOfClass:[NSDictionary class]] || options.count == 0) {
        if (reason) { *reason = @"最终生效选项为空"; }
        return NO;
    }
    id bundle = options[@"RestoreBundlePath"];
    if (![bundle isKindOfClass:[NSString class]]
        || ((NSString *)bundle).length <= 1
        || ![((NSString *)bundle) hasPrefix:@"/"]
        || [((NSString *)bundle) isEqualToString:@"/"]) {
        if (reason) { *reason = @"RestoreBundlePath 不是绝对路径"; }
        return NO;
    }
    NSArray<NSString *> *behaviorKeys = @[
        @"AuthInstallRestoreBehavior", @"RestoreBehavior",
    ];
    for (NSString *key in behaviorKeys) {
        id value = options[key];
        if (![value isKindOfClass:[NSString class]]
            || ((NSString *)value).length == 0) {
            if (reason) {
                *reason = [NSString stringWithFormat:@"%@ 缺失或非字符串", key];
            }
            return NO;
        }
    }
    if (!mraValidateOptionTypes(options, reason)) { return NO; }
    NSString *auth = options[@"AuthInstallRestoreBehavior"];
    NSString *behavior = options[@"RestoreBehavior"];
    if (reviveMode) {
        if ([auth caseInsensitiveCompare:@"Update"] != NSOrderedSame
            || [behavior caseInsensitiveCompare:@"Update"] != NSOrderedSame) {
            if (reason) { *reason = @"Revive 生效选项行为不是 Update"; }
            return NO;
        }
        if (!cfBooleanIsFalse((__bridge CFTypeRef)options[@"CreateFilesystemPartitions"])) {
            if (reason) { *reason = @"Revive 生效选项 CreateFilesystemPartitions 非 false"; }
            return NO;
        }
        CFTypeRef systemSize = (__bridge CFTypeRef)options[@"SystemPartitionSize"];
        if (!systemSize || CFGetTypeID(systemSize) != CFNumberGetTypeID()) {
            if (reason) { *reason = @"Revive 生效选项 SystemPartitionSize 缺失"; }
            return NO;
        }
        long long sizeValue = -1;
        CFNumberGetValue((CFNumberRef)systemSize, kCFNumberLongLongType, &sizeValue);
        if (sizeValue != 0) {
            if (reason) { *reason = @"Revive 生效选项 SystemPartitionSize 不为 0"; }
            return NO;
        }
        NSString *bootArgs = options[@"RestoreBootArgs"];
        if (![bootArgs isKindOfClass:[NSString class]]
            || ![bootArgs isEqualToString:reviveBootArgs()]) {
            if (reason) { *reason = @"Revive 生效选项 RestoreBootArgs 非 Apple 默认"; }
            return NO;
        }
    } else {
        if ([auth caseInsensitiveCompare:@"Erase"] != NSOrderedSame
            || [behavior caseInsensitiveCompare:@"Erase"] != NSOrderedSame) {
            if (reason) { *reason = @"抹盘生效选项行为不是 Erase"; }
            return NO;
        }
    }
    return YES;
}

static void guardFail(NSMutableArray<NSString *> *failed, NSString *name) {
    [failed addObject:name];
    emit(@{ @"event": @"revive_guard_check", @"name": name, @"ok": @NO });
}

static void guardPass(NSString *name) {
    emit(@{ @"event": @"revive_guard_check", @"name": name, @"ok": @YES });
}

/// Applies the 23 fail-closed Revive checks. Call twice before restore.
static BOOL validateReviveOptions(NSMutableDictionary *options,
                                  NSString *prewarmInspectionPath,
                                  NSString *originalIPSWPath,
                                  NSString *fullIPSWPath,
                                  NSMutableArray<NSString *> *failed) {
    BOOL prewarmInput = prewarmInspectionPath.length > 0;
    [failed removeAllObjects];
    id auth = options[@"AuthInstallRestoreBehavior"];
    NSString *authText = [auth isKindOfClass:[NSString class]] ? auth : nil;
    if (authText && [authText caseInsensitiveCompare:@"Update"] == NSOrderedSame) {
        guardPass(@"AuthInstallRestoreBehavior=Update");
    } else { guardFail(failed, @"AuthInstallRestoreBehavior=Update"); }
    if (authText && [authText rangeOfString:@"erase" options:NSCaseInsensitiveSearch].location == NSNotFound) {
        guardPass(@"AuthInstallRestoreBehavior.notErase");
    } else { guardFail(failed, @"AuthInstallRestoreBehavior.notErase"); }
    if (authText && [authText caseInsensitiveCompare:@"Revive"] != NSOrderedSame) {
        guardPass(@"AuthInstallRestoreBehavior.notReviveAlias");
    } else { guardFail(failed, @"AuthInstallRestoreBehavior.notReviveAlias"); }
    id behavior = options[@"RestoreBehavior"];
    NSString *behaviorText = [behavior isKindOfClass:[NSString class]] ? behavior : nil;
    if (behaviorText && [behaviorText caseInsensitiveCompare:@"Update"] == NSOrderedSame) {
        guardPass(@"RestoreBehavior=Update");
    } else { guardFail(failed, @"RestoreBehavior=Update"); }
    if (behaviorText && [behaviorText rangeOfString:@"erase" options:NSCaseInsensitiveSearch].location == NSNotFound) {
        guardPass(@"RestoreBehavior.notErase");
    } else { guardFail(failed, @"RestoreBehavior.notErase"); }
    if (cfBooleanIsFalse((__bridge CFTypeRef)options[@"CreateFilesystemPartitions"])) {
        guardPass(@"CreateFilesystemPartitions=false");
    } else { guardFail(failed, @"CreateFilesystemPartitions=false"); }
    CFTypeRef systemSize = (__bridge CFTypeRef)options[@"SystemPartitionSize"];
    BOOL number = systemSize && CFGetTypeID(systemSize) == CFNumberGetTypeID();
    long long sizeValue = -1;
    if (number) { CFNumberGetValue((CFNumberRef)systemSize, kCFNumberLongLongType, &sizeValue); }
    if (number && sizeValue == 0) { guardPass(@"SystemPartitionSize=0"); }
    else { guardFail(failed, @"SystemPartitionSize=0"); }
    id bootArgs = options[@"RestoreBootArgs"];
    NSString *bootText = [bootArgs isKindOfClass:[NSString class]] ? bootArgs : nil;
    if (bootText.length > 0) { guardPass(@"RestoreBootArgs.present"); }
    else { guardFail(failed, @"RestoreBootArgs.present"); }
    if ([bootText isEqualToString:reviveBootArgs()]) { guardPass(@"RestoreBootArgs.appleDefault"); }
    else { guardFail(failed, @"RestoreBootArgs.appleDefault"); }
    BOOL noEraseCombo = cfBooleanIsFalse((__bridge CFTypeRef)options[@"CreateFilesystemPartitions"])
        && authText && [authText caseInsensitiveCompare:@"Update"] == NSOrderedSame;
    if (![bootText.lowercaseString containsString:@"nand-enable-reformat"] || noEraseCombo) {
        guardPass(@"RestoreBootArgs.nandOnlyWithNoErase");
    } else { guardFail(failed, @"RestoreBootArgs.nandOnlyWithNoErase"); }
    if (options[@"AuthInstallVariant"] == nil) { guardPass(@"AuthInstallVariant.absent"); }
    else { guardFail(failed, @"AuthInstallVariant.absent"); }
    id bundle = options[@"RestoreBundlePath"];
    NSString *bundleText = [bundle isKindOfClass:[NSString class]] ? bundle : nil;
    if (prewarmInput) {
        BOOL pathMatches = [bundleText isEqualToString:bundlePathWithTrailingSlash(prewarmInspectionPath)];
        if (!pathMatches) {
            char resolvedBundle[PATH_MAX] = {0};
            char resolvedPrewarm[PATH_MAX] = {0};
            if (realpath(bundleText.fileSystemRepresentation, resolvedBundle)
                && realpath(prewarmInspectionPath.fileSystemRepresentation, resolvedPrewarm)
                && strcmp(resolvedBundle, resolvedPrewarm) == 0) {
                pathMatches = YES;
            }
        }
        if (pathMatches) {
            guardPass(@"RestoreBundlePath.trailingSlash");
        } else { guardFail(failed, @"RestoreBundlePath.trailingSlash"); }
    } else {
        guardPass(@"RestoreBundlePath.ipswFileMode");
    }
    if (bundleText.length > 1 && [bundleText hasPrefix:@"/"] && ![bundleText isEqualToString:@"/"]) {
        guardPass(@"RestoreBundlePath.absolute");
    } else { guardFail(failed, @"RestoreBundlePath.absolute"); }
    id original = options[@"RestoreBundleOriginalPathOverride"];
    NSString *originalText = [original isKindOfClass:[NSString class]] ? original : nil;
    if (prewarmInput) {
        if (originalText && [originalText isEqualToString:originalIPSWPath]) {
            guardPass(@"RestoreBundleOriginalPathOverride.matches");
        } else { guardFail(failed, @"RestoreBundleOriginalPathOverride.matches"); }
    } else {
        guardPass(@"RestoreBundleOriginalPathOverride.absentForIPSW");
    }
    struct stat originalStat;
    NSString *regularCandidate = prewarmInput ? originalText : fullIPSWPath;
    if (regularCandidate && [regularCandidate hasPrefix:@"/"]
        && stat(regularCandidate.fileSystemRepresentation, &originalStat) == 0
        && S_ISREG(originalStat.st_mode)) {
        guardPass(prewarmInput
            ? @"RestoreBundleOriginalPathOverride.regularFile"
            : @"FullIPSW.regularFile");
    } else {
        guardFail(failed, prewarmInput
            ? @"RestoreBundleOriginalPathOverride.regularFile"
            : @"FullIPSW.regularFile");
    }
    struct prewarm_bundle_facts facts;
    memset(&facts, 0, sizeof(facts));
    if (prewarmInput) {
        if (inspectPrewarmBundle(prewarmInspectionPath, &facts)
            && facts.exists && facts.isDirectory && !facts.isSymlink && facts.readable) {
            guardPass(@"PrewarmBundle.directoryReadable");
        } else { guardFail(failed, @"PrewarmBundle.directoryReadable"); }
        if (facts.buildManifestPresent && facts.buildManifestReadable) {
            guardPass(@"PrewarmBundle.buildManifestReadable");
        } else { guardFail(failed, @"PrewarmBundle.buildManifestReadable"); }
    } else {
        guardPass(@"PrewarmBundle.notRequiredForFullIPSW");
        guardPass(@"PrewarmBundle.buildManifestNotRequiredForFullIPSW");
    }
    if (options[@"FlashNOR"] != nil) { guardPass(@"FlashNOR.present"); }
    else { guardFail(failed, @"FlashNOR.present"); }
    if (options[@"ShouldRestoreSystemImage"] != nil) {
        guardPass(@"ShouldRestoreSystemImage.present");
    } else { guardFail(failed, @"ShouldRestoreSystemImage.present"); }
    if (options[@"AllowUntetheredRestore"] != nil) {
        guardPass(@"AllowUntetheredRestore.present");
    } else { guardFail(failed, @"AllowUntetheredRestore.present"); }
    if (options[@"DisableUserAuthentication"] != nil) {
        guardPass(@"DisableUserAuthentication.present");
    } else { guardFail(failed, @"DisableUserAuthentication.present"); }
    if (options[@"InstallDiags"] != nil) { guardPass(@"InstallDiags.present"); }
    else { guardFail(failed, @"InstallDiags.present"); }
    if (options[@"MinimumBatteryVoltage"] != nil) {
        guardPass(@"MinimumBatteryVoltage.present");
    } else { guardFail(failed, @"MinimumBatteryVoltage.present"); }
    emit(@{ @"event": @"revive_guard",
            @"ok": failed.count == 0 ? @YES : @NO,
            @"failed": failed });
    return failed.count == 0;
}

static int runEraseRestore(NSArray<NSString *> *args) {
    // 1) 参数与确认（在接触框架之前）。Revive / erase-restore 严格互斥。
    NSUInteger modeCount = [[args filteredArrayUsingPredicate:
        [NSPredicate predicateWithFormat:@"self == %@", @"--mode"]] count];
    if (modeCount != 1
        || [args filteredArrayUsingPredicate:
            [NSPredicate predicateWithFormat:@"self == %@", @"--confirm-erase-restore"]].count > 1
        || [args filteredArrayUsingPredicate:
            [NSPredicate predicateWithFormat:@"self == %@", @"--confirm-revive"]].count > 1) {
        emitRefused(@"AMBIGUOUS_MODE_ARGUMENT");
        return 2;
    }
    NSString *mode = valueFor(args, @"--mode");
    BOOL eraseMode = [mode isEqualToString:@"erase-restore"];
    BOOL reviveMode = [mode isEqualToString:@"revive"];
    if (!eraseMode && !reviveMode) {
        emitRefused(@"MODE_NOT_ALLOWED");
        return 2;
    }
    BOOL eraseConfirm = [args containsObject:@"--confirm-erase-restore"];
    BOOL reviveConfirm = [args containsObject:@"--confirm-revive"];
    if (eraseMode && !eraseConfirm) {
        emitRefused(@"MISSING_ERASE_CONFIRMATION");
        return 2;
    }
    if (eraseMode && reviveConfirm) {
        emitRefused(@"ERASE_CONFIRMATION_INVALID");
        return 2;
    }
    if (reviveMode && !reviveConfirm) {
        emitRefused(@"MISSING_REVIVE_CONFIRMATION");
        return 2;
    }
    if (reviveMode && eraseConfirm) {
        emitRefused(@"REVIVE_CONFIRMATION_INVALID");
        return 2;
    }
    // R10：预解压目录标记。只有显式传入 --prewarm-bundle 才改变
    // RestoreBundlePath 来源与 IPSW 校验；缺省时下面的旧 IPSW 路径保持原行为。
    BOOL prewarmMode = [args containsObject:@"--prewarm-bundle"];
    NSString *prewarmPath = valueFor(args, @"--prewarm-bundle");
    BOOL originalIPSWArgumentPresent = [args containsObject:@"--original-ipsw-path"];
    NSString *originalIPSWPath = nil;
    if (originalIPSWArgumentPresent) {
        NSUInteger originalIndex = [args indexOfObject:@"--original-ipsw-path"];
        if (originalIndex == NSNotFound || originalIndex + 1 >= args.count
            || ((NSString *)args[originalIndex + 1]).length == 0
            || [((NSString *)args[originalIndex + 1]) hasPrefix:@"--"]) {
            emitRefused(@"INVALID_ORIGINAL_IPSW");
            return 2;
        }
        originalIPSWPath = args[originalIndex + 1];
    }
    if (prewarmMode && prewarmPath.length == 0) {
        emitRefused(@"PREWARM_BUNDLE_MISSING_ARGUMENT");
        return 2;
    }
    NSString *ipswPath = valueFor(args, @"--ipsw");
    NSString *expectedBuildManifest = valueFor(
        args, @"--expected-prewarm-build-manifest-sha256");
    // Identity checks must use the raw directory path without a trailing slash;
    // the trailing slash is added only to the MobileDevice option below.
    NSString *prewarmInspectionPath = prewarmPath;
    while (prewarmInspectionPath.length > 1
           && [prewarmInspectionPath hasSuffix:@"/"]) {
        prewarmInspectionPath = [prewarmInspectionPath substringToIndex:
            prewarmInspectionPath.length - 1];
    }
    if (prewarmMode) {
        if (ipswPath.length
            && ![resolveComparablePath(ipswPath) isEqualToString:resolveComparablePath(prewarmPath)]) {
            // 与旧请求构造器兼容：App 可能仍带着原 IPSW 路径。预解压标记
            // 明确优先，绝不校验或使用该文件；只记录一次忽略事实。
            emit(@{ @"event": @"prewarm_ipsw_argument_ignored",
                    @"reason": @"PREWARM_BUNDLE_TAKES_PRECEDENCE" });
        }
        // 预解压目录直接作为 RestoreBundlePath。
        ipswPath = prewarmPath;
    }
    NSString *logPath = valueFor(args, @"--log-path");
    NSString *outputDirectory = valueFor(args, @"--output-dir");
    NSString *saltHex = valueFor(args, @"--session-salt");
    NSString *expectedFingerprint = valueFor(args, @"--expected-fingerprint");
    NSString *expectedCPIDText = valueFor(args, @"--expected-cpid");
    NSString *expectedBDIDText = valueFor(args, @"--expected-bdid");
    // 租约路径提前解析：预解压模式必须确认它不在 bundle 目录内。
    NSString *leasePath = valueFor(args, @"--lease-path");
    // 两个等待必须分开（真机 R3 根因）：
    //   terminalTimeout = 等设备终态的总预算（真机解包 19.8 GB IPSW 就要几十秒到数分钟，
    //                     与 PoC 的 --timeout 默认 900 s 对齐）；
    //   drainTimeout    = 收到终态后的刷盘窗口（短）。
    // 早期实现把两者合成一个 15 s，导致「正在解包 IPSW」时就被判为中断。
    NSString *terminalText = valueFor(args, @"--terminal-timeout");
    double terminalTimeout = terminalText ? MAX(30.0, terminalText.doubleValue) : 900.0;
    NSString *drainText = valueFor(args, @"--drain-timeout");
    double drainTimeout = drainText ? MAX(2.0, drainText.doubleValue) : 15.0;
    if (prewarmMode) {
        // 预热模式终态后只保留短有界刷盘窗口：绝不等待 terminalTimeout 的剩余预算。
        if (drainText) {
            drainTimeout = MIN(MAX(1.0, drainTimeout), 5.0);
        } else {
            drainTimeout = 2.0;
        }
    }
    if (!ipswPath || !logPath || !outputDirectory || !saltHex
        || !expectedFingerprint || !expectedCPIDText || !expectedBDIDText) {
        emitRefused(@"MISSING_ARGUMENT");
        return 2;
    }
    NSData *salt = dataFromHex(saltHex);
    uint32_t expectedCPID = 0, expectedBDID = 0;
    if (salt.length != 16 || !parseUInt32(expectedCPIDText, &expectedCPID)
        || !parseUInt32(expectedBDIDText, &expectedBDID)) {
        emitRefused(@"INVALID_ARGUMENT");
        return 2;
    }
    if (expectedFingerprint.length != 64) {
        emitRefused(@"INVALID_FINGERPRINT");
        return 2;
    }
    if (originalIPSWArgumentPresent) {
        struct stat originalStat;
        BOOL regularFile = stat(originalIPSWPath.fileSystemRepresentation,
                                &originalStat) == 0
            && S_ISREG(originalStat.st_mode);
        if (![originalIPSWPath hasPrefix:@"/"] || !regularFile) {
            emitRefused(@"INVALID_ORIGINAL_IPSW");
            return 2;
        }
    }
    // 预解压引擎只服务 Apple Silicon（M 系列）抹盘 Restore；T2 必须拒绝，
    // 不存在 Revive/T2 的预热语义。
    if (reviveMode && prewarmMode && originalIPSWPath.length == 0) {
        emitRefused(@"REVIVE_REQUIRES_ORIGINAL_IPSW");
        return 2;
    }
    if (reviveMode && !prewarmMode && ipswPath.length == 0) {
        emitRefused(@"REVIVE_REQUIRES_IPSW");
        return 2;
    }
    if (reviveMode && expectedCPID == 0x8012) {
        emitRefused(@"REVIVE_T2_NOT_ALLOWED");
        return 2;
    }
    if (prewarmMode && expectedCPID == 0x8012) {
        emit(@{ @"event": @"prewarm_ineligible",
                @"reason": @"T2_CPID",
                @"requiredOperation": @"erase-restore" });
        emitRefused(@"PREWARM_T2_NOT_SUPPORTED");
        return 2;
    }
    struct prewarm_bundle_facts prewarmFacts;
    memset(&prewarmFacts, 0, sizeof(prewarmFacts));
    if (prewarmMode) {
        // 预解压目录：没有 IPSW 文件大小/整包 sha/采样校验；改为目录真实性、
        // 非符号链接、可读与只读消费（日志/输出/租约不得位于目录内）校验。
        if (!prewarmPath.isAbsolutePath) {
            emitRefused(@"PREWARM_BUNDLE_NOT_ABSOLUTE");
            return 2;
        }
        BOOL inspected = inspectPrewarmBundle(prewarmInspectionPath, &prewarmFacts);
        if (!prewarmFacts.exists) {
            emitRefused(@"PREWARM_BUNDLE_NOT_FOUND");
            return 2;
        }
        if (prewarmFacts.isSymlink) {
            emitRefused(@"PREWARM_BUNDLE_SYMLINK");
            return 2;
        }
        if (!prewarmFacts.isDirectory) {
            emitRefused(@"PREWARM_BUNDLE_NOT_DIRECTORY");
            return 2;
        }
        if (!prewarmFacts.readable || !inspected) {
            emitRefused(@"PREWARM_BUNDLE_UNREADABLE");
            return 2;
        }
        if (expectedBuildManifest.length) {
            if (expectedBuildManifest.length != 64
                || !prewarmFacts.buildManifestReadable
                || strcmp(prewarmFacts.buildManifestSHA256,
                          expectedBuildManifest.UTF8String) != 0) {
                emit(@{ @"event": @"prewarm_build_manifest_mismatch",
                        @"expected": expectedBuildManifest,
                        @"actual": prewarmFacts.buildManifestSHA256[0]
                            ? @(prewarmFacts.buildManifestSHA256) : @"UNKNOWN" });
                emitRefused(@"PREWARM_BUILD_MANIFEST_MISMATCH");
                return 2;
            }
        }
        if (pathIsInside(logPath, prewarmPath)
            || pathIsInside(outputDirectory, prewarmPath)
            || (leasePath.length && pathIsInside(leasePath, prewarmPath))) {
            emitRefused(@"PREWARM_BUNDLE_NOT_READ_ONLY");
            return 2;
        }
        // 预解压模式显式忽略 IPSW 文件身份参数（而不是误报校验失败）。
        if (valueFor(args, @"--expected-ipsw-size").length
            || valueFor(args, @"--expected-ipsw-sha256").length
            || valueFor(args, @"--expected-ipsw-sample-sha256").length) {
            emit(@{ @"event": @"prewarm_ipsw_identity_ignored",
                    @"reason": @"PREWARM_BUNDLE_IS_DIRECTORY" });
        }
        emit(@{ @"event": @"prewarm_mode",
                @"mode": reviveMode ? @"revive" : @"erase-restore",
                @"bundlePath": @"<session>",
                @"ipswSizeValidation": @"skipped",
                @"ipswDigestValidation": @"skipped",
                @"restoreStartedIsNotSuccess": @YES,
                @"successRequiresTerminal": @YES });
        emitPrewarmBundle(&prewarmFacts);
    } else {
        // ===== 旧 IPSW 文件路径：与 R9 完全一致，不做任何语义改动 =====
        if (![[NSFileManager defaultManager] fileExistsAtPath:ipswPath]) {
            emitRefused(@"IPSW_MISSING");
            return 2;
        }
        // 触碰设备前重新复核 IPSW 内容身份（P0-4）：大小必须一致；
        // 若 App 提供整文件摘要则流式校验，不一致立即拒绝。
        NSString *expectedSizeText = valueFor(args, @"--expected-ipsw-size");
        NSString *expectedDigest = valueFor(args, @"--expected-ipsw-sha256");
        struct stat ipswStat;
        if (stat(ipswPath.fileSystemRepresentation, &ipswStat) != 0) {
            emitRefused(@"IPSW_UNREADABLE");
            return 2;
        }
        if (expectedSizeText.length) {
            unsigned long long expected = strtoull(expectedSizeText.UTF8String, NULL, 10);
            if (expected != 0 && (unsigned long long)ipswStat.st_size != expected) {
                emit(@{ @"event": @"ipsw_identity_mismatch",
                        @"reason": @"SIZE_CHANGED",
                        @"expectedSize": @(expected),
                        @"actualSize": @((unsigned long long)ipswStat.st_size) });
                emitRefused(@"IPSW_SIZE_CHANGED");
                return 2;
            }
        }
        if (expectedDigest.length == 64) {
            char actualDigest[65] = {0};
            if (!sha256OfFile(ipswPath, actualDigest)) {
                emitRefused(@"IPSW_DIGEST_UNREADABLE");
                return 2;
            }
            if (strcasecmp(actualDigest, expectedDigest.UTF8String) != 0) {
                emit(@{ @"event": @"ipsw_identity_mismatch",
                        @"reason": @"DIGEST_CHANGED" });
                emitRefused(@"IPSW_DIGEST_CHANGED");
                return 2;
            }
        }
        NSString *expectedSample = valueFor(args, @"--expected-ipsw-sample-sha256");
        if (expectedSample.length == 64) {
            char actualSample[65] = {0};
            if (!sampledDigestOfFile(ipswPath, actualSample)) {
                emitRefused(@"IPSW_SAMPLE_UNREADABLE");
                return 2;
            }
            if (strcasecmp(actualSample, expectedSample.UTF8String) != 0) {
                emit(@{ @"event": @"ipsw_identity_mismatch", @"reason": @"SAMPLE_CHANGED" });
                emitRefused(@"IPSW_SAMPLE_CHANGED");
                return 2;
            }
        }
        emit(@{ @"event": @"ipsw_identity",
                @"path": @"<session>",
                @"sampleChecked": @(expectedSample.length == 64),
                @"size": @((unsigned long long)ipswStat.st_size),
                @"digestChecked": @(expectedDigest.length == 64) });
    }

    // 1b) 全局租约由 helper 自己持有：进程退出由内核自动释放，
    //     因此"App 崩溃但 helper 仍在跑"不再依赖任何标记文件推断（P0-3）。
    int leaseFD = -1;
    if (leasePath.length) {
        leaseFD = open(leasePath.fileSystemRepresentation,
                       O_CREAT | O_RDWR | O_CLOEXEC | O_NOFOLLOW, 0666);
        if (leaseFD < 0) {
            emitRefused(@"LEASE_UNAVAILABLE");
            return 2;
        }
        if (flock(leaseFD, LOCK_EX | LOCK_NB) != 0) {
            close(leaseFD);
            emitRefused(@"LEASE_BUSY");
            return 2;
        }
        emit(@{ @"event": @"lease_acquired", @"path": @"<session>" });
    }

    // 2) 框架。
    if (!loadFramework(valueFor(args, @"--framework-path"))) {
        // 优雅失败：给出搜索路径与原因，进程正常退出，不崩溃。
        emit(@{ @"event": @"framework_unavailable",
                @"reason": @"FRAMEWORK_NOT_LOADABLE",
                @"searchPaths": frameworkSearchPaths() });
        emitRefused(@"FRAMEWORK_NOT_LOADABLE");
        emit(@{ @"event": @"final",
                @"deviceResult": @"unknown",
                @"interrupted": @NO,
                @"logBytes": @(0),
                @"fingerprint": @"UNKNOWN",
                @"duplicateTerminals": @0,
                @"callbackCount": @0 });
        return 5;
    }

    // 管道被 App 关闭时不要被 SIGPIPE 直接杀掉（P0-2）。
    signal(SIGPIPE, SIG_IGN);
    signal(SIGTERM, onSignal);
    signal(SIGINT, onSignal);
    // 崩溃类信号：只记录并立即退出，绝不与"用户停止"混为一谈（P1-3）。
    for (int fatal = 0; fatal < 4; fatal++) {
        int signals[4] = { SIGSEGV, SIGBUS, SIGILL, SIGFPE };
        struct sigaction action;
        memset(&action, 0, sizeof(action));
        action.sa_handler = onFatalSignal;
        sigemptyset(&action.sa_mask);
        sigaction(signals[fatal], &action, NULL);
    }

    // 3) 文件日志：Append + O_NOFOLLOW，不截断既有文件。
    int logFD = open(logPath.fileSystemRepresentation,
                     O_CREAT | O_WRONLY | O_APPEND | O_CLOEXEC | O_NOFOLLOW, 0600);
    if (logFD < 0) {
        emitRefused(@"LOG_FILE_UNAVAILABLE");
        return 2;
    }
    close(logFD);

    // 私有框架版本门禁（P0-6）：只允许实测过的版本发起抹盘 Restore。
    NSString *version = frameworkVersion();
    NSArray<NSString *> *allowlist = mraFrameworkAllowlist();
    BOOL allowUnverified = [args containsObject:@"--allow-unverified-framework"];
    // 白名单是精确相等；绝无前缀/通配符。生产路径绝不自动追加该覆盖参数。
    if (!mraFrameworkVersionIsAllowlisted(version) && !allowUnverified) {
        emit(@{ @"event": @"framework_version_unverified",
                @"frameworkVersion": version,
                @"allowlist": allowlist });
        emitRefused(@"FRAMEWORK_VERSION_UNVERIFIED");
        return 2;
    }

    // 启动前框架校验（P1-4）：默认选项必须真正可用且类型正确 ⇒ 否则立即拒绝。
    if (g.copyOptions == NULL) {
        emitRefused(@"DEFAULT_OPTIONS_UNAVAILABLE");
        return 5;
    }
    CFDictionaryRef defaults = g.copyOptions();
    NSString *defaultsReason = nil;
    if (defaults == NULL
        || CFGetTypeID(defaults) != CFDictionaryGetTypeID()
        || !mraDefaultRestoreOptionsAreValid(
            (__bridge NSDictionary *)defaults, &defaultsReason)) {
        emit(@{ @"event": @"default_options_unavailable",
                @"reason": defaultsReason ?: @"NULL_OR_WRONG_TYPE" });
        if (defaults) { CFRelease(defaults); }
        emitRefused(@"DEFAULT_OPTIONS_UNAVAILABLE");
        return 5;
    }
    int loggingResult = g.enableFileLogging(logPath.fileSystemRepresentation);
    if (loggingResult != 0) {
        emit(@{ @"event": @"framework_probe_failed",
                @"reason": @"ENABLE_FILE_LOGGING_FAILED",
                @"result": @(loggingResult) });
        emitRefused(@"ENABLE_FILE_LOGGING_FAILED");
        return 5;
    }
    int previousMask = g.setLogLevel(7);
    emit(@{ @"event": @"hello",
            @"frameworkVersion": frameworkVersion(),
            @"symbolTable": @"erase-restore-subset",
            @"fileLoggingResult": @(loggingResult),
            @"previousMask": @(previousMask),
            @"logLevel": @(7) });

    NSString *logDataPath = [outputDirectory stringByAppendingPathComponent:@"LogData.bin"];
    int logDataFD = open(logDataPath.fileSystemRepresentation,
                         O_CREAT | O_WRONLY | O_APPEND | O_CLOEXEC | O_NOFOLLOW, 0600);
    if (logDataFD >= 0) { gLogDataFile = fdopen(logDataFD, "ab"); }

    // 4) 默认选项只报告键名，不报告可能含设备信息的取值。
    NSMutableArray *optionKeys = [NSMutableArray array];
    optionKeys = [((__bridge NSDictionary *)defaults).allKeys mutableCopy];
    emit(@{ @"event": @"options", @"keys": optionKeys });

    if (gStopRequested) {
        emitRefused(@"STOPPED_BEFORE_ENUMERATION");
        return 143;
    }

    // 5) 枚举：注册通知 + 排空 run loop。
    NSMutableArray<NSValue *> *devices = [NSMutableArray array];
    NSMutableArray<NSDictionary *> *described = [NSMutableArray array];
    CFTypeRef registrationError = NULL;
    int token = g.registerNotifications(notificationCallback,
                                        (__bridge void *)devices,
                                        &registrationError);
    if (token < 0) {
        emitRefused(@"REGISTRATION_FAILED");
        return 5;
    }
    NSString *enumerateText = valueFor(args, @"--enumerate-timeout");
    drainRunLoop(enumerateText ? MAX(0.2, enumerateText.doubleValue) : 3.0);

    // described 的顺序必须与 devices 一一对应：校验通过后按同一索引取设备对象。
    for (NSValue *value in devices) {
        void *device = value.pointerValue;
        uint64_t ecid = g.getECID ? g.getECID(device) : 0;
        uint32_t cpid = g.getChipID ? g.getChipID(device) : 0;
        uint32_t bdid = g.getBoardID ? g.getBoardID(device) : 0;
        uint32_t state = g.getState ? g.getState(device) : 0;
        char fingerprint[65];
        fingerprintFor(ecid, salt.bytes, salt.length, fingerprint);
        [described addObject:@{ @"ecid": [NSString stringWithFormat:@"%016llx", ecid],
                                @"cpid": @(cpid),
                                @"bdid": @(bdid),
                                @"state": @(state),
                                @"fingerprint": @(fingerprint) }];
    }
    // 停止请求优先于任何"无设备/校验失败"判定：先停就不再继续（A1）。
    if (gStopRequested) {
        emitRefused(@"STOPPED_BEFORE_VERIFICATION");
        g.unregisterNotifications(token);
        return 143;
    }

    for (NSDictionary *row in described) {
        emit(@{ @"event": @"device",
                @"fingerprint": row[@"fingerprint"],
                @"cpid": row[@"cpid"],
                @"bdid": row[@"bdid"],
                @"state": row[@"state"] });
    }

    // 6) 唯一目标校验（与 selftest 共用同一实现）。
    NSUInteger count = described.count;
    NSMutableData *entryData = [NSMutableData dataWithLength:sizeof(struct dev_entry) * MAX(count, (NSUInteger)1)];
    struct dev_entry *entries = (struct dev_entry *)entryData.mutableBytes;
    for (NSUInteger index = 0; index < count; index++) {
        entries[index].ecid = ecidValue(described[index][@"ecid"]);
        entries[index].cpid = [described[index][@"cpid"] unsignedIntValue];
        entries[index].bdid = [described[index][@"bdid"] unsignedIntValue];
        entries[index].state = [described[index][@"state"] unsignedIntValue];
    }
    size_t matchedIndex = 0;
    BOOL matchByIdentity = [args containsObject:@"--match-by-identity"];
    VerifyResult verify = verifyDeviceTable(entries, count, salt.bytes, salt.length,
                                            expectedFingerprint.UTF8String,
                                            expectedCPID, expectedBDID,
                                            matchByIdentity, &matchedIndex);
    char actual[65];
    if (verify == VerifyAccepted && count > 0) {
        fingerprintFor(entries[matchedIndex].ecid, salt.bytes, salt.length, actual);
    } else { actual[0] = '\0'; }
    emit(@{ @"event": @"coverage",
            @"deviceCount": @(count),
            @"fingerprintMatched": (count > 0 && strcmp(actual, expectedFingerprint.UTF8String) == 0) ? @YES : @NO,
            @"cpidMatched": @(count > 0 && entries[matchedIndex].cpid == expectedCPID),
            @"bdidMatched": @(count > 0 && entries[matchedIndex].bdid == expectedBDID),
            @"matchByIdentity": @(matchByIdentity),
            @"matchedIndex": @(count > 0 ? matchedIndex : 0) });
    if (verify != VerifyAccepted) {
        emitRefused(verifyReason(verify));
        g.unregisterNotifications(token);
        return 2;
    }

    if (gStopRequested) {
        emitRefused(@"STOPPED_BEFORE_TARGET_BINDING");
        g.unregisterNotifications(token);
        return 143;
    }

    // 通过校验的**那一个**设备对象：CFRetain 后长期持有；注册保持存活（与 PoC 一致），
    // 因为框架可能只在注册期内持有对象所有权。
    uint32_t boundState = [described[matchedIndex][@"state"] unsignedIntValue];
    if (boundState != 1 && boundState != 2 && boundState != 3) {
        emitRefused(@"TARGET_STATE_NOT_RESTORABLE");
        g.unregisterNotifications(token);
        return 2;
    }
    void *verifiedDevice = devices[matchedIndex].pointerValue;
    gRun.device = verifiedDevice;
    CFRetain((CFTypeRef)verifiedDevice);

    // 7) 选项：RestoreBundlePath 用本地路径 CFString，行为键固定 Erase。
    // R11.10: private MobileDevice path handling can fail on spaces/non-ASCII.
    // Hand it a short zero-space $TMPDIR symlink; identity checks already used
    // the raw path without a trailing slash.
    if (prewarmMode) {
        BOOL needsShortLink = [prewarmInspectionPath containsString:@" "]
            || [prewarmInspectionPath canBeConvertedToEncoding:NSASCIIStringEncoding] == NO;
        if (needsShortLink) {
            NSString *link = [NSTemporaryDirectory()
                stringByAppendingPathComponent:
                    [NSString stringWithFormat:@"mra-pb-%@", [[NSUUID UUID] UUIDString]]];
            [[NSFileManager defaultManager] removeItemAtPath:link error:NULL];
            if ([[NSFileManager defaultManager] createSymbolicLinkAtPath:link
                    withDestinationPath:prewarmInspectionPath error:NULL]) {
                strlcpy(gMraTempBundleLink, link.fileSystemRepresentation,
                        sizeof(gMraTempBundleLink));
                static dispatch_once_t onceToken;
                dispatch_once(&onceToken, ^{ atexit(mraCleanupTempBundleLink); });
                ipswPath = link;
            }
        }
    }
    NSMutableDictionary *options =
        [((__bridge NSDictionary *)defaults) mutableCopy];
    CFRelease(defaults);
    defaults = NULL;
    if (reviveMode) {
        mergeMissingMDKDefaults(options);
    }
    NSString *restoreBundlePath = ipswPath;
    if (prewarmMode && restoreBundlePath.length > 1
        && ![restoreBundlePath hasSuffix:@"/"]) {
        restoreBundlePath = [restoreBundlePath stringByAppendingString:@"/"];
    }
    options[@"RestoreBundlePath"] = restoreBundlePath;
    if (prewarmMode && originalIPSWPath.length) {
        options[@"RestoreBundleOriginalPathOverride"] = originalIPSWPath;
    } else {
        [options removeObjectForKey:@"RestoreBundleOriginalPathOverride"];
    }
    if (reviveMode) {
        options[@"AuthInstallRestoreBehavior"] = @"Update";
        options[@"RestoreBehavior"] = @"Update";
        options[@"CreateFilesystemPartitions"] = @NO;
        options[@"SystemPartitionSize"] = @0;
        options[@"RestoreBootArgs"] = reviveBootArgs();
        [options removeObjectForKey:@"AuthInstallVariant"];
        NSMutableArray *failed = [NSMutableArray array];
        if (!validateReviveOptions(options, prewarmInspectionPath,
                                   originalIPSWPath ?: @"", ipswPath ?: @"", failed)) {
            emitRefused(@"REVIVE_GUARD_FAILED");
            CFRelease((CFTypeRef)verifiedDevice);
            return 2;
        }
    } else {
        options[@"AuthInstallRestoreBehavior"] = @"Erase";
        options[@"RestoreBehavior"] = @"Erase";
    }
    CFDictionaryRef cfOptions = (__bridge_retained CFDictionaryRef)options;
    if (reviveMode) {
        NSMutableArray *failed = [NSMutableArray array];
        if (!validateReviveOptions(options, prewarmInspectionPath,
                                   originalIPSWPath ?: @"", ipswPath ?: @"", failed)) {
            emitRefused(@"REVIVE_GUARD_FAILED_PRECALL");
            CFRelease(cfOptions);
            CFRelease((CFTypeRef)verifiedDevice);
            return 2;
        }
    }

    // R11.31.7（A1-3）：最终生效选项类型门禁（在两次 Revive 防误擦检查之后、
    // 真正调用 Restore 之前）。失败 fail-closed，绝不带病 Restore。
    NSString *effectiveReason = nil;
    if (!mraEffectiveRestoreOptionsAreValid(options, reviveMode, &effectiveReason)) {
        emit(@{ @"event": @"effective_options_unavailable",
                @"reason": effectiveReason ?: @"UNKNOWN" });
        emitRefused(@"DEFAULT_OPTIONS_UNAVAILABLE");
        CFRelease(cfOptions);
        CFRelease((CFTypeRef)verifiedDevice);
        return 2;
    }

    if (gStopRequested) {
        emitRefused(@"STOPPED_BEFORE_RESTORE_CALL");
        g.unregisterNotifications(token);
        return 143;
    }
    emit(@{ @"event": @"kept_alive",
            @"device": @YES,
            @"options": @YES,
            @"registration": @YES });
    emit(@{ @"event": @"options_effective",
            @"hasRestoreBundlePath": @YES,
            @"restoreBundleOriginalPathOverride": @(options[@"RestoreBundleOriginalPathOverride"] != nil),
            @"authInstallRestoreBehavior": reviveMode ? @"Update" : @"Erase",
            @"restoreBehavior": reviveMode ? @"Update" : @"Erase",
            @"restoreBundlePathKind": prewarmMode ? @"prewarm-directory" : @"ipsw-file" });

    // 8) 一次 Restore，只对这个对象。调用前最后一道停止检查：
    //    已请求停止时绝不发起 Restore（P0-1）。
    if (gStopRequested) {
        emitRefused(@"STOPPED_BEFORE_RESTORE_CALL");
        g.unregisterNotifications(token);
        return 143;
    }
    // P0-1：先锁存 gRestoreInFlight 再发 restore_submitting，最后才调用 restore。
    // 一旦锁存，SIGTERM 只记录用户意图，绝不再因 gStopRequested break 退出进程；
    // App 收到 restore_submitting 后立即撤下普通停止按钮，强制中止才走二次确认。
    gRestoreInFlight = 1;
    emit(@{ @"event": @"restore_submitting",
            @"device": @YES,
            @"options": @YES,
            @"treatAsSuccess": @NO,
            @"note": @"sigterm-ignored-after-submitting" });
    int asyncResult = g.restore(verifiedDevice, cfOptions, (void *)restoreCallback, NULL);
    // 严格终态语义：asyncResult 只是「异步启动」布尔值，永远不是完成/成功。
    // 只有 restoreCallback 里的首个 status=Successful 终态才允许退出 0。
    emit(@{ @"event": @"restore_started",
            @"asyncResult": @(asyncResult),
            @"treatAsSuccess": @NO,
            @"note": @"async-start-boolean-not-completion" });

    // 9) 保活 + 服务 run loop：进程、选项、注册与设备对象都保持存活。
    emit(@{ @"event": @"waiting",
            @"phase": @"terminal",
            @"timeoutSeconds": @((long long)terminalTimeout),
            @"drainTimeoutSeconds": @((long long)drainTimeout),
            @"prewarmMode": @(prewarmMode),
            @"successRequiresTerminalSuccessful": @YES });
    NSDate *drainDeadline = [NSDate dateWithTimeIntervalSinceNow:terminalTimeout];
    while (!gRun.terminal && [drainDeadline timeIntervalSinceNow] > 0) {
        @autoreleasepool {
            [[NSRunLoop currentRunLoop] runMode:NSDefaultRunLoopMode
                                     beforeDate:[NSDate dateWithTimeIntervalSinceNow:0.05]];
        }
        // P0-1：restore_submitting 之后 SIGTERM 不得断管退出，必须等权威终态或超时。
        if (gStopRequested && !gRestoreInFlight) { break; }
    }
    if (gRun.terminal) {
        // 终态后的有界刷盘窗口（--drain-timeout）：只等待框架把尾部写进文件。
        // 预热模式的 drainTimeout 已在参数阶段压缩到 ≤5 s，终态后立即退出，
        // 绝不会空等 terminalTimeout 的剩余预算。
        NSDate *flushDeadline = [NSDate dateWithTimeIntervalSinceNow:drainTimeout];
        while ([flushDeadline timeIntervalSinceNow] > 0) {
            @autoreleasepool {
                [[NSRunLoop currentRunLoop] runMode:NSDefaultRunLoopMode
                                         beforeDate:[NSDate dateWithTimeIntervalSinceNow:0.1]];
            }
            if (gStopRequested && !gRestoreInFlight) { break; }
        }
    }

    // 10) 收尾：框架不提供 close/flush，进程退出即关闭日志。
    pthread_mutex_lock(&gLogDataLock);
    gCallbacksClosed = 1;
    if (gLogDataFile) {
        fclose(gLogDataFile);
        gLogDataFile = NULL;
    }
    pthread_mutex_unlock(&gLogDataLock);
    if (!gRestoreInFlight) { g.unregisterNotifications(token); }

    struct stat logStat;
    long long logBytes = (stat(logPath.fileSystemRepresentation, &logStat) == 0)
        ? (long long)logStat.st_size : 0;
    emit(@{ @"event": @"log_file", @"path": logPath, @"bytes": @(logBytes) });

    // 10b) 预解压 bundle 的只读消费证明：Restore 前后元数据快照必须完全一致。
    //      该检查只读枚举，不会修复/改写任何内容；不一致只作为证据上报，
    //      绝不改写设备终态（已经收到的 Successful 仍是设备成功）。
    BOOL prewarmBundleUnchanged = NO;
    unsigned long long prewarmMutationCount = 0;
    if (prewarmMode) {
        struct prewarm_bundle_facts afterFacts;
        memset(&afterFacts, 0, sizeof(afterFacts));
        BOOL afterSnapshotOK = inspectPrewarmBundle(prewarmPath, &afterFacts);
        BOOL same = afterSnapshotOK
            && afterFacts.isDirectory && !afterFacts.isSymlink
            && afterFacts.entryCount == prewarmFacts.entryCount
            && afterFacts.totalBytes == prewarmFacts.totalBytes
            && afterFacts.buildManifestReadable == prewarmFacts.buildManifestReadable
            && strcmp(afterFacts.buildManifestSHA256, prewarmFacts.buildManifestSHA256) == 0
            && strcmp(afterFacts.snapshot, prewarmFacts.snapshot) == 0;
        prewarmBundleUnchanged = same;
        if (!same) { prewarmMutationCount = 1; }
        emit(@{ @"event": @"prewarm_bundle_result",
                @"unchanged": @(prewarmBundleUnchanged),
                @"readOnlyConsumed": @(prewarmBundleUnchanged),
                @"mutationCount": @(prewarmMutationCount),
                @"entryCount": @(afterFacts.entryCount),
                @"totalBytes": @(afterFacts.totalBytes),
                @"baselineEntryCount": @(prewarmFacts.entryCount),
                @"baselineTotalBytes": @(prewarmFacts.totalBytes),
                @"baselineBuildManifestSHA256": prewarmFacts.buildManifestSHA256[0]
                    ? @(prewarmFacts.buildManifestSHA256) : @"UNKNOWN",
                @"buildManifestSHA256": afterFacts.buildManifestSHA256[0]
                    ? @(afterFacts.buildManifestSHA256) : @"UNKNOWN",
                @"terminalObserved": @(gRun.terminal),
                @"metadataSnapshot": prewarmSnapshotText(afterFacts.snapshot) });
        if (!same) {
            emit(@{ @"event": @"prewarm_bundle_mutation",
                    @"reason": afterSnapshotOK
                        ? (strcmp(afterFacts.buildManifestSHA256, prewarmFacts.buildManifestSHA256) != 0
                            ? @"BUILD_MANIFEST_CHANGED" : @"BUNDLE_CHANGED")
                        : @"BUNDLE_UNREADABLE",
                    @"buildManifestSHA256": afterFacts.buildManifestSHA256[0]
                        ? @(afterFacts.buildManifestSHA256) : @"UNKNOWN" });
        }
    }

    NSString *deviceResult = gRun.terminal
        ? (gRun.terminalKind == 1 ? @"success" : @"failure") : @"unknown";
    BOOL interrupted = gRun.terminal ? (gStopRequested != 0) : YES;
    NSString *reason = gRun.terminal
        ? @"TERMINAL_OBSERVED"
        : (gStopRequested ? @"STOPPED_BY_SIGNAL" : @"TERMINAL_TIMEOUT");
    NSMutableDictionary *finalEvent = [@{
        @"event": @"final",
        @"deviceResult": deviceResult,
        @"interrupted": @(interrupted),
        @"reason": reason,
        @"terminalTimeoutSeconds": @((long long)terminalTimeout),
        @"lastStatus": gRun.lastStatus[0] ? @(gRun.lastStatus) : @"-",
        @"logBytes": @(logBytes),
        @"fingerprint": expectedFingerprint,
        @"duplicateTerminals": @(gRun.duplicateTerminals),
        @"callbackCount": @(gRun.callbackCount),
        @"terminal": @(gRun.terminal)
    } mutableCopy];
    if (prewarmMode) {
        // runner 可据此区分「异步启动」与「真正终态」，并核验只读消费。
        finalEvent[@"prewarmMode"] = @YES;
        finalEvent[@"successRequiresTerminal"] = @YES;
        finalEvent[@"restoreStartedIsNotSuccess"] = @YES;
        finalEvent[@"bundleUnchanged"] = @(prewarmBundleUnchanged);
        finalEvent[@"bundleMutationCount"] = @(prewarmMutationCount);
        finalEvent[@"drainTimeoutSeconds"] = @((long long)drainTimeout);
    }
    emit(finalEvent);

    if (gRestoreInFlight) {
        // 框架仍可能异步持有 device/options/注册：进程退出就是最终围栏，
        // 这里绝不 CFRelease，也不 unregister（P0-1）。
        emit(@{ @"event": @"objects_retained_until_exit" });
    } else {
        CFRelease(cfOptions);
        CFRelease((CFTypeRef)verifiedDevice);
        fflush(stdout);
    }

    if (gRun.terminal) {
        return gRun.terminalKind == 1 ? 0 : 3;
    }
    return gStopRequested ? 143 : 4;
}


static int runSelftestReviveGuard(NSArray<NSString *> *args) {
    NSString *prewarm = valueFor(args, @"--prewarm-bundle");
    NSString *original = valueFor(args, @"--original-ipsw-path");
    NSString *fullIPSW = valueFor(args, @"--ipsw");
    if ((!prewarm.length || !original.length) && !fullIPSW.length) {
        emitRefused(@"SELFTEST_MISSING_FIXTURES");
        return 2;
    }
    NSMutableDictionary *base = [@{
        @"AuthInstallRestoreBehavior": @"Update",
        @"RestoreBehavior": @"Update",
        @"CreateFilesystemPartitions": @NO,
        @"RestoreBootArgs": reviveBootArgs(),
        @"RestoreBundlePath": prewarm.length
            ? bundlePathWithTrailingSlash(prewarm) : fullIPSW,
        @"SystemPartitionSize": @0,
        @"FlashNOR": @YES,
        @"ShouldRestoreSystemImage": @YES,
        @"AllowUntetheredRestore": @NO,
        @"DisableUserAuthentication": @YES,
        @"InstallDiags": @YES,
        @"MinimumBatteryVoltage": @0,
    } mutableCopy];
    if (original.length) {
        base[@"RestoreBundleOriginalPathOverride"] = original;
    }
    NSArray *cases = @[
        @{ @"name": @"safe", @"mutate": @"none", @"fail": @NO },
        @{ @"name": @"erase", @"mutate": @"erase", @"fail": @YES },
        @{ @"name": @"reviveAlias", @"mutate": @"revive", @"fail": @YES },
        @{ @"name": @"createTrue", @"mutate": @"create", @"fail": @YES },
        @{ @"name": @"sizeMissing", @"mutate": @"size", @"fail": @YES },
        @{ @"name": @"variant", @"mutate": @"variant", @"fail": @YES },
        @{ @"name": @"bootNoNand", @"mutate": @"boot", @"fail": @YES },
        @{ @"name": @"bundleNoSlash", @"mutate": @"slash", @"fail": @YES },
    ];
    int failures = 0;
    for (NSDictionary *testCase in cases) {
        NSMutableDictionary *options = [base mutableCopy];
        NSString *mutation = testCase[@"mutate"];
        if ([mutation isEqualToString:@"erase"]) {
            options[@"AuthInstallRestoreBehavior"] = @"Erase";
        } else if ([mutation isEqualToString:@"revive"]) {
            options[@"AuthInstallRestoreBehavior"] = @"Revive";
        } else if ([mutation isEqualToString:@"create"]) {
            options[@"CreateFilesystemPartitions"] = @YES;
        } else if ([mutation isEqualToString:@"size"]) {
            [options removeObjectForKey:@"SystemPartitionSize"];
        } else if ([mutation isEqualToString:@"variant"]) {
            options[@"AuthInstallVariant"] = @"Erase";
        } else if ([mutation isEqualToString:@"boot"]) {
            options[@"RestoreBootArgs"] = @"rd=md0 -progress -restore";
        } else if ([mutation isEqualToString:@"slash"] && prewarm.length) {
            NSString *path = options[@"RestoreBundlePath"];
            while ([path hasSuffix:@"/"] && path.length > 1) {
                path = [path substringToIndex:path.length - 1];
            }
            options[@"RestoreBundlePath"] = path;
        }
        NSMutableArray *failed = [NSMutableArray array];
        BOOL ok = validateReviveOptions(options, prewarm, original, fullIPSW ?: @"", failed);
        BOOL expectedFail = [testCase[@"fail"] boolValue];
        if (prewarm.length == 0 && [mutation isEqualToString:@"slash"]) {
            expectedFail = NO;
        }
        BOOL passed = (ok != expectedFail);
        if (!passed) { failures += 1; }
        emit(@{ @"event": @"selftest_revive_case",
                @"name": testCase[@"name"], @"passed": @(passed),
                @"guardOK": @(ok), @"failed": failed });
    }
    emit(@{ @"event": @"selftest_revive_guard_final",
            @"total": @(cases.count), @"failures": @(failures),
            @"passed": failures == 0 ? @YES : @NO });
    return failures == 0 ? 0 : 1;
}

// MARK: - selftest-framework-gate（R11.31.7 A1，离线、不枚举设备）

/// 复用与生产 `run` 完全相同的版本解析 / 白名单 / 默认选项类型 / 最终生效
/// 选项门禁函数。成功 rc=0；任何一项不通过 rc=1。绝不输出
/// 任何「版本已验证」事件（该字段只属于历史覆盖参数，本工具永不产生）。
static int runSelftestFrameworkGate(NSArray<NSString *> *args) {
    NSMutableArray<NSDictionary *> *checks = [NSMutableArray array];
    BOOL ok = YES;

    // 1) 真实 dlopen 后的版本派生：必须来自实际加载路径，而不是猜测固定路径。
    BOOL loaded = loadFramework(valueFor(args, @"--framework-path"));
    NSString *version = frameworkVersion();
    BOOL allowlisted = mraFrameworkVersionIsAllowlisted(version);
    [checks addObject:@{ @"name": @"realFrameworkLoaded", @"ok": @(loaded) }];
    ok = ok && loaded;
    [checks addObject:@{ @"name": @"realFrameworkVersionAllowlisted",
                         @"ok": @(allowlisted),
                         @"version": version }];
    ok = ok && allowlisted;

    // 2) 白名单精确相等（含 1860.1.5 通过 / 1860.60.8 拒绝）。
    BOOL allowlistExact = mraFrameworkVersionIsAllowlisted(@"1860.60.7")
        && mraFrameworkVersionIsAllowlisted(@"1860.1.5")
        && !mraFrameworkVersionIsAllowlisted(@"1860.60.8")
        && !mraFrameworkVersionIsAllowlisted(@"1860.60")
        && !mraFrameworkVersionIsAllowlisted(@"1860.60.70")
        && !mraFrameworkVersionIsAllowlisted(@"");
    [checks addObject:@{ @"name": @"allowlistExactEquality",
                         @"ok": @(allowlistExact) }];
    ok = ok && allowlistExact;

    // 3) 两种布局 + UNKNOWN：与生产 run 共用同一解析函数。
    NSString *tempRoot = [NSTemporaryDirectory()
        stringByAppendingPathComponent:
            [NSString stringWithFormat:@"mra-selftest-fw-%@",
                [[NSUUID UUID] UUIDString]]];
    NSString *layout1Load = [tempRoot stringByAppendingPathComponent:
        @"A/MobileDevice.framework/Versions/A/MobileDevice"];
    NSString *layout2Load = [tempRoot stringByAppendingPathComponent:
        @"B/MobileDevice.framework/MobileDevice"];
    BOOL layoutsOK = NO;
    NSData *plistData = [NSPropertyListSerialization
        dataWithPropertyList:@{ @"CFBundleVersion": @"1860.60.7" }
                      format:NSPropertyListXMLFormat_v1_0
                     options:0
                       error:NULL];
    BOOL wrote1 = [[NSFileManager defaultManager]
        createDirectoryAtPath:[tempRoot stringByAppendingPathComponent:
            @"A/MobileDevice.framework/Versions/A/Resources"]
        withIntermediateDirectories:YES attributes:nil error:NULL];
    BOOL wrote2 = [[NSFileManager defaultManager]
        createDirectoryAtPath:[tempRoot stringByAppendingPathComponent:
            @"B/MobileDevice.framework/Resources"]
        withIntermediateDirectories:YES attributes:nil error:NULL];
    if (wrote1 && wrote2 && plistData) {
        wrote1 = [plistData writeToFile:[tempRoot stringByAppendingPathComponent:
            @"A/MobileDevice.framework/Versions/A/Resources/Info.plist"]
            atomically:YES];
        wrote2 = [plistData writeToFile:[tempRoot stringByAppendingPathComponent:
            @"B/MobileDevice.framework/Resources/Info.plist"]
            atomically:YES];
        layoutsOK = wrote1 && wrote2
            && [mraFrameworkVersionForLoadedPath(layout1Load)
                isEqualToString:@"1860.60.7"]
            && [mraFrameworkVersionForLoadedPath(layout2Load)
                isEqualToString:@"1860.60.7"]
            && [mraFrameworkVersionForLoadedPath(
                @"/nonexistent/MobileDevice.framework/Versions/A/MobileDevice")
                isEqualToString:@"UNKNOWN"]
            && [mraFrameworkVersionForLoadedPath(@"")
                isEqualToString:@"UNKNOWN"];
    }
    [[NSFileManager defaultManager] removeItemAtPath:tempRoot error:NULL];
    [checks addObject:@{ @"name": @"layoutDerivation", @"ok": @(layoutsOK) }];
    ok = ok && layoutsOK;

    // 4) 默认选项门禁：真实框架默认选项 + 合成错误类型必须拒绝。
    BOOL copyOptionsOK = NO;
    NSString *copyOptionsDetail = @"";
    if (g.copyOptions) {
        CFDictionaryRef copied = g.copyOptions();
        if (copied) {
            BOOL typeOK = CFGetTypeID(copied) == CFDictionaryGetTypeID();
            NSString *reason = nil;
            copyOptionsOK = typeOK
                && mraDefaultRestoreOptionsAreValid(
                    (__bridge NSDictionary *)copied, &reason);
            if (copyOptionsOK) {
                copyOptionsDetail = @"validated real framework default options";
            } else {
                copyOptionsDetail = reason ?: @"invalid default options";
            }
            CFRelease(copied);
        }
    }
    BOOL rejectsWrongType = !mraDefaultRestoreOptionsAreValid(
        @{ @"RestoreBootArgs": @"x",
           @"CreateFilesystemPartitions": @"not-a-bool" },
        NULL);
    [checks addObject:@{ @"name": @"defaultOptionsTypeGate",
                         @"ok": @(copyOptionsOK && rejectsWrongType),
                         @"detail": copyOptionsDetail }];
    ok = ok && copyOptionsOK && rejectsWrongType;

    // 5) 最终生效选项门禁（抹盘形态）：绝对 RestoreBundlePath + Erase 行为。
    NSString *effectiveRoot = [NSTemporaryDirectory()
        stringByAppendingPathComponent:
            [NSString stringWithFormat:@"mra-selftest-effective-%@",
                [[NSUUID UUID] UUIDString]]];
    BOOL effectiveOK = NO;
    if ([[NSFileManager defaultManager]
            createDirectoryAtPath:effectiveRoot
            withIntermediateDirectories:YES attributes:nil error:NULL]) {
        NSMutableDictionary *effective = [NSMutableDictionary dictionary];
        if (g.copyOptions) {
            CFDictionaryRef copied = g.copyOptions();
            if (copied) {
                effective = [((__bridge NSDictionary *)copied) mutableCopy];
                CFRelease(copied);
            }
        }
        effective[@"RestoreBundlePath"] = [effectiveRoot hasSuffix:@"/"]
            ? effectiveRoot : [effectiveRoot stringByAppendingString:@"/"];
        effective[@"AuthInstallRestoreBehavior"] = @"Erase";
        effective[@"RestoreBehavior"] = @"Erase";
        effectiveOK = mraEffectiveRestoreOptionsAreValid(
            effective, NO, NULL);
    }
    [[NSFileManager defaultManager] removeItemAtPath:effectiveRoot error:NULL];
    [checks addObject:@{ @"name": @"effectiveOptionsTypeGate",
                         @"ok": @(effectiveOK) }];
    ok = ok && effectiveOK;

    // 本子命令与生产 run 都不输出任何版本覆盖/已验证标记。
    emit(@{ @"event": @"selftest_framework_gate",
            @"passed": ok ? @YES : @NO,
            @"frameworkVersion": version,
            @"checks": checks,
            @"offline": @YES,
            @"deviceEnumeration": @NO });
    return ok ? 0 : 1;
}

// MARK: - main

int main(int argc, const char *argv[]) {
    @autoreleasepool {
        setvbuf(stdout, NULL, _IONBF, 0);
        NSMutableArray<NSString *> *args = [NSMutableArray array];
        for (int index = 2; index < argc; index++) {
            [args addObject:@(argv[index])];
        }
        NSString *command = argc >= 2 ? @(argv[1]) : @"";
        if ([command isEqualToString:@"probe"]) {
            return runProbe(args);
        }
        if ([command isEqualToString:@"selftest-verification"]) {
            return runSelftestVerification(args);
        }
        if ([command isEqualToString:@"selftest-revive-guard"]) {
            return runSelftestReviveGuard(args);
        }
        if ([command isEqualToString:@"selftest-framework-gate"]) {
            return runSelftestFrameworkGate(args);
        }
        if ([command isEqualToString:@"run"]) {
            return runEraseRestore(args);
        }
        emitRefused(@"UNKNOWN_COMMAND");
        return 2;
    }
}

import Foundation

/// R11.31.2（B2）：预热记录的纯内存查找索引。
///
/// 为什么需要它：旧实现 `PrewarmBundleManager.record(forIPSWAt:)` 每次查询都会
/// `lstat` 源 IPSW，并在跨路径时读取文件计算 sample digest。该方法被 SwiftUI
/// 的 `body` 与 `.sorted` 比较器直接调用，等于在每个渲染帧做同步磁盘 I/O。
///
/// 现在索引只在 `refresh` / `commit` / `remove` / `invalidate` 时重建，查询
/// O(1) 且零系统调用；找不到就是 nil，不再猜测文件内容。
struct PrewarmRecordLookupIndex: Equatable {
    private(set) var recordsByCanonicalPath: [String: PrewarmBundleRecord] = [:]
    private(set) var invalidatedBundleKeys: Set<String> = []

    /// 供 UI 读取的纯内存路径集合（已排除失效记录）。
    var indexedIPSWPaths: Set<String> {
        Set(recordsByCanonicalPath.keys)
    }

    /// 与旧实现的 canonical path 归一规则完全一致。
    static func canonicalPath(_ path: String) -> String {
        URL(fileURLWithPath: path).standardizedFileURL.path
    }

    static func canonicalPath(for url: URL) -> String {
        canonicalPath(url.standardizedFileURL.path)
    }

    /// 全量重建：索引读取、提交、删除、失效之后调用。
    ///
    /// R11.31.7：主路径与全部已绑定别名路径都进入索引（同一记录），
    /// 这样原路径 A 删除后 B 仍可直接命中；释放任一别名时按 bundleKey 清理。
    mutating func rebuild(
        records: [PrewarmBundleRecord],
        invalidatedBundleKeys: Set<String>
    ) {
        self.invalidatedBundleKeys = invalidatedBundleKeys
        var next: [String: PrewarmBundleRecord] = [:]
        next.reserveCapacity(records.count)
        for record in records {
            guard PrewarmIntegrityChecker.isValidBundleKey(record.bundleKey),
                  !invalidatedBundleKeys.contains(record.bundleKey) else {
                continue
            }
            for path in record.allIPSWPaths {
                next[Self.canonicalPath(path)] = record
            }
        }
        recordsByCanonicalPath = next
    }

    /// 单条提交后即时同步，避免额外一次全表重建。
    mutating func upsert(_ record: PrewarmBundleRecord) {
        guard PrewarmIntegrityChecker.isValidBundleKey(record.bundleKey),
              !invalidatedBundleKeys.contains(record.bundleKey) else { return }
        for path in record.allIPSWPaths {
            recordsByCanonicalPath[Self.canonicalPath(path)] = record
        }
    }

    mutating func remove(bundleKey: String) {
        recordsByCanonicalPath = recordsByCanonicalPath.filter {
            $0.value.bundleKey != bundleKey
        }
    }

    /// 标记失效后该记录对 UI 立即不可见（零系统调用）。
    mutating func invalidate(bundleKey: String) {
        invalidatedBundleKeys.insert(bundleKey)
        remove(bundleKey: bundleKey)
    }

    /// O(1) 纯内存查询：不做任何 stat / 读文件；找不到返回 nil。
    func record(forIPSWAt url: URL) -> PrewarmBundleRecord? {
        recordsByCanonicalPath[Self.canonicalPath(for: url)]
    }

    func record(forIPSWPath path: String) -> PrewarmBundleRecord? {
        recordsByCanonicalPath[Self.canonicalPath(path)]
    }
}

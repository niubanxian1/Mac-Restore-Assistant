import Foundation

/// R11 single source of truth for the owner-facing version.
enum VersionSource {
    static let current = "2.0.0"
    static let dmgBaseName = "牛半仙Mac维修辅助工具-2.0.0"
    static let appBundleName = "牛半仙Mac维修辅助工具-2.0.0"
    static let latestJSONURL = URL(
        string: "https://cdn.jsdelivr.net/gh/niubanxian1/Mac-Restore-Assistant@main/latest.json")!
    static let latestJSONRawURL = URL(
        string: "https://raw.githubusercontent.com/niubanxian1/Mac-Restore-Assistant/main/latest.json")!
    static let baiduURL = URL(
        string: "https://pan.baidu.com/s/5yXvXlJ8xyDo2CpldMNrTuw")!
    static let chinaFixURL = URL(
        string: "https://www.chinafix.com/space-uid-1285431&do=thread&view=me&from=space.html")!
    static let keyword = "牛半仙Mac维修辅助工具"
}

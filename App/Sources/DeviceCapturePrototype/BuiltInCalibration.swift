import Foundation
import Darwin

struct BuiltInSlot: Codable, Hashable {
    let slot: String
    let face: String
    let portNumber: Int?
    let rid: Int?
    let binding: String
    let physicalName: String?
    /// Owner-confirmed USB location used only to seed first-launch calibration
    /// rows. `nil` means "do not guess a location" (for example Mac mini R1/R3).
    var defaultLocation: String? = nil

    var faceText: String {
        switch face {
        case "LEFT": return "左侧"
        case "RIGHT": return "右侧"
        case "FRONT": return "正面"
        case "REAR": return "背面"
        default: return face
        }
    }
    var displayLabel: String { physicalName ?? "\(faceText)接口 \(slot)" }
}

struct BuiltInLayout: Codable, Hashable {
    let displayName: String
    let sourceFile: String
    let slots: [BuiltInSlot]
    let partial: Bool
    let skippedSlots: [String]
    let generatedAt: String
}

private struct BuiltInDatabase: Codable {
    let hosts: [String: BuiltInLayout]
    let sharedCandidates: [SharedCandidate]?
    let notes: [String]?
}

struct SharedCandidate: Codable, Hashable {
    let models: [String]
    let basis: String
    /// Only an Owner-confirmed shared physical layout is green in the bottom
    /// lamp. Existing same-mold candidates remain unconfirmed (orange).
    let confirmed: Bool?

    init(models: [String], basis: String, confirmed: Bool? = nil) {
        self.models = models
        self.basis = basis
        self.confirmed = confirmed
    }

    var isConfirmed: Bool { confirmed == true }
}

enum BuiltInCalibration {
    /// One bundled built-in calibration database read. Kept as a named tuple so
    /// the production startup path can be injected in tests.
    typealias Snapshot = (database: [String: BuiltInLayout],
                          shared: [SharedCandidate],
                          notes: [String],
                          host: String)

    /// R11.32A4：宿主型号用内存态 `sysctlbyname("hw.model")` 读取，不再 spawn
    /// `/usr/sbin/sysctl`（进程启动 + waitUntilExit 在首启路径上不可接受）。
    /// 读取失败或为空时保持既有 `"unknown"` 回退，绝不猜测型号。
    static func currentHostModel() -> String {
        var size = 0
        guard sysctlbyname("hw.model", nil, &size, nil, 0) == 0, size > 0 else {
            return fallbackHostModel()
        }
        var buffer = [CChar](repeating: 0, count: size + 1)
        guard sysctlbyname("hw.model", &buffer, &size, nil, 0) == 0 else {
            return fallbackHostModel()
        }
        let text = String(cString: buffer)
            .trimmingCharacters(in: .whitespacesAndNewlines)
        return text.isEmpty ? fallbackHostModel() : text
    }

    /// 失败回退：内存态读取不可用时才退回一次性 sysctl（保留既有失败语义）。
    private static func fallbackHostModel() -> String {
        let p = Process()
        p.executableURL = URL(fileURLWithPath: "/usr/sbin/sysctl")
        p.arguments = ["-n", "hw.model"]
        let pipe = Pipe(); p.standardOutput = pipe; p.standardError = FileHandle.nullDevice
        do { try p.run() } catch { return "unknown" }
        p.waitUntilExit()
        let text = String(data: pipe.fileHandleForReading.readDataToEndOfFile(), encoding: .utf8)?
            .trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        return text.isEmpty ? "unknown" : text
    }

    static func load() -> Snapshot {
        var url: URL?
        if let bundled = Bundle.main.url(forResource: "builtin-calibrations", withExtension: "json") {
            url = bundled
        } else if let source = Bundle.module.url(forResource: "builtin-calibrations", withExtension: "json") {
            url = source
        } else {
            let cwd = URL(fileURLWithPath: FileManager.default.currentDirectoryPath)
            let candidate = cwd.appendingPathComponent("Resources/builtin-calibrations.json")
            if FileManager.default.fileExists(atPath: candidate.path) { url = candidate }
        }
        guard let url, let data = try? Data(contentsOf: url),
              let db = try? JSONDecoder().decode(BuiltInDatabase.self, from: data) else {
            return ([:], [], ["未能读取内置校准数据"], currentHostModel())
        }
        return (db.hosts, db.sharedCandidates ?? [], db.notes ?? [], currentHostModel())
    }
}

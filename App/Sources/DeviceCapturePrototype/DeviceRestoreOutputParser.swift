import Foundation

/// Optional, trusted coverage annotation supplied by a capture coordinator.
/// It is deliberately not derived by scanning arbitrary raw text.
enum DeviceRestoreCoverageAnnotation: Equatable, Sendable {
    case unavailable
}

enum DeviceRestoreCoverageState: String, Sendable, Equatable {
    case noMarkers
    case unavailable
    case partial
    case complete
}

enum DeviceRestoreBlockClosure: String, Sendable, Equatable {
    case complete
    case missingEnd
    case truncated
}

struct DeviceRestoreOutputBlock: Equatable, Sendable {
    let index: Int
    let startLine: Int
    let endLine: Int?
    let startMarkerTextOffset: Int
    let endMarkerTextOffset: Int?
    /// 正文字节数：开始标记行终止符之后 → 结束标记首字节之前（`end - start`）。
    /// 不含标记行本身；PoC 样本口径为 178,201。
    let bodyByteCount: Int
    /// Logical body lines after the start-marker line terminator. The
    /// terminator itself is not a body line; a trailing empty segment is not
    /// counted.
    let bodyLineCount: Int
    let hasEllipsis: Bool
    let closure: DeviceRestoreBlockClosure
    let bodyText: String
}

struct DeviceRestoreOutputResult: Equatable, Sendable {
    let state: DeviceRestoreCoverageState
    let blocks: [DeviceRestoreOutputBlock]
    /// True when an annotation was supplied together with actual blocks; the
    /// annotation is ignored because block evidence is stronger.
    let annotationIgnoredWithBlocks: Bool
    /// Stage A reads a plain-text file log. JSONL-escaped bodies are not
    /// silently interpreted as plain text.
    let sourceFormat: String

    var blockCount: Int { blocks.count }
    var isMultiple: Bool { blocks.count > 1 }
}

/// Byte-exact parser for the PoC's plain-text device-restore marker block.
///
/// It is derived-evidence only: it does not modify the raw log and does not
/// infer hardware success. Marker detection is whole-line only; marker text
/// inside a body is treated as data.
enum DeviceRestoreOutputParser {
    static let startMarker = "==== device restore output ===="
    static let endMarker = "==== end of device restore output ===="
    static let ellipsisMarker = "<…>"
    static let plainTextFormat = "plain-text"

    private struct Line {
        let number: Int
        let textStart: Int
        let textEnd: Int
        let lineEnd: Int
        let text: String
    }

    static func parse(
        url: URL,
        annotation: DeviceRestoreCoverageAnnotation? = nil
    ) throws -> DeviceRestoreOutputResult {
        parse(data: try Data(contentsOf: url), annotation: annotation)
    }

    static func parse(
        data: Data,
        annotation: DeviceRestoreCoverageAnnotation? = nil
    ) -> DeviceRestoreOutputResult {
        let lines = lineSlices(data)
        var blocks: [DeviceRestoreOutputBlock] = []
        var open: Line?

        func closeMissingEnd(at offset: Int) {
            guard let start = open else { return }
            blocks.append(makeBlock(
                data: data,
                start: start,
                end: nil,
                endOffset: offset,
                index: blocks.count + 1,
                closure: .missingEnd))
        }

        for line in lines {
            if line.text == startMarker {
                if open != nil {
                    closeMissingEnd(at: line.textStart)
                }
                open = line
            } else if line.text == endMarker {
                guard let start = open else { continue }
                blocks.append(makeBlock(
                    data: data,
                    start: start,
                    end: line,
                    endOffset: line.textStart,
                    index: blocks.count + 1,
                    closure: .complete))
                open = nil
            }
        }
        if let start = open {
            let offset = data.count
            let closure: DeviceRestoreBlockClosure = offset <= start.textEnd ? .truncated : .missingEnd
            blocks.append(makeBlock(
                data: data,
                start: start,
                end: nil,
                endOffset: offset,
                index: blocks.count + 1,
                closure: closure))
        }

        let annotationIgnored = annotation != nil && !blocks.isEmpty
        let state: DeviceRestoreCoverageState
        if blocks.isEmpty {
            state = annotation == nil ? .noMarkers : .unavailable
        } else if blocks.allSatisfy({ $0.closure == .complete }) {
            state = .complete
        } else {
            state = .partial
        }
        return DeviceRestoreOutputResult(
            state: state,
            blocks: blocks,
            annotationIgnoredWithBlocks: annotationIgnored,
            sourceFormat: plainTextFormat)
    }

    private static func makeBlock(
        data: Data,
        start: Line,
        end: Line?,
        endOffset: Int,
        index: Int,
        closure: DeviceRestoreBlockClosure
    ) -> DeviceRestoreOutputBlock {
        let startTextEnd = start.textEnd
        let safeEnd = max(startTextEnd, min(endOffset, data.count))
        // 统一口径（R6）：只统计「开始标记行终止符之后」到「结束标记首字节之前」，
        // 即 end - start，不含任何标记行字节（消除 1 B 差异）。
        let contentStart = max(startTextEnd, min(start.lineEnd, data.count))
        let byteCount = max(0, safeEnd - contentStart)
        let contentEnd = max(contentStart, safeEnd)
        let content = data[contentStart..<contentEnd]
        let hasEllipsis = content.range(of: Data(ellipsisMarker.utf8)) != nil
        let lineCount = bodyLineCount(content)
        let actualClosure: DeviceRestoreBlockClosure
        if closure == .missingEnd {
            actualClosure = .missingEnd
        } else if hasEllipsis || content.isEmpty {
            actualClosure = .truncated
        } else {
            actualClosure = .complete
        }
        return DeviceRestoreOutputBlock(
            index: index,
            startLine: start.number,
            endLine: end?.number,
            startMarkerTextOffset: start.textStart,
            endMarkerTextOffset: end?.textStart,
            bodyByteCount: byteCount,
            bodyLineCount: lineCount,
            hasEllipsis: hasEllipsis,
            closure: actualClosure,
            bodyText: String(decoding: content, as: UTF8.self))
    }

    private static func bodyLineCount(_ content: Data.SubSequence) -> Int {
        guard !content.isEmpty else { return 0 }
        var lfCount = 0
        for byte in content where byte == 0x0A { lfCount += 1 }
        if content.last != 0x0A { lfCount += 1 }
        return lfCount
    }

    private static func lineSlices(_ data: Data) -> [Line] {
        guard !data.isEmpty else { return [] }
        var lines: [Line] = []
        var lineStart = 0
        var number = 1
        while lineStart < data.count {
            var lf = lineStart
            while lf < data.count && data[lf] != 0x0A { lf += 1 }
            var textEnd = lf
            if textEnd > lineStart && data[textEnd - 1] == 0x0D { textEnd -= 1 }
            let lineEnd = lf < data.count ? lf + 1 : lf
            let text = String(decoding: data[lineStart..<textEnd], as: UTF8.self)
            lines.append(Line(
                number: number,
                textStart: lineStart,
                textEnd: textEnd,
                lineEnd: lineEnd,
                text: text))
            number += 1
            if lineEnd == lineStart { break }
            lineStart = lineEnd
        }
        return lines
    }
}

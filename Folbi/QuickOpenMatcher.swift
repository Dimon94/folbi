import Foundation

struct QuickOpenQuery: Equatable, Sendable {
    let raw: String
    let fileQuery: String
    let targetLine: Int?
    let targetColumn: Int?
    let isCurrentFileJump: Bool
    let hasInvalidPositionSuffix: Bool

    var positionBadge: String? {
        guard let targetLine else { return nil }
        if let targetColumn {
            return ":\(targetLine):\(targetColumn)"
        }
        return ":\(targetLine)"
    }

    static func parse(_ raw: String) -> QuickOpenQuery {
        let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else {
            return QuickOpenQuery(
                raw: raw,
                fileQuery: "",
                targetLine: nil,
                targetColumn: nil,
                isCurrentFileJump: false,
                hasInvalidPositionSuffix: false
            )
        }

        if trimmed.hasPrefix(":") {
            let remainder = String(trimmed.dropFirst())
            if remainder.isEmpty {
                return QuickOpenQuery(
                    raw: raw,
                    fileQuery: "",
                    targetLine: nil,
                    targetColumn: nil,
                    isCurrentFileJump: true,
                    hasInvalidPositionSuffix: false
                )
            }

            let parts = remainder.split(separator: ":", omittingEmptySubsequences: false)
            switch parts.count {
            case 1:
                if let line = parsePositiveInt(parts[0]) {
                    return QuickOpenQuery(
                        raw: raw,
                        fileQuery: "",
                        targetLine: line,
                        targetColumn: nil,
                        isCurrentFileJump: true,
                        hasInvalidPositionSuffix: false
                    )
                }
            case 2:
                if let line = parsePositiveInt(parts[0]) {
                    if parts[1].isEmpty {
                        return QuickOpenQuery(
                            raw: raw,
                            fileQuery: "",
                            targetLine: line,
                            targetColumn: nil,
                            isCurrentFileJump: true,
                            hasInvalidPositionSuffix: false
                        )
                    }
                    if let column = parsePositiveInt(parts[1]) {
                        return QuickOpenQuery(
                            raw: raw,
                            fileQuery: "",
                            targetLine: line,
                            targetColumn: column,
                            isCurrentFileJump: true,
                            hasInvalidPositionSuffix: false
                        )
                    }
                }
            case 3:
                if parts[2].isEmpty,
                   let line = parsePositiveInt(parts[0]),
                   let column = parsePositiveInt(parts[1]) {
                    return QuickOpenQuery(
                        raw: raw,
                        fileQuery: "",
                        targetLine: line,
                        targetColumn: column,
                        isCurrentFileJump: true,
                        hasInvalidPositionSuffix: false
                    )
                }
            default:
                break
            }

            return QuickOpenQuery(
                raw: raw,
                fileQuery: "",
                targetLine: nil,
                targetColumn: nil,
                isCurrentFileJump: true,
                hasInvalidPositionSuffix: true
            )
        }

        let candidate = trimmed.hasSuffix(":") ? String(trimmed.dropLast()) : trimmed
        if let lastColon = candidate.lastIndex(of: ":") {
            let trailing = candidate[candidate.index(after: lastColon)...]
            if let firstNumber = parsePositiveInt(trailing) {
                let beforeLast = candidate[..<lastColon]
                if let previousColon = beforeLast.lastIndex(of: ":") {
                    let middle = beforeLast[beforeLast.index(after: previousColon)...]
                    let filePrefix = beforeLast[..<previousColon]
                    if !filePrefix.isEmpty, let lineNumber = parsePositiveInt(middle) {
                        return QuickOpenQuery(
                            raw: raw,
                            fileQuery: String(filePrefix),
                            targetLine: lineNumber,
                            targetColumn: firstNumber,
                            isCurrentFileJump: false,
                            hasInvalidPositionSuffix: false
                        )
                    }
                }
                if !beforeLast.isEmpty {
                    return QuickOpenQuery(
                        raw: raw,
                        fileQuery: String(beforeLast),
                        targetLine: firstNumber,
                        targetColumn: nil,
                        isCurrentFileJump: false,
                        hasInvalidPositionSuffix: false
                    )
                }
            }
        }

        return QuickOpenQuery(
            raw: raw,
            fileQuery: trimmed,
            targetLine: nil,
            targetColumn: nil,
            isCurrentFileJump: false,
            hasInvalidPositionSuffix: false
        )
    }

    private static func parsePositiveInt(_ substring: Substring) -> Int? {
        guard !substring.isEmpty, substring.allSatisfy(\.isASCII), substring.allSatisfy(\.isNumber) else {
            return nil
        }
        guard let value = Int(substring), value > 0 else {
            return nil
        }
        return value
    }
}

struct DocumentLinePreview: Equatable, Sendable {
    let totalLines: Int
    let clampedLine: Int
    let clampedColumn: Int?
    let linePreview: String
    let wasLineClamped: Bool

    var badgeText: String {
        if let clampedColumn {
            return ":\(clampedLine):\(clampedColumn)"
        }
        return ":\(clampedLine)"
    }

    static func lineCount(in text: String) -> Int {
        var count = 1
        var previousWasCR = false
        for byte in text.utf8 {
            if byte == 0x0A {
                if !previousWasCR {
                    count += 1
                }
                previousWasCR = false
            } else if byte == 0x0D {
                count += 1
                previousWasCR = true
            } else {
                previousWasCR = false
            }
        }
        return count
    }

    static func resolve(
        in text: String,
        requestedLine: Int,
        requestedColumn: Int? = nil,
        maxPreviewLength: Int = 120
    ) -> DocumentLinePreview {
        let total = lineCount(in: text)
        let targetLine = min(max(1, requestedLine), total)
        let wasClamped = requestedLine > total

        let nsText = text as NSString
        let totalLength = nsText.length
        var currentLine = 1
        var lineStart = 0

        while currentLine < targetLine && lineStart < totalLength {
            let searchRange = NSRange(location: lineStart, length: totalLength - lineStart)
            let newlineRange = nsText.rangeOfCharacter(from: .newlines, options: [], range: searchRange)
            guard newlineRange.location != NSNotFound else {
                lineStart = totalLength
                break
            }
            var nextStart = newlineRange.location + newlineRange.length
            if nsText.character(at: newlineRange.location) == 0x000D,
               nextStart < totalLength,
               nsText.character(at: nextStart) == 0x000A {
                nextStart += 1
            }
            lineStart = nextStart
            currentLine += 1
        }

        let lineEnd: Int
        if lineStart < totalLength {
            let remaining = NSRange(location: lineStart, length: totalLength - lineStart)
            let nextNewline = nsText.rangeOfCharacter(from: .newlines, options: [], range: remaining)
            lineEnd = nextNewline.location == NSNotFound ? totalLength : nextNewline.location
        } else {
            lineEnd = totalLength
        }

        let lineLength = max(0, lineEnd - lineStart)
        let resolvedColumn: Int?
        if let requestedColumn {
            resolvedColumn = min(max(1, requestedColumn), lineLength + 1)
        } else {
            resolvedColumn = nil
        }

        let sliceLength = min(lineLength, max(maxPreviewLength * 2, 240))
        let rawLine = sliceLength > 0
            ? nsText.substring(with: NSRange(location: lineStart, length: sliceLength))
            : ""
        let trimmed = rawLine.trimmingCharacters(in: .whitespaces)
        let preview: String
        if trimmed.count > maxPreviewLength {
            preview = String(trimmed.prefix(maxPreviewLength)) + "…"
        } else {
            preview = trimmed
        }

        return DocumentLinePreview(
            totalLines: total,
            clampedLine: targetLine,
            clampedColumn: resolvedColumn,
            linePreview: preview,
            wasLineClamped: wasClamped
        )
    }
}

struct QuickOpenResult: Equatable, Identifiable, Sendable {
    let file: IndexedWorkspaceFile
    let score: Int
    let matchedFileNameIndices: [Int]
    let matchedPathIndices: [Int]

    var id: URL { file.url }
}

enum QuickOpenMatcher {
    static func rank(
        query: String,
        files: [IndexedWorkspaceFile],
        recentFileURLs: [URL] = [],
        multiRoot: Bool = false,
        limit: Int = 100
    ) -> [QuickOpenResult] {
        guard limit > 0 else { return [] }
        let parsed = QuickOpenQuery.parse(query)
        if parsed.isCurrentFileJump {
            return []
        }
        let trimmed = parsed.fileQuery
        var recencyRankByURL: [URL: Int] = [:]
        recencyRankByURL.reserveCapacity(recentFileURLs.count)
        for (index, url) in recentFileURLs.enumerated() {
            let standardized = url.standardizedFileURL
            if recencyRankByURL[standardized] == nil {
                recencyRankByURL[standardized] = index
            }
        }

        if trimmed.isEmpty {
            let ordered = files.sorted { lhs, rhs in
                let lhsRecent = recencyRankByURL[lhs.url]
                let rhsRecent = recencyRankByURL[rhs.url]
                switch (lhsRecent, rhsRecent) {
                case let (l?, r?):
                    return l < r
                case (_?, nil):
                    return true
                case (nil, _?):
                    return false
                case (nil, nil):
                    return lhs.relativePath.localizedStandardCompare(rhs.relativePath) == .orderedAscending
                }
            }
            return ordered.prefix(limit).map { file in
                let bonus = recencyBonus(for: file.url, recencyRankByURL: recencyRankByURL)
                return QuickOpenResult(
                    file: file,
                    score: bonus,
                    matchedFileNameIndices: [],
                    matchedPathIndices: []
                )
            }
        }

        let needle = trimmed.lowercased().filter { !$0.isWhitespace }.map { String($0) }
        guard !needle.isEmpty else { return [] }

        var scored: [QuickOpenResult] = []
        scored.reserveCapacity(min(files.count, limit))

        for file in files {
            let recency = recencyBonus(for: file.url, recencyRankByURL: recencyRankByURL)
            let displayPath = file.displayPath(includeRootName: multiRoot)

            let fileNameMatch = fuzzyMatch(needle: needle, in: file.fileName, isFileName: true)
            let pathMatch = fuzzyMatch(needle: needle, in: displayPath, isFileName: false)

            guard fileNameMatch != nil || pathMatch != nil else { continue }

            let bestScore: Int
            let fileNameIndices: [Int]
            let pathIndices: [Int]

            switch (fileNameMatch, pathMatch) {
            case let (fn?, pm?):
                let fnScore = fn.score + 40
                if fnScore >= pm.score {
                    bestScore = fnScore + recency
                    fileNameIndices = fn.indices
                    pathIndices = []
                } else {
                    bestScore = pm.score + recency
                    fileNameIndices = []
                    pathIndices = pm.indices
                }
            case let (fn?, nil):
                bestScore = fn.score + 40 + recency
                fileNameIndices = fn.indices
                pathIndices = []
            case let (nil, pm?):
                bestScore = pm.score + recency
                fileNameIndices = []
                pathIndices = pm.indices
            case (nil, nil):
                continue
            }

            scored.append(
                QuickOpenResult(
                    file: file,
                    score: bestScore,
                    matchedFileNameIndices: fileNameIndices,
                    matchedPathIndices: pathIndices
                )
            )
        }

        scored.sort { lhs, rhs in
            if lhs.score != rhs.score {
                return lhs.score > rhs.score
            }
            if lhs.file.fileName.count != rhs.file.fileName.count {
                return lhs.file.fileName.count < rhs.file.fileName.count
            }
            return lhs.file.relativePath.localizedStandardCompare(rhs.file.relativePath) == .orderedAscending
        }

        if scored.count > limit {
            return Array(scored.prefix(limit))
        }
        return scored
    }

    private struct MatchScore {
        let score: Int
        let indices: [Int]
    }

    private static func recencyBonus(for url: URL, recencyRankByURL: [URL: Int]) -> Int {
        guard let rank = recencyRankByURL[url] else { return 0 }
        return max(5, 60 - rank * 3)
    }

    private static func fuzzyMatch(
        needle: [String],
        in haystack: String,
        isFileName: Bool
    ) -> MatchScore? {
        let originalChars = Array(haystack)
        guard needle.count <= originalChars.count else { return nil }
        let loweredChars = originalChars.map { $0.lowercased() }

        var matchedIndices: [Int] = []
        matchedIndices.reserveCapacity(needle.count)

        var needleIndex = 0
        for (hayIndex, char) in loweredChars.enumerated() {
            if char == needle[needleIndex] {
                matchedIndices.append(hayIndex)
                needleIndex += 1
                if needleIndex == needle.count {
                    break
                }
            }
        }

        guard needleIndex == needle.count else { return nil }

        var score = 0
        if isFileName && needle.count == originalChars.count {
            score += 120
        }

        var previousIndex = -2
        for (position, index) in matchedIndices.enumerated() {
            score += 10
            if index == previousIndex + 1 {
                score += 18
            }
            if index == 0 {
                score += position == 0 ? 28 : 12
            } else {
                let prev = originalChars[index - 1]
                let curr = originalChars[index]
                if prev == "/" || prev == "_" || prev == "-" || prev == "." || prev == " " {
                    score += 20
                } else if prev.isLowercase && curr.isUppercase {
                    score += 16
                }
            }
            previousIndex = index
        }

        if let first = matchedIndices.first, let last = matchedIndices.last {
            let span = (last - first + 1) - needle.count
            score -= min(span, 40)
            score -= min(first, 25)
        }
        score -= min(originalChars.count / 6, 20)

        return MatchScore(score: score, indices: matchedIndices)
    }
}

import Foundation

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
        let trimmed = query.trimmingCharacters(in: .whitespacesAndNewlines)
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
        var rootPrefixKeys: [String: NormalizedMatchKey] = [:]

        for (fileIndex, file) in files.enumerated() {
            if (fileIndex & 255) == 0, Task.isCancelled {
                return []
            }
            let recency = recencyBonus(for: file.url, recencyRankByURL: recencyRankByURL)

            let fileNameMatch = fuzzyMatch(
                needle: needle,
                prefix: nil,
                key: file.fileNameMatchKey,
                isFileName: true
            )
            let pathPrefix: NormalizedMatchKey?
            if multiRoot {
                if let cached = rootPrefixKeys[file.rootName] {
                    pathPrefix = cached
                } else {
                    let created = NormalizedMatchKey("\(file.rootName)/")
                    rootPrefixKeys[file.rootName] = created
                    pathPrefix = created
                }
            } else {
                pathPrefix = nil
            }
            let pathMatch = fuzzyMatch(
                needle: needle,
                prefix: pathPrefix,
                key: file.relativePathMatchKey,
                isFileName: false
            )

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

        if Task.isCancelled {
            return []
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
        prefix: NormalizedMatchKey?,
        key: NormalizedMatchKey,
        isFileName: Bool
    ) -> MatchScore? {
        let prefixCount = prefix?.originalChars.count ?? 0
        let totalCount = prefixCount + key.originalChars.count
        guard needle.count <= totalCount else { return nil }

        var matchedIndices: [Int] = []
        matchedIndices.reserveCapacity(needle.count)

        var needleIndex = 0
        if let prefix {
            for (hayIndex, char) in prefix.loweredChars.enumerated() {
                if char == needle[needleIndex] {
                    matchedIndices.append(hayIndex)
                    needleIndex += 1
                    if needleIndex == needle.count {
                        break
                    }
                }
            }
        }
        if needleIndex < needle.count {
            for (offset, char) in key.loweredChars.enumerated() {
                if char == needle[needleIndex] {
                    matchedIndices.append(prefixCount + offset)
                    needleIndex += 1
                    if needleIndex == needle.count {
                        break
                    }
                }
            }
        }

        guard needleIndex == needle.count else { return nil }

        var score = 0
        if isFileName && needle.count == totalCount {
            score += 120
        }

        func originalChar(at index: Int) -> Character {
            if let prefix, index < prefixCount {
                return prefix.originalChars[index]
            }
            return key.originalChars[index - prefixCount]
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
                let prev = originalChar(at: index - 1)
                let curr = originalChar(at: index)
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
        score -= min(totalCount / 6, 20)

        return MatchScore(score: score, indices: matchedIndices)
    }
}

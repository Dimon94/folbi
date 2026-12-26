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
        filesAreSortedByRelativePath: Bool = false,
        limit: Int = 100
    ) -> [QuickOpenResult] {
        guard limit > 0, !files.isEmpty else { return [] }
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
            return rankEmptyQuery(
                files: files,
                recencyRankByURL: recencyRankByURL,
                filesAreSortedByRelativePath: filesAreSortedByRelativePath,
                limit: limit
            )
        }

        guard let needle = PreparedNeedle(trimmedQuery: trimmed) else { return [] }

        var topCandidates: [RankedCandidate] = []
        topCandidates.reserveCapacity(min(files.count, limit))

        for (index, file) in files.enumerated() {
            if (index & 511) == 0 && Task.isCancelled {
                return []
            }

            let fileNameScore = fuzzyScore(
                needle: needle,
                key: file.fileNameSearchKey,
                isFileName: true
            )
            let pathScore = fuzzyScore(
                needle: needle,
                key: file.displayPathSearchKey(includeRootName: multiRoot),
                isFileName: false
            )

            guard fileNameScore != nil || pathScore != nil else { continue }

            let recency = recencyBonus(for: file.url, recencyRankByURL: recencyRankByURL)
            let bestScore: Int
            let matchedInFileName: Bool

            switch (fileNameScore, pathScore) {
            case let (fn?, pm?):
                let boostedFileName = fn + 40
                if boostedFileName >= pm {
                    bestScore = boostedFileName + recency
                    matchedInFileName = true
                } else {
                    bestScore = pm + recency
                    matchedInFileName = false
                }
            case let (fn?, nil):
                bestScore = fn + 40 + recency
                matchedInFileName = true
            case let (nil, pm?):
                bestScore = pm + recency
                matchedInFileName = false
            case (nil, nil):
                continue
            }

            let candidate = RankedCandidate(
                file: file,
                score: bestScore,
                matchedInFileName: matchedInFileName,
                originalIndex: index
            )
            insertIntoTopK(
                candidate,
                heap: &topCandidates,
                limit: limit,
                isBetter: isBetterRankedCandidate
            )
        }

        guard !Task.isCancelled else { return [] }

        topCandidates.sort(by: isBetterRankedCandidate)

        return topCandidates.map { candidate in
            let fileNameIndices: [Int]
            let pathIndices: [Int]
            if candidate.matchedInFileName {
                fileNameIndices = matchedIndices(needle: needle, key: candidate.file.fileNameSearchKey)
                pathIndices = []
            } else {
                fileNameIndices = []
                pathIndices = matchedIndices(
                    needle: needle,
                    key: candidate.file.displayPathSearchKey(includeRootName: multiRoot)
                )
            }
            return QuickOpenResult(
                file: candidate.file,
                score: candidate.score,
                matchedFileNameIndices: fileNameIndices,
                matchedPathIndices: pathIndices
            )
        }
    }

    private struct PreparedNeedle {
        let strings: [String]
        let asciiBytes: [UInt8]
        let asciiMask: UInt64
        let isASCII: Bool

        init?(trimmedQuery: String) {
            let loweredStrings = trimmedQuery.lowercased().filter { !$0.isWhitespace }.map { String($0) }
            guard !loweredStrings.isEmpty else { return nil }

            var bytes: [UInt8] = []
            bytes.reserveCapacity(loweredStrings.count)
            var mask: UInt64 = 0
            var allASCII = true

            for entry in loweredStrings {
                let utf8 = entry.utf8
                if utf8.count == 1, let byte = utf8.first, byte < 0x80, byte != 0x0D {
                    bytes.append(byte)
                    mask |= QuickOpenSearchKey.asciiBit(for: byte)
                } else {
                    allASCII = false
                    break
                }
            }

            self.strings = loweredStrings
            if allASCII {
                self.asciiBytes = bytes
                self.asciiMask = mask
                self.isASCII = true
            } else {
                self.asciiBytes = []
                self.asciiMask = 0
                self.isASCII = false
            }
        }
    }

    private struct RecentCandidate {
        let file: IndexedWorkspaceFile
        let rank: Int
        let originalIndex: Int
    }

    private struct EmptyQueryCandidate {
        let file: IndexedWorkspaceFile
        let originalIndex: Int
    }

    private struct RankedCandidate {
        let file: IndexedWorkspaceFile
        let score: Int
        let matchedInFileName: Bool
        let originalIndex: Int
    }

    private static func rankEmptyQuery(
        files: [IndexedWorkspaceFile],
        recencyRankByURL: [URL: Int],
        filesAreSortedByRelativePath: Bool,
        limit: Int
    ) -> [QuickOpenResult] {
        if filesAreSortedByRelativePath {
            if recencyRankByURL.isEmpty {
                return files.prefix(limit).map { file in
                    QuickOpenResult(
                        file: file,
                        score: 0,
                        matchedFileNameIndices: [],
                        matchedPathIndices: []
                    )
                }
            }

            var recentMatches: [RecentCandidate] = []
            recentMatches.reserveCapacity(min(recencyRankByURL.count, files.count))
            var nonRecentPrefix: [IndexedWorkspaceFile] = []
            nonRecentPrefix.reserveCapacity(min(limit, files.count))

            for (index, file) in files.enumerated() {
                if (index & 511) == 0 && Task.isCancelled {
                    return []
                }
                if let rank = recencyRankByURL[file.url] {
                    recentMatches.append(RecentCandidate(file: file, rank: rank, originalIndex: index))
                } else if nonRecentPrefix.count < limit {
                    nonRecentPrefix.append(file)
                }
                if recentMatches.count == recencyRankByURL.count && nonRecentPrefix.count >= limit {
                    break
                }
            }

            guard !Task.isCancelled else { return [] }

            recentMatches.sort { lhs, rhs in
                if lhs.rank != rhs.rank {
                    return lhs.rank < rhs.rank
                }
                return lhs.originalIndex < rhs.originalIndex
            }

            var ordered: [IndexedWorkspaceFile] = []
            ordered.reserveCapacity(min(limit, recentMatches.count + nonRecentPrefix.count))
            for candidate in recentMatches.prefix(limit) {
                ordered.append(candidate.file)
            }
            if ordered.count < limit {
                ordered.append(contentsOf: nonRecentPrefix.prefix(limit - ordered.count))
            }

            return ordered.map { file in
                QuickOpenResult(
                    file: file,
                    score: recencyBonus(for: file.url, recencyRankByURL: recencyRankByURL),
                    matchedFileNameIndices: [],
                    matchedPathIndices: []
                )
            }
        }

        var recentMatches: [RecentCandidate] = []
        recentMatches.reserveCapacity(min(recencyRankByURL.count, files.count))
        var nonRecentHeap: [EmptyQueryCandidate] = []
        nonRecentHeap.reserveCapacity(min(limit, files.count))

        for (index, file) in files.enumerated() {
            if (index & 511) == 0 && Task.isCancelled {
                return []
            }
            if let rank = recencyRankByURL[file.url] {
                recentMatches.append(RecentCandidate(file: file, rank: rank, originalIndex: index))
            } else if recentMatches.count < limit {
                insertIntoTopK(
                    EmptyQueryCandidate(file: file, originalIndex: index),
                    heap: &nonRecentHeap,
                    limit: limit,
                    isBetter: isBetterEmptyQueryCandidate
                )
            }
        }

        guard !Task.isCancelled else { return [] }

        recentMatches.sort { lhs, rhs in
            if lhs.rank != rhs.rank {
                return lhs.rank < rhs.rank
            }
            return lhs.originalIndex < rhs.originalIndex
        }

        var ordered: [IndexedWorkspaceFile] = []
        ordered.reserveCapacity(min(limit, recentMatches.count + nonRecentHeap.count))
        for candidate in recentMatches.prefix(limit) {
            ordered.append(candidate.file)
        }
        if ordered.count < limit {
            nonRecentHeap.sort(by: isBetterEmptyQueryCandidate)
            for candidate in nonRecentHeap.prefix(limit - ordered.count) {
                ordered.append(candidate.file)
            }
        }

        return ordered.map { file in
            QuickOpenResult(
                file: file,
                score: recencyBonus(for: file.url, recencyRankByURL: recencyRankByURL),
                matchedFileNameIndices: [],
                matchedPathIndices: []
            )
        }
    }

    private static func recencyBonus(for url: URL, recencyRankByURL: [URL: Int]) -> Int {
        guard let rank = recencyRankByURL[url] else { return 0 }
        return max(5, 60 - rank * 3)
    }

    private static func isBetterEmptyQueryCandidate(
        _ lhs: EmptyQueryCandidate,
        _ rhs: EmptyQueryCandidate
    ) -> Bool {
        let comparison = lhs.file.relativePath.localizedStandardCompare(rhs.file.relativePath)
        if comparison != .orderedSame {
            return comparison == .orderedAscending
        }
        return lhs.originalIndex < rhs.originalIndex
    }

    private static func isBetterRankedCandidate(
        _ lhs: RankedCandidate,
        _ rhs: RankedCandidate
    ) -> Bool {
        if lhs.score != rhs.score {
            return lhs.score > rhs.score
        }
        if lhs.file.fileNameLength != rhs.file.fileNameLength {
            return lhs.file.fileNameLength < rhs.file.fileNameLength
        }
        let comparison = lhs.file.relativePath.localizedStandardCompare(rhs.file.relativePath)
        if comparison != .orderedSame {
            return comparison == .orderedAscending
        }
        return lhs.originalIndex < rhs.originalIndex
    }

    private static func insertIntoTopK<Element>(
        _ element: Element,
        heap: inout [Element],
        limit: Int,
        isBetter: (Element, Element) -> Bool
    ) {
        if heap.count < limit {
            heap.append(element)
            siftUp(&heap, from: heap.count - 1, isBetter: isBetter)
            return
        }
        if isBetter(element, heap[0]) {
            heap[0] = element
            siftDown(&heap, from: 0, isBetter: isBetter)
        }
    }

    private static func siftUp<Element>(
        _ heap: inout [Element],
        from startIndex: Int,
        isBetter: (Element, Element) -> Bool
    ) {
        var childIndex = startIndex
        while childIndex > 0 {
            let parentIndex = (childIndex - 1) / 2
            if isBetter(heap[parentIndex], heap[childIndex]) {
                heap.swapAt(parentIndex, childIndex)
                childIndex = parentIndex
            } else {
                break
            }
        }
    }

    private static func siftDown<Element>(
        _ heap: inout [Element],
        from startIndex: Int,
        isBetter: (Element, Element) -> Bool
    ) {
        let count = heap.count
        var parentIndex = startIndex
        while true {
            let leftIndex = parentIndex * 2 + 1
            let rightIndex = leftIndex + 1
            var worstIndex = parentIndex

            if leftIndex < count && isBetter(heap[worstIndex], heap[leftIndex]) {
                worstIndex = leftIndex
            }
            if rightIndex < count && isBetter(heap[worstIndex], heap[rightIndex]) {
                worstIndex = rightIndex
            }
            if worstIndex == parentIndex {
                break
            }
            heap.swapAt(parentIndex, worstIndex)
            parentIndex = worstIndex
        }
    }

    private static func fuzzyScore(
        needle: PreparedNeedle,
        key: QuickOpenSearchKey,
        isFileName: Bool
    ) -> Int? {
        if key.isASCII {
            guard needle.isASCII else { return nil }
            let needleBytes = needle.asciiBytes
            let needleCount = needleBytes.count
            let hayCount = key.characterCount
            guard needleCount <= hayCount else { return nil }
            guard (key.asciiMask & needle.asciiMask) == needle.asciiMask else { return nil }

            let loweredBytes = key.loweredBytes
            let originalBytes = key.originalBytes

            var score = (isFileName && needleCount == hayCount) ? 120 : 0
            var previousIndex = -2
            var firstIndex = -1
            var lastIndex = -1
            var needleIndex = 0
            var targetByte = needleBytes[0]

            for hayIndex in 0..<hayCount {
                if loweredBytes[hayIndex] == targetByte {
                    if needleIndex == 0 {
                        firstIndex = hayIndex
                    }
                    score += 10
                    if hayIndex == previousIndex + 1 {
                        score += 18
                    }
                    if hayIndex == 0 {
                        score += needleIndex == 0 ? 28 : 12
                    } else {
                        let prev = originalBytes[hayIndex - 1]
                        let curr = originalBytes[hayIndex]
                        if prev == 0x2F || prev == 0x5F || prev == 0x2D || prev == 0x2E || prev == 0x20 {
                            score += 20
                        } else if prev >= 0x61 && prev <= 0x7A && curr >= 0x41 && curr <= 0x5A {
                            score += 16
                        }
                    }
                    previousIndex = hayIndex
                    lastIndex = hayIndex
                    needleIndex += 1
                    if needleIndex == needleCount {
                        let span = (lastIndex - firstIndex + 1) - needleCount
                        score -= min(span, 40)
                        score -= min(firstIndex, 25)
                        score -= min(hayCount / 6, 20)
                        return score
                    }
                    targetByte = needleBytes[needleIndex]
                }
            }
            return nil
        }

        let needleStrings = needle.strings
        let needleCount = needleStrings.count
        let hayCount = key.characterCount
        guard needleCount <= hayCount else { return nil }

        let loweredChars = key.loweredChars
        let originalChars = key.originalChars

        var score = (isFileName && needleCount == hayCount) ? 120 : 0
        var previousIndex = -2
        var firstIndex = -1
        var lastIndex = -1
        var needleIndex = 0

        for hayIndex in 0..<hayCount {
            if loweredChars[hayIndex] == needleStrings[needleIndex] {
                if needleIndex == 0 {
                    firstIndex = hayIndex
                }
                score += 10
                if hayIndex == previousIndex + 1 {
                    score += 18
                }
                if hayIndex == 0 {
                    score += needleIndex == 0 ? 28 : 12
                } else {
                    let prev = originalChars[hayIndex - 1]
                    let curr = originalChars[hayIndex]
                    if prev == "/" || prev == "_" || prev == "-" || prev == "." || prev == " " {
                        score += 20
                    } else if prev.isLowercase && curr.isUppercase {
                        score += 16
                    }
                }
                previousIndex = hayIndex
                lastIndex = hayIndex
                needleIndex += 1
                if needleIndex == needleCount {
                    let span = (lastIndex - firstIndex + 1) - needleCount
                    score -= min(span, 40)
                    score -= min(firstIndex, 25)
                    score -= min(hayCount / 6, 20)
                    return score
                }
            }
        }
        return nil
    }

    private static func matchedIndices(
        needle: PreparedNeedle,
        key: QuickOpenSearchKey
    ) -> [Int] {
        if key.isASCII {
            guard needle.isASCII else { return [] }
            let needleBytes = needle.asciiBytes
            let needleCount = needleBytes.count
            let loweredBytes = key.loweredBytes
            var indices: [Int] = []
            indices.reserveCapacity(needleCount)
            var needleIndex = 0
            for hayIndex in 0..<loweredBytes.count {
                if loweredBytes[hayIndex] == needleBytes[needleIndex] {
                    indices.append(hayIndex)
                    needleIndex += 1
                    if needleIndex == needleCount {
                        break
                    }
                }
            }
            return indices
        }

        let needleStrings = needle.strings
        let needleCount = needleStrings.count
        let loweredChars = key.loweredChars
        var indices: [Int] = []
        indices.reserveCapacity(needleCount)
        var needleIndex = 0
        for hayIndex in 0..<loweredChars.count {
            if loweredChars[hayIndex] == needleStrings[needleIndex] {
                indices.append(hayIndex)
                needleIndex += 1
                if needleIndex == needleCount {
                    break
                }
            }
        }
        return indices
    }
}

actor QuickOpenSearchActor {
    private let testDelay: Duration?
    private let executionObserver: (@Sendable (Bool) -> Void)?

    init(
        testDelay: Duration? = nil,
        executionObserver: (@Sendable (Bool) -> Void)? = nil
    ) {
        self.testDelay = testDelay
        self.executionObserver = executionObserver
    }

    func rank(
        query: String,
        files: [IndexedWorkspaceFile],
        recentFileURLs: [URL] = [],
        multiRoot: Bool = false,
        filesAreSortedByRelativePath: Bool = false,
        limit: Int = 100
    ) async -> [QuickOpenResult]? {
        if let testDelay {
            do {
                try await Task.sleep(for: testDelay)
            } catch {
                return nil
            }
        }
        guard !Task.isCancelled else { return nil }
        executionObserver?(Self.isRunningOnMainThread())
        let ranked = QuickOpenMatcher.rank(
            query: query,
            files: files,
            recentFileURLs: recentFileURLs,
            multiRoot: multiRoot,
            filesAreSortedByRelativePath: filesAreSortedByRelativePath,
            limit: limit
        )
        guard !Task.isCancelled else { return nil }
        return ranked
    }

    private nonisolated static func isRunningOnMainThread() -> Bool {
        Thread.isMainThread
    }
}

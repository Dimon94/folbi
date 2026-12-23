import Foundation

struct EditorNavigationTarget: Equatable, Sendable {
    let id: UUID
    let fileURL: URL
    let line: Int
    let column: Int
    let length: Int

    init(
        id: UUID = UUID(),
        fileURL: URL,
        line: Int,
        column: Int = 1,
        length: Int = 0
    ) {
        self.id = id
        self.fileURL = fileURL.standardizedFileURL
        self.line = max(1, line)
        self.column = max(1, column)
        self.length = max(0, length)
    }

    func utf16Range(in text: String) -> NSRange {
        let nsText = text as NSString
        let totalLength = nsText.length
        guard totalLength > 0 else {
            return NSRange(location: 0, length: 0)
        }

        var currentLine = 1
        var lineStart = 0

        while currentLine < line && lineStart < totalLength {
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

        let desiredLocation = lineStart + max(0, column - 1)
        let clampedLocation = min(desiredLocation, lineEnd)
        let maxAvailableLength = max(0, totalLength - clampedLocation)
        let clampedLength = min(length, maxAvailableLength)
        return NSRange(location: clampedLocation, length: clampedLength)
    }
}

struct ProjectSearchQuery: Equatable, Sendable {
    var text: String
    var isCaseSensitive: Bool
    var isWholeWord: Bool
    var isRegularExpression: Bool
    var includeGlob: String
    var excludeGlob: String
    var maxMatches: Int

    init(
        text: String,
        isCaseSensitive: Bool = false,
        isWholeWord: Bool = false,
        isRegularExpression: Bool = false,
        includeGlob: String = "",
        excludeGlob: String = "",
        maxMatches: Int = 5_000
    ) {
        self.text = text
        self.isCaseSensitive = isCaseSensitive
        self.isWholeWord = isWholeWord
        self.isRegularExpression = isRegularExpression
        self.includeGlob = includeGlob
        self.excludeGlob = excludeGlob
        self.maxMatches = max(1, maxMatches)
    }
}

struct ProjectSearchLineMatch: Equatable, Hashable, Identifiable, Sendable {
    let id: String
    let fileURL: URL
    let lineNumber: Int
    let column: Int
    let matchUTF16Length: Int
    let lineText: String
    let matchUTF16LocationInSnippet: Int
    let matchUTF16LengthInSnippet: Int
}

struct ProjectSearchFileGroup: Equatable, Identifiable, Sendable {
    let file: IndexedWorkspaceFile
    let matches: [ProjectSearchLineMatch]

    var id: URL { file.url }
}

enum ProjectSearchEvent: Equatable, Sendable {
    case fileMatches(ProjectSearchFileGroup)
    case completed(totalMatches: Int, searchedFileCount: Int, truncated: Bool)
    case invalidRegularExpression(String)
}

actor ProjectSearchActor {
    private let maxDocumentBytes: Int
    private let maxConcurrentReads: Int
    private let testDelay: Duration?

    init(
        maxDocumentBytes: Int = DocumentIO.maximumDocumentBytes,
        maxConcurrentReads: Int = min(8, max(2, ProcessInfo.processInfo.activeProcessorCount)),
        testDelay: Duration? = nil
    ) {
        self.maxDocumentBytes = maxDocumentBytes
        self.maxConcurrentReads = max(1, maxConcurrentReads)
        self.testDelay = testDelay
    }

    func search(
        query: ProjectSearchQuery,
        files: [IndexedWorkspaceFile]
    ) -> AsyncStream<ProjectSearchEvent> {
        let maxBytes = maxDocumentBytes
        let concurrency = maxConcurrentReads
        let delay = testDelay

        return AsyncStream { continuation in
            let producerTask = Task.detached(priority: .userInitiated) {
                guard !query.text.isEmpty else {
                    continuation.yield(.completed(totalMatches: 0, searchedFileCount: 0, truncated: false))
                    continuation.finish()
                    return
                }

                let matcher: SearchMatcher
                do {
                    matcher = try Self.compileMatcher(for: query)
                } catch {
                    continuation.yield(.invalidRegularExpression(error.localizedDescription))
                    continuation.finish()
                    return
                }

                let includeMatchers = Self.compileGlobs(query.includeGlob)
                let excludeMatchers = Self.compileGlobs(query.excludeGlob)

                let candidateFiles = files.filter { file in
                    guard file.fileSize <= maxBytes else { return false }
                    if !includeMatchers.isEmpty && !Self.matchesAnyGlob(includeMatchers, file: file) {
                        return false
                    }
                    if !excludeMatchers.isEmpty && Self.matchesAnyGlob(excludeMatchers, file: file) {
                        return false
                    }
                    return true
                }

                var totalMatches = 0
                var searchedFileCount = 0
                var truncated = false

                await withTaskGroup(of: ProjectSearchFileGroup?.self) { group in
                    var nextIndex = 0
                    let initialBatch = min(concurrency, candidateFiles.count)
                    for _ in 0..<initialBatch {
                        let file = candidateFiles[nextIndex]
                        nextIndex += 1
                        group.addTask {
                            if let delay {
                                try? await Task.sleep(for: delay)
                            }
                            guard !Task.isCancelled else { return nil }
                            return Self.searchFile(
                                file,
                                matcher: matcher,
                                maxDocumentBytes: maxBytes,
                                maxMatchesPerFile: query.maxMatches
                            )
                        }
                    }

                    while let result = await group.next() {
                        if Task.isCancelled {
                            group.cancelAll()
                            return
                        }
                        searchedFileCount += 1

                        if let fileGroup = result, !fileGroup.matches.isEmpty {
                            let remaining = query.maxMatches - totalMatches
                            if remaining <= 0 {
                                truncated = true
                                group.cancelAll()
                                break
                            }

                            if fileGroup.matches.count >= remaining {
                                let clippedMatches = Array(fileGroup.matches.prefix(remaining))
                                totalMatches += clippedMatches.count
                                truncated = fileGroup.matches.count > remaining || searchedFileCount < candidateFiles.count
                                continuation.yield(
                                    .fileMatches(
                                        ProjectSearchFileGroup(file: fileGroup.file, matches: clippedMatches)
                                    )
                                )
                                if totalMatches >= query.maxMatches {
                                    group.cancelAll()
                                    break
                                }
                            } else {
                                totalMatches += fileGroup.matches.count
                                continuation.yield(.fileMatches(fileGroup))
                            }
                        }

                        if nextIndex < candidateFiles.count && !Task.isCancelled && totalMatches < query.maxMatches {
                            let file = candidateFiles[nextIndex]
                            nextIndex += 1
                            group.addTask {
                                if let delay {
                                    try? await Task.sleep(for: delay)
                                }
                                guard !Task.isCancelled else { return nil }
                                return Self.searchFile(
                                    file,
                                    matcher: matcher,
                                    maxDocumentBytes: maxBytes,
                                    maxMatchesPerFile: query.maxMatches
                                )
                            }
                        }
                    }
                }

                if !Task.isCancelled {
                    continuation.yield(
                        .completed(
                            totalMatches: totalMatches,
                            searchedFileCount: searchedFileCount,
                            truncated: truncated
                        )
                    )
                }
                continuation.finish()
            }

            continuation.onTermination = { _ in
                producerTask.cancel()
            }
        }
    }

    private nonisolated static let binaryProbeByteCount = 8_192

    private enum SearchMatcher: Sendable {
        case literal(needle: String, options: NSString.CompareOptions, isWholeWord: Bool)
        case regex(NSRegularExpression)
    }

    private struct CompiledGlob: Sendable {
        let regex: NSRegularExpression
        let matchesPath: Bool
    }

    private nonisolated static func compileMatcher(for query: ProjectSearchQuery) throws -> SearchMatcher {
        if !query.isRegularExpression {
            var options: NSString.CompareOptions = [.literal]
            if !query.isCaseSensitive {
                options.insert(.caseInsensitive)
            }
            return .literal(needle: query.text, options: options, isWholeWord: query.isWholeWord)
        }
        return .regex(try compileRegex(for: query))
    }

    private nonisolated static func compileRegex(for query: ProjectSearchQuery) throws -> NSRegularExpression {
        var options: NSRegularExpression.Options = [.anchorsMatchLines]
        if !query.isCaseSensitive {
            options.insert(.caseInsensitive)
        }
        var pattern = query.isRegularExpression
            ? query.text
            : NSRegularExpression.escapedPattern(for: query.text)
        if query.isWholeWord {
            pattern = "(?<!\\w)(?:\(pattern))(?!\\w)"
        }
        return try NSRegularExpression(pattern: pattern, options: options)
    }

    private nonisolated static func compileGlobs(_ raw: String) -> [CompiledGlob] {
        let tokens = raw
            .split(whereSeparator: { $0 == "," || $0 == ";" })
            .map { $0.trimmingCharacters(in: .whitespacesAndNewlines) }
            .filter { !$0.isEmpty }

        return tokens.compactMap { token in
            let regexPattern = globToRegexPattern(token)
            guard let regex = try? NSRegularExpression(pattern: regexPattern, options: [.caseInsensitive]) else {
                return nil
            }
            return CompiledGlob(regex: regex, matchesPath: token.contains("/"))
        }
    }

    private nonisolated static func globToRegexPattern(_ glob: String) -> String {
        var result = "^"
        let chars = Array(glob)
        var index = 0
        while index < chars.count {
            let ch = chars[index]
            if ch == "*" {
                if index + 1 < chars.count && chars[index + 1] == "*" {
                    if index + 2 < chars.count && chars[index + 2] == "/" {
                        result += "(?:.*/)?"
                        index += 3
                        continue
                    }
                    result += ".*"
                    index += 2
                    continue
                }
                result += "[^/]*"
            } else if ch == "?" {
                result += "[^/]"
            } else {
                result += NSRegularExpression.escapedPattern(for: String(ch))
            }
            index += 1
        }
        result += "$"
        return result
    }

    private nonisolated static func matchesAnyGlob(_ matchers: [CompiledGlob], file: IndexedWorkspaceFile) -> Bool {
        for matcher in matchers {
            let target = matcher.matchesPath ? file.relativePath : file.fileName
            let range = NSRange(location: 0, length: (target as NSString).length)
            if matcher.regex.firstMatch(in: target, options: [], range: range) != nil {
                return true
            }
            if !matcher.matchesPath {
                let pathRange = NSRange(location: 0, length: (file.relativePath as NSString).length)
                if matcher.regex.firstMatch(in: file.relativePath, options: [], range: pathRange) != nil {
                    return true
                }
            }
        }
        return false
    }

    private struct LineCursor {
        let nsText: NSString
        let totalLength: Int
        var currentLineNumber = 1
        var scannedLocation = 0
        var cachedLineRange = NSRange(location: NSNotFound, length: 0)
        var cachedContentRange = NSRange(location: NSNotFound, length: 0)
        var cachedLineNumber = 0
        var cachedRawLine = ""

        mutating func lineInfo(for location: Int) -> (lineNumber: Int, contentRange: NSRange, rawLine: String) {
            if cachedLineRange.location != NSNotFound,
               location >= cachedLineRange.location,
               location < cachedLineRange.location + cachedLineRange.length {
                return (cachedLineNumber, cachedContentRange, cachedRawLine)
            }

            while scannedLocation < location {
                let ch = nsText.character(at: scannedLocation)
                if ch == 0x000A || ch == 0x0085 || ch == 0x2028 || ch == 0x2029 {
                    currentLineNumber += 1
                    scannedLocation += 1
                } else if ch == 0x000D {
                    currentLineNumber += 1
                    scannedLocation += 1
                    if scannedLocation < totalLength && nsText.character(at: scannedLocation) == 0x000A {
                        scannedLocation += 1
                    }
                } else {
                    scannedLocation += 1
                }
            }

            let lineRange = nsText.lineRange(for: NSRange(location: location, length: 0))
            let contentRange = ProjectSearchActor.trimmedContentRange(for: lineRange, in: nsText)
            let rawLine = nsText.substring(with: contentRange)

            cachedLineRange = lineRange
            cachedContentRange = contentRange
            cachedLineNumber = currentLineNumber
            cachedRawLine = rawLine

            return (currentLineNumber, contentRange, rawLine)
        }
    }

    private nonisolated static func trimmedContentRange(for lineRange: NSRange, in nsText: NSString) -> NSRange {
        var contentLength = lineRange.length
        while contentLength > 0 {
            let tailChar = nsText.character(at: lineRange.location + contentLength - 1)
            if tailChar == 0x000A || tailChar == 0x000D {
                contentLength -= 1
            } else {
                break
            }
        }
        return NSRange(location: lineRange.location, length: contentLength)
    }

    private nonisolated static func searchFile(
        _ file: IndexedWorkspaceFile,
        matcher: SearchMatcher,
        maxDocumentBytes: Int,
        maxMatchesPerFile: Int
    ) -> ProjectSearchFileGroup? {
        autoreleasepool {
            guard let values = try? file.url.resourceValues(
                forKeys: [.isRegularFileKey, .isSymbolicLinkKey, .fileSizeKey]
            ),
                  values.isSymbolicLink != true,
                  values.isRegularFile == true,
                  (values.fileSize ?? 0) <= maxDocumentBytes else {
                return nil
            }

            guard let data = try? Data(contentsOf: file.url, options: .mappedIfSafe),
                  data.count <= maxDocumentBytes,
                  !data.prefix(binaryProbeByteCount).contains(0),
                  let text = String(data: data, encoding: .utf8) else {
                return nil
            }

            let nsText = text as NSString
            let totalLength = nsText.length
            guard totalLength > 0 else { return nil }

            let matches: [ProjectSearchLineMatch]?
            switch matcher {
            case .literal(let needle, let options, let isWholeWord):
                matches = searchLiteral(
                    file: file,
                    nsText: nsText,
                    totalLength: totalLength,
                    needle: needle,
                    options: options,
                    isWholeWord: isWholeWord,
                    maxMatchesPerFile: maxMatchesPerFile
                )
            case .regex(let regex):
                matches = searchRegex(
                    file: file,
                    text: text,
                    nsText: nsText,
                    totalLength: totalLength,
                    regex: regex,
                    maxMatchesPerFile: maxMatchesPerFile
                )
            }

            guard let matches, !matches.isEmpty else { return nil }
            return ProjectSearchFileGroup(file: file, matches: matches)
        }
    }

    private nonisolated static func searchLiteral(
        file: IndexedWorkspaceFile,
        nsText: NSString,
        totalLength: Int,
        needle: String,
        options: NSString.CompareOptions,
        isWholeWord: Bool,
        maxMatchesPerFile: Int
    ) -> [ProjectSearchLineMatch]? {
        if needle.utf16.contains(where: { $0 == 0x000A || $0 == 0x000D }) {
            return nil
        }

        var matches: [ProjectSearchLineMatch] = []
        var lineCursor = LineCursor(nsText: nsText, totalLength: totalLength)
        var searchLocation = 0

        while searchLocation < totalLength {
            if Task.isCancelled {
                return nil
            }
            let searchRange = NSRange(location: searchLocation, length: totalLength - searchLocation)
            let matchRange = nsText.range(of: needle, options: options, range: searchRange)
            guard matchRange.location != NSNotFound else {
                break
            }
            guard matchRange.length > 0 else {
                searchLocation = matchRange.location + 1
                continue
            }

            if isWholeWord && !hasWordBoundaries(in: nsText, range: matchRange, totalLength: totalLength) {
                searchLocation = matchRange.location + 1
                continue
            }

            appendMatch(
                matchRange: matchRange,
                file: file,
                lineCursor: &lineCursor,
                into: &matches
            )
            if matches.count >= maxMatchesPerFile {
                break
            }
            searchLocation = matchRange.location + matchRange.length
        }

        return matches
    }

    private nonisolated static func searchRegex(
        file: IndexedWorkspaceFile,
        text: String,
        nsText: NSString,
        totalLength: Int,
        regex: NSRegularExpression,
        maxMatchesPerFile: Int
    ) -> [ProjectSearchLineMatch]? {
        var matches: [ProjectSearchLineMatch] = []
        var lineCursor = LineCursor(nsText: nsText, totalLength: totalLength)
        var recheckedUpTo = 0
        var wasCancelled = false

        func recheckLines(from startLocation: Int, through endLocation: Int, minMatchLocation: Int) {
            var lineLocation = startLocation
            while lineLocation < endLocation && lineLocation < totalLength {
                if Task.isCancelled {
                    wasCancelled = true
                    return
                }
                let lineRange = nsText.lineRange(for: NSRange(location: lineLocation, length: 0))
                let contentRange = trimmedContentRange(for: lineRange, in: nsText)
                if contentRange.length > 0 {
                    for lineMatch in regex.matches(in: text, options: [], range: contentRange) {
                        let range = lineMatch.range
                        guard range.length > 0, range.location >= minMatchLocation else { continue }
                        appendMatch(matchRange: range, file: file, lineCursor: &lineCursor, into: &matches)
                        if matches.count >= maxMatchesPerFile {
                            recheckedUpTo = max(recheckedUpTo, lineRange.location + lineRange.length)
                            return
                        }
                    }
                }
                lineLocation = lineRange.location + lineRange.length
                recheckedUpTo = max(recheckedUpTo, lineLocation)
            }
        }

        let fullRange = NSRange(location: 0, length: totalLength)
        regex.enumerateMatches(in: text, options: [], range: fullRange) { result, _, stop in
            if Task.isCancelled {
                wasCancelled = true
                stop.pointee = true
                return
            }
            guard let matchRange = result?.range, matchRange.length > 0 else { return }

            let matchEnd = matchRange.location + matchRange.length
            if matchRange.location < recheckedUpTo {
                if matchEnd <= recheckedUpTo { return }
                recheckLines(from: recheckedUpTo, through: matchEnd, minMatchLocation: recheckedUpTo)
                if wasCancelled || matches.count >= maxMatchesPerFile {
                    stop.pointee = true
                }
                return
            }

            if containsLineBreak(in: nsText, range: matchRange) {
                recheckLines(from: matchRange.location, through: matchEnd, minMatchLocation: matchRange.location)
                if wasCancelled || matches.count >= maxMatchesPerFile {
                    stop.pointee = true
                }
                return
            }

            appendMatch(matchRange: matchRange, file: file, lineCursor: &lineCursor, into: &matches)
            if matches.count >= maxMatchesPerFile {
                stop.pointee = true
            }
        }

        if wasCancelled || Task.isCancelled {
            return nil
        }
        return matches
    }

    private nonisolated static func appendMatch(
        matchRange: NSRange,
        file: IndexedWorkspaceFile,
        lineCursor: inout LineCursor,
        into matches: inout [ProjectSearchLineMatch]
    ) {
        let info = lineCursor.lineInfo(for: matchRange.location)
        let matchOffset = matchRange.location - info.contentRange.location
        let column = matchOffset + 1
        let snippet = buildSnippet(
            line: info.rawLine,
            matchOffset: matchOffset,
            matchLength: matchRange.length
        )
        matches.append(
            ProjectSearchLineMatch(
                id: "\(file.url.path):\(info.lineNumber):\(column):\(matches.count)",
                fileURL: file.url,
                lineNumber: info.lineNumber,
                column: column,
                matchUTF16Length: matchRange.length,
                lineText: snippet.text,
                matchUTF16LocationInSnippet: snippet.matchLocation,
                matchUTF16LengthInSnippet: snippet.matchLength
            )
        )
    }

    private nonisolated static func containsLineBreak(in nsText: NSString, range: NSRange) -> Bool {
        let end = range.location + range.length
        var index = range.location
        while index < end {
            let ch = nsText.character(at: index)
            if ch == 0x000A || ch == 0x000D {
                return true
            }
            index += 1
        }
        return false
    }

    private nonisolated static func hasWordBoundaries(
        in nsText: NSString,
        range: NSRange,
        totalLength: Int
    ) -> Bool {
        if isWordCharacterBefore(range.location, in: nsText) {
            return false
        }
        let endLocation = range.location + range.length
        if isWordCharacterAt(endLocation, in: nsText, totalLength: totalLength) {
            return false
        }
        return true
    }

    private nonisolated static func isWordCharacterBefore(_ index: Int, in nsText: NSString) -> Bool {
        guard index > 0 else { return false }
        let unit = nsText.character(at: index - 1)
        if unit < 0x80 {
            return isASCIIWordUnit(unit)
        }
        if UTF16.isTrailSurrogate(unit), index >= 2 {
            let lead = nsText.character(at: index - 2)
            if UTF16.isLeadSurrogate(lead) {
                let scalarValue = 0x10000 + ((UInt32(lead - 0xD800) << 10) | UInt32(unit - 0xDC00))
                if let scalar = Unicode.Scalar(scalarValue) {
                    return isUnicodeWordScalar(scalar)
                }
            }
        }
        if let scalar = Unicode.Scalar(unit) {
            return isUnicodeWordScalar(scalar)
        }
        return false
    }

    private nonisolated static func isWordCharacterAt(
        _ index: Int,
        in nsText: NSString,
        totalLength: Int
    ) -> Bool {
        guard index < totalLength else { return false }
        let unit = nsText.character(at: index)
        if unit < 0x80 {
            return isASCIIWordUnit(unit)
        }
        if UTF16.isLeadSurrogate(unit), index + 1 < totalLength {
            let trail = nsText.character(at: index + 1)
            if UTF16.isTrailSurrogate(trail) {
                let scalarValue = 0x10000 + ((UInt32(unit - 0xD800) << 10) | UInt32(trail - 0xDC00))
                if let scalar = Unicode.Scalar(scalarValue) {
                    return isUnicodeWordScalar(scalar)
                }
            }
        }
        if let scalar = Unicode.Scalar(unit) {
            return isUnicodeWordScalar(scalar)
        }
        return false
    }

    private nonisolated static func isASCIIWordUnit(_ unit: unichar) -> Bool {
        (unit >= 0x30 && unit <= 0x39)
            || (unit >= 0x41 && unit <= 0x5A)
            || (unit >= 0x61 && unit <= 0x7A)
            || unit == 0x5F
    }

    private nonisolated static func isUnicodeWordScalar(_ scalar: Unicode.Scalar) -> Bool {
        let props = scalar.properties
        if props.isAlphabetic || props.isJoinControl {
            return true
        }
        switch props.generalCategory {
        case .nonspacingMark, .spacingMark, .enclosingMark, .decimalNumber, .connectorPunctuation:
            return true
        default:
            return false
        }
    }

    private struct Snippet {
        let text: String
        let matchLocation: Int
        let matchLength: Int
    }

    private nonisolated static func buildSnippet(
        line: String,
        matchOffset: Int,
        matchLength: Int,
        maxSnippetUTF16Length: Int = 180
    ) -> Snippet {
        let nsLine = line as NSString
        var trimStart = 0
        while trimStart < nsLine.length {
            let ch = nsLine.character(at: trimStart)
            if ch == 0x0020 || ch == 0x0009 {
                trimStart += 1
            } else {
                break
            }
        }
        let adjustedOffset = max(0, matchOffset - trimStart)
        let trimmed = trimStart > 0 ? nsLine.substring(from: trimStart) : line
        let nsTrimmed = trimmed as NSString

        if nsTrimmed.length <= maxSnippetUTF16Length {
            let clampedLocation = min(adjustedOffset, nsTrimmed.length)
            let clampedLength = min(matchLength, max(0, nsTrimmed.length - clampedLocation))
            return Snippet(text: trimmed, matchLocation: clampedLocation, matchLength: clampedLength)
        }

        let leadingContext = 48
        let windowStart = max(0, min(adjustedOffset - leadingContext, nsTrimmed.length - maxSnippetUTF16Length))
        let windowLength = min(maxSnippetUTF16Length, nsTrimmed.length - windowStart)
        let safeRange = nsTrimmed.rangeOfComposedCharacterSequences(
            for: NSRange(location: windowStart, length: windowLength)
        )
        let prefix = safeRange.location > 0 ? "…" : ""
        let suffix = (safeRange.location + safeRange.length) < nsTrimmed.length ? "…" : ""
        let slice = nsTrimmed.substring(with: safeRange)
        let snippetText = prefix + slice + suffix
        let prefixLen = (prefix as NSString).length
        let matchLoc = max(0, adjustedOffset - safeRange.location) + prefixLen
        let clampedLoc = min(matchLoc, (snippetText as NSString).length)
        let clampedLen = min(matchLength, max(0, (snippetText as NSString).length - clampedLoc))
        return Snippet(text: snippetText, matchLocation: clampedLoc, matchLength: clampedLen)
    }
}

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

                let regex: NSRegularExpression
                do {
                    regex = try Self.compileRegex(for: query)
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
                                regex: regex,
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
                                truncated = fileGroup.matches.count > remaining || nextIndex < candidateFiles.count
                                continuation.yield(
                                    .fileMatches(
                                        ProjectSearchFileGroup(file: fileGroup.file, matches: clippedMatches)
                                    )
                                )
                                if totalMatches >= query.maxMatches {
                                    truncated = true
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
                                    regex: regex,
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

    private struct CompiledGlob: Sendable {
        let regex: NSRegularExpression
        let matchesPath: Bool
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

    private nonisolated static func searchFile(
        _ file: IndexedWorkspaceFile,
        regex: NSRegularExpression,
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
                  !data.contains(0),
                  let text = String(data: data, encoding: .utf8) else {
                return nil
            }

            let nsText = text as NSString
            let totalLength = nsText.length
            guard totalLength > 0 else { return nil }

            var matches: [ProjectSearchLineMatch] = []
            var lineNumber = 1
            var cursor = 0

            while cursor < totalLength {
                if Task.isCancelled {
                    return nil
                }
                let lineRange = nsText.lineRange(for: NSRange(location: cursor, length: 0))
                var contentLength = lineRange.length
                while contentLength > 0 {
                    let tailChar = nsText.character(at: lineRange.location + contentLength - 1)
                    if tailChar == 0x000A || tailChar == 0x000D {
                        contentLength -= 1
                    } else {
                        break
                    }
                }

                let contentRange = NSRange(location: lineRange.location, length: contentLength)
                if contentLength > 0 {
                    let lineMatches = regex.matches(in: text, options: [], range: contentRange)
                    for match in lineMatches {
                        guard match.range.length > 0 else { continue }
                        let column = (match.range.location - contentRange.location) + 1
                        let rawLine = nsText.substring(with: contentRange)
                        let snippet = buildSnippet(
                            line: rawLine,
                            matchOffset: match.range.location - contentRange.location,
                            matchLength: match.range.length
                        )
                        matches.append(
                            ProjectSearchLineMatch(
                                id: "\(file.url.path):\(lineNumber):\(column):\(matches.count)",
                                fileURL: file.url,
                                lineNumber: lineNumber,
                                column: column,
                                matchUTF16Length: match.range.length,
                                lineText: snippet.text,
                                matchUTF16LocationInSnippet: snippet.matchLocation,
                                matchUTF16LengthInSnippet: snippet.matchLength
                            )
                        )
                        if matches.count >= maxMatchesPerFile {
                            return ProjectSearchFileGroup(file: file, matches: matches)
                        }
                    }
                }

                cursor = lineRange.location + lineRange.length
                lineNumber += 1
            }

            return matches.isEmpty ? nil : ProjectSearchFileGroup(file: file, matches: matches)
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

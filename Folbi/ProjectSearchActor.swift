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
    let fingerprint: FileFingerprint?

    var id: URL { file.url }

    init(
        file: IndexedWorkspaceFile,
        matches: [ProjectSearchLineMatch],
        fingerprint: FileFingerprint? = nil
    ) {
        self.file = file
        self.matches = matches
        self.fingerprint = fingerprint
    }
}

enum ProjectSearchEvent: Equatable, Sendable {
    case fileMatches(ProjectSearchFileGroup)
    case completed(totalMatches: Int, searchedFileCount: Int, truncated: Bool)
    case invalidRegularExpression(String)
}

enum ProjectReplaceScope: Equatable, Sendable {
    case allFiles([IndexedWorkspaceFile])
    case singleFile(IndexedWorkspaceFile)
    case singleMatch(file: IndexedWorkspaceFile, match: ProjectSearchLineMatch)
}

enum ProjectReplaceSkipReason: Equatable, Sendable {
    case externalConflict(ExternalDocumentState)
    case openTabHasExternalIssue(ExternalDocumentState)
    case fileTooLarge
    case binaryOrNonUTF8
    case notRegularFile
    case ioError(String)

    var displayMessage: String {
        switch self {
        case .externalConflict(let state):
            switch state {
            case .modifiedOnDisk:
                return "文件在磁盘上已被修改"
            case .deletedOrMoved:
                return "文件已被删除或移动"
            case .unreadableOnDisk(let reason):
                return reason
            case .synced:
                return "文件状态冲突"
            }
        case .openTabHasExternalIssue(let state):
            switch state {
            case .modifiedOnDisk:
                return "打开的标签页存在未解决的外部修改"
            case .deletedOrMoved:
                return "打开的标签页对应的磁盘文件已被删除或移动"
            case .unreadableOnDisk(let reason):
                return reason
            case .synced:
                return "标签页存在外部状态冲突"
            }
        case .fileTooLarge:
            return "替换后超过 5 MiB 上限"
        case .binaryOrNonUTF8:
            return "非 UTF-8 或二进制文件"
        case .notRegularFile:
            return "非常规文件或符号链接"
        case .ioError(let message):
            return message
        }
    }
}

struct ProjectReplaceSkippedFile: Equatable, Identifiable, Sendable {
    let fileURL: URL
    let relativePath: String
    let reason: ProjectReplaceSkipReason

    var id: URL { fileURL }
}

struct ProjectReplaceSummary: Equatable, Sendable {
    let replacedMatchCount: Int
    let modifiedFileCount: Int
    let modifiedOpenTabCount: Int
    let modifiedClosedFileCount: Int
    let skippedFiles: [ProjectReplaceSkippedFile]
    let regexError: String?

    var hasSkippedFiles: Bool {
        !skippedFiles.isEmpty
    }
}

struct ClosedFileReplaceOutcome: Equatable, Sendable {
    let replacedMatchCount: Int
    let modifiedFileCount: Int
    let skippedFiles: [ProjectReplaceSkippedFile]
    let regexError: String?
}

actor ProjectSearchActor {
    private let maxDocumentBytes: Int
    private let maxConcurrentReads: Int
    private let maxConcurrentWrites: Int
    private let testDelay: Duration?

    init(
        maxDocumentBytes: Int = DocumentIO.maximumDocumentBytes,
        maxConcurrentReads: Int = min(8, max(2, ProcessInfo.processInfo.activeProcessorCount)),
        maxConcurrentWrites: Int = min(4, max(2, ProcessInfo.processInfo.activeProcessorCount)),
        testDelay: Duration? = nil
    ) {
        self.maxDocumentBytes = maxDocumentBytes
        self.maxConcurrentReads = max(1, maxConcurrentReads)
        self.maxConcurrentWrites = max(1, maxConcurrentWrites)
        self.testDelay = testDelay
    }

    func search(
        query: ProjectSearchQuery,
        files: [IndexedWorkspaceFile],
        openTabBuffers: [URL: String] = [:]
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

                let candidateFiles = Self.filterFiles(
                    files,
                    query: query,
                    maxDocumentBytes: maxBytes,
                    openTabURLs: Set(openTabBuffers.keys)
                )

                var totalMatches = 0
                var searchedFileCount = 0
                var truncated = false

                await withTaskGroup(of: ProjectSearchFileGroup?.self) { group in
                    var nextIndex = 0
                    let initialBatch = min(concurrency, candidateFiles.count)
                    for _ in 0..<initialBatch {
                        let file = candidateFiles[nextIndex]
                        nextIndex += 1
                        let openBuffer = openTabBuffers[file.url]
                        group.addTask {
                            if let delay {
                                try? await Task.sleep(for: delay)
                            }
                            guard !Task.isCancelled else { return nil }
                            return Self.searchFile(
                                file,
                                openBuffer: openBuffer,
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
                                truncated = fileGroup.matches.count > remaining || searchedFileCount < candidateFiles.count
                                continuation.yield(
                                    .fileMatches(
                                        ProjectSearchFileGroup(
                                            file: fileGroup.file,
                                            matches: clippedMatches,
                                            fingerprint: fileGroup.fingerprint
                                        )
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
                            let openBuffer = openTabBuffers[file.url]
                            group.addTask {
                                if let delay {
                                    try? await Task.sleep(for: delay)
                                }
                                guard !Task.isCancelled else { return nil }
                                return Self.searchFile(
                                    file,
                                    openBuffer: openBuffer,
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

    private enum SingleClosedFileReplaceResult: Sendable {
        case modified(matchCount: Int)
        case unchanged
        case ignored
        case skipped(ProjectReplaceSkippedFile)
    }

    func replaceClosedFiles(
        query: ProjectSearchQuery,
        replacement: String,
        files: [IndexedWorkspaceFile],
        expectedFingerprints: [URL: FileFingerprint] = [:],
        targetMatch: ProjectSearchLineMatch? = nil,
        documentIO: DocumentIOActor = DocumentIOActor()
    ) async -> ClosedFileReplaceOutcome {
        guard !query.text.isEmpty else {
            return ClosedFileReplaceOutcome(
                replacedMatchCount: 0,
                modifiedFileCount: 0,
                skippedFiles: [],
                regexError: nil
            )
        }

        let regex: NSRegularExpression
        do {
            regex = try Self.compileRegex(for: query)
        } catch {
            return ClosedFileReplaceOutcome(
                replacedMatchCount: 0,
                modifiedFileCount: 0,
                skippedFiles: [],
                regexError: error.localizedDescription
            )
        }

        let candidateFiles: [IndexedWorkspaceFile]
        if let targetMatch {
            candidateFiles = files.filter { $0.url == targetMatch.fileURL }
        } else {
            candidateFiles = Self.filterFiles(files, query: query, maxDocumentBytes: maxDocumentBytes)
        }

        let maxBytes = maxDocumentBytes
        let concurrency = maxConcurrentWrites
        let delay = testDelay

        var replacedMatchCount = 0
        var modifiedFileCount = 0
        var skippedFiles: [ProjectReplaceSkippedFile] = []

        await withTaskGroup(of: SingleClosedFileReplaceResult.self) { group in
            var nextIndex = 0
            let initialBatch = min(concurrency, candidateFiles.count)
            for _ in 0..<initialBatch {
                let file = candidateFiles[nextIndex]
                nextIndex += 1
                let expectedFingerprint = expectedFingerprints[file.url]
                group.addTask {
                    if let delay {
                        try? await Task.sleep(for: delay)
                    }
                    guard !Task.isCancelled else { return .ignored }
                    return await Self.replaceClosedFile(
                        file,
                        query: query,
                        regex: regex,
                        replacement: replacement,
                        expectedFingerprint: expectedFingerprint,
                        targetMatch: targetMatch,
                        maxDocumentBytes: maxBytes,
                        documentIO: documentIO
                    )
                }
            }

            while let result = await group.next() {
                switch result {
                case .modified(let count):
                    replacedMatchCount += count
                    modifiedFileCount += 1
                case .skipped(let skipped):
                    skippedFiles.append(skipped)
                case .unchanged, .ignored:
                    break
                }

                if nextIndex < candidateFiles.count && !Task.isCancelled {
                    let file = candidateFiles[nextIndex]
                    nextIndex += 1
                    let expectedFingerprint = expectedFingerprints[file.url]
                    group.addTask {
                        if let delay {
                            try? await Task.sleep(for: delay)
                        }
                        guard !Task.isCancelled else { return .ignored }
                        return await Self.replaceClosedFile(
                            file,
                            query: query,
                            regex: regex,
                            replacement: replacement,
                            expectedFingerprint: expectedFingerprint,
                            targetMatch: targetMatch,
                            maxDocumentBytes: maxBytes,
                            documentIO: documentIO
                        )
                    }
                }
            }
        }

        skippedFiles.sort { $0.relativePath.localizedStandardCompare($1.relativePath) == .orderedAscending }
        return ClosedFileReplaceOutcome(
            replacedMatchCount: replacedMatchCount,
            modifiedFileCount: modifiedFileCount,
            skippedFiles: skippedFiles,
            regexError: nil
        )
    }

    private struct CompiledGlob: Sendable {
        let regex: NSRegularExpression
        let matchesPath: Bool
    }

    nonisolated static func compileRegex(for query: ProjectSearchQuery) throws -> NSRegularExpression {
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

    nonisolated static func filterFiles(
        _ files: [IndexedWorkspaceFile],
        query: ProjectSearchQuery,
        maxDocumentBytes: Int = DocumentIO.maximumDocumentBytes,
        openTabURLs: Set<URL> = []
    ) -> [IndexedWorkspaceFile] {
        let includeMatchers = compileGlobs(query.includeGlob)
        let excludeMatchers = compileGlobs(query.excludeGlob)

        return files.filter { file in
            if !openTabURLs.contains(file.url), file.fileSize > maxDocumentBytes {
                return false
            }
            if !includeMatchers.isEmpty && !matchesAnyGlob(includeMatchers, file: file) {
                return false
            }
            if !excludeMatchers.isEmpty && matchesAnyGlob(excludeMatchers, file: file) {
                return false
            }
            return true
        }
    }

    nonisolated static func replacementText(
        for match: NSTextCheckingResult,
        in text: String,
        regex: NSRegularExpression,
        replacement: String,
        isRegularExpression: Bool
    ) -> String {
        if isRegularExpression {
            return regex.replacementString(for: match, in: text, offset: 0, template: replacement)
        }
        return replacement
    }

    nonisolated static func previewReplacement(
        for match: ProjectSearchLineMatch,
        query: ProjectSearchQuery,
        replacement: String,
        compiledRegex: NSRegularExpression? = nil
    ) -> String? {
        guard !query.text.isEmpty else { return nil }
        guard query.isRegularExpression else { return replacement }
        let regex: NSRegularExpression
        if let compiledRegex {
            regex = compiledRegex
        } else if let freshlyCompiled = try? compileRegex(for: query) {
            regex = freshlyCompiled
        } else {
            return nil
        }

        let nsLine = match.lineText as NSString
        let range = NSRange(
            location: match.matchUTF16LocationInSnippet,
            length: match.matchUTF16LengthInSnippet
        )
        guard range.location >= 0, range.location + range.length <= nsLine.length else {
            return replacement
        }
        if let result = regex.firstMatch(in: match.lineText, options: [], range: range) {
            return regex.replacementString(for: result, in: match.lineText, offset: 0, template: replacement)
        }
        return replacement
    }

    nonisolated static func replaceInText(
        _ text: String,
        query: ProjectSearchQuery,
        regex: NSRegularExpression,
        replacement: String,
        targetMatch: ProjectSearchLineMatch? = nil
    ) -> (text: String, replacedCount: Int) {
        let nsText = text as NSString
        let totalLength = nsText.length
        guard totalLength > 0 else { return (text, 0) }

        var pendingReplacements: [(range: NSRange, value: String)] = []
        var lineNumber = 1
        var cursor = 0

        while cursor < totalLength {
            let lineRange = nsText.lineRange(for: NSRange(location: cursor, length: 0))
            if let targetMatch, lineNumber > targetMatch.lineNumber {
                break
            }

            if targetMatch == nil || targetMatch?.lineNumber == lineNumber {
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
                        if let targetMatch {
                            let column = (match.range.location - contentRange.location) + 1
                            guard column == targetMatch.column,
                                  match.range.length == targetMatch.matchUTF16Length else {
                                continue
                            }
                            let value = replacementText(
                                for: match,
                                in: text,
                                regex: regex,
                                replacement: replacement,
                                isRegularExpression: query.isRegularExpression
                            )
                            pendingReplacements.append((match.range, value))
                            break
                        } else {
                            let value = replacementText(
                                for: match,
                                in: text,
                                regex: regex,
                                replacement: replacement,
                                isRegularExpression: query.isRegularExpression
                            )
                            pendingReplacements.append((match.range, value))
                        }
                    }
                }
            }

            cursor = lineRange.location + lineRange.length
            lineNumber += 1
        }

        guard !pendingReplacements.isEmpty else {
            return (text, 0)
        }

        let mutable = NSMutableString(string: text)
        for item in pendingReplacements.reversed() {
            mutable.replaceCharacters(in: item.range, with: item.value)
        }
        return (mutable as String, pendingReplacements.count)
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

    private nonisolated static func replaceClosedFile(
        _ file: IndexedWorkspaceFile,
        query: ProjectSearchQuery,
        regex: NSRegularExpression,
        replacement: String,
        expectedFingerprint: FileFingerprint?,
        targetMatch: ProjectSearchLineMatch?,
        maxDocumentBytes: Int,
        documentIO: DocumentIOActor
    ) async -> SingleClosedFileReplaceResult {
        var freshURL = file.url
        freshURL.removeAllCachedResourceValues()

        let values: URLResourceValues
        do {
            values = try freshURL.resourceValues(forKeys: [.isRegularFileKey, .isSymbolicLinkKey, .fileSizeKey])
        } catch {
            if expectedFingerprint != nil {
                let externalState = DocumentIO.classifyExternalError(error)
                return .skipped(
                    ProjectReplaceSkippedFile(
                        fileURL: file.url,
                        relativePath: file.relativePath,
                        reason: .externalConflict(externalState)
                    )
                )
            }
            return .ignored
        }

        guard values.isSymbolicLink != true, values.isRegularFile == true else {
            return .ignored
        }
        guard (values.fileSize ?? 0) <= maxDocumentBytes else {
            return .ignored
        }

        let currentFingerprint: FileFingerprint
        do {
            currentFingerprint = try FileFingerprint(url: file.url)
        } catch {
            let externalState = DocumentIO.classifyExternalError(error)
            return .skipped(
                ProjectReplaceSkippedFile(
                    fileURL: file.url,
                    relativePath: file.relativePath,
                    reason: .externalConflict(externalState)
                )
            )
        }

        if let expectedFingerprint, currentFingerprint != expectedFingerprint {
            return .skipped(
                ProjectReplaceSkippedFile(
                    fileURL: file.url,
                    relativePath: file.relativePath,
                    reason: .externalConflict(.modifiedOnDisk)
                )
            )
        }

        let text: String
        do {
            text = try DocumentIO.readUTF8Text(at: file.url, maximumBytes: maxDocumentBytes)
        } catch let error as FolbiError {
            switch error {
            case .fileTooLarge, .notRegularFile, .notUTF8:
                return .ignored
            default:
                return .skipped(
                    ProjectReplaceSkippedFile(
                        fileURL: file.url,
                        relativePath: file.relativePath,
                        reason: .ioError(error.localizedDescription)
                    )
                )
            }
        } catch {
            let externalState = DocumentIO.classifyExternalError(error)
            return .skipped(
                ProjectReplaceSkippedFile(
                    fileURL: file.url,
                    relativePath: file.relativePath,
                    reason: .externalConflict(externalState)
                )
            )
        }

        guard !text.utf8.contains(0) else {
            return .ignored
        }

        let replaced = replaceInText(
            text,
            query: query,
            regex: regex,
            replacement: replacement,
            targetMatch: targetMatch
        )
        guard replaced.replacedCount > 0, replaced.text != text else {
            return .unchanged
        }
        guard replaced.text.utf8.count <= maxDocumentBytes else {
            return .skipped(
                ProjectReplaceSkippedFile(
                    fileURL: file.url,
                    relativePath: file.relativePath,
                    reason: .fileTooLarge
                )
            )
        }

        do {
            let writeResult = try await documentIO.writeIfUnchanged(
                text: replaced.text,
                to: file.url,
                expectedFingerprint: expectedFingerprint ?? currentFingerprint
            )
            switch writeResult {
            case .written:
                return .modified(matchCount: replaced.replacedCount)
            case .conflict(let externalState):
                return .skipped(
                    ProjectReplaceSkippedFile(
                        fileURL: file.url,
                        relativePath: file.relativePath,
                        reason: .externalConflict(externalState)
                    )
                )
            }
        } catch {
            return .skipped(
                ProjectReplaceSkippedFile(
                    fileURL: file.url,
                    relativePath: file.relativePath,
                    reason: .ioError(error.localizedDescription)
                )
            )
        }
    }

    private nonisolated static func searchFile(
        _ file: IndexedWorkspaceFile,
        openBuffer: String?,
        regex: NSRegularExpression,
        maxDocumentBytes: Int,
        maxMatchesPerFile: Int
    ) -> ProjectSearchFileGroup? {
        autoreleasepool {
            let text: String
            let fingerprint: FileFingerprint?

            if let openBuffer {
                guard openBuffer.utf8.count <= maxDocumentBytes,
                      !openBuffer.utf8.contains(0) else {
                    return nil
                }
                text = openBuffer
                fingerprint = nil
            } else {
                guard let values = try? file.url.resourceValues(
                    forKeys: [.isRegularFileKey, .isSymbolicLinkKey, .fileSizeKey]
                ),
                      values.isSymbolicLink != true,
                      values.isRegularFile == true,
                      (values.fileSize ?? 0) <= maxDocumentBytes else {
                    return nil
                }

                let diskFingerprint = try? FileFingerprint(url: file.url)
                guard let data = try? Data(contentsOf: file.url, options: .mappedIfSafe),
                      data.count <= maxDocumentBytes,
                      !data.contains(0),
                      let decoded = String(data: data, encoding: .utf8) else {
                    return nil
                }
                text = decoded
                fingerprint = diskFingerprint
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
                            return ProjectSearchFileGroup(
                                file: file,
                                matches: matches,
                                fingerprint: fingerprint
                            )
                        }
                    }
                }

                cursor = lineRange.location + lineRange.length
                lineNumber += 1
            }

            return matches.isEmpty
                ? nil
                : ProjectSearchFileGroup(file: file, matches: matches, fingerprint: fingerprint)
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

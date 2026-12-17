import Foundation

extension ChatMessage {
    var attributedText: AttributedString { MessageMarkdown.render(text) }
}

enum MessageMarkdown {
    static func render(_ text: String) -> AttributedString {
        let parsed = parse(text)
        var body = AttributedString()
        for (link, _, range) in parsed.runs[\.link, \.presentationIntent] {
            let span = parsed[range]
            if let link, let file = MessageLocalFile.localURL(link) {
                var label = AttributedString(span)
                let title = String(span.characters)
                if title.hasPrefix("/") || title.hasPrefix("file://") || title.isEmpty {
                    label = AttributedString(file.lastPathComponent, attributes: span.runs.first?.attributes ?? AttributeContainer())
                } else if !title.contains(file.lastPathComponent) {
                    label += AttributedString("（\(file.lastPathComponent)）", attributes: span.runs.last?.attributes ?? AttributeContainer())
                }
                label.link = file
                body += label
            } else {
                for run in span.runs {
                    let piece = parsed[run.range]
                    if link == nil, run.inlinePresentationIntent?.contains(.code) == true,
                       let file = MessageLocalFile.codePath(String(piece.characters)) {
                        var label = AttributedString(file.lastPathComponent, attributes: run.attributes)
                        label.link = file
                        body += label
                    } else {
                        body += AttributedString(piece)
                    }
                }
            }
        }
        return body
    }

    private static let fences = try! NSRegularExpression(pattern: #"(?m)^ {0,3}(`{3,}|~{3,})([^\r\n]*)"#)

    private static func parse(_ source: String) -> AttributedString {
        var markdown = ""
        var start = source.startIndex
        var openFence: Substring?
        var fenceStart = start
        // Pass fenced code through verbatim, including examples of Markdown links.
        for match in fences.matches(in: source, range: NSRange(source.startIndex..., in: source)) {
            guard let line = Range(match.range, in: source),
                  let marker = Range(match.range(at: 1), in: source) else { continue }
            let fence = source[marker]
            let info = source[marker.upperBound..<line.upperBound]
            if let opener = openFence {
                guard fence.first == opener.first, fence.count >= opener.count,
                      info.allSatisfy(\.isWhitespace) else { continue }
                markdown += source[fenceStart..<line.upperBound]
                start = line.upperBound
                openFence = nil
            } else if fence.first != "`" || !info.contains("`") {
                markdown += MessageLocalFile.normalizeDestinations(in: String(source[start..<line.lowerBound]))
                fenceStart = line.lowerBound
                openFence = fence
            }
        }
        if openFence == nil { markdown += MessageLocalFile.normalizeDestinations(in: String(source[start...])) }
        // Preserve the incoming tail if a stream ends midway through a fenced block.
        var parsed = (try? AttributedString(markdown: markdown, options: .init(interpretedSyntax: .full)))
            ?? AttributedString(markdown)
        if parsed.characters.isEmpty { parsed = AttributedString(markdown) }
        if openFence != nil {
            var tail = AttributedString(String(source[fenceStart...]))
            tail.presentationIntent = PresentationIntent(.codeBlock(languageHint: nil), identity: -1)
            parsed += tail
        }
        return parsed
    }
}

struct MessageLocalFile {
    let name: String
    let url: URL

    // Skip Markdown code spans and find the start of local link destinations.
    private static let destinations = try! NSRegularExpression(
        pattern: #"(?s)(?<![\\`])(`+)(?!`).*?(?<!`)\1(?!`)|(?<!\\)\]\([ \t]*(?=<?(?:file://(?:localhost)?/|/(?!/)))"#)
    private static let trailingTitle = #"[ \t]+(?:"[^"]*"|'[^']*'|\([^()]*\))[ \t]*$"#

    static func normalizeDestinations(in text: String) -> String {
        guard text.contains("](") else { return text }
        let result = NSMutableString(string: text)
        for match in destinations.matches(in: text, range: NSRange(text.startIndex..., in: text)).reversed() {
            guard match.range(at: 1).location == NSNotFound, let prefix = Range(match.range, in: text),
                  let range = destinationRange(in: text, from: prefix.upperBound) else { continue }
            let raw = text[range]
            let destination = (raw.first == "<" ? raw.dropFirst().dropLast() : raw)
                .replacingOccurrences(of: #"\("#, with: "(").replacingOccurrences(of: #"\)"#, with: ")")
            guard let file = markdownURL(destination) else { continue }
            // Angle brackets protect parentheses in filenames. The URL encodes spaces and Unicode.
            result.replaceCharacters(in: NSRange(range, in: text), with: "<\(file.absoluteString)>")
        }
        return result as String
    }

    private static func destinationRange(in text: String, from start: String.Index) -> Range<String.Index>? {
        let line = text[start...].prefix { !$0.isNewline }
        if line.first == "<" {
            guard let end = line.firstIndex(of: ">") else { return nil }
            return start..<text.index(after: end)
        }

        var depth = 0
        var escaped = false
        for index in line.indices {
            let ch = text[index]
            if !escaped {
                if ch == "(" { depth += 1 }
                if ch == ")" {
                    if depth == 0 {
                        let target = text[start..<index]
                        let end = target.range(of: trailingTitle, options: .regularExpression)?.lowerBound ?? index
                        return start..<end
                    }
                    depth -= 1
                }
            }
            escaped = !escaped && ch == "\\"
        }
        return nil
    }

    static func localURL(_ link: URL) -> URL? {
        guard link.isFileURL, link.host.map({ $0.isEmpty || $0.lowercased() == "localhost" }) ?? true,
              link.path.hasPrefix("/") else { return nil }
        return URL(fileURLWithPath: link.path).standardizedFileURL
    }

    private static func markdownURL(_ link: String) -> URL? {
        let target: Substring
        if link.hasPrefix("file:///") { target = link.dropFirst("file://".count) }
        else if link.hasPrefix("file://localhost/") { target = link.dropFirst("file://localhost".count) }
        else if link.hasPrefix("/"), !link.hasPrefix("//") { target = link[...] }
        else { return nil }

        let path = String(target.prefix { $0 != "#" && $0 != "?" })
        guard path.count > 1 else { return nil }
        return URL(fileURLWithPath: path.removingPercentEncoding ?? path).standardizedFileURL
    }

    static func codePath(_ text: String) -> URL? {
        guard text.hasPrefix("/"), !text.hasPrefix("//"), !text.contains("\n"), !text.hasSuffix("/") else { return nil }
        let file = URL(fileURLWithPath: text).standardizedFileURL
        var directory: ObjCBool = false
        if FileManager.default.fileExists(atPath: file.path, isDirectory: &directory) {
            return directory.boolValue ? nil : file
        }
        return file.pathExtension.isEmpty || file.pathExtension.contains(where: \.isWhitespace) ? nil : file
    }

    static func isRegularFile(_ file: URL) -> Bool {
        (try? file.resourceValues(forKeys: [.isRegularFileKey]).isRegularFile) == true
    }
}

extension PatosProject {
    func materialArtifacts(antigravitySessions: URL) -> [ProjectArtifact] {
        let sessions = antigravitySessions.resolvingSymlinksInPath().standardizedFileURL
        let root = sessions.pathComponents
        var byFile = Dictionary(artifacts.map { ($0.id, $0) }, uniquingKeysWith: { newest, _ in newest })
        var turnID: UUID?
        for message in messages {
            if message.kind == .user { turnID = message.id }
            guard let turnID, message.provider == .antigravity,
                  message.kind == .worker || message.kind == .answer else { continue }
            for link in message.attributedText.runs.compactMap(\.link) where link.isFileURL {
                let file = link.resolvingSymlinksInPath().standardizedFileURL
                let path = file.pathComponents
                guard path.count > root.count + 1, path.starts(with: root),
                      UUID(uuidString: path[root.count]) != nil,
                      (try? file.resourceValues(forKeys: [.isRegularFileKey]).isRegularFile) == true else { continue }
                let artifact = ProjectArtifact(workspace: sessions.appendingPathComponent(path[root.count], isDirectory: true),
                                               relativePath: path.dropFirst(root.count + 1).joined(separator: "/"),
                                               turnID: turnID, date: message.date)
                if let previous = byFile[artifact.id], previous.date >= artifact.date { continue }
                byFile[artifact.id] = artifact
            }
        }
        return byFile.values.sorted {
            $0.date == $1.date ? $0.relativePath < $1.relativePath : $0.date > $1.date
        }
    }
}

// Records workspace changes without reading contents or interpreting the Agent's answer.
struct WorkspaceSnapshot: Sendable {
    private struct FileStamp: Equatable, Sendable {
        let modified: Date?
        let created: Date?
        let size: Int?
    }

    let root: URL
    private let files: [String: FileStamp]
    private let complete: Bool

    init(_ directory: URL, entryLimit: Int = 20_000) {
        root = directory.resolvingSymlinksInPath().standardizedFileURL
        let rootPath = root.pathComponents
        var files: [String: FileStamp] = [:]
        var complete = true
        let keys: Set<URLResourceKey> = [.isDirectoryKey, .isRegularFileKey, .isSymbolicLinkKey,
                                         .contentModificationDateKey, .creationDateKey, .fileSizeKey]
        let ignoredDirectories: Set<String> = ["node_modules", "__pycache__"]
        if let entries = FileManager.default.enumerator(at: root, includingPropertiesForKeys: Array(keys),
                options: [.skipsHiddenFiles], errorHandler: { _, _ in complete = false; return true }) {
            for (offset, entry) in entries.enumerated() {
                guard offset < entryLimit else { complete = false; break }
                guard let file = entry as? URL, let values = try? file.resourceValues(forKeys: keys) else {
                    complete = false
                    continue
                }
                if values.isSymbolicLink == true || (values.isDirectory == true && ignoredDirectories.contains(file.lastPathComponent)) {
                    entries.skipDescendants()
                    continue
                }
                guard values.isRegularFile == true else { continue }
                let path = file.resolvingSymlinksInPath().standardizedFileURL.pathComponents
                guard path.count > rootPath.count, path.starts(with: rootPath) else {
                    complete = false
                    continue
                }
                let relativePath = path.dropFirst(rootPath.count).joined(separator: "/")
                files[relativePath] = FileStamp(modified: values.contentModificationDate, created: values.creationDate,
                                                size: values.fileSize)
            }
        } else {
            complete = false
        }
        self.files = files
        self.complete = complete
    }

    func changes(since before: WorkspaceSnapshot) -> [String] {
        guard before.root == root else { return [] }
        return files.keys.filter { path in
            if let previous = before.files[path] { return files[path] != previous }
            return before.complete
        }.sorted()
    }
}

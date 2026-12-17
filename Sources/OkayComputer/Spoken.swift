import Foundation

/// Turns what Codex writes into what should be heard. Markers for Codex's own screen, code, links, paths
/// and IDs are dropped or shortened; everything else is kept.
enum Spoken {
    /// Takes the finished sentences off the front of `text`, which may still be arriving. Nothing is taken
    /// from inside a marker, code or a link, because its end may not be here yet.
    static func takeSentences(from text: inout String) -> [String] {
        var sentences: [String] = [], start = text.startIndex, search = text.startIndex
        while let end = text.range(of: #"[.!?:]["”)]?\s+|\n+"#, options: .regularExpression, range: search..<text.endIndex) {
            search = end.upperBound
            let piece = String(text[start..<end.upperBound])
            if isOpen(piece) { continue }
            sentences.append(clean(piece))
            start = end.upperBound
        }
        text.removeSubrange(..<start)
        return sentences.filter { !$0.isEmpty }
    }

    private static func isOpen(_ text: String) -> Bool {
        if text.components(separatedBy: "`").count % 2 == 0 { return true }
        let unfinished = [
            #":{2,}[\w-]+(\[[^\]]*\]?)?(\{("[^"]*"|[^}"])*("[^"]*)?)$"#,  // ::marker{title="…
            #"\[[^\]]*$"#, #"\]\([^)]*$"#, #"<[A-Za-z/][^>]*$"#, "\u{E200}[^\u{E201}]*$", "【[^】]*$",
            #"<([a-z]+[-_][\w-]*)\b[^>]*>(?![\s\S]*</\1>)"#,
        ]
        return unfinished.contains { text.range(of: $0, options: .regularExpression) != nil }
    }

    static func clean(_ text: String) -> String {
        var text = text
        func drop(_ pattern: String, _ replacement: String = " ") {
            text = text.replacingOccurrences(of: pattern, with: replacement, options: .regularExpression)
        }
        drop(#"```[\s\S]*?(```|$)"#)
        drop(#":{2,}[A-Za-z][\w-]*(\[[^\]]*\])?(\{("[^"]*"|[^}"])*(\}|$))?"#)
        drop(#"<([a-z]+[-_][\w-]*)\b[^>]*>[\s\S]*?(</\1>|$)"#)
        drop(#"</?[A-Za-z][^>]*(>|$)"#)
        drop("\u{E200}[^\u{E201}]*(\u{E201}|$)")
        drop("【[^】]*(】|$)")
        drop(#"!\[[^\]]*\]\([^)]*\)"#)
        drop(#"\[([^\]]*)\]\([^)]*(\)|$)"#, "$1")
        drop(#"(https?://|www\.)[^\s<>"]*[^\s<>".,;:!?)]"#, "a link")
        drop(#"\b(\w+:)?[0-9a-fA-F]{8}(-[0-9a-fA-F]{4}){3}-[0-9a-fA-F]{12}\b"#)  // IDs
        drop(#"\b(?=[a-f]*[0-9])(?=[0-9]*[a-f])[0-9a-f]{12,}\b"#)
        // A path is heard as the name at its end: "Speaker.swift", not every folder on the way.
        let name = #"[\w@%+.-]*[\w@%+-]"#
        drop(#"(?<![\w/.~])(~|\.{1,2})/(\#(name)/)*(\#(name))/?(:\d+)*"#, "$3")
        drop(#"(?<![\w/])/(\#(name)/)+(\#(name))/?(:\d+)*"#, "$2")
        drop(#"\b([\w.-]+/)+([\w-]+\.[A-Za-z]\w{0,9})\b(:\d+)*"#, "$2")
        // Short code such as `main` is a word; anything with symbols in it isn't.
        drop(#"`([\w .'-]{1,40})`"#, "$1")
        drop(#"`[^`]*(`|$)"#)
        drop(#"(?m)^\s*(#{1,6}|[-*•>]|\d+[.)])(\s+|$)"#)
        drop(#"(?m)^[\s|:=-]+$"#)
        drop(#"\*\*|__|~~|\*"#, "")
        drop(#"\s*\|\s*"#, ", ")
        drop(#"\(\s*\)|\[\s*\]"#)
        drop(#"\s+"#)
        drop(#"\s+([.,;:!?)])"#, "$1")
        text = text.trimmingCharacters(in: .whitespacesAndNewlines)
        return text.contains { $0.isLetter || $0.isNumber } ? text : ""
    }
}

import Foundation
import PlainCore
import UIKit

struct TextHighlight: Equatable, Sendable {
    enum Kind: Sendable {
        case keyword, string, number

        @MainActor
        var color: UIColor {
            switch self {
            case .keyword: .systemPurple
            case .string: .systemGreen
            case .number: .systemBlue
            }
        }
    }

    let range: NSRange
    let kind: Kind
}

enum SyntaxHighlighting {
    static func highlight(_ rows: [TextRow]) async -> [Int: [TextHighlight]] {
        let task = Task.detached(priority: .utility) {
            let rules: [(String, TextHighlight.Kind)] = [
                (#"\b(?:true|false|null|nil|let|var|func|if|else|return|import|class|struct|enum|ERROR|WARN|INFO|DEBUG)\b"#, .keyword),
                (#"\b\d+(?:\.\d+)?\b"#, .number),
                (#""(?:[^"\\]|\\.)*"|'(?:[^'\\]|\\.)*'"#, .string)
            ]
            let expressions = rules.compactMap { rule -> (NSRegularExpression, TextHighlight.Kind)? in
                guard let expression = try? NSRegularExpression(pattern: rule.0) else { return nil }
                return (expression, rule.1)
            }
            var highlights: [Int: [TextHighlight]] = [:]
            for (index, row) in rows.enumerated() {
                guard !Task.isCancelled else { break }
                let source = row.text
                let range = NSRange(location: 0, length: source.utf16.count)
                var matches: [TextHighlight] = []
                for (expression, kind) in expressions {
                    expression.enumerateMatches(in: source, range: range) { match, _, stop in
                        guard let match else { return }
                        matches.append(TextHighlight(range: match.range, kind: kind))
                        if matches.count >= 96 { stop.pointee = true }
                    }
                    if matches.count >= 96 { break }
                }
                if !matches.isEmpty { highlights[index] = matches }
            }
            return highlights
        }
        return await withTaskCancellationHandler {
            await task.value
        } onCancel: {
            task.cancel()
        }
    }
}

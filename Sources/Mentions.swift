import Foundation

struct MentionCandidate: Identifiable, Equatable {
    let id: Int64
    let name: String
    let username: String

    var label: String { "@" + (username.isEmpty ? name : username) }
}

struct MentionQuery: Equatable {
    let range: NSRange
    let text: String

    static func atCaret(in text: String, caret: Int) -> MentionQuery? {
        let source = text as NSString
        guard caret >= 1, caret <= source.length,
              let cutoff = Range(NSRange(location: caret, length: 0), in: text)?.lowerBound else { return nil }
        let prefix = text[..<cutoff]
        var marker = prefix.endIndex
        while marker > prefix.startIndex {
            let previous = prefix.index(before: marker)
            let character = prefix[previous]
            if character == "_" || character.isLetter || character.isNumber {
                marker = previous
                continue
            }
            if character == "@" || character == "＠" {
                if previous > prefix.startIndex {
                    let boundary = prefix[prefix.index(before: previous)]
                    guard boundary.isWhitespace || "([{“‘（【，、：:、。！!?！？,".contains(boundary) else { return nil }
                }
                let suffix = prefix[marker...]
                guard suffix.utf16.count <= 64 else { return nil }
                var end = cutoff
                while end < text.endIndex {
                    let character = text[end]
                    guard character == "_" || character.isLetter || character.isNumber else { break }
                    end = text.index(after: end)
                }
                return MentionQuery(range: NSRange(previous..<end, in: text), text: String(suffix))
            }
            return nil
        }
        return nil
    }
}

struct MentionSpan: Equatable {
    var range: NSRange
    let userID: Int64?

    init(range: NSRange, userID: Int64?) {
        self.range = range
        self.userID = userID
    }

    init?(_ entity: TDObject) {
        let type = entity.object("type")
        switch type.type {
        case "textEntityTypeMentionName":
            let id = type.number("user_id")
            guard id > 0 else { return nil }
            userID = id
        case "textEntityTypeMention": userID = nil
        default: return nil
        }
        let offset = entity.number("offset"), length = entity.number("length")
        guard offset >= 0, length > 0, offset <= Int32.max, length <= Int32.max else { return nil }
        range = NSRange(location: Int(offset), length: Int(length))
    }

    var entity: TDObject {
        let type = userID.map { td("textEntityTypeMentionName", ["user_id": $0]) } ?? td("textEntityTypeMention")
        return td("textEntity", ["offset": range.location, "length": range.length, "type": type])
    }
}

struct MentionDraft: Equatable {
    var text = ""
    private(set) var mentions: [MentionSpan] = []

    init(text: String = "", mentions: [MentionSpan] = []) {
        self.text = text
        self.mentions = mentions.filter { Range($0.range, in: text) != nil }
    }

    init(formatted: TDObject) {
        self.init(text: formatted.text("text"), mentions: formatted.objects("entities").compactMap(MentionSpan.init))
    }

    func query(at caret: Int) -> MentionQuery? {
        guard !mentions.contains(where: { caret > $0.range.location && caret <= NSMaxRange($0.range) })
        else { return nil }
        return MentionQuery.atCaret(in: text, caret: caret)
    }

    mutating func setText(_ newText: String) {
        guard text != newText else { return }
        if mentions.isEmpty {
            text = newText
            return
        }
        let old = Array(text.utf16), new = Array(newText.utf16)
        var prefix = 0, suffix = 0
        while prefix < min(old.count, new.count), old[prefix] == new[prefix] { prefix += 1 }
        while suffix < min(old.count, new.count) - prefix,
              old[old.count - suffix - 1] == new[new.count - suffix - 1] { suffix += 1 }
        adjustSpans(for: NSRange(location: prefix, length: old.count - prefix - suffix),
                    replacingWith: new.count - prefix - suffix)
        text = newText
        mentions = mentions.filter { Range($0.range, in: text) != nil }
    }

    mutating func replace(_ query: MentionQuery, with member: MentionCandidate) -> Int? {
        guard let range = Range(query.range, in: text) else { return nil }
        let afterToken = range.upperBound
        let insertSpace = afterToken == text.endIndex || !text[afterToken].isWhitespace
        let replacement = member.label + (insertSpace ? " " : "")
        let utf16 = replacement.utf16.count
        adjustSpans(for: query.range, replacingWith: utf16)
        text.replaceSubrange(range, with: replacement)
        mentions.append(MentionSpan(range: NSRange(location: query.range.location, length: member.label.utf16.count),
                                    userID: member.username.isEmpty ? member.id : nil))
        return query.range.location + utf16 + (insertSpace ? 0 : 1)
    }

    func formatted(trimmingWhitespace: Bool) -> TDObject {
        let value = trimmingWhitespace ? text.trimmingCharacters(in: .whitespacesAndNewlines) : text
        guard !value.isEmpty else { return td("formattedText", ["text": "", "entities": []]) }
        let leading = trimmingWhitespace ? text.prefix { $0.isWhitespace }.utf16.count : 0
        let end = leading + value.utf16.count
        let entities = mentions.sorted { $0.range.location < $1.range.location }.compactMap { span -> TDObject? in
            guard span.range.location >= leading, NSMaxRange(span.range) <= end else { return nil }
            var adjusted = span
            adjusted.range.location -= leading
            return adjusted.entity
        }
        return td("formattedText", ["text": value, "entities": entities])
    }

    private mutating func adjustSpans(for range: NSRange, replacingWith count: Int) {
        let end = NSMaxRange(range)
        let shift = count - range.length
        mentions = mentions.compactMap { current in
            var span = current
            if NSMaxRange(span.range) <= range.location { return span }
            if span.range.location >= end {
                span.range.location += shift
                return span
            }
            return nil
        }
    }
}

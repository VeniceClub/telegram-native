import Foundation

struct WorkWebUnread: Equatable {
    let count: Int
    let capped: Bool

    var label: String {
        if count > 99 { return "99+" }
        return count.formatted() + (capped ? "+" : "")
    }

    var accessibilityLabel: String {
        capped ? "\(count) 条以上未读消息" : "\(count) 条未读消息"
    }

    init?(_ text: String) {
        let number = text.trimmingCharacters(in: .whitespacesAndNewlines)
        capped = number.hasSuffix("+") || number.hasSuffix("＋")
        let digits = capped ? number.dropLast() : number[...]
        guard (1...6).contains(digits.count) else { return nil }
        var value = 0
        for digit in digits {
            guard let scalar = digit.unicodeScalars.first, digit.unicodeScalars.count == 1,
                  scalar.properties.numericType == .decimal, let numeral = digit.wholeNumberValue
            else { return nil }
            value = value * 10 + numeral
        }
        guard value > 0 || !capped else { return nil }
        count = value
    }

    private static let unreadBeforeNumber = try! NSRegularExpression(
        pattern: #"(?i)(?:unread(?:\s+chat)?\s+messages?\s*[:：]\s*|未读(?:聊天)?消息\s*[:：]\s*)([\p{Nd}]{1,6}[+＋]?)(?![\p{Nd}+＋])"#)
    private static let unreadAfterNumber = try! NSRegularExpression(
        pattern: #"(?i)(?<![\p{Nd},.])([\p{Nd}]{1,6}[+＋]?)\s*(?:(?:unread|new)(?:\s+chat)?\s+messages?\b|(?:条|條|則|则)?\s*未[读讀](?:聊天)?(?:消息|訊息)|(?:条|條|則|则)?\s*新消息)"#)
    private static let titlePrefix = try! NSRegularExpression(
        pattern: #"^\s*[(（\[]([\p{Nd}]{1,6}[+＋]?)[)）\]]\s*"#)

    static func explicitCount(in text: String) -> Self? {
        guard text.utf16.count <= 200 else { return nil }
        return match(unreadBeforeNumber, in: text) ?? match(unreadAfterNumber, in: text)
    }

    static func pageTitle(_ title: String, serviceName: String) -> Self? {
        guard title.utf16.count <= 200 else { return nil }
        if let explicit = explicitCount(in: title) { return explicit }
        let span = NSRange(title.startIndex..., in: title)
        guard let match = titlePrefix.firstMatch(in: title, range: span),
              let full = Range(match.range, in: title),
              let number = Range(match.range(at: 1), in: title) else { return nil }
        let components = title[full.upperBound...].split { "|–—".contains($0) }.map {
            $0.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        }
        let knownTitles: Set<String>
        switch serviceName {
        case "Zoom": knownTitles = ["zoom", "zoom workplace", "zoom chat", "zoom team chat"]
        case "Teams": knownTitles = ["microsoft teams", "teams"]
        case "Lark": knownTitles = ["lark", "lark messenger", "lark suite"]
        default: return nil
        }
        guard components.contains(where: knownTitles.contains) else { return nil }
        return Self(String(title[number]))
    }

    static func total(from labels: [String]) -> Self? {
        let values = labels.compactMap { explicitCount(in: $0) }
        guard let first = values.first, values.allSatisfy({ $0 == first }) else { return nil }
        return first
    }

    private static func match(_ regex: NSRegularExpression, in text: String) -> Self? {
        guard let match = regex.firstMatch(in: text, range: NSRange(text.startIndex..., in: text)),
              let range = Range(match.range(at: 1), in: text) else { return nil }
        return Self(String(text[range]))
    }

    // Inspect named, visible chat navigation controls only. Do not sum loaded conversation rows.
    static let navigationLabels = #"""
    const chatControl = /^(?:(?:microsoft |zoom |lark )?(?:team chat|chat|chats|messages|messenger)|聊天|消息|訊息|会话|對話)(?:$|[\s,:：()（）])/iu;
    const selector = 'nav button, nav a, nav [role="tab"], [role="navigation"] [aria-label], [role="menubar"] [aria-label], [role="tablist"] [role="tab"][aria-label]';
    const results = [];
    for (const element of document.querySelectorAll(selector)) {
        if (results.length >= 32) break;
        if (element.closest('[hidden], [aria-hidden="true"]') || element.getClientRects().length === 0) continue;
        const label = (element.getAttribute('aria-label') || element.getAttribute('title') || '').trim();
        if (label.length > 200 || !chatControl.test(label)) continue;
        results.push(label);
        for (const badge of element.querySelectorAll('[aria-label], [title]')) {
            if (results.length >= 32) break;
            if (badge.closest('[hidden], [aria-hidden="true"]') || badge.getClientRects().length === 0) continue;
            const description = (badge.getAttribute('aria-label') || badge.getAttribute('title') || '').trim();
            if (description.length > 0 && description.length <= 200) results.push(description);
        }
    }
    return results;
    """#
}

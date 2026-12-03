import Foundation

/// A `mailto:` link, read into compose fields. Pure.
enum Mailto {
    struct Fields: Equatable {
        var to: [EmailAddress] = []
        var cc: [EmailAddress] = []
        var subject = ""
        var body = ""
    }

    static func parse(_ url: URL) -> Fields? {
        guard url.scheme?.lowercased() == "mailto" else { return nil }
        let raw = url.absoluteString.dropFirst("mailto:".count)
        let parts = raw.split(separator: "?", maxSplits: 1, omittingEmptySubsequences: false)
        var fields = Fields()
        let path = String(parts.first ?? "").removingPercentEncoding ?? ""
        fields.to = Recipients.parse(path).valid
        if parts.count > 1 {
            for pair in parts[1].split(separator: "&") {
                let kv = pair.split(separator: "=", maxSplits: 1, omittingEmptySubsequences: false)
                guard kv.count == 2 else { continue }
                let value = String(kv[1]).removingPercentEncoding ?? ""
                switch kv[0].lowercased() {
                case "to": fields.to += Recipients.parse(value).valid
                case "cc": fields.cc += Recipients.parse(value).valid
                case "subject": fields.subject = ComposeDraft.singleLine(String(value.prefix(998)))
                case "body": fields.body = String(value.prefix(20_000))
                default: continue   // bcc, attach and anything else a link should not set
                }
            }
        }
        return fields
    }
}

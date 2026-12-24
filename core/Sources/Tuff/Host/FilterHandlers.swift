import Foundation
extension CoreHandlers {
    static let filters: [String: CoreServer.Handler] = [
        /// The lines of the user's own rules that can't be used, and why.
        "filters.problems": { p in
            FilterListParser.problems(in: p.text("text")).map { ["line": $0.line, "text": $0.text, "reason": $0.reason] }
        },
    ]
}

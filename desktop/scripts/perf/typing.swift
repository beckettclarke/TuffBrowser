import Foundation

// Run with typing.py. Use the same three synchronous lookups as CommandBar.refresh.
let profile = UUID(uuidString: "E872C4DC-BD2C-4B49-9CDB-2E4E070C8FC3")!
let dir = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
defer { try? FileManager.default.removeItem(at: dir) }
let names = ["archive", "books", "code", "docs", "events", "forum", "garden", "home", "images", "jobs", "kitchen", "library", "music", "news", "office", "photos", "quotes", "recipes", "shop", "travel", "update", "video", "wiki", "zoo"]
let terms = ["book", "docs-99", "news", "music", "abcxyz", "wiki-46", "library"]

func now() -> UInt64 {
    var t = timespec()
    precondition(clock_gettime(CLOCK_THREAD_CPUTIME_ID, &t) == 0)
    return UInt64(t.tv_sec) * 1_000_000_000 + UInt64(t.tv_nsec)
}

func run(count: Int, hosts: Int) throws {
    var pages = [HistoryEntry](), marks = [Bookmark]()
    let historyFile = dir.appendingPathComponent("history.json")
    let bookmarksFile = dir.appendingPathComponent("bookmarks.json")
    for i in 0..<count {
        let h = i % hosts
        let name = names[h % names.count]
        let url = URL(string: "https://\(name)-\(h).example.org/article/\(i)?lang=en")!
        let title = "\(name.capitalized) – \(names[(i / 11) % names.count]) \(i)"
        let visited = Date(timeIntervalSinceReferenceDate: 700000000 + Double(i))
        pages.append(HistoryEntry(url: url, title: title, lastVisit: visited, visits: 1 + i % 37, profileID: profile))
        if i % 20 == 0 { marks.append(Bookmark(title: title, url: url)) }
    }
    try JSONEncoder().encode(pages).write(to: historyFile)
    try JSONEncoder().encode([profile.uuidString: marks]).write(to: bookmarksFile)
    let history = HistoryStore(file: historyFile, loadInBackground: false)
    let bookmarks = BookmarkStore(file: bookmarksFile)
    history.ensureLoaded()
    for pass in 0...5 {
        for term in terms {
            for len in 1...term.count {
                let input = String(term.prefix(len))
                let a = now()
                let host = history.hostCompletion(for: input, profileID: profile)
                let b = now()
                let bm = bookmarks.search(input, limit: 3, profile: profile)
                let c = now()
                let rows = history.search(input, limit: 3, profileID: profile)
                let d = now()
                guard pass > 0 else { continue }
                print(count, input, b - a, c - b, d - c, d - a)
                let answers = [host ?? "-"] + bm.compactMap { $0.url?.absoluteString } + rows.map { $0.url.absoluteString }
                fputs(answers.joined(separator: " ") + "\n", stderr)
            }
        }
    }
}

try run(count: 2000, hosts: 400)
try run(count: 20000, hosts: 4000)

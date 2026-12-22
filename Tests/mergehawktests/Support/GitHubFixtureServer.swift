@testable import mergehawkcore
import Foundation
import XCTest

/// A test-only GitHub GraphQL server for the fetcher. It owns complete fixture data and answers hydration,
/// continuation and activity text queries in whatever page sizes and selections the query text asks for, so the same data serves
/// every query shape the fetcher sends.
///
/// Every connection pages as `last: N, before: cursor` with the newest item last. A cursor is
/// `"<connection>:<owner id>:<index>"` and means "items before index".
final class GitHubFixtureServer: @unchecked Sendable {
    struct Request {
        let query: String
        let variables: [String: GitHubQueryValue]

        var aliases: [Alias] { GitHubFixtureServer.aliases(query: query, variables: variables) }
        var batchShape: String? { GitHubFixtureServer.batchShape(query: query, variables: variables) }
    }

    /// One `cK: node(id: $idK)` read of a continuation query.
    struct Alias: Equatable {
        let name: String
        let id: String
        let cursor: String?
        let connection: String
        let isThreadComments: Bool
    }

    struct UnknownShape: Error {
        let description: String
    }

    private struct Thread {
        let id: String
        let isResolved: Bool
        let viewerCanResolve: Bool
        var comments: [[String: Any]]
    }

    private struct PullRequestData {
        let id: String
        var fields: [String: Any]
        var connections: [String: [[String: Any]]]
        var threads: [Thread]
    }

    private static let pullRequestConnections = [
        "comments", "reviews", "latestOpinionatedReviews", "assignees", "reviewRequests"
    ]

    private let lock = NSLock()
    private var pullRequests: [PullRequestData]
    private var storedRequests: [Request] = []
    private let beforeQuery: ((Request, GitHubFixtureServer) -> Void)?
    private let afterQuery: ((Request, inout [String: Any]) -> Void)?

    /// Takes PR dictionaries as `GitHubPaginationTests.pullRequest(...)` builds them. Each connection's `nodes`,
    /// and each thread's `comments.nodes`, is the complete list. Input `totalCount` and `pageInfo` are ignored.
    /// `beforeQuery` can change the data before a query is answered. `afterQuery` can rewrite an answer, for
    /// responses the data alone can't produce. Requests may arrive concurrently, so both key on the request's
    /// content, never on its position, and keep any state they need in a `LockedBox`.
    init(
        pullRequests: [[String: Any]],
        beforeQuery: ((Request, GitHubFixtureServer) -> Void)? = nil,
        afterQuery: ((Request, inout [String: Any]) -> Void)? = nil
    ) {
        self.beforeQuery = beforeQuery
        self.afterQuery = afterQuery
        self.pullRequests = pullRequests.map { input in
            var fields = input
            var connections: [String: [[String: Any]]] = [:]
            for name in Self.pullRequestConnections {
                connections[name] = Self.nodes(of: fields.removeValue(forKey: name))
            }
            let threads = Self.nodes(of: fields.removeValue(forKey: "reviewThreads")).map { thread in
                Thread(
                    id: thread["id"] as! String,
                    isResolved: thread["isResolved"] as! Bool,
                    viewerCanResolve: thread["viewerCanResolve"] as! Bool,
                    comments: Self.nodes(of: thread["comments"])
                )
            }
            return PullRequestData(id: input["id"] as! String, fields: fields, connections: connections, threads: threads)
        }
    }

    var requests: [Request] { lock.withLock { storedRequests } }
    var queries: [String] { requests.map(\.query) }

    var fetcher: GitHubPullRequestFetcher {
        GitHubPullRequestFetcher { query, variables in
            try await self.read(query: query, variables: variables)
        }
    }

    func deleteThread(prID: String, threadID: String) {
        lock.withLock {
            guard let index = pullRequests.firstIndex(where: { $0.id == prID }) else {
                return XCTFail("No fixture PR \(prID)")
            }
            pullRequests[index].threads.removeAll { $0.id == threadID }
        }
    }

    /// Edits a comment or review. GitHub also changes `updatedAt` then.
    func editText(id: String, bodyHTML: String, updatedAt: String) {
        func edit(_ items: inout [[String: Any]]) {
            for index in items.indices where items[index]["id"] as? String == id {
                items[index]["bodyHTML"] = bodyHTML
                items[index]["updatedAt"] = updatedAt
            }
        }
        lock.withLock {
            for prIndex in pullRequests.indices {
                edit(&pullRequests[prIndex].connections["comments", default: []])
                edit(&pullRequests[prIndex].connections["reviews", default: []])
                for threadIndex in pullRequests[prIndex].threads.indices {
                    edit(&pullRequests[prIndex].threads[threadIndex].comments)
                }
            }
        }
    }

    func deleteThreadComment(threadID: String, commentID: String) {
        lock.withLock {
            for prIndex in pullRequests.indices {
                for threadIndex in pullRequests[prIndex].threads.indices
                where pullRequests[prIndex].threads[threadIndex].id == threadID {
                    pullRequests[prIndex].threads[threadIndex].comments.removeAll { $0["id"] as? String == commentID }
                }
            }
        }
    }

    func removePullRequest(id: String) {
        lock.withLock { pullRequests.removeAll { $0.id == id } }
    }

    func read(query: String, variables: [String: GitHubQueryValue]) async throws -> Data {
        try respond(query: query, variables: variables)
    }

    /// Answers one hydration, continuation or activity text query. `read` and URL protocol stubs both answer through it.
    func respond(query: String, variables: [String: GitHubQueryValue]) throws -> Data {
        let request = Request(query: query, variables: variables)
        lock.withLock { storedRequests.append(request) }
        beforeQuery?(request, self)
        do {
            var response = try lock.withLock { () throws -> [String: Any] in
                if query.contains("query CompletePullRequests") {
                    return try answerHydration(query: query, variables: variables)
                }
                if query.contains("query ContinuePullRequestConnections") {
                    return try answerContinuations(query: query, variables: variables)
                }
                if query.contains("query ActivityText") {
                    return try answerActivityText(variables: variables)
                }
                throw UnknownShape(description: "query \(query)")
            }
            if !query.contains("bodyHTML") { response = Self.withoutText(response) as! [String: Any] }
            afterQuery?(request, &response)
            return try JSONSerialization.data(withJSONObject: response)
        } catch let error as UnknownShape {
            XCTFail("GitHubFixtureServer can't answer \(error.description)")
            throw error
        }
    }

    // MARK: Query shapes

    static func aliases(query: String, variables: [String: GitHubQueryValue]) -> [Alias] {
        query.split(separator: "\n").compactMap { line -> Alias? in
            let parts = line.split(separator: " ", maxSplits: 8)
            guard parts.count == 9, parts[0].hasPrefix("c"), parts[0].hasSuffix(":"), parts[4] == "..." else {
                return nil
            }
            let name = String(parts[0].dropLast())
            let index = name.dropFirst()
            guard case .string(let id) = variables["id\(index)"] else { return nil }
            var cursor: String?
            if case .string(let value) = variables["cursor\(index)"] { cursor = value }
            return Alias(
                name: name,
                id: id,
                cursor: cursor,
                connection: String(parts[8].prefix { $0 != "(" }),
                isThreadComments: parts[6] == "PullRequestReviewThread"
            )
        }
    }

    /// `"first reads: N"` for a continuation query of thread-comment reads without a cursor, `"other: N"` for
    /// one without any, and `"mixed: N"` otherwise. Nil for other queries.
    static func batchShape(query: String, variables: [String: GitHubQueryValue]) -> String? {
        guard query.contains("query ContinuePullRequestConnections") else { return nil }
        let aliases = aliases(query: query, variables: variables)
        let firstReads = aliases.filter { $0.isThreadComments && $0.cursor == nil }.count
        let group = firstReads == aliases.count ? "first reads" : firstReads == 0 ? "other" : "mixed"
        return "\(group): \(aliases.count)"
    }

    // MARK: Hydration

    private func answerHydration(query: String, variables: [String: GitHubQueryValue]) throws -> [String: Any] {
        guard case .strings(let ids) = variables["ids"] else { throw UnknownShape(description: "hydration ids") }
        var sizes: [String: Int] = [:]
        for name in Self.pullRequestConnections + ["reviewThreads"] {
            guard let size = Self.firstInteger(in: query, pattern: "(?<![A-Za-z])\(name)\\(last: (\\d+)\\)") else {
                throw UnknownShape(description: "hydration without \(name)")
            }
            sizes[name] = size
        }
        guard let threadsStart = query.range(of: "reviewThreads(last:"),
              let threadsEnd = query.range(of: "assignees(last:", range: threadsStart.upperBound..<query.endIndex) else {
            throw UnknownShape(description: "hydration thread selection")
        }
        let threadSelection = String(query[threadsStart.upperBound..<threadsEnd.lowerBound])
        let nestedCommentSize = try nestedCommentSize(in: threadSelection)

        var nodes: [Any] = []
        var errors: [[String: Any]] = []
        for (index, id) in ids.enumerated() {
            guard let pullRequest = pullRequests.first(where: { $0.id == id }) else {
                nodes.append(NSNull())
                errors.append(["type": "NOT_FOUND", "path": ["nodes", index], "message": "Not Found"])
                continue
            }
            var node = pullRequest.fields
            for name in Self.pullRequestConnections {
                node[name] = try page(
                    pullRequest.connections[name] ?? [],
                    name: name, owner: id, last: sizes[name]!, before: nil
                )
            }
            node["reviewThreads"] = try threadPage(
                pullRequest, last: sizes["reviewThreads"]!, before: nil, nestedCommentSize: nestedCommentSize
            )
            nodes.append(node)
        }
        var response: [String: Any] = ["data": ["nodes": nodes]]
        if !errors.isEmpty { response["errors"] = errors }
        return response
    }

    // MARK: Activity text

    private func answerActivityText(variables: [String: GitHubQueryValue]) throws -> [String: Any] {
        guard case .strings(let ids) = variables["ids"] else { throw UnknownShape(description: "activity text ids") }
        var activity: [[String: Any]] = []
        for pullRequest in pullRequests {
            activity += pullRequest.connections["comments"] ?? []
            activity += pullRequest.connections["reviews"] ?? []
            for thread in pullRequest.threads { activity += thread.comments }
        }
        var nodes: [Any] = []
        var errors: [[String: Any]] = []
        for (index, id) in ids.enumerated() {
            if let item = activity.first(where: { $0["id"] as? String == id }) {
                nodes.append(item.filter { ["id", "updatedAt", "bodyHTML", "bodyText"].contains($0.key) })
            } else {
                nodes.append(NSNull())
                errors.append(["type": "NOT_FOUND", "path": ["nodes", index], "message": "Not Found"])
            }
        }
        var response: [String: Any] = ["data": ["nodes": nodes]]
        if !errors.isEmpty { response["errors"] = errors }
        return response
    }

    /// Text the query doesn't select stays out of the response.
    private static func withoutText(_ value: Any) -> Any {
        if let object = value as? [String: Any] {
            return object.filter { !["bodyHTML", "bodyText"].contains($0.key) }.mapValues(withoutText)
        }
        return (value as? [Any])?.map(withoutText) ?? value
    }

    // MARK: Continuations

    private func answerContinuations(query: String, variables: [String: GitHubQueryValue]) throws -> [String: Any] {
        let aliasPattern = try NSRegularExpression(
            pattern: #"^(c\d+|p): node\(id: \$(\w+)\) \{"#,
            options: [.anchorsMatchLines]
        )
        let text = query as NSString
        let matches = aliasPattern.matches(in: query, range: NSRange(location: 0, length: text.length))
        guard !matches.isEmpty else { throw UnknownShape(description: "continuation without aliases \(query)") }
        var data: [String: Any] = [:]
        var errors: [[String: Any]] = []
        for (position, match) in matches.enumerated() {
            let alias = text.substring(with: match.range(at: 1))
            let index = String(alias.dropFirst())
            let selectionEnd = position + 1 < matches.count ? matches[position + 1].range.location : text.length
            let selectionStart = match.range.location + match.range.length
            let selection = text.substring(with: NSRange(location: selectionStart, length: selectionEnd - selectionStart))
            if alias == "p" {
                // The PR identity a missing thread's retry reads alongside it.
                guard text.substring(with: match.range(at: 2)) == "pr",
                      selection.trimmingCharacters(in: .whitespacesAndNewlines) == "id }\n}",
                      case .string(let prID) = variables["pr"] else {
                    throw UnknownShape(description: "PR identity alias \(selection)")
                }
                if pullRequests.contains(where: { $0.id == prID }) {
                    data[alias] = ["id": prID]
                } else {
                    data[alias] = NSNull()
                    errors.append(["type": "NOT_FOUND", "path": [alias], "message": "Not Found"])
                }
                continue
            }
            guard text.substring(with: match.range(at: 2)) == "id\(index)" else {
                throw UnknownShape(description: "alias \(alias) id variable")
            }
            guard case .string(let ownerID) = variables["id\(index)"] else {
                throw UnknownShape(description: "alias \(alias) id value")
            }
            let before: String?
            switch variables["cursor\(index)"] {
            case .string(let value): before = value
            case .null: before = nil
            default: throw UnknownShape(description: "alias \(alias) cursor value")
            }
            if let value = try answerAlias(selection: selection, index: index, ownerID: ownerID, before: before) {
                data[alias] = value
            } else {
                data[alias] = NSNull()
                errors.append(["type": "NOT_FOUND", "path": [alias], "message": "Not Found"])
            }
        }
        var response: [String: Any] = ["data": data]
        if !errors.isEmpty { response["errors"] = errors }
        return response
    }

    /// Returns nil when the alias's node no longer exists.
    private func answerAlias(selection: String, index: String, ownerID: String, before: String?) throws -> [String: Any]? {
        let header = try NSRegularExpression(
            pattern: #"^\s*\.\.\. on (PullRequest|PullRequestReviewThread) \{ (\w+)\(last: (\d+), before: \$(\w+)\)"#
        )
        let text = selection as NSString
        guard let match = header.firstMatch(in: selection, range: NSRange(location: 0, length: text.length)),
              text.substring(with: match.range(at: 4)) == "cursor\(index)",
              let size = Int(text.substring(with: match.range(at: 3))) else {
            throw UnknownShape(description: "alias selection \(selection)")
        }
        let type = text.substring(with: match.range(at: 1))
        let name = text.substring(with: match.range(at: 2))
        let rest = text.substring(from: match.range.location + match.range.length)

        if type == "PullRequestReviewThread" {
            guard name == "comments" else { throw UnknownShape(description: "thread connection \(name)") }
            guard let thread = pullRequests.lazy.flatMap(\.threads).first(where: { $0.id == ownerID }) else {
                return nil
            }
            return [name: try page(thread.comments, name: name, owner: ownerID, last: size, before: before)]
        }
        guard let pullRequest = pullRequests.first(where: { $0.id == ownerID }) else { return nil }
        if name == "reviewThreads" {
            return [name: try threadPage(
                pullRequest, last: size, before: before, nestedCommentSize: try nestedCommentSize(in: rest)
            )]
        }
        guard let items = pullRequest.connections[name] else {
            throw UnknownShape(description: "PR connection \(name)")
        }
        return [name: try page(items, name: name, owner: ownerID, last: size, before: before)]
    }

    // MARK: Paging

    private func nestedCommentSize(in threadSelection: String) throws -> Int? {
        guard threadSelection.contains("comments(") else { return nil }
        guard let size = Self.firstInteger(in: threadSelection, pattern: #"comments\(last: (\d+)\)"#) else {
            throw UnknownShape(description: "nested thread comments \(threadSelection)")
        }
        return size
    }

    private func threadPage(
        _ pullRequest: PullRequestData,
        last: Int,
        before: String?,
        nestedCommentSize: Int?
    ) throws -> [String: Any] {
        let rendered = try pullRequest.threads.map { thread -> [String: Any] in
            var node: [String: Any] = [
                "id": thread.id, "isResolved": thread.isResolved, "viewerCanResolve": thread.viewerCanResolve
            ]
            if let nestedCommentSize {
                node["comments"] = try page(
                    thread.comments, name: "comments", owner: thread.id, last: nestedCommentSize, before: nil
                )
            }
            return node
        }
        return try page(rendered, name: "reviewThreads", owner: pullRequest.id, last: last, before: before)
    }

    private func page(
        _ items: [[String: Any]],
        name: String,
        owner: String,
        last: Int,
        before: String?
    ) throws -> [String: Any] {
        var end = items.count
        if let before {
            let parts = before.split(separator: ":", omittingEmptySubsequences: false)
            guard parts.count == 3, parts[0] == name, parts[1] == owner, let index = Int(parts[2]) else {
                throw UnknownShape(description: "cursor \(before) for \(name) of \(owner)")
            }
            end = min(index, items.count)
        }
        let start = max(0, end - last)
        let nodes = Array(items[start..<end])
        return [
            "totalCount": items.count,
            "nodes": nodes,
            "pageInfo": [
                "startCursor": nodes.isEmpty ? NSNull() : "\(name):\(owner):\(start)" as Any,
                "endCursor": nodes.isEmpty ? NSNull() : "\(name):\(owner):\(end)" as Any,
                "hasPreviousPage": start > 0,
                "hasNextPage": end < items.count
            ]
        ]
    }

    private static func nodes(of connection: Any?) -> [[String: Any]] {
        guard let connection = connection as? [String: Any] else { return [] }
        return connection["nodes"] as? [[String: Any]] ?? []
    }

    private static func firstInteger(in text: String, pattern: String) -> Int? {
        guard let expression = try? NSRegularExpression(pattern: pattern),
              let match = expression.firstMatch(in: text, range: NSRange(location: 0, length: (text as NSString).length))
        else { return nil }
        return Int((text as NSString).substring(with: match.range(at: 1)))
    }
}

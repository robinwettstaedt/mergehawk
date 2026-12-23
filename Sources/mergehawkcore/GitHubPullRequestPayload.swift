import Foundation

struct GitHubPageInfo: Decodable, Equatable, Sendable {
    let startCursor: String?
    let endCursor: String?
    let hasPreviousPage: Bool
    let hasNextPage: Bool
}

struct GitHubStrictConnection<Node: Decodable & Equatable & Sendable>: Decodable, Equatable, Sendable {
    let totalCount: Int?
    let nodes: [Node]
    let pageInfo: GitHubPageInfo
}

struct GitHubPayloadUser: Decodable, Equatable, Sendable {
    let id: String?
    let login: String
    let avatarUrl: URL?
    let typename: String?

    var isBot: Bool? { typename.map { $0 == "Bot" } }

    enum CodingKeys: String, CodingKey {
        case id, login, avatarUrl
        case typename = "__typename"
    }
}

/// A conversation comment or an inline review comment. Publication fields are requested for both, and `bodyHTML`
/// unless the read leaves text out. Normalization rejects a node that lacks a field it needs instead of guessing.
struct GitHubPayloadComment: Decodable, Equatable, Sendable {
    let id: String
    let url: URL
    let createdAt: String
    let publishedAt: String?
    let updatedAt: String?
    let bodyHTML: String?
    /// Only inline review comments have a state (PENDING or SUBMITTED).
    let state: String?
    let viewerDidAuthor: Bool
    let author: GitHubPayloadUser?
    let pullRequestReview: ReviewIdentity?

    struct ReviewIdentity: Decodable, Equatable, Sendable {
        let id: String
    }
}

/// A full review or a lean opinionated review. Only full reviews request the summary fields, without `bodyHTML`
/// and `bodyText` when the read leaves text out.
struct GitHubPayloadReview: Decodable, Equatable, Sendable {
    let id: String
    let url: URL
    let state: String
    let submittedAt: String?
    let updatedAt: String?
    let bodyHTML: String?
    let bodyText: String?
    let viewerDidAuthor: Bool
    let author: GitHubPayloadUser?
}

/// The text of one comment or review. Only reviews have a `bodyText`.
struct GitHubPayloadActivityText: Decodable, Equatable, Sendable {
    let id: String
    let updatedAt: String
    let bodyHTML: String
    let bodyText: String?
}

struct GitHubPayloadReviewThread: Decodable, Equatable, Sendable {
    let id: String
    let isResolved: Bool
    let viewerCanResolve: Bool
}

struct GitHubPayloadRequestedReviewer: Decodable, Equatable, Sendable {
    let typename: String
    let id: String?
    let login: String?
    let slug: String?
    let organization: Organization?

    struct Organization: Decodable, Equatable, Sendable {
        let login: String
    }

    private enum CodingKeys: String, CodingKey {
        case typename = "__typename"
        case id
        case login
        case slug
        case organization
    }
}

struct GitHubPayloadReviewRequest: Decodable, Equatable, Sendable {
    let id: String
    let requestedReviewer: GitHubPayloadRequestedReviewer?
}

struct GitHubPayloadStatusRollup: Decodable, Equatable, Sendable {
    let state: String?
}

struct GitHubCompletePullRequestPayload: Decodable, Equatable, Sendable {
    let id: String
    let title: String
    let number: Int
    let url: String
    let state: String
    let createdAt: String
    let updatedAt: String
    let headRefName: String
    let headRefOid: String
    let isDraft: Bool
    let mergeable: String?
    let reviewDecision: String?
    let additions: Int?
    let deletions: Int?
    let statusCheckRollup: GitHubPayloadStatusRollup?
    let author: GitHubPayloadUser?
    let repository: Repository
    let comments: GitHubStrictConnection<GitHubPayloadComment>
    let reviews: GitHubStrictConnection<GitHubPayloadReview>
    let latestOpinionatedReviews: GitHubStrictConnection<GitHubPayloadReview>
    let reviewThreads: GitHubStrictConnection<GitHubPayloadReviewThread>
    let assignees: GitHubStrictConnection<GitHubPayloadUser>
    let reviewRequests: GitHubStrictConnection<GitHubPayloadReviewRequest>
    /// Only the stack's identity; its size and entries come from the per-stack read.
    let stack: StackReference?

    struct Repository: Decodable, Equatable, Sendable {
        let nameWithOwner: String
        let isArchived: Bool
    }

    struct StackReference: Decodable, Equatable, Sendable {
        let id: String
    }
}

struct GitHubForwardPageInfo: Decodable, Equatable, Sendable {
    let hasNextPage: Bool
    let endCursor: String?
}

struct GitHubPayloadTeamIdentity: Decodable, Equatable, Sendable {
    let id: String
    let slug: String
    let avatarUrl: URL?
    let parentTeam: ParentTeam?

    struct ParentTeam: Decodable, Equatable, Sendable {
        let id: String
    }
}

struct GitHubPayloadViewerTeam: Decodable, Equatable, Sendable {
    let id: String
    let slug: String
    let avatarUrl: URL?
    let parentTeam: GitHubPayloadTeamIdentity.ParentTeam?
    let ancestors: Ancestors

    struct Ancestors: Decodable, Equatable, Sendable {
        let pageInfo: GitHubForwardPageInfo
        let nodes: [GitHubPayloadTeamIdentity]
    }
}

struct GitHubPayloadViewerTeamConnection: Decodable, Equatable, Sendable {
    let pageInfo: GitHubForwardPageInfo
    let nodes: [GitHubPayloadViewerTeam]
}

struct GitHubViewerTeamsPayload: Decodable, Equatable, Sendable {
    let viewer: Viewer

    struct Viewer: Decodable, Equatable, Sendable {
        let organizations: Organizations
    }

    struct Organizations: Decodable, Equatable, Sendable {
        let pageInfo: GitHubForwardPageInfo
        let nodes: [Organization]
    }

    struct Organization: Decodable, Equatable, Sendable {
        let login: String
        let avatarUrl: URL?
        let teams: GitHubPayloadViewerTeamConnection
    }
}

struct GitHubOrganizationViewerTeamsPayload: Decodable, Equatable, Sendable {
    let organization: Organization

    struct Organization: Decodable, Equatable, Sendable {
        let teams: GitHubPayloadViewerTeamConnection
    }
}

struct GitHubPayloadStackEntry: Decodable, Equatable, Sendable {
    let position: Int
    /// Nil when GitHub can't return the PR at this position, for example after a deletion.
    let pullRequest: PullRequest?

    struct PullRequest: Decodable, Equatable, Sendable {
        let id: String
        let number: Int
        let title: String
        let url: URL
        let state: String
        let isDraft: Bool
        let author: GitHubPayloadUser?
    }
}

struct GitHubPayloadStackEntryConnection: Decodable, Equatable, Sendable {
    let totalCount: Int
    let pageInfo: GitHubForwardPageInfo
    let nodes: [GitHubPayloadStackEntry]
}

struct GitHubPayloadStack: Decodable, Equatable, Sendable {
    let id: String
    let size: Int
    let entries: GitHubPayloadStackEntryConnection
}

struct GitHubStackEntriesPayload: Decodable, Equatable, Sendable {
    let node: Node?

    struct Node: Decodable, Equatable, Sendable {
        let entries: GitHubPayloadStackEntryConnection
    }
}

/// Reads only the errors of a GraphQL response, so they are classified before the data shape is checked.
struct GitHubGraphQLErrorEnvelope: Decodable {
    let errors: [GitHubGraphQLErrorPayload]?
}

struct GitHubGraphQLErrorPayload: Decodable, Equatable, Sendable {
    let message: String
    let type: String?
    let path: [GitHubGraphQLPathComponent]?
}

enum GitHubGraphQLPathComponent: Decodable, Equatable, Sendable {
    case field(String)
    case index(Int)

    init(from decoder: Decoder) throws {
        let container = try decoder.singleValueContainer()
        if let field = try? container.decode(String.self) {
            self = .field(field)
        } else {
            self = .index(try container.decode(Int.self))
        }
    }
}

struct GitHubGraphQLPayload<DataPayload: Decodable>: Decodable {
    let data: DataPayload?
    let errors: [GitHubGraphQLErrorPayload]?
}

enum GitHubReadError: Error, Equatable, Sendable {
    case authentication
    case accessDenied
    case rateLimited(retryAt: Date?)
    case http(status: Int)
    case validation(String)
    case graphQL([GitHubGraphQLErrorPayload])
    case invalidPayload
    case transport(URLError.Code)
    case incompleteCoverage(String)
}

extension GitHubReadError: LocalizedError {
    var errorDescription: String? {
        switch self {
        case .authentication:
            "GitHub rejected the sign-in. Please sign in again."
        case .accessDenied:
            "GitHub denied access to a pull request or repository."
        case .rateLimited:
            "GitHub rate limit reached. MergeHawk retries automatically."
        case .http(let status) where status < 0:
            "GitHub sent an unexpected response."
        case .http(let status):
            "GitHub request failed (HTTP \(status))."
        case .validation(let message):
            "GitHub rejected the request: \(message)"
        case .graphQL(let errors):
            "GitHub returned an error: \(GitHubReadError.sentences(errors.map(\.message)))"
        case .invalidPayload:
            "GitHub sent data MergeHawk could not read."
        case .transport:
            "Couldn't reach GitHub. Check your connection."
        case .incompleteCoverage:
            "GitHub returned incomplete pull request data. Showing the last complete refresh."
        }
    }

    /// Joins GitHub's error messages as sentences so the copy needs no semicolons.
    static func sentences(_ messages: [String]) -> String {
        messages.map { message in
            let trimmed = message.trimmingCharacters(in: .whitespacesAndNewlines)
            return trimmed.last.map { ".!?".contains($0) } == true ? trimmed : trimmed + "."
        }.joined(separator: " ")
    }
}

enum GitHubQueryValue: Encodable, Equatable, Sendable {
    case string(String)
    case strings([String])
    case integer(Int)
    case null

    func encode(to encoder: Encoder) throws {
        var container = encoder.singleValueContainer()
        switch self {
        case .string(let value): try container.encode(value)
        case .strings(let value): try container.encode(value)
        case .integer(let value): try container.encode(value)
        case .null: try container.encodeNil()
        }
    }
}

struct GitHubDiscoveryNode: Decodable, Equatable, Sendable {
    let id: String
    let number: Int
    let createdAt: String
    let repository: Repository

    struct Repository: Decodable, Equatable, Sendable {
        let nameWithOwner: String
    }
}

struct GitHubDiscoverySearchPayload: Decodable, Equatable, Sendable {
    let issueCount: Int
    let nodes: [GitHubDiscoveryNode?]
    let pageInfo: GitHubPageInfo
}

struct GitHubReadRetryPolicy: Sendable {
    typealias Sleep = @Sendable (TimeInterval) async throws -> Void
    typealias Now = @Sendable () -> Date

    let now: Now
    let sleep: Sleep

    init(
        now: @escaping Now = { Date() },
        sleep: @escaping Sleep = { seconds in
            try await Task.sleep(for: .seconds(seconds))
        }
    ) {
        self.now = now
        self.sleep = sleep
    }

    /// `isStopped` reports that the read's refresh already failed. A retry then ends before its backoff and
    /// again before its next attempt, with `GitHubReadStopped`.
    func run<T: Sendable>(
        isStopped: @escaping @Sendable () -> Bool = { false },
        _ operation: @escaping @Sendable () async throws -> T
    ) async throws -> T {
        let backoffs: [TimeInterval] = [1, 2]
        var attempt = 0
        func backOff() async throws {
            if isStopped() { throw GitHubReadStopped() }
            try await sleep(backoffs[attempt])
            if isStopped() { throw GitHubReadStopped() }
            attempt += 1
        }
        while true {
            do {
                return try await operation()
            } catch is CancellationError {
                throw CancellationError()
            } catch let error as GitHubReadError {
                guard attempt < backoffs.count, error.isOrdinaryTransient else { throw error }
                try await backOff()
            } catch let error as URLError {
                guard attempt < backoffs.count else { throw GitHubReadError.transport(error.code) }
                try await backOff()
            }
        }
    }
}

private extension GitHubReadError {
    var isOrdinaryTransient: Bool {
        switch self {
        case .http(let status):
            return (500...599).contains(status)
        case .transport:
            return true
        case .authentication, .accessDenied, .rateLimited, .validation, .graphQL, .invalidPayload,
             .incompleteCoverage:
            return false
        }
    }
}

@testable import mergehawkcore
import Foundation
import XCTest

/// Known PRs are read without comment and review text. Only new and edited texts are read, and the result equals a
/// read that includes every text.
final class ActivityTextTests: XCTestCase {
    private typealias Fixtures = GitHubPaginationTests

    private static let mentionHTML =
        #"<p><a class="user-mention" data-hovercard-type="user" href="https://github.com/rw">@rw</a></p>"#

    func testOnlyNewAndEditedTextsAreReadAndTheResultMatchesAFullRead() async throws {
        let server = Self.server()
        let before = try await Self.refresh(server, saved: [:])
        let saved = Self.facts(before)
        server.editText(id: "C1", bodyHTML: Self.mentionHTML, updatedAt: "2026-02-01T00:00:00Z")
        server.editText(id: "T1", bodyHTML: Self.mentionHTML, updatedAt: "2026-02-02T00:00:00Z")
        server.editText(id: "R1", bodyHTML: Self.mentionHTML, updatedAt: "2026-02-03T00:00:00Z")
        let sentBefore = server.requests.count
        // C3 stands for a comment written since the last refresh.
        let after = try await Self.refresh(server, saved: saved.filter { $0.key != "C3" })

        let sent = server.requests.dropFirst(sentBefore)
        let textReads = sent.filter { $0.query.contains("bodyHTML") }
        XCTAssertEqual(textReads.map(\.query), [GitHubPullRequestQueries.activityText])
        XCTAssertEqual(textReads.first?.variables["ids"], .strings(["C1", "C3", "R1", "T1"]))
        let full = try await Self.refresh(server, saved: [:])
        XCTAssertEqual(
            try GitHubHydrationGoldenTests.normalizedJSON([after]),
            try GitHubHydrationGoldenTests.normalizedJSON([full])
        )
        XCTAssertEqual(Set(after.recentCommentActivities.filter(\.mentionsViewer).map(\.id)), ["C1", "C2", "T1"])

        // The mentions added by editing seen comments notify at their edit time. C2 mentioned the viewer before.
        let events = PRActivityDetector.detectProcessedPeopleActivity(
            previous: PRActivityDetector.processedActivity(for: before), current: after
        )
        XCTAssertEqual(events.map(\.activityId), ["C1", "T1", "R1"])
        XCTAssertTrue(events.allSatisfy { $0.commentReason == .mention })
        XCTAssertEqual(events.first?.happenedAt, ISO8601DateFormatter().date(from: "2026-02-01T00:00:00Z"))
    }

    func testAnUnchangedPullRequestReadsNoText() async throws {
        let server = Self.server()
        let before = try await Self.refresh(server, saved: [:])
        let sentBefore = server.requests.count

        let after = try await Self.refresh(server, saved: Self.facts(before))

        XCTAssertFalse(server.requests.dropFirst(sentBefore).contains { $0.query.contains("body") })
        XCTAssertEqual(
            try GitHubHydrationGoldenTests.normalizedJSON([after]),
            try GitHubHydrationGoldenTests.normalizedJSON([before])
        )
    }

    func testTextFactsSurviveSavingAndOlderRecordsHaveNone() async throws {
        let pullRequest = try await Self.refresh(Self.server(), saved: [:])
        let record = PRActivityDetector.processedActivity(for: pullRequest)
        let data = try JSONEncoder().encode(record)

        XCTAssertEqual(try JSONDecoder().decode(ProcessedPullRequestActivity.self, from: data), record)
        XCTAssertEqual(record.textFactsByActivityID?["R1"]?.hasSummaryText, true)
        XCTAssertEqual(record.textFactsByActivityID?["R2"]?.hasSummaryText, false)
        XCTAssertNil(record.textFactsByActivityID?["R_PENDING"])

        var object = try XCTUnwrap(JSONSerialization.jsonObject(with: data) as? [String: Any])
        object.removeValue(forKey: "textFactsByActivityID")
        let older = try JSONDecoder().decode(
            ProcessedPullRequestActivity.self, from: JSONSerialization.data(withJSONObject: object)
        )
        XCTAssertNil(older.textFactsByActivityID)
        XCTAssertEqual(older.commentIDs, record.commentIDs)
    }

    func testTextsAreReadInBatchesOf100() async throws {
        let comments = (0..<250).map { index -> [String: Any] in
            var comment = Fixtures.comment(String(format: "C%03d", index))
            if index % 50 == 0 { comment["bodyHTML"] = Self.mentionHTML }
            return comment
        }
        let server = GitHubFixtureServer(pullRequests: [
            Fixtures.pullRequest(id: "PR", comments: Fixtures.connection(total: 250, nodes: comments))
        ])

        let pullRequest = try await Self.refresh(server, saved: Self.unrelatedFacts)

        let sizes = server.requests.compactMap { request -> Int? in
            guard request.query.contains("query ActivityText"), case .strings(let ids) = request.variables["ids"] else { return nil }
            return ids.count
        }
        XCTAssertEqual(sizes.sorted(), [50, 100, 100])
        XCTAssertEqual(pullRequest.recentCommentActivities.filter(\.mentionsViewer).count, 5)
    }

    func testOnlyFailedTextsAreReadAgainOnce() async throws {
        for failures in [1, 2] {
            let textReads = LockedBox<[[String]]>([])
            let server = Self.server { request, response in
                guard request.query.contains("query ActivityText"), case .strings(let ids) = request.variables["ids"] else { return }
                let count = textReads.withValue { $0.append(ids); return $0.count }
                guard count <= failures, let index = ids.firstIndex(of: "C2"),
                      var nodes = (response["data"] as? [String: Any])?["nodes"] as? [Any] else { return }
                nodes[index] = NSNull()
                response = [
                    "data": ["nodes": nodes],
                    "errors": [["message": "Something went wrong", "path": ["nodes", index, "bodyHTML"]]]
                ]
            }
            do {
                let pullRequest = try await Self.refresh(server, saved: Self.unrelatedFacts)
                XCTAssertEqual(failures, 1)
                XCTAssertEqual(pullRequest.recentCommentActivities.first { $0.id == "C2" }?.mentionsViewer, true)
            } catch {
                XCTAssertEqual(failures, 2, "\(error)")
                guard case .graphQL = error as? GitHubReadError else { return XCTFail("\(error)") }
            }
            XCTAssertEqual(textReads.value.count, 2)
            XCTAssertEqual(textReads.value.last, ["C2"])
        }
    }

    func testAReviewTextWithoutBodyTextFailsTheRead() async throws {
        let server = Self.server { request, response in
            guard request.query.contains("query ActivityText"),
                  let nodes = (response["data"] as? [String: Any])?["nodes"] as? [[String: Any]] else { return }
            response["data"] = ["nodes": nodes.map { $0.filter { $0.key != "bodyText" } }]
        }
        do {
            _ = try await Self.refresh(server, saved: Self.unrelatedFacts)
            XCTFail("Expected an invalid payload")
        } catch {
            XCTAssertEqual(error as? GitHubReadError, .invalidPayload)
        }
    }

    func testTextReadFailuresReportTheEarlierHydrationBatchForAnyArrivalOrder() async throws {
        let known = (0..<20).map { Fixtures.discovery(id: String(format: "PR_%02d", $0)) }
        for seed in UInt64(1)...10 {
            let server = GitHubFixtureServer(
                pullRequests: known.map { identity in
                    Fixtures.pullRequest(
                        id: identity.id,
                        comments: Fixtures.connection(total: 1, nodes: [Fixtures.comment("\(identity.id)_C")])
                    )
                },
                afterQuery: { request, response in
                    guard request.query.contains("query ActivityText"), case .strings(let ids) = request.variables["ids"] else { return }
                    response["errors"] = [["type": "VALIDATION", "message": ids.first == "PR_00_C" ? "first" : "second"]]
                }
            )
            // Both text reads are in flight before either is answered.
            let probe = ConcurrentReadProbe(
                seed: seed, maxDelayMilliseconds: 5, gate: { $0.query.contains("query ActivityText") }
            ) { query, variables in try await Self.answer(server, query: query, variables: variables) }
            let refresh = Task {
                try await probe.fetcher().readRefresh(
                    login: "rw", known: known, savedTextFacts: Self.unrelatedFacts, reusableViewerTeams: []
                )
            }
            await waitForCondition { probe.gatedRequests.count == 2 }
            probe.openGate()
            do {
                _ = try await refresh.value
                XCTFail("Expected a validation error")
            } catch {
                XCTAssertEqual(error as? GitHubReadError, .validation("first."), "seed \(seed)")
            }
        }
    }

    // MARK: Fixtures

    /// Facts of an activity no fixture has, so known PRs are read without text and every text is unread.
    private static let unrelatedFacts = [
        "UNRELATED": ActivityTextFacts(updatedAt: Date(timeIntervalSince1970: 0), mentionsViewer: false)
    ]

    /// One PR: C2 mentions the viewer, R1 is a summary with text, R2 has none and R_PENDING isn't submitted.
    private static func server(
        afterQuery: ((GitHubFixtureServer.Request, inout [String: Any]) -> Void)? = nil
    ) -> GitHubFixtureServer {
        var mention = Fixtures.comment("C2")
        mention["bodyHTML"] = mentionHTML
        var summary = Fixtures.review("R1", state: "COMMENTED")
        summary["bodyHTML"] = "<p>Summary</p>"
        summary["bodyText"] = "Summary"
        var pending = Fixtures.review("R_PENDING", state: "PENDING", author: "rw", viewerDidAuthor: true)
        pending["submittedAt"] = NSNull()
        return GitHubFixtureServer(pullRequests: [
            Fixtures.pullRequest(
                id: "PR",
                comments: Fixtures.connection(total: 3, nodes: [Fixtures.comment("C1"), mention, Fixtures.comment("C3")]),
                reviews: Fixtures.connection(total: 3, nodes: [summary, Fixtures.review("R2", state: "APPROVED"), pending]),
                threads: Fixtures.connection(total: 1, nodes: [
                    Fixtures.thread("T", comments: [Fixtures.comment("T1"), Fixtures.comment("T2")])
                ])
            )
        ], afterQuery: afterQuery)
    }

    private static func facts(_ pullRequest: PullRequest) -> [String: ActivityTextFacts] {
        PRActivityDetector.processedActivity(for: pullRequest).textFactsByActivityID ?? [:]
    }

    private static func refresh(
        _ server: GitHubFixtureServer,
        saved: [String: ActivityTextFacts]
    ) async throws -> PullRequest {
        let read = try await GitHubPullRequestFetcher(read: { query, variables in
            try await Self.answer(server, query: query, variables: variables)
        }).readRefresh(
            login: "rw", known: [Fixtures.discovery(id: "PR")], savedTextFacts: saved, reusableViewerTeams: []
        )
        return try XCTUnwrap(read.pullRequests.first?.pullRequest)
    }

    /// Discovery finds nothing, so the known PRs are the only ones.
    private static func answer(
        _ server: GitHubFixtureServer,
        query: String,
        variables: [String: GitHubQueryValue]
    ) async throws -> Data {
        guard query.contains("query DiscoverPullRequests") else {
            return try await server.read(query: query, variables: variables)
        }
        let empty: [String: Any] = [
            "issueCount": 0, "nodes": [],
            "pageInfo": ["startCursor": NSNull(), "endCursor": NSNull(), "hasPreviousPage": false, "hasNextPage": false]
        ]
        let lanes = GitHubDiscoveryLane.allCases.map { ($0.rawValue, empty) }
        return try JSONSerialization.data(withJSONObject: ["data": Dictionary(uniqueKeysWithValues: lanes)])
    }
}

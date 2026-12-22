import Foundation

enum GitHubPullRequestQueries {
    static let continuationPageSize = 100
    /// A thread-comment read without a cursor takes the thread's newest comments only. Older ones page at
    /// `continuationPageSize`.
    static let threadCommentFirstReadPageSize = 10
    /// Small batches answer faster and run side by side. Every batch of up to 20 PRs costs the same 1 point.
    static let hydrationBatchSize = 10
    static let continuationBatchSize = 20
    /// Thread-comment reads without a cursor batch on their own. Each returns at most
    /// `threadCommentFirstReadPageSize` comments, so a full batch stays small.
    static let threadCommentFirstReadBatchSize = 100
    /// Continuation batches one hydration batch sends together in one round. Independent of the read limiter's
    /// capacity, so a refresh's rounds don't change with it.
    static let continuationRoundWidth = 4
    static let activityTextBatchSize = 100

    static let pageInfoFields = "pageInfo { startCursor endCursor hasPreviousPage hasNextPage }"

    /// Node selections shared by hydration and every continuation of the same connection. GitHub takes much longer
    /// to answer with text than without it.
    static func conversationCommentFields(withText: Bool) -> String {
        "id url createdAt publishedAt updatedAt \(withText ? "bodyHTML " : "")viewerDidAuthor author { login __typename }"
    }
    static func inlineCommentFields(withText: Bool) -> String {
        "id url createdAt publishedAt updatedAt \(withText ? "bodyHTML " : "")state viewerDidAuthor author { login __typename } pullRequestReview { id }"
    }
    static func fullReviewFields(withText: Bool) -> String {
        "id url state submittedAt updatedAt \(withText ? "bodyHTML bodyText " : "")viewerDidAuthor author { login __typename }"
    }
    /// Latest opinionated reviews only decide changes requested and unknown review data, so they carry no summary content.
    static let opinionatedReviewFields = "id url state submittedAt viewerDidAuthor author { login __typename }"

    static func conversationCommentConnectionFields(withText: Bool) -> String {
        "totalCount \(pageInfoFields) nodes { \(conversationCommentFields(withText: withText)) }"
    }
    static func inlineCommentConnectionFields(withText: Bool) -> String {
        "totalCount \(pageInfoFields) nodes { \(inlineCommentFields(withText: withText)) }"
    }
    static func fullReviewConnectionFields(withText: Bool) -> String {
        "totalCount \(pageInfoFields) nodes { \(fullReviewFields(withText: withText)) }"
    }
    static let opinionatedReviewConnectionFields = "totalCount \(pageInfoFields) nodes { \(opinionatedReviewFields) }"
    /// Threads carry identity and state only. Each thread's comments are read through the continuation queue,
    /// because nested comment connections would multiply the PR read's cost.
    static let reviewThreadNodeFields = "id isResolved viewerCanResolve"

    static func completeNodeFields(withText: Bool) -> String { """
      id
      title
      number
      url
      state
      createdAt
      updatedAt
      headRefName
      headRefOid
      isDraft
      mergeable
      reviewDecision
      additions
      deletions
      statusCheckRollup { state }
      author { login avatarUrl(size: 64) __typename }
      repository { nameWithOwner isArchived }
      stack { id }
      comments(last: 10) { \(conversationCommentConnectionFields(withText: withText)) }
      reviews(last: 10) { \(fullReviewConnectionFields(withText: withText)) }
      latestOpinionatedReviews(last: 20) { \(opinionatedReviewConnectionFields) }
      reviewThreads(last: 100) { totalCount \(pageInfoFields) nodes { \(reviewThreadNodeFields) } }
      assignees(last: 20) {
        totalCount
        pageInfo { startCursor endCursor hasPreviousPage hasNextPage }
        nodes { id login avatarUrl(size: 64) }
      }
      reviewRequests(last: 20) {
        totalCount
        pageInfo { startCursor endCursor hasPreviousPage hasNextPage }
        nodes {
          id
          requestedReviewer {
            __typename
            ... on User { id login }
            ... on Team { id slug organization { login } }
          }
        }
      }
    """ }

    static func hydration(withText: Bool) -> String { """
      query CompletePullRequests($ids: [ID!]!) {
        nodes(ids: $ids) {
          ... on PullRequest {
            \(completeNodeFields(withText: withText))
          }
        }
      }
    """ }

    /// The text of comments and reviews that were read without it.
    static let activityText = """
      query ActivityText($ids: [ID!]!) {
        nodes(ids: $ids) {
          ... on IssueComment { id updatedAt bodyHTML }
          ... on PullRequestReviewComment { id updatedAt bodyHTML }
          ... on PullRequestReview { id updatedAt bodyHTML bodyText }
        }
      }
    """

    /// Only used when a lane in `discoveryPage` has more than 1,000 results.
    static let discoveryBounds = """
      query DiscoveryBounds(
        $authoredOldest: String!, $authoredNewest: String!,
        $assignedOldest: String!, $assignedNewest: String!,
        $directOldest: String!, $directNewest: String!,
        $teamOldest: String!, $teamNewest: String!
      ) {
        authoredOldest: search(query: $authoredOldest, type: ISSUE, first: 1) { nodes { ...DiscoveryIdentity } }
        authoredNewest: search(query: $authoredNewest, type: ISSUE, first: 1) { nodes { ...DiscoveryIdentity } }
        assignedOldest: search(query: $assignedOldest, type: ISSUE, first: 1) { nodes { ...DiscoveryIdentity } }
        assignedNewest: search(query: $assignedNewest, type: ISSUE, first: 1) { nodes { ...DiscoveryIdentity } }
        directOldest: search(query: $directOldest, type: ISSUE, first: 1) { nodes { ...DiscoveryIdentity } }
        directNewest: search(query: $directNewest, type: ISSUE, first: 1) { nodes { ...DiscoveryIdentity } }
        teamOldest: search(query: $teamOldest, type: ISSUE, first: 1) { nodes { ...DiscoveryIdentity } }
        teamNewest: search(query: $teamNewest, type: ISSUE, first: 1) { nodes { ...DiscoveryIdentity } }
      }
      fragment DiscoveryIdentity on PullRequest {
        id number createdAt repository { nameWithOwner }
      }
    """

    static let discoveryPage = """
      query DiscoverPullRequests(
        $authoredQuery: String!, $authoredCursor: String,
        $assignedQuery: String!, $assignedCursor: String,
        $directQuery: String!, $directCursor: String,
        $teamQuery: String!, $teamCursor: String
      ) {
        authored: search(query: $authoredQuery, type: ISSUE, first: 100, after: $authoredCursor) {
          issueCount pageInfo { startCursor endCursor hasPreviousPage hasNextPage }
          nodes { ...DiscoveryIdentity }
        }
        assigned: search(query: $assignedQuery, type: ISSUE, first: 100, after: $assignedCursor) {
          issueCount pageInfo { startCursor endCursor hasPreviousPage hasNextPage }
          nodes { ...DiscoveryIdentity }
        }
        direct: search(query: $directQuery, type: ISSUE, first: 100, after: $directCursor) {
          issueCount pageInfo { startCursor endCursor hasPreviousPage hasNextPage }
          nodes { ...DiscoveryIdentity }
        }
        team: search(query: $teamQuery, type: ISSUE, first: 100, after: $teamCursor) {
          issueCount pageInfo { startCursor endCursor hasPreviousPage hasNextPage }
          nodes { ...DiscoveryIdentity }
        }
      }
      fragment DiscoveryIdentity on PullRequest {
        id number createdAt repository { nameWithOwner }
      }
    """

    /// Page sizes for the viewer-teams queries. GitHub multiplies nested `first` values when it checks a query
    /// against its 500,000 node limit, so these stay small enough for the nested selection to pass.
    static let viewerOrganizationPageSize = 20
    static let viewerTeamsPerOrganizationPageSize = 50
    static let organizationViewerTeamsPageSize = 100
    static let teamAncestorsPageSize = 20

    /// The viewer's direct teams in one org page, with each team's full ancestor chain.
    static let viewerTeamConnectionFields = """
      pageInfo { hasNextPage endCursor }
      nodes {
        id slug avatarUrl(size: 64) parentTeam { id }
        ancestors(first: \(teamAncestorsPageSize)) {
          pageInfo { hasNextPage }
          nodes { id slug avatarUrl(size: 64) parentTeam { id } }
        }
      }
    """

    static let viewerTeams = """
      query ViewerTeams($login: String!, $orgCursor: String) {
        viewer {
          organizations(first: \(viewerOrganizationPageSize), after: $orgCursor) {
            pageInfo { hasNextPage endCursor }
            nodes {
              login
              avatarUrl(size: 64)
              teams(first: \(viewerTeamsPerOrganizationPageSize), userLogins: [$login]) { \(viewerTeamConnectionFields) }
            }
          }
        }
      }
    """

    /// Only used for an org whose first page of the viewer's teams in `viewerTeams` has more pages.
    static let organizationViewerTeams = """
      query OrganizationViewerTeams($org: String!, $login: String!, $cursor: String) {
        organization(login: $org) {
          teams(first: \(organizationViewerTeamsPageSize), after: $cursor, userLogins: [$login]) {
            \(viewerTeamConnectionFields)
          }
        }
      }
    """

    static let stackEntriesPageSize = 100
    static let stackBatchSize = 20

    /// Entries keep their PR summary only; members MergeHawk doesn't otherwise discover get no full read.
    static let stackEntryConnectionFields = """
      totalCount
      pageInfo { hasNextPage endCursor }
      nodes {
        position
        pullRequest { id number title url state isDraft author { login avatarUrl(size: 64) } }
      }
    """

    static let pullRequestStacks = """
      query PullRequestStacks($ids: [ID!]!) {
        nodes(ids: $ids) {
          ... on PullRequestStack {
            id
            size
            entries(first: \(stackEntriesPageSize)) { \(stackEntryConnectionFields) }
          }
        }
      }
    """

    /// Only used for a stack whose entries in `pullRequestStacks` have more pages.
    static let pullRequestStackEntries = """
      query PullRequestStackEntries($id: ID!, $cursor: String!) {
        node(id: $id) {
          ... on PullRequestStack {
            entries(first: \(stackEntriesPageSize), after: $cursor) { \(stackEntryConnectionFields) }
          }
        }
      }
    """

    static let searchPage = """
      query SearchPullRequests($query: String!, $cursor: String) {
        search(query: $query, type: ISSUE, first: 100, after: $cursor) {
          issueCount
          pageInfo { startCursor endCursor hasPreviousPage hasNextPage }
          nodes { ... on PullRequest { id number createdAt repository { nameWithOwner } } }
        }
      }
    """
}

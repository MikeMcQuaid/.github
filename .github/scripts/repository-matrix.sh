#!/bin/bash
set -euo pipefail

for delay in 0 1 2 4 8 16; do
  ((SECONDS + delay < 60)) || break
  sleep "$delay"

  # Buffer all pages so a failed attempt cannot publish a partial matrix.
  # shellcheck disable=SC2016 # GitHub expands the GraphQL variables.
  if pages=$(timeout 15 gh api graphql --paginate -f owner="${GITHUB_REPOSITORY_OWNER}" -f query='
    query($owner: String!, $endCursor: String) {
      repositoryOwner(login: $owner) {
        repositories(
          first: 100, after: $endCursor, ownerAffiliations: [OWNER],
          visibility: PUBLIC, isFork: false, isArchived: false
        ) {
          pageInfo { hasNextPage endCursor }
          nodes {
            nameWithOwner
            ruby: object(expression: "HEAD:.ruby-version") { __typename }
            dependabot: object(expression: "HEAD:.github/dependabot.yml") { __typename }
          }
        }
      }
    }'); then
    jq -sr '
      [.[].data.repositoryOwner.repositories.nodes[]
       | select(.ruby.__typename == "Blob" or .dependabot.__typename == "Blob")
       | .nameWithOwner]
      | "matrix=\(tojson)"' <<< "$pages" >> "${GITHUB_OUTPUT}"
    exit 0
  fi
done

echo "::error::Could not generate repository matrix" >&2
exit 1

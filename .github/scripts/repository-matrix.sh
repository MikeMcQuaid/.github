#!/bin/bash
set -euo pipefail

gh api --paginate "users/${GITHUB_REPOSITORY_OWNER}/repos?per_page=100&type=owner" \
  --jq '.[] | select(.fork == false and .archived == false and .private == false) | .full_name' |
  while IFS= read -r repository; do
    for path in .ruby-version .github/dependabot.yml; do
      status=$(curl --silent --show-error --location --output /dev/null --write-out '%{http_code}' \
        "https://raw.githubusercontent.com/${repository}/HEAD/${path}")
      case "$status" in
        200)
          echo "$repository"
          break
          ;;
        404) ;;
        *)
          echo "::error::Could not check ${repository}/${path} (HTTP ${status})" >&2
          exit 1
          ;;
      esac
    done
  done | jq -Rnr '"matrix=\([inputs] | tojson)"' >> "${GITHUB_OUTPUT}"

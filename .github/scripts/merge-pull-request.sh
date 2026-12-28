#!/bin/bash
set -euo pipefail

pr=${1:?Missing pull request number}
sha=${2:?Missing head commit}
if [[ "$JEKYLL_TESTS" == false ]]; then
  gh pr merge "$pr" --auto --merge --match-head-commit "$sha"
  exit
fi

# GitHub can merge immediately before the Jekyll tests have started.
while true; do
  run=$(gh api "repos/$GH_REPO/actions/workflows/tests.yml/runs?event=pull_request&head_sha=$sha&per_page=1" \
    --jq '.workflow_runs[0].id // empty')
  result=pending
  if [[ -n "$run" ]]; then
    result=$(gh api "repos/$GH_REPO/actions/runs/$run/jobs" \
      --jq 'first(.jobs[] | select(.name == "tests") | .conclusion) // "pending"')
  fi
  case "$result" in
    success)
      gh pr merge "$pr" --merge --match-head-commit "$sha"
      exit
      ;;
    pending)
      # Dependabot retries on its next scheduled run. New sync PRs get one attempt.
      [[ "${3:-}" == --wait ]] || exit 0
      sleep 30
      ;;
    *)
      echo "::error::Jekyll tests for $GH_REPO#$pr concluded with $result" >&2
      exit 1
      ;;
  esac
done

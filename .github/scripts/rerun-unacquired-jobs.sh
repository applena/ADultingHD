#!/usr/bin/env bash
# Rerun the failed jobs of a run only when every one of them failed because
# GitHub never gave it a runner. Such a job has run no step, so retrying it
# cannot hide a test failure. Needs REPO, RUN_ID, RUN_ATTEMPT, WORKFLOW_ID and
# BRANCH, plus a GH_TOKEN with actions:write and checks:read.
set -euo pipefail

not_acquired="The job was not acquired by Runner of type hosted"

# Attempts 2 and 3 are the two retries.
if (( RUN_ATTEMPT > 2 )); then
  echo "Attempt $RUN_ATTEMPT: already retried twice."
  exit 0
fi

# Rerunning an older run would take the concurrency slot of a newer one and
# cancel its queued jobs.
latest=$(gh api "repos/$REPO/actions/workflows/$WORKFLOW_ID/runs?branch=$BRANCH&per_page=1" \
  --jq '.workflow_runs[0].id')
if [[ "$latest" != "$RUN_ID" ]]; then
  echo "Run $RUN_ID is superseded by run $latest."
  exit 0
fi

jobs=$(gh api "repos/$REPO/actions/runs/$RUN_ID/attempts/$RUN_ATTEMPT/jobs?per_page=100" \
  --jq '.jobs[] | select(.conclusion != "success" and .conclusion != "skipped") | .id')
if [[ -z "$jobs" ]]; then
  echo "No failed jobs."
  exit 0
fi

for job in $jobs; do
  messages=$(gh api "repos/$REPO/check-runs/$job/annotations" --jq '.[].message')
  if [[ "$messages" != *"$not_acquired"* ]]; then
    echo "Job $job failed for another reason; not retrying."
    exit 0
  fi
done

echo "Rerunning the jobs of run $RUN_ID that got no runner."
gh run rerun "$RUN_ID" --repo "$REPO" --failed

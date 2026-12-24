#!/bin/bash
# Runs a nightly release again while GitHub has no Mac for it: retry-nightly.sh RUN_ID
set -euo pipefail

run_id="$1"
run="repos/$GITHUB_REPOSITORY/actions/runs/$run_id"
retries=4
wait_seconds="${NIGHTLY_RETRY_WAIT_SECONDS:-1800}"
poll_seconds="${NIGHTLY_RETRY_POLL_SECONDS:-60}"

only_lacked_a_runner() {
    # GitHub reports a job that no machine picked up with runner 0. A job that ran and failed has a
    # real runner, and running that one again could release a build whose tests fail intermittently.
    [[ "$(gh api "$run/jobs?per_page=100" --jq '
        [.jobs[] | select(.conclusion != "success" and .conclusion != "skipped")]
        | length > 0 and all(.runner_id == 0)')" == true ]]
}

attempt() {
    gh api "$run" --jq '.run_attempt'
}

finished_after() {
    [[ "$(gh api "$run" --jq "(.run_attempt > $1) and .status == \"completed\"")" == true ]]
}

for ((retry = 1; retry <= retries; retry++)); do
    if ! only_lacked_a_runner; then
        echo "Nothing left to retry."
        exit
    fi
    echo "No Mac was free. Retry $retry of $retries starts in $wait_seconds seconds."
    sleep "$wait_seconds"
    previous="$(attempt)"
    gh run rerun "$run_id" --failed
    until finished_after "$previous"; do sleep "$poll_seconds"; done
done
echo "Retries are used up."

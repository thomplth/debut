#!/bin/bash
set -euo pipefail

cd "$(dirname "$0")/../.."
repo_root="$PWD"
workflow=".github/workflows/release-nightly-retry.yml"
fixture="$(mktemp -d)"
trap 'rm -rf "$fixture"' EXIT
failures=0

fail() {
    echo "FAIL: $1" >&2
    failures=$((failures + 1))
}

succeeded='{"name":"plan","conclusion":"success","runner_id":7}'
skipped='{"name":"publish","conclusion":"skipped","runner_id":null}'
without_runner='{"name":"ci / test","conclusion":"cancelled","runner_id":0}'
failed_test='{"name":"e2e / e2e","conclusion":"failure","runner_id":9}'

mkdir -p "$fixture/bin"
cat > "$fixture/bin/gh" <<'GH'
#!/bin/bash
set -euo pipefail
attempt="$(cat "$FIXTURE/attempt")"
if [[ "$1 $2" == "run rerun" ]]; then
    [[ "$*" == "run rerun 42 --failed" ]] || exit 64
    echo $((attempt + 1)) > "$FIXTURE/attempt"
    exit
fi
[[ "$1" == api ]] || exit 64
filter="${*: -1}"
case "$2" in
    */runs/42/jobs*) printf '{"jobs":[%s]}' "$(cat "$FIXTURE/jobs.$attempt")" | jq -r "$filter" ;;
    */runs/42) printf '{"run_attempt":%s,"status":"completed"}' "$attempt" | jq -r "$filter" ;;
    *) exit 64 ;;
esac
GH
chmod +x "$fixture/bin/gh"

attempts_after() {
    local number=0
    rm -f "$fixture"/jobs.*
    for jobs in "$@"; do
        number=$((number + 1))
        echo "$jobs" > "$fixture/jobs.$number"
    done
    echo 1 > "$fixture/attempt"
    FIXTURE="$fixture" PATH="$fixture/bin:$PATH" GITHUB_REPOSITORY=owner/repo \
        NIGHTLY_RETRY_WAIT_SECONDS=0 NIGHTLY_RETRY_POLL_SECONDS=0 \
        "$repo_root/scripts/retry-nightly.sh" 42 > "$fixture/output" 2>&1 \
        || { echo "exit $?: $(cat "$fixture/output")"; return; }
    cat "$fixture/attempt"
}

expect_attempts() {
    local expected="$1" message="$2"
    shift 2
    local actual
    actual="$(attempts_after "$@")"
    [[ "$actual" == "$expected" ]] || fail "$message (expected $expected attempts, got $actual)"
}

expect_attempts 2 "a nightly that never got a Mac must run again until it passes" \
    "$succeeded,$without_runner,$skipped" "$succeeded,$succeeded"
expect_attempts 3 "a nightly must keep trying while no Mac is free" \
    "$succeeded,$without_runner" "$without_runner" "$succeeded"
expect_attempts 1 "a nightly whose tests failed must not run again" \
    "$succeeded,$failed_test,$skipped"
expect_attempts 1 "a test failure must stand even when another job never got a Mac" \
    "$without_runner,$failed_test"
expect_attempts 2 "a test failure in a retry must end the retries" \
    "$without_runner" "$failed_test"
expect_attempts 5 "retries must end when no Mac becomes free" \
    "$without_runner" "$without_runner" "$without_runner" "$without_runner" "$without_runner" "$succeeded"

if [[ -f "$workflow" ]]; then
    grep -q "workflows: \[Nightly Release\]" "$workflow" || fail "the retry must follow the nightly release"
    grep -q "workflow_run.conclusion == 'failure'" "$workflow" || fail "a cancelled nightly must stay cancelled"
    grep -q "workflow_run.run_attempt == 1" "$workflow" || fail "a retry must not start retries of its own"
    grep -q '^  actions: write$' "$workflow" || fail "the retry must be allowed to run the nightly again"
    grep -q 'scripts/retry-nightly\.sh' "$workflow" || fail "the retry must use the tested script"
else
    fail "missing $workflow"
fi

[[ "$failures" -eq 0 ]] || exit 1
echo "Nightly retry tests passed"

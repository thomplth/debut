#!/bin/bash
set -euo pipefail
cd "$(dirname "$0")/../.."
work="$(mktemp -d)"
trap 'rm -rf "$work"' EXIT
export DEBUT_CI_HOST=test-machine DEBUT_REMOTE_RUNS_DIR="$work/runs" TRACE="$work/trace"
mkdir -p "$work/scripts" "$work/bin" "$work/products/Debut.app" "$work/Sources/DebutE2E"
cp scripts/remote-e2e.sh "$work/scripts/"
cp Sources/DebutE2E/Scenarios.swift "$work/Sources/DebutE2E/"
touch "$work/products/DebutE2E"
chmod +x "$work/products/DebutE2E"
cat > "$work/scripts/build-app.sh" <<'EOF'
#!/bin/bash
echo build >> "$TRACE"
echo "Built product: $PWD/products/DebutE2E"
echo "Built: $PWD/products/Debut.app"
EOF
cat > "$work/bin/ssh" <<'EOF'
#!/bin/bash
echo "ssh $*" >> "$TRACE"
if [[ "$*" == *"ci-lock run desktop"* ]]; then
    cat > guest
    exit "${GUEST_EXIT:-0}"
fi
EOF
cat > "$work/bin/rsync" <<'EOF'
#!/bin/bash
echo "rsync $*" >> "$TRACE"
if [[ "$*" == *"/results/"* ]]; then
    [[ -z "${TRANSFER_FAILURE:-}" ]] || exit 1
    if [[ -n "${SUITE_STARTED:-}" ]]; then touch "${!#}/suite-started"; fi
fi
EOF
chmod +x "$work/bin/"* "$work/scripts/build-app.sh"
export PATH="$work/bin:$PATH"

fail() { echo "FAIL: $*" >&2; exit 1; }
run_remote() { (cd "$work" && scripts/remote-e2e.sh run "$@") > "$work/output" 2>&1; }

for option in '--groups unknown' '--scenarios missing' '--groups permissions' '--scenarios baseline,,space-switch'; do
    run_remote "${option%% *}" "${option#* }" && fail "$option must be rejected"
    [[ ! -e "$TRACE" ]] || fail "$option must be rejected before building or contacting the host"
done
run_remote --scenarios click-to-key-switch --duration-profile ordinary --no-gallery || fail "$(cat "$work/output")"
grep -q 'products/DebutE2E' "$TRACE" || fail "the runner must ship the freshly built driver"
grep -q 'ci-lock run desktop.*ordinary off none click-to-key-switch' "$TRACE" || fail "the lock must cover the selected scenario"
for step in 'lsregister -f' 'hasCompletedOnboarding -bool true' 'setupPermissionReturn' 'provision-desktops 4' 'switch-to-desktop 0' 'state.eventTapRunning' 'state.windowsInActiveSpace' 'DEBUT_E2E_REMOTE=1' 'defaults delete com.apple.dock mru-spaces' 'reset-desktops'; do
    grep -Fq "$step" "$work/guest" || fail "remote session is missing $step"
done
grep -q 'environment\["DEBUT_E2E_REMOTE"\]' Sources/DebutE2E/main.swift || fail "only the SSH session should use direct launches"
: > "$TRACE"
TRANSFER_FAILURE=1 run_remote --groups smoke && fail "losing evidence must fail the run"
if grep -q 'rm -rf' "$TRACE"; then fail "failed downloads must retain remote evidence"; fi
grep -q 'setup_failure' "$work"/runs/*/report.json || fail "lost evidence must be classified as a setup failure"
SUITE_STARTED=1 GUEST_EXIT=1 run_remote --groups smoke && fail "a failed suite must fail verification"
report="$(sed -n 's/^evidence: //p' "$work/output")/report.json"
grep -q '"result":"failed"' "$report" || fail "a failed check must not get a setup retry"
echo "Remote E2E contracts passed"

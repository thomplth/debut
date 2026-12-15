#!/bin/bash
set -euo pipefail

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
PROJECT_DIR="$(dirname "$SCRIPT_DIR")"
CI_HOST="${DEBUT_CI_HOST:-mbp-ci}"
RUNS_DIR="${DEBUT_REMOTE_RUNS_DIR:-$HOME/Library/Caches/Debut/RemoteE2E/runs}"
KNOWN_GROUPS="smoke overlay-input drag-drop desktop-navigation fullscreen window-moves window-lifecycle onboarding rendering permissions"

DURATION_PROFILE="${DEBUT_E2E_DURATION_PROFILE:-full}"
GALLERY_CAPTURE=on
SELECTED_GROUPS=all
SELECTED_SCENARIOS=none

usage() {
    cat <<EOF
Usage: scripts/remote-e2e.sh <run|status> [options]
       scripts/remote-e2e.sh run [--groups <group,...>] [--scenarios <id,...>]
                                 [--duration-profile ordinary|full] [--no-gallery]

Runs DebutE2E on the dedicated macOS host \$DEBUT_CI_HOST (default: mbp-ci) under
ci-lock's desktop pool. The logged-in ci account must be disposable. Runs replace
its Debut app and data, close TextEdit, and apply the CI host profile.
Grant Accessibility and Screen Recording to sshd-keygen-wrapper on $CI_HOST.
Use Tart for the permissions group, which requires SIP to be disabled.
EOF
}

validate_selection() {
    local kind="$1" selection="$2" known="$3" item
    if [[ ! "$selection" =~ ^[a-z0-9-]+(,[a-z0-9-]+)*$ ]]; then
        echo "Invalid $kind list: $selection" >&2
        exit 2
    fi
    for item in ${selection//,/ }; do
        if [[ " $known " != *" $item "* ]]; then
            echo "Unknown $kind: $item" >&2
            exit 2
        fi
    done
}

parse_run_options() {
    local groups_given=false
    while (( $# > 0 )); do
        case "$1" in
            --duration-profile)
                DURATION_PROFILE="${2:?--duration-profile needs ordinary or full}"
                shift 2
                ;;
            --no-gallery) GALLERY_CAPTURE=off; shift ;;
            --groups)
                SELECTED_GROUPS="${2:?--groups needs a value}"
                validate_selection group "$SELECTED_GROUPS" "$KNOWN_GROUPS"
                groups_given=true
                shift 2
                ;;
            --scenarios)
                SELECTED_SCENARIOS="${2:?--scenarios needs a value}"
                local scenarios
                scenarios="$(sed -n 's/^ *\.init(id: "\([a-z0-9-]*\)".*/\1/p' "$PROJECT_DIR/Sources/DebutE2E/Scenarios.swift" | tr '\n' ' ')"
                validate_selection scenario "$SELECTED_SCENARIOS" "$scenarios"
                shift 2
                ;;
            *) echo "Unknown option: $1" >&2; usage >&2; exit 2 ;;
        esac
    done
    if [[ "$DURATION_PROFILE" != ordinary && "$DURATION_PROFILE" != full ]]; then
        echo "The duration profile must be ordinary or full, not '$DURATION_PROFILE'." >&2
        exit 2
    fi
    if [[ "$SELECTED_SCENARIOS" != none && "$groups_given" == false ]]; then
        SELECTED_GROUPS=none
    fi
}

show_status() {
    echo "Remote CI host: $CI_HOST"
    ssh -o BatchMode=yes "$CI_HOST" 'echo "Host: $(scutil --get LocalHostName) ($(sw_vers -productVersion), $(uname -m))"; echo "Console user: $(stat -f %Su /dev/console)"; ci-lock status desktop'
}

report_run() {
    printf '{"result":"%s","host":"%s","groups":"%s","scenarios":"%s","durationProfile":"%s","permissions":"unsupported"}\n' \
        "$result" "$CI_HOST" "$SELECTED_GROUPS" "$SELECTED_SCENARIOS" "$DURATION_PROFILE" > "$run_dir/report.json"
    echo "evidence: $run_dir"
}

run_remote_e2e() {
    local suite_groups=""
    if [[ "$SELECTED_GROUPS" == all ]]; then
        suite_groups=all
        echo "Note: skipping SIP-off 'permissions' TCC.db journey on bare-metal host $CI_HOST."
    elif [[ "$SELECTED_GROUPS" != none ]]; then
        for g in ${SELECTED_GROUPS//,/ }; do
            if [[ "$g" == permissions ]]; then
                echo "Note: skipping SIP-off 'permissions' TCC.db journey on bare-metal host $CI_HOST."
            else
                suite_groups="${suite_groups:+$suite_groups,}$g"
            fi
        done
    fi

    if [[ -z "$suite_groups" && "$SELECTED_SCENARIOS" == none ]]; then
        echo "Permissions require the SIP-off Tart guest. Run scripts/tart-e2e.sh run --groups permissions." >&2
        exit 2
    fi

    local run_id remote_dir
    run_id="$(date -u +%Y%m%dT%H%M%S)-$$"
    run_dir="$RUNS_DIR/$run_id"
    mkdir -p "$run_dir/results"
    remote_dir="ci-work/debut-e2e/$run_id"
    result=setup_failure
    trap report_run EXIT

    local build_log="$run_dir/build.log" app_bundle e2e_bin
    DEBUT_BUILD_PRODUCTS="Debut DebutE2E" "$PROJECT_DIR/scripts/build-app.sh" | tee "$build_log"
    app_bundle="$(sed -n 's/^Built: //p' "$build_log")"
    e2e_bin="$(sed -n 's/^Built product: \(.*\/DebutE2E\)$/\1/p' "$build_log")"
    if [[ ! -d "$app_bundle" || ! -x "$e2e_bin" || "${app_bundle##*/}" != Debut.app ]]; then
        echo "Missing Debut.app or DebutE2E in build output." >&2
        exit 1
    fi

    echo "Syncing artifacts to $CI_HOST:~/$remote_dir..."
    ssh -o BatchMode=yes "$CI_HOST" "mkdir -p ~/$remote_dir"
    rsync -az "$app_bundle" "$CI_HOST:~/$remote_dir/"
    rsync -az "$e2e_bin" "$PROJECT_DIR/scripts/host-profile.sh" "$CI_HOST:~/$remote_dir/"

    local status

    echo "Running DebutE2E on $CI_HOST (groups=${suite_groups:-none}, scenarios=$SELECTED_SCENARIOS, profile=$DURATION_PROFILE)..."
    set +e
    ssh -o BatchMode=yes "$CI_HOST" \
        "ci-lock run desktop --label $(printf %q "debut-e2e ${suite_groups:-$SELECTED_SCENARIOS}") -- bash -s" \
        "$remote_dir" Debut.app "$DURATION_PROFILE" "$GALLERY_CAPTURE" "${suite_groups:-none}" "$SELECTED_SCENARIOS" \
        <<'REMOTE_EOF' 2>&1 | tee "$run_dir/guest.log"
set -euo pipefail
remote_dir="$HOME/$1"
app_name="$2"
duration_profile="$3"
gallery_capture="$4"
suite_groups="$5"
selected_scenarios="$6"
results_dir="$remote_dir/results"
mkdir -p "$results_dir"

me="$(id -un)"
console_user="$(stat -f %Su /dev/console)"
if [[ "$me" != ci || "$console_user" != "$me" || "$app_name" != Debut.app ]]; then
    echo "Expected a dedicated ci desktop, got SSH user $me and console user $console_user." >&2
    exit 1
fi
if ! swift -e 'import CoreGraphics; import Foundation
guard let session = CGSessionCopyCurrentDictionary() as? [String:Any],
      session["CGSSessionScreenIsLocked"] as? Bool != true else { exit(1) }'; then
    echo "Cannot confirm an unlocked desktop on $HOSTNAME." >&2
    exit 2
fi

app_path="$HOME/Applications/$app_name"
e2e_bin="$remote_dir/DebutE2E"
fixture_dir="$remote_dir/fixtures"
support_dir="$HOME/Library/Application Support/Debut"
diagnostic="$support_dir/diagnostic.json"
export DEBUT_E2E_REMOTE=1
original_mru="$(defaults read com.apple.dock mru-spaces 2>/dev/null || echo absent)"
initial_desktops="$("$e2e_bin" desktop-count)"
[[ "$initial_desktops" =~ ^[1-9][0-9]*$ ]] || { echo "Invalid desktop count: $initial_desktops" >&2; exit 1; }

stop_apps() {
    pkill -u "$(id -u)" -x Debut 2>/dev/null || true
    pkill -u "$(id -u)" -x TextEdit 2>/dev/null || true
    local deadline=$((SECONDS + 15))
    while pgrep -u "$(id -u)" -x 'Debut|TextEdit' >/dev/null; do
        (( SECONDS < deadline )) || { echo "Debut or TextEdit did not exit." >&2; return 1; }
        sleep 0.25
    done
}

cleanup() {
    local status=$?
    set +e
    stop_apps || status=1
    if [[ -d /tmp/debut-e2e-screenshots ]]; then
        ditto /tmp/debut-e2e-screenshots "$results_dir/screenshots" || status=1
    fi
    if [[ -f "$diagnostic" ]]; then cp "$diagnostic" "$results_dir/" || status=1; fi
    if [[ -f /tmp/debut-e2e-results/suite.json ]]; then
        cp /tmp/debut-e2e-results/suite.json "$results_dir/" || status=1
    fi
    if [[ "$initial_desktops" == 1 ]]; then "$e2e_bin" reset-desktops || status=1; fi
    if [[ "$original_mru" == absent ]]; then
        defaults delete com.apple.dock mru-spaces || status=1
    else
        defaults write com.apple.dock mru-spaces -bool "$original_mru" || status=1
    fi
    killall Dock || status=1
    exit "$status"
}

stop_apps
mkdir -p "$HOME/Applications" "$fixture_dir"
rm -rf /tmp/debut-e2e-screenshots /tmp/debut-e2e-results "$support_dir" "$app_path"
ditto "$remote_dir/$app_name" "$app_path"
/System/Library/Frameworks/CoreServices.framework/Frameworks/LaunchServices.framework/Support/lsregister -f "$app_path"
defaults write com.thomplth.Debut hasCompletedOnboarding -bool true
for key in setupCheckpoint onboardingCheckpoint tutorialCheckpoint setupPermissionReturn; do
    defaults delete com.thomplth.Debut "$key" 2>/dev/null || true
done

defaults write com.apple.dock mru-spaces -bool false
trap cleanup EXIT
trap 'exit 130' HUP INT TERM
old_dock="$(pgrep -x Dock || true)"
killall Dock
deadline=$((SECONDS + 30))
while :; do
    dock="$(pgrep -x Dock || true)"
    [[ -n "$dock" && "$dock" != "$old_dock" ]] && break
    (( SECONDS < deadline )) || { echo "Dock did not restart (previous=$old_dock current=$dock)." >&2; exit 1; }
    sleep 0.25
done

DEBUT_HOST_PROFILE_DISPOSABLE=1 bash "$remote_dir/host-profile.sh" apply --out "$results_dir/profile.json"
"$e2e_bin" provision-desktops 4
"$e2e_bin" switch-to-desktop 0
rm -f "$diagnostic"
for name in one two; do
    printf 'Debut E2E fixture %s\n' "$name" > "$fixture_dir/$name.txt"
    open -na TextEdit "$fixture_dir/$name.txt" --args -ApplePersistenceIgnoreState YES
done

export DEBUT_FORCE_DISPLAY_STACK_INDICATOR=1
"$app_path/Contents/MacOS/Debut" --force-display-stack-indicator >"$results_dir/debut.log" 2>&1 </dev/null &
deadline=$((SECONDS + 45))
while :; do
    tap="$(plutil -extract state.eventTapRunning raw -o - "$diagnostic" 2>/dev/null || true)"
    windows="$(plutil -extract state.windowsInActiveSpace raw -o - "$diagnostic" 2>/dev/null || true)"
    if [[ "$tap" == true && "$windows" =~ ^[0-9]+$ ]] && (( windows >= 2 )); then break; fi
    if (( SECONDS >= deadline )); then
        echo "Debut did not become ready (eventTapRunning=$tap windowsInActiveSpace=$windows)." >&2
        exit 1
    fi
    sleep 0.5
done

suite_args=()
if [[ "$suite_groups" != none && "$suite_groups" != all ]]; then
    suite_args+=(--groups "$suite_groups")
fi
if [[ "$selected_scenarios" != none ]]; then
    suite_args+=(--scenarios "$selected_scenarios")
fi

touch "$results_dir/suite-started"
env GITHUB_ACTIONS= DEBUT_E2E_DISPOSABLE_SESSION=1 \
    DEBUT_E2E_FIXTURE_DIR="$fixture_dir" \
    DEBUT_E2E_DURATION_PROFILE="$duration_profile" \
    "$e2e_bin" ${suite_args[@]+"${suite_args[@]}"}

if [[ "$gallery_capture" == on ]]; then
    "$e2e_bin" capture-desktop-indicator-glass
fi

REMOTE_EOF
    status="${PIPESTATUS[0]}"
    set -e

    if ! rsync -az "$CI_HOST:~/$remote_dir/results/" "$run_dir/results/"; then
        echo "Could not retrieve evidence. Retained $CI_HOST:~/$remote_dir" >&2
        exit 1
    fi
    ssh -o BatchMode=yes "$CI_HOST" "rm -rf ~/$remote_dir"
    if (( status == 0 )); then
        result=passed
    elif [[ -f "$run_dir/results/suite-started" ]]; then
        result=failed
    fi
    return "$status"
}

if [[ ! "$CI_HOST" =~ ^[a-zA-Z0-9_][a-zA-Z0-9_.@-]*$ ]]; then
    echo "Expected an SSH host alias." >&2
    exit 2
fi

case "${1:-}" in
    run) shift; parse_run_options "$@"; run_remote_e2e ;;
    status) show_status ;;
    -h|--help|help) usage ;;
    *) usage >&2; exit 2 ;;
esac

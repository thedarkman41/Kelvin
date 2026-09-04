#!/usr/bin/env bash
#
# shipit.sh — build, commit, relaunch, and push Kelvin in one command.
# Same shape as Beacon's Scripts/shipit.sh: path proof, build-before-commit,
# secret scan, reviewable commit body, relaunch-and-verify, PAT push.
#
# Usage:
#   Scripts/shipit.sh                 # build (if source changed) + commit + relaunch + push
#   Scripts/shipit.sh -m "Subject"    # subject on the command line
#   Scripts/shipit.sh --only PATH     # commit ONLY these paths (repeatable)
#   Scripts/shipit.sh --no-relaunch   # commit + push, leave the running app alone
#   Scripts/shipit.sh --relaunch      # relaunch even when no source changed
#   Scripts/shipit.sh --relaunch-only # build + restart the app, commit nothing
#   Scripts/shipit.sh --no-push       # commit (+ relaunch), do not push
#
# Version: the marketing version is the VERSION file (edit it by hand to bump
# it). The build number is `git rev-list --count HEAD` and the short commit
# hash is stamped into Info.plist by build-app.sh (KelvinGitCommit). Because
# the build runs BEFORE the commit — so the commit is known to compile — a
# shipped binary reports the parent commit with a "-dirty" suffix; that is the
# commit this script made right after building it.
#
# Commit message: write Scripts/.commit-body.txt (subject on line 1, blank
# line 2, body below), or pass -m "Subject". An empty subject is refused, never
# defaulted. The body file is archived after a successful commit so the next
# run can't silently reuse it.
#
# Relaunch: SIGTERM first (Kelvin quits cleanly on it: caffeinate stopped,
# clean-exit line logged, sentinel removed), then through the launch agent
# when it is loaded (launchctl kickstart gui/$UID/com.darkstar.Kelvin),
# otherwise open. A process that ignores SIGTERM for 8 s is killed. Proven by
# the "launch:" line the new process writes to ~/Library/Logs/Kelvin/kelvin.log.
# Only Kelvin itself is restarted — never a shared daemon.
#
# Push: via the shared ../gh-push.sh (PAT through GIT_ASKPASS; the token never
# touches .git/config), else a plain `git push`.
#
set -euo pipefail

# ── Locate the repo and PROVE it before doing anything ──
SCRIPT_PATH="${BASH_SOURCE[0]}"
while [ -L "$SCRIPT_PATH" ]; do
    LINK_TARGET="$(readlink "$SCRIPT_PATH")"
    case "$LINK_TARGET" in
        /*) SCRIPT_PATH="$LINK_TARGET" ;;
        *)  SCRIPT_PATH="$(dirname "$SCRIPT_PATH")/$LINK_TARGET" ;;
    esac
done
SCRIPT_DIR="$(cd "$(dirname "$SCRIPT_PATH")" && pwd -P)"
REPO_DIR="$(cd "$SCRIPT_DIR/.." && pwd -P)"
cd "$REPO_DIR"

if ! git rev-parse --git-dir >/dev/null 2>&1; then
    echo "error: $REPO_DIR is not a git repository" >&2; exit 1
fi
GIT_ROOT="$(git rev-parse --show-toplevel)"
if [ "$GIT_ROOT" != "$REPO_DIR" ]; then
    echo "error: refusing to run — git root is $GIT_ROOT but this script belongs to $REPO_DIR" >&2
    exit 1
fi
if [ ! -f "$REPO_DIR/Sources/KelvinApp.swift" ] || [ ! -f "$REPO_DIR/VERSION" ]; then
    echo "error: $REPO_DIR does not look like the Kelvin repo (no Sources/KelvinApp.swift + VERSION)" >&2; exit 1
fi
echo "Repo: $REPO_DIR"

APP_BUNDLE="$REPO_DIR/build/Kelvin.app"
AGENT="gui/$(id -u)/com.darkstar.Kelvin"
DIAG_LOG="$HOME/Library/Logs/Kelvin/kelvin.log"

SUBJECT=""
DO_RELAUNCH=1
FORCE_RELAUNCH=0
RELAUNCH_ONLY=0
DO_PUSH=1
ONLY_PATHS=()
while [ $# -gt 0 ]; do
    case "$1" in
        -m) SUBJECT="${2:-}"; shift 2 ;;
        --only) ONLY_PATHS+=("${2:?--only needs a path}"); shift 2 ;;
        --no-relaunch) DO_RELAUNCH=0; shift ;;
        --relaunch) DO_RELAUNCH=1; FORCE_RELAUNCH=1; shift ;;
        --relaunch-only) RELAUNCH_ONLY=1; shift ;;
        --no-push) DO_PUSH=0; shift ;;
        -h|--help) awk 'NR > 2 && /^set -euo/ { exit } NR > 2 { sub(/^# ?/, ""); print }' "$SCRIPT_PATH"; exit 0 ;;
        *) echo "unknown option: $1" >&2; exit 1 ;;
    esac
done

# ── Relaunch mutex (two sessions must not race the one running app) ──
LOCKDIR="$HOME/Library/Application Support/Kelvin/relaunch.lock"
HOLD_LOCK=0
release_relaunch_lock() { [ "$HOLD_LOCK" -eq 1 ] || return 0; rm -rf "$LOCKDIR"; HOLD_LOCK=0; }
acquire_relaunch_lock() {
    local waited=0 owner_pid
    mkdir -p "$(dirname "$LOCKDIR")"
    while ! mkdir "$LOCKDIR" 2>/dev/null; do
        owner_pid="$(cat "$LOCKDIR/pid" 2>/dev/null || true)"
        if [ -n "$owner_pid" ] && ! kill -0 "$owner_pid" 2>/dev/null; then
            echo "Clearing a stale relaunch lock (pid $owner_pid is gone)."; rm -rf "$LOCKDIR"; continue
        fi
        [ "$waited" -eq 0 ] && echo "Another shipit is relaunching Kelvin (pid ${owner_pid:-unknown}); waiting…"
        sleep 1; waited=$((waited + 1))
        if [ "$waited" -ge 120 ]; then
            echo "error: timed out waiting for the relaunch lock ($LOCKDIR)." >&2; exit 1
        fi
    done
    HOLD_LOCK=1; echo "$$" > "$LOCKDIR/pid"
}
# Preserve the real exit status through the cleanup trap (bash 3.2 otherwise
# reports 0 after a `set -u` failure has already killed the script).
trap 'rc=$?; release_relaunch_lock; exit "$rc"' EXIT INT TERM

plist_get() { /usr/libexec/PlistBuddy -c "Print :$1" "$APP_BUNDLE/Contents/Info.plist" 2>/dev/null || echo "?"; }

build_all() {
    echo; echo "== Building =="
    if ! "$SCRIPT_DIR/build-app.sh"; then
        echo "error: build failed — nothing committed, nothing relaunched." >&2; exit 1
    fi
    if [ ! -d "$APP_BUNDLE" ]; then
        echo "error: build reported success but $APP_BUNDLE is missing." >&2; exit 1
    fi
    echo "Kelvin $(plist_get CFBundleShortVersionString) build $(plist_get CFBundleVersion) ($(plist_get KelvinGitCommit))"
}

relaunch_app() {
    echo; echo "== Relaunching Kelvin.app =="
    acquire_relaunch_lock
    local before=0
    [ -f "$DIAG_LOG" ] && before="$(wc -l < "$DIAG_LOG" | tr -d ' ')"

    # Ask the running copy to quit (SIGTERM → NSApp.terminate → clean exit
    # line + caffeinate stopped), and only kill one that will not go.
    local old_pid
    old_pid="$(pgrep -x Kelvin | head -1 || true)"
    if [ -n "$old_pid" ]; then
        kill -TERM "$old_pid" 2>/dev/null || true
        for _ in $(seq 1 40); do kill -0 "$old_pid" 2>/dev/null || break; sleep 0.2; done
        if kill -0 "$old_pid" 2>/dev/null; then
            echo "warning: pid $old_pid ignored SIGTERM for 8 s; killing it." >&2
            kill -KILL "$old_pid" 2>/dev/null || true
            for _ in $(seq 1 25); do kill -0 "$old_pid" 2>/dev/null || break; sleep 0.2; done
        fi
    fi

    if launchctl print "$AGENT" >/dev/null 2>&1; then
        # The agent decides which bundle runs; say so if it is not this build.
        local program
        program="$(launchctl print "$AGENT" 2>/dev/null | awk -F' = ' '/^[[:space:]]*program = /{print $2; exit}')"
        if [ -n "$program" ] && [ "$program" != "$APP_BUNDLE/Contents/MacOS/Kelvin" ]; then
            echo "warning: the launch agent runs $program, not the bundle just built;" >&2
            echo "         re-run Scripts/install-agent.sh if that is stale." >&2
        fi
        echo "launchctl kickstart $AGENT"
        launchctl kickstart "$AGENT"
    else
        echo "No launch agent loaded; open $APP_BUNDLE."
        open "$APP_BUNDLE"
    fi

    # Prove it: the new process writes a "launch:" line to its own log.
    local line="" pid=""
    for _ in $(seq 1 40); do
        pid="$(pgrep -x Kelvin | head -1 || true)"
        if [ -f "$DIAG_LOG" ]; then
            line="$(tail -n +$((before + 1)) "$DIAG_LOG" | grep -m1 'launch: Kelvin' || true)"
            [ -n "$line" ] && break
        elif [ -n "$pid" ]; then
            break
        fi
        sleep 0.25
    done
    release_relaunch_lock
    if [ -n "$line" ]; then
        echo "Running (pid ${pid:-?}): $(printf '%s' "$line" | sed 's/^[^ ]* [^ ]* //')"
    elif [ -n "$pid" ]; then
        echo "Running (pid $pid) — no launch line appeared in $DIAG_LOG (older build?)."
    else
        echo "error: Kelvin did not come back after the relaunch." >&2; exit 1
    fi
}

# ── What does this run touch? ──
if [ "${#ONLY_PATHS[@]}" -gt 0 ]; then
    CHANGED_PATHS="$(printf '%s\n' "${ONLY_PATHS[@]}")"
else
    CHANGED_PATHS="$(git status --porcelain | sed 's/^...//')"
fi
APP_CHANGED=0
printf '%s\n' "$CHANGED_PATHS" | grep -qE '^"?(Sources/|Resources/|Scripts/build-app\.sh|VERSION)' && APP_CHANGED=1
[ "$FORCE_RELAUNCH" -eq 1 ] && APP_CHANGED=1

# ── --relaunch-only: build + restart, commit nothing ──
if [ "$RELAUNCH_ONLY" -eq 1 ]; then
    build_all
    relaunch_app
    exit 0
fi

if [ -z "$(git status --porcelain)" ]; then
    echo "Nothing to commit — working tree is clean."; exit 0
fi

echo; echo "== Changes to be committed =="; git status --short; echo

# ── Commit message from a reviewable file (subject line 1, blank, body) ──
BODY_FILE="$SCRIPT_DIR/.commit-body.txt"
if [ -z "$SUBJECT" ]; then
    if [ ! -f "$BODY_FILE" ]; then
        echo "error: no subject line." >&2
        echo "       Write $BODY_FILE (subject on line 1, blank line 2, then the body)," >&2
        echo "       or pass one with: Scripts/shipit.sh -m \"Subject line\"" >&2
        exit 1
    fi
    if [ -n "$(sed -n '2p' "$BODY_FILE")" ]; then
        echo "error: $BODY_FILE line 2 must be blank so line 1 reads as the subject." >&2; exit 1
    fi
    SUBJECT="$(sed -n '1p' "$BODY_FILE")"
    BODY="$(sed -n '3,$p' "$BODY_FILE")"
else
    BODY="$(cat "$BODY_FILE" 2>/dev/null || true)"
fi
[ -n "$SUBJECT" ] || { echo "error: subject line is empty." >&2; exit 1; }
[ "${#SUBJECT}" -gt 72 ] && echo "warning: subject is ${#SUBJECT} chars (>72) and will be truncated in logs." >&2
echo "Subject: $SUBJECT"

# ── Build BEFORE committing, so the commit compiles and the relaunch runs
#    exactly what is about to land. ──
if [ "$APP_CHANGED" -eq 1 ]; then
    build_all
fi

# ── Secret scan: pre-flight over the worktree, then the authoritative staged
#    scan below. A hit here costs nothing to fix. ──
if [ -f "$SCRIPT_DIR/secret-scan.sh" ]; then
    bash "$SCRIPT_DIR/secret-scan.sh" --worktree || exit 1
else
    echo "error: Scripts/secret-scan.sh is missing; refusing to commit blind." >&2; exit 1
fi

# ── Stage ──
if [ "${#ONLY_PATHS[@]}" -gt 0 ]; then
    for p in "${ONLY_PATHS[@]}"; do
        [ -e "$p" ] || { echo "error: --only path does not exist: $p" >&2; exit 1; }
    done
    git add -- "${ONLY_PATHS[@]}"
    git diff --cached --quiet && { echo "error: --only staged nothing." >&2; exit 1; }
    echo "Scoped commit — staged:"; git diff --cached --name-only | sed 's/^/  /'
else
    git add -A
fi

# Authoritative scan on the staged diff — exactly what is about to commit.
bash "$SCRIPT_DIR/secret-scan.sh" || exit 1

{
    echo "$SUBJECT"
    [ -n "$BODY" ] && { echo; echo "$BODY"; }
    :
} | git commit -F -

echo; echo "== Committed =="; git log --oneline -1

if [ "${#ONLY_PATHS[@]}" -gt 0 ] && [ -n "$(git status --porcelain)" ]; then
    echo; echo "Still uncommitted (left in the tree by --only):"; git status --short | sed 's/^/  /'
fi

# Retire the body file so the next run can't silently reuse this message.
if [ -f "$BODY_FILE" ]; then
    mv "$BODY_FILE" "$SCRIPT_DIR/.commit-body.$(git rev-parse --short HEAD).txt"
    echo "(commit body archived — write a new Scripts/.commit-body.txt for the next commit)"
fi

# ── Relaunch (before push, so a remoteless repo still relaunches) ──
if [ "$DO_RELAUNCH" -eq 1 ] && [ "$APP_CHANGED" -eq 1 ]; then
    relaunch_app
fi

# ── Push ──
if [ "$DO_PUSH" -eq 0 ]; then
    echo; echo "(--no-push: committed but not pushed)"; exit 0
fi
if ! git remote get-url origin >/dev/null 2>&1; then
    echo; echo "No 'origin' remote — nothing pushed."; exit 0
fi
BRANCH="$(git rev-parse --abbrev-ref HEAD)"
# A plain string, not an array: macOS bash 3.2 with `set -u` rejects "${empty[@]}".
SET_UPSTREAM=""
git rev-parse --abbrev-ref '@{upstream}' >/dev/null 2>&1 || SET_UPSTREAM="-u"   # first push sets the upstream
echo
if [ -x "$(dirname "$REPO_DIR")/gh-push.sh" ]; then
    echo "Pushing with ../gh-push.sh (token via GIT_ASKPASS)…"
    "$(dirname "$REPO_DIR")/gh-push.sh" $SET_UPSTREAM origin "$BRANCH"
else
    echo "Pushing with git push…"
    git push $SET_UPSTREAM origin "$BRANCH"
fi

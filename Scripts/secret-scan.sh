#!/usr/bin/env bash
#
# secret-scan.sh — refuse a commit that stages a real secret. Run by
# shipit.sh after staging and before `git commit`. Same scanner as Beacon's
# Scripts/secret-scan.sh (itself adapted from Clarinet's).
#
# Kelvin, like Beacon, hardcodes absolute paths and its bundle identifier on
# purpose (the launch agent plist, the helper's install path), so the
# home-path / username checks Clarinet's scanner does are deliberately left
# out. The important controls stay: real API keys / tokens / private keys by
# shape, and the committer's name/email in source.
#
# Secrets are matched by SHAPE with a length floor, so prose that merely names
# a prefix ("look for gh_ tokens") does not trip the scan while a real one does.
# Only ADDED lines (staged diff, or the whole worktree with --worktree) are
# scanned. Deliberate override for a rare true positive that must land:
#   SKIP_SECRET_SCAN=1 Scripts/shipit.sh ...
#
set -euo pipefail

if [ "${SKIP_SECRET_SCAN:-0}" = "1" ]; then
    echo "secret-scan: SKIPPED by SKIP_SECRET_SCAN=1"
    exit 0
fi

# Before the first commit there is no HEAD; diff against the empty tree so a
# brand-new repo scans exactly like any other.
BASE="$(git rev-parse --verify -q HEAD 2>/dev/null || git hash-object -t tree /dev/null)"

if [ "${1:-}" = "--worktree" ]; then
    ADDED="$(git diff "$BASE" --unified=0 --output-indicator-new=@ \
             | grep '^@' | grep -v '^@@' || true)"
    while IFS= read -r f; do
        [ -f "$f" ] && ADDED="$ADDED
$(sed 's/^/@/' -- "$f" 2>/dev/null || true)"
    done < <(git ls-files --others --exclude-standard)
else
    ADDED="$(git diff --cached --unified=0 --output-indicator-new=@ \
             | grep '^@' | grep -v '^@@' || true)"
fi
[ -z "$ADDED" ] && exit 0

FAILED=0
report() {
    if [ "$FAILED" -eq 0 ]; then
        echo >&2
        echo "== secret-scan: staged content is not safe to commit ==" >&2
    fi
    FAILED=1
    echo >&2
    echo "  $1" >&2
    # Show WHERE, never WHAT — printing the line would copy the secret into
    # the terminal and any log.
    echo "  matched on $2 added line(s); run the grep below to see them:" >&2
    echo "    git diff --cached --unified=0 | grep -nE '$3'" >&2
}

scan_pattern() {   # $1 human name, $2 ERE
    local n
    n="$(printf '%s\n' "$ADDED" | grep -cE -- "$2" || true)"
    if [ "${n:-0}" -gt 0 ]; then report "$1" "$n" "$2"; fi
}

scan_pattern "Anthropic API key"       'sk-ant-[A-Za-z0-9_-]{24,}'
scan_pattern "OpenAI-style API key"    'sk-[A-Za-z0-9]{32,}'
scan_pattern "GitHub personal token"   'gh[pousr]_[A-Za-z0-9]{30,}'
scan_pattern "GitHub fine-grained PAT" 'github_pat_[A-Za-z0-9_]{30,}'
scan_pattern "AWS access key id"       'AKIA[0-9A-Z]{16}'
scan_pattern "Google API key"          'AIza[0-9A-Za-z_-]{35}'
scan_pattern "Slack token"             'xox[baprs]-[A-Za-z0-9-]{10,}'
scan_pattern "Tailscale auth/OAuth key" 'tskey-[A-Za-z0-9-]{10,}'
scan_pattern "private key block"       '[-]{5}BEGIN [A-Z ]*PRIVATE KEY'

scan_literal() {   # $1 human name, $2 literal needle
    local n
    [ -z "$2" ] && return 0
    n="$(printf '%s\n' "$ADDED" | grep -cFi -- "$2" || true)"
    if [ "${n:-0}" -gt 0 ]; then
        if [ "$FAILED" -eq 0 ]; then
            echo >&2
            echo "== secret-scan: staged content is not safe to commit ==" >&2
        fi
        FAILED=1
        echo >&2
        echo "  $1 appears in $n added line(s)." >&2
        echo "  Replace it with a placeholder such as [REDACTED-NAME]." >&2
    fi
}

scan_literal "the committer's name"  "$(git config user.name  || true)"
scan_literal "the committer's email" "$(git config user.email || true)"

if [ "$FAILED" -ne 0 ]; then
    echo >&2
    echo "  Nothing was committed. Redact the values above and re-run." >&2
    echo "  If a match is a false positive, override deliberately:" >&2
    echo "    SKIP_SECRET_SCAN=1 Scripts/shipit.sh ..." >&2
    echo >&2
    exit 1
fi

echo "secret-scan: clean"

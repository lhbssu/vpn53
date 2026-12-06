#!/usr/bin/env bash
#
# Local lint for the vpn53 project. No CI runner required.
#
#   bash scripts/lint.sh
#
# Checks:
#   1. bash -n on every shell script (syntax only)
#   2. shellcheck at warning level (if installed)
#   3. shfmt formatting drift (if installed, informational)

set -uo pipefail
cd "$(dirname "$0")/.." || exit 1

SCRIPTS=(vpn53.sh reality-relay.sh)
fail=0

echo "== syntax =="
for f in "${SCRIPTS[@]}"; do
    if bash -n "$f"; then
        echo "  ok   $f"
    else
        echo "  FAIL $f"
        fail=1
    fi
done

echo
echo "== shellcheck =="
if command -v shellcheck >/dev/null 2>&1; then
    for f in "${SCRIPTS[@]}"; do
        if shellcheck -S warning "$f"; then
            echo "  ok   $f"
        else
            echo "  FAIL $f"
            fail=1
        fi
    done
else
    echo "  skipped (install: apt install shellcheck / brew install shellcheck)"
fi

echo
echo "== shfmt =="
if command -v shfmt >/dev/null 2>&1; then
    for f in "${SCRIPTS[@]}"; do
        if shfmt -d -i 4 -ci "$f" | grep -q .; then
            echo "  drift $f (run: shfmt -w -i 4 -ci $f)"
        else
            echo "  ok    $f"
        fi
    done
else
    echo "  skipped (install: go install mvdan.cc/sh/v3/cmd/shfmt@latest)"
fi

echo
if [ "$fail" -eq 0 ]; then
    echo "all checks passed"
else
    echo "some checks failed"
fi
exit "$fail"

#!/usr/bin/env bash
# Runs a web/extinction test page in headless Chrome and reports pass/fail.
#
# Usage:
#   tools/anntest.sh [page] [min_assertions]
#   tools/anntest.sh                        # test.html, floor 1650
#   tools/anntest.sh test.html              # same
#   tools/anntest.sh ghost_test.html 3013   # ghost trace test, floor 3013
#
# There is no JS toolchain on this box and node is deliberately not used; the
# page is served over HTTP because fetch() of the fixtures is blocked on
# file://, then the rendered DOM is dumped and read.
#
# Exits non-zero when any assertion fails, so it works as a gate.

set -uo pipefail
cd "$(dirname "$0")/.." || exit 1

PAGE="${1:-test.html}"

# Floor on the assertion count, so a suite that silently SHRINKS is a failure
# rather than a green run. Raise it when fixtures are added; never lower it to
# make a run pass.
case "$PAGE" in
  ghost_test.html) _DEFAULT_FLOOR=3013 ;;
  full_test.html)  _DEFAULT_FLOOR=48763 ;;
  *)               _DEFAULT_FLOOR=1650 ;;
esac
MIN_ASSERTIONS="${EXT5_MIN_ASSERTIONS:-${2:-$_DEFAULT_FLOOR}}"

BIN="${EXT5_HEADLESS_SHELL:-/home/guiprada/.local/opt/portal-webtest/chrome-headless-shell-linux64/chrome-headless-shell}"
[ -x "$BIN" ] || { echo "no headless browser at $BIN" >&2
                   echo "set EXT5_HEADLESS_SHELL to a chrome-headless-shell binary" >&2; exit 2; }

PORT="${EXT5_TEST_PORT:-8731}"
DOM="$(mktemp)"
SRV=""
cleanup() { [ -n "$SRV" ] && kill "$SRV" 2>/dev/null; rm -f "$DOM"; }
trap cleanup EXIT

python3 -m http.server "$PORT" --bind 127.0.0.1 --directory web/extinction >/dev/null 2>&1 &
SRV=$!

for _ in $(seq 1 50); do
	curl -sf -o /dev/null "http://127.0.0.1:$PORT/$PAGE" && break
	sleep 0.1
done
curl -sf -o /dev/null "http://127.0.0.1:$PORT/$PAGE" || {
	echo "static server never came up on port $PORT" >&2; exit 2; }

"$BIN" --headless --no-sandbox --disable-gpu \
	--virtual-time-budget=30000 --dump-dom \
	"http://127.0.0.1:$PORT/$PAGE" 2>/dev/null > "$DOM"

# ⛔ --dump-dom emits the page's own SOURCE, and test.html's script contains the
# literals "RESULT:" and "ALL TESTS PASSED" inside its template strings. Grepping
# for those made this gate UNABLE TO FAIL: measured 2026-12-21, a
# `throw new Error(...)` as the first statement -- zero assertions executed --
# still printed "ALL TESTS PASSED" and exited 0. Only INTERPOLATED DIGITS prove
# the script actually ran, so parse those and nothing else.
RE='.*RESULT: \([0-9][0-9]*\) passed, \([0-9][0-9]*\) failed.*'
PASSED=$(sed -n "s/$RE/\1/p" "$DOM" | head -1)
FAILED=$(sed -n "s/$RE/\2/p" "$DOM" | head -1)

if [ -z "$PASSED" ] || [ -z "$FAILED" ]; then
	echo "no interpolated RESULT line — the page did not run. First 40 lines of the DOM:" >&2
	head -40 "$DOM" >&2
	exit 1
fi

echo "  RESULT: $PASSED passed, $FAILED failed"
grep -o 'FAIL [^<]*' "$DOM" | sed 's/^/  /'

if [ "$FAILED" -ne 0 ]; then
	echo "$FAILED assertion(s) FAILED" >&2
	exit 1
fi

# A suite that silently shrinks is the other way a green check measures nothing:
# dropping a fixture from manifest.json would still report 0 failed.
if [ "$PASSED" -lt "$MIN_ASSERTIONS" ]; then
	echo "only $PASSED assertions ran, expected at least $MIN_ASSERTIONS — did the suite shrink?" >&2
	exit 1
fi

# The page computes a max deviation across every comparison; surface it. It is
# how "tolerated" is told apart from "identical" -- e.g. Math.tanh deviates by
# ~1 ulp, under the 1e-12 epsilon, and only this number shows that.
DEV=$(sed -n 's/.*max deviation \([0-9.e+-]*\).*/\1/p' "$DOM" | head -1)
echo "  ALL TESTS PASSED ($PASSED assertions, max deviation ${DEV:-unknown})"
exit 0

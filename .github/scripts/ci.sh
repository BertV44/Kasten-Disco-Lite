#!/bin/sh
# KDL continuous-integration gate. Called by .github/workflows/ci.yml and runnable
# locally with the same result:
#
#   sh .github/scripts/ci.sh
#   KDL_CI_SH=dash sh .github/scripts/ci.sh      # run the scripts under another shell
#
# Environment:
#   KDL_CI_SH            shell used to run KDL.sh and the other scripts (default: sh)
#   KDL_CI_NO_SHELLCHECK set to 1 to skip the shellcheck step (container jobs that
#                        do not ship shellcheck; the ubuntu job enforces it)
#
# Stops at the first problem with a "CI FAIL" message.
set -eu

ROOT=$(cd "$(dirname "$0")/../.." && pwd)
SH_BIN=${KDL_CI_SH:-sh}
SCRIPTS="KDL.sh kdl-json-to-html.sh kdl-diff.sh"

fail() {
  printf 'CI FAIL: %s\n' "$*" >&2
  exit 1
}
step() { printf '\n== %s\n' "$*"; }

command -v jq >/dev/null 2>&1 || fail "jq is not installed"
command -v "$SH_BIN" >/dev/null 2>&1 || fail "shell '$SH_BIN' not found"
printf 'shell: %s | %s\n' "$SH_BIN" "$(jq --version 2>&1)"

WORK=$(mktemp -d "${TMPDIR:-/tmp}/kdl-ci.XXXXXX")
# KDL_CI_KEEP=<dir>: copy the work directory (reports, logs) there on exit, so
# a CI failure on another platform can be compared with a local run.
trap 'if [ -n "${KDL_CI_KEEP:-}" ]; then mkdir -p "$KDL_CI_KEEP" && cp -R "$WORK"/. "$KDL_CI_KEEP"/; fi; rm -rf "$WORK"' EXIT INT TERM
cd "$ROOT"

### 1. Syntax and shellcheck -------------------------------------------------
step "1. syntax ($SH_BIN -n) and shellcheck"
for f in $SCRIPTS; do
  [ -f "$f" ] || fail "$f is missing"
  "$SH_BIN" -n "$f" || fail "$SH_BIN -n failed on $f"
done
if [ "${KDL_CI_NO_SHELLCHECK:-0}" = 1 ]; then
  printf 'shellcheck skipped (KDL_CI_NO_SHELLCHECK=1)\n'
else
  command -v shellcheck >/dev/null 2>&1 || fail "shellcheck is not installed (set KDL_CI_NO_SHELLCHECK=1 to skip)"
  # shellcheck disable=SC2086
  shellcheck -s sh $SCRIPTS .github/scripts/ci.sh .github/scripts/check-features.sh .github/scripts/check-argsize.sh .github/scripts/check-html-keys.sh || fail "shellcheck reported alerts (0 expected)"
  printf 'shellcheck: 0 alert\n'
fi

### 2. Off-cluster gate ------------------------------------------------------
step "2. off-cluster gate (fake kubectl and oc)"
BIN="$WORK/bin"
mkdir -p "$BIN"
for cli in kubectl oc; do
  cat > "$BIN/$cli" <<'EOF'
#!/bin/sh
# Fake cluster CLI: every list is empty, `version` answers plausibly.
for a in "$@"; do
  case "$a" in
    version)
      printf '%s\n' '{"clientVersion":{"gitVersion":"v1.30.0"},"serverVersion":{"gitVersion":"v1.30.0"}}'
      exit 0 ;;
    api-resources)
      exit 0 ;;
    can-i)
      printf 'yes\n'
      exit 0 ;;
  esac
done
printf '%s\n' '{"items":[]}'
EOF
  chmod +x "$BIN/$cli"
done
PATH="$BIN:$PATH"
export PATH

cd "$WORK"
"$SH_BIN" "$ROOT/KDL.sh" kasten-io --json --output r.json > run-json.out 2> run-json.err \
  || { cat run-json.err >&2; fail "KDL.sh --json exited non-zero"; }
[ -s r.json ] || fail "KDL.sh --json wrote no r.json"
jq -e . r.json >/dev/null || fail "r.json is not valid JSON"
printf 'json: ok (%s bytes)\n' "$(wc -c < r.json | tr -d ' ')"

"$SH_BIN" "$ROOT/KDL.sh" kasten-io --no-color > r.txt 2> run-txt.err \
  || { cat run-txt.err >&2; fail "KDL.sh --no-color exited non-zero"; }
[ -s r.txt ] || fail "KDL.sh --no-color printed nothing"
printf 'terminal: ok (%s lines)\n' "$(wc -l < r.txt | tr -d ' ')"

"$SH_BIN" "$ROOT/kdl-json-to-html.sh" r.json r.html > run-html.out 2> run-html.err \
  || { cat run-html.err >&2; fail "kdl-json-to-html.sh exited non-zero"; }
[ -s r.html ] || fail "kdl-json-to-html.sh wrote an empty r.html"
printf 'html: ok (%s bytes)\n' "$(wc -c < r.html | tr -d ' ')"

# JSON and terminal output are pure ASCII: printable characters, space and tab
# only (newline ends a line).
TAB=$(printf '\t')
for f in r.json r.txt; do
  if LC_ALL=C grep -n "[^ -~$TAB]" "$f" > "$f.nonascii"; then
    head -n 10 "$f.nonascii" >&2
    fail "non-ASCII or control character in $f (first lines above)"
  fi
done
printf 'ascii: json and terminal ok\n'
# The HTML report carries emoji and typographic symbols on purpose (UTF-8 page,
# <meta charset>): require valid UTF-8 and no control character other than tab/LF.
if [ -n "$(LC_ALL=C tr -d '\11\12\40-\176\200-\377' < r.html | head -c 1)" ]; then
  fail "control character in r.html"
fi
if command -v iconv >/dev/null 2>&1; then
  iconv -f UTF-8 -t UTF-8 r.html > /dev/null 2>&1 || fail "r.html is not valid UTF-8"
fi
printf 'html: utf-8 ok, no control character\n'

### 3. Extra checks (.github/scripts/check-*.sh) -----------------------------
# check-features.sh runs KDL.sh against a fake CLI that serves OpenAPI fixtures
# and a small cluster: the schema probe (typed, drift, free-form), --anonymize,
# kdl-diff (two reports and --trend), the HTML header. These are the jq programs
# the empty gate above never reaches; the jq 1.6 job exercises them too.
step "3. extra checks"
N=0
for chk in "$ROOT"/.github/scripts/check-*.sh; do
  [ -e "$chk" ] || continue
  N=$((N + 1))
  printf -- '-- %s\n' "${chk##*/}"
  "$SH_BIN" "$chk" "$WORK/r.json" || fail "${chk##*/} failed"
done
printf '%s extra check script(s) run\n' "$N"

printf '\nCI OK\n'

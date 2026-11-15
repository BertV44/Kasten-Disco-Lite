#!/bin/sh
# kdl-argsize-test.sh -- mutation proofs for .github/scripts/check-argsize.sh.
#
# MAINTAINER TOOLING, not part of the deliverable: kept off `main`, committed on the
# dev branches with `git add -f`, like the other kdl-*-test.sh harnesses.
#
# Each case writes a small script that passes a jq program to a command in one shape
# and runs the check on it with a low limit (KDL_ARGSIZE_FAIL=1000), so the "big"
# program is 2000 bytes. The shapes the check must refuse exit 1; the shapes that are
# not a problem (a builtin, a file read with -f, a small string) exit 0. Last, the
# shipped scripts: no program left above half of the real limit.
#
# Usage:  sh kdl-argsize-test.sh [REPO [WORKDIR]]
set -u

REPO=${1:-$(CDPATH= cd -- "$(dirname -- "$0")" && pwd)}
WORK=${2:-}
[ -n "$WORK" ] || WORK=$(mktemp -d "${TMPDIR:-/tmp}/kdlargsize.XXXXXX")
mkdir -p "$WORK"
CHECK="$REPO/.github/scripts/check-argsize.sh"
[ -f "$CHECK" ] || { echo "check-argsize.sh not found in $REPO" >&2; exit 3; }

PASS=0; FAIL=0
ok()  { PASS=$((PASS+1)); printf '  [PASS] %s\n' "$1"; }
bad() { FAIL=$((FAIL+1)); printf '  [FAIL] %s\n         %s\n' "$1" "$2"; }

BIG=$(awk 'BEGIN { for (i = 0; i < 200; i++) printf "def f%d: . + 1; ", i }')
[ "${#BIG}" -gt 2000 ] || { echo "the filler is too short (${#BIG})" >&2; exit 3; }

# expect NAME RC  (script in $WORK/NAME.sh)
expect() {
  KDL_ARGSIZE_FAIL=1000 KDL_ARGSIZE_FILES="$WORK/$1.sh" sh "$CHECK" > "$WORK/$1.out" 2> "$WORK/$1.err"
  _rc=$?
  if [ "$_rc" = "$2" ]; then ok "$3"; else bad "$3" "exit $_rc, expected $2: $(head -c 200 "$WORK/$1.err")"; fi
}

# 1. single-quoted program as an argument (the shape the check always measured)
printf '#!/bin/sh\njq -n '"'"'%s . '"'"' file\n' "$BIG" > "$WORK/sq.sh"
expect sq 1 "a single-quoted program over the limit fails"

# 2. double-quoted program as an argument
printf '#!/bin/sh\njq -n "%s ." file\n' "$BIG" > "$WORK/dq.sh"
expect dq 1 "a double-quoted program over the limit fails"

# 3. double-quoted program with escaped quotes and an expansion
printf '#!/bin/sh\njq -n "\\"x\\" | %s \\"$X\\"" file\n' "$BIG" > "$WORK/dqe.sh"
expect dqe 1 "a double-quoted program with escaped quotes fails"

# 4. a variable assigned in single quotes, then expanded as the program
printf "#!/bin/sh\nPROG='%s'\njq -n \"\$PROG\" file\n" "$BIG" > "$WORK/var-sq.sh"
expect var-sq 1 "a big variable (single-quoted) expanded as the jq program fails"

# 5. a variable assigned in double quotes, then expanded unquoted
printf '#!/bin/sh\nPROG="%s"\njq -n $PROG file\n' "$BIG" > "$WORK/var-dq.sh"
expect var-dq 1 "a big variable (double-quoted) expanded unquoted fails"

# 6. a variable expanded in a pipeline stage after a first command
printf "#!/bin/sh\nPROG='%s'\ncat x | jq -c --arg a b \"\$PROG\"\n" "$BIG" > "$WORK/var-pipe.sh"
expect var-pipe 1 "a big variable as the program of a pipeline stage fails"

# 7. two libraries glued in one string
printf "#!/bin/sh\nA='%s'\nB='%s'\njq -n \"\$A\"\"\$B\" file\n" "$(printf '%s' "$BIG" | cut -c1-700)" "$(printf '%s' "$BIG" | cut -c1-700)" > "$WORK/var-two.sh"
expect var-two 1 "two libraries that together pass the limit fail"

# controls
printf "#!/bin/sh\nPROG='%s'\nprintf '%%s\\\\n' \"\$PROG\" > prog.jq\njq -n -f prog.jq file\n" "$BIG" > "$WORK/ctl-printf.sh"
expect ctl-printf 0 "control: the big variable goes to a file through printf (a builtin), jq reads it with -f"
printf "#!/bin/sh\ncat > prog.jq <<'EOF'\n%s\nEOF\njq -n -f prog.jq file\n" "$BIG" > "$WORK/ctl-heredoc.sh"
expect ctl-heredoc 0 "control: a heredoc program read with -f"
printf '#!/bin/sh\nX="small"\njq -n "$X" file\n' > "$WORK/ctl-small.sh"
expect ctl-small 0 "control: a small double-quoted program"
printf "#!/bin/sh\nPROG='%s'\nRESULT=\"\$PROG\"\n" "$BIG" > "$WORK/ctl-assign.sh"
expect ctl-assign 0 "control: a big value copied to another variable is an assignment, not an argument"
printf "#!/bin/sh\nPROG='%s'\necho \"\$PROG\" | wc -c\n" "$BIG" > "$WORK/ctl-echo.sh"
expect ctl-echo 0 "control: echo is a builtin"

# the shipped scripts: the largest argument stays well below the limit
if KDL_ARGSIZE_FAIL=65536 sh "$CHECK" > "$WORK/real.out" 2> "$WORK/real.err"; then ok "the shipped scripts pass at the real limit"; else bad "shipped scripts" "$(head -c 200 "$WORK/real.err")"; fi
KDL_ARGSIZE_NOTE=1 sh "$CHECK" > "$WORK/real.all" 2>/dev/null
_max=$(grep '^[A-Za-z.-]*\.sh:[0-9]*: ' "$WORK/real.all" | awk '{ print $2 }' | sort -n | tail -n 1)
if [ -n "$_max" ] && [ "$_max" -lt 32768 ]; then ok "no program above half of the limit is left as an argument (largest $_max bytes)"; else bad "largest argument" "${_max:-none measured}"; fi

printf '\nPASS=%s FAIL=%s\n' "$PASS" "$FAIL"
[ "$FAIL" -eq 0 ]

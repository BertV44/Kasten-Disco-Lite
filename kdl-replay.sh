#!/bin/sh
# kdl-replay.sh -- record a cluster once, replay it to any KDL checkout.
#
# Maintainer tooling, kept off `main` like the section harnesses. The corpus
# holds real cluster data: never commit it.
#
#   sh kdl-replay.sh record  CORPUS REPO [ns]   run REPO/KDL.sh against the real
#                                               cluster, storing every CLI call
#   sh kdl-replay.sh run     CORPUS REPO OUT [ns] [extra KDL args...]
#                                               replay into OUT/{report.json,
#                                               report.txt,report.html}; extra args
#                                               go to KDL.sh in both runs, except
#                                               that --anonymize skips the terminal
#                                               run (txt.rc = skipped)
#   sh kdl-replay.sh compare CORPUS BASE CAND OUT [ns]
#                                               replay both checkouts side by
#                                               side, then diff the three outputs
#                                               with time-dependent fields masked
#
# A call the corpus does not hold fails like a refused read and is logged to
# CORPUS/../unrecorded.log: a new read in CAND needs a new `record` with CAND
# into the same corpus (recordings add up).
#
# Keys are the argv, one argument per line, hashed. Recording runs under sh,
# never zsh: zsh does not split an unquoted $a, so `oc $a` would record the
# whole command as one argument.
set -u
cmd="${1:?usage: kdl-replay.sh record|run|compare ...}"; shift
HERE=$(cd "$(dirname "$0")" && pwd)

_shims() { # $1 = bin dir, $2 = record|play
  mkdir -p "$1"
  if [ "$2" = record ]; then
    real=$(PATH=$(printf '%s' "$PATH" | sed "s#$1:##g") command -v oc || command -v kubectl)
    [ -n "$real" ] || { echo "no oc or kubectl on PATH" >&2; exit 2; }
    cat > "$1/oc" <<EOF
#!/bin/sh
C="\${KDL_CORPUS:?}"; k=\$(printf '%s\n' "\$@" | shasum | cut -c1-16)
printf '%s\n' "\$@" > "\$C/\$k.args"
"$real" "\$@" > "\$C/\$k.out" 2> "\$C/\$k.err"; rc=\$?
echo \$rc > "\$C/\$k.rc"; cat "\$C/\$k.out"; cat "\$C/\$k.err" >&2; exit \$rc
EOF
  else
    cat > "$1/oc" <<'EOF'
#!/bin/sh
C="${KDL_CORPUS:?}"; k=$(printf '%s\n' "$@" | shasum | cut -c1-16)
if [ -f "$C/$k.rc" ]; then cat "$C/$k.out"; cat "$C/$k.err" >&2; exit "$(cat "$C/$k.rc")"; fi
printf '%s\n' "$*" >> "$C/../unrecorded.log"
echo "Error from server (Forbidden): replay: unrecorded call: $*" >&2; exit 1
EOF
  fi
  chmod +x "$1/oc"; cp "$1/oc" "$1/kubectl"
}

_run() { # corpus repo out ns [args]
  c=$1; r=$2; o=$3; n=$4; shift 4
  mkdir -p "$o"; b="$o/.bin"; _shims "$b" play
  KDL_CORPUS="$c" PATH="$b:$PATH" sh "$r/KDL.sh" "$n" --json --output "$o/report.json" "$@" >"$o/json.log" 2>&1
  echo $? > "$o/json.rc"
  # --anonymize (and its salt/map options) require --json: the terminal run has no
  # meaning for them, so it is skipped and the skip is recorded, not hidden.
  _skip_txt=0
  for _a in "$@"; do case "$_a" in --anonymize*) _skip_txt=1 ;; esac; done
  if [ "$_skip_txt" = 1 ]; then
    : > "$o/report.txt"
    echo "skipped: --anonymize requires --json, no terminal run" > "$o/txt.log"
    echo skipped > "$o/txt.rc"
    echo "note: terminal run skipped ($o/txt.rc = skipped): --anonymize applies to the JSON report only" >&2
  else
    KDL_CORPUS="$c" PATH="$b:$PATH" sh "$r/KDL.sh" "$n" --no-color "$@" >"$o/report.txt" 2>"$o/txt.log"
    echo $? > "$o/txt.rc"
  fi
  sh "$r/kdl-json-to-html.sh" "$o/report.json" "$o/report.html" >"$o/html.log" 2>&1
  echo $? > "$o/html.rc"
}

# Values that move between two replays of the same corpus a few seconds apart.
MASK_JQ='walk(if type == "object" then with_entries(
  if (.key | test("^(generatedAt|timestamp|discoveryDurationSeconds|overdueSeconds|durationSeconds|ageSeconds|kdlVersion)$"))
  then .value = "<masked>" else . end) else . end)'
_mask_txt() { sed -E -e 's/Discovery completed in [0-9]+s/Discovery completed in Ns/' \
                     -e 's/(Generated|Date|Timestamp): .*/\1: <masked>/'; }

case "$cmd" in
  record)
    c=${1:?corpus}; r=${2:?repo}; n=${3:-kasten-io}; mkdir -p "$c"
    b=$(mktemp -d "${TMPDIR:-/tmp}/kdl-rec.XXXXXX"); _shims "$b" record
    KDL_CORPUS="$c" PATH="$b:$PATH" sh "$r/KDL.sh" "$n" --json --output "$b/r.json" >/dev/null 2>&1
    KDL_CORPUS="$c" PATH="$b:$PATH" sh "$r/KDL.sh" "$n" --no-color >/dev/null 2>&1
    echo "recorded $(ls "$c" | grep -c '\.rc$') calls into $c"; rm -rf "$b" ;;
  run)
    c=${1:?corpus}; r=${2:?repo}; o=${3:?out}; n=${4:-kasten-io}
    case "$n" in -*) n=kasten-io; shift 3 ;; *) if [ $# -ge 4 ]; then shift 4; else shift $#; fi ;; esac
    _run "$c" "$r" "$o" "$n" "$@" ;;
  compare)
    c=${1:?corpus}; base=${2:?base}; cand=${3:?cand}; o=${4:?out}; n=${5:-kasten-io}
    _run "$c" "$base" "$o/base" "$n" & _run "$c" "$cand" "$o/cand" "$n" & wait
    st=0
    for s in json txt html; do
      [ "$(cat "$o/base/$s.rc")" = "$(cat "$o/cand/$s.rc")" ] || { echo "EXIT $s: base=$(cat "$o/base/$s.rc") cand=$(cat "$o/cand/$s.rc")"; st=1; }
    done
    jq -S "$MASK_JQ" "$o/base/report.json" > "$o/base.json.n"
    jq -S "$MASK_JQ" "$o/cand/report.json" > "$o/cand.json.n"
    _mask_txt < "$o/base/report.txt" > "$o/base.txt.n"; _mask_txt < "$o/cand/report.txt" > "$o/cand.txt.n"
    diff -u "$o/base.json.n" "$o/cand.json.n" > "$o/json.diff" || st=1
    diff -u "$o/base.txt.n" "$o/cand.txt.n" > "$o/txt.diff" || st=1
    diff -u "$o/base/report.html" "$o/cand/report.html" > "$o/html.diff" || st=1
    for s in json txt html; do printf '%-5s diff lines: %s\n' "$s" "$(grep -c '^[-+][^-+]' "$o/$s.diff")"; done
    [ -s "$c/../unrecorded.log" ] && echo "unrecorded calls: $(sort -u "$c/../unrecorded.log" | wc -l | tr -d ' ') (see $c/../unrecorded.log)"
    exit $st ;;
  *) echo "unknown command $cmd" >&2; exit 2 ;;
esac

#!/bin/sh
# check-argsize.sh -- fail when a jq program is passed as a command-line argument
# and has grown large enough to be a risk on Linux.
#
#   .github/scripts/check-argsize.sh [report.json]
#
# Run by ci.sh like the other check-*.sh (the report path is unused).
#
# Why: Linux caps ONE argument at 131072 bytes (MAX_ARG_STRLEN); macOS has no such
# cap. A program that outgrows it breaks KDL only for Linux users, with no report
# at all, and never in local testing. Big programs go through a heredoc into a
# file and `jq -f` (see REPORT_PROGRAM and RENDER_PROGRAM in KDL.sh).
#
# Heuristic, not a parser: the scripts are lexed character by character (single
# quotes, double quotes, backslashes, # comments, heredoc bodies skipped), and every
# single-quoted string is measured. A string that is the right-hand side of NAME='...'
# is a library whose size is remembered; a quoted string in a command that expands
# "$NAME" (or $NAME) of a known library is measured with those libraries added,
# since they travel in the same argument. Heredoc bodies are skipped: they are
# never arguments.
#
#   fail  : a measured argument larger than KDL_ARGSIZE_FAIL bytes (default 65536)
#   note  : arguments larger than KDL_ARGSIZE_NOTE bytes (default 32768) are listed
#
# Exit: 0 ok, 1 an argument is over the limit (or the lexer lost sync), 2 usage.
set -eu

HERE=$(cd "$(dirname "$0")" && pwd)
ROOT=$(cd "$HERE/../.." && pwd)
FAIL_AT=${KDL_ARGSIZE_FAIL:-65536}
NOTE_AT=${KDL_ARGSIZE_NOTE:-32768}
# Files to scan: the three delivered scripts, or those named in KDL_ARGSIZE_FILES
# (the mutation test points it at a modified copy).
FILES=${KDL_ARGSIZE_FILES:-"$ROOT/KDL.sh $ROOT/kdl-json-to-html.sh $ROOT/kdl-diff.sh"}

status=0
for f in $FILES; do
  [ -f "$f" ] || { echo "check-argsize: no such file: $f" >&2; exit 2; }
  LC_ALL=C awk -v file="$(basename "$f")" -v fail_at="$FAIL_AT" -v note_at="$NOTE_AT" '
    function flush_cmd() { delete cmdlibs; ncmd = 0 }
    function note_var(name) {
      if (name in libsize) { cmdlibs[name] = 1 }
    }
    BEGIN { st = "n"; hd = ""; bad = 0; flush_cmd() }
    {
      line = $0
      if (hd != "") {                       # inside a heredoc body
        t = line
        if (hdtab) sub(/^\t+/, "", t)
        if (t == hd) hd = ""
        next
      }
      n = length(line)
      pending = ""
      i = 1
      while (i <= n) {
        c = substr(line, i, 1)
        if (st == "n") {
          if (c == "\\") { i += 2; continue }
          if (c == "#" && (i == 1 || substr(line, i - 1, 1) ~ /[ \t;|&(]/)) break
          if (c == "<" && substr(line, i, 2) == "<<" && substr(line, i, 3) != "<<<") {
            j = i + 2; tab = 0
            if (substr(line, j, 1) == "-") { tab = 1; j++ }
            while (substr(line, j, 1) == " ") j++
            w = ""
            q = substr(line, j, 1)
            if (q == "\"" || q == "\047") j++
            while (j <= n && substr(line, j, 1) ~ /[A-Za-z0-9_]/) { w = w substr(line, j, 1); j++ }
            if (substr(line, j, 1) == "\"" || substr(line, j, 1) == "\047") j++
            if (w != "") { pending = w; pendtab = tab }
            i = j; continue
          }
          if (c == "$") {                    # remember library expansions in this command
            if (substr(line, i + 1, 1) == "{") { s = i + 2 } else { s = i + 1 }
            nm = ""
            while (s <= n && substr(line, s, 1) ~ /[A-Za-z0-9_]/) { nm = nm substr(line, s, 1); s++ }
            if (nm != "") note_var(nm)
          }
          if (c == ";" ) flush_cmd()
          if (c == "\047") {
            st = "s"; sq = ""; sqline = NR; sqpos = i
            # NAME=\047...\047 assignment: the word just before the quote
            pre = substr(line, 1, i - 1)
            if (match(pre, /[A-Za-z_][A-Za-z0-9_]*=$/)) { asg = substr(pre, RSTART, RLENGTH - 1) } else { asg = "" }
          } else if (c == "\"") { st = "d" }
          i++; continue
        }
        if (st == "d") {
          if (c == "\\") { i += 2; continue }
          if (c == "$") {
            if (substr(line, i + 1, 1) == "{") { s = i + 2 } else { s = i + 1 }
            nm = ""
            while (s <= n && substr(line, s, 1) ~ /[A-Za-z0-9_]/) { nm = nm substr(line, s, 1); s++ }
            if (nm != "") note_var(nm)
          }
          if (c == "\"") st = "n"
          i++; continue
        }
        # st == "s": single-quoted, no escapes
        j = index(substr(line, i), "\047")
        if (j == 0) { sq = sq substr(line, i) "\n"; i = n + 1; continue }
        sq = sq substr(line, i, j - 1)
        i += j
        st = "n"
        size = length(sq)
        if (asg != "") { libsize[asg] = size }
        total = size
        for (v in cmdlibs) total += libsize[v]
        if (total > note_at) {
          printf "%s:%d: %d bytes%s%s\n", file, sqline, total, (total != size ? " (string " size " + libraries)" : ""), (asg != "" ? " [assignment " asg "]" : "")
        }
        if (total > fail_at && asg == "") {
          printf "check-argsize: FAIL: %s:%d: a quoted argument is %d bytes (limit %d): pass it through a heredoc file and jq -f\n", file, sqline, total, fail_at > "/dev/stderr"
          bad = 1
        }
      }
      if (st == "s") { sq = sq "\n" }
      if (pending != "" ) { hd = pending; hdtab = pendtab }
      if (st == "n" && line !~ /\\$/) flush_cmd()
    }
    END {
      if (st != "n") {
        printf "check-argsize: FAIL: %s: lexer ended inside a %s string (unbalanced quote, heuristic out of sync)\n", file, (st == "s" ? "single-quoted" : "double-quoted") > "/dev/stderr"
        bad = 1
      }
      exit bad
    }
  ' "$f" || status=1
done

if [ "$status" -ne 0 ]; then
  exit 1
fi
printf 'check-argsize: ok (no quoted argument over %s bytes in %s)\n' "$FAIL_AT" "$(echo "$FILES" | wc -w | tr -d ' ') files"

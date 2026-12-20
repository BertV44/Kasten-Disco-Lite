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
# quotes, double quotes, backslashes, # comments, heredoc bodies skipped). Three
# shapes are measured:
#
#   1. a single-quoted string, as before;
#   2. a double-quoted string (a jq program in "..." with its quotes escaped, or
#      "$LIB ..." glued to a literal): its literal text plus the libraries it expands;
#   3. a variable that was assigned a big value and is then expanded in a command that
#      runs a program:   PROG='...'  then  jq -n "$PROG" file   (no quoted string at the
#      call, so shapes 1 and 2 never see it).
#
# A string that is the right-hand side of NAME='...' or NAME="..." is a library whose
# size is remembered (the last piece of the assignment); a quoted string in a command
# that expands "$NAME" (or $NAME) of a known library is measured with those libraries
# added, since they travel in the same argument. Heredoc bodies are skipped: they are
# never arguments. A command ends at ; | & ( ) and at a line that does not continue with
# a backslash.
#
# Shape 3 is flagged only when the command runs a program (its first word is not an
# assignment or a shell builtin such as printf, echo, test, read): a builtin is not
# exec'd, so MAX_ARG_STRLEN does not apply to it. Limits of the heuristic, on purpose:
# a variable built by $(...) or by several concatenated pieces is measured by its last
# quoted piece only, and a value passed through a function parameter is not followed.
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
    function flush_cmd() { check_vars(); delete cmdlibs; cmdtext = ""; cmdfail = 0; cmdline = 0 }
    function note_var(name) {
      if (name in libsize) { cmdlibs[name] = 1 }
    }
    # Does the command read so far run a program? Its words are the unquoted text
    # (a quoted string is Q): drop assignment prefixes and control keywords, then the
    # first word must not be a shell builtin.
    function isexec(   t, w, guard) {
      t = cmdtext
      guard = 0
      while (guard++ < 20) {
        sub(/^[ \t]+/, "", t)
        if (match(t, /^(if|then|else|elif|while|until|do|!|[{])([ \t]|$)/)) { t = substr(t, RLENGTH + 1); continue }
        if (match(t, /^[A-Za-z_][A-Za-z0-9_]*=[^ \t]*([ \t]+|$)/)) {
          if (substr(t, RLENGTH, 1) !~ /[ \t]/) return 0     # a bare assignment: no program
          t = substr(t, RLENGTH + 1); continue
        }
        break
      }
      if (t == "") return 0
      w = t; sub(/[ \t].*$/, "", w)
      if (w ~ /^(printf|echo|:|\[|test|read|export|readonly|set|unset|cd|return|exit|wait|shift|true|false|local|trap|command|type|alias|\.|source|break|continue)$/) return 0
      return 1
    }
    # Shape 3: libraries expanded by a command that runs a program.
    function check_vars(   v, tot, names) {
      if (cmdfail || !isexec()) return
      tot = 0; names = ""
      for (v in cmdlibs) { tot += libsize[v]; names = names (names == "" ? "" : ", ") v }
      if (tot > note_at) {
        printf "%s:%d: %d bytes (variable%s %s expanded as an argument)\n", file, cmdline, tot, (index(names, ",") ? "s" : ""), names
      }
      if (tot > fail_at) {
        printf "check-argsize: FAIL: %s:%d: variable(s) %s (%d bytes, limit %d) expanded as an argument of a command: pass the program through a heredoc file and jq -f\n", file, cmdline, names, tot, fail_at > "/dev/stderr"
        bad = 1
      }
    }
    # A closed quoted string of the command: measure it with the libraries it travels with.
    function measure(size, qline, asg, kind,   total, v) {
      if (asg != "") { libsize[asg] = size }
      total = size
      for (v in cmdlibs) total += libsize[v]
      if (total > note_at) {
        printf "%s:%d: %d bytes%s%s%s\n", file, qline, total, (total != size ? " (string " size " + libraries)" : ""), (asg != "" ? " [assignment " asg "]" : ""), (kind == "d" ? " [double-quoted]" : "")
      }
      # A builtin (printf, echo) is not executed as a program: no argument limit applies to its words.
      if (total > fail_at && asg == "" && isexec()) {
        printf "check-argsize: FAIL: %s:%d: a %squoted argument is %d bytes (limit %d): pass it through a heredoc file and jq -f\n", file, qline, (kind == "d" ? "double-" : ""), total, fail_at > "/dev/stderr"
        bad = 1
        cmdfail = 1
      }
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
          if (c == "\\") { cmdtext = cmdtext "  "; i += 2; continue }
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
            if (nm != "") { note_var(nm); if (cmdline == 0) cmdline = NR }
          }
          if (c == ";" || c == "|" || c == "&" || c == "(" || c == ")") { flush_cmd(); i++; continue }
          if (cmdline == 0 && c !~ /[ \t]/) cmdline = NR
          if (c == "\047") {
            st = "s"; sq = ""; sqline = NR; sqpos = i
            # NAME=\047...\047 assignment: the word just before the quote
            pre = substr(line, 1, i - 1)
            if (match(pre, /[A-Za-z_][A-Za-z0-9_]*=$/)) { asg = substr(pre, RSTART, RLENGTH - 1) } else { asg = "" }
            cmdtext = cmdtext "Q"
          } else if (c == "\"") {
            st = "d"; dq = ""; dqline = NR
            pre = substr(line, 1, i - 1)
            if (match(pre, /[A-Za-z_][A-Za-z0-9_]*=$/)) { dasg = substr(pre, RSTART, RLENGTH - 1) } else { dasg = "" }
            dqlibs_before = ""
            cmdtext = cmdtext "Q"
          } else {
            cmdtext = cmdtext c
          }
          i++; continue
        }
        if (st == "d") {
          if (c == "\\") { dq = dq substr(line, i + 1, 1); i += 2; continue }
          if (c == "$") {
            if (substr(line, i + 1, 1) == "{") { s = i + 2 } else { s = i + 1 }
            nm = ""
            while (s <= n && substr(line, s, 1) ~ /[A-Za-z0-9_]/) { nm = nm substr(line, s, 1); s++ }
            if (nm != "") note_var(nm)
          }
          if (c == "\"") {
            st = "n"
            measure(length(dq), dqline, dasg, "d")
            i++; continue
          }
          dq = dq c
          i++; continue
        }
        # st == "s": single-quoted, no escapes
        j = index(substr(line, i), "\047")
        if (j == 0) { sq = sq substr(line, i) "\n"; i = n + 1; continue }
        sq = sq substr(line, i, j - 1)
        i += j
        st = "n"
        measure(length(sq), sqline, asg, "s")
      }
      if (st == "s") { sq = sq "\n" }
      if (st == "d") { dq = dq "\n" }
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
printf 'check-argsize: ok (no quoted argument over %s bytes in %s files)\n' "$FAIL_AT" "$(echo "$FILES" | wc -w | tr -d ' ')"

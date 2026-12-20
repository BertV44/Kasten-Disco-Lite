#!/bin/sh
set -eu

##############################################################################
# check-bp-catalog.sh <report.json>
#
# The best-practices catalog is declared once (BP_CATALOG_TABLE in KDL.sh) and
# copied in three more places. This check proves the copies agree by SET
# EQUALITY, never by count -- cardinalities can coincide while the sets differ,
# which is how the README once listed a check that does not exist and omitted
# one that does, with the total still reading 19.
#
# Compared:
#   KDL.sh table  ==  keys of the report's `bestPractices`
#                 ==  the report's own `bestPracticesCatalog`
#                 ==  embedded copy in kdl-json-to-html.sh
#                 ==  embedded copy in kdl-diff.sh
#                 ==  rows of the table in docs/best-practices.md
# plus identical severities everywhere, and the number in the docs title ==
# the size of the set.
#
# Exit 0 when everything agrees, 1 otherwise (each difference is printed with
# what is missing or extra, and where), 2 on a usage error.
#
# KDL_ROOT overrides the repository root (default: two levels above this file).
##############################################################################

REPORT="${1:-}"
if [ -z "$REPORT" ] || [ ! -f "$REPORT" ]; then
  echo "Usage: $0 <report.json>" >&2
  exit 2
fi
command -v jq >/dev/null 2>&1 || { echo "ERROR: jq is required" >&2; exit 2; }

ROOT="${KDL_ROOT:-$(cd "$(dirname "$0")/../.." && pwd)}"
KDL_SH="$ROOT/KDL.sh"
HTML_SH="$ROOT/kdl-json-to-html.sh"
DIFF_SH="$ROOT/kdl-diff.sh"
DOC_MD="$ROOT/docs/best-practices.md"
for _f in "$KDL_SH" "$HTML_SH" "$DIFF_SH" "$DOC_MD"; do
  [ -f "$_f" ] || { echo "ERROR: missing $_f" >&2; exit 2; }
done

W="$(mktemp -d "${TMPDIR:-/tmp}/kdl-bpcat.XXXXXX")"
trap 'rm -rf "$W"' EXIT INT TERM
FAIL=0

# The catalog table of a script: the lines between
# BP_CATALOG_TABLE=$(cat <<'KDL_BP_CATALOG' and the KDL_BP_CATALOG terminator.
table_of() {
  sed -n "/^BP_CATALOG_TABLE=/,/^KDL_BP_CATALOG\$/p" "$1" | sed '1d;$d'
}
# Projections of a table, each one a sorted set.
keys_of()  { cut -d'|' -f1 "$1" | sort; }
sevs_of()  { awk -F'|' '{print $1 "|" $2}' "$1" | sort; }
label_of() { awk -F'|' '{print $1 "|" $3}' "$1" | sort; }

# Print what A has that B lacks, and what B has that A lacks.
compare() { # <what> <nameA> <fileA> <nameB> <fileB>
  _what="$1"; _na="$2"; _fa="$3"; _nb="$4"; _fb="$5"
  comm -23 "$_fa" "$_fb" > "$W/only_a"
  comm -13 "$_fa" "$_fb" > "$W/only_b"
  if [ -s "$W/only_a" ] || [ -s "$W/only_b" ]; then
    FAIL=1
    echo "FAIL [$_what] $_na vs $_nb"
    sed "s|^|  missing in $_nb (present in $_na): |" "$W/only_a"
    sed "s|^|  extra in $_nb (absent from $_na): |" "$W/only_b"
  fi
}

table_of "$KDL_SH"  > "$W/t_kdl"
table_of "$HTML_SH" > "$W/t_html"
table_of "$DIFF_SH" > "$W/t_diff"
for _t in kdl html diff; do
  if [ ! -s "$W/t_$_t" ]; then
    echo "FAIL: no BP_CATALOG_TABLE found in the $_t script"
    FAIL=1
  fi
done

# Report: bestPractices keys, and the published catalog.
jq -r '.bestPractices | keys[]' "$REPORT" | sort > "$W/r_bp_keys"
jq -r '(.bestPracticesCatalog // [])[] | .key + "|" + .severity + (if .baseSeverity then ":" + .baseSeverity else "" end) + "|" + .label' "$REPORT" > "$W/r_cat"
if [ ! -s "$W/r_cat" ]; then
  echo "FAIL [report] $REPORT has no bestPracticesCatalog"
  FAIL=1
fi
awk -F'|' '{print $1 "|" $2}' "$W/r_cat" | sort > "$W/r_cat_sev"
cut -d'|' -f1 "$W/r_cat" | sort > "$W/r_cat_keys"
awk -F'|' '{print $1 "|" $3}' "$W/r_cat" | sort > "$W/r_cat_lbl"

# Docs: the rows of the first table (label|severity), and the number in the title.
awk -F'|' '
  /^\| *Check *\|/ { intable = 1; next }
  intable && /^\|[- |]+\|$/ { next }
  intable && /^\|/ {
    lbl = $2; sev = $3
    gsub(/^ +| +$/, "", lbl); gsub(/^ +| +$/, "", sev); gsub(/\*/, "", sev)
    n = split(sev, parts, "/")
    first = parts[1]; gsub(/^ +| +$/, "", first)
    if (first == "Critical") m = "crit"
    else if (first == "Warning") m = "warn"
    else if (first == "Info") m = "info"
    else m = "?" first
    if (n > 1) m = "value-dependent:" m
    print lbl "|" m
    next
  }
  intable { exit }
' "$DOC_MD" | sort > "$W/d_rows"
sed -n 's/^# Best Practices Compliance (\([0-9][0-9]*\) checks)$/\1/p' "$DOC_MD" > "$W/d_title"

keys_of  "$W/t_kdl" > "$W/k_kdl"
sevs_of  "$W/t_kdl" > "$W/s_kdl"
label_of "$W/t_kdl" > "$W/l_kdl"

# 1. Keys.
compare keys "KDL.sh table" "$W/k_kdl" "report bestPractices" "$W/r_bp_keys"
compare keys "KDL.sh table" "$W/k_kdl" "report bestPracticesCatalog" "$W/r_cat_keys"
for _t in html diff; do
  keys_of "$W/t_$_t" > "$W/k_$_t"
  if [ "$_t" = html ]; then _n="kdl-json-to-html.sh copy"; else _n="kdl-diff.sh copy"; fi
  compare keys "KDL.sh table" "$W/k_kdl" "$_n" "$W/k_$_t"
done

# 2. Severities (value-dependent:<base> is part of the severity).
compare severity "KDL.sh table" "$W/s_kdl" "report bestPracticesCatalog" "$W/r_cat_sev"
for _t in html diff; do
  sevs_of "$W/t_$_t" > "$W/s_$_t"
  if [ "$_t" = html ]; then _n="kdl-json-to-html.sh copy"; else _n="kdl-diff.sh copy"; fi
  compare severity "KDL.sh table" "$W/s_kdl" "$_n" "$W/s_$_t"
done

# 3. Labels (the docs row names).
compare label "KDL.sh table" "$W/l_kdl" "report bestPracticesCatalog" "$W/r_cat_lbl"
for _t in html diff; do
  label_of "$W/t_$_t" > "$W/l_$_t"
  if [ "$_t" = html ]; then _n="kdl-json-to-html.sh copy"; else _n="kdl-diff.sh copy"; fi
  compare label "KDL.sh table" "$W/l_kdl" "$_n" "$W/l_$_t"
done

# 4. Docs rows: label + severity against the KDL.sh table.
awk -F'|' '{print $3 "|" $2}' "$W/t_kdl" | sort > "$W/ls_kdl"
compare "docs row (label|severity)" "KDL.sh table" "$W/ls_kdl" "docs/best-practices.md table" "$W/d_rows"

# 5. Title number == size of the set.
_size=$(wc -l < "$W/k_kdl" | tr -d ' ')
_title=$(cat "$W/d_title")
if [ -z "$_title" ]; then
  echo "FAIL [title] docs/best-practices.md has no '# Best Practices Compliance (N checks)' title"
  FAIL=1
elif [ "$_title" != "$_size" ]; then
  echo "FAIL [title] docs/best-practices.md title says $_title checks, the catalog holds $_size"
  FAIL=1
fi

if [ "$FAIL" -eq 0 ]; then
  echo "OK: best-practices catalog consistent across KDL.sh, report, kdl-json-to-html.sh, kdl-diff.sh and docs ($_size checks)"
  exit 0
fi
exit 1

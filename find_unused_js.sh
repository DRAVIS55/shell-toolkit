#!/usr/bin/env bash
# find_unused_js.sh
#
# Scans all Django template/code files for references to JS files
# (via {% static 'js/x.js' %} tags AND plain src="...js" links),
# compares that against every *.js file physically present under
# static/js/, and reports which JS files are never referenced anywhere.
#
# Usage:
#   ./find_unused_js.sh /path/to/project_root
#
# Example:
#   ./find_unused_js.sh .

set -euo pipefail

PROJECT_ROOT="${1:-.}"
JS_DIR="$PROJECT_ROOT/static/js"

if [[ ! -d "$JS_DIR" ]]; then
    echo "Error: $JS_DIR not found. Pass the project root as the first argument." >&2
    exit 1
fi

TMP_USED=$(mktemp)
TMP_ALL=$(mktemp)
trap 'rm -f "$TMP_USED" "$TMP_ALL"' EXIT

# 1. Collect every JS filename referenced anywhere: {% static 'js/foo.js' %},
#    plain href/src="...js/foo.js", or imports/requires inside other JS files.
grep -rEho "js/[A-Za-z0-9_./-]+\.js" \
    --include="*.html" \
    --include="*.py" \
    --include="*.js" \
    "$PROJECT_ROOT" 2>/dev/null \
    | xargs -r -n1 basename \
    | sort -u > "$TMP_USED"

# 2. Collect every JS file that physically exists in static/js/
find "$JS_DIR" -maxdepth 1 -name "*.js" -printf "%f\n" \
    | sort -u > "$TMP_ALL"

# 3. Diff: files on disk that never showed up as "used"
comm -23 "$TMP_ALL" "$TMP_USED" > /tmp/unused_js_list.txt

USED_COUNT=$(wc -l < "$TMP_USED")
ALL_COUNT=$(wc -l < "$TMP_ALL")
UNUSED_COUNT=$(wc -l < /tmp/unused_js_list.txt)

echo "================================================================"
echo " JS USAGE SCAN: $PROJECT_ROOT"
echo "================================================================"
echo "  Referenced in templates/code : $USED_COUNT"
echo "  Present in static/js/        : $ALL_COUNT"
echo "  UNUSED (candidates to remove): $UNUSED_COUNT"
echo "================================================================"
echo
echo "UNUSED JS FILES (review each one before deleting):"
echo "----------------------------------------------------------------"
i=0
while read -r f; do
    [[ -z "$f" ]] && continue
    i=$((i+1))
    printf "%3d) %-55s -> %s\n" "$i" "$f" "$JS_DIR/$f"
done < /tmp/unused_js_list.txt
echo "----------------------------------------------------------------"
echo
echo "List saved to: /tmp/unused_js_list.txt"
echo "Next step (after you've eyeballed the list above):"
echo "  ./remove_unused_js.sh        # moves these into static/js/_unused_backup/"

cat <<'NOTE'

NOTE on JS specifically (unlike CSS, this matters more):
- A JS file can be referenced ONLY inside another JS file (e.g. via a
  bundler import, or dynamically built path like `src = base + name + '.js'`).
  This script catches static string references but NOT fully dynamic ones.
- Before deleting, grep each candidate filename (without extension) across
  .py/.html too, in case a view or template builds the path from a variable.
- JS errors are louder than missing CSS (broken buttons/forms vs just
  unstyled elements) -- test thoroughly, page by page, with browser console
  open, before purging.
NOTE
#!/usr/bin/env bash
# find_unused_css.sh
#
# Scans all Django template files (*.html) for references to CSS files
# (via {% static 'css/x.css' %} tags AND plain href="...css" links),
# compares that against every *.css file physically present under
# static/css/, and reports which CSS files are never referenced anywhere.
#
# Usage:
#   ./find_unused_css.sh /path/to/project_root
#
# Example:
#   ./find_unused_css.sh /home/claude/uni/university_timetabling

set -euo pipefail

PROJECT_ROOT="${1:-.}"
CSS_DIR="$PROJECT_ROOT/static/css"

if [[ ! -d "$CSS_DIR" ]]; then
    echo "Error: $CSS_DIR not found. Pass the project root as the first argument." >&2
    exit 1
fi

TMP_USED=$(mktemp)
TMP_ALL=$(mktemp)
trap 'rm -f "$TMP_USED" "$TMP_ALL"' EXIT

# 1. Collect every CSS filename actually referenced in any .html template,
#    whether written as {% static 'css/foo.css' %} or a plain href/src path
#    ending in css/foo.css. Also catch references inside .py files (e.g.
#    render() calls building paths dynamically) and .css files (@import).
grep -rEho "css/[A-Za-z0-9_./-]+\.css" \
    --include="*.html" \
    --include="*.py" \
    --include="*.css" \
    --include="*.js" \
    "$PROJECT_ROOT" 2>/dev/null \
    | xargs -r -n1 basename \
    | sort -u > "$TMP_USED"

# 2. Collect every CSS file that physically exists in static/css/
find "$CSS_DIR" -maxdepth 1 -name "*.css" -printf "%f\n" \
    | sort -u > "$TMP_ALL"

# 3. Diff: files on disk that never showed up as "used"
echo "=== CSS files referenced somewhere in templates/code: $(wc -l < "$TMP_USED") ==="
echo "=== CSS files present in static/css/: $(wc -l < "$TMP_ALL") ==="
echo
echo "=== UNUSED CSS files (safe-to-review for deletion) ==="
comm -23 "$TMP_ALL" "$TMP_USED" | tee /tmp/unused_css_list.txt
echo
echo "Full unused file paths (for deletion / review):"
while read -r f; do
    echo "$CSS_DIR/$f"
done < /tmp/unused_css_list.txt
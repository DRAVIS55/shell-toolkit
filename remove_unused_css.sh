#!/usr/bin/env bash
# remove_unused_css.sh
#
# Moves the CSS files identified as "unused" by find_unused_css.sh into a
# backup folder (does NOT delete them), so you can test the site first.
# If something breaks, just run with --restore to put everything back.
#
# Usage:
#   ./remove_unused_css.sh /path/to/project_root            # move unused -> backup
#   ./remove_unused_css.sh /path/to/project_root --restore  # put them back
#   ./remove_unused_css.sh /path/to/project_root --purge    # permanently delete backup (only after you've tested!)
#
# Requires /tmp/unused_css_list.txt to exist (created by find_unused_css.sh)

set -euo pipefail

if [[ "${1:-}" == --* ]]; then
    # First arg is a flag (e.g. ./remove_unused_css.sh --purge) -> assume cwd is the project root
    PROJECT_ROOT="."
    MODE="${1:-}"
else
    PROJECT_ROOT="${1:-.}"
    MODE="${2:-}"
fi
CSS_DIR="$PROJECT_ROOT/static/css"
BACKUP_DIR="$PROJECT_ROOT/static/css/_unused_backup"
LIST_FILE="/tmp/unused_css_list.txt"

if [[ ! -d "$CSS_DIR" ]]; then
    echo "Error: $CSS_DIR not found." >&2
    exit 1
fi

case "$MODE" in
  --restore)
    if [[ ! -d "$BACKUP_DIR" ]]; then
        echo "Nothing to restore — $BACKUP_DIR doesn't exist." >&2
        exit 1
    fi
    echo "Restoring files from $BACKUP_DIR back to $CSS_DIR ..."
    mv -v "$BACKUP_DIR"/*.css "$CSS_DIR"/ 2>/dev/null || true
    rmdir "$BACKUP_DIR" 2>/dev/null || echo "Note: $BACKUP_DIR not empty, left in place."
    echo "Restore complete."
    ;;

  --purge)
    if [[ ! -d "$BACKUP_DIR" ]]; then
        echo "Nothing to purge — $BACKUP_DIR doesn't exist." >&2
        exit 1
    fi
    read -rp "This will PERMANENTLY delete $(find "$BACKUP_DIR" -name '*.css' | wc -l) backed-up CSS files. Type 'yes' to confirm: " CONFIRM
    if [[ "$CONFIRM" == "yes" ]]; then
        rm -rfv "$BACKUP_DIR"
        echo "Purged."
    else
        echo "Aborted — nothing deleted."
    fi
    ;;

  "")
    if [[ ! -s "$LIST_FILE" ]]; then
        echo "Error: $LIST_FILE not found or empty. Run find_unused_css.sh first." >&2
        exit 1
    fi
    mkdir -p "$BACKUP_DIR"
    echo "Moving $(wc -l < "$LIST_FILE") unused CSS files to $BACKUP_DIR ..."
    while read -r f; do
        [[ -z "$f" ]] && continue
        if [[ -f "$CSS_DIR/$f" ]]; then
            mv -v "$CSS_DIR/$f" "$BACKUP_DIR/"
        else
            echo "  (skip, not found) $f"
        fi
    done < "$LIST_FILE"
    echo
    echo "Done. Now restart your dev server / run collectstatic and click through every page."
    echo "  - If everything looks fine:   ./remove_unused_css.sh \"$PROJECT_ROOT\" --purge"
    echo "  - If something breaks:        ./remove_unused_css.sh \"$PROJECT_ROOT\" --restore"
    ;;

  *)
    echo "Unknown option: $MODE (use --restore or --purge)" >&2
    exit 1
    ;;
esac
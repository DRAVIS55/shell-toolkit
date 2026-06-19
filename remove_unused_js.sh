#!/usr/bin/env bash
# remove_unused_js.sh
#
# Moves the JS files identified as "unused" by find_unused_js.sh into a
# backup folder (does NOT delete them), so you can test the site first.
# If something breaks, just run with --restore to put everything back.
#
# Usage:
#   ./remove_unused_js.sh                 # (run from project root) move unused -> backup
#   ./remove_unused_js.sh --restore       # put them back
#   ./remove_unused_js.sh --purge         # permanently delete backup (only after testing!)
#   ./remove_unused_js.sh /path/to/root [--restore|--purge]   # explicit root also works
#
# Requires /tmp/unused_js_list.txt to exist (created by find_unused_js.sh)

set -euo pipefail

if [[ "${1:-}" == --* ]]; then
    # First arg is a flag -> assume cwd is the project root
    PROJECT_ROOT="."
    MODE="${1:-}"
else
    PROJECT_ROOT="${1:-.}"
    MODE="${2:-}"
fi

JS_DIR="$PROJECT_ROOT/static/js"
BACKUP_DIR="$PROJECT_ROOT/static/js/_unused_backup"
LIST_FILE="/tmp/unused_js_list.txt"

if [[ ! -d "$JS_DIR" ]]; then
    echo "Error: $JS_DIR not found." >&2
    exit 1
fi

case "$MODE" in
  --restore)
    if [[ ! -d "$BACKUP_DIR" ]]; then
        echo "Nothing to restore — $BACKUP_DIR doesn't exist." >&2
        exit 1
    fi
    echo "Restoring files from $BACKUP_DIR back to $JS_DIR ..."
    mv -v "$BACKUP_DIR"/*.js "$JS_DIR"/ 2>/dev/null || true
    rmdir "$BACKUP_DIR" 2>/dev/null || echo "Note: $BACKUP_DIR not empty, left in place."
    echo "Restore complete."
    ;;

  --purge)
    if [[ ! -d "$BACKUP_DIR" ]]; then
        echo "Nothing to purge — $BACKUP_DIR doesn't exist." >&2
        exit 1
    fi
    read -rp "This will PERMANENTLY delete $(find "$BACKUP_DIR" -name '*.js' | wc -l) backed-up JS files. Type 'yes' to confirm: " CONFIRM
    if [[ "$CONFIRM" == "yes" ]]; then
        rm -rfv "$BACKUP_DIR"
        echo "Purged."
    else
        echo "Aborted — nothing deleted."
    fi
    ;;

  "")
    if [[ ! -s "$LIST_FILE" ]]; then
        echo "Error: $LIST_FILE not found or empty. Run find_unused_js.sh first." >&2
        exit 1
    fi
    mkdir -p "$BACKUP_DIR"
    echo "Moving $(wc -l < "$LIST_FILE") unused JS files to $BACKUP_DIR ..."
    while read -r f; do
        [[ -z "$f" ]] && continue
        if [[ -f "$JS_DIR/$f" ]]; then
            mv -v "$JS_DIR/$f" "$BACKUP_DIR/"
        else
            echo "  (skip, not found) $f"
        fi
    done < "$LIST_FILE"
    echo
    echo "Done. Now restart your dev server / run collectstatic and click through every page"
    echo "with the browser console open (JS errors are louder than missing CSS)."
    echo "  - If everything looks fine:   ./remove_unused_js.sh --purge"
    echo "  - If something breaks:        ./remove_unused_js.sh --restore"
    ;;

  *)
    echo "Unknown option: $MODE (use --restore or --purge)" >&2
    exit 1
    ;;
esac
#!/bin/zsh
# ==================================================
#  Find Torrent — Finder Quick Action Script
#  Date:    Dec 2025
# ==================================================

set -e
emulate -LR zsh

SRC_DIR="$(cd "$(dirname "$0")" && pwd)"
NAME="Find Torrent"
LOG="/tmp/find_torrent_run.log"

echo "[$(date)] Starting ${NAME}" >"$LOG"

# --------------------------------------------------
#  Validate input
# --------------------------------------------------
if [[ $# -ne 1 ]]; then
    osascript -e 'display dialog "Select exactly one file or folder." \
        buttons {"OK"} with icon caution'
    exit 1
fi

selected_path="$1"
echo "Selected path: $selected_path" >>"$LOG"

# --------------------------------------------------
#  Get Finder visible name
# --------------------------------------------------
visible_name=$(/usr/bin/osascript \
    "$SRC_DIR/GetFinderName.applescript" "$selected_path" 2>/dev/null)
echo "Visible name: $visible_name" >>"$LOG"

# --------------------------------------------------
#  Locate torrent candidates
# --------------------------------------------------
# We’ll output each path null-separated to handle spaces safely.
IFS=$'\n' results=($(mdfind -name "${visible_name}" | grep -i '\.torrent$' | sort))
count=${#results[@]}
echo "Found $count torrent(s)" >>"$LOG"

if (( count == 0 )); then
    osascript -e "display dialog \"No torrent files found for \
        '${visible_name}'.\" buttons {\"OK\"}"
    exit 0
elif (( count == 1 )); then
    open "${results[1]}"
    echo "Opened: ${results[1]}" >>"$LOG"
    exit 0
fi

# --------------------------------------------------
#  Multiple results — pass via temp file, null separated
# --------------------------------------------------
tmpfile=$(mktemp /tmp/findtorrent_list.XXXXXX)
printf "%s\0" "${results[@]}" >"$tmpfile"

choice=$(/usr/bin/osascript "$SRC_DIR/TorrentDialog.applescript" \
          "$visible_name" "$tmpfile" 2>/dev/null)
rm -f "$tmpfile"

if [[ -z "$choice" ]]; then
    echo "Dialog canceled or no selection." >>"$LOG"
    exit 0
fi

if [[ -f "$choice" ]]; then
    echo "Opening: $choice" >>"$LOG"
    open "$choice"
else
    echo "File not found: $choice" >>"$LOG"
    osascript -e "display dialog \"Torrent not found:\n${choice}\" \
        buttons {\"OK\"}"
fi

echo "✅ Done." >>"$LOG"
exit 0

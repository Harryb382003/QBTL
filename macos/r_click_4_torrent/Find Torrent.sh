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
config_file="$HOME/.config/qbtl/find-torrent.conf"
PERL_BIN=""
if [[ -r "$config_file" ]]; then
    while IFS='=' read -r key value || [[ -n "$key" ]]; do
        if [[ "$key" == PERL_BIN ]]; then
            PERL_BIN=${value/#'$HOME\/'/$HOME\/}
        fi
    done < "$config_file"
fi
if [[ "$PERL_BIN" != "$HOME"/perl5/perlbrew/perls/*/bin/perl || ! -x "$PERL_BIN" ]]; then
    echo "Missing or invalid Perlbrew PERL_BIN" >>"$LOG"
    /usr/bin/osascript -e 'display alert "Configure PERL_BIN in ~/.config/qbtl/find-torrent.conf to use your Perlbrew installation."'
    exit 1
fi
QBTL_FIND="$SRC_DIR/../../bin/qbtl-find-torrent"
if [[ -f "$SRC_DIR/bin/qbtl-find-torrent" ]]; then
    QBTL_FIND="$SRC_DIR/bin/qbtl-find-torrent"
fi
if ! paths_raw=$("$PERL_BIN" "$QBTL_FIND" "$visible_name" 2>>"$LOG"); then
    echo "Torrent search failed" >>"$LOG"
    /usr/bin/osascript -e 'display alert "Torrent search failed" message "See /tmp/find_torrent_run.log for details."'
    exit 1
fi
# Split on NUL and discard the empty trailing field.
results=(${(0)paths_raw})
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

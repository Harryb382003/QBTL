#!/bin/zsh
# ==================================================
#  Find Torrent — Quick Action Uninstaller
#  Version: 2.0 (zsh-native, stable)
#  Date:    Dec 2025
# ==================================================
#  Removes workflow, support files, and unregisters
#  the Finder Quick Action cleanly.
# ==================================================

set -e
emulate -LR zsh

NAME="Find Torrent"
BUNDLE_ID="org.qbtl.find-torrent"
config_file="$HOME/.config/qbtl/find-torrent.conf"
if [[ -r "$config_file" ]]; then
  while IFS='=' read -r key value || [[ -n "$key" ]]; do
    if [[ "$key" == BUNDLE_ID && "$value" =~ ^[A-Za-z0-9][-A-Za-z0-9.]*$ ]]; then
      BUNDLE_ID="$value"
    fi
  done < "$config_file"
fi
WORKFLOW_DEST="$HOME/Library/Services/${NAME}.workflow"
SUPPORT_DIR="$HOME/Library/Application Support/${NAME}"
LOGFILE="/tmp/uninstall_${NAME// /_}.log"

echo "=================================================="
echo " Uninstalling $NAME — $(date)"
echo "=================================================="

# --------------------------------------------------
# Remove workflow and support files
# --------------------------------------------------
if [[ -d "$WORKFLOW_DEST" ]]; then
  echo "🗑️  Removing workflow: $WORKFLOW_DEST"
  rm -rf "$WORKFLOW_DEST"
else
  echo "⚪ Skipping (not found): $WORKFLOW_DEST"
fi

if [[ -d "$SUPPORT_DIR" ]]; then
  echo "🗑️  Removing support files: $SUPPORT_DIR"
  rm -rf "$SUPPORT_DIR"
else
  echo "⚪ Skipping (not found): $SUPPORT_DIR"
fi

# --------------------------------------------------
# Unregister plugin + clear metadata
# --------------------------------------------------
echo "🧹 Unregistering workflow..."
/usr/bin/pluginkit -r "$WORKFLOW_DEST" 2>/dev/null || true
/usr/bin/pluginkit -e ignore -i "$BUNDLE_ID" 2>/dev/null || true
/usr/bin/mdimport -r "$WORKFLOW_DEST" >/dev/null 2>&1 || true

# --------------------------------------------------
# Restart Finder and Automator to refresh menu
# --------------------------------------------------
echo "♻️  Restarting Finder..."
/usr/bin/killall Finder 2>/dev/null && echo "Finder relaunched."
/usr/bin/killall Automator 2>/dev/null || true

# --------------------------------------------------
# Log completion
# --------------------------------------------------
{
  echo "Uninstalled: $(date)"
  echo "Removed: $WORKFLOW_DEST"
  echo "Removed: $SUPPORT_DIR"
  echo "BundleID: $BUNDLE_ID"
} >"$LOGFILE"

echo
echo "✅ Uninstall complete!"
echo "Removed Quick Action: $NAME"
echo "Log: $LOGFILE"
echo "=================================================="

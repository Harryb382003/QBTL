#!/bin/zsh
# ==================================================
#  Find Torrent — Quick Action Installer
#  Version: 2.0 (zsh-native, stable)
#  Date:    Dec 2025
# ==================================================
#  Copies verified workflow + support scripts into
#  proper user locations and registers with Finder.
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
SRC_DIR="$(cd "$(dirname "$0")" && pwd)"
WORKFLOW_SRC="$SRC_DIR//${NAME}.workflow"
WORKFLOW_DEST="$HOME/Library/Services/${NAME}.workflow"
SUPPORT_DIR="$HOME/Library/Application Support/${NAME}"
LOGFILE="/tmp/install_${NAME// /_}.log"

echo "=================================================="
echo " Installing $NAME — $(date)"
echo "=================================================="

# --------------------------------------------------
# Verify source workflow exists
# --------------------------------------------------
if [[ ! -d "$WORKFLOW_SRC" ]]; then
  echo "❌ Workflow template missing: $WORKFLOW_SRC"
  exit 1
fi

# --------------------------------------------------
# Create directories
# --------------------------------------------------
mkdir -p "$SUPPORT_DIR"
mkdir -p "$HOME/Library/Services"

# --------------------------------------------------
# Copy workflow & support scripts
# --------------------------------------------------
echo "Copying workflow..."
rm -rf "$WORKFLOW_DEST"
cp -R "$WORKFLOW_SRC" "$WORKFLOW_DEST"

echo "Copying scripts..."
mkdir -p "$SUPPORT_DIR/bin" "$SUPPORT_DIR/lib/QBTL/Search"
mkdir -p "$SUPPORT_DIR/lib/QBTL/Process"
cp -f "$SRC_DIR/../../lib/QBTL/Config.pm" "$SUPPORT_DIR/lib/QBTL/"
cp -f "$SRC_DIR/../../lib/QBTL.pm" "$SUPPORT_DIR/lib/"
cp -f "$SRC_DIR/../../lib/QBTL/Process/"{Errors,Diagnostics}.pm "$SUPPORT_DIR/lib/QBTL/Process/"
cp -f "$SRC_DIR/../../bin/qbtl-find-torrent" "$SUPPORT_DIR/bin/"
cp -f "$SRC_DIR/../../lib/QBTL/Search/Spotlight.pm" "$SUPPORT_DIR/lib/QBTL/Search/"
cp -f "$SRC_DIR/${NAME}.sh" "$SUPPORT_DIR/"
cp -f "$SRC_DIR/"{GetFinderName.applescript,TorrentDialog.applescript} \
  "$SUPPORT_DIR/" 2>/dev/null || true
chmod +x "$SUPPORT_DIR/${NAME}.sh"

# --------------------------------------------------
# Register workflow & refresh Finder
# --------------------------------------------------
echo "Registering workflow..."
/usr/bin/mdimport "$WORKFLOW_DEST" >/dev/null 2>&1 || true
/usr/bin/pluginkit -a "$WORKFLOW_DEST" 2>/dev/null || true
/usr/bin/pluginkit -e use -i "$BUNDLE_ID" 2>/dev/null || true

echo "Refreshing Finder..."
/usr/bin/killall Finder 2>/dev/null && echo "Finder relaunched."

# --------------------------------------------------
# Verify install
# --------------------------------------------------
if pluginkit -m | grep -qi "$BUNDLE_ID"; then
  echo "✅ Quick Action successfully registered."
else
  echo "⚠️  Workflow may not yet appear (relogin may help)."
fi

# --------------------------------------------------
# Summary
# --------------------------------------------------
{
  echo "Installed: $(date)"
  echo "Workflow: $WORKFLOW_DEST"
  echo "Support:  $SUPPORT_DIR"
  echo "BundleID: $BUNDLE_ID"
} >"$LOGFILE"

echo
echo "✅ Installation complete!"
echo "Quick Action: Finder → Quick Actions → $NAME"
echo "Support files: $SUPPORT_DIR"
echo "Log: $LOGFILE"
echo "=================================================="

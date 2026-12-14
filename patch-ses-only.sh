#!/bin/bash

# ========================================
# patch-ses-only.sh
# ========================================
# Quick wrapper to re-apply SES patches without full Ghost update
# Useful when:
#   - Patcher failed during update.sh
#   - You fixed the patch file and want to retry
#   - You want to apply SES to existing Ghost installation
#
# Usage:
#   ./patch-ses-only.sh [--with-config]
#

set -e

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
WITH_CONFIG=false

# Parse arguments
if [ "$1" = "--with-config" ]; then
  WITH_CONFIG=true
fi

echo "==========================================="
echo "SES Patch-Only Mode"
echo "==========================================="
echo ""

# Auto-detect Ghost installation
GHOST_PATH=""

# Common locations
if [ -d "/var/www/ghost" ]; then
  GHOST_PATH="/var/www/ghost"
elif [ -d "$HOME/ghost" ]; then
  GHOST_PATH="$HOME/ghost"
fi

# Allow override
if [ -n "$GHOST_DIR" ]; then
  GHOST_PATH="$GHOST_DIR"
fi

if [ -z "$GHOST_PATH" ]; then
  echo "❌ Could not auto-detect Ghost installation"
  echo ""
  echo "Please set GHOST_DIR environment variable:"
  echo "  export GHOST_DIR=/path/to/ghost"
  echo "  ./patch-ses-only.sh"
  echo ""
  echo "Or run apply-ses-patch.sh directly:"
  echo "  ./apply-ses-patch.sh /path/to/ghost"
  exit 1
fi

echo "Detected Ghost at: $GHOST_PATH"
echo ""

if [ "$WITH_CONFIG" = true ]; then
  echo "Mode: Apply patches + update config"
  echo ""
  exec "$SCRIPT_DIR/apply-ses-patch.sh" --update-config "$GHOST_PATH"
else
  echo "Mode: Apply patches only (config unchanged)"
  echo ""
  echo "To also update config, run:"
  echo "  ./patch-ses-only.sh --with-config"
  echo ""
  exec "$SCRIPT_DIR/apply-ses-patch.sh" "$GHOST_PATH"
fi

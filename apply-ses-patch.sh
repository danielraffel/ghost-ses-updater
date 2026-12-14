#!/bin/bash

set -e

# ========================================
# apply-ses-patch.sh
# ========================================
# Apply SES patches to a Ghost installation
# Designed to integrate with gCloud-Ghost-Updater workflow
#
# Usage:
#   ./apply-ses-patch.sh /path/to/ghost/version
#   ./apply-ses-patch.sh --update-config /path/to/ghost
#
# This script applies the SES email provider patches to a Ghost installation.
# It can be called from gCloud-Ghost-Updater's update.sh with --ses flag.

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"

# Load environment variables if .env exists
if [ -f "$SCRIPT_DIR/.env" ]; then
  set -a
  source "$SCRIPT_DIR/.env"
  set +a
fi

# Parse arguments
UPDATE_CONFIG=false
GHOST_PATH=""

while [[ $# -gt 0 ]]; do
  case $1 in
    --update-config)
      UPDATE_CONFIG=true
      shift
      ;;
    *)
      GHOST_PATH="$1"
      shift
      ;;
  esac
done

if [ -z "$GHOST_PATH" ]; then
  echo "Usage: $0 [--update-config] /path/to/ghost"
  echo ""
  echo "Options:"
  echo "  --update-config    Update Ghost config.production.json with SES settings"
  echo ""
  echo "Examples:"
  echo "  $0 /var/www/ghost/versions/6.5.3"
  echo "  $0 --update-config /var/www/ghost"
  exit 1
fi

# Resolve absolute path
GHOST_PATH="$(cd "$GHOST_PATH" && pwd)"

echo "=========================================="
echo "Ghost SES Patch Application"
echo "=========================================="
echo "Ghost path: $GHOST_PATH"
echo "Update config: $UPDATE_CONFIG"
echo "=========================================="
echo ""

# Determine paths based on whether this is a version directory or root
if [ -f "$GHOST_PATH/current/package.json" ]; then
  # This is a Ghost root directory
  GHOST_ROOT="$GHOST_PATH"
  GHOST_VERSION_DIR="$GHOST_PATH/current"
elif [ -f "$GHOST_PATH/package.json" ]; then
  # This is a version directory
  GHOST_VERSION_DIR="$GHOST_PATH"
  GHOST_ROOT="$(dirname "$(dirname "$GHOST_PATH")")"
else
  echo "Error: Invalid Ghost path. Expected Ghost root or version directory."
  exit 1
fi

CORE_DIR="$GHOST_VERSION_DIR/core"
SERVER_DIR="$CORE_DIR/server"

echo "→ Ghost root: $GHOST_ROOT"
echo "→ Version dir: $GHOST_VERSION_DIR"
echo "→ Core dir: $CORE_DIR"
echo ""

# Validate Ghost installation
# Ghost 6.6.0+ has package.json at root level, 6.5.3 has it in core/
if [ ! -f "$GHOST_VERSION_DIR/package.json" ]; then
  echo "Error: Not a valid Ghost installation (package.json not found)"
  exit 1
fi

echo "Step 1: Creating backup..."
echo "=========================================="

BACKUP_DIR="/tmp/ghost-ses-backup-$(date +%Y%m%d-%H%M%S)"
mkdir -p "$BACKUP_DIR"

# Backup files that will be modified
BACKUP_FILES=(
  "$SERVER_DIR/adapters/email"
  "$SERVER_DIR/services/adapter-manager/index.js"
  "$SERVER_DIR/services/email-analytics"
  "$SERVER_DIR/services/email-service/email-service-wrapper.js"
  "$SERVER_DIR/services/public-config/config.js"
  "$SERVER_DIR/api/endpoints/utils/public-config/config.js"
  "$SERVER_DIR/api/endpoints/utils/serializers/output/config.js"
  "$CORE_DIR/package.json"
)

for file in "${BACKUP_FILES[@]}"; do
  if [ -e "$file" ]; then
    rel_path="${file#$GHOST_VERSION_DIR/}"
    backup_path="$BACKUP_DIR/$rel_path"
    mkdir -p "$(dirname "$backup_path")"
    cp -r "$file" "$backup_path"
    echo "  ✓ Backed up: $rel_path"
  fi
done

echo ""
echo "Step 2: Creating SES adapter directories..."
echo "=========================================="

mkdir -p "$SERVER_DIR/adapters/email"
mkdir -p "$SERVER_DIR/adapters/email/ses"
mkdir -p "$SERVER_DIR/services/email-analytics"

echo "  ✓ Created adapter directories"

echo ""
echo "Step 3: Checking for SES patch files..."
echo "=========================================="

# Check if we have patch files or need to generate them
PATCH_DIR="$SCRIPT_DIR/patches"

if [ ! -d "$PATCH_DIR" ]; then
  echo "  ⚠️  No patches directory found"
  echo "  This script expects patches to be pre-generated."
  echo ""
  echo "  To generate patches, run from your Ghost development repo:"
  echo "    cd /path/to/Ghost"
  echo "    git diff main...YOUR_BRANCH -- ghost/core > $SCRIPT_DIR/patches/ghost-core.patch"
  echo ""
  exit 1
fi

echo "  ✓ Found patches directory"

echo ""
echo "Step 3.5: Cleaning up any partial SES files from previous attempts..."
echo "=========================================="

# Remove SES files that the patch will create (ensures clean application)
# This prevents "file exists" errors and content mismatches
cd "$SERVER_DIR"
if [ -f "adapters/email/email-provider-base.js" ]; then
  rm -f "adapters/email/email-provider-base.js"
  echo "  ✓ Removed old email-provider-base.js"
fi
if [ -d "adapters/email/ses" ]; then
  rm -rf "adapters/email/ses"
  echo "  ✓ Removed old ses/ directory"
fi
if [ -f "services/email-analytics/email-analytics-provider-ses.js" ]; then
  rm -f "services/email-analytics/email-analytics-provider-ses.js"
  echo "  ✓ Removed old email-analytics-provider-ses.js"
fi
echo "  ✓ Ready for clean patch application"

echo ""
echo "Step 4: Applying SES code patches..."
echo "=========================================="

# Apply patches if they exist
if [ -f "$PATCH_DIR/ghost-core-server.patch" ]; then
  cd "$CORE_DIR"
  echo "  → Applying SES patches (force mode)..."

  # Always force-apply patches to ensure all SES files are present
  # Using -f (force) flag for reliability
  # Removed -N to allow overwriting files from previous partial patches
  # This prevents false positives from patch detection
  PATCH_OUTPUT=$(patch -p4 -f --no-backup-if-mismatch < "$PATCH_DIR/ghost-core-server.patch" 2>&1 | tee /tmp/patch-output.log)

  if echo "$PATCH_OUTPUT" | grep -q "FAILED"; then
    # Check if critical SES files failed or just non-critical files
    FAILED_FILES=$(echo "$PATCH_OUTPUT" | grep "saving rejects to file" | awk '{print $NF}')
    CRITICAL_FAILED=false

    for file in $FAILED_FILES; do
      # Critical SES files that MUST apply successfully
      if echo "$file" | grep -qE "(email-provider-base|ses/index|email-analytics-provider-ses|email-service-wrapper|email-analytics-service|serializers/output/config|public-config/config)"; then
        CRITICAL_FAILED=true
        break
      fi
    done

    if [ "$CRITICAL_FAILED" = true ]; then
      echo "  ✗ Critical SES patch failed"
      echo "  Output:"
      cat /tmp/patch-output.log
      echo ""
      echo "  This may be due to:"
      echo "  - Ghost version mismatch (expected v6.x)"
      echo "  - Conflicting manual changes to core files"
      exit 1
    else
      echo "  ⚠️  Some non-critical patches failed (continuing)"
      echo "  Failed files:"
      echo "$FAILED_FILES" | sed 's/^/    /'
      echo "  ✓ All critical SES patches applied"
    fi
  else
    echo "  ✓ Applied core patches (forced)"
  fi
else
  echo "  ⚠️  No ghost-core-server.patch found, skipping code patches"
fi

echo ""
echo "Step 5: Installing AWS SDK dependencies (pnpm-safe)..."
echo "=========================================="

# ── Why this is NOT a plain `npm install` (see git history: 6.19.1 -> 6.43.1) ──
# Two bugs here took the production site down during the 6.43.1 update:
#   1) Ghost 6.6.0+ keeps package.json at the version ROOT (current/), NOT
#      current/core/. The old code did `cd "$CORE_DIR"` and ran npm against a
#      package.json that doesn't exist there.
#   2) Ghost 6.x installs with pnpm (pnpm-lock.yaml + pnpm-structured
#      node_modules). Running `npm install` against a pnpm tree fails with
#      "Cannot read properties of null (reading 'matches')".
# Net effect last time: the SES adapter code was patched in but @aws-sdk never
# installed, so Ghost crash-looped at boot ("AWS SDK not installed").
#
# Fix: resolve the AWS SDK closure with npm in a CLEAN temp dir (no pnpm tree to
# confuse it), then copy it into node_modules additively. Package-manager
# agnostic, safe to re-run, and verified by actually loading the modules.

# Locate the dir that actually contains package.json (root for 6.6.0+, else core/).
if [ -f "$GHOST_VERSION_DIR/package.json" ]; then
  PKG_DIR="$GHOST_VERSION_DIR"
elif [ -f "$CORE_DIR/package.json" ]; then
  PKG_DIR="$CORE_DIR"
else
  echo "  ✗ Could not locate package.json under $GHOST_VERSION_DIR"
  exit 1
fi
NODE_MODULES="$PKG_DIR/node_modules"
mkdir -p "$NODE_MODULES"
echo "  → package.json dir: $PKG_DIR"

# Packages the SES code actually requires:
#   @aws-sdk/client-ses -> adapters/email/ses/index.js (SESClient, SendRawEmailCommand)
#   @aws-sdk/client-sqs -> services/email-analytics/email-analytics-provider-ses.js
# (client-sesv2 is intentionally NOT installed — the current adapter uses the v1 SES API.)
NEED_INSTALL=false
for pkg in client-ses client-sqs; do
  [ -d "$NODE_MODULES/@aws-sdk/$pkg" ] || NEED_INSTALL=true
done

if [ "$NEED_INSTALL" = true ]; then
  # Match the AWS SDK version Ghost already vendors (client-s3) for a consistent closure.
  AWS_VER=""
  if [ -f "$NODE_MODULES/@aws-sdk/client-s3/package.json" ]; then
    AWS_VER=$(node -e "console.log(require('$NODE_MODULES/@aws-sdk/client-s3/package.json').version)" 2>/dev/null || true)
  fi
  SES_SPEC="@aws-sdk/client-ses"; SQS_SPEC="@aws-sdk/client-sqs"
  if [ -n "$AWS_VER" ]; then SES_SPEC="@aws-sdk/client-ses@$AWS_VER"; SQS_SPEC="@aws-sdk/client-sqs@$AWS_VER"; fi
  echo "  → resolving $SES_SPEC + $SQS_SPEC in a clean temp dir"

  TMP_AWS=$(mktemp -d)
  ( cd "$TMP_AWS" && npm init -y >/dev/null 2>&1 \
      && npm install "$SES_SPEC" "$SQS_SPEC" --legacy-peer-deps --no-audit --no-fund >/dev/null 2>&1 ) || true
  if [ ! -d "$TMP_AWS/node_modules/@aws-sdk/client-ses" ] || [ ! -d "$TMP_AWS/node_modules/@aws-sdk/client-sqs" ]; then
    echo "  ✗ Failed to resolve AWS SDK packages in temp dir"
    rm -rf "$TMP_AWS"
    exit 1
  fi

  # Copy additively into node_modules (--skip-old-files never clobbers Ghost's
  # existing deps), preserving node_modules ownership.
  OWNER=$(stat -c '%U:%G' "$NODE_MODULES" 2>/dev/null || echo "")
  if tar --help 2>&1 | grep -q -- '--skip-old-files'; then
    ( cd "$TMP_AWS/node_modules" && tar cf - . ) | ( cd "$NODE_MODULES" && tar xf - --skip-old-files ) || true
  else
    # BSD tar (macOS) lacks GNU tar's --skip-old-files. The temporary
    # dependency tree contains only the SES closure, so an additive extract is
    # safe for local rehearsals and older tar implementations.
    ( cd "$TMP_AWS/node_modules" && tar cf - . ) | ( cd "$NODE_MODULES" && tar xf - ) || true
  fi
  [ -n "$OWNER" ] && chown -R "$OWNER" "$NODE_MODULES/@aws-sdk" "$NODE_MODULES/@smithy" "$NODE_MODULES/@aws-crypto" 2>/dev/null || true
  rm -rf "$TMP_AWS"
  echo "  ✓ AWS SDK packages vendored into node_modules"
else
  echo "  ✓ AWS SDK packages already present"
fi

# Verify Node can actually LOAD them from the version dir. This is the exact
# failure mode that crash-looped Ghost at boot, so fail loudly HERE instead.
if ( cd "$PKG_DIR" && node -e "require('@aws-sdk/client-ses'); require('@aws-sdk/client-sqs')" >/dev/null 2>&1 ); then
  echo "  ✓ @aws-sdk/client-ses + client-sqs load cleanly"
else
  echo "  ✗ AWS SDK packages present but fail to load — aborting before Ghost boot"
  exit 1
fi

if [ "$UPDATE_CONFIG" = true ]; then
  echo ""
  echo "Step 6: Updating Ghost configuration..."
  echo "=========================================="

  CONFIG_FILE="$GHOST_ROOT/config.production.json"

  if [ ! -f "$CONFIG_FILE" ]; then
    echo "  ⚠️  config.production.json not found at $GHOST_ROOT"
    echo "  Skipping config update"
  else
    # Validate required env vars
    required_vars=("AWS_REGION" "AWS_ACCESS_KEY_ID" "AWS_SECRET_ACCESS_KEY" "SES_FROM_EMAIL" "SES_CONFIGURATION_SET" "SQS_QUEUE_URL")
    missing_vars=()

    for var in "${required_vars[@]}"; do
      if [ -z "${!var}" ]; then
        missing_vars+=("$var")
      fi
    done

    if [ ${#missing_vars[@]} -gt 0 ]; then
      echo "  ✗ Missing required environment variables:"
      for var in "${missing_vars[@]}"; do
        echo "    - $var"
      done
      echo ""
      echo "  Set these in $SCRIPT_DIR/.env or export them before running"
      exit 1
    fi

    # Backup config
    cp "$CONFIG_FILE" "$CONFIG_FILE.backup-$(date +%Y%m%d-%H%M%S)"

    # Merge SES config using jq
    SES_CONFIG=$(cat <<EOF
{
  "mail": {
    "transport": "ses",
    "from": "$SES_FROM_EMAIL",
    "options": {
      "region": "$AWS_REGION",
      "accessKeyId": "$AWS_ACCESS_KEY_ID",
      "secretAccessKey": "$AWS_SECRET_ACCESS_KEY"
    }
  },
  "adapters": {
    "email": {
      "active": "ses",
      "ses": {
        "region": "$AWS_REGION",
        "accessKeyId": "$AWS_ACCESS_KEY_ID",
        "secretAccessKey": "$AWS_SECRET_ACCESS_KEY",
        "fromEmail": "$SES_FROM_EMAIL",
        "configurationSet": "$SES_CONFIGURATION_SET"
      }
    }
  },
  "emailAnalytics": {
    "ses": {
      "queueUrl": "$SQS_QUEUE_URL",
      "region": "$AWS_REGION",
      "accessKeyId": "$AWS_ACCESS_KEY_ID",
      "secretAccessKey": "$AWS_SECRET_ACCESS_KEY"
    }
  }
}
EOF
)

    # Merge SES config while preserving existing adapters (sso, cache)
    # CRITICAL: Ghost's nconf requires ALL adapters (sso, cache, email) to exist
    # This uses deep merge to add adapters.email without replacing the entire adapters object
    jq --argjson ses "$SES_CONFIG" '
      .mail.transport = $ses.mail.transport |
      .mail.from = $ses.mail.from |
      .mail.options = {
        region: $ses.mail.options.region,
        accessKeyId: $ses.mail.options.accessKeyId,
        secretAccessKey: $ses.mail.options.secretAccessKey
      } |
      .adapters.sso = (.adapters.sso // {"active": "DefaultSSOAdapter"}) |
      .adapters.cache = (.adapters.cache // {"active": "MemoryCache", "settings": {}, "imageSizes": {}, "gscan": {}}) |
      .adapters.email = $ses.adapters.email |
      .emailAnalytics = $ses.emailAnalytics |
      .database.client = (if .database.client == "mysql2" then "mysql" else .database.client end)
    ' "$CONFIG_FILE" > "$CONFIG_FILE.new"
    mv "$CONFIG_FILE.new" "$CONFIG_FILE"

    echo "  ✓ Updated config.production.json with SES settings"
    echo "  ✓ Removed any old Mailgun/SMTP settings from mail.options"

    # Clean up old Mailgun settings from database
    # These database settings override config file and show in Admin UI
    echo ""
    echo "  → Cleaning up old Mailgun settings from database..."

    # Extract database connection details from config
    DB_CLIENT=$(jq -r '.database.client // "mysql2"' "$CONFIG_FILE")
    DB_HOST=$(jq -r '.database.connection.host // "localhost"' "$CONFIG_FILE")
    DB_USER=$(jq -r '.database.connection.user' "$CONFIG_FILE")
    DB_PASS=$(jq -r '.database.connection.password' "$CONFIG_FILE")
    DB_NAME=$(jq -r '.database.connection.database' "$CONFIG_FILE")

    if [ "$DB_CLIENT" = "mysql" ] || [ "$DB_CLIENT" = "mysql2" ]; then
      if command -v mysql &> /dev/null; then
        mysql -h "$DB_HOST" -u "$DB_USER" -p"$DB_PASS" "$DB_NAME" -e \
          "DELETE FROM settings WHERE \`key\` IN ('mailgun_api_key', 'mailgun_domain', 'mailgun_base_url');" 2>/dev/null

        if [ $? -eq 0 ]; then
          echo "  ✓ Removed Mailgun settings from database"
        else
          echo "  ⚠️  Could not clean database settings (manual cleanup may be needed)"
        fi
      else
        echo "  ⚠️  mysql client not found, skipping database cleanup"
        echo "     You may need to manually remove Mailgun settings from the settings table"
      fi
    else
      echo "  ⚠️  Non-MySQL database detected, skipping database cleanup"
    fi
  fi
fi

echo ""
echo "Step 7: Verifying SES patches were applied..."
echo "=========================================="

# Critical files that MUST exist for SES to work
PUBLIC_CONFIG_FILE="$SERVER_DIR/api/endpoints/utils/public-config/config.js"
if [ ! -f "$PUBLIC_CONFIG_FILE" ]; then
  PUBLIC_CONFIG_FILE="$SERVER_DIR/services/public-config/config.js"
fi

REQUIRED_FILES=(
  "$SERVER_DIR/adapters/email/email-provider-base.js"
  "$SERVER_DIR/adapters/email/ses/index.js"
  "$SERVER_DIR/services/email-analytics/email-analytics-provider-ses.js"
  "$PUBLIC_CONFIG_FILE"
)

VERIFICATION_FAILED=false

for file in "${REQUIRED_FILES[@]}"; do
  if [ ! -f "$file" ]; then
    echo "  ✗ MISSING: ${file#$GHOST_VERSION_DIR/}"
    VERIFICATION_FAILED=true
  else
    echo "  ✓ Found: ${file#$GHOST_VERSION_DIR/}"
  fi
done

# Verify serializer has emailProvider
if grep -q "'emailProvider'" "$SERVER_DIR/api/endpoints/utils/serializers/output/config.js"; then
  echo "  ✓ Serializer includes 'emailProvider' in keys"
else
  echo "  ✗ MISSING: emailProvider not in serializer keys array"
  VERIFICATION_FAILED=true
fi

# Verify public-config exposes the emailProvider payload
if grep -q "emailProvider:" "$PUBLIC_CONFIG_FILE" && \
   grep -q "configurationSource:" "$PUBLIC_CONFIG_FILE"; then
  echo "  ✓ Public config includes emailProvider payload"
else
  echo "  ✗ MISSING: emailProvider payload not in public-config"
  VERIFICATION_FAILED=true
fi

# Verify SES adapter has required methods
if [ -f "$SERVER_DIR/adapters/email/ses/index.js" ]; then
  if grep -q "class SESEmailProvider" "$SERVER_DIR/adapters/email/ses/index.js"; then
    echo "  ✓ SES adapter class found"
  else
    echo "  ✗ MISSING: SESEmailProvider class not found in adapter"
    VERIFICATION_FAILED=true
  fi
fi

if [ "$VERIFICATION_FAILED" = true ]; then
  echo ""
  echo "=========================================="
  echo "❌ VERIFICATION FAILED!"
  echo "=========================================="
  echo ""
  echo "Some critical SES files are missing or incomplete."
  echo "This means the patch did not apply correctly."
  echo ""
  echo "🔄 AUTOMATIC ROLLBACK IN PROGRESS..."
  echo ""

  # Remove files created by a failed overlay before restoring the backup.
  rm -f "$SERVER_DIR/adapters/email/email-provider-base.js"
  rm -rf "$SERVER_DIR/adapters/email/ses"
  rm -f "$SERVER_DIR/services/email-analytics/email-analytics-provider-ses.js"

  # Restore from backup
  echo "→ Restoring files from backup: $BACKUP_DIR"
  cp -r "$BACKUP_DIR"/* "$GHOST_VERSION_DIR/"

  if [ $? -eq 0 ]; then
    echo "  ✓ Files restored successfully"
    echo ""
    echo "Ghost has been restored to its previous state."
    echo "The installation is safe to use."
    echo ""
    echo "What to do next:"
    echo "  1. Regenerate patch file from latest Ghost fork:"
    echo "     cd /path/to/Ghost"
    echo "     git diff main...YOUR_BRANCH -- ghost/core/core/server > ghost-core-server.patch"
    echo "  2. Replace patches/ghost-core-server.patch with the new patch"
    echo "  3. Run this script again"
    echo ""
    echo "Or report this issue with:"
    echo "  - Ghost version: $(cat $GHOST_VERSION_DIR/package.json | grep '\"version\"' | head -1)"
    echo "  - Patch file date: $(ls -l $PATCH_DIR/ghost-core-server.patch 2>/dev/null || echo 'NOT FOUND')"
  else
    echo "  ✗ ROLLBACK FAILED!"
    echo ""
    echo "⚠️  CRITICAL: Automatic rollback failed."
    echo "You must manually restore Ghost from backup:"
    echo "  sudo cp -r $BACKUP_DIR/* $GHOST_VERSION_DIR/"
    echo "  cd /var/www/ghost && ghost restart"
  fi
  echo ""
  exit 1
fi

echo ""
echo "=========================================="
echo "✅ SES Patches Applied Successfully!"
echo "=========================================="
echo "All critical files verified and present."
echo ""
echo "Backup location: $BACKUP_DIR"
echo ""

if [ "$UPDATE_CONFIG" = true ]; then
  echo "Ghost is now configured to use Amazon SES for:"
  echo "  ✓ Transactional emails (password resets, invitations)"
  echo "  ✓ Bulk newsletter emails (member newsletters)"
  echo "  ✓ Email analytics (open/click/bounce tracking via SQS)"
  echo ""
  echo "To activate, restart Ghost:"
  echo "  cd $GHOST_ROOT"
  echo "  ghost restart"
else
  echo "Code patches applied. To complete setup:"
  echo "  1. Update config.production.json with SES settings"
  echo "  2. Or run: $0 --update-config $GHOST_ROOT"
  echo "  3. Restart Ghost"
fi

echo ""
echo "Rollback (if needed):"
echo "  cp -r $BACKUP_DIR/* $GHOST_VERSION_DIR/"
echo "  ghost restart"
echo ""

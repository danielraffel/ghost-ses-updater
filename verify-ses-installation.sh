#!/bin/bash

set -e

# ========================================
# verify-ses-installation.sh
# ========================================
# Comprehensive verification that SES patches are correctly installed
# Run this after any Ghost update to confirm SES is working
#
# Usage:
#   ./verify-ses-installation.sh /path/to/ghost
#

GHOST_PATH="$1"

if [ -z "$GHOST_PATH" ]; then
  echo "Usage: $0 /path/to/ghost"
  echo ""
  echo "Examples:"
  echo "  $0 /var/www/ghost"
  echo "  $0 /var/www/ghost/versions/6.6.1"
  exit 1
fi

# Resolve absolute path
GHOST_PATH="$(cd "$GHOST_PATH" && pwd)"

# Determine if this is Ghost root or version directory
if [ -f "$GHOST_PATH/current/package.json" ]; then
  GHOST_VERSION_DIR="$GHOST_PATH/current"
  CONFIG_FILE="$GHOST_PATH/config.production.json"
elif [ -f "$GHOST_PATH/package.json" ]; then
  GHOST_VERSION_DIR="$GHOST_PATH"
  GHOST_ROOT="$(dirname "$(dirname "$GHOST_PATH")")"
  CONFIG_FILE="$GHOST_ROOT/config.production.json"
else
  echo "Error: Invalid Ghost path"
  exit 1
fi

SERVER_DIR="$GHOST_VERSION_DIR/core/server"

echo "=========================================="
echo "SES Installation Verification"
echo "=========================================="
echo "Ghost path: $GHOST_VERSION_DIR"
echo "Config file: $CONFIG_FILE"
echo ""

TOTAL_CHECKS=0
PASSED_CHECKS=0
FAILED_CHECKS=0
WARNINGS=0

check_file() {
  local file="$1"
  local description="$2"
  TOTAL_CHECKS=$((TOTAL_CHECKS + 1))

  if [ -f "$file" ]; then
    echo "  ✓ $description"
    PASSED_CHECKS=$((PASSED_CHECKS + 1))
    return 0
  else
    echo "  ✗ MISSING: $description"
    echo "    Expected: $file"
    FAILED_CHECKS=$((FAILED_CHECKS + 1))
    return 1
  fi
}

check_contains() {
  local file="$1"
  local pattern="$2"
  local description="$3"
  TOTAL_CHECKS=$((TOTAL_CHECKS + 1))

  if [ ! -f "$file" ]; then
    echo "  ✗ MISSING FILE: $description"
    FAILED_CHECKS=$((FAILED_CHECKS + 1))
    return 1
  fi

  if grep -q "$pattern" "$file"; then
    echo "  ✓ $description"
    PASSED_CHECKS=$((PASSED_CHECKS + 1))
    return 0
  else
    echo "  ✗ NOT FOUND: $description"
    echo "    File: $file"
    echo "    Pattern: $pattern"
    FAILED_CHECKS=$((FAILED_CHECKS + 1))
    return 1
  fi
}

warn() {
  local message="$1"
  echo "  ⚠️  WARNING: $message"
  WARNINGS=$((WARNINGS + 1))
}

echo "Step 1: Checking SES Adapter Files"
echo "=========================================="

check_file "$SERVER_DIR/adapters/email/email-provider-base.js" \
  "email-provider-base.js exists"

check_file "$SERVER_DIR/adapters/email/ses/index.js" \
  "SES adapter (ses/index.js) exists"

check_contains "$SERVER_DIR/adapters/email/ses/index.js" \
  "class SESEmailProvider" \
  "SES adapter contains SESEmailProvider class"

check_contains "$SERVER_DIR/adapters/email/ses/index.js" \
  "async send" \
  "SES adapter has send method"

echo ""
echo "Step 2: Checking Email Analytics Files"
echo "=========================================="

check_file "$SERVER_DIR/services/email-analytics/email-analytics-provider-ses.js" \
  "email-analytics-provider-ses.js exists"

check_contains "$SERVER_DIR/services/email-analytics/email-analytics-provider-ses.js" \
  "SQSClient" \
  "SES analytics provider uses SQS"

ANALYTICS_INDEX="$SERVER_DIR/services/email-analytics/index.js"
if [ ! -f "$ANALYTICS_INDEX" ]; then
  ANALYTICS_INDEX="$SERVER_DIR/services/email-analytics/index.ts"
fi
check_contains "$ANALYTICS_INDEX" \
  "email-analytics-provider-ses" \
  "Email analytics service selects the SES provider"

echo ""
echo "Step 3: Checking Email Service Integration"
echo "=========================================="

check_contains "$SERVER_DIR/services/email-service/email-service-wrapper.js" \
  "SESEmailProvider" \
  "Email service wrapper imports the SES provider"

check_contains "$SERVER_DIR/services/email-service/email-service-wrapper.js" \
  "new SESEmailProvider" \
  "Email service wrapper creates an SES provider instance"

echo ""
echo "Step 4: Checking API Serializer"
echo "=========================================="

check_contains "$SERVER_DIR/api/endpoints/utils/serializers/output/config.js" \
  "'emailProvider'" \
  "Serializer exposes emailProvider in config API"

echo ""
echo "Step 5: Checking Public Config Service"
echo "=========================================="

PUBLIC_CONFIG_FILE="$SERVER_DIR/services/public-config/config.js"
if [ ! -f "$PUBLIC_CONFIG_FILE" ]; then
  PUBLIC_CONFIG_FILE="$SERVER_DIR/api/endpoints/utils/public-config/config.js"
fi
check_contains "$PUBLIC_CONFIG_FILE" \
  "emailProvider:" \
  "Public config exposes emailProvider payload"

check_contains "$PUBLIC_CONFIG_FILE" \
  "configurationSource:" \
  "Public config exposes email provider configuration source"

echo ""
echo "Step 6: Checking Configuration File"
echo "=========================================="

if [ -f "$CONFIG_FILE" ]; then
  echo "  ✓ Config file exists: $CONFIG_FILE"
  PASSED_CHECKS=$((PASSED_CHECKS + 1))
  TOTAL_CHECKS=$((TOTAL_CHECKS + 1))

  # Check mail.transport
  MAIL_TRANSPORT=$(jq -r '.mail.transport // "not set"' "$CONFIG_FILE" 2>/dev/null)
  TOTAL_CHECKS=$((TOTAL_CHECKS + 1))
  if [ "$MAIL_TRANSPORT" = "ses" ]; then
    echo "  ✓ mail.transport = ses"
    PASSED_CHECKS=$((PASSED_CHECKS + 1))
  else
    echo "  ✗ mail.transport = $MAIL_TRANSPORT (should be 'ses')"
    FAILED_CHECKS=$((FAILED_CHECKS + 1))
  fi

  # Check mail.from
  MAIL_FROM=$(jq -r '.mail.from // "not set"' "$CONFIG_FILE" 2>/dev/null)
  TOTAL_CHECKS=$((TOTAL_CHECKS + 1))
  if [ "$MAIL_FROM" != "not set" ]; then
    echo "  ✓ mail.from = $MAIL_FROM"
    PASSED_CHECKS=$((PASSED_CHECKS + 1))
  else
    warn "mail.from not set (will cause warning in logs)"
  fi

  # Check adapters exist
  TOTAL_CHECKS=$((TOTAL_CHECKS + 3))
  if jq -e '.adapters.sso' "$CONFIG_FILE" >/dev/null 2>&1; then
    echo "  ✓ adapters.sso exists"
    PASSED_CHECKS=$((PASSED_CHECKS + 1))
  else
    echo "  ✗ adapters.sso missing (nconf requires all adapters)"
    FAILED_CHECKS=$((FAILED_CHECKS + 1))
  fi

  if jq -e '.adapters.cache' "$CONFIG_FILE" >/dev/null 2>&1; then
    echo "  ✓ adapters.cache exists"
    PASSED_CHECKS=$((PASSED_CHECKS + 1))
  else
    echo "  ✗ adapters.cache missing (nconf requires all adapters)"
    FAILED_CHECKS=$((FAILED_CHECKS + 1))
  fi

  if jq -e '.adapters.email' "$CONFIG_FILE" >/dev/null 2>&1; then
    echo "  ✓ adapters.email exists"
    PASSED_CHECKS=$((PASSED_CHECKS + 1))
  else
    echo "  ✗ adapters.email missing"
    FAILED_CHECKS=$((FAILED_CHECKS + 1))
  fi

  # Check email adapter active
  EMAIL_ACTIVE=$(jq -r '.adapters.email.active // "not set"' "$CONFIG_FILE" 2>/dev/null)
  TOTAL_CHECKS=$((TOTAL_CHECKS + 1))
  if [ "$EMAIL_ACTIVE" = "ses" ]; then
    echo "  ✓ adapters.email.active = ses"
    PASSED_CHECKS=$((PASSED_CHECKS + 1))
  else
    echo "  ✗ adapters.email.active = $EMAIL_ACTIVE (should be 'ses')"
    FAILED_CHECKS=$((FAILED_CHECKS + 1))
  fi

  # Check SES credentials configured
  TOTAL_CHECKS=$((TOTAL_CHECKS + 1))
  if jq -e '.adapters.email.ses.region' "$CONFIG_FILE" >/dev/null 2>&1; then
    SES_REGION=$(jq -r '.adapters.email.ses.region' "$CONFIG_FILE" 2>/dev/null)
    echo "  ✓ SES region configured: $SES_REGION"
    PASSED_CHECKS=$((PASSED_CHECKS + 1))
  else
    echo "  ✗ SES configuration missing (adapters.email.ses)"
    FAILED_CHECKS=$((FAILED_CHECKS + 1))
  fi

  # Check emailAnalytics
  TOTAL_CHECKS=$((TOTAL_CHECKS + 1))
  if jq -e '.emailAnalytics.ses' "$CONFIG_FILE" >/dev/null 2>&1; then
    echo "  ✓ emailAnalytics.ses configured"
    PASSED_CHECKS=$((PASSED_CHECKS + 1))
  else
    warn "emailAnalytics.ses not configured (email tracking won't work)"
  fi

else
  echo "  ✗ Config file not found: $CONFIG_FILE"
  FAILED_CHECKS=$((FAILED_CHECKS + 1))
  TOTAL_CHECKS=$((TOTAL_CHECKS + 1))
fi

echo ""
echo "Step 7: Checking Dependencies"
echo "=========================================="

TOTAL_CHECKS=$((TOTAL_CHECKS + 1))

if (cd "$GHOST_VERSION_DIR" && node -e "require('@aws-sdk/client-ses'); require('@aws-sdk/client-sqs')" >/dev/null 2>&1); then
  echo "  ✓ @aws-sdk/client-ses and @aws-sdk/client-sqs load successfully"
  PASSED_CHECKS=$((PASSED_CHECKS + 1))
else
  echo "  ✗ AWS SES/SQS SDK packages do not load from the Ghost installation"
  FAILED_CHECKS=$((FAILED_CHECKS + 1))
fi

echo ""
echo "=========================================="
echo "Verification Results"
echo "=========================================="
echo ""
echo "Total checks: $TOTAL_CHECKS"
echo "Passed: $PASSED_CHECKS"
echo "Failed: $FAILED_CHECKS"
echo "Warnings: $WARNINGS"
echo ""

if [ $FAILED_CHECKS -eq 0 ]; then
  if [ $WARNINGS -gt 0 ]; then
    echo "✅ SES Installation VERIFIED (with warnings)"
    echo ""
    echo "Ghost should work with SES, but you may see warnings in logs."
    echo "Review warnings above and fix if needed."
    echo ""
    exit 0
  else
    echo "✅ SES Installation VERIFIED - ALL CHECKS PASSED"
    echo ""
    echo "Ghost is correctly configured to use Amazon SES."
    echo ""
    echo "Next steps:"
    echo "  1. Restart Ghost if not already running"
    echo "  2. Check logs for: 'Using Amazon SES email provider'"
    echo "  3. Visit admin UI: /ghost/settings/email-newsletter"
    echo "  4. Confirm shows: 'Amazon SES ✅'"
    echo ""
    exit 0
  fi
else
  echo "❌ SES Installation INCOMPLETE - $FAILED_CHECKS CHECKS FAILED"
  echo ""
  echo "SES is NOT correctly installed. Ghost may not work properly."
  echo ""
  echo "Common fixes:"
  echo "  1. Re-run apply-ses-patch.sh:"
  echo "     cd /path/to/ghost-ses-patcher"
  echo "     ./apply-ses-patch.sh --update-config $GHOST_PATH"
  echo ""
  echo "  2. If patches fail, regenerate patch file:"
  echo "     cd /path/to/Ghost"
  echo "     git diff main...YOUR_BRANCH -- ghost/core/core/server > ghost-core-server.patch"
  echo ""
  echo "  3. Check Ghost version matches patch file"
  echo ""
  exit 1
fi

#!/bin/bash

set -e

# ========================================
# AWS SES + SNS + SQS Infrastructure Setup
# ========================================
# This script automates the AWS infrastructure setup for Ghost SES email analytics
# Creates: SNS topics, SQS queue, SES configuration set with event destinations
#
# Prerequisites:
# - AWS CLI installed and configured with admin credentials
# - .env file with required configuration (see .env.example)

# Load environment variables from .env file
if [ -f ".env" ]; then
  set -a
  source ".env"
  set +a
else
  echo "Error: .env file not found. Copy .env.example to .env and configure it."
  exit 1
fi

# Validate required environment variables
required_vars=("AWS_REGION" "AWS_ACCESS_KEY_ID" "AWS_SECRET_ACCESS_KEY" "SES_CONFIGURATION_SET" "SES_FROM_EMAIL" "SQS_QUEUE_URL")
for var in "${required_vars[@]}"; do
  if [ -z "${!var}" ]; then
    echo "Error: $var is not set in .env file"
    exit 1
  fi
done

# Derive AWS account ID from SQS_QUEUE_URL
ACCOUNT_ID=$(echo "$SQS_QUEUE_URL" | grep -oE '[0-9]{12}')
if [ -z "$ACCOUNT_ID" ]; then
  echo "Error: Could not extract AWS Account ID from SQS_QUEUE_URL"
  exit 1
fi

# Extract queue name from URL
QUEUE_NAME=$(echo "$SQS_QUEUE_URL" | awk -F'/' '{print $NF}')
SNS_TOPIC_NAME="ses-events"
EVENT_DEST_NAME="to-sns"

# Derived ARNs
TOPIC_ARN="arn:aws:sns:${AWS_REGION}:${ACCOUNT_ID}:${SNS_TOPIC_NAME}"
QUEUE_ARN="arn:aws:sqs:${AWS_REGION}:${ACCOUNT_ID}:${QUEUE_NAME}"

echo "=========================================="
echo "AWS SES + SNS + SQS Infrastructure Setup"
echo "=========================================="
echo "Region: $AWS_REGION"
echo "Account ID: $ACCOUNT_ID"
echo "SES Configuration Set: $SES_CONFIGURATION_SET"
echo "SNS Topic: $SNS_TOPIC_NAME"
echo "SQS Queue: $QUEUE_NAME"
echo "From Email: $SES_FROM_EMAIL"
echo "=========================================="
echo ""

read -p "Proceed with infrastructure setup? (y/n): " confirm
case "$confirm" in
  [yY]|[yY][eE][sS]) ;;
  *) echo "Aborted."; exit 0 ;;
esac

echo ""
echo "Step 1: Creating SNS Topic for SES Events..."
echo "==========================================="

if aws sns describe-topics --region "$AWS_REGION" --output text | grep -q "$TOPIC_ARN"; then
  echo "✓ SNS topic $SNS_TOPIC_NAME already exists"
else
  aws sns create-topic --name "$SNS_TOPIC_NAME" --region "$AWS_REGION"
  echo "✓ Created SNS topic: $TOPIC_ARN"
fi

echo ""
echo "Step 2: Creating SQS Queue..."
echo "==========================================="

if aws sqs get-queue-url --queue-name "$QUEUE_NAME" --region "$AWS_REGION" 2>/dev/null; then
  echo "✓ SQS queue $QUEUE_NAME already exists"
else
  aws sqs create-queue \
    --queue-name "$QUEUE_NAME" \
    --attributes VisibilityTimeout=300,MessageRetentionPeriod=345600,ReceiveMessageWaitTimeSeconds=20 \
    --region "$AWS_REGION"
  echo "✓ Created SQS queue: $QUEUE_NAME"
fi

echo ""
echo "Step 3: Subscribing SQS to SNS..."
echo "==========================================="

SUBSCRIPTION_ARN=$(aws sns subscribe \
  --topic-arn "$TOPIC_ARN" \
  --protocol sqs \
  --notification-endpoint "$QUEUE_ARN" \
  --region "$AWS_REGION" \
  --output text \
  --query 'SubscriptionArn')

if [ "$SUBSCRIPTION_ARN" != "None" ] && [ -n "$SUBSCRIPTION_ARN" ]; then
  echo "✓ Subscribed SQS to SNS: $SUBSCRIPTION_ARN"
else
  echo "✓ Subscription may already exist or needs confirmation"
fi

echo ""
echo "Step 4: Updating SQS Access Policy..."
echo "==========================================="

POLICY=$(cat <<EOF
{
  "Version": "2012-10-17",
  "Statement": [
    {
      "Effect": "Allow",
      "Principal": {
        "Service": "sns.amazonaws.com"
      },
      "Action": "sqs:SendMessage",
      "Resource": "$QUEUE_ARN",
      "Condition": {
        "ArnEquals": {
          "aws:SourceArn": "$TOPIC_ARN"
        }
      }
    }
  ]
}
EOF
)

aws sqs set-queue-attributes \
  --queue-url "$SQS_QUEUE_URL" \
  --attributes Policy="$(echo "$POLICY" | jq -c .)" \
  --region "$AWS_REGION"

echo "✓ Updated SQS access policy"

echo ""
echo "Step 5: Creating SES Configuration Set..."
echo "==========================================="

if aws sesv2 get-configuration-set --configuration-set-name "$SES_CONFIGURATION_SET" --region "$AWS_REGION" 2>/dev/null; then
  echo "✓ SES configuration set $SES_CONFIGURATION_SET already exists"
else
  aws sesv2 create-configuration-set \
    --configuration-set-name "$SES_CONFIGURATION_SET" \
    --region "$AWS_REGION"
  echo "✓ Created SES configuration set: $SES_CONFIGURATION_SET"
fi

echo ""
echo "Step 6: Creating SES Event Destination..."
echo "==========================================="
echo ""
echo "⚠️  IMPORTANT: Ghost Click Tracking Configuration"
echo "----------------------------------------------"
echo "This script will configure SES event tracking with:"
echo "  ✓ OPEN tracking: ENABLED"
echo "  ✗ CLICK tracking: DISABLED"
echo ""
echo "Why disable CLICK tracking?"
echo "  - Ghost wraps links with /r/ redirects for tracking BEFORE sending"
echo "  - SES click tracking would double-wrap these, breaking redirects"
echo "  - Result: 404 errors and no click analytics"
echo ""
echo "Event types to be tracked:"
echo "  SEND, BOUNCE, COMPLAINT, DELIVERY, OPEN, REJECT, RENDERING_FAILURE"
echo ""

# Check if event destination already exists
if aws sesv2 get-configuration-set-event-destinations \
  --configuration-set-name "$SES_CONFIGURATION_SET" \
  --region "$AWS_REGION" 2>/dev/null | grep -q "$EVENT_DEST_NAME"; then
  echo "⚠️  Event destination '$EVENT_DEST_NAME' already exists"
  read -p "Update existing event destination? (y/n): " update
  if [[ ! "$update" =~ ^[yY]$ ]]; then
    echo "Skipping event destination update"
  else
    # Update existing destination
    aws sesv2 put-configuration-set-event-destination \
      --configuration-set-name "$SES_CONFIGURATION_SET" \
      --event-destination-name "$EVENT_DEST_NAME" \
      --event-destination '{
        "Enabled": true,
        "MatchingEventTypes": ["SEND","BOUNCE","COMPLAINT","DELIVERY","OPEN","REJECT","RENDERING_FAILURE"],
        "SnsDestination": {
          "TopicArn": "'"$TOPIC_ARN"'"
        }
      }' \
      --region "$AWS_REGION"
    echo "✓ Updated SES event destination"
  fi
else
  # Create new destination
  aws sesv2 put-configuration-set-event-destination \
    --configuration-set-name "$SES_CONFIGURATION_SET" \
    --event-destination-name "$EVENT_DEST_NAME" \
    --event-destination '{
      "Enabled": true,
      "MatchingEventTypes": ["SEND","BOUNCE","COMPLAINT","DELIVERY","OPEN","REJECT","RENDERING_FAILURE"],
      "SnsDestination": {
        "TopicArn": "'"$TOPIC_ARN"'"
      }
    }' \
    --region "$AWS_REGION"
  echo "✓ Created SES event destination"
fi

echo ""
echo "Step 7: Verifying Configuration..."
echo "==========================================="

echo ""
echo "→ Checking tracked event types..."
TRACKED_EVENTS=$(aws sesv2 get-configuration-set-event-destinations \
  --configuration-set-name "$SES_CONFIGURATION_SET" \
  --region "$AWS_REGION" \
  --query "EventDestinations[?EventDestinationName=='$EVENT_DEST_NAME'].MatchingEventTypes" \
  --output json | jq -r '.[][]' | sort | tr '\n' ' ')

echo "  Tracked events: $TRACKED_EVENTS"

if echo "$TRACKED_EVENTS" | grep -q "CLICK"; then
  echo ""
  echo "❌ ERROR: CLICK tracking is enabled!"
  echo ""
  echo "This will break Ghost's native click tracking."
  echo "To fix, run:"
  echo ""
  echo "  aws sesv2 put-configuration-set-event-destination \\"
  echo "    --configuration-set-name $SES_CONFIGURATION_SET \\"
  echo "    --event-destination-name $EVENT_DEST_NAME \\"
  echo "    --event-destination '{"
  echo "      \"Enabled\": true,"
  echo "      \"MatchingEventTypes\": [\"SEND\",\"BOUNCE\",\"COMPLAINT\",\"DELIVERY\",\"OPEN\",\"REJECT\",\"RENDERING_FAILURE\"],"
  echo "      \"SnsDestination\": {"
  echo "        \"TopicArn\": \"$TOPIC_ARN\""
  echo "      }"
  echo "    }' \\"
  echo "    --region $AWS_REGION"
  echo ""
  exit 1
elif echo "$TRACKED_EVENTS" | grep -q "OPEN"; then
  echo "  ✓ OPEN tracking: ENABLED"
  echo "  ✓ CLICK tracking: DISABLED"
  echo "  ✓ Configuration is correct for Ghost"
else
  echo "  ⚠️  OPEN tracking not found (analytics may not work)"
fi

echo ""
echo "=========================================="
echo "✅ AWS Infrastructure Setup Complete!"
echo "=========================================="
echo ""
echo "Resources Created:"
echo "  - SNS Topic: $TOPIC_ARN"
echo "  - SQS Queue: $SQS_QUEUE_URL"
echo "  - SES Config Set: $SES_CONFIGURATION_SET"
echo "  - Event Destination: $EVENT_DEST_NAME"
echo ""
echo "Next Steps:"
echo "  1. Verify email/domain in SES Console"
echo "  2. Request production access (if in sandbox)"
echo "  3. Test sending email via Ghost"
echo "  4. Check SQS queue for events"
echo ""
echo "Configuration for Ghost:"
echo "  adapters:"
echo "    email:"
echo "      active: ses"
echo "      ses:"
echo "        region: $AWS_REGION"
echo "        accessKeyId: $AWS_ACCESS_KEY_ID"
echo "        secretAccessKey: ****"
echo "        fromEmail: $SES_FROM_EMAIL"
echo "        configurationSet: $SES_CONFIGURATION_SET"
echo ""
echo "  emailAnalytics:"
echo "    ses:"
echo "      queueUrl: $SQS_QUEUE_URL"
echo "      region: $AWS_REGION"
echo ""

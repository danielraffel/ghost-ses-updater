#!/bin/bash

set -e

# Prevent accidental double-runs
LOCK_DIR="/tmp/gcloud-ghost-updater.lock"
if ! mkdir "$LOCK_DIR" 2>/dev/null; then
  echo "Another updater instance appears to be running. Exiting."
  exit 1
fi
trap 'rm -rf "$LOCK_DIR"' EXIT

# Load environment overrides if present (can be disabled with IGNORE_DOTENV=true)
if [ -f ".env" ] && [ "${IGNORE_DOTENV}" != "true" ]; then
  set -a
  # shellcheck disable=SC1091
  source ".env"
  set +a
fi

# SSH configuration (overridable via .env)
SSH_USER="${SSH_USER:-service_account}"
SSH_KEY_PATH="${SSH_KEY_PATH:-$HOME/.ssh/gcp}"

# Build SSH identity options: if key file exists, force its use; otherwise, fall back to agent/default identities
SSH_ARGS=()
if [ -n "$SSH_KEY_PATH" ] && [ -f "$SSH_KEY_PATH" ]; then
  SSH_ARGS=(-o IdentitiesOnly=yes -i "$SSH_KEY_PATH")
fi

# Script directory and overridable paths/configs
SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
RESOURCE_POLICY_NAME="${RESOURCE_POLICY_NAME:-daily-backup-schedule}"
SPEEDY_MACHINE_TYPE="${SPEEDY_MACHINE_TYPE:-e2-medium}"
NORMAL_MACHINE_TYPE="${NORMAL_MACHINE_TYPE:-e2-micro}"
SSH_CONNECT_TIMEOUT="${SSH_CONNECT_TIMEOUT:-10}"
SSH_MAX_ATTEMPTS="${SSH_MAX_ATTEMPTS:-36}"
SSH_RETRY_SLEEP="${SSH_RETRY_SLEEP:-5}"
AUTO_PRECHECK="${AUTO_PRECHECK:-true}"
DEBUG="${DEBUG:-false}"
APPLY_SES_PATCHES="${APPLY_SES_PATCHES:-false}"
SES_PATCHER_PATH="${SES_PATCHER_PATH:-$SCRIPT_DIR}"
DEPLOY_ADMIN_UI="${DEPLOY_ADMIN_UI:-false}"
SES_PATCH_GHOST_VERSION="${SES_PATCH_GHOST_VERSION:-6.83.0}"
GHOST_REPO_PATH="${GHOST_REPO_PATH:-$HOME/Code/Ghost-ses-v${SES_PATCH_GHOST_VERSION}}"
TRANSFER_MAX_ATTEMPTS="${TRANSFER_MAX_ATTEMPTS:-4}"

# Retry only transport-safe operations. State-changing update, patch, resize,
# and cutover steps remain single-attempt gates.
retry_transport() {
  local label="$1"
  shift
  local attempt=1 delay

  case "$TRANSFER_MAX_ATTEMPTS" in
    ''|*[!0-9]*|0)
      echo "ERROR: TRANSFER_MAX_ATTEMPTS must be a positive integer"
      return 1
      ;;
  esac

  while [ "$attempt" -le "$TRANSFER_MAX_ATTEMPTS" ]; do
    echo "$label: attempt $attempt/$TRANSFER_MAX_ATTEMPTS"
    if "$@"; then
      return 0
    fi
    if [ "$attempt" -eq "$TRANSFER_MAX_ATTEMPTS" ]; then
      echo "ERROR: $label failed after $TRANSFER_MAX_ATTEMPTS attempts"
      return 1
    fi
    case "$attempt" in
      1) delay=2 ;;
      2) delay=5 ;;
      *) delay=10 ;;
    esac
    echo "$label: transient failure; retrying in ${delay}s"
    sleep "$delay"
    attempt=$((attempt + 1))
  done
}

upload_file_over_ssh() {
  local local_path="$1" target_ip="$2" remote_path="$3"
  ssh -o StrictHostKeyChecking=no "${SSH_ARGS[@]}" "$SSH_USER@$target_ip" \
    "umask 077; cat > '$remote_path'" < "$local_path"
}

upload_ses_credentials() {
  local target_ip="$1" remote_dir="$2"
  (
    set -o pipefail
    {
      printf 'AWS_REGION=%q\n' "$AWS_REGION"
      printf 'AWS_ACCESS_KEY_ID=%q\n' "$AWS_ACCESS_KEY_ID"
      printf 'AWS_SECRET_ACCESS_KEY=%q\n' "$AWS_SECRET_ACCESS_KEY"
      printf 'SES_CONFIGURATION_SET=%q\n' "$SES_CONFIGURATION_SET"
      printf 'SES_FROM_EMAIL=%q\n' "$SES_FROM_EMAIL"
      printf 'SQS_QUEUE_URL=%q\n' "$SQS_QUEUE_URL"
    } | ssh -o StrictHostKeyChecking=no "${SSH_ARGS[@]}" "$SSH_USER@$target_ip" \
      "umask 077; cat > '$remote_dir/.env'; chmod 600 '$remote_dir/.env'"
  )
}

# Upload only the files required by the remote patch operation. Credentials are
# streamed separately into a mode-0600 file inside a mode-0700 directory so the
# local patcher repository and its broader .env are never copied wholesale.
upload_ses_patcher() {
  local target_ip="$1"
  local remote_dir="/tmp/ghost-ses-patcher"
  local required_vars=(AWS_REGION AWS_ACCESS_KEY_ID AWS_SECRET_ACCESS_KEY SES_CONFIGURATION_SET SES_FROM_EMAIL SQS_QUEUE_URL)
  local bundle_dir archive_path bundle_sha source_commit

  for var in "${required_vars[@]}"; do
    if [ -z "${!var}" ]; then
      echo "ERROR: Missing required SES variable: $var"
      return 1
    fi
  done

  bundle_dir=$(mktemp -d /tmp/ghost-ses-bundle.XXXXXX) || return 1
  archive_path=$(mktemp /tmp/ghost-ses-bundle.XXXXXX) || {
    rm -rf "$bundle_dir"
    return 1
  }
  source_commit=$(git -C "$SES_PATCHER_PATH" rev-parse HEAD 2>/dev/null || printf 'unknown')

  if [ "$source_commit" != "unknown" ] && [ -n "$(git -C "$SES_PATCHER_PATH" status --porcelain -- \
    apply-ses-patch.sh patch-ses-only.sh verify-ses-installation.sh patches files)" ]; then
    echo "ERROR: Refusing to bundle uncommitted SES payload files. Commit and review them first."
    return 1
  fi

  # Build an allowlisted, versioned bundle. SHA256SUMS proves every extracted
  # file and the outer digest proves the upload arrived byte-for-byte intact.
  cp "$SES_PATCHER_PATH/apply-ses-patch.sh" \
    "$SES_PATCHER_PATH/patch-ses-only.sh" \
    "$SES_PATCHER_PATH/verify-ses-installation.sh" "$bundle_dir/" || return 1
  cp -R "$SES_PATCHER_PATH/patches" "$SES_PATCHER_PATH/files" "$bundle_dir/" || return 1
  {
    printf 'bundle_format=1\n'
    printf 'ghost_version=%s\n' "$SES_PATCH_GHOST_VERSION"
    printf 'source_commit=%s\n' "$source_commit"
    printf 'created_utc=%s\n' "$(date -u +%Y-%m-%dT%H:%M:%SZ)"
  } > "$bundle_dir/MANIFEST.txt"
  (
    cd "$bundle_dir"
    # SHA256SUMS is excluded from find; ShellCheck cannot infer that the output
    # file is not also an input to the pipeline.
    # shellcheck disable=SC2094
    find . -type f ! -name SHA256SUMS -print | LC_ALL=C sort | xargs shasum -a 256 > SHA256SUMS
    COPYFILE_DISABLE=1 tar --no-xattrs -czf "$archive_path" .
  ) || return 1
  bundle_sha=$(shasum -a 256 "$archive_path" | awk '{print $1}')

  echo "SES bundle: Ghost $SES_PATCH_GHOST_VERSION, source $source_commit, SHA-256 $bundle_sha"
  retry_transport "SES bundle upload" upload_file_over_ssh \
    "$archive_path" "$target_ip" "${remote_dir}.tar.gz" || return 1
  retry_transport "SES bundle verification" ssh -o StrictHostKeyChecking=no \
    "${SSH_ARGS[@]}" "$SSH_USER@$target_ip" \
    "set -e
     if [ -f '$remote_dir/.bundle-sha256' ] && grep -qx '$bundle_sha' '$remote_dir/.bundle-sha256'; then
       rm -f '${remote_dir}.tar.gz'
       echo '✓ SES bundle already staged: $bundle_sha'
       exit 0
     fi
     echo '$bundle_sha  ${remote_dir}.tar.gz' | sha256sum -c -
     stage='${remote_dir}.new'
     rm -rf \"\$stage\"
     install -d -m 700 \"\$stage\"
     tar -xzf '${remote_dir}.tar.gz' -C \"\$stage\"
     cd \"\$stage\"
     sha256sum -c SHA256SUMS
     test \"\$(sed -n 's/^ghost_version=//p' MANIFEST.txt)\" = '$SES_PATCH_GHOST_VERSION'
     printf '%s\n' '$bundle_sha' > .bundle-sha256
     chmod 700 ./*.sh
     rm -rf '${remote_dir}.previous'
     if [ -e '$remote_dir' ]; then mv '$remote_dir' '${remote_dir}.previous'; fi
     mv \"\$stage\" '$remote_dir'
     rm -f '${remote_dir}.tar.gz'
     echo '✓ SES bundle verified and staged: $bundle_sha'" || return 1

  rm -rf "$bundle_dir"
  rm -f "$archive_path"

  retry_transport "SES credential upload" upload_ses_credentials "$target_ip" "$remote_dir"
}

# If someone set LOCAL_NODE_VERSION_SCRIPT to a bare number (e.g., "22"),
# treat it as a misconfiguration and fall back to the bundled script path.
if [[ "$LOCAL_NODE_VERSION_SCRIPT" =~ ^[0-9]+$ ]]; then
  if [ "$DEBUG" = "true" ]; then
    echo "Using default Node version helper (LOCAL_NODE_VERSION_SCRIPT='${LOCAL_NODE_VERSION_SCRIPT}')."
  fi
  LOCAL_NODE_VERSION_SCRIPT="$DEFAULT_NODE_VERSION_SCRIPT"
fi

# If the specified path does not exist, but the bundled script does, use it.
if [ ! -f "$LOCAL_NODE_VERSION_SCRIPT" ] && [ -f "$DEFAULT_NODE_VERSION_SCRIPT" ]; then
  if [ "$DEBUG" = "true" ]; then
    echo "Using default Node version helper (missing: '$LOCAL_NODE_VERSION_SCRIPT')."
  fi
  LOCAL_NODE_VERSION_SCRIPT="$DEFAULT_NODE_VERSION_SCRIPT"
fi

# This script automates the process of updating a Google Cloud VM running Ghost Blog
# It creates a new VM with the latest Ghost version, ensures Ghost is updated and running
# Offers to transfer the IP address from the OLD VM to the NEW VM if desired by the user

# Standard update
# ./update.sh

# Fast update with temporary VM upgrade (suggest using this for updates)
# ./update.sh speedy

# Fast update with SES patches applied
# ./update.sh ses speedy

# Fast update with SES patches and admin UI
# ./update.sh ses speedy adminui

# Re-apply SES patches only (no Ghost update)
# ./update.sh ses-only

# Test notifications
# ./update.sh test-notification

# Debug mode
# ./update.sh debug

# Backup only
# ./update.sh backup

# Precheck only (useful for only checking if an update is needed)
# ./update.sh precheck

# Force update (bypass precheck) really only useful if you know you need to update
# ./update.sh force

# Fast smoke test to validate the SSH parsing of Ghost version without running the full flow: runs the same ghost version && ghost status via the SSH arg handling
# ./update.sh quick-test
# # or
# ./update.sh smoke

# Function to check if all required commands and utilities are installed on the system before running script
check_prerequisites() {
  # Check if the 'mode' variable is already set to "speedy"
  if [ "$mode" != "speedy" ]; then
    # If not, set it to "normal"
    mode="normal"
  fi

  # Declare required commands and URLs
  commands=("gcloud" "jq" "curl" "expect" "ssh-keygen" "ssh-keyscan")
  urls=("https://cloud.google.com/sdk/docs/install" "https://jqlang.github.io/jq/" "https://curl.se/" "https://www.digitalocean.com/community/tutorials/expect-script-ssh-example-tutorial" "https://docs.github.com/en/authentication/connecting-to-github-with-ssh/generating-a-new-ssh-key-and-adding-it-to-the-ssh-agent" "https://man.openbsd.org/ssh-keyscan.1")

  # Check if all the commands are installed
  missing_flag=0
  for i in ${!commands[@]}; do
    cmd=${commands[$i]}
    url=${urls[$i]}
    if ! command -v $cmd > /dev/null 2>&1; then
      echo "$cmd is not installed. Learn more: $url"
      missing_flag=1
    fi
  done

  # Exit if any command is missing
  if [ $missing_flag -eq 1 ]; then
    echo "Exiting updater."
    exit 1
  fi
}

# Quick connectivity and parsing test (no VM creation)
quick_test() {
  check_prerequisites || exit 2
  fetch_vm_info || exit 2
  fetch_latest_ghost_version || exit 2
  IP_ADDRESS_NEW_VM="$OLD_IP_ADDRESS"
  echo "Running quick test on ${VM_NAME} (${IP_ADDRESS_NEW_VM})..."
  local result
  result=$(check_vm_ghost_version) || exit 2
  IFS=',' read -ra info <<< "$result"
  local found_version found_status latest_clean
  found_version=$(echo "${info[0]}" | sed 's/\x1b\[[0-9;]*m//g' | awk -F'[[:space:]]+' '{print $NF}' | sed 's/^v//')
  found_status=$(echo "${info[1]}" | xargs)
  latest_clean=$(echo "$LATEST_VERSION" | sed 's/^v//')
  echo "Expected Ghost Version: '${latest_clean}', Found Version: '${found_version}'"
  echo "Expected Ghost Status: 'running', Found Status: '${found_status}'"
}

# Function to check if user wants to update Ghost using this installer
prompt_to_update() {
  cat << "EOF"
 ██████  ██   ██  ██████  ███████ ████████ ██    ██ ██████  ██████   █████  ████████ ███████ ██████  
██       ██   ██ ██    ██ ██         ██    ██    ██ ██   ██ ██   ██ ██   ██    ██    ██      ██   ██ 
██   ███ ███████ ██    ██ ███████    ██    ██    ██ ██████  ██   ██ ███████    ██    █████   ██████  
██    ██ ██   ██ ██    ██      ██    ██    ██    ██ ██      ██   ██ ██   ██    ██    ██      ██   ██ 
 ██████  ██   ██  ██████  ███████    ██     ██████  ██      ██████  ██   ██    ██    ███████ ██   ██
EOF
  read -p "Update Ghost on GCloud? Creates a backup, starts a new VM, updates Ghost, re-assigns old IP if successful. (y/n): " answer

  case "$answer" in
    [yY]|[yY][eE][sS])
      echo "Proceeding with update."
      ;;
    [nN]|[nN][oO])
      echo "Skipping updating Ghost on Google Cloud. Exiting."
      exit 1
      ;;
    *)
      echo "Invalid input. Exiting."
      exit 1
      ;;
  esac
}

# Function to fetch information about VM from Google Cloud Platform
fetch_vm_info() {
  # Fetch the project ID using gcloud command
  PROJECT_ID=$(gcloud config list --format 'value(core.project)')

  # Fetch information about VM instances matching certain filters and format the output
  VM_INFO=$(gcloud compute instances list --filter="name ~ '^ghost|-ghost' AND status=RUNNING" --format='csv[no-heading](name,zone,networkInterfaces[0].accessConfigs[0].natIP)')

  # Count the number of lines in the VM information output to determine the number of VM instances
  VM_LINES=$(echo "$VM_INFO" | wc -l)

  # If there is more than one VM, prompt the user to choose one
  if [ "$VM_LINES" -gt 1 ]; then
    echo "Multiple VMs detected. Select one:"
    select OPTION in $VM_INFO; do
      IFS=',' read -ra ADDR <<< "$OPTION"
      VM_NAME=${ADDR[0]}
      ZONE=${ADDR[1]}
      OLD_IP_ADDRESS=${ADDR[2]}
      break
    done
  else
    # If only one VM instance is found, use that one
    IFS=',' read -ra ADDR <<< "$VM_INFO"
    VM_NAME=${ADDR[0]}
    ZONE=${ADDR[1]}
    OLD_IP_ADDRESS=${ADDR[2]}

    # Display found VM details
    echo "Found 1 VM:"
    printf "Name\tZone\tIP Address\n"
    printf "%s\t%s\t%s\n" "$VM_NAME" "$ZONE" "$OLD_IP_ADDRESS"
  fi

  # Extract the numeric suffix from the VM name for further processing
  NUMERIC_SUFFIX=$(echo "$VM_NAME" | awk -F'-' '{print $(NF-2)"-"$(NF-1)"-"$NF}')

  # Indicate the VM that was found
  echo "Found VM: $VM_NAME"

  # Initialize a counter for the image naming
  COUNTER=0
  IMAGE_NAME="backup-${VM_NAME}"

  # Loop to check for existing backup images and increment the counter to avoid naming conflicts
  while true; do
    if gcloud compute machine-images describe $IMAGE_NAME --project=$PROJECT_ID &>/dev/null; then
      let COUNTER=COUNTER+1
      IMAGE_NAME="backup-${VM_NAME}-v${COUNTER}"
    else
      break
    fi
  done
}

# Fetch latest version of Ghost
fetch_latest_ghost_version() {
  # Fetch the latest version of Ghost Blog from GitHub releases
  echo "Fetching latest Ghost Blog version..."

  # Get all releases and find the latest stable version (not prerelease)
  LATEST_VERSION=$(curl --silent "https://api.github.com/repos/TryGhost/Ghost/releases" | \
    jq -r '.[] | select(.prerelease == false) | .tag_name' | \
    sort -V | tail -n1)

  # Fallback to /releases/latest if the above fails
  if [ -z "$LATEST_VERSION" ] || [ "$LATEST_VERSION" = "null" ]; then
    LATEST_VERSION=$(curl --silent "https://api.github.com/repos/TryGhost/Ghost/releases/latest" | jq -r .tag_name)
  fi

  # Format the version string for usage in the new VM name
  LATEST_VERSION_FORMATTED="${LATEST_VERSION//./-}"
}

# A release-specific SES overlay must never be applied to a different Ghost
# release. Validate this before creating a candidate VM so a bad bundle cannot
# partially modify a disposable copy of production.
validate_ses_release_alignment() {
  [ "$APPLY_SES_PATCHES" = "true" ] || return 0

  local latest_stripped patch_stripped
  latest_stripped=$(echo "$LATEST_VERSION" | sed 's/^v//' | tr -d '\r' | xargs)
  patch_stripped=$(echo "$SES_PATCH_GHOST_VERSION" | sed 's/^v//' | tr -d '\r' | xargs)

  if [ -z "$latest_stripped" ] || [ -z "$patch_stripped" ]; then
    echo "ERROR: Could not determine Ghost release or SES patch version." >&2
    return 1
  fi

  if [ "$latest_stripped" != "$patch_stripped" ]; then
    echo "ERROR: SES patch release mismatch; refusing to create a candidate." >&2
    echo "       Latest Ghost release: $latest_stripped" >&2
    echo "       SES bundle release:   $patch_stripped" >&2
    echo "       Port the SES bundle first, then set SES_PATCH_GHOST_VERSION." >&2
    return 1
  fi

  if [ ! -f "$SES_PATCHER_PATH/apply-ses-patch.sh" ] || [ ! -d "$SES_PATCHER_PATH/patches" ]; then
    echo "ERROR: SES patch payload is missing from $SES_PATCHER_PATH." >&2
    return 1
  fi

  echo "SES release alignment passed: Ghost $latest_stripped / bundle $patch_stripped"
}

# Fast preflight: check current VM's Ghost version vs latest release
precheck_versions() {
  # Requires: fetch_vm_info (to set OLD_IP_ADDRESS/VM_NAME/ZONE) and fetch_latest_ghost_version (to set LATEST_VERSION)
  echo "Running precheck on current VM ($VM_NAME @ $OLD_IP_ADDRESS)..."
  local output
  # Do NOT allocate a TTY here to avoid colored output; keep it clean for parsing
  if ! output=$(ssh -q -o BatchMode=yes -o StrictHostKeyChecking=no "${SSH_ARGS[@]}" ${SSH_USER}@$OLD_IP_ADDRESS "cd /var/www/ghost && ghost version" 2>/dev/null); then
    echo "Precheck SSH failed; skipping precheck."
    return 2
  fi

  local current
  current=$(echo "$output" | grep 'Ghost version:' | awk '{print $3}')
  if [ -z "$current" ]; then
    echo "Precheck could not parse Ghost version; skipping precheck."
    return 2
  fi
  local latest_stripped current_stripped
  latest_stripped=$(echo "$LATEST_VERSION" | sed 's/^v//')
  # Trim whitespace/CR and any stray color codes just in case
  current_stripped=$(echo "$current" |
    sed 's/^v//' |
    tr -d '\r' |
    xargs)

  echo "Current: $current_stripped, Latest: $latest_stripped"

  if [ "$current_stripped" = "$latest_stripped" ]; then
    echo "Already up-to-date."
    send_notification "Ghost Updater" "Current: ${current_stripped}, Latest: ${latest_stripped}\nAlready up-to-date. Nothing to update." "ok"
    return 0
  else
    echo "Update available."
    return 1
  fi
}

# Function to create an image from the existing VM and start a new Virtual Machine (VM) from that image with a snapshot schedule
create_new_vm() {
  # Create a machine image from the source VM instance
  echo "Creating machine image..."
  gcloud compute machine-images create $IMAGE_NAME \
    --project=$PROJECT_ID \
    --source-instance=$VM_NAME \
    --source-instance-zone=$ZONE

  # calls function to fetch latest version of Ghost
  fetch_latest_ghost_version

  # Create a new VM name using the base of the old name and appending the latest version
  NEW_VM_NAME="${VM_NAME%-${NUMERIC_SUFFIX}}-${LATEST_VERSION_FORMATTED}"

  # Create a new VM instance using the machine image
  echo "Creating new VM instance..."
  gcloud compute instances create $NEW_VM_NAME \
    --project=$PROJECT_ID \
    --zone=$ZONE \
    --source-machine-image=$IMAGE_NAME

  # Optional: speed through updates using a beefier E2-medium VM (and changing back to an E2-Micro after) requires using the command line argument "speedy" 
    if [ "$mode" == "speedy" ]; then
        upgrade_vm
    fi

  # Wait until the new VM instance reaches the "RUNNING" state
  echo "Waiting for VM to become RUNNING..."
  while true; do
    VM_STATUS=$(gcloud compute instances describe $NEW_VM_NAME \
      --project=$PROJECT_ID \
      --zone=$ZONE \
      --format='get(status)')
    if [ "$VM_STATUS" == "RUNNING" ]; then
      break
    fi
    sleep 5
  done

  # Fetch the IP address of the new VM instance
  IP_ADDRESS_NEW_VM=$(gcloud compute instances describe $NEW_VM_NAME \
    --project=$PROJECT_ID \
    --zone=$ZONE \
    --format='get(networkInterfaces[0].accessConfigs[0].natIP)')

  # Attach the existing daily snapshot schedule to the new VM instance
  gcloud compute disks add-resource-policies $NEW_VM_NAME \
  --zone=$ZONE \
  --resource-policies=${RESOURCE_POLICY_NAME}

  # Check if the VM is ready for SSH before proceeding
  check_vm_ready_for_ssh
}

# Function to check if the new VM instance is ready to accept SSH connections
check_vm_ready_for_ssh() {
  # Notify the user that SSH readiness is being checked
  echo "Checking SSH readiness every ${SSH_RETRY_SLEEP}s..."

  # Once again, remove any existing SSH keys associated with the new IP address to prevent conflicts
  ssh-keygen -R $IP_ADDRESS_NEW_VM 2>/dev/null

  # Maximum number of attempts to check for SSH readiness
  MAX_ATTEMPTS=${SSH_MAX_ATTEMPTS}
  # Initialize a counter to keep track of the number of attempts made
  COUNT=0

  # Loop to keep trying SSH connection until it's ready or the maximum attempts are reached
  while true; do
    ssh -q -o BatchMode=yes -o ConnectTimeout=${SSH_CONNECT_TIMEOUT} -o StrictHostKeyChecking=no "${SSH_ARGS[@]}" ${SSH_USER}@${IP_ADDRESS_NEW_VM} exit
    RESULT=$?
    # If SSH connection is successful, break the loop
    if [ $RESULT -eq 0 ]; then
      echo "SSH is ready."
      break
    fi
    # Increment the counter
    let COUNT=COUNT+1
    # If maximum attempts reached, exit the script
    if [ $COUNT -ge $MAX_ATTEMPTS ]; then
      echo "SSH not ready after $MAX_ATTEMPTS attempts. Exiting."
      exit 1
    fi

    # Notify the user about the retry
    echo "SSH not ready. Retrying ($COUNT/$MAX_ATTEMPTS)..."
    # Wait for 5 seconds before the next attempt

    sleep ${SSH_RETRY_SLEEP}
  done
}

# Function to SSH into the new VM and perform Ghost Blog software updates
ssh_update_Ghost() {
  # SSH into the VM to run pre-update commands like stopping Ghost, updating system packages and enable Snap package manager...
  echo "SSHing into the VM to stop Ghost, update system packages and enable Snap package manager..."
  ssh -t -o StrictHostKeyChecking=no "${SSH_ARGS[@]}" ${SSH_USER}@$IP_ADDRESS_NEW_VM << "ENDSSH1"
    cd /var/www/ghost
    ghost stop
    sudo dpkg --configure -a
    sudo snap enable snapd
    sudo apt-get update && sudo apt-get install -y jq
    sudo apt-get -y upgrade
    sudo apt-get clean && sudo apt-get autoclean && sudo apt-get autoremove
    nohup sudo reboot &
    exit
ENDSSH1

  # Call function to check if VM is ready for SSH post-reboot
  sleep 30
  check_vm_ready_for_ssh

  # SSH into the VM again to run post-update commands like updating npm and Ghost CLI
  # NOTE: If --ses flag is set, Ghost start happens AFTER SES patches are applied
  local start_ghost_cmd="ghost start"
  if [ "$APPLY_SES_PATCHES" = "true" ]; then
    echo "SES patches will be applied before starting Ghost..."
    start_ghost_cmd="echo 'Ghost will be started after SES patches'"
  fi

  echo "SSHing into the updated VM to update Node Package Manager (NPM), Ghost, and disable Snap service..."
  if ! ssh -t -o StrictHostKeyChecking=no "${SSH_ARGS[@]}" ${SSH_USER}@${IP_ADDRESS_NEW_VM} \
    "TARGET_GHOST_VERSION='${LATEST_VERSION#v}' START_GHOST_AFTER_UPDATE='$([ "$APPLY_SES_PATCHES" = "true" ] && echo false || echo true)' bash -s" << 'ENDSSH2'
    set -e
    cd /var/www/ghost

    # Fetch the Node.js major version supported by the exact Ghost release being installed.
    # Ghost currently publishes one supported major range (for example ^22.23.1).
    # Extract its leading major, not every semver component (which would mistake 23 for the major).
    LATEST_ENGINE_RANGE=$(npm view "ghost@${TARGET_GHOST_VERSION}" engines.node 2>/dev/null)
    LATEST_SUPPORTED_VERSION=$(echo "$LATEST_ENGINE_RANGE" | sed -nE 's/^[^0-9]*([0-9]+).*/\1/p')
    LATEST_SUPPORTED_VERSION=${LATEST_SUPPORTED_VERSION:-22}
    echo "Latest supported Node.js major by Ghost is: $LATEST_SUPPORTED_VERSION"

    # Discover Node engines requirement of the currently installed Ghost (from current/package.json)
    ENGINE_RANGE=""
    if command -v jq >/dev/null 2>&1 && [ -f current/package.json ]; then
      ENGINE_RANGE=$(jq -r '.engines.node // empty' current/package.json 2>/dev/null || true)
    fi
    if [ -z "$ENGINE_RANGE" ] && [ -f current/package.json ]; then
      ENGINE_RANGE=$(grep -E '"node"' current/package.json 2>/dev/null | head -n1 | sed -E 's/.*"node"\s*:\s*"([^"]+)".*/\1/' || true)
    fi
    # Parse engines range to find the allowed majors (e.g., ^18 || ^20 || ^22)
    ENGINE_MIN_MAJOR=""
    ENGINE_MAX_MAJOR=""
    if [ -n "$ENGINE_RANGE" ]; then
      ENGINE_MIN_MAJOR=$(echo "$ENGINE_RANGE" | grep -oE '[0-9]{1,2}' | sort -n | head -n1 || true)
      ENGINE_MAX_MAJOR=$(echo "$ENGINE_RANGE" | grep -oE '[0-9]{1,2}' | sort -n | tail -n1 || true)
    fi
    echo "Detected current Ghost engines.node: '${ENGINE_RANGE}' (min: '${ENGINE_MIN_MAJOR}', max: '${ENGINE_MAX_MAJOR}')"

    # Determine current installed Node major
    CURRENT_NODE_MAJOR=$(node -v 2>/dev/null | sed 's/^v//' | cut -d. -f1)
    echo "Current Node major detected: ${CURRENT_NODE_MAJOR}"

    # Choose a Node major to use next:
    # - Prefer not to downgrade if current satisfies engines range
    # - Otherwise, pick the highest allowed by engines but not higher than Ghost's latest supported major
    TARGET_NODE_MAJOR="$LATEST_SUPPORTED_VERSION"
    if [ -n "$ENGINE_MAX_MAJOR" ] && [ "$ENGINE_MAX_MAJOR" -gt 0 ] 2>/dev/null; then
      if [ "$ENGINE_MAX_MAJOR" -lt "$LATEST_SUPPORTED_VERSION" ] 2>/dev/null; then
        TARGET_NODE_MAJOR="$ENGINE_MAX_MAJOR"
      else
        TARGET_NODE_MAJOR="$LATEST_SUPPORTED_VERSION"
      fi
    fi
    TARGET_NODE_MAJOR=${TARGET_NODE_MAJOR:-22}
    echo "Candidate Node major target: ${TARGET_NODE_MAJOR} (Ghost latest-supported: ${LATEST_SUPPORTED_VERSION})"

    sudo npm install -g n
    sudo n "$TARGET_NODE_MAJOR"
    hash -r
    sudo npm install -g ghost-cli@latest
    
    sudo find ./ ! -path "./versions/*" -type f -exec chmod 664 {} \;
    sudo chown -R ghost:ghost ./content
    # Historical Admin uploads could leave root/ghost-owned files in old
    # releases, causing Ghost CLI's post-update cleanup to fail with EACCES.
    # Versions contain immutable app code only; normalize them to the installer.
    sudo chown -R "$(id -un):$(id -gn)" ./versions
    
    # Determine current Ghost major version and handle cross-major upgrade safely
    CURRENT_VERSION_RAW=$(ghost version 2>/dev/null | grep 'Ghost version:' | awk '{print $3}' || echo "")
    CURRENT_MAJOR=$(echo "$CURRENT_VERSION_RAW" | sed 's/^v//' | cut -d. -f1 || echo "")
    if [ -z "$CURRENT_MAJOR" ]; then
      # Fallback: try ghost ls if parsing fails
      CURRENT_MAJOR=$(ghost ls --json 2>/dev/null | jq -r '.[0].version' 2>/dev/null | cut -d. -f1 || echo "")
    fi
    echo "Detected current Ghost major version: ${CURRENT_MAJOR:-none (fresh install)}"
    
    TARGET_NODE_FOR_V6=${LATEST_SUPPORTED_VERSION:-22}
    if [ -n "$CURRENT_MAJOR" ] && [ "$CURRENT_MAJOR" -lt 6 ] 2>/dev/null; then
      echo "Upgrading to latest v5.x first..."
      ghost update v5
      echo "Switching Node to v${TARGET_NODE_FOR_V6} for Ghost v6..."
      sudo n ${TARGET_NODE_FOR_V6}
      sudo npm install -g ghost-cli@latest
    else
      # For Ghost v6+ respect engines range and avoid unnecessary downgrades
      if [ -n "$ENGINE_MIN_MAJOR" ] && [ -n "$ENGINE_MAX_MAJOR" ] && [ -n "$CURRENT_NODE_MAJOR" ]; then
        if [ "$CURRENT_NODE_MAJOR" -ge "$ENGINE_MIN_MAJOR" ] 2>/dev/null && [ "$CURRENT_NODE_MAJOR" -le "$ENGINE_MAX_MAJOR" ] 2>/dev/null; then
          # Already satisfies engines range; upgrade only if below target
          if [ "$CURRENT_NODE_MAJOR" -lt "$TARGET_NODE_MAJOR" ] 2>/dev/null; then
            echo "Upgrading Node from v${CURRENT_NODE_MAJOR} to v${TARGET_NODE_MAJOR} to match allowed/highest target..."
            sudo n ${TARGET_NODE_MAJOR}
          else
            echo "Current Node v${CURRENT_NODE_MAJOR} satisfies engines; not downgrading."
          fi
        else
          echo "Current Node v${CURRENT_NODE_MAJOR} is outside engines range [${ENGINE_MIN_MAJOR}-${ENGINE_MAX_MAJOR}]; switching to v${TARGET_NODE_MAJOR}..."
          sudo n ${TARGET_NODE_MAJOR}
        fi
      else
        # No reliable engines info; ensure at least Ghost's latest-supported major
        if [ -n "$CURRENT_NODE_MAJOR" ] && [ "$CURRENT_NODE_MAJOR" -lt "$LATEST_SUPPORTED_VERSION" ]; then
          echo "No engines info; upgrading Node from v${CURRENT_NODE_MAJOR} to v${LATEST_SUPPORTED_VERSION}..."
          sudo n ${LATEST_SUPPORTED_VERSION}
        else
          echo "No engines info; keeping current Node or already at/above latest supported."
        fi
      fi
      sudo npm install -g ghost-cli@latest
    fi

    ghost update "${TARGET_GHOST_VERSION}"
    INSTALLED_GHOST_VERSION=$(node -p "require('/var/www/ghost/current/package.json').version")
    if [ "$INSTALLED_GHOST_VERSION" != "$TARGET_GHOST_VERSION" ]; then
      echo "Ghost version gate failed: expected ${TARGET_GHOST_VERSION}, installed ${INSTALLED_GHOST_VERSION}" >&2
      exit 1
    fi
    echo "Ghost version gate passed: ${INSTALLED_GHOST_VERSION}"
    sudo snap disable snapd || true
    if [ "$START_GHOST_AFTER_UPDATE" = "true" ]; then
      ghost start
    else
      echo 'Ghost will be started after SES patches'
    fi
ENDSSH2
  then
    echo "Ghost update failed; refusing to apply SES patches or deploy Admin UI." >&2
    return 1
  fi

  # Apply SES patches if --ses flag was passed
  if [ "$APPLY_SES_PATCHES" = "true" ]; then
    apply_ses_patches || return 1
  fi

  # Deploy admin UI if --adminui flag was passed
  if [ "$DEPLOY_ADMIN_UI" = "true" ]; then
    deploy_admin_ui || return 1
  fi
}

# Function to apply SES patches to the updated Ghost installation
apply_ses_patches() {
  echo "==========================================="
  echo "Applying SES Email Provider Patches"
  echo "==========================================="

  # Validate SES patcher exists
  if [ ! -f "$SES_PATCHER_PATH/apply-ses-patch.sh" ]; then
    echo "ERROR: SES patcher not found at: $SES_PATCHER_PATH/apply-ses-patch.sh"
    echo "Set SES_PATCHER_PATH in .env or ensure ghost-ses-patcher is at default location"
    send_notification "Ghost Updater Error" "SES patcher not found" "info"
    exit 1
  fi

  # Upload the allowlisted SES patch bundle to the VM.
  echo "Uploading SES patcher to VM..."
  upload_ses_patcher "$IP_ADDRESS_NEW_VM" || return 1

  # Apply patches via SSH
  echo "Applying SES patches on VM..."
  if ssh -t -o StrictHostKeyChecking=no "${SSH_ARGS[@]}" ${SSH_USER}@${IP_ADDRESS_NEW_VM} << 'ENDSSH_SES'
    set -e
    cd /tmp/ghost-ses-patcher

    # Run apply-ses-patch.sh with --update-config
    if ./apply-ses-patch.sh --update-config /var/www/ghost; then
      echo "✓ SES patches applied successfully"

      # Start Ghost with SES enabled
      cd /var/www/ghost
      ghost start

      # Verify Ghost actually SERVES — systemd "running" is NOT enough, a boot
      # crash-loop still reports running. Poll the local port for a real HTTP
      # response so a broken SES boot is caught here (not by the uptime watchdog,
      # which would just hard-reset the VM into a reboot loop).
      booted=false
      for i in $(seq 1 18); do
        code=$(curl -s -o /dev/null -w '%{http_code}' --max-time 8 http://localhost:2368/ 2>/dev/null)
        case "$code" in 200|301|302) booted=true; break;; esac
        sleep 5
      done
      if [ "$booted" = true ]; then
        echo "✓ Ghost is serving after SES patches (HTTP $code)"
      else
        echo "✗ Ghost not serving after SES patches (boot crash?) — run: cd /var/www/ghost && ghost log"
        exit 1
      fi
    else
      echo "✗ SES patch application failed"
      echo "Rolling back: Starting Ghost without SES patches"
      cd /var/www/ghost
      ghost start
      exit 1
    fi
ENDSSH_SES
  then
    echo "✅ SES patches applied and Ghost started successfully"
    send_notification "Ghost Updater" "SES patches applied successfully" "info"
  else
    echo "❌ SES patch application failed; refusing Admin deployment and IP reassignment"
    send_notification "Ghost Updater Error" "SES patches failed; deployment stopped before cutover" "info"
    return 1
  fi
}

# Function to deploy built admin UI from local Ghost repository
deploy_admin_ui() {
  echo "==========================================="
  echo "Deploying Admin UI from Local Build"
  echo "==========================================="

  # Validate local admin build exists
  local admin_build_path="$GHOST_REPO_PATH/ghost/core/built/admin"
  if [ ! -d "$admin_build_path" ]; then
    echo "ERROR: Admin UI build not found at: $admin_build_path"
    echo "Run 'yarn build' in your Ghost repository first"
    send_notification "Ghost Updater Error" "Admin UI build not found" "info"
    exit 1
  fi

  echo "Found admin UI build at: $admin_build_path"

  # Determine target IP: use parameter if provided, otherwise use IP_ADDRESS_NEW_VM (for full updates)
  local target_ip="${1:-$IP_ADDRESS_NEW_VM}"
  if [ -z "$target_ip" ]; then
    echo "ERROR: No target IP address specified"
    exit 1
  fi

  local admin_file_count admin_archive_path admin_sha
  admin_file_count=$(find "$admin_build_path" -type f | wc -l | tr -d ' ')
  admin_archive_path=$(mktemp /tmp/ghost-admin-bundle.XXXXXX) || return 1
  (
    cd "$admin_build_path"
    COPYFILE_DISABLE=1 tar --no-xattrs -cf "$admin_archive_path" .
  ) || {
    rm -f "$admin_archive_path"
    return 1
  }
  admin_sha=$(shasum -a 256 "$admin_archive_path" | awk '{print $1}')

  # Retry only the immutable archive transfer. Extraction and the atomic swap
  # remain a single state-changing gate.
  echo "Admin bundle: $admin_file_count files, SHA-256 $admin_sha"
  if retry_transport "Admin UI bundle upload" upload_file_over_ssh \
    "$admin_archive_path" "$target_ip" /tmp/ghost-admin.tar && \
    ssh -o StrictHostKeyChecking=no "${SSH_ARGS[@]}" "${SSH_USER}@${target_ip}" \
    "set -e
     echo '$admin_sha  /tmp/ghost-admin.tar' | sha256sum -c -
     stage=/tmp/ghost-admin-new
     trap 'rm -rf \"\$stage\"; rm -f /tmp/ghost-admin.tar' EXIT
     rm -rf \"\$stage\"
     install -d -m 755 \"\$stage\"
     tar -xf /tmp/ghost-admin.tar -C \"\$stage\"
     test -s \"\$stage/index.html\"
     remote_count=\$(find \"\$stage\" -type f | wc -l | tr -d ' ')
     test \"\$remote_count\" -eq '$admin_file_count'
     cd /var/www/ghost/current/core/built
     backup=admin.backup-\$(date +%Y%m%d-%H%M%S)
     if [ -d admin ]; then mv admin \"\$backup\"; fi
     mv \"\$stage\" admin
     rm -f /tmp/ghost-admin.tar
     trap - EXIT
     echo \"✓ Admin UI verified and deployed atomically (\$remote_count files; backup: \$backup)\""
  then
    rm -f "$admin_archive_path"
    echo "✅ Admin UI deployed successfully"
    send_notification "Ghost Updater" "Admin UI deployed successfully" "info"
  else
    rm -f "$admin_archive_path"
    echo "❌ Admin UI deployment failed; refusing IP reassignment"
    send_notification "Ghost Updater Error" "Admin UI deployment failed; deployment stopped before cutover" "info"
    return 1
  fi
}

# Function to check the Ghost Blog software version and its running status on the VM
check_vm_ghost_version() {
  # SSH into the VM and fetch both Ghost version and status in a single SSH session
  local output
  output=$(ssh -q -o BatchMode=yes -o StrictHostKeyChecking=no "${SSH_ARGS[@]}" ${SSH_USER}@$IP_ADDRESS_NEW_VM "cd /var/www/ghost && ghost version && ghost status" 2>/dev/null) || {
    echo "SSH command failed. Exiting."
    exit 1
  }

  # Extract the Ghost version from the 'output' variable
  local version
  version=$(echo "$output" | grep 'Ghost version:' | awk '{print $3}')
  if [ -z "$version" ]; then
    echo "Unable to fetch Ghost version. Exiting."
    exit 1
  fi

  # Extract the Ghost running status from the 'output' variable
  local status
  status=$(echo "$output" | grep -o 'running')
  if [ -z "$status" ]; then
    echo "Unable to fetch Ghost status. Exiting."
    exit 1
  fi

  # Output the fetched Ghost version and status as a comma-separated string
  echo "$version,$status"
}

# Function to display the Ghost Blog software version and its running status on the VM
present_vm_ghost_version() {
  # Define text color variables for terminal output
  GREEN='\033[0;32m'
  BOLD='\033[1m'
  NC='\033[0m'

  # Fetch Ghost VM version and status from check_vm_ghost_version function
  IFS=',' read -ra GHOST_INFO <<< "$(check_vm_ghost_version $IP_ADDRESS_NEW_VM)"
  GHOST_VM_VERSION=$(echo "${GHOST_INFO[0]}" | sed 's/\x1b\[[0-9;]*m//g' | awk -F'[[:space:]]+' '{print $NF}')  # Remove color codes and grab the last field
  # GHOST_VM_VERSION=$(echo "${GHOST_INFO[0]}" | xargs)  # Trim whitespaces
  GHOST_STATUS=$(echo "${GHOST_INFO[1]}" | xargs)  # Trim whitespaces

  # Remove 'v' from both versions for accurate comparison
  LATEST_VERSION=$(echo "${LATEST_VERSION}" | sed 's/^v//')
  GHOST_VM_VERSION=$(echo "${GHOST_VM_VERSION}" | sed 's/^v//')

  # Present what version of Ghost was expected post update vs what version of Ghost was found and if it's running
  echo "Expected Ghost Version: '$LATEST_VERSION', Found Version: '$GHOST_VM_VERSION'"
  echo "Expected Ghost Status: 'running', Found Status: '$GHOST_STATUS'"

  # Optional: function call to debug version strings
  # version_string_debugging

  # Check if Ghost version matches the latest version and its status is running
  if [[ "$GHOST_VM_VERSION" == "${LATEST_VERSION}" && "$GHOST_STATUS" == "running" ]]; then
    echo "${BOLD}${GREEN}GOOD NEWS!!${NC} Ghost is running and is the latest version."
  else
    # Exit script if the Ghost version isn't updated or the status is not running
    echo "Ghost is either not running or not updated to the latest version. Exiting."
    exit 1
  fi
}

# Function to send macOS notification
send_notification() {
    local title="$1"
    local message="$2"
    local response_file="/tmp/ghost_notification_response"
    
    if [ "$3" = "interactive" ]; then
        # Send interactive notification with Yes/No buttons
        osascript -e "tell app \"System Events\" to display dialog \"$message\" buttons {\"Yes\", \"No\"} with title \"$title\"" > "$response_file" 2>&1
        if [ $? -eq 0 ]; then
            echo "y"
        else
            echo "n"
        fi
    elif [ "$3" = "ok" ]; then
        # Send informational OK dialog
        osascript -e "tell app \"System Events\" to display dialog \"$message\" buttons {\"OK\"} with title \"$title\"" >/dev/null 2>&1
    else
        # Send informational notification
        osascript -e "display notification \"$message\" with title \"$title\""
    fi
}

# Function to test notification system
test_notifications() {
    echo "Testing notification system..."
    send_notification "Ghost Updater Test" "This is a test notification" "info"
    sleep 2
    
    echo "Testing interactive notification..."
    local response=$(send_notification "Ghost Updater Test" "This is a test interactive notification. Click Yes or No." "interactive")
    echo "Response received: $response"
    
    if [ "$response" = "y" ] || [ "$response" = "n" ]; then
        send_notification "Ghost Updater Test" "Test completed successfully!" "info"
        echo "Notification test completed successfully."
    else
        echo "Notification test failed."
        exit 1
    fi
}

# Function to prompt the user for re-assigning the IP address to the new VM instance
prompt_update_ip() {
    local notification_message="GOOD NEWS!! Ghost is running and is the latest version ${LATEST_VERSION}. Do you want to re-assign the IP address for: $NEW_VM_NAME?"
    local response=$(send_notification "Ghost Updater" "$notification_message" "interactive")

    # Execute if user opts for IP re-assignment
    if [ "$response" = "y" ]; then
        # Fetch the access config names for both old and new VMs
        ACTUAL_ACCESS_CONFIG_NAME_OLD=$(gcloud compute instances describe $VM_NAME --zone=$ZONE --format='get(networkInterfaces[0].accessConfigs[0].name)')
        ACTUAL_ACCESS_CONFIG_NAME_NEW=$(gcloud compute instances describe $NEW_VM_NAME --zone=$ZONE --format='get(networkInterfaces[0].accessConfigs[0].name)')

        # Stop the old VM
        gcloud compute instances stop $VM_NAME --zone=$ZONE

        # Wait for old VM to reach 'TERMINATED' state
        while true; do
          VM_STATUS=$(gcloud compute instances describe $VM_NAME --zone=$ZONE --format='get(status)')
          if [ "$VM_STATUS" == "TERMINATED" ]; then
               break
          fi
          sleep 5
        done

        # Delete existing access configs for both VMs
        gcloud compute instances delete-access-config $VM_NAME --access-config-name="$ACTUAL_ACCESS_CONFIG_NAME_OLD" --zone=$ZONE
        gcloud compute instances delete-access-config $NEW_VM_NAME --access-config-name="$ACTUAL_ACCESS_CONFIG_NAME_NEW" --zone=$ZONE

        # Add the old IP address to the new VM
        gcloud compute instances add-access-config $NEW_VM_NAME --access-config-name="$ACTUAL_ACCESS_CONFIG_NAME_NEW" --address=$OLD_IP_ADDRESS --zone=$ZONE --network-tier=STANDARD || {
          echo "Failed to add access config. Exiting."
          exit 1
        }

        # Function call to verify IP reassignment
        verify_ip_assignment

    else
        send_notification "Ghost Updater" "IP address not reassigned. Exiting..." "info"
    fi
}

# Verify IP reassignment 
verify_ip_assignment() {
  local new_vm_ip=$(gcloud compute instances describe $NEW_VM_NAME --zone=$ZONE --format='get(networkInterfaces[0].accessConfigs[0].natIP)')
  
  if [ "$new_vm_ip" == "$OLD_IP_ADDRESS" ]; then
    echo "$NEW_VM_NAME had its IP successfully re-assigned."
  else
    echo "$NEW_VM_NAME failed to have its IP re-assigned. Exiting."  # Corrected error message
    exit 1
  fi
}

# Function to speed up updates by upgrading the VM to a larger machine type
upgrade_vm() {
    # Stop the new instance
    gcloud compute instances stop $NEW_VM_NAME --zone=$ZONE
    
    # change the machine type to SPEEDY_MACHINE_TYPE
    gcloud compute instances set-machine-type $NEW_VM_NAME --zone=$ZONE --machine-type=${SPEEDY_MACHINE_TYPE}

    # Start the new instance
    gcloud compute instances start $NEW_VM_NAME --zone=$ZONE
}

# Function to downgrade the VM to save costs after updates are complete
downgrade_vm() {
    # Stop the new VM instance
    gcloud compute instances stop $NEW_VM_NAME --zone=$ZONE

    # change the machine type back to NORMAL_MACHINE_TYPE
    gcloud compute instances set-machine-type $NEW_VM_NAME --zone=$ZONE --machine-type=${NORMAL_MACHINE_TYPE}

    # Start the new VM instance
    gcloud compute instances start $NEW_VM_NAME --zone=$ZONE

}

# Speedy mode is only a temporary build accelerator. Return the candidate to
# the free-tier production shape and prove it healthy before any IP cutover.
prepare_speedy_candidate_for_cutover() {
    if [ "$mode" != "speedy" ]; then
        return 0
    fi

    echo "Returning candidate to $NORMAL_MACHINE_TYPE before cutover..."
    downgrade_vm

    IP_ADDRESS_NEW_VM=$(gcloud compute instances describe "$NEW_VM_NAME" \
      --project="$PROJECT_ID" \
      --zone="$ZONE" \
      --format='get(networkInterfaces[0].accessConfigs[0].natIP)')

    check_vm_ready_for_ssh

    echo "Waiting for Ghost to complete its micro-VM boot..."
    if ! ssh -o StrictHostKeyChecking=no "${SSH_ARGS[@]}" "${SSH_USER}@${IP_ADDRESS_NEW_VM}" '
      set -e
      for i in $(seq 1 36); do
        code=$(curl -s -o /dev/null -w "%{http_code}" --max-time 8 http://localhost:2368/ 2>/dev/null || true)
        case "$code" in
          200|301|302)
            echo "Micro-VM Ghost health passed: HTTP $code"
            exit 0
            ;;
        esac
        echo "Micro-VM boot pending: HTTP ${code:-unreachable} ($i/36)"
        sleep 5
      done
      exit 1
    '; then
      echo "Candidate failed to become healthy on $NORMAL_MACHINE_TYPE; refusing cutover." >&2
      return 1
    fi

    # /tmp can be cleaned across a VM stop/start, so restore the verifier bundle.
    upload_ses_patcher "$IP_ADDRESS_NEW_VM" || return 1
    ssh -o StrictHostKeyChecking=no "${SSH_ARGS[@]}" "${SSH_USER}@${IP_ADDRESS_NEW_VM}" \
      "cd /tmp/ghost-ses-patcher && ./verify-ses-installation.sh /var/www/ghost" || return 1

    present_vm_ghost_version
}

# Function to debug the Ghost version 
version_string_debugging() {
  # Debugging: Separate conditions to understand which one is failing
  if [[ "$GHOST_VM_VERSION" == "${LATEST_VERSION}" ]]; then
    echo "Version match."
  else
    echo "Version mismatch."

   # Additional debugging to show ASCII values
    echo -n "ASCII for GHOST_VM_VERSION: "
    echo -n "$GHOST_VM_VERSION" | od -An -tx1

    echo -n "ASCII for LATEST_VERSION: "
    echo -n "$LATEST_VERSION" | od -An -tx1
  fi

  if [[ "$GHOST_STATUS" == "running" ]]; then
    echo "Status match."
  else
    echo "Status mismatch."
  fi
}

# Optional: This function is only used by a command-line argument for debugging a NEW VM. It assumes this script was run, a VM was spunup and updated but Ghost version checking needs debugging before switching IPs.
debug() {
    # Call function with hardcoded variables in the event one wants to debug the script after Global variables were set 
    # Fetches the latest Ghost version available
    fetch_latest_ghost_version
    # Checks the Ghost version on the VM
    check_vm_ghost_version
    # Presents the Ghost version installed on the new VM to the user 
    present_vm_ghost_version
    # Prompts the user to update the IP address from the old VM to the new VM (if desired)
    prompt_update_ip
}

# Create a machine image backup of the current VM and exit (no updates, no new VM)
backup_only() {
    send_notification "Ghost Updater" "Starting backup only (machine image)" "info"
    check_prerequisites || {
        send_notification "Ghost Updater Error" "Prerequisites check failed" "info"
        exit 1
    }
    fetch_vm_info || {
        send_notification "Ghost Updater Error" "Failed to fetch VM info" "info"
        exit 1
    }
    echo "Creating machine image backup for $VM_NAME in $ZONE (project $PROJECT_ID)..."
    if gcloud compute machine-images create $IMAGE_NAME \
      --project=$PROJECT_ID \
      --source-instance=$VM_NAME \
      --source-instance-zone=$ZONE; then
        echo "Backup created: $IMAGE_NAME"
        send_notification "Ghost Backup Complete" "Machine image: ${IMAGE_NAME}" "ok"
    else
        echo "Failed to create machine image. Exiting."
        send_notification "Ghost Backup Failed" "Machine image: ${IMAGE_NAME}" "ok"
        exit 1
    fi
}

# Orchestrates the full script by calling the necessary functions in sequence
main() {
    send_notification "Ghost Updater" "Starting Ghost update process..." "info"
    sleep 1  # Add a 1-second delay to ensure notification appears
    
    check_prerequisites || {
        send_notification "Ghost Updater Error" "Prerequisites check failed" "info"
        exit 1
    }
    prompt_to_update
    fetch_vm_info || {
        send_notification "Ghost Updater Error" "Failed to fetch VM info" "info"
        exit 1
    }
    fetch_latest_ghost_version || {
        send_notification "Ghost Updater Error" "Failed to fetch latest Ghost version" "info"
        exit 1
    }

    validate_ses_release_alignment || {
        send_notification "Ghost Updater Error" "SES bundle does not match latest Ghost release" "info"
        exit 1
    }

    # Default: auto precheck unless disabled
    # Skip precheck if ONLY deploying admin UI (no Ghost update needed)
    if [ "$DEPLOY_ADMIN_UI" = "true" ] && [ "$APPLY_SES_PATCHES" != "true" ] && [ "$AUTO_PRECHECK" = "true" ]; then
        echo "Admin UI deployment only - skipping version check"
    elif [ "$AUTO_PRECHECK" = "true" ]; then
        if precheck_versions; then
            send_notification "Ghost Updater" "Already up-to-date. Exiting." "info"
            exit 0
        fi
    fi
    create_new_vm || {
        send_notification "Ghost Updater Error" "Failed to create new VM" "info"
        exit 1
    }
    check_vm_ready_for_ssh || {
        send_notification "Ghost Updater Error" "VM not ready for SSH" "info"
        exit 1
    }
    ssh_update_Ghost || {
        send_notification "Ghost Updater Error" "Ghost update failed" "info"
        exit 1
    }
    check_vm_ghost_version || {
        send_notification "Ghost Updater Error" "Failed to check Ghost version" "info"
        exit 1
    }
    present_vm_ghost_version || {
        send_notification "Ghost Updater Error" "Version verification failed" "info"
        exit 1
    }
    prepare_speedy_candidate_for_cutover || {
        send_notification "Ghost Updater Error" "Candidate failed verification after returning to production VM size" "info"
        exit 1
    }
    prompt_update_ip
    
    # Send completion notification
    local internal_ip=$(gcloud compute instances describe $NEW_VM_NAME --zone=$ZONE --format='get(networkInterfaces[0].internalIp)')
    local external_ip=$(gcloud compute instances describe $NEW_VM_NAME --zone=$ZONE --format='get(networkInterfaces[0].accessConfigs[0].natIP)')
    send_notification "Ghost Updater Complete" "Instance external IP: ${external_ip}" "info"
}

# Parse command-line arguments
# Supports multiple flags like: ./update.sh --ses --speedy OR ./update.sh ses speedy
while [[ $# -gt 0 ]]; do
  case "$1" in
    --ses|ses)
      APPLY_SES_PATCHES=true
      shift
      ;;
    --speedy|speedy)
      mode="speedy"
      shift
      ;;
    --adminui|adminui)
      DEPLOY_ADMIN_UI=true
      shift
      ;;
    --force|force)
      AUTO_PRECHECK=false
      shift
      ;;
    test-notification|debug|precheck|backup|image-backup|quick-test|smoke|ses-only)
      # Single-command modes - handle below
      break
      ;;
    *)
      # Unknown flag or no args - handle below
      break
      ;;
  esac
done

# Special case: if adminui is the ONLY flag (no ses, no other updates), treat it as standalone mode
if [ "$DEPLOY_ADMIN_UI" = "true" ] && [ "$APPLY_SES_PATCHES" != "true" ] && [ -z "$1" ]; then
  # Set $1 to 'adminui' so the case statement below can handle it
  set -- "adminui"
fi

# Handle remaining single-command modes
# Note: --ses, --speedy, --force flags were already parsed by the while loop above
# This case statement now only handles dedicated command modes like debug, precheck, backup, etc.
case "$1" in
  test-notification)
    test_notifications
    ;;
  debug)
    debug
    ;;
  precheck)
    # run only the precheck and exit with status: 0 up-to-date, 1 needs update, 2 skipped/failed
    check_prerequisites || exit 2
    fetch_vm_info || exit 2
    fetch_latest_ghost_version || exit 2
    AUTO_PRECHECK=false
    if precheck_versions; then
      exit 0
    else
      status=$?
      exit $status
    fi
    ;;
  backup|image-backup)
    # Only create a machine image of the current VM, then exit
    backup_only
    ;;
  adminui|adminui-only)
    # Deploy admin UI only to existing Ghost installation without full update
    echo "=========================================="
    echo "Admin UI Deployment Only Mode"
    echo "=========================================="
    echo ""

    check_prerequisites || exit 2
    fetch_vm_info || exit 2

    if [ -z "$VM_NAME" ] || [ -z "$ZONE" ]; then
      echo "❌ Could not determine VM name or zone"
      exit 2
    fi

    echo "Connecting to: $VM_NAME @ $OLD_IP_ADDRESS (zone: $ZONE)"
    echo ""

    # Call deploy_admin_ui function with OLD_IP_ADDRESS
    deploy_admin_ui "$OLD_IP_ADDRESS" || {
      echo ""
      echo "❌ Admin UI deployment failed"
      exit 1
    }

    echo ""
    echo "=========================================="
    echo "✅ Admin UI Deployed Successfully!"
    echo "=========================================="
    echo ""
    echo "Changes will be visible immediately (no Ghost restart needed)"
    echo ""
    exit 0
    ;;
  ses-only)
    # Re-apply SES patches to existing Ghost installation without full update
    echo "=========================================="
    echo "SES Patch-Only Mode"
    echo "=========================================="
    echo ""

    check_prerequisites || exit 2
    fetch_vm_info || exit 2

    if [ -z "$VM_NAME" ] || [ -z "$ZONE" ]; then
      echo "❌ Could not determine VM name or zone"
      exit 2
    fi

    echo "Connecting to: $VM_NAME (zone: $ZONE)"
    echo ""

    # Always copy latest patcher to server (force update)
    echo "→ Copying latest SES patcher to server..."
    if [ ! -d "$SES_PATCHER_PATH" ]; then
      echo "❌ SES patcher not found at: $SES_PATCHER_PATH"
      echo "   Set SES_PATCHER_PATH in .env or ensure patcher repo is cloned"
      exit 1
    fi

    # Copy an allowlisted patch bundle and protected credential file.
    upload_ses_patcher "$OLD_IP_ADDRESS" || {
      echo "❌ Failed to copy patcher to server"
      exit 1
    }
    echo "  ✓ Copied latest patcher to /tmp/ghost-ses-patcher"

    echo ""
    echo "→ Running SES patcher..."
    echo ""

    # Run patch-ses-only.sh on server
    ssh "${SSH_ARGS[@]}" -o ConnectTimeout="$SSH_CONNECT_TIMEOUT" "$SSH_USER@$OLD_IP_ADDRESS" \
      "cd /tmp/ghost-ses-patcher && ./patch-ses-only.sh --with-config" || {
      echo ""
      echo "❌ SES patcher failed"
      echo ""
      echo "To debug, SSH to server and check:"
      echo "  ssh ${SSH_ARGS[*]} $SSH_USER@$OLD_IP_ADDRESS"
      echo "  cd /tmp/ghost-ses-patcher"
      echo "  ./patch-ses-only.sh --with-config"
      exit 1
    }

    echo ""
    echo "→ Running verification..."
    echo ""

    # Run verification
    ssh "${SSH_ARGS[@]}" -o ConnectTimeout="$SSH_CONNECT_TIMEOUT" "$SSH_USER@$OLD_IP_ADDRESS" \
      "/tmp/ghost-ses-patcher/verify-ses-installation.sh /var/www/ghost" || {
      echo ""
      echo "⚠️  Verification failed or incomplete"
      echo "   Check output above for details"
      exit 1
    }

    echo ""
    echo "=========================================="
    echo "✅ SES Patches Applied Successfully!"
    echo "=========================================="
    echo ""
    echo "Next steps:"
    echo "  1. Visit admin UI and confirm 'Amazon SES ✅'"
    echo "  2. Check logs: ssh ... 'sudo journalctl -u ghost_* -n 100 | grep SES'"
    echo ""
    exit 0
    ;;
  quick-test|smoke)
    quick_test
    exit 0
    ;;
  speedy|force|--ses|--speedy|--force)
    # These flags were already handled by the while loop above
    # If we reach here, they were the only argument, so run main()
    main
    ;;
  ""|*)
    # No arguments or unrecognized - run main()
    # The mode, AUTO_PRECHECK, and APPLY_SES_PATCHES variables are already set by the while loop
    main
    ;;
esac

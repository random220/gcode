#!/usr/bin/env bash
set -euo pipefail

# Setup or configure a minimal Google Cloud VM ("vm0") and local SSH config
# for macOS / Linux with gcloud CLI.

VM_NAME="vm0"
# GCP Always Free Tier ($0/mo for 1 e2-micro + up to 30GB pd-standard) applies in
# us-east1, us-central1, and us-west1.
ZONE="${ZONE:-us-east1-d}"
MACHINE_TYPE="e2-micro"
BOOT_DISK_TYPE="pd-standard"
BOOT_DISK_SIZE="10GB"

PORT="8484"
FW_RULE="allow-vm0-${PORT}"
FW_TAG="allow-vm0-${PORT}"

SSH_DIR="${HOME}/.ssh/gvm0"
KEY_FILE="${SSH_DIR}/id-rsa"
PUB_KEY_FILE="${KEY_FILE}.pub"
SSH_CONFIG="${SSH_DIR}/config"
KNOWN_HOSTS="${SSH_DIR}/known_hosts"
SSH_USER="dog"

for cmd in gcloud ssh-keygen ssh; do
  if ! command -v "$cmd" >/dev/null 2>&1; then
    echo "Error: Required command '$cmd' not found in PATH." >&2
    exit 1
  fi
done

PYTHON_BIN="$(gcloud info --format='value(basic.python_location)' 2>/dev/null || true)"
if [[ -z "$PYTHON_BIN" ]]; then
  PYTHON_BIN="$(command -v python3 || true)"
fi
if [[ -z "$PYTHON_BIN" ]]; then
  echo "Error: Could not locate a Python 3 interpreter." >&2
  exit 1
fi

TMP_KEYS_FILE=""
cleanup() {
  if [[ -n "$TMP_KEYS_FILE" && -f "$TMP_KEYS_FILE" ]]; then
    rm -f "$TMP_KEYS_FILE"
  fi
}
trap cleanup EXIT

# 1. Find the lone active GCP project
echo "Looking up active Google Cloud project..."
PROJECTS="$(gcloud projects list --filter='lifecycleState:ACTIVE' --format='value(projectId)')"
PROJECT_COUNT="$(printf '%s\n' "$PROJECTS" | awk 'NF{c++} END{print c+0}')"

if [[ "$PROJECT_COUNT" -eq 0 ]]; then
  echo "Error: No active Google Cloud projects found. Run 'gcloud auth login' first." >&2
  exit 1
elif [[ "$PROJECT_COUNT" -gt 1 ]]; then
  echo "Error: Expected 1 active project, but found ${PROJECT_COUNT}:" >&2
  printf '%s\n' "$PROJECTS" >&2
  exit 1
fi

PROJECT_ID="$(printf '%s\n' "$PROJECTS" | awk 'NF{print; exit}')"
echo "Using project: ${PROJECT_ID}"

# 2. Ensure SSH keypair exists at ~/.ssh/gvm0/id-rsa
mkdir -p "${HOME}/.ssh" "${SSH_DIR}"
chmod 700 "${HOME}/.ssh" "${SSH_DIR}"

if [[ ! -f "$KEY_FILE" ]]; then
  echo "Generating new SSH keypair at ${KEY_FILE}..."
  ssh-keygen -t rsa -b 4096 -f "$KEY_FILE" -N "" -C "${SSH_USER}@${VM_NAME}" >/dev/null
elif [[ ! -f "$PUB_KEY_FILE" ]]; then
  echo "Deriving missing public key at ${PUB_KEY_FILE}..."
  ssh-keygen -y -f "$KEY_FILE" > "$PUB_KEY_FILE"
else
  echo "Reusing existing SSH keypair at ${KEY_FILE}."
fi

chmod 600 "$KEY_FILE"
chmod 644 "$PUB_KEY_FILE"

PUB_KEY="$(cat "$PUB_KEY_FILE")"
# GCE's google-guest-agent watches the instance's `ssh-keys` metadata (`user:pubkey`)
# once the VM boots and continuously while running: it creates the Linux user if
# missing, grants sudo, and syncs ~/.ssh/authorized_keys live (unless OS Login is enabled).
KEY_ENTRY="${SSH_USER}:${PUB_KEY}"

TMP_KEYS_FILE="$(mktemp "${TMPDIR:-/tmp}/gvm0-keys.XXXXXX")"

# 3. Look for VM named vm0 across all zones in the project
echo "Checking for existing VM '${VM_NAME}' in project '${PROJECT_ID}'..."
VM_MATCHES="$(gcloud compute instances list \
  --project="$PROJECT_ID" \
  --filter="name=${VM_NAME}" \
  --format='value(zone.basename(),status)')"
MATCH_COUNT="$(printf '%s\n' "$VM_MATCHES" | awk 'NF{c++} END{print c+0}')"

if [[ "$MATCH_COUNT" -gt 1 ]]; then
  echo "Error: Found multiple VMs named '${VM_NAME}' across zones:" >&2
  printf '%s\n' "$VM_MATCHES" >&2
  exit 1
elif [[ "$MATCH_COUNT" -eq 0 ]]; then
  if [[ -n "${REGION:-}" ]]; then
    ZONE="$(gcloud compute zones list \
      --project="$PROJECT_ID" \
      --filter="name~'^${REGION}-[a-z]+$' AND status=UP" \
      --limit=1 \
      --format='value(name)')"
    if [[ -z "$ZONE" ]]; then
      echo "Error: No UP zones found in region '${REGION}'." >&2
      exit 1
    fi
  fi

  printf '%s\n' "$KEY_ENTRY" > "$TMP_KEYS_FILE"

  echo "VM '${VM_NAME}' not found. Creating ${MACHINE_TYPE} in ${ZONE}..."
  gcloud compute instances create "$VM_NAME" \
    --project="$PROJECT_ID" \
    --zone="$ZONE" \
    --machine-type="$MACHINE_TYPE" \
    --boot-disk-type="$BOOT_DISK_TYPE" \
    --boot-disk-size="$BOOT_DISK_SIZE" \
    --tags="$FW_TAG" \
    --metadata-from-file="ssh-keys=${TMP_KEYS_FILE}"
else
  ZONE="$(printf '%s\n' "$VM_MATCHES" | awk 'NF{print $1; exit}')"
  STATUS="$(printf '%s\n' "$VM_MATCHES" | awk 'NF{print $2; exit}')"
  echo "Found existing VM '${VM_NAME}' in zone '${ZONE}' (status: ${STATUS})."

  if [[ "$STATUS" != "RUNNING" ]]; then
    echo "Starting '${VM_NAME}'..."
    gcloud compute instances start "$VM_NAME" \
      --project="$PROJECT_ID" \
      --zone="$ZONE"
  fi

  # Merge our key into existing instance ssh-keys metadata without clobbering other keys
  INSTANCE_JSON="$(gcloud compute instances describe "$VM_NAME" \
    --project="$PROJECT_ID" \
    --zone="$ZONE" \
    --format=json)"

  NEEDS_METADATA_UPDATE="$(printf '%s' "$INSTANCE_JSON" | "$PYTHON_BIN" -c '
import json, sys
data = json.load(sys.stdin)
entry = sys.argv[1]
out_path = sys.argv[2]
items = data.get("metadata", {}).get("items", [])
existing = ""
for item in items:
    if item.get("key") == "ssh-keys":
        existing = item.get("value", "")
        break
lines = [line for line in existing.splitlines() if line.strip()]
if entry in lines:
    print("no")
else:
    lines.append(entry)
    with open(out_path, "w", encoding="utf-8") as fh:
        fh.write("\n".join(lines) + "\n")
    print("yes")
' "$KEY_ENTRY" "$TMP_KEYS_FILE")"

  if [[ "$NEEDS_METADATA_UPDATE" == "yes" ]]; then
    echo "Adding SSH key for '${SSH_USER}' to '${VM_NAME}' metadata..."
    gcloud compute instances add-metadata "$VM_NAME" \
      --project="$PROJECT_ID" \
      --zone="$ZONE" \
      --metadata-from-file="ssh-keys=${TMP_KEYS_FILE}"
  fi

  # Ensure firewall tag is attached to existing VM
  HAS_TAG="$(printf '%s' "$INSTANCE_JSON" | "$PYTHON_BIN" -c '
import json, sys
data = json.load(sys.stdin)
tag = sys.argv[1]
tags = data.get("tags", {}).get("items", [])
print("yes" if tag in tags else "no")
' "$FW_TAG")"

  if [[ "$HAS_TAG" == "no" ]]; then
    echo "Adding network tag '${FW_TAG}' to '${VM_NAME}'..."
    gcloud compute instances add-tags "$VM_NAME" \
      --project="$PROJECT_ID" \
      --zone="$ZONE" \
      --tags="$FW_TAG"
  fi
fi

# 4. Inspect VM external IP and VPC network
INSTANCE_JSON="$(gcloud compute instances describe "$VM_NAME" \
  --project="$PROJECT_ID" \
  --zone="$ZONE" \
  --format=json)"

EXTERNAL_IP="$(printf '%s' "$INSTANCE_JSON" | "$PYTHON_BIN" -c '
import json, sys
data = json.load(sys.stdin)
for iface in data.get("networkInterfaces", []):
    for cfg in iface.get("accessConfigs", []):
        ip = cfg.get("natIP", "")
        if ip:
            print(ip)
            sys.exit(0)
')"

NETWORK="$(printf '%s' "$INSTANCE_JSON" | "$PYTHON_BIN" -c '
import json, sys
data = json.load(sys.stdin)
ifaces = data.get("networkInterfaces", [])
if ifaces:
    net = ifaces[0].get("network", "")
    print(net.rstrip("/").split("/")[-1])
')"

if [[ -z "$EXTERNAL_IP" ]]; then
  echo "Error: VM '${VM_NAME}' does not have an external IPv4 address." >&2
  exit 1
fi
if [[ -z "$NETWORK" ]]; then
  NETWORK="default"
fi

# 5. Create or update firewall rule allowing TCP port 8484 from 0.0.0.0/0
echo "Configuring firewall rule '${FW_RULE}' on network '${NETWORK}' for TCP port ${PORT}..."
if gcloud compute firewall-rules describe "$FW_RULE" --project="$PROJECT_ID" >/dev/null 2>&1; then
  gcloud compute firewall-rules update "$FW_RULE" \
    --project="$PROJECT_ID" \
    --allow="tcp:${PORT}" \
    --source-ranges="0.0.0.0/0" \
    --target-tags="$FW_TAG" \
    --no-disabled
else
  gcloud compute firewall-rules create "$FW_RULE" \
    --project="$PROJECT_ID" \
    --network="$NETWORK" \
    --direction=INGRESS \
    --priority=1000 \
    --action=ALLOW \
    --rules="tcp:${PORT}" \
    --source-ranges="0.0.0.0/0" \
    --target-tags="$FW_TAG" \
    --description="Allow inbound TCP ${PORT} from anywhere to ${VM_NAME}"
fi

# 6. Write ~/.ssh/gvm0/config
cat > "$SSH_CONFIG" <<EOF
Host ${VM_NAME}
    HostName ${EXTERNAL_IP}
    User ${SSH_USER}
    IdentityFile ~/.ssh/gvm0/id-rsa
    IdentitiesOnly yes
    UserKnownHostsFile=/dev/null
    StrictHostKeyChecking=no
EOF
chmod 600 "$SSH_CONFIG"

# 7. Wait briefly for SSH daemon + guest agent key propagation
echo "Waiting for SSH on ${VM_NAME} (${EXTERNAL_IP}) to become ready..."
SSH_READY="no"
for _ in 1 2 3 4 5 6 7 8 9 10 11 12; do
  if ssh -F "$SSH_CONFIG" -o BatchMode=yes -o ConnectTimeout=5 "$VM_NAME" true >/dev/null 2>&1; then
    SSH_READY="yes"
    break
  fi
  sleep 5
done

echo ""
echo "Setup complete:"
echo "  Project:     ${PROJECT_ID}"
echo "  VM / Zone:   ${VM_NAME} (${ZONE})"
echo "  SSH User:    ${SSH_USER}"
echo "  External IP: ${EXTERNAL_IP}"
echo "  SSH Key:     ${KEY_FILE}"
echo "  SSH Config:  ${SSH_CONFIG}"
echo "  Firewall:    ${FW_RULE} (tcp:${PORT} from 0.0.0.0/0 -> tag:${FW_TAG})"
echo ""
if [[ "$SSH_READY" == "yes" ]]; then
  ssh -F ~/.ssh/gvm0/config vm0 'mkdir -p ~/bin'
  scp -F ~/.ssh/gvm0/config ~/gcode/fin/google-oracle-cloud-vms/micros vm0:bin
  echo
  echo "SSH verified! Connect with:"
  echo "  ssh -F ~/.ssh/gvm0/config vm0"
else
  echo "Warning: SSH did not respond within 60s (VM may still be booting or port 22 may be restricted)."
  echo "Try connecting with:"
fi

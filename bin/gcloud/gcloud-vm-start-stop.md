# Start & Stop `vm1` from Mac Using `gcloud` CLI

Reference guide for starting, stopping, and using your Google Cloud SOCKS proxy VM (`vm1`) from macOS via `gcloud`.

Configuration values come from `/home/om/gcode/bin/gcloud/config.sh`:
- **Project:** `om-proj-20261204`
- **Zone:** `us-east1-d`
- **Instance:** `vm1`

---

## 1. One-Time Setup on Mac

Install the Google Cloud CLI with Homebrew:

```bash
brew update && brew install --cask gcloud-cli
```

If `gcloud` isn't on your `PATH`, add Homebrew's Google Cloud SDK scripts to `~/.zshrc`:

```bash
echo 'source "$(brew --prefix)/share/google-cloud-sdk/path.zsh.inc"' >> ~/.zshrc
echo 'source "$(brew --prefix)/share/google-cloud-sdk/completion.zsh.inc"' >> ~/.zshrc
source ~/.zshrc
```

Log in and set your default project/zone:

```bash
gcloud init
```

Verify it works:

```bash
gcloud compute instances list --project=om-proj-20261204
```

---

## 2. Basic Start, Stop, and Status Commands

```bash
# Start VM
gcloud compute instances start vm1 --zone=us-east1-d --project=om-proj-20261204

# Stop VM
gcloud compute instances stop vm1 --zone=us-east1-d --project=om-proj-20261204

# Check status and current external IP
gcloud compute instances describe vm1 \
  --zone=us-east1-d \
  --project=om-proj-20261204 \
  --format='table(name,status,networkInterfaces[0].accessConfigs[0].natIP)'
```

---

## 3. Starting the `micros` SOCKS Proxy After Boot

Because `/home/om/gcode/bin/gcloud/micros` launches `microsocks` inside `tmux` on demand (and `vm1` gets a new ephemeral external IP on each start):

```bash
# 1. Start the VM
gcloud compute instances start vm1 --zone=us-east1-d --project=om-proj-20261204

# 2. Launch micros over SSH and print the curl/socks5 command with the new IP
gcloud compute ssh vm1 \
  --zone=us-east1-d \
  --project=om-proj-20261204 \
  --command='~/bin/micros'
```

When you're done using the proxy:

```bash
gcloud compute instances stop vm1 --zone=us-east1-d --project=om-proj-20261204
```

---

## 4. Convenience Helpers

### Option A: Shell functions / aliases in `~/.zshrc` (Mac)

```bash
vm-start() {
  gcloud compute instances start vm1 --zone=us-east1-d --project=om-proj-20261204 && \
  gcloud compute ssh vm1 --zone=us-east1-d --project=om-proj-20261204 --command='~/bin/micros'
}

vm-stop() {
  gcloud compute instances stop vm1 --zone=us-east1-d --project=om-proj-20261204
}

vm-status() {
  gcloud compute instances describe vm1 \
    --zone=us-east1-d \
    --project=om-proj-20261204 \
    --format='value(status,networkInterfaces[0].accessConfigs[0].natIP)'
}
```

### Option B: Scripts alongside `gmk`, `gsh`, `grm`

To match your existing scripts in `/home/om/gcode/bin/gcloud/`:

**`gstart`**
```bash
#!/bin/bash
source "$(dirname "$0")/config.sh"

gcloud compute instances start "$VM_NAME" \
    --project="$PROJECT" \
    --zone="$ZONE"
```

**`gstop`**
```bash
#!/bin/bash
source "$(dirname "$0")/config.sh"

gcloud compute instances stop "$VM_NAME" \
    --project="$PROJECT" \
    --zone="$ZONE"
```

Make executable with `chmod +x gstart gstop`.

---

## 5. Equivalent Direct REST API Call (`curl`)

Under the hood, `gcloud compute instances start/stop` simply sends a `POST` to the Compute Engine REST API using an OAuth 2.0 access token:

```bash
# Start via REST API
curl -X POST \
  -H "Authorization: Bearer $(gcloud auth print-access-token)" \
  "https://compute.googleapis.com/compute/v1/projects/om-proj-20261204/zones/us-east1-d/instances/vm1/start"

# Stop via REST API
curl -X POST \
  -H "Authorization: Bearer $(gcloud auth print-access-token)" \
  "https://compute.googleapis.com/compute/v1/projects/om-proj-20261204/zones/us-east1-d/instances/vm1/stop"
```

Notes on the raw REST call:
- Unlike `gcloud compute instances start/stop`, the `POST` returns immediately with an asynchronous Operation JSON (`"status": "PENDING"`) rather than waiting for the VM to finish booting/stopping.
- `$(gcloud auth print-access-token)` handles OAuth token refresh automatically (tokens expire after 1 hour).

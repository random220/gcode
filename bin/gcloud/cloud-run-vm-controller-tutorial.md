# Cloud Run Tutorial: Start & Stop a GCE SOCKS Proxy VM

This guide uses your Google Compute Engine SOCKS proxy VM (`vm1` in `us-east1-d`, project `om-proj-20261204`) as a practical project for learning **Google Cloud Run**.

---

## Quick Alternative: Plain `gcloud` CLI (No Cloud Run)

If you ever just want the simplest possible start/stop from your Mac terminal without building a service:

```bash
# Install once on macOS
brew install --cask gcloud-cli
gcloud init

# Start / stop vm1
gcloud compute instances start vm1 --zone=us-east1-d --project=om-proj-20261204
gcloud compute instances stop vm1 --zone=us-east1-d --project=om-proj-20261204
```

---

## Cloud Run Architecture

Instead of calling the Compute Engine API directly from your laptop, you deploy a tiny HTTP service on Cloud Run that controls `vm1` on your behalf:

```text
Mac (curl + gcloud identity token)
  │  POST https://vm-ctl-xxxx.a.run.app/start
  ▼
Cloud Run (vm-ctl, running as vm-ctl-sa)
  │  Compute Engine API (via ADC, no key file)
  ▼
GCE VM (om-proj-20261204 / us-east1-d / vm1)
```

### Core Cloud Run Concepts Covered

1. **Source-based deploys (`gcloud run deploy --source .`)**: Cloud Build packages your app using Google Buildpacks (`requirements.txt` + `Procfile`) without needing a `Dockerfile`.
2. **Scale-to-zero**: The container only runs when handling a request; idle cost is $0.
3. **Least-privilege Service Account + ADC**: No JSON key files are stored anywhere. Inside Cloud Run, `compute_v1.InstancesClient()` automatically fetches short-lived credentials for a dedicated Service Account from the metadata server.
4. **Private IAM authentication (`--no-allow-unauthenticated`)**: Random internet traffic gets `403 Forbidden` before your container even wakes up.
5. **Runtime environment variables (`--set-env-vars`)**: Keeps project, zone, and instance name out of code.

---

## Step 1: Create the 3-File Python Service

Create a directory (for example `vm-ctl/`) with the following three files.

### `main.py`

```python
import os
from flask import Flask, jsonify
from google.cloud import compute_v1

app = Flask(__name__)

PROJECT_ID = os.environ["PROJECT_ID"]
ZONE = os.environ["ZONE"]
INSTANCE_NAME = os.environ["INSTANCE_NAME"]

client = compute_v1.InstancesClient()


def get_instance_info():
    inst = client.get(project=PROJECT_ID, zone=ZONE, instance=INSTANCE_NAME)
    ip = None
    for iface in inst.network_interfaces:
        for cfg in iface.access_configs:
            # Note: google-cloud-compute uses nat_i_p, not nat_ip
            if cfg.nat_i_p:
                ip = cfg.nat_i_p
                break
    return {"instance": INSTANCE_NAME, "status": inst.status, "external_ip": ip}


@app.get("/status")
def status():
    return jsonify(get_instance_info())


@app.post("/start")
def start():
    info = get_instance_info()
    if info["status"] != "RUNNING":
        op = client.start(project=PROJECT_ID, zone=ZONE, instance=INSTANCE_NAME)
        op.result()  # Wait for VM boot so we can return the newly assigned IP
        info = get_instance_info()
    return jsonify(info)


@app.post("/stop")
def stop():
    info = get_instance_info()
    if info["status"] == "RUNNING":
        op = client.stop(project=PROJECT_ID, zone=ZONE, instance=INSTANCE_NAME)
        op.result()
        info = get_instance_info()
    return jsonify(info)
```

### `requirements.txt`

```text
flask==3.1.0
gunicorn==23.0.0
google-cloud-compute==1.25.0
```

### `Procfile`

```text
web: gunicorn --bind :$PORT --workers 1 --threads 8 --timeout 120 main:app
```

> **Why `$PORT` and `--timeout 120`?**
> Cloud Run injects the `PORT` environment variable and routes HTTP traffic to it. Setting Gunicorn's timeout to `120` seconds prevents the worker from timing out while `op.result()` waits ~20–40 seconds for the VM to start or stop.

---

## Step 2: Enable APIs & Create a Dedicated Service Account

Avoid using the default Compute Engine service account (which typically has broad `Editor` permissions). Create a dedicated Service Account that can only manage Compute instances:

```bash
PROJECT="om-proj-20261204"
SA_NAME="vm-ctl-sa"
SA_EMAIL="${SA_NAME}@${PROJECT}.iam.gserviceaccount.com"

# 1. Enable required APIs
gcloud services enable \
  run.googleapis.com \
  cloudbuild.googleapis.com \
  artifactregistry.googleapis.com \
  compute.googleapis.com \
  --project="$PROJECT"

# 2. Create the Service Account
gcloud iam service-accounts create "$SA_NAME" \
  --display-name="Cloud Run VM Controller" \
  --project="$PROJECT"

# 3. Grant Compute Instance Admin (start/stop/get instances)
gcloud projects add-iam-policy-binding "$PROJECT" \
  --member="serviceAccount:${SA_EMAIL}" \
  --role="roles/compute.instanceAdmin.v1"
```

---

## Step 3: Deploy to Cloud Run from Source

Run this from inside the `vm-ctl/` directory:

```bash
gcloud run deploy vm-ctl \
  --source . \
  --project="om-proj-20261204" \
  --region="us-east1" \
  --service-account="vm-ctl-sa@om-proj-20261204.iam.gserviceaccount.com" \
  --no-allow-unauthenticated \
  --set-env-vars="PROJECT_ID=om-proj-20261204,ZONE=us-east1-d,INSTANCE_NAME=vm1"
```

What happens behind the scenes:
1. Cloud Build uploads your source directory and builds a container image with Buildpacks.
2. The image is stored in Artifact Registry.
3. Cloud Run creates a new immutable **revision** and serves it over HTTPS on `*.run.app`.

---

## Step 4: Call It from Your Mac

Look up your service URL:

```bash
URL=$(gcloud run services describe vm-ctl \
  --region=us-east1 \
  --project=om-proj-20261204 \
  --format='value(status.url)')
```

Call the private service using an OIDC identity token from `gcloud` (works automatically if you are the project Owner; otherwise grant your account `roles/run.invoker` on the service):

```bash
# Check current status and external IP
curl -H "Authorization: Bearer $(gcloud auth print-identity-token)" "$URL/status"

# Start VM (waits for boot and returns the new external IP)
curl -X POST -H "Authorization: Bearer $(gcloud auth print-identity-token)" "$URL/start"

# Stop VM
curl -X POST -H "Authorization: Bearer $(gcloud auth print-identity-token)" "$URL/stop"
```

### Alternative: `gcloud run services proxy`

You can also tunnel the private service to `localhost:8080` with auth handled automatically:

```bash
gcloud run services proxy vm-ctl --region=us-east1 --project=om-proj-20261204
```

Then in another terminal:

```bash
curl -X POST http://localhost:8080/start
```

---

## Step 5: Making the SOCKS Proxy (`micros`) Seamless

Right now, `/home/om/gcode/bin/gcloud/micros` starts `microsocks` on port `8484` inside `tmux` with random credentials when you run it manually. Two things happen when you stop/start the VM:

1. **Dynamic IP**: Stopping and starting gives `vm1` a new ephemeral external IP (unless you reserve a static IP). The `/start` endpoint above returns the new `external_ip` in its JSON response.
2. **Process on boot**: `microsocks` stops when the VM stops. To avoid having to SSH in after `/start`, either:
   - Run it remotely in one command after `/start`:
     ```bash
     gcloud compute ssh vm1 --zone=us-east1-d --project=om-proj-20261204 --command='~/bin/micros'
     ```
   - Or add a `systemd` service (or `@reboot` cron job) on `vm1` so `microsocks` starts automatically on boot with fixed credentials.

---

## Cleanup (When You're Done Experimenting)

```bash
gcloud run services delete vm-ctl --region=us-east1 --project=om-proj-20261204
```

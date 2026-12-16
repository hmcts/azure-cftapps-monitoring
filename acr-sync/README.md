# ACR-AKS Sync Monitor

A Kubernetes-native monitoring tool that verifies image deployments in AKS clusters are synchronized with their latest versions in Azure Container Registry (ACR).

## Overview

This project monitors whether AKS clusters are running the latest production-ready images from ACR. A mismatched image can trigger a Slack alert once the latest ACR tag is older than the rollout grace period, which defaults to five minutes.

## Project Structure

```text
acr-sync/
├── check-acr-aks-sync-rest.sh    # Main monitoring script
├── test-acr-sync.sh              # Offline regression tests
├── Dockerfile                     # Container image definition
├── example-job.yaml              # Kubernetes Job example
└── README.md                      # This file
```

Note: Image building is managed by the GitHub Actions workflow (`.github/workflows/acr-sync.yaml`).

## Components

### 1. `check-acr-aks-sync-rest.sh`

The core monitoring script that:

- **Queries Kubernetes**: Retrieves all namespaces and running pods from the AKS cluster
- **Parses images**: Extracts registry, repository, and tag from container images
- **Authenticates with ACR**: Obtains OAuth2 tokens for both `hmctsprivate.azurecr.io` and `hmctsprod.azurecr.io`
- **Compares versions**: Queries ACR for the latest `prod-*` tag and compares it against deployed tags
- **Detects drift**: Checks for image mismatches after the rollout grace period
- **Alerts**: Sends Slack notifications for out-of-sync images to team-specific channels

#### Key Features

- **Token reuse**: Caches ACR tokens for 45 seconds to reduce API calls (tokens valid for 60 seconds)
- **Namespace filtering**: Skips system namespaces (`kube-system`, `admin`, etc.)
- **Dual registry support**: Handles both private and prod ACRs with separate credentials
- **Efficient parsing**: Uses bash parameter expansion instead of subshells for string parsing
- **Team-aware alerts**: Routes Slack notifications to team channels via namespace labels

#### Performance Optimizations

- Parameter expansion (`${var%%/*}`) instead of `echo | cut` piping
- Cached namespace timestamp instead of per-image `date` calls
- Single `jp` call to parse ACR response instead of multiple invocations
- Direct file piping to `jp` instead of `cat | jp`

### 2. `Dockerfile`

Alpine Linux-based container image with:

- **Base**: `alpine:3.22` (minimal footprint)
- **Dependencies**: `curl` and `coreutils` for HTTP requests and date manipulation
- **jp**: JMESPath CLI tool for JSON parsing (v0.2.1)
- **Entry point**: Runs `check-acr-aks-sync-rest.sh`

### 3. `example-job.yaml`

Kubernetes Job manifest showing how to deploy the monitor in a cluster:

- **Namespace**: `admin` (with proper RBAC permissions)
- **Image**: `hmcts/check-acr-sync:v1` (pulled with `Always` policy)
- **Configuration**: Via environment variables and Kubernetes Secrets
- **Execution**: One-off job with no restart policy

## Usage

### Prerequisites

- Access to an AKS cluster with service account token at `/run/secrets/kubernetes.io/serviceaccount/token`
- ACR credentials (tokens or basic auth)
- Slack webhook URL
- `jp` (JMESPath) CLI installed in the container

### Running the Script

```bash
./check-acr-aks-sync-rest.sh \
  <cluster-name> \
  <slack-webhook> \
  <slack-channel> \
  <slack-icon> \
  <acr-max-results> \
  <hmctsprivate-token> \
  <hmctsprod-token>
```

**Or via environment variables:**

```bash
export CLUSTER_NAME="prod-aks"
export SLACK_WEBHOOK="https://hooks.slack.com/..."
export SLACK_CHANNEL="alerts"
export SLACK_ICON="warning"
export ACR_MAX_RESULTS=100
export HMCTSPRIVATE_TOKEN_PASSWORD="token"
export HMCTSPROD_TOKEN_PASSWORD="token"

./check-acr-aks-sync-rest.sh
```

### Dual-Registry Support

The script supports image verification across multiple Azure Container Registries:

- **hmctsprivate.azurecr.io**: Uses `acrsync` username with private registry token
- **hmctsprod.azurecr.io**: Uses `acr-sync` username with prod registry token

The script automatically detects which registry an image originates from and uses the appropriate credentials for token generation. This allows monitoring of images from both private and production registries in the same cluster sync operation.

### As Kubernetes Job

Apply the example job manifest (after customizing):

```bash
kubectl apply -f example-job.yaml
```

## Configuration

### Script Parameters

| Param | Env Var | Required | Description |
|-------|---------|----------|-------------|
| 1 | `CLUSTER_NAME` | Yes | AKS cluster name (used in Slack messages) |
| 2 | `SLACK_WEBHOOK` | Yes | Slack incoming webhook URL |
| 3 | `SLACK_CHANNEL` | Yes | Default Slack channel for alerts |
| 4 | `SLACK_ICON` | Yes | Slack emoji icon for bot (without colons) |
| 5 | `ACR_MAX_RESULTS` | No | Max tags to query per repo (default: 100) |
| 6 | `HMCTSPRIVATE_TOKEN_PASSWORD` | No | ACR token for `hmctsprivate.azurecr.io` (if monitoring private registry images) |
| 7 | `HMCTSPROD_TOKEN_PASSWORD` | No | ACR token for `hmctsprod.azurecr.io` (required for monitoring prod registry images) |

### Rollout Grace Period

Set `ACR_SYNC_ROLLOUT_GRACE_SECONDS` in the CronJob environment to allow more or less time between publishing a tag and rolling it out. It accepts a non-negative integer and defaults to `300` (five minutes). A mismatch that persists past the grace period can trigger an alert on each run.

### Digest-pinned images

The monitor compares the tag in the pod specification with the most recently updated `prod-*` tag in ACR. For an image such as `registry/team/app:prod-123@sha256:…`, it also checks the pinned digest against the digest of that ACR tag. A tag or digest mismatch uses the same rollout grace period. If the tags match but ACR omits the digest, the monitor logs an error and continues without sending a mismatch alert.

### Namespace Labels

The script checks for a `slackChannel` label on namespaces:

```yaml
metadata:
  labels:
    slackChannel: "my-team-alerts"
```

If present, alerts for that namespace go to `#my-team-alerts`. Otherwise, uses the default channel.

## Alert Example

```
Warning: AKS cluster prod-aks is running my-repo/service:prod-456
instead of my-repo/service:prod-789 (2026-01-06T16:40:15.123456Z).
```

Sent to:
- Team-specific channel if namespace has `slackChannel` label
- Default channel otherwise

## Debugging

Enable debug output with:

```bash
export ACR_SYNC_DEBUG=true
./check-acr-aks-sync-rest.sh
```

This sets `set -x` to show all executed commands.

## Architecture Decisions

### Why Parameter Expansion?
Bash parameter expansion (`${var%%/*}`) is faster than spawning subshells for `echo | cut` operations. With potentially hundreds of images, this optimization provides measurable performance improvement.

### Why Token Caching?
ACR tokens are valid for 60 seconds. Caching at 45 seconds ensures we don't use expired tokens while reusing fresh tokens across multiple image checks, reducing API calls and latency.

## Building and Deployment

### Automated via GitHub Actions (Recommended)

The GitHub Actions workflow (`.github/workflows/acr-sync.yaml`) builds the monitor and runs the offline tests on pull requests and pushes to `master`. Fork pull requests run only these checks.

After the tests pass, the workflow publishes an image to ACR for each of the following events.

- Pull requests from a branch in the same repository use `pr-<number>-<short-sha>`.
- Pushes to `master` use `prod-<short-sha>-<timestamp>`.

The workflow uses Azure federated identity for authentication, eliminating the need for credential secrets.

### Build Image Locally (For Testing)

```bash
docker build -t check-acr-sync:latest .
```

From the `acr-sync` directory, run the regression tests in the built image. The tests use sample Kubernetes and ACR responses and intercept Slack requests.

```bash
docker run --rm --network none -i --entrypoint sh check-acr-sync:latest < test-acr-sync.sh
```

### Push Manually to ACR (For Testing)

```bash
# Login to ACR
az acr login --name hmctsprod

# Tag and push
docker tag check-acr-sync:latest hmctsprod.azurecr.io/check-acr-sync:v1
docker push hmctsprod.azurecr.io/check-acr-sync:v1
```

## Kubernetes RBAC

The service account running this job requires:

```yaml
apiVersion: rbac.authorization.k8s.io/v1
kind: ClusterRole
metadata:
  name: acr-sync-monitor
rules:
  - apiGroups: [""]
    resources: ["namespaces"]
    verbs: ["list", "get"]
  - apiGroups: [""]
    resources: ["pods"]
    verbs: ["list", "get"]
```

## Related Projects

- **ACR**: Azure Container Registry
- **AKS**: Azure Kubernetes Service
- **jp**: JMESPath CLI for JSON querying
- **Slack**: Notification delivery platform

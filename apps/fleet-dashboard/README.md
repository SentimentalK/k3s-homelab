# fleet-dashboard

Multi-host Orca Items board + weekly model-market radar at
`https://fleet.sentimentalk.com`, served by the Go binary from
`agent-fleet/dashboard`.

## Access split

| Route | Edge middleware | App auth |
| --- | --- | --- |
| `/`, `/login`, `/auth/*`, `/api/config`, `/api/board`, `/api/radar*`, `/api/status`, `/healthz`, `/readyz` | `security-headers`, `rate-limit` | single-token login (`FLEET_UI_TOKEN`, `FLEET_UI_AUTH_REQUIRED=true`) |
| `/api/ingest/*` | `security-headers`, `rate-limit`, `body-limit` | constant-time `Authorization: Bearer <FLEET_INGEST_TOKEN>` |

The two paths are separate Ingress objects. The ingest router has priority
`100` (with `body-limit`), and the UI/read router has priority `1`. All
authentication is handled by the Go server itself: `/login` and `/auth/login`
issue a session after verifying `FLEET_UI_TOKEN`, while `/api/ingest/*`
verifies `Authorization: Bearer <FLEET_INGEST_TOKEN>`.

## Required Infisical secrets

In Infisical project `ai-w7t-q`, environment `prod`, path `/fleet-board`
(configured in `infisical-secret.yaml`), add:

| Key | Value |
| --- | --- |
| `FLEET_INGEST_TOKEN` | Long random token, e.g. `openssl rand -hex 32` |
| `FLEET_UI_TOKEN` | Long random token for single-token UI login, e.g. `openssl rand -hex 32` |

The operator syncs both keys into the `fleet-dashboard-secrets` Secret in
namespace `fleet-dashboard` every minute, and the deployment mounts both as
environment variables. The pod has `secrets.infisical.com/auto-reload: "true"`,
so rotating either key restarts the pod.

## Build and import the image

The pod is pinned to the arm64 node and uses `imagePullPolicy: IfNotPresent`, so
the image must exist in that node's containerd store:

```bash
cd agent-fleet/dashboard
docker buildx build --platform linux/arm64 --load -f Dockerfile -t fleet-dashboard:arm64 .
docker save fleet-dashboard:arm64 | ssh mtl0 'sudo k3s ctr images import -'
ssh mtl0 'sudo k3s ctr images ls | grep fleet-dashboard'
```

## Rollout

Until this branch is merged into `master`, apply the kustomization manually:

```bash
kubectl kustomize apps/fleet-dashboard | kubectl apply -f -
kubectl -n fleet-dashboard rollout status deploy/fleet-dashboard
```

After merge, the ArgoCD Application `app-fleet-dashboard` (in
`apps/fleet-dashboard-app.yaml`) auto-syncs the same path.

## Smoke checks

```bash
# UI/read routes: unauthenticated redirects to /login (or 401 on /api/*);
# sign in via /auth/login with FLEET_UI_TOKEN
curl -sI https://fleet.sentimentalk.com/ | head -1
curl -sI https://fleet.sentimentalk.com/login | head -1
curl -sI https://fleet.sentimentalk.com/api/board | head -1

# Ingest: 401 without Bearer, 200 from a host publisher
curl -s -o /dev/null -w '%{http_code}\n' -X POST \
  -H 'Content-Type: application/json' \
  -H "Authorization: Bearer $FLEET_INGEST_TOKEN" \
  --data @host-payload.json \
  https://fleet.sentimentalk.com/api/ingest/hosts/workstation-a/items
```

Every response should carry `X-Robots-Tag: noindex, nofollow`.

## Data and operations

- PVC `fleet-dashboard-data` (1Gi, `local-path`) holds
  `/data/hosts/<host_id>.json` and `/data/radar/YYYY-Www.json`.
- `strategy: Recreate` prevents two pods writing the same volume.
- Container runs as uid/gid `65532`, read-only root filesystem, all
  capabilities dropped, no service-account token.
- Retire a host with
  `curl -X DELETE -H "Authorization: Bearer $FLEET_INGEST_TOKEN" .../api/ingest/hosts/<host_id>`.
- Logs: `kubectl -n fleet-dashboard logs deploy/fleet-dashboard`.
- Rollback: `kubectl -n fleet-dashboard rollout undo deploy/fleet-dashboard`.
- VictoriaMetrics retention stays at the existing `90d`; this app does not
  modify `cluster-tools/victoriametrics/`.

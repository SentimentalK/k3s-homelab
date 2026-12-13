# fleet-dashboard

Multi-host Orca Items board + weekly model-market radar at
`https://fleet.sentimentalk.com`, served by the Go binary from
`agent-fleet/dashboard`.

## Access split

| Route | Edge middleware | App auth |
| --- | --- | --- |
| `/`, `/login`, `/auth/*`, `/item/*`, `/markdown.js`, `/api/config`, `/api/board`, `/api/radar*`, `/api/items/*`, `/api/status`, `/metrics`, `/healthz`, `/readyz` | `security-headers`, `rate-limit` | single-token login (`FLEET_UI_TOKEN`, `FLEET_UI_AUTH_REQUIRED=true`); `/metrics` also accepts the ingest Bearer token |
| `/api/media/*` | `media-headers`, `rate-limit` | single-token session; the app sets `Cache-Control: private, max-age=86400, immutable` and `Content-Security-Policy: default-src 'none'; sandbox` |
| `/api/ingest/*` | `security-headers`, `rate-limit`, `body-limit` (6 MiB) | constant-time `Authorization: Bearer <FLEET_INGEST_TOKEN>` |

Three Ingress objects share the host: ingest priority `100` (with
`body-limit`), media priority `50`, UI/read priority `1`. `media-headers`
deliberately sets no `Content-Security-Policy`, because a Traefik
`customResponseHeaders` value would overwrite the app's `sandbox` policy.
All authentication is handled by the Go server itself: `/login` and
`/auth/login` issue a session after verifying `FLEET_UI_TOKEN`, while
`/api/ingest/*` verifies `Authorization: Bearer <FLEET_INGEST_TOKEN>`.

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

## Media bounds

Set explicitly on the `fleet-board` container rather than relying on binary
defaults:

| Env var | Value | Meaning |
| --- | --- | --- |
| `FLEET_MEDIA_QUOTA_BYTES` | `536870912` (512 MiB) | Hard cap on `/data/media/objects/`; `0` disables uploads (`503 media_disabled`) |
| `FLEET_MEDIA_MAX_FILE_BYTES` | `5242880` (5 MiB) | Per-screenshot cap |
| `FLEET_MEDIA_EVICTION_POLICY` | `evict` | Evict unreferenced orphans, then oldest blobs down to 85% watermark, instead of rejecting with `507` |

The 6 MiB Traefik `body-limit` leaves framing headroom for a 5 MiB
`PUT /api/ingest/media/<sha256>` upload.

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

The ArgoCD Application `app-fleet-dashboard` (in
`apps/fleet-dashboard-app.yaml`) auto-syncs `apps/fleet-dashboard` from
`master`. For a manual dry run:

```bash
kubectl kustomize apps/fleet-dashboard | kubectl apply --dry-run=server -f -
kubectl -n fleet-dashboard rollout status deploy/fleet-dashboard
```

## Smoke checks

```bash
# UI/read routes: unauthenticated serves the login page (401 on /api/*);
# sign in via /auth/login with FLEET_UI_TOKEN
curl -sI https://fleet.sentimentalk.com/ | head -1
curl -sI https://fleet.sentimentalk.com/login | head -1
curl -sI https://fleet.sentimentalk.com/api/board | head -1

# Detail routes require the session cookie; 401 without it
curl -sI https://fleet.sentimentalk.com/item/workstation-a/26 | head -1
curl -sI https://fleet.sentimentalk.com/api/items/workstation-a/26 | head -1
curl -s -o /dev/null -w '%{http_code}\n' \
  -H "Authorization: Bearer $FLEET_INGEST_TOKEN" \
  https://fleet.sentimentalk.com/metrics

# Media reads: sandbox/private headers must survive the edge (after upload)
curl -sI -b jar.txt https://fleet.sentimentalk.com/api/media/<sha256> \
  | grep -Ei '^(cache-control|content-security-policy):'

# Ingest: 401 without Bearer, 200 from a host publisher
curl -s -o /dev/null -w '%{http_code}\n' -X POST \
  -H 'Content-Type: application/json' \
  -H "Authorization: Bearer $FLEET_INGEST_TOKEN" \
  --data @host-payload.json \
  https://fleet.sentimentalk.com/api/ingest/hosts/workstation-a/items

# Media upload: raw PNG/JPEG/WebP/GIF bytes, path sha256 must match the body
curl -s -o /dev/null -w '%{http_code}\n' -X PUT \
  -H "Authorization: Bearer $FLEET_INGEST_TOKEN" \
  --data-binary @shot.png \
  https://fleet.sentimentalk.com/api/ingest/media/<sha256>
```

Every response should carry `X-Robots-Tag: noindex, nofollow`.

## Data and operations

- PVC `fleet-dashboard-data` (1Gi, `local-path`) holds
  `/data/hosts/<host_id>.json`, `/data/radar/YYYY-Www.json` and
  `/data/media/objects/<sha256>`.
- `local-path` does not support volume expansion; the claim has requested 1Gi
  since creation and media growth is bounded by the 512 MiB quota, so no
  resize is planned. Never edit this request on a bound claim (the API rejects
  it and ArgoCD sync fails); recreate and migrate instead.
- `strategy: Recreate` prevents two pods writing the same volume.
- Container runs as uid/gid `65532`, read-only root filesystem, all
  capabilities dropped, no service-account token.
- Retire a host with
  `curl -X DELETE -H "Authorization: Bearer $FLEET_INGEST_TOKEN" .../api/ingest/hosts/<host_id>`.
- Logs: `kubectl -n fleet-dashboard logs deploy/fleet-dashboard`.
- Rollback: `kubectl -n fleet-dashboard rollout undo deploy/fleet-dashboard`.
- VictoriaMetrics retention stays at the existing `90d`; this app does not
  modify `cluster-tools/victoriametrics/`.

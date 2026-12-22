# ottawa-bus

Minimalist Ottawa bus golden-window planner at `https://bus.sentimentalk.com`.
Namespace `ottawa-bus`, ArgoCD Application `app-ottawa-bus` in `argocd`
(registered in `apps/ottawa-bus-app.yaml`). Pure Python stdlib service with
static OC Transpo GTFS and an optional GTFS-RT overlay.

## Build and import the image

The pod is pinned to arm64 on `mtl0` with `imagePullPolicy: IfNotPresent`, so
the image must be built and imported into that node's containerd store:

```bash
~/codes/ceo-agent-runtime/capabilities/k3s.deploy_image/run \
  --repo <ottawa-bus repo> \
  --dockerfile Dockerfile --context . \
  --image ottawa-bus:arm64 --host mtl0 \
  --namespace ottawa-bus --deployment ottawa-bus \
  --health-url https://bus.sentimentalk.com/healthz --expect-status 200 \
  --build-mode remote-native --json
```

## Data volume

PVC `ottawa-bus-data` (1Gi, `local-path`, `ReadWriteOnce`) is mounted at
`/data` for the OC Transpo GTFS ZIP, compact schedule cache, and punctuality
JSONL log. `local-path` does not support expansion, so the 1Gi request is
immutable once bound; `strategy: Recreate` prevents two pods writing it.

## Optional live GTFS-RT key

The app runs without errors in static-schedule mode when `OCTRANSPO_API_KEY` is
unset. To enable the GTFS-RT live overlay:

1. In Infisical project `ai-w7t-q`, environment `prod`, path `/ottawa-bus`,
   add key `OCTRANSPO_API_KEY`. The path may not exist yet; create it there.
2. `InfisicalStaticSecret/ottawa-bus-secrets` syncs it into Secret
   `ottawa-bus-secrets` in namespace `ottawa-bus` every minute.
3. The Deployment annotation `secrets.infisical.com/auto-reload: "true"`
   restarts the pod automatically. No code or manifest change is needed.

## Smoke checks

```bash
curl -s -D - -o /dev/null https://bus.sentimentalk.com/ | head -n 1
curl -s -o /dev/null -w '%{http_code}\n' https://bus.sentimentalk.com/healthz
curl -s -D - -o /dev/null https://bus.sentimentalk.com/ | grep -Ei '^(x-robots-tag|content-security-policy|permissions-policy):'
```

Expect HTTP 200 on `/` and `/healthz`, and `X-Robots-Tag: noindex, nofollow`.
The Traefik middleware objects are named `security-headers` and `rate-limit` in
namespace `ottawa-bus`; their CRD IDs are
`ottawa-bus-security-headers@kubernetescrd` and
`ottawa-bus-rate-limit@kubernetescrd`, as attached to the Ingress.

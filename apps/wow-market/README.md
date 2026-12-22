# wow-market — WoW Forever auction intelligence

- URL: <https://wow.mainstayx.com>
- Namespace: `wow-market`; ArgoCD Application: `app-wow-market`
- Source: `github.com/SentimentalK/game-companion` → `market/` (`origin/main`)
- Image: `wow-market:arm64`, built from `game-companion/market/Dockerfile` and
  imported into the k3s containerd store on `mtl0` (same local-image pattern as
  `cats-toilet` and `pixeltree`). No registry credentials are needed.
- Data: SQLite (`market.db`, WAL) + `dashboard.html` / `dashboard.json` on the
  `local-path` PVC `wow-market-data-v2` (12 GiB; the original 2 GiB
  `wow-market-data` PVC is kept as rollback). `wow-collector` uses `Recreate`
  (single SQLite writer); `wow-market` uses `RollingUpdate` (`maxSurge: 1`,
  `maxUnavailable: 0`) on the same `mtl0` node, where both pods can mount the
  `local-path` RWO volume. `local-path` RWO is per node, so do not schedule
  them on different nodes without switching to RWX.
- `wow-collector` (the only writer): `python3 -m market.collector` fetches
  commodities + auctions with `If-Modified-Since` every 15 minutes, keeps only
  price statistics and a compact listing cursor, re-renders the default
  dashboard, and atomically publishes `/data/market/collector_state.json`.
- `wow-market` (read-only API): serves pre-rendered dashboards and read-only
  APIs with every SQLite connection in `mode=ro`; it never creates schema,
  seeds, prunes or collects, so it can be restarted or scaled to zero without
  a snapshot gap.
- Health: API `/healthz`, `/readyz` and `/servingz` read memory only (no DB,
  analyze or file IO). `/readyz` always reports process readiness
  (`status: ready`); `/servingz` gates rollout traffic on warm or persisted
  last-good base analysis plus dashboard readiness (`200` when serving, `503`
  warming with `Retry-After: 5`). A `preStop` sleep drains endpoints before
  SIGTERM. Collector `/healthz` is process liveness and `/readyz` means the
  last successful collection is younger than 2 × 15 minutes. `/api/status`
  always answers 200 and shows the collector's `last_collected_at`, last error
  and consecutive failures from the state file.
- Resources: `wow-market` requests `250m` CPU / `256Mi` memory and is limited to
  `2000m` CPU / `2Gi` memory, using `mtl0` headroom while `wow-collector` stays
  bounded at `100m` CPU request / `1000m` CPU limit. The `1000m` limit is still
  a bounded budget (~1 core) sized so the 36-realm cycle precompute completes
  within the 15-minute interval.

## Prerequisites (checked before rollout)

1. **Infisical** project slug `ai-w7t-q`, environment `prod`, path `/runtime`
   contains `BNET_CLIENT_ID` and `BNET_CLIENT_SECRET`. The operator's
   `InfisicalStaticSecret` uses the existing `k3s-prod-auth` machine identity
   in `infisical-operator` (same reference as `apps/tracking-tool`).
2. **Image**: build on an arm64 builder (or use `buildx --platform`) and import
   on `mtl0`:

   ```sh
   docker buildx build --platform linux/arm64 --load \
     -f market/Dockerfile -t wow-market:arm64 /path/to/game-companion
   docker save wow-market:arm64 | sudo k3s ctr images import -
   ```

   The Dockerfile installs `ca-certificates` + `tzdata`; on an amd64 builder
   this needs buildx QEMU, or build directly on an arm64 host. The Python code
   itself has no third-party dependencies.
3. **DNS/TLS**: `wow.mainstayx.com` is covered by the existing Cloudflare
   wildcard; cert-manager `letsencrypt-prod` issues `wow-market-tls`.
4. **ArgoCD** watches `apps/`; commit `wow-market-app.yaml` to `master` and sync
   `app-wow-market`.

## Validation (no cluster required)

```sh
kubectl kustomize apps/wow-market
```

## Rollout

```sh
# after the image is imported and the secret exists
sudo k3s kubectl -n wow-market get infisicalstaticsecret wow-market-secrets -o wide
sudo k3s kubectl -n wow-market get secret wow-market-secrets
sudo k3s kubectl -n wow-market rollout status deploy/wow-collector --timeout=10m
sudo k3s kubectl -n wow-market rollout status deploy/wow-market --timeout=10m
curl -fsS https://wow.mainstayx.com/readyz
curl -fsS https://wow.mainstayx.com/servingz
curl -fsS https://wow.mainstayx.com/api/status | jq .collector
```

The API and collector both mount `wow-market-data`; on `mtl0` the RWO
`local-path` volume permits two pods on the same node. Collector readiness is
false until the first successful collection (or a fresh seeded snapshot from
before the restart); API `/readyz` stays true independently, while
`/servingz` reports whether the pod can serve traffic (warm or restored from
persisted base analysis).

## Local smoke test

```sh
cd /path/to/game-companion
PYTHONPATH=. python3 -m market.server \
  --db .runtime/market/market.db --out-dir .runtime/market \
  --port 8099 --no-collect-on-start --no-resolve
curl -fsS http://127.0.0.1:8099/readyz
```

Without credentials the service still serves the last good dashboard; it logs
`collect failed: missing BNET_CLIENT_ID...` and stays up. Seed the database
once with `python3 -m market.collect --import-seed` (or let the service do it).

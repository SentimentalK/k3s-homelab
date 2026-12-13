# Node disk monitoring, alerts & safe cleanup

Scope: the primary k3s node root filesystem, `local-path` persistent volumes,
containerd storage, and `fleet-board` media. The goal is to see a disk-budget
problem early and reclaim only space that is safe to regenerate.

Everything here is GitOps-managed from this repository. No command in this
runbook deletes application data.

## What is monitored

| Signal | Query (VictoriaMetrics) | Warning | Critical / action |
| --- | --- | --- | --- |
| Node root FS used | `max by ("host.name") ({"__name__"="system.filesystem.utilization","system.filesystem.mountpoint"="/","system.filesystem.state"="used"})` | `> 0.75` for 10m | `> 0.85` for 5m |
| Node root FS free | `max by ("host.name") ({"__name__"="system.filesystem.usage","system.filesystem.mountpoint"="/","system.filesystem.state"="free"})` | visible only | visible only |
| fleet-board media quota | `max(fleet_board_media_bytes) / clamp_min(max(fleet_board_media_quota_bytes), 1)` | `> 0.80` for 15m | `> 0.95` for 5m |

- Dashboard: **Node Disk Budget & Media Quota** (`uid: node-disk-budget`),
  provisioned from `cluster-tools/grafana/configmap-dashboard-disk.yaml`.
  The existing **Host Telemetry** dashboard keeps its root-FS gauge, now with
  the same 75% / 85% thresholds.
- Alert rules: `cluster-tools/grafana/configmap-alerts.yaml`, provisioned into
  Grafana's `Node Disk` folder. They are Grafana-managed rules evaluated
  against the existing `victoriametrics` datasource; no vmalert/Alertmanager is
  added.
- Node metrics use the OpenTelemetry hostmetrics names already present in the
  Host Telemetry dashboard (`system.filesystem.*`). If the host telemetry
  producer is ever replaced by node_exporter, change the two node expressions to
  `1 - node_filesystem_avail_bytes{mountpoint="/"} / node_filesystem_size_bytes{mountpoint="/"}`.
- `fleet_board_media_bytes`, `fleet_board_media_count`, and
  `fleet_board_media_quota_bytes` are pushed by the fleet-board metrics
  producer. Until that producer is deployed, the media panels and rules report
  **No data** and cannot fire. They are intentionally no-data-safe rather than
  alerting on a missing exporter.

### Notifications

The rule files make alerts visible and queryable in Grafana Alerting. This
repository does not define a contact point because that requires an endpoint or
credentials. Deploy-time follow-up: configure a contact point and notification
policy in Grafana (email/SMTP or webhook) if out-of-band paging is required.

## Safe cleanup tool

`scripts/node-disk-cleanup.sh` is **dry-run by default**. It never deletes
anything without `--apply`.

```bash
# 1. Read-only audit: filesystem, PVs, containerd, Orca workspaces, stale caches
scripts/node-disk-cleanup.sh

# 2. Apply only safe, regenerable cleanup
scripts/node-disk-cleanup.sh --apply          # stale build caches (unprivileged)
sudo scripts/node-disk-cleanup.sh --apply     # unused images + journald vacuum
```

Under `sudo`, the tool audits the invoking user's home (`$SUDO_USER`) for caches
and Orca workspace reporting. It never changes ownership and only removes
regular stale cache files.

### What `--apply` may delete

| Action | Detail | Requires root |
| --- | --- | --- |
| Stale build cache files | Files older than `CACHE_MAX_AGE_DAYS` (default 14) under `~/.cache/{go-build,pip,uv,node-gyp,buildx}` | No |
| Unused container images | Images not referenced by any running **or stopped** container and not referenced by any Pod, Deployment, StatefulSet, DaemonSet, CronJob, or Job template | Yes |
| journald vacuum | `journalctl --vacuum-size=200M` (override with `JOURNAL_MAX_SIZE`) | Yes |

Image pruning is an audit-before-purge implementation, not a blind
`crictl rmi --prune`. If the image list, container list, or workload list cannot
be read, the script removes **no** images. Images referenced by configured-but-
stopped workloads and locally imported images (for example `imagePullPolicy:
IfNotPresent`) are protected. The pause/sandbox image is always protected.

### Hard safety invariant

The tool reports but never deletes:

- Orca session transcripts, bot memory, or any state under `~/.orca` / `~/orca`
- git repositories and worktrees, including dirty or unpushed work
- `local-path` PV data (`/var/lib/rancher/k3s/storage`)
- application databases (SQLite files, Postgres/Redis PVCs, etc.)

Deletion is restricted to paths under `~/.cache`. Any additional path passed via
`EXTRA_CACHE_DIRS` must resolve under `~/.cache` and is otherwise rejected with
exit status 2 before any action runs. Symlinks, `.git`, session/transcript, and
memory paths are rejected even inside `~/.cache`.

## Read-only inspection

```bash
# Filesystem budget
df -h /
df -i /

# Largest disks/paths (read-only)
sudo du -x -h --max-depth=1 /var/lib/rancher/k3s/storage | sort -h
sudo du -x -h --max-depth=1 /var/lib/rancher/k3s/agent/containerd | sort -h
sudo k3s crictl df
sudo k3s crictl images --no-trunc
journalctl --disk-usage

# Orca workspaces (sizes + git dirtiness; never deleted by the tool)
du -x -h --max-depth=2 "$HOME/orca/workspaces" | sort -h
git -C <workspace> status --porcelain
git -C <workspace> log --oneline @{u}..HEAD
```

The cleanup script prints the filesystem, PV, containerd, Orca workspace/git, and
cache reports automatically; the image list is evaluated only during a `sudo`
image audit.

## Response procedure

1. **Confirm** on the Node Disk Budget dashboard and `df -h /`.
2. **Attribute** growth with the read-only `du` report above. Compare PVs,
   containerd, journald, and Orca workspace sizes.
3. **Reclaim safe space** with `scripts/node-disk-cleanup.sh`, first dry-run,
   then `--apply`. Run the unprivileged pass for caches and the `sudo` pass for
   images/journald.
4. **Re-check** `df -h /`, the dashboard, and `scripts/node-disk-cleanup.sh`
   (dry-run should show a smaller plan or no stale files).
5. **Escalate before touching anything else.** Application data, media blobs,
   databases, and git worktrees require owner approval and an application-level
   retention/eviction path. Never delete PVC contents to buy space.

### fleet-board media quota

When `fleet_board_media_*` metrics are present:

- Warning at 80%: review media retention and upload volume; verify the quota
  and eviction policy in the fleet-board configuration.
- Critical at 95%: uploads may start being rejected. Use the application's
  eviction/retention behavior or raise `FLEET_MEDIA_QUOTA_BYTES` only after
  confirming root-disk headroom. Do not delete files under the PVC manually.

## Deploy / verify

```bash
# Render the monitoring stack locally (kustomize must be installed)
kubectl kustomize cluster-tools/grafana

# After ArgoCD sync. Grafana reads provisioning files at startup, so restart it
# after changing an alert/dashboard ConfigMap:
kubectl -n monitoring rollout restart deploy/grafana
kubectl -n monitoring rollout status deploy/grafana
kubectl -n monitoring logs deploy/grafana | grep -i -E 'provisioning|alert'
```

Then open Grafana:

- Dashboard **Node Disk Budget & Media Quota** renders root-FS used/free.
 - Alerting -> Alert rules -> folder **Node Disk** contains the four rules:
  `node-root-disk-warning`, `node-root-disk-critical`,
  `fleet-board-media-warning`, `fleet-board-media-critical`.
- Media rules/panels show **No data** until the fleet-board producer ships
  `fleet_board_media_*`.

## Tunables

| Variable | Default | Meaning |
| --- | --- | --- |
| `JOURNAL_MAX_SIZE` | `200M` | journald vacuum target |
| `CACHE_MAX_AGE_DAYS` | `14` | minimum age of cache files to remove |
| `EXTRA_CACHE_DIRS` | empty | colon-separated extra cache dirs; must be under `~/.cache` |
| `ORCA_WORKSPACES_DIR` | `~/orca/workspaces` | read-only workspace report root |

## Validation performed in this repository

```bash
bash -n scripts/node-disk-cleanup.sh
bash -n scripts/tests/test-node-disk-cleanup.sh
bash scripts/tests/test-node-disk-cleanup.sh
python3 -c 'import json,yaml; ...'   # YAML + embedded dashboard JSON parse
kubectl kustomize cluster-tools/grafana   # when kustomize is available
```

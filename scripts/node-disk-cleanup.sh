#!/usr/bin/env bash
#
# node-disk-cleanup.sh - audit-first disk reclamation for a single k3s node.
#
# Default is a read-only report (dry-run). Nothing is deleted unless --apply is
# passed. Even with --apply, the tool only touches the explicit allowlist below:
#
#   1. stale files inside regenerable build caches under ~/.cache
#   2. container images that are NOT referenced by any running/stopped container
#      and NOT referenced by any pod/workload template (pods, deployments,
#      statefulsets, daemonsets, replicasets, cronjobs, jobs) on the cluster
#   3. archived journald entries above JOURNAL_MAX_SIZE (default 200M)
#
# HARD SAFETY INVARIANT - this tool never deletes:
#   * Orca session transcripts, bot memory, or any Orca state
#   * git repositories / worktrees (dirty, clean, pushed, or unpushed)
#   * local-path PV data (/var/lib/rancher/k3s/storage) or application databases
#   * anything outside the allowlist above, even if an env var points at it
#
# If the image-reference audit cannot complete, NO images are removed.
#
# Usage:
#   scripts/node-disk-cleanup.sh [--dry-run|--apply]
#
# Environment (all optional):
#   JOURNAL_MAX_SIZE=200M       journald vacuum target
#   CACHE_MAX_AGE_DAYS=14       only cache files older than this are removed
#   EXTRA_CACHE_DIRS=a:b        extra cache dirs; under ~/.cache, never orca state
#   K3S_BIN=k3s                 k3s executable
#   PYTHON_BIN=python3          interpreter used to diff image references
#   ORCA_WORKSPACES_DIR=...     read-only Orca workspace report root
#
set -Eeuo pipefail
IFS=$'\n\t'
export LC_ALL=C
umask 077

MODE="dry-run"
JOURNAL_MAX_SIZE="${JOURNAL_MAX_SIZE:-200M}"
CACHE_MAX_AGE_DAYS="${CACHE_MAX_AGE_DAYS:-14}"
K3S_BIN="${K3S_BIN:-k3s}"
PYTHON_BIN="${PYTHON_BIN:-python3}"
ORCA_WORKSPACES_DIR="${ORCA_WORKSPACES_DIR:-}"
K3S_STORAGE_DIR="${K3S_STORAGE_DIR:-/var/lib/rancher/k3s/storage}"
CONTAINERD_DIR="${CONTAINERD_DIR:-/var/lib/rancher/k3s/agent/containerd}"

say() { printf '%s\n' "$*"; }
warn() { printf 'WARN: %s\n' "$*" >&2; }
die() { printf 'ERROR: %s\n' "$*" >&2; exit 2; }
section() { printf '\n== %s ==\n' "$*"; }

# Temp dir for the image audit; created 0700 thanks to the global umask and
# removed by one EXIT trap that never relies on a function-local variable.
IMAGE_TMP=""
cleanup_image_tmp() {
  [[ -n "$IMAGE_TMP" ]] || return 0
  rm -rf -- "$IMAGE_TMP" || true
  return 0
}
trap cleanup_image_tmp EXIT

usage() {
  sed -n '2,40p' "$0" | sed 's/^# \{0,1\}//'
}

is_root() { [[ ${EUID:-$(id -u)} -eq 0 ]]; }

human_bytes() {
  local bytes="${1:-0}"
  awk -v b="$bytes" 'BEGIN {
    split("B KiB MiB GiB TiB", unit, " ")
    i = 1
    while (b >= 1024 && i < 5) { b /= 1024; i++ }
    if (i == 1) printf "%d%s", b, unit[i]
    else printf "%.1f%s", b, unit[i]
  }'
}

while (($#)); do
  case "$1" in
    --dry-run) MODE="dry-run" ;;
    --apply) MODE="apply" ;;
    -h|--help) usage; exit 0 ;;
    *) die "unknown argument: $1 (see --help)" ;;
  esac
  shift
done

[[ "$JOURNAL_MAX_SIZE" =~ ^[0-9]+[KMGTP]?$ ]] \
  || die "JOURNAL_MAX_SIZE must look like 200M, 1G, or 1048576 (got: $JOURNAL_MAX_SIZE)"
[[ "$CACHE_MAX_AGE_DAYS" =~ ^[0-9]+$ ]] \
  || die "CACHE_MAX_AGE_DAYS must be a non-negative integer"

# Under sudo, audit the invoking user's home so caches/workspaces are reported
# and cleaned in one pass. File deletion as root does not change directory
# ownership, and only regular cache files are removed.
AUDIT_HOME="$HOME"
if is_root && [[ -n "${SUDO_USER:-}" && "${SUDO_USER}" != "root" ]]; then
  SUDO_HOME="$(getent passwd "$SUDO_USER" 2>/dev/null | cut -d: -f6 || true)"
  [[ -n "$SUDO_HOME" ]] && AUDIT_HOME="$SUDO_HOME"
fi
AUDIT_HOME="$(realpath -m -- "$AUDIT_HOME")"
CACHE_ROOT="$AUDIT_HOME/.cache"
ORCA_WORKSPACES_DIR="${ORCA_WORKSPACES_DIR:-$AUDIT_HOME/orca/workspaces}"

DEFAULT_CACHE_DIRS=(
  "$CACHE_ROOT/go-build"
  "$CACHE_ROOT/pip"
  "$CACHE_ROOT/uv"
  "$CACHE_ROOT/node-gyp"
  "$CACHE_ROOT/buildx"
)

# Prune expressions for stale-cache scans: even inside an allowlisted cache dir,
# never descend into git metadata or session/transcript/memory directories.
PROTECTED_FIND_EXPR=(
  -path '*/.git' -o -path '*/.git/*'
  -o -path '*/sessions' -o -path '*/sessions/*'
  -o -path '*/transcripts' -o -path '*/transcripts/*'
  -o -path '*/memory' -o -path '*/memory/*'
  -o -name 'bot-memory'
)

PROTECTED_TREES=(
  "$AUDIT_HOME/orca"
  "$AUDIT_HOME/.orca"
  "$AUDIT_HOME/.config"
  "$AUDIT_HOME/.local/share"
  "$AUDIT_HOME/.ssh"
  "$AUDIT_HOME/.gnupg"
  "$AUDIT_HOME/codes"
  "$AUDIT_HOME/repos"
  "$AUDIT_HOME/workspaces"
  "$K3S_STORAGE_DIR"
  "$CONTAINERD_DIR"
)

# Return the canonical path on stdout, or non-zero if the path may never be
# deleted. Deletion is restricted to ~/.cache; everything else is refused even
# when supplied explicitly via EXTRA_CACHE_DIRS.
cache_dir_allowed() {
  local path="$1" real component
  local -a components=()
  [[ -n "$path" && "$path" == /* ]] || return 1
  real="$(realpath -m -- "$path" 2>/dev/null)" || return 1
  [[ "$real" == "$CACHE_ROOT/"* ]] || return 1
  [[ ! -L "$path" ]] || return 1
  case "$real" in
    */.git|*/.git/*|*/sessions|*/sessions/*|*/transcripts|*/transcripts/*|*/memory|*/memory/*|*bot-memory*|*/.ssh/*|*/.gnupg/*)
      return 1 ;;
  esac
  # No path component may be Orca state: EXTRA_CACHE_DIRS must not be able to
  # smuggle ~/.cache/orca (or any */orca/* tree) past the audit-before-purge gate.
  IFS='/' read -r -a components <<< "$real"
  for component in "${components[@]}"; do
    case "${component,,}" in
      orca|.orca) return 1 ;;
    esac
  done
  local protected
  for protected in "${PROTECTED_TREES[@]}"; do
    [[ -n "$protected" ]] || continue
    case "$real" in
      "$protected"|"$protected"/*) return 1 ;;
    esac
  done
  printf '%s\n' "$real"
}

CACHE_DIRS=()
for dir in "${DEFAULT_CACHE_DIRS[@]}"; do
  [[ -d "$dir" ]] || continue
  if real="$(cache_dir_allowed "$dir")"; then
    CACHE_DIRS+=("$real")
  else
    warn "refusing unsafe default cache path: $dir"
  fi
done

if [[ -n "${EXTRA_CACHE_DIRS:-}" ]]; then
  IFS=':' read -r -a extra_dirs <<< "$EXTRA_CACHE_DIRS"
  for dir in "${extra_dirs[@]}"; do
    [[ -n "$dir" ]] || continue
    if ! real="$(cache_dir_allowed "$dir")"; then
      die "refusing unsafe EXTRA_CACHE_DIRS entry '$dir' (only paths under $CACHE_ROOT are deletable)"
    fi
    [[ -d "$real" ]] && CACHE_DIRS+=("$real")
  done
fi

stale_stats() {
  local dir="$1"
  find "$dir" -xdev \( "${PROTECTED_FIND_EXPR[@]}" \) -prune -o \
    -type f -mtime +"$CACHE_MAX_AGE_DAYS" -printf '%s\n' 2>/dev/null \
    | awk '{n++; b += $1} END {printf "%d %d\n", n + 0, b + 0}'
}

report_path() {
  local label="$1" path="$2" size
  if [[ ! -e "$path" ]]; then
    say "$label: not present ($path)"
    return 0
  fi
  if [[ ! -r "$path" ]]; then
    say "$label: unreadable without elevated privileges ($path)"
    return 0
  fi
  size="$(du -shx -- "$path" 2>/dev/null | cut -f1 || true)"
  say "$label: ${size:-unknown} ($path)"
}

report_top_children() {
  local label="$1" path="$2" limit="${3:-10}"
  [[ -d "$path" && -r "$path" ]] || return 0
  say "$label (top $limit):"
  du -x -h --max-depth=1 -- "$path" 2>/dev/null \
    | sort -h \
    | tail -n "$((limit + 1))" \
    | sed 's/^/  /' || true
}

LOOPBACK_REPORT_ONLY_MARKER="never deleted by this tool"

report_git_workspaces() {
  local root="$1" checked=0 gitpath ws branch dirty unpushed
  [[ -d "$root" && -r "$root" ]] || return 0
  if ! command -v git >/dev/null 2>&1; then
    say "git not installed; skipping workspace repository audit"
    return 0
  fi
  say "Git safety audit ($LOOPBACK_REPORT_ONLY_MARKER):"
  while IFS= read -r gitpath; do
    checked=$((checked + 1))
    if ((checked > 50)); then
      say "  ... truncated at 50 worktrees"
      break
    fi
    ws="${gitpath%/.git}"
    branch="$(git -C "$ws" rev-parse --abbrev-ref HEAD 2>/dev/null || printf 'unknown')"
    dirty="$(git -C "$ws" status --porcelain 2>/dev/null | wc -l | tr -d ' ')"
    unpushed="$(git -C "$ws" rev-list --count '@{u}..HEAD' 2>/dev/null || printf '?')"
    say "  $ws branch=$branch dirty=$dirty unpushed=$unpushed"
  done < <(find "$root" -mindepth 2 -maxdepth 3 -name .git \( -type d -o -type f \) 2>/dev/null | sort)
}

report_root_filesystem() {
  section "Root filesystem"
  if df -Pk / >/dev/null 2>&1; then
    df -Pk / | awk 'NR == 2 {
      printf "filesystem: %s\nmountpoint: %s\ntotal: %.1f GiB\nused: %.1f GiB\navailable: %.1f GiB\nused_pct: %s\n",
        $1, $6, $2 / 1048576, $3 / 1048576, $4 / 1048576, $5
    }'
  else
    warn "df is unavailable; cannot report root filesystem usage"
  fi
}

report_storage() {
  section "Disk consumers (read-only)"
  report_path "k3s local-path PV data" "$K3S_STORAGE_DIR"
  report_top_children "  largest PV directories" "$K3S_STORAGE_DIR" 10
  report_path "containerd image/content store" "$CONTAINERD_DIR"
  report_path "Orca workspaces" "$ORCA_WORKSPACES_DIR"
  report_top_children "  largest Orca workspace projects" "$ORCA_WORKSPACES_DIR" 10
  report_git_workspaces "$ORCA_WORKSPACES_DIR"
  if [[ -e "$AUDIT_HOME/.orca" ]]; then
    report_path "Orca state (sessions/transcripts/bot memory - NEVER deleted)" "$AUDIT_HOME/.orca"
  fi
}

cleanup_caches() {
  section "Regenerable build caches (stale files older than ${CACHE_MAX_AGE_DAYS}d)"
  if ((${#CACHE_DIRS[@]} == 0)); then
    say "No cache directories found under $CACHE_ROOT; nothing to do."
    return 0
  fi

  local dir n b after_n after_b total_b=0
  for dir in "${CACHE_DIRS[@]}"; do
    [[ -d "$dir" ]] || continue
    IFS=' ' read -r n b < <(stale_stats "$dir")
    if [[ "$MODE" == "dry-run" ]]; then
      if ((n > 0)); then
        say "  $dir: $n stale file(s), $(human_bytes "$b") -> would remove"
      else
        say "  $dir: no stale files"
      fi
      continue
    fi
    say "  $dir: $n stale file(s), $(human_bytes "$b")"
    if ((n > 0)); then
      find "$dir" -xdev \( "${PROTECTED_FIND_EXPR[@]}" \) -prune -o \
        -type f -mtime +"$CACHE_MAX_AGE_DAYS" -exec rm -f -- {} + 2>/dev/null \
        || warn "some files under $dir could not be removed (permissions?)"
      find "$dir" -xdev -mindepth 1 -type d -empty \
        -not -path '*/.git' -not -path '*/.git/*' \
        -not -path '*/sessions*' -not -path '*/transcripts*' \
        -not -path '*/memory*' -not -name 'bot-memory' \
        -exec rmdir --ignore-fail-on-non-empty -- {} + 2>/dev/null || true
    fi
    IFS=' ' read -r after_n after_b < <(stale_stats "$dir")
    total_b=$((total_b + b - after_b))
    say "    remaining: $after_n stale file(s), $(human_bytes "$after_b")"
  done
  if [[ "$MODE" == "apply" ]]; then
    say "  reclaimed: $(human_bytes "$total_b")"
  fi
}

cleanup_journal() {
  section "journald"
  if ! command -v journalctl >/dev/null 2>&1; then
    say "journalctl not found; skipping."
    return 0
  fi
  say "current usage: $(journalctl --disk-usage 2>/dev/null || printf 'unavailable without privileges')"
  say "retention cap: $JOURNAL_MAX_SIZE"
  if [[ "$MODE" == "dry-run" ]]; then
    say "would run: journalctl --vacuum-size=$JOURNAL_MAX_SIZE (requires root)"
    return 0
  fi
  if ! is_root; then
    say "SKIP: journal vacuum requires root; re-run with sudo."
    return 0
  fi
  journalctl --vacuum-size="$JOURNAL_MAX_SIZE" || warn "journalctl vacuum failed"
  say "after: $(journalctl --disk-usage 2>/dev/null || printf 'unavailable')"
}

# Compute images that are not referenced by any container or workload template.
# Writes TSV rows: <image-id>, <size-bytes>, <refs> to $1.
audit_unused_images() {
  local out="$1" tmp="$2"
  if ! command -v "$PYTHON_BIN" >/dev/null 2>&1; then
    warn "$PYTHON_BIN not found; cannot audit image references safely"
    return 1
  fi
  "$PYTHON_BIN" - "$tmp/images.json" "$tmp/containers.json" "$tmp/workloads.json" > "$out" <<'PY'
import json
import sys

def load(path):
    with open(path, "r", encoding="utf-8") as fh:
        return json.load(fh)

images = load(sys.argv[1]).get("images") or []
containers = load(sys.argv[2]).get("containers") or []
workloads = load(sys.argv[3]).get("items") or []

referenced = set()
REGISTRY_PREFIXES = ("docker.io/", "index.docker.io/", "registry-1.docker.io/")

def split_ref(value):
    """Split an image reference into (name, tag); tag is None when implicit."""
    base = value.split("@", 1)[0]
    slash = base.rfind("/")
    segment = base[slash + 1:]
    if ":" in segment:
        name, tag = segment.split(":", 1)
        return base[:slash + 1] + name, tag
    return base, None

def variants(value):
    """Image-name spellings that mean the same reference (registry/library/:latest)."""
    if not value:
        return set()
    value = str(value).strip()
    if not value:
        return set()
    out = {value}
    base = value.split("@", 1)[0]
    out.add(base)
    name, tag = split_ref(base)
    # An untagged reference means :latest, and :latest means the untagged name.
    if tag is None or tag == "latest":
        out.add(name)
        out.add(name + ":latest")
    for prefix in REGISTRY_PREFIXES:
        if name.startswith(prefix):
            stripped = name[len(prefix):]
            out.update(name_spellings(stripped, tag))
            if stripped.startswith("library/"):
                out.update(name_spellings(stripped[len("library/"):], tag))
    if name.startswith("library/"):
        out.update(name_spellings(name[len("library/"):], tag))
    return out

def name_spellings(name, tag):
    """Bare, tagged, and :latest spellings for one normalized repository name."""
    spellings = {name}
    if tag is None or tag == "latest":
        spellings.add(name + ":latest")
    if tag is not None:
        spellings.add(name + ":" + tag)
    return spellings

def add_ref(value):
    referenced.update(variants(value))

def walk(node):
    if isinstance(node, dict):
        for key, value in node.items():
            if key in ("containers", "initContainers", "ephemeralContainers") and isinstance(value, list):
                for container in value:
                    if isinstance(container, dict):
                        add_ref(container.get("image"))
            walk(value)
    elif isinstance(node, list):
        for item in node:
            walk(item)

for container in containers:
    add_ref(container.get("imageRef"))
    image = container.get("image") or {}
    if isinstance(image, dict):
        add_ref(image.get("image"))

walk(workloads)

for image in images:
    image_id = str(image.get("id") or "")
    refs = [str(ref) for ref in (image.get("repoTags") or []) + (image.get("repoDigests") or []) if ref]
    size = int(image.get("size") or 0)
    protected = bool(image.get("pinned")) or any("pause" in ref for ref in refs)
    if not protected:
        if image_id and image_id in referenced:
            protected = True
        elif any(variants(ref) & referenced for ref in refs):
            protected = True
    if protected:
        continue
    print("%s\t%d\t%s" % (image_id, size, ",".join(refs) if refs else "<none>"))
PY
}

cleanup_images() {
  section "Container images (audit before purge)"
  if ! command -v "$K3S_BIN" >/dev/null 2>&1; then
    say "$K3S_BIN not found; skipping image audit."
    return 0
  fi
  if ! is_root; then
    say "SKIP: image audit requires root to read the containerd socket; re-run with sudo."
    return 0
  fi

  local tmp
  IMAGE_TMP="$(mktemp -d "${TMPDIR:-/tmp}/node-disk-cleanup.XXXXXX")"
  tmp="$IMAGE_TMP"

  if ! "$K3S_BIN" crictl images -o json >"$tmp/images.json" 2>"$tmp/images.err"; then
    warn "cannot list images (see below); no image will be removed"
    sed 's/^/  /' "$tmp/images.err" >&2 || true
    return 0
  fi
  if ! "$K3S_BIN" crictl ps -a -o json >"$tmp/containers.json" 2>"$tmp/containers.err"; then
    warn "cannot list containers; no image will be removed"
    sed 's/^/  /' "$tmp/containers.err" >&2 || true
    return 0
  fi
  if ! "$K3S_BIN" kubectl get \
      pods,deployments,statefulsets,daemonsets,replicasets,cronjobs,jobs \
      -A -o json --request-timeout=30s >"$tmp/workloads.json" 2>"$tmp/workloads.err"; then
    warn "cannot list configured workloads; no image will be removed"
    sed 's/^/  /' "$tmp/workloads.err" >&2 || true
    return 0
  fi

  if ! audit_unused_images "$tmp/unused.tsv" "$tmp"; then
    warn "image reference audit failed; no image will be removed"
    return 0
  fi

  local count=0 size=0 id refs removed=0 freed=0 total_size=0
  while IFS=$'\t' read -r id size refs; do
    [[ -n "$id" ]] || continue
    count=$((count + 1))
    total_size=$((total_size + size))
    if [[ "$MODE" == "dry-run" ]]; then
      say "  would remove $id ($(human_bytes "$size")) refs=$refs"
    else
      if "$K3S_BIN" crictl rmi "$id" >/dev/null 2>&1; then
        removed=$((removed + 1))
        freed=$((freed + size))
        say "  removed $id ($(human_bytes "$size")) refs=$refs"
      else
        warn "failed to remove image $id refs=$refs"
      fi
    fi
  done < "$tmp/unused.tsv"

  if ((count == 0)); then
    say "No unused images; nothing to remove."
  elif [[ "$MODE" == "dry-run" ]]; then
    say "Plan: $count unused image(s), $(human_bytes "$total_size")."
  fi
  if [[ "$MODE" == "apply" ]]; then
    say "Removed $removed image(s), reclaimed $(human_bytes "$freed")."
  fi
}

MODE_UPPER="$(printf '%s' "$MODE" | tr '[:lower:]' '[:upper:]')"
say "node-disk-cleanup mode=$MODE_UPPER audit_home=$AUDIT_HOME"
if [[ "$MODE" == "apply" ]]; then
  say "Deletion is limited to: stale ~/.cache files, unreferenced images, journald above $JOURNAL_MAX_SIZE."
  say "Never touched: Orca state, git worktrees, local-path PVs, application databases."
fi

report_root_filesystem
report_storage
cleanup_caches
cleanup_images
cleanup_journal

section "Summary"
if [[ "$MODE" == "dry-run" ]]; then
  say "No changes were made. Review the report, then re-run with --apply."
  say "Use the unprivileged run for cache cleanup and a sudo run for image/journal cleanup."
else
  say "Cleanup finished. Safety invariant held: Orca state, git worktrees, and PVC data were not touched."
fi

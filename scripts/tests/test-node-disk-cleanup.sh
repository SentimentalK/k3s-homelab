#!/usr/bin/env bash
#
# Tests for scripts/node-disk-cleanup.sh.
#
# Runs unprivileged only: a root run would vacuum the real journald. Every
# filesystem action is confined to a throwaway HOME under a temp directory.
#
# Usage: bash scripts/tests/test-node-disk-cleanup.sh
#
set -Eeuo pipefail
IFS=$'\n\t'
export LC_ALL=C

if [[ ${EUID:-$(id -u)} -eq 0 ]]; then
  echo "SKIP: run this test as an unprivileged user; root would vacuum real journals" >&2
  exit 0
fi

ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/../.." && pwd)"
SCRIPT="$ROOT/scripts/node-disk-cleanup.sh"
WORK="$(mktemp -d "${TMPDIR:-/tmp}/node-disk-cleanup-test.XXXXXX")"
trap 'rm -rf -- "$WORK"' EXIT

passed=0

pass() { passed=$((passed + 1)); printf 'ok %d - %s\n' "$passed" "$1"; }
fail() { printf 'not ok - %s\n' "$1" >&2; exit 1; }
assert_contains() { grep -Fq -- "$2" "$1" || fail "$3 (missing: $2)"; }
assert_absent() { ! grep -Fq -- "$2" "$1" || fail "$3 (unexpected: $2)"; }

make_home() {
  local home="$1"
  rm -rf -- "$home"
  mkdir -p "$home/.cache/go-build" "$home/.cache/pip" "$home/keep"
  printf 'stale' > "$home/.cache/go-build/old.o"
  touch -d '40 days ago' "$home/.cache/go-build/old.o"
  printf 'fresh' > "$home/.cache/go-build/new.o"
  printf 'do-not-delete' > "$home/keep/precious.txt"
  mkdir -p "$home/.cache/go-build/.git" "$home/.cache/go-build/sessions"
  printf 'git-data' > "$home/.cache/go-build/.git/config"
  printf 'session-data' > "$home/.cache/go-build/sessions/transcript.json"
  touch -d '40 days ago' "$home/.cache/go-build/.git/config" "$home/.cache/go-build/sessions/transcript.json"
}

# 1. Dry-run is the default and leaves the filesystem untouched.
HOME1="$WORK/home1"
make_home "$HOME1"
HOME="$HOME1" ORCA_WORKSPACES_DIR="$HOME1/orca/workspaces" \
  bash "$SCRIPT" > "$WORK/dry.out" 2> "$WORK/dry.err"
[[ -f "$HOME1/.cache/go-build/old.o" ]] || fail "dry-run removed a stale file"
assert_contains "$WORK/dry.out" "mode=DRY-RUN" "dry-run reports its mode"
assert_contains "$WORK/dry.out" "would remove" "dry-run prints a plan"
assert_contains "$WORK/dry.out" "No changes were made" "dry-run summary"
pass "default dry-run makes no changes"

# 2. --apply removes only stale cache files, keeps fresh ones and unrelated dirs.
HOME="$HOME1" ORCA_WORKSPACES_DIR="$HOME1/orca/workspaces" \
  bash "$SCRIPT" --apply > "$WORK/apply.out" 2> "$WORK/apply.err"
[[ ! -e "$HOME1/.cache/go-build/old.o" ]] || fail "--apply left a stale cache file"
[[ -f "$HOME1/.cache/go-build/new.o" ]] || fail "--apply removed a fresh cache file"
[[ -f "$HOME1/keep/precious.txt" ]] || fail "--apply touched a path outside ~/.cache"
[[ -f "$HOME1/.cache/go-build/.git/config" ]] || fail "--apply descended into .git inside a cache dir"
[[ -f "$HOME1/.cache/go-build/sessions/transcript.json" ]] || fail "--apply deleted session data inside a cache dir"
[[ -f "$HOME1/.cache/go-build/old.o" ]] && fail "--apply left old.o in the fixture"
assert_contains "$WORK/apply.out" "reclaimed: 5B" "apply reports reclaimed bytes"
pass "--apply is limited to stale ~/.cache files and never enters .git/sessions"

# 3. Unsafe explicit paths are refused before anything is touched.
HOME2="$WORK/home2"
make_home "$HOME2"
set +e
HOME="$HOME2" EXTRA_CACHE_DIRS="$HOME2/keep" \
  bash "$SCRIPT" --apply > "$WORK/unsafe.out" 2>&1
status=$?
set -e
[[ "$status" -eq 2 ]] || fail "unsafe path should exit 2, got $status"
assert_contains "$WORK/unsafe.out" "refusing unsafe EXTRA_CACHE_DIRS" "unsafe path rejected"
[[ -f "$HOME2/keep/precious.txt" ]] || fail "unsafe path was deleted"
[[ -f "$HOME2/.cache/go-build/old.o" ]] || fail "refusal should happen before cleanup"
pass "unsafe paths are rejected before any deletion"

# 3b. Orca state under ~/.cache is refused even though it passes the ~/.cache check.
HOME3="$WORK/home3"
make_home "$HOME3"
mkdir -p "$HOME3/.cache/orca/item"
printf 'orphan-state' > "$HOME3/.cache/orca/item/state.bin"
touch -d '40 days ago' "$HOME3/.cache/orca/item/state.bin"
set +e
HOME="$HOME3" EXTRA_CACHE_DIRS="$HOME3/.cache/orca/item" \
  bash "$SCRIPT" --apply > "$WORK/orca.out" 2>&1
status=$?
set -e
[[ "$status" -eq 2 ]] || fail "orca cache dir should exit 2, got $status"
assert_contains "$WORK/orca.out" "refusing unsafe EXTRA_CACHE_DIRS" "orca cache dir rejected"
[[ -f "$HOME3/.cache/orca/item/state.bin" ]] || fail "orca state under ~/.cache was deleted"
[[ -f "$HOME3/.cache/go-build/old.o" ]] || fail "orca refusal should happen before cleanup"
pass "orca paths are rejected as EXTRA_CACHE_DIRS"

# 4. Image audit protects images referenced by running containers AND workloads,
#    while removing untagged, unreferenced leftovers. Pause images are protected.
FIX="$WORK/fixtures"
mkdir -p "$FIX"
cat > "$FIX/images.json" <<'EOF'
{"images":[
 {"id":"sha256:aaa","repoTags":["fleet-dashboard:arm64"],"repoDigests":[],"size":1000},
 {"id":"sha256:bbb","repoTags":["nginx:1.25"],"repoDigests":[],"size":2000},
 {"id":"sha256:ccc","repoTags":[],"repoDigests":[],"size":3000},
 {"id":"sha256:ddd","repoTags":["rancher/mirrored-pause:3.6"],"repoDigests":[],"size":400},
 {"id":"sha256:eee","repoTags":["docker.io/library/busybox:1.36"],"repoDigests":[],"size":500},
 {"id":"sha256:fff","repoTags":["redis:latest"],"repoDigests":[],"size":600},
 {"id":"sha256:ggg","repoTags":["alpine"],"repoDigests":[],"size":700}
]}
EOF
cat > "$FIX/containers.json" <<'EOF'
{"containers":[{"id":"c1","imageRef":"sha256:bbb","image":{"image":"nginx:1.25"}}]}
EOF
cat > "$FIX/workloads.json" <<'EOF'
{"items":[
 {"kind":"Deployment","spec":{"template":{"spec":{"containers":[{"name":"fd","image":"fleet-dashboard:arm64"}]}}}},
 {"kind":"CronJob","spec":{"jobTemplate":{"spec":{"template":{"spec":{"containers":[{"name":"job","image":"busybox:1.36"}]}}}}}},
 {"kind":"ReplicaSet","metadata":{"name":"cache-rs"},"spec":{"template":{"spec":{"containers":[
   {"name":"cache","image":"redis"},
   {"name":"edge","image":"alpine:latest"}
 ]}}}}
]}
EOF
awk '/<<'"'"'PY'"'"'/{f=1;next} /^PY$/{f=0} f' "$SCRIPT" > "$FIX/audit.py"
python3 "$FIX/audit.py" "$FIX/images.json" "$FIX/containers.json" "$FIX/workloads.json" > "$FIX/plan.tsv"
grep -Fq 'sha256:ccc' "$FIX/plan.tsv" || fail "unreferenced untagged image should be a candidate"
grep -Fq 'sha256:aaa' "$FIX/plan.tsv" && fail "workload-referenced image was not protected"
grep -Fq 'sha256:bbb' "$FIX/plan.tsv" && fail "running-container image was not protected"
grep -Fq 'sha256:ddd' "$FIX/plan.tsv" && fail "pause image was not protected"
grep -Fq 'sha256:eee' "$FIX/plan.tsv" && fail "registry-prefixed workload image was not protected"
grep -Fq 'sha256:fff' "$FIX/plan.tsv" && fail "workload image redis did not protect redis:latest"
grep -Fq 'sha256:ggg' "$FIX/plan.tsv" && fail "untagged image alpine was not protected against alpine:latest"
pass "image audit protects referenced, :latest, and pause images"

# 5. Help exits 0 and describes the --apply gate.
bash "$SCRIPT" --help > "$WORK/help.out" 2>&1
assert_contains "$WORK/help.out" "--apply" "help documents --apply"
pass "help is available"

printf '1..%d\n' "$passed"

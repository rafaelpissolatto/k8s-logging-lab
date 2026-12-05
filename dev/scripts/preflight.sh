#!/usr/bin/env bash
# Checks that the Docker host can run the lab before `make setup` builds on
# it. kind's three nodes, kube-prometheus-stack, Loki (simple scalable),
# MinIO, Grafana and the logging pipeline all share one Linux kernel: WSL's,
# or the VM behind Docker on macOS (Colima, Docker Desktop). Too little of it
# fails late and obscurely:
#
#   - Memory: the API server stops answering ("TLS handshake timeout"), and
#     Helm installs waiting on it time out.
#   - inotify: Fluent Bit's tail input watches every container log file on
#     its node and fails with "Too many open files" when the limits are low.
#
# Fails with a fix for each problem found. Thresholds can be overridden with
# MIN_DOCKER_MEM_GIB, MIN_INOTIFY_INSTANCES and MIN_INOTIFY_WATCHES; set
# SKIP_PREFLIGHT=1 to skip the checks altogether.
set -euo pipefail

MIN_MEM_GIB="${MIN_DOCKER_MEM_GIB:-8}"
MIN_CPUS="${MIN_DOCKER_CPUS:-4}"
MIN_INSTANCES="${MIN_INOTIFY_INSTANCES:-512}"
MIN_WATCHES="${MIN_INOTIFY_WATCHES:-524288}"
# Any small image with cat; only used to read the Docker host's /proc/sys.
PROBE_IMAGE="${PREFLIGHT_IMAGE:-alpine:3}"

if [[ "${SKIP_PREFLIGHT:-0}" == "1" ]]; then
  echo "preflight: skipped (SKIP_PREFLIGHT=1)"
  exit 0
fi

fail=0
err()  { echo "preflight: ERROR: $*" >&2; fail=1; }
warn() { echo "preflight: warning: $*" >&2; }

if ! docker info >/dev/null 2>&1; then
  echo "preflight: ERROR: cannot reach Docker. Is it running (e.g. \`colima start\`)?" >&2
  exit 1
fi

# Where to tell the user to change things.
context=$(docker context show 2>/dev/null || echo default)
os=$(docker info --format '{{.OperatingSystem}}' 2>/dev/null || true)
case "$context:$os" in
  colima*)
    profile=${context#colima}; profile=${profile#-}; profile=${profile:-default}
    fix_mem="colima stop${profile:+ -p $profile} && colima start${profile:+ -p $profile} --cpu 6 --memory 12  (then \`make clean setup\`)"
    fix_sysctl="colima ssh${profile:+ -p $profile} -- sudo sysctl -w fs.inotify.max_user_instances=8192 fs.inotify.max_user_watches=1048576  (to keep it, see README: macOS / Colima)"
    ;;
  *"Docker Desktop"*)
    fix_mem="raise Docker Desktop > Settings > Resources > Memory, then \`make clean setup\`"
    fix_sysctl="docker run --rm --privileged alpine:3 sysctl -w fs.inotify.max_user_instances=8192 fs.inotify.max_user_watches=1048576  (resets when Docker Desktop restarts)"
    ;;
  *)
    fix_mem="give the Docker host more memory (WSL: memory= in %UserProfile%\\.wslconfig, then \`wsl --shutdown\`)"
    fix_sysctl="sudo sysctl -w fs.inotify.max_user_instances=8192 fs.inotify.max_user_watches=1048576  (persist it in /etc/sysctl.d/)"
    ;;
esac

# Memory and CPUs, as the Docker host sees them.
mem_bytes=$(docker info --format '{{.MemTotal}}')
cpus=$(docker info --format '{{.NCPU}}')
# MemTotal is what the kernel reports, a little under the configured size
# (an 8 GiB VM shows ~7.7 GiB), so allow 10% slack.
min_bytes=$(( MIN_MEM_GIB * 1024 * 1024 * 1024 * 9 / 10 ))
mem_gib=$(awk -v b="$mem_bytes" 'BEGIN { printf "%.1f", b / 1024 / 1024 / 1024 }')
if (( mem_bytes < min_bytes )); then
  err "Docker has ${mem_gib} GiB of memory; the lab needs at least ${MIN_MEM_GIB} GiB. Fix: $fix_mem"
fi
if (( cpus < MIN_CPUS )); then
  warn "Docker has ${cpus} CPUs; ${MIN_CPUS}+ recommended, or Helm installs may time out."
fi

# inotify limits are per kernel, so all kind nodes share them. Read them from
# the Docker host, which isn't this machine on macOS.
if sysctls=$(docker run --rm --network none "$PROBE_IMAGE" \
    cat /proc/sys/fs/inotify/max_user_instances /proc/sys/fs/inotify/max_user_watches 2>/dev/null); then
  instances=$(echo "$sysctls" | sed -n 1p)
  watches=$(echo "$sysctls" | sed -n 2p)
  if (( instances < MIN_INSTANCES )); then
    err "fs.inotify.max_user_instances is ${instances} on the Docker host; need ${MIN_INSTANCES}+. Fix: $fix_sysctl"
  fi
  if (( watches < MIN_WATCHES )); then
    err "fs.inotify.max_user_watches is ${watches} on the Docker host; need ${MIN_WATCHES}+. Fix: $fix_sysctl"
  fi
else
  warn "could not read inotify limits (docker run $PROBE_IMAGE failed); skipping that check."
fi

if (( fail )); then
  echo "preflight: failed. Fix the above, or set SKIP_PREFLIGHT=1 to go ahead anyway." >&2
  exit 1
fi
echo "preflight: ok (Docker: ${mem_gib} GiB, ${cpus} CPUs; inotify instances=${instances:-?}, watches=${watches:-?})"

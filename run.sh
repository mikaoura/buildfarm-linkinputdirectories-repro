#!/usr/bin/env bash
# Run the linkInputDirectories repro against a local BuildFarm.
#
#   ./run.sh up    — start the BuildFarm stack on 127.0.0.1:8980
#   ./run.sh demo  — run the bug demonstration end to end (assumes `up`
#                    has been run and the bazel client is on PATH)
#   ./run.sh down  — stop and wipe volumes
#
# On full-root Docker hosts (most Linux), `./run.sh up && bazel build
# //:probe_resources` is enough on its own — the action's writes
# silently land in the shared CAS inode and the contamination shows in
# the consumer's listing.
#
# On rootless Docker (Colima default, Docker Desktop with userns-remap,
# rootless Podman, etc.) the action's container-root uid lacks
# CAP_DAC_OVERRIDE against the mode-555 cached dir and the action
# fails fast with "Permission denied" instead. `./run.sh demo`
# triggers the cache-dir creation, world-writables it via
# `docker exec`, and reruns — landing on the same silent-corruption
# state that real-root would produce on its own.
#
# Alternative if you'd rather match production behavior without the
# workaround: `colima stop && colima start --rootful` (one-time).

set -euo pipefail
HERE="$(cd "$(dirname "$0")" && pwd)"
cd "$HERE/buildfarm"

EMPTY_DIR_DIGEST=e3b0c44298fc1c149afbf4c8996fb92427ae41e4649b934ca495991b7852b855

bazel_build() {
  bazel build //:probe_resources \
    --remote_executor=grpc://127.0.0.1:8980 \
    --remote_cache=grpc://127.0.0.1:8980 \
    --noremote_accept_cached \
    --remote_retries=10 \
    --remote_timeout=60 "$@"
}

wait_for_cache_dir() {
  for i in $(seq 1 30); do
    if docker exec bf-link-repro-worker-1 test -d "/tmp/worker/cache/${EMPTY_DIR_DIGEST}_dir"; then
      return 0
    fi
    sleep 1
  done
  return 1
}

case "${1:-}" in
  up)
    docker compose up -d
    # Wait for worker registration with Redis (the "no available
    # workers" race takes ~5–10s after `up`).
    until docker logs bf-link-repro-worker-1 2>&1 | grep -q 'Prometheus HTTP Server'; do sleep 1; done
    sleep 5
    echo
    echo "BuildFarm up on grpc://127.0.0.1:8980 with linkInputDirectories: true"
    echo "and the upstream-default linkedInputDirectories pattern."
    echo
    echo "Run the demo:"
    echo "  $0 demo"
    ;;
  demo)
    cd "$HERE"
    echo "==> 1. First build attempt (triggers cache-dir creation):"
    set +e
    bazel_build 2>&1 | tail -15
    rc=$?
    set -e
    if [ "$rc" -ne 0 ]; then
      echo
      echo "==> 2. Build failed (expected on rootless Docker). Waiting for the"
      echo "       worker to materialize the cache entry, then chmod-ing it to 0777."
      if ! wait_for_cache_dir; then
        echo "       Timed out waiting for ${EMPTY_DIR_DIGEST}_dir to appear." >&2
        echo "       Try \`./run.sh down && ./run.sh up && ./run.sh demo\` again." >&2
        exit 1
      fi
      docker exec bf-link-repro-worker-1 chmod 777 "/tmp/worker/cache/${EMPTY_DIR_DIGEST}_dir"
      echo
      echo "==> 3. Re-running build with writable shared cache inode:"
      bazel_build 2>&1 | tail -10
    fi
    echo
    echo "==> 4. Probe listing (should show contamination if the bug fired):"
    cat bazel-bin/probe_resources.listing
    ;;
  down)
    docker compose down -v 2>/dev/null || true
    if [ -d ./volumes ]; then
      docker run --rm -v "$(pwd)/volumes":/v --platform linux/amd64 alpine \
        sh -c 'chmod -R u+w /v 2>/dev/null && rm -rf /v/*' 2>/dev/null || true
      rmdir ./volumes 2>/dev/null || true
    fi
    echo "Stack down, volumes wiped."
    ;;
  *)
    echo "Usage: $0 {up|demo|down}" >&2
    exit 2
    ;;
esac

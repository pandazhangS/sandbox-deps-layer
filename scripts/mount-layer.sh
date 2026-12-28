#!/usr/bin/env bash
# Node-side daemon: attach the fixed-size layer image through a read-only ext4
# filesystem and expose it on the host at /var/lib/sandbox-deps/mounts/current.
#
# Runs as a privileged container mounting /var/lib/sandbox-deps with
# mountPropagation: Bidirectional, so the mount appears in the host mount
# namespace and can be consumed by pods through hostPath.
set -uo pipefail

HOST_DIR=${HOST_DIR:-/host-deps}
IMAGE_NAME=${IMAGE_NAME:-layer.img}
MOUNT_REL=${MOUNT_REL:-mounts/current}
STATUS_DIR=${STATUS_DIR:-status}
CHECK_INTERVAL=${CHECK_INTERVAL:-10}
MOUNT_OPTIONS=${MOUNT_OPTIONS:-ro,nosuid,nodev,noatime}
ALLOWLIST_FILE=${ALLOWLIST_FILE:-}

IMAGE="$HOST_DIR/$IMAGE_NAME"
MOUNT_POINT="$HOST_DIR/$MOUNT_REL"
READY_FILE="$HOST_DIR/$STATUS_DIR/ready"
STATUS_FILE="$HOST_DIR/$STATUS_DIR/status.json"
EVENT_LOG="$HOST_DIR/$STATUS_DIR/events.log"

CURRENT_SHA=""
CURRENT_LOOP=""
CURRENT_MOUNTED=""

log() {
  local line
  line="$(date -u +%Y-%m-%dT%H:%M:%SZ) [sandbox-deps-layer] $*"
  echo "$line"
  mkdir -p "$HOST_DIR/$STATUS_DIR" 2>/dev/null || true
  echo "$line" >> "$EVENT_LOG" 2>/dev/null || true
}

write_status() {
  mkdir -p "$HOST_DIR/$STATUS_DIR" 2>/dev/null || true
  local state="$1" sha="${2:-}" loop="${3:-}" msg="${4:-}"
  cat > "$STATUS_FILE.tmp" <<EOF
{"state":"$state","image":"$IMAGE_NAME","sha256":"$sha","loop":"$loop","mount_point":"/var/lib/sandbox-deps/$MOUNT_REL","options":"$MOUNT_OPTIONS","message":"$msg","updated_at":"$(date -u +%Y-%m-%dT%H:%M:%SZ)"}
EOF
  mv "$STATUS_FILE.tmp" "$STATUS_FILE" 2>/dev/null || true
}

unmount_current() {
  rm -f "$READY_FILE"
  if mountpoint -q "$MOUNT_POINT" 2>/dev/null || grep -q " $MOUNT_POINT " /proc/self/mountinfo 2>/dev/null; then
    if ! umount "$MOUNT_POINT" 2>/dev/null; then
      log "unmount busy: $MOUNT_POINT"
      return 1
    fi
    log "unmounted $MOUNT_POINT"
  fi
  if [ -n "$CURRENT_LOOP" ]; then
    losetup -d "$CURRENT_LOOP" 2>/dev/null || true
    CURRENT_LOOP=""
  fi
  CURRENT_MOUNTED=""
  CURRENT_SHA=""
  return 0
}

cleanup() {
  log "shutting down (host mounts stay attached for existing pods)"
  exit 0
}
trap cleanup TERM INT

mkdir -p "$HOST_DIR/$STATUS_DIR" "$MOUNT_POINT" 2>/dev/null || true
# Adopt a mount that another daemon instance left attached on this host.
if [ -f "$READY_FILE" ] && mountpoint -q "$MOUNT_POINT" 2>/dev/null && [ -f "$MOUNT_POINT/.layer-ready" ]; then
  ADOPTED_SHA=$(cat "$READY_FILE" 2>/dev/null || true)
  ADOPTED_SRC=$(findmnt -n -o SOURCE --target "$MOUNT_POINT" 2>/dev/null || true)
  log "adopting existing mount at $MOUNT_POINT (source=$ADOPTED_SRC sha256=$ADOPTED_SHA)"
  CURRENT_MOUNTED=1
  CURRENT_SHA="$ADOPTED_SHA"
  if [ -b "$ADOPTED_SRC" ]; then CURRENT_LOOP="$ADOPTED_SRC"; fi
  write_status "ready" "$CURRENT_SHA" "$CURRENT_LOOP" "adopted existing mount"
fi

log "watching $IMAGE for $MOUNT_POINT (options: $MOUNT_OPTIONS)"
while true; do
  if [ ! -f "$IMAGE" ]; then
    if [ "$CURRENT_MOUNTED" = "1" ]; then
      unmount_current || { write_status "unmount-busy" "$CURRENT_SHA" "$CURRENT_LOOP" "image removed but mount busy"; sleep "$CHECK_INTERVAL"; continue; }
    fi
    write_status "waiting-for-image" "" "" "image file not found"
    sleep "$CHECK_INTERVAL"
    continue
  fi

  SHA=$(sha256sum "$IMAGE" 2>/dev/null | awk '{print $1}')
  if [ -z "$SHA" ]; then
    log "cannot read checksum for $IMAGE"
    sleep "$CHECK_INTERVAL"
    continue
  fi

  ALLOW_SHA=""
  if [ -n "$ALLOWLIST_FILE" ]; then
    # ConfigMap volume updates are symlink swaps; read the file content once.
    if [ -r "$ALLOWLIST_FILE" ]; then
      ALLOW_SHA=$(sha256sum "$ALLOWLIST_FILE" 2>/dev/null | awk '{print $1}')
    else
      if [ "$CURRENT_MOUNTED" = "1" ]; then
        unmount_current || { sleep "$CHECK_INTERVAL"; continue; }
      fi
      write_status "allowlist-missing" "$SHA" "" "allowlist file not readable: $ALLOWLIST_FILE"
      sleep "$CHECK_INTERVAL"
      continue
    fi
  fi

  if [ "$SHA" = "$CURRENT_SHA" ] && [ "$CURRENT_MOUNTED" = "1" ] && mountpoint -q "$MOUNT_POINT" 2>/dev/null \
     && [ -f "$MOUNT_POINT/.layer-ready" ] && [ -f "$READY_FILE" ] && [ "$(cat "$READY_FILE" 2>/dev/null)" = "$SHA" ]; then
    if [ -n "$ALLOW_SHA" ] && ! cmp -s "$ALLOWLIST_FILE" "$MOUNT_POINT/ALLOWLIST"; then
      log "allowlist changed ($ALLOW_SHA); remounting"
      if ! unmount_current; then
        write_status "unmount-busy" "$SHA" "$CURRENT_LOOP" "allowlist changed but mount busy"
        sleep "$CHECK_INTERVAL"
        continue
      fi
    else
      write_status "ready" "$SHA" "$CURRENT_LOOP" "up-to-date"
      sleep "$CHECK_INTERVAL"
      continue
    fi
  fi

  if [ "$CURRENT_MOUNTED" = "1" ] && [ "$SHA" != "$CURRENT_SHA" ]; then
    log "layer image changed (old=$CURRENT_SHA new=$SHA); remounting"
    if ! unmount_current; then
      write_status "unmount-busy" "$SHA" "$CURRENT_LOOP" "existing mount still referenced by pods"
      sleep "$CHECK_INTERVAL"
      continue
    fi
  fi

  rm -f "$READY_FILE"
  mkdir -p "$MOUNT_POINT"

  LOOP=""
  for attempt in 1 2 3; do
    candidate=$(losetup -f 2>/dev/null) || break
    # Container /dev is a tmpfs; only some loop nodes are pre-created. As a
    # privileged container we can create the node for the next free device.
    if [ ! -b "$candidate" ]; then
      mknod "$candidate" b 7 "${candidate#/dev/loop}" 2>/dev/null || true
    fi
    if [ -b "$candidate" ] && losetup --read-only "$candidate" "$IMAGE" 2>/dev/null; then
      LOOP="$candidate"
      break
    fi
    sleep 1
  done
  if [ -z "$LOOP" ]; then
    log "losetup failed for $IMAGE"
    write_status "losetup-failed" "$SHA" "" "losetup failed"
    sleep "$CHECK_INTERVAL"
    continue
  fi
  if ! mount -t ext4 -o "$MOUNT_OPTIONS" "$LOOP" "$MOUNT_POINT"; then
    log "mount failed for $LOOP"
    losetup -d "$LOOP" 2>/dev/null || true
    write_status "mount-failed" "$SHA" "$LOOP" "mount failed"
    sleep "$CHECK_INTERVAL"
    continue
  fi
  if [ ! -f "$MOUNT_POINT/.layer-ready" ] || [ ! -f "$MOUNT_POINT/manifest.json" ]; then
    log "layer marker/manifest missing after mount; rejecting"
    umount "$MOUNT_POINT" 2>/dev/null || true
    losetup -d "$LOOP" 2>/dev/null || true
    write_status "invalid-layer" "$SHA" "$LOOP" "marker or manifest missing"
    sleep "$CHECK_INTERVAL"
    continue
  fi
  if [ -n "$ALLOW_SHA" ]; then
    if [ ! -f "$MOUNT_POINT/ALLOWLIST" ] || ! cmp -s "$ALLOWLIST_FILE" "$MOUNT_POINT/ALLOWLIST"; then
      log "allowlist mismatch (expected sha=$ALLOW_SHA): layer not admitted"
      umount "$MOUNT_POINT" 2>/dev/null || true
      losetup -d "$LOOP" 2>/dev/null || true
      write_status "allowlist-mismatch" "$SHA" "$LOOP" "layer ALLOWLIST differs from node allowlist"
      sleep "$CHECK_INTERVAL"
      continue
    fi
  fi

  CURRENT_SHA="$SHA"
  CURRENT_LOOP="$LOOP"
  CURRENT_MOUNTED="1"
  echo "$SHA" > "$READY_FILE"
  write_status "ready" "$SHA" "$LOOP" "mounted"
  log "ready: $MOUNT_POINT on $LOOP (sha256=$SHA)"
  sleep "$CHECK_INTERVAL"
done

#!/usr/bin/env bash
# Build a fixed-size, read-only dependency layer image for sandbox nodes.
#
# The dependency allowlist (config/allowlist.txt) is the single source of truth
# for which package/version pairs are baked into the layer.
#
# Output (dist/):
#   layer.img             fixed-size ext4 image (the size limit)
#   layer.img.sha256      checksum consumed by the node daemon
#   layer.img.ext4info    block count / block size / free blocks
#   layer-tree/           same content that was baked into the image
#
# Requirements on the build host: bash, docker, python3 (or only docker; see README).
set -euo pipefail

ROOT_DIR=$(cd "$(dirname "$0")/.." && pwd)
ALLOWLIST_FILE=${ALLOWLIST_FILE:-"$ROOT_DIR/config/allowlist.txt"}
DEFAULT_VERSION=${DEFAULT_VERSION:-"1.3.1"}
PY_IMAGES=${PY_IMAGES:-"python:3.11-slim python:3.11-alpine python:3.12-slim python:3.13-slim"}
NODE_IMAGE=${NODE_IMAGE:-"node:24-bookworm"}
OUT_DIR=${OUT_DIR:-"$ROOT_DIR/dist"}
SIZE_MB=${SIZE_MB:-512}
IMAGE_NAME=${IMAGE_NAME:-layer.img}
UID_GID="$(id -u):$(id -g)"

command -v docker >/dev/null || { echo "docker is required" >&2; exit 1; }
[ -f "$ALLOWLIST_FILE" ] || { echo "allowlist not found: $ALLOWLIST_FILE" >&2; exit 1; }

TREE="$OUT_DIR/layer-tree"
rm -rf "$TREE" "$OUT_DIR/$IMAGE_NAME" "$OUT_DIR/$IMAGE_NAME.sha256" "$OUT_DIR/$IMAGE_NAME.ext4info" \
       "$OUT_DIR/.npmwork" "$OUT_DIR/.wheelwork"
mkdir -p "$TREE"/{pip/versions,python,npm/cache,npm/locks,node,bin}
mkdir -p "$OUT_DIR/.npmwork" "$OUT_DIR/.wheelwork"

drun() { docker run --rm --user "$UID_GID" -e HOME=/tmp "$@"; }

# Parse the allowlist into parallel bash arrays: pip_lines, npm_lines, versions.
mapfile -t _allow < <(awk '!/^[[:space:]]*#/ && NF >= 3 {print}' "$ALLOWLIST_FILE")
[ "${#_allow[@]}" -gt 0 ] || { echo "allowlist is empty: $ALLOWLIST_FILE" >&2; exit 1; }

PIP_LINES=()
NPM_LINES=()
ARRAY_VERSIONS=""
for line in "${_allow[@]}"; do
  eco=$(awk '{print $1}' <<<"$line")
  pkg=$(awk '{print $2}' <<<"$line")
  vers=$(awk '{for (i=3; i<=NF; i++) printf "%s ", $i}' <<<"$line")
  [ -n "$pkg" ] && [ -n "$vers" ] || { echo "invalid allowlist line: $line" >&2; exit 1; }
  for ver in $vers; do
    case " $ARRAY_VERSIONS " in *" $ver "*) ;; *) ARRAY_VERSIONS="$ARRAY_VERSIONS $ver" ;; esac
  done
  case "$eco" in
    pip) PIP_LINES+=("$pkg|${vers% }") ;;
    npm) NPM_LINES+=("$pkg|${vers% }") ;;
    *) echo "unsupported ecosystem in allowlist: $eco" >&2; exit 1 ;;
  esac
done
VERSIONS=${VERSIONS:-"${ARRAY_VERSIONS# }"}
[ -n "$VERSIONS" ] || { echo "no versions in allowlist" >&2; exit 1; }

py_target() {
  drun --entrypoint python3 "$1" -c 'import platform,sys; libc="glibc" if platform.libc_ver()[0]=="glibc" else "musl"; print("cp%d%d-%s" % (sys.version_info[0], sys.version_info[1], libc))'
}

# Build a pip requirement string for a set of package specs at one version.
pip_reqs_for() {
  local ver="$1" spec pkg pvers
  for spec in "${PIP_LINES[@]}"; do
    pkg=${spec%%|*}; pvers=${spec#*|}
    case " $pvers " in
      *" $ver "*) printf " '%s==%s'" "$pkg" "$ver" ;;
    esac
  done
}

npm_pkgs_for() {
  local ver="$1" spec pkg pvers
  for spec in "${NPM_LINES[@]}"; do
    pkg=${spec%%|*}; pvers=${spec#*|}
    case " $pvers " in
      *" $ver "*) printf "%s %s\n" "$pkg" "$ver" ;;
    esac
  done
}

echo "[1/6] building wheels and prebuilt site-packages per Python target/version"
declare -A SEEN_TARGETS=()
for img in $PY_IMAGES; do
  target=$(py_target "$img")
  if [ -n "${SEEN_TARGETS[$target]:-}" ]; then
    echo "  skipping $img (target $target already built by ${SEEN_TARGETS[$target]})"
    continue
  fi
  SEEN_TARGETS[$target]="$img"
  echo "  target $target <- $img"
  for ver in $VERSIONS; do
    reqs=$(pip_reqs_for "$ver")
    [ -n "$reqs" ] || continue
    wheels="$TREE/pip/versions/$ver/wheelhouse"
    mkdir -p "$wheels"
    drun -v "$wheels":/wheels "$img" sh -c \
      "pip wheel -q --disable-pip-version-check --no-cache-dir --wheel-dir /wheels $reqs" >/dev/null
    site="$TREE/python/$target/$ver"
    mkdir -p "$site"
    drun --network none -e PIP_NO_INDEX=1 -e PIP_FIND_LINKS=/wheels \
         -e PIP_DISABLE_PIP_VERSION_CHECK=1 -e PIP_NO_CACHE_DIR=1 \
         -v "$wheels":/wheels:ro -v "$site":/target "$img" sh -c \
      "pip install -q --target /target --no-compile $reqs</dev/null && PYTHONPATH=/target python3 -c 'import opensandbox, importlib.metadata as m; print(\"    python/$target/$ver -> opensandbox \" + m.version(\"opensandbox\"))'"
  done
done

echo "[2/6] building shared npm cache, lockfiles and node_modules"
for ver in $VERSIONS; do
  npm_specs=$(npm_pkgs_for "$ver")
  [ -n "$npm_specs" ] || continue
  work="$OUT_DIR/.npmwork/$ver"
  mkdir -p "$work"
  drun -e "NPM_SPECS=$npm_specs" -v "$work":/work -w /work "$NODE_IMAGE" \
    node -e '
      const fs = require("fs");
      const deps = {}, overrides = {};
      for (const line of (process.env.NPM_SPECS || "").split(/\n/).filter(Boolean)) {
        const [pkg, ver] = line.trim().split(/\s+/);
        deps[pkg] = ver;
        overrides[pkg] = ver;
      }
      fs.writeFileSync("package.json", JSON.stringify({name: "sandbox-deps-lock", version: "0.0.0", private: true, dependencies: deps, overrides}, null, 2) + "\n");
    '
  drun -e NPM_CONFIG_CACHE=/cache -e NPM_CONFIG_AUDIT=false -e NPM_CONFIG_FUND=false \
       -e NPM_CONFIG_UPDATE_NOTIFIER=false -e NPM_CONFIG_IGNORE_SCRIPTS=true \
       -e NPM_CONFIG_LOGS_DIR=/tmp/npm-logs \
       -v "$work":/work -v "$TREE/npm/cache":/cache -w /work "$NODE_IMAGE" \
    sh -c 'npm install --no-audit --no-fund >/dev/null && node -e "
      const fs = require(\"fs\");
      const p = JSON.parse(fs.readFileSync(\"node_modules/@alibaba-group/opensandbox/package.json\", \"utf8\"));
      console.log(\"    npm node_modules -> @alibaba-group/opensandbox \" + p.version);
    "'
  mkdir -p "$TREE/npm/locks/$ver" "$TREE/node/$ver"
  cp "$work/package.json" "$work/package-lock.json" "$TREE/npm/locks/$ver/"
  rm -rf "$TREE/node/$ver/node_modules"
  cp -a "$work/node_modules" "$TREE/node/$ver/node_modules"
done
rm -rf "$TREE/npm/cache/_logs" "$TREE/npm/cache/_cacache/tmp"
mkdir -p "$TREE/npm/cache/_cacache/tmp"

echo "[3/6] writing allowlist, env helper, default marker and manifest"
cp "$ALLOWLIST_FILE" "$TREE/ALLOWLIST"
cp "$ROOT_DIR/scripts/deps-env.sh" "$TREE/bin/deps-env.sh"
chmod 0755 "$TREE/bin/deps-env.sh"
printf '%s\n' "$DEFAULT_VERSION" > "$TREE/.default-version"
touch "$TREE/.layer-ready"

python3 - "$TREE" "$VERSIONS" "$DEFAULT_VERSION" "$PY_IMAGES" "$NODE_IMAGE" "$ALLOWLIST_FILE" <<'PY'
import hashlib, json, os, sys, time
tree, versions, default, pyimgs, nodeimg, allowlist_file = sys.argv[1:7]
py_targets = sorted(d for d in os.listdir(os.path.join(tree, "python")) if os.path.isdir(os.path.join(tree, "python", d)))
entries = []
with open(allowlist_file, encoding="utf-8") as f:
    for raw in f:
        line = raw.strip()
        if not line or line.startswith("#"):
            continue
        parts = line.split()
        entries.append({"ecosystem": parts[0], "package": parts[1], "versions": parts[2:]})
manifest = {
    "schema": 2,
    "name": "sandbox-deps-layer",
    "built_at": time.strftime("%Y-%m-%dT%H:%M:%SZ", time.gmtime()),
    "sdk_versions": versions.split(),
    "default_sdk_version": default,
    "python_targets": py_targets,
    "python_images": pyimgs.split(),
    "node_image": nodeimg,
    "allowlist": entries,
    "allowlist_sha256": "",
    "layout": {
        "pip_wheelhouse": "pip/versions/<version>/wheelhouse",
        "python_presets": "python/<cpXX-glibc|cpXX-musl>/<version>",
        "node_presets": "node/<version>/node_modules",
        "npm_cache": "npm/cache",
        "npm_locks": "npm/locks/<version>",
        "env_helper": "bin/deps-env.sh",
        "allowlist_copy": "ALLOWLIST"
    }
}
with open(os.path.join(tree, "ALLOWLIST"), "rb") as f:
    manifest["allowlist_sha256"] = hashlib.sha256(f.read()).hexdigest()
with open(os.path.join(tree, "manifest.json"), "w") as f:
    json.dump(manifest, f, indent=2)
    f.write("\n")
PY

echo "[4/6] normalising permissions in layer tree"
chmod -R a+rX "$TREE"
find "$TREE" -type d -exec chmod 0755 {} +
find "$TREE" -type f -exec chmod 0644 {} +
chmod 0755 "$TREE/bin/deps-env.sh"

echo "[5/6] building fixed-size ext4 image (${SIZE_MB}MiB); content must fit or mkfs fails"
truncate -s "${SIZE_MB}M" "$OUT_DIR/$IMAGE_NAME"
drun -v "$OUT_DIR":/out ubuntu:24.04 \
  sh -c "mkfs.ext4 -q -F -m 0 -L sandbox-deps -d /out/layer-tree /out/$IMAGE_NAME ${SIZE_MB}M"
drun -v "$OUT_DIR":/out ubuntu:24.04 \
  sh -c "dumpe2fs -h /out/$IMAGE_NAME 2>/dev/null | awk -F: '/Block count|Block size|Free blocks/ {gsub(/ /,\"\",\$2); print \$1 \":\" \$2}'" \
  > "$OUT_DIR/$IMAGE_NAME.ext4info"
drun -v "$OUT_DIR":/out ubuntu:24.04 sh -c "e2fsck -fn /out/$IMAGE_NAME >/dev/null"

echo "[6/6] checksums and summary"
( cd "$OUT_DIR" && sha256sum "$IMAGE_NAME" > "$IMAGE_NAME.sha256" )
echo "built: $OUT_DIR/$IMAGE_NAME"
echo "  logical size : ${SIZE_MB}MiB ($(du -h "$OUT_DIR/$IMAGE_NAME" | cut -f1) on disk)"
echo "  content tree : $(du -sh "$TREE" | cut -f1)"
echo "  allowlist    : $(sha256sum "$ALLOWLIST_FILE" | cut -d' ' -f1)"
echo "  sha256       : $(cut -d' ' -f1 "$OUT_DIR/$IMAGE_NAME.sha256")"
cat "$OUT_DIR/$IMAGE_NAME.ext4info"

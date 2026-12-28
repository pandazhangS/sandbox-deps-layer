#!/bin/sh
# Source this file inside a sandbox/container that mounts the read-only layer.
#
# Inputs (environment):
#   SANDBOX_DEPS_LAYER              mount path of the layer (default /opt/sandbox-deps)
#   SANDBOX_DEPS_VERSION            "default" or an explicit SDK version (e.g. 1.1.1, 1.3.1)
#   SANDBOX_DEPS_OFFLINE            "1" = force offline package tool settings (default 1)
#   SANDBOX_DEPS_LINK_NODE_MODULES  "1" = symlink /node_modules (default 1)
#   SANDBOX_DEPS_NPM_CACHE          writable npm index overlay path (default /tmp/sandbox-deps-npm-cache-<ver>)
#
# Outputs:
#   SANDBOX_DEPS_ALLOWLIST          path of the allowlist baked into the layer
#
# The script never writes to the layer. Writable state is limited to a small npm
# index overlay in /tmp and node_modules symlinks.

_sandbox_deps_root="${SANDBOX_DEPS_LAYER:-/opt/sandbox-deps}"
_sandbox_deps_fail() { echo "sandbox-deps-env: $*" >&2; return 1 2>/dev/null || exit 1; }

[ -d "$_sandbox_deps_root" ] || _sandbox_deps_fail "layer directory not found: $_sandbox_deps_root"
[ -f "$_sandbox_deps_root/.layer-ready" ] || _sandbox_deps_fail "layer marker missing: $_sandbox_deps_root/.layer-ready"

_sandbox_deps_default=""
[ -r "$_sandbox_deps_root/.default-version" ] && _sandbox_deps_default=$(cat "$_sandbox_deps_root/.default-version")
_sandbox_deps_ver="${SANDBOX_DEPS_VERSION:-default}"
case "$_sandbox_deps_ver" in
  ""|default|DEFAULT) _sandbox_deps_ver="$_sandbox_deps_default" ;;
esac
[ -n "$_sandbox_deps_ver" ] || _sandbox_deps_fail "cannot determine SDK version (set SANDBOX_DEPS_VERSION)"
export SANDBOX_DEPS_LAYER="$_sandbox_deps_root"
export SANDBOX_DEPS_VERSION="$_sandbox_deps_ver"
# The allowlist baked into the layer records exactly which package/version
# pairs the node validated before serving the layer.
if [ -r "$_sandbox_deps_root/ALLOWLIST" ]; then
  export SANDBOX_DEPS_ALLOWLIST="$_sandbox_deps_root/ALLOWLIST"
fi

# ---- Python: prebuilt site-packages + offline wheelhouse --------------------
if command -v python3 >/dev/null 2>&1; then
  _sandbox_deps_py_target=$(python3 - <<'PY' 2>/dev/null || true
import platform, sys
libc = "glibc" if platform.libc_ver()[0] == "glibc" else "musl"
print("cp%d%d-%s" % (sys.version_info[0], sys.version_info[1], libc))
PY
)
  _sandbox_deps_py_dir="$_sandbox_deps_root/python/$_sandbox_deps_py_target/$_sandbox_deps_ver"
  if [ -d "$_sandbox_deps_py_dir" ]; then
    case ":${PYTHONPATH:-}:" in
      *":$_sandbox_deps_py_dir:"*) ;;
      *) export PYTHONPATH="$_sandbox_deps_py_dir${PYTHONPATH:+:$PYTHONPATH}" ;;
    esac
    export SANDBOX_DEPS_PYTHON_PATH="$_sandbox_deps_py_dir"
  fi
  _sandbox_deps_wheels="$_sandbox_deps_root/pip/versions/$_sandbox_deps_ver/wheelhouse"
  if [ -d "$_sandbox_deps_wheels" ]; then
    if [ "${SANDBOX_DEPS_OFFLINE:-1}" = "1" ]; then
      export PIP_NO_INDEX=1
    fi
    export PIP_FIND_LINKS="$_sandbox_deps_wheels"
    export PIP_DISABLE_PIP_VERSION_CHECK=1
    export PIP_NO_CACHE_DIR=1
  fi
fi

# ---- Node.js / npm: prebuilt node_modules + offline npm cache ---------------
if command -v node >/dev/null 2>&1; then
  _sandbox_deps_node_modules="$_sandbox_deps_root/node/$_sandbox_deps_ver/node_modules"
  if [ -d "$_sandbox_deps_node_modules" ]; then
    export NODE_PATH="$_sandbox_deps_node_modules${NODE_PATH:+:$NODE_PATH}"
    export SANDBOX_DEPS_NODE_MODULES="$_sandbox_deps_node_modules"
    export NPM_CONFIG_AUDIT=false NPM_CONFIG_FUND=false NPM_CONFIG_UPDATE_NOTIFIER=false
    if [ "${SANDBOX_DEPS_OFFLINE:-1}" = "1" ]; then
      export NPM_CONFIG_OFFLINE=true
    fi

    _sandbox_deps_npm_src="$_sandbox_deps_root/npm/cache"
    if [ -d "$_sandbox_deps_npm_src/_cacache/index-v5" ]; then
      _sandbox_deps_npm_cache="${SANDBOX_DEPS_NPM_CACHE:-/tmp/sandbox-deps-npm-cache-$_sandbox_deps_ver}"
      if mkdir -p "$_sandbox_deps_npm_cache/_cacache" 2>/dev/null; then
        if [ ! -d "$_sandbox_deps_npm_cache/_cacache/index-v5" ]; then
          cp -a "$_sandbox_deps_npm_src/_cacache/index-v5" "$_sandbox_deps_npm_cache/_cacache/index-v5" 2>/dev/null || true
        fi
        if [ ! -e "$_sandbox_deps_npm_cache/_cacache/content-v2" ] && [ -d "$_sandbox_deps_npm_src/_cacache/content-v2" ]; then
          ln -s "$_sandbox_deps_npm_src/_cacache/content-v2" "$_sandbox_deps_npm_cache/_cacache/content-v2" 2>/dev/null || true
        fi
        mkdir -p "$_sandbox_deps_npm_cache/_cacache/tmp" 2>/dev/null || true
        export NPM_CONFIG_CACHE="$_sandbox_deps_npm_cache"
      else
        export NPM_CONFIG_CACHE="$_sandbox_deps_npm_src"
      fi
      export NPM_CONFIG_LOGS_DIR="${SANDBOX_DEPS_NPM_LOGS:-/tmp/sandbox-deps-npm-logs}"
      mkdir -p "$NPM_CONFIG_LOGS_DIR" 2>/dev/null || true
    fi

    # Node ESM resolution ignores NODE_PATH, so expose the read-only prebuilt
    # node_modules at /node_modules. A project-level node_modules is left alone
    # so `npm install` in a project directory can create its own writable tree.
    if [ "${SANDBOX_DEPS_LINK_NODE_MODULES:-1}" = "1" ]; then
      if [ -w "/" ] && [ ! -e "/node_modules" ]; then
        ln -s "$_sandbox_deps_node_modules" "/node_modules" 2>/dev/null || true
      fi
    fi
  fi
fi

unset _sandbox_deps_root _sandbox_deps_default _sandbox_deps_ver _sandbox_deps_py_target \
      _sandbox_deps_py_dir _sandbox_deps_wheels _sandbox_deps_node_modules \
      _sandbox_deps_npm_src _sandbox_deps_npm_cache

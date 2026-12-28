# sandbox-deps-layer

English | [简体中文](README.zh-CN.md)

Node-local, read-only dependency layer for Kubernetes sandboxes, exposed through a
Privileged DaemonSet and a fixed-size ext4 image consumed via `hostPath`.

`hostPath` volumes in Kubernetes 1.30 do not support `sizeLimit`, and
`emptyDir.sizeLimit` is not enforced on ext4-backed nodes. This project enforces a
hard size bound by baking the dependency tree into a fixed-size ext4 image, loop-mounting
it read-only on every node from a DaemonSet, and propagating the mount into the host
mount namespace (`mountPropagation: Bidirectional`) so sandbox Pods can consume it through
a regular read-only `hostPath` mount (`mountPropagation: HostToContainer`).

The layer ships prebuilt Python `site-packages`, an offline pip wheelhouse, Node
`node_modules`, an offline npm cache + lockfiles for multiple SDK versions (default and
pinned), plus `bin/deps-env.sh` which wires the layer into the container environment via
plain environment variables.

## What is in the layer

```
<layer>/
  ALLOWLIST                               # exact allowlist admitted by the nodes
  .default-version                        # default SDK version (e.g. 1.3.1)
  .layer-ready                            # marker written by the node daemon check
  manifest.json                           # versions, targets, allowlist, layout
  bin/deps-env.sh                         # sourced inside the sandbox
  pip/versions/<ver>/wheelhouse/          # offline pip wheels per version
  python/<cpXX-glibc|musl>/<ver>/         # prebuilt site-packages per target/version
  node/<ver>/node_modules/                # prebuilt SDK node_modules per version
  npm/cache/                              # shared offline npm cache (_cacache)
  npm/locks/<ver>/                        # package.json + package-lock.json per version
```

## Allowlist (only dependency management mode)

`config/allowlist.txt` is the single source of truth. Format:

```
<ecosystem> <package> <version>...
```

Both ends enforce it:

1. **Build time** (`scripts/build-layer.sh`): only packages/versions in the allowlist are
   baked into the image; the file is copied into the layer as `ALLOWLIST` and its SHA-256
   recorded in `manifest.json`.
2. **Node time** (`scripts/mount-layer.sh`): the DaemonSet mounts the same allowlist from a
   ConfigMap at `ALLOWLIST_FILE` (default `/etc/sandbox-deps/ALLOWLIST`). On every check
   cycle, the daemon compares it with `<layer>/ALLOWLIST`; on mismatch it unmounts the
   layer, sets `status.json` to `allowlist-mismatch`, and refuses to serve the layer
   (readiness probe fails) until the layer and node allowlist agree again.

The allowlist is a content admission control for the layer image content that is actually
served; it does not intercept arbitrary package installs performed at runtime without the
offline settings.

## Environment variables

Sourced by `bin/deps-env.sh` (default layer path `/opt/sandbox-deps`):

| Variable | Default | Meaning |
|---|---|---|
| `SANDBOX_DEPS_LAYER` | `/opt/sandbox-deps` | layer mount path inside the container |
| `SANDBOX_DEPS_VERSION` | `default` (resolved from `.default-version`) | SDK version directory selector |
| `SANDBOX_DEPS_OFFLINE` | `1` | force `PIP_NO_INDEX=1`, `NPM_CONFIG_OFFLINE=true` |
| `SANDBOX_DEPS_LINK_NODE_MODULES` | `1` | create `/node_modules` symlink so Node ESM resolves the SDK |
| `SANDBOX_DEPS_NPM_CACHE` | `/tmp/sandbox-deps-npm-cache-<ver>` | writable npm cache index overlay |

Exports set for tooling: `PYTHONPATH` (prebuilt site-packages), `PIP_FIND_LINKS` and
`PIP_NO_INDEX`, `NODE_PATH` (prebuilt node_modules), `NPM_CONFIG_CACHE`,
`NPM_CONFIG_OFFLINE`, `NPM_CONFIG_AUDIT`, `NPM_CONFIG_FUND`, `NPM_CONFIG_UPDATE_NOTIFIER`,
plus `SANDBOX_DEPS_ALLOWLIST`, `SANDBOX_DEPS_PYTHON_PATH`, `SANDBOX_DEPS_NODE_MODULES`.

Notes:
- Node ESM resolution ignores `NODE_PATH`, so `deps-env.sh` exposes the prebuilt
  `node_modules` at `/node_modules`. A project-level `./node_modules` is deliberately left
  untouched so `npm install` / `npm ci` can create its own writable tree.
- `npm install <pkg>@<ver>` from a read-only cache fails with `ENOTCACHED` because npm needs
  a writable cache index. `deps-env.sh` copies `_cacache/index-v5` into `/tmp` and symlinks
  `content-v2` back to the read-only layer, so ad-hoc installs stay offline and the layer
  stays read-only.

## Quick start

1. Build the layer image on a host with Docker (the default allowlist and images can be
   overridden via `ALLOWLIST_FILE`, `PY_IMAGES`, `NODE_IMAGE`, `SIZE_MB`, `DEFAULT_VERSION`):

   ```sh
   bash scripts/build-layer.sh
   # dist/layer.img (fixed size), dist/layer.img.sha256, dist/layer.img.ext4info
   ```

2. Stage `dist/layer.img` and `layer.img.sha256` on each node at
   `/var/lib/sandbox-deps/layer.img` (see `docs/verification-report.md` for the http
   distribution approach used in validation).

3. Render and apply the manifests:

   ```sh
   bash scripts/render-manifests.sh   # needs kubectl; generates configmap.yaml + allowlist-configmap.yaml
   kubectl apply -f manifests/namespace.yaml \
     -f manifests/allowlist-configmap.yaml \
     -f manifests/configmap.yaml \
     -f manifests/daemonset.yaml
   ```

4. Use the layer in a sandbox Pod (see `examples/pod.yaml`, `examples/deployment.yaml`, and
   `examples/opensandbox/` for OpenSandbox pool/template mode):

   ```yaml
   volumeMounts:
     - name: sandbox-deps
       mountPath: /opt/sandbox-deps
       readOnly: true
       mountPropagation: HostToContainer
   volumes:
     - name: sandbox-deps
       hostPath:
         path: /var/lib/sandbox-deps/mounts/current
         type: Directory
   ```

   and inside the container:

   ```sh
   . /opt/sandbox-deps/bin/deps-env.sh
   ```

## OpenSandbox integration

OpenSandbox's Kubernetes runtime supports this layer in both paths:

- **Pool mode** (`extensions.poolRef`): volumes cannot be added per request, so the
  `hostPath` mount and `EXECD_BOOTSTRAP_PRE_SCRIPT=/opt/sandbox-deps/bin/deps-env.sh` go in
  the Pool template; per-allocation version selection uses `taskTemplate` env
  (`SANDBOX_DEPS_VERSION`). See `examples/opensandbox/pool.yaml` and
  `examples/opensandbox/pool-batchsandbox.yaml`.
- **Template / dedicated Pod mode**: the BatchSandbox template file carries the volume and
  mount (server merges template volumes/mounts); container env is not preserved from the
  template, so pass `SANDBOX_DEPS_LAYER`, `SANDBOX_DEPS_VERSION` and
  `EXECD_BOOTSTRAP_PRE_SCRIPT` in the create request `env`. See
  `examples/opensandbox/batchsandbox-template.yaml` and
  `examples/opensandbox/server-values.yaml`.

## Repository layout

```
config/allowlist.txt            dependency allowlist (single source of truth)
scripts/build-layer.sh          build the fixed-size ext4 layer image
scripts/mount-layer.sh          node daemon: allowlist check + read-only loop mount
scripts/deps-env.sh             in-container env setup
scripts/render-manifests.sh     render ConfigMaps from script/allowlist
manifests/                      Namespace, DaemonSet, rendered ConfigMaps
examples/                       Pod, Deployment, and OpenSandbox manifests
docs/                           design, community survey, verification report, limitations, roadmap
docs/zh-CN/                     Chinese translations of the documents above
```

See `docs/design.md`, `docs/community-survey.md`, `docs/verification-report.md`,
`docs/limitations.md`, and `docs/roadmap.md` (Chinese: `docs/zh-CN/`).

## License

Apache-2.0. See `LICENSE`.

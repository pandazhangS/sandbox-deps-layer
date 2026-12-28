# Design

English | [简体中文](zh-CN/design.md)

## Problem

Kubernetes `hostPath` volumes do not support `sizeLimit` (the field is rejected by
strict decoding on Kubernetes 1.30), and `emptyDir.sizeLimit` is not enforced on
ext4-backed filesystems. A node-local dependency cache that is shared read-only by
sandbox Pods therefore needs an explicit, hard capacity bound that Kubernetes does not
provide natively.

## Constraints found during probing (ubuntu k3s, twin nodes)

| Finding | Evidence / consequence |
|---|---|
| `hostPath.sizeLimit` rejected by API server | `unknown field "sizeLimit"` on Kubernetes 1.30.5+k3s1 |
| `emptyDir.sizeLimit` not enforced on ext4 | 10 MiB file written into a 20 MiB-limited emptyDir succeeded |
| Fixed-size ext4 loop file gives a hard limit | 8 MiB image fails `mkfs.ext4` when content exceeds it; 512 MiB image holds the full layer, writes beyond 512 MiB hit `ENOSPC` |
| DaemonSet + `mountPropagation: Bidirectional` on a hostPath projects host mounts | Required for the loop mount to become visible at `/var/lib/sandbox-deps/mounts/current` on the host |
| Consumer Pods need `mountPropagation: HostToContainer` | Without it, mounts created after Pod start are not visible |
| Container `/dev` loop nodes are incomplete | DaemonSet creates missing `/dev/loopN` via `mknod` before `losetup` |

## Architecture

```
Node (DaemonSet sandbox-deps-layer, privileged, hostPath /var/lib/sandbox-deps Bidirectional)
   |  watch layer.img + allowlist ConfigMap
   |  verify SHA-256 + ALLOWLIST content
   |  losetup --read-only + mount -t ext4 -o ro,nosuid,nodev,noatime
   v
/var/lib/sandbox-deps/mounts/current  (host mount namespace)
   |  hostPath type: Directory + mountPropagation: HostToContainer
   v
Sandbox Pod / container
   |  . /opt/sandbox-deps/bin/deps-env.sh
   v
PYTHONPATH / PIP_FIND_LINKS / NODE_PATH / NPM_CONFIG_CACHE / SANDBOX_DEPS_VERSION
```

### Layer content and version selection

`build-layer.sh` parses `config/allowlist.txt` and builds, per allowlisted version:

- `pip/versions/<ver>/wheelhouse` (offline wheels for `PIP_FIND_LINKS`)
- `python/<cpXX-glibc|musl>/<ver>/` (prebuilt site-packages for `PYTHONPATH`)

plus shared `npm/cache` and per-version `npm/locks/<ver>` + `node/<ver>/node_modules`
for prebuilt Node packages. Python targets are built once per `python:<major>.<minor>`
image family (3.11 slim/alpine, 3.12 slim, 3.13 slim). `deps-env.sh` resolves the target
at container start from the local Python ABI and libc, so one layer serves both glibc
and musl images.

Version selection is per container through `SANDBOX_DEPS_VERSION` (`default` resolves
from `.default-version`), allowing a Pool template to serve multiple SDK versions by
changing only the task environment.

### Allowlist admission

`config/allowlist.txt` is copied into the image as `ALLOWLIST`. The DaemonSet mounts the
same file from ConfigMap `sandbox-deps-layer-allowlist` at `/etc/sandbox-deps/ALLOWLIST`
and compares it with `<mount>/ALLOWLIST` on every check cycle:

- equal -> `status.json` state `ready`, readiness probe passes
- different or missing -> unmount the layer, `state: allowlist-mismatch` (or
  `allowlist-missing`), readiness fails, Pods see a removed mount

This makes the allowlist an admission control for the content actually served on a
node; changing the allowlist requires rebuilding the layer image with the same file.

### Status and observability

`/var/lib/sandbox-deps/status/status.json` records `{state, sha256, loop, mount_point,
options, message, updated_at}`; `status/events.log` records transitions; `status/ready`
holds the active image SHA for the readiness probe. The daemon remounts on image SHA
change and refuses images without `.layer-ready`/`manifest.json`.

### Environment wiring

`deps-env.sh` is the only in-container entry point. It never writes to the layer:
writable state is the npm index overlay under `/tmp` and the `/node_modules` symlink.
`EXECD_BOOTSTRAP_PRE_SCRIPT` support in OpenSandbox execd is used to source the script
before execd starts, so exports propagate to execd and sandbox commands; in Pool/Pod
templates the script can also be sourced directly in the entrypoint.

### OpenSandbox integration

Pool mode (`extensions.poolRef`) rejects per-request volumes, so the hostPath volume,
read-only mount, `EXECD_BOOTSTRAP_PRE_SCRIPT` and default `SANDBOX_DEPS_VERSION` live in
the Pool template; allocation-time `taskTemplate` env overrides the version. Template
(dedicated Pod) mode keeps template volumes/mounts but discards template container env
(`batchsandbox_provider._merge_pod_spec_extras` only copies volumes, mounts and
securityContext), so env must be provided on the create request.

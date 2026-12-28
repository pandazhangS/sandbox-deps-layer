# Verification report

English | [简体中文](zh-CN/verification-report.md)

Environment: ubuntu control-plane node `extvdiadmin-vmware-virtual-platform`
(10.254.254.105, Ubuntu 24.04) and worker `k3s-103` (10.254.254.103, CentOS Stream
9), both k3s v1.30.5+k3s1, containerd. OpenSandbox chart 1.3.1 (controller + server),
execd release-1.3.1, task-executor release-1.3.1.

## Layer image

| Item | Value |
|---|---|
| Image | `/tmp/sdl/dist/layer.img`, 512 MiB ext4, `-m 0` |
| SHA-256 | `7bd4445a94a8b691b4980aa039c85ee6dceb3277d32bab713c6ec1ff8fff4919` |
| Allowlist SHA-256 | `0160540409f0426723d1a2fe0f70401d673622a8de51085da6595f5aede91fca` |
| Content | pip wheelhouse + site-packages for cp311-glibc/cp311-musl/cp312-glibc/cp313-glibc at 1.1.1 and 1.3.1; Node node_modules, npm cache and lockfiles at 1.1.1 and 1.3.1 |
| Build | `bash scripts/build-layer.sh`; content must fit or `mkfs.ext4` fails (8 MiB image rejected a >8 MiB tree during probing) |

## DaemonSet and node mounts

- DaemonSet `sandbox-deps-layer` 2/2 Ready on both nodes. Each node mounts the image
  read-only: `findmnt` shows `ro,nosuid,nodev,noatime` on `/dev/loop17` (ubuntu) and
  `/dev/loop3` (k3s-103). `status.json` on both nodes reports `state: ready` and the
  image SHA.
- Allowlist admission: replacing ConfigMap `sandbox-deps-layer-allowlist` with a drifted
  allowlist caused the daemon to unmount, log `allowlist mismatch ... layer not
  admitted`, set `state: allowlist-mismatch`, and drop DaemonSet readiness to 1/2.
  Restoring the ConfigMap returned both nodes to `state: ready` and readiness 2/2.
- Image update: replacing `layer.img` with a new SHA triggers unmount + remount and
  updates `status/ready`, `status.json` and the mount source on both nodes.

## Consumer Pod matrix (6/6 pass, across both nodes)

| Case | Node | Image | Series check |
|---|---|---|---|
| m1 | control-plane | python:3.11-slim | default 1.3.1: preset import + offline pip install to `/tmp` |
| m2 | k3s-103 | python:3.11-slim | pinned 1.1.1: preset import + offline pip install |
| m3 | control-plane | python:3.11-alpine | default 1.3.1 via musl target |
| m4 | k3s-103 | python:3.12-slim | 1.3.1 via cp312-glibc target |
| m5 | control-plane | node:24-bookworm | default 1.3.1: CJS require, ESM import, `npm ci`, ad-hoc `npm install` |
| m6 | k3s-103 | node:24-bookworm | 1.1.1: CJS require, ESM import, `npm ci`, ad-hoc `npm install` |

All cases also verified: write attempt to the layer mount is rejected
(`CHECK layer-readonly`); `/node_modules` is a symlink to the prebuilt tree; npm cache
`content-v2` is a symlink back to the read-only layer while index lives in `/tmp`.

## Fixed capacity boundary

- `hostPath.sizeLimit` is rejected by the API server (unknown field on 1.30).
- `emptyDir.sizeLimit` did not enforce a 20 MiB cap on an ext4-backed node (10 MiB write
  succeeded).
- Filling the loop-mounted ext4 delta/bind test image produced `No space left on device`
  at the image boundary; the same mechanism bounds `layer.img` to 512 MiB.

## OpenSandbox end-to-end

- Chart 1.3.1 installed with server `allowed_host_paths = ["/var/lib/sandbox-deps"]`,
  BatchSandbox template file containing the read-only hostPath volume and mount.
- Template (pod) mode: create request with `env` carrying the layer vars plus
  `EXECD_BOOTSTRAP_PRE_SCRIPT` and `SANDBOX_DEPS_VERSION=1.1.1`; the resulting Pod ran
  with `EXECD_INIT=1` (execd-as-init), sourced the pre-script (`sourcing pre-script
  /opt/sandbox-deps/bin/deps-env.sh`) and reported `PY 1.1.1`,
  `PYTHONPATH=/opt/sandbox-deps/python/cp311-glibc/1.1.1`, and the allowlist contents.
  The create returned HTTP 202 and the Pod became Running; deletion via API returned 204.
- Pool mode: Pool `sandbox-deps-pool` (bufferMin/bufferMax 1) with the layer hostPath
  volume, read-only mount, `EXECD_BOOTSTRAP_PRE_SCRIPT` and `EXECD_ENVS`; a BatchSandbox
  with `poolRef` and `taskTemplate` env `SANDBOX_DEPS_VERSION=1.1.1` reported task
  success and pod logs `pooled-node-sdk 1.1.1` and `pooled-npm-ci 1.1.1`.
- API pool mode (`extensions.poolRef`): a created sandbox received allocation-time env
  and reported `VER=1.1.1`, `PY 1.1.1`, `NODE 1.1.1`, `NODE_PATH` pointing at
  `node/1.1.1/node_modules`; deletion returned 204.
- Template env drop observed: the server's BatchSandbox provider copies template
  volumes/mounts/securityContext, and container env from the template is not kept (test
  `TEMPLATE_ONLY not in env`). Layer env therefore goes through create request `env`.

## Not verified / limits

- No kubelet-level per-Pod enforcement of layer contents beyond the read-only mount.
- Layer image distribution is manual (`wget`/`cp` + SHA-256 check); no in-cluster
  distribution controller.
- Pool-mode API test used pod template env for version; per-allocation version override
  via API `env` is passed through `taskTemplate` by the server (verified in
  BatchSandbox spec that env list contains `SANDBOX_DEPS_VERSION`).
- The `k3s` cluster's own `hostPath` consumers rely on `mountPropagation:
  HostToContainer`; Pods without it do not see late mounts.

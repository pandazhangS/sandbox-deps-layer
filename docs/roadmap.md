# Roadmap: future improvements

English | [简体中文](zh-CN/roadmap.md)

The current design keeps layer distribution manual and node-local. The items below are
recorded future directions; none of them are implemented in this repository yet.

## 1. Restore and distribute the layer image from S3 or PVC

Today the operator places `/var/lib/sandbox-deps/layer.img` on every node out of band
(`scp`/`wget` plus SHA-256 verification). A future node-side fetch step can restore the
image from a shared store instead:

- **S3 / object storage**: publish `layer.img` and its SHA-256 to a bucket; the DaemonSet
  downloads the image on first start or SHA change, verifies the hash, and only then
  adopts it. Useful for multi-cluster or cross-region rollouts where a shared bucket is
  the source of truth.
- **PVC / shared filesystem**: store `layer.img` on an existing RWX PVC (NFS, CephFS) or a
  read-only volume snapshot and have the node daemon copy or stream it to local disk
  before loop-mounting. Fits clusters that already pre-provision a shared PVC for
  preloaded datasets.
- **Deduplication**: both paths benefit from content addressing (SHA-named objects) so
  unchanged layers are not re-copied, with a small manifest/index object per version.
- **Cleanup/retention**: keep the previous image on disk for rollback and garbage-collect
  older SHA versions after a successful switch.

Design constraints to keep when implementing this:

- The image must remain a fixed-size ext4 file so the size limit stays enforced at `mkfs`
  time.
- The daemon must verify SHA-256 and allowlist content before switching the active mount;
  a failed pull leaves the previous ready image (or `status.json` error state) untouched.
- Pulls should resume and be bounded (bandwidth/quota), and must work offline when the
  image is already present at the expected path.

## 2. Automated image distribution without external stores

If S3/PVC is unavailable, a node-to-node approach can seed workers from the control-plane
node (HTTP serve or rsync) driven by the DaemonSet or a short-lived Job, with the same SHA
verification. This removes the manual staging step while keeping the cluster
self-contained.

## 3. Cross-version deduplication and incremental layers

`layer.img` currently carries full wheelhouses, site-packages, and node_modules for every
SDK version and Python target. Future options:

- Share common wheels/caches across versions via a content-addressed store inside the
  layer, or split shared and version-specific images and mount both (overlay or two
  hostPaths).
- Build per-version small images and let the node mount only the versions required by the
  node's workloads.
- Compress the image on disk and decompress on first use, or stream ext4 via NBD/loop with
  lazy loading when start latency matters more than local disk.

## 4. Broader ecosystem coverage

The allowlist format is ecosystem-agnostic (`<ecosystem> <package> <version>...`), but the
builder and `deps-env.sh` only implement pip and npm today. Future support can add:

- More Python targets (other `cpXX` / musl variants) and Node LTS lines based on actual
  pool images.
- Additional ecosystems (e.g. Go modules, apt packages) with the same build-time
  allowlist admission and node-time check.
- A small allowlist validation tool (`scripts/check-allowlist.sh`) to catch typos and
  duplicate entries before a long build.

## 5. OpenSandbox integration hardening

- Track the template-mode behavior where container `env` from the BatchSandbox template
  is dropped by the server; either document a stable contract or contribute a server-side
  fix so template env is preserved like volumes/mounts.
- Consider a first-class server option (e.g. a dependency-layer profile in Pool/template
  rendering) so users do not need to pass `SANDBOX_DEPS_*` and
  `EXECD_BOOTSTRAP_PRE_SCRIPT` on every create request.
- Per-allocation version overrides could use a dedicated server extension field instead of
  relying on `taskTemplate` env.

## 6. Observability and lifecycle

- Expose layer state (`status.json`) as Prometheus metrics or a node label for alerting
  on `allowlist-mismatch`, missing image, or pull failure.
- Add rollback support for the previous image and a clean uninstall path that removes
  loop devices, mounts, and `/var/lib/sandbox-deps`.
- Add a node drain/reboot test to confirm the DaemonSet remounts automatically and
  consumer Pods with `HostToContainer` observe the mount after restart.

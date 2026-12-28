# Community survey

English | [简体中文](zh-CN/community-survey.md)

Comparable approaches and what this project takes from them.

| Approach | What it does | What we reused / rejected |
|---|---|---|
| Node-local DNS cache (NodeLocal DNSCache) | DaemonSet on every node holds a node-local cache and exposes it to Pods through host networking / hostPath | DaemonSet-per-node delivery and per-node status/readiness pattern |
| dev.to "DaemonSet node cache for large read-only files" | DaemonSet pre-populates a read-only payload on each node and Pods consume it via hostPath | Distribution of a fixed read-only artifact to nodes; we add a fixed-size filesystem image so capacity is bounded |
| Agent Sandbox late-binding with a privileged Storage Node Daemon | A privileged DaemonSet attaches storage on nodes and binds it to sandboxes | Late binding via host mount namespace propagation is exactly the `Bidirectional` + `HostToContainer` mechanism used here. The same sources note storage quotas cannot be enforced by Kubernetes alone, which matches our finding and motivates the fixed-size ext4 image |
| OpenEBS LocalPV HostPath quota | HostPath local volumes with quota enforcement using XFS/ext4 project quotas | Rejected: requires filesystem project-quota support and mounts that this cluster does not enable. The fixed-size ext4 image gives an equivalent hard cap without quota-capable storage |
| chamvi sandbox cache environment variables | Point package tools at caches using environment variables (`npm_config_cache`, `PIP_CACHE_DIR`, etc.) | Reused as the core of `deps-env.sh`; extended with a writable npm index overlay because a fully read-only npm cache fails ad-hoc installs with `ENOTCACHED` |

## Additional findings informing the design

- **npm read-only cache**: `npm ci` works from a fully read-only cache with lockfiles, but
  `npm install <pkg>@<version>` needs a writable `_cacache/index-v5` even when all
  content is cached. Copying the index into `/tmp` and symlinking `content-v2` keeps the
  layer read-only while allowing ad-hoc offline installs.
- **Node ESM resolution ignores `NODE_PATH`**: CJS works through `NODE_PATH`, ESM does not.
  A root `/node_modules` symlink resolves both for any working directory. A per-project
  `./node_modules` symlink was rejected because it blocks a subsequent `npm install` in
  that directory.
- **Python offline installs**: `PIP_NO_INDEX=1` plus `PIP_FIND_LINKS=<wheelhouse>` installs
  fully offline (verified with `--network none`); prepending prebuilt `site-packages` to
  `PYTHONPATH` avoids runtime installs entirely.
- **Size limit semantics**: Kubernetes 1.30 has no `hostPath.sizeLimit`, and
  `emptyDir.sizeLimit` is not enforced by ext4; a fixed-size ext4 image gives an exact,
  filesystem-enforced capacity and returns `ENOSPC` at the boundary.

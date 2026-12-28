# Limitations

English | [简体中文](zh-CN/limitations.md)

- **Kubernetes does not enforce the bound natively.** The size limit is enforced by the
  fixed-size ext4 filesystem, not by a Kubernetes field: `hostPath.sizeLimit` does not
  exist and `emptyDir.sizeLimit` is not honored on ext4. Writes to the layer are rejected
  because it is mounted read-only; a rebuilt image that does not fit fails at `mkfs`.
- **One image per node.** Every node carries the full layer image (512 MiB in this
  validation); there is no deduplication or on-demand lazy loading.
- **Manual image distribution.** The DaemonSet does not pull the layer; nodes must receive
  `/var/lib/sandbox-deps/layer.img` out of band. Image updates are detected by SHA and
  remounted.
- **Allowlist is content admission, not runtime interception.** Changing package
  versions requires rebuilding the image with the same `config/allowlist.txt`. Runtime
  `pip install` without the offline settings can still reach configured indexes if the
  workload has network access; `SANDBOX_DEPS_OFFLINE=1` (default) sets `PIP_NO_INDEX` and
  `NPM_CONFIG_OFFLINE` to keep tooling on the layer.
- **Read-only npm cache subtlety.** A fully read-only npm cache fails ad-hoc
  `npm install pkg@ver`; `deps-env.sh` works around it with a writable index overlay in
  `/tmp`, which consumes a small amount of ephemeral storage per container.
- **Python targets are prebuilt per version.** A container whose Python ABI/libc is not
  in the layer (or a musl/glibc variant not built) gets only `PIP_FIND_LINKS` offline
  wheel installation, not prebuilt `PYTHONPATH` site-packages.
- **Node ESM needs `/node_modules`.** Resolution relies on a root symlink; containers
  running as non-root without write access to `/` cannot create it, so ESM imports from
  arbitrary directories are not available in that case (CJS via `NODE_PATH` still works).
- **OpenSandbox template mode drops template container env.** Layer env must be passed in
  the create request `env`; Pool mode requires the mount and env to be part of the Pool
  template and cannot add per-request volumes (`Pool mode does not support volumes`).
- **Mount propagation requirements.** DaemonSet needs `privileged` and the hostPath
  mounted with `Bidirectional`; consumer Pods need `mountPropagation: HostToContainer`.
  Without the latter they do not observe mounts created after Pod start.

# 社区方案调研

相近方案及本项目从中吸收的内容。

[English](../community-survey.md) | 简体中文

| 方案 | 作用 | 复用 / 舍弃 |
|---|---|---|
| 节点本地 DNS 缓存（NodeLocal DNSCache） | 每个节点上的 DaemonSet 维护节点本地缓存，通过网络或 hostPath 暴露给 Pod | 复用每节点一个 DaemonSet 的交付方式以及每节点状态/就绪模式 |
| dev.to "DaemonSet node cache for large read-only files" | DaemonSet 在每个节点预置只读数据，Pod 通过 hostPath 消费 | 复用把固定只读制品分发到节点的方式；额外增加固定大小文件系统镜像使容量有界 |
| Agent Sandbox 结合特权 Storage Node Daemon 的延迟绑定 | 特权 DaemonSet 在节点上挂接存储并绑定到沙箱 | 通过宿主 mount namespace 传播实现延迟绑定，正是本项目使用的 `Bidirectional` + `HostToContainer` 机制。同一资料也指出仅靠 Kubernetes 无法强制存储配额，这与本项目的探测结论一致，并促成了固定大小 ext4 镜像 |
| OpenEBS LocalPV HostPath quota | 使用 XFS/ext4 项目配额对 hostPath 本地卷做限额 | 舍弃：需要文件系统项目配额支持以及本集群未启用的挂载选项。固定大小 ext4 镜像在无需配额存储的情况下提供等价的硬上限 |
| chamvi 沙箱缓存环境变量 | 通过环境变量（`npm_config_cache`、`PIP_CACHE_DIR` 等）让包工具指向缓存 | 复用为 `deps-env.sh` 的核心；并扩展出可写 npm 索引覆盖层，因为完全只读的 npm 缓存会导致 ad-hoc 安装报 `ENOTCACHED` |

## 影响设计的其他发现

- **npm 只读缓存**：`npm ci` 配合 lockfile 可以从完全只读的缓存工作，但 `npm install <pkg>@<version>` 即使内容都已缓存，也需要可写的 `_cacache/index-v5`。把索引复制到 `/tmp` 并软链 `content-v2`，既保持依赖层只读，又支持离线 ad-hoc 安装。
- **Node ESM 解析忽略 `NODE_PATH`**：CJS 可以通过 `NODE_PATH` 工作，ESM 不行。根路径 `/node_modules` 符号链接对任意工作目录都能同时解析两者。项目级 `./node_modules` 软链被否决，因为它会阻塞随后在该目录中执行 `npm install`。
- **Python 离线安装**：`PIP_NO_INDEX=1` 加 `PIP_FIND_LINKS=<wheelhouse>` 可以完全离线安装（已在 `--network none` 下验证）；把预构建 site-packages 前置到 `PYTHONPATH` 则可以完全避免运行时安装。
- **大小限制语义**：Kubernetes 1.30 没有 `hostPath.sizeLimit`，`emptyDir.sizeLimit` 在 ext4 上也不会被强制执行；固定大小 ext4 镜像提供精确的、由文件系统强制执行的容量上限，并在边界处返回 `ENOSPC`。

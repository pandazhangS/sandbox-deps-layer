# 设计

[English](../design.md) | 简体中文

## 问题

Kubernetes 的 `hostPath` 卷不支持 `sizeLimit`（在 Kubernetes 1.30 上该字段会被严格解码拒绝），而 `emptyDir.sizeLimit` 在 ext4 文件系统上不会生效。因此，一个由沙箱 Pod 共享只读的节点本地依赖缓存，需要 Kubernetes 本身并不提供的显式硬容量上限。

## 探测中发现的约束（ubuntu k3s，双节点）

| 发现 | 证据 / 影响 |
|---|---|
| API Server 拒绝 `hostPath.sizeLimit` | Kubernetes 1.30.5+k3s1 报 `unknown field "sizeLimit"` |
| `emptyDir.sizeLimit` 在 ext4 上不生效 | 在限额 20 MiB 的 emptyDir 中成功写入 10 MiB 文件 |
| 固定大小 ext4 loop 文件提供硬上限 | 内容超出 8 MiB 时 `mkfs.ext4` 失败；512 MiB 镜像容纳完整依赖层，写入超过 512 MiB 触发 `ENOSPC` |
| 在 hostPath 上使用 `mountPropagation: Bidirectional` 的 DaemonSet 可以把宿主挂载投影出来 | loop 挂载得以出现在宿主的 `/var/lib/sandbox-deps/mounts/current` |
| 消费 Pod 需要 `mountPropagation: HostToContainer` | 否则 Pod 启动后创建的挂载不可见 |
| 容器内 `/dev` 的 loop 节点不完整 | DaemonSet 在 `losetup` 之前用 `mknod` 创建缺失的 `/dev/loopN` |

## 架构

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

### 层内容与版本选择

`build-layer.sh` 解析 `config/allowlist.txt`，并针对白名单中的每个版本构建：

- `pip/versions/<ver>/wheelhouse`（供 `PIP_FIND_LINKS` 使用的离线 wheel）
- `python/<cpXX-glibc|musl>/<ver>/`（供 `PYTHONPATH` 使用的预构建 site-packages）

以及共享的 `npm/cache` 和按版本的 `npm/locks/<ver>` + `node/<ver>/node_modules`（预构建 Node 包）。Python 目标按 `python:<major>.<minor>` 镜像系列各构建一次（3.11 slim/alpine、3.12 slim、3.13 slim）。`deps-env.sh` 在容器启动时根据本地 Python ABI 和 libc 解析目标，因此同一份依赖层可以同时服务 glibc 和 musl 镜像。

版本按容器通过 `SANDBOX_DEPS_VERSION` 选择（`default` 由 `.default-version` 解析），这样 Pool 模板只需修改任务环境变量即可服务多个 SDK 版本。

### 白名单准入

`config/allowlist.txt` 会作为 `ALLOWLIST` 复制进镜像。DaemonSet 从 ConfigMap `sandbox-deps-layer-allowlist` 把同一份文件挂载到 `/etc/sandbox-deps/ALLOWLIST`，并在每个检查周期与 `<mount>/ALLOWLIST` 比对：

- 相等 -> `status.json` 状态为 `ready`，就绪探针通过
- 不一致或缺失 -> 卸载依赖层，状态为 `allowlist-mismatch`（或 `allowlist-missing`），就绪探针失败，Pod 看到挂载被移除

这使白名单成为节点上实际提供内容的准入控制；修改白名单需要用同一份文件重新构建依赖层镜像。

### 状态与可观测性

`/var/lib/sandbox-deps/status/status.json` 记录 `{state, sha256, loop, mount_point, options, message, updated_at}`；`status/events.log` 记录状态转换；`status/ready` 保存当前活跃镜像的 SHA 供就绪探针使用。守护进程在镜像 SHA 变化时重新挂载，并拒绝缺少 `.layer-ready`/`manifest.json` 的镜像。

### 环境变量接入

`deps-env.sh` 是容器内唯一的入口。它从不写入依赖层：可写状态只有 `/tmp` 下的 npm 索引覆盖层和 `/node_modules` 符号链接。利用 OpenSandbox execd 对 `EXECD_BOOTSTRAP_PRE_SCRIPT` 的支持，在 execd 启动前 source 该脚本，从而让导出变量传播到 execd 和沙箱命令；在 Pool/Pod 模板中也可以在入口脚本里直接 source。

### OpenSandbox 集成

Pool 模式（`extensions.poolRef`）拒绝在单次请求中追加卷，因此 hostPath 卷、只读挂载、`EXECD_BOOTSTRAP_PRE_SCRIPT` 和默认的 `SANDBOX_DEPS_VERSION` 位于 Pool 模板中；分配时的 `taskTemplate` env 覆盖版本。模板（专用 Pod）模式保留模板的卷/挂载，但会丢弃模板容器的 env（`batchsandbox_provider._merge_pod_spec_extras` 只复制卷、挂载和 securityContext），因此 env 必须在 create 请求中提供。

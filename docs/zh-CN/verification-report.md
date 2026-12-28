# 验证报告

[English](../verification-report.md) | 简体中文

环境：ubuntu 控制面节点 `extvdiadmin-vmware-virtual-platform`（10.254.254.105，Ubuntu 24.04）与 worker 节点 `k3s-103`（10.254.254.103，CentOS Stream 9），均为 k3s v1.30.5+k3s1、containerd。OpenSandbox chart 1.3.1（controller + server），execd release-1.3.1，task-executor release-1.3.1。

## 依赖层镜像

| 项目 | 值 |
|---|---|
| 镜像 | `/tmp/sdl/dist/layer.img`，512 MiB ext4，`-m 0` |
| SHA-256 | `7bd4445a94a8b691b4980aa039c85ee6dceb3277d32bab713c6ec1ff8fff4919` |
| 白名单 SHA-256 | `0160540409f0426723d1a2fe0f70401d673622a8de51085da6595f5aede91fca` |
| 内容 | 1.1.1 与 1.3.1 的 pip wheelhouse + site-packages（cp311-glibc/cp311-musl/cp312-glibc/cp313-glibc）；1.1.1 与 1.3.1 的 Node node_modules、npm 缓存与 lockfile |
| 构建 | `bash scripts/build-layer.sh`；内容必须放得下，否则 `mkfs.ext4` 失败（探测阶段 8 MiB 镜像拒绝了超过 8 MiB 的目录树） |

## DaemonSet 与节点挂载

- DaemonSet `sandbox-deps-layer` 在两个节点上均 2/2 Ready。每个节点只读挂载镜像：`findmnt` 显示 `ro,nosuid,nodev,noatime`，ubuntu 上为 `/dev/loop17`、k3s-103 上为 `/dev/loop3`。两个节点的 `status.json` 均报告 `state: ready` 及镜像 SHA。
- 白名单准入：把 ConfigMap `sandbox-deps-layer-allowlist` 替换为漂移内容后，守护进程卸载依赖层，日志记录 `allowlist mismatch ... layer not admitted`，状态变为 `allowlist-mismatch`，DaemonSet 就绪数降至 1/2。恢复 ConfigMap 后两个节点回到 `state: ready`，就绪 2/2。
- 镜像更新：用新的 SHA 替换 `layer.img` 会触发卸载 + 重新挂载，并更新两个节点的 `status/ready`、`status.json` 和挂载源。

## 消费 Pod 矩阵（6/6 通过，覆盖两个节点）

| 用例 | 节点 | 镜像 | 检查序列 |
|---|---|---|---|
| m1 | control-plane | python:3.11-slim | 默认 1.3.1：预置 import + 离线 pip 安装到 `/tmp` |
| m2 | k3s-103 | python:3.11-slim | 固定 1.1.1：预置 import + 离线 pip 安装 |
| m3 | control-plane | python:3.11-alpine | 默认 1.3.1，通过 musl 目标 |
| m4 | k3s-103 | python:3.12-slim | 1.3.1，通过 cp312-glibc 目标 |
| m5 | control-plane | node:24-bookworm | 默认 1.3.1：CJS require、ESM import、`npm ci`、ad-hoc `npm install` |
| m6 | k3s-103 | node:24-bookworm | 1.1.1：CJS require、ESM import、`npm ci`、ad-hoc `npm install` |

所有用例还验证了：对依赖层挂载的写入被拒绝（`CHECK layer-readonly`）；`/node_modules` 是指向预构建目录树的符号链接；npm 缓存的 `content-v2` 软链回只读依赖层，而索引位于 `/tmp`。

## 固定容量边界

- API Server 拒绝 `hostPath.sizeLimit`（1.30 上的未知字段）。
- 在 ext4 节点上，`emptyDir.sizeLimit` 对 20 MiB 限额不生效（10 MiB 写入成功）。
- 写满 loop 挂载的 ext4 增量/绑定测试镜像会在镜像边界返回 `No space left on device`；同一机制把 `layer.img` 限制在 512 MiB。

## OpenSandbox 端到端

- 安装 chart 1.3.1，server 配置 `allowed_host_paths = ["/var/lib/sandbox-deps"]`，BatchSandbox 模板文件包含只读 hostPath 卷和挂载。
- 模板（Pod）模式：create 请求的 `env` 携带层变量以及 `EXECD_BOOTSTRAP_PRE_SCRIPT` 和 `SANDBOX_DEPS_VERSION=1.1.1`；生成的 Pod 以 `EXECD_INIT=1`（execd 作为 init）运行，source 了 pre-script（`sourcing pre-script /opt/sandbox-deps/bin/deps-env.sh`），报告 `PY 1.1.1`、`PYTHONPATH=/opt/sandbox-deps/python/cp311-glibc/1.1.1` 以及白名单内容。create 返回 HTTP 202，Pod 进入 Running；通过 API 删除返回 204。
- 池模式：Pool `sandbox-deps-pool`（bufferMin/bufferMax 1）携带依赖层 hostPath 卷、只读挂载、`EXECD_BOOTSTRAP_PRE_SCRIPT` 和 `EXECD_ENVS`；带 `poolRef` 和 `taskTemplate` env `SANDBOX_DEPS_VERSION=1.1.1` 的 BatchSandbox 任务成功，Pod 日志为 `pooled-node-sdk 1.1.1` 和 `pooled-npm-ci 1.1.1`。
- API 池模式（`extensions.poolRef`）：创建的沙箱获得分配时 env，报告 `VER=1.1.1`、`PY 1.1.1`、`NODE 1.1.1`、`NODE_PATH` 指向 `node/1.1.1/node_modules`；删除返回 204。
- 观察到模板 env 被丢弃：server 的 BatchSandbox provider 复制模板的卷/挂载/securityContext，而模板容器 env 不会保留（测试 `TEMPLATE_ONLY not in env`）。因此依赖层 env 通过 create 请求的 `env` 传入。

## 未验证 / 限制

- 除只读挂载外，没有 kubelet 级别的按 Pod 层内容强制。
- 依赖层镜像分发为手工方式（`wget`/`cp` + SHA-256 校验），没有集群内分发控制器。
- 池模式 API 测试通过 Pod 模板 env 设置版本；通过 API `env` 的按分配版本覆盖由 server 透传到 `taskTemplate`（已在 BatchSandbox spec 中确认 env 列表包含 `SANDBOX_DEPS_VERSION`）。
- k3s 集群自身的 hostPath 消费需要 `mountPropagation: HostToContainer`；不带该设置的 Pod 看不到后挂载。

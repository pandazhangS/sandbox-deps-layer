# 路线图：后续优化方向

[English](../roadmap.md) | 简体中文

当前设计的依赖层分发是手工的、节点本地的。以下条目记录后续方向，目前均未实现。

## 1. 从 S3 或 PVC 恢复并分发依赖层镜像

当前需要人工通过带外方式（`scp`/`wget` 加 SHA-256 校验）把 `/var/lib/sandbox-deps/layer.img` 放到每个节点。后续可以在节点侧增加拉取步骤，从共享存储恢复镜像：

- **S3 / 对象存储**：把 `layer.img` 及其 SHA-256 发布到 bucket；DaemonSet 在首次启动或 SHA 变化时下载镜像，校验哈希后再采用。适用于多集群或跨地域发布，共享 bucket 作为事实来源。
- **PVC / 共享文件系统**：把 `layer.img` 存放在已有的 RWX PVC（NFS、CephFS）或只读卷快照中，节点守护进程在 loop 挂载前把镜像复制或流式写入本地磁盘。适合已经为预加载数据集预置共享 PVC 的集群。
- **去重**：两条路径都可以受益于内容寻址（以 SHA 命名对象），避免重复复制未变化的层，并按版本保存一份小型 manifest/index 对象。
- **清理/保留**：在磁盘上保留上一版镜像用于回滚，成功切换后再回收更早的 SHA 版本。

实现时需要保持的设计约束：

- 镜像必须保持为固定大小 ext4 文件，使容量上限仍在 `mkfs` 阶段生效。
- 守护进程在切换活跃挂载前必须校验 SHA-256 和白名单内容；拉取失败时保持之前的 ready 镜像（或把 `status.json` 置为错误状态）不受影响。
- 拉取应支持续传并受带宽/配额约束；当镜像已存在于预期路径时必须可以离线工作。

## 2. 无外部存储时的自动镜像分发

如果没有 S3/PVC，可以采用节点间方案：由控制面节点向 worker 节点分发（HTTP 服务或 rsync），由 DaemonSet 或一次性 Job 驱动，同样做 SHA 校验。这样可以去掉手工投放步骤，同时保持集群自包含。

## 3. 跨版本去重与增量层

`layer.img` 目前为每个 SDK 版本和 Python 目标都携带完整的 wheelhouse、site-packages 和 node_modules。后续可选方案：

- 通过层内内容寻址存储共享多个版本的公共 wheel/缓存，或把共享部分和版本相关部分拆成两个镜像并同时挂载（overlay 或两个 hostPath）。
- 构建按版本拆分的小镜像，让节点只挂载该节点工作负载需要的版本。
- 在磁盘上压缩镜像并在首次使用时解压，或在启动延迟比本地磁盘更敏感时通过 NBD/loop 实现 ext4 惰性加载。

## 4. 更广的生态覆盖

白名单格式与生态无关（`<ecosystem> <package> <version>...`），但构建脚本和 `deps-env.sh` 目前只实现了 pip 和 npm。后续可以增加：

- 根据实际池镜像补充更多 Python 目标（其他 `cpXX` / musl 变体）和 Node LTS 版本。
- 其他生态（例如 Go modules、apt 包），沿用相同的构建期白名单准入和节点期校验。
- 一个小型白名单校验工具（`scripts/check-allowlist.sh`），在长时间构建前发现拼写错误和重复条目。

## 5. OpenSandbox 集成加固

- 跟踪模板模式中 BatchSandbox 模板容器 `env` 被 server 丢弃的行为；要么把它文档化为稳定契约，要么在 server 侧提交修复，使模板 env 像卷/挂载一样被保留。
- 考虑 server 一等选项（例如在 Pool/模板渲染中支持依赖层 profile），避免用户每次 create 请求都要传 `SANDBOX_DEPS_*` 和 `EXECD_BOOTSTRAP_PRE_SCRIPT`。
- 每次分配的版本覆盖可以使用专门的 server 扩展字段，而不用依赖 `taskTemplate` env。

## 6. 可观测性与生命周期

- 将层状态（`status.json`）暴露为 Prometheus 指标或节点标签，便于对 `allowlist-mismatch`、镜像缺失或拉取失败告警。
- 增加上一版镜像的回滚支持，以及移除 loop 设备、挂载和 `/var/lib/sandbox-deps` 的干净卸载路径。
- 增加节点 drain/重启测试，确认 DaemonSet 会自动重新挂载，且带 `HostToContainer` 的消费 Pod 在重启后能看到挂载。

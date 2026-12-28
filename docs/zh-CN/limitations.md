# 限制

[English](../limitations.md) | 简体中文

- **Kubernetes 本身不强制该上限。** 容量限制由固定大小 ext4 文件系统强制执行，而非 Kubernetes 字段：`hostPath.sizeLimit` 不存在，`emptyDir.sizeLimit` 在 ext4 上也不生效。依赖层通过只读挂载拒绝写入；重新构建后超出容量的镜像会在 `mkfs` 阶段失败。
- **每节点一份镜像。** 每个节点都保存完整的依赖层镜像（本次验证中为 512 MiB）；没有去重或按需惰性加载。
- **镜像手工分发。** DaemonSet 不会拉取依赖层；节点需要通过带外方式获得 `/var/lib/sandbox-deps/layer.img`。镜像更新通过 SHA 检测并重新挂载。
- **白名单是内容准入，不是运行时拦截。** 修改包版本需要用同一份 `config/allowlist.txt` 重新构建镜像。若工作负载有网络访问且未启用离线配置，运行时 `pip install` 仍可能访问已配置的索引；`SANDBOX_DEPS_OFFLINE=1`（默认）会设置 `PIP_NO_INDEX` 和 `NPM_CONFIG_OFFLINE`，让工具链留在依赖层内。
- **只读 npm 缓存的细节。** 完全只读的 npm 缓存无法执行 ad-hoc 的 `npm install pkg@ver`；`deps-env.sh` 在 `/tmp` 中维护一个可写索引覆盖层来绕过该问题，每个容器会占用少量临时存储。
- **Python 目标按版本预构建。** 如果容器的 Python ABI/libc 不在依赖层中（或未构建对应 musl/glibc 变体），只能获得基于 `PIP_FIND_LINKS` 的离线 wheel 安装，而无法直接使用预构建的 `PYTHONPATH` site-packages。
- **Node ESM 依赖 `/node_modules`。** 解析依赖根路径的符号链接；以非 root 运行且对 `/` 无写权限的容器无法创建它，此时从任意目录做 ESM import 不可用（通过 `NODE_PATH` 的 CJS 仍可用）。
- **OpenSandbox 模板模式会丢弃模板容器 env。** 依赖层的 env 必须在 create 请求的 `env` 中传入；Pool 模式要求挂载和 env 位于 Pool 模板中，不支持为单次请求追加卷（`Pool mode does not support volumes`）。
- **挂载传播要求。** DaemonSet 需要 `privileged`，且 hostPath 以 `Bidirectional` 挂载；消费 Pod 需要 `mountPropagation: HostToContainer`。缺少后者时，Pod 启动后创建的挂载不可见。

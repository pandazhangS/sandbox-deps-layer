# sandbox-deps-layer

[English](README.md) | 简体中文

面向 Kubernetes 沙箱的节点本地只读依赖层，通过特权 DaemonSet 和固定大小的 ext4 镜像提供，经由 `hostPath` 消费。

Kubernetes 1.30 的 `hostPath` 卷不支持 `sizeLimit`，而 `emptyDir.sizeLimit` 在 ext4 文件系统上并不生效。本项目把依赖树固化进固定大小的 ext4 镜像，由 DaemonSet 在每个节点上只读 loop 挂载，并通过 `mountPropagation: Bidirectional` 把挂载传播到宿主 mount namespace，沙箱 Pod 只要使用普通的只读 `hostPath` 挂载（`mountPropagation: HostToContainer`）即可消费。

依赖层内置预构建的 Python `site-packages`、离线 pip wheelhouse、Node `node_modules`、离线 npm 缓存与 lockfile（覆盖多个 SDK 版本，支持默认版本与指定版本），以及 `bin/deps-env.sh`，通过普通环境变量将依赖层接入容器环境。

## 层内包含什么

```
<layer>/
  ALLOWLIST                               # 节点准入的精确白名单
  .default-version                        # 默认 SDK 版本（例如 1.3.1）
  .layer-ready                            # 节点守护进程检查通过后写入的标记
  manifest.json                           # 版本、目标、白名单、目录布局
  bin/deps-env.sh                         # 在沙箱内 source
  pip/versions/<ver>/wheelhouse/          # 各版本离线 pip wheel
  python/<cpXX-glibc|musl>/<ver>/         # 各目标/版本的预构建 site-packages
  node/<ver>/node_modules/                # 各版本的预构建 SDK node_modules
  npm/cache/                              # 共享离线 npm 缓存（_cacache）
  npm/locks/<ver>/                        # 各版本的 package.json + package-lock.json
```

## 白名单（唯一的依赖管理方式）

`config/allowlist.txt` 是唯一事实来源。格式：

```
<ecosystem> <package> <version>...
```

两端都会执行校验：

1. **构建期**（`scripts/build-layer.sh`）：只有白名单中的包和版本才会被打进镜像；该文件会作为 `ALLOWLIST` 复制进层内，并把 SHA-256 记录到 `manifest.json`。
2. **节点期**（`scripts/mount-layer.sh`）：DaemonSet 从 ConfigMap 把同一份白名单挂载到 `ALLOWLIST_FILE`（默认 `/etc/sandbox-deps/ALLOWLIST`）。守护进程在每个检查周期都会把它与 `<layer>/ALLOWLIST` 比对；不一致时卸载依赖层，把 `status.json` 置为 `allowlist-mismatch`，并拒绝提供依赖层（就绪探针失败），直到层内容与节点白名单重新一致。

白名单是对实际对外提供服务的层内容做准入控制；它不会拦截运行时未启用离线配置的任意包安装。

## 环境变量

由 `bin/deps-env.sh` 读取（依赖层默认路径 `/opt/sandbox-deps`）：

| 变量 | 默认值 | 含义 |
|---|---|---|
| `SANDBOX_DEPS_LAYER` | `/opt/sandbox-deps` | 容器内依赖层挂载路径 |
| `SANDBOX_DEPS_VERSION` | `default`（由 `.default-version` 解析） | SDK 版本目录选择器 |
| `SANDBOX_DEPS_OFFLINE` | `1` | 强制设置 `PIP_NO_INDEX=1`、`NPM_CONFIG_OFFLINE=true` |
| `SANDBOX_DEPS_LINK_NODE_MODULES` | `1` | 建立 `/node_modules` 符号链接，使 Node ESM 能解析 SDK |
| `SANDBOX_DEPS_NPM_CACHE` | `/tmp/sandbox-deps-npm-cache-<ver>` | 可写的 npm 缓存索引覆盖目录 |

为工具链导出的变量：`PYTHONPATH`（预构建 site-packages）、`PIP_FIND_LINKS` 和 `PIP_NO_INDEX`、`NODE_PATH`（预构建 node_modules）、`NPM_CONFIG_CACHE`、`NPM_CONFIG_OFFLINE`、`NPM_CONFIG_AUDIT`、`NPM_CONFIG_FUND`、`NPM_CONFIG_UPDATE_NOTIFIER`，以及 `SANDBOX_DEPS_ALLOWLIST`、`SANDBOX_DEPS_PYTHON_PATH`、`SANDBOX_DEPS_NODE_MODULES`。

说明：
- Node ESM 解析忽略 `NODE_PATH`，因此 `deps-env.sh` 通过 `/node_modules` 暴露预构建的 `node_modules`。项目级的 `./node_modules` 有意保持不动，以便 `npm install` / `npm ci` 能创建自己的可写目录树。
- 在只读缓存上执行 `npm install <pkg>@<ver>` 会因 npm 需要可写缓存索引而报 `ENOTCACHED`。`deps-env.sh` 把 `_cacache/index-v5` 复制到 `/tmp`，并把 `content-v2` 软链回只读依赖层，从而保持离线安装可用且依赖层始终只读。

## 快速开始

1. 在具备 Docker 的宿主机上构建依赖层镜像（可通过 `ALLOWLIST_FILE`、`PY_IMAGES`、`NODE_IMAGE`、`SIZE_MB`、`DEFAULT_VERSION` 覆盖默认白名单和镜像）：

   ```sh
   bash scripts/build-layer.sh
   # dist/layer.img（固定大小）, dist/layer.img.sha256, dist/layer.img.ext4info
   ```

2. 把 `dist/layer.img` 和 `layer.img.sha256` 放到每个节点的 `/var/lib/sandbox-deps/layer.img`（验证时使用的 HTTP 分发方式见 `docs/zh-CN/verification-report.md`）。

3. 渲染并应用清单：

   ```sh
   bash scripts/render-manifests.sh   # 需要 kubectl；生成 configmap.yaml + allowlist-configmap.yaml
   kubectl apply -f manifests/namespace.yaml \
     -f manifests/allowlist-configmap.yaml \
     -f manifests/configmap.yaml \
     -f manifests/daemonset.yaml
   ```

4. 在沙箱 Pod 中使用依赖层（参见 `examples/pod.yaml`、`examples/deployment.yaml`；OpenSandbox 的 Pool/模板模式见 `examples/opensandbox/`）：

   ```yaml
   volumeMounts:
     - name: sandbox-deps
       mountPath: /opt/sandbox-deps
       readOnly: true
       mountPropagation: HostToContainer
   volumes:
     - name: sandbox-deps
       hostPath:
         path: /var/lib/sandbox-deps/mounts/current
         type: Directory
   ```

   并在容器内执行：

   ```sh
   . /opt/sandbox-deps/bin/deps-env.sh
   ```

## OpenSandbox 集成

OpenSandbox 的 Kubernetes 运行时在两条路径上都支持该依赖层：

- **池模式**（`extensions.poolRef`）：不支持在单次请求中追加卷，因此 `hostPath` 挂载和 `EXECD_BOOTSTRAP_PRE_SCRIPT=/opt/sandbox-deps/bin/deps-env.sh` 放在 Pool 模板中；每次分配的版本选择通过 `taskTemplate` env（`SANDBOX_DEPS_VERSION`）完成。参见 `examples/opensandbox/pool.yaml` 和 `examples/opensandbox/pool-batchsandbox.yaml`。
- **模板 / 专用 Pod 模式**：BatchSandbox 模板文件携带卷和挂载（server 会合并模板的卷/挂载）；模板中的容器 env 不会被保留，因此需要在 create 请求的 `env` 中传入 `SANDBOX_DEPS_LAYER`、`SANDBOX_DEPS_VERSION` 和 `EXECD_BOOTSTRAP_PRE_SCRIPT`。参见 `examples/opensandbox/batchsandbox-template.yaml` 和 `examples/opensandbox/server-values.yaml`。

## 仓库结构

```
config/allowlist.txt           依赖白名单（唯一事实来源）
scripts/build-layer.sh         构建固定大小 ext4 依赖层镜像
scripts/mount-layer.sh         节点守护进程：白名单校验 + 只读 loop 挂载
scripts/deps-env.sh            容器内环境变量设置
scripts/render-manifests.sh    从脚本/白名单渲染 ConfigMap
manifests/                     Namespace、DaemonSet、渲染后的 ConfigMap
examples/                      Pod、Deployment 和 OpenSandbox 清单
docs/                          设计、社区调研、验证报告、限制、路线图（中文译文在 docs/zh-CN/）
```

参见 `docs/zh-CN/design.md`、`docs/zh-CN/community-survey.md`、`docs/zh-CN/verification-report.md`、`docs/zh-CN/limitations.md` 和 `docs/zh-CN/roadmap.md`。

## 许可证

Apache-2.0。参见 `LICENSE`。

# EKS 版本说明

更新日期：2026-12-30。版本和日期来自 AWS 文档，会持续变化，以[官方版本日历](https://docs.aws.amazon.com/eks/latest/userguide/kubernetes-versions.html)为准。

## 1. 本仓库基于哪个版本

| 组件 | 最低要求 | 本仓库实测 |
| --- | --- | --- |
| EKS / Kubernetes | <b>1.36</b>（Nitro Sandbox 的要求） | <b>1.37</b>，Auto Mode |
| Agent Sandbox 控制器 | Kubernetes 1.25，建议 1.29+ | v1.0.13 |
| 区域 | 所有 AWS 商业区域 | us-west-2 |

决定下限的是 Nitro Sandbox，不是 Agent Sandbox。1.36 满足官方要求，但本仓库没有在 1.36 上跑过。

<b>建议：</b>新建集群用 1.37；已有 1.36 集群可以直接用，不必为 Nitro Sandbox 再升级。

## 2. 各版本能不能用

| EKS 版本 | 支持状态（2026-12-30） | Nitro Sandbox | EKS 发布 | 标准支持截止 | 扩展支持截止 |
| --- | --- | --- | --- | --- | --- |
| <b>1.37</b> | 标准支持 | ✅ 本仓库实测 | 2026-10-01 | 2027-12-01 | 2028-12-01 |
| <b>1.36</b> | 标准支持 | ✅ 官方最低版本 | 2026-06-02 | 2027-08-02 | 2028-08-02 |
| 1.35 | 标准支持 | ❌ 需升级 | 2026-01-27 | 2027-03-27 | 2028-03-27 |
| 1.34 | 扩展支持 | ❌ 需升级 | 2025-10-02 | 2026-12-02 | 2027-12-02 |
| 1.33 | 扩展支持 | ❌ 需升级 | 2025-05-29 | 2026-07-29 | 2027-07-29 |
| 1.32 | 扩展支持 | ❌ 需升级 | 2025-01-23 | 2026-03-23 | 2027-03-23 |

标准支持为 EKS 发布后 14 个月，之后进入 12 个月的扩展支持，按集群小时额外收费。

低于 1.36 又暂时不能升级时，可以先用 [Kata Containers](kata-comparison.md)；Agent Sandbox 的 CRD 可以先用起来，升级后主要改 `runtimeClassName`。

## 3. 查看和指定版本

```shell
# 当前集群的 Kubernetes 版本、平台版本、是否 Auto Mode
aws eks describe-cluster --name $CLUSTER \
  --query 'cluster.{version:version,platform:platformVersion,autoMode:computeConfig.enabled}'

# 区域内可用版本和支持截止日期
aws eks describe-cluster-versions \
  --query 'clusterVersions[].[clusterVersion,status,endOfStandardSupportDate]' --output table

# 最终以集群里有没有 RuntimeClass 为准
kubectl get runtimeclass isolated-sandbox confidential-sandbox
```

- 用 eksctl 建集群必须显式写版本（`--version 1.37` 或配置文件里的 `version`），它的默认版本较旧
- 平台版本（`eks.N`）由 EKS 自动升级，不用手动管理
- 非 Auto Mode 集群即使是 1.36+ 也不自带 RuntimeClass，要自建 AMI 并手动创建，见[指南 3.3](guide.md)

## 4. 1.36 / 1.37 中与 Sandbox 有关的变化

| 版本 | 变化 | 对本方案的影响 |
| --- | --- | --- |
| 1.36 | User Namespaces GA | Nitro Sandbox <b>不支持</b> `hostUsers: false`，设了 Pod 起不来 |
| 1.36 | 需要 containerd 2.x（1.35 是最后支持 1.x 的版本） | 影响自建 AMI；Auto Mode 不用管 |
| 1.36 | `gitRepo` 卷彻底禁用 | 用它拉代码的 Agent 改用 init container |
| 1.37 | Auto Mode <b>新建</b>的 NodePool 默认 `consolidationPolicy` 由 `WhenEmptyOrUnderutilized` 改为 `Balanced`；内置 NodePool 也改为 `Balanced` 且不可修改 | 建议在自己的 NodePool 里显式写明。无论哪种策略，Warm Pool 和带工作区的 Pod 仍要加 `karpenter.sh/do-not-disrupt: "true"` |
| 1.37 | `SELinuxMount` 默认开启 | Auto Mode 节点启用了 SELinux。同节点上多个 Pod 以不同 SELinux 标签或特权级别共享同一个卷时，可能停在 `ContainerCreating`；每个 Sandbox 独占 `ReadWriteOncePod` 卷时不涉及共享 |

## 5. 从旧版本升级

1. 控制面一次只能升一个 minor 版本，例如 1.34 → 1.35 → 1.36
2. 每一步先看 EKS upgrade insights 和[版本说明](https://docs.aws.amazon.com/eks/latest/userguide/kubernetes-versions-standard.html)，处理弃用 API 和 add-on 兼容性
3. 升级节点。Auto Mode 节点由 EKS 滚动替换；托管和自管节点组要自己升级
4. 到 1.36 后确认 RuntimeClass 存在，用一个测试 Pod 验证，再迁移 Agent
5. 原地升级后 7 天内可以回滚一个 minor 版本。从 1.36 回到 1.35 就不再满足 Nitro Sandbox 的要求，回滚前先把 Sandbox 工作负载移走

升级会替换节点，Sandbox 不支持热迁移，节点被替换时，上面正在运行的会话会中断。先停止创建新会话，等现有会话结束，或把状态保存到外部存储。

## 来源

- [EKS Kubernetes 版本生命周期](https://docs.aws.amazon.com/eks/latest/userguide/kubernetes-versions.html)、[标准支持版本说明](https://docs.aws.amazon.com/eks/latest/userguide/kubernetes-versions-standard.html)、[平台版本](https://docs.aws.amazon.com/eks/latest/userguide/platform-versions.html)
- [EKS Sandboxing](https://docs.aws.amazon.com/eks/latest/userguide/sandboxing.html)、[EKS Auto Mode 发布说明](https://docs.aws.amazon.com/eks/latest/userguide/auto-change.html)
- [Agent Sandbox v1.0.13 README](https://github.com/kubernetes-sigs/agent-sandbox/blob/v1.0.13/README.md)

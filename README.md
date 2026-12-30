# EKS Agent Sandbox Guide

在 Amazon EKS 上用 **Nitro Sandbox + Agent Sandbox** 隔离运行 AI Agent 和模型生成代码：原理、实操步骤、可直接 apply 的 manifest，以及实测数据。

> A hands-on guide (in Chinese) to running AI agents and untrusted, model-generated code on Amazon EKS with Nitro Sandbox isolation and the Kubernetes Agent Sandbox controller.

## 背景

Agent 会执行模型生成的代码，这些代码应视为不可信。普通 Pod 与同节点的其他 Pod 共享 Linux kernel，一次容器逃逸就可能影响节点和其他租户。同时，Agent 会话有自己的生命周期：要快速启动、空闲时挂起、到期后回收，Deployment / Job 都不完全合适。

EKS 上有两个互补的组件，名字相近但职责不同：

| 组件 | 解决的问题 | 用法 |
| --- | --- | --- |
| **Nitro Sandbox**（EC2 / EKS 功能） | 隔离：每个 Pod 一个 Firecracker microVM，独立 guest kernel | `runtimeClassName: isolated-sandbox` |
| **Agent Sandbox**（[kubernetes-sigs/agent-sandbox](https://github.com/kubernetes-sigs/agent-sandbox)） | 生命周期：Warm Pool、Suspend / Resume、到期删除 | `Sandbox` / `SandboxClaim` 等 CRD |

## 推荐架构

```mermaid
flowchart LR
  U[用户会话] --> R
  subgraph EKS[EKS Auto Mode]
    subgraph A[namespace: agents]
      R["Reasoning tier<br/>isolated-sandbox<br/>独立 IAM role"]
    end
    subgraph X[namespace: agents-execution]
      P[SandboxWarmPool] -->|认领| S["Execution tier<br/>isolated-sandbox<br/>无网卡 / 无 AWS 身份 / 无 K8s Token"]
    end
    R -->|创建 SandboxClaim| P
    R -->|exec 送入代码| S
  end
  R -->|仅放行 DNS + 批准的 endpoint| B[Gateway / Amazon Bedrock]
```

负责推理的一层有身份和受限网络，执行代码的一层什么都没有。

## 内容

| 路径 | 说明 |
| --- | --- |
| [docs/choosing.md](docs/choosing.md) | 背景与选型：默认选 AgentCore，什么情况下改用 EKS + Agent Sandbox，混合用法 |
| [docs/guide.md](docs/guide.md) | 完整指南：架构、限制、集群准备、安全加固、排障 |
| [docs/lab.md](docs/lab.md) | 从建集群到清理的操作手册，含测试记录 |
| [docs/eks-versions.md](docs/eks-versions.md) | EKS 版本要求、支持周期、1.36 / 1.37 相关变化、升级步骤 |
| [docs/kata-comparison.md](docs/kata-comparison.md) | 与 Kata + Firecracker 的对比、决策树、迁移清单 |
| [docs/threat-model.md](docs/threat-model.md) | 各项控制能防什么、不能防什么，上线前检查 |
| [manifests/lab](manifests/lab) | Lab 用的 manifest（namespace `sandbox-test`） |
| [manifests/hardening](manifests/hardening) | 准入策略、RBAC、NetworkPolicy（namespace `agents` / `agents-execution`） |
| [manifests/comparison](manifests/comparison) | Nitro Sandbox 与 Kata + Firecracker 的等价模板 |
| [scripts/measure-startup.sh](scripts/measure-startup.sh) | 测量不同 RuntimeClass 的 Pod 启动时延 |

## 先看：是否应该用 AgentCore

**在 AWS 上运行 Agent，默认选 [Amazon Bedrock AgentCore](https://docs.aws.amazon.com/bedrock-agentcore/latest/devguide/what-is-bedrock-agentcore.html)。** 它同样为每个会话提供独立 microVM，但不需要管理集群。

**同时满足以下两条，再选 EKS + Agent Sandbox（本仓库的内容）：**

1. 公司有成熟的 K8s 运维经验
2. 有 AgentCore 满足不了的明确要求，例如：
   - 强制完全断网，或自定义 CNI、准入策略、service mesh
   - 需要 confidential 模式，对平台管理员也保密
   - 需要跨云可移植，或必须使用开源组件
   - Agent 必须并入现有 EKS 平台统一治理
   - 负载大且平稳，测算后确认 EKS 更划算
   - 目标区域没有所需的 AgentCore 组件

两者可以混用，例如 Agent 跑在 EKS，代码执行交给 AgentCore Code Interpreter。详见[背景与选型](docs/choosing.md)。

## EKS 版本

| EKS 版本 | 能否使用 Nitro Sandbox |
| --- | --- |
| **1.37** | ✅ 推荐，本仓库在此版本实测 |
| **1.36** | ✅ 官方最低版本，本仓库未实测 |
| 1.35 及以下 | ❌ 先升级，或暂用 Kata |

支持周期、版本差异和升级步骤见 [EKS 版本说明](docs/eks-versions.md)。

## 选 Nitro Sandbox 还是 Kata + Firecracker？

以下对比的前提是已决定在 K8s 上自建。

两边都用 Firecracker，差别在隔离由谁执行：Nitro Sandbox 是 Nitro System，Kata 是节点上的 KVM。

| | Nitro Sandbox | Kata + Firecracker |
| --- | --- | --- |
| 节点 | 普通 Nitro 实例，含 Graviton | metal，或 Intel 嵌套虚拟化 |
| EKS Auto Mode | 内置 | 不适用 |
| 运维 | AWS 负责（Auto Mode） | 自己维护 devmapper、runtime 和补丁 |
| 机密计算 | confidential 模式 + KMS attestation | 不支持 |
| 内存超卖 | 不支持 | 支持 |
| 可移植性 | 仅 AWS | 跨云、IDC |

**简单判断：** 只在 EKS 上跑就选 Nitro Sandbox；要跨云或集群低于 1.36 选 Kata；要 GPU 选 Kata + QEMU；要内存快照直接用 Firecracker on KVM。Firecracker 官方不建议在生产中用嵌套虚拟化运行。依据和细节见[完整对比](docs/kata-comparison.md)。

## 快速开始

前提：Kubernetes 1.36+ 的 EKS Auto Mode 集群（创建步骤见 [Lab 第 2–3 节](docs/lab.md)），请使用非生产账号。以下操作会拉起 EC2 和 EBS 并产生费用。

```shell
kubectl get runtimeclass          # 应有 isolated-sandbox / confidential-sandbox

# 1. NodePool 和对比 Pod
kubectl create ns sandbox-test
kubectl apply -f manifests/lab/01-nodepool.yaml
kubectl -n sandbox-test apply -f manifests/lab/02-hello.yaml
kubectl -n sandbox-test wait pod --all --for=condition=Ready --timeout=600s

# 2. Agent Sandbox 控制器
export AS_VERSION=v1.0.13         # 本仓库实测版本
kubectl apply --server-side -f https://github.com/kubernetes-sigs/agent-sandbox/releases/download/${AS_VERSION}/sandbox-with-extensions.yaml
kubectl -n agent-sandbox-system rollout status deploy/agent-sandbox-controller

# 3. 带 EBS 工作区的 Sandbox（可 Suspend / Resume）
kubectl apply --server-side -f manifests/lab/03-sandbox.yaml

# 4. Warm Pool，然后为一个会话认领 Sandbox（1 小时后自动删除）
kubectl apply --server-side -f manifests/lab/04-warm-pool.yaml
kubectl -n sandbox-test wait sandboxwarmpool/exec-pool --for=jsonpath='{.status.readyReplicas}'=3 --timeout=600s
DEADLINE=$(date -u -v+1H +%Y-%m-%dT%H:%M:%SZ 2>/dev/null || date -u -d '+1 hour' +%Y-%m-%dT%H:%M:%SZ)
sed "s/SHUTDOWN_TIME/$DEADLINE/" manifests/lab/05-claim.yaml.tmpl | kubectl apply --server-side -f -
```

验证方法见 Lab 第 4–7 节，清理见 [Lab 第 10 节](docs/lab.md#10-清理)。

## 实测结果

2026-12-08，us-west-2，EKS Auto Mode 1.37，m8g（Graviton4），Agent Sandbox v1.0.13。均为少量手工测试，不是 benchmark。

| 项 | 结果 |
| --- | --- |
| Sandbox Pod 冷启动（节点已有、镜像已缓存） | 3.0 s（普通 Pod 1.0 s） |
| Sandbox Pod 首次启动（含拉节点） | 约 33 s |
| 从 Warm Pool 认领 | ≤ 1 s |
| Resume（patch → Ready，含 EBS attach） | 约 16 s |
| `network-isolated` Pod 出网 | `Network is unreachable` |

未实测：EKS 1.36、CLI 建集群命令（实测时用控制台创建）、amd64（m8i）、准入策略与其他 hardening manifest、confidential 模式、Kata 和 AgentCore（对比内容来自公开文档）、v1.0.14 及以上版本。

## 容易踩的坑

- `SandboxClaim` 的 `shutdownPolicy` 默认是 `Retain`，会泄漏 Pod 和卷；设为 `Delete` 并配置 `shutdownTime`
- `SandboxTemplate` 的 `networkPolicyManagement` 默认 `Managed`，会生成放行公网的 NetworkPolicy；断网场景设为 `Unmanaged`
- Warm Pool 的 Pod 要加 `karpenter.sh/do-not-disrupt: "true"`，否则节点合并会清空预热池
- `network-isolated` Pod 只能用 exec 探针
- Suspend 会终止 Pod，只保留 PVC，内存和进程状态全部丢失
- EKS API endpoint 不要对 `0.0.0.0/0` 开放

## 声明

个人学习笔记与实测记录，不是 AWS 或 Kubernetes 官方文档；内容可能随版本变化，以[官方文档](https://docs.aws.amazon.com/eks/latest/userguide/sandboxing.html)为准。用于生产前请自行评审和测试。

## License

[MIT](LICENSE)

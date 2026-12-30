# EKS Agent Sandbox Guide

在 Amazon EKS 上用 **Nitro Sandbox + Agent Sandbox** 隔离运行 AI Agent 和模型生成代码：原理、实操步骤、可直接 apply 的 manifest，以及实测数据。

> A hands-on guide (in Chinese) to running AI agents and untrusted, model-generated code on Amazon EKS with Nitro Sandbox isolation and the Kubernetes Agent Sandbox controller.

## 背景

### 问题：Agent 会运行没人审过的代码

用户让 Agent "分析这个 CSV 并画图"，Agent 会让模型写一段 Python，然后直接执行。这段代码没有人审查过；如果 CSV 或网页里藏有恶意指令（prompt injection），执行的就可能是攻击者想要的代码。

把它放进普通 Pod 会遇到两类问题：

| 问题 | 具体表现 |
| --- | --- |
| **隔离不够** | 同节点的 Pod 共享 Linux kernel，一次容器逃逸就可能影响节点和其他用户；代码还可能访问内网、窃取凭证 |
| **生命周期不合适** | 每个会话要有自己的文件和进程；用户不愿等冷启动；多数时间空闲却占着资源；会话结束后容易忘记回收。Deployment 和 Job 都不是为此设计的 |

### 解法：两个互补的组件

它们名字相近，但解决的是不同问题，通常一起使用：

| 组件 | 负责 | 做什么 | 用法 |
| --- | --- | --- | --- |
| **Nitro Sandbox**（EC2 / EKS 功能） | 隔离 | 每个 Pod 一个 Firecracker microVM，独立 guest kernel | `runtimeClassName: isolated-sandbox` |
| **Agent Sandbox**（[kubernetes-sigs/agent-sandbox](https://github.com/kubernetes-sigs/agent-sandbox)） | 生命周期 | 预热池、挂起 / 恢复、到期删除 | `Sandbox` / `SandboxClaim` 等 CRD |

## 先判断：用 AgentCore 还是自建

**在 AWS 上运行 Agent，默认选 [Amazon Bedrock AgentCore](https://docs.aws.amazon.com/bedrock-agentcore/latest/devguide/what-is-bedrock-agentcore.html)。** 这是作者的选型建议，不是 AWS 官方结论。AgentCore Runtime 同样为每个会话提供独立 microVM，但不需要管理集群。

**同时满足以下两条，再选 EKS + Agent Sandbox（本仓库的内容）：**

1. 公司有成熟的 K8s 运维经验
2. 有 AgentCore 满足不了的明确要求，例如：
   - 执行环境必须完全没有网卡（AgentCore 有 Sandbox / VPC 网络模式可限制网络，先确认是否够用），或要用自己的准入策略、service mesh
   - 需要 confidential 模式，对平台管理员也保密
   - 需要上层 API 跨云可移植（Nitro Sandbox 仅限 AWS，换云时要更换隔离层），或必须使用开源组件
   - Agent 必须并入现有 EKS 平台统一治理
   - 负载大且平稳，测算后确认 EKS 更划算
   - 目标区域没有所需的 AgentCore 组件

两者可以混用，例如 Agent 跑在 EKS，代码执行交给 AgentCore Code Interpreter。详见[背景与选型](docs/choosing.md)。

## 使用场景

以下是在 EKS 上自建时的典型场景。做法由作者根据官方文档的能力整理，除 Lab 覆盖的部分外，没有逐个端到端验证。是否应该自建，先看上一节。

| 场景 | 例子 | 推荐做法 | 网络 |
| --- | --- | --- | --- |
| **代码解释器 / 数据分析** | 用户上传表格，Agent 写 Python 计算和画图 | Warm Pool，每会话认领一个 Sandbox，用完删除 | 完全断网 |
| **Coding Agent** | Agent 拉代码、改代码、跑测试，隔天继续 | `Sandbox` + EBS 工作区，空闲时 Suspend | 只放行 Git 和依赖源（按域名放行要用 Auto Mode 的 DNS-based policy，标准 NetworkPolicy 只认 IP） |
| **多租户 Agent 平台** | SaaS 为不同客户运行 Agent | 每会话一个 Sandbox，加准入策略和配额 | 按租户限制出口 |
| **后台任务** | 定时报告、自动代码评审 | 队列触发 Job，加 `isolated-sandbox`，跑完即退 | 按任务放行 |
| **运行第三方代码** | 用户提交的脚本、插件、不可信的构建任务 | 一次性 Sandbox Pod | 默认断网 |

**不适合的场景：**

- 只运行自己写的、经过评审的代码：普通 Deployment 通常就够
- Sandbox 内需要 GPU：Nitro Sandbox 不支持，把推理放到 Bedrock 或单独的 GPU Pod
- 需要保留内存状态的暂停恢复：Suspend 只保留磁盘

## 推荐架构

把"思考"和"执行"拆成两层：一次会话的过程：

1. 用户发来请求，Reasoning tier 调用模型，得到要执行的代码
2. Reasoning tier 创建 `SandboxClaim`，从预热池认领一个 Sandbox
3. 通过 `exec` 送入代码，在没有网卡的 Sandbox 里执行，取回输出
4. 会话结束后删除 Claim，Sandbox 一并销毁，预热池自动补充；忘记删除时由 `shutdownTime` 兜底

**注意：** 执行层断网不等于数据不会外泄，输出仍会回到有网络的推理层，见[威胁模型](docs/threat-model.md)。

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

## 从哪里开始读

- **还在选型**：[choosing.md](docs/choosing.md)
- **想动手试**：下面的[快速开始](#快速开始)，或完整的 [lab.md](docs/lab.md)
- **准备上生产**：[guide.md](docs/guide.md) 和 [threat-model.md](docs/threat-model.md)

全部内容：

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

**简单判断：** 只在 EKS 上跑就选 Nitro Sandbox；要跨云或集群低于 1.36 选 Kata；要 GPU 选 Kata + QEMU；要内存快照直接用 Firecracker on KVM。Firecracker 官方建议生产环境用裸金属或 Nitro Sandbox，而不是嵌套虚拟化。依据和细节见[完整对比](docs/kata-comparison.md)。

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

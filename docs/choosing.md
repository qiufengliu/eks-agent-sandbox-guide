# 背景与选型：AgentCore 与 EKS + Agent Sandbox

更新日期：2026-12-30。配额、区域等信息来自 AWS 公开文档，会持续变化；标注"判断"的是作者结论。本仓库没有实测 AgentCore。

## 结论

- <b>在 AWS 上默认选 AgentCore</b>（选型建议，属作者判断）：每会话 microVM 隔离，不用管集群，按实际用量计费
- <b>EKS + Agent Sandbox 是有明确理由时的选择</b>：公司有成熟的 K8s 运维经验，<b>并且</b>有 AgentCore 满足不了的要求（见第 5 节）
- 只有部分要求不满足时，先考虑混用（见第 6 节），不必整体自建

## 1. 为什么 Agent 需要专门的运行环境

Agent 与普通微服务有三点不同：

| 特点 | 带来的问题 | 需要的能力 |
| --- | --- | --- |
| 下一步由模型决定，还会执行模型生成的代码 | 行为不可预测，prompt injection 可能变成代码执行 | 独立 kernel、最小权限、出口控制 |
| 一个会话对应一份状态（文件、进程、依赖） | 请求不能随意分给任意副本 | 每会话独立环境、稳定标识、持久工作区 |
| 大部分时间在等人、等模型、等工具，然后突然并发 | 一直开着浪费，临时启动又慢 | 预热、挂起恢复、到期回收 |

第一点是<b>隔离</b>问题，后两点是<b>生命周期</b>问题。在 EKS 上分别由 Nitro Sandbox 和 Agent Sandbox 解决；AgentCore 则把两者打包成托管服务。

## 2. 在 K8s 上，为什么选 Agent Sandbox 而不是原生对象

| 方式 | 能做到 | 缺什么 |
| --- | --- | --- |
| Deployment | 无状态副本、滚动更新 | 会话不能绑定固定 Pod |
| StatefulSet | 稳定标识、持久卷 | 面向一组编号副本；每个会话单独创建、挂起、删除时不方便（判断） |
| Job | 一次性任务 | 没有多轮交互、预热、挂起恢复 |
| 直接创建 Pod + PVC | 完全可控 | 预热池、认领、过期清理、挂起恢复都要自己写 controller |
| <b>Agent Sandbox</b> | 单 Pod 稳定标识、持久卷、Warm Pool、Suspend / Resume、定时删除 | 自己不提供隔离，要配合 RuntimeClass |

选它的理由：

- <b>声明式标准 API</b>：Kubernetes SIG Apps 下的开源项目，不绑定云厂商
- <b>不绑定隔离技术</b>：Nitro Sandbox、Kata、gVisor 都能用，以后更换主要改 `runtimeClassName`
- <b>沿用现有平台</b>：GitOps、RBAC、准入策略、NetworkPolicy、监控都照常使用

要接受的代价：

- 控制器和 CRD 要自己升级，上游迭代很快（2026-12 就发布了 v1.0.13 到 v1.0.15 三个版本）
- Suspend 会终止 Pod，只保留磁盘，不保留内存
- Warm Pool 一直占用资源
- 它是编排层，会话路由、用户鉴权、记忆、可观测仍要自己搭

<b>不需要 Agent Sandbox 的情况：</b>

- Agent 只调用自己写好的工具，状态已外置：用 Deployment，加 `runtimeClassName: isolated-sandbox` 即可
- 队列触发的后台任务，跑完即退：用 Job + KEDA
- 会话很少，也不在意几秒冷启动：直接创建 Sandbox Pod

## 3. AgentCore 是什么

[Amazon Bedrock AgentCore](https://docs.aws.amazon.com/bedrock-agentcore/latest/devguide/what-is-bedrock-agentcore.html) 是一组可以单独使用的托管服务，不限定框架和模型。与本文直接相关的有：

| 组件 | 作用 | 在 EKS 方案里对应 |
| --- | --- | --- |
| Runtime | 托管运行 Agent，每会话一个 microVM | Nitro Sandbox + Agent Sandbox + 会话路由 |
| Code Interpreter | 托管的代码执行沙箱（Python / JavaScript / TypeScript） | Execution tier + Warm Pool |
| Browser | 托管浏览器 | 自建浏览器 Pod |
| Harness | 托管的 Agent 循环，一次 API 调用即可运行 | 自己写的 Agent 主程序 |
| Gateway / Identity / Memory / Observability | 工具接入、身份、记忆、可观测 | AgentGateway、Pod Identity、Valkey / pgvector、Prometheus 等 |

## 4. 对比：EKS + Agent Sandbox 与 AgentCore Runtime

| 维度 | EKS + Nitro Sandbox + Agent Sandbox | AgentCore Runtime |
| --- | --- | --- |
| <b>隔离</b> | 每 Pod 一个 microVM | 每会话一个 microVM |
| <b>需要运维的</b> | 集群、NodePool、控制器、策略 | 无节点和集群；Instances 类型会在你的账号里启动由 AWS 管理的 EC2 |
| <b>单会话时长</b> | 无平台固定上限；但节点会轮换（Auto Mode 最长 21 天），`shutdownTime` 由你定 | microVM 每次计算生命周期最长 8 小时，之后同一会话可在新 microVM 上继续；Instances 最长 14 天 |
| <b>空闲处理</b> | 自己触发 Suspend | 默认空闲 15 分钟终止，可配置 |
| <b>单会话规格</b> | 由实例规格决定 | microVM 默认 2 vCPU / 8 GB，V2 可配置到 8 vCPU / 32 GB |
| <b>GPU</b> | Sandbox 内不支持；同集群可跑非 Sandbox 的 GPU Pod | 文档只说明 Instances 支持 GPU 负载 |
| <b>冷启动</b> | 本仓库实测约 3 s，Warm Pool 认领 ≤ 1 s | V2 从快照恢复，官方称与并发和镜像大小无关；未实测 |
| <b>持久工作区</b> | EBS / EFS / S3 Files | 会话存储（Preview，空闲 14 天过期）、EFS、S3 Files、S3 |
| <b>网络</b> | 可以完全没有网卡；支持 NetworkPolicy；自选 CNI 需要非 Auto Mode 节点 | PUBLIC 或接入 VPC（ENI + security group）；Code Interpreter 另有 Sandbox 模式 |
| <b>并发</b> | 受集群和 EC2 配额限制 | 默认每账号活跃会话 5,000（us-east-1 / us-west-2）或 2,500（其他），可申请提高 |
| <b>计费</b> | 按节点付费，空闲的 Warm Pool 也计费；节点利用率越高越划算 | 按秒计实际 CPU / 内存用量，等待 I/O 时 CPU 不计费；Instances 为 EC2 费用 + 管理费 |
| <b>可移植性</b> | K8s API，可搬到其他云（隔离层需更换） | 镜像和代码可搬，会话与部署 API 是 AWS 专有 |
| <b>控制粒度</b> | 准入、sidecar、service mesh 可控；定制节点 OS 和 kernel 需要非 Auto Mode 节点 | 在服务提供的配置范围内 |

## 5. 怎么选

### 默认：AgentCore

没有下面列出的特殊要求时，直接用 AgentCore。以下场景优势尤其明显：

1. <b>要尽快上线</b>：会话隔离、身份、记忆、可观测都有现成服务
2. <b>流量低、波动大，或等待时间长</b>：按实际用量计费，没有常驻节点和预热池
3. <b>只缺一个代码执行沙箱</b>：直接用 Code Interpreter，Agent 本身在哪里运行都行
4. <b>要让 Agent 操作网页</b>：Browser 免去自己维护浏览器集群
5. <b>突发会话多、镜像又大</b>：V2 的快照启动不受镜像大小影响，不必估算 Warm Pool 容量
6. <b>缺少成熟的 K8s 运维经验</b>

### 例外：EKS + Agent Sandbox

<b>两个条件要同时满足。</b>

<b>条件一：公司有成熟的 K8s 运维经验。</b>Auto Mode 减轻了节点运维，但控制器升级、准入策略、网络策略、容量和排障仍要自己负责，而且这里的配置错误会直接变成安全问题，例如漏打 namespace 标签，不可信代码就可能跑在共享 kernel 上。自查：

- [ ] 已在生产环境运行 K8s，有专人负责和值班
- [ ] 能按期升级集群版本、add-on 和第三方控制器（CRD）
- [ ] 熟悉 RBAC、NetworkPolicy、准入策略，并有验证手段
- [ ] 会排查调度、Karpenter 扩缩容、CNI、CSI 问题
- [ ] 已有 GitOps、监控告警和审计日志
- [ ] 能管理多租户的配额与成本

<b>条件二：至少有一条 AgentCore 满足不了的要求。</b>以下为作者整理，AgentCore 更新较快，决定前请核对最新文档。

1. 执行环境必须完全没有网卡，或有特殊的 CNI、service mesh、sidecar、准入要求。只是要限制出网时，先评估 AgentCore Code Interpreter 的 Sandbox 模式，或 VPC 模式加 security group
2. 需要用 confidential 模式和 KMS attestation 对平台管理员保密（查阅的 AgentCore 文档中没有看到对应能力）
3. 需要多云 / 可移植，或必须用开源组件
4. Agent 必须并入现有 EKS 平台，沿用同一套 GitOps、策略和监控，或要与集群内服务低延迟交互
5. 会话时长、规格或并发超出 AgentCore 配额，且申请提高或改用 Instances 仍不够
6. 规模大且负载平稳，用自己的数据测算后确认 EKS 更划算
7. 目标区域没有所需的 AgentCore 组件，而 EKS Nitro Sandbox 可用

只满足条件一，不足以成为自建的理由：有 EKS 团队，也可以默认用 AgentCore。只满足条件二而缺少运维经验时，先考虑混用，或先补齐平台能力。

```mermaid
flowchart TD
  A[在 AWS 上运行 Agent] --> B{有 AgentCore<br/>满足不了的要求?}
  B -->|没有| R[默认: AgentCore]
  B -->|有| C{混用能解决?}
  C -->|能| M[混合: Agent 在 EKS<br/>其余用 AgentCore 组件]
  C -->|不能| D{有成熟的 K8s 运维经验?}
  D -->|没有| P[先补齐平台能力<br/>或调整要求]
  D -->|有| E{会执行不可信代码<br/>或需要会话生命周期管理?}
  E -->|是| H[EKS + Nitro Sandbox<br/>+ Agent Sandbox]
  E -->|否| G[Deployment<br/>+ isolated-sandbox]
```

## 6. 不是二选一：常见的混合用法

AgentCore 各组件可以独立使用，EKS 官方参考架构的 AWS services 路径本身就是混合方案。

| 组合 | 适合 |
| --- | --- |
| Agent 在 EKS，代码执行交给 Code Interpreter | 已有 EKS，但不想自己维护 execution tier 和 Warm Pool |
| Agent 与 Sandbox 都在 EKS，Gateway / Memory / Observability 用 AgentCore | 要控制计算和网络，外围组件想用托管 |
| 先用 AgentCore Runtime 上线，出现明确的限制或成本依据后再评估 EKS | 大多数新项目 |

为以后迁移留余地：Agent 做成标准容器镜像，会话状态放到外部存储，把"创建会话 / 执行代码 / 销毁会话"封装成一个内部接口，不让业务代码直接依赖 `SandboxClaim` 或 AgentCore SDK。

## 7. 怎么比较成本

不要只比单价，先统计这四个数：

1. 会话平均时长，以及其中<b>实际占用 CPU 的比例</b>
2. 峰值与平均并发会话数之比
3. 节点能达到的实际利用率（Nitro Sandbox 不能超卖内存；SMT 机型算力约折半）
4. 平台运维投入

经验判断：等待多、波动大时 AgentCore 占优；并发稳定、单节点装得满时 EKS 占优。以两边的实际账单为准，单价见 [AgentCore 定价](https://aws.amazon.com/bedrock/agentcore/pricing/)。

## 8. 区域差异

- <b>Nitro Sandbox on EKS</b>：文档声明支持所有 AWS 商业区域，没有提到中国区和 GovCloud
- <b>AgentCore</b>：各组件支持的区域不同。截至本文日期，[区域表](https://docs.aws.amazon.com/bedrock-agentcore/latest/devguide/agentcore-regions.html)中北京和宁夏区域支持 Runtime microVM V2（仅 ARM64）、Gateway、Identity、内置工具（Code Interpreter / Browser）和 Observability；不支持 Harness、Memory、Runtime Instances 和 Evaluations

在中国区部署前，先在目标区域确认功能可用，并确认所用模型的来源。

## 9. 其他选项

- <b>Lambda MicroVMs</b>：要托管的 microVM，但不需要 Agent 相关能力
- <b>ECS + Nitro Sandbox</b>：团队用 ECS 而不是 K8s，ECS task 也可以运行在 Nitro Sandbox 中
- <b>Kata / gVisor</b>：见 [Nitro Sandbox 与 Kata + Firecracker](kata-comparison.md)

## 来源

- [Agent Sandbox README](https://github.com/kubernetes-sigs/agent-sandbox/blob/v1.0.13/README.md)、[EKS：Manage the agent session lifecycle](https://docs.aws.amazon.com/eks/latest/userguide/agents-lifecycle.html)、[EKS：Overview of AI agents](https://docs.aws.amazon.com/eks/latest/userguide/agents.html)
- AgentCore：[Runtime 工作原理](https://docs.aws.amazon.com/bedrock-agentcore/latest/devguide/runtime-how-it-works.html)、[会话](https://docs.aws.amazon.com/bedrock-agentcore/latest/devguide/runtime-sessions.html)、[配额](https://docs.aws.amazon.com/bedrock-agentcore/latest/devguide/bedrock-agentcore-limits.html)、[文件系统](https://docs.aws.amazon.com/bedrock-agentcore/latest/devguide/runtime-persistent-filesystems.html)、[Code Interpreter](https://docs.aws.amazon.com/bedrock-agentcore/latest/devguide/code-interpreter-tool.html)、[VPC](https://docs.aws.amazon.com/bedrock-agentcore/latest/devguide/agentcore-vpc.html)
- [Amazon EC2 Nitro Sandboxes](https://docs.aws.amazon.com/AWSEC2/latest/UserGuide/amazon-ec2-nitro-sandboxes.html)

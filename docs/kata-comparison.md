# Nitro Sandbox 与 Kata + Firecracker：对比与选型

更新日期：2026-12-30。本文依据公开文档整理（来源见文末），<b>没有做过两者的对照性能测试</b>；标注"判断"的是作者结论，不是文档原文。

<b>前提：</b>本文只比较在 K8s 上自建时的隔离方案。在 AWS 上运行 Agent 默认选 AgentCore，见[背景与选型](choosing.md)。

## 1. 先看结论

| 你的情况 | 建议 |
| --- | --- |
| 只在 EKS 上跑 Agent / 不可信代码，没有特殊要求 | <b>Nitro Sandbox + Auto Mode</b> |
| 想用 Graviton，又不想用裸金属 | <b>Nitro Sandbox</b>（EC2 嵌套虚拟化目前仅支持 Intel） |
| 需要对节点管理员保密，并用 KMS attestation 放行密钥 | <b>Nitro Sandbox confidential 模式</b> |
| 多云 / IDC 要用同一套 runtime | <b>Kata</b> |
| Sandbox 内需要 GPU | <b>Kata + QEMU</b>（不是 Kata + Firecracker）；或把推理放到 Sandbox 外 |
| 需要 snapshot / restore、pause / resume，或内存超卖 | <b>直接用 Firecracker on KVM</b>（裸金属），自己做编排 |
| 集群版本低于 1.36，短期不能升级 | <b>Kata</b>，或先升级集群 |
| 已有稳定运行的 Kata 平台 | 不必急着迁；先用第 7 节的方法对比再决定 |
| 不想管节点和集群 | 考虑 AgentCore 等托管方案，见[背景与选型](choosing.md) |

```mermaid
flowchart TD
  A[需要隔离不可信代码] --> B{只在 AWS 上运行?}
  B -->|否| K[Kata Containers]
  B -->|是| C{Sandbox 内需要 GPU?}
  C -->|是| Q[Kata + QEMU<br/>或推理放到 Sandbox 外]
  C -->|否| D{需要内存快照 / 暂停恢复<br/>或内存超卖?}
  D -->|是| F[Firecracker on KVM<br/>裸金属 + 自建编排]
  D -->|否| E{EKS 1.36+?}
  E -->|否| U[升级集群, 或暂用 Kata]
  E -->|是| G{必须定制节点 OS 或用 Cilium?}
  G -->|否| N[Nitro Sandbox + Auto Mode]
  G -->|是| S[Nitro Sandbox + 自建 AMI 节点组]
```

## 2. 它们不是同一层的东西

"Firecracker 对比 Nitro Sandbox" 是个常见误解：<b>两边用的都是 Firecracker</b>，差别在谁来执行隔离。

| 层 | Nitro Sandbox on EKS | Kata + Firecracker |
| --- | --- | --- |
| 会话生命周期 | Agent Sandbox CRD（可选） | Agent Sandbox CRD（可选） |
| K8s 接入 | `runtimeClassName: isolated-sandbox` | `runtimeClassName: kata-fc` |
| containerd shim | `containerd-shim-nitro-sandbox-v2` | Kata shim |
| VMM | Firecracker | Firecracker |
| VMM 驱动的设备 | `/dev/nitro_enclaves` | `/dev/kvm` |
| <b>隔离由谁执行</b> | <b>Nitro System</b> | <b>节点的 KVM + 节点 kernel</b> |

```mermaid
flowchart LR
  subgraph N[Nitro Sandbox]
    direction TB
    NH[Nitro Hypervisor] --> NP[EC2 节点<br/>kubelet / containerd / Firecracker]
    NH --> NG1[Pod A guest kernel]
    NH --> NG2[Pod B guest kernel]
  end
  subgraph K[Kata + Firecracker, 虚拟机节点]
    direction TB
    KH[Nitro Hypervisor L0] --> KP[EC2 节点 L1<br/>KVM / Firecracker]
    KP --> KG1[Pod A guest kernel L2]
    KP --> KG2[Pod B guest kernel L2]
  end
```

Nitro Sandbox 的 guest 与节点平级；Kata 在普通 EC2 上是嵌套的 L2 guest。用 `.metal` 节点时 Kata 没有嵌套这一层，节点自己就是 KVM host。

## 3. 能力对比

| 维度 | Nitro Sandbox（EKS isolated 模式） | Kata + Firecracker |
| --- | --- | --- |
| <b>节点要求</b> | 普通 Nitro 虚拟机实例，启动时开 Nitro Enclaves；不支持 flex、metal 和多数最小规格 | `.metal`，或开启嵌套虚拟化的实例 |
| <b>CPU 架构</b> | Intel / AMD / Graviton | 嵌套虚拟化仅 Intel；AMD / Graviton 要用 metal。Kata 官方 Helm 的 Firecracker 示例 profile 目前只列了 amd64 |
| <b>Kubernetes 版本</b> | EKS 1.36+ | 无 EKS 特定版本门槛，以 Kata 支持范围为准 |
| <b>EKS Auto Mode</b> | 内置，无需安装 | 不适用（判断）：Auto Mode 节点 AMI 不可变、根文件系统只读、禁止 SSH / SSM，装不了 runtime |
| <b>安装</b> | Auto Mode 免安装；其他节点需自建 AMI | `kata-deploy` 装 shim 和 RuntimeClass；devmapper thin-pool 要自己在每个节点建好，并处理重启后的重建 |
| <b>containerd snapshotter</b> | Auto Mode 免配置；自建 AMI 按 EKS 文档配置 | 必须 devmapper（Firecracker 没有文件系统共享，镜像要以块设备进入 guest） |
| <b>CRI 兼容性</b> | 有明确的[限制清单](https://docs.aws.amazon.com/eks/latest/userguide/sandboxing-limitations.html) | Kata 文档标为 Partial；QEMU 等为 Full |
| <b>共享文件系统</b> | EFS 可用；EBS 不能多 Pod 共享 | 不支持 virtio-fs |
| <b>`hostNetwork`</b> | 不支持 | 不支持 |
| <b>`volumeMounts.subPath`</b> | 取决于卷类型，见 EKS 文档 | Kata 文档标为不支持 |
| <b>GPU / 设备直通</b> | 不支持 | 不支持；Kata + QEMU 支持 |
| <b>运行中调整 CPU / 内存</b> | 不支持，需重建 Pod | 不支持（无 CPU / 内存 hotplug） |
| <b>内存超卖</b> | 不支持：启动时一次性划走全部内存 | Firecracker on KVM 按需分配内存，VMM 层可超卖；在 Kata 上能利用多少取决于配置和 requests（判断） |
| <b>CPU 超卖</b> | 支持，Sandbox vCPU 总和 ≤ 节点 vCPU × 5 | 支持，无此固定配额 |
| <b>数量上限</b> | 每节点 vCPU × 5 个，且最多 896 个 | 无此固定配额，受资源限制 |
| <b>Snapshot / pause</b> | 不支持 | Firecracker on KVM 支持，但 Kata runtime 不提供 checkpoint / restore 命令 |
| <b>机密计算</b> | confidential 模式：节点读不到 guest 内存，NSM attestation 可接 KMS | Kata + Firecracker 不支持 TDX / SEV-SNP |
| <b>每 Pod 网络开关</b> | annotation 去掉网卡，另有带宽、DNS、conntrack 限制 | 没有对应 annotation，用 NetworkPolicy / CNI |
| <b>可移植性</b> | 仅 AWS | 跨云、IDC |
| <b>支持方</b> | AWS（EKS / EC2 功能） | 社区，自己负责排障和升级 |
| <b>附加费用</b> | Nitro Sandbox 本身不收费；用 Auto Mode 时有实例管理费 | 软件免费；嵌套虚拟化不加价；metal 规格通常较大，起步成本高 |

## 4. 安全边界怎么看

<b>Isolated 模式信任节点，和 Kata 类似。</b>EKS 文档说明 isolated 模式下父实例可信、guest 不可信，目标是保护节点和其他 Pod。所以不要把它理解成"节点管理员也看不到数据"，那是 confidential 模式。

EC2 文档中与之相似的是 direct 模式：父实例可以读写 guest 内存，信任模型等同于嵌套虚拟机。EKS 文档没有明说 isolated 就是 direct 模式，这里只作参考。

真正的差别是<b>被攻破时谁来兜底</b>：

| 问题 | Nitro Sandbox | Kata + Firecracker |
| --- | --- | --- |
| 容器逃逸到哪里 | guest kernel | guest kernel |
| guest 之间的隔离由谁执行 | Nitro System | 节点的 KVM 和 kernel |
| 谁负责给 hypervisor 打补丁 | AWS | 你（嵌套虚拟化文档明确：hypervisor、嵌套 VM 的安全由客户负责） |
| VMM 进程仍是攻击面吗 | 是，Firecracker 仍在节点上处理虚拟设备 | 是，同左；两边都可用 jailer 收紧 |

一个值得注意的上游立场：Firecracker 的[生产部署建议](https://github.com/firecracker-microvm/firecracker/blob/main/docs/prod-host-setup.md#nested-virtualization)写明，在虚拟机里运行 Firecracker（即嵌套虚拟化）没有经过充分测试，<b>生产环境建议用裸金属，或以 Nitro Sandbox 方式运行</b>。因此"Kata + Firecracker + 嵌套虚拟化"更适合开发测试；生产上选 Kata + Firecracker 时，优先考虑 metal（判断）。

## 5. 性能与成本

没有同条件数据，下面列出文档说明和作者判断：

- <b>vCPU 性能</b>：EC2 文档称 Nitro Sandbox 的 vCPU 为 EC2 实例级性能；对嵌套虚拟化，AWS 建议性能或时延敏感的负载评估裸金属
- <b>SMT 折半</b>：Intel / 多数 AMD 上，一个物理核同一时刻只跑一个 Nitro Sandbox，可用算力约为 vCPU 的一半；Graviton 不受影响。只比 vCPU 单价会算错
- <b>启动时延</b>：本仓库实测 Nitro Sandbox Pod 约 3 s，Warm Pool 认领 ≤ 1 s（m8g，少量手工测试）。Firecracker 官方的 < 125 ms 是 microVM 自身启动时间，不含调度、拉镜像、CNI，<b>不能和 Pod Ready 时间直接比</b>
- <b>密度</b>：Nitro Sandbox 不能超卖内存，通常内存先成为瓶颈；大量空闲会话时，Kata / Firecracker on KVM 理论上能放更多（判断，未测）
- <b>裸金属的起步成本</b>：metal 规格通常较大，小规模或波动大的负载利用率难保证
- <b>人力成本</b>：Kata 要自己维护节点镜像、devmapper、Kata / Firecracker 升级和 CVE 跟踪，对小团队往往比实例差价更大（判断）

## 6. 其他选项

| 方案 | 隔离方式 | 什么时候考虑 |
| --- | --- | --- |
| Kata + QEMU | KVM microVM，CRI 兼容性完整 | 需要 GPU、virtio-fs、TDX / SEV-SNP；AWS 官方迁移示例用的也是它 |
| gVisor | 用户态 kernel 拦截 syscall，不需要 `/dev/kvm` | 任意实例都能跑；需接受 syscall 兼容性和 I/O 开销，隔离边界不是硬件虚拟化 |
| 普通容器 + seccomp / user namespace | 共享节点 kernel | 只跑自己写的、经过评审的代码 |
| Lambda MicroVMs | 托管 microVM | 不想管理实例和网络 |

## 7. 用同一套 Agent Sandbox CRD 做对比和迁移

Agent Sandbox 不绑定 runtime，上层 `SandboxClaim` 的用法不变，主要改 Pod 模板：

| 字段 | Kata + Firecracker | Nitro Sandbox |
| --- | --- | --- |
| `runtimeClassName` | `kata-fc` | `isolated-sandbox` |
| 节点选择 | 指向 Kata 节点组 | RuntimeClass 自带 nodeSelector；按需加 NodePool toleration |
| 断网 | NetworkPolicy deny-all（依赖 CNI 强制执行） | `sandbox.amazonaws.com/network-isolated: "true"`，再加 NetworkPolicy 作第二道防线 |
| `resources` | requests / limits | Sandbox 按 <b>requests</b> 定大小，limits 再高也用不到 |
| 探针 | HTTP / TCP / exec | 断网 Pod 只能用 exec |

两份等价的模板见 [manifests/comparison](../manifests/comparison)。

迁移检查清单：

1. 集群升到 1.36+，新建 Nitro Sandbox 节点（Auto Mode NodePool 或专用节点组），<b>不要与 Kata 节点混用</b>：开了嵌套虚拟化的实例不能运行 Nitro Sandbox
2. 对照 EKS 限制清单检查 `hostUsers: false`、`hostPath`、`subPath`、huge pages、多 Pod 共享 EBS
3. 把 requests 改成实际需要的量；SMT 机型 CPU 按 2 的倍数
4. 检查默认限额：4096 出站连接、100 DNS QPS；压测对比前确认带宽、IOPS 类限制是否影响结果
5. 新旧两个 Warm Pool 并存，新会话逐步切到新 Pool，观察后再下线旧 Pool
6. 准入策略：迁移期同时允许两个 RuntimeClass，完成后收紧

对比启动时延（Pod 会创建在当前集群，结束后自动删除）：

```shell
scripts/measure-startup.sh runc 5                 # 普通 Pod 基线
scripts/measure-startup.sh isolated-sandbox 5
scripts/measure-startup.sh kata-fc 5              # 需已安装 Kata
```

要完整测 CPU / 磁盘 / 网络，用 AWS 的 [migrate-to-eks-nitro-sandbox](https://github.com/aws-samples/sample-eks-nitro-sandbox/tree/main/examples/isolation/migrate-to-eks-nitro-sandbox) 示例。它对比的是 Kata + QEMU、gVisor 和 Nitro Sandbox，<b>不包含 Kata + Firecracker</b>。

## 8. 在 EKS 上装 Kata + Firecracker 需要做什么

只列关键点，未实测：

1. 托管节点组，选 `.metal`；或选支持的 Intel 机型，在 launch template 里设置 `CpuOptions.NestedVirtualization=enabled`
2. 每个节点准备 containerd devmapper thin-pool，确认 `ctr plugins ls | grep devmapper` 为 `ok`，并保证重启后恢复
3. 用 Kata release 里的 `try-kata-fc.values.yaml` 安装 `kata-deploy`，得到 `kata-fc` RuntimeClass
4. 按 [Kata 文档](https://github.com/kata-containers/kata-containers/blob/main/docs/how-to/how-to-use-kata-containers-with-firecracker.md)验证 guest kernel 与节点不同

## 9. 来源

- [Amazon EC2 Nitro Sandboxes](https://docs.aws.amazon.com/AWSEC2/latest/UserGuide/amazon-ec2-nitro-sandboxes.html)、[EC2 嵌套虚拟化](https://docs.aws.amazon.com/AWSEC2/latest/UserGuide/amazon-ec2-nested-virtualization.html)
- [EKS Sandboxing considerations](https://docs.aws.amazon.com/eks/latest/userguide/sandboxing-limitations.html)、[EKS Auto Mode](https://docs.aws.amazon.com/eks/latest/userguide/automode.html)
- [Firecracker：Nitro Sandboxes compared with KVM microVMs](https://github.com/firecracker-microvm/firecracker/blob/main/docs/nitro-sandboxes/comparison-with-kvm.md)、[Production host setup](https://github.com/firecracker-microvm/firecracker/blob/main/docs/prod-host-setup.md)
- [Kata：Virtualization design](https://github.com/kata-containers/kata-containers/blob/main/docs/design/virtualization.md)、[Hypervisors](https://github.com/kata-containers/kata-containers/blob/main/docs/hypervisors.md)、[Limitations](https://github.com/kata-containers/kata-containers/blob/main/docs/Limitations.md)
- [AWS sample：从 Kata / gVisor 迁移](https://github.com/aws-samples/sample-eks-nitro-sandbox/tree/main/examples/isolation/migrate-to-eks-nitro-sandbox)

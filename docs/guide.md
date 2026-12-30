# EKS Agent Sandbox 指南

更新日期：2026-12-30。基于 EKS 用户指南 Agents / Sandboxing 章节、kubernetes-sigs/agent-sandbox v1.0.10 / v1.0.13 和 aws-samples/sample-eks-nitro-sandbox 整理；2026-12-08 在 us-west-2 的 Auto Mode 集群上实测了第 4–7 节，结果见 [Lab 手册第 9 节](lab.md#9-测试记录)。

适用范围：AWS 商业区域（示例为 us-west-2）。

# 1. 概念与架构

## 1.1 两个 "Sandbox" 的区别

EKS 文档里有两个容易混淆的 Sandbox，它们是叠加关系，不是二选一：

| 名称 | 是什么 | 负责什么 | 怎么用 |
| --- | --- | --- | --- |
| Nitro Sandbox | EC2 Nitro 提供的硬件隔离，每个 Pod 运行在独立的 Firecracker microVM 中，有独立 guest kernel | 隔离：容器逃逸只能到达 guest kernel，碰不到节点和其他 Pod | Pod 设置 `runtimeClassName: isolated-sandbox`（或 `confidential-sandbox`） |
| Agent Sandbox | Kubernetes SIG Apps 项目 kubernetes-sigs/agent-sandbox，提供 `Sandbox` 等 CRD 和控制器 | 生命周期：单 Pod 稳定标识、Warm Pool、Suspend / Resume、定时删除 | 安装控制器后创建 `Sandbox` / `SandboxClaim`，Pod 模板里引用上面的 RuntimeClass |

一句话：Nitro Sandbox 管「隔离」，Agent Sandbox 管「生命周期」。

## 1.2 Nitro Sandbox 原理

- 节点上 containerd 调用 `containerd-shim-nitro-sandbox-v2`，为每个 Pod 启动一个 Firecracker microVM（一级 guest，不是嵌套虚拟化），Nitro Hypervisor 隔离 CPU / 内存
- guest 内由 `nitro-sandbox-agent` 和独立的 containerd 运行容器；同一 Pod 内多个容器共享一个 Sandbox
- 每个 Pod 可带一个 Cedar policy（pod annotation），在 guest 内强制执行镜像准入、exec、日志、挂载等权限
- 两种模式：

| 模式 | RuntimeClass | 信任模型 | 运维可见性 | 场景 |
| --- | --- | --- | --- | --- |
| Isolated | `isolated-sandbox` | 节点可信，guest 不可信 | exec / logs / stats 正常；IMDS（仅 region/AZ）和 Pod Identity 可用 | 运行模型生成代码、不可信代码（Agent 默认用这个） |
| Confidential | `confidential-sandbox` | 节点不可信，guest 是信任边界 | 禁止 exec / stdin / 进程列表；policy 锁定全部准入字段 | 防集群 / 节点管理员读取数据；需配合 KMS attestation（PCR 条件） |

- 去掉网络：Pod annotation `sandbox.amazonaws.com/network-isolated: "true"`，guest 启动时没有网卡（无 DNS / NTP / IMDS / Pod Identity），exec / cp / logs 走 vsock 控制通道仍可用，`kubectl port-forward` 不可用。<b>这不是绝对隔离</b>：guest 内的 vsock 通道仍能到达 guest 内监听的端口

## 1.3 Agent Sandbox CRD

控制器最新 v1.0.13（2026-12-03，实测版本），EKS 参考实现固定 v1.0.10；镜像 `registry.k8s.io/agent-sandbox/agent-sandbox-controller:<版本>`，命名空间 `agent-sandbox-system`。

| CRD | API Group / Version | 作用 | 谁创建 |
| --- | --- | --- | --- |
| `Sandbox` | `agents.x-k8s.io/v1beta1` | 一个长期运行的单 Pod，稳定名称，可带 `volumeClaimTemplates` 工作区；`operatingMode: Running / Suspended` | 平台 / GitOps |
| `SandboxTemplate` | `extensions.agents.x-k8s.io/v1beta1` | Warm Pool 使用的 Pod 模板（镜像、资源、网络隔离 annotation、`networkPolicyManagement`） | 平台团队 |
| `SandboxWarmPool` | `extensions.agents.x-k8s.io/v1beta1` | 预热 N 个 Ready 的 Sandbox（`replicas` + `sandboxTemplateRef`） | 平台团队 |
| `SandboxClaim` | `extensions.agents.x-k8s.io/v1beta1` | 一个会话：从 Warm Pool 认领一个 Sandbox（`warmPoolRef` 必填），带 `lifecycle` 过期策略 | Agent 运行时按会话动态创建 |

SDK：Python `pip install k8s-agent-sandbox`；Go `sigs.k8s.io/agent-sandbox/clients/go/sandbox`。

## 1.4 EKS 上 Agent 的参考架构

EKS 用户指南新增了 Agents 章节，参考实现为 [aws-samples/sample-eks-docs](https://github.com/aws-samples/sample-eks-docs) 的 `agents` 目录（Terraform + Argo CD）。基础设施由以下积木组成：

| 积木 | EKS 功能 | 作用 |
| --- | --- | --- |
| 隔离 | Nitro Sandbox（`isolated-sandbox`） | 每个 Agent Pod 独立 guest kernel |
| 身份 | EKS Pod Identity，每个 Agent 一个 IAM role | 按 Agent 授权、审计、吊销 |
| 出口边界 | NetworkPolicy（Auto Mode 强制执行，strict 模式） | 只允许 DNS + 批准的目的地 |
| Agent 定义 | `Agent` CR（kro + ACK EKS Capabilities 组合） | 一个对象生成 IAM role、NetworkPolicy、工作负载 |
| 交付 | Argo CD EKS Capability | GitOps 同步组件和 Agent |
| 生命周期 | Agent Sandbox 控制器 | `Sandbox` / Warm Pool / Suspend |

推荐的两层拆分（运行模型生成代码时）：

| 属性 | Reasoning tier（大脑） | Execution tier（手） |
| --- | --- | --- |
| RuntimeClass | `isolated-sandbox` | `isolated-sandbox` |
| 网络 | 只放行 Gateway 或 Bedrock | 无网卡（network-isolated） |
| AWS 身份 | 自己的 IAM role（Bedrock 权限） | 无 |
| K8s API Token | 有，仅限对 execution 命名空间的 claim / exec | 无 |
| 状态 | 外置（S3 checkpoint / Valkey） | 临时 + 共享工作区 |

外围组件两条路径可按层混搭：

| 层 | 开源路径 | AWS 托管路径 |
| --- | --- | --- |
| Egress Gateway | AgentGateway | AgentCore Gateway |
| 会话状态 | Valkey | ElastiCache Serverless for Valkey |
| 语义记忆 | pgvector / Mem0 | S3 Vectors / AgentCore Memory |
| 可观测 | Prometheus + Grafana + Langfuse | CloudWatch + X-Ray（ADOT） |
| 评估 | Strands Evals + Langfuse | AgentCore Evaluations |

<b>注意：</b>参考实现里的 Terraform / GitOps 模板和大部分开源组件不在 EKS 支持范围内，只是示例；EKS Auto Mode、EKS Capabilities、Pod Identity、Nitro Sandbox 这些功能本身受支持。

## 1.5 与 Kata + Firecracker 的区别

两者都是每个 Pod 一个 Firecracker microVM，区别在底层由谁隔离：Kata + Firecracker 走节点上的 KVM，EC2 虚拟机节点需要嵌套虚拟化（或直接用 bare metal）；Nitro Sandbox 走 Nitro Enclaves driver，microVM 与父实例平级，由 Nitro Hypervisor 隔离。

| 维度 | Nitro Sandbox | Kata + Firecracker |
| --- | --- | --- |
| 隔离边界 | Nitro Hypervisor | 节点的 KVM |
| 节点 | 多数 Nitro 机型，含 Graviton、AMD；不支持 flex 和 metal | metal，或开启嵌套虚拟化的实例（仅 Intel） |
| EKS Auto Mode | 内置 | 不适用：需定制节点 OS（\*） |
| 自管节点运维 | 自建 AMI + Enclave + mempool | 自装 Kata + devmapper snapshotter |
| 机密计算 | confidential 模式 + KMS attestation | 该组合没有对应的 Nitro / KMS attestation |
| 共享存储 | EFS，在 guest 内挂载 | 不支持 virtio-fs，以块设备为主 |
| GPU 直通 / 在线调整 CPU、内存 | 不支持 | 不支持；需要 GPU 可换 Kata + QEMU |
| Snapshot / pause | 不支持 | Firecracker on KVM 支持，但通常要绕过 Kata 直接使用（\*） |
| 密度上限 | 每 vCPU 最多 5 个，单实例最多 896 个 | 无此固定配额，受 CPU / 内存限制（\*） |
| 可移植性 | 仅 AWS | 跨云、IDC |

（\*）为推断，未逐项查证，也没有做过 Kata 对照实测。

- EKS 上跑 Agent：选 Nitro Sandbox + Auto Mode；多云 / IDC、K8s 低于 1.36、需要 GPU：选 Kata
- Agent Sandbox CRD 对两者都适用，主要改 `runtimeClassName`；`sandbox.amazonaws.com/` annotation 只对 Nitro Sandbox 生效，Kata 上断网要另做
- 开启嵌套虚拟化的实例不能用 Nitro Sandbox，两者要分开节点组

参考：[Amazon EC2 Nitro Sandboxes](https://docs.aws.amazon.com/AWSEC2/latest/UserGuide/amazon-ec2-nitro-sandboxes.html)、[Kata Containers virtualization](https://github.com/kata-containers/kata-containers/blob/main/docs/design/virtualization.md)

# 2. 前提条件与限制

## 2.1 版本、区域、实例类型

- Kubernetes <b>1.36+</b>，所有商业区域
- 节点：<b>EKS Auto Mode（推荐，零配置）</b>，或托管 / 自管节点组 + 自建 Nitro Sandbox AMI + launch template 开启 `EnclaveOptions.Enabled=true`
- <b>Nitro Enclaves 必须开启</b>：Nitro Sandbox 是通过父实例上的 Nitro Enclaves 驱动创建的，实例启动时不开 Enclave，节点不会上报 Sandbox 容量；Auto Mode 自动开启。开启 Enclave 后不能再用嵌套虚拟化，不需要编写或运行 Enclave 应用
- 实例类型：Nitro Enclaves 支持的实例的子集；<b>不支持 flex 和 burstable（t3 / t4g 等）</b>，各族通常不支持最小规格（如 m8i.large、m8g.medium）和 metal。新建优先选 8 代：Graviton4 m8g / c8g / r8g，x86 m8i / c8i / r8i（均在支持列表内）
- Auto Mode 暂不支持 r5a / r5ad / m5ad，FIPS AMI、GPU / Neuron AMI、多 NUMA 实例也不会被选为 Sandbox 节点
- 节点是否可用看标签 `eks.amazonaws.com/nitro-sandbox=true`。实测 Auto Mode 只在为 Sandbox Pod 拉起的节点上启用 Sandbox，为普通 Pod 拉起的同型号节点标签为 `false`

```shell
aws ec2 describe-instance-types --instance-types m8g.xlarge m8i.xlarge \
  --query 'InstanceTypes[].[InstanceType,NitroEnclavesSupport,VCpuInfo.DefaultThreadsPerCore]' --output table
kubectl get nodes -L eks.amazonaws.com/nitro-sandbox,node.kubernetes.io/instance-type
```

## 2.2 容量规划

- 密度：单节点所有 Sandbox 的 vCPU 总和 ≤ 节点 vCPU × 5，Sandbox 数量 ≤ 节点 vCPU × 5；通常内存先成为瓶颈
- SMT 实例（Intel / 大部分 AMD，ThreadsPerCore=2）：core scheduling 使实际可用算力约为 vCPU 的一半，CPU 请按 2 的倍数申请；<b>Graviton（ThreadsPerCore=1）不受影响，优先选</b>
- 启动时延：已有节点、镜像已缓存时 Sandbox Pod 约 3.2–3.7 秒 Ready（普通 Pod 约 0.8 秒）；从 Warm Pool 认领约 0.8 秒。实测（m8g）：Sandbox Pod 3.0 秒、普通 Pod 1.0 秒、认领 ≤ 1 秒、需要新节点时约 30–70 秒
- 每个 Pod 都要设置 resources requests，否则得到很小的默认 Sandbox，exec 时可能被杀

## 2.3 主要功能限制

| 限制 | 处理 |
| --- | --- |
| `hostNetwork: true` 无法启动；`hostPID` / `hostIPC` 只作用于 guest 内 | 去掉这些设置 |
| 不支持 GPU / 设备直通 | 模型推理用 Bedrock 或非 Sandbox 的 GPU Pod |
| kubelet HTTP / TCP 探针对 network-isolated Pod 必然失败 | 用 exec 探针 |
| `kubectl port-forward` 只能到达监听 Pod IP / 0.0.0.0 的服务 | 服务绑定 `0.0.0.0` |
| EBS 卷不能多 Pod 共享，运行中不能扩容 | `ReadWriteOncePod`；共享用 EFS / S3 Files |
| `hostPath` 指向 guest 自己的文件系统 | 改用 configMap / secret / PVC |
| IMDS 只返回 region / AZ / partition 等 | AWS 凭证用 Pod Identity |
| 不支持 user namespace（`hostUsers: false`）、in-place resize、huge pages 请求 | 删除对应设置 / 重建 Pod |
| 单 Pod 出站连接 4096、DNS 100 QPS（上限 512） | annotation `sandbox.amazonaws.com/conntrack-limit`、`sandbox.amazonaws.com/dns-packets-per-second` |
| emptyDir / 可写层用量显示为 0 | 设置 ephemeral-storage 限制，或 `emptyDir.medium: Memory` + `sizeLimit` |

# 3. 集群准备

## 3.1 Auto Mode 与非 Auto Mode 对比

Pod 侧写法（`runtimeClassName`、annotation）和 Agent Sandbox CRD 完全一样，区别在于谁来准备能跑 Sandbox 的节点：

| 维度 | Auto Mode | 非 Auto Mode（托管 / 自管节点组、自装 Karpenter） |
| --- | --- | --- |
| 节点 AMI | 内置 Nitro Sandbox runtime | 自建 AMI：AL2023 kernel ≥ 6.18.51 + shim + Firecracker + containerd 2.x + guest image（EIF），内核参数 `nitro_enclaves.mempool` |
| Nitro Enclaves | 自动 | launch template 必须 `EnclaveOptions.Enabled=true` |
| RuntimeClass | 自带 `isolated-sandbox` / `confidential-sandbox` | 不自带，每个集群手动 apply（见 3.3） |
| 节点标签 | 自动 `eks.amazonaws.com/nitro-sandbox=true` | 自己通过 `--node-labels` 打 |
| 调度与扩容 | Sandbox Pod 提交后按需拉起可用实例 | 节点组预先规划容量；自建 Karpenter 不会为纯 Sandbox Pod 扩容（#9904） |
| 实例选择 | 自动排除不支持的实例，建议再用 NodePool 限定 | 自己保证只用支持的实例，选错 Pod 一直 Pending |
| 节点内存 | 由 Auto Mode 管理 | mempool 预留大部分内存给 Sandbox（示例 `95%-1G`），普通 Pod 可用内存很少，节点应专用 + taint |
| 升级与补丁 | AWS 负责，节点最长 21 天自动轮换 | 每次 runtime / guest image / EKS 版本更新都要重建 AMI 并滚动节点组 |
| 定制能力 | 不能定制 OS；FIPS / GPU / Neuron AMI、多 NUMA 不支持；r5a / r5ad / m5ad 暂不可用 | OS 可选 AL2023 / Ubuntu / Bottlerocket，可用 Cilium |
| NetworkPolicy | 内置执行，支持 strict 模式 | VPC CNI network policy agent 或 Cilium |
| EBS 工作区 | 内置 CSI（`ebs.csi.eks.amazonaws.com`），需自建 StorageClass | 装 EBS CSI add-on（`ebs.csi.aws.com`） |
| Pod Identity / LB | 内置 | 装 `eks-pod-identity-agent` add-on、LBC |
| EKS Agents 参考实现 | 基于 Auto Mode，可直接用 | 需要自己改造 |
| 费用 | EC2 + Auto Mode 每实例管理费 | 只有 EC2，但 AMI 构建和运维人力成本高 |

建议：实验、跟官方参考实现、新平台用 Auto Mode；必须定制 OS / FIPS、用 Cilium、已有成熟节点运维体系时才选非 Auto Mode。

## 3.2 方式 A：新建 EKS Auto Mode 集群（推荐）

用 eksctl 配置文件创建，显式指定网络和 API endpoint 访问范围。只写 `eksctl create cluster --enable-auto-mode` 会新建一个 VPC（192.168.0.0/16 + NAT），而且 API endpoint 对 0.0.0.0/0 开放；eksctl 默认版本较老，版本也要显式写。

复用已有 VPC（节点放私有子网，子网需经 NAT 出网，至少两个 AZ）：

```shell
export CLUSTER=agent-sandbox-lab REGION=us-west-2
export VPC_ID=vpc-xxxxxxxx
export SUBNET_A=subnet-aaaaaaaa SUBNET_B=subnet-bbbbbbbb      # 私有子网，分属 ${REGION}a / ${REGION}b
export MY_IP=$(curl -s https://checkip.amazonaws.com)/32

cat > cluster.yaml <<EOF
apiVersion: eksctl.io/v1alpha5
kind: ClusterConfig
metadata:
  name: $CLUSTER
  region: $REGION
  version: "1.37"
vpc:
  id: $VPC_ID
  subnets:
    private:
      ${REGION}a: { id: $SUBNET_A }
      ${REGION}b: { id: $SUBNET_B }
  clusterEndpoints:
    publicAccess: true
    privateAccess: true
  publicAccessCIDRs: ["$MY_IP"]          # 不要用 0.0.0.0/0
autoModeConfig:
  enabled: true                           # 默认创建 general-purpose / system NodePool 和 node role
EOF
eksctl create cluster -f cluster.yaml
```

没有现成 VPC 时，删掉 `vpc.id` 和 `vpc.subnets`，由 eksctl 新建 VPC（保留 `publicAccessCIDRs`）。用 aws-cli 创建的完整步骤（含最小权限 node role）见 [Lab 手册](lab.md) 3.1–3.2。

```shell
# Auto Mode 集群自带两个 RuntimeClass，无需安装
kubectl get runtimeclass
# NAME                   HANDLER
# confidential-sandbox   confidential-sandbox
# isolated-sandbox       isolated-sandbox
```

## 3.3 方式 B：托管节点组 + 自建 AMI

不使用 Auto Mode 时：

1. 用 upstream `amazon-eks-ami` Packer 流程构建 AL2023 AMI（`enable_pod_isolation=true`），或 Ubuntu 24.04 / Bottlerocket 变体
2. 节点组 launch template 设置 `EnclaveOptions.Enabled=true`（只选支持的实例类型不够，不开 Enclave 节点不会上报 Sandbox 容量）
3. 节点打标签 `eks.amazonaws.com/nitro-sandbox=true`（如节点组 `--node-labels`），建议单独的、带 taint 的 Sandbox 节点组
4. <b>手动创建 RuntimeClass</b>：非 Auto Mode 集群不自带（已实测：1.37 非 Auto Mode 集群 `kubectl get runtimeclass` 返回 No resources found），也不在 AMI 里，每个集群 apply 一次：

```yaml
apiVersion: node.k8s.io/v1
kind: RuntimeClass
metadata:
  name: isolated-sandbox
handler: isolated-sandbox
overhead:
  podFixed:
    memory: 256Mi
    eks.amazonaws.com/nitro-sandbox: "1"
scheduling:
  nodeSelector:
    eks.amazonaws.com/nitro-sandbox: "true"
---
apiVersion: node.k8s.io/v1
kind: RuntimeClass
metadata:
  name: confidential-sandbox
handler: confidential-sandbox
overhead:
  podFixed:
    memory: 512Mi
    eks.amazonaws.com/nitro-sandbox: "1"
scheduling:
  nodeSelector:
    eks.amazonaws.com/nitro-sandbox: "true"
```

<b>注意：</b>RuntimeClass 的 overhead 包含扩展资源 `eks.amazonaws.com/nitro-sandbox: "1"`（每个 Sandbox 占一个 slot）。自建 Karpenter 在节点启动前看不到这个资源，只有 Sandbox Pod 时<b>不会触发扩容</b>（aws/karpenter-provider-aws#9904，NodeOverlay 仍为 alpha）。纯 Sandbox 工作负载用托管节点组，或 Auto Mode。

步骤见 EKS 文档 [Create and update a Nitro Sandbox AMI](https://docs.aws.amazon.com/eks/latest/userguide/sandboxing-ami-create-update.html)，以及 sample-eks-nitro-sandbox 的 `examples/setup/al2023-ami`、`examples/setup/ubuntu-ami`。

## 3.4 （Auto Mode）给 Agent 单独建 NodePool

RuntimeClass 自带调度约束，Auto Mode 会自动拉起可用节点；但为了避免拉到不支持的实例、并优先 Graviton，建议给 Agent 单独建 NodePool：

```yaml
apiVersion: karpenter.sh/v1
kind: NodePool
metadata:
  name: agent-sandbox
spec:
  template:
    spec:
      nodeClassRef:
        group: eks.amazonaws.com
        kind: NodeClass
        name: default
      requirements:
        - key: kubernetes.io/arch
          operator: In
          values: ["arm64"]                 # Graviton：每核 1 线程，无 SMT 折半
        - key: eks.amazonaws.com/instance-family
          operator: In
          values: ["m8g", "c8g", "r8g"]       # Graviton4；x86 用 m8i / c8i / r8i（去掉上面 arm64 条件）
        - key: eks.amazonaws.com/instance-size
          operator: In
          values: ["xlarge", "2xlarge", "4xlarge"]   # 避开不支持的 medium / large / metal-*
      taints:
        - key: agents
          value: "true"
          effect: NoSchedule
  limits:
    cpu: "64"
```

使用该 NodePool 的 Pod 需要加对应 toleration（`agents=true:NoSchedule`，第 4、6、7 节示例已包含）。toleration 只是允许调度，要固定到该 NodePool 需再加 `nodeSelector: { karpenter.sh/nodepool: agent-sandbox }`。镜像需要有 arm64 版本。

# 4. 运行第一个 Nitro Sandbox Pod

## 4.1 Isolated Pod

```yaml
apiVersion: v1
kind: Pod
metadata:
  name: hello-sandbox
spec:
  runtimeClassName: isolated-sandbox   # 启用 Nitro Sandbox 只需这一行
  tolerations:                         # 允许调度到 3.4 的 NodePool
    - { key: agents, operator: Equal, value: "true", effect: NoSchedule }
  containers:
    - name: hello
      image: public.ecr.aws/amazonlinux/amazonlinux:2023
      command: ["sh", "-c"]
      args:
        - |
          echo "product: $(cat /sys/class/dmi/id/product_name)"
          echo "kernel:  $(uname -r)"
          echo "disks:   $(ls /sys/block | tr '\n' ' ')"
          sleep infinity
      resources:
        requests: { cpu: "1", memory: 512Mi }
        limits:   { cpu: "1", memory: 512Mi }
```

```shell
kubectl apply -f hello-sandbox.yaml
kubectl wait pod/hello-sandbox --for=condition=Ready --timeout=300s
kubectl logs hello-sandbox
# 与普通 Pod 对比：磁盘为 virtio vd*；kernel 版本号可能与节点相同（实测都是 6.18.62），但是独立的 guest kernel，uname -a 的 build 号不同
```

## 4.2 无网络的 Pod（运行不可信代码）

```yaml
apiVersion: v1
kind: Pod
metadata:
  name: hello-nonet
  annotations:
    sandbox.amazonaws.com/network-isolated: "true"
spec:
  runtimeClassName: isolated-sandbox
  tolerations:                         # 允许调度到 3.4 的 NodePool
    - { key: agents, operator: Equal, value: "true", effect: NoSchedule }
  containers:
    - name: hello
      image: public.ecr.aws/docker/library/python:3.12-slim
      command: ["sleep", "infinity"]
      resources:
        requests: { cpu: "1", memory: 512Mi }
```

```shell
kubectl apply -f hello-nonet.yaml
kubectl exec hello-nonet -- python3 -c 'print(sum(range(10)))'          # 45
kubectl exec hello-nonet -- python3 -c 'import socket; socket.create_connection(("1.1.1.1",443),timeout=3)'
# OSError: [Errno 101] Network is unreachable
```

## 4.3 Deployment / Job 等控制器

`runtimeClassName` 和所有 `sandbox.amazonaws.com/` annotation 必须写在 <b>Pod 模板</b>里（`spec.template.spec`、`spec.template.metadata.annotations`），写在 Deployment 自身的 metadata 上会被忽略。

```shell
kubectl get pods -l app=my-app -o custom-columns='NAME:.metadata.name,RUNTIME:.spec.runtimeClassName'
```

# 5. 安装 Agent Sandbox 控制器

```shell
export AS_VERSION=v1.0.13   # 本文实测版本；更新版本见下方说明；EKS 参考实现、AWS 示例固定用 v1.0.10
kubectl apply -f https://github.com/kubernetes-sigs/agent-sandbox/releases/download/${AS_VERSION}/sandbox-with-extensions.yaml
kubectl -n agent-sandbox-system rollout status deploy/agent-sandbox-controller

kubectl get crd | grep agents.x-k8s.io
# sandboxclaims.extensions.agents.x-k8s.io
# sandboxes.agents.x-k8s.io
# sandboxtemplates.extensions.agents.x-k8s.io
# sandboxwarmpools.extensions.agents.x-k8s.io
```

<b>版本说明：</b>截至 2026-12-30 上游最新为 v1.0.15，本文未在其上实测。升级前先看 [release notes](https://github.com/kubernetes-sigs/agent-sandbox/releases)：v1.0.14 把 Service selector 改为 `agents.x-k8s.io/sandbox-uid`；v1.0.15 新增 `persistentVolumeClaimRetentionPolicy`，可在删除 Sandbox 时保留 PVC。

只要核心 `Sandbox`、不要 Warm Pool 时可以只装 `sandbox.yaml`；生产建议固定版本并纳入 GitOps。

# 6. Sandbox：单个长期运行的 Agent（含 Suspend / Resume）

适合「一个 Agent 一个进程、状态放在工作区」的场景。这是 EKS 参考实现 `Agent` CR 的默认形态（`runtime: sandbox`）。

## 6.1 StorageClass

Auto Mode 自带 EBS CSI，但<b>不会创建 StorageClass</b>：

```yaml
apiVersion: storage.k8s.io/v1
kind: StorageClass
metadata:
  name: agents-gp3
provisioner: ebs.csi.eks.amazonaws.com
volumeBindingMode: WaitForFirstConsumer
allowedTopologies:
  - matchLabelExpressions:
      - key: eks.amazonaws.com/compute-type
        values: ["auto"]
parameters:
  type: gp3
  encrypted: "true"
```

## 6.2 创建 Sandbox

```yaml
apiVersion: agents.x-k8s.io/v1beta1
kind: Sandbox
metadata:
  name: agent-demo
  namespace: agents-execution
spec:
  operatingMode: Running            # Running | Suspended
  podTemplate:
    metadata:
      annotations:
        sandbox.amazonaws.com/network-isolated: "true"
        karpenter.sh/do-not-disrupt: "true"     # 挂载单 attach EBS 时固定节点
    spec:
      runtimeClassName: isolated-sandbox
      tolerations:                              # 允许调度到 3.4 的 NodePool
        - { key: agents, operator: Equal, value: "true", effect: NoSchedule }
      containers:
        - name: workspace
          image: public.ecr.aws/docker/library/busybox:1.36
          command: ["sh", "-c", "echo boot $(date -u) kernel $(uname -r) >> /workspace/boots.log; cat /workspace/boots.log; exec sleep infinity"]
          volumeMounts:
            - name: workspace          # 与 volumeClaimTemplates 同名，不要再写 spec.volumes
              mountPath: /workspace
          resources:
            requests: { cpu: "1", memory: 768Mi }
  volumeClaimTemplates:               # 创建后不可修改
    - metadata:
        name: workspace
      spec:
        accessModes: ["ReadWriteOncePod"]   # 不要用 ReadWriteOnce
        storageClassName: agents-gp3
        resources:
          requests:
            storage: 10Gi
```

```shell
kubectl create ns agents-execution
kubectl apply -f agent-demo.yaml
kubectl -n agents-execution get sandbox agent-demo
kubectl -n agents-execution logs agent-demo      # Pod 名与 Sandbox 同名
```

## 6.3 Suspend / Resume

Suspend 是<b>终止 Pod</b>（不是暂停）：计算停止计费，`Sandbox` 和 EBS 卷保留（EBS 继续计费）；内存、进程、工作区以外的文件全部丢失。

```shell
# Suspend
kubectl -n agents-execution patch sandbox agent-demo --type merge -p '{"spec":{"operatingMode":"Suspended"}}'
kubectl -n agents-execution wait --for=delete pod/agent-demo --timeout=120s   # Pod 按 grace period 终止，实测约 39s
kubectl -n agents-execution get sandbox agent-demo -o jsonpath='{range .status.conditions[*]}{.type}={.status}/{.reason}{"\n"}{end}'
# v1.0.13：Suspended=True/PodTerminated、PodScheduled=False/PodAbsent、Ready=False/SandboxSuspended
kubectl -n agents-execution get pvc                   # workspace-agent-demo 仍为 Bound

# Resume：新 Pod（新 UID、新 guest）挂载同一个卷
kubectl -n agents-execution patch sandbox agent-demo --type merge -p '{"spec":{"operatingMode":"Running"}}'
kubectl -n agents-execution wait --for=create pod/agent-demo --timeout=120s
kubectl -n agents-execution wait pod/agent-demo --for=condition=Ready --timeout=300s   # 实测 patch → Ready 约 16s（含 EBS attach）
kubectl -n agents-execution logs agent-demo           # boots.log 多了一行
```

删除 `Sandbox` 会连带删除 PVC 和 EBS 卷（ownerReference），v1.0.13 上保留数据只能用 Suspend（v1.0.15 起可设 `persistentVolumeClaimRetentionPolicy.whenDeleted: Retain`，未实测）。

# 7. Warm Pool + SandboxClaim：每个会话一个 Sandbox

适合会话执行模型生成代码、会话之间不能共享内核的场景。

## 7.1 Template + Pool

```yaml
apiVersion: extensions.agents.x-k8s.io/v1beta1
kind: SandboxTemplate
metadata:
  name: exec-template
  namespace: agents-execution
spec:
  networkPolicyManagement: Unmanaged        # 必改：默认 Managed 会生成放行公网的 NetworkPolicy
  podTemplate:
    metadata:
      annotations:
        sandbox.amazonaws.com/network-isolated: "true"
        karpenter.sh/do-not-disrupt: "true"   # 防止节点合并把预热 Pod 清空
    spec:
      runtimeClassName: isolated-sandbox
      automountServiceAccountToken: false
      tolerations:                            # 允许调度到 3.4 的 NodePool
        - { key: agents, operator: Equal, value: "true", effect: NoSchedule }
      containers:
        - name: exec
          image: public.ecr.aws/docker/library/python:3.12-slim
          command: ["sleep", "infinity"]
          resources:
            requests: { cpu: "1", memory: 1Gi }
---
apiVersion: extensions.agents.x-k8s.io/v1beta1
kind: SandboxWarmPool
metadata:
  name: exec-pool
  namespace: agents-execution
spec:
  replicas: 3                 # 按「同时开始的会话数」而不是峰值容量设置
  sandboxTemplateRef:
    name: exec-template
```

```shell
kubectl apply -f warm-pool.yaml
kubectl -n agents-execution wait sandboxwarmpool/exec-pool --for=jsonpath='{.status.readyReplicas}'=3 --timeout=600s
kubectl -n agents-execution get sandboxwarmpool exec-pool
# NAME        READY   DESIRED
# exec-pool   3       3
```

N 个活跃会话实际占用 N + replicas 个 Sandbox。

## 7.2 按会话创建 Claim

```yaml
apiVersion: extensions.agents.x-k8s.io/v1beta1
kind: SandboxClaim
metadata:
  name: session-1234                 # 用会话 ID 命名，便于追踪遗留会话
  namespace: agents-execution
spec:
  warmPoolRef:
    name: exec-pool
  lifecycle:
    shutdownPolicy: Delete           # Delete | DeleteForeground | Retain；默认 Retain 会泄漏 Pod 和卷，必须改
    shutdownTime: "SHUTDOWN_TIME"    # 占位符，创建时替换为：会话开始时间 + 最长允许时长（UTC）
    ttlSecondsAfterFinished: 3600
```

Claim 字段说明（按 v1.0.13 CRD 核对）：

| 字段 | 说明 |
| --- | --- |
| `warmPoolRef.name` | 必填。v1.0.13 的 Claim 只能引用 Warm Pool，不能直接引用 Template；不想预热就用 `replicas: 0` 的 Pool，或者直接创建 `Sandbox` |
| `lifecycle.shutdownPolicy` | `Delete` / `DeleteForeground`（等子资源删完再删 Claim）/ `Retain`（默认） |
| `lifecycle.shutdownTime` | 会话截止时间，到点按 shutdownPolicy 处理，是防止遗留会话的主要机制 |
| `lifecycle.ttlSecondsAfterFinished` | 只在 Pod 变成 Succeeded / Failed（`Finished=True`）后计时。v1.0.13 起 `Finished` 会持久保留，<b>Suspend 期间 TTL 继续计时并可能删掉 Sandbox 和 PVC</b>；用 kubectl drain / 删 Pod 不再触发 Finished |
| `env` | 注入环境变量，受 Template `envVarsInjectionPolicy`（默认 Disallowed）限制 |
| `additionalPodMetadata` | 给 Pod 加 labels / annotations |
| `volumeClaimTemplates` | 持久工作区，需 Template `volumeClaimTemplatesPolicy: Allowed`；带卷的 Claim 不会从池里认领，而是冷启动 |

```shell
# 最长允许 2 小时；兼容 Linux 和 macOS 的 date
SHUTDOWN_TIME=$(date -u -d '+2 hours' +%Y-%m-%dT%H:%M:%SZ 2>/dev/null || date -u -v+2H +%Y-%m-%dT%H:%M:%SZ)
sed "s/\"SHUTDOWN_TIME\"/\"$SHUTDOWN_TIME\"/" session-claim.yaml | kubectl apply -f -
kubectl -n agents-execution wait sandboxclaim/session-1234 --for=condition=Ready --timeout=60s
POD=$(kubectl -n agents-execution get sandboxclaim session-1234 -o jsonpath='{.status.sandbox.name}')

echo 'print(sum(range(10)))' > /tmp/task.py
kubectl -n agents-execution cp /tmp/task.py $POD:/tmp/task.py
kubectl -n agents-execution exec $POD -- python3 /tmp/task.py

# 会话结束
kubectl -n agents-execution delete sandboxclaim session-1234
```

## 7.3 快速认领 vs 持久工作区（二选一）

| 目标 | Template | 结果 |
| --- | --- | --- |
| 快速认领 | 不带卷 | 约 0.8 秒拿到 Sandbox；Suspend 后什么都不留，状态放会话缓存或 S3 |
| 持久工作区 | Claim 加 `volumeClaimTemplates`（Template 需 `volumeClaimTemplatesPolicy: Allowed`） | 不能从 Warm Pool 认领，每次冷启动 |

默认选快速认领。

## 7.4 注意事项

- 池里所有 Sandbox 用 Template 的 ServiceAccount 身份，认领不会改变身份；需要按租户区分权限时，每个身份一个 Pool，或按需创建不走 Pool
- 修改 `SandboxTemplate` 后，Warm Pool 默认 `updateStrategy: OnReplenish`，只有新补充的 Pod 用新模板，Claim 可能拿到旧模板的 Pod；设 `updateStrategy.type: Recreate` 会替换未认领的旧 Pod（AWS 示例用 Argo Rollouts 排空重预热）
- v1.0.12 起 Warm Pool 可设 `readinessGracePeriodSeconds`（≥ 30，默认 5m），超时未 Ready 的预热 Pod 会被清理
- Warm Pool 可以用 KEDA 按 `SandboxClaim` 数量自动伸缩 `replicas`（见 sample 的 `warm-pool-autoscaling-keda`）
- 度量认领耗时不要用 Claim 的 Ready `lastTransitionTime`：它沿用被认领 Sandbox 原来的 Ready 时间（实测早于 Claim 创建 85 秒）；可对比 Claim 与池内新补充 Sandbox 的 `creationTimestamp`，或在客户端计时
- 镜像：执行层镜像要预装全部依赖（network-isolated 的 Sandbox 无法 `pip install`）；用 m8g 时需要 arm64 / 多架构镜像（`docker buildx build --platform linux/amd64,linux/arm64`）；模型生成的代码在运行时通过 exec / cp 送入，不需要打包

# 8. 安全加固

## 8.1 准入策略：Agent 命名空间强制 Sandbox

RuntimeClass 只是约定，必须用准入策略强制，并且用 Deny（不是 Audit）、`failurePolicy: Fail`：

```yaml
apiVersion: admissionregistration.k8s.io/v1
kind: ValidatingAdmissionPolicy
metadata:
  name: agents-sandbox-required
spec:
  failurePolicy: Fail
  matchConstraints:
    resourceRules:
      - apiGroups: [""]
        apiVersions: ["v1"]
        operations: ["CREATE", "UPDATE"]
        resources: ["pods"]
  variables:
    - name: runtimeClass
      expression: "has(object.spec.runtimeClassName) ? object.spec.runtimeClassName : ''"
  validations:
    - expression: "variables.runtimeClass in ['isolated-sandbox', 'confidential-sandbox']"
      message: "pod must set spec.runtimeClassName to isolated-sandbox"
    - expression: "!has(object.spec.hostNetwork) || !object.spec.hostNetwork"
    - expression: "!has(object.spec.hostPID) || !object.spec.hostPID"
    - expression: "!has(object.spec.hostIPC) || !object.spec.hostIPC"
---
apiVersion: admissionregistration.k8s.io/v1
kind: ValidatingAdmissionPolicyBinding
metadata:
  name: agents-sandbox-required
spec:
  policyName: agents-sandbox-required
  validationActions: ["Deny"]
  matchResources:
    namespaceSelector:
      matchLabels:
        eks-agents/admission: enforce
---
# 仅 Execution 命名空间：强制无网卡（Reasoning tier 需要网络，不能套用）
apiVersion: admissionregistration.k8s.io/v1
kind: ValidatingAdmissionPolicy
metadata:
  name: agents-network-isolated-required
spec:
  failurePolicy: Fail
  matchConstraints:
    resourceRules:
      - apiGroups: [""]
        apiVersions: ["v1"]
        operations: ["CREATE", "UPDATE"]
        resources: ["pods"]
  validations:
    - expression: "has(object.metadata.annotations) && 'sandbox.amazonaws.com/network-isolated' in object.metadata.annotations && object.metadata.annotations['sandbox.amazonaws.com/network-isolated'] == 'true'"
      message: "pod must set annotation sandbox.amazonaws.com/network-isolated to \"true\""
---
apiVersion: admissionregistration.k8s.io/v1
kind: ValidatingAdmissionPolicyBinding
metadata:
  name: agents-network-isolated-required
spec:
  policyName: agents-network-isolated-required
  validationActions: ["Deny"]
  matchResources:
    namespaceSelector:
      matchLabels:
        kubernetes.io/metadata.name: agents-execution
```

```shell
# 命名空间不存在时创建，已存在则不变
for ns in agents agents-execution; do kubectl create ns $ns --dry-run=client -o yaml | kubectl apply -f -; done
kubectl label ns agents agents-execution eks-agents/admission=enforce
# 验证：不带 runtimeClassName 的 Pod 应被拒绝
kubectl -n agents-execution run test --image=busybox --restart=Never -- sleep 60
# 验证：有 runtimeClassName 但没有 network-isolated annotation 的 Pod 也应被拒绝
kubectl -n agents-execution run test-net --image=busybox --restart=Never --overrides='{"spec":{"runtimeClassName":"isolated-sandbox"}}' -- sleep 60
```

只作用于 Agent 命名空间，系统组件需要 hostNetwork。新建 Agent 命名空间记得打标签。`agents-network-isolated-required` 按命名空间名匹配，只对 `agents-execution` 生效（该策略尚未实测）。

## 8.2 Reasoning tier 的 RBAC

Reasoning tier 是唯一需要 K8s API Token 的 Agent，Token 的范围就是它能做的全部事情：

```yaml
apiVersion: rbac.authorization.k8s.io/v1
kind: Role
metadata:
  name: claim-sandboxes
  namespace: agents-execution
rules:
  - apiGroups: ["extensions.agents.x-k8s.io"]
    resources: ["sandboxclaims"]
    verbs: ["create", "get", "list", "watch", "delete"]
  - apiGroups: ["extensions.agents.x-k8s.io"]
    resources: ["sandboxclaims/status"]
    verbs: ["get"]
  - apiGroups: ["agents.x-k8s.io"]
    resources: ["sandboxes"]
    verbs: ["get", "list"]
  - apiGroups: [""]
    resources: ["pods", "pods/log"]
    verbs: ["get", "list"]
  - apiGroups: [""]
    resources: ["pods/exec", "pods/attach"]
    verbs: ["create", "get"]
---
apiVersion: rbac.authorization.k8s.io/v1
kind: RoleBinding
metadata:
  name: reasoning-claims
  namespace: agents-execution
subjects:
  - kind: ServiceAccount
    name: reasoning-agent
    namespace: agents
roleRef:
  apiGroup: rbac.authorization.k8s.io
  kind: Role
  name: claim-sandboxes
```

- 不给 templates / warmpools 任何权限（能改 Template 就能去掉 network-isolated）
- 不给 secrets、不给 pods / sandboxes 写权限；不要为 Suspend 授予 sandboxes `patch`（RBAC 没有字段级授权）
- 只用 Role / RoleBinding，不用 ClusterRole
- Pool 名称和命名空间写在 Agent 配置里，不要作为模型可填的 tool 参数

## 8.3 NetworkPolicy

- Execution 命名空间：deny-all（network-isolated Pod 本来没有网卡，这是第二道防线，防止有人去掉 annotation）
- Reasoning 命名空间：只放行 DNS + Gateway / Bedrock runtime endpoint
- Auto Mode 需要先启用 NetworkPolicy：在 `kube-system` 创建 ConfigMap `amazon-vpc-cni`，设置 `enable-network-policy-controller: "true"`（细节以 Auto Mode 文档为准）

```yaml
apiVersion: networking.k8s.io/v1
kind: NetworkPolicy
metadata:
  name: deny-all
  namespace: agents-execution
spec:
  podSelector: {}
  policyTypes: ["Ingress", "Egress"]
```

## 8.4 身份

- Isolated 模式下 Pod Identity 正常可用：Reasoning tier 用独立 IAM role，只授予指定 model ARN 的 `bedrock:InvokeModel*`
- Execution tier 不给 AWS 身份（network-isolated 时本来也拿不到 Pod Identity 凭证）
- 需要以用户身份调用下游（on-behalf-of）、第三方 API Token 托管时，参考 EKS Agents 章节的 Identity / Gateway 页面

# 9. 完整参考实现（可选）

需要端到端环境（Auto Mode + EKS Capabilities + Argo CD + Agent CR + Gateway + 可观测）时，用 EKS 官方参考实现：

```shell
git clone https://github.com/aws-samples/sample-eks-docs.git
cd sample-eks-docs/agents
export PAVED_PATH=open-source      # 或 aws-services
# 按 EKS 用户指南 Agents > Cluster setup / Capabilities setup / Application setup 三个页面执行 Terraform 和 Argo CD 同步
```

参考实现里 Agent 用一个 CR 声明（示例）：

```yaml
apiVersion: agents.eks.amazonaws.com/v1alpha1
kind: Agent
metadata:
  name: research
  namespace: agents
spec:
  image: <ACCOUNT_ID>.dkr.ecr.us-west-2.amazonaws.com/my-agents/agents/reasoning:v1
  modelArns:
    - arn:aws:bedrock:us-west-2:<ACCOUNT_ID>:inference-profile/us.anthropic.claude-sonnet-5-5
  runtime: sandbox        # sandbox（默认）| deployment | tasks
```

`runtime` 三种形态：

| 形态 | 适合 | 空闲成本 |
| --- | --- | --- |
| `sandbox`（默认） | 单个持有会话的进程 | 每 Agent 一个 Pod，可 `suspended: true` |
| `deployment` | 无状态请求响应、状态已外置 | 多会话共享 |
| `tasks` | 定时 / 队列触发的后台任务（SQS + KEDA，每条消息一个 Sandbox Pod） | 只在任务运行时占用 |
| 每会话一个 Sandbox（第 7 节） | 会话内执行模型生成代码 | 每个空闲会话一个 Pod，可用 Warm Pool / 过期策略控制 |

# 10. 排障

| 现象 | 原因 / 处理 |
| --- | --- |
| Sandbox Pod 一直 Pending，事件提示 node affinity | 没有支持 Sandbox 的节点：检查 NodePool 实例类型、`eks.amazonaws.com/nitro-sandbox` 标签；自建节点组检查 Enclave 是否开启 |
| Pod 永远不 Ready | 用了 httpGet / tcpSocket 探针且 network-isolated，改 exec 探针 |
| port-forward 能建立但无数据 | 服务只监听 127.0.0.1，改为 0.0.0.0 |
| exec 过程中 Pod 被杀 | 没设置 resources requests，默认 Sandbox 太小 |
| Warm Pool 悄悄变空、Claim 退化为冷启动 | 节点被合并 / 漂移 / 过期，预热 Pod 加 `karpenter.sh/do-not-disrupt: "true"` |
| Claim 拿到旧版本镜像 | 改 Template 不会替换已预热 Pod，需要排空并重新预热 |
| 会话结束后 Pod / EBS 一直在计费 | Claim 没设置 `shutdownPolicy: Delete` + `shutdownTime` |
| 高并发请求时连接 / DNS 失败 | 单 Pod 4096 连接、100 DNS QPS 限制，调整 annotation 或加 DNS 缓存 |
| SMT 实例上 CPU 不够 | core scheduling 折半，CPU 按 2 的倍数申请或换 Graviton |

# 11. 清理

```shell
kubectl -n agents-execution delete sandboxclaims --all
kubectl -n agents-execution delete sandboxwarmpool exec-pool
kubectl -n agents-execution delete sandboxtemplate exec-template
kubectl -n agents-execution delete sandbox agent-demo      # 会删除其 PVC 和 EBS 卷
kubectl delete pod hello-sandbox hello-nonet

# 准入策略（第 8.1 节）
kubectl delete validatingadmissionpolicybinding agents-sandbox-required agents-network-isolated-required --ignore-not-found
kubectl delete validatingadmissionpolicy agents-sandbox-required agents-network-isolated-required --ignore-not-found
# 命名空间：会删除其中全部资源（含 RBAC、NetworkPolicy、PVC），先确认没有其他工作负载
kubectl delete ns agents-execution agents --ignore-not-found
kubectl delete storageclass agents-gp3 --ignore-not-found
kubectl delete nodepool agent-sandbox --ignore-not-found

# 最后删除控制器和 CRD
kubectl delete -f https://github.com/kubernetes-sigs/agent-sandbox/releases/download/${AS_VERSION}/sandbox-with-extensions.yaml

# 实验集群整体删除
eksctl delete cluster --name $CLUSTER --region $REGION
```

# 12. 参考文档

[Overview of AI agents on Amazon EKS](https://docs.aws.amazon.com/eks/latest/userguide/agents.html)

[Sandboxing on Amazon EKS with isolated and confidential pods](https://docs.aws.amazon.com/eks/latest/userguide/sandboxing.html)

[Run a pod in isolated mode](https://docs.aws.amazon.com/eks/latest/userguide/sandboxing-isolated-setup.html)

[Sandboxing considerations（限制）](https://docs.aws.amazon.com/eks/latest/userguide/sandboxing-limitations.html)

[Isolate agent workloads on Amazon EKS](https://docs.aws.amazon.com/eks/latest/userguide/agents-isolation.html)

[Manage the agent session lifecycle](https://docs.aws.amazon.com/eks/latest/userguide/agents-lifecycle.html)

[Run a sandbox per agent session](https://docs.aws.amazon.com/eks/latest/userguide/agents-sandbox-lifecycle.html)

[Amazon EC2 Nitro Sandboxes（支持的实例类型）](https://docs.aws.amazon.com/AWSEC2/latest/UserGuide/amazon-ec2-nitro-sandboxes.html)

[kubernetes-sigs/agent-sandbox](https://github.com/kubernetes-sigs/agent-sandbox)

[Nitro Sandbox blueprints（aws-samples/sample-eks-nitro-sandbox）](https://github.com/aws-samples/sample-eks-nitro-sandbox)

[EKS Agents 参考实现（aws-samples/sample-eks-docs）](https://github.com/aws-samples/sample-eks-docs)

[Lab 操作手册](lab.md)

# Lab：Nitro Sandbox + Agent Sandbox 操作手册

更新日期：2026-12-30。第 3.2–7 节的主要流程于 2026-12-08 实测，结果见第 9 节；3.1 的 cluster role 创建命令、3.2 的 CLI 建集群命令（实测时用控制台创建）、第 8 节及 amd64 对比未实测。

目标：在 us-west-2 新建一个独立的 <b>EKS Auto Mode</b> 集群 `agent-sandbox-lab`，测试 Nitro Sandbox + Agent Sandbox。原理和完整说明见[指南](guide.md)。

> 请在非生产账号中操作。文中 `subnet-aaaaaaaa`、`<YOUR_ROLE>` 等均为占位符，需替换为自己的值。

本文按 EKS 1.37 编写和实测，最低要求 1.36，见 [EKS 版本说明](eks-versions.md)。

# 1. 资源规划

## 1.1 前提

| 资源 | 要求 |
| --- | --- |
| VPC | 已有 VPC，带 NAT 出网 |
| 私有子网 | 至少两个，分属不同 AZ，路由走 NAT。节点和 Pod 放这里 |
| 测试镜像 | 全部来自 `public.ecr.aws`，不需要建 ECR |
| 操作端 | 本机或同 VPC 内的部署机，装有 aws-cli v2、kubectl 1.37 |

## 1.2 需要新建

| 资源 | 说明 |
| --- | --- |
| EKS 集群 `agent-sandbox-lab` | 独立的 Auto Mode 集群 |
| Cluster role `AmazonEKSAutoClusterRole` | Auto Mode 所需的 5 个托管 policy，trust 含 `sts:TagSession` |
| Node role `AmazonEKSAutoNodeRole` | 运行不可信代码的节点用最小权限，只挂 `AmazonEKSWorkerNodeMinimalPolicy` + `AmazonEC2ContainerRegistryPullOnly`；不要复用带 S3 / ECR FullAccess 的旧 node role |

## 1.3 费用

EKS 控制面按小时计费 + EC2（Auto Mode 按需拉起，一般 1–2 台 xlarge）+ Auto Mode 每实例管理费 + EBS + NAT。测试完按第 10 节整体删除。

# 2. 环境变量

```shell
export AWS_REGION=us-west-2                       # 需要时另设 AWS_PROFILE
export CLUSTER=agent-sandbox-lab K8S_VERSION=1.37
export ACCOUNT_ID=$(aws sts get-caller-identity --query Account --output text)
export PRIVATE_SUBNETS=subnet-aaaaaaaa,subnet-bbbbbbbb      # 替换为自己的私有子网
export CLUSTER_ROLE_NAME=AmazonEKSAutoClusterRole
export CLUSTER_ROLE_ARN=arn:aws:iam::$ACCOUNT_ID:role/$CLUSTER_ROLE_NAME
export NODE_ROLE_NAME=AmazonEKSAutoNodeRole
export NODE_ROLE_ARN=arn:aws:iam::$ACCOUNT_ID:role/$NODE_ROLE_NAME
# API server 公网端点只放行自己的出口 IP（不要用 0.0.0.0/0）
export MY_IP=$(curl -s https://checkip.amazonaws.com)/32; echo $MY_IP
```

# 3. 创建集群

## 3.1 IAM role

账号里已有同名 role 时，先确认 trust 和 policy 符合要求再复用，跳过对应命令。

Cluster role：

```shell
cat > /tmp/cluster-trust.json <<'EOF'
{
  "Version": "2012-10-17",
  "Statement": [{
    "Effect": "Allow",
    "Principal": { "Service": "eks.amazonaws.com" },
    "Action": ["sts:AssumeRole", "sts:TagSession"]
  }]
}
EOF
aws iam create-role --role-name $CLUSTER_ROLE_NAME --assume-role-policy-document file:///tmp/cluster-trust.json
for P in AmazonEKSClusterPolicy AmazonEKSComputePolicy AmazonEKSBlockStoragePolicyV2 AmazonEKSLoadBalancingPolicy AmazonEKSNetworkingPolicy; do
  aws iam attach-role-policy --role-name $CLUSTER_ROLE_NAME --policy-arn arn:aws:iam::aws:policy/$P
done
```

Node role（最小权限）：

```shell
cat > /tmp/node-trust.json <<'EOF'
{
  "Version": "2012-10-17",
  "Statement": [{
    "Effect": "Allow",
    "Principal": { "Service": "ec2.amazonaws.com" },
    "Action": "sts:AssumeRole"
  }]
}
EOF
aws iam create-role --role-name $NODE_ROLE_NAME --assume-role-policy-document file:///tmp/node-trust.json
aws iam attach-role-policy --role-name $NODE_ROLE_NAME --policy-arn arn:aws:iam::aws:policy/AmazonEKSWorkerNodeMinimalPolicy
aws iam attach-role-policy --role-name $NODE_ROLE_NAME --policy-arn arn:aws:iam::aws:policy/AmazonEC2ContainerRegistryPullOnly
```

## 3.2 创建 Auto Mode 集群

```shell
aws eks create-cluster --name $CLUSTER --kubernetes-version $K8S_VERSION \
  --role-arn $CLUSTER_ROLE_ARN \
  --resources-vpc-config subnetIds=$PRIVATE_SUBNETS,endpointPublicAccess=true,endpointPrivateAccess=true,publicAccessCidrs=$MY_IP \
  --access-config authenticationMode=API,bootstrapClusterCreatorAdminPermissions=true \
  --no-bootstrap-self-managed-addons \
  --compute-config "{\"enabled\":true,\"nodePools\":[\"general-purpose\",\"system\"],\"nodeRoleArn\":\"$NODE_ROLE_ARN\"}" \
  --kubernetes-network-config '{"elasticLoadBalancing":{"enabled":true}}' \
  --storage-config '{"blockStorage":{"enabled":true}}' \
  --tags Purpose=sandbox-test,Env=lab

# 约 10–15 分钟
aws eks wait cluster-active --name $CLUSTER
aws eks update-kubeconfig --name $CLUSTER --alias $CLUSTER
kubectl get nodes          # Auto Mode 初始可能没有节点，有 Pod 时才拉起
```

<b>控制台创建：</b>EKS → Create cluster → <b>Custom configuration</b>，勾选 Use EKS Auto Mode，Node pools 选 general-purpose / system，选择上面两个 role；Networking 只选私有子网，Endpoint 选 Public and private，并在 Advanced settings 里把默认的 `0.0.0.0/0` 换成自己的 IP（容易漏改，到 Review 页再确认一次）；Add-ons 可不选。

<b>Access Entry：</b>创建者自动获得集群管理员。其他 IAM role（例如控制台用 SSO role 创建、CLI 用另一个 role）要另加：

```shell
export ADMIN_ROLE_ARN=arn:aws:iam::$ACCOUNT_ID:role/<YOUR_ROLE>
aws eks create-access-entry --cluster-name $CLUSTER --principal-arn $ADMIN_ROLE_ARN
aws eks associate-access-policy --cluster-name $CLUSTER --principal-arn $ADMIN_ROLE_ARN \
  --policy-arn arn:aws:eks::aws:cluster-access-policy/AmazonEKSClusterAdminPolicy --access-scope type=cluster
```

在同 VPC 的部署机上操作时，还要放行 cluster SG（见第 11 节）。出口 IP 变了 kubectl 会超时，用 `aws eks update-cluster-config --name $CLUSTER --resources-vpc-config publicAccessCidrs=<新IP>/32` 更新。

## 3.3 验证

```shell
kubectl get runtimeclass
# confidential-sandbox / isolated-sandbox 两个都在 → 继续
kubectl get nodepools
# general-purpose / system
```

## 3.4 固定机型：m8g + m8i 混合 NodePool

内置的 `general-purpose` NodePool 只开 amd64、c/m/r 系列，按价格自动选型，可能选到 m5/c5 等老机型，而且是 SMT 机型（Sandbox 可用算力约为 vCPU 的一半）。这里加一个高优先级 NodePool，只允许 m8g（Graviton4，arm64）和 m8i（x86，amd64），由 Pod 决定架构。

选择逻辑：

| Pod 写法 | 落到的机型 | 说明 |
| --- | --- | --- |
| 不指定架构 | 一般是 m8g | Auto Mode（Karpenter）在满足资源请求的机型里选最便宜的，同规格 Graviton 更便宜；已有节点有空余时优先放已有节点 |
| `nodeSelector: { kubernetes.io/arch: arm64 }` | m8g | 镜像要有 arm64 版本 |
| `nodeSelector: { kubernetes.io/arch: amd64 }` | m8i | 只有 amd64 镜像的 Agent 必须这样写 |

两种架构怎么选：

|  | m8g（Graviton4） | m8i（x86） |
| --- | --- | --- |
| Sandbox 可用 CPU | 每个 vCPU 是一个物理核，不打折 | SMT：core scheduling 后约为 vCPU 的一半，CPU 请求用 2 的倍数 |
| 价格 | 同规格更便宜 | 更贵 |
| 镜像 | 需要 arm64 / 多架构镜像 | 任意 |
| 建议 | 默认选择 | 镜像只有 amd64，或有 x86 指令集依赖时 |

- m8g、m8i 都在 Nitro Sandbox 支持列表里（均不支持 flex，m8i-flex 不要用），但 `m8g.medium` 和 `m8i.large` 除外。
- m8g.xlarge、m8g.2xlarge、m8i.xlarge、m8i.2xlarge 在 us-west-2a / 2b 都有售（2026-12-08 已查）。
- 测试镜像（amazonlinux、python、busybox）都是多架构镜像，两种机型都能跑。

创建步骤：

1. 把下面整个代码块（从 `cat` 到最后一行 `kubectl get nodepools`）复制到终端执行：`cat > ... <<'EOF'` 会把中间的 YAML 存成 `nodepool-m8.yaml`，接着 `kubectl apply -f` 创建 NodePool
2. 也可以只复制 `apiVersion` 到 `consolidateAfter` 这一段，自己存成 `nodepool-m8.yaml`，再执行 `kubectl apply -f nodepool-m8.yaml`
3. 验证：`kubectl get nodepools` 出现 `sandbox-m8`，READY 为 True，NODES 为 0（这时还没有 Pod，不会拉节点）

```shell
cat > nodepool-m8.yaml <<'EOF'
apiVersion: karpenter.sh/v1
kind: NodePool
metadata:
  name: sandbox-m8
spec:
  weight: 100                      # 高于内置 NodePool，Pod 优先落到这里
  template:
    spec:
      nodeClassRef:
        group: eks.amazonaws.com
        kind: NodeClass
        name: default
      requirements:
        - key: node.kubernetes.io/instance-type
          operator: In
          values: ["m8g.xlarge", "m8g.2xlarge",     # arm64
                   "m8i.xlarge", "m8i.2xlarge"]     # amd64
        # 不限制 kubernetes.io/arch，由 Pod 的 nodeSelector 决定
        - key: karpenter.sh/capacity-type
          operator: In
          values: ["on-demand"]
  limits:
    cpu: "32"                      # 防止测试时扩容失控
  disruption:
    consolidationPolicy: WhenEmptyOrUnderutilized
    consolidateAfter: 5m
EOF
kubectl apply -f nodepool-m8.yaml
kubectl get nodepools
```

<b>注意（实测）：</b>`weight: 100` 会让 metrics-server 等系统组件也优先调度到 `sandbox-m8`，内置 system 节点（c6g.large）随后被合并回收；普通 Pod（如 hello-default）也会在这个 NodePool 里另拉一台不开 Sandbox 的节点。测试无妨；生产建议给 Sandbox NodePool 加 taint（见指南 3.4），不设 weight。

<b>注意：</b>第 4、7 节的 Sandbox Pod 用 `cpu: "2"`，在两种机型上都适用；如果确定只跑 m8g，可以改成 1。

对比两种架构（做完第 4 节后可选）：

```shell
for ARCH in arm64 amd64; do
kubectl apply -f - <<EOF
apiVersion: v1
kind: Pod
metadata:
  name: hello-sandbox-$ARCH
spec:
  runtimeClassName: isolated-sandbox
  nodeSelector: { kubernetes.io/arch: $ARCH }
  containers:
    - name: hello
      image: public.ecr.aws/amazonlinux/amazonlinux:2023
      command: ["sh", "-c", "echo arch \$(uname -m) nproc \$(nproc); sleep infinity"]
      resources: { requests: { cpu: "2", memory: 512Mi } }
EOF
done
kubectl wait pod/hello-sandbox-arm64 pod/hello-sandbox-amd64 --for=condition=Ready --timeout=600s
kubectl get pod -o wide | grep hello-sandbox-; kubectl logs hello-sandbox-arm64; kubectl logs hello-sandbox-amd64
kubectl get nodes -L kubernetes.io/arch,node.kubernetes.io/instance-type,eks.amazonaws.com/nitro-sandbox
```

# 4. 第一个 Sandbox Pod

## 4.1 创建测试 namespace

后面所有测试资源都放在 `sandbox-test`，并把它设为当前 context 的默认 namespace：

```shell
kubectl create ns sandbox-test
kubectl config set-context --current --namespace=sandbox-test
kubectl config view --minify -o jsonpath='{..namespace}{"\n"}'   # 输出 sandbox-test
```

## 4.2 创建三个对比 Pod

整块复制执行（生成 hello.yaml 并 apply）：

```shell
cat > hello.yaml <<'EOF'
apiVersion: v1
kind: Pod
metadata:
  name: hello-default
spec:
  containers:
    - name: hello
      image: public.ecr.aws/amazonlinux/amazonlinux:2023
      command: ["sh", "-c", "echo kernel $(uname -r); ls /sys/block; sleep infinity"]
      resources: { requests: { cpu: "1", memory: 512Mi } }
---
apiVersion: v1
kind: Pod
metadata:
  name: hello-sandbox
spec:
  runtimeClassName: isolated-sandbox
  containers:
    - name: hello
      image: public.ecr.aws/amazonlinux/amazonlinux:2023
      command: ["sh", "-c", "echo kernel $(uname -r); ls /sys/block; sleep infinity"]
      resources: { requests: { cpu: "2", memory: 512Mi } }   # SMT 实例上 CPU 按 2 的倍数
---
apiVersion: v1
kind: Pod
metadata:
  name: hello-nonet
  annotations:
    sandbox.amazonaws.com/network-isolated: "true"
spec:
  runtimeClassName: isolated-sandbox
  containers:
    - name: hello
      image: public.ecr.aws/docker/library/python:3.12-slim
      command: ["sleep", "infinity"]
      resources: { requests: { cpu: "2", memory: 512Mi } }
EOF
kubectl apply -f hello.yaml
kubectl wait pod --all --for=condition=Ready --timeout=600s   # 首次要等节点拉起
```

## 4.3 验证

```shell
# 1) 节点是否支持 Sandbox
kubectl get nodes -L eks.amazonaws.com/nitro-sandbox,node.kubernetes.io/instance-type
# 2) 普通 Pod 与 Sandbox Pod：磁盘不同（guest 是 vd*），kernel 版本号可能相同，用 uname -a 看 build 号
kubectl logs hello-default; kubectl logs hello-sandbox
kubectl exec hello-default -- uname -a; kubectl exec hello-sandbox -- uname -a
# 3) 无网络 Pod：能跑代码、不能出网
kubectl exec hello-nonet -- python3 -c 'print(sum(range(10)))'
kubectl exec hello-nonet -- python3 -c 'import socket; socket.create_connection(("1.1.1.1",443),timeout=3)'   # Network is unreachable
# 4) 启动时延（节点已存在时重建一次对比）
kubectl delete pod hello-sandbox; kubectl apply -f hello.yaml; kubectl wait pod/hello-sandbox --for=condition=Ready --timeout=120s
# 以 Pod 自身时间戳计算（不受 kubectl 客户端网络延迟影响）
kubectl get pod hello-sandbox -o jsonpath='{.metadata.creationTimestamp}{" -> "}{.status.conditions[?(@.type=="Ready")].lastTransitionTime}{"\n"}'
```

各项结果记录到第 9 节。

# 5. 安装 Agent Sandbox 控制器

```shell
export AS_VERSION=v1.0.13      # 本文实测版本，更新版本见指南第 5 节；EKS 参考实现固定用 v1.0.10
kubectl apply --server-side -f https://github.com/kubernetes-sigs/agent-sandbox/releases/download/${AS_VERSION}/sandbox-with-extensions.yaml
kubectl -n agent-sandbox-system rollout status deploy/agent-sandbox-controller
kubectl get crd | grep agents.x-k8s.io     # 4 个 CRD
```

# 6. Sandbox + EBS 工作区 + Suspend / Resume

```shell
cat > sandbox.yaml <<'EOF'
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
---
apiVersion: agents.x-k8s.io/v1beta1
kind: Sandbox
metadata:
  name: agent-demo
  namespace: sandbox-test
spec:
  operatingMode: Running
  podTemplate:
    metadata:
      annotations:
        sandbox.amazonaws.com/network-isolated: "true"
        karpenter.sh/do-not-disrupt: "true"
    spec:
      runtimeClassName: isolated-sandbox
      containers:
        - name: workspace
          image: public.ecr.aws/docker/library/busybox:1.36
          command: ["sh", "-c", "echo boot $(date -u) kernel $(uname -r) >> /workspace/boots.log; cat /workspace/boots.log; exec sleep infinity"]
          volumeMounts:
            - name: workspace
              mountPath: /workspace
          resources:
            requests: { memory: 768Mi }
  volumeClaimTemplates:
    - metadata:
        name: workspace
      spec:
        accessModes: ["ReadWriteOncePod"]
        storageClassName: agents-gp3
        resources:
          requests:
            storage: 10Gi
EOF
kubectl apply --server-side -f sandbox.yaml
kubectl wait --for=create pod/agent-demo --timeout=120s    # Pod 由 controller 创建，先等它出现
kubectl wait pod/agent-demo --for=condition=Ready --timeout=300s
kubectl logs agent-demo                       # boots.log 1 行
kubectl get sandbox agent-demo; kubectl get pvc

# Suspend：Pod 消失、PVC 仍 Bound（实测 Pod 删除约 39s：sleep 不处理 SIGTERM，等满 30s grace period）
kubectl patch sandbox agent-demo --type merge -p '{"spec":{"operatingMode":"Suspended"}}'
kubectl wait --for=delete pod/agent-demo --timeout=120s; kubectl get pvc
kubectl get sandbox agent-demo -o jsonpath='{range .status.conditions[*]}{.type}={.status}/{.reason}{"\n"}{end}'
aws ec2 describe-volumes --filters Name=tag:kubernetes.io/created-for/pvc/name,Values=workspace-agent-demo \
  --query 'Volumes[].[VolumeId,State]' --output text     # available：已卸载但保留

# Resume：新 Pod 挂同一卷
kubectl patch sandbox agent-demo --type merge -p '{"spec":{"operatingMode":"Running"}}'
kubectl wait --for=create pod/agent-demo --timeout=120s
kubectl wait pod/agent-demo --for=condition=Ready --timeout=300s
kubectl logs agent-demo                       # boots.log 2 行，kernel 相同、时间不同
```

# 7. Warm Pool + SandboxClaim

```shell
cat > warm-pool.yaml <<'EOF'
apiVersion: extensions.agents.x-k8s.io/v1beta1
kind: SandboxTemplate
metadata:
  name: exec-template
  namespace: sandbox-test
spec:
  networkPolicyManagement: Unmanaged
  podTemplate:
    metadata:
      annotations:
        sandbox.amazonaws.com/network-isolated: "true"
        karpenter.sh/do-not-disrupt: "true"
    spec:
      runtimeClassName: isolated-sandbox
      automountServiceAccountToken: false
      containers:
        - name: exec
          image: public.ecr.aws/docker/library/python:3.12-slim
          command: ["sleep", "infinity"]
          resources:
            requests: { cpu: "2", memory: 1Gi }
---
apiVersion: extensions.agents.x-k8s.io/v1beta1
kind: SandboxWarmPool
metadata:
  name: exec-pool
  namespace: sandbox-test
spec:
  replicas: 3
  sandboxTemplateRef:
    name: exec-template
EOF
kubectl apply --server-side -f warm-pool.yaml
kubectl wait sandboxwarmpool/exec-pool --for=jsonpath='{.status.readyReplicas}'=3 --timeout=600s

# SandboxClaim 字段（v1.0.13 CRD 已核对）：
#   warmPoolRef.name   必填，只能从 Warm Pool 认领
#   lifecycle.shutdownPolicy  Delete | DeleteForeground | Retain（默认 Retain，会泄漏，必须改）
#   lifecycle.shutdownTime    会话截止时间（RFC3339），是真正兜底的过期机制
#   lifecycle.ttlSecondsAfterFinished  只在 Pod 变成 Succeeded/Failed 后计时；sleep infinity 这类常驻 Pod 永远不会触发
#   另有 env / additionalPodMetadata / volumeClaimTemplates（后两者受 Template 的 policy 控制）
# 会话认领（shutdownTime = 当前时间 + 1 小时；macOS 用 date -u -v+1H，Linux 用 date -u -d '+1 hour'）
DEADLINE=$(date -u -v+1H +%Y-%m-%dT%H:%M:%SZ 2>/dev/null || date -u -d '+1 hour' +%Y-%m-%dT%H:%M:%SZ)
cat > claim.yaml <<EOF
apiVersion: extensions.agents.x-k8s.io/v1beta1
kind: SandboxClaim
metadata:
  name: session-0001
  namespace: sandbox-test
spec:
  warmPoolRef:
    name: exec-pool
  lifecycle:
    shutdownPolicy: Delete
    shutdownTime: "$DEADLINE"
    ttlSecondsAfterFinished: 3600
EOF
kubectl apply --server-side -f claim.yaml && kubectl wait sandboxclaim/session-0001 --for=condition=Ready --timeout=60s

POD=$(kubectl get sandboxclaim session-0001 -o jsonpath='{.status.sandbox.name}')
# 认领耗时：Claim 的 Ready lastTransitionTime 是从被认领 Sandbox 带过来的（会早于 Claim 创建时间），不能用；
# 改看 Claim 与池里新补充 Sandbox 的 creationTimestamp（实测同一秒），以及被认领 Sandbox 的 owner
kubectl get sandboxclaim,sandbox -o custom-columns='KIND:.kind,NAME:.metadata.name,CREATED:.metadata.creationTimestamp,OWNER:.metadata.ownerReferences[0].kind'
kubectl exec $POD -- python3 -c 'print("hello from", __import__("platform").release())'
kubectl get sandboxclaim session-0001        # READY / SANDBOX / REASON 三列
kubectl get sandbox -o custom-columns='NAME:.metadata.name,LAUNCH:.metadata.labels.agents\.x-k8s\.io/launch-type'
kubectl get sandboxwarmpool exec-pool        # 几秒后回到 3/3

kubectl delete sandboxclaim session-0001
```

# 8. 准入策略（可选验证）

按指南 8.1 创建 `ValidatingAdmissionPolicy` + Binding，然后：

```shell
kubectl label ns sandbox-test eks-agents/admission=enforce
kubectl run unsandboxed --image=public.ecr.aws/docker/library/busybox:1.36 --restart=Never -- sleep 60
# 预期被拒绝：pod must set spec.runtimeClassName to isolated-sandbox

# 断网策略：指南 8.1 的 Binding 只匹配 agents-execution，这里给 sandbox-test 另建一个
kubectl apply -f - <<'EOF'
apiVersion: admissionregistration.k8s.io/v1
kind: ValidatingAdmissionPolicyBinding
metadata:
  name: agents-network-isolated-required-lab
spec:
  policyName: agents-network-isolated-required
  validationActions: ["Deny"]
  matchResources:
    namespaceSelector:
      matchLabels:
        kubernetes.io/metadata.name: sandbox-test
EOF
sleep 10      # 等策略生效
kubectl run with-network --image=public.ecr.aws/docker/library/busybox:1.36 --restart=Never \
  --overrides='{"spec":{"runtimeClassName":"isolated-sandbox"}}' -- sleep 60
# 预期被拒绝：pod must set annotation sandbox.amazonaws.com/network-isolated to "true"
```

<b>注意：</b>打标签后 `hello-default` 这类普通 Pod 将无法再创建；建断网 Binding 后，有网络的 `hello-sandbox` 也无法再创建。先做完第 4 节对比。

# 9. 测试记录

| 项 | 预期 | 实测 |
| --- | --- | --- |
| RuntimeClass 自带 | 2 个 | ✅ isolated-sandbox / confidential-sandbox（2026-12-08） |
| 节点实例类型（不指定架构） | m8g.xlarge / m8g.2xlarge（3.4） | ✅ Sandbox Pod → m8g.2xlarge（nitro-sandbox=true）；普通 Pod → 另一台 m8g.xlarge（nitro-sandbox=false）。Auto Mode 只在为 Sandbox Pod 拉起的节点上启用 Sandbox，普通 Pod 不一定和 Sandbox Pod 同节点 |
| amd64 Pod 节点 | m8i.xlarge / m8i.2xlarge |  |
| Sandbox 内 nproc（cpu: 2） | arm64 / amd64 各自实测 | arm64：nproc=2，MemTotal ≈ 651Mi（request 512Mi + overhead 256Mi）；amd64 待测 |
| Sandbox 与普通 Pod 差异 | kernel / 磁盘不同 | kernel 版本号相同（6.18.62），但是不同构建（guest #1 / host #2）；磁盘 guest 为 vda/vdb/vdc + loop，host 为 nvme0n1/nvme1n1；guest 无 DMI product\_name |
| Sandbox Pod 冷启动（节点已存在） | \~3.2–3.7s | ✅ 3.0s（creationTimestamp → Ready，镜像已缓存）；首次含拉节点约 33s |
| 普通 Pod 启动 | \~0.8s | ✅ 1.0s |
| Warm Pool 认领 | \<1s | ✅ ≤ 1s：Claim 与补充 Sandbox 的 creationTimestamp 同一秒；被认领的 Sandbox ownerReference 由 SandboxWarmPool 变为 SandboxClaim，label `launch-type=warm` |
| Warm Pool 首次填满 3 个 | — | 67s（含 Auto Mode 新拉 1 台 m8g.2xlarge） |
| Pool 补充 | 自动回到 3/3 | ✅ 补充 Pod 3s Ready |
| 删除 Claim | Sandbox / Pod 一并删除 | ✅ shutdownPolicy: Delete；池仍 3/3 |
| Template NetworkPolicy | Unmanaged 不生成 | ✅ namespace 内无 NetworkPolicy |
| network-isolated 出网 | Network is unreachable | ✅ `OSError: [Errno 101] Network is unreachable`；网卡只有 lo / dummy0，Python 计算正常（普通 Sandbox Pod 出网 200） |
| Suspend 后 PVC | Bound | ✅ PVC Bound，EBS（gp3 10Gi 加密，2b）变为 available；conditions：Suspended=True/PodTerminated、PodScheduled=False/PodAbsent、Ready=False/SandboxSuspended；Pod 删除耗时约 39s（sleep 不处理 SIGTERM，等满 30s grace period） |
| Resume 后 boots.log | 2 行 | ✅ 2 行；新 Pod UID、同一节点；patch → Pod 创建约 8s，创建 → Ready 8s（含 EBS attach）；工作区在 guest 内为 `/dev/vdd` |
| 准入策略 | 拒绝无 runtimeClassName 的 Pod |  |

# 10. 清理

```shell
kubectl -n sandbox-test delete sandboxclaims --all
kubectl -n sandbox-test delete sandboxwarmpool/exec-pool sandboxtemplate/exec-template --ignore-not-found
kubectl -n sandbox-test delete sandbox agent-demo --ignore-not-found      # 连带删除 PVC / EBS
kubectl delete ns sandbox-test
# 做过第 8 节时：删除准入策略
kubectl delete validatingadmissionpolicybinding agents-sandbox-required agents-network-isolated-required agents-network-isolated-required-lab --ignore-not-found
kubectl delete validatingadmissionpolicy agents-sandbox-required agents-network-isolated-required --ignore-not-found
kubectl delete -f https://github.com/kubernetes-sigs/agent-sandbox/releases/download/${AS_VERSION}/sandbox-with-extensions.yaml
kubectl delete -f nodepool-m8.yaml; kubectl delete storageclass agents-gp3

# 确认没有遗留 EBS 卷 / LB 后删集群（Auto Mode 节点会被自动回收；cluster SG 及其规则、Access Entry 随集群删除）
aws ec2 describe-volumes --filters Name=tag:eks:eks-cluster-name,Values=$CLUSTER --query 'Volumes[].[VolumeId,State]' --output text
aws eks delete-cluster --name $CLUSTER
aws eks wait cluster-deleted --name $CLUSTER
```

VPC 和两个 IAM role 不在上述清理范围内。role 若是本 Lab 新建且没有其他集群使用，可先 detach policy 再删除。

# 11. 常见问题

| 现象 | 处理 |
| --- | --- |
| `kubectl apply` 报 `failed to download openapi ... Client.Timeout` | 客户端到 API server 网络慢，下载 openapi 超时；改用 `kubectl apply --server-side -f ...`（由服务端校验），或加 `--request-timeout=90s` |
| `create-cluster` 报 compute-config 参数未知 | aws-cli 太旧，升级 v2 |
| kubectl 超时 | 出口 IP 不在 `publicAccessCidrs`，见 3.2 |
| 部署机上 kubectl 超时（`dial tcp 10.0.x.x:443: i/o timeout`） | 同 VPC 内走 private endpoint，cluster SG 需放行部署机 SG：`aws ec2 authorize-security-group-ingress --group-id <cluster SG> --protocol tcp --port 443 --source-group <部署机 SG>`；还要给部署机的 instance role 加 access entry（见 3.2） |
| Sandbox Pod Pending（node affinity） | `kubectl describe pod` 看事件；确认 NodePool 没有被限制到不支持的实例 |
| Pod 在 exec 时被杀 | 没设 resources requests |
| `kubectl wait pod/...` 报 NotFound | Sandbox / Claim 的 Pod 由 controller 异步创建，先 `kubectl wait --for=create pod/<name>` |
| Warm Pool 不满 | 节点容量不够时 Auto Mode 会扩容，等几分钟；并检查 `do-not-disrupt` annotation、`sandbox-m8` 的 `limits.cpu` |

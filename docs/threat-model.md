# 威胁模型：Sandbox 能防什么，不能防什么

把每个执行模型生成代码的 Pod 都当作在运行恶意代码。Sandbox 只解决其中一部分问题。

| 威胁 | 主要控制 | 剩余风险 |
| --- | --- | --- |
| 容器逃逸，影响节点和其他 Pod | Nitro Sandbox 独立 guest kernel | VMM / hypervisor 自身漏洞 |
| 有人创建了不带 RuntimeClass 的 Pod | `ValidatingAdmissionPolicy`，`Deny` + `failurePolicy: Fail` | 新 namespace 忘记打标签 |
| 恶意代码访问外网或内网 | Execution tier 设 `network-isolated`，加 deny-all NetworkPolicy | 见下方数据外泄 |
| 窃取 AWS 凭证 | Execution tier 不给身份；IMDS 不返回凭证；Reasoning tier 用最小权限 Pod Identity | Reasoning tier 自身权限被滥用 |
| 滥用 K8s API | Execution tier 不挂 Token；Reasoning tier 只有 claim / exec 权限 | 有 exec 权限即可在该 namespace 的 Pod 内执行命令 |
| 会话之间串数据 | 每会话一个 Sandbox，用完删除 | 共享卷、共享缓存仍可能串 |
| 资源耗尽 / 费用失控 | requests、NodePool `limits`、`shutdownTime`、ResourceQuota | Warm Pool 过大 |
| 节点管理员读取数据 | 仅 confidential 模式 + KMS attestation 条件 | isolated 模式<b>不防</b> |

## 最容易误解的一点：两层拆分不防数据外泄

Execution tier 没有网卡，但命令输出会回到 Reasoning tier，再进入下一次模型请求，而 Reasoning tier 有网络。拆分的作用是让攻击者控制的代码远离有网络的一层，<b>不能阻止进入 execution tier 的数据流出</b>。应对办法：

- 只把任务必需的数据放进 Sandbox
- Reasoning tier 出口只放行批准的 endpoint，并记录请求
- 对外发消息、写数据这类操作单独授权或人工确认

## 上线前检查

- [ ] Agent namespace 已打 `eks-agents/admission=enforce`，并用不合规的 Pod 验证会被拒绝
- [ ] Execution tier：`network-isolated`、`automountServiceAccountToken: false`、无 Pod Identity
- [ ] Reasoning tier 的 IAM role 只含指定模型的调用权限
- [ ] 每个 `SandboxClaim` 都有 `shutdownPolicy: Delete` 和 `shutdownTime`
- [ ] EKS API endpoint 仅私有，或限定 `publicAccessCidrs`
- [ ] 镜像按 digest 固定并做漏洞扫描
- [ ] 控制面审计日志已开启，能追溯 exec 和 claim 操作

参考：[Isolate agent workloads on Amazon EKS](https://docs.aws.amazon.com/eks/latest/userguide/agents-isolation.html)

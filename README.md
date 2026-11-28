# canary-lab

用 ALB 加权 target group + Step Functions 做 GitOps 风格的灰度发布实验（OpenTofu）。

```
ALB :80（只允许 allowed_cidr）
  ├── 默认规则：TG-v1 / TG-v2 加权转发，target group 粘性（权重由状态机管理）
  └── 规则 priority 10：Header X-Canary: always → 强制走 v2
TG-v1 → EC2 nginx（返回 version=v1）
TG-v2 → EC2 nginx（返回 version=v2，/boom 返回 500 用于故障注入）
```

## 职责划分

| 放在 Git 里 | 由状态机在运行时管理 |
|---|---|
| 基础设施（ALB、TG、告警、IAM） | listener 的当前权重 |
| `rollout.json`：发哪个版本、分几步、每步等多久 | 当前走到第几步、推进还是回滚 |

listener 设置了 `lifecycle { ignore_changes = [default_action] }`，`tofu apply` 不会改回状态机设置的权重。

## 发布流程

1. 改 `rollout.json`（例如 `"canary": "v2"`），提 PR，合并到 main。
2. GitHub Actions（`.github/workflows/rollout.yml`）通过 OIDC 扮演 `canary-lab-github-rollout` 角色，启动状态机。该角色只能启动这个状态机，且只信任本仓库 main 分支。
3. 状态机对每一步：调整权重 → 等待 `pauseSeconds` → 检查 canary 的 5xx 告警。
   - 全部通过：canary 承接 100% 流量，输出 `{"stable": "<canary>"}`。
   - 任一步告警：**回滚**，把 canary TG 从规则中移除（已被 cookie 粘住的用户也会回到 stable），执行以 `RolledBack` 失败结束。

```json
{ "canary": "v2", "steps": [10, 50, 100], "pauseSeconds": 120 }
```

工作流需要两个仓库变量（Settings → Secrets and variables → Actions → Variables）：

```bash
gh variable set ROLLOUT_ROLE_ARN          --body "$(tofu output -raw github_actions_role_arn)"
gh variable set ROLLOUT_STATE_MACHINE_ARN --body "$(tofu output -raw state_machine_arn)"
```

## 部署

```bash
echo 'allowed_cidr = "<你的公网IP>/32"' > terraform.tfvars
tofu init
tofu apply
```

## 脚本

```bash
scripts/rollout.sh [input.json]        # 本地启动一次发布并跟踪权重变化（默认读 rollout.json）
scripts/weights.sh                     # 查看 listener 当前权重
scripts/boom.sh 30                     # 对 v2 制造 5xx，触发告警和回滚
scripts/split_test.sh 200              # 200 个不带 cookie 的请求，统计 v1/v2 比例
scripts/sticky_test.sh 20 10           # 20 个用户各发 10 次请求，检查是否始终落在同一版本
scripts/sticky_test.sh 20 10 --reuse   # 复用上次的 cookie（权重变化或回滚后观察老用户）
```

## 清理

```bash
tofu destroy
```

费用约 $0.07/小时（ALB + 2 × t3.micro + 公网 IPv4），实验结束请及时 destroy。

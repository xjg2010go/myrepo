# canary-lab

固定 EC2 机群 + ALB 两个 target group + Step Functions：**在两个 TG 之间分批挪机器**做灰度发布（OpenTofu）。

```
ALB :80（只允许 allowed_cidr）
  ├── 默认规则：TG-v1 / TG-v2 加权转发，target group 粘性（权重由状态机管理）
  └── 规则 priority 10：Header X-Canary: always → 强制走 TG-v2
TG-v1、TG-v2：两个固定"槽位"，机器在两者之间移动
web-1 … web-4：长期运行的 EC2，通过 SSM Run Command 原地升级（/usr/local/bin/set-version.sh）
```

## 职责划分

| 放在 Git 里 | 由状态机在运行时管理 |
|---|---|
| 基础设施（ALB、TG、机器、告警、IAM） | listener 的当前权重 |
| `rollout.json`：发哪个版本、分几步、每步等多久 | 每个 TG 里有哪些机器、每台机器跑哪个版本 |

- listener 设置了 `ignore_changes = [default_action]`，`tofu apply` 不会改回权重。
- TG 成员不用 `aws_lb_target_group_attachment` 管理（否则 apply 会把挪走的机器加回去），只在机器创建时由 `terraform_data.initial_targets` 一次性注册到 TG-v1。

## 发布流程

```json
{ "canary": "v2", "appVersion": "v2", "stableVersion": "v1", "steps": [1, 2, 4], "pauseSeconds": 120 }
```

- `canary`：新版本要部署到哪个 TG 槽位
- `steps`：每一步结束时 canary TG 里累计有几台机器；权重 = 台数 / 总台数

状态机对每一步：

1. 从 stable TG 选出要挪的机器，摘除（deregister），等待连接排空
2. 用 SSM 在这几台上执行 `set-version.sh <appVersion>`，等命令成功
3. 注册到 canary TG，等健康检查通过
4. 按台数比例调整权重（1/4 → 25%），等待 `pauseSeconds`，检查 canary 的 5xx 告警

任一步失败 → **回滚**：先把 canary TG 从规则中移除（流量几秒内回到 stable，cookie 粘住的用户也一样），再把 canary 里的机器降级到 `stableVersion` 并挪回 stable TG。

### GitOps 触发

改 `rollout.json` 并合并到 main → `.github/workflows/rollout.yml` 通过 OIDC 扮演 `canary-lab-github-rollout`（只能启动这个状态机，只信任本仓库 main 分支）→ 启动状态机。需要两个仓库变量：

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
scripts/targets.sh                     # 每个 TG 里的机器、健康状态、实际运行的版本
scripts/weights.sh                     # listener 当前权重
scripts/boom.sh 30                     # 对 TG-v2 制造 5xx，触发告警和回滚
scripts/split_test.sh 200              # 200 个不带 cookie 的请求，统计 v1/v2 比例
scripts/sticky_test.sh 20 10           # 20 个用户各发 10 次请求，检查是否始终落在同一版本
scripts/sticky_test.sh 20 10 --reuse   # 复用上次的 cookie（权重变化或回滚后观察老用户）
```

## 清理

```bash
tofu destroy
```

费用约 $0.11/小时（ALB + 4 × t3.micro + 公网 IPv4），实验结束请及时 destroy。

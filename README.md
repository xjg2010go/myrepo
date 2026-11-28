# canary-lab

用 ALB 加权 target group 做灰度分流的实验环境（OpenTofu）。

```
ALB :80（只允许 allowed_cidr）
  ├── 默认规则：v1 权重 90 / v2 权重 10，target group 粘性
  └── 规则 priority 10：Header X-Canary: always → 强制走 v2
TG-v1 → EC2 nginx（返回 version=v1）
TG-v2 → EC2 nginx（返回 version=v2）
```

## 使用

```bash
echo 'allowed_cidr = "<你的公网IP>/32"' > terraform.tfvars
tofu init
tofu apply
```

调整分流（Terraform 是唯一的配置来源，不要在控制台改）：

```bash
tofu apply -var v1_weight=50 -var v2_weight=50   # 50/50
tofu apply -var v2_enabled=false                 # 硬回滚：把 TG-v2 从规则里移除
tofu apply -var stickiness_enabled=false         # 关闭粘性
```

## 测试脚本

```bash
scripts/split_test.sh 200          # 200 个不带 cookie 的请求，统计 v1/v2 比例
scripts/sticky_test.sh 20 10       # 20 个用户各发 10 次请求，检查是否始终落在同一版本
scripts/sticky_test.sh 20 10 --reuse   # 复用上次的 cookie（改权重后观察老用户）
curl -H 'X-Canary: always' "$(tofu output -raw alb_url)/"   # 强制走 v2
```

## 清理

```bash
tofu destroy
```

费用约 $0.07/小时（ALB + 2 × t3.micro + 公网 IPv4），实验结束请及时 destroy。

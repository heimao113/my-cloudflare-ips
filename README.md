# CF-3Net-Finder（单网环境自动扫描与三网优化 IP 框架）

专为 **单运营商软路由（如仅电信宽带 + 长期开启 OpenBox/FakeIP）** 设计的全自动新段扫描与三网（电信 / 联通 / 移动）优化 IP 筛选框架。

## 核心特性
1. **物理级绕过 OpenBox 与 FakeIP**：通过 `install-bypass.sh` 建立独立 `nftables` 表，为 `cfscan` 组打上直连标记（`fwmark 0x02000024`），扫段与 `cfdata` 测速全程走真实物理宽带出口，不改动 OpenBox 原配置。
2. **主动扫新段（不重复扫老段）**：从 `asns.txt` 自动经 RIPEstat 拉取最新 IPv4 前缀（7 天本地缓存），按 `/24` 拆分并持久化记录已扫网段，持续挖掘全新可用反代 IP；支持 `custom-cidrs.txt` 自定义优先段。
3. **单网也能测三网**：本地 `cfdata` 测出真实电信高带宽候选后，按 `/24` 去重调用 **Globalping** 中国电信、联通、移动探针远程实测延迟与丢包率，只将三网均稳的精品写入 `ip-3net-best.csv` / `ip-3net-best.txt`。
4. **多层防风控机制**：
   - `flock` 独占锁防并发重入；
   - 定时模式随机 `0~300s` 抖动延时，避开固定整点；
   - 严格控制每轮新 `/24` 数量、并发线程数（50）、单流测速达标上限（8 个即停）；
   - Globalping 请求间隔 3 秒，遇 `429` 自动熔断保护；
   - GitHub 推送仅在结果有变更时提交，敏感配置全部 `.gitignore`。

## 目录结构
- `install-bypass.sh`：OpenWrt / iStoreOS 绕过 OpenBox + FakeIP 安装脚本
- `scan-3net.sh`：新段扫描 + `cfdata` 直连测速 + Globalping 三网复筛主脚本
- `push-github.sh`：SSH 密钥免密推送脚本
- `asns.txt`：目标高速三网友好 ASN 列表
- `custom-cidrs.txt`：自定义优先扫描 CIDR 网段
- `config.env.example`：配置模板（复制为 `config.env` 使用）
- `ip-3net-best.csv` / `ip-3net-best.txt`：三网优化精品 IP 库

## 常用命令
```bash
# 手动执行一轮新段扫描 + 三网复筛
/usr/share/cf3net/scan-3net.sh

# 定时任务模式（带随机防风控抖动）
/usr/share/cf3net/scan-3net.sh --cron

# 直接复筛已有 CSV 中的高速 IP
/usr/share/cf3net/scan-3net.sh --from-csv /usr/share/tgcfip/ip-featured.csv

# 手动推送到 GitHub
/usr/share/cf3net/push-github.sh
```

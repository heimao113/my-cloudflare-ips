# CF-3Net-Finder（单网软路由自动扫新段 + 三网优化 IP 框架）

专为 **单运营商软路由（如仅电信宽带 + 长期开启 OpenBox/FakeIP）** 设计的全自动新段扫描、三网（电信 / 联通 / 移动）优化 IP 分层入库、Telegram 通知与 GitHub 自动同步框架。

## 核心特性
1. **物理级绕过 OpenBox 与 FakeIP**：`install-bypass.sh` 建立独立 `nftables` 表，给 `cfscan` 组打直连标记（`fwmark 0x02000024`），扫段与 `cfdata` 测速全程走真实物理宽带出口，不改动 OpenBox 原配置。
2. **主动扫新段（不重复扫老段）**：从 `asns.txt` 自动经 RIPEstat 拉取最新 IPv4 前缀（7 天本地缓存），按 `/24` 拆分并持久化记录已扫网段；支持 `custom-cidrs.txt` 自定义优先段。
3. **三层 IP 库自动分级**：
   - `ip-pool.csv`：本地电信直连测速达标的高速 IP 池；
   - `ip-3net-all.csv` / `ip-3net-all.txt`：经 Globalping 国内三网实测达标的**三网 IP 库**；
   - `ip-3net-best.csv` / `ip-3net-best.txt`：三网全通 + 极低延迟丢包 + 高下载速度的**三网精品 IP 库**。
4. **Telegram 机器人自动通知**：每次扫描后推送本地 IP 库新增量、三网 IP 库入库明细、三网精品 IP 库入库明细与 GitHub 同步状态。
5. **多层防风控机制**：`flock` 防重入锁 + 定时 `0~300s` 随机抖动 + 温和扫段与并发上限 + RIPEstat 7 天缓存 + Globalping 3 秒间隔与 `429` 自动熔断。

## 常用命令
```bash
# 手动执行一轮新段扫描 + 三网复筛 + TG 通知 + GitHub 推送
/usr/share/cf3net/scan-3net.sh

# 定时任务模式（带随机防风控抖动）
/usr/share/cf3net/scan-3net.sh --cron

# 直接复筛已有 CSV
/usr/share/cf3net/scan-3net.sh --from-csv /usr/share/tgcfip/ip-featured.csv

# 测试 Telegram 通知通道
/usr/share/cf3net/notify-tg.sh --test
```

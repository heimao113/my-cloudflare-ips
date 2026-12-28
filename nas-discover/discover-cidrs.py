#!/usr/bin/env python3
"""
飞牛 NAS 三网精品 IP 段自动发现与 GitHub 同步工具 (适配 heimao113/my-cloudflare-ips)
- 零本地端口扫描：通过 RIPEstat BGP 路由表拉取 asns.txt 中的宣告前缀
- 通过 Globalping 公开 API 发起国内三网 (电信/联通/移动) 远程 MTR 路由检测
- 识别 CN2 / AS9929 / CMIN2 / 三网低延迟段，按 trace-3net.sh 相同格式写入 premium-cidrs.txt & trace-results.csv
- 自动 git pull --rebase 并推送回 GitHub，与软路由 scan-3net.sh 无缝联动
"""

from __future__ import annotations

import argparse
import fcntl
import ipaddress
import json
import os
import random
import re
import subprocess
import sys
import time
import urllib.error
import urllib.request
from datetime import datetime
from pathlib import Path

BASE_DIR = Path(__file__).resolve().parent
REPO_DIR = BASE_DIR / "repo"
CACHE_DIR = BASE_DIR / "cache"
CONFIG_FILE = BASE_DIR / "config.env"
LOCK_FILE = Path("/tmp/cf3net-discover.lock")

RIPESTAT_URL = "https://stat.ripe.net/data/announced-prefixes/data.json?resource={asn}"
GLOBALPING_URL = "https://api.globalping.io/v1/measurements"
USER_AGENT = "cf3net-nas-discover/1.0"

LOC_JSON = [
    {"country": "CN", "asn": 4134, "limit": 1},
    {"country": "CN", "asn": 4837, "limit": 1},
    {"country": "CN", "asn": 9808, "limit": 1},
]
FALLBACK_LOC = [{"country": "CN", "limit": 3}]


def load_env(path: Path) -> dict[str, str]:
    env: dict[str, str] = {}
    if not path.exists():
        return env
    for raw in path.read_text(encoding="utf-8", errors="ignore").splitlines():
        line = raw.strip()
        if not line or line.startswith("#") or "=" not in line:
            continue
        k, v = line.split("=", 1)
        env[k.strip()] = v.strip().strip('"').strip("'")
    return env


def http_json(url: str, *, method: str = "GET", body: dict | None = None, headers: dict | None = None, timeout: int = 20) -> tuple[int, dict]:
    req_headers = {"User-Agent": USER_AGENT, "Accept": "application/json"}
    if headers:
        req_headers.update(headers)
    data = None
    if body is not None:
        data = json.dumps(body).encode("utf-8")
        req_headers["Content-Type"] = "application/json"
    req = urllib.request.Request(url, data=data, headers=req_headers, method=method)
    try:
        with urllib.request.urlopen(req, timeout=timeout) as resp:
            raw = resp.read().decode("utf-8", errors="replace")
            return resp.status, json.loads(raw) if raw else {}
    except urllib.error.HTTPError as e:
        raw = e.read().decode("utf-8", errors="replace") if e.fp else ""
        try:
            payload = json.loads(raw) if raw else {}
        except Exception:
            payload = {"raw": raw[:200]}
        return e.code, payload
    except Exception as e:
        return 0, {"error": str(e)}


def run_git(args: list[str], cwd: Path, check: bool = True) -> subprocess.CompletedProcess:
    env = os.environ.copy()
    env.setdefault(
        "GIT_SSH_COMMAND",
        "ssh -i /home/heimao13/.ssh/id_ed25519 -o StrictHostKeyChecking=no -o BatchMode=yes",
    )
    return subprocess.run(
        ["git", *args],
        cwd=str(cwd),
        env=env,
        text=True,
        capture_output=True,
        check=check,
    )


def parse_asns(asns_file: Path, extra_asns: str = "") -> list[str]:
    found: list[str] = []
    seen: set[str] = set()
    sources = []
    if asns_file.exists():
        sources.extend(asns_file.read_text(encoding="utf-8", errors="ignore").splitlines())
    if extra_asns:
        sources.extend(re.split(r"[\s,;]+", extra_asns))
    for line in sources:
        line = line.split("#", 1)[0].strip()
        m = re.search(r"(?:AS)?(\d+)", line, re.IGNORECASE)
        if not m:
            continue
        asn = f"AS{m.group(1)}"
        if asn not in seen:
            seen.add(asn)
            found.append(asn)
    return found


def fetch_asn_prefixes(asn: str, cache_ttl_days: int = 7) -> list[str]:
    CACHE_DIR.mkdir(parents=True, exist_ok=True)
    cache_file = CACHE_DIR / f"{asn}.json"
    now = time.time()
    if cache_file.exists() and (now - cache_file.stat().st_mtime) < cache_ttl_days * 86400:
        try:
            return json.loads(cache_file.read_text(encoding="utf-8"))
        except Exception:
            pass

    status, payload = http_json(RIPESTAT_URL.format(asn=asn), timeout=20)
    if status != 200:
        print(f"  [RIPEstat] 拉取 {asn} 失败 (HTTP {status})", flush=True)
        return []
    prefixes = []
    for row in (payload.get("data") or {}).get("prefixes") or []:
        p = str(row.get("prefix") or "").strip()
        if ":" in p or "/" not in p:
            continue
        prefixes.append(p)
    cache_file.write_text(json.dumps(prefixes), encoding="utf-8")
    return prefixes


def expand_to_slash24(prefixes: list[str], max_per_prefix: int = 32) -> list[str]:
    """将 BGP IPv4 前缀拆分为 /24 候选段（对超大段均匀抽样，避免单个大厂占满队列）。"""
    result: list[str] = []
    seen: set[str] = set()
    for p in prefixes:
        try:
            net = ipaddress.IPv4Network(p, strict=False)
        except ValueError:
            continue
        if net.is_private or net.is_reserved or net.is_loopback or net.is_multicast:
            continue
        if net.prefixlen > 24:
            continue
        total_24 = 1 << (24 - net.prefixlen)
        base_int = int(net.network_address)
        if total_24 <= max_per_prefix:
            indices = range(total_24)
        else:
            step = total_24 / max_per_prefix
            indices = [int(i * step) for i in range(max_per_prefix)]
        for idx in indices:
            sub = f"{ipaddress.IPv4Address(base_int + (idx << 8))}/24"
            if sub not in seen:
                seen.add(sub)
                result.append(sub)
    return result


def load_traced_nets(trace_csv: Path) -> set[str]:
    traced: set[str] = set()
    if not trace_csv.exists():
        return traced
    for line in trace_csv.read_text(encoding="utf-8", errors="ignore").splitlines():
        m = re.match(r"^(\d+\.\d+\.\d+\.0/24),", line.strip())
        if m:
            traced.add(m.group(1))
    return traced


def load_premium_nets(premium_file: Path) -> set[str]:
    nets: set[str] = set()
    if not premium_file.exists():
        return nets
    for line in premium_file.read_text(encoding="utf-8", errors="ignore").splitlines():
        m = re.match(r"^(\d+\.\d+\.\d+\.0/24)\b", line.strip())
        if m:
            nets.add(m.group(1))
    return nets


def pick_candidates(asns: list[str], traced: set[str], batch_size: int) -> list[tuple[str, str]]:
    """按 ASN 轮询抽样，确保每次都均衡覆盖多个三网友好 ASN 的未测 /24 段。"""
    per_asn_queues: list[tuple[str, list[str]]] = []
    for asn in asns:
        prefixes = fetch_asn_prefixes(asn)
        subs = [s for s in expand_to_slash24(prefixes) if s not in traced]
        if subs:
            random.shuffle(subs)
            per_asn_queues.append((asn, subs))

    picked: list[tuple[str, str]] = []
    seen: set[str] = set()
    idx = 0
    while len(picked) < batch_size and per_asn_queues:
        progressed = False
        for asn, q in list(per_asn_queues):
            if idx < len(q):
                net24 = q[idx]
                progressed = True
                if net24 not in seen:
                    seen.add(net24)
                    picked.append((asn, net24))
                    if len(picked) >= batch_size:
                        break
        if not progressed:
            break
        idx += 1
    return picked


def classify_probe_isp(probe: dict) -> str:
    asn = int(probe.get("asn") or 0)
    net = str(probe.get("network") or "").lower()
    if asn in (4134, 4809, 4812) or "telecom" in net or "chinanet" in net:
        return "CT"
    if asn in (4837, 9929, 17621) or "unicom" in net:
        return "CU"
    if asn in (9808, 56040, 56041, 56047, 58453) or "mobile" in net:
        return "CM"
    return "OTHER"


def analyze_isp_route(items: list[dict], isp: str) -> tuple[str, float, int]:
    if not items:
        return "无探针", -1.0, 0
    hops = (items[0].get("result") or {}).get("hops") or []
    asns: set[int] = set()
    ips: list[str] = []
    last_rtt = -1.0
    for h in hops:
        for a in h.get("asn") or []:
            try:
                asns.add(int(a))
            except Exception:
                pass
        addr = str(h.get("resolvedAddress") or "")
        if addr:
            ips.append(addr)
        avg = (h.get("stats") or {}).get("avg")
        if avg is not None:
            try:
                last_rtt = float(avg)
            except Exception:
                pass

    ip_blob = " ".join(ips)
    if isp == "CT":
        if 4809 in asns or "59.43." in ip_blob:
            tag, prem = "CN2", 1
        elif 4134 in asns or "202.97." in ip_blob:
            tag, prem = "163", 0
        else:
            tag, prem = "直连/其他", 0
    elif isp == "CU":
        if 9929 in asns or "218.105." in ip_blob or "210.51." in ip_blob:
            tag, prem = "9929", 1
        elif 4837 in asns:
            tag, prem = "4837", 0
        else:
            tag, prem = "直连/其他", 0
    else:
        if 58807 in asns or "223.120." in ip_blob:
            tag, prem = "CMIN2", 1
        elif 58453 in asns:
            tag, prem = "CMI", 0
        else:
            tag, prem = "直连/其他", 0

    rtt = round(last_rtt, 1) if last_rtt > 0 else -1.0
    return tag, rtt, prem


def trace_net24(net24: str, token: str = "") -> tuple[str, dict] | tuple[None, str]:
    target_ip = net24.replace(".0/24", ".1")
    headers = {"Authorization": f"Bearer {token}"} if token else {}

    payload = {
        "type": "mtr",
        "target": target_ip,
        "locations": LOC_JSON,
        "measurementOptions": {"packets": 3},
    }
    status, resp = http_json(GLOBALPING_URL, method="POST", body=payload, headers=headers, timeout=20)
    mid = resp.get("id")

    if not mid and "no_probes_found" in json.dumps(resp):
        payload["locations"] = FALLBACK_LOC
        status, resp = http_json(GLOBALPING_URL, method="POST", body=payload, headers=headers, timeout=20)
        mid = resp.get("id")

    if not mid:
        if status == 429 or "too_many_requests" in json.dumps(resp).lower():
            return None, "RATE_LIMIT"
        return None, f"HTTP {status}: {str(resp)[:120]}"

    data = {}
    for _ in range(25):
        time.sleep(1.0)
        st_code, data = http_json(f"{GLOBALPING_URL}/{mid}", headers=headers, timeout=15)
        if st_code == 200 and data.get("status") not in (None, "", "in-progress"):
            break

    results = data.get("results") or []
    ct_items = [r for r in results if classify_probe_isp(r.get("probe") or {}) == "CT"]
    cu_items = [r for r in results if classify_probe_isp(r.get("probe") or {}) == "CU"]
    cm_items = [r for r in results if classify_probe_isp(r.get("probe") or {}) == "CM"]

    ct_tag, ct_rtt, ct_p = analyze_isp_route(ct_items, "CT")
    cu_tag, cu_rtt, cu_p = analyze_isp_route(cu_items, "CU")
    cm_tag, cm_rtt, cm_p = analyze_isp_route(cm_items, "CM")

    p_cnt = ct_p + cu_p + cm_p
    if ct_p == 1 and p_cnt == 3:
        grade = "S+级-三网满血"
    elif ct_p == 1 and p_cnt >= 2:
        grade = "S级-电信CN2多网精品"
    elif ct_p == 1:
        grade = "A级-电信CN2精品"
    elif p_cnt >= 2:
        grade = "B级-联移精品(电信163)"
    elif (0 < ct_rtt < 90) and (0 < cu_rtt < 90):
        grade = "A级-低延迟直连"
    else:
        grade = "普通"

    return target_ip, {
        "ct_tag": ct_tag, "ct_rtt": ct_rtt,
        "cu_tag": cu_tag, "cu_rtt": cu_rtt,
        "cm_tag": cm_tag, "cm_rtt": cm_rtt,
        "grade": grade,
    }


def fmt_rtt(v: float) -> str:
    if v < 0:
        return "-1"
    return str(int(v)) if v.is_integer() else str(v)


def main() -> int:
    parser = argparse.ArgumentParser(description="飞牛 NAS 三网精品 CIDR 自动发现并同步 GitHub")
    parser.add_argument("--cron", action="store_true", help="定时模式（启用随机抖动）")
    parser.add_argument("--batch", type=int, default=0, help="单轮检测 /24 数量（默认读取 config.env 或 12）")
    parser.add_argument("--no-push", action="store_true", help="仅本地写入，不执行 git push")
    args = parser.parse_args()

    lock_fp = open(LOCK_FILE, "w")
    try:
        fcntl.flock(lock_fp.fileno(), fcntl.LOCK_EX | fcntl.LOCK_NB)
    except BlockingIOError:
        print("[discover] 已有实例在运行，跳过本次。", flush=True)
        return 0

    cfg = load_env(CONFIG_FILE)
    batch_size = args.batch or int(cfg.get("BATCH_SIZE", "12"))
    trace_delay = float(cfg.get("TRACE_DELAY", "3.5"))
    token = cfg.get("GLOBALPING_TOKEN", "")
    extra_asns = cfg.get("EXTRA_ASNS", "")
    branch = cfg.get("GITHUB_BRANCH", "main")

    if args.cron:
        jitter = random.randint(0, 120)
        print(f"[discover] 定时模式随机等待 {jitter}s...", flush=True)
        time.sleep(jitter)

    if not (REPO_DIR / ".git").exists():
        print(f"[discover] 仓库目录不存在: {REPO_DIR}", flush=True)
        return 1

    # 1. 拉取远端最新提交（兼容软路由刚推送的新提交）
    print(f"[{datetime.now():%F %T}] 同步远端仓库 ({branch})...", flush=True)
    pull_res = run_git(["pull", "--rebase", "--autostash", "origin", branch], REPO_DIR, check=False)
    if pull_res.returncode != 0:
        print(f"[discover] git pull 警告: {pull_res.stderr.strip()}", flush=True)

    asns_file = REPO_DIR / "asns.txt"
    trace_csv = REPO_DIR / "trace-results.csv"
    premium_file = REPO_DIR / "premium-cidrs.txt"

    if not trace_csv.exists() or trace_csv.stat().st_size == 0:
        trace_csv.write_text(
            "网段/24,测试IP,电信线路,电信延迟ms,联通线路,联通延迟ms,移动线路,移动延迟ms,评级,检测时间\n",
            encoding="utf-8",
        )
    if not premium_file.exists() or premium_file.stat().st_size == 0:
        premium_file.write_text(
            "# 经三网 Traceroute (MTR) 实测验证的精品线路网段 (CN2/9929/CMIN2/三网低延迟)\n",
            encoding="utf-8",
        )

    asns = parse_asns(asns_file, extra_asns)
    traced = load_traced_nets(trace_csv)
    premium_nets = load_premium_nets(premium_file)
    candidates = pick_candidates(asns, traced, batch_size)

    if not candidates:
        print("[discover] 所有 ASN 的待测 /24 段均已追踪完毕。", flush=True)
        return 0

    print(
        f"[{datetime.now():%F %T}] 从 {len(asns)} 个 ASN 中选取 {len(candidates)} 个新 /24 段进行三网 MTR 路由检测...",
        flush=True,
    )

    now_str = datetime.now().strftime("%Y-%m-%d %H:%M:%S")
    traced_count = 0
    premium_added = 0

    for i, (asn, net24) in enumerate(candidates, 1):
        print(f"  ({i}/{len(candidates)}) [{asn}] {net24} ... ", end="", flush=True)
        target_ip, res = trace_net24(net24, token=token)
        if target_ip is None:
            print(f"失败: {res}", flush=True)
            if res == "RATE_LIMIT":
                print("[防风控] 触发 Globalping 频率限制，立即熔断本轮。", flush=True)
                break
            time.sleep(trace_delay)
            continue

        assert isinstance(res, dict)
        ct_r = fmt_rtt(res["ct_rtt"])
        cu_r = fmt_rtt(res["cu_rtt"])
        cm_r = fmt_rtt(res["cm_rtt"])
        grade = res["grade"]
        print(
            f"电信:{res['ct_tag']}({ct_r}ms) | 联通:{res['cu_tag']}({cu_r}ms) | 移动:{res['cm_tag']}({cm_r}ms) => [{grade}]",
            flush=True,
        )

        # 写入 trace-results.csv
        existing_lines = [
            l for l in trace_csv.read_text(encoding="utf-8", errors="ignore").splitlines()
            if not l.startswith(f"{net24},")
        ]
        existing_lines.append(
            f"{net24},{target_ip},{res['ct_tag']},{ct_r},{res['cu_tag']},{cu_r},{res['cm_tag']},{cm_r},{grade},{now_str}"
        )
        trace_csv.write_text("\n".join(existing_lines) + "\n", encoding="utf-8")
        traced_count += 1

        # S级 / A级 写入 premium-cidrs.txt
        if grade in ("S+级-三网满血", "S级-电信CN2多网精品", "A级-电信CN2精品", "A级-低延迟直连") and net24 not in premium_nets:
            premium_nets.add(net24)
            entry = (
                f"{net24:<18} # [{grade}] "
                f"电信:{res['ct_tag']}({ct_r}ms) 联通:{res['cu_tag']}({cu_r}ms) 移动:{res['cm_tag']}({cm_r}ms)\n"
            )
            with premium_file.open("a", encoding="utf-8") as pf:
                pf.write(entry)
            premium_added += 1

        if i < len(candidates):
            time.sleep(trace_delay)

    print(
        f"[{datetime.now():%F %T}] 本轮完成：新测 {traced_count} 段，新增精品段 {premium_added} 个。",
        flush=True,
    )

    if traced_count == 0 or args.no_push:
        return 0

    run_git(["add", "premium-cidrs.txt", "trace-results.csv"], REPO_DIR, check=False)
    diff_res = run_git(["diff", "--cached", "--quiet"], REPO_DIR, check=False)
    if diff_res.returncode == 0:
        print("[GitHub] 无新变化，跳过提交。", flush=True)
        return 0

    msg = f"chore(nas-discover): +{premium_added} premium / +{traced_count} traced CIDRs {datetime.now():%F %H:%M}"
    run_git(["commit", "-m", msg], REPO_DIR, check=True)

    # 推送前再 rebase 一次，避免与软路由并发 push 冲突
    run_git(["pull", "--rebase", "origin", branch], REPO_DIR, check=False)
    push_res = run_git(["push", "origin", branch], REPO_DIR, check=False)
    if push_res.returncode == 0:
        print(f"[GitHub] 已自动推送到 origin/{branch}：{msg}", flush=True)
    else:
        print(
            f"[GitHub] 推送失败（本地已 commit，待 Deploy Key 配置后下次自动推送）：{push_res.stderr.strip()}",
            flush=True,
        )
    return 0


if __name__ == "__main__":
    sys.exit(main())

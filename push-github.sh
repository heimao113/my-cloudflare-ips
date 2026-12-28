#!/bin/bash
set -eu

BASE="/usr/share/cf3net"
[ -f "$BASE/config.env" ] && source "$BASE/config.env"

GITHUB_REPO_SSH="${GITHUB_REPO_SSH:-}"
GITHUB_BRANCH="${GITHUB_BRANCH:-main}"
SSH_CMD="ssh -y -i /root/.ssh/id_dropbear_cf3net"

if [ -z "$GITHUB_REPO_SSH" ]; then
    echo "[GitHub] 未配置 GITHUB_REPO_SSH，跳过推送。"
    exit 0
fi

cd "$BASE"

if [ ! -d .git ]; then
    git init -b "$GITHUB_BRANCH"
    git config user.name "cf3net-bot"
    git config user.email "cf3net-bot@users.noreply.github.com"
fi

if git remote get-url origin >/dev/null 2>&1; then
    git remote set-url origin "$GITHUB_REPO_SSH"
else
    git remote add origin "$GITHUB_REPO_SSH"
fi

git add .gitignore README.md config.env.example asns.txt custom-cidrs.txt premium-cidrs.txt trace-results.csv \
    scan-3net.sh push-github.sh notify-tg.sh scan-inbox.sh fetch-hunter.sh trace-3net.sh check-alive.sh check-pool.sh sync-cf-dns.sh install-bypass.sh \
    nas-discover/discover-cidrs.py nas-discover/config.env.example web/index.html web/cgi-bin/api \
    ip-pool.csv ip-pool.txt ip-3net-all.csv ip-3net-all.txt ip-3net-best.csv ip-3net-best.txt 2>/dev/null || true

if git diff --cached --quiet; then
    echo "[GitHub] 本地无新改动，尝试同步远端最新提交..."
    GIT_SSH_COMMAND="$SSH_CMD" git pull --rebase --autostash origin "$GITHUB_BRANCH" || true
    exit 0
fi

ALL_CNT=0; BEST_CNT=0
[ -f ip-3net-all.txt ] && ALL_CNT=$(wc -l < ip-3net-all.txt | tr -d ' ')
[ -f ip-3net-best.txt ] && BEST_CNT=$(wc -l < ip-3net-best.txt | tr -d ' ')
git commit -m "chore(3net): update 3net(${ALL_CNT}) & best(${BEST_CNT}) IPs $(date '+%F %H:%M')"
GIT_SSH_COMMAND="$SSH_CMD" git pull --rebase --autostash origin "$GITHUB_BRANCH"
GIT_SSH_COMMAND="$SSH_CMD" git push -u origin "$GITHUB_BRANCH"
echo "[GitHub] 已成功同步并推送到 $GITHUB_REPO_SSH ($GITHUB_BRANCH)。"

#!/usr/bin/env bash
# 一键安装入口：从 GitHub 下载主脚本并以 root 执行
# 用法：bash <(curl -fsSL https://raw.githubusercontent.com/zsl670324/android-ikev2-vpn/main/quick-install.sh)
set -euo pipefail

REPO="${REPO:-zsl670324/android-ikev2-vpn}"
BRANCH="${BRANCH:-main}"
BASE="https://raw.githubusercontent.com/${REPO}/${BRANCH}"

[ "$(id -u)" -eq 0 ] || { echo "请用 root 运行：sudo bash $0" >&2; exit 1; }

TMP="$(mktemp /tmp/ikev2-install.XXXXXX.sh)"
trap 'rm -f "$TMP"' EXIT

echo "[*] 下载 ${BASE}/ikev2-install.sh"
curl -fsSL "${BASE}/ikev2-install.sh" -o "$TMP" || { echo "下载失败，请检查 REPO 与网络" >&2; exit 1; }
chmod 700 "$TMP"

echo "[*] 执行安装"
bash "$TMP" "$@"

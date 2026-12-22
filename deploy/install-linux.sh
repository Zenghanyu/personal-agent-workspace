#!/usr/bin/env bash
# First install for a single Linux user. Do not replace an existing identity or service.
set -euo pipefail
umask 077
if [[ $(uname -s) != Linux || $EUID == 0 ]]; then
  echo '请在 Linux 上以运行 OpenClaw 的普通用户安装。' >&2
  exit 1
fi
cd "$(dirname "$0")/.."
base="$HOME/.local/share/paw"
unit="$HOME/.config/systemd/user/paw.service"
gateway="$HOME/.openclaw/openclaw.json"
for item in "$HOME/.paw" "$base" "$unit"; do
  if [[ -e "$item" || -L "$item" ]]; then
    printf '已有路径，停止安装 %s\n' "$item" >&2
    exit 1
  fi
done
if [[ ! -f "$gateway" || ! -r "$gateway" ]]; then
  echo '请先为当前用户配置 OpenClaw 网关。' >&2
  exit 1
fi
for tool in git tar ruby python3 tailscale systemctl systemd-analyze loginctl; do
  command -v "$tool" >/dev/null || { echo "找不到 $tool" >&2; exit 1; }
done
if [[ $(systemctl --user show -p LoadState --value paw.service) != not-found ]]; then
  echo '请检查现有用户服务和 systemd 连接，停止安装' >&2
  exit 1
fi
python3 -c 'import sys; sys.exit("需要 Python 3.11 或以上版本" if sys.version_info < (3, 11) else 0)'
tailscale ip -4 >/dev/null
uv_bin=
if ! python3 -c 'import venv, ensurepip' 2>/dev/null; then
  uv_bin=$(command -v uv || printf '%s' "$HOME/.local/bin/uv")
  if [[ ! -x "$uv_bin" ]]; then
    echo '请先安装与 python3 匹配的 venv 包或 uv' >&2
    exit 1
  fi
fi
rev=$(git rev-parse --verify HEAD)
release="$base/releases/$rev"
mkdir -p "$(dirname "$base")"
mkdir "$base"
mkdir -p "$release"
git archive "$rev" -- core device deploy/paw.service deploy/check_node.py | tar -xf - -C "$release"
py="$base/venv/bin/python"
if [[ -n "$uv_bin" ]]; then
  "$uv_bin" venv --python "$(command -v python3)" "$base/venv"
  "$uv_bin" pip install --python "$py" -r "$release/device/requirements.txt"
else
  python3 -m venv "$base/venv"
  "$py" -m pip install -r "$release/device/requirements.txt"
fi
ln -s "releases/$rev" "$base/current"
cd "$base/current"
"$py" -m device init --role host --name workspace-host --gateway "$gateway"
systemd-analyze --user verify deploy/paw.service
mkdir -p "$(dirname "$unit")"
# Use a hard link in the destination directory to publish without overwriting.
temp_unit=$(mktemp "$(dirname "$unit")/.paw.XXXXXXXX")
trap 'rm -f -- "$temp_unit"' EXIT
cat deploy/paw.service > "$temp_unit"
ln -T "$temp_unit" "$unit"
systemctl --user daemon-reload
systemctl --user enable --now paw.service
"$py" -m deploy.check_node
systemctl --user is-active paw.service
loginctl show-user "$(id -u)" -p Linger

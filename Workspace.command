#!/bin/sh
set -eu
umask 077
cd "$(dirname "$0")"
export PATH="/opt/homebrew/bin:/usr/local/bin:$PATH"
if ! command -v python3.13 >/dev/null 2>&1; then
    echo '需要 Python 3.13。请安装后再次打开 Workspace。'
    exit 1
fi
exec python3.13 -I desktop/launch.py "$@"

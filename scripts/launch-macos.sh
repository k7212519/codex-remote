#!/bin/sh
set -eu
umask 077
root=$(CDPATH= cd -P "$(dirname "$0")/.." && pwd -P)
cd "$root"
manager="$root/mac/codex-remote"
if [ ! -x "$manager" ]; then manager="$root/mac/target/release/codex-remote"; fi
[ -x "$manager" ] || { echo '请先用 Cargo 构建 Mac 服务'; exit 1; }
case "${1:-mcp}" in
  open)
    case "${2:-}" in
      '') exec "$manager" --foreground ;;
      --no-browser) exec "$manager" --foreground --no-browser ;;
      *) exit 2 ;;
    esac ;;
  mcp|stop|web) exec "$manager" "--${1:-mcp}" ;;
  *) exit 2 ;;
esac

#!/usr/bin/env bash
# verify.sh — check that the local bare copies, GitHub and Gitee agree on refs.
#
# Usage: verify.sh [--config PATH]
set -uo pipefail

CONFIG="${GITMIRROR_CONFIG:-/srv/gitmirror/config.env}"

while [ $# -gt 0 ]; do
  case "$1" in
    --config) CONFIG="${2:-}"; shift 2 ;;
    -h|--help) echo "用法: verify.sh [--config PATH]"; exit 0 ;;
    *) echo "未知参数: $1" >&2; exit 2 ;;
  esac
done

TARGET_HOST="${TARGET_HOST:-gitee.com}"
TARGET_OWNER="${TARGET_OWNER:-}"
MIRROR_DIR="${MIRROR_DIR:-/srv/gitmirror}"

if [ ! -r "$CONFIG" ]; then echo "错误: 配置文件不存在或不可读: $CONFIG" >&2; exit 1; fi
# shellcheck disable=SC1090
. "$CONFIG"

if [ -z "${TARGET_OWNER:-}" ]; then echo "错误: 配置缺少 TARGET_OWNER" >&2; exit 1; fi

REPOS_DIR="$MIRROR_DIR/repos"
if [ ! -d "$REPOS_DIR" ]; then echo "错误: 没有找到 $REPOS_DIR" >&2; exit 1; fi

export GIT_TERMINAL_PROMPT=0

list_refs() { # $1 = git args... prints "refname sha" lines, peeled tags removed
  git -C "$REPO_DIR" ls-remote --heads --tags "$@" 2>/dev/null \
    | awk '!/\^\{\}$/ {print $2" "$1}' | sort
}

fail=0
total=0
ok=0

for d in "$REPOS_DIR"/*.git; do
  [ -d "$d" ] || continue
  total=$((total + 1))
  name=$(basename "$d" .git)
  REPO_DIR="$d"

  # local bare refs: "refname sha"
  local_refs=$(git -C "$d" for-each-ref --format='%(refname) %(objectname)' refs/heads refs/tags | sort)
  src_refs=$(REPO_DIR="$d" list_refs origin)
  dst_refs=$(REPO_DIR="$d" list_refs "https://$TARGET_HOST/$TARGET_OWNER/$name.git")

  if [ "$local_refs" = "$src_refs" ] && [ "$local_refs" = "$dst_refs" ]; then
    ok=$((ok + 1))
    printf 'OK   %-28s %s refs\n' "$name" "$(printf '%s\n' "$local_refs" | grep -c . || true)"
  else
    fail=$((fail + 1))
    printf 'FAIL %-28s\n' "$name"
    if [ "$local_refs" != "$src_refs" ]; then
      printf '  local vs GitHub:\n'
      diff <(printf '%s\n' "$local_refs") <(printf '%s\n' "$src_refs") | sed 's/^/    /' | head -12
    fi
    if [ "$local_refs" != "$dst_refs" ]; then
      printf '  local vs Gitee:\n'
      diff <(printf '%s\n' "$local_refs") <(printf '%s\n' "$dst_refs") | sed 's/^/    /' | head -12
    fi
  fi
done

printf '\nchecked=%d ok=%d fail=%d\n' "$total" "$ok" "$fail"
[ "$fail" -eq 0 ]

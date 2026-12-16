#!/usr/bin/env bash
# install.sh — 在 Linux（systemd）机器上安装 git-mirror 并启用每小时同步。
#
# 用法:
#   sudo SOURCE_OWNER=Y2ggg TARGET_OWNER=Y2ggg \
#        SOURCE_TOKEN=<github-token> TARGET_TOKEN=<gitee-token> \
#        ./install.sh
#
# 选项:
#   --dir PATH         安装目录（默认 /srv/gitmirror）
#   --user NAME        运行用户（默认 gitmirror）
#   --skip-sync        安装完成后不立即执行首轮同步
#   --no-timer         只安装，不启用 systemd timer
set -euo pipefail

DIR="/srv/gitmirror"
RUN_USER="gitmirror"
SKIP_SYNC=0
ENABLE_TIMER=1

while [ $# -gt 0 ]; do
  case "$1" in
    --dir) DIR="${2:-}"; shift 2 ;;
    --user) RUN_USER="${2:-}"; shift 2 ;;
    --skip-sync) SKIP_SYNC=1; shift ;;
    --no-timer) ENABLE_TIMER=0; shift ;;
    -h|--help) sed -n '2,14p' "$0"; exit 0 ;;
    *) echo "未知参数: $1" >&2; exit 2 ;;
  esac
done

if [ "$(id -u)" -ne 0 ]; then
  echo "错误: 请以 root 运行（sudo）" >&2
  exit 1
fi

for c in git curl python3 systemctl; do
  command -v "$c" >/dev/null 2>&1 || { echo "错误: 缺少依赖命令: $c" >&2; exit 1; }
done

for v in SOURCE_OWNER TARGET_OWNER SOURCE_TOKEN TARGET_TOKEN; do
  if [ -z "${!v:-}" ]; then
    echo "错误: 缺少环境变量 $v" >&2
    echo "示例: sudo SOURCE_OWNER=Y2ggg TARGET_OWNER=Y2ggg SOURCE_TOKEN=... TARGET_TOKEN=... ./install.sh" >&2
    exit 1
  fi
done

SCRIPT_DIR="$(cd "$(dirname "$0")" && pwd)"

# ---------- 1. 运行用户 ----------
if ! id "$RUN_USER" >/dev/null 2>&1; then
  useradd --system --create-home --shell /usr/sbin/nologin "$RUN_USER" 2>/dev/null \
    || useradd --create-home --shell /bin/bash "$RUN_USER"
  echo "已创建用户 $RUN_USER"
fi
RUN_HOME=$(getent passwd "$RUN_USER" | cut -d: -f6)

# ---------- 2. 文件 ----------
install -d -m 755 "$DIR" "$DIR/repos"
install -m 755 "$SCRIPT_DIR/mirror.sh" "$DIR/mirror.sh"
install -m 755 "$SCRIPT_DIR/verify.sh" "$DIR/verify.sh"
install -m 644 "$SCRIPT_DIR/config.example.env" "$DIR/config.example.env"

if [ ! -f "$DIR/config.env" ]; then
  sed -e "s|your-github-user|$SOURCE_OWNER|" \
      -e "s|your-gitee-user|$TARGET_OWNER|" \
      -e "s|^MIRROR_DIR=.*|MIRROR_DIR=\"$DIR\"|" \
      "$SCRIPT_DIR/config.example.env" > "$DIR/config.env"
  echo "已写入 $DIR/config.env"
else
  echo "保留已有 $DIR/config.env"
fi

printf '%s' "$SOURCE_TOKEN" > "$DIR/.github_token"
printf '%s' "$TARGET_TOKEN" > "$DIR/.gitee_token"
chmod 600 "$DIR/.github_token" "$DIR/.gitee_token" "$DIR/config.env"

chown -R "$RUN_USER:$RUN_USER" "$DIR"

# ---------- 3. git 凭据（供 git clone/push 使用） ----------
if [ -n "$RUN_HOME" ] && [ -d "$RUN_HOME" ]; then
  printf 'https://x-access-token:%s@github.com\nhttps://oauth2:%s@gitee.com\n' \
    "$SOURCE_TOKEN" "$TARGET_TOKEN" > "$RUN_HOME/.git-credentials"
  chown "$RUN_USER:$RUN_USER" "$RUN_HOME/.git-credentials"
  chmod 600 "$RUN_HOME/.git-credentials"
  su -s /bin/bash "$RUN_USER" -c 'git config --global credential.helper store; git config --global user.name git-mirror; git config --global user.email git-mirror@localhost' >/dev/null
fi

# ---------- 4. systemd + logrotate ----------
sed -e "s|/srv/gitmirror|$DIR|g" -e "s|^User=gitmirror|User=$RUN_USER|" -e "s|^Group=gitmirror|Group=$RUN_USER|" \
  "$SCRIPT_DIR/systemd/gitmirror.service" > /etc/systemd/system/gitmirror.service
sed -e "s|/srv/gitmirror|$DIR|g" "$SCRIPT_DIR/systemd/gitmirror.timer" > /etc/systemd/system/gitmirror.timer
sed -e "s|/srv/gitmirror|$DIR|g" "$SCRIPT_DIR/logrotate/gitmirror" > /etc/logrotate.d/gitmirror
systemctl daemon-reload

# ---------- 5. 启用 timer ----------
if [ "$ENABLE_TIMER" = 1 ]; then
  systemctl enable --now gitmirror.timer
  echo "已启用 gitmirror.timer"
fi

# ---------- 6. 首轮同步 ----------
if [ "$SKIP_SYNC" = 0 ]; then
  echo "执行首轮同步（可能耗时数分钟）..."
  systemctl start gitmirror.service || true
  systemctl show gitmirror.service -p Result -p ExecMainStatus --value | tr '\n' ' '; echo
fi

echo
echo "安装完成。常用命令:"
echo "  systemctl list-timers gitmirror.timer"
echo "  systemctl start gitmirror.service        # 立即同步"
echo "  tail -f $DIR/mirror.log"
echo "  $DIR/verify.sh                           # 一致性校验"

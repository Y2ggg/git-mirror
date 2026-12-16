#!/usr/bin/env bash
# git-mirror — mirror a GitHub owner's repositories to Gitee and keep a local bare copy.
#
# Usage:
#   mirror.sh [--config PATH] [--dry-run] [--help]
#
# Config: an environment file (default: $GITMIRROR_CONFIG or /srv/gitmirror/config.env),
# see config.example.env for all supported variables.
set -uo pipefail

VERSION="1.0.0"

CONFIG="${GITMIRROR_CONFIG:-/srv/gitmirror/config.env}"
DRY_RUN=0

usage() {
  cat <<'EOF'
git-mirror — GitHub → Gitee 镜像同步（含本地裸仓副本）

用法:
  mirror.sh [选项]

选项:
  --config PATH   配置文件路径（默认: $GITMIRROR_CONFIG 或 /srv/gitmirror/config.env）
  --dry-run       只列出将要执行的动作，不做任何写操作
  -h, --help      显示帮助

退出码:
  0  成功（或无变更）
  1  配置 / 环境 / 同步失败
  2  参数错误
EOF
}

while [ $# -gt 0 ]; do
  case "$1" in
    --config) CONFIG="${2:-}"; shift 2 ;;
    --dry-run) DRY_RUN=1; shift ;;
    -h|--help) usage; exit 0 ;;
    *) echo "未知参数: $1" >&2; usage >&2; exit 2 ;;
  esac
done

# ---------- defaults (may be overridden by the config file) ----------
SOURCE_HOST="${SOURCE_HOST:-github.com}"
SOURCE_OWNER="${SOURCE_OWNER:-}"
TARGET_HOST="${TARGET_HOST:-gitee.com}"
TARGET_OWNER="${TARGET_OWNER:-}"
MIRROR_DIR="${MIRROR_DIR:-/srv/gitmirror}"
MIN_FREE_MB="${MIN_FREE_MB:-1024}"
SOURCE_TOKEN_FILE="${SOURCE_TOKEN_FILE:-$MIRROR_DIR/.github_token}"
TARGET_TOKEN_FILE="${TARGET_TOKEN_FILE:-$MIRROR_DIR/.gitee_token}"
GH_API="${GH_API:-https://api.github.com}"
GITEE_API="${GITEE_API:-https://gitee.com/api/v5}"

if [ ! -r "$CONFIG" ]; then
  echo "错误: 配置文件不存在或不可读: $CONFIG" >&2
  exit 1
fi
# shellcheck disable=SC1090
. "$CONFIG"

for v in SOURCE_OWNER TARGET_OWNER; do
  if [ -z "${!v:-}" ]; then
    echo "错误: 配置缺少 $v（见 config.example.env）" >&2
    exit 1
  fi
done

REPOS_DIR="$MIRROR_DIR/repos"
LOG_FILE="$MIRROR_DIR/mirror.log"
LOCK_FILE="$MIRROR_DIR/.lock"
TMP_DIR="$(mktemp -d "${TMPDIR:-/tmp}/git-mirror.XXXXXX")"
trap 'rm -rf "$TMP_DIR"' EXIT

mkdir -p "$REPOS_DIR" || { echo "无法创建 $REPOS_DIR" >&2; exit 1; }
: >> "$LOG_FILE" 2>/dev/null || { echo "无法写入日志 $LOG_FILE" >&2; exit 1; }

log() { printf '%s %s\n' "$(date '+%Y-%m-%dT%H:%M:%S%z')" "$*" | tee -a "$LOG_FILE" >&2; }

# ---------- single-run lock (Linux flock) ----------
if command -v flock >/dev/null 2>&1; then
  exec 9>"$LOCK_FILE"
  if ! flock -n 9; then
    log "skip: another run is in progress"
    exit 0
  fi
fi

# ---------- disk guard ----------
avail_mb=$(df -Pm "$MIRROR_DIR" 2>/dev/null | awk 'NR==2 {print $4}')
if [ "${avail_mb:-0}" -lt "$MIN_FREE_MB" ]; then
  log "abort: free disk ${avail_mb:-0}MB is below MIN_FREE_MB=${MIN_FREE_MB}MB"
  exit 1
fi

# ---------- tokens ----------
if [ ! -r "$SOURCE_TOKEN_FILE" ]; then log "abort: cannot read $SOURCE_TOKEN_FILE"; exit 1; fi
if [ ! -r "$TARGET_TOKEN_FILE" ]; then log "abort: cannot read $TARGET_TOKEN_FILE"; exit 1; fi
GH_TOKEN=$(tr -d '[:space:]' < "$SOURCE_TOKEN_FILE")
GT_TOKEN=$(tr -d '[:space:]' < "$TARGET_TOKEN_FILE")

gitee_visibility() {
  curl -sS --max-time 20 -H "Authorization: token $GT_TOKEN" "$GITEE_API/repos/$TARGET_OWNER/$1" 2>/dev/null \
    | python3 -c '
import json, sys
try:
    data = json.load(sys.stdin)
except Exception:
    print("")
    raise SystemExit(0)
print("private" if data.get("private") else "public")
' 2>/dev/null
}

# ---------- discover repositories (paginated GitHub API) ----------
fetch_repo_list() {
  local page=1 raw=0 total=0 added
  : > "$TMP_DIR/repos.txt"
  while [ "$page" -le 20 ]; do
    local body="$TMP_DIR/gh-$page.json" code
    code=$(curl -sS --max-time 30 -H "Authorization: token $GH_TOKEN" \
      -H "Accept: application/vnd.github+json" \
      -o "$body" -w '%{http_code}' \
      "$GH_API/user/repos?per_page=100&affiliation=owner&sort=updated&page=$page") || code=000
    if [ "$code" != "200" ]; then
      log "abort: GitHub API returned HTTP $code"
      return 1
    fi
    added=$(python3 - "$body" "$SOURCE_OWNER" "$TMP_DIR/repos.txt" <<'PY'
import json, sys
path, owner, out = sys.argv[1], sys.argv[2], sys.argv[3]
try:
    data = json.load(open(path))
except Exception:
    print("0")
    raise SystemExit(0)
n = 0
with open(out, "a") as f:
    for r in data:
        full = r.get("full_name", "")
        if full.startswith(owner + "/"):
            f.write("%s %s\n" % (full, "private" if r.get("private") else "public"))
            n += 1
print(len(data))
PY
)
    raw=$((raw + ${added:-0}))
    total=$((total + $(wc -l < "$TMP_DIR/repos.txt")))
    [ "${added:-0}" -lt 100 ] && break
    page=$((page + 1))
  done
  log "discovered $(wc -l < "$TMP_DIR/repos.txt") repositories for $SOURCE_OWNER"
}

# ---------- sync one repository ----------
sync_one() {
  local full="$1" vis="$2"
  local name="${full#*/}"
  local dir="$REPOS_DIR/$name.git"
  local src_url="https://$SOURCE_HOST/$full.git"
  local dst_url="https://$TARGET_HOST/$TARGET_OWNER/$name.git"

  # 1. update local bare copy from GitHub
  if [ ! -d "$dir" ]; then
    if [ "$DRY_RUN" = 1 ]; then log "[dry-run] clone $name"; return 0; fi
    if ! git clone --bare -q "$src_url" "$dir" 2>>"$LOG_FILE"; then log "FAIL clone $name"; return 1; fi
    git -C "$dir" config remote.origin.fetch '+refs/heads/*:refs/heads/*'
    git -C "$dir" config remote.origin.tagOpt --tags
    log "clone $name"
  else
    if [ "$DRY_RUN" = 1 ]; then
      log "[dry-run] fetch $name"
    else
      git -C "$dir" remote set-url origin "$src_url"
      if ! git -C "$dir" fetch -q --prune --tags origin '+refs/heads/*:refs/heads/*' 2>>"$LOG_FILE"; then
        log "FAIL fetch $name"; return 1
      fi
    fi
  fi

  # 2. make sure the Gitee repository exists
  local code="" i
  for i in 1 2 3; do
    code=$(curl -sS --max-time 20 -H "Authorization: token $GT_TOKEN" -o "$TMP_DIR/get.json" -w '%{http_code}' \
      "$GITEE_API/repos/$TARGET_OWNER/$name" 2>/dev/null || echo 000)
    [ "$code" = "200" ] || [ "$code" = "404" ] && break
    sleep 3
  done
  if [ "$code" != "200" ]; then
    if [ "$code" != "404" ]; then
      log "FAIL get target $name (HTTP $code)"
      return 1
    fi
    if [ "$DRY_RUN" = 1 ]; then log "[dry-run] create target $name ($vis)"; return 0; fi
    local priv="false"
    [ "$vis" = "private" ] && priv="true"
    local r
    r=$(curl -sS --max-time 30 -o "$TMP_DIR/create.json" -w '%{http_code}' -X POST "$GITEE_API/user/repos" \
      -H "Content-Type: application/json" \
      -d "{\"access_token\":\"$GT_TOKEN\",\"name\":\"$name\",\"private\":$priv,\"auto_init\":false}") || r=000
    if [ "$r" = "201" ]; then
      log "create target $name ($vis)"
    elif [ "$r" = "400" ] || [ "$r" = "422" ]; then
      # Already exists (e.g. a concurrent run or a transient GET failure); verify by reading it back.
      if [ -n "$(gitee_visibility "$name")" ]; then
        log "target $name already exists; continue"
      else
        log "FAIL create target $name (HTTP $r) $(head -c 160 "$TMP_DIR/create.json" | tr '\n' ' ')"
        return 1
      fi
    else
      log "FAIL create target $name (HTTP $r) $(head -c 160 "$TMP_DIR/create.json" | tr '\n' ' ')"
      return 1
    fi
    sleep 2
  fi

  # 3. keep visibility aligned with GitHub
  #    Gitee ignores private=false on create and can reject the first PATCHes while the
  #    new repository is still initializing, so retry with a short backoff and verify.
  local cur
  cur=$(gitee_visibility "$name")
  if [ "$cur" != "$vis" ] && [ "$DRY_RUN" != 1 ]; then
    local i want code
    want="false"; [ "$vis" = "private" ] && want="true"
    for i in 1 2 3 4 5; do
      code=$(curl -sS --max-time 20 -o "$TMP_DIR/patch.json" -w '%{http_code}' -X PATCH \
        "$GITEE_API/repos/$TARGET_OWNER/$name" \
        -d "access_token=$GT_TOKEN" -d "name=$name" -d "private=$want" 2>/dev/null || echo 000)
      if [ "$code" = "200" ]; then sleep 2; else sleep 5; fi
      cur=$(gitee_visibility "$name")
      [ "$cur" = "$vis" ] && break
    done
    if [ "$cur" = "$vis" ]; then
      log "visibility $name -> $vis"
    else
      log "visibility $name -> $vis pending (now ${cur:-unknown}, last HTTP $code); will retry next run"
    fi
  fi

  # 4. mirror all refs
  if [ "$DRY_RUN" = 1 ]; then log "[dry-run] push $name"; return 0; fi
  if git -C "$dir" push -q --mirror "$dst_url" 2>>"$LOG_FILE"; then
    log "push $name ok"
  else
    log "FAIL push $name"
    return 1
  fi
}

# ---------- main ----------
fetch_repo_list || exit 1

ok=0
fail=0
while read -r full vis; do
  [ -z "$full" ] && continue
  if sync_one "$full" "$vis"; then ok=$((ok + 1)); else fail=$((fail + 1)); fi
done < "$TMP_DIR/repos.txt"

log "done ok=$ok fail=$fail"
[ "$fail" -eq 0 ]

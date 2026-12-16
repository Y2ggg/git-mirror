# git-mirror

[![lint](https://github.com/Y2ggg/git-mirror/actions/workflows/lint.yml/badge.svg)](https://github.com/Y2ggg/git-mirror/actions/workflows/lint.yml)
[![Website](https://img.shields.io/badge/website-y2ggg.github.io%2Fgit--mirror-22d3ee)](https://y2ggg.github.io/git-mirror/)
[![License: MIT](https://img.shields.io/badge/license-MIT-818cf8)](LICENSE)

> **官网 / Landing page**: <https://y2ggg.github.io/git-mirror/>
>
> 一个自托管的小型 Git 镜像守护：以 **GitHub** 为唯一写入端，定时把名下仓库镜像到 **Gitee**，并在服务器上保留一份**本地裸仓**作为第三副本。
>
> A self-hosted, pull-based Git mirror daemon: **GitHub** stays the single write target, a small server periodically mirrors every repository to **Gitee** and keeps a local bare copy.

![git-mirror landing page](docs/preview.jpg)

---

## 项目定位

这不是一个库，也不是一个常驻服务，而是**一套可部署的运维套件**：约 200 行 Bash 主脚本 + 安装脚本 + systemd timer + logrotate + 校验脚本。把仓库克隆到一台 Linux 服务器上，跑一次 `install.sh`，之后由 systemd 每小时调度即可。没有编译、没有依赖包、没有数据库。

适合的场景：

- 你的代码主仓在 GitHub，希望另一个 Git 托管方**自动**保持完全一致，且不依赖任何开发机的本地配置；
- 希望服务器上再留一份可独立恢复的裸仓副本；
- 仓库数量会增长，需要"新建仓库自动纳入"。

不适合：需要镜像 Issues / Releases / Wiki / LFS、需要秒级同步、或源平台不是 GitHub 的场景（见[语义与限制](#语义与限制)）。

## 为什么不用现成方案

| 方案 | 结论 |
|---|---|
| 本地配置双 pushurl | 约定只存在于本机；换机器、换工具、网页改文件都会失效 |
| Gitee 官方「仓库镜像」 | 方向正确，但只支持网页逐个配置，无 API；新增仓库要手动补 |
| GitHub Actions 同步 | 依赖 Actions 分钟数，令牌存 Secrets，仓库多时维护繁琐 |
| **git-mirror（本项目）** | 服务端自动发现 + 自动建仓 + 全 ref 镜像 + 本地第三副本 |

核心思路：**镜像发生在服务端**。你只需要向 GitHub 推送；同步由服务器按小时自动完成，不依赖任何一台开发机的配置。

## 架构

```
        git push（唯一写入点，任意机器 / 任意工具）
                   │
                   ▼
              ┌─────────┐
              │ GitHub  │  ← 主仓
              └────┬────┘
                   │  每小时（GitHub API 自动发现仓库）
                   ▼
          ┌──────────────────┐
          │   git-mirror     │  （你的服务器，systemd timer）
          │                  │
          │  1. fetch --prune│
          │  2. 本地裸仓缓存 │ ── 第三副本（默认 /srv/gitmirror/repos）
          │  3. push --mirror│ ──→ Gitee（不存在则自动创建）
          └──────────────────┘
```

- **自动纳新**：每小时调用 GitHub API 列出该账号下所有仓库；新仓库下一轮自动在 Gitee 建仓并同步。
- **完全一致**：`fetch --prune` + `push --mirror`，分支、标签、强制更新全部对齐；删除分支也会同步。
- **可见性对齐**：Gitee 创建仓库时默认私有（即使 `private=false`），脚本会自动 `PATCH` 并重试校验，使公开性跟随 GitHub。
- **故障保护**：单实例锁、磁盘水位保护、失败重试、日志轮转、失败以非零退出码上报 systemd。

## 文件

```
mirror.sh              主同步脚本（支持 --dry-run / --config）
verify.sh              一致性校验：本地裸仓 ↔ GitHub ↔ Gitee
install.sh             一键安装（创建用户、凭据、systemd、logrotate）
config.example.env     配置样例
systemd/               gitmirror.service / gitmirror.timer
logrotate/gitmirror    日志轮转规则
docs/                  GitHub Pages 单页介绍（index.html、og-image、preview）
```

## 环境要求

- Linux + systemd；需 `git`、`curl`、`python3`、`flock`
- 服务器能访问 `github.com` 和 `gitee.com`（建议境外机器，GitHub 访问更快）
- 一个 **GitHub 个人访问令牌**（classic，`repo` 只读即可；或 fine-grained 的 Contents: read）
- 一个 **Gitee 私人令牌**（`projects` 权限）
- 对应账号的两个 owner 名称

已验证环境：Ubuntu 22.04.5（systemd 249、git 2.34.1、Python 3.10.12）。脚本本身只依赖 bash 3.2+ 和常见 GNU 工具，但 `install.sh` 与 systemd 单元按 Linux 编写。

## 安装

### 一键安装

```bash
sudo SOURCE_OWNER=<github-user> TARGET_OWNER=<gitee-user> \
     SOURCE_TOKEN=<github-token> TARGET_TOKEN=<gitee-token> \
     ./install.sh
```

安装脚本会：

1. 创建运行用户 `gitmirror`（`--user` 可改）；
2. 把脚本安装到 `/srv/gitmirror`（`--dir` 可改），写入 `config.env` 与两个令牌文件（600 权限）；
3. 为 `gitmirror` 配置 git 凭据（`~/.git-credentials`，600 权限）；
4. 安装 `gitmirror.service` / `gitmirror.timer` 与 logrotate；
5. 启用每小时同步，并立即跑首轮（`--skip-sync` 可跳过）。

可选参数：`--dir PATH`、`--user NAME`、`--no-timer`、`--skip-sync`。

### 手动安装

```bash
# 1. 建用户与目录
useradd --system --create-home --shell /usr/sbin/nologin gitmirror
mkdir -p /srv/gitmirror/repos
cp mirror.sh verify.sh config.example.env /srv/gitmirror/
cp config.example.env /srv/gitmirror/config.env      # 改 owner
printf '%s' '<token>' > /srv/gitmirror/.github_token
printf '%s' '<token>' > /srv/gitmirror/.gitee_token
chmod 600 /srv/gitmirror/.github_token /srv/gitmirror/.gitee_token /srv/gitmirror/config.env
chown -R gitmirror:gitmirror /srv/gitmirror

# 2. git 凭据
printf 'https://x-access-token:<gh>@github.com\nhttps://oauth2:<gt>@gitee.com\n' \
  > /home/gitmirror/.git-credentials
chown gitmirror:gitmirror /home/gitmirror/.git-credentials && chmod 600 /home/gitmirror/.git-credentials
su -s /bin/bash gitmirror -c 'git config --global credential.helper store'

# 3. systemd
cp systemd/gitmirror.service systemd/gitmirror.timer /etc/systemd/system/
cp logrotate/gitmirror /etc/logrotate.d/gitmirror
systemctl daemon-reload
systemctl enable --now gitmirror.timer

# 4. 首轮同步
systemctl start gitmirror.service
```

## 配置

`/srv/gitmirror/config.env`：

| 变量 | 说明 | 默认 |
|---|---|---|
| `SOURCE_HOST` | 源平台域名 | `github.com` |
| `SOURCE_OWNER` | GitHub 账号 / 组织名 | 必填 |
| `TARGET_HOST` | 目标平台域名 | `gitee.com` |
| `TARGET_OWNER` | Gitee 账号名 | 必填 |
| `SOURCE_TOKEN_FILE` | GitHub 令牌文件 | `/srv/gitmirror/.github_token` |
| `TARGET_TOKEN_FILE` | Gitee 令牌文件 | `/srv/gitmirror/.gitee_token` |
| `MIRROR_DIR` | 数据目录（裸仓在 `repos/`） | `/srv/gitmirror` |
| `MIN_FREE_MB` | 剩余空间保护阈值 | `1024` |

修改配置后**无需重启服务**，下一轮自动生效。

## 日常运维

```bash
systemctl list-timers gitmirror.timer      # 下次运行时间
systemctl start gitmirror.service          # 立即同步（约 2–3 分钟）
systemctl status gitmirror.service          # 最近一次结果
tail -f /srv/gitmirror/mirror.log           # 日志
/srv/gitmirror/mirror.sh --dry-run          # 只列动作，不写入
/srv/gitmirror/verify.sh                    # 三方一致性校验
```

**同步间隔**：默认每小时（`systemd/gitmirror.timer` 的 `OnCalendar=hourly`，±3 分钟抖动）。需要更快可改为 `OnCalendar=*:0/15`，然后 `systemctl daemon-reload && systemctl restart gitmirror.timer`。

**GitHub API 限制**：认证后 5000 次/小时；本脚本每轮只调用 1–2 次（列仓库），即使 5 分钟一轮也远低于限制。

**磁盘**：裸仓约为所有仓库 `.git` 体积之和；本实例 21 个仓库约 169 MB。可随时 `df -h /srv/gitmirror` 查看。

### 升级

```bash
cd git-mirror && git pull
sudo install -m 755 mirror.sh verify.sh /srv/gitmirror/
sudo chown gitmirror:gitmirror /srv/gitmirror/mirror.sh /srv/gitmirror/verify.sh
sudo systemctl start gitmirror.service     # 可选：立即验证一次
```

配置（`/srv/gitmirror/config.env`）与令牌不受影响。

### 卸载

```bash
sudo systemctl disable --now gitmirror.timer
sudo rm -f /etc/systemd/system/gitmirror.{service,timer} /etc/logrotate.d/gitmirror
sudo systemctl daemon-reload
sudo rm -rf /srv/gitmirror                  # 含裸仓与日志，确认后再删
sudo userdel -r gitmirror 2>/dev/null || true
```

远端仓库（GitHub / Gitee）不会被删除；需要清理时手动处理。

## 语义与限制

- **镜像内容**：所有 `refs/heads/*` 与 `refs/tags/*`；不镜像 `refs/pull/*`、GitHub Issues、Releases、Actions 产物。
- **删除**：GitHub 上删除分支 → 下一轮 `--prune` + `push --mirror` 同步删除 Gitee 分支。**GitHub 上删除整个仓库不会自动清理** Gitee 与本地副本（保护性设计），需手动处理。
- **Gitee 可见性**：创建时忽略 `private=false`，脚本会 `PATCH` 重试并校验；若 Gitee 接口临时失败，下一轮会自动纠正。
- **不支持 Git-LFS**（与 Gitee 镜像限制一致）。
- **无变更也会花 2–3 分钟**：主要耗在 Gitee 网络往返（每个仓库一次 push 握手）；正常。
- **源平台目前限定 GitHub**（API 与创建逻辑针对 GitHub→Gitee 编写）；换目标平台需要扩展 `TARGET` 相关函数。
- **非目标**：不做备份版本历史（每次覆盖到最新状态）、不做定时快照、不管理仓库权限 / 成员、不代理 git 流量。

## 安全说明

- 两枚令牌以 600 权限保存在服务器上，仅 `gitmirror` 用户可读；
- GitHub 令牌建议**只读**（classic `repo` 或 fine-grained Contents: read）；
- Gitee 令牌需要 `projects` 权限（用于创建仓库与 PATCH 可见性）；
- 令牌泄露后到对应平台撤销即可，不影响本地仓库；
- 同步用户无需登录 shell（`nologin`），仅运行定时任务。

## 故障排查

| 现象 | 排查 |
|---|---|
| 新仓库没同步 | 确认是否已过下一个整点；`systemctl start gitmirror.service` 手动触发 |
| 某个仓库 `FAIL push` | 看 `/srv/gitmirror/mirror.log` 末尾的 git 报错；常见为 Gitee 限流/网络抖动，下一轮重试 |
| Gitee 上仓库是私有 | 等下一轮自动纠正，或检查日志 `visibility ...` 行 |
| 同步整体退出 1 | `tail mirror.log` 找 `FAIL` 行；若为磁盘水位，清理后重试 |
| `abort: GitHub API returned HTTP 401` | GitHub 令牌过期或权限不足 |

## Roadmap

- [ ] 按仓库白名单 / 黑名单过滤
- [ ] 目标仓库删除同步（`--prune-repos`）
- [ ] GitLab / Gitea 目标适配
- [ ] 通知（邮件 / Webhook）
- [ ] 更丰富的 `--dry-run` 输出与 JSON 报告
- [ ] Docker 镜像与 Ansible playbook

## License

MIT — 见 [LICENSE](LICENSE)。

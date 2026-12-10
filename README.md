# ssh-port-setup

在运行 OpenSSH 的 Ubuntu 和 Debian 主机上追加 SSH 端口。默认开放 TCP `2222`、`8022`，保留现有 SSH 监听地址和端口。脚本需要 Bash 4.4+、`flock`、GNU 核心工具以及 `ss` 或 `netstat`。

---

## 1. 无人值守调用

将 `OWNER`、`REPO` 和 `COMMIT_SHA` 替换为发布仓库及完整提交 SHA。在 Bash 中运行。自动化应使用已具备相应权限的身份，例如 root 或可执行此命令的非交互式 sudo。

```bash
url='https://raw.githubusercontent.com/OWNER/REPO/COMMIT_SHA/ssh-port.sh'
(
    script=$(mktemp) || exit 1
    trap 'rm -f -- "$script"' EXIT
    curl -fsSL --output "$script" "$url" &&
        [[ "$(tail -n 1 "$script")" == '# End of ssh-port-setup' ]] &&
        bash -n "$script" &&
        sudo -n bash "$script"
)
```

也可以走管道。`pipefail` 会传递下载错误。若下载端成功返回空响应，Bash 可能正常退出；若下载端在交付完整脚本后才报错，脚本可能已开始执行。临时文件方式会先检查下载结果、脚本末行和 Bash 语法。

```bash
(set -o pipefail; curl -fsSL "$url" | sudo -n bash)
(set -o pipefail; curl -fsSL "$url" | sudo -n bash -s -- --dry-run)
(set -o pipefail; curl -fsSL "$url" | sudo -n bash -s -- --ports 2200,2222)
(set -o pipefail; curl -fsSL "$url" | sudo -n bash -s -- --rollback)
```

已有 root 权限时，可省略 `sudo -n`。

默认运行会保留脚本已管理且正在监听的默认端口子集。验证通过后返回 `0`，并列出当前 SSH 监听端口。显式传入 `--ports` 可追加指定端口。

---

## 2. 支持范围

| 环境 | 行为 |
| --- | --- |
| Ubuntu 18.04+、Debian 10+ 上运行的 OpenSSH | 支持 systemd service、systemd socket 和 SysV。Ubuntu 24.04 使用发行版 socket 生成器。对无 Include 的旧配置，在第一个 `Match` 前插入受管区块。 |
| UFW | 识别入站 TCP 规则及地址族，保留已有规则和注释，只回收本次标记的规则。 |
| firewalld | 在能确定入口为默认区域时分别补齐运行态和永久态。变更和恢复期间，由同一管理方负责操作目标端口。 |
| nftables | 支持可判定的原生入站链。现有静态配置能安全修改时持久化，回退只删除本次规则。 |
| iptables / ip6tables | 支持可判定的 `INPUT` 链，包括无条件的末尾 `REJECT`。分别管理各地址族，按现有 `rules.v4`、`rules.v6` 保存变更。 |

防火墙关闭时保持关闭。遇到显式固定端口的 `ListenAddress`、来源受限策略或无法判断的多层过滤规则时，预检失败。仅运行态的规则可能随防火墙重启消失。云安全组、VPC 防火墙和外部网络需要单独放行；本机 Banner 只验证本地 SSH 服务响应。

---

## 3. 参数与退出状态

| 参数 | 行为 |
| --- | --- |
| `--ports <list>` | 使用逗号或空格分隔的 TCP 端口，范围为 `1–65535`。用空格时将整个列表加引号。 |
| `--dry-run` | 只读检查与变更预览。待机的 SSH socket 保持待机。 |
| `--rollback [dir]` | 优先恢复待处理事务，否则撤回最近一次成功变更。显式目录须指向当前待处理或最近一次成功的快照。 |
| `-v`、`--version` | 显示版本。 |
| `-h`、`--help` | 显示帮助。 |

| 状态 | 含义 |
| --- | --- |
| `0` | 操作成功、演练完成或已收敛。 |
| `1` | 操作失败且无需人工恢复。若本次仅恢复旧事务，按原命令重试可继续。 |
| `2` | 参数错误。 |
| `3` | 恢复未完成、检测到冲突或快照不能安全自动恢复。 |
| `130`、`143` | 分别因 INT、TERM 中止，恢复已完成或本次尚未修改。 |

备份及事务记录位于 `/var/backups/ssh-port-setup/`，日志位于 `/var/log/ssh-port-setup.log`。如果脚本进程被强制结束，再次调用会优先处理待恢复事务。状态 `3` 时保留快照及指针。旧版快照可以用 `--dry-run --rollback <dir>` 查看，自动恢复使用新版事务记录。

---

## 4. 验证

```bash
for script in ssh-port.sh tests/run_tests.sh tests/linux_integration.sh; do
    bash -n "$script" || exit
done
shellcheck -x -S style ssh-port.sh tests/run_tests.sh tests/linux_integration.sh
bash tests/run_tests.sh
```

GitHub Actions 在 Ubuntu 22.04 和 Debian 12 容器测试真实 OpenSSH service。独立 Ubuntu 24.04 作业验证 systemd socket、持久 SSH 会话，以及 UFW、nftables 和对端入站流量。集成测试会修改运行环境，须在一次性 Linux 环境执行。

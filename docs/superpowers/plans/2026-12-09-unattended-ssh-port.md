# SSH 端口脚本无人值守发布实施计划

> **For agentic workers:** REQUIRED SUB-SKILL: Use superpowers:subagent-driven-development (recommended) or superpowers:executing-plans to implement this plan task-by-task. Steps use checkbox (`- [ ]`) syntax for tracking.

**目标**　修复追加 SSH 端口、异常恢复和发布入口的误报，让自动化调用方能根据退出状态决定是否重试或介入。

**架构**　保持 `ssh-port.sh` 为单文件入口。公共事务协调器管理锁、文件写入、待恢复事务和提交点，SSH 和四个防火墙适配器各自负责检查和恢复真实状态。

**技术栈**　Bash 4.4+、OpenSSH、systemd/SysV、防火墙原生 CLI、GitHub Actions。

**设计**　[SSH 端口脚本无人值守发布设计](../specs/2026-12-09-unattended-ssh-port-design.md)

## 全局约束

- 保持单文件 Bash 4.4+，保留默认端口 `2222,8022` 和 `--ports`、`--dry-run`、`--rollback [dir]`。
- 保留原有 SSH 监听地址、端口、地址族和管理员配置，兼容现有 systemd socket、systemd service 和 SysV 启动方式。
- 支持已启用的 UFW、firewalld、nftables 和 iptables/ip6tables，按实际后端检查命令。保持未启用的防火墙状态。
- 演练只读且不探测 TCP Banner。外部安全组及公网可达性仍由调用方管理。
- 变更和恢复均持有同一把锁。脚本运行需要的工具缺失或当前策略无法安全判定时，写入前返回失败。

## 复核重点

- 任一测试中间断言失败，整套测试必须失败（任务 1）。
- 更新 `latest` 失败或进程在提交边界退出，重跑能区分完成与待恢复的事务（任务 2）。
- 默认启用的 socket 处于待机，演练保持待机（任务 3）。
- UFW 只有 IPv4 原规则时，回退 IPv6 新规则仍保留原 IPv4（任务 4）。
- 规则恢复失败或同一资源后来被管理员改动，保持其他规则并报告可定位的失败（任务 2、5）。

---

## 文件分工

| 路径 | 职责 |
| --- | --- |
| `ssh-port.sh` | 参数入口、事务、SSH 启动方式和防火墙适配器。 |
| `tests/run_tests.sh` | 独立场景运行器、命令桩、回退故障注入。 |
| `tests/linux_integration.sh` | 在专用 Linux 环境运行真实 SSH 和防火墙验收。 |
| `.github/workflows/ci.yml` | 静态检查、容器 service 测试、Ubuntu 24.04 systemd 测试和真实防火墙验收。 |
| `README.md` | GitHub 调用、支持范围、退出状态和恢复说明。 |

任务依次完成。任务 2 用无防火墙场景验证事务核心，任务 4 和 5 接入真实防火墙分支的事务记录。该分支在任务 6 完成验证后作为一个发布版本。

### 任务 1．修复测试运行器

**文件**　`tests/run_tests.sh`、`.github/workflows/ci.yml`  
**接口**　`bash tests/run_tests.sh` 执行全量，`bash tests/run_tests.sh <test_name>` 执行一个场景。保留 `run_test name function` 供标签输出。

- [ ] 增加 `test_runner_early_failure`。在测试子进程中连续执行失败断言和成功断言，断言子进程非零、日志包含失败文本。另断言不存在的场景名返回非零。
- [ ] 单跑该用例确认当前条件调用会吞掉失败。完整套件也要尝试标记任何被掩盖的旧断言，逐项核实 fixture 与预期是否一致。
- [ ] 由独立 Bash 进程执行场景，子进程顶层直接调用函数，父进程仅在条件中判断子进程退出状态；反向断言用显式状态接收。容器任务设 `defaults.run.shell: bash`，检查监听关闭时使用显式断言，确保发现意外开放会使步骤失败。
- [ ] 执行 `bash tests/run_tests.sh`，确认运行器自测和既有场景均通过。执行两份脚本的 Bash 语法检查及 ShellCheck。
- [ ] 在 Git 工作副本提交测试运行器和 CI 修正。

### 任务 2．实现可恢复的执行事务

**文件**　`ssh-port.sh` 的锁、快照、清单、执行与回退函数，`tests/run_tests.sh`。  
**接口**　保留 `run_apply_mode()`、`run_rollback_mode()`、`perform_rollback backup_dir reason`。新建 `record_intent kind target before after`，其中参数为结构化操作类型、资源标识及可比较的前后状态。成功写入返回 0，失败返回非零。各适配器用同一接口，在准备写入前调用。

- [ ] 写 `test_transaction_failure_paths`。分别让备份复制、配置替换、重载和 `latest` 更新失败，断言后续阶段停止，只有已经改变的项目会恢复，成功回退返回 1。另令恢复文件失败并保留可用旧 Banner，断言返回 3、快照和指针仍在。
- [ ] 写 `test_transaction_reentry`。模拟变更导致配置无效后中断、更新 `latest` 后中断及手动回退中断，分别断言加锁后立即恢复并返回 1、确认已提交且重跑无变更、继续未完成恢复。加入两次成功安装后逐次回退、显式拒绝较早的快照、第二个进程拿不到锁、管理员改动文件时保留现场，以及旧版快照只能演练的断言。
- [ ] 单跑上述用例，确认现有脚本在传播失败、恢复状态或指针行为上无法满足断言。
- [ ] 实现受保护的锁、版本 2 清单、`pending` 和原子更新 `latest`。在普通预检前处理 pending，并按动作类型和已验证记录判定是否提交。应用和手动回退都在副作用前记录意图，恢复仅处理仍与本次写入一致的状态。主路径关键命令显式检查状态，恢复汇集独立步骤的错误，统一返回设计中的状态。
- [ ] 执行两个新增用例和全量仿真。确认测试涵盖配置不写、成功恢复、恢复不完整和中断重入四种结果。
- [ ] 在 Git 工作副本提交事务与恢复变更。

### 任务 3．分离 SSH 启动方式和只读演练

**文件**　`ssh-port.sh` 的预检、监听计划、配置写入和服务重载函数，`tests/run_tests.sh`。  
**接口**　保留 `detect_ssh_mode()`、`apply_sshd_config()`、`apply_systemd_socket_override()`、`reload_ssh_daemon()`、`verify_ssh_ports ...`。恢复沿用任务 2 的事务接口。

- [ ] 写 `test_socket_merge_and_dry_run`。按真实排序模拟 Ubuntu 24.04 的生成器和清空项，断言标准配置保留 22 并追加 `2222,8022`，无双重 drop-in。模拟原有具体监听地址和管理员覆盖，断言无法保证追加时，旧服务未停止、防火墙未调整。模拟 socket 待机且端口已经配置，断言 `--dry-run` 期间没有 TCP 连接、服务重载、文件或防火墙写入。
- [ ] 单跑新用例确认当前双重配置及演练探测被捕获。
- [ ] 将演练退出移到主动探测前。识别发行版生成器，标准路径只更新 `sshd_config`，有且仅有旧版脚本管理的冗余文件才在事务中迁移。普通 socket 保留受管 drop-in，预检合并结果及地址范围。先校验候选文件再替换，重启前核对生效端点，重启后查监听者和 Banner。回退恢复原激活状态；适当保留老系统首个 `Match` 前的插入方式。
- [ ] 运行新场景及现有 service、SysV、自定义端口用例。确认仅绑定非回环地址时使用该地址验证。
- [ ] 在 Git 工作副本提交 SSH 和演练变更。

### 任务 4．按实际规则管理 UFW 和 firewalld

**文件**　`ssh-port.sh` 的 UFW、firewalld 分支，`tests/run_tests.sh`。  
**接口**　保留 `plan_firewall_changes()`、`apply_firewall_rules()`、`verify_firewall_rules()` 和 `rollback_firewall backup_dir`。内部按地址族、区域和配置层使用任务 2 的事务记录。

- [ ] 写 `test_ufw_existing_rule_ownership`。使用真实 `ALLOW` 输出、仅 IPv4 已放行的 `2222/tcp` 和 IPv6 缺失场景，断言仅新增 IPv6、只删除本次规则、IPv4 规则及注释不变。增加来源受限规则、`before.rules` 中不可见于 status 的定向拒绝，以及一次删除后编号变化的 fixture。
- [ ] 写 `test_firewalld_runtime_and_permanent`。已有运行态 `2222/tcp`、永久态缺失，断言只补永久态。恢复后保留原运行态及其他临时规则；永久态写入失败时返回非零，不调用全局 reload。
- [ ] 单跑上述用例，确认现有输出解析、所有权保护和分层行为的缺口。
- [ ] 识别 UFW 真实入站显示、地址族、协议和来源。将已存在项从写计划剔除，对新规则保留唯一标识。删除前重新核对规则身份，用同一地址族和端口的完整规则参数删除。为 firewalld 查询可确认的入口区域，并分别读写运行态和永久态。按实际现状回读确认，即使 CLI 报错也复核是否已部分生效。
- [ ] 运行两项新增用例和全量仿真，确认原规则及非事务区域保持原样。
- [ ] 在 Git 工作副本提交 UFW 和 firewalld 变更。

### 任务 5．限域操作 nftables 和 iptables

**文件**　`ssh-port.sh` 的 nftables、iptables 分支，`tests/run_tests.sh`。  
**接口**　沿用任务 4 的防火墙函数和任务 2 的事务记录。运行规则用事务标识、网络地址族、表和链定位，持久化文件按文件状态恢复。

- [ ] 写 `test_nft_atomic_rollback`。预置管理员规则与两个本次标识规则；模拟一批恢复失败，断言返回 3、所有规则仍在且没有清空规则集。再次成功恢复，断言只删除本次规则。
- [ ] 写 `test_iptables_family_and_persistence`。使用 IPv4 链末尾无条件 `REJECT` 和已有 IPv6 放行，断言只在 `REJECT` 前追加 IPv4 目标规则。模拟持久化写失败，断言既有文件和运行规则恢复；模拟写后文件被管理员改动，断言返回 3、保留后来内容。加入只部署运行态与混合后端不可辨识的 fixture。
- [ ] 单跑上述场景，确认现有全量恢复、失败吞错或持久化越界会失败。
- [ ] nftables 按标识重新查询句柄，使用同一次批处理增删本次规则。iptables 只对实际过滤的地址族写精确规则，保留一般默认拒绝并防止绕过已有管理限制。持久化用同目录候选文件，只在可验证的静态策略中增加管理项，按原生校验退出码决定提交。已知持久化无法安全修改时在预检退出。
- [ ] 运行新增用例和全量仿真，核对现场规则与磁盘文件，并确认再次回退无额外副作用。
- [ ] 在 Git 工作副本提交 nftables 和 iptables 修复。

### 任务 6．验证发布方式和真实系统

**文件**　`README.md`、`tests/run_tests.sh`、`tests/linux_integration.sh`、`.github/workflows/ci.yml`。  
**接口**　`bash tests/linux_integration.sh service|socket|firewall` 由相应一次性 Linux 环境执行。

- [ ] 添加 `test_download_failure_status` 和 `test_sudo_noninteractive_status`。分别模拟 HTTP 失败、空输入、截断和凭据不可用，断言调用非零且安装入口未执行。对完整脚本验证无参数入口和 `--dry-run`、`--rollback` 能经由管道转发。
- [ ] 添加真实 Linux 验收。在 Ubuntu 22.04 和 Debian 12 容器内运行 service 路径，在 Ubuntu 24.04 一次性系统环境运行真实 systemd socket，并单独运行 UFW、nftables 测试。覆盖默认 `22,2222,8022`、自定义旧端口、重复执行、自动和手动回退，通过隔离的对端网络检查入站和 UFW 定向拒绝。在 socket 切换及回退两段保留一个真实 SSH 会话并执行命令。真实防火墙测试在可丢弃环境中运行。
- [ ] 在 README 写明以固定提交 URL 下载到 `mktemp` 文件，只有 `curl -fsSL --output "$tmp" "$url"` 成功才运行 `sudo -n bash "$tmp"`，并保留 `(set -o pipefail; curl -fsSL "$url" | sudo -n bash)` 简洁示例。文档同步退出码、备份兼容、实际生效范围和测试矩阵。
- [ ] 分别执行每个脚本的语法检查，执行 `shellcheck -x -S style ssh-port.sh tests/run_tests.sh tests/linux_integration.sh` 与全量仿真，核对三个集成模式在对应 CI 环境均已执行且返回零。
- [ ] 在 Git 工作副本提交调用文档和 Linux 验收。整次发布以 CI 中实际执行完成的矩阵为准。

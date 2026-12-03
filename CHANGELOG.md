# 更新日志

版本号与 `realmm.sh` 顶部的 `VERSION` 一致。

## [2.4.3]

- **补齐带下划线敏感键名与 Bearer 凭据脱敏**：升级 `redact_diag_text` 规则，完整覆盖 `api_key`、`access_token`、`client_secret`、`private_key`、`authorization`、`credential`、`psk` 等组合键名。
- **拦截云厂商实例元数据转发目标**：配置校验禁止将转发目标指向云实例 Metadata 地址（如 `169.254.169.254`、`169.254.170.2`、`100.100.100.200`、`fd00:ec2::254`、`metadata.google.internal`），保留正常 `127.0.0.1` 回环与内网地址用途。
- **服务权限与依赖供应链加固**：`realm.service` 与自动更新服务补充 `UMask=0077` 并收紧文件日志 `0600` 权限；日志轮转临时文件移出 `/tmp`；旧系统 `pip` 安装 `tomli==2.0.2` 兜底时强制启用 `--require-hashes --only-binary :all:` 校验官方 SHA256；文档补充预校验 SHA256 分步安装命令。

## [2.4.2]

- **每日 `04:30` 自动更新改为默认关闭**：不再在安装或启动时默认开启后台 root 自更新，消除上游账号失守时的供应链静默投毒风险；仍可通过菜单 `22` 或 `realmm auto-update on|off|status` 按需手动启停。
- **优先从本机路由与网卡直读全局公网 IP**：查看规则与排障时优先通过 `ip route get` 与 `ip addr show scope global` 本地提取全局单播 IPv4 / IPv6（零外部网络请求），仅在纯内网/NAT 机器上回退外部查询，并支持 `REALMM_NO_EXT_IP=1` 完全禁用第三方 IP 探测服务。
- **AI 排障摘要默认自动脱敏**：菜单 `10` 与 `realmm diag` 默认掩码公网 IPv4、公网 IPv6、转发域名及密码字段（保留 `0.0.0.0`、`127.0.0.1`、`sysctl` 键名与日志路径），支持交互选择或 `realmm diag --raw` 输出未脱敏原文。
- **清理示例地址与锁定 Action 供应链**：文档与 `--self-test` 用例全面替换为 RFC 5737 / RFC 3849 文档专用保留地址；`.github/workflows/update-sha256.yml` 锁定 `actions/checkout` 完整提交哈希。

## [2.4.1]

- **新增脚本与二进制 SHA256 完整性校验**：脚本更新与流式安装前核验 `realmm.sh.sha256`（遇到 `raw.githubusercontent.com` 发布缓存短暂不一致时自动绕过缓存重试一次；配置第三方 `REALMM_GH_PROXY` 且无法直连官方源核验时后台自动跳过覆盖）；安装 Realm 时拉取 GitHub Releases 官方 `digest`（`sha256`）校验归档包，API 受限或旧版本缺失摘要时统一要求用户确认 `[y/N]`，杜绝静默跳过。
- **修复相邻规则块边界与清理静态告警**：修复删除首条带名规则误吞次条名称、连续暂停相邻规则触发嵌套报错及夹注残留问题；清理全部 `shellcheck` 未使用变量与 `SC2155` 告警；随附 GitHub Action 自动同步更新 `realmm.sh.sha256`。

## [2.4.0]

- **修复 TOML 行尾注释解析问题**：`is_root_header` 等解析函数在判断表头前先剥离引号外的 `#` 行尾注释，避免删除或暂停规则时误伤紧随其后的 `[network] # 注释`、`[dns] # 注释` 区块。
- **修复防火墙残留与多场景漏同步**：`fw_sync_config` 会在同步当前配置的同时自动清理已移除的旧 `realmm:<port>` 规则；修复 `edit_rule` 修改监听端口时未判断端口复用、旧版迁移后未同步防火墙、以及无规则清空后未清理防火墙的问题。
- **修复日志查看遗漏文件输出**：`show_status` 与 `apply_config` 启动失败回滚时，除 `journalctl` 外同时读取 `[log].output` 指定的日志文件末尾；新增菜单 `11) 日志级别与清理`，并在文件超过 50 MB 时发出告警。
- **修复暂停规则恢复冲突与监听检测盲区**：`resume_rule` 恢复前检查端口冲突（支持 `ipv6_only` 下双栈独立端口判定）；监听检测改用 `ss -H -lntup` 同时按 `no_tcp` / `use_udp` 校验端口与 `realm` 进程归属。
- **统一编辑/改名校验**：`edit_rule` 支持纯端口号简写输入，修改名称和 `rename_rule` 均过滤控制字符。
- **增强连通性诊断与 IPv6 健康检查**：菜单 8（连通性测试）输出 TCP 握手耗时（ms）、明确区分 `Connection refused` / `timed out` / DNS 失败，并展示 `iptables` / `ip6tables` 的入站包命中计数；自动识别纯 IPv4 机器、`net.ipv6.bindv6only` 与 Docker 下 `accept_ra=1` 风险并提示。
- **重排分组菜单与新增 AI 排障 / CLI 子命令**：按【规则管理】【诊断与日志】【配置与备份】【服务与安装】重排为连续 `1–24` 顺序；新增菜单 `10) 生成 AI 排障摘要`，并支持 `realmm list`、`status`、`test`、`apply`、`fw-sync`、`diag`、`--version`、`--help` 子命令。
- **新增每日 04:30 自动更新**：首次运行或升级后自动启用每日 `04:30` 后台自更新（systemd 环境使用 `realmm-update.timer` 并支持开机补跑，OpenRC/非 systemd 环境自动写入 `cron`）；支持 `realmm --update-auto` 非交互校验替换与自动轮转备份，记录日志至 `/var/log/realmm-update.log`，并可通过菜单 22 或 `realmm auto-update on|off|status` 随时开关或查看（关闭后不会在启动时被重新打开）。
- **增强下载、依赖、完整性校验与备份管理**：安装 Realm 时自动拉取 GitHub Releases 官方 `sha256` 摘要校验压缩包，脚本更新核验仓库 `realmm.sh.sha256`（配置第三方 `REALMM_GH_PROXY` 且无法直连官方源核验时后台自动跳过覆盖）；补充 `dnf`/`yum` 的 `python3-tomli` 及 `pip tomli` 兜底、轮转清理旧脚本与旧二进制备份，并在启用 UFW / firewalld 时支持交互式一键放行与清理。

## [2.3.0]

- 菜单 `3) 查看转发规则` 恢复最初版显示：规则名、`监听端口 -> 转发目标`、监听状态（监听中 / 未监听），并显示本机 IPv4 / IPv6 入口地址，可直接填进客户端。
- 入口地址按监听地址自动判断：`[::]` 显示 v6 + v4，`0.0.0.0` 只显示 v4，`127.0.0.1` 提示仅本机可访问，指定 IP 则显示该 IP。
- 公网地址检测失败时自动改用网卡地址并提示；有已暂停的规则时在列表末尾一并显示。
- 添加规则时监听地址支持：回车 = 随机端口（`[::]:随机`）、只输入端口号（自动补 `[::]:`）、或完整地址。
- 通过“修改规则”改名不再重启服务；编辑完整配置如果没有改动，不再重启服务。
- 无效 TOML 只显示一行中文错误（含行列号），不再打印 Python Traceback。
- 配置备份只保留最近 30 份，避免备份目录无限增长。
- Alpine / OpenRC 下防火墙规则自动保存并开机加载（`rc-service iptables save`），重启后端口放行不丢失。
- 卸载时同步清理防火墙规则；没有规则时重启服务给出明确提示；导出配置失败时有错误提示；状态页在配置有语法错误时不再误报“配置文件尚不存在”。

## [2.2.1]

- 修复菜单 13 点击后只显示规则列表、不执行任何检测的问题：规则没有 `type` 字段时，`show_rules` 会返回失败状态，导致连通性测试提前退出。
- 菜单 13 改为按规则分块输出：`[1] 本机监听检测`、`[2] TCP 目标检测`、`[3] ICMP Ping 检测`、`[4] UDP 状态`。
- Ping 检测输出最低 / 平均 / 最高延迟和丢包率；目标禁 Ping 时只提示，不判定转发失败。
- 兼容 iputils（Debian / Ubuntu / CentOS）和 busybox（Alpine）两种 ping 输出格式，IPv6 目标自动使用 `ping -6`。

## [2.2.0]

- 新增菜单 `22) 更新 realmm 脚本`：从 GitHub 检查并更新脚本本身，也可在命令行执行 `realmm --update`。
- 更新前会校验下载内容（脚本头、版本号、`bash -n` 语法检查），失败或内容异常时不会覆盖当前脚本。
- 更新前自动备份旧脚本到 `/etc/realm/backups/realmm-script-时间戳`，出问题可直接复制回 `/usr/local/bin/realmm`。
- 更新脚本不会改动 Realm 服务和 `config.toml`，转发不会中断。
- 修复在旧 glibc 系统上安装 Realm 失败（`新二进制无法运行`）：glibc 系统先尝试 gnu 版，无法运行时自动改用静态 musl 版重试。

## [2.1.1]

- 修复菜单 13 的功能回退：恢复 ICMP Ping 检测。
- 菜单 13 更名为“综合连通性测试（TCP / Ping）”。
- 每条启用规则依次检查本机 TCP 监听、目标 TCP 连接和目标主机 ICMP Ping。
- 从 `host:port` 或 `[IPv6]:port` 中正确提取 Ping 主机，不会把目标端口当成 Ping 地址。
- 输出 Ping 的发送/接收、丢包率和 RTT 摘要；目标禁 Ping 时明确提示，不把 ICMP 失败误判为 TCP 转发失败。
- 保留 UDP 状态提示。UDP 业务是否可用仍需使用实际 UDP 客户端验证。
- 增加自检：覆盖 IPv4、域名和 IPv6 目标主机解析。

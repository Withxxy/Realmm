# Realmm

[Realm](https://github.com/zhboner/realm) 端口转发的交互式管理脚本。不用手写 TOML，菜单里就能完成安装、添加规则、查看入口地址、连通性测试和故障回滚。

```text
================================================
                 Realmm 2.4.3
================================================
 Realm：Realm 2.9.6
 服务：运行中    管理器：systemd    启用：2 条 / 暂停：0 条
 配置：/etc/realm/config.toml
 快捷命令：realmm
------------------------------------------------
【规则管理】
  1) 查看规则与入口地址       2) 添加转发规则
  3) 修改转发规则             4) 规则改名
...
```

## 特性

- **一键安装 Realm（含官方 SHA256 校验）**：从官方 GitHub Releases 下载并核验 API `sha256` 摘要；glibc 太旧导致二进制无法运行时自动改用静态 musl 版，支持 `REALMM_GH_PROXY` 加速前缀。
- **规则管理**：添加、查看、修改、改名、删除、暂停 / 恢复单条规则。支持按 `no_tcp` / `use_udp` 核验 `realm` 实际监听状态与端口冲突，监听端口可留空自动分配随机高位端口。
- **IPv6 与双栈自检**：自动适配纯 IPv4 环境、准确识别 `ipv6_only` / `net.ipv6.bindv6only`，并在 Docker 与 `accept_ra=1` 并存时给出 IPv6 路由稳定性提示。
- **查看入口地址（网卡优先零外联）**：优先从本机路由与网卡直接读取全局公网 IPv4 / IPv6，仅在本机无全局公网 IP（如 NAT 机）且未设置 `REALMM_NO_EXT_IP=1` 时兜底查询外部接口。
- **综合连通性测试**：逐条规则检查本机监听与防火墙入站命中计数、目标 TCP 连接（含握手耗时与 `Connection refused` / `timed out` / DNS 失败分类诊断）、目标 ICMP Ping（延迟与丢包率）和 UDP 状态。
- **AI 排障（默认脱敏）与安全回滚**：支持菜单 10 / `realmm diag` 一键生成排障诊断摘要（默认自动对公网 IP、域名与密码字段打码，需原文可加 `--raw`）；每次改动前自动备份，应用失败时打印近期错误日志并自动回滚。
- **完整配置可读可写**：可查看、编辑、导入、导出整份 `config.toml`，并支持菜单 11 快捷切换日志级别与清理日志文件。
- **防火墙精确同步**：应用配置、迁移或卸载时自动清理已移除的旧端口规则，支持 UFW / firewalld 交互式自动同步，兼容 systemd 和 OpenRC。
- **脚本自更新与按需自动更新**：支持手动 `realmm --update` 或菜单 22 更新；每日 `04:30` 自动更新**默认关闭**（可通过菜单 22 或 `realmm auto-update on` 按需开启），更新前核验 `realmm.sh.sha256` 与语法并自动备份旧脚本（配置第三方代理且无法直连官方源核验时跳过后台静默覆盖）。
- **旧版迁移**：识别 `/opt/realm` 旧安装并迁移，迁移前完整备份并同步防火墙端口，失败自动回滚。

## 环境要求

| 项目 | 说明 |
|---|---|
| 权限 | root |
| 系统 | Linux，使用 systemd 或 OpenRC |
| 架构 | x86_64、aarch64（armv7 尽力支持） |
| 依赖 | bash、python3（3.11+ 自带 `tomllib`，或安装 `tomli`）、tar、ss（iproute2）、curl 或 wget |

缺少依赖时，脚本会询问并尝试用 apt / dnf / yum / apk 自动安装。

## 安装

以 root 执行（会安装为快捷命令 `realmm`）：

```bash
curl -fL --retry 3 -o /usr/local/bin/realmm \
  https://raw.githubusercontent.com/Withxxy/Realmm/main/realmm.sh \
  && chmod 755 /usr/local/bin/realmm && realmm
```

没有 curl 时使用 wget：

```bash
wget -qO /usr/local/bin/realmm \
  https://raw.githubusercontent.com/Withxxy/Realmm/main/realmm.sh \
  && chmod 755 /usr/local/bin/realmm && realmm
```

之后任何目录输入 `realmm` 即可打开菜单。

> 想先校验 SHA256 与代码再安装（可选）：
> ```bash
> curl -fLO https://raw.githubusercontent.com/Withxxy/Realmm/main/realmm.sh \
>   && curl -fLO https://raw.githubusercontent.com/Withxxy/Realmm/main/realmm.sh.sha256 \
>   && sha256sum -c realmm.sh.sha256 && bash -n realmm.sh \
>   && install -m 755 realmm.sh /usr/local/bin/realmm && rm -f realmm.sh realmm.sh.sha256 && realmm
> ```

## 快速开始

1. 输入 `realmm`，选 `18) 安装 / 更新 Realm`。
2. 选 `2) 添加转发规则`，按提示输入：
   - 规则名称：回车使用默认名（规则1、规则2……）
   - 监听地址：回车 = 随机端口；只输入端口号（如 `10081`）会自动补成 `[::]:10081`；也可输入完整地址如 `0.0.0.0:10081`
   - 目标地址：如 `198.51.100.20:443` 或 `[2001:db8::1]:443`
3. 选 `1) 查看规则与入口地址`，复制显示的入口地址：

```text
本机地址：IPv4 203.0.113.10    IPv6 2001:db8::10

  [1] 规则1   :27771 -> 198.51.100.20:443   (监听中)
      v6 入口：[2001:db8::10]:27771
      v4 入口：203.0.113.10:27771
```

4. 在云厂商控制台的安全组中放行对应端口（TCP；开了 UDP 则同时放行 UDP）。
5. 选 `8) 综合连通性测试` 确认链路正常。

监听地址 `[::]` 为双栈，v4 和 v6 都能连入；`0.0.0.0` 只监听 IPv4。

## 菜单说明

| 编号 | 功能 |
|---|---|
| 1 | 查看规则与入口地址（含监听状态和本机 v4 / v6 入口地址） |
| 2 | 添加转发规则 |
| 3 | 修改转发规则：名称、监听地址或目标地址 |
| 4 | 规则改名（只改名称，不重启服务） |
| 5 | 暂停 / 恢复单条规则（恢复前校验端口冲突） |
| 6 | 删除转发规则（同时清理对应防火墙规则） |
| 7 | UDP 转发开关 |
| 8 | 综合连通性测试（监听 / TCP / Ping / UDP） |
| 9 | 服务状态与日志 |
| 10 | 生成 AI 排障摘要（版本、配置、监听、防火墙命中、最近日志） |
| 11 | 日志级别设置（`warn` / `info` / `off`）与日志文件清理 |
| 12 | 查看完整 `config.toml`（适合复制给 AI） |
| 13 | 编辑完整 `config.toml`（nano / vi，保存后校验并应用） |
| 14 | 导入 AI 生成的 TOML 文件 |
| 15 | 导出当前配置 |
| 16 | 校验并应用配置 |
| 17 | 从配置备份恢复 |
| 18 | 安装 / 更新 Realm（可指定版本，默认 latest） |
| 19 / 20 / 21 | 启动 / 停止 / 重启 Realm |
| 22 | 更新脚本 / 每日 `04:30` 自动更新开关与日志 |
| 23 | 识别并迁移旧版 `/opt/realm` |
| 24 | 卸载新版 Realm（保留 realmm 和备份，清理所有 `realmm:*` 端口） |

命令行子命令与参数：

```bash
realmm list                  # 非交互查看转发规则与入口地址
realmm status                # 查看服务状态、监听端口与最近日志
realmm test                  # 运行综合连通性测试
realmm apply                 # 校验并应用当前 /etc/realm/config.toml
realmm fw-sync               # 同步防火墙规则并清理已移除的旧端口
realmm diag                  # 输出 AI 排障诊断摘要
realmm auto-update on        # 开启每日 04:30 自动更新 realmm
realmm auto-update off       # 关闭每日自动更新
realmm auto-update status    # 查看自动更新状态与日志
realmm --update              # 手动检查并更新脚本本身
realmm --update-auto         # 非交互自动更新（定时任务内部调用）
realmm --self-test           # 运行内置自检（无需 root）
realmm --version             # 显示版本
realmm --help                # 显示帮助
```

网络受限环境可设置可选 GitHub 下载加速前缀：

```bash
REALMM_GH_PROXY=https://gh-proxy.com realmm
```

## 连通性测试

菜单 8（或 `realmm test`）对每条启用的规则依次检查：

```text
========== 连通性测试 ==========

[规则1]
监听：[::]:27771
目标：198.51.100.20:443

[1] 本机监听检测
✔ 端口 27771 正在由 Realm 监听（no_tcp=false, use_udp=true）
    防火墙入站命中：v4(TCP:12包 UDP:0包)  v6(TCP:38包 UDP:0包)

[2] TCP 目标检测
✔ 目标 TCP 端口连接成功（握手耗时 31.4 ms）

[3] ICMP Ping 检测
✔ 目标 IP 可达
  最低延迟：31.0 ms
  平均延迟：31.4 ms
  最高延迟：32.2 ms
  丢包率：0%

[4] UDP 状态
✔ UDP 已开启且端口 27771 UDP 监听正常（UDP 业务是否可用仍需对应客户端验证）
```

- TCP 目标检测会输出握手耗时（ms），失败时区分 `Connection refused`（端口未开/变更/拒连）、`timed out`（防火墙拦截/路由不通）和 DNS 解析失败。
- Ping 只测试 VPS 到目标主机的 ICMP 可达性，不是转发链路本身。很多服务器会过滤 ICMP，Ping 失败不等于 TCP 不可用。
- 没有 `ping` 命令时会提示并跳过，不会自动安装。

## 文件位置

| 路径 | 说明 |
|---|---|
| `/usr/local/bin/realm` | Realm 二进制 |
| `/usr/local/bin/realmm` | 本管理脚本（快捷命令） |
| `/etc/realm/config.toml` | Realm 配置，所有规则都在这里 |
| `/etc/realm/backups/` | 配置、脚本与二进制备份（自动轮转保留最近份数） |
| `/etc/systemd/system/realm.service` | systemd 服务（systemd 系统） |
| `/etc/systemd/system/realmm-update.{service,timer}` | systemd 每日 `04:30` 自动更新定时器 |
| `/etc/realm/auto-update.env` | 自动更新环境变量（保存代理前缀或自定义脚本源） |
| `/etc/init.d/realm` | OpenRC 服务（Alpine） |
| `/var/log/realm.log` | 默认文件日志位置（在 `config.toml` 中配置 `[log].output` 时会一并读取） |
| `/var/log/realmm-update.log` | 每日自动更新运行日志 |
| `/root/realmm-migration-时间戳/` | 旧版迁移时的完整备份 |

规则名称保存在 `config.toml` 的注释里（`# realmm-name-b64: ...`），不会写入 Realm 不认识的配置字段，也不影响手动编辑。

## 防火墙

脚本会在 `iptables` / `ip6tables` 的 INPUT 链放行规则端口，并带 `realmm:端口` 注释；删除、暂停、编辑、导入、恢复或卸载时自动清理已失效的旧端口规则。

- 检测到 **UFW** 或 **firewalld** 已启用时，交互模式下可选择是否由脚本自动放行/清理，非交互模式下给出手动命令提示。
- Debian 系安装了 `netfilter-persistent` 时会自动保存规则；Alpine（OpenRC）会执行 `rc-service iptables save` 并加入开机启动。
- **云厂商安全组 / NAT 端口映射需要在控制台单独放行**，脚本改不了。

## 备份与回滚

- 添加、修改、删除、导入、编辑、恢复前都会先备份当前配置。
- 应用配置后 Realm 没能正常启动，会自动回滚到修改前的配置并尝试恢复服务。
- 菜单 17 可从任意一份备份恢复。

## 常见问题

**安装时提示 `GLIBC_2.xx not found` 或"新二进制无法运行"**
2.2.0 起会自动改用静态 musl 版重试。如果还在用旧版脚本，先 `realmm --update`。

**客户端连不上，但服务显示运行中**
按顺序排查：菜单 8 看本机监听和目标 TCP；检查云厂商安全组是否放行了监听端口；目标服务器是否限制了来源 IP（需要放行本机 v4）；监听地址是否为 `0.0.0.0`（此时 v6 无法连入）。

**本机没有 IPv6，只想用 v4**
添加规则时监听地址填 `0.0.0.0:端口`。

**菜单 1 里的 IPv4 地址不对**
脚本优先读取本机网卡绑定的全局公网 IP；若本机位于 NAT 后仅绑有内网 IP，才会向外部接口查询出口公网 IP（设置 `REALMM_NO_EXT_IP=1` 可完全禁止外部查询）。NAT 机器请以云厂商面板里的公网 IP 为准。

**自动更新的安全说明**
由于 `realmm` 需要 `root` 权限管理服务与防火墙，自动更新默认处于**关闭**状态。开启 `realmm auto-update on` 意味着信任上游 GitHub 仓库的后续提交（`.sha256` 校验用于防范传输损坏与第三方下载代理篡改）；若自行 Fork 仓库并开启自动更新，请务必为 GitHub 账号开启 2FA / Passkey。

**Ping 失败但 TCP 正常**
目标禁了 ICMP，属于正常情况，以 TCP 检测结果为准。

**想手动改配置**
直接编辑 `/etc/realm/config.toml` 后选菜单 16（校验并应用），或用菜单 13 编辑，保存后自动校验、应用、失败回滚。

## 自检

```bash
bash realmm.sh --self-test
```

覆盖 TOML 解析与编辑、规则增删改、暂停 / 恢复、UDP 开关、旧版规则导入、目标主机与监听地址解析等逻辑。自检不会连接真实转发目标，也不会修改当前 Realm 服务。

## 仓库文件

- `realmm.sh`：主程序
- `README.md`：本说明
- `CHANGELOG.md`：更新日志
- `.gitattributes`：统一 Shell / Markdown 文件为 LF 换行

## 致谢

转发核心：[zhboner/realm](https://github.com/zhboner/realm)。

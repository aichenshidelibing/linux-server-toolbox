# Linux Server Toolbox

一个面向 Linux 服务器的交互式服务器管理与安全加固工具箱。项目包含主控台、基础加固、SSH 密钥配置和禁 Ping 管理等模块，适合在自有服务器、授权运维或防御性安全检查场景中使用。

> ⚠️ 本工具会修改系统配置。运行前请确认你拥有服务器管理权限，并建议先创建快照或备份关键配置。

## 功能概览

| 脚本 | 模块 | 作用 | 默认风险 |
|------|------|------|----------|
| `install.sh` | 主控台 | 系统资源仪表盘、下载/更新、运行子脚本、本地自检、清理工具脚本 | 低 |
| `system-hardening.sh` | 基础安全加固 | APT 源自动优化、基础工具兼容安装、BBR、SSH 低风险项、权限、内核、日志、Fail2ban | 中，交互确认 |
| `ssh-policy.sh` | SSH 策略中心 | 生成/部署 ED25519 密钥、修改 SSH 端口、密码登录策略、Root 登录策略、备份回滚 | 高，强确认 |
| `ping-control.sh` | 禁 Ping 管理 | 通过 sysctl / 防火墙管理 ICMP Echo | 中 |
| `network-acceleration.sh` | 网络加速 | 安装 WARP、配置 GitHub 加速源 | 中，逐项确认 |
| `miscellaneous.sh` | 杂项（Docker / Swap / 证书） | Docker 安装源兜底、可信镜像配置、Swap 管理、ACME 证书申请与续期 | 高，逐项确认 |
| `dns-manager.sh` | 智能 DNS | 多个国家代码服务投票判定地区，安全配置适用 DNS | 中，逐项确认 |
| `local-server.sh` | 本地服务器 | 一键巡检、进程和目录排行、网卡速率、IP / DNS 与计时回滚、硬件、时间、服务和日志 | 查看只读，变更需确认 |

## 快速开始

请使用具有 **root** 权限的终端执行。

### 使用完整副本

进入解压后的项目目录，运行 `sudo bash install.sh --local`。主控台直接使用当前副本，不会用线上分支替换修改过的文件。选择安装 Fail2ban 等软件时，包管理器仍需要可用的软件源。

### 官方源

```bash
wget -qO install.sh https://raw.githubusercontent.com/aichenshidelibing/linux-server-toolbox/refs/heads/main/install.sh
chmod +x install.sh
./install.sh
```

### GitHub 访问困难时

可以在能访问 GitHub 的机器上下载完整仓库，再复制到服务器，按上面的完整副本方式启动。
安装器默认从 `raw.githubusercontent.com` 下载。若已有 `/etc/sec-toolbox/github-mirrors`，会优先使用其中第一个有效的 HTTPS 地址。加速服务能改变脚本内容，请只使用可信服务。

## 推荐使用流程

1. 运行 `system-hardening.sh` 时按需选择项目；APT 源优化会自动备份、测速选择镜像并保留官方源兜底。
2. 如需修改 SSH 端口、关闭 SSH 密码登录或调整 Root 登录，请使用 `ssh-policy.sh` 的 SSH 策略中心。
3. 使用 `ssh-policy.sh` 执行高风险 SSH 策略前，务必保留当前窗口并新开 SSH 窗口测试登录成功。
4. 使用 `ping-control.sh` 禁 Ping 前，确认云厂商安全组、防火墙策略与你的监控方式兼容。

## 主控台菜单

`install.sh` 提供统一入口：

首页直接显示 CPU 型号/逻辑核数/短采样使用率、1/5/15 分钟负载、内存和 Swap 使用量、
根文件系统容量、可用温度传感器和运行时间。CPU、内存、磁盘与 Swap 配有进度条和用量颜色，
宽屏双栏、窄屏单栏，按 `r` 刷新或返回菜单时重新采集。温度优先使用 CPU 传感器，
其他传感器显示来源；没有数据时显示“不可用”。资源摘要读取本机数据，无需额外下载模块或安装软件。
非终端输出、`TERM=dumb` 或设置 `NO_COLOR=1` 时自动关闭颜色。

- `[1]` 基础管家：APT 源优化、基础软件、低风险系统加固。
- `[2]` SSH 策略中心：密钥部署、改端口、密码登录、Root 登录和回滚。
- `[3]` 网络隐身：管理禁 Ping 策略。
- `[4]` 网络加速：安装 WARP、配置 GitHub 加速源。
- `[5]` 杂项：安装 Docker、配置可信镜像、创建交换文件、申请与续期证书。
- `[6]` 智能 DNS：综合三个地区查询服务结果，检测 DNS 管理方式后配置。
- `[7]` 本地自检：检查脚本 Bash 语法及 APT 改写组件的 AWK 语法。
- `[8]` 智能清理：清理本工具箱子脚本。
- `[9]` 下载中心：下载或更新子脚本。
- `[10]` 本地服务器：一键巡检、进程和目录排行、网卡速率、网络、硬件、时间、服务与日志管理。

### 4.8.0 更新

本地服务器新增四项只读工具 `[14]–[17]`。已有主控台可从 `[9] → [7]` 更新单文件，再进入 `[10]`。
也可以用普通用户直接运行 `bash local-server.sh --check` 完成一次巡检，查看告警和对应的排查入口。

### 4.7.3 更新

BBR 检查与启用流程增加了本机 TCP 新连接实测，并列出指定其他拥塞控制算法的 IPv4 和 IPv6 路由。
默认队列写入失败时单独显示 `sch_fq` 加载错误。回滚按写入阶段恢复，避免重写尚未操作的参数和文件。
请更新主控台，并在下载中心更新基础加固及其依赖。

### 4.7.2 更新

基础加固新增 `b` 进入 BBR 检查/修复，分别检查当前算法、持久配置来源和实际接口队列。
修复 sysctl 配置优先级误判，加入修改互斥和中断回滚，并在应用后验证运行值及持久配置。
请更新主控台，并从下载中心更新基础加固模块及其依赖。

### 4.7.1 更新

修复 DNS 并发修改和中断后的回滚、UFW Ping 规则的顺序与重复、新系统缺少可选 SSH 密钥文件时的误报，以及 ACME 首次安装目录问题。证书自动续期改为逐域名独立任务；检测到旧版全局任务时保留原任务并提示先核对迁移。本地自检增加 APT 的 AWK 组件。请重新下载主控台并在下载中心更新相关模块与依赖。

### 4.7.0 更新

SSH 策略中心与 Fail2ban 共用端口检测。通过工具改端口或恢复备份时，会同步已托管的 SSH jail。外部改端口后可用 SSH 策略中心的 `[s]` 单独同步。升级时请同时更新 `install.sh`、`system-hardening.sh`、`ssh-policy.sh` 和 `lib/fail2ban.sh`。

### 4.6.1 更新

为 `install.sh` 首页增加系统资源仪表盘。请重新下载主控台以获得新首页，更新子脚本不会替换 `install.sh`。

### 4.6.0 更新

扩充 `local-server.sh`，新增系统资源和温度、磁盘与 SMART、主机名/时区/自动校时、服务与日志管理、单主机 TCP 端口测试。
已有 4.5.0 主控台可直接从下载中心 `[7]` 更新该单文件，仍从主菜单 `[10]` 打开。

### 4.5.0 更新

新增独立单文件 `local-server.sh`，可从下载中心 `[7]` 获取，再由主菜单 `[10]` 打开。
原主菜单 `[7]` 自检、`[8]` 清理和 `[9]` 下载中心的编号保持不变。
升级现有安装时请先按“快速开始”重新下载 `install.sh`，再下载新模块；仅更新子脚本不会更新旧主控台菜单。

## 本地验证

离线测试需要 Bash、GNU 常用命令、`ssh-keygen`、`jq` 和可由 `/usr/bin/python3` 导入的 PyYAML（Debian / Ubuntu 包名 `python3-yaml`）。测试使用临时文件和模拟服务，无需 root。

修改脚本后建议先运行：

```bash
for script in install.sh system-hardening.sh ssh-policy.sh ping-control.sh network-acceleration.sh miscellaneous.sh dns-manager.sh local-server.sh lib/*.sh platforms/*.sh tests/*.sh; do
    bash -n "$script" || exit 1
done
awk -f lib/apt-rewrite.awk /dev/null
bash tests/platform-apt-bbr.sh
bash tests/miscellaneous.sh
bash tests/dns-manager.sh
bash tests/certificate.sh
bash tests/fail2ban.sh
bash tests/ping-control-safety.sh
bash tests/system-hardening-safety.sh
bash tests/local-server.sh
bash tests/local-server-extras.sh
bash tests/local-server-host-time.sh
bash tests/local-server-services.sh
bash tests/local-server-health.sh
bash tests/local-server-check.sh
bash tests/local-server-processes.sh
bash tests/local-server-rates.sh
bash tests/local-server-space.sh
bash tests/installer-local-server.sh
bash tests/installer-dashboard.sh
bash tests/regression.sh
```

如果已安装 shellcheck，也可以进一步检查：

```bash
shellcheck -S warning *.sh lib/*.sh platforms/*.sh tests/*.sh
```

回归测试使用临时目录和模拟服务命令，不会修改系统 SSH、防火墙或安装软件；
若已安装 `/usr/sbin/sshd`，还会检查临时配置的实际展开结果。

### SSH 策略说明

- 修改端口、部署公钥、密码策略、Root 策略和推荐策略会保留其他托管配置。
- 每次变更生成独立备份。配置校验或服务重载失败时尝试回滚。
- 改端口需要 `ss`（Debian / Ubuntu 的 `iproute2`，RPM 系的 `iproute`）。重载后会等待新端口实际监听，超时则尝试恢复原配置及服务。
- 如其他 Include 文件仍声明额外 Port，修改端口会拒绝并回滚，不会偷偷保留旧监听端口。
- 活动的 `ssh.socket` / `sshd.socket` 由 systemd 管理监听端口，本工具拒绝直接改端口，请通过控制台单独调整。
- `sshd -T` 展示全局配置，不代表所有用户的 `Match` 条件或真实网络可达性；务必在新窗口验证登录。

## 支持环境

- 适配白名单：Debian 11/12/13，Ubuntu LTS 20.04/22.04/24.04/26.04
- RPM 系：RHEL / Rocky / AlmaLinux 8/9/10，CentOS Stream 9/10；保留各自官方仓库，不使用 APT 换源
- 这是适配目标，不是完整真机认证列表；离线测试覆盖系统识别与配置生成，安装软件等仍依赖各发行版仓库
- 老旧系统、未知衍生系统默认拒绝自动套用配置；Ubuntu 20.04 的扩展安全维护需自行配置 Ubuntu Pro/ESM
- 需要 root 权限
- 部分功能依赖：`curl`、`wget`、`systemctl`、`iptables`、`nft`、`ufw`、`firewall-cmd` 等

脚本会尽量自适应环境；如果某些组件不存在，会跳过或提示手动处理。

## Debian/Ubuntu 兼容说明

`system-hardening.sh` 会对常见工具做包名映射，例如：

- `fuser` → `psmisc`
- `ping` → `iputils-ping`
- `nslookup` → `dnsutils`，失败时尝试 `bind9-dnsutils`
- `ss` → `iproute2`
- `netstat` → `net-tools`

### 镜像选择与回滚

国内候选仅保留三家：

- 清华：`https://mirrors.tuna.tsinghua.edu.cn`
- 阿里：`https://mirrors.aliyun.com`
- 腾讯：`https://mirrors.cloud.tencent.com`

不预设某家全国最快，也不依赖 IP 定位。运行时在目标服务器对对应发行版的
`InRelease` 下载三次，以中位耗时排序；这是元数据传输耗时，不等同于大软件包吞吐量。
返回错误、架构不符或不是签名元数据的候选会跳过。按排名在临时配置和全新索引目录中
执行 APT 严格更新、签名验证；失败尝试下一家，最后尝试官方源。所有候选失败则不改源。

支持传统 `.list` 与 DEB822 `.sources`，保留原有组件、签名密钥、架构选项与第三方仓库。
混合不同发行版的套件、无法安全处理的配置会拒绝自动修改。Ubuntu ARM 等使用
`ubuntu-ports`；安全更新默认保留官方源，避免镜像同步延迟。

不把镜像和官方的同一套件重复写入；“兜底”是在应用前验证并选择候选，不是 APT 下载时自动切换。
配置提交前备份实际变动文件至 `/var/backups/sec-toolbox/apt/sources_*/`；提交后的
严格刷新失败会恢复原配置。普通软件安装刷新失败不会擅自触发换源。
APT 换源默认不选中；签名检查始终保留，不使用 `trusted=yes` 绕过验证。

### 自适应 BBR

实现参考 Google BBR 的算法注册方式，以及 Teddysun、Linux-NetSpeed 的管理思路，
不自动执行远程脚本，不复制其换内核/修改 GRUB/重启流程。

进入主菜单 `[1]` 基础加固后，按 `b` 打开 BBR 检查/修复：`1` 只读检查并实测新连接，
`2` 启用或修复，`0` 返回。返回后只刷新 BBR 审计状态，保留已有勾选项。

1. BBR 加固项默认不选中，启用或修复时额外输入 `ENABLE BBR`；只读检查不安装软件、不加载模块、不修改配置。
2. 检查当前运行内核、已注册算法、当前 TCP 默认算法、默认队列、持久配置最终值和实际接口队列；拒绝在可识别的容器内修改共享内核。Debian 的发行版版本不等于实际运行内核。
3. 自动检查标准系统路径中的 `sysctl`、`modprobe`，必要时安装发行版的 procps/kmod 工具，尝试加载 `tcp_bbr` / `tcp_bbr2` / `tcp_bbr3`。
4. 未注册算法时显示模块缺失、加载权限、内核配置等具体原因；只通过 APT 修复与 `uname -r` 精确匹配的内核模块包，保留现有签名验证，不自动更换内核。
5. 保留已经启用的 BBR；否则按明确注册名称 `bbr3`、`bbr2`、`bbr` 顺序选择。
6. 分别检查开机加载和 `sysctl --system` 的有效配置，按同名文件优先级、文件名字典序和文件内后值覆盖判断。低优先级的不同值不会误报冲突；有效的外部覆盖会指出键、最终值及来源，自动修复仅修改本工具托管文件。
7. 写入 `/etc/sysctl.d/99-zz-sec-toolbox-bbr.conf`，备份位于 `/var/backups/sec-toolbox/bbr/`。
8. 修改时加互斥锁，备份运行值和托管文件，应用后读回验证；失败或可捕获的中断信号会尝试回滚并核验恢复状态。

BBR 审计通过需要当前算法是已注册的 BBR、默认队列为 `fq`，且上述两种加载方式的
有效持久配置都与当前设置一致；仅内核支持或算法名包含 BBR，不会直接判为设置完成。

选择只读检查或成功应用配置后，脚本使用可选的 `python3` 在 `127.0.0.1` 临时端口建立一条 TCP 连接，
直接读取两端的 `TCP_CONGESTION`。只有两端都使用预期的 BBR 算法才显示“回环实测通过”。
缺少 Python 或回环不可用时会显示“回环未验证”。回环实测无需联网，结果单独报告，
不回滚已通过校验的配置，也不代表公网连接或某个服务的实际算法。

若有 `ip` 命令，脚本还会检查 IPv4 和 IPv6 各路由表，列出 `congctl` 与默认算法不同的路由，每类最多显示 8 条。
例如默认算法为 `bbr`，匹配 `congctl lock cubic` 的流量仍会使用 `cubic`。工具仅显示这些设置，不修改路由。

**不宣称自动选择了“该内核能运行的最高 BBR 代际”。** Google 的 BBRv3 源码仍可注册为
`bbr`；版本号、模块名和 `uname -r` 都不足以准确推断。不会下载不匹配的 `.ko` 或第三方内核。
模块发现可能加载额外模块，失败回滚不卸载模块或软件包。TCP 默认算法主要影响新建连接；
既有连接和监听套接字不会立即切换，入站连接还可能继承监听套接字的算法。工具不会自动重启网络服务。
`fq` 默认值不表示既有网卡队列立即改变，工具不替换实际接口队列；多队列接口可能使用 `mq` 根队列、
`fq` 叶子，虚拟接口也可能显示 `noqueue`。开启 BBR 不保证所有链路提速。

### Fail2ban SSH 防护

1. **首次启用**。进入主菜单 `[1]` 基础加固，选择“Fail2ban SSH 防护”，检查待执行清单后按 `r`。安装器会安装 Fail2ban、Python journal 支持和 nftables。日志优先用 systemd journal，无法访问时改用 `/var/log/auth.log` 或 `/var/log/secure`。初次安装后会验证 jail、封禁动作的端口和日志来源，并设置开机启动。
2. **用工具改端口**。进入主菜单 `[2] → [2]`。先放行云安全组和主机防火墙，保留原 SSH 窗口。工具确认新端口监听后会同步托管配置。恢复备份 `[6]` 和重载 SSH `[r]` 时也会核对端口。请另开窗口测试登录。
3. **在工具外改端口**。让新监听生效，再用主菜单 `[2] → [s]` 仅同步 Fail2ban。此操作不重载 SSH，不安装包。工具没有常驻的端口监视进程。

**识别顺序**。优先读取活动的 `ssh.socket` 和 `sshd.socket`，其次读取 `ss -H -ltnp` 中属于 `sshd` 的 TCP 监听。无可用运行信息时，用 `sshd -T` 展开 Include、ListenAddress 和 Port。支持 IPv4、IPv6 和多个端口，数字去重排序后写入，例如 `port = 2222,3322`。无法可靠解析时停止，不猜测端口。审计会比对运行中 nftables / iptables 封禁动作的数字端口，无法确认的自定义动作可能显示未通过。

**写入与恢复**。仅管理 `/etc/fail2ban/jail.d/zz-sec-toolbox-sshd.local`，保留 `jail.local` 和其他 jail。同步时保留现有封禁时间、重试次数等设置，先执行 `fail2ban-client -t`。服务运行中只重载 `sshd` jail 并回读端口。服务已停止时仅更新文件，防护仍未运行。未托管的 jail 不会被自动接管。

校验或应用失败会尝试恢复原配置。通过策略中心修改端口时，同步失败也会尝试恢复修改前的 SSH 配置。备份位于 `/var/backups/sec-toolbox/fail2ban/` 和 `/root/sec_toolbox_backup/`。安装的软件包会保留。

### 智能 DNS

主菜单 `[6]` 使用 `ipapi.co`、`country.is`、`ipwho.is` 三个服务判定服务器出口地区，至少两个结果一致才选择国内或海外 DNS；服务失败或结果冲突时保持当前设置。地区判定会把服务器出口 IP 发给这三个服务。

国内使用阿里、腾讯等公共 DNS，海外使用 Cloudflare、Google 和 Quad9。配置前检查 `systemd-resolved`、`NetworkManager`、`cloud-init`、`/etc/resolv.conf` 所有权和现有 DNS 设置；只在可确认的管理路径下应用，并验证解析，失败时尝试恢复备份。不会直接覆盖 `/etc/resolv.conf`。如果系统 DNS 由其他网络服务管理、存在冲突或当前环境不满足检查条件，脚本会拒绝修改并说明原因。国内外 DNS 的可达性仍取决于服务器网络策略。

### 本地服务器管理

主菜单 `[9] → [7]` 下载 `local-server.sh`，再从主菜单 `[10]` 打开。它是独立单文件，
也可直接执行 `bash local-server.sh` 查看状态、运行诊断；修改系统设置和保存报告时使用 `sudo bash local-server.sh`。
不需要本仓库的 `lib/` 文件，也不自动安装或接管网络管理器。

可配置静态 IPv4/CIDR、同子网网关或无默认网关，切换 DHCP，单独修改 DNS。DNS 可填写内网 IPv4
或 IPv6 地址；IP 配置提供手动 DNS、保留现有 DNS，以及 DHCP 下自动获取 DNS 三种选择。
保留可识别的现有 IPv6 配置；本模块不提供新增/修改 IPv6 地址的界面。

| 管理方式 | 可写范围 | 限制 |
|----------|----------|------|
| NetworkManager | 活动的普通 `auto` / `manual` IPv4 连接，静态 / DHCP / DNS | 必须唯一归属该管理器，使用连接 UUID 定位 |
| Netplan | `/etc/netplan/*.yaml` 中唯一、简单的以太网接口定义 | 拒绝跨文件合并、YAML 锚点/别名、`match`、`set-name`、接口级 `renderer`，以及 `/run` / `/lib` 的额外 Netplan 配置；需要 Python PyYAML |
| ifupdown | 唯一简单 `iface 网卡 inet static/dhcp` 段，支持 `source` / `source-directory` 包含文件 | 自定义钩子/复杂选项拒绝；手动 DNS 需要可执行的 `000resolvconf` 钩子及 `resolvconf` 命令，或可执行的 `resolved` 钩子及活动的 `systemd-resolved` 服务 |
| 原生 systemd-networkd / 自定义网络 | 状态与诊断 | 不自动写入 `.network` 文件 |

仅修改独立以太网卡；桥接、绑定、VLAN、无线、隧道及其他虚拟接口不自动配置。
容器和存在 cloud-init 配置的系统拒绝写入。写入还需要运行中的 systemd、`systemd-run`、`flock`、
`timeout`、`ip` 和 `/usr/bin/python3`；手动 DNS 变更须确认现有解析器的管理路径，不覆盖 `/etc/resolv.conf`。
Netplan 保留现有 IPv6 RA 策略，路由器通告仍可能提供额外 DNS；运行校验检查所选 DNS 是否出现，不保证它们是唯一的解析地址。

应用前显示差异，输入 `APPLY` 后先建立备份和由 systemd 执行的独立 **180 秒回滚计时器**。
它使用私有引擎副本，终端或 SSH 中断后仍可执行。应用后检查地址、路由及所选 DNS 的运行值；
当前终端有 **60 秒**输入 `KEEP` 保留，超时或其他输入立即尝试恢复，也可按屏幕给出的命令在新终端确认。
Netplan 的 `apply` 可能重载其他接口；运行值校验不代表已验证真实 SSH 可达性，请从新地址另开连接测试。

备份和日志保存在 `/var/lib/linux-server-toolbox/local-server/`。菜单 `[7]` 可确认或恢复未完成的事务；
Netplan / ifupdown 的历史恢复会重新经过预览与计时事务。NetworkManager 历史快照暂不自动覆盖当前连接，
需查看备份后重新配置。回滚执行失败时保留日志并提示通过本地控制台恢复。

诊断查看地址、IPv4/IPv6 路由、解析器、邻居与监听端口，可按需测试网关 ICMP 和自选内网域名解析；
网关不响应 ICMP 不直接判为网络中断。菜单 `[6]` 将巡检结果、系统资源、主机与时间、网络和失败服务状态保存到上述目录下的 `reports/`，
权限为 root 私有 `0600`，报告包含内网地址和设备信息。

本模块还有以下入口，保持同一个独立脚本：

| 模块内编号 | 功能 | 行为 |
|------------|------|------|
| `[8]` | 系统资源 | 查看 CPU、负载、运行时间、内存/Swap、本地文件系统容量与 inode、可用温度传感器 |
| `[9]` | 磁盘与挂载 | 查看分区、文件系统与挂载；安装了 `smartctl` 时可编号选择磁盘读取 SMART 健康与属性，区分当前与历史告警 |
| `[10]` | 主机名与时间 | 修改主机名并维护本机 `hosts` 记录；设置系统支持的时区；启用已有的 NTP 服务并区分“已启用”和“已同步” |
| `[11]` | 服务管理 | 从已安装普通服务中编号选择，查看状态/最近日志，确认后重启或配置开机自启；连接、网络、共享存储等关键服务只读 |
| `[12]` | 系统日志 | 查看本次启动警告、上次启动日志与日志磁盘占用 |
| `[13]` | TCP 连通性 | 指定一个主机和端口，区分解析/连接失败与连接成功，支持内网域名、IPv4 和 IPv6 |
| `[14]` | 一键巡检 | 查看负载、可用内存、本地文件系统空间与 inode、失败服务和系统重启标记 |
| `[15]` | 进程排行 | 采样约 1 秒，分别列出 CPU 和常驻内存前 5 名。只显示 PID、进程名和用量；单核满载为 100% |
| `[16]` | 网卡速率 | 采样约 1 秒，逐网卡显示上下行速率、累计流量及非零的丢包和错误计数。包含回环及虚拟接口，不合计 |
| `[17]` | 目录空间排行 | 输入绝对路径（例如 `/var`），按实际磁盘占用列出前 10 项，含隐藏项。按 `i` 切换到 inode 数量排行，输入目录编号逐层查看，留空返回 |

`bash local-server.sh --check` 无需交互，适合定时任务。退出码 `0` 表示本次检查无告警，`1` 表示有需关注的项目，
`2` 表示检查不完整（例如容器没有 systemd），此时仍显示已发现的问题。5 分钟负载达到逻辑 CPU 数、可用内存不超过 10%、
本地磁盘空间或 inode 使用率达到 90%、有失败服务或存在 `/run/reboot-required` 时提示关注。负载包含 I/O 等待，
容器内的 `/proc` 读数也可能反映宿主机。文件系统不提供 inode 比例时单独标明。

进程和目录排行需要 `/usr/bin/python3`，目录排行还需 GNU `du`。目录统计限同一文件系统，不跟随符号链接；
权限不足时会提示数据不完整，大目录超过 45 秒请改选子目录。四项工具都不会自动安装软件或修改配置。

主机名修改前备份 `hostname` / `hosts`，原文件权限和无关别名保留，失败时尝试恢复文件及运行主机名；
新名称不会自动发布到局域网 DNS 或更新证书。备份位于 `config-backups/`；菜单 `[7]` 仍用于网络事务，
主机名历史备份供管理员查看和手工恢复。时区验证失败时恢复原时区。系统写操作共用互斥锁，未完成的网络事务会阻止这些修改。
服务开机自启不立即启动服务；重启后核对运行状态，失败显示最近日志。
SMART 读取不启动自检，可能唤醒休眠磁盘；USB/RAID/虚拟机可能不提供设备直通，需要管理员按控制器配置。
TCP 成功只说明端口可连接，未验证 TLS、认证或应用协议。

新增功能不自动安装软件：资源查看使用常见的 `free`、`df`、`lsblk`、`findmnt` 等，缺失时显示跳过；
主机与时间设置需要对应的 `hostnamectl` / `timedatectl`，SMART 可选依赖为 `smartmontools`。
当前验证使用临时配置、模拟服务命令和本机回环 TCP 连接，不代表全部发行版和硬件已通过真机验证。

### 按系统下载

```text
install.sh                 系统识别、下载和主菜单
system-hardening.sh      基础加固（APT / Debian / Ubuntu 适配）
lib/platform.sh            发行版白名单和适配加载
lib/apt.sh                 三家镜像排序、验证和回滚
lib/apt-rewrite.awk         保留原格式的源改写
lib/bbr.sh                 当前内核 BBR 检测与配置
lib/fail2ban.sh            SSH 端口探测、Fail2ban 安装、同步、校验和回滚
platforms/debian.sh         Debian 版本、仓库和架构规则
platforms/ubuntu.sh         Ubuntu LTS / ubuntu-ports 规则
platforms/rhel.sh           RPM 系隔离边界，保留厂商仓库
ssh-policy.sh            SSH 策略中心
ping-control.sh          Ping 管理
network-acceleration.sh  WARP 与 GitHub 加速源
miscellaneous.sh         杂项：Docker、Swap 与证书管理
dns-manager.sh           多源地区判定与 DNS 配置
local-server.sh          独立单文件：巡检、资源排行、网络、硬件、主机时间、服务与日志
lib/certificate.sh       ACME 证书申请与续期管理
```

安装器先读取 `/etc/os-release`，只下载当前系统的一个适配文件及公共依赖。
直接使用 `system-hardening.sh` 必须保留 `lib/` 和相应 `platforms/` 文件。仓库现名为 `linux-server-toolbox`，杂项入口为 `miscellaneous.sh`。已有安装请按“快速开始”重新获取 `install.sh`，再在下载中心更新基础加固与杂项模块；旧安装器不能自动识别新文件名。已生成的 `/etc/sec-toolbox` 等配置、备份及证书路径保持兼容。
`--local` 不下载缺失依赖。下载校验检查标记与语法，不等同于密码学签名校验。

### 查阅资料

- [清华 Ubuntu 帮助（含 ARM、DEB822、安全源说明）](https://mirrors.tuna.tsinghua.edu.cn/help/ubuntu/)
- [清华 Debian 帮助](https://mirrors.tuna.tsinghua.edu.cn/help/debian/)
- [阿里 Ubuntu 帮助](https://developer.aliyun.com/mirror/ubuntu)
- [腾讯 Ubuntu 帮助](https://mirrors.cloud.tencent.com/help/ubuntu.html)
- [Google BBR](https://github.com/google/bbr)、[BBRv3 注册源码](https://github.com/google/bbr/blob/v3/net/ipv4/tcp_bbr.c)
- [Teddysun BBR](https://github.com/teddysun/across/blob/master/bbr.sh)
- [Linux-NetSpeed](https://github.com/ylx2016/Linux-NetSpeed)

## 杂项管理（Miscellaneous）

主菜单 `[9] → [5]` 下载模块和依赖，再从主菜单 `[5]` 打开。
完整仓库也可运行 `sudo bash miscellaneous.sh`，需保留 `lib/platform.sh`、`lib/docker.sh`、`lib/swap.sh`、`lib/certificate.sh`。

### Docker 安装

- 安装稳定版 Engine、CLI、containerd、Buildx、Compose 插件；采用包管理器，不执行远程安装脚本。
- 官方 `download.docker.com` 优先；密钥/元数据访问或校验失败时依次尝试阿里、清华 Docker CE 仓库。
  APT 还先下载软件包，包下载失败可在实际安装前尝试下一家。
- APT 校验 Docker 主密钥指纹、InRelease 签名及版本/架构；RPM 校验主密钥指纹并强制 `gpgcheck=1`。
  签名密钥轮换时会拒绝安装，需要维护者核对更新，不能跳过验证。
- 支持路径为 Debian 12/13、Ubuntu 22.04/24.04/26.04，以及适配白名单内的 RPM 系；
  Rocky/Alma 使用兼容 CentOS 的仓库，实际是否有对应包以仓库为准，不代表 Docker 官方认证支持。
- 要求 systemd 正常运行；拒绝容器内安装、已有 Docker、冲突运行时或已有 Docker 仓库。
  不自动卸载软件、不自动升级现有 Docker、不添加普通用户到 docker 组。
- 安装后启用服务并检查 `docker info` / `docker compose version`。不自动拉取或运行测试镜像。
- Docker 安装/发布容器端口可能改变防火墙行为，尤其注意 UFW；请检查安全组及 Docker 防火墙策略。
- 包安装失败可能留下已安装的依赖；保留已验证仓库与日志，不声称能完整回滚包管理器事务。
  记录在 `/var/backups/sec-toolbox/docker/`。若系统基础源本身失效，请先用 `system-hardening.sh` 修复。

### Docker Hub 镜像加速

**软件安装源与容器镜像加速源不同。** 安装源可自动兜底；不内置不明公共 Docker Hub 代理。
菜单 `[2]` 探测官方 API（401 认证挑战视为网络可达），支持填写自己信任/自建或云账户提供的
专属 HTTPS 地址。探测 `/v2/` 后仅合并 `registry-mirrors`，保留其他 JSON 配置并校验、备份。
API 可达不代表所有镜像层均可下载，也不保证镜像代理行为可信。

保存需输入 `SAVE MIRROR`；已有 Docker 服务运行时，只有另行输入 `RESTART DOCKER` 才重启，
否则保存待下次启动生效。重启失败恢复原配置并尝试重启旧配置。不会写入 `insecure-registries`。

### Swap 建议

| 物理内存 | 建议总 Swap（通用起点） |
|---|---|
| ≤ 2 GiB | 约内存的 2 倍，最少 1 GiB |
| 2–8 GiB | 约与内存相同 |
| > 8 GiB | 8 GiB |

扣除已启用 Swap（含分区、文件、zram），再结合磁盘计算建议新增量。
保留空间取 **2 GiB 与分区总容量 10% 中较大者**，建议容量向下取整到 256 MiB；
支持输入自定义容量，范围 256 MiB 到可用安全上限，单文件最多 32 GiB。0 取消。
这不是数据库/休眠等特殊负载的容量保证，也不能解决持续内存不足。

- 仅自动支持 ext4/XFS，Btrfs/ZFS/NFS/overlay 与容器环境拒绝自动创建。
- 创建 `/var/lib/sec-toolbox/swapfile`，权限 600，实际写入磁盘块，执行 `mkswap` / `swapon` 并核对活动状态。
- 成功后追加 `/etc/fstab`，原文件备份到 `/var/backups/sec-toolbox/swap/`；不修改 swappiness 或休眠设置。
- 不覆盖、调整或关闭已有交换文件；磁盘分配/激活失败清理本次文件。
  后续失败需回滚时先关闭新 Swap，若因内存不足关闭失败则保留活动文件并报告，不删除正在使用的文件。
- `--local` 不联网安装 Docker 或探测镜像；Swap 本地功能仍需手动确认。

### 获取证书并自动续期

杂项菜单 `[5]` 可为一个域名申请证书，并选择是否启用自动续期。证书颁发机构可选 Let's Encrypt 或 LiteSSL；LiteSSL 账户需提供 CA 签发的 EAB KID 和 HMAC。脚本使用 acme.sh，通过 HTTP-01 standalone 模式验证域名。

此模式要求域名的全部 A/AAAA 记录指向本机或本机出口公网地址，申请时 TCP 80 空闲，且云防火墙、主机防火墙与 NAT 对外放行 TCP 80。不会停止现有 Web 服务、自动配置 DNS、申请通配符证书或自动重载业务服务。启用续期后，每个域名使用独立的 systemd 定时器，每天检查两次，只处理该域名；未选择自动续期的域名不会被其他定时任务顺带续期。续期与申请共用互斥锁，未到续期时间的跳过结果视为正常。续期成功后证书文件会更新，但应用需由管理员自行配置重载。证书文件写入 `/etc/ssl/sec-toolbox/certs/<域名>/`，私钥权限为 600。

如果站点使用 CDN 代理、共享主机或 Web 服务必须长期监听 80 端口，应改用适合该环境的 DNS-01 / Webroot 流程；本菜单不会替用户停服或改动现有站点。续期安装失败时，证书仍会保留并提示处理。若检测到旧版 `sec-toolbox-acme-renew.service` 或 `.timer` 全局任务，会保留原任务并暂缓新增申请；管理员应先核对原有证书的续期选择并迁移，避免全局扫描影响未启用续期的域名。

参考：[Docker Debian 安装](https://docs.docker.com/engine/install/debian/)、
[Docker Ubuntu 安装](https://docs.docker.com/engine/install/ubuntu/)、
[Docker CentOS 安装](https://docs.docker.com/engine/install/centos/)。
测试以临时文件与模拟命令为主；未在所有发行版实际安装 Docker/启用 Swap。

## 风险提示

以下操作可能影响远程登录或业务连通性，请谨慎执行：

- `ssh-policy.sh` 中关闭 SSH 密码登录
- `ping-control.sh` 中修改防火墙/禁 Ping
- 手动修改 SSH 端口、禁止 root 登录、改写 DNS、清理 SUID、限制编译器或自动更新系统组件

为降低误用风险，上述高破坏性项目不再放入 `system-hardening.sh` 一键加固列表。

## 免责声明

本项目仅用于自有系统、授权运维、防御性安全检查与学习研究。请勿在未授权系统上运行。

作者不对以下情况承担责任：

- 未备份导致的配置丢失
- 错误关闭 SSH 导致无法远程登录
- 网络、防火墙、DNS 配置变更造成业务中断
- 特殊发行版或云厂商镜像差异导致的不可预期行为

## 贡献与反馈

如果你在运行中遇到 Bug，或有更好的功能建议，欢迎提交 Issues。

如果这个项目帮到了你，欢迎 Star 支持持续迭代。

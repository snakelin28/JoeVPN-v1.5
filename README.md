# JoeVPN Installer v1.5

一键在 **Lightsail / DMIT / 任意 Ubuntu·Debian VPS** 上部署 **Hysteria2 + VLESS Reality + AnyTLS**，
自带 BBR、IPv4/IPv6 转发、QUIC/TCP 缓冲优化、按内存自适应，并自动生成客户端配置和订阅。
v1.4 新增**流媒体 DNS 解锁**（原生 IP 解锁不了 Netflix / Disney+ 时用）。
v1.5 新增**多用户**：每个朋友一套独立节点和订阅链接，**按人统计流量**，可单独删除、换凭据、指定出口 IP。

针对 **Apple TV+ / Netflix / Disney+ / YouTube** 这类长时间、高码率、持续
UDP/TCP 流量做了内核层优化。

| 节点 | 端口 | 定位 |
|---|---|---|
| Reality | TCP 443 | 主力，借用真实网站证书伪装 |
| Hysteria2 | UDP 8443 | 拼速度，丢包/晚高峰线路最快 |
| AnyTLS | TCP 8443 | 备用 TCP 通道，抗 TLS-in-TLS 识别 |

> 下面命令里的仓库地址按 `snakelin28/JoeVPN-v1.5` 写。传到别的仓库名的话，
> 把 URL 和解压出来的目录名 `JoeVPN-v1.5-main` 一起换掉（目录名 = 仓库名 + `-main`）。
>
> Ubuntu 22.04 / 24.04 最省心；Debian 11+ 也能用。

## 一键安装

### DMIT 等普通 VPS（root 登录，命令不加 sudo）

```bash
apt update && apt install -y curl
curl -fsSL https://github.com/snakelin28/JoeVPN-v1.5/archive/refs/heads/main.tar.gz | tar xz && cd JoeVPN-v1.5-main
nano config.conf      # 至少改 REALITY_SNI / REALITY_HANDSHAKE_SERVER；要解锁就填 UNLOCK_IP
bash install.sh
```

端口默认全开，不用配防火墙。

### Lightsail（ubuntu 用户，命令加 sudo）

1. 新建实例（Ubuntu 22.04/24.04）→ **立刻绑 Static IP**（DNS 解锁白名单认 IP，IP 一变就失效）
2. Networking → IPv4 Firewall 放行：**TCP 443 / UDP 8443 / TCP 8443 / TCP 6060**
3. 实例页点 **Connect using SSH**：

```bash
curl -fsSL https://github.com/snakelin28/JoeVPN-v1.5/archive/refs/heads/main.tar.gz | tar xz && cd JoeVPN-v1.5-main
nano config.conf
sudo bash install.sh
```

脚本会自动识别是不是 AWS：是才在结尾提醒开控制台防火墙，DMIT 等不会打印这段。

### 装完之后

- 终端里出现订阅二维码 → 小飞机 / Clash 扫码。扫不出就复制 vless:// / hysteria2:// / anytls:// 裸链接。
- 所有设备导入完：`systemctl stop joevpn-sub` 关掉订阅服务（要再导入时 `systemctl start joevpn-sub`）。
- `bash backup.sh`，把打印出来的几行（凭据 + SNI + 解锁设置）存进密码管理器。

安装中途 SSH 断了：重新连上，`cd JoeVPN-v1.5-main && bash install.sh` 再跑一次即可，凭据会复用。

## 多用户 + 流量统计（v1.5 新增）

装完以后只有机主一个用户（`config.conf` 里的 `OWNER_NAME`，默认 `joe`，就是你自己）。
朋友用 `user.sh` 加，每人一套**自己的**节点和订阅链接：

```bash
bash user.sh add alice        # 加朋友（自动重启 sing-box，所有人断一两秒后自动重连）
bash user.sh show alice       # 打印 alice 的订阅链接 + 二维码，截图或复制发给她
bash user.sh list             # 所有人 + 本月流量
bash stats.sh                 # 本月流量明细（上传 / 下载 / 合计）
bash stats.sh 2026-11         # 看某个月
bash user.sh del alice        # 删掉：她的节点和链接马上失效
bash user.sh reset alice      # 链接泄露了：给她换新凭据（旧的马上失效，她要重新导入）
```

> Lightsail 等 ubuntu 用户登录的，命令前面加 `sudo`。
> 用户名：小写字母开头，可用小写字母、数字、下划线，最长 16 位。

**订阅服务要开着朋友才能导入**：如果之前 `systemctl stop joevpn-sub` 关掉了，先 `systemctl start joevpn-sub`，
朋友导入完再关。v1.5.2 起加 / 删 / 停用朋友**不会再自动把订阅服务打开**（以前会），关着就一直关着。

### 停用 / 启用 / 到期自动停用（v1.5.2 新增）

```bash
bash user.sh off alice               # 停用：马上连不上，订阅链接 404；凭据保留
bash user.sh on alice                # 重新启用：原来的节点和链接恢复，不用重新导入
bash user.sh expire alice 2027-01-31 # 用到 1 月 31 日（含当天），2 月 1 日自动停用
bash user.sh expire alice -          # 改成不限期
bash user.sh add bob 2027-03-31      # 加人时直接带到期日（出口 IP 也可以一起写，顺序随意）
```

- 到期按**北京时间**算（`config.conf` 里可加 `EXPIRE_TZ="..."` 改时区）。
- 服务器上的 `joevpn-expire.timer` 每小时检查一次（开机后 2 分钟也查一次），所以到期后最多 1 小时内停掉。
  **Mac 关机、睡眠都不影响。** 没人到期时什么都不做，不会重启 sing-box。
- 已到期的人点「启用」：会同时把到期日清掉，要限期就再设一个。
- 停用只是挡住连接，不改凭据。怀疑链接外泄，用 `reset` 换凭据。
- 每次停用 / 启用都会重载 sing-box，所有人断一两秒后自动重连。
- `users.conf` 多了两列（状态、到期日）。v1.5.1 的旧文件照样能读，下次改用户时自动补齐。

### 流量统计是怎么算的

- 每个用户在 sing-box 里有自己的出站，带一个标记；nftables 按标记分别计数。
  统计的是 **VPS 和外网之间**的流量，和朋友实际用掉的基本一致（含 TCP/IP 包头，约多 2%）。
- 每 5 分钟收集一次（`joevpn-traffic-collect.timer`），存在 `/var/lib/joevpn/traffic/YYYY-MM.tsv`，
  **每月自动从 0 开始**，历史月份保留。
- 和 VPS 商家后台的流量对比时注意：多数商家（如 DMIT）按「进出取大」或单向算，Lightsail 是进 + 出都算。
- 不想统计：`ENABLE_TRAFFIC_STATS=0`，重跑 `install.sh`（以前的数据保留）。

### 给某个人指定出口 IP（可选）

VPS 买了第二个 IPv4 时，可以让某个人从这个 IP 出去（比如你自己的 AI 账号固定一个 IP，朋友用另一个）：

1. 先把 IP 挂到系统上（商家分配后，Ubuntu 在 `/etc/netplan/` 加一段，`netplan apply`），`ip -4 addr` 能看到它
2. `bash user.sh ip alice 第二个IP`（不填 IP = 恢复默认）。机主自己的在 `config.conf` 的 `OWNER_BIND_IP`
3. 用了 DNS 解锁的话，**新 IP 也要加进解锁商家的白名单**，不然这个人的 Netflix 会打不开

所有人连的仍是同一个入口 IP，被墙风险不变；带宽和月流量也是大家共用。

### 文件

- `users.conf`：朋友的凭据（由 `user.sh` 维护，别手动改格式）。**含凭据，别传 GitHub**（`.gitignore` 已排除）
- `clients/<用户名>/`：每个人的 `links.txt` / `sub.txt` / `JoeVPN.yaml` / `subscribe.txt`
- `clients/` 根目录：机主那套（和 v1.4 位置一样）

### 网页管理面板（v1.5.1 新增，v1.5.2 加停用 / 到期）

不想敲命令时用：列出所有人的状态、到期日和本月流量；加 / 删朋友、停用 / 启用、设到期日、换凭据；
显示二维码和订阅链接；开关订阅服务。页面底部「关闭面板」可以直接关掉。

**推荐：Mac 上用「JoeVPN 面板」App 一键打开**（见下一节）。手动打开的方法：
面板只监听 `127.0.0.1:7070`，不开新端口，通过 SSH 隧道在 Mac 浏览器里打开：

```bash
ssh -L 7070:127.0.0.1:7070 -p SSH端口 root@服务器IP     # Mac 终端登录时多带一个 -L
cd ~/JoeVPN-v1.5-main && bash panel.sh                  # 启动（闲置 30 分钟自动关）
# Mac 浏览器打开 http://127.0.0.1:7070
bash panel.sh stop                                      # 用完关掉
```

面板跑在 systemd 后台，SSH 断了也不会打断正在执行的操作。所有操作都是调用 `user.sh`，和命令行效果一样。
要求 `BLOCK_PRIVATE=1`（默认），否则代理用户也能连到 127.0.0.1 上的面板。

### Mac 一键打开面板 + SSH 密钥登录（v1.5.2 新增）

在 **Mac 终端**（不是服务器）里，进入解压出来的 JoeVPN 目录，跑一次：

```bash
bash mac/setup.sh
```

它会依次：生成专用密钥 `~/.ssh/joevpn_ed25519`（让你设一个密钥密码）→ 密码存进钥匙串 →
`~/.ssh/config` 加别名 `joevpn` → 把公钥装到服务器（要输一次 root 密码）→ 测试 →
生成 `~/Applications/JoeVPN 面板.app` → 问你要不要关掉服务器的密码登录（推荐）。

之后：
- 双击「JoeVPN 面板」（可拖进程序坞）：自动登录、启动面板、建隧道、打开浏览器。闲置 30 分钟或点「关闭面板」后隧道自动断开。
- 终端登录服务器只要 `ssh joevpn`，不用再输密码。
- 实际执行（停用、到期检查等）全在服务器上；App 只是打开面板的入口，Mac 上不存任何节点凭据。

安全要点：
- Mac 上这把私钥有服务器的 root 权限，所以设了密钥密码（存在钥匙串，日常不用输）。Mac 丢了别人也用不了。
- 关密码登录用的是 `ssh-harden.sh`：先确认已有公钥、校验 sshd 配置，不通过就撤回，已登录的会话不会断。
  恢复：`bash ssh-harden.sh undo`。被锁在外面：KiwiVM 后台的 Root shell 登录后跑这条。
- 换了 Mac / 重装系统：在新 Mac 上重跑 `mac/setup.sh`。如果服务器已关了密码登录，要先用旧 Mac 或 KiwiVM 把新公钥加进 `/root/.ssh/authorized_keys`。

### 落地机：指定域名经另一台 VPS 出去（v1.5.3 新增）

比如香港电视台（ViuTV / myTV SUPER / Now / RTHK）走 DMIT 香港，其它照旧从本机（洛杉矶）出去。
**客户端不用改**，大家连的还是本机节点。面板最下面「落地机」那块可以添加 / 更换 / 暂停 / 删除 / 改域名 / 测试，命令行：

```bash
# 落地机上（也是 JoeVPN 装的）取它的 Reality 链接：
grep '^vless://' ~/JoeVPN-*/clients/links.txt | head -1
# 本机上（链接一定要加单引号，里面有 & 和 ?）：
bash user.sh land set 'vless://……' "DMIT 香港"
bash user.sh land test                       # 测能不能连上落地机、各域名能不能打开
bash user.sh land domains viu.tv mytvsuper.com nowe.com   # 改域名（含子域名）
bash user.sh land off | on | del
```

- 设置存在 `landing.conf`（含落地机凭据，600 权限，不进 GitHub；`backup.sh` 会带上）。
- 走落地的流量**照样算进每个人的统计**（每人一个落地出站，带他的流量标记）。落地机那边也会算一份。
- 落地域名交给落地机解析（CDN 才会分到香港节点），并拒掉它们的 QUIC，客户端自动改用 TCP。
- 落地机的 IP 要能解锁这些台。先在落地机上测：`bash <(curl -L -s check.unlock.media)`，看 Hong Kong 一栏。
- 网页能打开但视频播不了：视频多半走了别的域名，把它加进域名清单。
- 以前用过的临时脚本 `hk-relay-test.sh` 可以删了（改用户时配置会重新生成，它加的东西会被这个功能替代）。

### 每人固定的 AI 出口（v1.5.4 新增）

朋友偶尔用 ChatGPT / Claude / Gemini，想让**每个人的 AI 固定从各自的 IP 出去**、而且不会跳。
大家照旧连本机节点，**客户端不用改**；只有 AI 域名按登录的用户名送到他自己的出口，Netflix 等其它流量不变。
面板里「AI 出口（每人固定 IP）」那块可以添加出口、分配、解锁修改、确认新 IP。命令行：

```bash
bash user.sh ai add la local 洛杉矶                       # 本机主 IP 当一个出口
bash user.sh ai add sg 'vless://……' "Lightsail 新加坡"     # 另一台 JoeVPN 机器（它 links.txt 第一条）
bash user.sh ai add ip2 1.2.3.5 "洛杉矶第二个IP"           # 本机额外 IPv4（先挂到网卡上）
bash user.sh ai set alice la                             # 分配，分配后锁定
bash user.sh ai set alice sg --force                     # 改已锁定的人，要 --force
bash user.sh ai check                                    # 经每个出口测一次 IP
bash user.sh ai accept sg                                # 出口 IP 变了、确认没问题后放行
bash user.sh ai                                          # 看全部
```

出口有三种：`local`（本机主 IP）、本机额外 IPv4、另一台 JoeVPN 机器的 Reality 链接（AI 从那台机器出去）。

**防 IP 跳动（锁定）**：

1. 分配过的人默认锁定。改出口或取消分配，命令行要加 `--force`，面板要输入他的名字确认。
2. **出口挂了不回退**：这个人的 AI 直接打不开，不会改从本机或别的 IP 出去。
3. 每个出口的实际 IP 在添加时测一次并记下。`joevpn-aicheck.timer` 每 15 分钟经出口再测一次；
   **IP 变了就暂停用这个出口的人的 AI**（直接拒绝），面板标红，你确认（`ai accept`）后才放行。
4. 有人在用的出口不能删。换地址（`ai replace`）要 `--force`：换的时候先暂停，新地址测到的 IP 和锁定的一样才自动恢复。
5. 设置存在 `ai.conf`（含出口机凭据，600 权限，不进 GitHub；`backup.sh` / `restore.sh` 会带上）。
   重跑 `install.sh`、加人删人都不会丢；删人时他的分配一起清掉。

其它说明：

- AI 出口和 `user.sh ip`（这个人全部流量的出口 IP）互不影响。
- 走 AI 出口的流量照样算进每个人的统计。用另一台机器当出口时，那台也会算一份。
- AI 域名的 QUIC 会被拒掉，客户端自动改用 TCP。默认域名：OpenAI / ChatGPT / Sora、Anthropic / Claude、
  Gemini / AI Studio，可用 `ai domains` 改。和落地机的域名重了，以 AI 出口为准。
- Gemini 在洛杉矶 IP 用不了：要用 Gemini 的人，分配到新加坡之类能用 Gemini 的出口。
- 规则按域名认（客户端发来的域名，或从 TLS 握手嗅探到的）。朋友用 JoeVPN 订阅的规则模式就没问题。
  只有极少数 App 自己解析 IP 再连的，那部分连接会走默认出口。
- 朋友的订阅里所有节点都指向本机，客户端怎么切节点（Reality / Hy2 / AnyTLS / AUTO）AI 出口都不变。
  **你自己**的 Clash 如果把 AI 分组设成在洛杉矶和新加坡之间自动切换（fallback / url-test），切换时 IP 会变；
  想固定，就把 AI 分组改成只选一个节点。
- **WebRTC / UDP 跟 AI 出口**（每人开关，默认开；`bash user.sh ai udp <名字> on|off`，面板每人那一行）：
  分配了出口的人，除 DNS（53）和 QUIC（443）以外的 UDP 也从他的 AI 出口出去。网页检测到的 WebRTC IP（STUN）
  和 AI 网站一致，ChatGPT 语音也从这个 IP 出去。YouTube（QUIC 443）和 Netflix（TCP）不受影响；代价是他的海外游戏、
  海外语音通话 App 也会绕这个出口。这些规则排在「解析 + 拒绝内网」后面，不会经出口碰到本机的 UDP 服务；
  出口暂停或不存在时这些 UDP 也直接拒绝。经另一台机器出去时 UDP 包在 Reality（TCP）里传（xudp），出口机防火墙不用多开端口。
- 测试入口只听 127.0.0.1（从 `AI_TEST_PORT_BASE=10820` 起，每个出口一个），外网和代理用户都连不到。

### 共享安全（v1.5.1 新增，默认全开）

给朋友用时，`config.conf` 里这三项建议保持 `1`（改完重跑 `bash install.sh`，订阅链接不变）：

| 开关 | 作用 |
|---|---|
| `BLOCK_PRIVATE=1` | 禁止通过代理连 VPS 本机（127.0.0.1）和内网地址。否则朋友能经代理碰到 SSH、订阅服务等只给本机用的端口（ufw 管不到回环）。域名先在服务器上解析再判断，指向 127.0.0.1 的域名也绕不过去 |
| `BLOCK_BT=1` | 嗅探并拦截 BT/P2P，防版权投诉导致商家停机。加密 BT 可能拦不全，还要靠约定 |
| `BLOCK_SMTP=1` | 拦 25 端口（服务器之间投递邮件，常被用来发垃圾邮件）。邮件 App、网页邮箱用 443/465/587/993，不受影响 |

规则对所有人生效（含机主）。`unlock-check.sh` 不受影响。

## 流媒体 DNS 解锁（v1.4 新增）

### 先判断要不要

装脚本**之前**在 VPS 上跑 `bash <(curl -L -s check.unlock.media)`：

- `Netflix: Yes (Region: XX)` → 原生 IP 已解锁，**不用买**，`UNLOCK_IP` 留空
- `Originals Only` / Disney+ `No` → 买付费 DNS 解锁（如 nfdns，先买月付）

### 开启

1. 在解锁商家后台把**这台 VPS 的公网 IPv4** 加进白名单
2. `nano config.conf`，填商家给的 DNS 服务器 IP：
   ```bash
   UNLOCK_IP="103.x.x.x"
   ```
   商家给了域名列表的话，按它改 `UNLOCK_DOMAINS`（默认已含 Netflix + Disney+）
3. `bash install.sh`（凭据复用，客户端不用重新导入）
4. 测试：
   ```bash
   bash unlock-check.sh        # 跨国平台：Netflix / Disney+ / YouTube…
   bash unlock-check.sh 2      # 再加香港平台（3=日本 1=台湾 66=全部）
   ```

> ⚠ 别直接用 `check.unlock.media` 验证解锁：它用的是 VPS 系统 DNS，测的是原生 IP，
> 不经过 sing-box 的解锁规则。`unlock-check.sh` 通过 sing-box 的本机测试端口
> （只听 127.0.0.1）跑同一个检测，结果才和客户端一致。

### 原理和注意事项

- 只有 `UNLOCK_DOMAINS` 里的域名交给解锁 DNS 解析，其余流量照旧。
  **视频流域名（`nflxvideo.net` 等）不要加**，否则视频会绕到解锁商服务器，限速。
- 一个配置同时管 Reality / Hy2 / AnyTLS 三个节点。
- 解锁 DNS 不通时，Netflix / Disney+ **会直接打不开**，不会退回原生 IP（免得你以为解锁了其实只能看自制剧）。
  商家出问题时临时关掉：`UNLOCK_IP=""` 后重跑 `install.sh`。
- **换 VPS / IP 变了**：商家后台的白名单要同步改。
- **客户端要把域名发给服务器**（规则模式 / fake-ip，Clash 默认就是）。如果有人能看、有人只能看自制剧，
  通常是那个人的客户端在本地解析了域名，或者走了 IPv6。
- Disney+ 最好用和解锁地区一致的账号订阅。

## 从 v1.4 升级到 v1.5

新旧目录名不同（`JoeVPN-v1.4-main` / `JoeVPN-v1.5-main`），不会互相覆盖。
用 `migrate.sh` 把旧的凭据和设置（含解锁设置）搬过来，**你自己的节点和订阅链接都不变**：

```bash
cd ~
curl -fsSL https://github.com/snakelin28/JoeVPN-v1.5/archive/refs/heads/main.tar.gz | tar xz && cd JoeVPN-v1.5-main
bash migrate.sh ~/JoeVPN-v1.4-main/config.conf     # Lightsail 前面加 sudo；旧目录名以实际为准
bash install.sh
bash user.sh add 朋友的名字                          # 然后一个个加朋友
```

从 v1.3 升级也一样，把路径换成 `~/JoeVPN-v1.3-main/config.conf`。

## 换 VPS（复用同一套节点，客户端只需换 IP / 重新扫码）

新机器上先下载、**先不装**：

```bash
curl -fsSL https://github.com/snakelin28/JoeVPN-v1.5/archive/refs/heads/main.tar.gz | tar xz && cd JoeVPN-v1.5-main
nano config.conf      # 把密码管理器里存的那几行填回去
nano users.conf       # 有朋友的话：把 backup.sh 打印的「朋友的凭据」几行原样贴进来
bash install.sh
```

> 想换全新凭据：什么都不填直接装。
> 用了 DNS 解锁：记得把新 IP 加进商家白名单。

## ⚠ 仓库是公开的

- 仓库里的 `config.conf` 凭据字段**永远保持为空**，`UNLOCK_IP` 也留空；`users.conf` 不要上传。
- 服务器上跑完后的 `config.conf` 已写入凭据，**不要**从服务器往 GitHub 推任何东西。
- 改脚本只在本地干净副本里改，再上传到 GitHub。

## 目录

| 文件/目录 | 作用 |
|---|---|
| `install.sh` | 一键安装（编排全流程） |
| `user.sh` | 多用户管理：加 / 删 / 看链接 / 换凭据 / 指定出口 IP（v1.5）；停用 / 启用 / 到期（v1.5.2） |
| `panel.sh` / `panel.py` | 网页管理面板（v1.5.1） |
| `ssh-harden.sh` | 关掉 SSH 密码登录，只留密钥（v1.5.2） |
| `mac/` | Mac 上跑的 `setup.sh`：配密钥 + 生成「JoeVPN 面板」App（v1.5.2） |
| `stats.sh` | 按用户看流量（v1.5） |
| `unlock-check.sh` | 经过 sing-box 测流媒体解锁（v1.4） |
| `migrate.sh` | 把旧版 config.conf 的凭据/设置搬进新版（v1.4） |
| `update.sh` | 只升级 sing-box 内核 |
| `uninstall.sh` | 卸载 |
| `backup.sh` | 打包配置+证书+凭据 |
| `restore.sh` | 从备份恢复 |
| `config.conf` | 所有可配置参数 + 凭据 |
| `lib/` | 各功能模块（`unlock.sh` 为 v1.4 新增；`users.sh`、`traffic.sh` 为 v1.5 新增；`expire.sh` 为 v1.5.2 新增；`landing.sh` 为 v1.5.3 新增；`aiexit.sh` 为 v1.5.4 新增） |
| `landing.conf` | 落地机设置（`user.sh land set` 后生成，不进仓库） |
| `ai.conf` | 每人 AI 出口、锁定的 IP（`user.sh ai add` 后生成，不进仓库） |
| `users.conf` | 朋友的凭据（运行 `user.sh add` 后生成，不进仓库） |
| `templates/` | 服务端/客户端配置模板 |
| `clients/` | 生成的客户端配置输出（每人一个子目录） |

## AnyTLS 说明

- **不需要域名**：复用 Hysteria2 的那张自签证书，客户端跳过证书验证（订阅/链接里已自动设好）。
- **需要 sing-box ≥ 1.12**：脚本装的是最新版，满足。
- **不想要 AnyTLS**：`config.conf` 里 `ENABLE_ANYTLS=0`，重跑 `install.sh`。
- **客户端要够新**：小飞机、Clash Verge Rev、mihomo、sing-box 的较新版本才认 `anytls`。

## 内存自适应

| 档位 | 内存 | 处理 |
|---|---|---|
| small | <1GB (512MB) | QUIC/TCP 缓冲上限 16MB，自动建 2G swap，低 swappiness |
| medium | 1–2GB | 缓冲上限 25MB |
| large | 2GB+ | 缓冲上限 32MB |

## 重要提醒（脚本管不到的部分）

- **Lightsail**：控制台防火墙手动放行 `TCP 443` + `UDP 8443` + `TCP 8443` + `TCP 6060`；绑 **Static IP**。
- **Reality SNI**：默认 `www.cloudflare.com` 被用烂了，换成离 VPS 近、支持 TLS 1.3 + h2、不常见的网站。测试：
  ```bash
  openssl s_client -connect 域名:443 -tls1_3 -alpn h2 -servername 域名 </dev/null 2>&1 | grep -E 'TLSv1.3|ALPN|Verify return'
  ```
- Clash 端必须用新内核（Clash.Meta / mihomo / Verge Rev / Stash）才认 hysteria2 / reality / anytls。
- 备份文件含全部凭据，存密码管理器或加密盘，别放公开网盘/Gist。

## 自托管订阅服务

安装完自动在 `SUB_PORT`(默认 6060)起一个订阅服务，生成 YAML 订阅链接 + 终端二维码。

- 随机 32 位路径防扫描，链接形如 `http://IP:6060/<随机串>/JoeVPN.yaml`；v1.5 起每个用户一条，只能拿到自己的节点
- 同一路径下还有 base64 版 `http://IP:6060/<随机串>/sub.txt`，小飞机对 YAML 解析不全时改用这条
- 换 VPS / 公网 IP 变了，订阅链接会变，需重新导入
- 链接含凭据且走明文 HTTP，别外传；导入完建议 `systemctl stop joevpn-sub`

> 裸链接(links.txt)始终可本地导入，不依赖订阅服务。

## 更新日志

- **v1.5.4**：每人固定的 AI 出口（`user.sh ai`，面板「AI 出口（每人固定 IP）」卡片）：AI 域名按用户名送到各自的出口
  （本机主 IP / 本机额外 IPv4 / 另一台 JoeVPN 的 Reality），其它流量不变。防 IP 跳动的锁定：改分配要 `--force`
  或输入名字确认；出口挂了不回退；`joevpn-aicheck.timer` 每 15 分钟测出口 IP，变了就暂停用它的人，确认后放行；
  有人用的出口不能删，换地址先暂停、IP 一样才恢复；WebRTC / UDP 跟 AI 出口（`ai udp`，每人开关，默认开）；`backup.sh` / `restore.sh` 带上 `ai.conf`；`uninstall.sh` 清定时器。

- **v1.5.3**：落地机（`user.sh land`，面板「落地机」卡片）：指定域名经另一台 JoeVPN 的 Reality 节点出去，
  默认香港电视台清单；规则排在 resolve 前面（域名交给落地机解析）、拒落地域名的 QUIC；
  每用户一个落地出站带流量标记，统计不漏；`backup.sh` / `restore.sh` 带上 `landing.conf`。

- **v1.5.2**：按人停用 / 启用（`user.sh off|on`，停用的人不进 sing-box、订阅 404，凭据保留）；
  到期日（`user.sh expire`，`add` 也可带日期），`joevpn-expire.timer` 每小时自动停用过期的人；
  改用户时不再自动打开 / 设开机自启订阅服务（`setup_subscription keep`）；`user.sh` 改动加 flock 串行；
  面板加状态 / 到期列、停用启用按钮、到期日设置、关闭面板按钮，修复 Referrer-Policy 导致的 bad origin；
  新增 `mac/setup.sh`（SSH 密钥 + 钥匙串 + 「JoeVPN 面板」App）和 `ssh-harden.sh`（关密码登录，可 undo）。
  面板顶栏的 6060 开关：「关闭」同时取消开机自启（重启后不会自己开），「打开」只开这一次。

- **v1.5.1**：共享安全开关 `BLOCK_PRIVATE` / `BLOCK_BT` / `BLOCK_SMTP`（默认开）：sing-box 路由
  最前面加 sniff + 拒绝 bittorrent、拒绝 25 端口、先 resolve 再拒绝回环/内网地址；
  路由规则改成逐条用逗号拼接。新增网页管理面板 `panel.sh` / `panel.py`（只听 127.0.0.1，SSH 隧道访问）。

- **v1.5**：多用户。机主凭据仍在 `config.conf`（升级后链接不变），朋友用 `user.sh` 增删，
  每人独立的 Reality / Hy2 / AnyTLS 凭据和订阅链接；按用户统计流量（sing-box `routing_mark` +
  nftables 计数，5 分钟收集，按月存）；可按用户指定出口 IP（`inet4_bind_address`）；
  `backup.sh` / `restore.sh` / `migrate.sh` 带上 `users.conf` 和流量历史；依赖加 `nftables`。

- **v1.4**：新增流媒体 DNS 解锁（`UNLOCK_IP` / `UNLOCK_DOMAINS`，sing-box resolve 路由规则，
  三个节点通用）；新增 `unlock-check.sh`（经过 sing-box 本机测试端口跑解锁检测）和 `migrate.sh`
  （旧版配置迁移）；自动识别 AWS，非 AWS 不再打印 Lightsail 防火墙提醒；root 登录的机器
  提示不再带 sudo；README 去掉仓库名占位符；backup.sh 备份内容加入 SNI 和解锁设置。
- **v1.3**：新增 AnyTLS 节点（TCP 8443，复用自签证书）；订阅服务同时发布 base64 `sub.txt`。
- **v1.2**：Hysteria2 + VLESS Reality，自托管订阅 + 二维码。

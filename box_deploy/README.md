# ECR 微波功率源 — 机顶盒部署包

## 0. 已确认的硬件与目标

| 项目 | 值 | 来源 |
|---|---|---|
| 机顶盒版型 | 中国移动 九联 **UNT403A**（百视通语音版） | 机身标签，2026-11-26 已确认 |
| 机型编码 | 02-208-02-00 | 同上 |
| SoC | Amlogic S905L3A | UNT403A 社区实测 |
| 内存 / 存储 | 2 GB RAM / 8 GB eMMC（口述，待进系统 `free -h` 复核） | 用户提供 |
| 电源 | 12V—1A | 机身标签 |
| MAC | 54:72:5E:E5:F4:81 | 机身标签 |
| SN | 111018990466826 | 机身标签 |
| 基础系统 | Armbian（ophub/amlogic-s9xxx-armbian，bookworm，arm64） | — |
| USB 无线网卡 | RTL8188EU / RTL8188ETV / RTL8188EUS（同一驱动系列） | 用户提供 |
| 目标 | 局域网内 Mosquitto Broker + Node-RED + 数据持久化 + Web 面板，全部离线可用 | — |

## 1. 在线构建成品镜像（推荐，绕开本机无 chroot 的限制）

本机 Windows 没有 `losetup/qemu/chroot`，但 **GitHub Actions 就是一台现成的在线 Linux 构建机**（`ubuntu-22.04` runner，自带 sudo、gh CLI，可装 qemu/losetup），可以直接产出成品 `.img.gz` 并发布到 Releases，完全不用在本机装 Linux。

> **2026-11-27 实测核对**：`api.github.com` 与 `github.com` 均返回 200；ophub release tag `Armbian_bookworm_arm64_server_2026.11` 真实存在（472 个资产），其中 **`Armbian_26.11.0_amlogic_s905l3a-m401a_bookworm_6.18.63_server_2026.11.14.img.gz`**（UNT403A 专用镜像）确实在，构建脚本的「专用优先」选择逻辑能命中。**镜像源这一环已经通了。**

### 1.1 关键前提：工作流必须在「仓库根目录」

GitHub **只识别仓库根目录下的 `.github/workflows/*.yml`**，子目录里的工作流不会被 Actions 扫描到。为此准备了两个位置、内容一致的工作流，任选一种推送方式：

| 推送方式 | 生效的工作流 | 适合 |
|---|---|---|
| **A. 推整个项目**（工作区根 = 仓库根） | `.github/workflows/build.yml` | 想连固件源码、`项目主线.md` 一起入库 |
| **B. 只推 `box_deploy`**（它 = 仓库根） | `box_deploy/.github/workflows/build.yml` | 仓库更小、只放部署包 |

两份工作流的「应用构建参数」步骤会自动判断 `build_image.sh` 在根目录还是 `box_deploy/`，无需手改。根目录与 `box_deploy/` 各有一份 `.gitignore`，已排除 `out/`、`work/`、`*.img.gz`、`*.sha256`，避免把数 GB 镜像误提交。

### 1.2 步骤

1. **建仓库 + 推送**（以方式 A 为例；方式 B 把第一行 `cd` 换成 `cd box_deploy`）：
   ```bash
   cd C:/Users/lzdx/WorkBuddy/2026-11-26-10-41-30
   git init -b main
   git add .
   git commit -m "ECR gateway image build"
   git remote add origin https://github.com/<用户名>/<仓库名>.git
   git push -u origin main
   ```
   推送需要 GitHub 认证：最省事是用 **GitHub Desktop / VS Code 的 GitHub 登录**；命令行则先 `gh auth login`，或把 remote 换成带 **Personal Access Token** 的 URL（PAT 需 `repo` 权限）。**当前工作机不是 git 仓库、没有 gh CLI、也没有配置任何认证**，这一步必须在你这边完成——这也是"现在还不能直接开跑"的唯一卡点。
2. 仓库 **Settings → Actions → General → Workflow permissions** 选 **Read and write**（工作流要把镜像发布到 Releases；工作流内已声明 `permissions: contents: write`，但仓库默认权限建议一并打开）。
3. 打开 **Actions** 页 → 左侧选 **Build ECR Gateway Image** → 点 **Run workflow**；参数：内核版本（默认 `6.18.63`，有本板专用镜像）、是否带图形桌面、Release 标签（留空自动生成）。
4. 约 20–40 分钟（chroot 里用 qemu 模拟 arm64 装 Node-RED 偏慢，超时上限 180 分钟）后构建完成，到仓库 **Releases** 页下载 `ECR-Gateway-*.img.gz` 和 `ECR-Gateway-*.img.gz.sha256`。公开仓库 Actions 免费；私有仓库 Free 计划每月 2000 分钟，跑一次约 30 分钟也够。
5. 先 `sha256sum -c ECR-Gateway-*.img.gz.sha256` 校验，再用 balenaEtcher/Rufus 写 U 盘（两者都支持 `.gz` 自动解压），按 3.2/4.1 启动并 `armbian-install` 落 eMMC。

工作流做的事：装 `qemu-user-static` → 调 `build_image.sh`（下载 ophub 镜像、losetup 挂载、qemu chroot 预装全部软件、**压缩成 `.img.gz`**）→ 校验 sha256 → 用 `gh release create` 发布为 Release 资产。

**镜像选择已优化**：优先挑 ophub 的 **`s905l3a-m401a` 板型专用镜像**（出厂自带正确 DTB/U-Boot，最稳）；该内核没有专用版时自动回退通用 trunk 并由 `uEnv.txt` 手工钉死 DTB/U-Boot。实测资产已核对：`6.18.63` 有专用镜像，`6.18.64` 只有通用 trunk，故默认设为 `6.18.63`。

> 备选在线方案：ophub 官方仓库本身也提供 Actions 工作流（`Build armbian` / `Rebuild armbian`），但它只生成**通用 Armbian 基础镜像**，不含我们的 Mosquitto/Node-RED/采集面板/桌面定制。要一步到位得到"开箱即用"的网关镜像，用本仓库的工作流更合适。

## 1b. 当前交付到哪一步（请先看）

**本目录交付的是「可重复生成成品镜像的脚本包」，不是已经烧录好的 `.img.gz`。**

原因：当前 Windows 工作机没有 `losetup / qemu-aarch64-static / chroot`，WSL 被本机安全策略拦截，无法在这里挂载 ext4 镜像并预装 arm64 软件；即便强行下载 1 GB 基础镜像也无法完成定制与验证。

在有 **Ubuntu** 的机器上，把整个 `box_deploy` 目录拷过去，执行**一条命令**即可产出成品（自动装依赖、注册 arm64 binfmt、检查磁盘、完成全部构建）：

```bash
cd /path/to/box_deploy
sudo bash ubuntu_build.sh
```

等价的手动方式（已自行装好 `qemu-user-static binfmt-support curl python3` 时）：

```bash
sudo bash build_image.sh
```

产物在 `out/ECR-Gateway-<内核>-<日期>.img.gz`，附带 `.img.gz.sha256`（构建脚本会自动 `gzip -6` 压缩，裸 `.img` 4–8GB 放不进 GitHub Release，也不便于本地保存）。这个镜像里已经预装好全部环境和软件，用 balenaEtcher/Rufus 写盘（自动解压）启动机顶盒后只需执行 `armbian-install` 落 eMMC 一次。建议使用 Ubuntu 22.04/24.04，磁盘可用空间 ≥ 12GB，构建过程需联网访问 GitHub（镜像约 1GB）。

如果希望「不重新做镜像、在现有 Armbian 上直接配置」，也可以把 `provision_inside.sh` 里对应段落拷到盒子上手动执行，效果相同。

## 2. 目录结构

```
box_deploy/
├── config.env              可变配置（IP末位 / MQTT / 内核版本 / DTB；WiFi留空现场配）
├── ubuntu_build.sh         ★Ubuntu 一条命令构建（装依赖+检查+调 build_image.sh）
├── build_image.sh          宿主机：下载+挂载+chroot+压缩产出 .img.gz
├── provision_inside.sh     chroot 内：安装配置全部软件
├── firstboot.sh            盒子上首次启动执行一次
├── files/
│   ├── mosquitto.conf      Broker：1883 认证 / 1884 本地免认证
│   ├── flow.json           ★Node-RED 数据处理中心：清洗/去重/换算/标记 + 规整输出
│   ├── settings.js         Node-RED 配置：固定加载 flows.json / 1880 编辑器（免密）
│   ├── nodered.service.d-limit.conf  Node-RED 内存上限(128MB)+异常自动重启
│   │   └─ 主单元 /etc/systemd/system/nodered.service 由 provision_inside.sh 动态生成
│   │      （npm install -g node-red 不会自带 systemd unit，必须自己写，否则 Node-RED 不开机启动）
│   ├── ecr_collector.py    MQTT→SQLite + 本地 Web 面板（无 CDN、只读）
│   ├── ecr-collector.service
│   ├── rtl8188eu_install.sh  RTL8188EU/ETV 驱动安装（三级兜底）
│   ├── ecr_field_setup.sh  ★现场配置：有线/无线 + 自动设「网段.132」
│   ├── ecr_netwatch.sh     ★开机/周期网络自检（有网跳过，无网本机提示）
│   ├── ecr_netwatch.service / .timer  自检的 systemd 单元
│   ├── ecr-kiosk.desktop   ★桌面自启：全屏打开本地监控面板
│   ├── ecr-open-dashboard 面板启动器（Chromium kiosk 全屏打开 8080，独立 profile）
│   ├── ecr-open-editor     ★维护入口：关 kiosk、普通窗口打开 1880 Node-RED 编辑器
│   ├── ecr-editor.desktop  ★桌面图标「ECR 高级设置（Node-RED）」
│   ├── ecr-dashboard.desktop  ★桌面图标「ECR 监控面板」（维护后恢复大屏）
│   ├── ecr-desktop-setup.desktop / ecr-desktop-setup  ★桌面配网图标（鼠标可用）
│   └── verify.sh           部署后自检
└── README.md
```

## 3. 部署步骤

### 3.1 生成镜像（Linux 宿主机）

```bash
cd box_deploy
# IP 与 WiFi 均现场自适应，构建时无需填；只在需要时改 ARMBIAN_KERNEL / 账号
sudo bash build_image.sh
```

> **注意**：IP 和 WiFi 不在构建时写死。机顶盒末位固定 `132`、前三段随现场 WiFi 网段；WiFi SSID/密码现场才知道。两者都靠现场脚本 `ecr_field_setup` 配置（见 3.4）。

脚本会自动：
1. 从 ophub GitHub release 按 tag + 内核版本挑选 `bookworm_arm64` 镜像并下载；
2. `losetup` 挂载 p2(rootfs) 与 p1(BOOT)；
3. 用 `qemu-aarch64-static` chroot，安装 Mosquitto / Node-RED / paho-mqtt / chrony / NetworkManager / 驱动工具；
4. 注入 flow、Web 面板、systemd 服务、首启动脚本、root 密码；
5. 卸载、压缩并输出 `.img.gz` + sha256。

### 3.2 写盘与启动

1. 用 balenaEtcher / Rufus 把 `.img.gz` 写入 USB 2.0 U 盘（两者会自动解压 `.gz`；社区反馈部分 USB 3.0 盘兼容性差）。
2. U 盘插靠近电源的 USB 口，接 **HDMI 显示器 + USB 键鼠**，再接网线或插 RTL8188EU 无线网卡，上电。默认预装图形桌面，开机自动登录并全屏打开本地监控面板（见 3.6）。
3. 首次启动会自动跑 `ecr-firstboot.sh`：设主机名、装 RTL8188EU 驱动、启动服务，并启用 `ecr-netwatch.timer`。WiFi 未预填时无需手动配网——开机 30 秒后网络自检会自动接管（见 3.4）。日志在 `/var/log/ecr/firstboot.log`。
4. 确认服务都正常后，执行 `armbian-install -m yes -a no -d meson-g12a-s905l3a-m401a` 写入 eMMC（选 ext4）。写完后即可拔 U 盘从 eMMC 启动。
5. **现场配置网络**：见 3.4。
6. 自检：`bash /root/ecr-provision/files/verify.sh`。

### 3.4 现场配置网络（上电自检 + 本机键鼠配网）

机顶盒是完整 Linux 系统，配网方式是**接 HDMI 显示器 + USB 键鼠在本机操作**，不是开热点让手机配网（用户 2026-11-26 明确取消热点方案）。镜像里没有 hostapd/dnsmasq，也没有 192.168.4.1 配网页。

**每次上电自动检测**（`ecr-netwatch.timer`：开机 30 秒一次，之后每 5 分钟一次）：

1. **有网**（`eth0` 或 `wlan0` 任一有 IPv4 且链路 UP）→ 清除提示、直接退出，不做任何配置。MQTT 走同网段二层直连，网关/公网通不通不影响采集；
2. **无网但有存档**（`/var/lib/ecr/site.conf`）→ 自动尝试存档 WiFi 重连（有线口先尝试恢复 DHCP）；成功后把 IP 校正为「网段.132」，重启 Mosquitto / chrony / 采集服务；
3. **无网且无存档或重连失败** → **不开热点**，而是在 **HDMI 控制台**打印提示，并写 `/var/lib/ecr/net_alert`；桌面上的 Chromium 面板（或本机浏览器打开 `http://127.0.0.1:8080/`）会在页面顶部看到醒目红条提示。现场人员可**双击桌面上的「ECR 网络配网」图标用鼠标操作**，或按提示用键盘执行下面的命令。

日志：`/var/log/ecr/netwatch.log`。

**本机配网命令**（HDMI 终端里执行）：

```bash
sudo ecr_field_setup                       # 交互：自动选接口，无线时扫描 WiFi 并输入密码
sudo ecr_field_setup "现场SSID" "现场密码"   # 免交互：指定 WiFi
sudo ecr_field_setup --wired               # 有线 eth0：DHCP 探网段后设静态 132
```

脚本会：

1. 自动选接口（有 wlan0 用无线，否则用 eth0）；无线时扫描 WiFi 并提示输入 SSID/密码；
2. 先用 DHCP 连接，读取分配到的**网段、网关、DNS**；
3. 把连接切成静态 **「网段.132」**（末位固定 132，由 `BOX_IP_LAST_OCTET` 控制）；
4. 保存配置到 `/var/lib/ecr/site.conf`，清除无网提示，更新 NTP 放行网段，重启各服务。

执行后终端会打印最终 IP（如 `192.168.5.132`）。现场只配一次，掉电后 NetworkManager 自动重连。换网络时重跑即可。

**两端如何自动对齐**：ESP32 在屏幕上触屏配网连**同一个 WiFi**，拿到自身 IP（如 `192.168.5.87`）后，用前三段 + 132 自动推出 broker 地址（`192.168.5.132`），无需人工填 IP。若现场机顶盒末位不是 132，改 ESP32 的 `BROKER_LAST_OCTET` 或填 `MQTT_BROKER_OVERRIDE` 完整 IP。

**前提**：WiFi 不能开启「AP/客户端隔离」，否则 ESP32 与机顶盒虽然同网段也互通不了。

### 3.5 访问

设机顶盒最终 IP 为 `<BOX_IP>`（形如 `192.168.x.132`）：

| 服务 | 地址 | 说明 |
|---|---|---|
| MQTT Broker | `<BOX_IP>:1883` | 账号 `lab` / 密码 `lab`，ESP32 用 |
| Web 面板 | `http://<BOX_IP>:8080/` | 纯本地页面，无外网依赖 |
| Node-RED | `http://<BOX_IP>:1880/` | ★交接单固定架构的数据处理中心：清洗/去重/换算/标记，规整后输出给采集服务，可进后台改逻辑 |
| CSV 导出 | `http://<BOX_IP>:8080/api/export.csv` | 全部历史数据 |
| NTP | `<BOX_IP>:123` | 允许现场网段同步 |

#### 3.5.1 显示屏上的页面能不能用鼠标「编辑调整」？——不能，这是设计如此

- **8080 监控大屏是纯只读的**：服务端 `ecr_collector.py` 只实现了 `do_GET`（`/`、`/api/latest`、`/api/history`、`/api/sessions`、`/api/export.csv`），没有任何写接口；页面里没有输入框、按钮、拖拽或可编辑区域。鼠标能做的只有滚动「开机时长统计」表格、看曲线和仪表。之前所有布局/图例/颜色/闪烁/居中调整，都是改 `ecr_collector.py` 里的 `HTML` 常量后 `systemctl restart ecr-collector` 生效的，**不是**在页面上拖出来的。
- **要改「数据逻辑」走 1880**：Node-RED 编辑器里可以改 `nr_process` 函数节点——脏数据过滤、按 ts 去重、量程钳位（OPD/RPD 0–200W、Vct 0–3.3V、电流 0–50A）、反射功率 > 20W 的 `rpd_warn`、温度 ≥ 35℃ 的 `running`、CSV 字段与 Topic，改完点 Deploy 立即生效，无需重启服务。交接单要求的「鼠标可进后台改逻辑」指的就是这里。
- **要改「页面长相」只能改源码**：版式、颜色、5 秒刷新、10 小时 X 轴、7 天保留都在 `ecr_collector.py`；开机判据阈值也可用环境变量 `ECR_BOOT_TEMP_C` / `ECR_SESSION_STALE_SEC` 覆盖（改 `/etc/systemd/system/ecr-collector.service` 的 `Environment=` 后 `daemon-reload` + restart）。
- **本机怎么进 1880**：kiosk 全屏没有地址栏，所以桌面专门放了「ECR 高级设置（Node-RED）」图标，见 3.6 第 4 点。也可从局域网另一台电脑/手机直接开 `http://<BOX_IP>:1880/`。
- **改坏了怎么恢复**：预置流程的原始备份在 `/root/ecr-provision/files/flow.json`，执行 `sudo cp /root/ecr-provision/files/flow.json /root/.node-red/flows.json && sudo systemctl restart nodered` 即可回到出厂清洗逻辑。
- **安全提示**：`settings.js` 未启用 `adminAuth`，1880 编辑器对局域网免密开放（便于现场用鼠标直接改）。若盒子接入不受信任的网络，请按 `settings.js` 里的注释自行加账号密码。

### 3.6 HDMI 图形桌面（鼠标 + 显示器本机看数据）

`config.env` 中 `ENABLE_DESKTOP=yes`（默认）时，镜像预装 **XFCE + Chromium + NetworkManager 小程序 + 中文字体**，行为如下：

1. 上电后自动以 `ecr` 用户登录图形桌面（无需输密码）；
2. 桌面启动后自动用 Chromium **全屏 kiosk** 打开 `http://127.0.0.1:8080/`，直接显示 ESP32 发来的 Vct/OPD/RPD/电流/温度/报警和功率曲线；
3. 桌面有 **「ECR 网络配网」图标**，双击即可用鼠标选「无线 WiFi」或「有线网络」，脚本自动扫描 WiFi / 探测网段并把 IP 设为 `网段.132`；
4. **维护入口（新增）**：kiosk 全屏没有地址栏，`Ctrl+L`/`F11` 被拦截，本机鼠标无法直接输入 1880。双击桌面 **「ECR 高级设置（Node-RED）」** 图标会先关掉 kiosk 大屏、再以普通窗口打开 `http://127.0.0.1:1880/` 编辑器，可用鼠标改流程并 Deploy；维护完双击 **「ECR 监控面板」** 图标恢复全屏大屏。两个 Chromium 用独立 `--user-data-dir`，且不会同时常驻（2GB 内存不宜跑两个浏览器）。键盘方式：`Alt+Tab` 切回桌面、`Ctrl+Alt+T` 开终端、或在终端执行 `ecr-open-editor`；
5. **无网也能看到面板**：面板服务跑在本机 127.0.0.1，不依赖公网；无网时页面顶部显示红条配网提示；
6. 如果不需要图形界面（更省内存），把 `ENABLE_DESKTOP=no` 后重新生成镜像：HDMI 只出命令行，用键盘执行 `sudo ecr_field_setup` 配网，监控网页改用局域网内手机/电脑访问 `http://<BOX_IP>:8080/`。

**2GB 内存负载核算（接屏显示实时数据是否可行）**：可行但余量偏紧。估算占用——系统底座约 350MB、Mosquitto 20MB、Node-RED 200MB、采集+SQLite 70MB、XFCE 桌面 350MB、Chromium 全屏约 600MB，**合计约 1.6GB，剩约 450MB 余量**。已做的减负措施：

1. Chromium 加 `--js-flags=--max-old-space-size=192`、`--renderer-process-limit=2`、720p 窗口等参数，抑制内存膨胀；
2. Web 面板刷新频率从 2 秒改为 **5 秒**（设备入库仍严格 2 秒，数据完整性不受影响，只是浏览器少重绘）；
3. 预装并启用 **zram**（lz4 压缩交换，512MB），内存吃紧时顶住峰值；
4. **Node-RED 保留**（交接单固定架构，不可删），但用 systemd drop-in 加 `NODE_OPTIONS=--max-old-space-size=128` + 异常自动重启，把堆锁在 128MB（RSS 约 150–180MB），防止长时间运行膨胀；
5. 移除未使用的 `python3-numpy`（采集服务不用它），减少常驻占用。

> 说明：曾评估过"删掉 Node-RED 省 200MB"，但交接单第 17 行明确写「固定架构，不许改动」且定义 Node-RED 为数据逻辑处理中心，**该方案已作废**。Node-RED 现在是数据必经之路（原始 telemetry → 清洗规整 → processed → 采集服务），不是可选的 CSV 备份角色。

若现场仍卡顿，按顺序处理：①桌面上关掉不用的程序；②把 `ecr_collector.py` 里 `setTimeout(load,5000)` 调到 8000；③设 `ENABLE_DESKTOP=no` 重建镜像走纯命令行（HDMI 无网页，改用局域网手机/电脑看面板）。**8GB eMMC 空间充足**（SQLite 保留 7 天约几十 MB），瓶颈只在内存。

## 4. 关键技术依据（已联网核对）

### 4.1 版型已确认：UNT403A → DTB 已锁定

机身标签（2026-11-26）：中国移动智能机顶盒，型号 **UNT403A**，广东九联科技，机型编码 02-208-02-00，百视通语音版。联网核对社区实测（恩山 `thread-8315848` 等）：**UNT403A 的 SoC 是 S905L3A，通用 DTB 用 `meson-g12a-s905l3a-m401a.dtb`，U-Boot 用 `u-boot-e900v22c.bin`**——两者已在 `config.env` 固定，`build_image.sh` 会把它们写进镜像 `/boot/uEnv.txt`，开机不再依赖多 DTB 自适应。

**写 eMMC 的关键参数**（在盒子上执行）：

```bash
armbian-install -m yes -a no -d meson-g12a-s905l3a-m401a
```

- `-m yes`：主线 U-Boot，解决 UNT403A 引导兼容问题；
- `-a no`：禁用 ampart，避免与原生分区表冲突（UNT403A 安装失败的常见原因）；
- 部分版本选设备型号 `306`、文件系统 `ext4`。

**进 Recovery / USB 启动的正确时序**：先断电 → 插好 U 盘 → 用牙签按住机身背面两个 USB 口之间的复位小孔 → 通电并保持约 10 秒后松开。通电前才按住不生效。你手上的晶晨 HDMI 短接器可替代牙签走线刷救砖路径。

首次启动若有线网卡拿不到地址，升级内核即可：`armbian-update -k 6.1.12 -u dev`。建议刷完先做一次 `armbian-ddbr` 备份。

参考：ophub releases `https://github.com/ophub/amlogic-s9xxx-armbian/releases`；恩山 UNT403A 刷机帖 `https://www.right.com.cn/forum/thread-8315848.htm`。

### 4.2 RTL8188EU / ETV 驱动

- USB ID 常见 `0bda:0179`（RTL8188ETV）。
- 内核支持：3.12–5.14 用 staging `rtl8188eu`；5.15–6.2 用 staging `r8188eu`；**6.3 起主线 `rtl8xxxu` 接管**；6.10+ 仍在 `rtl8xxxu`。
- 因此镜像选 6.18.x 内核时，优先 `modprobe rtl8xxxu`；不稳定时脚本自动回退到 `lwfinger/rtl8xxxu`（DKMS）或 `lwfinger/rtl8188eu`。

参考：`https://linux-hardware.ru/?id=usb:0bda-0179`、`https://github.com/lwfinger/rtl8xxxu`。

### 4.3 与交接单的对应

| 交接单要求 | 本包实现 |
|---|---|
| 本地 MQTT Broker | Mosquitto 1883，账号 lab/lab |
| 固定技术架构（不许改动） | ✓ ESP32 → MQTT → **Node-RED 数据处理中心** → Web 面板，Node-RED 在链路中间负责清洗/去重/换算/标记/状态判断 |
| Web 可视化 | 本地 8080 **只读**大屏（HDMI 全屏）+ 1880 Node-RED 编辑器可改数据处理逻辑（桌面「ECR 高级设置」图标进入） |
| 信息存储 | Node-RED 写 CSV + 采集服务写 SQLite（7 天），都在机顶盒本地 |
| 纯局域网 | Web 页面无 CDN，NTP 可切本机，全部离线可用 |
| 设备名 | ESP32 JSON 中 `ECR 微波功率源` |
| 上下线识别 | LWT `online`/`offline` → Node-RED 判断规整 → 采集服务入库 |
| 配网方式 | 上电自检 + 存档重连；失败时 HDMI 控制台与本地网页提示，USB 键鼠执行 `ecr_field_setup`（有线 `--wired`）或双击桌面配网图标。**不开热点，无需手机** |
| 本机显示 | 可选 XFCE 图形桌面（`ENABLE_DESKTOP`），HDMI 全屏显示 8080 监控面板，鼠标可操作网络 |

## 5. 风险与待确认

1. ~~盒子具体型号未知~~ —— **已解决**：机身标签确认 UNT403A，DTB/U-Boot 已固定（见 4.1）。仅剩内存容量 2+8 待进系统复核（不影响 DTB）。
2. ~~静态 IP 冲突~~ —— **已改为现场自适应**：`ecr_field_setup` 先 DHCP 拿网段再设末位 132，并会 ping 预检冲突。
3. ~~上行 WiFi 密码未知~~ —— **已解决**：`config.env` 不再写死；机顶盒上电自动检测，无网时在 HDMI 控制台和本地网页提示用 USB 键鼠执行 `sudo ecr_field_setup`（有线加 `--wired`）；不开热点；ESP32 侧沿用触屏配网。
4. **网段.132 已被占用**——若现场该地址被别的设备占用，脚本会 ping 告警；改 `BOX_IP_LAST_OCTET` 后重跑，并同步改 ESP32 的 `BROKER_LAST_OCTET`。
5. **AP 隔离**——现场 WiFi 若开启客户端隔离，两端同网段也无法互通，需关闭。
6. **RTL8188EU 实测**——脚本有三级驱动兜底，但真实信号强度/稳定性只能在盒子上验证。
7. **镜像未在本机生成验证**——脚本经本地 shell 语法检查，实际 chroot 定制必须在 Linux 环境跑一次。
8. **图形桌面资源占用**——默认 `ENABLE_DESKTOP=yes` 会装 XFCE + Chromium，2GB 内存余量偏紧；若现场卡顿可设 `no` 重建镜像走纯命令行。
9. **Node-RED 启动单元已补齐（v3.7 修复）**——`npm install -g node-red` 不自带 systemd unit；早期版本只在 `/lib/systemd/system/nodered.service` 存在时才 enable，纯净 Armbian server 镜像里该文件不存在，会导致 Node-RED 不开机启动、无人发布 `processed`、8080 面板永远无数据。现由 `provision_inside.sh` **无条件生成** `/etc/systemd/system/nodered.service` 并 enable。上电后务必跑 `verify.sh`，确认 `nodered` 为 `active`、1880 返回 200、`ecr/microwave/processed` 能收到消息。
10. **1880 编辑器免密**——见 3.5.1，局域网内任意设备可部署流程；接入不可信网络前请按 `settings.js` 注释启用 `adminAuth`。
11. **端口为固定约定**——8080/1880/1883/1884 在各文件默认值已一致；若改 `config.env` 端口，必须同步改 `ecr-collector.service`、`settings.js`、`mosquitto.conf`、`flow.json`、`ecr_collector.py` 与 ESP32，只改一处会造成链路断裂。
12. **状态离线兜底较弱**——Node-RED 的「3 分钟无遥测判离线」只在收到 `status` 消息时触发；若设备彻底掉线且 LWT 未发出，面板可能停留在「在线」。需要更强兜底可在 flow 里加 `inject` 定时节点，当前按交接单固定架构未改动。
13. **在线构建的两个已修坑（v3.10）**——① 基础镜像内 `/dev/null` 等设备节点在打包后可能退化成普通文件，导致 `apt-key` 报 `cannot create /dev/null: Permission denied`、gpgv 不可用、`apt-get update` 拿不到新索引，进而 Debian security 上的 `chromium` 旧版本 deb 返回 404、图形桌面静默安装失败；`build_image.sh` 现在 chroot 前用 `mknod` 重建关键字符设备并挂载 proc/sysfs/devpts。② 早期 `provision_inside.sh` 桌面安装失败只打印警告继续，还会把 `default.target` 指向没有装上的 lightdm，出现「构建 success、HDMI 却无画面」；现在桌面安装为**硬失败**（刷新索引 + `--fix-missing` 重试，两次失败即回滚 `multi-user.target` 并退出），且 `build_image.sh` 有「4.5 镜像内容自检」逐文件核验 Node-RED unit / 采集服务 / flow / Mosquitto / Chromium / lightdm / graphical.target / 编辑器入口，缺任一项构建直接失败。历史镜像 `ECR-Gateway-6.18.63-20261127.img.gz`（v3.9）即因该问题**不可用于交付**，仅作构建链验证基线。
14. **在线构建机不要依赖 loop 分区节点**——GitHub Actions runner 上 `losetup -fP --show` 偶发扫描不出 `p1/p2`，表现为 `mount(2) system call failed: No such file or directory`（第三次在线构建即因此失败）。`build_image.sh` 现用 `sfdisk --json` 读分区起始扇区，按偏移以 `losetup -o` / `mount -o loop,offset=` 挂载，与 runner 的 loop 分区扫描行为无关。

## 6. 建议的下一步

1. 在 Ubuntu 机器上跑 `sudo bash ubuntu_build.sh`（已自行装依赖时可只跑 `sudo bash build_image.sh`）；
2. 把生成的 `.img.gz` 用 U 盘启动，按 4.1 的时序进 Recovery，执行带参数的 `armbian-install` 落 eMMC；
3. 上电后自动检测网络：有网直接跑；无网时在 HDMI 控制台和 8080 网页提示，接显示器+键盘执行 `sudo ecr_field_setup`（有线用 `--wired`），不需要手机/热点；
4. ESP32 上电后在触屏配网里连**同一个 WiFi**（或现场配置页输入凭据），观察串口 `[MQTT] broker derived: ...` 确认推导正确；
5. 复核 `free -h`（内存 2+8）、`lsusb`（RTL8188EU）、`bash /root/ecr-provision/files/verify.sh`；重点看 `nodered` 是否 `active`、1880 是否返回 200、`processed` 是否有数据；
6. 用 HDMI + USB 鼠标双击桌面「ECR 高级设置（Node-RED）」，确认能进 1880 编辑器并 Deploy；再双击「ECR 监控面板」恢复全屏大屏；
7. 全部通过后，把 `.img.gz` 路径 / 大小 / SHA256 补进 `项目主线.md` 的定稿节点，才算真正完成。

# macOS 扩展屏发送端

配合 LOCachy `extdisplay` 接收器使用的 macOS 后台发送端。

## 安装与后台服务

从 `niuyuanzhao/locachy` Homebrew tap 安装。如需内核级虚拟 USB 键盘原装直通（完整支持长按 Command/Meta、跨设备修饰键组合、系统热键与安全密码框），推荐安装 `locachy-virtual-hid` Cask（会自动列管固定版本的 `karabiner-driverkit-virtualhiddevice` DriverKit 扩展、`locachy-macos-sender` Formula 以及 root 辅助守护进程 `locachy-hid-helper`）：

```sh
brew tap niuyuanzhao/locachy
brew install --cask locachy-virtual-hid
brew services start locachy-macos-sender
```

若仅需无驱动的用户态发送端（使用物理键码 1:1 直通的 `CGEventPost`）：

```sh
brew install niuyuanzhao/locachy/locachy-macos-sender
brew services start locachy-macos-sender
```

首次使用时：
- 在 **系统设置 → 隐私与安全性** 中为 `LOCachy Extended Display` 授予 **屏幕录制** 与 **辅助功能** 权限。
- 为使后续 `brew upgrade` 升级后继续保留上述授权，安装配方会使用位于 `$(brew --prefix)/var/locachy/` 的本地自签身份（`signing.keychain-db` 与权限 `0600` 的 `signing.pass`）重签已安装的 `.app`。每次 `post_install` 都复用同一张证书重签。若 `post_install` 输出 `warning:` 提示签名钥匙串问题（例如全新 Mac 尚无签名钥匙串），请在 Homebrew 之外运行一次以下命令初始化，然后执行 `brew reinstall niuyuanzhao/locachy/locachy-macos-sender`：
  ```sh
  sh "$(brew --prefix)/opt/locachy-macos-sender/share/locachy-macos-sender/build.sh" --sign \
    "$(brew --prefix)/bin/locachy-macos-sender" \
    "$(brew --prefix)/opt/locachy-macos-sender/LOCachy Extended Display.app" \
    "$(brew --prefix)/var/locachy" \
    "$(brew --prefix)/opt/locachy-macos-sender/libexec/locachy-hid-helper"
  ```
- 若安装了 `locachy-virtual-hid`，请在 **系统设置 → 登录项与扩展 → 驱动程序扩展**（或 **隐私与安全性**）中批准 **Karabiner-DriverKit-VirtualHIDDevice** 扩展。在批准生效前，键盘会自动无缝回退到物理键码 1:1 的 `CGEventPost` 模式。

安装配方会同时安装 Botan（3.13 或更新版本），用它的 C 接口完成输入配对码时的 SPAKE2+ 运算。

打开 `extdisplay` 后，Mac 后台服务会持续通过雷电／USB4 线缆（可直连，也可经集线器、扩展坞或菊花链）和局域网寻找接收端。通过局域网连接前，请在接收端开启局域网选项，再让 Mac 配对一次：输入配对码（见下文）、让接收端在线缆连接时记住这台 Mac，或者导入配对口令都可以。两端要在同一个 Wi‑Fi 或有线以太网上，能通过 IPv6 链路本地地址互通。如果 macOS 拒绝发现设备，请在 **系统设置 → 隐私与安全性 → 本地网络** 中允许此应用访问。

## 连接协议 v2

收发两端都须支持 `locachy-extdisplay-v2`，发送端不再兼容 v1。连接只使用 TLS 1.2 和 `ECDHE-PSK-CHACHA20-POLY1305`（`0xCCAC`），每次连接重新协商加密密钥，不使用证书。Mac 不复用旧的 TLS 会话，也不使用会话票据；LOCachy 接收端会另外检查是否复用了旧会话。画面和输入消息的格式不变。

Bonjour 的 TXT 记录改用 `pv=4`。发送端用随机值 `n` 和 `t0`–`t2` 中的校验值查找已保存的密钥，接收端不用广播固定的主机标识。已配对时，发送端每次连接都用已保存的密钥和新的随机数生成一个不同的连接标识。没有匹配的密钥时，发送端只在线缆上使用广播中的一次性 `code` 和 `locachy-session` 标识连接，不保存这个码。通过局域网发现设备时，发送端忽略 `code`，只有校验值与已保存的凭据相符才会连接。接收端开放配对期间，它在局域网上的广播还会带上 `pair=1` 和接收端名称；线缆上的广播从不带这两项。连接固定使用 Bonjour 解析出接收端的 Wi‑Fi 或以太网接口，不使用蜂窝网络、环回、VPN 接口或被 macOS 标为高费用的路径。

## 输入配对码与线缆记住

- **在局域网上输入配对码**：在接收端的设置界面按 **P**，屏幕上会显示一个 8 位数字配对码（形如 `1234 5678`），配对在两分钟内有效。Mac 会把这台接收端列为 **名称 (not verified)**：这个名称取自局域网广播，此时还没有经过任何认证。在连接窗口或菜单栏里该接收端的子菜单中选 **Pair with 名称…**，输入配对码，中间的空格可有可无。随后接收端会请那边的人确认这台 Mac 的名称；对方同意后，两端保存同一份凭据，Mac 之后就以已配对接收端的方式连接它。
  - 配对码本身不在网络上传输。Mac 和接收端通过一条普通 TCP 连接（连到接收端的局域网端口）运行 SPAKE2+（RFC 9383，算法组合 `P256-SHA256`，由 Botan 的 C 接口实现），并用广播中的随机值作盐。密钥推导（Argon2id）在后台进行，不卡界面。Mac 的名称和接收端的答复都用 ChaCha20-Poly1305 加密，密钥由双方算出的 SPAKE2+ 共享秘密派生。接收端授予的 16 字节密钥由它随机生成，与配对码无关。
  - Mac 可能显示的提示："The code did not match"（配对码不对，可以重输）、"名称 refused the pairing"（对方拒绝）、"The pairing window on the receiver closed"（接收端已结束配对）、"Another host is pairing; try again"（另一台电脑正在配对，请稍后再试）。每次尝试都由接收端计数，次数上限显示在接收端自己的屏幕上；接收端结束配对后，Mac 再试时会提示配对已结束。
  - Mac 用自己的电脑名称介绍自己（**系统设置 → 通用 → 共享**）。名称会转写成可打印的 ASCII 字符，最长 64 个字符；转写后什么都不剩时改用 `Mac`。
  - 命令行：`--pair-code -` 从标准输入读取 8 位配对码（在终端里会出现不回显的提示）。它会在局域网上找到唯一一个开放配对的接收端，完成配对并保存凭据；加上 `--interface 接口名` 可只在指定的 Wi‑Fi 或以太网接口上查找：
    ```sh
    locachy-macos-sender --pair-code -
    ```
  - 配对前，Mac 会检查已加载的 Botan 是否提供 Botan 3.13 的 SPAKE2+ 接口；不提供时不会配对，而是提示当前安装的版本。
- **线缆连接时记住这台 Mac**：一台尚未配对的 Mac 用接收端的一次性会话码通过线缆连上后，接收端那边的人可以选择记住它（倒计时期间按 **R**）。Mac 会回传自己的名称；对方同意后，Mac 保存收到的凭据，并显示 "Remembered by 名称"。当前这条线缆连接照常进行；以后无论走线缆还是局域网，都用保存的凭据连接。这条线缆连接持续期间，Mac 不会再经局域网向同一台接收端另开连接。
- **删除凭据会断开现有连接**：删除某台接收端的凭据（**Forget** 按钮或 `--forget-peer`）时，用这份凭据建立的所有连接都会断开，线缆和局域网上的都包括在内。

## 多屏并行会话与持久配对

- **线缆优先**：连接窗口和菜单对每个已配对的接收端只显示一项，并标注 **cable**（线缆）、**wired network**（有线网络）或 **wireless network**（无线网络）。同一接收端在线缆上出现时，Mac 会建立线缆连接，由接收端结束旧的网络连接。正在使用的虚拟屏会短暂断开后重建；面板不变时沿用同一个持久显示器标识。拔掉线缆后，如果仍能在局域网上找到该接收端，Mac 可以改用网络重新连接。在局域网上，接收端在 Wi‑Fi 接口发出的广播带有 `w=1`：Mac 优先使用接收端的有线地址，有线地址出现时把已有的 Wi‑Fi 连接按同样方式转过去，只有找不到有线地址时才使用 Wi‑Fi。
- **多接收端同时在线**：在已有扩展屏串流时，雷电链路监听与 Bonjour 发现保持常开；新接入第二台、第三台 LOCachy 时会自动建立各自独立的虚拟显示器、采集通道与 VideoToolbox 硬件编码会话。为规避 macOS ScreenCaptureKit 在已有虚拟屏活跃时新增或重连虚拟屏导致的画面串流问题（`FB17797423`），接入新虚拟屏时会短暂暂停并同步重建当前所有虚拟显示器，再统一启动各路采集（期间保留现有 TLS 连接与编码器）。若两台主机经同一个 Hub／Dock 共用同一个 Mac 雷电口而 macOS ThunderboltIP 只向其中一个对端发包，请将第二台主机接到 Mac 另一个独立的雷电口。
- **在菜单栏选择显示哪台电脑**：接收端显示别的电脑或等待选择时，仍与 Mac 保持连接。菜单栏和连接窗口会逐台显示当前状态（"showing 名称" 表示正在显示哪台电脑，"waiting to be chosen" 表示等待选择）；在被选中之前，Mac 不采集画面，也不接收这台接收端的键鼠操作。展开相应接收端的菜单，点 **Show here** 可请求在这里显示这台 Mac。正在显示时，可点 **Disconnect this display** 停用这个扩展屏，不必拔线。Mac 会重新连上并等待，不会马上抢回屏幕。如果接收端切换到另一台电脑，菜单会提示切换结果；知道电脑名称时也会显示出来。
- **息屏跟随 Mac**：连着扩展屏不会让 Mac 自己的屏幕常亮。连接时会像插上显示器一样唤醒屏幕，之后照常按 Mac 的「锁定屏幕／电池与能源」息屏设置熄灭；从 LOCachy 接收端输入的键盘、指针和触摸操作，在 Mac 上算作用户活动。各扩展屏跟随 Mac 自己的屏幕：Mac 屏幕熄灭或锁定时，支持此功能的 LOCachy 接收端会关闭面板（旧版接收端保留最后一帧画面），连接保持，接收端的输入照常发到 Mac，在那边按键即可唤醒；Mac 屏幕回来后画面恢复。连着接收端时 Mac 不会因空闲进入系统睡眠，因此屏幕熄灭不会断开连接。
- **稳定的每设备虚拟显示器标识**：每个虚拟显示器按接收端的 `hostId`（无 `hostId` 时回退至 `host`、`model` 与面板尺寸）确定性推导非零 `serialNum`、`productID`（`0x4C00–0x4CFF`）以及显示名称（`LOCachy-<host>`；主机名未设置或为 `locachy` 时回退到机器型号或 `hostId` 短前缀），并在进程内避免冲突，使 macOS 独立记住每台 LOCachy 的排列位置、分辨率、HiDPI 缩放与色彩配置。
- **配对一次，之后直接连接（`peers.json`）**：接收端升级后，`~/Library/Application Support/LOCachy/peers.json` 中原有的配对凭据仍可使用（目录权限 `0700`、文件权限 `0600`，更新时整档替换）。为兼容已有记录，文件仍保留 `identity` 字段，但 TLS 握手不会发送它。导入或删除凭据后，发送端会用新的配对记录重新核对当前收到的广播。
  - 可在连接窗口点击 **Pair…** 粘贴 LOCachy 生成的配对口令，或通过命令行导入（命令行从标准输入读取口令，避免长期密钥出现在进程列表中）：
    ```sh
    printf '%s\n' 'locachy-pair://v1?host=<hostid>&id=<identity>&code=<CODE>&name=<label>' | locachy-macos-sender --pair-token -
    locachy-macos-sender --list-peers
    locachy-macos-sender --forget-peer <hostid>
    ```
  - 若某台已配对设备在 TLS 握手阶段拒绝旧凭据，该设备会立即停止自动重试并提示重新配对，不影响其它已连接屏幕。
- **多会话统一输入协调**：进程内通过唯一的 `InputCoordinator` 共享同一个 `VirtualKeyboardClient`（与 `locachy-hid-helper` 的单客户端槽位匹配），在所有活动会话间求按键与修饰键并集、共享指针位置与鼠标按键引用计数，并为每个会话分配独立的 Quartz 数位板设备 ID；任一屏幕断开或发送取消指令时，不会误放另一台设备上仍在按住的修饰键或拖拽状态。

## 显示几何与输入转发

接收端在已认证握手里上报面板物理像素尺寸（`pixelsWide × pixelsHigh`）、脱敏后的 `host`／`model` 机器标识、精确硬件视频解码能力（`hevc444`、`hevc420`、`h264` 或旧版 `hevc`）及输入能力（`touch`、`tablet`）。发送端据此为任意主流分辨率与纵横比自动推导 5 档 HiDPI 比例缩放及物理尺寸提示，在 **系统设置 → 显示器** 中提供“更大文字 ↔ 更多空间”缩略档位（高密度屏默认 `1:1` HiDPI，标准密度默认 `1:1` 原生），并按 `(host, model, pixelsWide × pixelsHigh)` 记入 `~/Library/Application Support/LOCachy/display-modes.json` 供重连自动恢复。处于 `1:1` 档位时零缩放直出；其余档位使用 Apple `MetalPerformanceShaders`（`MPSImageLanczosScale`，必要时回退至 CoreImage `CILanczosScaleTransform`）无黑边采样至面板物理像素，并自动按双方硬件能力优先级（`hevc444 → hevc → hevc420 → h264`）以 VideoToolbox 硬件编码输出。

接收端可以按自己的处理速度控制画面节奏，与 VNC 由接收端拉取画面的方式相同。若接收端在 hello 中带上 `"frameAck":true`，它每处理完一条视频消息（已显示或已丢弃）就回一条 `{"type":"frameShown"}`，发送端最多只让两条视频消息处于未确认状态（一条在传输或解码中，一条排队）。名额占满时只保留最新截取的一帧，关键帧请求随下一帧发出；输入、ping 等控制消息从不等待。确认数多于已发出的视频消息时，会话结束并给出这一原因。未声明 `frameAck` 的接收端仍按原有方式发送，只受编码器和网络发送队列限制。向声明了 `frameAck` 的接收端持续发送画面时，发送端最多每 10 秒为它记一行日志 `Receiver NAME: shown F fps, frame round trip avg A ms (max M), window full W%`（往返时间：从视频消息交给网络发送起，到收到对应的 `frameShown` 为止；名额占满比例：截取的画面中因名额占满而等待的比例），并在该接收端的状态一栏显示同样的数字；对未声明 `frameAck` 的接收端，只记一次说明无法提供往返时间。

键盘转发保留物理 1:1 evdev 扫描码，让 macOS 原生接管键盘布局、输入法与修饰键状态：
- 当 `locachy-hid-helper` 守护进程与 `Karabiner-DriverKit-VirtualHIDDevice` 驱动扩展就绪时，evdev 键码直接编码为标准 USB HID Keyboard／Consumer 报告注入虚拟 USB 键盘。`locachy-hid-helper` 通过内核 `audit_token`、当前控制台用户 UID、可执行文件路径和签名标识（`org.locachy.extdisplay.sender`）严格校验连接者身份，并在发送端断开或退出时立即发送全键释放与重置报告，避免任何修饰键卡死。
- 当驱动扩展未安装、尚未批准或协议版本不匹配时，自动回退到物理 evdev → macOS 硬件 `CGKeyCode` 的 1:1 `CGEventPost` 注入（仅对无物理扫描码映射的特殊符号回退逻辑 `keysym` 查表）。

LOCachy 的鼠标与触摸板可跨 Mac 的所有活动显示器自由移动；当接收端启用 `"touch"` 与 `"tablet"` 时，触摸屏多点手势（点按／拖拽／长按右键／双指滚动／捏合缩放）和主动手写笔数位屏事件（接近离开、笔／橡皮擦自动切换、压感、X/Y 倾斜角、悬停、笔身按键）均直接映射到扩展屏区域。显示会话结束时，Mac 会移除该虚拟屏，等接收端启动新的显示会话再重建。

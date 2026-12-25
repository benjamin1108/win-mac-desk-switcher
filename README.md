# win-mac-desk-switcher

这个项目用来在 Windows 和 Mac 之间自动切换鼠标、键盘和显示器。

## 三星 Odyssey G80SD（Mac 版 1.4.2）

Windows 接 DisplayPort，Mac mini 接 HDMI 2。两台电脑的键鼠信道保持原配置。打开「切到Windows」即可从 Mac 切去 Windows，Windows 端无需运行显示器切换程序。无需 BetterDisplay、SmartThings 或自动切换信号源+。

### 首次使用

1. 让 Mac 和显示器接入同一局域网。若 macOS 询问是否允许访问本地网络，请允许。Anynet+（HDMI-CEC）用于回到 Mac 时的备用通道。
2. 已配置过这台三星的 Mac 可以直接使用。全新安装时，从显示器「设置 → 所有设置 → 连接 → 网络 → 网络状态 → IP 设置」查看地址。执行以下命令，将示例地址换成自己的显示器地址。初始化和检查均不切换输入源或键鼠。

```zsh
/Applications/切到Windows.app/Contents/MacOS/launcher --setup-samsung 192.168.1.100
/Applications/切到Windows.app/Contents/MacOS/launcher --check
```

显示器标识、地址缓存和证书指纹保存在 `~/Library/Application Support/win-mac-desk-switcher/Samsung/`。应用使用固定的显示器身份，地址改变后通过 Bonjour 查找同一台设备。证书不匹配时停止。地址、授权信息和证书指纹均不写入安装包或仓库。

### 操作顺序

- **切到 Windows**。先检查键鼠，再通过本地加密连接读取显示器的输入源，向 Tizen 发出一次 `launch.extsource`。等 `get.extsources` 确认 DisplayPort 为当前输入后，才将键盘和鼠标切到 1 号信道。1.4.2 预检通过后并行发送 Bolt 键盘和蓝牙鼠标的切换指令。两者共用一个 Bolt 接收器时按顺序发送，以免同一接口上的指令互相干扰。若 Windows 从睡眠中恢复较慢，可设置环境变量 `INTER_DEVICE_DELAY=3` 恢复键盘先切、3 秒后再切鼠标。首次读取已在目标输入时跳过选源命令。仅切画面可以执行 `launcher --no-logi`，该命令会真实切屏。
- **失败处理**。联系不上显示器、找不到 DP 或未能核实当前输入时，不发键鼠切换指令。如果已请求切屏但确认超时，或切屏后键鼠切换报错，应用会请求恢复 HDMI 2。如果某个外设已切走，请用该设备的 Easy-Switch 键返回。选中 DP 不保证 Windows 正在输出画面。
- **回到 Mac**。在 Windows 上用「切到Mac.bat」或手动将 Bolt 键盘切回 2 号信道、蓝牙 MX Master 4 切回 3 号信道。Mac 上的一次性进程最多等待 12 小时，检测到鼠标回连且核实键盘在 2 号信道后，直接选择 HDMI 2。局域网回切未确认时再请求 HDMI-CEC 回切。该进程不读取按键，重启后失效。
- **实测范围**。这台 G80SD 上已实测单条命令切到 DP 和单条命令切回 HDMI 2，两个方向均独立回读成功，未操作键鼠。完整流程用替身测试，实机联动尚未验收。协议参考 [SamsungTV Smart 的 MobileBFF 实现](https://github.com/TheFab21/ha-samsungtv-smart/blob/84b924c8d7889756a03d94c7c58dfdc08d6e7832/custom_components/samsungtv_smart/api/mobilebff.py)。

### Windows 键鼠与局域网直切工具

Windows 端直接运行根目录 `切到Mac.exe`（或下方脚本）即可自动通过 WMI 识别 `Odyssey G80SD`，将 Bolt 键盘（`slot 3`）切到 2 号信道、鼠标（`slot 5`）切到 3 号信道，并通过 `scripts/samsung-tizen-remote.ps1` 连接局域网 Tizen WebSocket（端口 `8002`）直接发出 `launch.extsource` 切到 `HDMI2` 且实时回读确认（直切异常时自动回退发送 `KEY_HDMI` 模拟遥控按键），因此即使 Mac 端未启动回切守护也能独立完成切屏。显示器地址、设备标识与授权 `token` 保存在本机 `%LOCALAPPDATA%\WinMacSwitcher\samsung-tizen.json`（不写入仓库），路由器换 IP 时自动扫描网段寻址。

在仓库根目录运行 `python3 scripts/build-samsung-windows.py` 可生成 `dist/三星G80SD-Windows.zip`；Windows 上也可运行 `.\scripts\build-switch-to-mac-exe.ps1` 重新编译 `切到Mac.exe`。

Windows PowerShell 常用命令（不带 `-SamsungG80SD` 也会自动识别 G80SD；可选 `-IdleDP` 在确认单台 DP G80SD 且双设备离线后让显示输出待机；若鼠标配在 2 号信道可加 `-MouseTargetChannel 2`）：

```powershell
.\scripts\samsung-tizen-remote.ps1 -Discover -Status
.\scripts\switch-to-mac-now.ps1 -DryRun
.\scripts\switch-to-mac-now.ps1
```

LG ULTRAGEAR+ 保留 `input-alt 208`。三星的网络选源工具随 App 打包，构建需要支持 Swift 并发的 Xcode 命令行工具。脚本单独从源码运行时不会自动使用 App 内的工具。

重新构建时，若希望继续使用已获输入监控授权的原版键鼠程序，可用 `./scripts/build-macos-app.sh --logitech-app /Applications/切到Windows.app` 指向原版 1.2.0，或指向新版内的 `Contents/Helpers/Logitech.app`。输出目录应与原版分开。新版通过原版的检查和切换入口操作键鼠，原版内置的 LG 切屏命令会被跳过。HDMI-CEC 使用系统非公开接口，参考 [MacTV](https://github.com/pengchujin/MacTV) 的传输实现，附 [MIT 许可](docs/MacTV-LICENSE)。

## LG ULTRAGEAR+ 及历史配置

LG 配置下 Windows 用 DP1，Mac 用 Type-C。原接力流程参见[设备信息与操作步骤](docs/mac-handoff-2026-10-25.md)。

## Mac 版 1.2.0（2026-12-23）

在「应用程序」中打开「切到Windows」。默认先校验两台设备，然后把键盘切到 1 号信道，等待 3 秒再切鼠标，最后将 LG 显示器切到 DP1。蓝牙直连时，请在「系统设置 → 隐私与安全性 → 输入监控」中允许「切到Windows」。应用使用原生启动程序，系统会以应用名称显示权限。重新签名后可能需要再次确认。

本机只读检查确认 Alto Keys K98M 通过 Bolt 的 slot 2 连接，MX Master 4 通过蓝牙直连，均在 2 号信道。以前的鼠标 slot 3 离线时，程序会单独核验蓝牙鼠标。键鼠仍可同时使用 Bolt。1.2.0 已验证设备识别和模拟切换，未执行实机切换。

只读检查已安装的 App，在终端中执行下列命令。终端直接执行时 macOS 可能使用终端权限。要验证应用自身权限，请用下文第二条命令。

```zsh
/Applications/切到Windows.app/Contents/MacOS/launcher --check
open -n -W -g --stdout "$HOME/Library/Logs/win-mac-desk-switcher/check.log" --stderr "$HOME/Library/Logs/win-mac-desk-switcher/check-error.log" /Applications/切到Windows.app --args --check
```

## 原有 Bolt 配置（2026-10-25）

已通过 Windows 接收器查询和演练验证：键盘使用 slot 3，新鼠标 MX Master 4 使用 slot 5；旧鼠标 MX Master 3S 仍在 slot 4，本配置不再切换它。两台当前设备均位于物理 1 号信道，切到 Mac 时沿用物理 2 号信道。MX Master 4 的 CHANGE_HOST feature index 实测为 0x0E，由脚本动态查询，无须固定写入。

显示器识别为 LG ULTRAGEAR+，保留原有 Type-C 切换参数。自动监控启动后先等待全部配置设备同时在线，避免设备休眠或编号错误导致启动时误切屏。未启用登录自启动，也未执行真实切屏。

Mac 端也已完成只读实测和适配：通过 Bolt `046D:C548` 连接，HID++ 接口为 UsagePage `0xFF00` / Usage `0x0001`；键盘 Alto Keys K98M 在 **slot 2**，MX Master 4 在 **slot 3**，当前均为物理 2 号信道。键盘 CHANGE_HOST / HOSTS_INFO 为 `0x0A` / `0x0B`，鼠标为 `0x0E` / `0x0F`，每次运行动态查询。Mac 和 Windows 的配对表不同，不可互相覆盖。

Mac 1.1.1 版只使用已验证的 Bolt 配置，先读取两台设备名称并校验，再切到物理 1 号信道。设备不符、查询失败或明确的 HID 写入/协议错误会停止后续切换；默认顺序下不继续切屏。CHANGE_HOST 成功写入后可能因设备离开 Mac 而收不到回复，此时会注明实际切换待确认。已完成演练、协议/脚本回归测试和 App 构建；用户已确认键盘、MX Master 4、主显示器三项均正常切到 Windows。首次联调暴露 HID 回调内存生命周期问题，导致单键流程在键盘切走后中止；补执行鼠标与显示器后完成验收。已修复该崩溃并重装 1.1.1 版，AddressSanitizer 回归通过；最终修正版尚未再次完整实机切换。

## 目录结构

```text
win-mac-desk-switcher
├─ 一键切到Mac.bat        双击后立即切到 Mac
├─ 一键切到Windows.command 双击后立即切到 Windows
├─ 开始自动监控.bat       启动自动监控模式
├─ README.md              说明文档
├─ bin
│  └─ writeValueToDisplay.exe
├─ scripts
│  ├─ switch-to-mac-now.ps1
│  ├─ switch-to-windows-now.sh
│  ├─ switch-logitech-to-windows-macos.sh
│  ├─ monitor-switch-to-mac.ps1
│  ├─ logi-hidpp-probe.ps1
│  └─ install-at-logon.ps1
├─ tools
│  └─ hid-send.c
└─ logs                   运行后自动生成日志
```

## LG 上一键切到 Mac

双击：

```text
一键切到Mac.bat
```

它会按这个顺序执行：

1. 把 Logitech slot `3`、`5` 切到物理 2 号信道。
2. 运行 `bin\writeValueToDisplay.exe 0 0xD1 0xF4 0x50`。
3. 把显示器切到 Mac Type-C 输入。

日志位置：

```text
logs\switch-to-mac-now.log
```

## LG 上从 Mac 一键切到 Windows

Windows 连接在显示器的 DP1 口。Mac 端脚本默认使用 `m1ddc` 的 LG alternate DDC 命令切到 DP1：`input-alt 208`，也就是 `0xD0`。脚本会先把 Logitech 键盘和鼠标切到 Easy-Switch 1 号信道，再切显示器。显示器需要开启 DDC/CI：

```text
一键切到Windows.command
```

使用源码时需要 Apple Command Line Tools 和 `m1ddc`（原生 IOKit 工具无需 `hidapi`）；打包好的 App 已包含所需工具：

```zsh
brew install m1ddc
cc tools/hid-send-macos.c -framework IOKit -framework CoreFoundation -o bin/hid-send-macos
```

macOS 打开键盘 HID 设备时可能需要 Input Monitoring 权限。双击 `.command` 会由 Terminal 运行，所以需要到：

```text
System Settings → Privacy & Security → Input Monitoring
```

把 Terminal 打开。使用 Ghostty 或其他终端运行时，也需要给对应终端授权。

也可以先演练，不真正执行：

```zsh
./scripts/switch-to-windows-now.sh --dry-run
```

如果你的显示器 DP1 的 LG alt 值不是 `0xD0`，可以改用别的输入值：

```zsh
./scripts/switch-to-windows-now.sh --lg-alt-input 0xD0
```

也可以指定后端：

```zsh
./scripts/switch-to-windows-now.sh --backend m1ddc --method lg-alt --lg-alt-input 0xD0
./scripts/switch-to-windows-now.sh --backend betterdisplay --method lg-alt --lg-alt-input 0xD0
./scripts/switch-to-windows-now.sh --backend ddcctl --display 1 --input 15
```

`m1ddc` 的命令等价于：

```zsh
m1ddc display 1 set input-alt 208
```

BetterDisplay 的旧命令等价于：

```zsh
/Applications/BetterDisplay.app/Contents/MacOS/BetterDisplay set --ddcAlt=0xD0 --vcp=inputSelectAlt
```

日志位置：

```text
logs/switch-to-windows-now.log
```

### 打包成独立 Mac App

生成自包含 bundle：

```zsh
./scripts/build-macos-app.sh
```

输出位置：

```text
dist/切到Windows.app
```

bundle 会包含 app 专用的 IOKit 版 `hid-send`、`m1ddc` 和 Mac 侧切换脚本，不再依赖 Homebrew 的 `libhidapi` 动态库。打包脚本编译原生启动程序并对 App 做 ad-hoc 签名。第一次双击时如果系统没有弹出授权提示，可以到 `System Settings → Privacy & Security → Input Monitoring` 手动加入 `/Applications/切到Windows.app`。

### Logitech 键鼠反向切换

Mac 端分别为键盘和鼠标选择连接方式。先检查两台设备名称和功能，然后通过已核验的接口发送 HID++ `CHANGE_HOST`。

```text
Bolt receiver：VID/PID 046D:C548
HID++ 接口：UsagePage 0xFF00 / Usage 0x0001
键盘：macOS receiver device 2，Alto Keys K98M
鼠标：macOS receiver device 3，MX Master 4
蓝牙键盘：Alto Keys K98M，沿用 VID/PID 046D:B38E，本次未实测蓝牙键盘
蓝牙鼠标：MX Master 4，VID/PID 046D:B042，HID++ 0xFF43/0x0202，设备地址 0
目标：物理 1 号信道，即 Windows
```

只切 Logitech，不切屏幕：

```zsh
./scripts/switch-logitech-to-windows-macos.sh
```

只读检查已配置的两台设备，或扫描接收器配对槽位：

```zsh
./scripts/switch-logitech-to-windows-macos.sh --check
./scripts/switch-logitech-to-windows-macos.sh --probe-receiver
```

`--transport auto` 默认先检查各自的 Bolt 槽位，缺少的设备再尝试蓝牙直连。可用 `--transport receiver` 或 `--transport bluetooth` 强制单一连接方式。两种连接都动态查询名称、CHANGE_HOST 和 HOSTS_INFO。切换前再次核对设备名称，开始切换后不会改用其他接口重发。`--dry-run` 不查询硬件，自动模式只展示首选的 Bolt 计划。用 `--check` 查看当前实际连接。

MX Master 4 蓝牙接口的主用途为鼠标，HID++ 是同一设备上的另一组用途。实测 CHANGE_HOST 为 0x0E、HOSTS_INFO 为 0x0F。程序只接收匹配当前请求的回复，以免鼠标移动事件覆盖回复。

查看 macOS HID 设备：

```zsh
./bin/hid-send-macos --list
```

如果 Windows 不是 1 号信道，可以改目标信道：

```zsh
./scripts/switch-to-windows-now.sh --logi-channel 2
```

## 测试一键切换但不真正执行

```powershell
powershell.exe -NoProfile -ExecutionPolicy Bypass -File .\scripts\switch-to-mac-now.ps1 -DryRun
```

## LG 自动监控模式

双击：

```text
开始自动监控.bat
```

自动监控逻辑：

1. 监控 Logitech Bolt 接收器上的 HID++ slot `3` 和 `5`。
2. 当两个 slot 都离线超过 2 秒，认为鼠标和键盘都已经切走。
3. 自动运行显示器切换命令，把显示器切到 Mac Type-C。

日志位置：

```text
logs\monitor-switch-to-mac.log
```

## 安装登录后自动监控

确认自动监控没问题后再执行：

```powershell
powershell.exe -NoProfile -ExecutionPolicy Bypass -File .\scripts\install-at-logon.ps1
```

删除自动任务：

```powershell
Unregister-ScheduledTask -TaskName 'SwitchScreenToMacMonitor' -Confirm:$false
```

## 当前设备信息

Logitech Bolt 接收器：

```text
USB VID_046D PID_C548
```

当前监控和切换的 HID++ slot：

```text
3, 5
```

HID++ 使用从 0 开始的 host index，Logitech 按键上的物理信道是从 1 开始的。所以：

```text
物理 1 号信道 = host index 0
物理 2 号信道 = host index 1
物理 3 号信道 = host index 2
```

## 常用命令

查看 Logitech HID 设备：

```powershell
powershell.exe -NoProfile -ExecutionPolicy Bypass -File .\scripts\logi-hidpp-probe.ps1 -List
```

查看 slot 是否在线：

```powershell
powershell.exe -NoProfile -ExecutionPolicy Bypass -File .\scripts\logi-hidpp-probe.ps1 -Ping -Devices @(3, 5)
```

查看当前物理信道：

```powershell
powershell.exe -NoProfile -ExecutionPolicy Bypass -File .\scripts\logi-hidpp-probe.ps1 -HostsInfo -Devices @(3, 5)
```

手动切到别的 Logitech 信道，例如 3 号信道：

```powershell
powershell.exe -NoProfile -ExecutionPolicy Bypass -File .\scripts\switch-to-mac-now.ps1 -TargetChannel 3
```

## Mac 回归验证（不操作真实硬件）

```zsh
python3 tests/test_macos_switch.py
swiftc -parse-as-library -DTESTING tools/samsung-input.swift tests/samsung-input-tests.swift -o /tmp/samsung-input-tests
/tmp/samsung-input-tests
cc -fobjc-arc tests/samsung-cec-tests.m -framework Foundation -framework IOKit -o /tmp/samsung-cec-tests
/tmp/samsung-cec-tests
cc tests/hid-send-macos-tests.c -Wall -Wextra -Werror -fsanitize=address -g \
  -framework IOKit -framework CoreFoundation -o /tmp/hid-send-macos-tests
ASAN_OPTIONS=detect_stack_use_after_return=1 /tmp/hid-send-macos-tests
```

脚本测试替换 HID/DDC 工具，覆盖演练无发送、名称预检失败、键鼠切换失败时停止切屏、空格路径、Bolt 键盘搭配蓝牙鼠标及旧鼠标排除。原生协议测试使用模拟 IOKit，覆盖功能索引 0、设备名不符、写入失败、HID++ 1/2 错误和切换后的无回复。

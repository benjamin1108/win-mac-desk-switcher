"""Package the Samsung Windows launchers without including local logs or credentials."""
from pathlib import Path
import zipfile

repo = Path(__file__).resolve().parents[1]
output = repo / 'dist' / '三星G80SD-Windows.zip'
output.parent.mkdir(exist_ok=True)
readme="""三星 Odyssey G80SD 双机切换

先完整解压，在 Windows 上运行。保留 scripts 文件夹。无需安装程序或连接显示器 Wi-Fi。

首次使用
1. 用三星遥控器打开「设置 → 所有设置 → 连接 → 外部设备管理器」。开启「自动切换信号源+」和「Anynet+ (HDMI-CEC)」。
2. 在 Windows 双击「检查键鼠.bat」。该操作只读取罗技接收器。键盘在槽位 3，鼠标在槽位 5，两者应都显示主机信息及物理信道 1。若没有回复，先确认键鼠都连在 Windows 并唤醒两者。
3. Windows 的 DP 有信号，Mac mini 连接 HDMI 2。Windows 回 Mac 使用本包里的入口。旧版「切到Mac.exe」针对 LG，鼠标也会被送到原来的 2 号信道。

从 Windows 回 Mac
双击「切到Mac.bat」。Windows 将键盘送到 2 号信道，将蓝牙 MX Master 4 送到 3 号信道。Mac 端的「切到Windows」1.3.0 在上次从 Mac 切走后会等待一次鼠标回连，最多等待 12 小时。确认键盘也回到 Mac 后，Mac 会经 HDMI 线请求显示器选中 HDMI 2。首次使用、Mac 已重启或回切未生效时，请用遥控器选 HDMI 2。

从 Mac 去 Windows
在 Mac 打开「切到Windows」，等几秒后移动鼠标，使 Windows 输出画面。显示器只在检测到新信号时才可能自动选中 DP。如果 Windows 一直在输出，或画面没有改变，请用遥控器选 DisplayPort。

可选的 DP 待机
若 Windows 一直输出，下一次从 Windows 返回时，可改用「切到Mac并让DP待机.bat」。它只在检测到单台启用的 DP 显示器为 G80SD、且键鼠均已离开 Windows 时，额外请求 Windows 让显示输出待机。下次切回 Windows 后移动鼠标即可尝试唤醒 DP。此功能不修改电源计划，可能受 Windows 自动锁屏策略影响。若不希望显示输出待机，使用普通入口。

排查
本包未在 Windows 真机执行。若键鼠信道不对，可用各自的 Easy-Switch 键手动恢复。Windows 和 Mac 的接收器槽位不同。日志位于 logs 目录。
"""
def wintext(data):
    return data.replace('\r\n','\n').replace('\n','\r\n')
with zipfile.ZipFile(output,'w',zipfile.ZIP_DEFLATED) as z:
    for file in ['scripts/logi-hidpp-probe.ps1','scripts/samsung-tizen-remote.ps1','scripts/switch-to-mac-now.ps1']:
        z.writestr(file,wintext((repo/file).read_text(encoding='utf-8-sig')).encode('utf-8-sig'))
    z.writestr('使用说明.txt',wintext(readme).encode('utf-8-sig'))
    for entry,opts in [('检查键鼠',' -DryRun'),('切到Mac',''),('切到Mac并让DP待机',' -IdleDP')]:
        cmd='@echo off\nsetlocal\ncd /d "%~dp0"\npowershell.exe -NoProfile -ExecutionPolicy Bypass -File "%~dp0scripts\\switch-to-mac-now.ps1" -SamsungG80SD'+opts+'\nset "rc=%errorlevel%"\n'
        cmd+=('pause\n' if 'DryRun' in opts else 'if not "%rc%"=="0" pause\n')+'exit /b %rc%\n'
        z.writestr(entry+'.bat',wintext(cmd).encode('ascii'))
with zipfile.ZipFile(output) as z:
    assert z.testzip() is None
    assert len(z.namelist())==7
    for f in z.namelist():
        print(f,len(z.read(f)))
        if f.endswith('.ps1'): assert z.read(f).startswith(b'\xef\xbb\xbf')
        if f.endswith('.bat'): assert b'-SamsungG80SD' in z.read(f)

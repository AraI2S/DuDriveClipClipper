百度网盘剪贴板清理 v1.0.2
==========================

用途与升级
----------
复制包含百度网盘分享链接的文字，自动生成带 https:// 的简洁链接。
使用 Windows 自带的 Win+V 历史记录保留原始分享文本。
旧版 v1.0.0 / v1.0.1 无需删除；升级时先右键旧版托盘图标选择“退出”，再解压新版并运行 Start.vbs。两个版本共用单实例锁，不可同时运行。

首次使用
--------
1. 按 Win+V，确认已开启 Windows 剪贴板历史（也可在设置→系统→剪贴板开启）。
2. 解压整个文件夹，保留所有文件在同一目录，双击 Start.vbs。无需安装，无命令行窗口，右下角系统托盘显示自定义图标；未提供图片时使用原蓝色“i”默认图标。
3. 复制百度网盘分享文字，等待系统完成处理，再 Ctrl+V。
4. Win+V 预期显示最新一项为简洁链接，第二项为完整原文。可点击原文粘贴。
   若系统未能识别历史项的恢复来源，或 Win+V 历史顺序异常，可右键托盘选择“恢复上次清理前的原文”再粘贴。

示例 1
原文：链接: https://pan.baidu.com/s/19xSckhDr5Fn4mZXUjHMqww?pwd=ABCD 提取码: ABCD
结果：https://pan.baidu.com/s/19xSckhDr5Fn4mZXUjHMqww?pwd=ABCD

示例 2
原文：链接: https://pan.baidu.com/s/1SILi2vdp1fWqd1vQAMjZBA 提取码: ABCD
结果：https://pan.baidu.com/s/1SILi2vdp1fWqd1vQAMjZBA?pwd=ABCD

托盘菜单
--------
- 顶部显示最近处理状态（不会显示分享文本或密码）。
- 暂停自动清理：再次点击恢复监听；暂停、恢复均不会自动改写现有剪贴板。
- 立即清理当前剪贴板：手动处理一次，仍需确认原文进入历史。
- 恢复上次清理前的原文：恢复本次运行最近成功处理的一份完整文本。仅在内存暂存，不写磁盘，不主动增加历史条目；退出程序即丢弃内存副本。
- 重新加载图标：重新读取程序目录的 PNG，不重启、不改变暂停状态、历史确认任务或内存中的上次原文。
- 退出：停止监听与后台进程。

自定义托盘图标
--------------
1. 将自己准备的 PNG 放在 Main.ps1 同一目录（不是当前命令行工作目录）。文件命名为 Icon.png；也支持无扩展名的 Icon，内容必须是 PNG。两者同时存在时 Icon.png 优先。
2. 首次启动自动加载。运行时随时替换、添加、改名或删除图片，然后右键托盘选择“重新加载图标”。无需制作 ICO、安装组件或重启。
3. 推荐 256×256、512×512 或 1024×1024 的透明 PNG，图案简洁、尽量填满画布。非正方形图片等比例居中，空白区域透明；不会裁切、拉伸或主动去除图片自带的透明留白。支持逐像素 Alpha 和半透明边缘。
4. 依据主任务栏窗口的 DPI 及系统小图标尺寸重绘（例如 100% 通常为 16 px，150% 通常为 24 px，200% 通常为 32 px）。自定义图标启用后，独立的 WinForms 定时器约每 2 秒检查一次尺寸；仅尺寸变化时从已载入的内存原图重绘，不轮询磁盘、不影响原剪贴板监听机制。暂停、空闲和睡眠恢复后均沿用当前图标；Windows Explorer 重建托盘由原 WinForms NotifyIcon 机制处理。多屏/不同缩放、实际图标显示尺寸及恢复时序仍由 Windows Shell 决定。
5. 两个文件均不存在时，启动或手动重载回到默认蓝色信息图标；若优先文件存在但损坏、非 PNG、读取失败或正在写入，保留上一个有效图标（首次启动即为默认图标）。不悄悄改用较低优先级文件。菜单悬停及手动重载通知显示结果；Windows 可能隐藏通知。
6. 加载时短暂打开文件并解码，随即关闭文件；在内存保留独立像素副本和当前 HICON。成功换图后才释放旧图标，失败时释放候选资源。退出时清理定时器、位图、HICON 和 GDI 对象；不会释放系统共享默认图标。无需生成 ICO，也不在程序目录写入额外文件。
7. 为限制异常图片的资源占用，PNG 任一边不超过 4096 像素、文件不超过 32 MiB。图片过大或无法解码时按加载失败处理。包内没有 Icon.png 或 Icon；自检仅在系统临时目录生成并删除测试图片。

处理机制与局限
--------------
Windows 的剪贴板历史服务异步读取剪贴板；立即覆盖可能让原文漏存。
本版在剪贴板事件触发后，利用 Windows Runtime 的 GetHistoryItemsAsync 查询历史，等待最新历史文本与当前原文完全一致，随后在 Win32 剪贴板锁内核对序号并写入干净链接，同时显式标记允许加入历史。这样避免主动制造重复原文，也避免覆盖后来复制的新内容。
查询采用异步任务和短时定时器，常驻空闲期间不轮询；单次确认最多约 3 秒。历史关闭、策略禁止访问、原文未进入历史、或者顺序无法确认时，保留原文而不清理。可检查托盘状态。脚本不会自动启用历史。
Windows 决定 Win+V 的最终记录、去重与展示顺序，脚本无法直接插入指定历史位置。脚本识别常见 Windows 历史恢复进程并跳过自动清理；识别属于兼容性策略，不能保证所有 Windows 版本都可准确区分恢复与普通复制。
若复制后立刻粘贴，可能早于历史确认，粘贴到原文。再次粘贴即可；如超过约 3 秒仍是原文，请检查托盘状态。若手动选原文时再次被清理，使用托盘恢复原文功能。
Windows 历史最多 25 项，每项上限 4 MB，后续复制、去重、固定项、同步及系统清理等会影响顺序或可用性。脚本不改变这些机制。原文保留指完整纯文本；历史中的原始富文本能力由 Windows 决定。

其它处理规则
------------
- 仅匹配 pan.baidu.com/s/1... 格式的分享链接，允许 http://、https://、www. 或无协议输入，统一输出 https://pan.baidu.com/s/...。
- 保留分享 ID 与 pwd；网址缺少密码时从“提取码”“提取密码”“访问码”“访问密码”中补全（4-8 位英文字母或数字）。
- 多链接、冲突密码、未知格式的 pwd：保留原文；规范化 HTTPS 链接不再次写入。
- 普通文本、其它网盘、图片等不做清理；尊重源程序禁止历史记录的剪贴板标记；若源程序禁止云同步，清理结果同样标记禁止云同步。
- 原文与链接均不会由本脚本发送到网络或保存至磁盘；Windows 自身剪贴板历史及跨设备同步仍依照系统设置运行。
- 无开机自启、无权限提升、无注册表修改。若需开机启动，Win+R 输入 shell:startup，把 Start.vbs 快捷方式放入启动文件夹即可。

系统要求及验收
--------------
Windows 10 1809 或更新版本 / Windows 11，Windows PowerShell 5.1、.NET Framework、Windows Script Host，且剪贴板历史功能可用。
双击 SelfTest.cmd：编译内嵌 C#，运行原有 16 组解析用例，并运行新增的图标自检（PNG 解码、等比例透明缩放、原生 HICON Alpha 混合、文件优先级、缺失与失败回退、文件释放、模拟 DPI 变化及连续重载）。自检不访问或改写剪贴板历史，也不显示托盘图标。
v1.0.2 发布前在非 Windows 环境做了源码差异、接口与资源生命周期检查及压缩包校验；尚未执行 Windows 实机编译、自检、托盘、DPI、WinRT 及剪贴板历史测试。请以以下验收为准：
A. 分别复制两个带分享标题、会员签名的完整样例，Ctrl+V 应输出 HTTPS 简洁链接。
B. 每次紧接着 Win+V，确认第一项简洁链接，第二项含原始标题、提取码、会员签名和原始换行；点击第二项，确认粘贴原文而未被再次覆盖。
C. 重复复制同一分享；若 Windows 历史去重导致没有确认最新原文，则脚本应保留原文。
D. 快速连续复制分享与普通文字，确认最终剪贴板是最新普通文字，且不会被旧任务覆盖。
E. 关闭历史后再复制新分享，应保留原文；重新开启后复制新分享应正常处理。
F. 普通文字、已规范化 HTTPS、冲突提取码及多个分享链接均保持原样；暂停/恢复、立即清理、恢复原文、重复启动与退出功能正常。
G. 若托盘提示历史未开启或无法确认，即使 Win+V 已开启，请反馈托盘状态及 Windows 版本；若无法启动，请反馈 SelfTest.cmd 完整输出。

H. 不放任何图标启动，应显示默认图标；加入透明 Icon.png 并重载，应显示自定义图标。用非正方形 PNG 检查无拉伸、透明留白和半透明边缘。
I. 暂停自动清理、替换 PNG 并重载，确认暂停状态仍保持；恢复监听、剪贴板清理及“恢复上次原文”应仍正常。空闲及睡眠恢复后检查图标；可同时检查系统托盘和溢出区。
J. 运行时重命名或删除 Icon.png，放入无扩展名的有效 Icon 并重载；同时存在时确认 Icon.png 优先。删除两个文件再重载，应恢复默认图标。用损坏文件覆盖已有图标再重载，应保留旧图标；替换为有效文件后应可正常恢复。
K. 切换 Windows 显示缩放 100% / 150% / 200%，在约 2 秒后检查图标清晰度（系统可能需要更长时间完成任务栏重建）；有多显示器时测试切换主屏、任务栏重建、睡眠和恢复。
L. 连续重载 20 次以上，确认图片可自由编辑、覆盖和删除；可在任务管理器“详细信息”中观察该 powershell.exe 的 GDI 对象、USER 对象及句柄数是否长期持续增长。退出后确认托盘图标和进程消失。

参考实现依据
------------
Microsoft Learn: Clipboard Formats (Cloud Clipboard and Clipboard History Formats)
https://learn.microsoft.com/en-us/windows/win32/dataxchg/clipboard-formats
Microsoft DevBlogs: How can I wait for Clipboard History to recognize a clipboard change before I change it again?
https://devblogs.microsoft.com/oldnewthing/20250509-00/?p=111169
Microsoft DevBlogs: Enumerating Windows clipboard history in PowerShell
https://devblogs.microsoft.com/oldnewthing/20230303-00/?p=107894

Microsoft Learn: Image.FromStream（解码流的生命周期）
https://learn.microsoft.com/en-us/dotnet/api/system.drawing.image.fromstream
Microsoft Learn: Using Cursors（Alpha 混合图标与 CreateIconIndirect）
https://learn.microsoft.com/en-us/windows/win32/menurc/using-cursors
Microsoft Learn: GetDpiForWindow / GetSystemMetricsForDpi
https://learn.microsoft.com/en-us/windows/win32/api/winuser/nf-winuser-getdpiforwindow
https://learn.microsoft.com/en-us/windows/win32/api/winuser/nf-winuser-getsystemmetricsfordpi
Microsoft Learn: Using Icons（图标句柄资源释放）
https://learn.microsoft.com/en-us/windows/win32/menurc/using-icons

版本历史
--------
v1.0.2：新增 PNG 自定义托盘图标、手动热重载、DPI 尺寸适配、透明缩放、加载失败保护、资源管理与自检；原剪贴板逻辑保持不变。待 Windows 实机验收。
v1.0.1：统一输出 HTTPS，确认原文历史后再写入清理结果，原子序号核对，历史恢复保护与托盘原文恢复，更新测试与说明。待 Windows 实机验收。
v1.0.0：事件驱动监听、百度网盘链接及提取码清理、托盘暂停/退出、单实例、短暂占用重试与自检。

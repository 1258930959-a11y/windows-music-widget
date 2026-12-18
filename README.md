<p align="center">
  <img src="icon.png" width="112" alt="Muse 桌面音乐小组件图标">
</p>

<h1 align="center">Muse · Windows 桌面音乐小组件</h1>

<p align="center">
  一个停靠在桌面一角的「液态玻璃」音乐小组件：零依赖、免安装，<br>
  实时读取 Windows 系统媒体会话，显示正在播放的歌曲，并直接控制播放。
</p>

<p align="center">
  <img alt="platform" src="https://img.shields.io/badge/platform-Windows%2010%20%7C%2011-3ea6ff?style=flat-square">
  <img alt="powershell" src="https://img.shields.io/badge/PowerShell-5.1%20%2B%20WPF%20%2B%20WinRT-7B5CF0?style=flat-square">
  <img alt="license" src="https://img.shields.io/badge/license-MIT-green?style=flat-square">
  <img alt="version" src="https://img.shields.io/badge/version-v2.2.5-FA2D48?style=flat-square">
</p>

> 本项目代码由 **AI 辅助制作**（AI 生成代码，作者提出需求并在真机上反复测试、反馈迭代），当前版本 **v2.2.5**。

---

## ✨ 功能特性

- **液态玻璃外观**：大圆角窗口裁剪 + 半透明渐变底 + 顶部镜面高光 + 跟随鼠标的光泽；播放时封面主色会自动染进背景，半透明封面淡化作底图。
- **支持所有主流播放器**：基于 Windows 系统媒体会话（SMTC）——就是按音量键时弹出的媒体面板背后的同一套接口。Apple Music、Spotify、汽水音乐、Edge/Chrome 网页音乐、VLC 等等，只要媒体面板里能看到，小组件就能读到。
- **完整曲目信息**：封面、歌名、艺人、专辑，以及当前进度 / 总时长。
- **播放控制**：上一首 / 播放暂停 / 下一首；进度条可点击、可拖动跳转，拖动时本地实时预览（100 ms 插值），松手才真正跳转，无卡顿。
- **Apple Music 专属适配**：Apple Music 的 SMTC 进度跳转「表面接受、实际不动」，脚本改走 UI Automation 直接设置 Apple Music 窗口里的进度滑杆；同时用本地时钟锚点补偿它长期不刷新进度的问题。
- **封面兜底链**：SMTC 缩略图 →（中文歌）网易云音乐 → Deezer → Apple iTunes 多地区（US / JP / CN 并行，日文歌优先 JP）→ MusicBrainz + Cover Art Archive。按歌名 / 艺人 / 专辑打分匹配，命中后缓存到本地，之后不再联网。
- **两种形态**：卡片（400×164）/ 播放条（440×68，仿任务栏迷你条）。
- **右键菜单**：停靠四角 / 背景不透明度（100% · 85% · 70% · 55%）/ 始终置顶 / 开机自启 / 形态切换 / 清除封面缓存 / 退出。
- **小细节**：拖动卡片可移动并记住位置；双击卡片打开当前播放器；单实例互斥（重复启动会提示）；启动淡入动画；内置日志便于排查。
- **零依赖**：只用 Windows 自带的 PowerShell 5.1 + WPF + WinRT，不需要安装 .NET SDK、Python 或任何第三方包，不收集任何数据。

## 🖥️ 系统要求

- Windows 10 / 11
- Windows 自带的 PowerShell 5.1（系统自带，无需额外安装）
- 正在播放的音乐应用已接入 Windows 媒体控制（SMTC）

## 🚀 快速开始

1. 下载本仓库的 [`windows-music-widget-v2.2.5.zip`](windows-music-widget-v2.2.5.zip) 并解压（也可以直接 Clone 本仓库）。
2. 双击 `Start-Widget.bat`，小组件出现在桌面右下角。
3. 在任意播放器里放一首歌，封面和歌名会自动出现。
4. 拖动卡片可移动；点进度条可跳转；右键打开菜单。

也可以直接用命令行启动：

```powershell
powershell -NoProfile -STA -ExecutionPolicy Bypass -WindowStyle Hidden -File .\MusicWidget.ps1
```

## 🎛️ 操作说明

| 操作 | 效果 |
| --- | --- |
| 点击 ⏮ / ▶⏸ / ⏭ | 上一首 / 播放暂停 / 下一首 |
| 点击或拖动进度条 | 跳转播放位置（拖动时本地实时预览） |
| 拖动卡片空白处 | 移动窗口（自动记住自定义位置） |
| 双击卡片 | 打开当前播放器 |
| 右键卡片 | 打开设置菜单 |

**右键菜单**

- **停靠位置**：右下角（默认）/ 左下角 / 右上角 / 左上角
- **背景不透明度**：100% / 85% / 70% / 55%（文字、封面、按钮始终不透明）
- **始终置顶**：开 / 关
- **开机自启**：在当前用户「启动」文件夹创建 `Muse音乐小组件.lnk`，取消勾选即删除
- **形态**：卡片 / 播放条（仿任务栏）
- **清除封面缓存**：清空本地封面缓存并重新拉取
- **退出小组件**

## 📁 文件结构

```
windows-music-widget/
├── MusicWidget.ps1                 # 本体：约 1300 行 PowerShell（界面 + SMTC + 封面 + 控制）
├── Start-Widget.bat                # 启动器：无窗口启动 PowerShell 脚本
├── icon.png                        # 图标 128×128
├── windows-music-widget-v2.2.5.zip # 原始发布包
├── LICENSE                         # MIT
└── README.md                       # 本文件
```

运行时数据保存在 `%APPDATA%\MuseMusicWidget\`：

- `settings.json` —— 窗口位置、形态、不透明度、置顶等设置
- `artwork-cache\` —— 本地封面缓存
- `widget.log` —— 运行日志（封面来源、跳转结果、错误原因等）

## 🔧 工作原理

- **播放状态**：通过 WinRT 的 `Windows.Media.Control.GlobalSystemMediaTransportControlsSessionManager`（SMTC）读取当前媒体会话、曲目信息、播放状态与时间轴。
- **界面渲染**：单文件 XAML + WPF 无边框透明窗口，圆角裁剪；`BgLayer` 渐变随封面主色变化，`BgArt` 叠一层半透明封面，顶部高光 + 鼠标跟随径向光泽（`Sheen`）营造液态玻璃质感。
- **封面获取**：优先读取 SMTC 缩略图；取不到时在后台 PowerShell 任务里并发查询公开目录（网易云 / Deezer / iTunes / MusicBrainz + Cover Art Archive），不阻塞界面刷新；结果按「歌名+艺人（+专辑）」哈希缓存为 jpg。
- **进度平滑**：250 ms 轮询 SMTC 时间轴，100 ms 本地插值让进度条平滑移动；拖动期间暂停回写，松手后调用跳转。Apple Music 走 UI Automation `RangeValuePattern` 设置播放滑杆，其他播放器走 `TryChangePlaybackPositionAsync`。
- **单实例**：命名互斥量 `MuseMusicWidget`，重复启动会弹窗提示。

## 🔒 隐私说明

- **不收集、不上传任何用户数据**，没有遥测、没有账号体系。
- 仅在**本地拿不到封面**时，才会用「歌名 / 艺人 / 专辑」查询网易云音乐、Deezer、Apple iTunes、MusicBrainz 的公开搜索接口，并把封面图片下载到本地缓存；缓存命中后不再联网。
- 唯一会写入系统的位置：勾选「开机自启」时在当前用户启动文件夹创建快捷方式（取消勾选即删除）。

## ⚠️ 已知限制

- 仅支持 Windows 桌面；不显示歌词（只展示系统媒体会话提供的信息）。
- Apple Music 的进度跳转依赖 UI Automation，需要 Apple Music 窗口存在；其他播放器走标准 SMTC 跳转。
- 网页音乐（浏览器）的播放控制能力取决于浏览器对 SMTC 的实现程度。
- 封面兜底依赖公开目录接口，网络不可用或无匹配结果时显示占位图。

## 🗑️ 卸载

1. 右键小组件 → 「退出小组件」。
2. 如果开过开机自启，右键取消勾选「开机自启」。
3. 删除程序文件夹；需要的话再删除 `%APPDATA%\MuseMusicWidget`。

## 📝 备注

- 方案选型时参考了 GitHub 上同类项目（如 DubyaDude/WindowsMediaController、Lucent、NotchLyrics 等）使用 PowerShell + WinRT 读取媒体会话的思路；本脚本为独立实现，未复制第三方代码。
- 遇到封面不显示：先看 `%APPDATA%\MuseMusicWidget\widget.log` 最后几行，里面会写明封面来源（SMTC / 缓存 / 各目录）及失败原因；同时确认播放时 Windows 音量面板里能看到当前歌曲（能看到就说明 SMTC 正常）。

## 📄 License

[MIT](LICENSE) © 2026 1258930959-a11y

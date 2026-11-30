# All Things Monitor（Mac 版）

一套专为盲人及视障用户打造的轻量级原生 macOS 菜单栏朗读监听套件。

**联合作者：** Robert Liu & Neon (Gemini Neon)  
**联系邮箱：** robert.liu656@gmail.com  
**开源协议：** MIT License  
**运行平台：** macOS（原生 Swift 编译，零第三方依赖）

英文说明请见 [README.md](README.md)，英文介绍文章请见 [docs/ARTICLE.md](docs/ARTICLE.md)。

---

## 为什么做这套工具

许多盲人用户每天在工作、学习、编程和写作中高度依赖 AI 工具（Antigravity / Gemini、ChatGPT、Grok）以及 YouTube，但在使用屏幕阅读器时长期面临两个核心痛点：

第一，AI 回复无法真正免手操作。发出问题后，盲人用户无法第一时间知道模型何时开始回复或回复完毕，只能反复切回窗口、用旁白逐层查找最新一条消息，打断思路且耗费大量时间。

第二，观看外语 YouTube 视频时，实时字幕难以随时听取。听英文视频或播客时，平时只需要听原声，但遇到听不懂的句子，希望按一下热键就能立刻听出当前字幕或中文翻译，或者开启实时跟读，而不用在播放器界面里来回移动焦点。

**All Things Monitor** 用四个极简的原生菜单栏工具解决了这两个问题。它们全部在本地运行，调用 macOS 内置语音合成引擎朗读，热键经过统一规划，完全避开 VoiceOver 的 Control + Option 组合键。

---

## 包含的四个工具

1. **Antigravity Monitor**：监听本地 Antigravity / Gemini 对话记录，AI 一出回复立刻自动清理 Markdown 并朗读，不需要辅助功能权限。
2. **ChatGPT Monitor**：通过 macOS 辅助功能监听当前打开的 ChatGPT 桌面端窗口，新回复文字稳定后自动朗读，自动处理新对话标题改名，避免代码块复制按钮导致截断或重读时重复朗读两遍。
3. **Grok Monitor**：通过 macOS 辅助功能监听当前打开的 Grok Bot 桌面端窗口，自动朗读最新一条机器人回复。
4. **YouTube Monitor**：直接读取 Chrome 或 YouTube 桌面应用中的实时字幕。默认处于按需待命模式，不打断原视频声音，单按热键立刻读出当前字幕，双按读出最近两三条合并上下文，也可一键切换为实时跟读模式。

---

## 统一防冲突快捷键（全套双修饰键）

- **Antigravity Monitor（Control + Command）**：`/` 单按暂停或继续，双按重读最新回复；`M` 静音；`C` 复制最新回复；`K` 跳过当前朗读。
- **YouTube Monitor（Control + Command）**：`.` 单按读当前字幕，双按读最近上下文；`,` 开关实时跟读；`;` 复制字幕；`'` 立即停止朗读。
- **ChatGPT Monitor（Control + Shift）**：`/` 单按暂停或继续，双按重读最新回复；`M` 静音；`C` 复制最新回复；`K` 跳过当前朗读。
- **Grok Monitor（Option + Command）**：`/` 单按暂停或继续，双按重读最新回复；`K` 跳过当前朗读。

---

## 安装方法（macOS）

推荐在本地直接编译安装，几秒钟即可完成，且不会触发 macOS 未公证应用的安全拦截提示：

```bash
git clone https://github.com/robertliu656-source/all-things-monitor.git
cd all-things-monitor
chmod +x install.sh
./install.sh all
```

如果需要开机自动启动，可加上 `--autostart` 参数：

```bash
./install.sh --autostart all
```

首次打开 ChatGPT Monitor、Grok Monitor 和 YouTube Monitor 时，请按提示在“系统设置 -> 隐私与安全性 -> 辅助功能”中勾选允许。Antigravity Monitor 无需辅助功能权限。

如果从 GitHub Releases 下载了预编译压缩包并遇到安全提示，可在终端运行 `xattr -cr ~/Applications/"应用名.app"` 后再打开。

---

## 自定义语音与语速

每个工具首次启动后会在 `~/Library/Application Support/OpenClose/<应用名>/config.txt` 生成配置文件。开源版默认跟随系统语音、语速 260。中文用户如果想改成婷婷语音和超高语速，只需修改为：

```text
voice=Tingting
wpm=750
volume=1.0
```

修改保存后，从菜单栏退出并重新打开对应工具即可生效。

---

## 关于 Windows 版本

本仓库提供的是 macOS 原生版本，但原理完全通用，在 Windows 上可以照葫芦画瓢轻松实现：用 Windows UI Automation（UIA）替代 macOS 的 Accessibility API 读取聊天窗口或浏览器字幕节点，用防抖和标点切分逻辑做增量去重，再调用 Windows SAPI、OneCore 语音或 NVDA 接口（nvdaControllerClient.dll）直接朗读即可。欢迎社区朋友移植到 Windows 平台。

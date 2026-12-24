# QuickTerm

**Omarchy 风格的 macOS 原生平铺终端，引擎为 libghostty。**

QuickTerm 把 [Omarchy](https://omarchy.org) 的 Hyprland 平铺桌面装进一个 macOS 原生窗口，里面全是终端：无限横向滚动布局、工作区、浮动 pane、waybar 风格状态条、22 套 Omarchy 主题与全部壁纸，以及同一套 `Super` → `Cmd` 键位。终端引擎是 [Ghostty](https://ghostty.org) 自家的库（GhosttyKit，pin v1.3.1），渲染、连字与 VT 保真度与 Ghostty 本体完全一致。

[English](README.md)

![scrolling 画布：左侧整列 btop，右侧一列叠栈（htop 在上、CLI agent 在下），第三列在右缘露边](docs/images/screenshot-01.png)

![向右滚动一列后：激活 pane 带 accent 边框，非激活 pane 磨砂，前一列在左缘露边](docs/images/screenshot-02.png)

---

## 亮点

- **默认无限横向画布** —— 每个工作区是一条可以一直往右长的列条带（Hyprland `scrolling` 布局：默认每屏两列，两侧各露出相邻列的一条边）。新终端插在焦点列右侧；视口以最小滚动量跟随焦点。经典 **dwindle** 平铺一键 `Cmd+L` 切换。
- **悬停即焦点** —— 鼠标移到哪个 pane，哪个就激活：边框变主题 accent 色，键盘直接输入。
- **浮动 pane** —— `Cmd+T` 把 pane 从平铺里浮起；`⌘`+左键拖动移动，`⌘`+右键拖动调大小。
- **5 个工作区** —— `Cmd+1…5` 切换，`Cmd+Shift+1…5` 带着 pane 一起走；顶栏上滚滚轮循环。右键工作区胶囊可以给它起名（`dev`、`web`），名字显示在胶囊上，跟着槽位走、不跟着里面的 pane。
- **waybar 风格顶栏** —— 工作区、时钟、CPU、网络、音量、电池。26pt、单色 SF Symbols、半透明。
- **22 套 Omarchy 主题** 连同全部壁纸，一帧内热切换；也可以选自己的图片当背景。
- **玻璃质感** —— pane 以 0.92 透明度压在连续壁纸之上，激活 pane 合成到 0.98，非激活的平铺 pane 垫磨砂（文字依然锐利）。一个键全部关掉。
- **直接复用你的 Ghostty 配置** —— 字体、光标、滚动、shell 集成、终端级键位全部从 `~/.config/ghostty/config` 读入，QuickTerm 只在其上叠加主题配色与 padding。
- **全部可改键** —— 每个窗口管理动作都是 `config.toml` 里的一个键；`Cmd+Shift+K` 随时查实时速查表。
- **浏览器 pane 带扩展** —— `Cmd+B` 开一个多标签的 WebKit 浏览器 pane；Chrome / Firefox 的 WebExtensions 可以直接从 Chrome Web Store 装，或从本机 Chrome 导入（macOS 15.4+）。
- **状态恢复** —— 布局、浮动 pane、活动工作区、每个 pane 的工作目录，下次启动原样回来。
- **可脚本化、给 agent 用的** —— 一个 Unix socket 控制面加一个 `quickterm` 命令行：读状态、用一份 JSON spec 摆好整个工作区、长轮询事件，也可以当 MCP 服务挂上去。读是免确认的，改是可见可撤销的，破坏性的会先问你（见[控制面](#控制面命令行与-ai-agent)）。

## 安装

预构建的 DMG 在 [Releases](https://github.com/dannyzhu/QuickTerm/releases) 页面（通用二进制，Apple Silicon 与 Intel 均可，macOS 15.4+）。

1. 打开 DMG，把 **QuickTerm** 拖进 **应用程序**。
2. 直接启动。应用已用 Developer ID 签名并经 Apple 公证，和其他应用一样正常打开——没有 Gatekeeper 弹窗，也不用右键打开。首个窗口会在你的主目录打开一个 shell。
3. 从第一个带更新器的版本起，QuickTerm 会自己保持最新：大约每天到 GitHub Releases 查一次，有新版本时状态栏亮一个图标（见「配置」里的 `[updates]`）。1.6.7 及更早版本没有更新器——这一次请手动安装。

可选：把 DMG 和 Release 附带的 `.sha256` 文件放在同一目录，运行 `shasum -a 256 -c QuickTerm-<版本>.dmg.sha256` 校验下载。想自己从源码打 DMG，先按[构建](#构建)一节准备好环境，再运行 `scripts/make-release.sh`。

## 构建环境要求

仅从源码构建时需要。Releases 里的 DMG 在任何 Mac（Apple Silicon 或 Intel，macOS 15.4+）上直接运行，不需要以下任何东西。

- macOS 15.4+（开发验证于 macOS 26 / Xcode 26.6，Apple Silicon）
- Xcode 26+，并已安装 Metal Toolchain：`xcodebuild -downloadComponent MetalToolchain`
- [XcodeGen](https://github.com/yonaskolb/XcodeGen)：`brew install xcodegen`
- Zig 无需手动安装，脚本按 Ghostty pin 的精确版本自动装到 `.tools/`

## 构建

```bash
git clone --recurse-submodules <本仓库>
cd quickterm
scripts/build-ghosttykit.sh      # 先把 pin 版 Zig 装到 .tools/，再构建 vendor/ghostty/macos/GhosttyKit.xcframework（首次 10–30 分钟）
# GHOSTTYKIT_TARGET=universal scripts/build-ghosttykit.sh   # arm64 + x86_64 通用库（发布 DMG 必需；耗时约 2 倍）
scripts/fetch-themes.sh          # 拉取 Omarchy 主题壁纸（不进 git，约 50 MB）
xcodegen generate
xcodebuild -project QuickTerm.xcodeproj -scheme QuickTerm -configuration Debug build
```

代理环境下 `build-ghosttykit.sh` 里的 Zig 依赖拉取可能报 HTTP 400——Zig 自带的拉取器不走系统代理。此时跑 `scripts/fetch-zig-deps.sh`（用构建脚本刚装好的 Zig，经 curl 预取并灌进 Zig 缓存），然后重新执行 `scripts/build-ghosttykit.sh`。

运行：

```bash
open "$(xcodebuild -project QuickTerm.xcodeproj -scheme QuickTerm -configuration Debug -showBuildSettings 2>/dev/null | awk '/ BUILT_PRODUCTS_DIR/{print $3}')/QuickTerm.app"
```

### 起第二个实例，不碰你自己那个

四个开关可以把一次启动指到别的文件上。每个都对应一个同义的环境变量，**两个都给时以命令行参数为准**：

| 参数 | 环境变量 | 指到哪 |
|---|---|---|
| `--config-file <path>` | `QUICKTERM_CONFIG_FILE` | `config.toml`（支持 `~`） |
| `--state-file <path>` | `QUICKTERM_STATE_FILE` | 保存的会话（`state.json`，以及同目录的 `restore/`、`engine-overlay.conf` 和 `Extensions/`） |
| `--control-socket <path>` | `QUICKTERM_CONTROL_SOCKET` | 控制面 socket |
| `--log-file <path>` | `QUICKTERM_LOG_FILE` | 诊断日志（`diagnostics.log`；若指定了 `--state-file` 则默认落在其同目录） |

```bash
open -n -a "$(xcodebuild -project QuickTerm.xcodeproj -scheme QuickTerm -configuration Debug -showBuildSettings 2>/dev/null | awk '/ BUILT_PRODUCTS_DIR/{print $3}')/QuickTerm.app" \
  --args --config-file /tmp/qt/config.toml --state-file /tmp/qt/state.json --control-socket /tmp/qt/control.sock --log-file /tmp/qt/diagnostics.log
```

只要涉及通知，就得用 `open -n -a … --args`，别直接跑二进制：从 shell 里 exec 起来的进程没有
LaunchServices 注册，macOS 会把它发的每一条横幅都拒掉，测了也白测。而 `open` 只传参数、**不传环境变量**，
这三个开关就是为此才有的。

如果 macOS 把 QuickTerm 的通知关掉了，应用现在每次启动会说一次——一条 info 通知加一行活动日志——
`quickterm notices list --json` 里也能读到 `systemNotifications: "denied"`。

测试（59 个用例，以 app 为测试宿主）：

```bash
xcodebuild -project QuickTerm.xcodeproj -scheme QuickTerm -configuration Debug test
```

### 发版

一次性（在发版的 Mac 上）：从 `build/release/SourcePackages/artifacts/sparkle/Sparkle/bin/` 运行 Sparkle 的 `generate_keys`（任何一次 `scripts/make-release.sh` 构建都会把 Sparkle 包拉到那里；只有那个目录不存在时，脚本才把同一套工具下载到 `.tools/sparkle-2.10.0/bin/`），把打印出的公钥填进 `project.yml` 的 `SUPublicEDKey`，用 `generate_keys -x <文件>` 把私钥备份到离线位置（换 Mac 时用 `generate_keys -f <文件>` 导入），再手动跑一次 `sign_update`，在钥匙串提示里选「始终允许」。

每次发版：在 `project.yml` 里同时升 `MARKETING_VERSION` **和** `CURRENT_PROJECT_VERSION`（Sparkle 比的是构建号；构建号不大于 feed 里已有的、或不大于 1.6.7 的构建号 23，脚本都会拒绝），写好 `docs/releases/v<版本>.md` 与 `docs/releases/v<版本>.zh-CN.md`，提交、打 `v<版本>` tag、推送 tag，然后 `SIGN_IDENTITY=… NOTARY_PROFILE=… scripts/make-release.sh --notarize --upload`。脚本把 DMG、校验和、两份说明和 `appcast.xml` 作为一个「先草稿、再发布」的 release 一次发出，并回读线上 feed 校验。如果脚本在建好草稿之后中断，原样再跑一次同一条命令：它会重传资产并把草稿发布出去。

第一个带更新功能的版本要加 `--first-release`：它之前的 1.6.7 没有 `appcast.xml`，不加这个参数，上传时脚本拒绝新起一份 feed。之后每个版本都在上一个版本的 appcast 上生成自己的，不能再加这个参数。要撤下某个 release，直接删掉它即可：feed 会自己退回去，因为每个 release 的 appcast 都是上一个的加上它自己这一条。

## 使用

### 布局

**scrolling**（每个工作区的默认）。列宽默认为视口的 49%，即"每屏 2 列"（`0.98 / N`）。装得下时列按比例放大填满（单列满屏、两列左中右间隙相等）；装不下时视口以最小滚动量保证焦点列完整可见。每屏列数可在主菜单循环 2 → 3 → 4，或在配置里写 `visible-columns`。触控板双指横滑平移画布，松手吸附到列边界。

`Cmd+J`：单 pane 的列併入左侧列（成为纵向栈）；多 pane 列里的焦点 pane 拆出为独立列。

**dwindle**（`Cmd+L` 按工作区切换）。Omarchy 式递归二分：焦点 pane 宽大于高就向右分裂，否则向下。`Cmd+J` 翻转最近一层分裂方向。拖分隔条调比例，双击分隔条等分。

两种布局互切时 pane 全部保留、顺序不变（列 → 右分裂链，列内栈 → 下分裂链）。

### 浮动 pane 与 Scratchpad

`Cmd+T` 把焦点 pane 在当前屏幕所有工作区常驻浮起：宽 = 默认列宽 × 75%，高 = 内容区 45%，居中。按住 `⌘` 左键拖中间移动（自动置顶），拖四边/四角或右键拖动调大小。再按 `Cmd+T` 自动切回原工作区并放回原来的平铺位置，且随布局一起持久化保存。

`Cmd+S` 唤出 Scratchpad —— 一个跨工作区的全局终端，居中覆盖（70% × 60%），点击外部隐藏。

### 屏幕（多窗口）

一个「屏幕」就是一个 QuickTerm 窗口，有自己的工作区、状态栏、浮动层和 Scratchpad——每台显示器摆一个，互不干扰。入口全在 **Window 菜单**（不占快捷键，这类操作本来就少）：

| 菜单项 | 作用 |
|---|---|
| 新建屏幕 | 在当前显示器上开一个，继承焦点 pane 的目录 |
| 在显示器上新建屏幕 ▸ | 同上，但由你选显示器（子菜单每次打开时重建，热插拔与虚拟显示器都能跟上） |
| 将此屏幕移到显示器 ▸ | 把当前屏幕搬到另一台显示器（窗口没有标题栏可拖，所以靠这个） |
| 在所有桌面显示 | 让这个屏幕出现在所有桌面 |
| 关闭屏幕 | 关掉它（还有进程在跑会先确认）；关掉最后一个 = 退出 |

**一键复原**：下次启动会还原每个屏幕、它原来所在的显示器，以及各自的工作区、布局、浮动 pane、每个终端 pane 的目录、每个浏览器 pane 打开的标签页。拔掉外接显示器时，其上的屏幕会临时落到剩余显示器上，但不会覆盖原显示器与窗口位置记录；重新接上原显示器后，各屏幕会自动归位到原来的显示器与位置。存档是持续写的（防抖），不再只在退出时写一次；格式为 `state.json` v5——老版本 QuickTerm 读不了它，所以本版首次启动会在旁边留一份 `state.pre-v5.json` 备份。

两条来自 macOS 本身的限制：**窗口无法被程序放到指定的虚拟桌面（Space）**——公开 API 没有这个能力，新屏幕只会开在你当前所在的桌面，你用 Mission Control 拖过去之后 macOS 会记住，但重启后我们无法复原；另外只要有任一屏幕处于非原生全屏，Dock 与菜单栏会在**所有显示器**上隐藏，因为 `presentationOptions` 是进程级的。

### 鼠标

| 手势 | 效果 |
|---|---|
| 悬停 | 焦点跟随鼠标 |
| `⌘` + 左键拖平铺 pane | 落到目标中心 = 交换。落到边缘：scrolling 下左右缘 = 在旁边插一列、上下缘 = 併进目标列的栈；dwindle 下 = 在该侧分裂插入 |
| `⌘` + 左键拖浮动 pane | 移动（并置顶） |
| `⌘` + 右键拖 | 调大小：scrolling 改列宽，dwindle 调就近分隔条，浮动 pane 改自身 |
| `⌘` + 点击终端里的链接 | 在浏览器 pane 里打开——当前工作区最近激活的浏览器 pane 开新标签，没有就在终端旁新开一个（`link-opener = "system"` 恢复系统浏览器） |
| 顶栏上滚滚轮 | 循环工作区 |
| 双指横滑 | 平移 scrolling 画布。鼠标在**激活的**浏览器 pane 上时交给网页（横向滚动 / 前进后退手势） |
| 顶栏空白处双击 | 窗口 zoom 铺满可视区 |
| 点时钟 / 喇叭 / 工作区胶囊 | 切日期格式 / 静音 / 跳到该工作区 |
| 右键工作区胶囊 | 给这个工作区起名（留空 = 清掉），**不会**切过去 |

### 面板

所有面板居中、Walker 风格：`↑`/`↓` 移动、`Return` 确认、`Esc` 或点击外部关闭。

- **主题选择器**（`Cmd+Ctrl+Shift+Space`）—— 每行名称、浅色主题带 `light` 标记、8 色色板。
- **背景选择器**（`Cmd+Ctrl+Space`）—— 3 列缩略图网格；`←`/`→` 逐张，`↑`/`↓` 按行。面板打开时再按同一键直接跳下一张。末位「**选择图片…**」打开文件选择器，图片会拷入 `~/.config/quickterm/backgrounds/` 并立即生效；自己的图片在所有主题下都可选。
- **快捷键速查**（`Cmd+Shift+K`）—— 由当前生效的键位表实时生成，永远反映你的改键。
- **主菜单**（`Cmd+Alt+Space`）—— 新建终端 · 主题 · 背景 · 每屏列数 · 顶栏开关 · Gaps 开关 · 透明度开关 · 快捷键速查 · 设置 · 关于。

### 配置项速查

`config.toml` 里的配置项——前四行是透明度，其余是 pane 间距、标题与浏览器 pane。按段分组的完整清单见[配置](#配置)。

| 配置 | 默认 | 作用 |
|---|---|---|
| `pane-opacity` | 0.92 | 终端背景透明度（引擎 `background-opacity`） |
| `active-opacity` | 0.98 | 激活 pane 背后垫主题底色，合成到该值 |
| `bar-opacity` | 0.75 | 顶栏背景 |
| `divider-opacity` | 0.2 | dwindle 分隔细线（1pt）的不透明度（1 = 实线，0 = 隐藏） |
| `pane-gap` | 5 | 每 pane 每边留白 pt，scrolling / dwindle 一致（相邻间距 = 2×gap；dwindle 分隔线不占空间）。旧键 `dwindle-gap` 仍可读作别名 |
| `pane-title` | true | 把 pane 的标题画在上边框上（fieldset legend 那个样子：边框在文字处断开，文字与边框同色）。**只显示手动设过的**标题（右键「Change Terminal Title」或 `quickterm pane set --title`），shell 用 OSC 报的不算。最长 20 字（含截断的 `…`），且永远碰不到右上角：右侧始终留至少 2 个字符宽的边框，窄到连一个字都放不下就不画。文字是压在线上的，上边框外得有地方落字：gaps 关掉（Cmd+Shift+Backspace）或 `pane-gap` 小于 3 时不画，边框照常连着 |
| `workspace-title` | true | 起过名的工作区，状态条胶囊上显示名字而不是序号（活动的那个仍是重音色）。起名：右键工作区胶囊，或 `quickterm workspace set --title`；名字属于**槽位**，清空工作区也不会丢。最长 12 字（含截断的 `…`）。带名字的一排胶囊要是会顶到居中的时钟，**整排**一起退回序号——半排名字半排序号看着就像坏了
| `file-manager-command` | yazi | `file-manager` 动作运行的程序（名字按 PATH 与常见 Homebrew/cargo 目录查找，或绝对路径；`lf`、`ranger` 亦可）。安装：`brew install yazi` |
| `browser-home` | https://www.google.com | 新浏览器 pane 打开的页面 |
| `browser-search` | https://www.google.com/search?q=%s | 地址栏输入非网址时的搜索模板（`%s` = 关键词） |
| `browser-user-agent` | safari | `safari` 伪装成 Safari（Google 登录页拒绝嵌入式浏览器）、`webkit` 用原生 WebKit UA、或任意自定义字符串 |
| `browser-inspectable` | false | 浏览器 pane 开启 Web Inspector |
| `browser-tab-bar` | always | `always` 始终显示标签条；`auto` 单标签时隐藏。标签条右端有 `+` 按钮,点击新建标签 |
| `browser-tab-width` | 200 | 标签最大宽度 pt（40–600）；不足时各标签等分标签条 |
| `link-opener` | browser-pane | 终端里 `⌘`+点击的 http(s) 链接开在哪：`browser-pane` = 在当前工作区最近激活的浏览器 pane 里开新标签（没有就在终端旁新开一个浏览器 pane）；`system` = 系统默认浏览器。其它 scheme（mailto、ssh、文件路径）始终交给系统 |
| `browser-tab-min-width` | 80 | 标签最小宽度 pt（40–600）；全部到最小仍放不下时标签条横向滚动（滚轮；当前标签自动滚入视野） |
| `browser-extensions` | true | 浏览器 pane 加载 WebExtensions（见 [浏览器扩展](#浏览器扩展)）。`false` = 全部卸载，新标签也不再挂扩展 controller |
| `browser-download-dir` | ~/Downloads | 浏览器 pane 的下载落盘目录（支持 `~`；不是个已存在的目录时回退 `~/Downloads`）。下载进度显示在地址栏右侧，点开可取消 / 在 Finder 中显示 / 清除已完成 |
| `[restore] content` | true | 退出时保存每个终端 pane 的输出（含颜色与样式），重启后放回去。每个 pane 最多 `[restore] lines` 行（默认 5000，100–50000）、4 MiB；跑着全屏程序（vim、Claude Code）的 pane 不保存。内容放在 `~/Library/Application Support/QuickTerm/restore/`，默认加密（`encrypt`，密钥在登录钥匙串），退出时刷新、关闭 pane 时删除。`false` = 立刻删除 |

下载落在 `browser-download-dir`（默认 `~/Downloads`）：下载期间地址栏右侧出现进度环，点开是下载列表——取消、在 Finder 中显示、移除单行、清除已完成。
列表属于 pane：关掉这个 pane 会取消它里面还没下完的下载。

浏览器 pane 的边界：没有 Widevine DRM（Netflix/Spotify 网页版不可用）、没有系统密码自动填充和通行密钥（这类流程请用 `Cmd+Shift+O` 到系统浏览器完成）。

| `inactive-blur` | 2.5 | `> 0` 时非激活的平铺 pane 背后垫磨砂（模糊的是壁纸，文字不受影响；浮动 pane 不垫；目前数值只作开关） |
| `overlay-blur` | 0.2 | Agent 列表、主菜单、快捷键速查、壁纸与主题等弹出层背景高斯模糊强度（0–1；0 关闭，默认 0.2 即 20%） |

`Cmd+Backspace` 一键关掉全部透明度（pane 与顶栏变不透明）；`Cmd+Shift+Backspace` 开关 gaps。

### 浏览器扩展

浏览器 pane 用 WebKit 的 `WKWebExtension` 跑 Chrome / Firefox 格式的 WebExtensions（macOS 15.4+）。`browser-extensions = false` 整体关闭。

- **从 Chrome Web Store 安装** —— 在浏览器 pane 里打开扩展的商店页，点右下角注入的 **添加到 QuickTerm** 按钮：QuickTerm 下载 CRX、列出它要的权限，确认后安装。
- **从 Chrome 导入** —— 工具条右端的拼图菜单（`Cmd+Shift+E`）里有「从 Chrome 导入已安装扩展…」：把 `~/Library/Application Support/Google/Chrome/Default/Extensions` 里每个扩展的最高版本复制过来（主题、打包应用、已装过的跳过）。
- **管理** —— 同一个菜单里列出全部已安装扩展（停用的带「（已停用）」后缀），子菜单可以打开、固定到工具条、启用 / 停用、打开选项页、移除。
- **固定到工具条** —— 与 Chrome 一样：只有**固定**的扩展才在拼图左边有按钮（带 badge），其余都待在拼图菜单里（菜单里的「打开」等同于点那颗按钮）。从商店装的默认固定，从 Chrome 导入的沿用它在 Chrome 里的固定状态；地址栏最少保留 200pt，固定了但放不下的按钮会从工具条上藏起来，仍可从拼图菜单点开；pane 窄到连 200pt 都放不下时改由地址栏继续让步——拼图按钮始终看得见、点得到。
- **popup 与右键菜单** —— 点扩展按钮弹出它的 popup；页面右键菜单末尾会追加扩展自己的菜单项。
- **文件位置** —— `~/Library/Application Support/QuickTerm/Extensions/<id>/`，启用与固定状态在同目录的 `state.json`。扩展与你的标签共享 cookie 与登录态。
- **兼容垫片** —— 安装时（旧版本装的扩展则在下次启动时补一次）QuickTerm 会改写扩展的 `background` 入口，让 `__quickterm-compat.js` 先跑：补上 WebKit 没有的 `webNavigation.onHistoryStateUpdated` / `onReferenceFragmentUpdated`（空事件；Stylish 的后台在顶层直接 addListener，缺了整个扩展起不来），并让 `importScripts()` 跳过空文件（WebKit 在每个被导入脚本求值后会清空 microtask 队列，Tampermonkey 的启动标记因此翻转、popup 永远转圈）；同时把脚本里写死的 `chrome-extension:` 改成 `webkit-extension:`——WebKit 下扩展页面的地址是 `webkit-extension://`，写死 scheme 的 Chrome 构建会把自己的 popup 当成外来页面（Tampermonkey 的后台因此拒掉 popup 的每个请求，popup 一片空白）。嵌在普通网页里的扩展页面（Stylish 的侧栏是个 `webkit-extension://` iframe）跑在网页进程里，直接调 `tabs` / `windows` / `action` / `scripting` / `alarms` / `contextMenus` / `cookies` 会被 WebKit 杀掉整个页面进程，因此除 `runtime` / `storage` / `i18n` / `permissions` 外的命名空间在那里都换成经扩展后台转发的代理（没有后台脚本的扩展，这些调用会失败而不是崩溃）。网站把数据交给扩展走的是 Chrome 的 `externally_connectable` 通道（userstyles.org 就是这样把登录状态交给 Stylish 的），页面侧写的是 `chrome.runtime.sendMessage(<扩展 id>, …)`；WebKit 实现了这条通道，但只把入口挂在 `browser.runtime` 上，因此地址命中某个已装扩展 `externally_connectable.matches` 的网页会另外拿到一层最小的 `chrome.runtime` 别名（只有 `sendMessage` / `connect`）——其它站点不注入，页面自己已有 `chrome` 时也一概不动。原始入口记在 manifest 的 `__quickterm` 下，扩展更新会重新生成。
- **支持范围** —— WebKit 实现了约 25 个 WebExtension API 命名空间。不支持：阻断式 `webRequest`（用 `declarativeNetRequest`）、`identity`、`history`、`downloads`、`management`、`proxy`、`debugger` 与原生消息；`storage.sync` 只存本地、不跨设备。manifest 里声明的权限在安装时一次性授予，扩展运行中再要的权限会弹窗确认。

## 默认快捷键

下表每个动作都可在 `config.toml` 改键（见[配置](#配置)）。不在表内的组合一律放行给终端 —— `Cmd+C`/`Cmd+V`、字号键、`Cmd+Q` 等完全不受影响。`Cmd+Q` 在还有 pane 打开时会先确认，一个 pane 都没有时直接退出。

| 按键 | 动作 id | 功能 |
|---|---|---|
| `Cmd+Return` | `new-terminal` | 新建终端（焦点列右侧 / dwindle 分裂），继承当前目录 |
| `Cmd+W` | `close-pane` | 关闭焦点 pane（有进程运行时确认）。关掉最后一个 pane 后窗口保留并提示新建，程序不退出 |
| `Cmd+←↑↓→` | `focus-*` | 移动焦点 |
| `Cmd+Shift+←↑↓→` | `swap-*` | 换位（视口自动跟随） |
| `Cmd+J` | `toggle-split-dir` | 併列/拆列（scrolling）· 翻转分裂（dwindle） |
| `Cmd+Shift+F` | `toggle-zoom` | pane 占满内容区；放大的 pane 右上角有缩小图标，点击退出放大 |
| `Cmd+F` | `find` | 在 pane 内搜索：终端高亮全部匹配（回车 / ⇧回车逐个定位，到头循环），浏览器 pane 搜索当前网页 |
| `Cmd+Ctrl+←↑↓→` | `resize-*` | 调整大小——scrolling 只调列宽（左右），dwindle 四向；`Shift` 微调仅 dwindle 生效 |
| `Cmd+Ctrl+=` | `equalize` | 全部等分 / 列宽重置 |
| `Alt+Tab` / `Alt+Shift+Tab`、`Cmd+]` / `Cmd+[` | `cycle-pane-next` / `-prev` | 循环 pane |
| `Cmd+L` | `toggle-layout` | scrolling ⇄ dwindle |
| `Cmd+T` | `toggle-float` | 浮动 ⇄ 平铺。按住 ⌘：拖中间移动，拖四边沿该轴缩放，拖四角双轴缩放（对边不动），光标会提示；⌘+右键拖动从右下角缩放 |
| `Cmd+S` | `scratchpad` | Scratchpad 终端 |
| `Cmd+Shift+B` | `file-manager` | 文件管理器（[yazi](https://github.com/sxyazi/yazi)）在新 pane 里以焦点 pane 的目录启动；在别的目录退出则原位开终端 |
| `Cmd+B` | `new-browser` | 浏览器 pane（WebKit），打开 `browser-home` |
| `Cmd+K` | `clear-terminal` | 仅终端 pane：清屏并清回滚（ghostty 的 `clear_screen`） |
| `Cmd+Shift+L` / `Cmd+R` | `web-focus-address` / `web-reload` | 仅焦点在浏览器 pane 时：地址栏 / 重新加载（其它 pane 放行这些键） |
| `Cmd+Shift+[` / `Cmd+Shift+]` | `web-back` / `web-forward` | 仅浏览器 pane：后退 / 前进 |
| `Cmd+=` / `Cmd+-` / `Cmd+0` | `web-zoom-in` / `web-zoom-out` / `web-zoom-reset` | 仅浏览器 pane：页面缩放（终端字号键不受影响） |
| `Cmd+Shift+O` | `web-open-external` | 仅浏览器 pane：用系统默认浏览器打开当前页 |
| `Cmd+N` / `Ctrl+Tab` / `Ctrl+Shift+Tab` | `web-new-tab` / `web-next-tab` / `web-prev-tab` | 仅浏览器 pane：标签页。`Cmd+W` 关当前标签（最后一个标签关 pane）；⌘+点击链接后台新标签；`window.open` 开新标签 |
| `Cmd+Shift+E` | `web-extensions` | 仅浏览器 pane：扩展菜单（安装 / 启停 / 从 Chrome 导入） |
| `Cmd+1…5` | `goto-workspace-N` | 切换工作区（`workspaces > 5` 时补 `Cmd+6…9,0`） |
| `Cmd+Shift+1…5` | `move-to-workspace-N` | 把 pane 移到工作区并跟随 |
| `Cmd+Shift+Space` | `toggle-bar` | 顶栏显示/隐藏 |
| `Cmd+Ctrl+Shift+Space` | `theme-picker` | 主题选择器 |
| `Cmd+Ctrl+Space` | `next-background` | 背景选择器 / 下一张 |
| `Cmd+Backspace` | `toggle-opacity` | 透明度开关 |
| `Cmd+Shift+Backspace` | `toggle-gaps` | Gaps 开关 |
| `Cmd+Shift+K` | `keybind-help` | 速查表 |
| `Cmd+Alt+Space` | `main-menu` | 主菜单 |
| `Cmd+,` | `open-settings` | 打开 `config.toml`（存在 ghostty 配置时一并打开） |
| `Ctrl+Cmd+F` / `Cmd+Esc` | `toggle-fullscreen` / `exit-fullscreen` | 非原生全屏（隐藏 Dock 与菜单栏） |

与 Omarchy 的两处有意偏移：调整大小用 `Cmd+Ctrl+方向`，因为 `Cmd+-`/`Cmd+=` 在所有 macOS 终端里都是字号键；`Cmd+K` 用于清屏（`clear-terminal`）而不是开速查表——速查表改为 `Cmd+Shift+K`（`keybind-help`，同样可改键）。

macOS 菜单栏的 Shell / Pane 菜单只列了少数动作的默认快捷键；标签不随改键变化，但快捷键本身遵守 `[keybinds]`（解绑或改键后的组合不再从菜单触发）。速查表（`Cmd+Shift+K`）永远反映当前键位表。

## 控制面（命令行与 AI agent）

**命令行这一侧一律说英文**：`--help`、`describe --json`、报错、提示、给 MCP 宿主的工具描述全是英文——读它的主要是 agent，而 agent 之间的通用语是英文。应用界面则备有英文与简体中文两套：默认跟随系统语言，在 `config.toml` 里写 `[general] language = "en"` 或 `"zh"` 可以钉死它。日志、协议标识符、配置键与 pane 句柄在两种语言下都是英文。

QuickTerm 在 `~/Library/Application Support/QuickTerm/` 下监听一个 Unix domain socket，并随包提供 `quickterm` 命令行。快捷键能做的，命令行都能做；在这之上还有一层名词-动词层，它的定规是**只给绝对设值，绝不 toggle**——agent 看不到状态，重试一次 toggle 会把自己撤销。

```sh
quickterm install-cli --alias qt     # 软链到 /usr/local/bin，不可写则 ~/.local/bin —— 永远不弹管理员密码
quickterm describe --json            # 整个控制面的机器可读 schema；agent 每个会话读一次即可
```

CLI 解析、`--help`、`describe --json`、安全分级与 MCP 工具表**全部从同一张命令表生成**，所以这层表面不可能漂移。

```
quickterm state | list | get | action <wm-action> | describe | version
quickterm pane      new | close | focus | move | swap | set | resize | capture-text
quickterm browser   open | goto | reload | close
quickterm workspace goto | set | set-layout | equalize | clear | count
quickterm screen    new | close | move | focus | set
quickterm app       get | set
quickterm spec      dump | validate | apply
quickterm events    poll | follow
quickterm notices   list | ack
quickterm agents    list
quickterm hooks     install | uninstall | status
quickterm input     send-text
quickterm mcp
```

每个 pane 的环境里都已经有 `QUICKTERM_SOCKET` / `QUICKTERM_PANE` / `QUICKTERM_SCREEN` / `QUICKTERM_WORKSPACE` / `QUICKTERM_TOKEN` / `QUICKTERM_PANE_TOKEN`，所以 `-t @self` 零配置就能用。

### 一次摆好一整个工作区

要摆好一整个工作区，用 `spec apply`，别发 N 条 `pane new`：N 条命令 = N 次重排、N 次动画、N 个失败点，中途失败还会留下一个谁也说不清的半成品。spec 是一次算完、一次落地。

```sh
cat > dev.json <<'JSON'
{ "schema": "quickterm.workspace/1", "layout": "scrolling", "visibleColumns": 3,
  "columns": [
    {"panes": [{"cwd": "~/proj", "cmd": "nvim ."}]},
    {"panes": [{"cwd": "~/proj", "cmd": "npm run dev", "hold": true}, {"cwd": "~/proj"}]},
    {"panes": [{"kind": "browser", "url": "http://localhost:3000"}]}],
  "focus": {"column": 0, "row": 0} }
JSON

quickterm spec apply -f dev.json -t :4 --dry-run   # 只打印 diff，一个字节都不改
quickterm spec apply -f dev.json -t :4            # 默认 --into-empty：非空工作区一律拒绝
```

`spec dump` 打印的就是那份 spec 本身（不套响应信封），所以 `dump → 改字段 → apply --reuse` 是个闭环：对得上的 pane 原地留着，跑着的 dev server 不会被重启。

### `[control]` 配置

```toml
[control]
# socket = true             # false 彻底不监听（quickterm 命令行与 MCP 都连不上）
# mcp = true                # false 时 `quickterm mcp` 直接拒绝服务（socket 仍可给你自己的命令行用）
# mode = "ask"              # off = 不监听 | readonly = 只读 | ask = 默认（"on" 是 ask 的别名）
# expose-browser = "token"  # token | always | never：谁能读到浏览器 pane 的网址与标题
# send-text = false         # quickterm input send-text：把文本当键盘输入送进一个终端 pane。
# capture-text = false      # quickterm pane capture-text：把终端 pane 屏幕上的文字读回给调用方。
```

`socket`、旧名 `enabled`、`mode` 是同一个监听器上的三个开关，**取最严的那个**：`socket = false`、`enabled = false`、`mode = "off"`，任何一个都等于彻底不监听。`mcp` 是单独一档，因为两者的攻击面不同：你完全可能自己要用命令行，却不想让任何 MCP 宿主（以及它读到的每一段网页 / CI 日志）连进来。`mcp = false` 时 `quickterm mcp` 直接拒绝服务，并在错误里点名是哪个配置键拒绝的；socket 仍然照常给你自己的 shell 用。

**刻意没有"免确认"这一档**：确认闸门只能靠 `off` / `readonly` 绕开，写错一个值也只会回落到 `ask`。

配置里**所有布尔键**（这一段以及别处）都认 `true` / `1` / `yes` / `on` 与 `false` / `0` / `no` / `off`（大小写无所谓）。表外的写法一律**不猜**：那一行不生效，保留声明的默认值，并在日志里写一条点名键与值的告警——所以 `socket = off` 是真的关掉监听，而不是悄悄留在"开"上。

### pane 里的 agent，以及背后的钩子

QuickTerm 能看出一个 pane 里的 AI agent 在干什么——在想、在跑工具、**在等你**、跑完了、失败了——并且用三种方式说出来：
横跨 pane 上内边距的一条状态条（那个 agent 一旦在等你，底色就换成 `strip-attention`）、原本就有的红点与工作区小药丸，
以及 `quickterm agents list`，好让另一个 agent 在打断你之前先读一眼。状态条在的时候，pane 的标题也画在它上面，
边框上的标题就让位——一个 pane 永远只有一处标题。

```sh
quickterm hooks status                 # 装了什么、装在哪
quickterm hooks install claude-code    # 和其它写操作一样，在 QuickTerm 里确认
quickterm agents list                  # 每个 pane 的 agent 在干什么
```

**安装器会写什么。** 一个小小的 `sh` 脚本放在 `~/.config/quickterm/hooks/quickterm-agent-state.sh`，外加在 agent
**自己**的配置文件里每个生命周期事件一条条目——Claude Code 是 `~/.claude/settings.json`，Codex 是
`~/.codex/hooks.json`，Gemini 是 `~/.gemini/settings.json`；Kiro CLI 单独一个文件 `~/.kiro/hooks/quickterm-agent-state.json`，卸载后里面没别的东西就整个删掉。每条都带 QuickTerm 的标记，`hooks uninstall` 只删带标记
的那些：你自己写的钩子一根手指都不碰。脚本里 `quickterm` 二进制的路径是**安装时写死的，绝不从环境变量里读**——钩子每
次提问都会跑，让项目的 `.envrc` 或者 Makefile 来决定跑的是哪个二进制，等于给任意代码开了一扇门。不在 QuickTerm 里时
（环境里没有控制 socket），脚本立刻 exit 0 什么也不做，所以同一条配置在 Terminal.app、VS Code、tmux 或 CI 里都无害。
也不会背着你装：`[agents] auto-install-hooks` 默认是 `ask`，而且每个 agent 每次启动只问一次。

**Codex：请加 `--no-daemon` 启动。** Codex 默认在一个共享的后台服务里执行钩子，这个服务由第一次运行 `codex` 的那个
pane 拉起，所以钩子分不出自己属于哪个 pane。QuickTerm 会丢弃不是来自 pane 自身进程树的事件，因此不加 `--no-daemon`
的 Codex 不显示状态（也不会显示到别的 pane 上）。`alias codex='codex --no-daemon'` 即可恢复。

**进程扫描会读什么。** 某个 agent 没装钩子时，QuickTerm 退而去"找"它——而这个兜底是故意近乎瞎的。它只走
**QuickTerm 自己的子孙进程**，留下一个 pid 和一个可执行文件名，拿这个名字比对规则文件里的 `process` 列表（以及拿解析后的路径比对 `process-path` 片段，为的是符号链接启动器），并在同一次
调用里把参数缓冲区丢掉。不读命令行，不读环境变量，不看别人的进程，不碰这个 app 进程树以外的任何东西。它至多只能得出
"这个 pane 里跑着一个叫这个名字的东西"，于是报的状态就是 `unknown`——这是诚实的答案。精确的状态只可能来自 agent 自己。

**规则文件是什么。** 哪个事件对应哪个状态、工具名和消息在钩子载荷的哪个字段，都写在 TOML 规则文件里——app 内置九份
（`antigravity`、`claude-code`、`codex`、`cursor`、`gemini`、`grok`、`kiro-cli`、`omp`、`pi`），`~/.config/quickterm/agents/*.toml` 里的会与它们一起加载，所以支持一个新 agent
是加一个文件，不是发一个版本。从钩子进到 QuickTerm 的字段只有一张白名单（事件名、session id、工具名、错误类型、消息，
以及 `tool_input` 里取值为字符串的条目），每个都截到 200 字符——绝不包括 transcript 路径、工作目录或文件内容。

**程序状态（OSC 7501）。** 任何程序都可以打印一条 OSC 7501 序列报告自己的状态
（`printf '\e]7501;state=working:app=cargo:progress=40\e\\'`），QuickTerm 把它显示在 pane 的状态带上
（`cargo · 运行中 · 40%`），和显示 agent 一样：`blocked` 发出和等批准一样的提醒，`done`
和 `error` 发一条普通通知。报告里写的是某个 agent（`app=codex`）时，它会喂给那个 agent 的状态，
但**钩子优先**：一旦听到过钩子，报告只能补充进度和消息，不能改状态，
也永远撤不掉钩子发出的提醒。这些记录在 `quickterm state`
里叫 `programs`。`[agents] program-status = false` 关掉它，所有报告都会被忽略。

### 安全姿态

- 读是静默的——但**没有继承 `QUICKTERM_TOKEN` 的调用方读不到浏览器 pane 的网址与标题**（`<redacted>`）。浏览器 pane 里装着用户已登录的会话，`quickterm state` 本身就是一个外泄面。
- 改是静默但**可见**的：状态栏闪一下（写明命令与自称来源 pane），完整记录在应用内的控制面活动日志里，布局类变更登记到 UndoManager（`Cmd+Z` 可回滚）。变更命令按来源限流；用户面前挂着模态对话框时，**所有**变更命令一律拒绝。
- 破坏性命令——也就是**会关掉用户的东西**的那些（`pane close`、`browser close`、`workspace clear`、`screen close`、`spec apply --replace`）——**在 QuickTerm 里按调用方 pid 与命令类确认一次**，这个答复记到本次启动结束为止。确认框里的进程名与 pid 来自内核（`LOCAL_PEERPID`），抄走 token 也伪装不了。`--force` **绕不过**它：`--force` 跳过的是 QuickTerm 自己那句「还有进程在跑」的提示，那是另一个提示框，也是它唯一能跳过的东西。
- **浏览器标签与终端屏幕。** `browser open | goto | reload | close` 驱动浏览器 pane 里的标签：`-t` 指 pane，`--tab` 指标签（1 起的序号、`#<id 前缀>`、`@active`、`@last`——全都能在 `state` / `get` 新增的 `tabList` 里读到）。换网址是绝对设值；关掉最后一个标签会关掉整个 pane，与 `Cmd+W` 逐字一致；没有 `QUICKTERM_TOKEN` 的调用方读到的逐标签标题与网址照样是 `<redacted>`，与 pane 级同一条规则（对这类调用方 `goto` 一律照常加载而不回一句「空操作」——否则「改了没有」就成了一个问网址的探测器）；网址与标题进应用内的活动日志，但**不进系统的统一日志**，那一份只记「哪一条变了」。`pane capture-text` 读的是终端 pane 此刻屏幕上的文字——它为什么比"读"管得更严，见下一条。
- `input send-text` 与 `pane capture-text` 是**两个独立的开关，默认都关**，批准了一个绝不等于批准另一个。`input send-text` 默认关闭，**等于在那个 shell 里打字**（可能是 root，也可能是一条活着的 ssh 会话）。打开之后：写调用方自己那个 pane 免确认（那个 tty 本来就是它自己的），但这一点要用继承来的、每 pane 一枚的 `QUICKTERM_PANE_TOKEN` **证明**——自报的 `QUICKTERM_PANE` 换不来豁免，服务端验不了它。写**任何**别的 pane 每次都要确认，**确认框里会列出要打进去的正文以及后面跟不跟回车**；控制字符一律拒绝，换行只能靠显式的 `--enter`。
- `pane capture-text` 被划成 `sensitive` 而不是 `read`：一个 shell 的可视区里可能有 token、刚敲进去还没回车的密码、私有代码。它要 `[control] capture-text = true`，调用方必须带着 `QUICKTERM_TOKEN`（浏览器打码用的同一枚），然后**按调用进程确认一次**——**没有"读自己那个 pane 免确认"的豁免**，因为一个进程本来也读不到自己 tty 的回滚缓冲。它拒绝 `--dry-run`（那个开关在别处同时意味着免确认，在这里就成了绕过闸门的后门），抓到的正文只回一次，不进任何日志。
- `--cwd` 被 macOS 隐私规则挡下来时（受保护的 `~/Desktop` / `~/Documents` / `~/Downloads` 而没有「文件与文件夹」授权）**不再静默成功**：响应里带一条 `cwd_denied` 告警，写明路径、原因与怎么授权；`--require-cwd` 则把它变成错误，而且一个 pane 都不建。`spec apply` 同样如此。浏览器 pane 从不消费 `--cwd`，所以告警与 `--require-cwd` 都不会落到它头上。
- 连接必须与 QuickTerm 同 uid（`LOCAL_PEERCRED`）；socket 0600，目录 0700。**绝不监听 TCP，也绝不做转义序列通道。**
- **`QUICKTERM_TOKEN` 是来源证明，不是权限边界。** 每次启动只有一枚、注入每一个 pane，所以它只能回答"这条命令来自**某个** QuickTerm pane"，绝不跳过任何确认。`QUICKTERM_PANE_TOKEN` 每 pane 一枚（`HMAC(每次启动的密钥, paneID)`），能回答前者答不了的"来自**哪一个** pane"——但它同样不是权限边界，全控制面只用在一处：`send-text` 的自写豁免。

真正的威胁不是这台机器上的别的用户，而是**被利用的代理**：pane 里的 agent 读到一个被投毒的网页 / README / CI 日志，然后被指使去跑 `quickterm` 命令。所以确认闸门从第一版就在，而不是留给"v2"。

### 报错：看 `code`，别看退出码，更别看话术

报错一律是 stderr 上的 JSON，带一个稳定的 `code` 和一个 `exit`。**退出码是故意粗的**——光退出码 5（`denied`）底下就有五个 code，而它们要你做的事正好相反：

| `code` | 发生了什么 | 值不值得重试 |
|---|---|---|
| `denied` | 有人在 QuickTerm 的确认框里按了**拒绝** | 也许——但去问用户，别原地重试 |
| `disabled` | 某个开关是关的：`mode = "off"` / `"readonly"`、没启用的敏感命令、`mcp = false`，或者调用方没带 `QUICKTERM_TOKEN` 就调 `pane capture-text` | 不值得，除非用户改配置；`hint` 里写明是哪个开关 |
| `cwd_denied` | `--require-cwd` 撞上一个 macOS 不肯交出来的目录——**什么都没创建** | 不值得，除非拿到「文件与文件夹」授权 |
| `limit` | 结构上的上限或下限：浏览器 pane 的标签数、工作区的 pane 数、最后一块屏幕 | 不值得，除非先关掉或腾出点什么 |

`cwd_denied` 与**成功**响应里 `warnings[]` 中那个 `cwd_denied` 拼写得一模一样，这是故意的：同一件事的两种报法——命令照样往下走时是告警，`--require-cwd` 说别走时是报错。新 code 只会往后追加。

### MCP

`quickterm mcp` 是一个 stdio MCP 服务，15 个粗粒度工具**由同一张命令表生成**（手写的那份两个版本之内必然漂移）。

```sh
claude mcp add quickterm -- /usr/local/bin/quickterm mcp
codex mcp add quickterm -- /usr/local/bin/quickterm mcp
quickterm mcp --list-tools | jq -r '.tools[].name'
```

工具注解（`readOnlyHint` / `destructiveHint` / `idempotentHint`）是从每条命令的安全分级**机械映射**出来的，宿主因此能自动放行读、对破坏性调用弹确认——这是在 QuickTerm 自己的闸门之外、独立的第二道闸。MCP 这一层没有任何自己的特权：每次调用走的都是同一条 socket、同一套确认与限流。

### 老实说的限制

- 短句柄（`t7`/`b3`）只在 QuickTerm 这一次运行期间稳定；跨重启唯一稳定的身份是 pane 的 `id`（UUID）。
- 你设的 pane 标题是**钉住的**：`state` / `list` / `get` 会标 `titleSet: true`，而标题仍归 shell 的 pane 干脆不带这个字段（`redacted` 用的是同一套约定）。`pane set --title` 会去掉首尾空白，只有空白的值与空字符串同义——把标题还给 shell，而不是钉上一个看不见、shell 再也改不动的名字。"改没改"看的是标题**有没有被接管**，不是字符串碰巧一不一样。
- `workspace.changed` 同时覆盖切换与改名，靠 `title` 字段分三种：**没有这个字段** = 切换 · **有名字** = 改成了这个名字 · **`""`** = 名字被清空。"没有"与"空"不是一回事。
- 事件只携带结构、标题与 cwd，**绝不携带 pane 的输出内容**。要读终端屏幕上的字，只有一道刻意留下的门：`pane capture-text`（默认关闭，按调用进程确认一次）。
- 有些变更会推进 `seq` 却没有类型化事件（`app set theme`、`screen set --fullscreen`）：你只知道快照过期了，得重新读一次 `state`。
- `events follow` 是给人和 shell 脚本的流；agent 应该用 `events poll --since` 长轮询。
- MCP 工具表约 64 KB 的 schema —— 那是每次会话都要付的上下文税，而 CLI 不调用就不占一个 token。所以：交互式的一次性控制用 MCP，批量组合用 CLI。
- `spec apply` 不搬窗口（要搬用 `screen move`）；落刀之后才失败会如实报 `partial_apply`，绝不假装什么都没发生。

完整的 agent 文档（寻址语法、退出码表、经验法则）：[`docs/agents/quickterm-cli.md`](docs/agents/quickterm-cli.md)。

给 agent 的即插即用说明：把 [`docs/agents/AGENTS.quickterm.md`](docs/agents/AGENTS.quickterm.md) 复制到你项目根目录当 `AGENTS.md`，你的编码 agent 就能驱动 QuickTerm。

## 配置

`~/.config/quickterm/config.toml` —— 首次按 `Cmd+,` 会生成带注释的模板；保存即热重载。

```toml
# 每个配置项只在 Sources/Config/ConfigSchema.swift 那张注册表里声明一次，这一段就是它。
# 配置项按功能分组 —— 一个分组 = 设置界面的一个 tab。

[general]
# language = "auto"  # auto = 跟随系统 | en | zh —— 只管界面；日志与命令行永远是英文，系统自己画的文字跟随 macOS
# confirm-system-quit = true  # 系统注销、重启或关机且有 pane 打开时先弹窗确认（弹窗前已先落盘保存历史与会话；false = 系统终止时直接保存退出）

[appearance]
# theme = "tokyo-night"  # 或 "ghostty"：不覆盖配色，完全跟随 ghostty 配置
# pane-opacity = 0.92    # pane 背景透明度（0.5–1.0；非激活基准，文字不受影响）
# active-opacity = 0.98  # 激活 pane 背景等效透明度（0.5–1.0）
# bar-opacity = 0.75     # 顶部状态条背景透明度（0–1）
# divider-opacity = 0.2  # dwindle 分隔细线不透明度（0–1；0 隐藏，1 实线）
# inactive-blur = 2.5    # 非激活 pane 磨砂背景（> 0 开启；0 关闭）
# overlay-blur = 0.2     # Agent 列表、主菜单、快捷键速查等弹出层背景高斯模糊强度（0–1；0 关闭，默认 0.2 即 20%）
# pane-padding = 8       # pane 内终端四边留白（pt，0–32；默认 8）
# pane-gap = 5           # 每 pane 每边留白 pt（0–20；相邻间距 = 2×gap；scrolling / dwindle 一致）
# pane-title = true      # 把标题画在 pane 上边框上（只显示手动设过的标题，最长 20 字）
# workspace-title = true # 起过名的工作区胶囊显示名字而不是序号（最长 12 字）
# swap-animation-duration = 0.5  # Cmd+Shift+方向键交换 pane 时的滑动动画秒数（0–3；0 = 不要动画）

[workspace]
# workspaces = 5       # 1–10
# visible-columns = 2  # scrolling 每屏可见列数（1–6；未设置走主菜单选择）

[terminal]
# file-manager-command = "yazi"  # 文件管理器程序（Cmd+Shift+B 在新 pane 里运行；名字或绝对路径，lf/ranger 亦可）
# watch-ghostty-config = true     # 保存 Ghostty 配置文件（~/.config/ghostty/config 等）后自动重新加载，已打开的 pane 也会更新；关掉后改为手动按 Cmd+Shift+,
# zmodem = true                   # 识别终端里的 sz / rz（ZMODEM）握手，弹出目录/文件选择框并在 pane 浮层显示上传下载进度；关掉后原样透传字节流

[browser]
# home = "https://www.google.com"                # 浏览器 pane（Cmd+B）打开的首页
# search = "https://www.google.com/search?q=%s"  # 地址栏输入非网址时的搜索模板（%s = 关键词）
# user-agent = "safari"                          # 伪装成 Safari（Google 登录页拒绝嵌入式浏览器）；"webkit" = 不伪装；或填自定义 UA
# inspectable = false                            # 浏览器 pane 的 Web Inspector（右键"检查元素"）
# tab-bar = "always"                             # 标签条：always = 始终显示（默认）；auto = 只有一个标签时隐藏
# tab-width = 200                                # 标签最大宽度 pt（40–600）
# tab-min-width = 80                             # 标签最小宽度 pt（40–600）；放不下时标签条横向滚动
# extensions = true                              # 浏览器 pane 加载 WebExtensions（Chrome Web Store 安装 / 从 Chrome 导入；macOS 15.4+）
# download-dir = "~/Downloads"                   # 浏览器 pane 下载落盘目录（支持 ~；目录不存在时回退 ~/Downloads）
# link-opener = "browser-pane"                   # 终端 ⌘+点击链接：browser-pane = 在浏览器 pane 打开（有则用最近激活的，无则新开）；system = 系统浏览器

[agents]                    # 识别 pane 里的 AI agent；进程扫描只看 QuickTerm 自己的子进程
# detect = true                                  # 识别终端 pane 里的 AI agent（钩子、OSC 回退、进程扫描）
# enabled = ["antigravity", "claude-code", "codex", "cursor", "gemini", "grok", "kiro-cli", "omp", "pi"]   # 要用的规则 id 列表（内置九个；~/.config/quickterm/agents/*.toml 可覆盖或新增）
# hook-detail = "lifecycle"                      # tools 会多装 Pre/PostToolUse（每次工具调用多一个进程），并把已装的钩子改写成同一档
# auto-install-hooks = "ask"                     # 某个 pane 第一次跑起一个还没装钩子的 agent 时：ask = 每个 agent 问一次 | always = 直接装 | never = 不装
# info-strip = true                              # 每个终端 pane 顶部常驻一条独立状态带（有 agent 或设过标题时才画内容；与内边距无关）
# strip-height = 16                              # 状态带高度（pt，0–40；0 = 不预留）
# strip-font-size = 11                           # 状态带文字大小（pt，8–24）
# strip-background = "#414868"                   # 状态条底色（#rrggbb）：闲置 / 工作中 / 完成 / 未知都用它
# strip-attention = "#f7768e"                    # 状态条在「等你动手」和「出错」时的底色（#rrggbb）
# strip-text = "#c0caf5"                         # 状态条上文字的颜色（#rrggbb）
# program-status = true                          # 读取 pane 里程序发出的 OSC 7501 状态并显示在状态栏；关掉后忽略所有报告

[notifications]              # 谁在等你；红点 / 角标 / 计数统计的是「需要你动手的 pane」，不是通知条数
# system = "inactive"         # inactive = 只在你没在看那个 pane 时弹系统通知 | never = 从不弹
# system-body = "composed"    # never | composed = 只放 QuickTerm 自己写的句子（默认） | always = 也放程序原文（通知中心会留存）
# dock-badge = true           # Dock 图标上的红色数字
# pane-mark = true            # pane 上边框右上角的红点（悬停显示通知标题）
# workspace-count = true      # 工作区标签上的 ●N
# bell = "ignore"             # ignore = 一声裸铃不算通知（默认） | info = 当成一条 info 通知
# command-finished = "long"   # never | long = 只报超过 10 秒的（默认） | always —— 靠 OSC 133，需要 shell integration；取代引擎自己的 notify-on-command-finish 几个键，那些不再生效
# done = true                 # agent 跑完一轮时，若那个 pane 不在你眼前，发一条 info 通知；info 从不计入 Dock 角标
# diagnostic-log = false      # 把通知/agent 状态的每一步写到 ~/Library/Logs/QuickTerm/diagnostics.log（只记标题不记正文），用于排查横幅/角标为何不出现

[updates]                   # 自动更新：从 GitHub Releases 取；只检查时状态栏右侧会亮一个图标
# check = true               # 启动时以及之后约每天一次，到 GitHub Releases 查是否有新版本；install = true 时即使关掉这一项也会检查
# install = false            # 发现新版本后在后台下载，退出 QuickTerm 时自动安装（隐含 check）；状态栏图标会提示「退出或重启以完成更新」

[restore]                   # 重启后恢复每个终端 pane 的输出；退出时刷新，关闭 pane 时删除
# content = true             # 退出时保存每个终端 pane 的输出（含颜色）；全屏程序不保存；false = 立刻删除已保存的内容
# lines = 5000               # 每个 pane 保存的回滚行数（100–50000），另加屏幕本身；每个 pane 上限 4 MiB
# encrypt = true             # 用 AES-GCM 加密保存的内容，密钥存在登录钥匙串
# agent-resume = true        # 退出时还在运行的 AI agent，重启后在那个 pane 里提供恢复

[keybinds]                  # 动作 = "修饰键+键"；"none" 解绑。动作 id 见 Cmd+Shift+K
# new-terminal = "cmd+return"
# toggle-float = "cmd+shift+t"
# file-manager = "cmd+shift+b"
# new-browser = "cmd+b"

[ghostty]                   # 任意 Ghostty 选项，原样透传，最高优先级
# cursor-style = block
# font-size = 13
```

**旧写法永远有效。** 这些键原先都摊在文件顶层（`theme = …`、`browser-home = …`），`[control]` 里叫 `enabled`；每一种旧写法都照收不误，不警告、不啰嗦 —— 你现有的 `config.toml` 一个字都不用改。上面这份是全新安装会生成的样子：`[browser]` 段里去掉了 `browser-` 前缀（段名已经说了），`[control] enabled` 改叫 `socket`（被开关的本来就是那个 socket 监听）。新旧同时写了的话新名赢，只有 `socket`/`enabled` 例外 —— 那一对取**更严**的那个（见上面的 `[control]`）。

修饰键写法：`cmd`/`command`/`super`、`shift`、`alt`/`option`/`opt`、`ctrl`/`control`。键名：单个字符，或 `left` `right` `up` `down` `return` `tab` `space` `backspace` `escape`。一个动作一个组合 —— 覆盖会替换掉该动作的全部默认键。

### 引擎配置是怎么合成的

Ghostty 的配置按五层合成，后者覆盖前者：

1. libghostty 内置默认值
2. QuickTerm 内置兜底（`ghostty-default.conf`：Monaco 15（中文映射到苹方 PingFang SC）、Builtin Pastel Dark 主题、copy-on-select、1 亿行 scrollback、option-as-alt 等）—— **仅当你完全没有 Ghostty 配置文件时**加载；一旦有了自己的配置，这一层整体让位
3. **`~/.config/ghostty/config`** —— 按 Ghostty 原生规则加载，含 `config-file` 递归包含。字体、光标、滚动、shell 集成、终端级 `keybind =` 全部生效。引擎自己的 `auto-update` / `auto-update-channel` 两个键不生效：由 QuickTerm 的 `[updates]` 节决定。
4. QuickTerm 覆盖层（`~/Library/Application Support/QuickTerm/engine-overlay.conf`，切主题时重写）：当前主题的配色与 palette、`window-padding-x/y`、`background-opacity`、`unfocused-split-opacity`，以及 `window-vsync = false`（见故障排查）。`theme = "ghostty"` 时只保留 padding。
5. `config.toml` 的 `[ghostty]` 段，追加在最后。

Ghostty 加载器有个特点：经 `config-file` 包含进来的文件是在第 4、5 层**之后**才应用的，所以写在包含文件里的配色会压过 QuickTerm 的主题。想让主题生效，配色请放在顶层 `~/.config/ghostty/config`，或干脆交给 QuickTerm。

### 文件与目录

| 路径 | 用途 |
|---|---|
| `~/.config/quickterm/config.toml` | QuickTerm 配置（热重载） |
| `~/.config/quickterm/themes/<name>/{colors.toml, backgrounds/}` | 自定义主题；与内置同名时覆盖内置 |
| `~/.config/quickterm/backgrounds/` | 自选壁纸，全主题共用 |
| `~/.config/ghostty/config` | 你的 Ghostty 配置，原样复用 |
| `~/Library/Application Support/QuickTerm/` | `engine-overlay.conf` 与 `state.json`（v5：屏幕、布局、终端目录、浏览器标签；`state.pre-v5.json` 是升级前的备份） |

## 故障排查

- **Zig 拉依赖报 400 / HttpConnectionClosing** —— Zig 的拉取器不走系统代理。先让 `scripts/build-ghosttykit.sh` 把 Zig 装好（会停在拉依赖那步），再跑 `scripts/fetch-zig-deps.sh`（用 curl 预取并灌进 Zig 缓存），然后重跑构建脚本。
- **链接报大量 undefined symbol（`_sigaction` 等）** —— Xcode 26 SDK 的 `libSystem.tbd` 缺 arm64。`scripts/build-ghosttykit.sh` 会自动打 SDK overlay；务必用脚本构建，不要手动 `zig build`。
- **`cannot execute tool 'metal'`** —— 安装 Metal Toolchain（见环境要求）。
- **`xcodebuild` 找不到 `GhosttyKit.xcframework`** —— 先跑 `scripts/build-ghosttykit.sh`，再 `xcodegen generate`。
- **背景选择器里只有「选择图片…」一格** —— 主题壁纸不进 git；跑 `scripts/fetch-themes.sh` 后重新构建。
- **开了几百个 pane 之后新终端全部失败** —— macOS 26 对已废弃的 `CVDisplayLink` 有登录会话级配额。QuickTerm 注入 `window-vsync = false` 绕开；若你手动改回 `true` 又撞上配额，注销重登即可恢复。

每一条的来龙去脉见 [`docs/porting-notes.md`](docs/porting-notes.md)。

## 架构一段话

AppKit 掌管状态与生命周期，SwiftUI 只做渲染。`MainWindowController` 是窗口管理状态的唯一拥有者，分派所有动作；布局是不可变值类型（scrolling 画布用 `ScrollingStrip`，dwindle 用 Ghostty 的 `SplitTree`），所以工作区就是一个值数组，持久化就是 `Codable`。Ghostty 嵌入层（`Sources/GhosttyEmbed/`）移植自 Ghostty 自家 macOS 应用（MIT），QuickTerm 的改动以 `// QuickTerm：` 注释标记。重叠 pane 上的悬停与点击焦点判定走模型几何（`HoverOcclusion`）而非 AppKit `hitTest`，所以按住 `⌘` 时浮出的拖拽源覆盖层抢不走焦点；`⌘` 拖拽的目标判定用 `hitTest`，命中非 surface 时按 z 序做几何回退。

- 设计方案：[`docs/superpowers/specs/2026-08-31-quickterm-design.md`](docs/superpowers/specs/2026-08-31-quickterm-design.md)
- 移植笔记与环境坑：[`docs/porting-notes.md`](docs/porting-notes.md)
- 验收清单：[`docs/acceptance/`](docs/acceptance/)

## 致谢

- [Ghostty](https://github.com/ghostty-org/ghostty)（Mitchell Hashimoto）—— 终端引擎与 `Sources/GhosttyEmbed/` 的嵌入代码（MIT）。
- [Omarchy](https://github.com/basecamp/omarchy)（DHH 与贡献者）—— 设计、键位以及 22 套主题与壁纸（MIT）。

## 许可

MIT，见 [`LICENSE`](LICENSE)。Ghostty 与 Omarchy 的资产保留各自的 MIT 许可与版权声明。

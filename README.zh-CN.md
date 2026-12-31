# Cairn

<p align="center">
  <a href="https://github.com/sonald/cairn/actions/workflows/product-quality.yml"><img src="https://github.com/sonald/cairn/actions/workflows/product-quality.yml/badge.svg" alt="Product quality checks" /></a>
  <a href="LICENSE"><img src="https://img.shields.io/badge/license-MIT-blue.svg" alt="MIT License" /></a>
</p>

<p align="center"><a href="README.md">English</a> · 简体中文 · <a href="https://cairn.sonald.me/">Cairn 官网</a></p>

**Cairn** 是一款 macOS 原生应用，用来读别人写的代码。你可以追踪符号、调用者和 Git 历史，它不编辑你的源码，也不在你的仓库里检出任何东西。（CodeInsight 是 Swift package 和模块名。）

![Cairn 0.5.0 打开一个 Rust 文件，左侧是大纲，右侧是所选方法的三个调用者，都标着 Verified](site/assets/tour-reader.webp)

## 为什么再做一个代码工具

编辑器是为改代码设计的。Cairn 用在动手之前，也就是弄清一个陌生项目怎么运转的那几个小时。它借鉴了 Source Insight，另外做了三件事：

- **结果会说明是怎么找到的。** 从源码推断的标为“推断”，经语言服务器确认的标为“已验证”。索引之后文件变了，或者缺少依赖，也会直接告诉你。
- **不用检出就能打开任意 commit。** 浏览旧版本，或拿它和工作区对比，当前分支和没提交的改动都保持原样。
- **下次能接着读。** 阅读轨迹保留你探索过的每条分支，阅读集把源码和笔记一起冻结，重新打开项目时都还在。

你也可以用自己配置的模型针对代码提问。这是可选的，上面三件事都不依赖它。

## 下载

[下载最新预览版](https://github.com/sonald/cairn/releases)，需要 macOS 14 或以上、Apple 芯片。免费，MIT 许可，不用注册。

预览版还没有经过 Apple 公证，首次打开会被 macOS 拦下。请到“系统设置 → 隐私与安全性”点“仍要打开”，或者[自己构建](#构建与运行)。

## 适不适合你

- **语言：** Rust、Python、TypeScript/TSX、Go 有索引，并可选用语言服务器分析。Swift 只有索引。C/C++、Java 等其他语言只有语法着色，不能跳转。
- **平台：** 没有 Windows、Linux 和 Intel Mac 版本。[iPhone 和 iPad 版](iOS/README.md)需要自己从源码构建。
- **编辑：** 有意不做。请和你的编辑器一起用。

发现问题或缺了什么，欢迎[提 issue](https://github.com/sonald/cairn/issues)，附上能复现的公开仓库最有帮助。

## 功能详情

- Rust、Python、TypeScript/TSX、Go、Swift 语法索引、符号与可组合项目查询。
- 跟随符号或所在函数的 Context 窗口，支持值绑定的类型预览与固定。
- 可选 rust-analyzer、Pyright、typescript-language-server、gopls 分析，明确显示来源和限制。
- 只读 Git 快照、比较、带分支的阅读轨迹、冻结阅读集、书签与项目会话恢复。
- AI 面板：用你配置的模型（OpenAI 兼容或 Anthropic API，或经 Sign in with ChatGPT 使用你的 ChatGPT 套餐）回答关于当前快照的问题。模型只能通过 Cairn 的只读工具读代码（读文件、搜索、优先由语言服务器回答的符号查询、Git 历史与改动），并知道你正打开哪个文件、看到哪几行。它的阅读步骤折叠在回答上方的一行里，展开后读过的代码可点击在阅读区打开。选中代码后点行号旁的图标或按 `⌘I`，可以针对这段代码提问。
- 导读面板：跟随当前文件，模型用同一套工具阅读后写出文件是怎么搭起来的——有哪些流程（可逐步播放）、各部分负责什么、时序图和值得追问的问题。导读引用的每段代码都按文件的真实行核对过，点击即在阅读区打开。导读按文件内容保存在本机，文件改动后标为过时。
- 在**视图 → 面板 → 导读 → 主题导读**中提出项目问题，或引用选区、当前符号。点步骤可跨文件高亮源码，离开主线探索后可返回原步骤，退出可回到起点。每条路线和进度都保存在本机。引用文件变化或无法核验时仍能读旧稿，可刷新项目后重新生成。点“存入阅读集”可一起冻结解释和源码。默认使用“规划检索”，向主模型请求检索词并预读源码。“快速规划”在线索充分时跳过规划请求，补读关键条件，写作遇到临时服务错误或无响应时自动重试一次。遇到排他性总结时，可能额外请求同一主模型对照异常分支复核一次。只有另选 Jev 筛查才会把引用的源码、路径和初稿解释发给 TypeSafe Jev。[验证方法与限制](docs/product.md#code-journey-on-macos)。
- 经 ssh 阅读另一台机器上的目录（文件 → 打开远端目录…，`主机:/绝对路径`），不用克隆到本机：认证交给系统的 `ssh`，Cairn 只读访问远端文件，无需建立本地工作树。冻结到阅读集的源码摘录和生成的导读会保存在这台 Mac 上。文件树、阅读、搜索、大纲、项目符号、句法层 Context、AI 提问与导读可用。工作区的精确分析把语言服务器放在远端主机的 `bwrap` 沙箱里运行，只在远端写 `${XDG_CACHE_HOME:-~/.cache}/cairn` 下的缓存；Git 历史和历史 commit 的精确分析不可用。
- 多项目窗口、可配置快捷键、代码字体与连字、Light/Dark/SI Classic 主题及随附与自选的 base16 主题、中英文界面。
- 只读 Markdown、Jupyter Notebook、受限 HTML、图片、PDF 和 UTF-8 文本预览。Markdown 保留内嵌 HTML 的标题、段落和表格，图片等比缩放，远程图片在后台下载，到达前显示替代文本。配置、脚本，以及 C/C++、Java、JS 等未分析语言按语法着色。

历史 commit 的精确分析在 Cairn 自有的检出目录中进行（每个窗口一份，关窗即删），并借用工作区的 `node_modules` 与虚拟环境；切换 commit 时若只有 commit 与配置内容变化，语言服务器原地跟随而不重启。清空检出目录时会保留其他 Cairn 进程正在使用的目录。已发出的查询等候回复超时后，下一次查询仍可使用同一个语言服务器。

## 安全、网络与隐私

分析默认使用 Safe 模式：语言服务器不能联网，Rust 构建脚本与 proc macros 关闭。分析之外，打开 Markdown 预览会下载其中链接的 http 和 https 图片。用户明确信任项目后可以开启这些分析步骤，并允许向项目 `target` 目录写入，网络仍关闭。语言服务和依赖需已存在于本机。缺少依赖时，点状态栏的精确分析会给出当前分析单元的安装命令；有 `Cargo.lock` 的 Rust 项目可点“下载依赖”运行 `cargo fetch --locked`；有 `go.sum`、没有 `vendor/` 的 Go 模块则对仓库外的清单副本运行 `go mod download`。这两种下载都由用户点击触发。TypeScript 与 Python 的安装会运行包脚本，Cairn 只复制命令并打开终端，不代为执行。

把主题导读分享为网页时，会向 github.com 请求一次，确认引用的提交是否公开。如果不存成文件而是生成链接，在你登录 GitHub 后，网页会上传到你自己账号里的私密 Gist；令牌只能读写 Gist，存放在钥匙串。拿到链接的人都能看到网页。cairn.sonald.me/j/ 上的阅读页在读者的浏览器里从 GitHub 读取内容，自己不保存。打开别人分享的导读而本机没有对应代码时，可以用本机的 git 从 GitHub 下载那一个提交；只在你点击后下载，不使用已保存的登录信息，也不运行仓库里的 hook 和 filter。

AI 提问发往“设置 → AI”中配置的地址，API 密钥存放在钥匙串；选 ChatGPT 套餐时发往 api.openai.com，登录令牌存放在钥匙串。在设置中保存服务商即表示同意：对打开的项目提问或生成导读时，代码片段、提交说明、历史改动和还没提交的改动，以及阅读区打开的文件名和可见行号，可能发往该服务商。切换服务商后在原对话中追问，新的服务商会收到仍保留的对话历史，包括先前的工具结果。历史工具省略作者字段，并去除提交说明中带邮箱的尾注。文件名表明可能含密钥的文件（如 `.env`、私钥）不会列给模型或供其读取；你自己选中的代码仍会发送。回答不加载远程图片或其他资源。联网搜索默认关闭；打开并保存 Tavily 密钥后，AI 提问可以搜索网页，每次搜索前显示搜索词，经你同意才发送到 Tavily（api.tavily.com），打开的网页由 Cairn 直接访问，不带 Cookie。在“设置 → AI”选定评分服务并保存密钥后，打开 Rust、Python、TypeScript、JavaScript 或 Go 文件的 Overview 会把该文件的代码（已去掉注释、文档字符串和空行）发送到所选的那一个服务：TypeSafe Jev（api.typesafe.ai）、OpenAI Decisions（api.openai.com）或 Cloudflare Clef（api.cloudflare.com），由它判断骨架保留哪些函数和语句；本机只保存评分。没有密钥时 Overview 只用本地规则，不联网。

## 构建与运行

应用支持 macOS 14+。构建统一使用 Xcode 27.1（27A9275）、随附的 Swift 6.4、Homebrew libgit2，以及构建 AI 辅助程序所需的 Rust 工具链（rustup）；本地检查与 CI 校验同一工具链，配置见[开发说明](docs/development.md)。

```bash
brew install libgit2
CAIRN_LIBGIT2=brew bash scripts/make-app.sh
open .build/distribution/Cairn.app
```

使用静态、关闭网络的 vendored libgit2 打包：

```bash
bash scripts/vendor-libgit2.sh
bash scripts/make-app.sh
```

本机有 Apple Development 证书时默认用它签名，否则用 ad-hoc 签名。Developer ID 签名、公证和 staple 需要独立配置与验证。不要手工编辑 `Sources/CLibGit2Vendored` 的生成文件。

## 开始阅读

1. 打开项目，Cairn 自动识别其中的 Rust、Python、TypeScript、Go、Swift 源码（一个都没有的项目，如纯 C 仓库，以只浏览方式打开：文件树和着色预览，不做分析）。`⌘P` 查找文件；前缀 `>`、`@`、`#`、`:` 分别查询命令、文件符号、项目符号和行号。单击文件大纲中的符号即可跳转，Python 的模块级常量和变量也可这样定位。`⌃⌘S` 不输入名字即可按种类或模块浏览整个项目的声明。
2. 单击符号更新 Context。值绑定可以预览其类型；`⌘` 单击仍打开绑定声明，`⇧⌘` 单击或 `⌃⌘J` 打开类型。索引里没有声明、只解析到被点名字的导入、或根本不认识该标识符时，精确分析就绪后 `⌘` 单击打开语言服务器给出的定义，包括依赖文件。`ps.get()` 中点 `ps` 解析接收者，点 `get` 才解析方法。
3. 从 Relations 继续阅读，并查看结果的来源与验证证据。冻结结果或轨迹为阅读集，保存源码与解释。
4. 重新打开项目恢复阅读现场。新项目拥有自己的窗口；再次打开已打开的项目会激活其窗口。

上述均为默认快捷键，设置 → 快捷键显示当前绑定。单击文件打开可复用的预览标签，双击或 Keep Open 将其保留。字体、连字和折叠只改变显示，复制仍保留原始源码。Overview 把 Rust、Python、TypeScript、JavaScript 和 Go 文件按源码顺序显示为骨架（主线上的函数保留关键语句，其余函数只列签名），行号是对应的源码行；在骨架上复制得到的是骨架文本。

源码索引当前识别 `.rs`、`.py`、`.ts`、`.tsx`、`.go`、`.swift`（Swift 没有 Exact），JS/JSX 在主阅读区有完整、结构、概览三档，但不进索引、没有 Exact；声明文件及其他变体扩展名不等于完整源码分析模式；依赖中的 `.d.ts`、`.pyi` 作为跳转目标只读打开并高亮，但不建索引。着色预览按语法、节或缩进折叠，Markdown 预览按标题折叠；HTML 和纯文本文档不折叠。非源码预览不提供关系、书签、比较和搜索控件。Exact 结果依赖 provider 能力与本地环境，“已验证”不代表掌握全部运行时行为。

`⇧⌘F` 打开项目搜索面板：`lock await same:fn`、`lock OR mutex`、`-path:tests/`、`in:code` 可组合文本、路径和语法区域。查询历史随项目恢复，`⌥⌘G` / `⇧⌥⌘G` 逐条浏览结果。详见[查询行为与当前验收限制](docs/product.md#搜索选项)。

## CLI

```bash
swift build --product codeinsight
.build/debug/codeinsight --help
.build/debug/codeinsight index /path/to/project --stats
.build/debug/codeinsight search 'lock await same:fn -path:tests/' --project /path/to/project --json
.build/debug/codeinsight resolve src/main.rs:12:9 --project /path/to/project --type-hop
```

行/列从 1 开始，列按 UTF-8 字节计数。支持的选项与语言见各子命令的 `--help`。

## 开发文档

从[文档索引](docs/README.md)进入：

- [当前产品行为与限制](docs/product.md)
- [架构与源码入口](docs/architecture.md)
- [构建、排障与性能复现](docs/development.md)
- [测试选择与验证规则](docs/testing.md)

按受影响行为选择验证；完整产品与性能门禁用于明确需要的扩大验证。仓库工作规则见 [AGENTS.md](AGENTS.md)。旧里程碑要求已归并到现行文档，历史通过 Git 查询。

## 许可证

第一方源码使用 [MIT](LICENSE)。vendored tree-sitter 运行时和语言 grammar 保留上游许可证与来源说明，见各目录的 `LICENSE`、`VENDORED.md`。内置 base16 主题的 MIT 许可证见 `Sources/CodeInsightReaderCore/Themes/LICENSE`。读取远端目录捕获流所用的 Zstandard 1.5.7 解码部分按 BSD 许可使用，见 `Sources/CZstd/LICENSE`，来源见 `Sources/CZstd/VENDORED.md`。应用链接 libgit2（GPL-2.0 附链接例外）：发布包从 `Vendor/libgit2` 静态链接，`scripts/vendor-libgit2.sh` 把它的 `LICENSE` 放在该目录；`CAIRN_LIBGIT2=brew` 打的包把 Homebrew 的 libgit2 及其链接的库复制到 `Contents/Frameworks`。

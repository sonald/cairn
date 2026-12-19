# Cairn for iPhone and iPad

iOS / iPadOS 17+ · Apple Silicon · SwiftUI、UIKit、PDFKit、WebKit

从仓库根目录运行以下命令。首次准备需要 Xcode、CMake、XcodeGen 和网络。构建脚本仅改动 iOS 的构建目录和生成工程，不替换 Mac 打包用的 libgit2。

```sh
brew install cmake xcodegen
bash scripts/ios-prepare.sh
open iOS/Cairn.xcodeproj
```

选择 Cairn scheme 和 iPhone 或 iPad 模拟器运行。真机调试需要在 Signing & Capabilities 中选择自己的开发团队。默认标识为 `me.sonald.cairn.ios`，如已占用请改为可签名的标识。工程由 [project.yml](project.yml) 生成，新增源文件后运行 `xcodegen generate --spec iOS/project.yml`。重新生成会覆盖手动修改的工程设置。

## 试读

1. 选择“浏览示例项目”，展开 runner，打开 main.rs。在底栏打开文件大纲，点 main 跳到第 4 行。点标识符查看声明与调用关系。长按文本可复制、添加书签或提问。
2. 点行号切换书签，点旁边的三角折叠。顶部切换完整、结构和概览。点概览行返回对应源码。查找时展开折叠、恢复完整源码。阅读工具菜单可聚焦当前作用域、标记多个名称、跳转匹配括号或扩大选区。底栏后退、前进，长按前进可选择分支。
3. 在“项目操作”中打开“搜索项目”，输入 `println path:runner/`。可修改条件标签，按文件查看结果，跳转后在底部逐条切换。点“冻结为阅读集”保存摘录和笔记，原文件发生变化后仍可查看或导出 Markdown。书签依据内容校验，文件变动后可重新定位。快速打开支持文件名、`>` 命令、`@` 文件大纲、`#` 项目符号和 `:` 行号。
4. “保持打开”将文件留在侧栏。“在旁边打开”把当前源码留作对照。宽屏使用侧栏和检查器，紧凑宽度使用逐层导航和可拖动面板。设置中可调整字体、连字、主题和外接键盘快捷键。应用语言跟随系统的单个 App 语言设置。

## 工程与数据

每次保存阅读记录时，Cairn 在设备上原子写入项目会话，再更新受文件保护的备份。暂时无法读取时，解锁设备后点“重试”。遇到损坏或主文件丢失时，若有可读备份，可点“从备份恢复”。损坏的原件另存为独立的 .corrupt 文件。遇到不支持的版本时请使用兼容版本打开。保护期间关闭项目或切换到后台均不会保存空记录。

- 通过“文件”选择本机或文件提供商的目录。应用保存目录授权书签，授权失效后重新选择目录。工作区只读，文件变动后使用“重新加载项目”。Git 功能要求文件提供商能读取完整的 .git 目录。支持提交、分支、标签、逐行追溯、历史快照、两个提交之间或提交与工作区的比较。在历史列表中长按选择比较基准。差异支持选择变更文件和点按行号跳转，宽屏左右对照。
- 共用 Core、TreeSitterKit、Rust / Python / TypeScript / Go 提取器、Engine、Git、ReaderCore 和部分 AI 与快捷键源码。用 Xcode 静态库目标隔离桌面进程依赖。工程内置四种语言的示例，来源为 goldset/fixtures。预览支持 Markdown、Notebook、受限 HTML、图片、PDF 和 UTF-8 文本。已去除移动版单独设置的文件大小、遍历条数和搜索展示上限。仍受可用内存、共用引擎的超大文件降级及差异截断规则影响。
- 本地项目使用语法分析。暂不提供本地及历史提交 Exact，也不在手机上安装编译工具链或执行项目脚本。桌面端 Dash 服务没有移植。符号文档可以从源码签名、注释和文档字符串提取。
- AI 复用 Mac 的文件、搜索、符号和 Git 工具。提问或生成导读时，代码片段、路径、Git 提交说明、差异和保留的历史可能发送给所选服务商。切换服务商后继续提问也会携带历史。设置评分密钥后，概览会向评分服务发送代码。密钥存入钥匙串。导读、对话和阅读摘录保存在设备上，可能含远端源码。ChatGPT 登录依赖回环回调，尚未在真机验证。

## SSH 与远端精确分析

1. 选择“打开远端目录”，填写主机、端口、用户及绝对路径。支持密码和 OpenSSH / PEM 密钥。首次连接请独立核对主机 SHA-256 指纹。最近目录保留主机、用户名、目录和排除规则，关闭项目后不保留密码和私钥。远端不提供 Git 历史。
2. 目录浏览只需要 SFTP。首次遍历分块计算哈希，源码与配置按预算缓存，预览和被逐出的内容按需读取并校验。SFTP v3 时间戳精度为秒，同一秒内保持大小不变的修改可能在增量重载时漏掉，遇到这种情况可关闭后重新连接。首次打开大型远端仓库的耗时取决于传输量。
3. 点源码标识符，在“上下文”确认启用远端精确分析。也可在项目设置中启用或停止。支持定义、类型、引用、实现、调用方、被调用方及悬停文档。可用查询取决于服务器协商的能力。点击结果打开源码或只读依赖页。悬停没有结果时回退到源码文档。开启后 AI 可在当前快照上优先使用语言服务器。
4. Linux 主机需要允许 SSH 执行命令，安装 Bash、bubblewrap 和相应语言工具，并允许 bwrap 创建用户及网络命名空间。iOS 与 Mac 共用探测脚本、LSP 协议、位置换算、分析会话与提供程序。iOS 以 libssh2 连接，每种语言复用当前分析单元的服务器，切换单元时替换；重新加载项目时重新建立分析会话。缺少沙箱时不启动服务器。依赖缺失时提供可复制的命令，应用不代为下载。
5. 工具在沙箱内禁用网络，主机根目录只读，缓存写在远端用户缓存目录的 cairn 子目录下。iOS 与 Mac 的缓存及进程租约分开，防止一方停止另一方的服务器。设置中可清除该项目的 iOS 远端缓存。Rust 默认禁用构建脚本与过程宏。请只对可信项目显式开启，授权按主机指纹、用户和路径保存。打开 Rust 文件后可在项目设置中切换当前分析单元的 Cargo 特性。

## 检查

```sh
xcodebuild -project iOS/Cairn.xcodeproj -scheme Cairn \
  -destination 'generic/platform=iOS' CODE_SIGNING_ALLOWED=NO build
xcodebuild test -project iOS/Cairn.xcodeproj -scheme Cairn \
  -destination 'platform=iOS Simulator,name=iPhone 17' -parallel-testing-enabled NO
```

[远端集成测试说明和实测范围](Integration/README.md)列出了真实 SSH 验证所用的工具和样例。没有配置专用 SSH 测试账户时，远端 UI 用例跳过。

本地 UI 测试使用 iPhone 的紧凑导航，执行大纲跳转、轨迹、搜索和冻结摘录。iPad 另行检查侧栏与阅读区。仓库 Mac 检查仍遵循 docs/development.md 中指定的工具链。

## 第三方代码

准备脚本校验 libgit2 1.9.6、libssh2 源码和 OpenSSL 3.6.2 二进制的 SHA-256。OpenSSL XCFramework 来自 Lakr233/openssl-spm，libssh2 使用 Lakr233/libssh2-spm 2.0.3 对应的上游提交。下载内容缓存在 iOS/.build。libgit2、libssh2、OpenSSL、tree-sitter 及各语言语法的许可文件会复制到应用包。主题许可在 Themes/LICENSE。图标复用 Mac 应用的 CairnMark，执行仓库图标生成器时加 `--ios` 可生成不透明的 iOS 图标。

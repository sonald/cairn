# 验证策略

测试要保护长期成立的机制和真实故障边界。普通功能以少量集成场景和原生交互验收为主，不为每个方法、按钮、配置值建立一份同构测试。

## 如何选择

| 改动 | 最小验证 |
| --- | --- |
| 文档、注释 | 链接与差异检查；不跑 Swift 测试 |
| 颜色、文案、布局、菜单展示 | 必要静态检查，加原生应用中受影响流程；不新增常量快照 |
| 普通功能 | 一条穿过实际模块边界的主要旅程，必要时补一个失败分支 |
| 字节/字符坐标、投影、折叠、区间运算 | 固定种子的生成输入、不变量和独立参照实现；保留已知反例 |
| 缓存、存储、会话恢复、异步切换 | 集成验证输入边界、损坏恢复、取消和过期结果隔离 |
| LSP、子进程、Git | 协议/进程/仓库集成验证；不以模拟对象的调用次数代替结果 |
| 性能 | 有性能风险时用少量代表样本；发布或明确回归才运行完整性能门禁 |

先写出可能破坏的行为，再选择测试。没有新的改动、失败或未解风险，相关检查通过后就结束。不要因为新增一个功能默认运行全套；不要用测试数量或覆盖率代替价值判断。

## 运行命令

Swift 检查前先运行 `bash scripts/check-toolchain.sh`（见[开发说明](development.md)）；工具链不符先终止，不把环境错误混入测试失败。固定版本不会消除宿主系统、字体、窗口服务或 LSP 的差异；远端通过必须由对应 Actions 完成结果确认。

```bash
bash scripts/ci.sh --help                    # 各域包含什么
CODEX_SANDBOX=1 bash scripts/ci.sh engine exact # 域可以组合，只执行选择的域
swift test --filter byteAndUTF16MappingPreservesScalarBoundariesAndRanges
```

沙箱内直接运行 `swift test` 时，使用 `ci.sh` 在 `CODEX_SANDBOX` 下的同一组 SwiftPM 参数。`CODEX_SANDBOX` 只用来选择这些参数，不表示测试获得了原生交互权限。原生 AppKit 测试还需要宿主窗口和剪贴板服务；若执行环境限制这些服务，先记录环境失败，再在获准的宿主环境只重跑受影响用例，不修改断言或扩大为全套重跑。

域选择只缩小执行范围；SwiftPM 发现测试时仍可能编译其他测试目标。

`ci.sh` 从当前构建发现用例，核对每批完整成功摘要，并单独隔离需要新进程的测试（规则见脚本注释）。本地并行运行时，刷新进程级字体环境（`ReaderFontResolver.shared.refresh()`）的测试，与经注入验证会被刷新打断的锚点校正测试，都标记 `.readerFontEnvironment` 互斥执行：刷新后已挂载的 Reader 会按设计丢弃排队校正，直到宿主重新应用设置，而测试不会重新应用。App 测试目标有同名的一把锁（每个测试目标是独立进程，两把锁互不相干）：刷新或注册字体、改写 `UserDefaults.standard` 参数域字体偏好的测试，与实测会因此多测量一次的两个阅读集测试持有它；字体注册测试在放锁前注销字体并等刷新落地，因为注销触发的刷新是异步的。并发搜索的同步 gate 场景放在串行 suite 中，但仍和其余引擎检查处于同一批；等待上限不能超过用于证明行为的阻塞或计时器间隔，以免等待放宽后掩盖回归。

检出目录并发与 LSP 发送/取消的回归在独立子进程中复现中途暂停与半成品状态，见 [CheckoutRootTests](../Tests/CodeInsightGitTests/CheckoutRootTests.swift) 的 `checkoutConstructionAndCleanupInSeparateProcesses` 与 [CodeInsightExactTests](../Tests/CodeInsightExactTests/CodeInsightExactTests.swift) 的 `lspClientBoundsBackpressuredWritesAndRetiresThePartialFrame` 等用例。

测试进程不写用户的索引缓存（见 `IndexCache` 的注释）；需要跨进程热缓存的 harness 和脚本显式设置 `CODEINSIGHT_INDEX_CACHE_ROOT`。直接 `open` 打包应用做原生验收时仍写用户的索引缓存，需要隔离时同样设置该变量。测试和 self-test 的 `UserDefaults` suite 命名规则由 `ci.sh static` 检查。

AI 测试（`CodeInsightAITests`）启动真实的 `cairn-ai` 辅助进程，连接测试内回放 `Fixtures/*.sse` 的本机 HTTP 服务器（2026-11-18 从 `deepseek-v4-pro` 录制，思考模式开启，OpenAI 兼容与 Anthropic 各两轮：先并行调用两个工具，再作答）；覆盖的场景见 [CodeInsightAITests](../Tests/CodeInsightAITests/) 中的用例名。真实服务商不在测试里调用。

概览评分的请求（Jev、OpenAI Decisions 和 Cloudflare Clef 各自的地址、请求体与回复解析，分成几个请求时的合并与整体失败）、重试与按服务分开的缓存在 [ScoringClientTests](../Tests/CodeInsightAITests/ScoringClientTests.swift)（`URLProtocol` 桩，只用假密钥，失败输出不打印鉴权头），阅读区接线在 `ReaderSkeletonTests`，骨架评分不变量在 `SkeletonScoreTests`。各家请求体的形状和问题数上限在 `SkeletonTests`。真实服务不在测试里调用。

远端目录的测试不连 ssh：`SSHTransport` 的命令前缀换成把参数交给本机 zsh 的命令，对临时目录跑同一段远端脚本；`RemoteSnapshotTests`（`engine` 域）核对各脚本路径与本地 `WorktreeSnapshot` 一致，`RemoteProjectTests`（`app` 域）走打开到断线重连与会话恢复的完整旅程。本机 PATH 上有 `zstd` 时默认路径断言为 zstd，否则为 gzip。真机冒烟 `realHostCapturesAgreeAcrossScriptPaths` 默认跳过，只有显式设置 `CAIRN_SSH_TEST_TARGET=主机:/绝对路径` 时连接该主机，只读不写。

日常 GitHub CI 按改动路径选择域（见 [checks.yml](../.github/workflows/checks.yml)），文档不会触发 Swift 全套。产品语料质量和性能工作流改为手动触发，避免每个 PR 下载完整语料、安装全部语言工具链并重复运行性能测试。

镜像中存在 `rust-analyzer` 的 rustup 代理不代表组件可运行，所以 CI 安装组件后先执行 `rust-analyzer --version`，避免等到 LSP 集成测试才发现环境缺失。

## 删除与保留测试的取舍

以断言实现细节为主的用例（颜色、字体、尺寸、文案和默认值快照，简单透传与枚举转换，已被完整场景覆盖的重复小例子）不保留，视觉效果由原生交互验收判断；输入校验、配置持久化、真实事件路由以及换行、选择、复制、滚动锚点、折叠投影和字体更新的集成回归保留。

保留的测试不是仅因名字带 integration 或 native：

- `FoldTopologyTests`、`ReaderProjectionTests`、`ProjectionDeltaTests`、`ReadonlyDisplayMapOracle`、`DecorationComposerTests` 等保护折叠、投影、坐标和样式合成不变量；已有生成输入和独立参照实现继续使用。
- `ByteUTF16MapTests` 将两个例子整合成一个确定性属性测试：42 个 Unicode 输入 × 5 种检查点步长，以 Swift 原生 Unicode 编码计数为独立参照，检查全部合法/非法偏移、双向转换和全部范围端点组合。覆盖空串、组合字符、代理对、ZWJ emoji、换行和长输入，无新增依赖。
- `SessionCodecTests`、`SessionRestoreTests`、`BookmarkStoreTests`、`RecentProjectsStoreTests` 保护存储边界、版本兼容、损坏恢复和已有用户数据。
- `SnapshotSwitchTests`、`ExactCoordinatorTests`、`ReaderDerivedDataStoreTests`、reflow 系列保护取消、过期结果、窗口切换和主线程交付。
- Engine、Git、Exact、extractor 中的缓存身份、快照读取、真实语法绑定、跨文件导航、协议解析及子进程清理是机制或集成测试；没有为了削减总数而删除。
- 原生窗口、TextKit、菜单和鼠标测试保留真实输入、几何、选择、生命周期等曾经出错的边界。目录名不能代表验证层级，`ReaderCoreTests` 中也存在原生 UI 集成。

## 原生交互验收与证据

当前仓库有原生组件集成和应用内部 self-test，但没有覆盖所有产品流程的外部端到端自动化。它们不能自动获得“真实用户端到端已通过”的结论。删除简单功能测试后，下面的交互验收仍由实际发布应用中的操作承担：

1. 打开项目和文件，经搜索/大纲/关系导航到目标，再前进后退，检查落点和阅读位置。
2. 在正文中点击、拖选、复制，折叠/展开并切换自动换行，检查文字、选择和锚点。
3. 经菜单或设置修改主题、字体、快捷键和面板，检查即时效果和重新打开后的保留。
4. 切换文件、快照和窗口，关闭再恢复会话，检查页面归属以及旧结果不会覆盖新页面。
5. 相关功能变更时验证 hover/上下文窗口、书签或 Reading Set 的完整入口到结果。

只执行与变更有关的流程。记录构建来源、操作步骤、预期/实际结果，以及 PASS / FAIL / SKIP / BLOCKED。VoiceOver 和语音相关验收按当前范围排除。

### 阅读工作流的跨模块验收

- 使用隔离的两次提交仓库，准备源码、配置、README、移动后改名的函数和循环调用。先搜索非索引文件，再切回符号查询。对比两个版本，检查候选位置和原始差异，展开调用到祖先节点并返回固定路径。用本仓库的 Swift 方法和重载样例检查候选。
- 书签自测需要独立的 `CAIRN_BOOKMARK_SESSION_URL`、`CAIRN_BOOKMARK_MARKDOWN_EXPORT_PATH`、`CAIRN_BOOKMARK_RAW_EXPORT_PATH`。用含多行源码的已提交文件验证漂移、确认、原始数据导出和重启。会话自测准备 main.rs、other.rs 和足够长的 third.rs。两个进程共用隔离的 `CAIRN_SESSION_SELFTEST_URL`、`CAIRN_SESSION_SELFTEST_DEFAULTS` 和 `CAIRN_SESSION_SELFTEST_EXPECTATIONS`。
- Mac 端用 `readingTransferRoundTripPreservesOrderAndMergesOnce` 检查重复摘录与笔记合并。跨端复查时将 Mac 导出的 JSON 导入 iPhone，改写笔记再导回 Mac。核对回答、重复摘录顺序、同位置合并和重复导入。另用 iOS 的 `SessionRecoveryTests` 检查不可读状态、原件和恢复。
- 导读测试只改被引用文件并重新打开。远端分别测慢读取、取消、断线后的缓存命中和未命中。模拟传输和脚本化 AI 只覆盖对应的进程边界，外部服务与文件选择器需独立验收。

## 新测试准入

新增测试必须能说清：它保护什么长期不变量或真实风险，为什么现有集成/属性测试不能覆盖，以及它失败后会改变什么决策。修复 bug 优先把最小反例放入已有机制测试；只有需要独立环境或不同失败边界时才新增用例/文件。属性测试的参照必须独立于被测算法，随机输入必须可复现。

不要为可逆的小调整增加实现镜像，不为增加数量复制语言、主题、按钮组合。测试删除后若失去唯一的真实故障防护，应保留或提升那一条检查；不能用“以后补 E2E”掩盖已经知道的高风险缺口。

## Code Journey on macOS

在指定工具链上先执行 `bash scripts/check-toolchain.sh`，再执行 `bash scripts/ci.sh static app reader`。单独回归时先运行 `bash scripts/build-ai-helper.sh`，再运行 `swift test --no-parallel --filter '[Jj]ourney'`。

集成测试从 Cairn 和 SwiftPM 检出的 swift-argument-parser 复制相关文件到临时项目，打开屏幕外原生窗口，使用实际 Rust helper 和本机模拟 OpenAI 服务。覆盖取消、失败重试、项目搜索、源码高亮、导航历史、支线返回、退出、冻结、恢复及引用变动后的拒跳。AI 层另用模拟 Anthropic 服务检查退稿修正和读取后内容变化。

手动复现时用一个尚不存在的目录运行 `python3 scripts/journey-provider.py --fixture cairn --project /tmp/journey-demo`。在独立开发包中打开副本，选择 OpenAI 兼容服务，填入脚本打印的地址和模型 `journey-cairn`。在问题前加 `[wait]` 测停止，加 `[fail-once]` 测重试。切换到命令行解析项目时用 `--fixture parser` 和模型 `journey-parser`。结束后停止本地服务。回放只验证交互和数据流，无法评价真实模型的选点和解释质量。

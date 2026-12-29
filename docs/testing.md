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

这些测试还把每次 AI 运行写进 `.build/ai-traces`：Cairn 发给辅助进程的每一行、每轮结束时收到的那一行、服务商收到的每个请求里的消息种类，按发生的先后排列。[check-traces.py](../scripts/check-traces.py) 让 TLC 判断 [AIRunProtocol.tla](../specs/tla/AIRunProtocol.tla) 是否允许每一段；不允许，就是模型或代码有一个错了。脚本同时把每段改成代码不会有的样子（结果发错轮次、一轮结束两次等），TLC 必须全部拒绝。`aRunCanBeInterruptedAnywhere` 用固定种子的随机提问、取消和重置来录更多顺序；实际交错仍随机器时序变化，所以失败时先看输出里标出的那个事件，再看录下的文件。没有覆盖：辅助进程中途退出之后、找不到辅助进程，以及没有录到的顺序。

语言服务器的管道用同样的办法核对：[LSPTraceTests](../Tests/CodeInsightExactTests/LSPTraceTests.swift) 让三个线程同时发请求和通知，中途取消、关闭，对面是随机慢读、反问、卡住或退出的 [unruly_server.py](../Tests/CodeInsightExactTests/Fixtures/unruly_server.py)；调用的开始和结果、服务器读到和写出的每条消息记进 `.build/lsp-traces`，TLC 判断 [LSPPipe.tla](../specs/tla/LSPPipe.tla) 是否允许。只记外部看得见的事，所以这几样查不出，要靠模型本身和 `lspClient…` 用例：谁拿着写锁、写了一半的消息（能看到的只有服务器读到乱码或连接断开），以及该很快返回的调用等到了期限才返回。

窗口显示哪个版本也这样核对：[WorkspaceTraceTests](../Tests/CodeInsightAppModelTests/WorkspaceTraceTests.swift) 随机打开、切换、刷新、关闭、后退到别的版本、打开别的版本里的书签，用真实的索引服务，但每次捕获和每段索引由测试决定何时返回、是否失败；四次里有一次是远端项目。每一步之后把 `AppModel` 的完整可见状态记进 `.build/workspace-traces`，TLC 判断 [WorkspacePublication.tla](../specs/tla/WorkspacePublication.tla) 是否允许。没有覆盖：换项目根目录、比较窗格、会话恢复。

多个 Cairn 进程共用的检出目录也这样核对：[CheckoutTraceTests](../Tests/CodeInsightGitTests/CheckoutTraceTests.swift) 用两个 `CheckoutStore` 当两个进程，随机领取、检出、释放、清理同两个目录，常常同时进行，中间有进程死掉、删不掉的文件和已经失效的使用者；每次调用的结果，以及停下来时磁盘上的样子，记进 `.build/checkout-traces`，TLC 判断 [CheckoutStore.tla](../specs/tla/CheckoutStore.tla) 是否允许。文件锁按打开的文件区分，不按进程，所以同一进程里的两个 store 也互相排斥。删除时忘了加锁这类错误要撞上几毫秒的空档才录得到，主要靠模型的 `FixManagementLock` 开关把关。没有覆盖：在创建目录的中途被杀（由 `checkoutConstructionAndCleanupInSeparateProcesses` 用真实进程测），以及换一个目标的依赖链接。

仓库信任也这样核对：[TrustTraceTests](../Tests/CodeInsightAppModelTests/TrustTraceTests.swift) 用两组 `TrustRegistry`、`SharedTrust` 和真实的窗口模型当两个进程，共用一份信任文件，随机开关窗口、切换版本、授予和撤销信任，常常同时进行；语言服务器是只记下何时启动、何时退出的替身，启动和退出都可能慢几毫秒。每次操作的开始和结束、每个受信任服务器的启动和退出，以及停下来时的文件和窗口状态，记进 `.build/trust-traces`，TLC 判断 [TrustRevocation.tla](../specs/tla/TrustRevocation.tla) 是否允许。两个进程的窗口只通过文件互相影响，所以每段录制按进程各核对一次，否则可能的顺序太多。没有覆盖：读写失败的信任文件、没能启动的监视，以及服务器崩溃后的自动重启（下一段有）。

一个窗口怎么启动、停放、重启和关闭语言服务器，也这样核对：[ExactTraceTests](../Tests/CodeInsightAppModelTests/ExactTraceTests.swift) 对一个 `ExactCoordinator` 随机切换版本、作废、清掉停放的服务器、向已崩溃的服务器提问（触发重启）、授予和撤销信任、清理检出目录、关闭，常常同时进行；检出目录和信任文件是真的，服务器是只记下何时启动、何时退出的替身，有时启动失败或拒绝切换。每个操作、每次启动和退出，以及每一步之后协调者手里有什么，记进 `.build/exact-traces`，TLC 判断 [ExactCoordinator.tla](../specs/tla/ExactCoordinator.tla) 是否允许。没有覆盖：几种语言或几个分析单元、远端项目，以及按内存占用清掉停放的服务器。

单个语言服务器会话的提问、切换版本、取消、关闭和崩溃后重启，也这样核对：[LSPSessionTraceTests](../Tests/CodeInsightExactTests/LSPSessionTraceTests.swift) 让几个线程对一个真实的会话随机做这些事，常常同时进行，对面是随机变慢、崩溃、回答“内容已变”的 [fragile_server.py](../Tests/CodeInsightExactTests/Fixtures/fragile_server.py)，重启有时失败。调用的开始和结果、服务器读到的每条消息和它那时手里的文件版本，以及停下来时的会话状态，记进 `.build/session-traces`，TLC 判断 [LSPSessionClient.tla](../specs/tla/LSPSessionClient.tla) 是否允许。没有覆盖：Pyright 和 TypeScript 等待切换完成的办法、服务器自己报告不可用，以及服务器卡住不答直到超时。

一次 AI 提问用掉多少预算、怎么结束，也这样核对：[AIRunBudgetTests](../Tests/CodeInsightAITests/AIRunBudgetTests.swift) 用真实的 `AIRun` 和辅助进程，让假的服务商随机查资料、交好的或坏的草稿、直接用文字结束、报错或不答，常常超过轮数或上下文的上限；每轮的用量、交回的结果里写的剩余轮数和结局记进 `.build/budget-traces`，TLC 判断 [AIRunBudget.tla](../specs/tla/AIRunBudget.tla) 是否允许。没交草稿时再催一次由测试代劳，导读、旅程和提问各自的催促和更正要看它们自己的用例。

辅助进程在服务商出错时重发一轮的规则，录制写在 Rust 里：[retry_trace.rs](../Helpers/cairn-ai/src/retry_trace.rs) 让服务商随机变慢、拒绝、说问题太长、中途断开或不答，同时随机提问、交结果、取消和关闭，记进 `.build/retry-traces`，TLC 判断 [AIRetry.tla](../specs/tla/AIRetry.tla) 是否允许。它和辅助进程的其他测试用 `cargo test --locked --manifest-path Helpers/cairn-ai/Cargo.toml --target-dir .build/cairn-ai` 运行，CI 里是 `helper` 任务。没有覆盖：真实的等待时长（测试里是 1 毫秒）、服务商要求的等待时间，以及 Anthropic 和 Responses 协议。

概览评分的请求（Jev、OpenAI Decisions 和 Cloudflare Clef 各自的地址、请求体与回复解析，分成几个请求时的合并与整体失败）、重试与按服务分开的缓存在 [ScoringClientTests](../Tests/CodeInsightAITests/ScoringClientTests.swift)（`URLProtocol` 桩，只用假密钥，失败输出不打印鉴权头），阅读区接线在 `ReaderSkeletonTests`，骨架评分不变量在 `SkeletonScoreTests`。各家请求体的形状和问题数上限在 `SkeletonTests`。真实服务不在测试里调用。

远端目录的测试不连 ssh：`SSHTransport` 的命令前缀换成把参数交给本机 zsh 的命令，对临时目录跑同一段远端脚本；`RemoteSnapshotTests`（`engine` 域）核对各脚本路径与本地 `WorktreeSnapshot` 一致，`RemoteProjectTests`（`app` 域）走打开到断线重连与会话恢复的完整旅程。本机 PATH 上有 `zstd` 时默认路径断言为 zstd，否则为 gzip。真机冒烟 `realHostCapturesAgreeAcrossScriptPaths` 默认跳过，只有显式设置 `CAIRN_SSH_TEST_TARGET=主机:/绝对路径` 时连接该主机，只读不写。

日常 GitHub CI 按改动路径选择域（见 [checks.yml](../.github/workflows/checks.yml)），文档不会触发 Swift 全套。产品语料质量和性能工作流改为手动触发，避免每个 PR 下载完整语料、安装全部语言工具链并重复运行性能测试。

镜像中存在 `rust-analyzer` 的 rustup 代理不代表组件可运行，所以 CI 安装组件后先执行 `rust-analyzer --version`，避免等到 LSP 集成测试才发现环境缺失。

## 删除与保留测试的取舍

以断言实现细节为主的用例（颜色、字体、尺寸、文案和默认值快照，简单透传与枚举转换，已被完整场景覆盖的重复小例子）不保留，视觉效果由原生交互验收判断；输入校验、配置持久化、真实事件路由以及换行、选择、复制、滚动锚点、折叠投影和字体更新的集成回归保留。

能写成规律的小例子合并为一条固定种子的属性测试：Core 的区间、行表和标识表（`CoreBehaviorTests`），阅读设置、行差异、视口裁剪和局部引用（`ReaderCorePropertyTests`），导航历史与轨迹恢复（`NavigationPropertyTests`），LSP 分帧、位置换算和能力协商（`LSPPropertyTests`），搜索显示上限（`searchPanelCapsDisplayedMatchesAndReportsTrueTotal`）。合并前后在同一处代码引入小错误（比较取反、边界加一），原来能发现的必须仍能发现。只检查测试假对象、第三方库本身或只打印测量值的用例不保留。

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

### 主题导读的生成质量与速度

`goldset/journey/` 按项目存放问题、必须解释的事实、可替代的源码范围、事实之间的关系及禁止断言。每题可接受多条路线。以 `cairn01` 为例，普通流式回答中途停止的测试不能替代工具调用在途时按停止的测试。新增问题应在查看被测输出前按固定版本核对事实和行号。每条事实的 `any` 是一组可替代的关键行，`links` 中两个从零起算的下标指向事实，后接关系种类。测试证据只能说明断言写了什么。

#### 输入与运行

先按开发文档验证工具链，准备 SwiftPM 依赖和 Rust helper。脚本使用 `scripts/journey-projects.sh` 内的五个固定提交。Cairn 和 ArgumentParser 分别取自当前仓库和 SwiftPM 检出，cobra、mcp-python-sdk、ripgrep-14.1.1 取自 `CAIRN_CORPUS_ROOT`（默认 `~/.cache/cairn-corpora`）下同名 Git 仓库。导出到新目录，不带历史，不带工作区改动。准备与离线检查可以单独运行。

```sh
bash scripts/check-toolchain.sh
bash scripts/build-ai-helper.sh
bash scripts/journey-projects.sh
python3 -B -m unittest discover -s scripts -p 'test_journey*.py'
python3 -B scripts/journey_score.py --projects .build/journey-eval/projects --check-only
```

真实实验需要本机已登录 ChatGPT 的 Cairn 和可签名的相同开发身份。对照阶段还需单独配置 Jev 密钥。仅专用构建开启 `JOURNEY_EVAL` 和命令行入口。baseline 和 compare 会让 ChatGPT 阅读项目，C 组另向 Jev 发送问题和候选源码。judge 会把问题、导读、所引源码和参考证据发给 ChatGPT。只用获准发送的项目和可信、本机生成的任务文件。默认共 270 次生成，另有盲评和至多一次格式重试，消耗相应服务额度。report 离线执行。

```sh
bash scripts/build-journey-eval.sh
bash scripts/run-journey-eval.sh baseline
bash scripts/run-journey-eval.sh compare
bash scripts/run-journey-eval.sh judge
bash scripts/run-journey-eval.sh report
```

结果默认在 `.build/journey-eval/runs/`。可用 `JOURNEY_RUNS` 指向新的空目录。切换题库、快照、模型、程序、评分规则或并发度后使用新目录。默认并发为 10，可用 `JOURNEY_CONCURRENCY` 改变，三组保持一致。中断后已写入 result.json 的单元（含失败）会跳过，未写完的单元重新开始。评价输入有摘要保护，盲审重试保留失败文本。只在所有生成完成后执行 judge。原始记录可能含敏感代码，目录保留在本机，分发前核查内容。专用包使用了独立编译条件，正常运行无需此包。

#### 指标口径

- A 直接运行产品生成器。B 和 C 在同一套本地候选上取至多 8 段，用实际快照 read 的返回值填入初始上下文并登记本轮证据。B 按本地相关度选择，C 先让 Jev 批量判断至多 24 段的相关性。未命中时不预取，服务出错记作失败。三组可自由继续探索，生成请求不含参考事实。每次独立会话。每题三次，按种子 931 排序，先 A 再交错 B/C。
- 计时从索引就绪后开始，包含检索、排序、服务等待、模型、工具、复核与保存。单次预算 240 秒。输出记录中的 tools 是模型主动调用的工具数，预取另见 prefetched。每个 roundUsage 元组是 helper 报告的该轮输入 token（含历史）和工具参数字节数。输出字节没有包含推理文本，工具调用轮次不报告完整输出 token。无法据此换算账单。summary.json 包括项目和单次结果，summary.md 包括配对差、失败分母和 95% 区间。
- 离线验证路径、行号和引用文件 SHA-256，单独报告关键行交集、完整包含率、关系两端命中率和长引用。引用未命中人工参考范围时，可能是额外背景或另一条正确路径。命中也不能证明解释正确。
- 盲评器用独立、无工具的会话，只看原问题、导读步骤、逐段源码、参考事实与源码和禁止断言。逐步判断解释支持、相关性和衔接，逐题核对参考事实、禁止断言和严重错误。最后一步无后继，排除在衔接率外。盲评和生成使用同一模型，可能有共同偏差；检查 judge.json 的理由并回到原始代码抽检。发现重大错误必须逐条复核。
- 同题同序号配对，每题先合并重复，再对问题重采样。运行失败不计成功时延，计入完成率和全计划证据命中；语义评分缺失不当作通过。建议同时查看成功率、尾延迟和质量差异。A 先运行，无法完全排除服务时段、缓存与排队的影响。只有 B 对 C 比较能估计引入 Jev 后的额外变化。

### V1.2 同期对照

沿用 V1.1 的五份源码、题库和盲审规则。构建专用实验包后执行以下阶段。默认另存到 `.build/journey-eval/runs-v12/`，不覆盖旧实验。

```sh
bash scripts/run-journey-eval.sh v12
bash scripts/run-journey-eval.sh v12-judge
bash scripts/run-journey-eval.sh v12-report
```

前两个阶段会调用真实服务，最后一个阶段只读本机结果。A 是同期原版。D 使用主模型先生成检索计划，四路并行检索，预读至多 16 段，按缺失线索和首次读到的调用名再补至多 6 段。D 同时加强了交稿时对证据范围的要求。E 在 D 之上用 Jev 逐步检查解释和衔接。任一项低于 0.5 即标记所在步骤，按标记补读至多 6 段，再用独立请求只替换这些步骤。E 对 D 的差异包含判定和修订两部分。结果记录规划、回退、预读、判定和修订情况，工具轮次包含成功的规划请求。预读诊断只计初稿之前的读取，补读段数还包括修订阶段。

三组在每轮的 30 题中均衡交错，每种启动顺序分配五题。重复三轮，每题各组轮流排在第一位。比较同期 A，避免直接把跨时段的旧结果当作对照。核对未通过、超时、服务失败不从计划分母中移除。盲评输入不含组别、规划内容或 Jev 分数。运行用独立目录和预先冻结的任务文件，硬件和模型相同也无法消除服务队列和缓存造成的差异。

### V1.3 四组对照

按上面的准备流程构建专用包后，使用独立目录 `.build/journey-eval/runs-v13/`。前两项会消耗真实服务额度，第三项只复算本地结果。

```sh
bash scripts/run-journey-eval.sh v13
bash scripts/run-journey-eval.sh v13-judge
bash scripts/run-journey-eval.sh v13-report
```

A 为原版，D 为 V1.2 规划检索，F 为快速规划，G 在 F 上增加 Jev 风险筛查。30 题 × 3 轮 × 4 组共 360 次生成。每轮覆盖四组的 24 种顺序，另加 6 种轮换顺序，每个位置各组出现 7 或 8 次。各题的三轮中，同一组依次移到三个不同位置。主比较为 D 对 F 和 F 对 G。使用固定版本、独立目录和相同模型；评审不接收规划记录、组别、未修订标记或风险分数。

F、G 先用本地命中行校验显式标识符和邻近调用。足以组成多条查询时跳过规划请求，否则用短文本计划。planLocal 为真表示没有发送模型规划请求；planFallback 表示不可用的计划触发降级（含模型响应无可用词而采用本地线索）。计划用时包含生成本地提示的时间。V1.2 的 D 使用原有严格格式以保持对照；planFailure 仅记录非敏感类别。

G 将每步解释和衔接分别作为断言，询问 Jev 是否存在实质矛盾或影响关键结论的证据缺口，分数越高风险越大。阈值为 0.85，不可与 V1.2 的低支持度分数直接比较。按每步两个分数中较高的一个排序，最多修订两步。修订请求没有工具，不能替换证据范围或其他字段。revised 表示发起修订，patchSteps 是通过格式校验的步数（可含内容未变的回复），repairFallback 表示至少一个请求修订的步骤仍保留初稿。核验服务失败与修订回退分开统计。只给模型盲评最终导读，不把修订前的风险分数当作正确性标签。

### V1.4 快速规划恢复与补证

继续使用上面的固定题库和项目导出目录。专用包只调用用户已配置的 ChatGPT，不请求 Jev。前两项调用真实模型，最后一项只复算本地记录。默认目录为 `.build/journey-eval/runs-v14/`。

```sh
bash scripts/run-journey-eval.sh v14
bash scripts/run-journey-eval.sh v14-judge
bash scripts/run-journey-eval.sh v14-report
```

D 固定为 V1.2 规划检索，F 固定为 V1.3 快速规划。H 在 F 的首轮候选上检查缺少的条件、返回、配置、断言和调用两端，替换原来的补读策略。至多补 8 段、12 KiB；筛选候选并不能授权引用，仍须经过本轮真实 read 和保存前复核。生成指令也要求核对外层条件、常量的实际用途及测试能证明的边界。因此不能将变化单独归因于检索算法。

每组每题 3 次，共 270 个单元，种子 931。每轮六种顺序各五题，三轮每题每组轮流排在首位。H 只在写作阶段出现明确的 502、503、504、传输超时或连续 90 秒无可见进展时尝试一次恢复。每个单元 240 秒预算，包含首次失败、退避、重新读证和再次生成。误差来自评测器的轮询和实际服务排队。整次未交稿不补跑。

firstFailure 记录首次失败类别，无失败为空字符串；retries 是再次发起的请求次数，recovered 要求重试后成功且通过离线复核。阶段预取和自动补证数不含故障恢复时重开的范围，恢复另记 reopened。模型工具统计保留两次尝试。缺失的恢复记录不作为成功。计划生成不可用而直接探索归为 planFallback，不算写作恢复。若采样期间未发生真实服务错误，不以本机注入结果推算线上恢复率。

用 `swift test --no-parallel --filter 'AIJourneyTests|JourneyRetrievalTests'` 验证恢复和取证边界。实际 Rust helper 连接本地回放服务，分别注入 503、挂起、连续失败、鉴权和额度错误及退避期停止，核对新会话、重新读取、最多重试一次和旧任务不会复活。

### V1.5 总结可靠性

评估只使用[原题库](../goldset/journey)和[语义专项题库](../goldset/journey-semantic)。沿用上述项目和基准包。两套题分别生成、盲审和统计，不能用其中一套的分数填补另一套的失败。以下前四项使用 ChatGPT 额度；最后两项离线复算。

```sh
bash scripts/run-journey-eval.sh v15-original
bash scripts/run-journey-eval.sh v15-special
bash scripts/run-journey-eval.sh v15-original-judge
bash scripts/run-journey-eval.sh v15-special-judge
bash scripts/run-journey-eval.sh v15-original-report
bash scripts/run-journey-eval.sh v15-special-report
```

默认目录分别为 `.build/journey-eval/runs-v15-original/` 和 `.build/journey-eval/runs-v15-special/`。D 是规划检索，H 是 V1.4 快速规划，I 是 V1.5 快速规划。均衡轮换，三组每题三次。三组均不使用 Jev。I 组的条件约束和针对强断言的独立总结检查一起测试，不能单独估计其中某项的因果贡献。检查只对末步 connection 生效，候选反例按内容摘要复核；最终盲审只看读者可见的引用。结果中 conclusionChecks 和 conclusionReads 记录额外请求与读数。总结改写、检查不可用分别见 conclusionChanged、conclusionUnavailable。

手动调用 Python 脚本时，三组均使用 `--arms D,H,I`，原题和专项分别指定 gold 和 runs。评审为每条导读提供 conclusionSupported 和 conclusionReason。它们评价末步总结能否用整条路线的引用回答问题，独立于逐步解释、关键事实和衔接。比较前需确认各组已评数和成功数。评审和生成同源，不能把评审通过视作正确性证明。

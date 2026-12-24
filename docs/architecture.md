# 架构与源码入口

本文说明当前模块职责与长期不变量。它不要求为了符合图示再增加一层类型；改动应落在已有责任所在处，只有具体消费者需要时才引入新概念。

## 模块边界

| 模块 | 责任与入口 |
| --- | --- |
| CodeInsightCore | 内容/路径/快照身份、源码坐标、提取事实、解析候选和查询上下文。见 [ContentIndex](../Sources/CodeInsightCore/ContentIndex.swift)、[QueryContext](../Sources/CodeInsightCore/QueryContext.swift)。 |
| CodeInsightGit | Git 对象读取、工作区捕获与不可变快照。见 [GitSnapshot](../Sources/CodeInsightGit/GitSnapshot.swift)。 |
| TreeSitterKit、各语言 Extractor | 语法树访问和语言事实提取；抽取器输出纯模型，不操作 UI。 |
| CodeInsightEngine | 内容索引、SQLite 缓存、语言路由、候选解析、搜索与类型直达。见 [EngineSession](../Sources/CodeInsightEngine/EngineSession.swift)、[Resolver](../Sources/CodeInsightEngine/Resolver.swift)。每门语言的分析单元根与 profile 由 [ProfileDetector](../Sources/CodeInsightEngine/ProfileDetector.swift) 从 marker 文件推出。远端目录的 ssh 传输与快照是 [SSHTransport](../Sources/CodeInsightEngine/SSHTransport.swift) 与 [RemoteSnapshot](../Sources/CodeInsightEngine/RemoteSnapshot.swift)。 |
| CodeInsightExact | 子进程/LSP、provider、沙箱与信任。见 [ExactProvider](../Sources/CodeInsightExact/ExactProvider.swift)、[Sandbox](../Sources/CodeInsightExact/Sandbox.swift)；历史 commit 的检出目录是 CodeInsightGit 的 [CheckoutRoot](../Sources/CodeInsightGit/CheckoutRoot.swift)。各语言服务器共用 [LSPLanguageSession](../Sources/CodeInsightExact/LSPLanguageSession.swift)，语言差异是 `LSPLanguageSpec` 的策略点。新增 LSP 行为改共享会话，不在 provider 里复制会话代码。 |
| CodeInsightReaderCore | Reader 源文档、UTF-8/UTF-16 转换、投影、折叠、阅读规划、字体偏好和派生数据；Overview 骨架的提炼、评分服务的问题集、各家的请求体与按评分取舍在 [Skeleton](../Sources/CodeInsightReaderCore/Skeleton.swift)，问题与提炼走同一次遍历。 |
| CodeInsightAppModel | 项目与阅读状态、异步 Exact 协调、Context/Relations、轨迹、书签和会话保存。 |
| CodeInsightAI | AI 提问与文件导读。一次运行（工具循环、每轮消耗提示、轮数与输入预算及收尾、取消与过期轮次）在 [AIRun](../Sources/CodeInsightAI/AIRun.swift)，不含提问专属内容；对话、文件导读（以“交稿”工具结束一次运行）、作用于对话快照的只读工具、辅助进程连接和 ChatGPT 登录都建在它之上。模型写的 Python 脚本由 [AIScript](../Sources/CodeInsightAI/AIScript.swift) 运行：每段脚本启动一个 `cairn-ai script` 进程，脚本里的函数回到 Cairn 执行，和直接调用共用 [AITools](../Sources/CodeInsightAI/AITools.swift) 里查数据的部分。记忆分三个文件：[AIMemory](../Sources/CodeInsightAI/AIMemory.swift) 是每个项目一份的只追加日志，只有它写磁盘，写入和删除都在文件锁里；[AIMemoryCheck](../Sources/CodeInsightAI/AIMemoryCheck.swift) 只凭笔记里存的代码和当前快照判断笔记是否适用，结果不写回日志；[AIMemoryTools](../Sources/CodeInsightAI/AIMemoryTools.swift) 是 `recall` 和 `remember`。`AIConversationModel` 在回答完成后追加一条问答；日志放在哪里由窗口告诉它，没告诉就不保存，所以测试碰不到用户的目录。依赖源码按编号读取和引用（[AISources](../Sources/CodeInsightAI/AISources.swift)），能读哪些文件由 CodeInsightExact 的 [DependencyReader](../Sources/CodeInsightExact/DependencyReader.swift) 判断。本机文档的查询（[AIDocs](../Sources/CodeInsightAI/AIDocs.swift)）只经 AppModel 的 `DocumentationSource`，由 App 层在装有 Dash 时交给快照；页面用系统的 libxml2 截取条目并转成纯文本（[DocumentationText](../Sources/CodeInsightAI/DocumentationText.swift)）。联网搜索分三个文件：工具、限额和用户确认在 [AIWeb](../Sources/CodeInsightAI/AIWeb.swift)，搜索词与网址的检查是 [AIWebSafety](../Sources/CodeInsightAI/AIWebSafety.swift) 里的纯函数，Tavily 请求和取网页在 [AIWebClient](../Sources/CodeInsightAI/AIWebClient.swift)；只有 `AIConversationModel` 会把它交给快照。这些只在 macOS 编译。Overview 的评分（TypeSafe Jev、OpenAI Decisions 或 Cloudflare Clef，按设置里选的一家）在 [ScoringClient](../Sources/CodeInsightAI/ScoringClient.swift)，不经辅助进程。辅助进程 [Helpers/cairn-ai](../Helpers/cairn-ai/src/main.rs)（Rust，genai）持有对话历史并流式执行一轮模型请求，按 Cairn 给的阈值在两问之间清理旧工具结果；协议写在该文件开头。面板与设置页在 CodeInsightApp。 |
| CodeInsightReaderUI | AppKit/TextKit 2 渲染、原生选择/复制、重排、坐标命中与装饰。`ReaderTextView` 本体在 [CodeInsightReaderUI.swift](../Sources/CodeInsightReaderUI/CodeInsightReaderUI.swift)；其五个区域（概览标尺、同名高亮、括号匹配、块尾注释、重排视口）共享私有状态，留在同一文件。 |
| CodeInsightApp | 应用/窗口生命周期、菜单、面板、设置和用户动作接线。`--self-test-*` 自测在 [SelfTest/](../Sources/CodeInsightApp/SelfTest/) 中，随正式二进制发布。 |
| CodeInsightCLI | 使用相同引擎和 Exact 的命令行入口。 |

实际依赖以 [Package.swift](../Package.swift) 为准，哪些 target 不得导入 AppKit/SwiftUI 由 `ci.sh static` 检查。核心和模型层不能靠 `NSView` 或显示字符串承载业务身份。

## 身份与源码事实

`ContentIndexKey` 包含内容身份、语言模式、grammar 版本和 extractor 版本。同一内容可跨路径/快照复用提取结果；解析出的路径目标必须仍属于查询快照，内容相同不等于语义环境相同。

语言集合是快照的输出：`Snapshot.languages` 由捕获路径按后缀计算（符号链接与 gitlink 不计），只有工作区捕获会写入 `AppModel.projectLanguages`，commit 沿用当前集合。其余分类（session 路由、manifest 的 `detectedLanguage`、首帧覆盖计数）都按当前集合进行，所以 commit 中多出的语言是非源码预览，而不是没有 session 的源码。`ProjectIndexer.prepareSnapshots` 每个快照只读一遍文件、建一份 manifest，每门语言一个 `PreparedSnapshot`（提取单位），其中每个分析单元一个 session，共享同一 store 和同一次提取。`completeSnapshot` 在没有待提取或待装入的内容、且共享 store 自首帧会话建成后没有新增内容索引时直接返回首帧会话，否则为每个单元重建。单元划分见 [product.md](product.md)“项目、快照与窗口”：有 marker 目录包含该语言全部源码时取最浅的那个，否则每个源码归入最深的 marker 祖先或项目根。`ProjectIndexer.unitSessions` 每门语言把 manifest 走一遍，每个源码沿自身祖先目录查单元根表，交给最深的那个单元的 `SnapshotView`（代价与单元数无关），所以同一语言内每个文件恰好属于一个单元，各单元合起来就是全部源码；manifest 仍是整个快照，但项目文本搜索只扫 session 自己的活动文件（`SnapshotContentSource.searchIncludes`），所以多单元不会把同一命中列两次。Exact 的 profile 前缀等于所在单元根。`AnalysisProfileID` 不含单元路径，同一语言两个单元身份相同时整门语言回退为一个项目根单元。

`DeclarationFacet.visibility`（`public`/`restricted`/`private`，`nil` 为不适用）记录声明处的句法修饰，由各语言抽取器写入、随缓存行持久化，不判断外部可达性。`EngineSession.projectSymbols` 按 `SnapshotView` 活动文件把以内容为键的索引展开成每文件一行，附 `ModuleMap.modulePath`/`crateRoot`；项目符号面板（`ProjectSymbolsPanelModel`，CLI `symbols`）只读这份列表，不重新解析、不发 Exact 请求，多 session 结果中任一个抛错即整次作废。

`CommitSnapshot` 与 `WorktreeSnapshot`（Git 工作区与非 Git 目录同一机制）都是清单而不是内容：`readBytes` 每次重新读取，读不回捕获时的内容就抛错，不会以捕获的身份返回新内容；blob 复用表、读取与核对方式见 [GitSnapshot.swift](../Sources/CodeInsightGit/GitSnapshot.swift)。commit 读取经 libgit2 串行队列，每个 blob 单独排队，树遍历之外不长期占用队列。dirty/untracked 文件不做特殊处理。读不出来的文件被跳过并以 `unreadablePathCount` 计数（未知为 nil，不伪造为零）。捕获与索引之间变化的源码列在 manifest 里但不建索引（打开它时显示“文件在索引后已发生变化”），打开不因此失败。`prepareSnapshots` 只读取源码与配置文件的字节，缓存里已有的不再读。

远端目录的快照 [RemoteSnapshot](../Sources/CodeInsightEngine/RemoteSnapshot.swift) 与同一目录的 `WorktreeSnapshot` 是同一份清单，捕获、取回与重新捕获的规则见其注释；捕获不建立本地工作树，阅读集和导读另行保存。连接类错误（`SSHTransport.Failure` 的断开与超时）在各层原样传播：`SourceByteCache` 不把它包装成 `Unavailable`，AppModel 与 ContextWindowModel 也不把它当作“文件已变化”，窗口改为显示断开。阅读区打开工作区文件不经 `readBytes`，直接读远端的当前内容；遇到连接类错误时退回 `capturedBytes(path:)`，没有则抛原错误。

**远端身份：占位目录。** 远端项目的 `root` 是本机的一个空占位目录，路径格式、`remote.json` 与“这个根是不是远端”的唯一判定见 [RemoteOrigin](../Sources/CodeInsightEngine/RemoteSnapshot.swift)。不把 `ssh://` 地址塞进 `root: URL`，是因为项目根在代码里用处很多，取 `.path` 的地方没有逐个清点：非 file URL 的 `.path` 就是远端路径，漏改的地方会去读本机同名路径并悄悄显示错的文件；占位目录是空的，漏改的地方读不到文件，错误可见。会话键、[IndexCache](../Sources/CodeInsightEngine/IndexCache.swift)、排除规则和窗口归属照常按本机路径工作；占位目录不是 Git 仓库，版本选择器与历史自然落入非 Git 目录的分支。`ProjectIndexService.captureSnapshot` 在工作区（`revision == nil`）且根是占位目录时构造 `RemoteSnapshot`，`AppModel` 的 `documentSource` 读远端当前内容，[ExactCoordinator](../Sources/CodeInsightAppModel/ExactCoordinator.swift) 对工作区用窗口最近一次捕获的 `RemoteSnapshot`（`remoteWorktree`）与 [RemoteExactProvider](../Sources/CodeInsightExact/RemoteExactProvider.swift)，对 commit 直接 `markUnavailable`。

**远端精确分析。** `CodeInsightExact` 看不到 `CodeInsightEngine`，所以 `RemoteExactProvider` 只拿一组闭包 `RemoteExactConnection`（运行脚本、启动参数、按相对路径与按绝对路径读文件），由 AppModel 模块从 `SSHTransport` 搭出来。远端一侧是同一个 bash 脚本的三种模式：`probe` 在沙箱里找工具、报告依赖目录，`launch` 结束上一次连接留下的服务器（租约文件 + `/proc/<pid>/environ` 核对）后在 `bwrap` 里 exec 服务器，`clear` 停服务器并删缓存目录。服务器的标准输入先收到脚本与参数（`LSPClient` 的 `preamble`），之后才是 LSP。会话的 `projectURL` 是占位目录，[LSPURIRewrite](../Sources/CodeInsightExact/LSP.swift) 在 `LSPClient` 收发时把项目内的 `file://` 前缀在占位目录与远端目录之间互换（跳过 `data` 字段）；项目外的位置保持远端绝对路径，按依赖文件处理，经 `LSPLanguageSpec.dependencyFile` 与 AppModel 的 `dependencySource` 走连接读取，范围限于 probe 报告的依赖目录。

**ssh 传输。** [SSHTransport](../Sources/CodeInsightEngine/SSHTransport.swift) 每个窗口一份，由 `ProjectIndexService` 持有，关窗或换项目时在后台关闭。它自建 ControlMaster，不复用用户配置里的 master（那条连接可能带 `-C` 或别的选项）；socket 位置、远端脚本与请求格式、压缩、超时和断开状态写在该文件注释与代码里。远端命令行只有解释器和固定的引导串，目录与路径都经标准输入传，不拼进命令。

`ProjectIndexStore` 自己不持有源码字节：应用内所有窗口的 store 共用一个按字节预算淘汰的 [SourceByteCache](../Sources/CodeInsightEngine/SourceByteCache.swift)（由 `AppDelegate` 创建，经 `ProjectIndexService` 注入，预算与覆盖方式见其注释），以 content ID 为键。store 只记自己服务哪些源码内容（`retainedContentIDs`），每个 `SnapshotView` 记住自己的快照读取方式：未命中时按该快照里具有这个 content ID 的路径重新读取，确认身份一致后放回缓存。commit 与 worktree 快照的读取自己保证身份（commit 依赖 libgit2 默认的对象哈希校验，worktree 读取自己核对 SHA-256），缓存不再重复哈希；其他快照与目录索引（CLI `index`/`search`，从磁盘重读）由缓存核对。这些源码字节都走同一个缓存、受同一预算约束。读取方按能否报告区分“不是本快照的源码”（nil）与“读不回来”（抛错）：AI 工具与正文加载抛出原错误，书签状态在 commit 上记为 revision 不可用、在工作区记为 Drifted，文本搜索把该文件记为截断，只能返回可选值的解析按缺失处理；`ModuleMap` 与 Go 模块路径读不回来时会话构建失败。超出预算时，每次建视图（`ModuleMap` 读取每个 Rust/Go 源码）和每次搜索都要从对象库或磁盘重新读取未命中的内容。内容索引（`storedContentIndexes`）仍不淘汰，这是已知限制：同一 store 中切换 commit 时它随新内容增长。历史读取与搜索应使用快照内容，不能一边展示 commit、一边从实时磁盘解析。持久化缓存损坏或版本不匹配时重建，不把旧结构解码成新事实。

持久内容索引缓存（[IndexCache](../Sources/CodeInsightEngine/IndexCache.swift)，每个项目一个 SQLite 库，按最近使用淘汰）以内容键为主键，每行是一个提取草稿，行格式与不可信输入的解码规则见 [ContentIndexDraftCodec](../Sources/CodeInsightEngine/ContentIndexDraftCodec.swift)。UTF-8 校验比较修复后的字节与原字节，因为 `String(validating:as:)` 要求 macOS 15。任何一步失败都删除该行并重新提取，结果与没有缓存时相同。写入时顺带清理，热加载不付这个代价：同一语言里由别的提取器或语法版本写下、且一周没被读过的行删除（正式版与开发版可能共用同一个库，所以不按“版本不同”直接删）；空闲页超过一半时 `VACUUM` 把空间还给文件系统；缓存目录里 30 天没写过的库整个删除。库文件名是项目路径的哈希，反查不出路径，所以用“多久没写过”代替“项目已不存在”，在用的项目每一两天会写一次最近访问时间。schema 不同时整个库文件删除重建，所以升级后第一次打开会重建索引缓存。出错时只有库文件损坏或不是 SQLite 库才删除重建；另一个窗口或 CLI 占着写锁等其他错误只让这一次操作失败，库保留；打开时遇到这类错误则本次会话不用缓存，结果与没有缓存时相同。

`AnalysisProfile` 记录语言、项目配置、环境指纹、features 与信任。`QueryContext` 使用 snapshot、profile、generation 拒绝过期结果；切项目、切快照、刷新、切分析配置后，旧请求不能发布到新上下文。信任变化还需停止/restart 相应 Exact 会话，不能仅凭内容缓存相同继续使用旧执行权限。

核心坐标使用 UTF-8 字节及半开区间，CLI 行/列为从 1 开始的 UTF-8 字节坐标。TextKit/LSP 所需坐标在边界转换。Unicode、CRLF、EOF、折叠隐藏区和占位符不能靠字符串长度近似；逆向转换不得把显示位置误当源位置。入口见 [Coordinates](../Sources/CodeInsightCore/Coordinates.swift)、[ByteUTF16Map](../Sources/CodeInsightReaderCore/ByteUTF16Map.swift)、[ReaderProjection](../Sources/CodeInsightReaderCore/ReaderProjection.swift)。

## 解析、验证与展示

提取事实区分 declaration facet、scope、binding、调用位置及执行区域。函数之外的类体/模块体也可能有调用；相同名字不证明是同一目标。当前解析策略与范围以 [Resolver](../Sources/CodeInsightEngine/Resolver.swift) 和语言抽取器为准，不复制早期编译器级 resolver 路线图。

Rust 枚举变体、宏（`macro_rules!` 与过程宏函数声明的宏）、TypeScript 枚举成员和 Python 模块级变量也是 declaration facet，但全局按名称兜底只在各自的语法位置收它们：宏只回答宏调用（不展开）；TypeScript 枚举成员从不按名字兜底（`Color.Red` 只经 Exact 到达）；变体只回答限定名恰为所属枚举（或 `Self`）的 `Enum::Variant`，此时只给变体，所以标准库 `Some` 不会落到项目里同名的变体；Python 模块变量只经同文件作用域或 import 到达，不从别的文件按名字兜底。

Go 按“目录即包”解析，包与导入路径的规则见 [ModuleMap](../Sources/CodeInsightEngine/ModuleMap.swift) 的 `GoPackages`；`go.work` 让整个工作区成为一个单元。`Resolver` 让同包文件不经 import 互相可见；导入路径不在本单元任何模块内（标准库、第三方）时不解析，交给 Exact。接收者方法没有父 facet，所属类型记在方法自己的 `ImplRelation` 上（`implFacetIndex` 指向方法本身，`typeNameID` 是接收者的基础类型名）：`x.M()` 在 `x` 的类型可知时按接收者找方法，否则按方法名回退；项目符号的 `receiverTypeName` 与 DiffCore 的函数键都从这条关系读所属类型。

解析候选的确定性、分派方式、来源、完整性独立。正向 provider 结果、不可用环境、未开始/进行中/空结果也是不同事实；取消和 stale 是控制流，不作为语义观察。

必须保留这些边界：

- provider 空结果只说明没有给出验证，不证明本地候选不存在。
- 两个目标只能在同一身份域中可比较时判相同/不同；不能仅凭原始 path/offset 不同判冲突。
- 可比较且不同的目标可修正主结果，但保留原候选证据。Safe/离线限制不否定 provider 已给出的正向目标。
- 捕获的导航说明不可随随后 Exact 升级改变；当前说明可以更新。阅读集与轨迹恢复不得重新查询后冒充原来的冻结证据。

[ContextWindowModel](../Sources/CodeInsightAppModel/ContextWindowModel.swift) 分开 `symbolCandidate` 与 `displayedCandidate`：语义动作取前者，正文/打开显示目标取后者。工作区先发布缓存会话、再发布完整会话（同一快照、同一 profile；有内容待提取时是新会话对象，缓存已覆盖全部内容时就是首帧那组会话，此时没有更多索引可等）；部分索引期间没有答案的点击被记住，完整会话到来时在跟随、符号模式下重查一次，快照、profile、generation 变化或离开就绪状态时清掉记录，不能让首帧期间的点击永久丢失。类型直达先解析绑定，再在绑定所在文件解析类型；跨文件字段/类属性的绑定下标不能在查询文件解释。Python `.memberBinding` 与本地 `.lexicalBinding` 的区别因此必须保留。`explicitJump`（`⌘` 单击）在本地无候选、首个候选是导入绑定（`Candidate.isImportBinding`：Rust/Python 的导入绑定或 TypeScript 的导入词法绑定，导入行或同文件的使用点）、是被点的绑定本身，或 `tokenRange` 为 nil 但点击处的源字节是标识符字符时，用自己的 `ExactRequestBatch` 请求 definition（不取消 Context 的升级，做同样的 generation 与内容漂移检查），精确层未就绪时直接返回本地结果；无本地候选的点击照常发起 Context 升级，`applyExact` 在该请求的 `.idle` 阶段把结果作为唯一候选。

鼠标命中方法名才走方法解析；`receiverRange` 用于推断方法接收者，不能把接收者 token 变成方法 token。语法层类型剥离用于阅读预览，不应顺便改变原来的方法分派 `targetHint` 语义。

[ExactCoordinator](../Sources/CodeInsightAppModel/ExactCoordinator.swift) 处理语言会话、可用性、批次、内容校验与结果发布。Exact 定义、类型、hover 和关系能力各自协商；有 hover 不等于有 typeDefinition，provider ready 不等于结果完整。

## 精确分析会话与历史检出

阅读区、索引、搜索和比较只读 Git 对象快照；检出目录只给语言服务器看。行为承诺见 [product.md](product.md)“只读与分析信任”，测量依据见[热切换证据](evidence/warm-lsp-switch-2026-10/README.md)。

**检出目录。** [CheckoutRoot](../Sources/CodeInsightGit/CheckoutRoot.swift) 是经 alternates 读用户对象库的独立仓库，只留普通文件、不跑任何过滤器，检出与借用链接的顺序、目录锁和 `CheckoutStore` 的清扫规则见该文件注释。alternates 指向 `git_repository_commondir`，兼容用户自己的 worktree；不用 `git worktree add`（会写用户的 `.git/worktrees/`）或 `git_clone`。每个窗口的协调器以本进程内的 UUID 拥有一份目录，关闭时等会话退出后再删。正常切换 commit 和语言服务器分析无需管理锁。这套跨进程协调要求参与者都运行支持管理锁的版本。

**请求发送与取消。** [LSPClient](../Sources/CodeInsightExact/LSP.swift) 为同一请求的写入排队、写入管道和等候回复共用一个截止时间。管道暂时写不进去时释放状态锁，让取消和关闭能够唤醒其他请求。尚未发送的查询可直接取消；完整消息发出后超时，仅结束当前查询，迟到回复按请求 ID 丢弃。取消时已经写出部分消息的，允许它在时限内写完以保持协议边界；无法写完则丢弃这条连接并唤醒等待者，后续查询沿用已有的一次会话恢复。

**两个会话槽。** [ExactCoordinator](../Sources/CodeInsightAppModel/ExactCoordinator.swift) 每窗口一份，按服务器读的根保留两个槽：工作区与检出目录。`prepare` 取走目标槽的会话，另一个槽保持待命，除非它服务的项目、语言、单元、特性选择或信任模式与这次不同（此时关闭）。待命槽超过空闲时限或内存上限即关闭（常量见 `standbyIdleLimit`；为何量物理占用而不是 RSS，见 `physicalFootprint(of:)` 的注释）。信任撤销、关窗、清除检出目录关闭两个槽，`slotEpoch` 让此时仍在进行的 prepare 关闭它拿走的会话而不是放回去。

**热切换还是重启（复用条件）。** 槽里的会话只有在根、单元前缀与单元名、槽类型、Python 解释器都相同，且 `ReuseKey.allowsWarmSwitch` 成立时才热切换（比较哪些字段、Rust 与 Go 为何不比较环境指纹，见其注释）。`toolVersion` 实际不参与：候选键用槽内 provider 自己的版本构造，所以升级后的服务器只在冷启动时生效。切换后若“是否借用工作区依赖”变了也重启，因为 provider 在启动时决定这项标注。成功后整份 `Active`（profile、缓存键、归因、快照、依赖根）替换，不只换 commit ID；定义和类型定义结果在工作区按快照文件内容复用，在 commit 按 `ReuseKey.versionIdentity` 复用，借用工作区依赖的 commit 结果只在本次 prepare 内复用。

**切换顺序与就绪确认。** [LSPLanguageSession](../Sources/CodeInsightExact/LSPLanguageSession.swift) 的 `switchSnapshot` 持操作锁按固定顺序完成：暂停新请求、取消在途请求、`didClose` 全部已开文档、由调用方检出并重算借用链接、更新快照引用、按 [ExactFileChange](../Sources/CodeInsightExact/ExactProvider.swift) 的差异发送 `workspace/didChangeWatchedFiles`（变成符号链接或 gitlink 的路径算删除），再等服务器确认。各服务器的确认规则是 `LSPSwitchReadiness`，来自 S0 实测，写在其注释里；gopls 没有切换确认，实测切换后第一个请求就是新答案。等待期间到达的请求阻塞到切换结束并读新快照；`-32801 content modified` 重试保留。确认失败时会话不回到就绪，协调器关闭它并冷启动。冷启动时 rust-analyzer 与 gopls 会话从 preparing 开始，加载完成（rust-analyzer 首个 `quiescent=true`；gopls 为 `LSPLanguageSpec.workspaceLoad` 的进度结束，加载失败也会结束）后转 ready，并通过 `ExactSession.onReady` 通知协调器；gopls 会把加载期间收到的请求挂起到加载结束，所以这些请求在操作锁之外等加载信号，不计入 `requestTimeout`。`markReady` 每次从 preparing 变 ready 都调用 `onReady`，包括请求等到加载结束后失败、没有结果可发布的情况。Pyright、TypeScript 会话启动即 ready。协调器的 `readiness` 跟随会话（状态栏据此显示“准备中”），而 `acceptsRequests` 在已激活会话加载期间仍为真，所以 `⌘` 单击与跳到类型照旧向加载中的服务器发请求。

**通知必须完整。** 沙箱拒绝 `mach-lookup com.apple.FSEvents`，rust-analyzer 在沙箱内没有自己的文件监视，Cairn 的 `didChangeWatchedFiles` 是唯一的变化来源，这也让切换不会触发整工作区重扫。差异在两个整项目快照之间计算；协调器自己用默认 `ProjectPathRules` 建快照，不应用用户排除规则，所以被用户排除的 tracked 文件照样在 commit 快照里、照样通知。工作区快照仍跳过内置目录（`target`、`build`、`dist` 等），重新激活工作区槽时这些目录里 tracked 文件的改动不会通知，是已知缺口。

**依赖借用与路径分类。** [DependencyBorrowing](../Sources/CodeInsightExact/DependencyBorrowing.swift) 给出检出目录内借用工作区依赖的链接集合和 Pyright 的解释器（各语言规则见其注释）。服务器可能返回检出目录下的链接路径，也可能返回工作区的真实路径：位置落在检出目录或工作区下、且快照里有这个文件时才映射成项目相对路径，否则保留绝对路径作为依赖文件，从磁盘读取，不进 `snapshot.readBytes`。`ContextWindowModel.projectPath` 对项目根下的绝对路径用同一规则：会话索引里有该文件才相对化。`ExactCoordinator.isDependencyFile` 认出工作区下的依赖根；`AppModel.isDependencyFile` 再加上会话恢复时以绝对路径打开的文件，因为恢复可能早于 Exact 准备完成。依赖目标的语言用 `dependencyFileLanguageMode`，它在项目语言分类之外接受 `.d.ts`（TypeScript）与 `.pyi`（Python）；`LanguageMode.classify` 本身不变，它决定项目语言探测与索引。离线标注由 provider 在启动时决定：借用了工作区依赖就是“依赖来自当前工作区”，否则 Pyright 没有解释器、TypeScript 单元根及其上级目录都没有 `node_modules` 时是“缺少本机依赖”。[DependencySetup](../Sources/CodeInsightExact/DependencySetup.swift) 按语言与锁文件给出安装命令；其中只有 `cargo fetch --locked` 与 Go 的 `go mod download` 由应用在沙箱外执行（`AppModel.fetchDependencies`，Go 下载为何复制 `go.mod`/`go.sum` 见该文件注释），其余由用户在终端执行。gopls 及其 `go version` 检查的子进程环境由 `GoplsProvider.childEnvironment` 设置（各变量的理由见其注释），不放在 `Sandbox.swift`，因为只有 gopls 读这些变量。缺依赖的识别有两条：`go list` 整体失败时的 `module lookup disabled by GOPROXY=off` 日志，和 gopls 发布的 `no required module provides package` 诊断（`LSPLanguageSpec.keepsPublishedDiagnostic` 按文档 URI 和消息决定是否保留，客户端保留最近一次发布中的这条，条件消失即清除）。gopls 对“`go.mod` 声明了但缓存里没有”和“根本没声明”说同一句话，`goplsMissingRequiredPackage` 从该文件向上找最近的 `go.mod`，只在缺的包落在某个 `require` 的模块路径下时保留；`go.mod` 要求更新的 Go 时 `unavailableReason` 让会话以 go 的原话不可用。

**沙箱。** [Sandbox](../Sources/CodeInsightExact/Sandbox.swift) 禁网，只放行分析缓存目录写入（Trusted 的 Rust 另加项目 `target`）；检出目录、借用的真实目录、用户源码与 `.git` 不可写。长驻会话不设 `ulimit -t`：S0 实测 codex 加载已用约 52 s CPU，累计上限只够切一两次。保留 `ulimit -v`（512 GiB；VSZ 恒在 467 GiB 左右）、单次请求超时与崩溃重启。

**窗口隔离。** 一个项目只有一个窗口（再次打开激活现有窗口），每个窗口有自己的协调器、两个会话槽和检出目录；信任登记与 `CheckoutStore` 是应用共享资源。信任登记的文件由所有 Cairn 进程共用：查询时现读，改动时加锁后在文件当前内容上合并；撤销先写登记再停服务器；每个进程监视这个文件，信任被别的进程撤销后，停掉仍以 Trusted 运行的服务器，再以 Safe 重启。

## Reader 工作量与生命周期

源文档、折叠投影、阅读规划、标识符派生索引与 AppKit 几何是不同工作。优先复用已有事实，避免每次点击、滚动或改颜色重复做全文分析。

- [ReadingPlan](../Sources/CodeInsightReaderCore/ReadingPlan.swift) 提供作用域与阅读内容规划；渲染层消费计划，不能再次独立实现另一套“所在函数”规则。
- [ReaderDerivedDataStore](../Sources/CodeInsightReaderCore/ReaderDerivedDataStore.swift) 是应用拥有的有界共享缓存。视图拥有订阅，不拥有共享 worker；关闭一个视图只释放其订阅。任务取消、过期发布与视图消失都必须释放 token。
- 派生索引在后台构建；UI 只接收仍匹配 generation/内容的结果。共享计算不能由某个窗口的临时状态决定是否属于其他窗口。
- 颜色修改不应更换源码或重建投影；局部折叠用局部投影更新。声明形状、装饰与大纲等仍使用各自已有数据入口，不为每个主题增设通用层。
- 主题颜色全部来自 [ThemePalette](../Sources/CodeInsightReaderCore/ThemePalette.swift)：内置三套是手调字面量，base16 方案由 [Base16Scheme](../Sources/CodeInsightReaderCore/Base16Scheme.swift) 解析并在同一文件映射到全部角色。[ThemeCatalog](../Sources/CodeInsightReaderCore/ThemeCatalog.swift) 是进程内注册表：内置与随附 `Themes/` 在首次使用时载入，用户主题文件夹由 App 在启动和打开设置时重新扫描。`ReaderTheme` 按主题 id（Auto 按配对）解析出浅/深两份调色板，读取接口不变，`Equatable` 含调色板，所以切换同一明暗的两个主题也会触发重绘；窗口外观只取解析后的明暗（`cairnAppearance(for:)`）。
- [ReaderDocumentCost](../Sources/CodeInsightReaderCore/ReaderDocumentCost.swift) 在已有行表上计算源成本。高成本文档先选择有界视口路径，再考虑旧视口恢复；没有旧视口不代表可以同步全文布局。
- 概览竖条按显示行比例定位。2026-10-05 进程内测量（3,000 与 60,000 行、换行开关、折叠前后）：某行在 TextKit 估算文档高度中的位置与其行比例相差最多约 14%，同一行先后两次访问的位置也会变，因为未排版区域只有估算高度；行比例则稳定。显示行由 [ProjectedLines](../Sources/CodeInsightReaderCore/ProjectedLines.swift) 从行表和折叠段算出，不扫描文本。
- App 主动不扫描全文不等于 TextKit 保证不布局全文。长自然段落仍可能昂贵；源坐标、选区、复制和几何不能为性能被悄悄改变。

## 窗口、持久化与本地化

[AppModel](../Sources/CodeInsightAppModel/AppModel.swift) 管理项目阅读状态，[MainWindowController](../Sources/CodeInsightApp/MainWindowController.swift) 连接窗口与用户操作。实际项目路径归一后决定窗口归属，窗口关闭释放本项目资源。

[SessionCodec](../Sources/CodeInsightAppModel/SessionCodec.swift) 负责保存的数据格式，[SessionCheckpointStore](../Sources/CodeInsightAppModel/SessionCheckpointStore.swift) 负责路径、原子写入、旧文件迁移、损坏隔离与覆盖保护。项目键使用稳定 SHA-256，不用跨进程不稳定的 Swift `Hasher`。新格式或暂不可读的会话应保留；损坏隔离与 I/O 失败不能都当“空会话”处理。

面板布局：[PanelLayout](../Sources/CodeInsightAppModel/PanelLayout.swift) 是应用全局一份的纯值，字段、解码回退与预设语义见其注释。[PanelViews](../Sources/CodeInsightApp/PanelViews.swift) 提供面板外壳和区域视图（`NSSplitView`，同时是放置目标）；`MainWindowController` 的外层 split 是左区 | 中栏 | 右区，中栏是竖向 split：阅读组在上、底部区在下，各面板控制器统一挂在窗口根控制器下。有效可见 = 布局可见 − 临时覆盖（无项目、非源码、阅读集、分屏放不下），上下文再按自动规则；覆盖由当前状态计算，从不改动 `PanelLayout`；布局只在用户实际改动时写入（会话保存和关窗不写，避免持有旧副本的窗口覆盖另一窗口的改动）。只重建面板列表变化的区域，拖动开始只展开空区作落区。宽度、高度和分屏比例只在用户拖完分隔条时记录（唯一例外：文档面板第一次显式显示时记录一次所在区的高度，不记录宽度），拖动由 `DividerTrackingSplitView` 识别，为何不能用调整通知见其注释；`NSApp.currentEvent` 在点击后也会一直停留在 mouse-up，同样不能用。区域最小尺寸是软约束（低于窗口保持尺寸），阅读区的最小宽高是仅有的硬约束，窗口不因排版变大。`applyZoneWidths` 在存储宽度放不下时先按比例缩两侧区再设分隔条位置，与 `NSSplitView` 实时缩放的结果一致；否则逐个 `setPosition` 会先把左区压到最小值。

文档面板：[DocumentationSource](../Sources/CodeInsightAppModel/DocumentationSource.swift) 是文档来源协议，目前唯一实现 `DashDocumentationSource` 访问 Dash 本机 API（端点、缓存、排序与精确命中规则见其注释），用不落盘缓存的 ephemeral URLSession，整个应用共用一个实例。查询词由 App 层的 `DashIntegration.query` 构造，“在 Dash 中查看”与面板共用。安装与运行状态由 App 层注入，AppModel 不导入 AppKit；精确命中与自动加载规则是纯函数。Dash 的 API 与页面在两个端口上，取页面只认最近一次搜索结果给出的那个。[DocumentationPanelModel](../Sources/CodeInsightAppModel/DocumentationPanelModel.swift) 每个窗口一份，新查询取消旧任务并用代次号丢弃迟到结果；不可用原因是枚举，文案在 App 层。`show` 可带上悬浮卡片当时的 `SymbolDoc`（由 `MainWindowController` 在卡片正显示该符号时传入）：有它时唯一但不精确的结果不自动加载，`fallbackDoc` 在不可用和待选状态下给出这份文档。[DocumentationPanelController](../Sources/CodeInsightApp/DocumentationPanelController.swift) 只在有页面要显示时创建 WKWebView（非持久数据存储，页面脚本关闭）；`fallbackDoc` 排成富文本放进普通的只读文本视图，不经过 WKWebView，其中的链接走悬浮卡片同一个处理函数。内容规则列表首次加载前必须就绪，规则一改就升版本号（见其注释）。深色主题用用户脚本注入反色 CSS（根滚动条不受 html 的 filter 影响，单独给深色），用户脚本在页面脚本关闭时仍运行；深色时 WKWebView 不画自身背景，未绘制的瓦片露出面板背景。头部的后退与副标题来自 WKWebView 的 KVO，因为同页只换锚点时 WebKit 不回调 `didFinish`。

[KeyBindings](../Sources/CodeInsightAppModel/KeyBindings.swift) 是快捷键定义与用户覆盖的唯一来源。AppKit 接线消费有效绑定，设置页修改同一份模型，命令面板从菜单读取当前绑定；不要在工具栏另写一份默认键。

本地化资源归各 target 的 bundle。AppModel 的 `model.*` 文案由模型 bundle 读取；App 调用相应的 `modelText`/`modelTextFormat`，不能用自己的 `localized` 查另一个 bundle。身份、状态与样式取结构化字段，不从已翻译标签反推。资源数量和测试数量不作为架构合同。

## 项目搜索

工作任务只返回范围；消费者仍按原内容及文件顺序汇总，保持重复内容去重和总上限的截断位置。批次大小、发送间隔、上限与时间预算是 [SnapshotSearch](../Sources/CodeInsightEngine/SnapshotSearch.swift) 的常量；计时器也能在等待下一文件时发送已有结果。取消会传播到所有工作任务，截止后标记未处理路径。

正则共享不可变编译实例，依据 [Apple 的线程安全说明](https://developer.apple.com/documentation/foundation/nsregularexpression?language=objc)。匹配字符串在各工作任务中保持不变。使用进度回调以便无命中的长时间回溯也能停止；无命中的进度回调按固定间隔检查取消/超时，实际命中始终检查。一次采样确认逐次检查任务状态与时钟会导致性能退化，因此保留间隔检查及无命中回溯超时回归。

`ContentIndex.regions` 保存按源码顺序排列、不重叠的注释/字符串范围；`TreeSitterKit` 的共享节点分类同时供三语言抽取器与 Reader 使用。遍历复用原解析树和 tree cursor，识别整段区域后跳过其内部，不跳过宏、导入或导出分支；TS 模板表达式仍是代码。codec 格式或某门语言的 extractorVersion 变化时旧提取缓存重建，损坏、越界、重叠或无序范围不能进入搜索索引。

`ProjectSearchQuery` 是查询文本与条件控件共用的解析结构，错误携带 UTF-16 编辑范围；`ComposableSearch` 使用索引中的区域二分查询、作用域及声明名求值。单个词、短语及正则复用并行扫描，支持路径、区域与文件级排除；读取区域分类时按实际路径索引扫描，避免相同字节的 TS/TSX 错用同一语法。只有包含条件受数量上限约束，区域过滤发生在计数之前，OR 备选共享同一条件限额。排除在文件级遇首个有效命中即可停止；行距/函数级只保留行或函数内的存在信息，行距判断用有序行号二分。无法确认排除或组合判断超时的文件不发布结果。按行汇总时保留每个条件的真实字节范围，UI 直接画下划线，不重新解释正则。`SnapshotManifest` 保留文件树遍历得到的非源码、规则排除和无法读取计数，未知值不伪造为零。

模型通过快照、profile、generation 拒绝旧请求；语法错误保留旧结果，快照变化时旧结果禁用导航。`same:fn` 使用完整函数声明范围；Python/TypeScript 的词法 body scope 不变，查询从 executable region 关联的声明取得函数头，TypeScript 无 facet 的嵌套函数区域也保留完整范围。结果名称仅带最近所属类型，不带整条模块链。`AppModel.projectSearch` 拥有查询与历史，会话保存最后查询及最近的查询文本/开关状态。提示的学习状态在应用级保存，关闭提示只影响展示，不影响搜索语义。

查询重建保存 `(path, contentID, byteRange)`，跨批次寻找原命中；匹配不到时保留空选择，不把列表自动移到首项。搜索导航要求已知内容身份。刷新前分别保存阅读区的选中位置与滚动锚点，不能把 `firstVisibleByteOffset` 当成选中位置重放。新快照中同一文件、同一语言且 contentID 不变时，阅读区不重显示，只更新快照标识，视口、光标与已排版几何原样保留；回放落地后的 tab restore 若视口已在锚点行，不再按行重新对齐。回放开始只作废过期的导航任务（`AppModel` 私有 token），`navigationGeneration` 在回放落地时才递增，阅读区不会先按旧选择重新导航。新内容仍走锚点回退。刷新失败或后续其他导航会清理待恢复状态。

性能结论（详见[搜索性能证据](evidence/search-performance-2026-10.md)，含环境、二进制 SHA 与局限）：tokio 与 Codex 两个 Rust 语料上，基础词、短语、正则与组合查询的引擎首批均低于 100ms，Codex 罕见词首批从 154ms 降到约 10ms；这是引擎/CLI 计时，UI 另有 150ms 输入防抖，不等于键入到显示的时间。区域索引使冷索引进程耗时增加约 5%、缓存体积增加约 1%。上述测量时 codec 格式为 4（JSON）、extractorVersion 为 10/4/4；格式 5 只增加每个声明一个可见性字节，格式 6 改为二进制，体积另见 [product.md](product.md)“commit 精确分析”。

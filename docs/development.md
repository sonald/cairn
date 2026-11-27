# 开发与排障

开发规则见 [AGENTS.md](../AGENTS.md)，验证选择见[测试策略](testing.md)。本页提供构建、源码入口与按需复现命令；它们不是每次改动都要跑的检查清单。

## 构建与运行

应用最低运行版本为 macOS 14；构建基线为 Xcode 27.1（27A9275）、随附 Swift 6.4（swiftlang-6.4.0.34.1）和 macOS SDK 27.0。构建机器需能运行该 Xcode。SwiftPM 默认使用 Homebrew libgit2：

```bash
brew install libgit2
export DEVELOPER_DIR=/Applications/Xcode.app/Contents/Developer
bash scripts/check-toolchain.sh
swift build
swift run codeinsight --help
CAIRN_LIBGIT2=brew bash scripts/make-app.sh
open .build/distribution/Cairn.app
```

本地 Xcode 若安装在其他位置，调整 `DEVELOPER_DIR`，不必修改全局 `xcode-select`。`ci.sh` 的 Swift 测试、打包及产品门禁会先检查工具链；直接调用 `swift build/test` 时先手动执行上述检查。`Package.swift` 的 `swift-tools-version: 6.0` 是包工具最低要求，不会选择或安装 Swift 编译器。

三个 Swift 工作流统一使用 `xcode-27` runner，并通过 `DEVELOPER_DIR` 显式选择 `/Applications/Xcode_27.1.app/Contents/Developer`；共享脚本校验 Xcode build、Swift 和 SDK，拒绝 PATH 中的其他 Swift。版本升级需同时修改工作流、检查脚本及本页，然后完成本地和远端验证。不要使用 `latest` 或依赖镜像默认值。

2026-10-18 核对的 [GitHub 镜像清单](https://github.com/actions/runner-images/blob/main/images/macos/xcode-27-arm64-Readme.md)（镜像 20261012.0260.1）包含 27A9275，安装在 `Xcode_27.1_Release_Candidate.app`，`Xcode_27.1.app` 是它的别名；镜像默认仍是 27.0，`xcode-27` 仍标为 preview。镜像更新或移除该版本时，检查会明确失败，需重新选择共同支持的版本。固定构建工具不等于验证 macOS 14 兼容性；旧系统运行仍需独立验收。

AI 提问依赖 Rust 写的辅助程序 `Helpers/cairn-ai`，需要 rustup 安装的工具链（edition 2024，CI 固定 `RUSTUP_TOOLCHAIN`），`check-toolchain.sh` 会检查 `cargo`。`bash scripts/build-ai-helper.sh` 以 `--locked` 构建到 `.build/cairn-ai/release/cairn-ai`：`swift run` 启动的应用向上找到 `.build` 后从这里取辅助程序，找不到时 AI 面板提示先运行该脚本；`make-app.sh` 调用同一脚本，把它放进 `Contents/Helpers/` 并先于应用签名，把 197 个链接进去的 crate 的许可文件复制到 `Contents/Resources/Licenses/cairn-ai/`（`scripts/ai-helper-notices.py`）。`ci.sh` 选到 AI 测试时先构建辅助程序。genai 版本写死在 `Cargo.toml`（`=0.7.5`），升级时同时更新 `Cargo.lock` 并重新录制 `Tests/CodeInsightAITests/Fixtures`。

应用自测二进制为 `.build/debug/codeinsight-app` 或 `.build/release/codeinsight-app`；验收产品交互时使用刚打包的 `Cairn.app`，确认没有误操作另一个旧版本实例。

分发包使用 vendored 静态 libgit2，关闭其网络能力：

```bash
bash scripts/vendor-libgit2.sh
bash scripts/make-app.sh
```

`make-app.sh` 与普通 SwiftPM 的默认 libgit2 模式不同；以脚本参数为准。脚本会复制 SwiftPM 资源 bundle 并生成 `Sources/CLibGit2Vendored` 头文件/shim，不手工编辑生成目录。默认用本机第一张 Apple Development 证书签名（没有则 ad-hoc；`CAIRN_CODESIGN_IDENTITY=-` 或 `--signing-identity -` 强制 ad-hoc），这样重新打包后钥匙串里已“始终允许”的密钥不再弹授权框。签名方式不代表已经完成 Developer ID、公证、staple 或另一台 Mac 的发布验收。

远端目录的捕获流用 zstd 解码。`Sources/CZstd` 是 vendored 的 Zstandard 1.5.7，只含解码部分，按 BSD 许可使用；源码已在仓库里，构建不需要联网，也不需要本机装 zstd。升级时运行 `bash scripts/vendor-zstd.sh`（需联网，校验发布包的 SHA-256，重写 `lib/`、`LICENSE` 和 `VENDORED.md`），来源与保留范围见 [VENDORED.md](../Sources/CZstd/VENDORED.md)。

## CLI 定位语义问题

先用相同快照、语言与位置复现，再判断是提取、解析、Exact 还是 UI 接线问题：

```bash
swift build --product codeinsight
.build/debug/codeinsight index /path/to/project --stats
.build/debug/codeinsight resolve src/main.rs:12:9 --project /path/to/project --type-hop
.build/debug/codeinsight resolve pkg/models.py:9:20 --project /path/to/project --type-hop
.build/debug/codeinsight exact-typedef src/main.rs:12:9 --project /path/to/project
.build/debug/codeinsight exact-hover --help
```

行/列是从 1 开始的 UTF-8 字节位置，不是视觉字符列。CLI 一次分析一门语言：`resolve` 可由文件扩展名推断语言；`index`、`search`、`symsearch`、`switch-stats` 等项目级命令未传 `--language` 时取源码文件最多的语言，并在 stderr 写明；完整命令、选项与语言支持以各子命令 `--help` 为准。CLI 成功只证明这条 CLI 路径，不等于原生窗口的焦点、悬浮或沙箱交互成功。

## 按故障路径排查

| 现象 | 先查什么 |
| --- | --- |
| 点击错符号、类型直达不对 | 查原始字节位置、`Resolver.locatedName` 与 `EngineSession.typeHop`；明确点的是 receiver、field 还是 method name，核对绑定记录属于哪个文件。 |
| UI 显示旧结果 | 核对 snapshot/profile/generation、当前 token、异步请求取消以及目标内容身份；不要只刷新标签掩盖旧结果发布。 |
| Exact 不就绪/超时 | 核对实际 provider 可执行文件、版本、能力协商、项目配置、离线依赖、LSP 请求/响应和子进程退出。Safe 应明确受限，不静默切 Trusted。 |
| 只在打包应用中 Exact 卡住 | 在相同 Safe 沙箱下观察进程，不用裸 CLI 成功排除沙箱差异。2026-10-19 在 macOS 27.0 上，用 Xcode 27.1 构建的 ad-hoc 包确认过一种原因：全局 `~/.gitconfig` 经符号链接位于“文稿”目录，macOS 对每个新签名的包都要求“文稿”授权，弹窗未处理时 `cargo locate-project` 卡在读取 Git 配置的 `open()`，精确分析一直“准备中”。同一 bundle id 换用另一个构建会再次询问；该弹窗不出现在应用窗口截图里。用 `sample <cargo pid>` 确认停在 `git_config_open_default`，再处理授权；不要为此修改用户 Git 配置。 |
| 字体/换行后错位 | 区分原始源位置、投影 UTF-16、实际视口几何；记录字体实际 PostScript 名、fallback、文件成本及选区。超高成本输入不保证精确垂直恢复。 |
| 原生性能忽然失败 | 固定二进制、fixture 与测量边界，检查电源和后台负载，先用少量同条件对照。不能凭进程名结束用户应用，不能反复重跑只取最快值。 |
| 会话恢复失败 | 核对项目规范路径、会话 schema、读写错误和项目卷可用性；保留原文件，不把失败当空会话写回。 |
| 界面出现 `model.*` 键 | 核对资源 bundle 归属与 `modelText`，运行对应本地化静态检查。 |

## 性能复现

只在相关改动或具体回归时使用这些入口。普通开发少量代表样本即可；历史 p95、测试条数和里程碑阶段名不构成新的硬门槛。

索引样本：

```bash
bash scripts/bench.sh /path/to/project 3
```

项目搜索的索引后延迟使用 Release CLI，同一进程只建一次索引：

```bash
swift build -c release --product codeinsight
python3 scripts/check-search-repeat.py .build/release/codeinsight
.build/release/codeinsight search spawn --project /path/to/project --repeat 3 --json \
  > /tmp/search-result.json 2> /tmp/search-timing.log
```

`--repeat N` 要求正整数；stdout 只输出最后一次搜索结果，stderr 记录索引就绪时间、每轮首个非空批次与流结束的毫秒数及中位数。无命中时首批为 `none`。搜索计时包含查询准备和批次合并，不包含建索引、最后的排序、JSON 编码与打印；`completeness=truncated` 表示结束时仍有截断，不等于完整扫描。省略 `--repeat` 不输出计时。原生输入防抖和绘制另行测量。`--commit <rev>` 改为搜索该 commit 的快照（源码字节经共享缓存读取，见 [architecture.md](architecture.md)“身份与源码事实”）；环境变量 `CAIRN_SOURCE_BYTE_CACHE_MIB` 设定源码字节缓存预算。`switch-stats --from <rev> --to <rev> [--to <rev> …] [--persist]` 在同一 store 里依次切换，每步打印进程物理内存占用、缓存中的源码字节和内容索引数量与粗略大小；`--persist` 读写该项目的持久索引缓存，测量时用 `CODEINSIGHT_INDEX_CACHE_ROOT` 指向隔离目录。

冷/热持久化索引用新的隔离目录，先后执行两次；不要清理日常缓存：

```bash
query_cache=$(mktemp -d /tmp/cairn-query-cache.XXXXXX)
CODEINSIGHT_INDEX_CACHE_ROOT="$query_cache" /usr/bin/time -l \
  .build/release/codeinsight index /path/to/project --persist --json
# 原命令再执行一次，reusedContents 应覆盖全部 uniqueContents，extractedContents 为 0。
```

JSON 的 `elapsedMilliseconds` 是内部索引时间；进程 wall time 另包含持久化写入完成和进程开销。`/usr/bin/time -l` 的 maximum resident set size 在 macOS 上以字节计。退出后统计缓存目录所有文件的字节数，包含仍存在的 WAL。当前测量及限制见[搜索性能证据](evidence/search-performance-2026-10.md)。

Reader 真实工作量样本可选择相关 suite（`identifiers`、`gutter`、`projection`、`reflow`、`lifetime`）：

```bash
swift build -c release --product codeinsight-app
bash scripts/run-readonly-workload.sh \
  --app-bin .build/release/codeinsight-app \
  --suite reflow --out .build/readonly-reflow
```

固定 fixture 的折叠性能入口：

```bash
bash scripts/run-fold-perf.sh \
  --app-bin .build/release/codeinsight-app \
  --fixture fixtures/fold_perf.rs \
  --manifest fixtures/fold_perf.manifest.json
```

fixture 的哈希记录在 [fixtures](../fixtures/) 下各自的 manifest 中。种子与重建入口：readonly 见其 [README](../fixtures/readonly/README.md)；wrap 由 `scripts/gen-wrap-fixtures.sh` 生成并校验（`--verify`）；`fold_perf.rs` 由 `scripts/provision-corpora.sh --gen-fold-fixture`（`--verify-fold-fixture` 校验）生成。不要改变 fixture 或阈值来掩盖失败。`run-readonly-workload.sh --enforce-budgets` 目前会明确失败，因为没有已校准的时间/内存预算；不要把该参数当现有性能保证。

报告区分准备、操作耗时、实际绘制、稳定可用、源坐标正确性与进程内存。减少工作量不能直接推出所有交互更快，原生绘制调用耗时也不是显示器帧间隔。高成本精确恢复不适用时应记 NOT_RUN，不把 no-op 当 PASS。只读负载的每份报告用 `notRunScenarios`、`notRunCount` 列出没有执行的场景，`selectedSuiteRan` 为 false 表示所选套件没有一个自己的场景通过；`run-readonly-workload.sh` 的汇总行和 `result.json` 给出 NOT_RUN 总数。总状态仍只有 pass / blocked / fail，判读时要同时看 NOT_RUN。

[保留证据](evidence/README.md) 中的最终 readonly 配对记录只用于理解既有取舍；普通文件热查询与颜色变化收益和冷路径警戒同时存在。chunked-content 探索因为改变几何未采用，当前没有分块内容框架的实施要求。

## 文档与产物

产品行为更新 [product.md](product.md)，长期不变量更新 [architecture.md](architecture.md)，执行范围更新 [testing.md](testing.md)。一次实现不需要另外创建需求、设计、计划、评审、阶段验收五份文档。

临时日志、截图和报告放 `.build/` 或任务产物。完成时报告实际执行的检查、完整结果和未验证范围；需要长期保存的证据才进入 `docs/evidence/` 并加简短说明。许可证、上游来源与 fixture 的再现方法留在其资源附近。

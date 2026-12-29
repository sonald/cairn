# Repository Guidelines

Cairn（Swift package 名称 CodeInsight）是 macOS 14+ 的原生只读代码阅读器。

- 如无必要，勿增实体；优先复用已有机制和系统 API。
- 修改前检查工作区；不顺手重构无关模块。
- 收尾不用等人开口：按 [verify](.claude/skills/verify/SKILL.md) 验证通过后，自行提交、推送分支并开 PR，不直接推 main。PR 触发的检查全部通过、评审意见处理完后，squash 合入 main 并删掉该分支。检查失败、被取消或没排到机器都不算通过。用户说了只看方案、先不提交或要自己审时，照用户说的做。
- 这些先问用户：发版和打标签；删除数据，或删除没合并的分支；改签名、密钥和线上配置；合并含 `site/` 或 `pages.yml` 的改动（合入 main 会直接发布主页）；改变产品方向。
- 检查：先 `bash scripts/check-toolchain.sh`，再按 `bash scripts/ci.sh --help` 选与改动相关的域；`bash scripts/ci.sh static` 执行全部机械规则。
- 并发/协议模型：修改 `AppModel.swift`、`ExactCoordinator.swift`、`SharedTrust.swift`、`LSPLanguageSession.swift`、`LSP.swift`、`AIRun.swift`、`Helpers/cairn-ai/src/main.rs`、`CheckoutRoot.swift`、`TrustRegistry.swift` 的状态机、锁序或跨进程副作用时，先同步对应 `specs/tla/*.tla` 并运行 `bash scripts/ci.sh tla`。规约里的每个 `Fix*` 开关单独关掉时必须违反某条性质，否则该检查失败；`Can*` 状态到不了、或有动作从未发生，也会失败。改了 `AIRun.swift`、`AIHelper.swift`、`main.rs`、`AIRunProtocol.tla`（`app` 域，录到 `.build/ai-traces`）、`AIRunBudget.tla`（`app` 域，录到 `.build/budget-traces`）、`AIRetry.tla`（`cargo test`，录到 `.build/retry-traces`）、`LSP.swift`、`LSPPipe.tla`（`exact` 域，录到 `.build/lsp-traces`）、`AppModel.swift` 里打开、切换、刷新、跳转版本的流程、`WorkspacePublication.tla`（`app` 域，录到 `.build/workspace-traces`）、`TrustRegistry.swift`、`SharedTrust.swift`、`ExactCoordinator.swift` 里查信任和停服务的流程、`TrustRevocation.tla`（`app` 域，录到 `.build/trust-traces`）、`ExactCoordinator.swift` 里启动、停放、重启、关闭服务的流程、`ExactCoordinator.tla`（`app` 域，录到 `.build/exact-traces`）、`LSPLanguageSession.swift`、`LSPSessionClient.tla`（`exact` 域，录到 `.build/session-traces`），或 `CheckoutRoot.swift`、`CheckoutStore.tla`（`core` 域，录到 `.build/checkout-traces`），还要用真实运行核对模型：先跑该域的测试录下事件，再运行 `python3 scripts/check-traces.py <tla2tools.jar> <录下的目录>`（CI 的 traces 任务会做）。

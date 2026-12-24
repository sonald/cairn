# Repository Guidelines

Cairn（Swift package 名称 CodeInsight）是 macOS 14+ 的原生只读代码阅读器。

- 如无必要，勿增实体；优先复用已有机制和系统 API。
- 修改前检查工作区；不顺手重构无关模块。未经要求不提交、不推送。
- 检查：先 `bash scripts/check-toolchain.sh`，再按 `bash scripts/ci.sh --help` 选与改动相关的域；`bash scripts/ci.sh static` 执行全部机械规则。
- 并发/协议模型：修改 `AppModel.swift`、`ExactCoordinator.swift`、`LSPLanguageSession.swift`、`LSP.swift`、`AIRun.swift`、`Helpers/cairn-ai/src/main.rs`、`CheckoutRoot.swift`、`TrustRegistry.swift` 的状态机、锁序或跨进程副作用时，先同步对应 `specs/tla/*.tla` 并运行 `bash scripts/ci.sh tla`。规约里的每个 `Fix*` 开关单独关掉时必须违反某条性质，否则该检查失败。

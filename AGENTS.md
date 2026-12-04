# Repository Guidelines

Cairn（Swift package 名称 CodeInsight）是 macOS 14+ 的原生只读代码阅读器。

- 如无必要，勿增实体；优先复用已有机制和系统 API。
- 修改前检查工作区；不顺手重构无关模块。未经要求不提交、不推送。
- 检查：先 `bash scripts/check-toolchain.sh`，再按 `bash scripts/ci.sh --help` 选与改动相关的域；`bash scripts/ci.sh static` 执行全部机械规则。

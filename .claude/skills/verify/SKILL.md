---
name: verify
description: 验证 Cairn 的改动：按改动选检查，再在隔离的 Cairn.app 或 iOS 模拟器里走一遍受影响的流程。提交代码前、合并前，或被问“这个改动真的好使吗”时使用。
---

# 验证 Cairn 的改动

选什么、为什么这样选，以 [docs/testing.md](../../../docs/testing.md) 为准；这里只写怎么做。先看 `git diff --stat origin/main`，说出这次可能弄坏什么，再选下面的步骤。相关检查通过就停，不默认跑 `full`。

## 1. 检查

编译前先选 libgit2，在同一个 shell 里跑后面的 Swift 命令。SwiftPM 默认找 Homebrew 的，没装就会报 `'git2.h' file not found`；另一条路是 vendored，它的两个目录被 git 忽略，新 worktree 里没有，要从主检出目录复制：

```bash
if [ -f /opt/homebrew/opt/libgit2/include/git2.h ]; then
  export CAIRN_LIBGIT2=brew
else
  export CAIRN_LIBGIT2=vendored
  main=$(dirname "$(git rev-parse --path-format=absolute --git-common-dir)")
  for dir in Vendor/libgit2 Sources/CLibGit2Vendored; do
    [ -d "$dir" ] || { mkdir -p "$(dirname "$dir")" && cp -R "$main/$dir" "$dir"; }
  done
fi
```

主检出目录也没有时，先运行 `bash scripts/vendor-libgit2.sh`（要联网）。

| 改动 | 命令 |
| --- | --- |
| 只有文档、注释 | `python3 scripts/check-repo-rules.py` |
| `Sources/`、`Tests/`、`Helpers/`、`fixtures/`、`goldset/` | `bash scripts/check-toolchain.sh`，再 `bash scripts/ci.sh static <域>`；路径到域的对应见 [checks.yml](../../../.github/workflows/checks.yml) 的 “Select affected domains” |
| AGENTS.md 点名的状态机、锁序、跨进程副作用 | 先改 `specs/tla/`，再 `bash scripts/ci.sh tla`；jar 的下载地址和校验和在 [tla.yml](../../../.github/workflows/tla.yml) |
| `iOS/` | [iOS/README.md](../../../iOS/README.md) 的“检查”一节 |

修失败时只重跑失败的用例：`swift test --no-parallel --filter <用例名>`，修好后再跑一次所选的域。

Linux 云端没有 Xcode 和 `plutil`，`static` 与 Swift 各域都跑不了。能跑的是 `check-repo-rules.py`、`check-model-key-usage.py`、`ci.sh tla` 和 `cargo test --locked --manifest-path Helpers/cairn-ai/Cargo.toml --target-dir .build/cairn-ai`（Rust 1.98 以上）；其余推送后看 GitHub 的 Affected checks。

## 2. 在应用里看结果（仅 Mac，改动影响界面或交互时）

别人可能正在用主检出目录和日常的 Cairn，所以在自己的 worktree 里构建，并换一个 bundle id：会话、偏好和导读都按它分开存放。

```bash
bash scripts/make-app.sh --bundle-id dev.cairn.Cairn.verify --output .build/verify
cache=$(mktemp -d /tmp/cairn-verify.XXXXXX)
open -n -g --env CODEINSIGHT_INDEX_CACHE_ROOT="$cache" -a "$PWD/.build/verify/Cairn.app" /path/to/copied-project
```

- 打开的是项目副本，不是用户正在读的项目。`trust.json` 和检出目录不随 bundle id 隔离，不要在这里授予或撤销信任。
- 只走受影响的流程，从 docs/testing.md 的“原生交互验收与证据”里挑。改前能复现的问题，改后按同样步骤再走一遍。
- 需要 AI 回答时用 `scripts/journey-provider.py` 回放，不用真实密钥。
- 结束后只退出这个实例，不按名字杀 Cairn，再删掉它留下的数据：

```bash
pkill -f "$PWD/.build/verify/Cairn.app/"
rm -rf "$cache" ~/Library/Application\ Support/Cairn/dev.cairn.Cairn.verify ~/Library/WebKit/dev.cairn.Cairn.verify
defaults delete dev.cairn.Cairn.verify
rm -f ~/Library/Preferences/dev.cairn.Cairn.verify.plist
```

## 3. 屏幕锁着或没有授权时

不要停下来等人。先做不需要屏幕的部分：受影响的 `ReaderUITests`、`AppTests` 用例，或先 `swift build`，再运行 `.build/debug/codeinsight-app --self-test-<项>`（各项见 `scripts/run-self-tests.sh`；`make-app.sh` 只构建 release，不会生成它）。必须看真实窗口的步骤攒成一份清单，最后一次性交给用户，不要每次单独要求解锁。

## 4. 汇报

逐项写 PASS / FAIL / SKIP / BLOCKED，带上命令或操作步骤，以及构建来自哪个提交。没跑的写没跑，没排到机器的 CI 不算通过。

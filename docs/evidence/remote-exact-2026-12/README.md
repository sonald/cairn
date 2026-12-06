# 远端精确分析：前提实测与实现方案

状态：方案定稿，未实现，未提交。实测日期 2026-12-06；§8 的八个问题已于同日裁决（用户：“按你的建议定”）。按仓库规则，`docs/` 顶层只放主题文档（`ci.sh static` 目前对本文件报 “not a topic document”）；如需提交，移到 `docs/evidence/remote-exact-2026-12/README.md`。

## 0. 结论摘要

- **四项前提都已实测，没有 BLOCKED。** 在 `ssh bots` 上，四个语言服务器经 ssh 跑 stdio 全部跑通。热请求的往返时间是 2–20 ms（没有测本机对照）。冷启动的大头在服务器自己：rust-analyzer 3–7 s，gopls 约 1 s；Pyright 和 TypeScript 的首个请求要 0.6–2.2 s。
- **架构（定稿）：** 语言服务器跑在远端，用 `bwrap` 沙箱代替本机的 `sandbox-exec`（只读根、只有缓存目录可写、断网）；主机没有可用的 bwrap 时远端 Exact 不可用并提示原因。启动走窗口已有的 `SSHTransport` 自建 master 和现有的 bash 引导串：脚本和参数都经标准输入发送，远端除了缓存目录不写任何文件。会话以占位目录作 `projectURL`，只在 `LSPClient` 收发处把占位前缀改写成远端根（§3.4），漏改的本机读盘继续落空、错误可见。项目外的依赖文件经 ssh 按需只读读取。
- **缓存只写项目外：** 有两层证据。第一层，把项目挂成 overlay，所有写入尝试都会被捕获，四个服务器对项目的写入尝试都是 0。第二层，把项目挂成**可写**，只靠环境变量把写入指走，再对比前后的清单（路径、大小、mtime、ctime，包括 `.git` 和 `target/`），差异为 0 行，`.git/index` 的哈希也不变。删掉 `Cargo.lock` 或 `go.sum` 之后，服务器也没有在项目里补写。
- **需要的环境变量比现在多。** 除了 `CARGO_TARGET_DIR`、`GOCACHE`、`GOPLSCACHE`，还要设 `XDG_CACHE_HOME`（gopls 会写 `~/.cache/goimports`）、`XDG_CONFIG_HOME`（Go telemetry 会写 `~/.config/go/telemetry`）和 `TMPDIR`（proc-macro-srv 和 Node 会写 `/tmp`）。`TMPDIR` 指向的目录必须事先存在：目录不存在时，typescript-language-server 会卡住，gopls 的 definition 会静默返回 `null`。
- **进程生命周期：** 本机 ssh 客户端被杀（相当于关窗或崩溃）后，远端整棵进程树在 1 s 内退出；测过 rust-analyzer、gopls、typescript-language-server，Pyright 没测。链路冻结时（master 被 SIGSTOP），远端进程会一直留着：实测 60 s 后仍在；sshd 没有设置 `ClientAlive*`，上限要看 TCP keepalive（7200 s，按配置推断）。用缓存目录里的 pidfile 租约，可以在重连时杀掉残留，实测有效。
- **裁决（§8）：** 没有 bwrap 就不可用；tsserver 只在项目 `node_modules` 里时拒绝，提示全局安装；缓存放远端 `${XDG_CACHE_HOME:-~/.cache}/cairn/<摘要>`，由现有的缓存清除入口经 ssh 删除；远端 Trusted 沿用本机信任登记；链路冻结后的残留接受，重连时由租约清理；“下载依赖”只给命令；会话用占位目录加前缀改写。

## 1. 实测环境与方法

| 项 | 值 |
|---|---|
| 远端主机 | `bots`：Deepin 25，Linux 6.18.48 x86_64，20 核，30 GB 内存，NVMe，内网 |
| 本机 | macOS（Darwin 27.2），OpenSSH_10.5p1 |
| 用户的 master | `ssh -CY bots`（pid 19214，开着压缩和 X11 转发），`ControlPath=/tmp/ssh_mux_…`。**测试没有复用它** |
| 测试用 master | 自建，参数和 `SSHTransport` 相同：`BatchMode=yes Compression=no ControlPersist=no ServerAliveInterval=15`，socket 放在 `/tmp/cairn-<uid>/`。本沙箱可以直接新建 ssh 连接（0.16 s），不需要绕道 |
| rust-analyzer | 1.99.1 (58cf8f9 2026-10-13)，rustup 代理位于 `~/.cargo/bin`；cargo 1.99.1 |
| gopls | v0.24.0（装在 mise 的 go 1.27.3 下）；项目用的 go 1.27.2（由 `.tool-versions` 钉住） |
| Pyright | 1.1.414（mise `npm:pyright`），node 26.13.0 |
| typescript-language-server | 6.0.2（mise `npm:`），tsserver 用项目里的 TypeScript 5.8.3（理由见 §2.1） |
| 其他 | bubblewrap 0.11.0、git 2.51.0、mise 2026.10.25、python3 3.12、zstd |

测试项目（都在 `~/work`，全程只读）：

| 语言 | 项目 / 单元根 | 规模 | 测试位置 |
|---|---|---|---|
| Rust | `os-superagent` | 81 个源码文件，依赖 clap 等（有 proc macro） | `use clap::{Parser}`（registry）、`use core::{Config}`（项目内） |
| Go | `elu-agent-native-infra/cli` | 107 个文件，有 `go.sum` | `term.IsTerminal`（模块缓存）、import 行 |
| Python | `jev-toolcall` | 367 个文件，`.venv`（uv） | `pytest.fixture`（`.venv`）、项目内的类、`import time`（typeshed） |
| TypeScript | `meloface/web`（workspace，`node_modules` 在上一级） | 18 个 ts/tsx 文件 | `QueryClient`（node_modules）、`./api` 内符号、`document`（lib.dom） |

**写入捕获的办法。** 每次运行都包一层 `bwrap`。`/` 只读挂载；项目目录、`~/.cargo`、`~/.rustup`、`~/go`、`~/.local`、`~/.npm`、`~/.config` 挂成 overlay，upper 层放在 `~/.cache/cairn/probe/ov/<名字>/`；`~/.cache` 和 `/tmp` 换成 tmpfs，退出时把其中的内容列出来。这样每一次写入尝试都会留在 upper 层，同时真实目录不可能被改。另有两个变体：`STRICT`（只有项目是 overlay，其他目录纯只读，相当于产品里的沙箱）和 `PROJ_RW`（项目以真实目录**可写**挂载，用来直接检验环境变量是否足够）。脚本和原始输出放在会话笔记目录 `remote-exact-probe/` 下（不在仓库里）。所有测试结束后，已经删除远端的 `~/.cache/cairn`（测试前不存在），并关闭了自建的 master。

## 2. 前提一：语言服务器的发现

### 2.1 实测

非交互 ssh 执行命令时用的是用户的登录 shell（zsh），但既不是 login 也不是 interactive，`PATH=/usr/local/bin:/usr/bin:/bin:/usr/games`。

| 方式 | rust-analyzer | go / gopls / node / pyright / tsls | 耗时 | 评价 |
|---|---|---|---|---|
| 默认（`zsh -c`） | 无 | 无 | — | 不可用 |
| `zsh -l` | 无 | 无 | — | 这台机器的 `~/.zprofile` 是空的 |
| `zsh -il` | 有 | 有（mise shims） | 170 ms | 会执行交互配置，有副作用，例如输出了 `command not found: atuin`，不采用 |
| `bash -l` | 有 | 有（shims） | 11 ms | 能找到，只是因为这个用户的 `~/.profile` 恰好写了 `. ~/.cargo/env` 和 `mise activate --shims`，不能当作通用办法 |
| `~/.local/bin/mise which <bin>` | — | 真实安装路径 | 6 个约 43 ms | 结果可靠，而且会尊重项目钉住的版本 |
| 固定目录 `~/.cargo/bin` | 有 | — | — | rustup 代理，会尊重 cwd 里的 `rust-toolchain.toml` |

关键发现：

- **工具链和服务器要分开解析。** 在 `elu-agent-native-infra/cli` 目录里，`.tool-versions` 把 go 钉在 1.27.2，而 gopls 只装在 1.27.3 下面。这时 shim 和 `mise x -- gopls` 都失败（`mise which gopls` 只在 `$HOME` 里跑过），报错是 `gopls is not provided by the active go@1.27.2 … gopls is provided by: go@1.27.3`。所以 `go` 在单元目录里解析（得到 1.27.2），`gopls` 在 `$HOME` 里解析（得到 1.27.3 的 v0.24.0）；用 1.27.3 编出来的 gopls 配 1.27.2 的 go，实测工作正常。本机的 `GoplsProvider` 本来就把 gopls 和 go 分开找，远端照搬即可。
- **mise 装的 typescript-language-server 不带 `typescript`。** 本机的 `tsserverURL(fromLanguageServer:)` 在它旁边的 `node_modules` 里找不到 tsserver。bots 上唯一的 tsserver 在项目里（`meloface/node_modules/typescript`），而本机规则 `requireOutsideProject` 拒绝使用项目内的可执行代码。测试时临时用了项目内的那份（在沙箱里、断网）。产品里拒绝使用，按缺失处理并提示全局安装（§8 Q2）。
- `pyright-langserver` 的 mise 包装脚本经 `PATH` 调用 node，所以启动环境里必须带上 node 的 bin 目录。
- Python 解释器照本机规则，用单元目录里的 `.venv/bin/python`（在 bots 上它指向 `/usr/bin/python3.12`）。

### 2.2 发现方式

用 `SSHTransport` 现有的 `exec` 跑一个只读探测脚本，经标准输入送过去，不写任何文件。脚本在**单元目录**里运行，每个工具按下面的顺序找，找到第一个即停：

1. 固定目录：`~/.cargo/bin`、`$GOBIN`、`$(go env GOPATH)/bin`（默认 `~/go/bin`）、`~/.local/bin`、`/usr/local/go/bin`、`/usr/local/bin`。
2. 版本管理器：存在 `~/.local/bin/mise`（或 `PATH` 上有 mise）时，先在单元目录里执行 `mise which <bin>`，失败再到 `$HOME` 里执行一次；asdf 用同样的思路，未实测。
3. 登录 shell 的 PATH：`"$SHELL" -lc 'command -v <bin>'`。不用 `-i`。
4. 都找不到，就算缺失。

探测脚本同时返回每个工具的版本（`--version` / `gopls version` / `go version`）、`GOMODCACHE`/`GOROOT`、rustup sysroot、`bwrap` 是否可用（实际跑一次 `bwrap --ro-bind / / true`），以及 `$HOME`。结果按“主机 + 单元目录”缓存在窗口内存里，“重新连接”或“重新检查”时清掉。

### 2.3 缺失时的提示

沿用本机“精确分析不可用”的状态栏和气泡，文案改成远端版本，并给出可以复制的命令：

> bots 上找不到 gopls。查找过：~/.cargo/bin、~/go/bin、~/.local/bin、mise（在 ~/work/x/cli 和 ~ 下）、zsh 登录 shell 的 PATH。
> 在远端安装后点“重新检查”：`ssh bots 'go install golang.org/x/tools/gopls@latest'`

各语言给出的命令：`rustup component add rust-analyzer`；`go install golang.org/x/tools/gopls@latest`；`npm i -g pyright`；`npm i -g typescript-language-server typescript`（检测到 mise 时改为对应的 `mise use -g npm:…`）。TypeScript 只在项目的 `node_modules` 里找到 tsserver 时，同样按缺失提示，命令是 `npm i -g typescript`，检测到 mise 时是 `mise use -g npm:typescript`（§8 Q2）。`bwrap` 缺失或不能用时，远端 Exact 不可用，单独提示原因：没有安装，或者主机不允许非特权 user namespace（§8 Q1）。“下载依赖”这类会联网的动作在远端不代为执行，只给可复制的命令（§8 Q7）。

## 3. 前提二：经 ssh 跑 LSP

### 3.1 往返时间

所有数字都包含 ssh 多路复用通道和 bwrap。“就绪”的口径与本机相同：rust-analyzer 看首个 `quiescent=true`，gopls 看首个进度结束；Pyright 和 TS 启动即就绪。“热 definition”是同一位置连续第二、三次请求的耗时。

| 语言 / 场景 | initialize | 打开文件 → 就绪 | 首个 definition | 热 definition | hover |
|---|---|---|---|---|---|
| Rust Safe（无构建脚本 / proc macro） | 81 ms | 3.30 s | 8 ms | 2–4 ms | 8–18 ms |
| Rust Trusted，冷 target | 32–49 ms | 7.0–7.6 s（其中构建 compile-time deps 4.2–4.6 s） | 3–5 ms | 2 ms | 4–18 ms |
| Rust Trusted，热 target | 24–34 ms | 2.6–2.7 s | 3 ms | 2 ms | — |
| Go，冷缓存 | 34–122 ms | 0.64–0.97 s | 233–284 ms | 1–2 ms | 12 ms |
| Go，热缓存 | — | 0.23 s | 50 ms | — | — |
| Python | 145 ms | 0 | 547–630 ms | 2–16 ms | 2–8 ms |
| TypeScript | 82–84 ms | 0（tsserver 初始化进度 1.27 s） | 1.2–2.2 s | 2–75 ms | 3–9 ms |
| 正常 shutdown + exit | 14–390 ms（rust-analyzer 约 0.36–0.39 s） | | | | |

基线：在已有 master 上开一个通道再退出，耗时 ≤10 ms。经 ssh `cat` 读依赖文件：1.38 MB 的 `lib.dom.d.ts` 用 143 ms，15 KB 的 `derive.rs` 用 25 ms（都包含本机启动 ssh 进程的时间）。LSP 报文本身很小，压缩没有意义，和 `SSHTransport` 的 `Compression=no` 一致。

### 3.2 复用 ControlMaster 和 `SSHTransport`

- **复用 Cairn 自建的 master，不复用用户的。** 用户的 master 开着 `-C` 和 X11 转发，`SSHTransport` 的注释和 architecture.md 已经说明不复用的理由。LSP 进程是这条 master 上的又一个通道，开销 ≤10 ms。
- **启动方式可以保持“远端命令行是常量”的约束，已实测。** 用 `SSHTransport` 现有的 bash 引导串 `bash -c 'IFS= read -r -d "" s;eval "$s"'`，标准输入依次送：启动脚本、`\0`、各字段（缓存目录、单元目录、argv 个数、argv…，每个以 `\0` 结尾）。启动脚本先 `mkdir -p` 缓存子目录、`cd` 到单元目录，然后 `exec bwrap … env … server`，之后的 LSP 报文接着走同一个标准输入。bash 的 `read` 在管道上逐字节读，不会多吃后面的 LSP 字节。实测 rust-analyzer 这样启动，initialize 24 ms，就绪 2.6 s。**python 引导串不能用于 LSP**：`sys.stdin.buffer` 带缓冲，会把后面的 LSP 字节一起读走。这一点是推断，没有实测。
- **接入 `LSPClient`：** 现有的 `init(executableURL:arguments:…)` 已经能起任意进程，并用 `ci_process_guard` 登记本机 pid。远端只需把 `/usr/bin/ssh` + `SSHTransport` 的公共参数 + 主机 + 引导串作为进程，再在 initialize 之前写入启动前导字节。登记的本机 ssh pid 一死，远端在 1 s 内跟着退出（见 §5）。
- `SSHTransport` 需要新增两个接口：给出“启动 LSP 用的进程参数和前导字节”，以及按绝对路径只读读取依赖文件（见 §3.3）。现有的 `readFile` 由 `checkRelative` 守着，拒绝绝对路径和 `..`，这个约束保持不变。

### 3.3 路径与 URI 映射

**原则（已裁决，§8 Q8）：会话里的 `projectURL` 是本机占位目录**，和协调器、信任登记、会话槽、窗口归属、`IndexCache` 用的是同一个身份。`LSPClient` 发送报文时把占位前缀改写成远端根（例如 `file:///home/deepin/work/os-superagent`），收到报文时再改回来，所以服务器看到、返回的都是远端路径，会话以上看到的都是占位路径。理由见 §3.4。

带路径的请求和响应（实测加代码检查）：

| 方向 | 位置 | 处理 |
|---|---|---|
| 请求 | `initialize.rootUri` / `workspaceFolders` | 远端根 |
| 请求 | `didOpen` / `didClose` / 各种 position 请求的 `textDocument.uri`（`LSPLanguageSession` 里用 `projectURL.appendingPathComponent(path).absoluteString` 构造） | 不用改，发送时由 `LSPClient` 改写前缀 |
| 请求 | `workspace/didChangeWatchedFiles`（`ExactFileChange.changes(under: root)`） | 照传占位根，发送时改写 |
| 请求 | call hierarchy 的 `item.uri`（原样回传服务器给的值） | 不用改 |
| 配置 | Pyright 的 `python.pythonPath`、TS 的 `tsserver.path`、gopls/rust-analyzer 的 initializationOptions | 由远端探测结果填入远端绝对路径 |
| 响应 | `Location.uri` / `LocationLink.targetUri`（definition、typeDefinition、implementation、references）、`CallHierarchyItem.uri`、`publishDiagnostics.uri` | 收到时把远端根前缀改回占位根，之后 `relativeProjectPath(_:projectURL:)` 照旧把项目内路径转成相对路径。项目外的绝对路径（依赖文件）保持远端形态，并标记为远端路径，交给下文的依赖读取 |
| 响应 | hover 的 markdown（可能含文件链接） | 是否解析其中的链接没有查代码，S5 时确认 |

实测返回的依赖路径：`~/.cargo/registry/src/index.crates.io-…/clap_builder-4.6.7/src/derive.rs`、`~/go/pkg/mod/golang.org/x/term@v0.35.0/term.go`、`~/.local/share/mise/installs/npm-pyright/1.1.414/…/typeshed-fallback/stdlib/time.pyi`、`<项目>/.venv/lib/python3.12/site-packages/_pytest/fixtures.py`、`meloface/node_modules/%40tanstack/query-core/src/queryClient.ts`、`meloface/node_modules/typescript/lib/lib.dom.d.ts`。**URI 是百分号编码的**（`%40`），一律经 `URL(string:)` 解码后再比较，不能拿原始字符串做前缀比较。

**依赖文件在本机怎么打开：** 本机现在对绝对路径的依赖文件直接 `Data(contentsOf:)`（`AppModel`），远端改为经 `SSHTransport` 新增的绝对路径只读读取。为了不让任意绝对路径都能经 ssh 读，只放行 prepare 时确定的依赖根：rustup sysroot、`$CARGO_HOME/registry/src`、`GOMODCACHE`、`GOROOT/src`、服务器安装目录（typeshed、TS lib）、单元目录及其上级的 `node_modules`、`.venv`。在项目根内的依赖（`.venv`、`node_modules`）照常经现有的相对路径读取，因为 `RemoteSnapshot` 和 `readFile` 都覆盖它们。读取结果只放在内存里，不落盘，与“本机不存源码副本”的裁决一致。

**还要换掉的本机磁盘假设：** `ExactProfileKey` 里按 `projectURL` 读磁盘的那条初始化（改用已有的按快照读的版本）；各 provider 的 `FileManager.isReadableFile`、`resolvingSymlinksInPath`、`requireOutsideProject`（改为使用远端探测结果）；`AppModel.isDependencyFile` / `ExactCoordinator.isDependencyFile` 的依赖根（改为远端依赖根）；待命槽内存上限 `physicalFootprint(of:)`（量到的是本机 ssh 进程，没有意义，远端改为读 `/proc/<pid>/status` 或者不设待命槽）。远端项目没有历史功能，所以只用到工作区一个槽，`DependencyBorrowing` 和检出目录都不涉及。

### 3.4 为什么用占位目录加前缀改写

architecture.md 不把远端地址塞进 `root: URL`，理由是漏改的地方会去读本机同名路径，悄悄显示错的文件；占位目录是空的，漏改处读不到文件，错误可见。如果 Exact 会话直接用 `file:///home/deepin/…` 作 `projectURL`，§3.3 列出的 `ExactProfileKey` 按盘读、provider 的 `FileManager` 检查、`AppModel` 的 `Data(contentsOf:)` 只要漏改一处，就会去读本机的 `/home/deepin/…`。

因此会话内部用占位目录，URI 改写只发生在 `LSPClient` 的收发两处：发送时占位根 → 远端根，接收时远端根 → 占位根。漏改的读盘落到空的占位目录，错误依然可见。代价是每条报文都要扫一遍 URI；服务器给出的项目外绝对路径（依赖）仍然是远端形态，要标记为远端路径，读取时走 ssh，不读本机磁盘。

注意：S1/S4 用本机假 `commandPrefix` 的测试里，“远端”根是本机真实存在的目录，**测不出**漏改的读盘。需要专门的测试：假远端根放在本机不存在的路径下，或者用 bots 实测。

## 4. 前提三：缓存只写项目外

### 4.1 结果

| 服务器 | 项目内写入（overlay upper） | 项目可写 + 只靠环境变量时的清单差异 | 项目外、`~/.cache/cairn` 之外的写入（没有重定向时） | 需要的变量 |
|---|---|---|---|---|
| rust-analyzer Safe | 0 | — | `~/.cargo/.global-cache`、`.package-cache` | `CARGO_TARGET_DIR`、`TMPDIR`、`CARGO_NET_OFFLINE=true` |
| rust-analyzer Trusted（冷） | 0；`target/` 没动 | **0 行**；`.git/index` sha256 前后相同（a7c6e4d2…） | 上面这些加上 `.package-cache-mutate`、`/tmp/proc-macro-srv*` | 同上 |
| rust-analyzer，删掉 `Cargo.lock`（项目副本，Safe 和 Trusted 各一次） | **不生成 `Cargo.lock`** | — | 同上 | 同上 |
| gopls | 0 | **0 行**；`.git/index` 相同（c82cc48e…） | `~/.cache/goimports/…`、`~/.config/go/telemetry/…` | `GOCACHE`、`GOPLSCACHE`、`XDG_CACHE_HOME`、`XDG_CONFIG_HOME`、`TMPDIR`、`GOTOOLCHAIN=local`、`GOPROXY=off`，去掉 `GOFLAGS` |
| gopls，删掉 `go.sum`（副本） | 顶层 `ls` 未见 `go.sum`（没有做完整清单）；definition 返回 `null` 并有诊断 | — | `~/.config/go/telemetry` | 同上 |
| Pyright | 0 | — | 无 | `XDG_CACHE_HOME`/`TMPDIR`（预防性） |
| typescript-language-server | 0 | — | `/tmp/node-compile-cache`、`/tmp/<hash>` | `TMPDIR` |

补充：

- 只读挂载 `~/.cargo`（`STRICT`）时，rust-analyzer 在 Safe 和 Trusted 下都照常工作，cargo 对 lock 文件写不进去时能容忍。这和本机沙箱只放行缓存目录写入的行为一致。
- 设了全部变量之后，gopls、Pyright、TS 在非 `STRICT` 模式下，各 overlay 的 upper 层和 tmpfs 都是 0 条，也就是缓存目录之外一个字节都没写。
- 体积（冷启动一次）：Rust `target/` 148 MB（81 个文件的 crate），Go `go-build` 6.5 MB + `gopls` 5.4 MB + `xdg` 2.6 MB。Pyright 和 TS 几乎为 0。
- 本次实测确认，删掉 `Cargo.lock` 之后 rust-analyzer 1.99.1 不会在项目里重建它。机制没有追查（`target` 里也没找到 `Cargo.lock`）；换一个 rust-analyzer 版本时需要复测。

### 4.2 推论

环境变量能管住这四个服务器**已知会写的位置**，但不能防住未知的写入。本机靠沙箱兜底，远端同样用 `bwrap`：`--ro-bind / /`、`--bind <缓存目录>`、`--tmpfs /tmp`、`--unshare-net`、`--die-with-parent`，再加上 §4.1 列出的环境变量。这样“项目一个字节不改”和“禁网”由内核保证，不靠服务器自觉。bots 允许非特权 user namespace：`bwrap` 实际跑通，`max_user_namespaces=124833`，内核没有 `unprivileged_userns_clone` 和 AppArmor 的限制开关。在没有 bwrap、或者不允许非特权 user namespace 的主机上（例如默认开着 AppArmor 限制的 Ubuntu 23.10 及以后，未实测），远端 Exact 不可用，不退回只靠环境变量运行（§8 Q1）。所以 `~/.cargo` 的锁文件和 `.global-cache` 写入总是被沙箱挡住，§4.1 已实测 rust-analyzer 照常工作。

## 5. 前提四：进程生命周期与冷构建

| 场景 | 结果（实测） |
|---|---|
| sshd 配置 | `sshd_config` 与空的 `sshd_config.d/` 都没有设置 `ClientAlive*`、`TCPKeepAlive`、`MaxSessions`，按 OpenSSH 默认：ClientAliveInterval 0，MaxSessions 10。一条 master 上读取循环、捕获、探测和各语言服务器共用这 10 个会话 |
| 正常关闭（shutdown/exit） | 14–390 ms，ssh 退出码 0，没有残留 |
| 本机 ssh 客户端被 `kill -9`（相当于关窗、App 崩溃、`ci_process_guard` 收尸） | rust-analyzer（连同 proc-macro-srv）、gopls（连同 telemetry 子进程）、tsls（连同 tsserver 子进程）的整棵树在 **1 s 内**全部退出（Pyright 未测）。去掉 `--die-with-parent` 结果也一样：sshd 关掉通道，服务器读到 EOF 就退出 |
| 链路冻结（对 master 发 SIGSTOP，模拟睡眠或断网） | 60 s 后远端进程树仍然全部存活。bots 的 sshd 没有设置 `ClientAlive*`（默认 0），`tcp_keepalive_time=7200`，所以**推断**最长要两个多小时才会被回收，这一点没有实测 |
| 冻结后重连（新会话用同一个租约文件） | 启动脚本读到 pidfile，确认该进程的 environ 里带着同一个租约标记后，杀掉它的进程组，旧进程树随即全部消失。远端命令的 pid = pgid = sid（sshd 会 setsid），所以按进程组杀能覆盖全部子进程 |
| 冷构建 | 见 §3.1：Rust Trusted 冷启动 7.0–7.6 s（构建 4.2–4.6 s，20 核），Go 冷启动不到 1 s |

做法：

1. 在缓存目录里放租约文件 `run/<语言>.pid`。启动脚本先检查旧 pid，确认 environ 里的 `CAIRN_LSP_LEASE=<租约文件路径>` 匹配（防止 pid 复用后误杀别人的进程），再杀掉它的进程组，然后写入自己的 pid 并 `exec`。重连、重开窗口、换信任模式都会经过这一步。
2. 关窗和 App 退出走正常 shutdown，失败时依赖 `ci_process_guard` 杀掉本机 ssh，远端会在 1 s 内跟着退出。
3. 冻结之后一直不重连，残留进程会留到 TCP keepalive 超时。这一点接受，不做远端空闲看门狗；下次连接时由第 1 条的租约清理（§8 Q6）。
4. 断线时窗口沿用现有的“已断开”状态，Exact 进入不可用；重连成功后协调器冷启动会话，旧进程由租约清理。

## 6. 架构

```
本机 Cairn                                          远端（ssh）
ExactCoordinator ── 身份：占位目录 root
  └─ RemoteExactLaunch（新）
       ├─ 探测：SSHTransport.exec(探测脚本) ─────▶ 固定目录 / mise which / $SHELL -l
       └─ LSPClient(进程 = /usr/bin/ssh + 公共参数 + 引导串，
                    写入前导：启动脚本 + 字段) ─────▶ bash 引导 → 启动脚本：
            URI 前缀改写：占位 ⇄ 远端根（§3.4）                    mkdir 缓存子目录；租约；cd 单元目录
                                                         exec bwrap(只读根，可写缓存，断网)
                                                           env(重定向变量) server --stdio
依赖文件 ◀── SSHTransport.readAbsolute(允许的根) ◀──── ~/.cargo/registry、GOMODCACHE、typeshed…
```

- **缓存目录：** `${XDG_CACHE_HOME:-$HOME/.cache}/cairn/<sha256(远端真实路径) 的前 16 个十六进制字符>/`，下面放 `target`、`go-build`、`gopls`、`xdg`、`xdg-config`、`tmp`、`run`。`XDG_CACHE_HOME` 取远端非交互 ssh 环境里的值，由探测脚本解析一次并返回，启动和清除都用这个结果，两边不会算出不同的路径。
- **缓存清除：** 现有的应用级入口（设置里的“清除检出目录”，`clearCheckoutsAppLevel`）先停掉所有窗口的 Exact，再删本机检出目录。远端窗口在这一步里经 ssh 删除自己项目的缓存目录（`rm -rf` 的目标必须落在探测返回的 `…/cairn/<摘要>` 下）。按钮文案和说明要改成同时覆盖远端缓存。没有打开窗口的远端项目，缓存清不到，需要在说明里写明。
- **信任模式：** 沿用本机的信任登记，按项目记录，键是占位目录（§8 Q5）。Safe 关掉构建脚本和 proc macro（沿用本机的 initializationOptions）；Trusted 打开它们，会在远端主机上运行项目的构建脚本和 proc macro，但 `target` 仍然放在缓存目录里，这一点和本机 Trusted 允许写项目 `target/` 不同，依据是 12-05/12-06 的裁决。两种模式都断网。
- **一致性：** 服务器读的是远端磁盘上的当前内容，阅读区读的也是远端当前内容，两边一致。重新捕获时，用两份 `RemoteSnapshot` 的差异发送 `didChangeWatchedFiles`，逻辑和本机相同。远端服务器在 bwrap 里能用 inotify，可能会和 Cairn 的通知重复，这无害。
- **产品承诺要改：** product.md 现在写着远端“不在远端写任何文件”，要改成“只写 `~/.cache/cairn/…`，从不写项目目录”。

## 7. 改动涉及的模块与实施顺序

| 步骤 | 内容 | 模块 | 验证 |
|---|---|---|---|
| S1 | `SSHTransport` 提供 LSP 启动参数与前导字节，新增 `readAbsolute`（只放行给定的根） | `CodeInsightEngine/SSHTransport.swift` | 单测：用现有的本机 `commandPrefix` 假 ssh，启动一个回显 LSP 的脚本，检查前导之后的字节原样到达、`readAbsolute` 拒绝根外路径和 `..`；在 bots 上手动跑通 rust-analyzer 的 initialize |
| S2 | 远端探测脚本与结果解析（含 bwrap 可用性和缓存根）；缺失、bwrap 不可用、tsserver 只在项目内三种状态的文案和可复制命令 | 新增 `CodeInsightExact/RemoteToolchain.swift`；`Localizable.strings` | 单测：解析探测输出（mise 钉版本、gopls 只在全局、全部缺失、bwrap 失败、tsserver 只在项目内）；在 bots 上解析出 §1 的版本；关掉 PATH 和 mise 的假主机能显示提示 |
| S3 | 远端启动：沙箱参数、环境变量、缓存目录、租约；四个 provider 接受远端路径的启动描述，不再做本机文件检查，`requireOutsideProject` 改为对远端根检查 | `Sandbox.swift`（加 bwrap 版本）、四个 `*Provider.swift`、`LSP.swift`（前导写入） | 用 §1 的 overlay 方法复测，四个服务器的项目写入为 0，并做一次 `PROJ_RW` 清单对比；单测：生成的 bwrap 参数和环境变量 |
| S4 | 协调器：去掉占位目录分支里的 `markUnavailable`；在 `LSPClient` 收发处改写 URI 前缀（占位根 ⇄ 远端根）；信任登记照本机按占位目录查；`ExactProfileKey` 用按快照读的版本；依赖根取远端的 | `ExactCoordinator.swift`、`ExactProvider.swift`、`LSP.swift` | 现有协调器测试加远端用例（假 provider），其中假远端根放在本机不存在的路径下，断言没有本机读盘；在 App 里打开 bots 上的四个项目，⌘ 单击项目内符号能跳转（用 LCU 驱动，截图证明可见） |
| S5 | 依赖文件经 ssh 打开；`isDependencyFile` 认出远端依赖根；百分号解码 | `AppModel.swift`、`ContextWindowModel` | 在 App 里打开 `clap_builder/derive.rs`、`term.go`、`time.pyi`、`lib.dom.d.ts`，显示为依赖文件、只读，内容正确 |
| S6 | 生命周期：关窗 / 断线 / 重连；待命槽内存量改为远端或者不设；“清除检出目录”同时经 ssh 删除远端缓存目录 | `ExactCoordinator.swift`、`CodeInsightApp.swift`（`clearCheckoutsAppLevel`）、`ReaderSettingsWindowController.swift` 与 `Localizable.strings`（文案） | 在 bots 上用 `ps` 检查三个场景：关窗 1 s 内无残留、SIGSTOP master 后重连旧进程被杀、App 被 kill 后无残留；点清除后远端 `…/cairn/<摘要>` 消失、项目清单不变 |
| S7 | 文档 | `docs/product.md`（远端一节和限制表）、`docs/architecture.md`（远端身份与精确分析） | `bash scripts/ci.sh static` |

每一步都能单独合入：S1–S3 在 S4 打开开关之前对用户不可见。S2 可以和 S1 并行。

## 8. 已裁决（2026-12-06）

用户原话：“按你的建议定”。

1. **没有 bwrap、或者不允许非特权 user namespace 的主机：** 远端 Exact 不可用，提示原因。不退回只靠环境变量运行。
2. **tsserver 只在项目的 `node_modules` 里：** 拒绝使用，按缺失提示在远端全局安装 typescript；检测到 mise 时给出 mise 的命令。
3. **cargo 写 `~/.cargo`：** 不适用。只有允许无沙箱运行时才会发生，第 1 条已排除；在 bwrap 里这些写入被挡住，rust-analyzer 照常工作（§4.1）。
4. **远端缓存：** 位置遵守远端的 `$XDG_CACHE_HOME`（未设时为 `~/.cache`），放在其下的 `cairn/<摘要>`。纳入现有的缓存清除入口，经 ssh 删除该项目的缓存目录（§6）。
5. **远端 Trusted：** 沿用本机的信任登记，按项目记录，键是占位目录。
6. **链路冻结后的残留：** 接受，重连时由租约清理，不做远端看门狗。
7. **远端“下载依赖”：** 只给可复制的命令，不代为执行。
8. **会话路径：** 用占位目录作 `projectURL`，在 `LSPClient` 收发处改写 URI 前缀（§3.4）。

## 9. 局限

- 只测了一台主机（内网、20 核、NVMe），而且只测了小项目：Rust crate 81 个文件，Go 107 个文件。大仓库的冷构建时间、rust-analyzer 的内存占用、`target` 体积都没有测。
- 测试路径里始终有 bwrap 和 overlay，overlay 对首次读取会有少量开销。用的是自建的不压缩 master，没有测用户那条 `-C` master 下的数字。
- 只测了 definition 和 hover，没有测 references、call hierarchy、implementation 的往返和返回体积。
- 链路冻结只测了 60 s，两小时这个上限是按 sysctl 推断的。真实断网（没有 FIN）和机器睡眠都没有测。
- 远端登录 shell 只见过 zsh，探测脚本里 bash、fish 的分支没有验证。

## 10. 实施后的验收（2026-12-06，bots）

S1–S7 实施后，用隔离包名的测试版应用和临时的真实 ssh 测试（不入库）验收。

| 项目 | 方法 | 结果 |
|---|---|---|
| 无沙箱主机 | 单测，假主机没有 bwrap | 显示“…没有 bwrap…”，`~/.cache/cairn` 下没有创建目录（探测在 `mkdir` 之前检查 bwrap） |
| Rust（os-superagent，安全模式） | 应用内，上下文面板 | 项目内 `Config` → `src/core.rs:151`；依赖 `rusqlite::params` → `/home/deepin/.cargo/registry/src/…/rusqlite-0.41.1/src/lib.rs:196`，内容与远端一致（本机没有 `/home/deepin`） |
| Rust 受信任 | 应用内授信，远端 `stat`/`find` | proc-macro-srv 启动；`target/` 写在缓存目录（266 MB）；项目的 `Cargo.lock`、`Cargo.toml`、`.git/index`、`target/` 的大小和 mtime 都不变 |
| Go（elu-agent-native-infra/cli） | 真实 ssh 直接调会话（应用内后台点 `time.Minute` 时面板没有更新，原因未查明） | `time.Minute` → GOROOT `src/time/time.go:939`（定义）与 `:915`（类型）；`[]ciCheck` → `cmd/xx/ci.go:29`；依赖文件经连接读到 63257 字节；`go.mod`、`go.sum` 不变，项目内没有新文件 |
| Python（jev-toolcall） | 同上（应用内没有跑过：窗口默认选中项目里的 Rust 子单元 `spikes/gpui-knob`） | 项目内 `Plan` → `planner.py:101`；venv 里的 `pytest.mark` → `_pytest/mark/structures.py`；`ThreadPoolExecutor`、`json` → typeshed 存根和 `/usr/lib/python3.12/…` 源码 |
| TypeScript（meloface） | 同上，只读到英文文案 | 拒绝，提示“…only the project's own node_modules… Install on bots: mise use -g npm:typescript” |
| 关窗 | 远端 `ps` | 约 4 s 内服务器、bwrap、本机 master 都退出 |
| 清除检出目录 | 应用内设置 | 旧服务器结束，缓存目录被删除后由重启重新创建（birth 时间在清除之后） |
| 强杀应用 | `kill -9`，远端 `ps` | 远端服务器 2 s 内退出 |
| 租约 | 用同一启动脚本和同一缓存目录手动启动 | 新启动按租约文件和环境变量结束了正在运行的旧服务器 |
| 项目零写入 | 会话结束后在四个项目上 `find -newermt <会话开始>`（含 `.git`） | 都没有新文件；`spikes/gpui-knob` 的 `Cargo.lock`、`target/` 仍是 11 月 14 日的 |

验收中发现并修正：

- **Python 标准库：** pyright 经 venv 的基础解释器把标准库解析到 `/usr/lib/python3.12`，这个目录原先不在依赖根里，整个 definition 查询因此失败。现在探测在沙箱里运行同一个解释器（`-I`，项目虚拟环境里的也运行，pyright 自己取搜索路径时同样会运行它），把 `sys.path` 中项目外的目录记为依赖根。项目里的 `.pth` 能往 `sys.path` 里加任意目录，所以探测丢掉 `/`、家目录及其上级这样的根（任何语言的依赖根都过这道检查）。实测：沙箱里的假解释器输出 `/`、`/home`、`/home/deepin`、`/home/deepin/`、家目录下的子目录和 `/usr/lib`，只留下后两项；jev-toolcall、os-superagent 的依赖根与修改前相同。家目录里的子目录（如 `~/.ssh`）仍可被 `.pth` 加进来，没有另设黑名单。

没有验证的部分：

- **共享数据目录：** “清除检出目录”是对共享的 `~/Library/Application Support/CodeInsight` 执行的（当时占用 0 KB）；共享的 `index-cache` 里留有当天测试产生的条目，没有删。

- **⌘ 单击和悬停：** 后台控制做不了 ⌘ 单击，所以阅读区打开依赖文件和悬停都没有在应用里点验。Go、Python 也没有在应用界面里逐项点验。
- **断线与重连（S6）没有在应用里验证：** 租约测试结束了应用的服务器，它的 ssh 通道也随之退出，但 30 多秒后状态栏仍显示“就绪”。之后屏幕锁定，没能发请求看应用是否重启、重启时是否按租约清理残留。
- **本机 ssh master 残留：** 应用被 `kill -9` 后，本机的 ssh ControlMaster（`-N`）不会退出。master 的启动代码与改动前相同，这是远端阅读原有的行为。
- **面板文案：** 上下文面板对包名（如 Go 的 `time`）显示“类型需要精确分析 · 未就绪”。直接调用时 gopls 对包名的 typeDefinition 返回错误（`cannot find type name(s) from type invalid type`），面板大概是把这个错误显示成了“未就绪”。没有和本机 Go 项目对照。

## 附录 A：历史功能（远端只读 git），简评

- **可行性：** 在 bots 上执行 `git --no-optional-locks log / ls-tree -r / cat-file --batch`（从 HEAD~5 的树里读出 709 KB 对象），总共 25 ms；`.git` 的清单差异 0 行，`.git/index` 哈希不变。`--no-optional-locks`（也就是 `GIT_OPTIONAL_LOCKS=0`）可以防止 git 顺手刷新索引。`git status` 仍然禁止。
- **建议路径：** 在 `SSHTransport` 的读取循环旁边，常驻一个 `git cat-file --batch` 通道作为对象源，revision 快照用 `ls-tree -r -z` 构造，这样阅读、索引、比较都能用现有的 `Snapshot` 抽象。版本选择器需要远端 `git log`。本机 libgit2 不能直接读远端的 `.git`。
- **commit 下的精确分析：** 需要在远端缓存目录里建检出目录（独立仓库，alternates 指向远端 `.git/objects`，对应本机的 `CheckoutRoot`），只写缓存目录，没有实测。建议放在工作区精确分析上线之后再做。

## 附录 B：复现

脚本：`sbx.sh`（沙箱 + overlay 写入捕获）、`lspprobe.py`（LSP 计时，并收集响应里的 URI）、`manifest.sh`（清单）、`lease.sh`（租约）、`launcher.sh`（stdin 启动脚本）、`life.sh`（生命周期）。原始输出在 `raw-output/`。这些文件都在本组会话的笔记目录 `remote-exact-probe/` 下，不在仓库里。把脚本放到远端的 `~/.cache/cairn/probe/` 下运行，用完后删掉整个 `~/.cache/cairn`。

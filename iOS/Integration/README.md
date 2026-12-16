# 远端 Exact 集成验证

这里的测试需要专用 Linux 测试用户。不要把生产密码、密钥或项目放进本目录。脚本启动真实语言服务器，并在结束时停止服务器、删除这份测试项目的 iOS 远端分析缓存。

## 复现

1. 先从仓库根目录执行 `bash scripts/ios-prepare.sh`。在已启动的 arm64 iPhone 模拟器上测试，使用 `xcrun simctl list devices booted` 确认 UDID。
2. 准备支持 SSH、SFTP、Bash 和 bwrap 的隔离 Linux 环境。给专用账户配置临时 Ed25519 公钥。把 [project](project) 下的 13 个文件原样放在远端同一目录下，保留各子目录。安装 Rust、Go、Node、Python 和下表中的语言工具，工具放在项目目录外。确认该用户可执行 `bwrap --ro-bind / / --dev /dev --proc /proc --unshare-net true`。
3. 从可信渠道获取 SSH 主机密钥指纹。使用绝对路径指定专用测试私钥，脚本的参数中只传文件路径。测试程序使用不带口令的临时测试密钥。

```sh
bash scripts/ios-check-remote.sh "$SIMULATOR_UDID" "$HOST" "$PORT" "$USER_ON_HOST" \
  "$TEST_KEY_PATH" "$HOST_FINGERPRINT" "$REMOTE_FIXTURE_ROOT"
```

[RemoteCheck.swift](RemoteCheck.swift) 链接实际应用的索引、语法、SSH 与 Exact 代码。它在模拟器进程中运行，不覆盖 SwiftUI 操作。测试包含中文、空格目录名及标识符前的多字节字符，验证 UTF-8 与 LSP 位置换算、取消后查询、会话复用、定义、引用、悬停、双向调用关系。Python 额外检查关闭后重新启动，Go 和 TypeScript 额外检查类型及实现，Go 还要读出工具链中 Println 的定义。

## 本次实测

2026-12-13，Apple Silicon、Xcode 27.2、iOS 27.0 模拟器，通过 SSH 连接独立的 OrbStack Debian 13 arm64 虚拟机。五组查询全部通过。输入与结果为测试样例，未访问用户的生产项目。

| 源文件 | 服务器 | 关键结果 |
| --- | --- | --- |
| python/main.py | Pyright 1.1.407 | calc.py 第 1 行第 5 列，重建会话后仍然一致 |
| typescript/main.ts | typescript-language-server 4.3.4，TypeScript 5.9.3 | math.ts 第 1 行第 17 列，接口和实现分别为第 3、4 行 |
| typescript/view.tsx | 同上 | 复用 TypeScript 会话，引用中包含 TS 和 TSX |
| go/main.go | gopls 0.16.1，Go 1.24.4 | math.go 第 2 行第 6 列，读取 fmt/print.go 第 313 行 |
| rust/src/main.rs | rust-analyzer 1.100.1 | src/math.rs 第 1 行第 8 列，双向调用为 main 和 twice |

首次 Go 测试发现 Debian 的 GOROOT/src 指向另一个目录。探测脚本现在明确授权该源目录，读取前会分别检查原路径和实际路径。旧版 rust-analyzer 1.85.1 在此样例的出站调用查询中返回 invalid offset，升级后通过。最终检查确认远端样例的 13 个文件哈希不变，专用账户的 iOS 分析缓存清空，语言服务器退出。

## 界面验证

[RemoteFlowTests.swift](../UITests/RemoteFlowTests.swift) 在 iPhone 17 模拟器、英文界面、默认代码字体下运行。把上述样例中的 python 目录单独用作远端根目录。通过测试运行器的环境变量设置 `CAIRN_TEST_HOST`、`CAIRN_TEST_FINGERPRINT` 和 `CAIRN_TEST_PASSWORD`，可用 `CAIRN_TEST_USER`、`CAIRN_TEST_PORT` 和 `CAIRN_TEST_ROOT` 覆盖默认值。仅使用一次性测试密码，XCTest 日志可能记录输入事件。不要将含密码的测试配置或完整日志提交到仓库。

实测通过应用表单登录、确认指纹、选择 main.py 中的 twice、启用分析、等待 Pyright 验证结果并跳转到 calc.py。其他语言走上面的实际协议测试，未逐个重放界面。未验证实体 iPhone、其他服务器版本、所有网络中断情况或所有项目配置。

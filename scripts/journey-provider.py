#!/usr/bin/env python3
"""Loopback OpenAI replay for Journey integration tests and isolated app runs.

python3 scripts/journey-provider.py --fixture cairn --project /tmp/new-copy
Use printed URL, model journey-cairn (or journey-parser for --fixture parser).
Prefix a prompt with [wait] to test Stop, [fail-once] to test Retry.
Only copies source to a new directory. Never logs request bodies.
"""
import argparse
import json
from http.server import BaseHTTPRequestHandler, ThreadingHTTPServer
from pathlib import Path
import shutil
import time

repo = Path(__file__).resolve().parents[1]
parser_root = repo / ".build/checkouts/swift-argument-parser"
fixtures = {
    "cairn": [
        ("Sources/CodeInsightAI/AIRun.swift", "func cancel() -> Bool", 9,
         "停止当前轮", "Swift 取消工具任务并递增轮次，随后发送 cancel。", "沿消息协议查看 Rust 的接收端。"),
        ("Helpers/cairn-ai/src/main.rs", "Request::Cancel { conversation } =>", 9,
         "保留会话", "Rust 中止运行中的请求，清理未完成的消息，不删除会话。", "查看清理函数如何选择要丢弃的消息。"),
        ("Helpers/cairn-ai/src/main.rs", "fn drop_unanswered_tail(", 12,
         "清理未回答的尾部", "逐个移除缺少响应的工具调用和用户消息，直到遇到完整的历史。", "下一站是验证后续提问的测试，不是生产调用。"),
        ("README.md", "## Build and run", 3,
         "构建应用", "README 说明构建所需的工具链。", "这一步不是源码文件，导读面板和说明应保持可见。"),
        ("Tests/CodeInsightAITests/AIConversationTests.swift", "func askingAfterACancelDuringTools", 29,
         "下一问仍可完成", "测试在工具调用尚无结果时取消并再次提问，检查发给模型的历史仅有一个用户问题，没有未回答的工具调用。", "还可检查 Rust 的工具取消测试。"),
    ],
    "parser": [
        ("Sources/ArgumentParser/Parsable Types/ParsableCommand.swift", "public static func main(_ arguments:", 16,
         "Command entry", "The synchronous entry parses arguments before calling run().", "Inspect parseAsRoot."),
        ("Sources/ArgumentParser/Parsable Types/ParsableCommand.swift", "public static func parseAsRoot(", 7,
         "Choose arguments", "The command uses explicit arguments or drops the executable name.", "Follow parser.parse."),
        ("Sources/ArgumentParser/Parsing/CommandParser.swift", "mutating func parse(", 46,
         "Dispatch parsing", "The parser handles custom completion before ordinary parsing.", "Inspect parseBesidesCustomCompletion for subcommands."),
    ],
}


def draft(name, project):
    result = []
    root = repo if name == "cairn" else parser_root
    if project:
        project.mkdir(parents=True, exist_ok=False)
    for path, marker, length, title, explanation, connection in fixtures[name]:
        source = root / path
        lines = source.read_text().splitlines()
        start = next(i for i, line in enumerate(lines, 1) if marker in line)
        if project:
            target = project / path
            target.parent.mkdir(parents=True, exist_ok=True)
            shutil.copyfile(source, target)
        result.append(dict(title=title, path=path, startLine=start, endLine=start+length-1,
                           explanation=explanation, connection=connection))
    return result


class Replay(BaseHTTPRequestHandler):
    def do_POST(self):
        request = json.loads(self.rfile.read(int(self.headers["Content-Length"])))
        messages = request["messages"]
        model = request["model"]
        question = str(next(m["content"] for m in messages if m["role"] == "user"))
        if model == "journey-error" or ("[fail-once]" in question and not self.server.failed):
            self.server.failed = True
            self.send_error(400, "Journey retry fixture")
            return
        steps = self.server.steps
        count = sum(m["role"] == "tool" for m in messages)
        if count == 2 and steps[-1]["path"] not in str(messages[-1]["content"]):
            self.send_error(400, "Project search did not locate the target")
            return
        if count > len(steps) + 1:
            self.send_error(400, "Submission rejected")
            return
        if count == 1:
            name, args = "search", dict(query=self.server.marker)
        elif count == len(steps) + 1:
            name, args = "submit_journey", dict(steps=steps)
        else:
            step = steps[count - 1 if count else 0]
            name = "read"
            args = dict(path=step["path"], start_line=step["startLine"], end_line=step["endLine"])
        self.send_response(200)
        self.send_header("Content-Type", "text/event-stream")
        self.end_headers()
        if count and (model == "journey-wait" or "[wait]" in question):
            time.sleep(60)
            return
        tool = dict(index=0, id=f"call_{count}", type="function",
                    function=dict(name=name, arguments=json.dumps(args)))
        for delta, reason in [(dict(role="assistant", tool_calls=[tool]), None), ({}, "tool_calls")]:
            chunk = dict(id="journey", object="chat.completion.chunk", created=1, model=model,
                         choices=[dict(index=0, delta=delta, finish_reason=reason)])
            self.wfile.write(f"data: {json.dumps(chunk)}\n\n".encode())
        self.wfile.write(b"data: [DONE]\n\n")


if __name__ == "__main__":
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("--fixture", choices=fixtures, default="cairn")
    parser.add_argument("--project", type=Path)
    options = parser.parse_args()
    with ThreadingHTTPServer(("127.0.0.1", 0), Replay) as server:
        server.failed = False
        server.marker = fixtures[options.fixture][-1][1]
        server.steps = draft(options.fixture, options.project)
        print(f"http://127.0.0.1:{server.server_port}/v1", flush=True)
        server.serve_forever()

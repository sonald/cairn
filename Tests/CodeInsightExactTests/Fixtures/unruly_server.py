"""A language server that reads slowly, asks back, answers late, hangs or exits, all at random.

usage: python3 unruly_server.py <seed> <log>

It adds what it does to <log>, for specs/tla/LSPPipeTrace.tla: each whole message it read, and
each one before it writes it. Like the server in LSPPipe.tla it does one read or write at a time
and answers no request while it waits for the client's reply.
"""
import json
import os
import random
import signal
import sys
import time

signal.alarm(30)
chance = random.Random(int(sys.argv[1]))
log = os.open(sys.argv[2], os.O_WRONLY | os.O_APPEND)
# Some never go wrong; the others hang or exit after some steps.
ends_after = chance.choice([None, None, chance.randint(1, 60)])
hangs = chance.random() < 0.5
asks = chance.randint(0, 4)
notes = chance.randint(0, 3)
buffer = b""
todo, waiting, sent = [], set(), {"a": 0, "n": 0}


def record(event, name=None):
    os.write(log, (json.dumps({"ev": event, "id": name}) + "\n").encode())


def write(name, message):
    record("write", name)
    body = json.dumps({"jsonrpc": "2.0", **message}).encode()
    data = b"Content-Length: %d\r\n\r\n" % len(body) + body
    while data:
        data = data[os.write(1, data):]


def padding():
    """Often more than a pipe holds."""
    return "x" * chance.choice([10, 10, 200_000])


def next_message():
    global buffer
    header, separator, rest = buffer.partition(b"\r\n\r\n")
    if not separator:
        return None
    size = int(header.split(b":")[1])
    if len(rest) < size:
        return None
    buffer = rest[size:]
    return json.loads(rest[:size])


def take(message):
    method = message.get("method")
    if method is None:
        waiting.discard(message["id"])
        record("read", message["id"])
    elif method == "exit":
        sys.exit()
    elif method != "$/cancelRequest":
        name = "close" if method == "shutdown" else method.removeprefix("test/")
        record("read", name)
        if "id" in message:
            todo.append((name, message["id"]))


record("ready")
step = 0
while True:
    step += 1
    if step == ends_after:
        if not hangs:
            sys.exit()
        while True:
            time.sleep(1)
    if chance.random() < 0.3:
        # Now and then longer than some callers wait
        time.sleep(chance.random() * chance.choice([0.02, 0.02, 0.2]))
    can_answer = todo and not waiting
    if can_answer and chance.random() < 0.6:
        name, number = todo.pop(chance.randrange(len(todo)))
        write(name, {"id": number, "result": padding()})
    elif sent["a"] < asks and chance.random() < 0.2:
        sent["a"] += 1
        name = f"a{sent['a']}"
        waiting.add(name)
        write(name, {"id": name, "method": "workspace/configuration",
                     "params": {"items": [{"section": "big"}] * chance.choice([1, 40])}})
    elif sent["n"] < notes and chance.random() < 0.2:
        sent["n"] += 1
        write(f"n{sent['n']}", {"method": "test/note", "params": {"text": padding()}})
    else:
        try:
            message = next_message()
        except (ValueError, IndexError):
            # Part of one message inside another: no client should ever send that.
            record("read", "garbage")
            raise
        if message is not None:
            take(message)
        elif not can_answer:
            data = os.read(0, chance.choice([100, 65_536, 65_536]))
            if not data:
                sys.exit()
            buffer += data

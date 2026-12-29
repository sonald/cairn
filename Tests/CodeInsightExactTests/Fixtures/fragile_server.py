"""A language server that answers slowly and may crash at any moment.

usage: python3 fragile_server.py <log> <name> <seed> <version file> [unasked]

It adds what it does to <log>, for specs/tla/LSPSessionTrace.tla: each message it read, with the
version of the document it has open or of the file on disk, and what it is about to answer.
"""
import json
import os
import random
import select
import signal
import sys
import time

signal.alarm(60)
log = os.open(sys.argv[1], os.O_WRONLY | os.O_APPEND)
name, chance = sys.argv[2], random.Random(int(sys.argv[3]))
# 0: when nobody asks anything; otherwise at the first question after so many messages
crashes_after = chance.choice([None, 0, chance.randint(1, 2), chance.randint(1, 12)] if name == "1"
                              else [None, None, 0, chance.randint(1, 12)])
if sys.argv[5:] == ["unasked"]:
    crashes_after = 0
buffer = b""
document = "none"


def record(event, **fields):
    os.write(log, (json.dumps({"ev": event, "server": name, **fields}) + "\n").encode())


def write(message):
    body = json.dumps({"jsonrpc": "2.0", **message}).encode()
    data = b"Content-Length: %d\r\n\r\n" % len(body) + body
    while data:
        data = data[os.write(1, data):]


def crash():
    record("crash")
    os._exit(1)


def next_message():
    global buffer
    while True:
        header, separator, rest = buffer.partition(b"\r\n\r\n")
        size = int(header.split(b":")[1]) if separator else 0
        if separator and len(rest) >= size:
            buffer = rest[size:]
            return json.loads(rest[:size])
        if crashes_after == 0 and steps and not select.select([0], [], [], 0.03)[0]:
            crash()
        data = os.read(0, 65_536)
        if not data:
            sys.exit()
        buffer += data


def version(text):
    return text.split()[1]


def on_disk():
    with open(sys.argv[4]) as file:
        return version(file.read())


def loads(limit):
    time.sleep(chance.random() * limit)
    record("quiet")
    write({"method": "experimental/serverStatus", "params": {"health": "ok", "quiescent": True}})


steps = 0
while True:
    message = next_message()
    method, params = message.get("method"), message.get("params")
    if method in ("exit", None):
        sys.exit()
    if method == "shutdown":
        write({"id": message["id"], "result": None})
        continue
    if method == "$/cancelRequest":
        continue
    if chance.random() < 0.6:
        time.sleep(chance.random() * 0.015)
    if method == "initialize":
        # The first one belongs to the start of the session.
        if name != "1" and chance.random() < 0.3:
            crash()
        record("ready", version=on_disk())
        write({"id": message["id"], "result": {"capabilities": {}}})
        # Long enough for several to wait for it, and then to see the same crash
        loads(0.06)
    elif method == "textDocument/didOpen":
        document = version(params["textDocument"]["text"])
        record("open", version=document)
    elif method == "textDocument/didClose":
        document = "none"
        record("shut")
    elif method == "workspace/didChangeWatchedFiles":
        record("changed", version=on_disk())
        token = {"token": "rustAnalyzer/Fetching"}
        write({"method": "$/progress", "params": token | {"value": {"kind": "begin", "title": "Fetching"}}})
        write({"method": "experimental/serverStatus", "params": {"health": "ok", "quiescent": False}})
        loads(0.02)
    elif method == "textDocument/definition":
        position = params["position"]
        asker = {"id": f"r{position['character']}", "n": position["line"]}
        record("read", version=document, **asker)
        if crashes_after and steps >= crashes_after:
            crash()
        if chance.random() < 0.15:
            record("answer", how="again", **asker)
            write({"id": message["id"], "error": {"code": -32801, "message": "content modified"}})
        else:
            record("answer", how="ok", **asker)
            write({"id": message["id"], "result": None})
    else:
        continue
    steps += 1

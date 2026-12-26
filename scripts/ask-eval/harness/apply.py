#!/usr/bin/env python3
"""Adds the question benchmark to a Cairn worktree (never to be committed). Run in the worktree's root."""
import pathlib, shutil
here = pathlib.Path(__file__).parent
shutil.copy(here / "AskEvaluation.swift", "Sources/CodeInsightApp/SelfTest/AskEvaluation.swift")

def edit(path, old, new):
    file = pathlib.Path(path); text = file.read_text()
    if new in text: return
    assert text.count(old) == 1, (path, old)
    file.write_text(text.replace(old, new))

entry = '        if arguments.first == "--journey-eval" {'
edit("Sources/CodeInsightApp/CodeInsightApp.swift", entry,
     '        if arguments.first == "--ask-eval" {\n            AskEvaluation.run(Array(arguments.dropFirst()))\n'
     '            return\n        }\n' + entry)
# No web search in any version: it would wait for a click, and the answers are all in the project.
edit("Sources/CodeInsightAI/AIConversationModel.swift", "        AIWeb.configured(confirm: $0)\n", "        _ = $0; return nil\n")
# With no hint the prompt is the shipped one, byte for byte.
edit("Sources/CodeInsightAI/AIConversationModel.swift", '"always" need a search that covers them.\n',
     '"always" need a search that covers them.\\(evalHint)\n')
edit("Sources/CodeInsightAI/AIConversationModel.swift", "    private func systemPrompt() -> String {\n",
     '    public var evalHint = ""\n    private func systemPrompt() -> String {\n')

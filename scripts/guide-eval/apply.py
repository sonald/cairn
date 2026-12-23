#!/usr/bin/env python3
"""Adds the guide benchmark to a Cairn worktree (never to be committed). Run in the worktree's root."""
import pathlib, shutil
here = pathlib.Path(__file__).parent
shutil.copy(here / "GuideEvaluation.swift", "Sources/CodeInsightApp/SelfTest/GuideEvaluation.swift")

def edit(path, old, new):
    file = pathlib.Path(path); text = file.read_text()
    if new in text: return
    assert text.count(old) == 1, (path, old)
    file.write_text(text.replace(old, new))

entry = '        if arguments.first == "--journey-eval" {'
edit("Sources/CodeInsightApp/CodeInsightApp.swift", entry,
     '        if arguments.first == "--guide-eval" {\n            GuideEvaluation.run(Array(arguments.dropFirst()))\n'
     '            return\n        }\n' + entry)
# Before the change the helper did not report these for a round of tool calls. Cairn ignores them there.
rust = pathlib.Path("Helpers/cairn-ai/src/main.rs")
if '"cached_tokens"' not in rust.read_text():
    extra = ('"cached_tokens": tokens(|u| u.prompt_tokens_details.as_ref().and_then(|d| d.cached_tokens)), '
             '"output_tokens": tokens(|u| u.completion_tokens)')
    edit(rust, '"calls": calls, "input_tokens": tokens(|u| u.prompt_tokens)}));',
         '"calls": calls, "input_tokens": tokens(|u| u.prompt_tokens), ' + extra + '}));')
    edit(rust, '            "output_tokens": tokens(|u| u.completion_tokens),\n        }));',
         '            "output_tokens": tokens(|u| u.completion_tokens),\n'
         '            "cached_tokens": tokens(|u| u.prompt_tokens_details.as_ref().and_then(|d| d.cached_tokens)),\n        }));')

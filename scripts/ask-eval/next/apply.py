#!/usr/bin/env python3
"""Adds the question benchmark and the trial prompt for next questions to a Cairn worktree (never to be
committed). Run in the root of a worktree of main."""
import pathlib, runpy
here = pathlib.Path(__file__).parent
edit = runpy.run_path(str(here.parent / "harness" / "apply.py"))["edit"]
edit("Sources/CodeInsightAI/AIConversationModel.swift",
     "        - Answer in the language of the question, concisely, with short excerpts rather than whole files.\n",
     "        - Answer in the language of the question, concisely, with short excerpts rather than whole files.\n"
     + (here / "prompt.txt").read_text())

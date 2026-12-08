# Proposal: Emacs Instruments for LLM-Assisted Code Refinement

This is a proposal for Emacs instruments that will help refine and fill code fragments with an LLM or obtain a consultation.

## Overview

The goal is usually a function definition in some programming language. The description of the function is contained in the accompanying comments. For a consultation request, the goal is a question.

## Concepts

- The `workspace` is the folder of the code project.
- The `draft` is an Emacs buffer that contains the rendered request to the LLM.
- The `fragment` is a region of code or text.
- The `pinboard` is a structure that holds references (pins) to the `fragments` inside the `workspace`. It holds:
  - persistent pins that are attached at the beginning of the request and survive between Emacs sessions;
  - pins added by the user via `szum-pin-region`; these are read-only `fragments` that constitute the context of the LLM request and are not subject to change by the LLM;
  - goal `fragments` that are subject to change by the LLM request.

The `pinboard` is rendered into the `draft` at every instrument call.

## Mechanics

The mechanics of the proposed system are to manually gather the context and goals of an LLM request. There are three types of requests supported: `refine`, `fill`, and `consult`.

- `refine` decomposes the goal into subgoals by introducing intermediate types and functions. The functions may themselves have holes as bodies (like `undefined` in Haskell).
- `fill` fills code holes.
- `consult` gets an answer to a question in the given context.

The mechanics of request/response and the constitution/system prompt of the LLM request should minimize output token usage (for example, by using diffs).

The `draft` probably requires a dedicated Emacs mode.

A future extension will integrate the tools with `xref`.

## Instruments

- `szum-insert-goal` — inserts the selected fragment into the pinboard as a goal.
- `szum-remove-goal` — removes the goal from the draft.
- `szum-pin-region` — pins a fragment as part of the request context.
- `szum-pin-context` — pins a fragment as a persistent part of the request context.
- `szum-unpin` — unpins a fragment from the request context.
- `szum-refine` — refines a goal into subgoals.
- `szum-fill` — fills the goal.
- `szum-consult` — returns an answer.
- `szum-send` — sends the `draft` to the LLM, gets the reply, and handles it.

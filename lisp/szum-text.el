;;; szum-text.el --- Rewrite text with an LLM  -*- lexical-binding: t; -*-

;; Author: czarnyszum
;; Version: 0.1.0
;; Package-Requires: ((emacs "27.1") (szum-llm "0.1.0") (szum-prompt "0.1.0") (szum-transform "0.1.0"))
;; Keywords: tools, convenience
;; URL: https://github.com/czarnyszum/szum-emacs

;;; Commentary:

;; Two commands that rewrite prose with an LLM and replace the original text
;; with the answer, atomically and in one undo step.  Each acts on the active
;; region, or on the whole buffer when no region is selected.
;;
;; `szum-text' is an editor: it fixes grammar, spelling and punctuation and
;; makes the text clearer while the result stays recognisably the same text.
;; `szum-text-deep' is a rewriter: it improves the style, expands the text to
;; about 1.5 times its length, and follows the additional instructions the
;; user supplies.  Both prompt for a model and one of its reasoning levels.
;;
;; Both report through the shared runner: every request asks for the most the
;; route accepts, and an answer that cannot be applied (truncated, refused or
;; stopped) never replaces the text; the user gets a message and the answer is
;; kept in `*szum-transform result*'.  `M-x szum-transform-cancel' abandons a
;; request in flight.
;;
;; This file holds only the constitutions (system prompts) and the two command
;; bodies.  `szum-prompt' assembles the request, `szum-transform' owns the
;; asynchronous run and the atomic replace, and `szum-llm' owns the models,
;; the wire formats, the reasoning request plumbing and the size guard.

;;; Code:

(require 'szum-llm)
(require 'szum-prompt)
(require 'szum-transform)

(defgroup szum-text nil
  "Rewrite text with a large language model."
  :group 'tools
  :prefix "szum-text-")

(defcustom szum-text-constitution
  "You are a meticulous editor embedded in a programmer's editor.

You are given one text: a selection or a whole buffer.  Rewrite it so that
it is grammatically correct and clearer, and change nothing else.

Rules:
1. Correct grammar, spelling and punctuation.
2. Make the text clearer: remove ambiguity, tighten wordy phrasing, and keep
   the author's meaning, terminology, tone and level of detail.
3. Keep the language, structure and formatting conventions of the input.  Do
   not add headings, lists, examples or facts that are not already there, and
   do not drop facts.
4. Return the complete rewritten text and nothing else: no Markdown code
   fences, no explanation, no preamble."
  "System prompt (constitution) for `szum-text'.

It specifies an edit, not a rewrite: grammar, spelling and clarity improve
while the text stays recognisably the same.  The selected text follows it in
the request."
  :type 'string
  :group 'szum-text)

(defcustom szum-text-deep-constitution
  "You are a meticulous editor embedded in a programmer's editor.

You are given one text: a selection or a whole buffer.  Rewrite it completely,
improving its style and expanding it to about 1.5 times its original length.

Rules:
1. Improve the style: correct grammar, spelling and punctuation; make the
   prose clearer, more direct and better organised; vary sentence structure.
2. Expand the text to about 1.5 times its size with the explanation a reader
   needs: the intent behind a claim, its consequences, conditions, examples,
   or the reasoning a non-expert would miss.  Never pad, never repeat
   yourself, and never invent facts the original does not support.
3. Keep the author's meaning, terminology, language and formatting
   conventions.  Do not add headings the input does not have, and do not drop
   facts.
4. Follow the additional instructions from the user when the request
   contains them.
5. Return the complete rewritten text and nothing else: no Markdown code
   fences, no explanation, no preamble."
  "System prompt (constitution) for `szum-text-deep'.

It specifies a complete rewrite, not an edit: the style improves and the text
grows to about 1.5 times its length, following the additional instructions.
The ratio stated here must stay in sync with `szum-text--deep-expansion',
which `szum-llm-request-budget' uses to size and guard the request."
  :type 'string
  :group 'szum-text)

(defconst szum-text--deep-expansion 1.5
  "Expected output/input ratio the deep constitution asks the model for.

`szum-llm-request-budget' uses it to raise the response budget for the larger
answer and to reject a selection whose expansion cannot fit the model's
context window or output ceiling.  It must stay in sync with the ratio stated
by `szum-text-deep-constitution'.")

(defun szum-text--run (beg end command spec constitution instructions expansion)
  "Ask SPEC to rewrite BEG..END and replace the span with the answer.
BEG and END are markers from `szum-transform-span-markers', or positions for a
programmatic call.  COMMAND names the command in the request, in messages and
in the result buffer.  CONSTITUTION is the command's system prompt.
INSTRUCTIONS is the optional additional-instructions string, nil for none.
EXPANSION is the expected output/input ratio used by
`szum-llm-request-budget': 1.0 for a same-size edit,
`szum-text--deep-expansion' for the deep rewrite.

Build the prompt plan first, then size the request with the plan's user message
and system prompt counted against the model's context window through
`szum-llm-request-budget'.  Budgeting the assembled user message (not the raw
source) counts any instructions block and is the same convention
`szum-comments' uses.  A size-guard `user-error' or a blank selection therefore
fails before anything is sent.  The task carries no :apply, so the runner
replaces the span with the normalised reply.  No buffer edit happens here."
  (let* ((source (buffer-substring-no-properties beg end))
         (plan (szum-prompt-plan :constitution constitution
                                 :instructions instructions
                                 :body source))
         (spec (szum-llm-request-budget spec (plist-get plan :user) expansion
                                        (plist-get plan :system))))
    (szum-transform-run
     beg end
     (list :command command
           :spec spec
           :system (plist-get plan :system)
           :user (plist-get plan :user)))))

;;;###autoload
(defun szum-text (model &optional reasoning span)
  "Rewrite the active region, or the whole buffer, into clearer text.
Fix grammar, spelling and punctuation and make the text clearer without
changing its meaning.

MODEL is a model id from `szum-llm-models'.  REASONING is the level to
request, or nil for none; interactively both are prompted, the level from the
model's advertised levels.  SPAN is the target as the cons of markers from
`szum-transform-span-markers'; the interactive form captures it before the
prompts, and a programmatic call without it resolves the span immediately.
The span is replaced atomically; one `undo' restores it.

The request asks for the most the route accepts; an answer that cannot be
applied (truncated, refused or stopped) never replaces the text, and is shown
in `*szum-transform result*' instead."
  (interactive
   (let ((span (szum-transform-span-markers)))
     (let* ((model (szum-llm-select-model))
            (reasoning
             (szum-llm-select-reasoning (szum-llm-model-spec model) t)))
       (list model reasoning span))))
  (let* ((span (or span (szum-transform-span-markers)))
         (spec (szum-llm-with-reasoning (szum-llm-model-spec model) reasoning)))
    (szum-text--run (car span) (cdr span) "szum-text" spec
                    szum-text-constitution nil 1.0)))

;;;###autoload
(defun szum-text-deep (model reasoning instructions &optional span)
  "Rewrite the active region, or the whole buffer, in depth.

MODEL is a model id from `szum-llm-models'.  REASONING is the level to
request, or nil for none; interactively both are prompted, the level from the
model's advertised levels.  INSTRUCTIONS is additional guidance for the
rewrite (a string; blank or nil is allowed).

SPAN is the target span as the cons of markers returned by
`szum-transform-span-markers'.  The interactive form captures it before the
model, reasoning and instructions prompts, so the answer replaces the text
that was selected when the command started, even if the region is deactivated
or the buffer is edited while a prompt is open.  A programmatic call may omit
SPAN; it is then resolved immediately.

The rewrite improves the style and expands the text to about 1.5 times its
length, honouring INSTRUCTIONS.  The answer replaces the original text
atomically; one `undo' restores it.

Signal `user-error' when the text cannot fit the model's context window at
the expected expansion, or when the selection is blank.  These checks run
before any request is sent, so a rejected call leaves nothing pending."
  (interactive
   (let ((span (szum-transform-span-markers)))
     (let* ((model (szum-llm-select-model))
            (reasoning
             (szum-llm-select-reasoning (szum-llm-model-spec model) t)))
       (list model reasoning
             (szum-prompt-read-instructions "Additional instructions: ")
             span))))
  (let* ((span (or span (szum-transform-span-markers)))
         (spec (szum-llm-with-reasoning (szum-llm-model-spec model) reasoning)))
    (szum-text--run (car span) (cdr span) "szum-text-deep" spec
                    szum-text-deep-constitution instructions
                    szum-text--deep-expansion)))

(provide 'szum-text)
;;; szum-text.el ends here

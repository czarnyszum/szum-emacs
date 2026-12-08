;;; szum-instruments.el --- Pin fragments and run LLM instruments on them  -*- lexical-binding: t; -*-

;; Author: czarnyszum
;; Version: 0.1.0
;; Package-Requires: ((emacs "27.1") (szum-llm "0.1.0") (szum-prompt "0.1.0") (szum-transform "0.1.0"))
;; Keywords: tools, convenience
;; URL: https://github.com/czarnyszum/szum-emacs

;;; Commentary:

;; The user-facing instruments of the pinboard subsystem.  The user pins
;; fragments of the workspace on the pinboard: persistent and context
;; fragments are read-only context, goal fragments are the code the model may
;; change.  Every instrument call renders the whole pinboard into the draft
;; buffer; `refine', `fill' and `consult' stop there so the draft can be
;; reviewed, and `szum-send' sends it.  The model answers with hunks, and the
;; reply is validated against the render record and applied to the source
;; buffers, never to files.
;;
;; This file owns the nine commands and the backend between them and the
;; shared modules: `szum-pinboard' stores the pins, `szum-draft' renders the
;; request, `szum-holes' finds the holes a fill request fills, `szum-patch'
;; validates and applies the reply, `szum-prompt' assembles the prompts,
;; `szum-llm' selects the model and sizes the request, and `szum-transform'
;; runs the request and owns the pending state, the stale guard, the result
;; buffer and cancellation.  No buffer is edited here.

;;; Code:

(require 'subr-x)
(require 'szum-pinboard)
(require 'szum-draft)
(require 'szum-patch)
(require 'szum-holes)
(require 'szum-llm)
(require 'szum-prompt)
(require 'szum-transform)

(defgroup szum-instruments nil
  "Pin fragments and run LLM instruments on them."
  :group 'tools
  :prefix "szum-instruments-")

(defcustom szum-instruments-constitution
  "You are a code-refinement engine embedded in a programmer's editor.  You
receive a draft: the fragments the user pinned, and a request naming what to do
with them.

Each fragment begins with a header line of exactly this form:

@@ szum fragment <id> <kind> <file>:<a>-<b>

where <id> is a positive integer, <kind> is persistent, context or goal, and
<file>:<a>-<b> locates the fragment in the workspace.  Everything between one
header and the next is the verbatim fragment text.  The lines at the top that
begin with \";; szum draft\" are a header, not a fragment.

Fragments of kind persistent and context are READ-ONLY: the user pinned them
as context, and nothing in them may change.  Only fragments of kind goal are
yours to edit, and only inside the goal itself.

The request is one of:

- refine: decompose the goal into subgoals by introducing intermediate types
  and functions.  A function you add may have an unimplemented body; write that
  body as a hole: the token szum-hole followed on the same line by a
  description of what belongs there in double quotes, for example
      body = szum-hole \"parse the header and return its length\"
  A later fill request replaces the hole with code satisfying the
  description, so state the required behaviour precisely.
- fill: replace every hole in the goal with working code that satisfies its
  description.
- consult: answer the question the goal asks, using the other fragments as
  context.  Nothing in the workspace changes.

Reply to a refine or fill request with hunks and nothing else: no prose, no
explanation, no Markdown code fences, and never echo a whole fragment.  A hunk
starts at column 0 with a header line of exactly this form:

@@ szum hunk <id>

where <id> is the decimal id of the goal fragment the hunk edits.  The body
follows on the next lines, one line per source line, and every body line
begins with one of three prefixes at column 0:

  \" \" (a space) for a context line that must already exist in the fragment,
        exactly as written after the space;
  \"-\" for a line the hunk removes;
  \"+\" for a line the hunk inserts.

A body line with any other first character, including a blank line, makes the
whole reply unusable: write an empty source line as a body line holding one
space only, and copy the rest of each context line verbatim, leading
indentation included.

Use at most 3 context lines around a change, and include enough context that
the edited lines can only match one place in the fragment.  Use a body line
consisting of exactly \"...\" to elide unchanged lines; it may appear only as
the first or the last body line, never in the middle, and never as the whole
body.

A hunk without a begin or end suffix must contain at least one context or
\"-\" line and replaces one contiguous, line-aligned run of fragment lines.
To insert text at the beginning or the end of a fragment, write exactly one
space and \"begin\" or \"end\" after the id on the hunk header line
\(@@ szum hunk <id> begin) and make every body line a \"+\" line.

A hunk that edits a persistent or context fragment, a hunk for an unknown
fragment id, a malformed line, or any text outside a hunk makes the whole
reply unusable: nothing is applied if any part of it is invalid.

Reply to a consult request with the answer as plain prose and nothing else:
no hunks, no Markdown fences, no preamble."
  "System prompt (constitution) sent with every instrument request.

It fixes the draft format (the fragment delimiters), the read-only rule for
persistent and context fragments, the hole convention that `refine' writes and
`fill' fills, and the strict hunk reply format `szum-patch' validates.  The
number of context lines stated here must stay in sync with
`szum-patch-context-lines'.  It is static: the same string is sent with every
call."
  :type 'string
  :group 'szum-instruments)

(defcustom szum-instruments-whole-buffer-when-empty nil
  "Use the whole buffer when there is neither an active region nor a defun.
When nil, the pinning and goal commands signal a `user-error' instead.  The
fallback is off by default because pinning a whole file by accident makes the
draft and every request much larger than the user intended."
  :type 'boolean
  :group 'szum-instruments)

(defvar szum-instruments-target-history nil
  "History of pin targets chosen from `szum-pinboard-description'.
Shared by every command that resolves a pin outside the draft buffer.")

(defun szum-instruments--request-body (request target)
  "Return the user instruction for REQUEST about goal pin TARGET.

Naming the target id makes the selection effective when the draft carries
several goals: the model is told which goal the request is about."
  (pcase request
    ('refine
     (format "Request: refine. Goal fragment: %d. Decompose this goal into subgoals by introducing intermediate types and functions; a body you leave unimplemented is a hole written as szum-hole followed by a quoted description. Reply with hunks that edit only this goal fragment." target))
    ('fill
     (format "Request: fill. Goal fragment: %d. Replace every hole in this goal fragment with working code that satisfies its description. Reply with hunks that edit only this goal fragment." target))
    ('consult
     (format "Request: consult. Goal fragment: %d. Answer the question this goal fragment asks, using the persistent and context fragments as context. Reply with the answer only." target))
    (_
     (user-error "szum-instruments: unknown request %S" request))))

;;; Board and pin resolution

(defun szum-instruments--board ()
  "Return the pinboard the current buffer works on.

In the draft buffer the workspace recorded by `szum-draft' is used, because
the draft visits no file of its own; everywhere else the board is the one of
the current buffer."
  (if (and (derived-mode-p 'szum-draft-mode)
           (bound-and-true-p szum-draft--workspace))
      (szum-pinboard-for-workspace szum-draft--workspace)
    (szum-pinboard-current)))

(defun szum-instruments--pin-of-kind (board target allowed)
  "Return pin TARGET of BOARD, which must be one of the ALLOWED kinds.

Signal a `user-error' naming the pin and the command to use instead when the
pin does not exist or has the wrong kind."
  (let ((pin (szum-pinboard-find board target)))
    (unless pin
      (user-error "szum-instruments: pin %s does not exist" target))
    (unless (memq (plist-get pin :kind) allowed)
      (let ((kind (plist-get pin :kind))
            (id (plist-get pin :id)))
        (user-error "szum-instruments: pin %d is a %s; %s"
                    id kind
                    (cond
                     ((eq kind 'goal) "use szum-remove-goal")
                     ((memq 'goal allowed) "only goal pins take a request")
                     (t "use szum-unpin")))))
    pin))

(defun szum-instruments--complete-target (board)
  "Return a pin id of BOARD chosen from `szum-pinboard-description'."
  (let* ((pins (szum-pinboard-ordered board))
         (choices (mapcar (lambda (pin)
                            (cons (szum-pinboard-description pin)
                                  (plist-get pin :id)))
                          pins)))
    (unless choices
      (user-error "szum-instruments: the pinboard is empty"))
    (cdr (assoc (completing-read "Pin: " choices nil t nil
                                 'szum-instruments-target-history
                                 (car (car choices)))
                choices))))

(defun szum-instruments--target (allowed)
  "Return the id of a pin of one of the ALLOWED kinds.

Inside the draft the pin at point is used; elsewhere the pin is chosen with
completion.  Resolve the target before prompting for a model: the pin id,
unlike a buffer position, stays valid while the prompt is open."
  (let* ((board (szum-instruments--board))
         (id (if (derived-mode-p 'szum-draft-mode)
                 (or (szum-draft-pin-at (point))
                     (user-error "szum-instruments: no pin at point"))
               (szum-instruments--complete-target board))))
    (szum-instruments--pin-of-kind board id allowed)
    id))

(defun szum-instruments--check-no-stale (board)
  "Signal a `user-error' naming the first stale pin of BOARD."
  (dolist (pin (szum-pinboard-ordered board))
    (let ((stale (plist-get pin :stale)))
      (when stale
        (user-error
         "szum-instruments: pin %d (%s) is stale (%s); remove it or pin it again"
         (plist-get pin :id) (plist-get pin :kind) stale)))))

(defun szum-instruments--refresh-draft (board)
  "Re-render BOARD into the draft buffer when one already exists.

A pin change must be visible in the draft at once, and rebuilding it moves the
draft's modification tick, so a reply still in flight is discarded by the
runner's stale guard instead of being applied to a pinboard the user has just
changed.  A draft that has never been shown stays absent.

When BOARD belongs to another workspace than the draft currently shows, the
stored request and model are dropped: the target pin id was resolved in the
old workspace and means something else in the new one, so a resend must fail
rather than send about the wrong pin."
  (let ((buffer (get-buffer szum-draft-buffer-name)))
    (when buffer
      (with-current-buffer buffer
        (let ((workspace (szum-pinboard-workspace board)))
          (when workspace
            (unless (equal workspace szum-draft--workspace)
              (setq szum-draft--request nil
                    szum-draft--model nil))
            (setq-local szum-draft--workspace workspace)
            (setq default-directory workspace)))
        (szum-draft-install (szum-draft-build board))))))

;;; Fragment capture

(defun szum-instruments--fragment-bounds ()
  "Return the fragment at point as (BEG . END).

The active region wins, then the `defun' at point, then the whole buffer when
`szum-instruments-whole-buffer-when-empty' is non-nil.  Signal a `user-error'
when none of those gives a fragment."
  (cond
   ((use-region-p)
    (cons (region-beginning) (region-end)))
   ((bounds-of-thing-at-point 'defun))
   (szum-instruments-whole-buffer-when-empty
    (cons (point-min) (point-max)))
   (t
    (user-error "szum-instruments: no active region and no defun at point"))))

(defun szum-instruments--pin-fragment (kind)
  "Pin the fragment at point as a KIND pin and return the pin.

The draft buffer is generated, so pinning from it is refused; the fragment
belongs to a buffer visiting a file, and that file becomes the pin's
reference."
  (when (derived-mode-p 'szum-draft-mode)
    (user-error
     "szum-instruments: the draft is generated; pin the fragment in its source buffer"))
  (unless (buffer-file-name)
    (user-error "szum-instruments: the buffer is not visiting a file"))
  (let* ((bounds (szum-instruments--fragment-bounds))
         (board (szum-pinboard-current))
         (pin (szum-pinboard-add board kind (buffer-file-name)
                                 (car bounds) (cdr bounds))))
    (szum-instruments--refresh-draft board)
    (message "szum-instruments: added %s pin %d" kind (plist-get pin :id))
    pin))

;;; Pinning commands

;;;###autoload
(defun szum-insert-goal ()
  "Insert the fragment at point into the pinboard as a goal.

The goal is the code the LLM may change.  The active region is used when
there is one, otherwise the `defun' at point, otherwise the whole buffer when
`szum-instruments-whole-buffer-when-empty' is non-nil."
  (interactive)
  (szum-instruments--pin-fragment 'goal))

;;;###autoload
(defun szum-pin-region ()
  "Pin the fragment at point as read-only request context.

Context fragments are sent with every request and never changed by the model.
The active region is used when there is one, otherwise the `defun' at point,
otherwise the whole buffer when
`szum-instruments-whole-buffer-when-empty' is non-nil."
  (interactive)
  (szum-instruments--pin-fragment 'context))

;;;###autoload
(defun szum-pin-context ()
  "Pin the fragment at point as persistent read-only request context.

Persistent pins are saved with the pinboard and are attached to the beginning
of every request in this workspace.  The active region is used when there is
one, otherwise the `defun' at point, otherwise the whole buffer when
`szum-instruments-whole-buffer-when-empty' is non-nil."
  (interactive)
  (szum-instruments--pin-fragment 'persistent))

;;;###autoload
(defun szum-remove-goal (target)
  "Remove goal pin TARGET from the pinboard.

Interactively, the goal is the pin at point in the draft, or one chosen with
completion elsewhere.  In the draft, resolving the goal and removing it are
separate steps so a mistaken target is reported before anything changes."
  (interactive (list (szum-instruments--target '(goal))))
  (let ((board (szum-instruments--board)))
    (szum-instruments--pin-of-kind board target '(goal))
    (szum-pinboard-remove board target)
    (szum-instruments--refresh-draft board)
    (message "szum-instruments: removed goal pin %d" target)))

;;;###autoload
(defun szum-unpin (target)
  "Remove context or persistent pin TARGET from the pinboard.

Goals are removed with `szum-remove-goal' instead: the two verbs mark the one
distinction that matters, whether the model may change the fragment.
Interactively, the pin is the one at point in the draft, or one chosen with
completion elsewhere."
  (interactive (list (szum-instruments--target '(context persistent))))
  (let ((board (szum-instruments--board)))
    (szum-instruments--pin-of-kind board target '(context persistent))
    (szum-pinboard-remove board target)
    (szum-instruments--refresh-draft board)
    (message "szum-instruments: unpinned pin %d" target)))

;;; Holes

(defun szum-instruments--tokens-for-pin (pin)
  "Return the hole tokens that apply to the major mode of PIN's file.

A visited file uses its buffer's mode.  An unvisited one is read into a
temporary buffer and given its auto mode, so no buffer is left behind; a pin
without a readable file falls back to the current buffer."
  (let* ((file (plist-get pin :file))
         (visited (and (stringp file) (get-file-buffer file))))
    (cond
     (visited
      (szum-hole-tokens-for visited))
     ((and (stringp file) (file-readable-p file))
      (with-temp-buffer
        (setq-local buffer-file-name file)
        (insert-file-contents file)
        (set-auto-mode)
        (prog1 (szum-hole-tokens-for (current-buffer))
          (setq-local buffer-file-name nil))))
     (t
      (szum-hole-tokens-for)))))

(defun szum-instruments--holes (pin)
  "Return the holes found in the text of PIN."
  (szum-hole-scan (plist-get pin :text)
                  (szum-instruments--tokens-for-pin pin)))

;;; Request backend

(defun szum-instruments--show-consult (reply)
  "Show the consult REPLY in its own plain-text buffer.

The buffer is read-only and `q' buries it; the answer is a display, not an
edit, so nothing in the workspace changes."
  (let ((buffer (get-buffer-create "*szum consult*")))
    (with-current-buffer buffer
      (let ((inhibit-read-only t))
        (erase-buffer)
        (insert (string-trim reply))
        (goto-char (point-min))
        (special-mode)
        (let ((map (make-sparse-keymap)))
          (set-keymap-parent map special-mode-map)
          (define-key map "q" #'bury-buffer)
          (use-local-map map))))
    (display-buffer buffer)
    (message "szum-consult: answer in *szum consult*")))

(defun szum-instruments--apply-function (request render)
  "Return the :apply function for REQUEST over RENDER.

A refine or fill reply is a patch validated against RENDER and applied to the
goal buffers; a consult reply is prose shown in `*szum consult*'."
  (if (eq request 'consult)
      (lambda (reply) (szum-instruments--show-consult reply))
    (lambda (reply) (szum-patch-apply-reply reply render))))

(defun szum-instruments--validate (request target board)
  "Validate REQUEST about goal pin TARGET on BOARD and return the pin.

Signal `user-error' before anything is rendered or sent: the pin must exist
and be a goal, no pin may be stale, and a fill request needs at least one
hole.  `szum-send' validates again, because the pinboard may have changed
since the draft was prepared."
  (let ((pin (szum-instruments--pin-of-kind board target '(goal))))
    (szum-instruments--check-no-stale board)
    (when (and (eq request 'fill)
               (null (szum-instruments--holes pin)))
      (user-error "szum-instruments: goal pin %d has no holes to fill"
                  (plist-get pin :id)))
    pin))

(defun szum-instruments--prepare (request target model)
  "Validate REQUEST about goal pin TARGET and render it into the draft.

MODEL is stored with the request so that `szum-send' can send it without
prompting again.  Return (RENDER . DRAFT): the render installed in the draft
buffer and that buffer.  Do not send; the draft is the preview."
  (unless (memq request '(refine fill consult))
    (user-error "szum-instruments: unknown request %S" request))
  (let ((board (szum-instruments--board)))
    (szum-instruments--validate request target board)
    (let* ((render (szum-draft-build board))
           (draft (szum-draft-show board)))
      (with-current-buffer draft
        (szum-draft-install render)
        (setq szum-draft--request (cons request target)
              szum-draft--model model))
      (cons render draft))))

(defun szum-instruments--run (request target model render)
  "Run REQUEST about goal pin TARGET through MODEL with RENDER installed.

The current buffer must be the draft buffer, holding RENDER as its installed
render.  Store the request, target and MODEL in the draft buffer-locals, then
hand the task to `szum-transform-run'.  `refine' and `consult' request the
model's highest reasoning level; `fill' requests none.

The runner owns the pending state, the stale guard, the result buffer and
cancellation, so this function neither checks nor clears them.  The draft is
read-only, so `buffer-read-only' is bound to nil around the runner call only:
the reply is applied later, when the draft is read-only again."
  (let* ((context (buffer-substring-no-properties (point-min) (point-max)))
         (plan (szum-prompt-plan
                :constitution szum-instruments-constitution
                :context context
                :body (szum-instruments--request-body request target)))
         (spec (szum-llm-model-spec model))
         (spec (if (eq request 'fill)
                   spec
                 (szum-llm-with-max-reasoning spec)))
         (spec (szum-llm-request-budget
                spec (plist-get plan :user)
                (if (eq request 'consult) 0.5 0.25)
                (plist-get plan :system))))
    (setq szum-draft--request (cons request target)
          szum-draft--model model)
    (let ((buffer-read-only nil))
      (szum-transform-run
       (point-min) (point-max)
       (list :command (format "szum-%s" request)
             :spec spec
             :system (plist-get plan :system)
             :user (plist-get plan :user)
             :apply (szum-instruments--apply-function request render))))))

(defun szum-instruments--preview (request target model)
  "Prepare REQUEST about goal pin TARGET for MODEL and tell the user to send.
Nothing is sent: the draft is rendered and left for review."
  (szum-instruments--prepare request target model)
  (message "szum-%s: draft ready; M-x szum-send to send" request))

(defun szum-instruments-send (request target model)
  "Prepare and immediately send REQUEST about goal pin TARGET through MODEL.

REQUEST is `refine', `fill' or `consult'; TARGET is a pin id and MODEL a model
id from `szum-llm-models'.  This is the one-step form for programmatic callers
and tests: validate, render the draft, store the request and model, then run
the request in the draft buffer.  The interactive commands prepare the draft
only, so the user can review it before sending.

Return nil immediately: the reply arrives asynchronously."
  (let ((installed (szum-instruments--prepare request target model)))
    (with-current-buffer (cdr installed)
      (szum-instruments--run request target model (car installed)))))

;;; Request commands

;;;###autoload
(defun szum-refine (target model)
  "Refine goal pin TARGET into subgoals, preparing it for MODEL.

The model may add intermediate types and functions; the bodies it leaves
unimplemented are holes written as `szum-hole' plus a quoted description, so
a later `szum-fill' has something to fill.  Runs at the model's highest
reasoning level.

Interactively the goal is the pin at point in the draft, or one chosen with
completion elsewhere, resolved before the model prompt.  The command validates
the pinboard and renders the draft, then stops: review the draft and run
`szum-send' to send it.  The reply is applied to the goal buffers, never to the
files on disk; `undo' rejects it."
  (interactive
   (list (szum-instruments--target '(goal))
         (szum-llm-select-model)))
  (szum-instruments--preview 'refine target model))

;;;###autoload
(defun szum-fill (target model)
  "Prepare a fill of the holes of goal pin TARGET for MODEL.

Signal a `user-error' before anything is rendered when the goal has no hole.
No reasoning level is requested.

Interactively the goal is the pin at point in the draft, or one chosen with
completion elsewhere, resolved before the model prompt.  The command validates
the pinboard and renders the draft, then stops: review the draft and run
`szum-send' to send it.  The reply is applied to the goal buffers, never to the
files on disk; `undo' rejects it."
  (interactive
   (list (szum-instruments--target '(goal))
         (szum-llm-select-model)))
  (szum-instruments--preview 'fill target model))

;;;###autoload
(defun szum-consult (target model)
  "Prepare a consultation about goal pin TARGET for MODEL.

The model is asked the question the goal states, with the other pins as
context; the answer is shown in `*szum consult*' and nothing in the workspace
changes.  Runs at the model's highest reasoning level.

Interactively the goal is the pin at point in the draft, or one chosen with
completion elsewhere, resolved before the model prompt.  The command validates
the pinboard and renders the draft, then stops: review the draft and run
`szum-send' to send it."
  (interactive
   (list (szum-instruments--target '(goal))
         (szum-llm-select-model)))
  (szum-instruments--preview 'consult target model))

;;;###autoload
(defun szum-send ()
  "Send the request prepared in the draft buffer.

`szum-refine', `szum-fill' and `szum-consult' store the request, its target
pin and the model in the draft buffer and leave the draft for review.  This
command re-validates that target against the current pinboard -- the pinboard
may have changed since the draft was prepared -- and re-renders the draft from
the current pins, then sends it.

The pinboard is resolved from the draft, so the command can be called from any
buffer and still targets the workspace the draft was built for.  The request,
target and model stay stored after completion, so a failed or cancelled
request can be sent again.  `szum-transform-cancel' abandons a request in
flight; a second send is refused while one runs."
  (interactive)
  (let* ((draft (get-buffer szum-draft-buffer-name))
         (stored (and draft
                      (buffer-local-value 'szum-draft--request draft)))
         (model (and draft
                     (buffer-local-value 'szum-draft--model draft))))
    (unless stored
      (user-error "szum-send: the draft has no stored request; run szum-refine, szum-fill or szum-consult first"))
    (unless model
      (user-error "szum-send: the draft has no stored model"))
    ;; The draft records the workspace the stored target belongs to; the
    ;; buffer the user happens to be in may be another workspace whose pin
    ;; ids coincide.  Resolve the board from the draft, not from the caller.
    (with-current-buffer draft
      (let ((installed (szum-instruments--prepare (car stored) (cdr stored)
                                                   model)))
        (szum-instruments--run (car stored) (cdr stored) model
                               (car installed))))))

(provide 'szum-instruments)
;;; szum-instruments.el ends here

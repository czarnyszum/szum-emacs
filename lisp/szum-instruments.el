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
;; change.  The draft belongs to the pinboard lifecycle: every pin command
;; renders and shows it, creating it on the first one, so the draft is a live
;; view of the pins.  `refine', `fill' and `consult' do not change the draft;
;; they render it once more and send at once.  The model answers with hunks,
;; and the reply is validated against the render record and applied to the
;; source buffers, never to files.
;;
;; This file owns the user-facing commands and the backend between them and the
;; shared modules: `szum-pinboard' stores the pins, `szum-draft' renders the
;; request, `szum-holes' finds the holes a fill request fills, `szum-patch'
;; validates and applies the reply, `szum-prompt' assembles the prompts,
;; `szum-llm' selects the model and sizes the request, and `szum-transform'
;; runs the request and owns the pending state, the stale guard, the result
;; buffer and cancellation.  No buffer is edited here.

;;; Code:

(require 'crm)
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
as context, and nothing in them may change.  Of the goal fragments, only the
ones the request names are yours to edit; every other goal fragment is
read-only for this request.  Edit a named goal only inside itself.

The request names one or more goal fragments and is one of:

- refine: decompose each named goal into subgoals by introducing intermediate
  types and functions.  Each named goal is decomposed independently, and the
  definitions you add to it belong inside that same goal: append them at its
  end.  A helper that two named goals need goes in the first named goal that
  needs it.  A function you add may have an unimplemented body; write that
  body as a hole: the token szum-hole followed on the same line by a
  description of what belongs there in double quotes, for example
      body = szum-hole \"parse the header and return its length\"
  A later fill request replaces the hole with code satisfying the
  description, so state the required behaviour precisely.
- fill: replace every hole in each named goal with working code that satisfies
  its description.
- consult: answer the question each named goal asks, using the other fragments
  as context.  Nothing in the workspace changes.  When several goals are
  named, write one section per goal, each starting with its own line
  `Goal fragment <id>:` in ascending id order; for a single named goal reply
  with plain prose and no heading.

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
fragment id, a hunk that edits a goal the request does not name, a malformed
line, or any text outside a hunk makes the whole reply unusable: nothing is
applied if any part of it is invalid.

Reply to a consult request with plain prose and nothing else: no hunks, no
Markdown fences, no preamble, and no text before the first section heading when
several goals are named."
  "System prompt (constitution) sent with every instrument request.

It fixes the draft format (the fragment delimiters), the read-only rule for
persistent and context fragments and for goal fragments the request does not
name, the hole convention that `refine' writes and `fill' fills, the
multi-goal rules for refining, filling and consulting, and the strict hunk
reply format `szum-patch' validates.  The number of context lines stated here
must stay in sync with `szum-patch-context-lines'.  It is static: the same
string is sent with every call, so a customised value keeps the wording it was
saved with and does not pick up later changes."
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

(defun szum-instruments--goal-fragment-names (targets)
  "Return \"Goal fragment: 7.\" or \"Goal fragments: 3, 5.\" for TARGETS."
  (if (= 1 (length targets))
      (format "Goal fragment: %d." (car targets))
    (format "Goal fragments: %s."
            (mapconcat #'number-to-string targets ", "))))

(defun szum-instruments--request-body (request targets)
  "Return the user instruction for REQUEST about goal pins TARGETS.

TARGETS is a sorted list of goal pin ids; naming them makes the selection
effective when the draft carries several goals."
  (let ((names (szum-instruments--goal-fragment-names targets)))
    (pcase request
      ('refine
       (format "Request: refine. %s Decompose each named goal into subgoals by introducing intermediate types and functions; a body you leave unimplemented is a hole written as szum-hole followed by a quoted description. Reply with hunks that edit only these goal fragments." names))
      ('fill
       (format "Request: fill. %s Replace every hole in each named goal fragment with working code that satisfies its description. Reply with hunks that edit only these goal fragments." names))
      ('consult
       (format "Request: consult. %s Answer the question each named goal fragment asks, using the persistent and context fragments as context. Reply with the answer only." names))
      (_
       (user-error "szum-instruments: unknown request %S" request)))))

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

(defun szum-instruments--target-set (target)
  "Return TARGET as a sorted, deduplicated list of goal pin ids.

TARGET is a pin id or a list of pin ids; a single id becomes a one-element
list."
  (let ((ids (cond
              ((integerp target) (list target))
              ((consp target) (copy-sequence target))
              (t (user-error "szum-instruments: invalid target %S" target)))))
    (dolist (id ids)
      (unless (integerp id)
        (user-error "szum-instruments: invalid target %S" id)))
    (sort (delete-dups ids) #'<)))

(defun szum-instruments--goal-pins ()
  "Return the goal pins of the current board, in rendering order."
  (szum-pinboard-goals (szum-instruments--board)))

(defun szum-instruments--fillable-goal-ids (ids)
  "Return the goal IDS that have a hole, messaging the ones skipped.

Signal a `user-error' when no goal is left to fill."
  (let ((board (szum-instruments--board))
        (kept nil))
    (dolist (id ids)
      (let ((pin (szum-pinboard-find board id)))
        (if (and pin (szum-instruments--holes pin))
            (push id kept)
          (message "szum-fill: skipping goal pin %s: no holes" id))))
    (setq kept (sort kept #'<))
    (or kept
        (user-error "szum-fill: no goal pin with a hole to fill"))))

(defun szum-instruments--read-targets-multiple ()
  "Return several goal pin ids chosen with `completing-read-multiple'.

Labels come from `szum-pinboard-description' with commas replaced, so a
description such as `f(a, b)' stays one completion candidate, and the
label-to-id mapping is kept separately."
  (let* ((pins (szum-instruments--goal-pins))
         (table nil))
    (unless pins
      (user-error "szum-instruments: the pinboard has no goal pins"))
    (let* ((labels
            (mapcar
             (lambda (pin)
               (let ((label (replace-regexp-in-string
                             "," ";" (szum-pinboard-description pin))))
                 (while (assoc label table)
                   (setq label (concat label " ")))
                 (push (cons label (plist-get pin :id)) table)
                 label))
             pins))
           (chosen (completing-read-multiple "Goals: " labels nil t nil
                                             'szum-instruments-target-history)))
      (unless chosen
        (user-error "szum-instruments: no goal selected"))
      (szum-instruments--target-set
       (mapcar (lambda (label)
                 (or (cdr (assoc label table))
                     (user-error "szum-instruments: unknown goal selection %s"
                                 label)))
               chosen)))))

(defun szum-instruments--read-targets (request)
  "Return the target id list for REQUEST, honouring `current-prefix-arg'.

Without a prefix the target is the single pin resolved at point in the draft
or with completion.  `\[universal-argument]' names every goal pin; for a fill
the goals without a hole are skipped with a message.  `\[universal-argument]
\[universal-argument]' selects several goal pins with
`completing-read-multiple'.  Resolve before prompting for a model: pin ids,
unlike buffer positions, stay valid while the prompt is open."
  (let ((prefix current-prefix-arg))
    (cond
     ((equal prefix '(4))
      (let ((ids (mapcar (lambda (pin) (plist-get pin :id))
                         (szum-instruments--goal-pins))))
        (unless ids
          (user-error "szum-instruments: the pinboard has no goal pins"))
        (if (eq request 'fill)
            (szum-instruments--fillable-goal-ids ids)
          (szum-instruments--target-set ids))))
     ((equal prefix '(16))
      (szum-instruments--read-targets-multiple))
     (t
      (list (szum-instruments--target '(goal)))))))

(defun szum-instruments--check-no-stale (board)
  "Signal a `user-error' naming the first stale pin of BOARD."
  (dolist (pin (szum-pinboard-ordered board))
    (let ((stale (plist-get pin :stale)))
      (when stale
        (user-error
         "szum-instruments: pin %d (%s) is stale (%s); remove it or pin it again"
         (plist-get pin :id) (plist-get pin :kind) stale)))))

(defun szum-instruments--refresh-draft (board)
  "Render BOARD into the draft buffer and show it.

Every pin command refreshes the live draft, and the first one creates it.  A
rebuild moves the draft's modification tick, so a reply still in flight is
discarded by the runner's stale guard instead of being applied to a pinboard
the user has just changed.

When BOARD belongs to another workspace than the draft currently shows, the
stored request and model are dropped: the target pin id was resolved in the
old workspace and means something else in the new one, so a send must fail
rather than send about the wrong pin."
  (let ((buffer (get-buffer szum-draft-buffer-name)))
    (when buffer
      (let ((workspace (szum-pinboard-workspace board)))
        (when (and workspace
                   (not (equal workspace
                               (buffer-local-value 'szum-draft--workspace
                                                   buffer))))
          (with-current-buffer buffer
            (setq szum-draft--request nil
                  szum-draft--model nil))))))
  (szum-draft-show board))

(defun szum-instruments--resolve-board (board)
  "Re-resolve BOARD's pins against their live buffers and save if changed.

Pins are re-resolved only when the pinboard is loaded, so an edit made in the
same session can leave a pin's :pos behind the text it points at while its
`:stale' flag is still nil.  Refresh each pin's :pos, :text and :stale from
`szum-pin-resolve' in place, save BOARD when anything changed, and return
BOARD."
  (let ((changed nil)
        (tail (szum-pinboard-pins board)))
    (while tail
      (let* ((pin (car tail))
             (resolved (szum-pin-resolve pin))
             (updated pin))
        (dolist (key '(:pos :text :stale))
          (let ((value (plist-get resolved key)))
            (unless (equal value (plist-get updated key))
              (setq changed t
                    updated (plist-put updated key value)))))
        (unless (eq updated pin)
          (setcar tail updated))
        (setq tail (cdr tail))))
    (when changed
      (szum-pinboard-save board))
    board))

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
reference.  A fragment taken from an active region consumes it and deselects
the mark, like any other region-consuming command; a `defun' taken at point
had no region to clear."
  (when (derived-mode-p 'szum-draft-mode)
    (user-error
     "szum-instruments: the draft is generated; pin the fragment in its source buffer"))
  (unless (buffer-file-name)
    (user-error "szum-instruments: the buffer is not visiting a file"))
  (let* ((region-p (use-region-p))
         (bounds (szum-instruments--fragment-bounds))
         (board (szum-pinboard-current))
         (pin (szum-pinboard-add board kind (buffer-file-name)
                                 (car bounds) (cdr bounds))))
    (when region-p
      (deactivate-mark))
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

(defun szum-instruments--apply-function (request render targets)
  "Return the :apply function for REQUEST over RENDER with TARGETS.

TARGETS is the named goal id list.  A refine or fill reply is a patch
validated against RENDER and applied to the goal buffers, and the validator
refuses the whole reply when it hunks a goal outside TARGETS; a consult reply
is prose shown in `*szum consult*'."
  (if (eq request 'consult)
      (lambda (reply) (szum-instruments--show-consult reply))
    (lambda (reply) (szum-patch-apply-reply reply render targets))))

(defun szum-instruments--validate (request targets board)
  "Validate REQUEST about goal pins TARGETS on BOARD and return the pins.

TARGETS is a pin id or a list of them; it is normalised first.  Signal
`user-error' before anything is rendered or sent when a named pin does not
exist or is not a goal, when any pin on the board is stale, or when a named
goal of a fill has no hole.  `szum-send' validates again, because the pinboard
may have changed since the request was sent."
  (let* ((targets (szum-instruments--target-set targets))
         (pins (mapcar (lambda (target)
                         (szum-instruments--pin-of-kind board target '(goal)))
                       targets)))
    (szum-instruments--check-no-stale board)
    (when (eq request 'fill)
      (dolist (pin pins)
        (unless (szum-instruments--holes pin)
          (user-error "szum-instruments: goal pin %d has no holes to fill"
                      (plist-get pin :id)))))
    pins))

(defun szum-instruments--prepare (request target model)
  "Validate REQUEST about goal pins TARGET and render it into the draft.

TARGET is a goal pin id or a list of them.  The pinboard is first re-resolved
against the live buffers, so a pin moved by an in-session edit is validated,
rendered and sent at its current position.  MODEL is stored with the request
so it can be sent without prompting again.  Return (RENDER . DRAFT): the
render installed in the draft buffer and that buffer.  Do not send;
`szum-instruments-send' and `szum-send' run the request after this."
  (unless (memq request '(refine fill consult))
    (user-error "szum-instruments: unknown request %S" request))
  (let* ((targets (szum-instruments--target-set target))
         (board (szum-instruments--board)))
    ;; Stale `:pos' is invisible to the board-wide stale check, which only
    ;; reads the in-memory `:stale' flag, so resolve before validating.
    (szum-instruments--resolve-board board)
    (szum-instruments--validate request targets board)
    (let* ((render (szum-draft-build board))
           (draft (szum-draft-show board)))
      (with-current-buffer draft
        (szum-draft-install render)
        (setq szum-draft--request (cons request targets)
              szum-draft--model model))
      (cons render draft))))

(defun szum-instruments--run (request target model render)
  "Run REQUEST about goal pins TARGET through MODEL with RENDER installed.

TARGET is a goal pin id or a list of them.  The current buffer must be the
draft buffer, holding RENDER as its installed render.  Store the request, the
target list and MODEL in the draft buffer-locals, then hand the task to
`szum-transform-run'.  `refine' and `consult' request the model's highest
reasoning level; `fill' requests none.

The runner owns the pending state, the stale guard, the result buffer and
cancellation, so this function neither checks nor clears them.  The draft is
read-only, so `buffer-read-only' is bound to nil around the runner call only:
the reply is applied later, when the draft is read-only again."
  (let* ((targets (szum-instruments--target-set target))
         (context (buffer-substring-no-properties (point-min) (point-max)))
         (plan (szum-prompt-plan
                :constitution szum-instruments-constitution
                :context context
                :body (szum-instruments--request-body request targets)))
         (spec (szum-llm-model-spec model))
         (spec (if (eq request 'fill)
                   spec
                 (szum-llm-with-max-reasoning spec)))
         (spec (szum-llm-request-budget
                spec (plist-get plan :user)
                (if (eq request 'consult) 0.5 0.25)
                (plist-get plan :system))))
    (setq szum-draft--request (cons request targets)
          szum-draft--model model)
    (let ((buffer-read-only nil))
      (szum-transform-run
       (point-min) (point-max)
       (list :command (format "szum-%s" request)
             :spec spec
             :system (plist-get plan :system)
             :user (plist-get plan :user)
             :apply (szum-instruments--apply-function request render
                                                      targets))))))

(defun szum-instruments-send (request target model)
  "Prepare and immediately send REQUEST about goal pins TARGET through MODEL.

REQUEST is `refine', `fill' or `consult'; TARGET is a goal pin id or a list of
them, and MODEL a model id from `szum-llm-models'.  This is the one-step form
used by the interactive request commands, tests and programmatic callers:
validate, render the draft, store the request, the target list and the model,
then run the request in the draft buffer.

Return nil immediately: the reply arrives asynchronously."
  (let ((installed (szum-instruments--prepare request target model)))
    (with-current-buffer (cdr installed)
      (szum-instruments--run request target model (car installed)))))

;;; Request commands

;;;###autoload
(defun szum-refine (target model)
  "Refine one or more goal pins into subgoals, asking MODEL for the hunks.

TARGET is a goal pin id or a list of ids.  The model may add intermediate types
and functions; the bodies it leaves unimplemented are holes written as
`szum-hole' plus a quoted description, so a later `szum-fill' has something to
fill.  Each named goal is refined independently and the definitions added
belong inside that same goal.  Runs at the model's highest reasoning level.

Interactively the request names the pin at point in the draft, or a pin chosen
with completion elsewhere, resolved before the model prompt; with a prefix
argument it names every goal pin, and with two prefix arguments it names
several goals selected with completion.  The request does not change the
draft, so the command validates the pinboard, renders the draft once more to
include the latest pins, and sends at once.  The reply is applied to the goal
buffers, never to the files on disk; `undo' rejects it."
  (interactive
   (list (szum-instruments--read-targets 'refine)
         (szum-llm-select-model)))
  (szum-instruments-send 'refine target model))

;;;###autoload
(defun szum-fill (target model)
  "Fill the holes of one or more goal pins, asking MODEL for the hunks.

TARGET is a goal pin id or a list of ids.  Every goal named explicitly must
have a hole: otherwise the command signals a `user-error' naming the goal.  No
reasoning level is requested.

Interactively the request names the pin at point in the draft, or a pin chosen
with completion elsewhere, resolved before the model prompt; with a prefix
argument it names every goal with a hole, skipping the others with a message;
with two prefix arguments it names several goals selected with completion,
each of which must have a hole.  The request does not change the draft, so the
command validates the pinboard, renders the draft once more to include the
latest pins, and sends at once.  The reply is applied to the goal buffers,
never to the files on disk; `undo' rejects it."
  (interactive
   (list (szum-instruments--read-targets 'fill)
         (szum-llm-select-model)))
  (szum-instruments-send 'fill target model))

;;;###autoload
(defun szum-consult (target model)
  "Ask MODEL the question in one or more goal pins, with the other pins as context.

TARGET is a goal pin id or a list of ids.  The answer is shown in
`*szum consult*' and nothing in the workspace changes.  One prose section per
named goal is requested, each headed `Goal fragment <id>:'; a single goal gets
plain prose.  Runs at the model's highest reasoning level.

Interactively the request names the pin at point in the draft, or a pin chosen
with completion elsewhere, resolved before the model prompt; with a prefix
argument it names every goal pin, and with two prefix arguments it names
several goals selected with completion.  The request does not change the
draft, so the command validates the pinboard, renders the draft once more to
include the latest pins, and sends at once."
  (interactive
   (list (szum-instruments--read-targets 'consult)
         (szum-llm-select-model)))
  (szum-instruments-send 'consult target model))

;;;###autoload
(defun szum-send ()
  "Retry or re-send the request stored in the draft buffer.

`szum-refine', `szum-fill' and `szum-consult' send as soon as the target and
model are settled, and store the request, its named goal pins and the model in
the draft buffer.  This command repeats that request after a failure, after
`szum-transform-cancel', or deliberately: it re-validates every stored goal
against the current pinboard -- the pinboard may have changed since the send --
and rebuilds the draft from the current pins, then sends it.  A stored goal
that no longer resolves signals a `user-error' naming it; the stored set is
never silently shrunk.

The pinboard is resolved from the draft, so the command can be called from any
buffer and still targets the workspace the draft was built for.  The request,
target list and model stay stored after completion, so it can be used again.
`szum-transform-cancel' abandons a request in flight; a second send is refused
while one runs."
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

;;; Bulk clearing

(defun szum-instruments--pins-of-kinds (board kinds)
  "Return the pins of BOARD whose kind is one of KINDS, in rendering order."
  (let (pins)
    (dolist (pin (szum-pinboard-ordered board) (nreverse pins))
      (when (memq (plist-get pin :kind) kinds)
        (push pin pins)))))

(defun szum-instruments--clear-pins (command description pins board)
  "Remove PINS from BOARD after confirmation.
COMMAND names the command in messages and DESCRIPTION names one removed pin,
for example \"goal pin\".  Report how many were removed and show the
refreshed draft; when PINS is empty only message, without creating a draft."
  (let ((count (length pins)))
    (cond
     ((zerop count)
      (message "%s: no %ss to remove" command description))
     ((not (y-or-n-p (format "Remove all %d %s%s? " count description
                             (if (= count 1) "" "s"))))
      (message "%s: cancelled" command))
     (t
      (dolist (pin pins)
        (szum-pinboard-remove board (plist-get pin :id)))
      (szum-instruments--refresh-draft board)
      (message "%s: removed %d %s%s" command count description
               (if (= count 1) "" "s"))))))

;;;###autoload
(defun szum-clear-goals ()
  "Remove every goal pin from the current workspace.
Context and persistent pins are kept.  Ask for confirmation, report how many
were removed, and refresh the draft when it is shown."
  (interactive)
  (let ((board (szum-instruments--board)))
    (szum-instruments--clear-pins
     "szum-clear-goals" "goal pin"
     (szum-instruments--pins-of-kinds board '(goal))
     board)))

;;;###autoload
(defun szum-clear-context ()
  "Remove every context and persistent pin from the current workspace.
Goal pins are kept.  Ask for confirmation, report how many were removed, and
refresh the draft when it is shown."
  (interactive)
  (let ((board (szum-instruments--board)))
    (szum-instruments--clear-pins
     "szum-clear-context" "context pin"
     (szum-instruments--pins-of-kinds board '(context persistent))
     board)))

;;;###autoload
(defun szum-clear-pinboard ()
  "Remove every pin from the current workspace.
Ask for confirmation, report how many were removed, and refresh the draft when
it is shown."
  (interactive)
  (let ((board (szum-instruments--board)))
    (szum-instruments--clear-pins
     "szum-clear-pinboard" "pin"
     (szum-pinboard-pins board)
     board)))

;;;###autoload
(defun szum-clear-stale ()
  "Remove every stale pin from the current workspace.
The pinboard is re-resolved against the live buffers first, so a pin whose
text merely drifted with the file is fresh and kept; a pin whose text is
missing, ambiguous or in a gone file is removed.  Ask for confirmation,
report how many were removed, and show the refreshed draft."
  (interactive)
  (let* ((board (szum-instruments--board))
         (stale (progn
                  (szum-instruments--resolve-board board)
                  (let (pins)
                    (dolist (pin (szum-pinboard-ordered board)
                                 (nreverse pins))
                      (when (plist-get pin :stale)
                        (push pin pins)))))))
    (szum-instruments--clear-pins "szum-clear-stale" "stale pin"
                                  stale board)))

(provide 'szum-instruments)
;;; szum-instruments.el ends here

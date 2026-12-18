;;; szum-instruments.el --- Pin fragments and run LLM instruments on them  -*- lexical-binding: t; -*-

;; Author: czarnyszum
;; Version: 0.1.0
;; Package-Requires: ((emacs "27.1") (szum-llm "0.1.0") (szum-prompt "0.1.0") (szum-transform "0.1.0"))
;; Keywords: tools, convenience
;; URL: https://github.com/czarnyszum/szum-emacs

;;; Commentary:

;; The user-facing instruments of the pinboard subsystem.  The user pins
;; fragments of a source buffer on the pinboard: context fragments are
;; read-only context, goal fragments are the code the model may change.  The
;; draft belongs to the pinboard lifecycle: every pin command renders and
;; shows it, creating it on the first one, so the draft is a live view of the
;; pins.  `refine', `fill', `consult' and `solve' do not change the draft;
;; they render it once more and send at once.  The model answers with edit
;; blocks for refine and fill, prose for consult, and solve results for solve;
;; the reply is validated against the render record and applied to the source
;; buffers, never to files.
;;
;; This file owns the user-facing commands and the backend between them and the
;; shared modules: `szum-pinboard' stores the pins, `szum-draft' renders the
;; request, `szum-holes' finds the holes a fill request fills, `szum-specs'
;; finds the solve goals of a pin, `szum-patch' validates and applies the
;; reply, `szum-prompt' assembles the prompts, `szum-llm' selects the model and
;; sizes the request, and `szum-transform' runs the request and owns the
;; pending state, the stale guard, the result buffer and cancellation.  No
;; buffer is edited here.

;;; Code:

(require 'crm)
(require 'subr-x)
(require 'szum-pinboard)
(require 'szum-draft)
(require 'szum-patch)
(require 'szum-holes)
(require 'szum-llm)
(require 'szum-prompt)
(require 'szum-specs)
(require 'szum-transform)

(defgroup szum-instruments nil
  "Pin fragments and run LLM instruments on them."
  :group 'tools
  :prefix "szum-instruments-")

(defcustom szum-instruments-whole-buffer-when-empty nil
  "Use the whole buffer when there is neither an active region nor a defun.
When nil, the pinning and goal commands signal a `user-error' instead.  The
fallback is off by default because pinning a whole file by accident makes the
draft and every request much larger than the user intended."
  :type 'boolean
  :group 'szum-instruments)

;; The fill-only option moved to `szum-llm-reasoning-default'; the old name is
;; left unbound so a stale init setting cannot look effective.
(make-obsolete-variable 'szum-instruments-fill-reasoning
                        'szum-llm-reasoning-default "0.1.0")

;;; Constitutions

(defconst szum-instruments--draft-format
  "You are a code-refinement engine embedded in a programmer's editor.  A request
carries a draft: the fragments the user pinned, then one instruction.

The draft begins with one line starting \";; szum draft\"; it is not a fragment.
Each pinned fragment begins with one of these header lines:

@@ szum pin <id> context <file>:<a>-<b>
@@ szum pin <id> goal <file>:<a>-<b> (<n> lines)

<id> is a positive integer and <kind> is context or goal.  <file>:<a>-<b> locates
the fragment in its file; you never write file line numbers.  (<n> lines)
appears on goal fragments only and gives the fragment's line count.
Everything between one header and the next is that fragment's text.

Context fragments are READ-ONLY: nothing in them may change.  Of the goal
fragments, only the ones the instruction names are yours to edit; the rest
are read-only.

Every goal-fragment line is preceded by its number and a bar:

1|(defun parse-header (s)
2|  \"Return the header length of S.\")

The number and bar are the draft's numbering, not the text; never copy them.
Line numbers are 1-based within the fragment, without gaps, and count blank
lines.  They address the draft as sent, even where your edit shifts a later
line."
  "Format of the request draft, shared by every constitution.
It states the draft title, the two fragment header forms, the read-only rule
and the line gutter the model addresses.")

(defconst szum-instruments--edit-grammar
  "Answer with one JSON object only: no prose, no explanation, no Markdown
fence.  Never repeat a line you are not changing.

{\"edits\":[{\"pin\":2,\"verb\":\"replace\",\"from\":1,\"lines\":[\"new code\"]}]}

\"edits\" is an array of edits.  Each edit names its goal as \"pin\" and a
\"verb\": replace, insert or delete.  \"from\" is the 1-based line.  \"to\" ends a
multi-line range; omit it for a single line.  insert puts its lines after
\"from\", where 0 is before line 1 and n is at the end.  delete carries no
\"lines\" (or an empty array).  replace and insert need at least one line.

\"lines\" is an array of strings, one string per line, written verbatim with no
prefix, line numbers or bar.  An empty string \"\" is a real blank line, even
the last one.  The old text form is accepted, not preferred: content lines
follow an \"@@ szum pin <id> replace|insert|delete <line>\" header and a final
\"@@ szum end\", and its trailing blank content lines separate the block from
the next header and are not content.  Never put a newline inside a string; a
leading \"+\", \"-\" or \" \" is part of the text.

Text reply headers use the same shape, `@@ szum pin <id>`, with replace,
insert or delete as the role; only the role word and what follows differ.

A line number outside the fragment, two overlapping ranges in one fragment,
an unnamed fragment, a context fragment, or a malformed object makes the
whole reply unusable: nothing is applied if any part is wrong."
  "Reply grammar for refine and fill, shared by both constitutions.
It states the JSON object shape, the three verbs, the lines array, the empty
line rule of each form, and the accepted line-addressed fallback and its
header.")

(defconst szum-instruments-refine-constitution
  (concat szum-instruments--draft-format
          "\n\n"
          szum-instruments--edit-grammar
          "\n\n"
          "Refine request: decompose each named goal into subgoals by introducing
intermediate types and functions.  Decompose each named goal on its own;
definitions you add belong inside that goal, and a helper two named goals need
goes in the first that needs it.  Change only what the subgoals require and
leave the user's other lines as they are.

Leave an unimplemented body as a hole: write the token szumHole followed on the
same line by a double-quoted description of what belongs there, and put the hole
alone on its line, for example

    body = szumHole \"parse the header and return its length\"

A later fill request replaces that whole line, so state the required behaviour
precisely.")
  "System prompt for a refine request.")

(defconst szum-instruments-fill-constitution
  (concat szum-instruments--draft-format
          "\n\n"
          szum-instruments--edit-grammar
          "\n\n"
          "Fill request: the instruction lists the hole lines of each named goal.  Replace
each listed hole line with working code that satisfies its description, keeping
the line's syntax valid: write the whole line, not only the hole token.  A line
whose hole is a language placeholder such as undefined, todo!() or
NotImplementedError carries no description; infer the intent from the code
around it.

Fill some or all of the listed lines; leaving one for a later request is
allowed.  Do not answer a hole with another hole.

A listed hole line you cannot fill is not an edit: report it in an \"impossible\"
array instead, each entry {\"pin\": <id>, \"line\": <line>, \"reason\": \"<why>\"}.
The reason states the concrete obstacle, not a restatement of the hole.  A reply
may carry \"edits\", \"impossible\", or both, and only \"impossible\" when nothing
can be filled.  Never both edit and report the same line impossible.")
  "System prompt for a fill request.")

(defconst szum-instruments-consult-constitution
  (concat szum-instruments--draft-format
          "\n\n"
          "Answer with prose only.  Never write a line starting with \"@@ szum \": no edit
blocks are accepted for this request and nothing will change.

Consult request: answer the question each named goal fragment asks, using the
other fragments as context.  For one named goal, reply with plain prose and no
heading.  For several, write one section per named goal in ascending id order,
each starting with the line

Pin <id>:

Refer to a line of a fragment as \"pin <id> line <n>\".  Do not repeat whole
fragments back.")
  "System prompt for a consult request.")

(defconst szum-instruments--solve-grammar
  "Solve request: generate code for the numbered goals in the user message.

Goal blocks.  A goal pin with no \"szumSpec\" line is one goal block: its whole
text.  Otherwise the lines before the first \"szumSpec\" are fixed read-only
preamble; after removing the draft's one \"<n>|\" gutter prefix, each line exactly
\"szumSpec\" starts a block running to the next such line or pin end.  A block
containing a line exactly \"szumDenial\" is denied and read-only.  In a marked
pin, trailing blank lines before the next \"szumSpec\" line or pin end are
separators left in place: \"code\" and \"decompose\" replace the \"szumSpec\" line and
body through the last non-blank line and leave them, while \"deny\" leaves the
original text and inserts a blank line, \"szumDenial\", the reason and any
\"Fix: <fix>\" line before them.  On a whole-pin target, \"code\" and \"decompose\"
replace the whole pin and \"deny\" appends the denial.  Only the blocks named in
the target list may change.

Targets.  The user message ends with a numbered target list; each item names a
pin and either \"szumSpec line N\" or \"whole pin\".  N is the fragment's 1-based
line number as shown by the gutter in the draft as sent.  \"whole pin\" applies
only to a pin with no \"szumSpec\" line; a marked pin is targeted only by its
marker lines.  Denied blocks are never targets.  Answer each target exactly
once; a result's \"goal\" is its target number.

Reply with one JSON object only: no prose and no Markdown fence.

{\"results\":[
  {\"goal\":1,\"action\":\"code\",\"lines\":[\"<code line>\",\"<code line>\"]},
  {\"goal\":2,\"action\":\"decompose\",\"specs\":[[\"<spec line>\",\"<spec line>\"],[\"<spec line>\",\"<spec line>\"]]},
  {\"goal\":3,\"action\":\"deny\",\"reason\":\"<why>\",\"fix\":\"<smallest fix>\"}
]}

The object has only \"results\", an array.  Each result has an integer \"goal\",
\"action\" (\"code\", \"decompose\" or \"deny\"), and only that action's fields.
Results may be in any order, but in one goal pin, by target line order, every
\"code\" target must precede every \"decompose\" target: a \"code\" result for a
target after a \"decompose\" target refuses the whole reply.  Answer every target
now; decompose or deny a later target, or solve the pin in separate requests if
a later target needs code.  For \"code\" and \"decompose\" the tool replaces the
target block's text; for \"deny\" it inserts the denial.  Never write a marker
yourself.

\"lines\" and each \"specs\" entry are arrays of one string per line, written
exactly as they should appear including indentation, with no gutter, line
numbers or fence.  \"\" is a real blank line; never put a newline inside a
string.  JSON-escape quotes and backslashes.  \"lines\" and each spec need at
least one non-blank line; \"specs\" has 2 to 5 entries.  \"reason\" and \"fix\" are
single-line strings, non-blank when present; \"fix\" is optional.

Default to code.  code: Replace the target block's text with \"lines\"; a marked
block's \"szumSpec\" header disappears.  Return only complete working code that
belongs at that position (not necessarily a standalone file).  The block's text
is discarded, so reproduce any definition, type, import or snippet from it the
result needs.  Preamble, context pins and other blocks stay in place and must not
be repeated.  Leave no placeholders or stubs.

decompose: Replace the target block's text with one new block per \"specs\" entry,
in order; each spec is a complete goal description in raw lines and the tool
adds its \"szumSpec\" header.  Split only when the goal is too large or tangled
for one direct answer.  Each spec is a coherent unit of smaller scope; together
they cover all requirements.  Put shared definitions in one spec and refer to
them; do not duplicate sibling scope or code.  Carry only what is needed from
the discarded block; surviving preamble and context may be referenced.  A spec
may be complex and decomposed later.  Do not merely restate the original.

deny: Use only when the goal contradicts itself, a context fragment or another
goal; is ambiguous on a behaviorally material point or lacks required context or
contract so no single faithful implementation exists without guessing; or cannot
be written without a reserved marker line.  Do not deny for size (decompose),
difficulty, style only, or optional context with a conventional default.
\"reason\" states the exact conflict or missing decision; \"fix\", when clear, is
the smallest unblocking change.

Never write a line exactly \"szumSpec\" or \"szumDenial\" at column 0 inside code,
specs, reason or fix; the tool writes those markers.  If required code must
contain such a line, use \"deny\" and say why.  A missing, duplicate, extra or
unknown target; a missing, extra or wrong field; an unknown action; a wrong
field type or count; or malformed JSON or content makes the whole reply
unusable: it is rejected before any edit."
  "Reply grammar for a solve request.
It states the goal blocks and targets, the results JSON object and the code,
decompose and deny actions.")

(defconst szum-instruments-solve-constitution
  (concat szum-instruments--draft-format
          "\n\n"
          szum-instruments--solve-grammar)
  "System prompt for a solve request.")

(defun szum-instruments--constitution-for (request)
  "Return the constitution for REQUEST.
REQUEST is one of `refine', `fill', `consult' or `solve'."
  (pcase request
    ('refine szum-instruments-refine-constitution)
    ('fill szum-instruments-fill-constitution)
    ('consult szum-instruments-consult-constitution)
    ('solve szum-instruments-solve-constitution)
    (_ (user-error "szum-instruments: unknown request %S" request))))

(defvar szum-instruments-target-history nil
  "History of pin targets chosen from `szum-pinboard-description'.
Shared by every command that resolves a pin outside the draft buffer.")

(defun szum-instruments--goal-pin-names (targets)
  "Return \"Goal pin: 7.\" or \"Goal pins: 3, 5.\" for TARGETS."
  (if (= 1 (length targets))
      (format "Goal pin: %d." (car targets))
    (format "Goal pins: %s."
            (mapconcat #'number-to-string targets ", "))))

(defun szum-instruments--hole-lines (pin)
  "Return the 1-based lines of PIN that hold a hole."
  (szum-hole-lines (or (szum-pin-text pin) "")
                   (szum-hole-tokens-for (szum-pin-buffer pin))))

(defun szum-instruments--hole-lines-description (id)
  "Return \"hole line 3\" or \"hole lines 3, 9\" for goal pin ID."
  (let ((lines (szum-instruments--hole-lines (szum-pinboard-find id))))
    (if (= 1 (length lines))
        (format "hole line %d" (car lines))
      (format "hole lines %s" (mapconcat #'number-to-string lines ", ")))))

(defun szum-instruments--request-body (request targets &optional solve-targets)
  "Return the user instruction for REQUEST about goal pins TARGETS.

TARGETS is a sorted list of goal pin ids.  Naming them makes the selection
effective when the draft carries several goals; a fill also lists the hole
lines of each named goal, so the model never has to infer them.  For solve,
SOLVE-TARGETS is the ordered target list and the body ends with its numbered
targets."
  (pcase request
    ('refine
     (format "Request: refine.  %s" (szum-instruments--goal-pin-names targets)))
    ('fill
     (if (= 1 (length targets))
         (format "Request: fill.  Goal pin: %d, %s."
                 (car targets)
                 (szum-instruments--hole-lines-description (car targets)))
       (format "Request: fill.  %s"
               (mapconcat (lambda (id)
                            (format "Goal pin %d, %s."
                                    id
                                    (szum-instruments--hole-lines-description id)))
                          targets "  "))))
    ('consult
     (format "Request: consult.  %s" (szum-instruments--goal-pin-names targets)))
    ('solve
     (unless solve-targets
       (user-error "szum-instruments: no active goal to solve"))
     (format "Request: solve.\nTargets:\n%s"
             (mapconcat
              (lambda (target)
                (format "%d. pin %d, %s"
                        (plist-get target :number)
                        (plist-get target :pin)
                        (if (eq (plist-get target :kind) 'whole)
                            "whole pin"
                          (format "szumSpec line %d"
                                  (plist-get target :line)))))
              solve-targets "\n")))
    (_
     (user-error "szum-instruments: unknown request %S" request))))

;;; Board and pin resolution

(defun szum-instruments--pin-of-kind (target allowed)
  "Return pin TARGET, which must be one of the ALLOWED kinds.

Signal a `user-error' naming the pin and the command to use instead when the
pin does not exist or has the wrong kind."
  (let ((pin (szum-pinboard-find target)))
    (unless pin
      (user-error "szum-instruments: pin %s does not exist" target))
    (unless (memq (szum-pin-kind pin) allowed)
      (let ((kind (szum-pin-kind pin))
            (id (szum-pin-id pin)))
        (user-error "szum-instruments: pin %d is a %s; %s"
                    id kind
                    (if (memq 'goal allowed)
                        "only goal pins take a request"
                      "use szum-unpin"))))
    pin))

(defun szum-instruments--complete-target ()
  "Return a pin id chosen from `szum-pinboard-description'."
  (let* ((pins (szum-pinboard-pins))
         (choices (mapcar (lambda (pin)
                            (cons (szum-pinboard-description pin)
                                  (szum-pin-id pin)))
                          pins)))
    (unless choices
      (user-error "szum-instruments: the pinboard is empty"))
    (cdr (assoc (completing-read "Pin: " choices nil t nil
                                 'szum-instruments-target-history
                                 (car (car choices)))
                choices))))

(defun szum-instruments--target (allowed)
  "Return the id of a pin of one of the ALLOWED kinds.

Inside the draft the pin at point is used; in a source buffer the pin under
point is used; anywhere else the pin is chosen with completion.  Resolve the
target before prompting for a model: the pin id, unlike a buffer position,
stays valid while the prompt is open."
  (let* ((draft (derived-mode-p 'szum-draft-mode))
         (pin (and (not draft) (szum-pinboard-at (point))))
         (id (cond
              (draft
               (or (szum-draft-pin-at (point))
                   (user-error "szum-instruments: no pin at point")))
              (pin (szum-pin-id pin))
              (t (szum-instruments--complete-target)))))
    (szum-instruments--pin-of-kind id allowed)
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
  "Return the goal pins in rendering order."
  (szum-pinboard-goals))

(defun szum-instruments--active-goals (pin)
  "Return the active solve goal blocks of PIN."
  (szum-spec-active-blocks (or (szum-pin-text pin) "")))

(defun szum-instruments--line-boundary-point-p ()
  "Return non-nil when point is a valid whole-line boundary.
Point is at a line beginning or EOF, immediately before an LF not preceded by
CR, or immediately before a CRLF terminator."
  (or (bolp)
      (eobp)
      (let ((char (char-after)))
        (cond
         ((eq char ?\n)
          (not (and (> (point) (point-min))
                    (eq (char-before) ?\r))))
         ((eq char ?\r)
          (eq (char-after (1+ (point))) ?\n))
         (t nil)))))

(defun szum-instruments--whole-line-span-p (pin)
  "Return non-nil when PIN's buffer span covers whole lines.
The span starts at a line beginning and ends at a line beginning, at EOF, or
just before a line terminator."
  (let ((buffer (szum-pin-buffer pin))
        (start (szum-pin-start pin))
        (end (szum-pin-end pin)))
    (and (buffer-live-p buffer)
         start end
         (with-current-buffer buffer
           (save-restriction
             (widen)
             (save-excursion
               (and (progn (goto-char start) (bolp))
                    (progn (goto-char end)
                           (szum-instruments--line-boundary-point-p)))))))))

(defun szum-instruments--render-fragment (render id)
  "Return the fragment of RENDER for pin ID, or nil."
  (let ((found nil))
    (dolist (fragment (szum-draft-render-fragments render) found)
      (when (and (not found) (equal (plist-get fragment :pin) id))
        (setq found fragment)))))

(defun szum-instruments--solve-targets (render targets)
  "Return the solve targets of RENDER for the selected goal pin ids TARGETS.

Each target is a plist (:number N :pin ID :line L-or-nil :kind KIND), with
KIND `spec' for an active `szumSpec' block and `whole' for a markerless pin.
Pins are numbered in ascending id order and each pin's active blocks in line
order.  The text comes from RENDER, the send-time snapshot, so every line
number matches the draft the model sees."
  (let ((number 0)
        (result nil))
    (dolist (id (sort (copy-sequence targets) #'<))
      (let* ((fragment (szum-instruments--render-fragment render id))
             (text (or (plist-get fragment :text) "")))
        (if (szum-spec-marked-p text)
            (dolist (block (szum-spec-active-blocks text))
              (setq number (1+ number))
              (push (list :number number
                          :pin id
                          :line (plist-get block :line)
                          :kind 'spec)
                    result))
          (when (szum-spec-active-blocks text)
            (setq number (1+ number))
            (push (list :number number :pin id :line nil :kind 'whole)
                  result)))))
    (nreverse result)))

(defun szum-instruments--fillable-goal-ids (ids)
  "Return the goal IDS that have a hole line, messaging the ones skipped.

Signal a `user-error' when no goal is left to fill."
  (let ((kept nil))
    (dolist (id ids)
      (let ((pin (szum-pinboard-find id)))
        (if (and pin (szum-instruments--hole-lines pin))
            (push id kept)
          (message "szum-fill: skipping goal pin %s: no holes" id))))
    (setq kept (sort kept #'<))
    (or kept
        (user-error "szum-fill: no goal pin with a hole to fill"))))

(defun szum-instruments--solvable-goal-ids (ids)
  "Return the goal IDS that have an active goal, messaging the ones skipped.

Signal a `user-error' when no goal is left to solve."
  (let ((kept nil))
    (dolist (id ids)
      (let ((pin (szum-pinboard-find id)))
        (if (and pin (szum-instruments--active-goals pin))
            (push id kept)
          (message "szum-solve: skipping goal pin %s: no active goals" id))))
    (setq kept (sort kept #'<))
    (or kept
        (user-error "szum-solve: no goal pin with an active goal"))))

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
                 (push (cons label (szum-pin-id pin)) table)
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
or a source buffer, or with completion.  `\[universal-argument]' names every
goal pin; for a fill the goals without a hole are skipped with a message, and
for a solve the goals without an active goal are skipped with a message.
`\[universal-argument]
\[universal-argument]' selects several goal pins with
`completing-read-multiple'.  Resolve before prompting for a model: pin ids,
unlike buffer positions, stay valid while the prompt is open."
  (let ((prefix current-prefix-arg))
    (cond
     ((equal prefix '(4))
      (let ((ids (mapcar #'szum-pin-id (szum-instruments--goal-pins))))
        (unless ids
          (user-error "szum-instruments: the pinboard has no goal pins"))
        (pcase request
          ('fill (szum-instruments--fillable-goal-ids ids))
          ('solve (szum-instruments--solvable-goal-ids ids))
          (_ (szum-instruments--target-set ids)))))
     ((equal prefix '(16))
      (szum-instruments--read-targets-multiple))
     (t
      (list (szum-instruments--target '(goal)))))))

(defun szum-instruments--refresh-draft ()
  "Render the live pins into the draft buffer and show it.

Every pin command refreshes the live draft, and the first one creates it.  A
rebuild moves the draft's modification tick, so a reply still in flight is
discarded by the runner's stale guard instead of being applied to a pinboard
the user has just changed."
  (szum-draft-show))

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
belongs to a buffer visiting a file.  With no active region, a point inside an
existing pin converts that pin to KIND in place, preserving its id and span.
A fragment taken from an active region consumes it and deselects the mark,
like any other region-consuming command; a `defun' taken at point had no
region to clear."
  (when (derived-mode-p 'szum-draft-mode)
    (user-error
     "szum-instruments: the draft is generated; pin the fragment in its source buffer"))
  (unless (buffer-file-name)
    (user-error "szum-instruments: the buffer is not visiting a file"))
  (let* ((region-p (use-region-p))
         (pin (and (not region-p) (szum-pinboard-at (point)))))
    (cond
     (region-p
      (let* ((bounds (szum-instruments--fragment-bounds))
             (new (szum-pinboard-add kind (car bounds) (cdr bounds))))
        (deactivate-mark)
        (szum-instruments--refresh-draft)
        (message "szum-instruments: added %s pin %d" kind (szum-pin-id new))
        new))
     (pin
      (if (eq (szum-pin-kind pin) kind)
          (progn
            (message "szum-instruments: pin %d (%s) is already a %s"
                     (szum-pin-id pin) kind kind)
            pin)
        (let ((old (szum-pin-kind pin)))
          (szum-pinboard-set-kind pin kind)
          (message "szum-instruments: converted pin %d from %s to %s"
                   (szum-pin-id pin) old kind)
          pin)))
     (t
      (let* ((bounds (szum-instruments--fragment-bounds))
             (new (szum-pinboard-add kind (car bounds) (cdr bounds))))
        (szum-instruments--refresh-draft)
        (message "szum-instruments: added %s pin %d" kind (szum-pin-id new))
        new)))))

;;; Pinning commands

;;;###autoload
(defun szum-goal ()
  "Insert the fragment at point into the pinboard as a goal.

The goal is the code the LLM may change.  With no active region and point
inside a pin, convert that pin to a goal in place.  Otherwise the active
region is used when there is one, otherwise the `defun' at point, otherwise
the whole buffer when `szum-instruments-whole-buffer-when-empty' is non-nil."
  (interactive)
  (szum-instruments--pin-fragment 'goal))

;;;###autoload
(defun szum-pin ()
  "Pin the fragment at point as read-only request context.

Context fragments are sent with every request and never changed by the model.
With no active region and point inside a pin, convert that pin to context in
place.  Otherwise the active region is used when there is one, otherwise the
`defun' at point, otherwise the whole buffer when
`szum-instruments-whole-buffer-when-empty' is non-nil."
  (interactive)
  (szum-instruments--pin-fragment 'context))

;;;###autoload
(defun szum-unpin (target)
  "Remove pin TARGET of any kind from the pinboard.

Interactively, the pin is the one at point, or one chosen with completion
elsewhere."
  (interactive (list (szum-instruments--target '(context goal))))
  (let ((pin (szum-instruments--pin-of-kind target '(context goal))))
    (szum-pinboard-remove pin)
    (szum-instruments--refresh-draft)
    (message "szum-instruments: unpinned pin %d" target)))

;;; Request backend

(defun szum-instruments--show-consult (reply)
  "Show the consult REPLY in its own plain-text buffer.

The buffer is read-only and `q' buries it; the answer is a display, not an
edit, so nothing in the user's buffers changes.  Return the message suffix for
the runner to report."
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
    "answer in *szum consult*"))

(defun szum-instruments--apply-function (request render targets &optional solve-targets)
  "Return the :apply function for REQUEST over RENDER with TARGETS.

TARGETS is the named goal id list.  A refine or fill reply is an edit-block
reply validated against RENDER and applied to the goal buffers; the validator
refuses the whole reply when it edits a goal outside TARGETS.  A fill reply
may instead report a hole line impossible with a reason, which changes no
buffer and joins the fill report.  A solve reply is validated against RENDER
with the ordered SOLVE-TARGETS under the `solve' protocol.  A consult reply is
prose shown in `*szum consult*'."
  (cond
   ((eq request 'consult) #'szum-instruments--show-consult)
   ((eq request 'solve)
    (lambda (reply)
      (szum-patch-apply-reply reply render solve-targets 'solve)))
   (t
    (lambda (reply) (szum-patch-apply-reply reply render targets)))))

(defun szum-instruments--validate (request targets)
  "Validate REQUEST about goal pins TARGETS and return the pins.

TARGETS is a pin id or a list of them; it is normalised first.  Signal
`user-error' before anything is rendered or sent when a named pin does not
exist or is not a goal, when a named goal overlaps or touches another pin
(I3), when a refine, fill or solve target buffer is read-only, when a named
goal of a fill has no hole line, or when a named solve pin has no active goal
or does not span whole lines.  `szum-send' validates again, because the
pinboard may have changed since the request was sent."
  (let* ((targets (szum-instruments--target-set targets))
         (pins (mapcar (lambda (target)
                         (szum-instruments--pin-of-kind target '(goal)))
                       targets)))
    (dolist (pin pins)
      (let ((other (szum-pinboard-neighbour pin)))
        (when other
          (user-error "szum-instruments: pin %d (%s) %s overlaps or touches pin %d; leave a character between pins"
                      (szum-pin-id pin) (szum-pin-kind pin)
                      (szum-pinboard-location pin) (szum-pin-id other))))
      (when (memq request '(refine fill solve))
        (let ((buffer (szum-pin-buffer pin)))
          (when (and buffer (with-current-buffer buffer buffer-read-only))
            (user-error "szum-instruments: pin %d (%s) %s is read-only"
                        (szum-pin-id pin) (szum-pin-kind pin)
                        (szum-pinboard-location pin))))))
    (when (eq request 'fill)
      (dolist (pin pins)
        (unless (szum-instruments--hole-lines pin)
          (user-error "szum-instruments: pin %d (%s) %s has no hole to fill"
                      (szum-pin-id pin) (szum-pin-kind pin)
                      (szum-pinboard-location pin)))))
    (when (eq request 'solve)
      (dolist (pin pins)
        (unless (szum-instruments--whole-line-span-p pin)
          (user-error "szum-instruments: pin %d (%s) %s must span whole lines to be solved"
                      (szum-pin-id pin) (szum-pin-kind pin)
                      (szum-pinboard-location pin)))
        (unless (szum-instruments--active-goals pin)
          (user-error "szum-instruments: pin %d (%s) %s has no active goal"
                      (szum-pin-id pin) (szum-pin-kind pin)
                      (szum-pinboard-location pin)))))
    pins))

;;; Budget

(defconst szum-instruments--expansion-factors
  '((refine . 1.0) (fill . 0.5) (consult . 0.5) (solve . 2.0))
  "Expected reply size relative to the named goals' text, per request.")

(defun szum-instruments--named-chars (targets)
  "Return the total text length of the goal pins TARGETS."
  (let ((total 0))
    (dolist (id targets total)
      (let ((pin (szum-pinboard-find id)))
        (when pin
          (setq total (+ total (length (or (szum-pin-text pin) "")))))))))

(defun szum-instruments--expansion (request targets user-text)
  "Return the expected reply-to-input ratio for REQUEST over TARGETS.
USER-TEXT is the assembled user message the budget is sized against, so
context pins raise the denominator and never the expected reply size."
  (* (or (alist-get request szum-instruments--expansion-factors) 1.0)
     (/ (float (szum-instruments--named-chars targets))
        (max 1 (length user-text)))))

(defun szum-instruments--prepare (request target model &optional reasoning)
  "Validate REQUEST about goal pins TARGET and render it into the draft.

TARGET is a goal pin id or a list of them.  The pins are read from their
overlays, so an in-session edit is validated, rendered and sent at its current
position.  MODEL and REASONING are stored with the request so it can be sent
again without prompting.  Return (RENDER . DRAFT): the render installed in the
draft buffer and that buffer.  Do not send; `szum-instruments-send' and
`szum-send' run the request after this."
  (unless (memq request '(refine fill consult solve))
    (user-error "szum-instruments: unknown request %S" request))
  (let* ((targets (szum-instruments--target-set target)))
    (szum-instruments--validate request targets)
    (let* ((render (szum-draft-build request targets))
           (draft (szum-draft-show)))
      (with-current-buffer draft
        (szum-draft-install render)
        (setq szum-draft--request (cons request targets)
              szum-draft--model model
              szum-draft--reasoning reasoning))
      (cons render draft))))

(defun szum-instruments--run (request target model render &optional reasoning)
  "Run REQUEST about goal pins TARGET through MODEL with RENDER installed.

TARGET is a goal pin id or a list of them.  REASONING is the level to request,
or nil for none; the interactive commands prompt for it with
`szum-llm-select-reasoning'.  The current buffer must be the draft buffer,
holding RENDER as its installed render.  Store the request, the target list,
MODEL and REASONING in the draft buffer-locals, then hand the task to
`szum-transform-run'.  For solve, the active goals of RENDER are numbered into
the target list first, so the prompt and the apply closure see the same
targets.

The runner owns the pending state, the stale guard, the result buffer and
cancellation, so this function neither checks nor clears them.  The draft is
read-only, so `buffer-read-only' is bound to nil around the runner call only:
the reply is applied later, when the draft is read-only again."
  (let* ((targets (szum-instruments--target-set target))
         (solve-targets (and (eq request 'solve)
                             (szum-instruments--solve-targets render targets)))
         (context (buffer-substring-no-properties (point-min) (point-max)))
         (plan (szum-prompt-plan
                :constitution (szum-instruments--constitution-for request)
                :context context
                :body (szum-instruments--request-body request targets
                                                      solve-targets)))
         (spec (szum-llm-model-spec model))
         (spec (szum-llm-with-reasoning spec reasoning))
         (spec (szum-llm-request-budget
                spec (plist-get plan :user)
                (szum-instruments--expansion request targets
                                             (plist-get plan :user))
                (plist-get plan :system))))
    (setq szum-draft--request (cons request targets)
          szum-draft--model model
          szum-draft--reasoning reasoning)
    (let ((buffer-read-only nil))
      (szum-transform-run
       (point-min) (point-max)
       (list :command (format "szum-%s" request)
             :spec spec
             :system (plist-get plan :system)
             :user (plist-get plan :user)
             :apply (szum-instruments--apply-function request render
                                                      targets solve-targets))))))

(defun szum-instruments-send (request target model &optional reasoning)
  "Prepare and immediately send REQUEST about goal pins TARGET through MODEL.

REQUEST is `refine', `fill', `consult' or `solve'; TARGET is a goal pin id or a
list of them, MODEL a model id from `szum-llm-models', and REASONING the level
to request or nil for none.  This is the one-step form used by the interactive
request commands, tests and programmatic callers: validate, render the draft,
store the request, the target list, the model and the reasoning, then run the
request in the draft buffer.

Return nil immediately: the reply arrives asynchronously."
  (let ((installed (szum-instruments--prepare request target model reasoning)))
    (with-current-buffer (cdr installed)
      (szum-instruments--run request target model (car installed) reasoning))))

;;; Request commands

;;;###autoload
(defun szum-refine (target model &optional reasoning)
  "Refine one or more goal pins into subgoals, asking MODEL for edit blocks.

TARGET is a goal pin id or a list of ids.  REASONING is the level to request,
or nil for none; interactively prompted from the model's levels, starting at
`szum-llm-reasoning-default'.  The
model may add intermediate types and functions; the bodies it leaves
unimplemented are holes written as `szumHole' plus a quoted description, so a
later `szum-fill' has something to fill.  Each named goal is refined
independently and the definitions added belong inside that same goal.

Interactively the request names the pin at point, or a pin chosen with
completion elsewhere, resolved before the model prompt; the reasoning level is
selected from the model's levels.  With a prefix argument it names every goal
pin, and with two prefix arguments it names several goals selected with
completion.  The request does not change the draft, so the command validates
the pinboard, renders the draft once more to include the latest pins, and
sends at once.  The reply is applied to the goal buffers, never to the files
on disk; `undo' rejects it."
  (interactive
   (let* ((target (szum-instruments--read-targets 'refine))
          (model (szum-llm-select-model))
          (reasoning (szum-llm-select-reasoning (szum-llm-model-spec model) t)))
     (list target model reasoning)))
  (szum-instruments-send 'refine target model reasoning))

;;;###autoload
(defun szum-fill (target model &optional reasoning)
  "Fill the holes of one or more goal pins, asking MODEL for edit blocks.

TARGET is a goal pin id or a list of ids.  Every goal named explicitly must
have a hole: otherwise the command signals a `user-error' naming the goal.
REASONING is the level to request, or nil for none; interactively prompted
from the model's levels, starting at `szum-llm-reasoning-default'.  Reasoning
materially improves protocol compliance and materially increases cost.

Interactively the request names the pin at point, or a pin chosen with
completion elsewhere, resolved before the model prompt; the reasoning level is
selected from the model's levels.  With a prefix argument it names every goal
with a hole, skipping the others with a message; with two prefix arguments it
names several goals selected with completion, each of which must have a hole.
The request does not change the draft, so the command validates the pinboard,
renders the draft once more to include the latest pins, and sends at once.  The
reply is applied to the goal buffers, never to the files on disk; `undo'
rejects it."
  (interactive
   (let* ((target (szum-instruments--read-targets 'fill))
          (model (szum-llm-select-model))
          (reasoning (szum-llm-select-reasoning (szum-llm-model-spec model) t)))
     (list target model reasoning)))
  (szum-instruments-send 'fill target model reasoning))

;;;###autoload
(defun szum-consult (target model &optional reasoning)
  "Ask MODEL the question in one or more goal pins, with the other pins as context.

TARGET is a goal pin id or a list of ids.  REASONING is the level to request,
or nil for none; interactively prompted from the model's levels, starting at
`szum-llm-reasoning-default'.  The
answer is shown in `*szum consult*' and nothing in the user's buffers changes.
One prose section per named goal is requested, each headed `Pin <id>:`; a
single goal gets plain prose.

Interactively the request names the pin at point, or a pin chosen with
completion elsewhere, resolved before the model prompt; the reasoning level is
selected from the model's levels.  With a prefix argument it names every goal
pin, and with two prefix arguments it names several goals selected with
completion.  The request does not change the draft, so the command validates
the pinboard, renders the draft once more to include the latest pins, and
sends at once."
  (interactive
   (let* ((target (szum-instruments--read-targets 'consult))
          (model (szum-llm-select-model))
          (reasoning (szum-llm-select-reasoning (szum-llm-model-spec model) t)))
     (list target model reasoning)))
  (szum-instruments-send 'consult target model reasoning))

;;;###autoload
(defun szum-solve (target model &optional reasoning)
  "Solve the active goals of goal pins TARGET, asking MODEL for solve results.

TARGET is a goal pin id or a list of ids.  Every named pin must span whole lines
and have at least one active goal: otherwise the command signals a `user-error'
naming it.  A markerless pin contributes one whole-pin goal; a pin with
`szumSpec' lines contributes each active `szumSpec' block, skipping denied
blocks that contain `szumDenial'.  The request numbers every active goal of the
selected pins and asks MODEL for one result per target: code replaces the target
block, decompose splits it into new `szumSpec' blocks, and deny keeps the
original text and inserts a `szumDenial' block.  A pin left with no active goal
becomes a context pin.

REASONING is the level to request, or nil for none; interactively prompted
from the model's levels, starting at `szum-llm-reasoning-default'.

Interactively the request names the pin at point, or a pin chosen with
completion elsewhere, resolved before the model prompt; the reasoning level is
selected from the model's levels.  With a prefix argument it names every goal
pin with an active goal, skipping the others with a message; with two prefix
arguments it names several goal pins selected with completion, each of which
must have an active goal.  The request does not change the draft, so the
command validates the pinboard, renders the draft once more to include the
latest pins, and sends at once.  The reply is applied to the goal buffers,
never to the files on disk; `undo' rejects it."
  (interactive
   (let* ((target (szum-instruments--read-targets 'solve))
          (model (szum-llm-select-model))
          (reasoning (szum-llm-select-reasoning (szum-llm-model-spec model) t)))
     (list target model reasoning)))
  (szum-instruments-send 'solve target model reasoning))

;;;###autoload
(defun szum-send ()
  "Retry or re-send the request stored in the draft buffer.

`szum-refine', `szum-fill', `szum-consult' and `szum-solve' send as soon as the
target and model are settled, and store the request, its named goal pins, the
model and the reasoning level in the draft buffer.  This command repeats that
request after a failure, after `szum-transform-cancel', or deliberately: it
re-validates every stored goal against the current pinboard -- the pinboard may
have changed since the send -- and rebuilds the draft from the current pins,
then sends it.  A stored goal that no longer resolves signals a `user-error'
naming it; the stored set is never silently shrunk.

The request can be re-sent from any buffer: the pinboard is global, so the
stored target ids mean the same pins everywhere.  The request, target list,
model and reasoning level stay stored after completion, so it can be used
again.  A solve that converted its goal pins to context or left no active goal
makes a later `szum-send' signal a `user-error'.  `szum-transform-cancel'
abandons a request in flight; a second send is refused while one runs."
  (interactive)
  (let* ((draft (get-buffer szum-draft-buffer-name))
         (stored (and draft
                      (buffer-local-value 'szum-draft--request draft)))
         (model (and draft
                     (buffer-local-value 'szum-draft--model draft)))
         (reasoning (and draft
                         (buffer-local-value 'szum-draft--reasoning draft))))
    (unless stored
      (user-error "szum-send: the draft has no stored request; run szum-refine, szum-fill, szum-consult or szum-solve first"))
    (unless model
      (user-error "szum-send: the draft has no stored model"))
    (with-current-buffer draft
      (let* ((request (car stored))
             (installed (szum-instruments--prepare request (cdr stored)
                                                    model reasoning)))
        (szum-instruments--run request (cdr stored) model
                               (car installed) reasoning)))))

;;; Bulk clearing

(defun szum-instruments--pins-of-kinds (kinds)
  "Return the pins whose kind is one of KINDS, in rendering order."
  (let (pins)
    (dolist (pin (szum-pinboard-pins) (nreverse pins))
      (when (memq (szum-pin-kind pin) kinds)
        (push pin pins)))))

(defun szum-instruments--clear-pins (command description pins)
  "Remove PINS after confirmation.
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
        (szum-pinboard-remove pin))
      (szum-instruments--refresh-draft)
      (message "%s: removed %d %s%s" command count description
               (if (= count 1) "" "s"))))))

;;;###autoload
(defun szum-clear (kind)
  "Remove every pin of KIND from the pinboard.
KIND is `goal', `context' or `all'.  Ask for confirmation, report how many
were removed, and render and show the draft.  With no pin of that kind, only
message and leave the draft untouched."
  (interactive
   (list (intern (completing-read "Remove pins of kind: "
                                  '("goal" "context" "all") nil t))))
  (unless (memq kind '(goal context all))
    (user-error "szum-instruments: clear pins needs kind goal, context or all"))
  (let* ((kinds (if (eq kind 'all) '(goal context) (list kind)))
         (description (pcase kind
                        ('goal "goal pin")
                        ('context "context pin")
                        (_ "pin"))))
    (szum-instruments--clear-pins
     "szum-clear" description
     (szum-instruments--pins-of-kinds kinds))))

(provide 'szum-instruments)
;;; szum-instruments.el ends here

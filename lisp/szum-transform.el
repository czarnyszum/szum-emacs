;;; szum-transform.el --- Run an asynchronous transform of a buffer span  -*- lexical-binding: t; -*-

;; Author: czarnyszum
;; Version: 0.1.0
;; Package-Requires: ((emacs "27.1") (szum-llm "0.1.0"))
;; Keywords: tools, convenience
;; URL: https://github.com/czarnyszum/szum-emacs

;;; Commentary:

;; The generic asynchronous span runner shared by the szum plugins.  A plugin
;; builds a task (command name, model spec, assembled system and user prompts,
;; optional apply function) and calls `szum-transform-run'.  This file owns
;; target resolution, the pending/request bookkeeping, the stale-buffer guard,
;; the atomic apply and the result buffer.  Plugins never edit buffers or talk
;; to the transport themselves.

;;; Code:

(require 'subr-x)
(require 'szum-llm)

(defvar-local szum-transform--pending nil
  "Command string of the request in flight in this buffer, or nil.")

(defvar-local szum-transform--request-id 0
  "Counter identifying the request in flight in this buffer.")

(defun szum-transform-region-or-buffer ()
  "Return (BEG END) for the active region, or for the whole buffer.

Uses `use-region-p', so an inactive mark means the whole buffer.  Never
signals; the span is validated by `szum-transform-run'."
  (if (use-region-p)
      (list (region-beginning) (region-end))
    (list (point-min) (point-max))))

(defun szum-transform-region (command)
  "Return (BEG END) for the active region, or signal `user-error'.

COMMAND names the caller in the error message."
  (if (use-region-p)
      (list (region-beginning) (region-end))
    (user-error "%s: no active region" command)))

(defun szum-transform--span-position (position)
  "Return the buffer position of POSITION, or nil when it points nowhere."
  (if (markerp position) (marker-position position) position))

(defun szum-transform-run (beg end task)
  "Transform BEG..END asynchronously according to TASK.

TASK is a plist with :command (a non-empty string naming the caller), :spec
\(a resolved model spec), :system and :user (the assembled prompts), and
optionally :apply.  When :apply is absent the runner replaces BEG..END with
`szum-transform-normalise' of the reply.  TASK may also carry :source, but the
runner reads the span itself.

Return nil immediately.  Signal `user-error' synchronously, before any
request, when a request is already running in this buffer, when the buffer is
read-only, or when the span is blank.  A missing secret signals synchronously
and clears the pending state."
  (let ((command (plist-get task :command)))
    (unless (and (stringp command) (not (string-empty-p command)))
      (user-error "szum-transform: task has no :command"))
    (when szum-transform--pending
      (user-error "%s: a request is already running in this buffer" command))
    (when buffer-read-only
      (user-error "%s: buffer is read-only" command))
    (let ((source (buffer-substring-no-properties beg end)))
      (when (string-blank-p source)
        (user-error "%s: nothing to rewrite" command))
      (let* ((buffer (current-buffer))
             (start (copy-marker beg))
             (end (copy-marker end t))
             ;; Read the tick after the prompts.  The plugin builds the task
             ;; after its last prompt, so an edit made meanwhile is either
             ;; part of the task or changes this tick; a reply is never
             ;; applied over a span that no longer matches.
             (tick (buffer-chars-modified-tick))
             (id (1+ szum-transform--request-id))
             (apply-function
              (or (plist-get task :apply)
                  (lambda (text)
                    (szum-transform-replace-span
                     buffer start end
                     (szum-transform-normalise
                      text (or (plist-get task :source) source))))))
             (spec (plist-get task :spec)))
        (setq szum-transform--request-id id
              szum-transform--pending command)
        (message "%s: asking %s..."
                 command (or (plist-get spec :label) "model"))
        (condition-case err
            (szum-llm-complete
             spec
             (plist-get task :system)
             (plist-get task :user)
             (lambda (result)
               (szum-transform--finish
                result
                (list :buffer buffer :tick tick :command command
                      :id id :apply apply-function)))
             (lambda (error-message)
               (szum-transform--error buffer id command error-message)))
          (error
           (setq szum-transform--pending nil)
           (signal (car err) (cdr err))))
        nil))))

(defun szum-transform--error (buffer id command error-message)
  "Handle ERROR-MESSAGE for request ID, named COMMAND, in BUFFER."
  (when (and (buffer-live-p buffer)
             (= id (buffer-local-value 'szum-transform--request-id buffer)))
    (with-current-buffer buffer
      (setq szum-transform--pending nil)))
  (message "%s failed: %s" command error-message))

(defun szum-transform--finish (result context)
  "Apply RESULT for the request described by CONTEXT.

CONTEXT carries :buffer, :tick, :command, :id and :apply.  The answer is
applied only when it is acceptable and the buffer's modification tick is
unchanged; otherwise it is shown in the result buffer, or silently dropped
when the buffer is dead or the request is stale."
  (let ((buffer (plist-get context :buffer))
        (tick (plist-get context :tick))
        (command (plist-get context :command))
        (id (plist-get context :id))
        (apply-function (plist-get context :apply)))
    (when (and (buffer-live-p buffer)
               (= id (buffer-local-value 'szum-transform--request-id buffer)))
      (with-current-buffer buffer
        (setq szum-transform--pending nil)
        (cond
         ((/= tick (buffer-chars-modified-tick))
          (message "%s: buffer changed while waiting; result discarded"
                   command))
         ((not (szum-llm-acceptable-p result))
          (szum-transform-show-result
           command
           (string-trim (or (plist-get result :text) ""))
           (pcase (plist-get result :outcome)
             (:truncated "truncated at :max-tokens")
             (:refused "model refused")
             (:stopped (format "stop reason %s" (plist-get result :stop)))
             (_ "not applied"))))
         (t
          (condition-case apply-error
              (progn
                (funcall apply-function (plist-get result :text))
                (message "%s: done" command))
            (error
             (szum-transform-show-result
              command
              (string-trim (or (plist-get result :text) ""))
              (format "could not apply: %s" apply-error))
             (message "%s: could not apply the answer (%s)"
                      command apply-error)))))))))

(defun szum-transform-cancel ()
  "Abandon the request running in the current buffer.

The answer is ignored if it arrives later.  Interactive, so
`M-x szum-transform-cancel' works for every plugin."
  (interactive)
  (if (not szum-transform--pending)
      (message "szum-transform: no request is running in this buffer")
    (let ((command szum-transform--pending))
      (setq szum-transform--request-id (1+ szum-transform--request-id)
            szum-transform--pending nil)
      (message "%s: request abandoned" command))))

;; Applying a large reply would otherwise be slow: `replace-buffer-contents'
;; refines its diff, which goes quadratic when almost every character changes.
;; Two bounds keep the apply interactive.  A small span still gets the refined
;; diff with its own time and cost limits; above
;; `szum-transform--refined-diff-limit' the refinement buys nothing because the
;; whole span is replaced anyway, so the span is replaced wholesale.  Text and
;; the single undo step stay correct either way.
(defconst szum-transform--replace-max-secs 0.5
  "Hard time limit, in seconds, for the refined diff when applying a reply.

Exceeding it makes `replace-buffer-contents' replace the span wholesale, which
bounds the latency at the cost of a coarser diff.")

(defconst szum-transform--replace-max-costs 10000
  "Comparison-cost limit for the refined diff when applying a reply.

Well below the 1000000 default on purpose: the time limit is only polled
between character comparisons, while scanning diagonals without comparing
characters grows quadratically, so a small cost limit stops the scan sooner.")

(defconst szum-transform--refined-diff-limit 8192
  "Largest span, in characters, applied through the refined diff.

Measured on Emacs 27.1 with a wholly changed span, a refined apply costs about
0.1 s at 4 KB and 0.4 s at 8 KB; at 16 KB it already takes 1.1 s, and once the
timeout fallback is taken there the comparison alone blocks for seconds at
100 KB and more.  Above this limit a wholesale replacement is linear and just
as correct, because almost nothing in the span is reused.  The larger of the
span and the reply is compared against the limit.")

(defconst szum-transform--replace-bounded-p
  (let ((max-args (cdr (func-arity #'replace-buffer-contents))))
    (and (integerp max-args) (>= max-args 3)))
  "Non-nil when `replace-buffer-contents' accepts MAX-SECS and MAX-COSTS.

Emacs 27.1 takes both bounds; feature-detecting them keeps the call correct if
the function is ever loaded on a build that only offers SOURCE.")

(defun szum-transform-replace-span (buffer start end text)
  "Replace START..END in BUFFER with TEXT atomically.

START and END are markers or positions, and TEXT is inserted verbatim.  The
change goes through `atomic-change-group', so a single `undo' restores the
original.  Spans up to `szum-transform--refined-diff-limit' use the refined
diff of `replace-buffer-contents', which maps point through the diff and
preserves point, markers and overlays outside the changed region; inside a
wholly changed span they collapse to its boundary.  A larger span is replaced
wholesale: point ends after TEXT and markers and overlays inside the span
collapse to its boundary.  Signal on a read-only buffer, a dead marker, or a
span that is no longer valid."
  (with-current-buffer buffer
    (when buffer-read-only
      (user-error "szum-transform: buffer is read-only"))
    (save-restriction
      (widen)
      (let ((from (szum-transform--span-position start))
            (to (szum-transform--span-position end)))
        (unless (and from to (<= from to))
          (error "szum-transform: the span is no longer valid"))
        (atomic-change-group
          (if (and szum-transform--replace-bounded-p
                   (< (max (- to from) (length text))
                      szum-transform--refined-diff-limit))
              (with-temp-buffer
                (insert text)
                (let ((replacement (current-buffer)))
                  (with-current-buffer buffer
                    (save-restriction
                      (narrow-to-region from to)
                      (replace-buffer-contents
                       replacement
                       szum-transform--replace-max-secs
                       szum-transform--replace-max-costs)))))
            (delete-region from to)
            (goto-char from)
            (insert text)))))))

(defun szum-transform-replace-spans (buffer edits)
  "Replace several spans in BUFFER atomically.

EDITS is a list of (START END TEXT); START and END are markers or positions.
Edits are applied from the end of the buffer backwards inside one
`atomic-change-group', so markers of earlier spans stay valid.  TEXT is
inserted verbatim.  Signal on a read-only buffer, a dead marker, or a
reversed span."
  (with-current-buffer buffer
    (when buffer-read-only
      (user-error "szum-transform: buffer is read-only"))
    (save-restriction
      (widen)
      (let ((ordered
             (sort (copy-sequence edits)
                   (lambda (a b)
                     (> (or (szum-transform--span-position (nth 0 a)) -1)
                        (or (szum-transform--span-position (nth 0 b)) -1))))))
        (atomic-change-group
          (dolist (edit ordered)
            (let ((start (szum-transform--span-position (nth 0 edit)))
                  (end (szum-transform--span-position (nth 1 edit))))
              (unless (and start end (<= start end))
                (error "szum-transform: a span is no longer valid"))
              (delete-region start end)
              (goto-char start)
              (insert (nth 2 edit)))))))))

(defun szum-transform-normalise (text source)
  "Return TEXT shaped for replacing SOURCE.

Keep SOURCE's exact leading whitespace, form feed and vertical tab included:
the reply's own leading and trailing whitespace is dropped (models often add a
stray newline) and the reply is prefixed with SOURCE's leading whitespace.  Strip one Markdown fence wrapping
the reply unless SOURCE itself starts with a fence, so a region that is a
fenced block keeps the user's own delimiters.  Then give the reply SOURCE's
trailing-newline shape: exactly one newline when SOURCE ends with one, none
otherwise."
  (let* ((leading (if (string-match "\\`[ \t\n\r\f\v]+" source)
                      (match-string 0 source)
                    ""))
         (body (string-trim text "\\`[ \t\n\r\f\v]+" "[ \t\n\r\f\v]+\\'"))
         (body (if (string-match-p "\\`[ \t\n\r\f\v]*\\(```\\|~~~\\)" source)
                   body
                 (szum-llm-strip-fences body)))
         (body (string-trim-right body "[ \t\n\r\f\v]+\\'"))
         (suffix (if (string-suffix-p "\n" source) "\n" "")))
    (concat leading body suffix)))

(defun szum-transform-show-result (command text reason)
  "Show TEXT in the shared result buffer because it was not applied.

REASON is a short phrase shown in the header line.  The buffer is
`*szum-transform result*' for every plugin, and COMMAND names the caller in
the message."
  (let ((buffer (get-buffer-create "*szum-transform result*")))
    (with-current-buffer buffer
      (erase-buffer)
      (insert text)
      (goto-char (point-min))
      (setq-local header-line-format (concat "not applied: " reason)))
    (display-buffer buffer)
    (message "%s: answer not applied (%s); see *szum-transform result*"
             command reason)))

(provide 'szum-transform)
;;; szum-transform.el ends here

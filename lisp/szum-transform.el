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

(defvar szum-transform--next-request-id 0
  "Global monotonic request identifier.

Request ids come from this counter rather than from a per-buffer counter: a
mode change kills buffer-local variables, and a restarted per-buffer counter
could let a late reply from one request land in the next one.")

(defvar-local szum-transform--pending nil
  "Command string of the request in flight in this buffer, or nil.")

(defvar-local szum-transform--request-id 0
  "Identifier of the request in flight in this buffer.")

;; A mode change calls `kill-all-local-variables'; the state of a request in
;; flight has to survive it, or the late reply would be applied at the new
;; mode's positions.
(put 'szum-transform--pending 'permanent-local t)
(put 'szum-transform--request-id 'permanent-local t)

(defun szum-transform--new-request-id ()
  "Return the next request identifier."
  (setq szum-transform--next-request-id (1+ szum-transform--next-request-id)))

(defun szum-transform-region-or-buffer ()
  "Return (BEG END) for the active region, or for the whole buffer.

Uses `use-region-p', so an inactive mark means the whole buffer.  Never
signals; the span is validated by `szum-transform-run'."
  (if (use-region-p)
      (list (region-beginning) (region-end))
    (list (point-min) (point-max))))

(defun szum-transform-span-markers ()
  "Return the target span of the calling command as a cons of markers.

The span is the active region when there is one, else the whole buffer.  An
insertion exactly at either edge lands inside the span: text typed at the
start stays after the start marker, and text typed at the end moves the end
marker past it.  Resolve the span with this function *before* prompting: the
markers then follow the text when the user edits while a prompt is open, so
the request and the replacement always target the same text."
  (let ((span (szum-transform-region-or-buffer)))
    (cons (copy-marker (car span))
          (copy-marker (cadr span) t))))

(defun szum-transform--span-position (position)
  "Return the buffer position of POSITION, or nil when it points nowhere."
  (if (markerp position) (marker-position position) position))

(defun szum-transform--marker (position insertion-type)
  "Return POSITION as a marker, or POSITION when it already is one.

INSERTION-TYPE is used when a new marker is created; a marker that is already
the caller's is used as it is rather than copied, so it keeps following its
text."
  (if (markerp position) position (copy-marker position insertion-type)))

(defun szum-transform-run (beg end task)
  "Transform BEG..END asynchronously according to TASK.

BEG and END are positions, or the cons of markers returned by
`szum-transform-span-markers'.  Markers are used as they are, so a span
captured before a prompt keeps following its text while the user edits.

TASK is a plist with :command (a non-empty string naming the caller), :spec
\(a resolved model spec), :system and :user (the assembled prompts), and
optionally :apply.  When :apply is absent the runner replaces the span with
`szum-transform-normalise' of the reply.  TASK may also carry :source, the
span text the user message was built from; the runner reads the span itself
when it is absent.

Return nil immediately.  Signal `user-error' synchronously, before any
request, when a request is already running in this buffer, when the buffer is
read-only, when the target span is gone, or when the span is blank.  A
missing secret signals synchronously and clears the pending state."
  (let ((command (plist-get task :command)))
    (unless (and (stringp command) (not (string-empty-p command)))
      (user-error "szum-transform: task has no :command"))
    (when szum-transform--pending
      (user-error "%s: a request is already running in this buffer" command))
    (when buffer-read-only
      (user-error "%s: buffer is read-only" command))
    (let* ((start (szum-transform--marker beg nil))
           (end (szum-transform--marker end t))
           (buffer (current-buffer)))
      (unless (and (marker-position start) (marker-position end))
        (user-error "%s: the target span is gone" command))
      (let ((source (buffer-substring-no-properties start end)))
        (when (string-blank-p source)
          (user-error "%s: nothing to rewrite" command))
        (setq szum-transform--request-id (szum-transform--new-request-id)
              szum-transform--pending command)
        (message "%s: asking %s..."
                 command (szum-llm-spec-label (plist-get task :spec)))
        (condition-case err
            (szum-transform--send
             (list :buffer buffer
                   :start start
                   :end end
                   :source (or (plist-get task :source) source)
                   :tick (buffer-chars-modified-tick)
                   :command command
                   :id szum-transform--request-id
                   :apply (plist-get task :apply)
                   :spec (plist-get task :spec)
                   :system (plist-get task :system)
                   :user (plist-get task :user)))
          (error
           (setq szum-transform--pending nil)
           (signal (car err) (cdr err))))
        nil))))

(defun szum-transform--send (context)
  "Send the request described by CONTEXT and route both callbacks."
  (szum-llm-complete
   (plist-get context :spec)
   (plist-get context :system)
   (plist-get context :user)
   (lambda (result) (szum-transform--finish result context))
   (lambda (error-message)
     (szum-transform--error (plist-get context :buffer)
                            (plist-get context :id)
                            (plist-get context :command)
                            error-message))))

(defun szum-transform--error (buffer id command error-message)
  "Handle ERROR-MESSAGE for request ID, named COMMAND, in BUFFER."
  (when (and (buffer-live-p buffer)
             (= id (buffer-local-value 'szum-transform--request-id buffer)))
    (with-current-buffer buffer
      (setq szum-transform--pending nil)))
  (message "%s failed: %s" command error-message))

(defun szum-transform--finish (result context)
  "Apply RESULT for the request described by CONTEXT.

CONTEXT carries the request state built by `szum-transform-run'.  The answer
is applied only when it is acceptable and the buffer's modification tick is
unchanged.  A truncated answer cannot be completed within the budget the route
accepts, so it is shown in the result buffer and never applied; every other
unacceptable outcome is shown too, and a dead buffer or stale request is
silently dropped."
  (let ((buffer (plist-get context :buffer))
        (tick (plist-get context :tick))
        (command (plist-get context :command))
        (id (plist-get context :id)))
    (when (and (buffer-live-p buffer)
               (= id (buffer-local-value 'szum-transform--request-id buffer)))
      (with-current-buffer buffer
        (cond
         ((/= tick (buffer-chars-modified-tick))
          (setq szum-transform--pending nil)
          (message "%s: buffer changed while waiting; result discarded"
                   command))
         ((eq (plist-get result :outcome) :truncated)
          (let ((granted (szum-llm-granted-tokens (plist-get context :spec))))
            (setq szum-transform--pending nil)
            (message "%s: reply truncated at %d tokens; select a smaller region or a model with a larger output ceiling"
                     command granted)
            (szum-transform-show-result
             command
             (szum-transform--result-text result)
             (format "truncated at %d tokens" granted))))
         ((not (szum-llm-acceptable-p result))
          (setq szum-transform--pending nil)
          (szum-transform-show-result
           command
           (szum-transform--result-text result)
           (pcase (plist-get result :outcome)
             (:refused "model refused")
             (:stopped (format "stop reason %s" (plist-get result :stop)))
             (_ "not applied"))))
         (t
          (setq szum-transform--pending nil)
          (szum-transform--apply-result result context)))))))

(defun szum-transform--apply-result (result context)
  "Apply RESULT under CONTEXT, showing the answer when the apply fails.

A non-empty string returned by the apply function is reported in place of
\"done\", so a plugin can report a detail after a successful apply."
  (let ((command (plist-get context :command))
        (apply-function (or (plist-get context :apply)
                            (szum-transform--default-apply context))))
    (condition-case apply-error
        (let ((detail (funcall apply-function (plist-get result :text))))
          (message "%s: %s" command
                   (if (and (stringp detail) (not (string-empty-p detail)))
                       detail
                     "done")))
      (error
       (let ((reason (error-message-string apply-error)))
         (szum-transform-show-result
          command
          (szum-transform--result-text result)
          (format "could not apply: %s" reason))
         (message "%s: could not apply the answer (%s)" command reason))))))

(defun szum-transform--result-text (result)
  "Return the complete reply in RESULT for the result buffer.

The provider's reasoning, when present, precedes the answer separated by a
blank line.  Only the answer is returned when the provider reported no
reasoning, so a reply without it is shown unchanged."
  (let ((reasoning (string-trim (or (plist-get result :reasoning) "")))
        (answer (string-trim (or (plist-get result :text) ""))))
    (cond
     ((string-empty-p reasoning) answer)
     ((string-empty-p answer) reasoning)
     (t (concat reasoning "\n\n" answer)))))

(defun szum-transform--default-apply (context)
  "Return the default apply function for CONTEXT.

It normalises the reply against the captured source and replaces the span.
A reply that normalises to whitespace only (a fenced answer may be empty
inside the fences) signals, so it is shown instead of erasing the user's
text."
  (lambda (text)
    (let ((normalised (szum-transform-normalise
                       text (plist-get context :source))))
      (when (string-blank-p normalised)
        (error "the answer is blank"))
      (szum-transform-replace-span (plist-get context :buffer)
                                   (plist-get context :start)
                                   (plist-get context :end)
                                   normalised))))

(defun szum-transform-cancel ()
  "Abandon the request running in the current buffer.

The answer is ignored if it arrives later.  Interactive, so
`M-x szum-transform-cancel' works for every plugin."
  (interactive)
  (if (not szum-transform--pending)
      (message "szum-transform: no request is running in this buffer")
    (let ((command szum-transform--pending))
      (setq szum-transform--request-id (szum-transform--new-request-id)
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
original.  Spans up to `szum-transform--refined-diff-limit' use
`replace-buffer-contents', which maps point through the diff and preserves
point, markers and overlays outside the changed region; inside a wholly
changed span they collapse to its boundary.  A larger span is replaced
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
inserted verbatim.  Point is left wherever it was.  Signal on a read-only
buffer, a dead marker, or a reversed span."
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
          (save-excursion
            (dolist (edit ordered)
              (let ((start (szum-transform--span-position (nth 0 edit)))
                    (end (szum-transform--span-position (nth 1 edit))))
                (unless (and start end (<= start end))
                  (error "szum-transform: a span is no longer valid"))
                (delete-region start end)
                (goto-char start)
                (insert (nth 2 edit))))))))))

(defun szum-transform--trailing-whitespace (source)
  "Return SOURCE's trailing whitespace shaped for a replacement suffix.

A span that ends in whitespace keeps it.  When the trailing whitespace
contains a newline the suffix is that newline, CRLF included, plus the
indentation after it, so the next line is not glued to the reply, blank lines
are not multiplied and a CRLF file stays CRLF; otherwise it is the trailing
run of spaces, tabs, form feeds and vertical tabs."
  (let ((trail (if (string-match "[ \t\n\r\f\v]+\\'" source)
                   (match-string 0 source)
                 "")))
    (if (string-match "\\(\r?\n\\)\\([ \t\r\f\v]*\\)\\'" trail)
        (concat (match-string 1 trail) (match-string 2 trail))
      trail)))

(defun szum-transform-normalise (text source)
  "Return TEXT shaped for replacing SOURCE.

Keep SOURCE's edge whitespace: the reply's own leading and trailing
whitespace is dropped (models often add a stray newline), the reply is
prefixed with SOURCE's leading whitespace and suffixed with SOURCE's trailing
whitespace shape, see `szum-transform--trailing-whitespace'.  Strip one
Markdown fence wrapping the reply unless SOURCE itself starts with a fence, so
a region that is a fenced block keeps the user's own delimiters."
  (let* ((leading (if (string-match "\\`[ \t\n\r\f\v]+" source)
                      (match-string 0 source)
                    ""))
         (body (string-trim text "\\`[ \t\n\r\f\v]+" "[ \t\n\r\f\v]+\\'"))
         (body (if (string-match-p "\\`[ \t\n\r\f\v]*\\(```\\|~~~\\)" source)
                   body
                 (szum-llm-strip-fences body)))
         (body (string-trim-right body "[ \t\n\r\f\v]+\\'")))
    (concat leading body (szum-transform--trailing-whitespace source))))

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

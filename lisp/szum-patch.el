;;; szum-patch.el --- Apply an edit-block model reply to goal fragments  -*- lexical-binding: t; -*-

;; Author: czarnyszum
;; Version: 0.1.0
;; Package-Requires: ((emacs "27.1") (szum-draft "0.1.0") (szum-pinboard "0.1.0") (szum-transform "0.1.0"))
;; Keywords: tools, convenience
;; URL: https://github.com/czarnyszum/szum-emacs

;;; Commentary:

;; The strict applier for refine, fill and solve replies.  A refine or fill
;; reply answers with edits: each names a goal pin, a verb and a line or line
;; range, and carries the lines to write.  A fill reply may also carry an
;; `impossible' array whose entries name a hole line and the reason it cannot
;; be filled.  The reply is JSON, one object with an `edits' array and
;; optionally an `impossible' array; a line-addressed text form with an
;; `@@ szum end' terminator is still accepted as a fallback.  This file parses
;; either form into the same blocks, plans every block against the send-time
;; snapshot, checks it against the live buffers, and only then applies all of
;; it.  A reply with any violation is refused whole, so a partial or invalid
;; patch never reaches a buffer.
;;
;; Two phases, one guarantee.  Planning reads the reply, the render record from
;; `szum-draft' and the pins' buffers; it edits nothing and therefore cannot
;; half-apply a reply that turns out to be invalid.  Only after every block is
;; proven does application edit buffers, through
;; `szum-transform-replace-spans', one atomic call per buffer, so one `undo'
;; per buffer restores the previous text.  Files are never written: buffers
;; stay modified and unsaved for review.  Afterwards the pins' overlays have
;; moved with the edited text, and the draft is rebuilt when one exists.
;;
;; Line numbers are pin-relative and positional on purpose: the model edits
;; lines of a numbered draft and sends only what changes.  A block whose range
;; leaves the fragment, a context pin, a goal the request does not name, an
;; overlapping range, or a reply without its `@@ szum end` line refuses the
;; whole reply.  The snapshot check proves that the text the offsets were
;; computed against is still the live text.
;;
;; A solve reply uses the same two phases with a different format: one JSON
;; object with a `results' array, one result per numbered target, each result
;; asking for `code', a `decompose' into child `szumSpec' blocks, or a `deny'
;; that keeps the target and appends a `szumDenial' block.  The optional
;; PROTOCOL argument `solve' selects that path; every other value keeps the
;; edit-block and `impossible' behaviour above.

;;; Code:

(require 'seq)
(require 'subr-x)
(require 'szum-holes)
(require 'szum-llm)
(require 'szum-pinboard)
(require 'szum-specs)
(require 'szum-draft)
(require 'szum-transform)

(defgroup szum-patch nil
  "Apply an edit-block model reply to goal fragments."
  :group 'tools
  :prefix "szum-patch-")

(defconst szum-patch--header-regexp
  "\\`@@ szum \\(?:pin +\\)?\\([0-9]+\\) \\(replace\\|insert\\|delete\\) \\([0-9]+\\)\\(?:-\\([0-9]+\\)\\)?[ \t]*\\'"
  "Regexp matching a delta edit header.

Group 1 is the pin id, group 2 the verb, group 3 line A and group 4 line B,
nil when the header gives a single line.  The canonical reply header carries
the `pin' keyword, exactly as the draft header does; the bare form without it
is accepted as a fallback.")

(defconst szum-patch--end-regexp "\\`@@ szum end[ \t]*\\'"
  "Regexp matching the mandatory end line of a delta reply.")

(defconst szum-patch--structural-prefix "@@ szum "
  "Prefix every structural line of a delta reply starts with.")

(defconst szum-patch--gutter-regexp "\\`[ \t]*[0-9]+|"
  "Regexp matching a line that starts with a draft gutter number.")

;;; Parsing

(defun szum-patch--strip-edge-newlines (text)
  "Return TEXT without leading and trailing line terminators.

Only newlines are removed, never spaces or tabs: leading indentation and
trailing spaces on a content line are part of the text.  Blank lines at the end
of a block are dropped by the content rules, not here."
  (let ((text (if (string-match "\\`[\n\r]+" text)
                  (substring text (match-end 0))
                text)))
    (if (string-match "[\n\r]+\\'" text)
        (substring text 0 (match-beginning 0))
      text)))

(defun szum-patch--fence-like-run (line)
  "Return the run of backticks or tildes that starts the fence-like LINE."
  (and (string-match "\\`[ \t]*\\(`+\\|~+\\)" line)
       (match-string 1 line)))

(defun szum-patch--strip-fence (text)
  "Remove one Markdown fence wrapper from TEXT, keeping the body as written.

Return TEXT unchanged when it contains no fence-like line, or the empty string
when a wrapper is present but cannot be identified unambiguously.  The rules
are those of `szum-llm-strip-fences', but that function trims the whole reply;
this one leaves the body's own spaces and tabs untouched and removes only the
wrapper's delimiters."
  (let* ((lines (split-string text "\n"))
         (first (car lines))
         (last (car (last lines)))
         (fence-like (seq-some #'szum-patch--fence-like-run lines)))
    (if (not fence-like)
        text
      (let* ((opening-run (szum-patch--fence-like-run first))
             (closing-run (szum-patch--fence-like-run last))
             (opener (and opening-run (>= (length opening-run) 3)))
             (closer (and opener opening-run closing-run
                          (eq (aref opening-run 0) (aref closing-run 0))
                          (>= (length closing-run) 3)
                          (string-match-p
                           "\\`[ \t\r]*\\'"
                           (substring last (match-end 0))))))
        (if (not (and opener closer))
            ""
          (let ((inner (butlast (cdr lines)))
                (ambiguous nil))
            (dolist (line inner)
              (let ((run (szum-patch--fence-like-run line)))
                (when (and run (< (length run) 3))
                  (setq ambiguous t))))
            (if ambiguous
                ""
              (mapconcat #'identity inner "\n"))))))))

;;; Delta grammar

(defun szum-patch--error-not-header (number line)
  "Signal E2 for LINE at reply line NUMBER, naming the expected shape."
  (error "szum-patch: reply line %d is not an edit header (expected \"@@ szum pin <pin> replace|insert|delete <lines>\"): %S"
         number line))

(defun szum-patch--header (line)
  "Return the header plist of LINE, or nil when LINE is not an edit header."
  (when (string-match szum-patch--header-regexp line)
    (list :pin (string-to-number (match-string 1 line))
          :verb (intern (match-string 2 line))
          :from (string-to-number (match-string 3 line))
          :to (let ((to (match-string 4 line)))
                (and to (string-to-number to))))))

(defun szum-patch--end-line-p (line)
  "Return non-nil when LINE is the mandatory end line."
  (string-match-p szum-patch--end-regexp line))

(defun szum-patch--open-block (header line)
  "Return a new delta block opened by HEADER at reply line LINE."
  (list :pin (plist-get header :pin)
        :verb (plist-get header :verb)
        :from (plist-get header :from)
        :to (plist-get header :to)
        :content nil
        :line line))

(defun szum-patch--finish-block (block &optional keep-trailing-blank)
  "Validate BLOCK and return it with its content in reply order.

Blank lines at the end of the content separate it from the next header and are
dropped before validation; blank lines inside the content are kept.  A delete
carrying only blank lines is therefore empty content and is accepted.  With
KEEP-TRAILING-BLANK non-nil the trailing blank lines are content, as they are
in a JSON reply where the array, not a following header, delimits the block."
  (let ((content (nreverse (plist-get block :content)))
        (verb (plist-get block :verb))
        (from (plist-get block :from))
        (to (plist-get block :to))
        (line (plist-get block :line)))
    (when (and (eq verb 'insert) to)
      (error "szum-patch: the insert at reply line %d carries the range %d-%d; insert takes one line number"
             line from to))
    (when (and to (< to from))
      (error "szum-patch: the range %d-%d at reply line %d ends before it starts"
             from to line))
    (unless keep-trailing-blank
      (while (and content (string-blank-p (car (last content))))
        (setq content (butlast content))))
    (when (and (eq verb 'delete) content)
      (error "szum-patch: the delete at reply line %d carries content lines; delete takes none"
             line))
    (when (and (memq verb '(replace insert)) (null content))
      (error "szum-patch: the %s at reply line %d has no content lines; write \"delete\" to remove lines"
             verb line))
    (list :pin (plist-get block :pin)
          :verb verb
          :from from
          :to (if (eq verb 'insert) nil (or to from))
          :content content
          :line line)))

;;; JSON replies

(defconst szum-patch--json-structural-regexp "^@@ szum "
  "Regexp matching a text edit header at the start of a line.
A text content line follows its header, so the first match also tells a text
reply from a JSON reply preceded by prose.")

(defun szum-patch--json-reply-p (text)
  "Return non-nil when TEXT should be parsed as a JSON reply.

TEXT is JSON when its first `{' lies before the first text edit header, so
prose may precede the object as it may precede a text header.  A `{' in the
body of a text reply follows a header, so it never makes the reply JSON."
  (let ((brace (string-match "{" text))
        (structural (string-match szum-patch--json-structural-regexp text)))
    (and brace
         (or (null structural) (< brace structural)))))

(defun szum-patch--json-error (format-string &rest args)
  "Signal a malformed JSON reply described by FORMAT-STRING and ARGS."
  (error "szum-patch: %s" (apply #'format format-string args)))

(defun szum-patch--json-content (edit number)
  "Return EDIT's content lines in order, or signal on a bad value.

NUMBER is the edit's 1-based position for messages.  The canonical `lines' is
an array of one string per line; an empty string is a blank line and is kept
wherever it stands.  A single `content' string is accepted as grace, since
some models emit it despite the grammar, and is split on newlines."
  (let ((lines (alist-get 'lines edit))
        (content (alist-get 'content edit)))
    (cond
     (lines
      (unless (and (listp lines) (seq-every-p #'stringp lines))
        (szum-patch--json-error
         "edit %d: \"lines\" must be an array of strings" number))
      (let ((index 0))
        (dolist (line lines)
          (setq index (1+ index))
          (when (string-match-p "[\n\r]" line)
            (szum-patch--json-error
             "edit %d: \"lines\" entry %d contains a newline; write one string per line"
             number index))))
      lines)
     ((stringp content)
      (let ((content (replace-regexp-in-string "\r\n" "\n" content)))
        (when (string-suffix-p "\n" content)
          (setq content (substring content 0 -1)))
        (unless (string-empty-p content)
          (split-string content "\n"))))
     (content
      (szum-patch--json-error
       "edit %d: \"lines\" must be an array of strings" number))
     (t nil))))

(defun szum-patch--json-edit-block (edit number)
  "Return EDIT, the NUMBERth JSON edit, as a delta block, or signal.

The block carries the same keys a text block does, so planning and application
never see which form produced it.  Range and content validation is the shared
`szum-patch--finish-block' checks, with its text-only trailing-blank trim off:
a JSON array delimits its lines, so a trailing empty string is a real line."
  (unless (and (listp edit) (consp (car edit)))
    (szum-patch--json-error "edit %d is not a JSON object" number))
  (let ((pin (alist-get 'pin edit))
        (verb (alist-get 'verb edit))
        (from (alist-get 'from edit))
        (to (alist-get 'to edit)))
    (unless (integerp pin)
      (szum-patch--json-error "edit %d has no integer \"pin\"" number))
    (unless (member verb '("replace" "insert" "delete"))
      (szum-patch--json-error
       "edit %d: \"verb\" must be replace, insert or delete, not %S"
       number verb))
    (unless (integerp from)
      (szum-patch--json-error "edit %d has no integer \"from\"" number))
    (unless (or (null to) (integerp to))
      (szum-patch--json-error
       "edit %d: \"to\" must be an integer or omitted" number))
    ;; The parser collects content in reverse; `szum-patch--finish-block'
    ;; reverses it back into reply order.
    (szum-patch--finish-block
     (list :pin pin
           :verb (intern verb)
           :from from
           :to to
           :content (reverse (szum-patch--json-content edit number))
           :line number)
     t)))

(defun szum-patch--json-impossible-entry (entry number)
  "Return ENTRY, the NUMBERth JSON impossible entry, as a plist, or signal.

An impossible entry is an object with integer \"pin\" and \"line\" and a
non-empty string \"reason\"."
  (unless (and (listp entry) (consp (car entry)))
    (szum-patch--json-error "impossible entry %d is not a JSON object" number))
  (let ((pin (alist-get 'pin entry))
        (line (alist-get 'line entry))
        (reason (alist-get 'reason entry)))
    (unless (integerp pin)
      (szum-patch--json-error
       "impossible entry %d has no integer \"pin\"" number))
    (unless (integerp line)
      (szum-patch--json-error
       "impossible entry %d has no integer \"line\"" number))
    (unless (and (stringp reason)
                 (not (string-empty-p (string-trim reason))))
      (szum-patch--json-error
       "impossible entry %d has no non-empty string \"reason\"" number))
    (list :pin pin
          :line line
          :reason (string-trim reason)
          :number number)))

(defun szum-patch--json-object-end (text start)
  "Return the position just past the JSON object or array beginning at START.
Return nil when it is not closed.  Braces and brackets inside a JSON string do
not count, so framing by the matching bracket never cuts a string short."
  (let ((position start)
        (depth 0)
        (size (length text))
        (escape nil)
        (in-string nil)
        (end nil))
    (while (and (< position size) (null end))
      (let ((char (aref text position)))
        (cond
         (escape (setq escape nil))
         ((and in-string (eq char ?\\))
          (setq escape t))
         ((eq char ?\")
          (setq in-string (not in-string)))
         (in-string nil)
         ((or (eq char ?{) (eq char ?\[))
          (setq depth (1+ depth)))
         ((or (eq char ?}) (eq char ?\]))
          (setq depth (1- depth))
          (when (zerop depth)
            (setq end (1+ position))))))
      (setq position (1+ position)))
    end))

(defun szum-patch--parse-json (text)
  "Return (:edits BLOCKS :impossible ENTRIES) for TEXT, a JSON reply, or signal.

TEXT still carries any prose around the object and any Markdown fence, so
parsing starts at its first `{'; prose after the object is ignored, exactly as
the text path tolerates prose after its end line.  JSON is self-delimiting:
there is no `@@ szum end' to require, and an object that is not closed is
refused as truncated before the reader sees it."
  (let* ((start (string-match "{" text))
         (end (or (szum-patch--json-object-end text start)
                  (error "szum-patch: the reply is JSON but does not parse: %s"
                         "the object is not closed (the reply is truncated)")))
         (value (condition-case err
                    (szum-llm-parse-json-strict (substring text start end))
                  (error
                   (error "szum-patch: the reply is JSON but does not parse: %s"
                          (error-message-string err))))))
    (unless (and (listp value) (consp value)
                 (symbolp (car (car value))))
      (if (null value)
          (error "szum-patch: the reply contains no edit blocks or impossible entries")
        (szum-patch--json-error
         "the reply must be an object with an \"edits\" or \"impossible\" array")))
    (let ((edits (alist-get 'edits value))
          (impossible (alist-get 'impossible value)))
      (when (and edits (not (listp edits)))
        (szum-patch--json-error "the \"edits\" value must be an array"))
      (when (and impossible (not (listp impossible)))
        (szum-patch--json-error "the \"impossible\" value must be an array"))
      (let ((number 0)
            blocks)
        (dolist (edit edits)
          (setq number (1+ number))
          (push (szum-patch--json-edit-block edit number) blocks))
        (setq blocks (nreverse blocks))
        (let ((number 0))
          (dolist (block blocks)
            (setq number (1+ number))
            (plist-put block :number number)))
        (let ((number 0)
              entries)
          (dolist (entry impossible)
            (setq number (1+ number))
            (push (szum-patch--json-impossible-entry entry number) entries))
          (unless (or blocks entries)
            (error "szum-patch: the reply contains no edit blocks or impossible entries"))
          (list :edits blocks :impossible (nreverse entries)))))))

;;; Parsing

(defun szum-patch--parse-text (text)
  "Return (:edits BLOCKS :impossible nil) for TEXT, a line-addressed reply.
TEXT has been CRLF-normalised, unwrapped from one optional Markdown fence and
stripped of edge newlines.  Prose before the first header and after the end
line is tolerated.  Every block must close at the mandatory \"@@ szum end\"
line, and a structural line that is neither a header nor the end line refuses
the reply."
  (let ((lines (split-string text "\n")))
    (let ((blocks nil)
          (current nil)
          (state 'before)
          (ended nil)
          (line-number 0))
      (dolist (line lines)
        (setq line-number (1+ line-number))
        (cond
         (ended
          (cond
           ((szum-patch--header line)
            (error "szum-patch: reply line %d is an edit header after \"@@ szum end\""
                   line-number))
           ((szum-patch--end-line-p line) nil)
           ((string-prefix-p szum-patch--structural-prefix line)
            (szum-patch--error-not-header line-number line))))
         ((eq state 'before)
          (let ((header (szum-patch--header line)))
            (cond
             (header
              (setq current (szum-patch--open-block header line-number)
                    state 'block))
             ((szum-patch--end-line-p line)
              (setq ended t))
             ((string-prefix-p szum-patch--structural-prefix line)
              (szum-patch--error-not-header line-number line)))))
         (t
          (let ((header (szum-patch--header line)))
            (cond
             (header
              (push (szum-patch--finish-block current) blocks)
              (setq current (szum-patch--open-block header line-number)))
             ((szum-patch--end-line-p line)
              (push (szum-patch--finish-block current) blocks)
              (setq current nil
                    state 'ended
                    ended t))
             ((string-prefix-p szum-patch--structural-prefix line)
              (szum-patch--error-not-header line-number line))
             (t
              (plist-put current :content
                         (cons line (plist-get current :content)))))))))
      (unless ended
        (error "szum-patch: the reply does not end with the line \"@@ szum end\""))
      (setq blocks (nreverse blocks))
      (when (null blocks)
        (error "szum-patch: the reply contains no edit blocks"))
      (let ((number 0))
        (dolist (block blocks)
          (setq number (1+ number))
          (plist-put block :number number)))
      (list :edits blocks :impossible nil))))

(defun szum-patch--parse (reply)
  "Return (:edits BLOCKS :impossible ENTRIES) for REPLY, or signal.

REPLY is normalised from CRLF, unwrapped from one optional Markdown fence and
stripped of edge newlines only; spaces inside a content line stay.  A
fence-first reply whose fence cannot be unwrapped, such as one with trailing
prose, falls back to extraction from the original reply.  A reply
whose first `{' comes before its first text edit header is JSON and is read by
`szum-patch--parse-json'; a reply that starts with `{' and does not parse is
refused with that parse error.  When prose comes first, a valid text reply is
still the fallback.  Both paths return the same structure, so planning and
application cannot tell them apart.  The text fallback carries no impossible
entries: only the JSON reply can report a hole impossible."
  (let* ((trimmed (szum-patch--strip-edge-newlines
                   (replace-regexp-in-string "\r\n" "\n" (or reply ""))))
         ;; Only a reply whose first line is a fence can be a whole-reply
         ;; wrapper.  A fence later, inside a block, is code the block check
         ;; must handle; `szum-patch--strip-fence' would call it ambiguous.
         (first (car (split-string trimmed "\n")))
         (stripped (if (and first (szum-patch--fence-like-run first))
                       (szum-patch--strip-fence trimmed)
                     trimmed))
         ;; A fence-first reply with trailing prose is not a whole-reply
         ;; wrapper, but an object or text fallback can still follow it.
         (text (if (and (string-empty-p stripped)
                        (not (string-empty-p trimmed)))
                   trimmed
                 stripped))
         (text (szum-patch--strip-edge-newlines text)))
    (when (string-empty-p text)
      (error "szum-patch: the reply is empty or its Markdown fence is ambiguous"))
    (if (not (szum-patch--json-reply-p text))
        (szum-patch--parse-text text)
      (condition-case json-error
          (szum-patch--parse-json text)
        (error
         ;; A reply that starts with `{' is JSON for better or worse; its
         ;; parse error is the one to report.  When prose came first, a valid
         ;; text reply is still the fallback, so prose containing a brace does
         ;; not hide a text protocol behind it.
         (if (string-prefix-p "{" (string-trim-left text))
             (signal (car json-error) (cdr json-error))
           (condition-case nil
               (szum-patch--parse-text text)
             (error (signal (car json-error) (cdr json-error))))))))))

(defun szum-patch--gutter-number (line)
  "Return the line number at the start of LINE's draft gutter, or nil."
  (when (string-match szum-patch--gutter-regexp line)
    (let ((digits (substring line 0 (1- (match-end 0)))))
      (string-to-number (replace-regexp-in-string "[ \t]" "" digits)))))

(defun szum-patch--gutter-echo-p (block &optional last-start)
  "Non-nil when BLOCK's content repeats the draft's line numbers.
Without LAST-START the first number must be BLOCK's `from' line (or `from'
plus one for insert).  With LAST-START it may be any integer from `from'
through LAST-START."
  (let* ((lines (seq-filter (lambda (line) (not (string-blank-p line)))
                            (plist-get block :content)))
         (numbers (mapcar #'szum-patch--gutter-number lines))
         (from (plist-get block :from))
         (limit (or last-start
                    (if (eq (plist-get block :verb) 'insert)
                        (1+ from)
                      from))))
    (and lines
         (not (memq nil numbers))
         (cl-every #'numberp numbers)
         (cl-loop for (a b) on numbers
                  while b always (= b (1+ a)))
         (>= (car numbers) from)
         (<= (car numbers) limit))))

;;; Fragment text and matching

(defun szum-patch--lines (text)
  "Return a vector describing the lines of TEXT.

Each element is a plist (:start :content :term).  :start is the 0-based offset
of the line in TEXT, :content the line without its terminator, and :term the
terminator, either \"\\n\", \"\\r\\n\", or \"\" for a last line without one."
  (let ((length (length text))
        (position 0)
        (lines nil))
    (while (< position length)
      (let ((newline (string-match "\n" text position)))
        (if (null newline)
            (progn
              (push (list :start position
                          :content (substring text position)
                          :term "")
                    lines)
              (setq position length))
          (let* ((crlf (and (> newline position)
                            (eq (aref text (1- newline)) ?\r)))
                 (content-end (if crlf (1- newline) newline)))
            (push (list :start position
                        :content (substring text position content-end)
                        :term (if crlf "\r\n" "\n"))
                  lines)
            (setq position (1+ newline))))))
    (vconcat (nreverse lines))))

(defun szum-patch--run-terminator (lines start count)
  "Return the terminator of the run of LINES at START covering COUNT lines.

The result is (TERM . ENDS-WITH-TERMINATOR): TERM is the terminator the
replacement lines are joined with, while ENDS-WITH-TERMINATOR says whether the
run's last line itself ends with a terminator.  A run that uses CRLF anywhere
keeps CRLF; a run whose last line has no terminator must not gain one."
  (let ((crlf nil)
        (ends nil))
    (dotimes (offset count)
      (let ((term (plist-get (aref lines (+ start offset)) :term)))
        (when (string= term "\r\n")
          (setq crlf t))
        (setq ends (not (string-empty-p term)))))
    (cons (if crlf "\r\n" "\n") ends)))

(defun szum-patch--fragment-terminator (text)
  "Return the line terminator TEXT uses: \"\\r\\n\" or \"\\n\"."
  (if (string-match "\r\n" text) "\r\n" "\n"))

;;; Application

(defun szum-patch--edit-before-p (a b)
  "Return non-nil when edit A must be applied before edit B.

Edits are applied from the end of the buffer backwards, so a higher start
comes first.  At the same start a replacement must run before an empty
boundary insertion, or the insertion would be deleted with the old span; and
at the same start and span a later edit runs first, which leaves the earlier
edit's lines in front."
  (let ((a-start (nth 0 a))
        (b-start (nth 0 b)))
    (cond
     ((> a-start b-start) t)
     ((< a-start b-start) nil)
     (t
      (let ((a-length (- (nth 1 a) (nth 0 a)))
            (b-length (- (nth 1 b) (nth 0 b))))
        (cond
         ((> a-length b-length) t)
         ((< a-length b-length) nil)
         (t (> (nth 3 a) (nth 3 b)))))))))

(defun szum-patch--collect-edits (plans)
  "Group the buffer edits of PLANS by buffer.

Return a list of (BUFFER . EDITS), EDITS being (START END TEXT NUMBER) in the
order `szum-transform-replace-spans' must receive, where NUMBER is the reply
block number or solve target number and breaks ties between equal spans.  A
plan with no edits
contributes nothing."
  (let (groups)
    (dolist (plan plans)
      (when (plist-get plan :edits)
        (let* ((buffer (plist-get plan :buffer))
               (cell (assq buffer groups)))
          (unless cell
            (setq cell (cons buffer nil))
            (push cell groups))
          (dolist (edit (plist-get plan :edits))
            (setcdr cell
                    (cons (list (plist-get edit :start-pos)
                                (plist-get edit :end-pos)
                                (plist-get edit :replacement)
                                (plist-get (plist-get edit :block) :number))
                          (cdr cell)))))))
    (mapcar (lambda (cell)
              (cons (car cell)
                    (sort (cdr cell) #'szum-patch--edit-before-p)))
            (nreverse groups))))

(defun szum-patch--check-writable (groups)
  "Signal when a buffer in GROUPS cannot be edited.

Every target buffer is checked before the first edit so that a read-only
buffer refuses the whole reply instead of leaving an earlier buffer changed."
  (dolist (group groups)
    (let ((buffer (car group)))
      (unless (buffer-live-p buffer)
        (error "szum-patch: a target buffer was killed before the reply could be applied"))
      (when (with-current-buffer buffer buffer-read-only)
        (error "szum-patch: buffer %s is read-only; the reply is refused"
               (buffer-name buffer))))))

(defun szum-patch--draft-buffer ()
  "Return the draft buffer that holds a render, or nil when there is none.

The buffer is found through the render it stores, not through its name, so
this file does not duplicate `szum-draft' internals."
  (seq-find
   (lambda (buffer)
     (and (buffer-live-p buffer)
          (buffer-local-value 'szum-draft--render buffer)))
   (buffer-list)))

(defun szum-patch--refresh-draft ()
  "Rebuild the draft buffer from the live pins, when one exists.

The draft is generated, never edited by hand, so it is re-rendered after an
apply.  The pins moved with the text themselves."
  (let ((draft (szum-patch--draft-buffer)))
    (when draft
      (with-current-buffer draft
        (szum-draft-install (szum-draft-build))))))

;;; Delta planning and application

(defun szum-patch--draft-fragment (render id)
  "Return the render fragment of RENDER naming pin ID, or nil."
  (seq-find (lambda (fragment)
              (equal (plist-get fragment :pin) id))
            (szum-draft-render-fragments render)))

(defun szum-patch--hole-lines (text buffer)
  "Return the 1-based lines of TEXT that hold a hole in BUFFER's mode."
  (szum-hole-lines text (szum-hole-tokens-for buffer)))

(defun szum-patch--block-content (block text)
  "Return BLOCK's content, unwrapped from an unambiguous Markdown fence.
TEXT is the pin's snapshot; a fence in the pin means the content's fence is
part of the code and is kept.  Signal E16 when a wrapper is present but cannot
be removed unambiguously."
  (let ((content (plist-get block :content)))
    (if (and content
             (szum-patch--fence-like-run (car content))
             (szum-patch--fence-like-run (car (last content)))
             (not (seq-some #'szum-patch--fence-like-run
                            (split-string text "\n"))))
        (let ((unwrapped (szum-patch--strip-fence
                          (mapconcat #'identity content "\n"))))
          (if (string-empty-p unwrapped)
              (error "szum-patch: the content at reply line %d is wrapped in a Markdown fence that cannot be removed unambiguously"
                     (plist-get block :line))
            (split-string unwrapped "\n")))
      content)))

(defun szum-patch--block-span (block lines text position)
  "Return (START . END) absolute buffer positions for BLOCK.
LINES is the line table of the pin snapshot TEXT, and POSITION is the buffer
position where TEXT starts."
  (let* ((verb (plist-get block :verb))
         (from (plist-get block :from))
         (to (plist-get block :to))
         (n (length lines)))
    (if (eq verb 'insert)
        (cond
         ((zerop from)
          (cons position position))
         ((= from n)
          (cons (+ position (length text))
                (+ position (length text))))
         (t
          (let ((offset (plist-get (aref lines from) :start)))
            (cons (+ position offset)
                  (+ position offset)))))
      ;; LINES has indices 0..n-1.  A range ending on line n has no following
      ;; line to start at, so its span runs to the end of the fragment text.
      (let* ((first (1- from))
             (last (or to from))
             (end (if (< last n)
                      (plist-get (aref lines last) :start)
                    (length text))))
        (cons (+ position (plist-get (aref lines first) :start))
              (+ position end))))))

(defun szum-patch--block-replacement (block lines text buffer position)
  "Return the inserted text for BLOCK.
LINES is the line table of the pin snapshot TEXT, BUFFER holds it, and
POSITION is the buffer position where TEXT starts."
  (let* ((verb (plist-get block :verb))
         (from (plist-get block :from))
         (to (plist-get block :to))
         (content (plist-get block :content))
         (term (szum-patch--fragment-terminator text))
         (n (length lines))
         (joined (mapconcat #'identity content term)))
    (pcase verb
      ('delete "")
      ('replace
       (let* ((first (1- from))
              (count (1+ (- to from)))
              (run (szum-patch--run-terminator lines first count))
              (joined (mapconcat #'identity content (car run))))
         (if (cdr run)
             (concat joined (car run))
           joined)))
      ('insert
       (cond
        ((zerop from)
         (concat (if (with-current-buffer buffer
                       (save-restriction
                         (widen)
                         (and (> position (point-min))
                              (not (eq (char-before position) ?\n)))))
                     term
                   "")
                 joined term))
        ((= from n)
         (if (or (zerop n)
                 (string-empty-p (plist-get (aref lines (1- n)) :term)))
             (concat term joined)
           (concat joined term)))
        (t
         (concat joined term)))))))

(defun szum-patch--block-range (block)
  "Return BLOCK's line range as the string an error message displays."
  (let ((from (plist-get block :from))
        (to (plist-get block :to)))
    (if to (format "%d-%d" from to) (format "%d" from))))

(defun szum-patch--insert-inside-p (point from to)
  "Non-nil when POINT, the line an insert follows, lies inside FROM..TO."
  (and (>= point from) (< point to)))

(defun szum-patch--blocks-conflict-p (a b)
  "Non-nil when delta blocks A and B cannot both apply to one pin."
  (let ((a-insert (eq (plist-get a :verb) 'insert))
        (b-insert (eq (plist-get b :verb) 'insert))
        (a-from (plist-get a :from))
        (b-from (plist-get b :from))
        (a-to (or (plist-get a :to) (plist-get a :from)))
        (b-to (or (plist-get b :to) (plist-get b :from))))
    (cond
     ((and a-insert b-insert)
      (= a-from b-from))
     (a-insert
      (szum-patch--insert-inside-p a-from b-from b-to))
     (b-insert
      (szum-patch--insert-inside-p b-from a-from a-to))
     (t
      (and (<= a-from b-to)
           (<= b-from a-to))))))

(defun szum-patch--plan-blocks (blocks render targets)
  "Return the buffer plans for delta BLOCKS applied to RENDER.

RENDER is the draft render the request was built from, and TARGETS is the
named goal id list, or nil to accept any goal.  Signal E10-E17 and E22;
each returned plan carries one pin's edits as (START END TEXT NUMBER), in the
original coordinate space, for `szum-transform-replace-spans'."
  (let ((by-pin nil))
    (dolist (block blocks)
      (let* ((id (plist-get block :pin))
             (line (plist-get block :line))
             (fragment (szum-patch--draft-fragment render id)))
        (unless fragment
          (error "szum-patch: reply line %d names pin %d, which this request did not render"
                 line id))
        (let ((kind (plist-get fragment :kind)))
          (when (eq kind 'context)
            (error "szum-patch: reply line %d edits pin %d (%s), which is context and read-only"
                   line id kind)))
        (when (and targets (not (memql id targets)))
          (error "szum-patch: reply line %d edits goal %d, which the request does not name"
                 line id))
        (unless (buffer-live-p (plist-get fragment :buffer))
          (error "szum-patch: a target buffer was killed before the reply could be applied"))
        (let* ((text (plist-get fragment :text))
               (lines (szum-patch--lines text))
               (n (length lines))
               (from (plist-get block :from))
               (to (plist-get block :to))
               (verb (plist-get block :verb)))
          (when (or (< from (if (eq verb 'insert) 0 1))
                    (> from n)
                    (and to (> to n)))
            (error "szum-patch: reply line %d addresses line %s of pin %d (%s), which has %d lines"
                   line (szum-patch--block-range block) id
                   (plist-get fragment :kind) n))
          (plist-put block :content
                     (szum-patch--block-content block text))
          (when (szum-patch--gutter-echo-p block)
            (error "szum-patch: the content at reply line %d repeats the draft's line numbers; write the text without them"
                   line))
          (let ((cell (assq id by-pin)))
            (unless cell
              (setq cell (list id))
              (push cell by-pin))
            (push block (cdr cell))))))
    (let (plans)
      (dolist (cell (nreverse by-pin))
        (let* ((id (car cell))
               (pin (szum-pinboard-find id)))
          (unless pin
            (error "szum-patch: reply line %d names pin %d, which this request did not render"
                   (plist-get (car (cdr cell)) :line) id))
          (let* ((fragment (szum-patch--draft-fragment render id))
                 (text (plist-get fragment :text))
                 (lines (szum-patch--lines text))
                 (buffer (szum-pin-buffer pin))
                 (position (szum-pin-start pin))
                 (blocks (nreverse (cdr cell))))
            (let ((seen nil))
              (dolist (block blocks)
                (dolist (other seen)
                  (when (szum-patch--blocks-conflict-p block other)
                    (if (and (eq (plist-get block :verb) 'insert)
                             (eq (plist-get other :verb) 'insert))
                        (error "szum-patch: reply line %d and reply line %d both insert after line %d of pin %d"
                               (plist-get other :line)
                               (plist-get block :line)
                               (plist-get block :from)
                               id)
                      (error "szum-patch: reply line %d overlaps the edit at reply line %d for pin %d"
                             (plist-get block :line)
                             (plist-get other :line)
                             id))))
                (push block seen)))
            (when (plist-get fragment :slots)
              (let ((recorded (plist-get fragment :slots)))
                (dolist (block blocks)
                  (unless (and (eq (plist-get block :verb) 'replace)
                               (= (plist-get block :from)
                                  (plist-get block :to))
                               (memql (plist-get block :from) recorded))
                    (error "szum-patch: reply line %d edits line %d of pin %d (%s), which has no hole; a fill replaces hole lines only"
                           (plist-get block :line)
                           (plist-get block :from)
                           id
                           (plist-get fragment :kind))))))
            (let (edits)
              (dolist (block blocks)
                (let* ((span (szum-patch--block-span
                              block lines text position))
                       (replacement (szum-patch--block-replacement
                                     block lines text buffer position)))
                  (push (list :start-pos (car span)
                              :end-pos (cdr span)
                              :replacement replacement
                              :block block)
                        edits)))
              (push (list :id id
                          :pin pin
                          :fragment fragment
                          :buffer buffer
                          :position position
                          :edits (nreverse edits))
                    plans)))))
      (nreverse plans))))

(defun szum-patch--check-slots (plans)
  "Signal E23 when a planned fill pin's hole lines differ from its render."
  (dolist (plan plans)
    (let ((fragment (plist-get plan :fragment)))
      (when (plist-get fragment :slots)
        (let ((recomputed (szum-patch--hole-lines
                           (or (szum-pin-text (plist-get plan :pin)) "")
                           (plist-get plan :buffer)))
              (recorded (plist-get fragment :slots)))
          (unless (equal recomputed recorded)
            (error "szum-patch: the holes of pin %d (%s) %s changed after the request was sent; the reply is stale"
                   (plist-get plan :id)
                   (plist-get fragment :kind)
                   (plist-get fragment :location))))))))

(defun szum-patch--plan-impossible (entries blocks render targets plans)
  "Return PLANS extended with a plan for each pin ENTRIES reports impossible.

ENTRIES is the parsed \"impossible\" array, BLOCKS the parsed edits, RENDER and
TARGETS are as for `szum-patch--plan-blocks'.  Each entry must name a listed
hole line of a named fill goal, and one line may not be both edited and
reported impossible.  Signal on the first violation."
  (let ((seen nil)
        (known (mapcar (lambda (plan) (plist-get plan :id)) plans))
        (added nil))
    (dolist (entry entries)
      (let* ((id (plist-get entry :pin))
             (line (plist-get entry :line))
             (number (plist-get entry :number))
             (fragment (szum-patch--draft-fragment render id)))
        (unless fragment
          (error "szum-patch: impossible entry %d names pin %d, which this request did not render"
                 number id))
        (when (eq (plist-get fragment :kind) 'context)
          (error "szum-patch: impossible entry %d names pin %d (%s), which is context and read-only"
                 number id (plist-get fragment :kind)))
        (when (and targets (not (memql id targets)))
          (error "szum-patch: impossible entry %d names pin %d, which the request does not name"
                 number id))
        (unless (plist-get fragment :slots)
          (error "szum-patch: impossible entry %d names pin %d, but this request is not a fill"
                 number id))
        (unless (memql line (plist-get fragment :slots))
          (error "szum-patch: impossible entry %d names pin %d line %d, which is not a hole line of this fill request"
                 number id line))
        (dolist (block blocks)
          (when (and (= id (plist-get block :pin))
                     (eq (plist-get block :verb) 'replace)
                     (= line (plist-get block :from))
                     (= line (or (plist-get block :to)
                                 (plist-get block :from))))
            (error "szum-patch: impossible entry %d declares pin %d line %d impossible, but the reply also edits that line"
                   number id line)))
        (let ((key (cons id line)))
          (when (member key seen)
            (error "szum-patch: impossible entry %d repeats pin %d line %d"
                   number id line))
          (push key seen))
        (unless (memql id known)
          (let ((pin (szum-pinboard-find id)))
            (unless pin
              (error "szum-patch: impossible entry %d names pin %d, which is no longer on the pinboard"
                     number id))
            (unless (buffer-live-p (szum-pin-buffer pin))
              (error "szum-patch: a target buffer was killed before the reply could be applied"))
            (push id known)
            (push (list :id id
                        :pin pin
                        :fragment fragment
                        :buffer (szum-pin-buffer pin)
                        :position (szum-pin-start pin)
                        :edits nil)
                  added)))))
    (append plans (nreverse added))))

(defun szum-patch--check-snapshots (plans)
  "Signal E18 when a planned pin's live text differs from its snapshot."
  (dolist (plan plans)
    (let* ((fragment (plist-get plan :fragment))
           (pin (plist-get plan :pin))
           (live (and pin (szum-pin-buffer pin) (szum-pin-text pin))))
      (unless (and live
                   (string= (plist-get fragment :text) live))
        (error "szum-patch: pin %d (%s) %s changed after the request was sent; the reply is stale"
               (plist-get plan :id)
               (plist-get fragment :kind)
               (plist-get fragment :location))))))

(defun szum-patch--check-neighbours (plans)
  "Signal E19 when a planned pin's overlay conflicts with another pin."
  (dolist (plan plans)
    (let* ((pin (plist-get plan :pin))
           (fragment (plist-get plan :fragment))
           (other (szum-pinboard-neighbour pin)))
      (when other
        (error "szum-patch: pin %d (%s) %s overlaps or touches pin %d; leave a character between pins"
               (plist-get plan :id)
               (plist-get fragment :kind)
               (szum-pinboard-location pin)
               (szum-pin-id other))))))

(defun szum-patch--remaining-holes (lines)
  "Return \"line 3 still holds a hole\" or \"lines 3, 9 still hold holes\" for LINES."
  (if (= 1 (length lines))
      (format "line %d still holds a hole" (car lines))
    (format "lines %s still hold holes"
            (mapconcat #'number-to-string lines ", "))))

(defun szum-patch--report-fill-remainder (plans impossible)
  "Return the post-apply fill report for PLANS and IMPOSSIBLE, or nil.

Each fill plan whose pin still holds a hole contributes one clause; clauses for
several pins are joined by \"; \".  Each IMPOSSIBLE entry adds its reason to its
pin's clause, and a pin with only an impossible entry still contributes one.
The caller reports the result after the runner's completion message, so it is
not overwritten by \"done\"."
  (let (clauses)
    (dolist (plan (sort (copy-sequence plans)
                        (lambda (a b) (< (plist-get a :id) (plist-get b :id))))
                 (when clauses (mapconcat #'identity (nreverse clauses) "; ")))
      (let* ((fragment (plist-get plan :fragment))
             (pin (plist-get plan :pin))
             (id (plist-get plan :id))
             (entries (sort (cl-remove-if-not
                             (lambda (entry)
                               (= (plist-get entry :pin) id))
                             impossible)
                            (lambda (a b)
                              (< (plist-get a :line)
                                 (plist-get b :line))))))
        (when (and (plist-get fragment :slots)
                   pin
                   (szum-pin-buffer pin))
          (let* ((total (length (plist-get fragment :slots)))
                 (remaining (szum-patch--hole-lines
                             (or (szum-pin-text pin) "")
                             (szum-pin-buffer pin)))
                 (filled (max 0 (- total (length remaining))))
                 (location (or (szum-pinboard-location pin)
                               (plist-get fragment :location)))
                 (reasons (when entries
                            (mapconcat
                             (lambda (entry)
                               (format "line %d: %s"
                                       (plist-get entry :line)
                                       (plist-get entry :reason)))
                             entries "; ")))
                 (clause
                  (cond
                   ((and remaining reasons)
                    (format "%d of %d hole lines filled in pin %d (%s) %s; %s; model reports impossible: %s"
                            filled total id (plist-get fragment :kind)
                            location
                            (szum-patch--remaining-holes remaining)
                            reasons))
                   (remaining
                    (format "%d of %d hole lines filled in pin %d (%s) %s; %s"
                            filled total id (plist-get fragment :kind)
                            location
                            (szum-patch--remaining-holes remaining)))
                   (reasons
                    (format "model reports impossible in pin %d (%s) %s: %s"
                            id (plist-get fragment :kind) location reasons)))))
            (when clause (push clause clauses))))))))

;;; Solve protocol

(defun szum-patch--solve-object-p (value)
  "Return non-nil when VALUE is a JSON object parsed into an alist."
  (and (listp value)
       (consp value)
       (consp (car value))
       (symbolp (car (car value)))))

(defun szum-patch--solve-duplicate-keys-p (keys)
  "Return non-nil when KEYS contains a repeated key."
  (let ((seen nil)
        (duplicate nil))
    (dolist (key keys)
      (if (member key seen)
          (setq duplicate t)
        (push key seen)))
    duplicate))

(defun szum-patch--solve-line (value description &optional nonblank)
  "Validate VALUE as one output line and return it.
DESCRIPTION names the field and position for error messages.  A string must
not contain a newline or carriage return and must not be a forbidden marker
line.  With NONBLANK non-nil it must also contain non-whitespace text."
  (unless (stringp value)
    (szum-patch--json-error "%s must be a string" description))
  (when (string-match-p "[\n\r]" value)
    (szum-patch--json-error "%s must not contain a newline" description))
  (when (and nonblank (string-blank-p value))
    (szum-patch--json-error "%s must not be empty" description))
  (when (szum-spec-forbidden-line-p value)
    (szum-patch--json-error "%s must not be the forbidden marker line %S"
                            description value))
  value)

(defun szum-patch--solve-lines (value number)
  "Validate VALUE as result NUMBER's \"lines\" array and return it.
The value must be an array of strings with at least one non-blank line."
  (unless (listp value)
    (szum-patch--json-error
     "result %d: \"lines\" must be an array of strings" number))
  (let ((index 0)
        (nonblank nil))
    (dolist (line value)
      (setq index (1+ index))
      (let ((checked (szum-patch--solve-line
                      line (format "result %d: \"lines\" entry %d" number index))))
        (unless (string-blank-p checked)
          (setq nonblank t))))
    (unless nonblank
      (szum-patch--json-error
       "result %d: \"lines\" must contain at least one non-blank line" number))
    value))

(defun szum-patch--solve-specs (value number)
  "Validate VALUE as result NUMBER's \"specs\" array and return it.
The value must be an array of 2 to 5 arrays of strings; each spec array must
hold at least one non-blank line."
  (unless (listp value)
    (szum-patch--json-error
     "result %d: \"specs\" must be an array of 2 to 5 string arrays" number))
  (unless (and (>= (length value) 2) (<= (length value) 5))
    (szum-patch--json-error
     "result %d: \"specs\" must contain 2 to 5 specs, not %d"
     number (length value)))
  (let ((spec-index 0))
    (dolist (spec value)
      (setq spec-index (1+ spec-index))
      (unless (listp spec)
        (szum-patch--json-error
         "result %d: \"specs\" entry %d must be an array of strings"
         number spec-index))
      (let ((line-index 0)
            (nonblank nil))
        (dolist (line spec)
          (setq line-index (1+ line-index))
          (let ((checked (szum-patch--solve-line
                          line (format "result %d: \"specs\" entry %d line %d"
                                       number spec-index line-index))))
            (unless (string-blank-p checked)
              (setq nonblank t))))
        (unless nonblank
          (szum-patch--json-error
           "result %d: \"specs\" entry %d must contain at least one non-blank line"
           number spec-index))))
    value))

(defun szum-patch--solve-result (entry number)
  "Validate and return ENTRY, the NUMBERth solve result, as a plist."
  (unless (szum-patch--solve-object-p entry)
    (szum-patch--json-error "result %d is not a JSON object" number))
  (let* ((keys (mapcar #'car entry))
         (goal (alist-get 'goal entry))
         (action (alist-get 'action entry)))
    (when (szum-patch--solve-duplicate-keys-p keys)
      (szum-patch--json-error "result %d has a duplicate field" number))
    (unless (integerp goal)
      (szum-patch--json-error "result %d has no integer \"goal\"" number))
    (unless (stringp action)
      (szum-patch--json-error "result %d has no string \"action\"" number))
    (let ((allowed (cond
                    ((string= action "code") '(goal action lines))
                    ((string= action "decompose") '(goal action specs))
                    ((string= action "deny") '(goal action reason fix))
                    (t (szum-patch--json-error
                        "result %d has unknown action %S" number action)))))
      (dolist (key keys)
        (unless (memq key allowed)
          (szum-patch--json-error "result %d has unknown field %S" number key))))
    (cond
     ((string= action "code")
      (unless (assq 'lines entry)
        (szum-patch--json-error
         "result %d: \"lines\" is required for action \"code\"" number))
      (list :goal goal
            :action action
            :number number
            :lines (szum-patch--solve-lines (alist-get 'lines entry) number)))
     ((string= action "decompose")
      (unless (assq 'specs entry)
        (szum-patch--json-error
         "result %d: \"specs\" is required for action \"decompose\"" number))
      (list :goal goal
            :action action
            :number number
            :specs (szum-patch--solve-specs (alist-get 'specs entry) number)))
     (t
      (unless (assq 'reason entry)
        (szum-patch--json-error
         "result %d: \"reason\" is required for action \"deny\"" number))
      (let* ((reason (szum-patch--solve-line
                      (alist-get 'reason entry)
                      (format "result %d: \"reason\"" number)
                      t))
             (fix-cell (assq 'fix entry))
             (fix (when fix-cell
                    (szum-patch--solve-line
                     (cdr fix-cell)
                     (format "result %d: \"fix\"" number)
                     t))))
        (list :goal goal
              :action action
              :number number
              :reason reason
              :fix fix))))))

(defun szum-patch--solve-valid-json-p (string)
  "Return non-nil when STRING parses as JSON.
Used only to identify an array container before the solve object; duplicate
keys inside the candidate are left to the final strict parse."
  (condition-case nil
      (progn (szum-llm-parse-json string) t)
    (error nil)))

(defun szum-patch--solve-array-container-p (text start)
  "Return non-nil when TEXT is or encloses START in a JSON array container.
START is the position of TEXT's first `{' or nil.  A bracketed run counts only
when it parses as JSON, so prose brackets are not mistaken for an array.  A
valid array that starts TEXT counts even without an object; otherwise the
array must begin before START and enclose it."
  (let* ((left (string-trim-left text))
         (lead (- (length text) (length left)))
         (found nil))
    (when (and (> (length left) 0)
               (eq (aref left 0) ?\[))
      (let ((end (szum-patch--json-object-end text lead)))
        (when (and end
                   (szum-patch--solve-valid-json-p (substring text lead end)))
          (setq found t))))
    (when (and start (not found))
      (let ((position 0))
        (while (and (not found)
                    (setq position (string-match "\\[" text position))
                    (< position start))
          (let ((end (szum-patch--json-object-end text position)))
            (when (and end (> end start)
                       (szum-patch--solve-valid-json-p
                        (substring text position end)))
              (setq found t)))
          (setq position (1+ position)))))
    found))

(defun szum-patch--solve-parse (reply)
  "Return the list of results parsed from solve REPLY.
REPLY must be JSON; there is no text fallback.  Whitespace, prose and one
Markdown fence around the object are tolerated as in `szum-patch--parse' (a
fence whose wrapper cannot be removed still falls back to first-object
extraction), and the object must have only a \"results\" array.  A structural
text-protocol header before the first object and a JSON array container are
refused.  An empty reply, an unclosed or malformed object, duplicate object
keys, or any schema violation signals a plain error."
  (let* ((trimmed (szum-patch--strip-edge-newlines
                   (replace-regexp-in-string "\r\n" "\n" (or reply ""))))
         (first (car (split-string trimmed "\n")))
         (stripped (if (and first (szum-patch--fence-like-run first))
                       (szum-patch--strip-fence trimmed)
                     trimmed))
         ;; When the whole-reply fence cannot be unwrapped (for example
         ;; because prose follows the closing fence), first-object extraction
         ;; from the non-empty original reply is still allowed.
         (text (if (and (string-empty-p stripped)
                        (not (string-empty-p trimmed)))
                   trimmed
                 stripped))
         (text (szum-patch--strip-edge-newlines text)))
    (when (string-empty-p text)
      (error "szum-patch: the reply is empty or its Markdown fence is ambiguous"))
    (let* ((start (string-match "{" text))
           (prefix (if start (substring text 0 start) text)))
      (when (string-match-p "^@@ szum " prefix)
        (error "szum-patch: text reply headers are not accepted for solve; the reply is not a JSON object"))
      (when (szum-patch--solve-array-container-p text start)
        (error "szum-patch: the reply must be a JSON object, not an array"))
      (unless start
        (error "szum-patch: the reply is not a JSON object"))
      (let* ((end (or (szum-patch--json-object-end text start)
                      (error "szum-patch: the reply is JSON but does not parse: %s"
                             "the object is not closed (the reply is truncated)")))
             (value (condition-case err
                        (szum-llm-parse-json-strict (substring text start end))
                      (error
                       (error "szum-patch: the reply is JSON but does not parse: %s"
                              (error-message-string err))))))
        (unless (szum-patch--solve-object-p value)
          (error "szum-patch: the reply must be a JSON object with a \"results\" array"))
        (let ((keys (mapcar #'car value)))
          (when (szum-patch--solve-duplicate-keys-p keys)
            (error "szum-patch: the reply has a duplicate top-level field"))
          (unless (equal keys '(results))
            (error "szum-patch: the reply has an unknown top-level field; it must be a JSON object with only a \"results\" array")))
        (let* ((cell (assq 'results value))
               (results (cdr cell)))
          (unless cell
            (error "szum-patch: the reply object has no \"results\" array"))
          (unless (listp results)
            (error "szum-patch: the \"results\" value must be an array"))
          (when (and results
                     (seq-every-p
                      (lambda (entry)
                        (and (consp entry)
                             (symbolp (car entry))
                             (not (consp (car entry)))))
                      results))
            (error "szum-patch: the \"results\" value must be an array"))
          (let ((number 0)
                (parsed nil))
            (dolist (entry results)
              (setq number (1+ number))
              (push (szum-patch--solve-result entry number) parsed))
            (nreverse parsed)))))))

(defun szum-patch--solve-target-list (targets)
  "Validate and return solve TARGETS.
TARGETS is the instrument-built list of plists (:number N :pin ID :line L
:kind spec-or-whole).  Numbers must be unique integers 1..N and no pin or
pin line may be targeted twice."
  (unless (and (listp targets) (consp targets))
    (error "szum-patch: solve requires a non-empty target list"))
  (let ((numbers nil)
        (spec-targets nil)
        (whole-targets nil))
    (dolist (target targets)
      (unless (and (listp target) (consp target))
        (error "szum-patch: solve target is not a property list"))
      (let ((number (plist-get target :number))
            (pin (plist-get target :pin))
            (line (plist-get target :line))
            (kind (plist-get target :kind)))
        (unless (integerp number)
          (error "szum-patch: solve target has no integer :number"))
        (unless (integerp pin)
          (error "szum-patch: solve target has no integer :pin"))
        (unless (memq kind '(spec whole))
          (error "szum-patch: solve target :kind must be spec or whole, not %S" kind))
        (if (eq kind 'spec)
            (progn
              (unless (and (integerp line) (> line 0))
                (error "szum-patch: solve target for pin %d needs a positive integer :line" pin))
              (when (member pin whole-targets)
                (error "szum-patch: solve targets mix whole-pin and szumSpec targets for pin %d" pin))
              (when (member (cons pin line) spec-targets)
                (error "szum-patch: duplicate solve target for pin %d line %d" pin line))
              (push (cons pin line) spec-targets))
          (progn
            (unless (null line)
              (error "szum-patch: solve target for whole pin %d must have nil :line" pin))
            (when (assoc pin spec-targets)
              (error "szum-patch: solve targets mix whole-pin and szumSpec targets for pin %d" pin))
            (when (member pin whole-targets)
              (error "szum-patch: duplicate solve target for whole pin %d" pin))
            (push pin whole-targets)))
        (push number numbers)))
    (let* ((count (length targets))
           (sorted (sort (copy-sequence numbers) #'<)))
      (unless (and (= (length (delete-dups (copy-sequence numbers))) count)
                   (equal sorted (number-sequence 1 count)))
        (error "szum-patch: solve target numbers must be unique integers 1..%d"
               count)))
    targets))

(defun szum-patch--solve-match-results (targets results)
  "Return (:target TARGET :result RESULT) pairs for TARGETS and RESULTS.
RESULTS must answer every target number exactly once; missing, duplicate and
unknown goal numbers signal a plain error."
  (let ((target-by-number nil)
        (result-by-goal nil)
        (pairs nil))
    (dolist (target targets)
      (push (cons (plist-get target :number) target) target-by-number))
    (dolist (result results)
      (let ((goal (plist-get result :goal)))
        (unless (assoc goal target-by-number)
          (error "szum-patch: result %d names unknown goal %d"
                 (plist-get result :number) goal))
        (when (assoc goal result-by-goal)
          (error "szum-patch: duplicate result for goal %d" goal))
        (push (cons goal result) result-by-goal)))
    (let (missing)
      (dolist (target targets)
        (unless (assoc (plist-get target :number) result-by-goal)
          (push (plist-get target :number) missing)))
      (when missing
        (error "%smissing result for goal %s"
               (if (null results) "the reply contains no results; " "")
               (mapconcat #'number-to-string (sort missing #'<) ", "))))
    (dolist (target targets)
      (push (list :target target
                  :result (cdr (assoc (plist-get target :number) result-by-goal)))
            pairs))
    (nreverse pairs)))

(defun szum-patch--solve-block-matches-target-p (block target)
  "Return non-nil when TARGET addresses BLOCK."
  (and (eq (plist-get block :kind) (plist-get target :kind))
       (equal (plist-get block :line) (plist-get target :line))))

(defun szum-patch--line-boundary-point-p ()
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

(defun szum-patch--solve-whole-lines-p (pin)
  "Return non-nil when PIN starts and ends on line boundaries in its buffer."
  (let ((buffer (szum-pin-buffer pin))
        (start (szum-pin-start pin))
        (end (szum-pin-end pin)))
    (and buffer start end
         (with-current-buffer buffer
           (save-restriction
             (widen)
             (save-excursion
               (goto-char start)
               (and (bolp)
                    (progn
                      (goto-char end)
                      (szum-patch--line-boundary-point-p)))))))))

(defun szum-patch--solve-gutter-echo-p (lines block)
  "Return non-nil when LINES repeat the draft gutters of BLOCK."
  (szum-patch--gutter-echo-p
   (list :verb 'replace
         :from (plist-get block :from-line)
         :content lines)
   (1+ (plist-get block :to-line))))

(defun szum-patch--solve-check-gutter (result block)
  "Signal when RESULT's code or spec lines repeat the draft gutters of BLOCK."
  (let ((number (plist-get result :number)))
    (pcase (plist-get result :action)
      ("code"
       (when (szum-patch--solve-gutter-echo-p (plist-get result :lines) block)
         (error "szum-patch: result %d: \"lines\" repeats the draft's line numbers; write the text without them"
                number)))
      ("decompose"
       (let ((index 0))
         (dolist (spec (plist-get result :specs))
           (setq index (1+ index))
           (when (szum-patch--solve-gutter-echo-p spec block)
             (error "szum-patch: result %d: \"specs\" entry %d repeats the draft's line numbers; write the text without them"
                    number index))))))))

(defun szum-patch--solve-code-after-decompose-p (entries)
  "Return non-nil when a code target follows a decompose target in ENTRIES.
Target line order decides, not result or target-list order."
  (let ((decompose-min nil)
        (code-max nil))
    (dolist (entry entries)
      (let ((line (plist-get (plist-get entry :target) :line))
            (action (plist-get (plist-get entry :result) :action)))
        (when (integerp line)
          (cond
           ((string= action "decompose")
            (setq decompose-min (if decompose-min
                                    (min decompose-min line)
                                  line)))
           ((string= action "code")
            (setq code-max (if code-max (max code-max line) line)))))))
    (and decompose-min code-max (> code-max decompose-min))))

(defun szum-patch--solve-check-order (contexts)
  "Signal when any solve CONTEXT has a code target after a decompose target."
  (dolist (context contexts)
    (when (szum-patch--solve-code-after-decompose-p
           (plist-get context :entries))
      (error "szum-patch: pin %d (goal): a \"code\" result cannot follow a \"decompose\" target in the same pin"
             (plist-get context :id)))))

(defun szum-patch--solve-contexts (pairs render)
  "Validate solve PAIRS against RENDER and the live pins.
Return one context plist per target pin, carrying its identity, snapshot and
matched target blocks.  Check every pin's render fragment kind, goal kind,
live buffer, whole-line span and send-time snapshot, then require its targets
to match its active goal blocks exactly and carry no copied draft gutters."
  (let ((groups nil))
    (dolist (pair pairs)
      (let* ((pin-id (plist-get (plist-get pair :target) :pin))
             (cell (assq pin-id groups)))
        (unless cell
          (setq cell (cons pin-id nil))
          (push cell groups))
        (setcdr cell (cons pair (cdr cell)))))
    (let (contexts)
      (dolist (cell (nreverse groups))
        (let* ((pin-id (car cell))
               (pin-pairs (nreverse (cdr cell)))
               (fragment (szum-patch--draft-fragment render pin-id)))
          (unless fragment
            (error "szum-patch: solve target pin %d, which this request did not render"
                   pin-id))
          (unless (eq (plist-get fragment :kind) 'goal)
            (error "szum-patch: solve target pin %d was rendered as %s, not a goal"
                   pin-id (plist-get fragment :kind)))
          (unless (buffer-live-p (plist-get fragment :buffer))
            (error "szum-patch: a target buffer was killed before the reply could be applied"))
          (let ((pin (szum-pinboard-find pin-id)))
            (unless pin
              (error "szum-patch: solve target pin %d is no longer on the pinboard"
                     pin-id))
            (unless (eq (szum-pin-kind pin) 'goal)
              (error "szum-patch: solve target pin %d (%s) is not a goal"
                     pin-id (szum-pin-kind pin)))
            (let ((buffer (szum-pin-buffer pin)))
              (unless (buffer-live-p buffer)
                (error "szum-patch: a target buffer was killed before the reply could be applied"))
              (let ((snapshot (plist-get fragment :text))
                    (live (szum-pin-text pin)))
                (unless (and (stringp snapshot)
                             (stringp live)
                             (string= snapshot live))
                  (error "szum-patch: pin %d (%s) %s changed after the request was sent; the reply is stale"
                         pin-id (plist-get fragment :kind)
                         (plist-get fragment :location)))
                (unless (szum-patch--solve-whole-lines-p pin)
                  (error "szum-patch: solve target pin %d (%s) %s must span whole lines"
                         pin-id (szum-pin-kind pin)
                         (szum-pinboard-location pin)))
                (let* ((marked (szum-spec-marked-p snapshot))
                       (active (szum-spec-active-blocks snapshot))
                       (blocks (szum-spec-blocks snapshot))
                       (matched nil))
                  (dolist (pair pin-pairs)
                    (let* ((target (plist-get pair :target))
                           (kind (plist-get target :kind))
                           (line (plist-get target :line))
                           (block nil))
                      (if (eq kind 'whole)
                          (cond
                           (marked
                            (error "szum-patch: solve target for pin %d is whole, but the pin has szumSpec blocks" pin-id))
                           (active
                            (setq block (car active))
                            (unless (eq (plist-get block :kind) 'whole)
                              (error "szum-patch: solve target for pin %d is whole, but its active goal is not whole" pin-id)))
                           ((seq-some (lambda (b) (eq (plist-get b :kind) 'whole))
                                      blocks)
                            (error "szum-patch: solve target for pin %d is whole, but the pin is denied" pin-id))
                           (t
                            (error "szum-patch: solve target for pin %d is whole, but the pin has no active goal" pin-id)))
                        (cond
                         ((not marked)
                          (error "szum-patch: solve target for pin %d names szumSpec line %d, but the pin has no szumSpec line"
                                 pin-id line))
                         (t
                          (let ((found
                                 (seq-find
                                  (lambda (b)
                                    (and (eq (plist-get b :kind) 'spec)
                                         (= (plist-get b :line) line)))
                                  active)))
                            (unless found
                              (if (seq-find
                                   (lambda (b)
                                     (and (eq (plist-get b :kind) 'spec)
                                          (= (plist-get b :line) line)))
                                   blocks)
                                  (error "szum-patch: solve target for pin %d names szumSpec line %d, which is denied"
                                         pin-id line)
                                (error "szum-patch: solve target for pin %d names szumSpec line %d, which is not an active goal"
                                       pin-id line)))
                            (setq block found)))))
                      (when block
                        (push (list :target target
                                    :result (plist-get pair :result)
                                    :block block)
                              matched))))
                  (setq matched (nreverse matched))
                  (dolist (block active)
                    (unless (seq-some
                             (lambda (entry)
                               (szum-patch--solve-block-matches-target-p
                                block (plist-get entry :target)))
                             matched)
                      (error "szum-patch: missing solve target for active %s in pin %d"
                             (if (eq (plist-get block :kind) 'whole)
                                 "whole pin"
                               (format "szumSpec line %d" (plist-get block :line)))
                             pin-id)))
                  (dolist (entry matched)
                    (szum-patch--solve-check-gutter
                     (plist-get entry :result)
                     (plist-get entry :block)))
                  (push (list :id pin-id
                              :pin pin
                              :fragment fragment
                              :buffer buffer
                              :position (szum-pin-start pin)
                              :marked marked
                              :whole-pin (and (seq-some
                                               (lambda (entry)
                                                 (eq (plist-get (plist-get entry :target) :kind)
                                                     'whole))
                                               matched)
                                              t)
                              :entries matched)
                        contexts)))))))
      (nreverse contexts))))

(defun szum-patch--solve-line-start (lines line)
  "Return the 0-based start offset of 1-based LINE in LINES."
  (plist-get (aref lines (1- line)) :start))

(defun szum-patch--solve-span (lines text position from-line to-line)
  "Return (START . END) for snapshot lines FROM-LINE..TO-LINE.
POSITION is where the snapshot starts in the live buffer."
  (let* ((count (length lines))
         (start (szum-patch--solve-line-start lines from-line))
         (end (if (< to-line count)
                  (szum-patch--solve-line-start lines (1+ to-line))
                (length text))))
    (cons (+ position start)
          (+ position end))))

(defun szum-patch--solve-deny-insertion (lines text position to-line at-end-p
                                               reason fix)
  "Return (POSITION . TEXT) inserting a `szumDenial' block after TO-LINE.
AT-END-P is non-nil when TO-LINE is the last line of TEXT.  The insertion
leaves the original span intact, starts with a blank line, and ends with a
terminator only when the line it follows already ends with one."
  (let* ((term (szum-patch--fragment-terminator text))
         (ends (not (string-empty-p
                     (plist-get (aref lines (1- to-line)) :term))))
         (denial (append (list szum-spec-denial-marker reason)
                         (when fix (list (format "Fix: %s" fix)))))
         (joined (mapconcat #'identity denial term))
         (insertion (if ends
                        (concat term joined term)
                      (concat term term joined)))
         (at (if at-end-p
                 (+ position (length text))
               (+ position (szum-patch--solve-line-start lines (1+ to-line))))))
    (cons at insertion)))

(defun szum-patch--solve-plan (context)
  "Return the apply plan for solve CONTEXT, with edits in snapshot coordinates."
  (let* ((pin (plist-get context :pin))
         (fragment (plist-get context :fragment))
         (buffer (plist-get context :buffer))
         (position (plist-get context :position))
         (text (plist-get fragment :text))
         (lines (szum-patch--lines text))
         (total (length lines))
         (entries (plist-get context :entries))
         (edited nil))
    (dolist (entry entries)
      (let* ((target (plist-get entry :target))
             (result (plist-get entry :result))
             (block (plist-get entry :block))
             (kind (plist-get target :kind))
             (number (plist-get target :number))
             (action (plist-get result :action))
             (from-line (if (eq kind 'whole)
                            1
                          (plist-get block :from-line)))
             (to-line (if (eq kind 'whole)
                          total
                        (plist-get block :to-line)))
             (edit-block (list :number number)))
        (cond
         ((string= action "code")
          (let* ((run (szum-patch--run-terminator
                       lines (1- from-line) (1+ (- to-line from-line))))
                 (term (car run))
                 (ends (cdr run))
                 (joined (mapconcat #'identity (plist-get result :lines) term))
                 (replacement (if ends (concat joined term) joined))
                 (span (szum-patch--solve-span lines text position
                                               from-line to-line)))
            (push (list :start-pos (car span)
                        :end-pos (cdr span)
                        :replacement replacement
                        :block edit-block)
                  edited)))
         ((string= action "decompose")
          (let* ((run (szum-patch--run-terminator
                       lines (1- from-line) (1+ (- to-line from-line))))
                 (term (car run))
                 (ends (cdr run))
                 (children
                  (mapcar
                   (lambda (spec)
                     (concat szum-spec-marker
                             term
                             (mapconcat #'identity spec term)))
                   (plist-get result :specs)))
                 (joined (mapconcat #'identity children (concat term term)))
                 (replacement (if ends (concat joined term) joined))
                 (span (szum-patch--solve-span lines text position
                                               from-line to-line)))
            (push (list :start-pos (car span)
                        :end-pos (cdr span)
                        :replacement replacement
                        :block edit-block)
                  edited)))
         (t
          (let* ((at-end-p (or (eq kind 'whole)
                               (>= to-line total)))
                 (insertion (szum-patch--solve-deny-insertion
                             lines text position to-line at-end-p
                             (plist-get result :reason)
                             (plist-get result :fix))))
            (push (list :start-pos (car insertion)
                        :end-pos (car insertion)
                        :replacement (cdr insertion)
                        :block edit-block)
                  edited))))))
    (list :id (plist-get context :id)
          :pin pin
          :fragment fragment
          :buffer buffer
          :position position
          :marked (plist-get context :marked)
          :whole-pin (plist-get context :whole-pin)
          :whole-action (and (plist-get context :whole-pin)
                             (plist-get (plist-get (car entries) :result)
                                        :action))
          :entries entries
          :edits (nreverse edited))))

(defun szum-patch--solve-convert (plan)
  "Convert PLAN's goal pin to context when no active goal remains.
A whole-pin target converts after `code' or `deny' and stays a goal after
`decompose'.  A marked pin converts when its live text has no `szumSpec' line
or no active block left."
  (let ((pin (plist-get plan :pin)))
    (when (and pin (eq (szum-pin-kind pin) 'goal))
      (let ((convert
             (if (plist-get plan :whole-pin)
                 (member (plist-get plan :whole-action) '("code" "deny"))
               (let ((live (or (szum-pin-text pin) "")))
                 (or (not (szum-spec-marked-p live))
                     (null (szum-spec-active-blocks live)))))))
        (when convert
          (szum-pinboard-set-kind pin 'context))))))

(defun szum-patch--solve-report (results)
  "Return the report string for solve RESULTS.
Non-empty clauses appear in this order joined by \", \": \"solved N\",
\"decomposed N into M subgoals\", \"denied N\"."
  (let ((solved 0)
        (decomposed 0)
        (subgoals 0)
        (denied 0))
    (dolist (result results)
      (cond
       ((string= (plist-get result :action) "code")
        (setq solved (1+ solved)))
       ((string= (plist-get result :action) "decompose")
        (setq decomposed (1+ decomposed)
              subgoals (+ subgoals (length (plist-get result :specs)))))
       ((string= (plist-get result :action) "deny")
        (setq denied (1+ denied)))))
    (let (clauses)
      (when (> solved 0)
        (push (format "solved %d" solved) clauses))
      (when (> decomposed 0)
        (push (format "decomposed %d into %d subgoals" decomposed subgoals)
              clauses))
      (when (> denied 0)
        (push (format "denied %d" denied) clauses))
      (mapconcat #'identity (nreverse clauses) ", "))))

(defun szum-patch--solve-apply (reply render targets)
  "Validate and apply solve REPLY to TARGETS against RENDER.
The whole reply and every target pin are validated before any edit: target
render kinds, whole-line pin spans, snapshots, target shapes, copied draft
gutters and code-after-decompose ordering are all checked first.  Edits are
applied one `szum-transform-replace-spans' batch per buffer, then each goal
pin with no active goal left is converted to context and the draft is
rebuilt.  Return the report string described by `szum-patch-apply-reply'."
  (unless (szum-draft-render-p render)
    (error "szum-patch: solve requires the draft render record"))
  (let* ((target-list (szum-patch--solve-target-list targets))
         (results (szum-patch--solve-parse reply))
         (pairs (szum-patch--solve-match-results target-list results))
         (contexts (szum-patch--solve-contexts pairs render)))
    (szum-patch--solve-check-order contexts)
    (let* ((plans (mapcar #'szum-patch--solve-plan contexts)))
      (szum-patch--check-snapshots plans)
      (szum-patch--check-neighbours plans)
      (let ((groups (szum-patch--collect-edits plans)))
        (when groups
          (szum-patch--check-writable groups)
          (dolist (group groups)
            (szum-transform-replace-spans
             (car group)
             (mapcar (lambda (edit)
                       (list (nth 0 edit) (nth 1 edit) (nth 2 edit)))
                     (cdr group))))))
      (dolist (plan plans)
        (szum-patch--solve-convert plan))
      (szum-patch--refresh-draft)
      (szum-patch--solve-report results))))

(defun szum-patch-apply-reply (reply render targets &optional protocol)
  "Apply REPLY, an edit-block reply, to the goal fragments of RENDER.

RENDER is the `szum-draft-render' the request was built from; TARGETS is the
named goal id list, or nil to accept any goal in RENDER.  Parse and plan the
whole reply first, then refuse it whole on the snapshot (E18), pin-neighbour
(E19) or writability (E20-E21) check.  Apply one batch per buffer through
`szum-transform-replace-spans', and rebuild the draft.  A fill reply may also
carry an \"impossible\" array naming hole lines it cannot fill; those lines are
not edited and their reasons are part of the returned report.

When PROTOCOL is `solve', TARGETS is the instrument-built ordered target list
of plists (:number N :pin ID :line L :kind spec-or-whole) and REPLY is the
solve JSON object: one `results' array whose entries answer every target with
`code', `decompose' or `deny'.  Target pins must be rendered goals spanning
whole lines; every target is snapshot-checked, copied draft gutters are
refused, duplicate JSON object keys are refused, and in one pin no `code'
target may follow a `decompose' target by line order.  Every validation check
runs before any edit; the result is applied one batch per buffer, goal pins
with no active goal left are converted to context, and the draft is rebuilt.
The returned report has the non-empty clauses \"solved N\", \"decomposed N into
M subgoals\" and \"denied N\" in that order, joined by \", \" (for example
\"solved 1, decomposed 1 into 2 subgoals, denied 1\").

For any other PROTOCOL, return the fill report (remaining holes and reported
impossibilities), or nil.  Signal a plain `error' for every protocol
violation."
  (if (eq protocol 'solve)
      (szum-patch--solve-apply reply render targets)
    (let* ((parsed (szum-patch--parse reply))
           (blocks (plist-get parsed :edits))
           (impossible (plist-get parsed :impossible))
           (plans (szum-patch--plan-blocks blocks render targets))
           (plans (szum-patch--plan-impossible impossible blocks render
                                                 targets plans)))
      (szum-patch--check-slots plans)
      (szum-patch--check-snapshots plans)
      (szum-patch--check-neighbours plans)
      (let ((groups (szum-patch--collect-edits plans)))
        (when groups
          (szum-patch--check-writable groups)
          (dolist (group groups)
            (szum-transform-replace-spans
             (car group)
             (mapcar (lambda (edit)
                       (list (nth 0 edit) (nth 1 edit) (nth 2 edit)))
                     (cdr group))))
          (szum-patch--refresh-draft)))
      (szum-patch--report-fill-remainder plans impossible))))

(provide 'szum-patch)
;;; szum-patch.el ends here

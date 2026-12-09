;;; szum-patch.el --- Apply an edit-block model reply to goal fragments  -*- lexical-binding: t; -*-

;; Author: czarnyszum
;; Version: 0.1.0
;; Package-Requires: ((emacs "27.1") (szum-draft "0.1.0") (szum-pinboard "0.1.0") (szum-transform "0.1.0"))
;; Keywords: tools, convenience
;; URL: https://github.com/czarnyszum/szum-emacs

;;; Commentary:

;; The strict applier for a `refine' or `fill' reply.  The model answers with
;; edits: each names a goal pin, a verb and a line or line range, and carries
;; the lines to write.  The reply is JSON, one object with an `edits' array; a
;; line-addressed text form with an `@@ szum end' terminator is still accepted
;; as a fallback.  This file parses either form into the same blocks, plans
;; every block against the send-time snapshot, checks it against the live
;; buffers, and only then applies all of it.  A reply with any violation is
;; refused whole, so a partial or invalid patch never reaches a buffer.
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

;;; Code:

(require 'seq)
(require 'subr-x)
(require 'szum-holes)
(require 'szum-llm)
(require 'szum-pinboard)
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

(defun szum-patch--json-object-end (text start)
  "Return the position just past the JSON object beginning at START in TEXT.
Return nil when the object is not closed.  Braces and brackets inside a JSON
string do not count, so framing the object by its matching brace never cuts a
string short."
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
  "Return the delta blocks of TEXT, a JSON reply, or signal.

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
          (error "szum-patch: the reply contains no edit blocks")
        (szum-patch--json-error
         "the reply must be an object with an \"edits\" array")))
    (let ((edits (alist-get 'edits value)))
      (unless edits
        (error "szum-patch: the reply contains no edit blocks"))
      (unless (listp edits)
        (szum-patch--json-error "the \"edits\" value must be an array"))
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
        blocks))))

;;; Parsing

(defun szum-patch--parse-text (text)
  "Return the delta blocks of TEXT, a line-addressed reply.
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
      blocks)))

(defun szum-patch--parse (reply)
  "Return the delta blocks of REPLY in reply order, or signal on a bad reply.

REPLY is normalised from CRLF, unwrapped from one optional Markdown fence and
stripped of edge newlines only; spaces inside a content line stay.  A reply
whose first `{' comes before its first text edit header is JSON and is read by
`szum-patch--parse-json'; a reply that starts with `{' and does not parse is
refused with that parse error.  When prose comes first, a valid text reply is
still the fallback.  Both paths return the same block structure, so planning
and application cannot tell them apart."
  (let* ((trimmed (szum-patch--strip-edge-newlines
                   (replace-regexp-in-string "\r\n" "\n" (or reply ""))))
         ;; Only a reply whose first line is a fence can be a whole-reply
         ;; wrapper.  A fence later, inside a block, is code the block check
         ;; must handle; `szum-patch--strip-fence' would call it ambiguous.
         (text (if (and (car (split-string trimmed "\n"))
                        (szum-patch--fence-like-run
                         (car (split-string trimmed "\n"))))
                   (szum-patch--strip-fence trimmed)
                 trimmed))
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

(defun szum-patch--gutter-echo-p (block)
  "Non-nil when BLOCK's content repeats the draft's line numbers."
  (let* ((lines (seq-filter (lambda (line) (not (string-blank-p line)))
                            (plist-get block :content)))
         (numbers (mapcar #'szum-patch--gutter-number lines))
         (from (plist-get block :from)))
    (and lines
         (not (memq nil numbers))
         (cl-every #'numberp numbers)
         (cl-loop for (a b) on numbers
                  while b always (= b (1+ a)))
         (memql (car numbers)
                (if (eq (plist-get block :verb) 'insert)
                    (list from (1+ from))
                  (list from))))))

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
block number and breaks ties between equal spans."
  (let (groups)
    (dolist (plan plans)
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
                        (cdr cell))))))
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
named goal id list, or nil to accept any goal.  Signal E10-E17 and E22-E23;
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
              (let ((recomputed (szum-patch--hole-lines text buffer))
                    (recorded (plist-get fragment :slots)))
                (unless (equal recomputed recorded)
                  (error "szum-patch: the holes of pin %d (%s) %s changed after the request was sent; the reply is stale"
                         id (plist-get fragment :kind)
                         (plist-get fragment :location)))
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

(defun szum-patch--report-fill-remainder (plans)
  "Return the post-apply hole description for PLANS, or nil.

Each edited pin that still holds a hole contributes one clause; clauses for
several pins are joined by \"; \".  The caller reports the result after the
runner's completion message, so it is not overwritten by \"done\"."
  (let (clauses)
    (dolist (plan (sort (copy-sequence plans)
                        (lambda (a b) (< (plist-get a :id) (plist-get b :id))))
                 (when clauses (mapconcat #'identity (nreverse clauses) "; ")))
      (let* ((fragment (plist-get plan :fragment))
             (pin (plist-get plan :pin)))
        (when (and (plist-get fragment :slots)
                   pin
                   (szum-pin-buffer pin))
          (let* ((total (length (plist-get fragment :slots)))
                 (remaining (szum-patch--hole-lines
                             (or (szum-pin-text pin) "")
                             (szum-pin-buffer pin)))
                 (filled (max 0 (- total (length remaining))))
                 (location (or (szum-pinboard-location pin)
                               (plist-get fragment :location))))
            (when remaining
              (push (format "%d of %d hole lines filled in pin %d (%s) %s; %s"
                            filled total
                            (plist-get plan :id)
                            (plist-get fragment :kind)
                            location
                            (if (= 1 (length remaining))
                                (format "line %d still holds a hole"
                                        (car remaining))
                              (format "lines %s still hold holes"
                                      (mapconcat #'number-to-string
                                                 remaining ", "))))
                    clauses))))))))

(defun szum-patch-apply-reply (reply render targets)
  "Apply REPLY, an edit-block reply, to the goal fragments of RENDER.

RENDER is the `szum-draft-render' the request was built from; TARGETS is the
named goal id list, or nil to accept any goal in RENDER.  Parse and plan the
whole reply first, then refuse it whole on the snapshot (E18), pin-neighbour
(E19) or writability (E20-E21) check.  Apply one batch per buffer through
`szum-transform-replace-spans', and rebuild the draft.

Return the fill remainder description, or nil on success.  Signal a plain
`error' for every protocol violation."
  (let* ((blocks (szum-patch--parse reply))
         (plans (szum-patch--plan-blocks blocks render targets)))
    (szum-patch--check-snapshots plans)
    (szum-patch--check-neighbours plans)
    (let ((groups (szum-patch--collect-edits plans)))
      (szum-patch--check-writable groups)
      (dolist (group groups)
        (szum-transform-replace-spans
         (car group)
         (mapcar (lambda (edit)
                   (list (nth 0 edit) (nth 1 edit) (nth 2 edit)))
                 (cdr group))))
      (szum-patch--refresh-draft))
    (szum-patch--report-fill-remainder plans)))

(provide 'szum-patch)
;;; szum-patch.el ends here

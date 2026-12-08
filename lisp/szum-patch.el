;;; szum-patch.el --- Apply a hunks-only model reply to goal fragments  -*- lexical-binding: t; -*-

;; Author: czarnyszum
;; Version: 0.1.0
;; Package-Requires: ((emacs "27.1") (szum-draft "0.1.0") (szum-pinboard "0.1.0") (szum-transform "0.1.0"))
;; Keywords: tools, convenience
;; URL: https://github.com/czarnyszum/szum-emacs

;;; Commentary:

;; The strict applier for a `refine' or `fill' reply.  The model answers with
;; hunks only: each hunk names a goal fragment and carries context, removed and
;; added lines in a fixed, line-prefixed format.  This file parses that reply,
;; checks every hunk against the render record and the live buffers, and only
;; then applies all of it.  A reply with any violation is refused whole, so a
;; partial or stale patch never reaches a buffer.
;;
;; Two phases, one guarantee.  Validation reads the reply, the render record
;; from `szum-draft' and the goal fragments' buffers; it edits nothing and
;; therefore cannot half-apply a reply that turns out to be invalid.  Only
;; after every hunk is proven does application edit buffers, through
;; `szum-transform-replace-spans', one atomic call per buffer, so one `undo'
;; per buffer restores the previous text.  Files are never written: buffers
;; stay modified and unsaved for review.  Afterwards the pins the edits touched
;; are re-anchored to their new spans, the pinboard is saved and a draft for
;; this board is rebuilt.
;;
;; The format is positional on purpose.  Every body line carries a one-character
;; prefix, the elision marker is a body line of exactly three dots, and a hunk
;; whose context and removed lines do not match exactly one place in the
;; fragment is refused.  The model's output tokens are the expensive part; a
;; whole-file reply spends most of them on text it was not asked to change.

;;; Code:

(require 'seq)
(require 'subr-x)
(require 'szum-pinboard)
(require 'szum-draft)
(require 'szum-transform)

(defgroup szum-patch nil
  "Apply a hunks-only model reply to goal fragments."
  :group 'tools
  :prefix "szum-patch-")

(defconst szum-patch-context-lines 3
  "Number of context lines the reply protocol asks the model to use at most.

The validator does not reject a hunk for carrying more context: it requires
the context and removed lines to match exactly one line-aligned run of the
fragment, and more context only makes that match more likely.  The number is
advice for the model, fixed so that it stays small and predictable; it must
stay in sync with the instruments' constitution.")

(defconst szum-patch--hunk-header-regexp
  "\\`@@ szum hunk \\([0-9]+\\)\\(?: \\(begin\\|end\\)\\)?[ \t\r]*\\'"
  "Regexp matching a hunk header line.

Group 1 is the pin id; group 2 is the optional boundary word, `begin' or
`end'.  Anything after those words is a protocol violation, except trailing
whitespace; a leading space before `@@' is not part of the header.")

;;; Parsing

(defun szum-patch--strip-edge-newlines (text)
  "Return TEXT without leading and trailing line terminators.

Only newlines are removed, never spaces or tabs: the reply's body may end with
an empty context line, which the protocol writes as a single space, and
trimming the whole reply would silently drop that line and shorten the match."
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
are those of `szum-llm-strip-fences', but that function trims the whole reply
and so loses a final body line that consists of one space; this one never
touches the body's whitespace, so only the wrapper's own delimiters go."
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

(defun szum-patch--hunk-header (line)
  "Return the header plist of LINE, or nil when LINE is not a hunk header.

The plist carries :pin (the fragment pin id) and :boundary (`begin', `end'
or nil)."
  (when (string-match szum-patch--hunk-header-regexp line)
    (list :pin (string-to-number (match-string 1 line))
          :boundary (let ((word (match-string 2 line)))
                      (and word (intern word))))))

(defun szum-patch--elision-p (line)
  "Return non-nil when LINE is the elision marker.

The marker is exactly \"...\"; one trailing CR is its line terminator in a
CRLF reply, not part of the marker."
  (or (string= line "...")
      (string= line "...\r")))

(defun szum-patch--line-content (line)
  "Return LINE without its prefix character and without one trailing CR.

The CR is the reply's line terminator when the model answers in CRLF; spaces
and tabs, including trailing ones, stay part of the content because a context
line must match the fragment byte for byte."
  (let ((content (substring line 1)))
    (if (and (> (length content) 0)
             (eq (aref content (1- (length content))) ?\r))
        (substring content 0 -1)
      content)))

(defun szum-patch--body-entry (line)
  "Return the body entry for LINE, or nil when LINE has no hunk line prefix.

An entry is a plist (:prefix PREFIX :text TEXT) with PREFIX one of \" \",
\"-\" or \"+\".  A line without such a prefix, including an empty line, is not
a body line; an empty context line is written as one space."
  (pcase (and (> (length line) 0) (aref line 0))
    (?  (list :prefix " " :text (szum-patch--line-content line)))
    (?- (list :prefix "-" :text (szum-patch--line-content line)))
    (?+ (list :prefix "+" :text (szum-patch--line-content line)))
    (_ nil)))

(defun szum-patch--pattern (body)
  "Return the context and removed lines of BODY as strings, in reply order.

These are the lines a non-boundary hunk must find as one contiguous run of the
fragment's lines; added lines are not part of the match."
  (let (pattern)
    (dolist (entry body (nreverse pattern))
      (when (consp entry)
        (pcase (plist-get entry :prefix)
          (" " (push (plist-get entry :text) pattern))
          ("-" (push (plist-get entry :text) pattern))
          (_ nil))))))

(defun szum-patch--added-lines (body)
  "Return the text of the context and added lines of BODY, in reply order.

This is the replacement for the matched run: context lines come back
unchanged and added lines are inserted where they stand."
  (let (lines)
    (dolist (entry body (nreverse lines))
      (when (and (consp entry)
                 (member (plist-get entry :prefix) '(" " "+")))
        (push (plist-get entry :text) lines)))))

(defun szum-patch--finish-hunk (hunk)
  "Validate the body of HUNK and return it with the body in reply order.

Signal on an empty body, an elision marker anywhere but the first or last
body line, a body made only of elision markers, a boundary hunk that is not
all added lines, or a non-boundary hunk without context or removed lines."
  (let* ((line (plist-get hunk :line))
         (boundary (plist-get hunk :boundary))
         (body (nreverse (plist-get hunk :body))))
    (unless body
      (error "szum-patch: the hunk at reply line %d has no body lines" line))
    (let ((index -1)
          (count (length body))
          (elisions 0))
      (dolist (entry body)
        (setq index (1+ index))
        (when (eq entry 'elide)
          (setq elisions (1+ elisions))
          (unless (or (zerop index) (= index (1- count)))
            (error
             "szum-patch: the elision marker \"...\" may only be the first or last body line (hunk at reply line %d)"
             line))))
      (when (= elisions count)
        (error
         "szum-patch: the hunk at reply line %d is only the elision marker \"...\""
         line)))
    (when boundary
      (dolist (entry body)
        (unless (and (consp entry) (string= (plist-get entry :prefix) "+"))
          (error
           "szum-patch: the %s hunk at reply line %d must contain only added (+) lines"
           boundary line))))
    (unless (or boundary (szum-patch--pattern body))
      (error
       "szum-patch: the hunk at reply line %d has no context or removed (-) lines to locate it"
       line))
    (plist-put hunk :body body)))

(defun szum-patch--parse (reply)
  "Return the hunks of REPLY, in reply order, or signal on a malformed reply.

REPLY is first unwrapped from one optional Markdown fence and stripped of edge
newlines only: the body's spaces are kept, so a hunk whose last body line is
an empty context line (one space) does not lose that line.  An empty result
means the reply is empty or its wrapper is ambiguous, and is itself a
violation.  Every line is then either a hunk header or a prefixed body line; a
header ends the previous hunk, and no text may stand outside hunks.  Each
returned hunk is a plist with :pin, :boundary, :body, :line (the reply line of
its header) and :number (its 1-based position in the reply)."
  (let* ((text (szum-patch--strip-edge-newlines
                (szum-patch--strip-fence
                 (szum-patch--strip-edge-newlines (or reply "")))))
         (lines (split-string text "\n")))
    (when (string-empty-p text)
      (error "szum-patch: the reply is empty or its Markdown fence is ambiguous"))
    (let ((hunks nil)
          (current nil)
          (line-number 0))
      (dolist (line lines)
        (setq line-number (1+ line-number))
        (let ((header (szum-patch--hunk-header line)))
          (cond
           (header
            (when current
              (push (szum-patch--finish-hunk current) hunks))
            (setq current (list :pin (plist-get header :pin)
                                :boundary (plist-get header :boundary)
                                :body nil
                                :line line-number)))
           ((null current)
            (error "szum-patch: reply line %d is not a hunk header: %S"
                   line-number line))
           ((szum-patch--elision-p line)
            (plist-put current :body
                       (cons 'elide (plist-get current :body))))
           ((szum-patch--body-entry line)
            (plist-put current :body
                       (cons (szum-patch--body-entry line)
                             (plist-get current :body))))
           (t
            (error
             "szum-patch: reply line %d has no hunk line prefix (space, -, +): %S"
             line-number line)))))
      (when current
        (push (szum-patch--finish-hunk current) hunks))
      (setq hunks (nreverse hunks))
      (when (null hunks)
        (error "szum-patch: the reply contains no hunks"))
      (let ((number 0))
        (dolist (hunk hunks)
          (setq number (1+ number))
          (plist-put hunk :number number)))
      hunks)))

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

(defun szum-patch--contents (lines)
  "Return the :content of the line plists in LINES as a vector."
  (vconcat (mapcar (lambda (line) (plist-get line :content))
                   (append lines nil))))

(defun szum-patch--match-starts (contents pattern)
  "Return the start indices where PATTERN matches CONTENTS.

CONTENTS is a vector of line strings and PATTERN a list of line strings.  A
start index matches when the lines at that index, in order, are equal to
PATTERN.  The result has one element per matching run, so overlapping runs are
counted separately; nil means no run and more than one element means the
pattern is ambiguous."
  (let ((line-count (length contents))
        (pattern-length (length pattern))
        (starts nil))
    (when (and (> pattern-length 0)
               (<= pattern-length line-count))
      (dotimes (start (1+ (- line-count pattern-length)))
        (let ((offset 0)
              (matches t))
          (while (and matches (< offset pattern-length))
            (if (string= (aref contents (+ start offset))
                         (nth offset pattern))
                (setq offset (1+ offset))
              (setq matches nil)))
          (when matches
            (push start starts)))))
    (nreverse starts)))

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

(defun szum-patch--replacement (lines start count body)
  "Return the replacement text for the run of LINES at START with COUNT lines.

BODY is the hunk body; its context and added lines are joined by the run's
terminator, and a terminator is appended only when the run's last line had
one.  This keeps a CRLF fragment CRLF and a fragment without a final newline
unchanged at the edges."
  (let* ((terminator (szum-patch--run-terminator lines start count))
         (joined (mapconcat #'identity (szum-patch--added-lines body)
                            (car terminator))))
    (if (cdr terminator)
        (concat joined (car terminator))
      joined)))

(defun szum-patch--fragment-terminator (text)
  "Return the line terminator TEXT uses: \"\\r\\n\" or \"\\n\"."
  (if (string-match "\r\n" text) "\r\n" "\n"))

(defun szum-patch--begin-replacement (body text position buffer)
  "Return the insertion text for a begin hunk with BODY in fragment TEXT.

The added lines are complete lines placed before the fragment.  When the
fragment starts at the beginning of a buffer line, the insertion is just the
terminated added lines.  A fragment that starts mid-line gets a leading
terminator first, so the added lines land on their own lines instead of being
glued onto the text before the fragment.  POSITION is where TEXT starts in
BUFFER, and the terminator follows the fragment's own convention."
  (let ((terminator (szum-patch--fragment-terminator text)))
    (with-current-buffer buffer
      (save-restriction
        (widen)
        (concat (if (and (> position (point-min))
                         (not (eq (char-before position) ?\n)))
                    terminator
                  "")
                (mapconcat #'identity (szum-patch--added-lines body)
                           terminator)
                terminator)))))

(defun szum-patch--end-replacement (body text position buffer)
  "Return the insertion text for an end hunk with BODY, TEXT, POSITION, BUFFER.

POSITION is the 1-based buffer position where TEXT starts.  The added lines go
after the fragment's last line; whether they need a leading or trailing
terminator depends on the text that is already around the end of the fragment
in BUFFER, so a pin that excludes its final newline or ends at end of file
does not leave a blank line or glue the added text to the old last line."
  (let* ((terminator (szum-patch--fragment-terminator text))
         (joined (mapconcat #'identity (szum-patch--added-lines body)
                            terminator))
         (end (+ position (length text))))
    (with-current-buffer buffer
      (save-restriction
        (widen)
        (cond
         ((and (> end (point-min)) (eq (char-before end) ?\n))
          (concat joined terminator))
         ((and (<= end (point-max))
               (memq (char-after end) '(?\n ?\r)))
          (concat terminator joined))
         (t
          (concat terminator joined terminator)))))))

;;; Validation

(defun szum-patch--pin-buffer (pin)
  "Return the live buffer that holds PIN's text.

The pin's :file is visited with `find-file-noselect' (an existing buffer
visiting the file is used instead, so unsaved edits are seen).  Signal the
stale error when the pin has no usable file, position or text, or when the
file is gone."
  (let* ((id (plist-get pin :id))
         (file (plist-get pin :file))
         (position (plist-get pin :pos))
         (text (plist-get pin :text)))
    (unless (and (stringp file)
                 (or (get-file-buffer file) (file-readable-p file))
                 (integerp position)
                 (stringp text))
      (error "szum-patch: fragment %d no longer matches the buffer; the reply is stale"
             id))
    (or (get-file-buffer file)
        (find-file-noselect file t))))

(defun szum-patch--resolve-trailing-space (pin buffer)
  "Return (SPAN . TEXT) for PIN when only its trailing whitespace differs.

The comparison happens at PIN's remembered :pos only: the stored text and the
buffer's slice of the same length, clamped at `point-max', are compared after
`string-trim-right'.  Equal trimmed text means the difference is trailing
whitespace on the pin's last line, which is not code; the buffer's actual span
and text are adopted.  A difference anywhere else, and the same comparison
away from :pos, is not tolerated."
  (let* ((position (plist-get pin :pos))
         (text (plist-get pin :text)))
    (with-current-buffer buffer
      (save-restriction
        (widen)
        (when (and (>= position (point-min))
                   (<= position (point-max)))
          (let* ((limit (min (point-max) (+ position (length text))))
                 (slice (buffer-substring-no-properties position limit))
                 (candidate (string-trim-right slice)))
            (when (and (not (string-empty-p candidate))
                       (string= (string-trim-right text) candidate))
              (let ((end (+ position (length candidate))))
                (cons (cons position end)
                      (buffer-substring-no-properties position end))))))))))

(defun szum-patch--resolve-pin (pin)
  "Return (BUFFER (START . END) TEXT ADOPTED) for PIN, or signal that it is stale.

The stored :text is first looked for exactly at its remembered :pos.  When
that fails it is located again with `szum-pin-locate', whose radius and
unique-occurrence rules cover lines inserted or deleted above the pin.  When
that also fails, a difference of trailing whitespace only is accepted at :pos.
Any other difference, and a text that cannot be relocated, is stale: a real
edit to the goal body must refuse the reply, never be re-anchored.  ADOPTED is
non-nil when the buffer's span and text replace the pin's remembered ones, and
the caller then refreshes the pin."
  (let* ((id (plist-get pin :id))
         (position (plist-get pin :pos))
         (text (plist-get pin :text))
         (length (length text))
         (buffer (szum-patch--pin-buffer pin)))
    (with-current-buffer buffer
      (save-restriction
        (widen)
        (let* ((exact (and (>= position (point-min))
                           (<= (+ position length) (point-max))
                           (cons position (+ position length))))
               (exact-p (and exact
                             (string= (buffer-substring-no-properties
                                       (car exact) (cdr exact))
                                      text)))
               (found (and (not exact-p)
                           (szum-pin-locate text position))))
          (cond
           (exact-p
            (list buffer exact text nil))
           (found
            (list buffer found
                  (buffer-substring-no-properties (car found) (cdr found))
                  t))
           (t
            (let ((tail (szum-patch--resolve-trailing-space pin buffer)))
              (if tail
                  (list buffer (car tail) (cdr tail) t)
                (error
                 "szum-patch: fragment %d no longer matches the buffer; the reply is stale"
                 id))))))))))

(defun szum-patch--pin-current-span (pin buffer)
  "Return the current (START . END) span of PIN's text in BUFFER, or nil.

The remembered position is used when the text is still exactly there;
otherwise the text is located again with `szum-pin-locate'.  Nil means the pin
cannot be placed in the buffer, so it cannot claim a span."
  (let ((position (plist-get pin :pos))
        (text (plist-get pin :text)))
    (with-current-buffer buffer
      (save-restriction
        (widen)
        (cond
         ((and (integerp position)
               (stringp text)
               (>= position (point-min))
               (<= (+ position (length text)) (point-max))
               (string= (buffer-substring-no-properties
                         position (+ position (length text)))
                        text))
          (cons position (+ position (length text))))
         ((and (stringp text) (not (string-empty-p text)))
          (szum-pin-locate text (or position 1)))
         (t nil))))))

(defun szum-patch--check-adopted-spans (board plans)
  "Signal when an adopted PLAN span overlaps a pin PLANS does not name.

A plan is adopted when its goal text was found away from its remembered
position or with a trailing-whitespace difference.  The found span must not
cover text another pin of the same buffer already owns, or it would be
ambiguous which pin the text belongs to.  The pins named by PLANS are compared
through `szum-patch--check-cross-pin-overlap', which uses their resolved
spans; this check covers the remaining pins, resolving their spans first so a
drifted neighbour is compared at its current place, not at its stale :pos."
  (let ((planned (mapcar (lambda (plan) (plist-get plan :id)) plans)))
    (dolist (plan plans)
      (when (plist-get plan :adopted)
        (let* ((buffer (plist-get plan :buffer))
               (start (plist-get plan :position))
               (end (+ start (plist-get plan :length)))
               (file (buffer-file-name buffer)))
          (dolist (pin (szum-pinboard-pins board))
            (let ((other-id (plist-get pin :id)))
              (when (and (not (memql other-id planned))
                         (stringp file)
                         (equal (plist-get pin :file) file))
                (let ((span (szum-patch--pin-current-span pin buffer)))
                  (when (and span
                             (< start (cdr span))
                             (< (car span) end))
                    (error
                     "szum-patch: the resolved span of goal %d overlaps fragment %d in %s; the reply is stale"
                     (plist-get plan :id) other-id
                     (buffer-name buffer))))))))))))

(defun szum-patch--check-sentinel (number id replacement)
  "Signal when REPLACEMENT would put a draft sentinel line into fragment ID.

A fragment line starting with \"@@ szum \" would be taken for a draft delimiter
by `szum-draft-build', so a hunk that creates one is refused before any edit
rather than leaving the draft unrenderable."
  (dolist (line (split-string replacement "\n"))
    (when (string-prefix-p "@@ szum " line)
      (error
       "szum-patch: hunk %d would put a draft delimiter line into fragment %d"
       number id))))

(defun szum-patch--hunk-plan (hunk id lines contents text buffer position)
  "Return the buffer edit that HUNK asks for in a fragment with TEXT.

ID names the fragment; LINES is its line vector, CONTENTS the line strings,
BUFFER and POSITION the fragment's live buffer and start.  Signal when a
non-boundary hunk does not match exactly one line-aligned run.  The result
plist carries :hunk, the absolute :start-pos and :end-pos of the edit, its
:replacement text and its :delta, the length change."
  (let ((number (plist-get hunk :number))
        (boundary (plist-get hunk :boundary))
        (body (plist-get hunk :body)))
    (if boundary
        (let* ((begin (eq boundary 'begin))
               (offset (if begin 0 (length text)))
               (replacement (if begin
                                (szum-patch--begin-replacement
                                 body text position buffer)
                              (szum-patch--end-replacement
                               body text position buffer))))
          (szum-patch--check-sentinel number id replacement)
          (list :hunk hunk
                :start-pos (+ position offset)
                :end-pos (+ position offset)
                :delta (length replacement)
                :replacement replacement))
      (let* ((pattern (szum-patch--pattern body))
             (starts (szum-patch--match-starts contents pattern)))
        (cond
         ((null starts)
          (error
           "szum-patch: hunk %d does not match exactly one place in fragment %d"
           number id))
         ((cdr starts)
          (error
           "szum-patch: hunk %d does not match exactly one place in fragment %d"
           number id))
         (t
          (let* ((start (car starts))
                 (count (length pattern))
                 (start-offset (plist-get (aref lines start) :start))
                 (end-offset (if (< (+ start count) (length lines))
                                 (plist-get (aref lines (+ start count)) :start)
                               (length text)))
                 (replacement (szum-patch--replacement
                               lines start count body)))
            (szum-patch--check-sentinel number id replacement)
            (list :hunk hunk
                  :start-pos (+ position start-offset)
                  :end-pos (+ position end-offset)
                  :delta (- (length replacement)
                            (- end-offset start-offset))
                  :replacement replacement))))))))

(defun szum-patch--check-overlap (id plans)
  "Signal when the hunk PLANS of fragment ID overlap.

The plans are compared by their line-aligned buffer spans, from the start of
the fragment upwards; a neighbour that starts before the previous one ends
overlaps it.  Adjacent hunks, a begin hunk and a hunk starting at the fragment
start, and an end hunk and a hunk ending at the fragment end do not overlap."
  (let ((sorted (sort (copy-sequence plans)
                      (lambda (a b)
                        (let ((a-start (plist-get a :start-pos))
                              (b-start (plist-get b :start-pos)))
                          (cond ((< a-start b-start) t)
                                ((> a-start b-start) nil)
                                (t (< (plist-get a :end-pos)
                                      (plist-get b :end-pos))))))))
        (previous nil))
    (dolist (plan sorted)
      (when (and previous
                 (< (plist-get plan :start-pos)
                    (plist-get previous :end-pos)))
        (error "szum-patch: hunk %d overlaps another hunk for fragment %d"
               (plist-get (plist-get plan :hunk) :number) id))
      (setq previous plan))))

(defun szum-patch--check-cross-pin-overlap (plans)
  "Signal when the validated PLANs of different pins can claim the same text.

Each hunk is line-aligned inside its own pin, so pins that do not overlap
normally touch disjoint text.  Two cases still interfere in one buffer: plans
whose spans overlap (a pinboard with overlapping pins, which the applier must
not rely on), and empty insertions at the same position from different pins,
such as an end hunk on goal A exactly where a begin hunk on goal B starts.
The order of such insertions would depend on hunk numbers, and one pin's
re-read span would absorb the other pin's text.  Refuse both, so the whole
reply is rejected before any buffer is edited."
  (dolist (buffer (delete-dups (mapcar (lambda (plan) (plist-get plan :buffer))
                                       plans)))
    (let (records)
      (dolist (plan plans)
        (when (eq (plist-get plan :buffer) buffer)
          (dolist (hunk (plist-get plan :hunks))
            (push (list (plist-get hunk :start-pos)
                        (plist-get hunk :end-pos)
                        (plist-get plan :id)
                        (plist-get (plist-get hunk :hunk) :number))
                  records))))
      (setq records (nreverse records))
      (let ((rest records))
        (while rest
          (dolist (other (cdr rest))
            (let* ((one (car rest))
                   (one-start (nth 0 one))
                   (one-end (nth 1 one))
                   (other-start (nth 0 other))
                   (other-end (nth 1 other))
                   (one-pin (nth 2 one))
                   (other-pin (nth 2 other)))
              (unless (equal one-pin other-pin)
                (cond
                 ((and (< one-start one-end)
                       (< other-start other-end)
                       (< one-start other-end)
                       (< other-start one-end))
                  (error
                   "szum-patch: hunk %d of goal %d and hunk %d of goal %d overlap in buffer %s"
                   (nth 3 one) one-pin (nth 3 other) other-pin
                   (buffer-name buffer)))
                 ((and (= one-start one-end)
                       (= other-start other-end)
                       (= one-start other-start))
                  (error
                   "szum-patch: hunk %d of goal %d and hunk %d of goal %d insert at the same position in buffer %s"
                   (nth 3 one) one-pin (nth 3 other) other-pin
                   (buffer-name buffer)))))))
          (setq rest (cdr rest)))))))

(defun szum-patch--validate-pin (id hunks fragments render targets)
  "Validate every HUNK of fragment ID against FRAGMENTS and RENDER.

HUNKS is the list of parsed hunks naming ID, FRAGMENTS the render record's
fragments.  TARGETS is the request's goal pin id list, or nil to accept any
goal.  The goal is resolved against its live buffer first, see
`szum-patch--resolve-pin', and its hunks are matched against the resolved span
and text, not the remembered plist values.  Signal when the fragment is
unknown, is not a goal, is a goal outside TARGETS, is stale, does not match a
hunk exactly once, or when its hunks overlap.  Return the pin plan that the
application phase uses, with the validated hunk plans and :adopted when the
buffer's span and text replace the pin's remembered ones."
  (let* ((board (szum-draft-render-board render))
         (fragment (seq-find (lambda (candidate)
                               (equal (plist-get candidate :pin) id))
                             fragments))
         (first-hunk (car hunks)))
    (unless fragment
      (error "szum-patch: hunk %d names unknown fragment %d"
             (plist-get first-hunk :number) id))
    (let ((pin (szum-pinboard-find board id)))
      (unless pin
        (error "szum-patch: hunk %d names unknown fragment %d"
               (plist-get first-hunk :number) id))
      (unless (eq (or (plist-get pin :kind)
                      (plist-get fragment :kind))
                  'goal)
        (error "szum-patch: hunk %d edits read-only fragment %d"
               (plist-get first-hunk :number) id))
      (when (and targets (not (memql id targets)))
        (error
         "szum-patch: hunk %d edits goal %d, which the request does not name"
         (plist-get first-hunk :number) id))
      (let* ((resolution (szum-patch--resolve-pin pin))
             (buffer (nth 0 resolution))
             (span (nth 1 resolution))
             (text (nth 2 resolution))
             (adopted (nth 3 resolution))
             (position (car span))
             (lines (szum-patch--lines text))
             (contents (szum-patch--contents lines))
             (plans nil)
             (delta 0))
        (dolist (hunk hunks)
          (let ((plan (szum-patch--hunk-plan
                       hunk id lines contents text buffer position)))
            (setq delta (+ delta (plist-get plan :delta)))
            (push plan plans)))
        (setq plans (nreverse plans))
        (szum-patch--check-overlap id plans)
        (list :id id
              :pin pin
              :fragment fragment
              :buffer buffer
              :position position
              :text text
              :length (length text)
              :adopted adopted
              :hunks plans
              :delta delta)))))

(defun szum-patch--validate (hunks render &optional targets)
  "Validate HUNKS against RENDER and return the plans of the goal pins.

Every reply hunk is checked before anything is edited: the pin must exist in
the render, must be a goal, must be one of TARGETS when that list is non-nil,
must still resolve in its live buffer (exactly at its remembered position, by
a unique relocation, or by a trailing-whitespace-only difference), must match
the reply exactly once, and the hunks of one pin must not overlap.  Hunks of
different pins in one buffer must not overlap or insert at the same position,
and a resolved span adopted for the reply must not overlap another pin.  A
violation anywhere refuses the whole reply."
  (let ((fragments (szum-draft-render-fragments render))
        (plans nil))
    (dolist (id (seq-uniq (mapcar (lambda (hunk) (plist-get hunk :pin))
                                  hunks)))
      (let ((pin-hunks (seq-filter (lambda (hunk)
                                     (equal (plist-get hunk :pin) id))
                                   hunks)))
        (push (szum-patch--validate-pin id pin-hunks fragments render targets)
              plans)))
    (let ((plans (nreverse plans)))
      (szum-patch--check-adopted-spans (szum-draft-render-board render) plans)
      (szum-patch--check-cross-pin-overlap plans)
      plans)))

;;; Application

(defun szum-patch--edit-before-p (a b)
  "Return non-nil when edit A must be applied before edit B.

Edits are applied from the end of the buffer backwards, so a higher start
comes first.  At the same start a replacement must run before an empty
boundary insertion, or the insertion would be deleted with the old span; and
at the same start and span a later hunk runs first, which leaves the earlier
hunk's lines in front."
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
hunk number and breaks ties between equal spans."
  (let (groups)
    (dolist (plan plans)
      (let* ((buffer (plist-get plan :buffer))
             (cell (assq buffer groups)))
        (unless cell
          (setq cell (cons buffer nil))
          (push cell groups))
        (dolist (hunk (plist-get plan :hunks))
          (setcdr cell
                  (cons (list (plist-get hunk :start-pos)
                              (plist-get hunk :end-pos)
                              (plist-get hunk :replacement)
                              (plist-get (plist-get hunk :hunk) :number))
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

(defun szum-patch--edits-before (groups buffer position &optional own-numbers)
  "Return the total length delta of the edits of GROUPS in BUFFER before POSITION.

GROUPS is the per-buffer edit list built by `szum-patch--collect-edits'.
POSITION is an original buffer position.  An edit that started before it moves
it, and so does an empty insertion exactly at it: the inserted text goes
before whatever stood at POSITION.  OWN-NUMBERS are the reply hunk numbers of
the pin that POSITION belongs to; that pin's own hunks (including its begin
insertion at POSITION) are not a shift of its start."
  (let ((group (assq buffer groups))
        (delta 0))
    (when group
      (dolist (edit (cdr group))
        (let ((start (nth 0 edit))
              (end (nth 1 edit))
              (number (nth 3 edit)))
          (when (and (not (memq number own-numbers))
                     (or (< start position)
                         (and (= start position) (= start end))))
            (setq delta (+ delta
                           (- (length (nth 2 edit)) (- end start))))))))
    delta))

(defun szum-patch--pin-updates (board plans groups)
  "Return the new span and text of every pin GROUPS touched.

Each result is (ID . (POS . TEXT)).  For a goal pin named by PLANS, its own
hunks add their deltas to its end and every edit before it in the same buffer
shifts the whole span, so POS moves too; TEXT is read back from the edited
buffer.  Every other pin in an edited buffer moves by the edits before it and
keeps its text: a goal pin earlier in the same file shifts it, and a stale
position there would make the next reply against that pin look stale."
  (let ((affected (mapcar (lambda (plan) (plist-get plan :id)) plans))
        (file-buffers nil)
        (updates nil))
    (dolist (group groups)
      (let ((file (buffer-file-name (car group))))
        (when file
          (push (cons file (car group)) file-buffers))))
    (dolist (pin (szum-pinboard-pins board))
      (let ((id (plist-get pin :id))
            (position (plist-get pin :pos))
            (file (plist-get pin :file)))
        (if (memql id affected)
            (let* ((plan (seq-find (lambda (candidate)
                                     (equal (plist-get candidate :id) id))
                                   plans))
                   (buffer (plist-get plan :buffer))
                   (start-position (plist-get plan :position))
                   (own-numbers (mapcar (lambda (hunk)
                                          (plist-get (plist-get hunk :hunk)
                                                     :number))
                                        (plist-get plan :hunks)))
                   (shift (szum-patch--edits-before
                           groups buffer start-position own-numbers))
                   (start (+ start-position shift))
                   (end (+ start-position (plist-get plan :length)
                           shift (plist-get plan :delta))))
              (when (< end start)
                (error "szum-patch: fragment %d was shortened past its start"
                       id))
              (push (cons id
                          (cons start
                                (with-current-buffer buffer
                                  (save-restriction
                                    (widen)
                                    (buffer-substring-no-properties
                                     start end)))))
                    updates))
          (when (and (stringp file) (integerp position))
            (let ((cell (assoc file file-buffers)))
              (when cell
                (push (cons id
                            (cons (+ position
                                     (szum-patch--edits-before
                                      groups (cdr cell) position))
                                  nil))
                      updates)))))))
    (nreverse updates)))

(defun szum-patch--update-pins (board plans groups)
  "Store the re-read spans of the pins touched by GROUPS in BOARD.

The pinboard is the source of truth, so each affected pin plist is replaced in
the board's own pin list; the board object itself is kept, because the draft
buffer holds a reference to it.  A pin whose text did not change keeps its
:text and :stale; a goal pin named by PLANS gets both re-read and its stale
flag cleared."
  (let ((updates (szum-patch--pin-updates board plans groups))
        (cell (szum-pinboard-pins board)))
    (while cell
      (let ((update (assoc (plist-get (car cell) :id) updates)))
        (when update
          (let ((updated (copy-sequence (car cell))))
            (plist-put updated :pos (car (cdr update)))
            (when (cdr (cdr update))
              (plist-put updated :text (cdr (cdr update)))
              (plist-put updated :stale nil))
            (setcar cell updated))))
      (setq cell (cdr cell)))))

(defun szum-patch--draft-buffer (board)
  "Return the draft buffer rendered from BOARD, or nil when there is none.

The draft buffer is found through the render it stores, not through its name,
so this file does not duplicate `szum-draft' internals.  A workspace match is
accepted as well, in case the caller holds a freshly built render for the same
board."
  (seq-find
   (lambda (buffer)
     (and (buffer-live-p buffer)
          (let ((stored (buffer-local-value 'szum-draft--render buffer)))
            (and stored
                 (let ((stored-board (szum-draft-render-board stored)))
                   (or (eq stored-board board)
                       (equal (szum-pinboard-workspace stored-board)
                              (szum-pinboard-workspace board))))))))
   (buffer-list)))

(defun szum-patch--refresh-draft (board)
  "Rebuild the draft buffer rendered from BOARD, when one exists.

The draft is generated, never edited by hand, so it is re-rendered from the
adjusted pins; the board and its pins have already been saved."
  (let ((draft (szum-patch--draft-buffer board)))
    (when draft
      (with-current-buffer draft
        (szum-draft-install (szum-draft-build board))))))

(defun szum-patch-apply-reply (reply render &optional targets)
  "Apply REPLY, a hunks-only patch, to the goal fragments of RENDER.

RENDER is the `szum-draft-render' the request was built from.  TARGETS, when
non-nil, is the list of goal pin ids the request names: a hunk that names any
other goal is a protocol violation and refuses the whole reply.  TARGETS nil
keeps the default of accepting any goal in RENDER.  REPLY may be wrapped in
one Markdown code fence; anything else must be, line by line, either a hunk
header

  @@ szum hunk ID
  @@ szum hunk ID begin
  @@ szum hunk ID end

or a body line prefixed with one space (context), \"-\" (removed) or \"+\"
\(added), or the elision marker \"...\" as the first and/or last body line.  A
`begin'/`end' hunk must be all added lines and inserts at the fragment's
beginning or end; every other hunk must contain context or removed lines and
match exactly one line-aligned run of the fragment.

Validation comes first and edits nothing: it parses the reply, checks that
every named fragment exists in RENDER, is a goal and, when TARGETS is non-nil,
is named by the request, resolves each goal against its live buffer (exactly at
its remembered position, else by a unique relocation, else by a
trailing-whitespace-only difference there) and refuses one whose body really
changed, matches the hunks against the resolved span and text, refuses
overlapping hunks of one fragment, refuses hunks of different fragments in one
buffer that overlap or insert at the same position, refuses an adopted span
that would overlap another pin, and checks that every target buffer is
writable.  Only then is the validated reply applied, through
`szum-transform-replace-spans': one atomic call per buffer, so a single undo
restores a buffer and a validation failure leaves every buffer untouched.

The atomicity is per buffer, not across buffers: a reply may touch several
files, and if a later apply did fail despite validation, the buffers changed
before it stay changed.  Files are never written; buffers stay modified and
unsaved.

After applying, every pin of BOARD that the edits touched is re-anchored: a
goal pin named by the reply gets its new text and position, including one whose
span was adopted from the buffer, and any other pin in an edited buffer moves
by the edits before it so its remembered position stays correct.  The board is
saved, and a draft for BOARD is rebuilt when one exists.

Return nil on success.  Signal a plain `error', never `user-error', for every
protocol violation: the model is at fault, not the user."
  (let* ((hunks (szum-patch--parse reply))
         (plans (szum-patch--validate hunks render targets))
         (groups (szum-patch--collect-edits plans)))
    (szum-patch--check-writable groups)
    (dolist (group groups)
      (szum-transform-replace-spans
       (car group)
       (mapcar (lambda (edit)
                 (list (nth 0 edit) (nth 1 edit) (nth 2 edit)))
               (cdr group))))
    (let ((board (szum-draft-render-board render)))
      (szum-patch--update-pins board plans groups)
      (szum-pinboard-save board)
      (szum-patch--refresh-draft board)))
  nil)

(provide 'szum-patch)
;;; szum-patch.el ends here

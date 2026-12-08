;;; szum-instruments-tests.el --- Tests for szum-instruments  -*- lexical-binding: t; -*-

;;; Commentary:

;; End-to-end tests for the pinboard instruments, with the HTTP transport
;; stubbed so no network access is needed.  `szum-test-helpers' supplies the
;; transport stub, the response bodies, the message capture and the cleanup
;; helpers.
;;
;; They cover the deterministic render order, pin re-anchoring and staleness,
;; the refusal of a reply that touches a read-only fragment, applying an edit
;; to the buffer but not the file on disk, hole detection, the in-flight send
;; guard, and the pre-flight hole check of a fill request.

;;; Code:

(require 'ert)
(require 'cl-lib)
(require 'subr-x)
(require 'szum-instruments)
(require 'szum-test-helpers)

;;; Fixtures

(defvar szum-instruments-tests--workspace nil
  "Temporary workspace directory of the test in progress, with a trailing slash.")

(defconst szum-instruments-tests--file-name "main.el"
  "Name of the source file the fixtures pin fragments from.")

(defvar szum-instruments-tests--callbacks nil
  "Success callbacks captured by `szum-instruments-tests--capturing-transport'.")

(defun szum-instruments-tests--file (&optional name)
  "Return the absolute name of the fixture file NAME, main.el by default."
  (expand-file-name (or name szum-instruments-tests--file-name)
                    szum-instruments-tests--workspace))

(defun szum-instruments-tests--open (&optional name)
  "Visit the fixture file NAME, main.el by default, and return its buffer."
  (find-file-noselect (szum-instruments-tests--file name)))

(defun szum-instruments-tests--line-bounds (line)
  "Return (BEG . END) of LINE, 1-based, in the current buffer."
  (save-excursion
    (goto-char (point-min))
    (forward-line (1- line))
    (cons (line-beginning-position) (line-end-position))))

(defun szum-instruments-tests--add-pin (kind line)
  "Add a KIND pin for LINE of the current buffer and return the pin."
  (let ((bounds (szum-instruments-tests--line-bounds line)))
    (szum-pinboard-add (szum-pinboard-current) kind (buffer-file-name)
                       (car bounds) (cdr bounds))))

(defun szum-instruments-tests--cleanup (workspace)
  "Remove the buffers and files a test created in WORKSPACE."
  (szum-test-reset)
  (setq szum-instruments-tests--callbacks nil)
  (szum-test-clean-result-buffer)
  (dolist (name '("*szum draft*" "*szum consult*"))
    (let ((buffer (get-buffer name)))
      (when buffer (kill-buffer buffer))))
  (dolist (buffer (buffer-list))
    (let ((file (buffer-file-name buffer)))
      (when (and file (string-prefix-p workspace file))
        (with-current-buffer buffer
          (set-buffer-modified-p nil))
        (kill-buffer buffer))))
  (szum-pinboard-clear-cache)
  (when (file-directory-p workspace)
    (delete-directory workspace t)))

(defmacro szum-instruments-tests--with-workspace (files &rest body)
  "Run BODY in a temporary workspace holding FILES.
FILES is a list of (NAME . CONTENT) pairs.  The workspace contains a .git
marker, so a file created there resolves to it as its pinboard workspace."
  (declare (indent 1))
  `(let ((szum-instruments-tests--workspace
          (file-name-as-directory
           (make-temp-file "szum-instruments-test-" t))))
     (unwind-protect
         (progn
           (make-directory
            (expand-file-name ".git" szum-instruments-tests--workspace) t)
           (dolist (file ,files)
             (with-temp-file
                 (expand-file-name (car file) szum-instruments-tests--workspace)
               (insert (cdr file))))
           ,@body)
       (szum-instruments-tests--cleanup
        szum-instruments-tests--workspace))))

(defmacro szum-instruments-tests--with-transport (transport &rest body)
  "Run BODY with the HTTP transport stub TRANSPORT and a fake secret."
  (declare (indent 1))
  `(progn
     (szum-test-reset)
     (setq szum-instruments-tests--callbacks nil)
     (cl-letf (((symbol-function 'szum-llm-require-secret)
                (lambda (_name) "test-key"))
               (szum-llm-http-function ,transport))
       ,@body)))

(defun szum-instruments-tests--capturing-transport ()
  "Return a transport that records requests and defers every reply.

Each success callback is pushed onto `szum-instruments-tests--callbacks'
instead of being called, so a test can exercise the asynchronous path: the
send returns first and the reply is applied afterwards."
  (lambda (_url _headers body on-success _on-error)
    (setq szum-test-transport-count (1+ szum-test-transport-count))
    (setq szum-test-requests
          (append szum-test-requests
                  (list (szum-llm-parse-json
                         (decode-coding-string body 'utf-8)))))
    (push on-success szum-instruments-tests--callbacks)))

(defun szum-instruments-tests--foreign-goal-buffer ()
  "Create a second workspace whose goal pin has the same id, 1.

Return (BUFFER . DIRECTORY); the caller must kill BUFFER and delete DIRECTORY.
The pinned text differs from the main fixture, so a request resolved against
the wrong workspace is visible instead of being silently accepted."
  (let* ((directory (file-name-as-directory
                     (make-temp-file "szum-instruments-foreign-" t)))
         (file (expand-file-name szum-instruments-tests--file-name directory)))
    (make-directory (expand-file-name ".git" directory) t)
    (with-temp-file file
      (insert "OTHER goal body\nOTHER context\n"))
    (let ((buffer (find-file-noselect file)))
      (with-current-buffer buffer
        (szum-instruments-tests--add-pin 'goal 1))
      (cons buffer directory))))

(defun szum-instruments-tests--render-text (board)
  "Return the draft text rendered from BOARD without showing a buffer."
  (with-temp-buffer
    (szum-draft-install (szum-draft-build board))
    (buffer-string)))

(defun szum-instruments-tests--has-face-p (position face)
  "Return non-nil when FACE is one of the faces applied at POSITION."
  (let ((faces (get-text-property position 'face)))
    (cond ((null faces) nil)
          ((listp faces) (memq face faces))
          (t (eq face faces)))))

(defun szum-instruments-tests--system (request)
  "Return the system prompt of REQUEST for either wire format."
  (or (alist-get 'system request)
      (alist-get 'content (car (alist-get 'messages request)))))

(defun szum-instruments-tests--user (request)
  "Return the user message of REQUEST for either wire format."
  (alist-get 'content (car (last (alist-get 'messages request)))))

(defun szum-instruments-tests--draft ()
  "Return the draft buffer a request created, or nil."
  (get-buffer "*szum draft*"))

(defun szum-instruments-tests--result-text ()
  "Return the text of the shared result buffer, or nil when absent."
  (let ((buffer (get-buffer "*szum-transform result*")))
    (and buffer
         (with-current-buffer buffer
           (buffer-string)))))

;;; Rendering

(ert-deftest szum-instruments-test-render-order-deterministic ()
  ;; Persistent pins come first, then context pins, then goals; each group in
  ;; insertion order.  Two builds of the same pinboard are byte-identical.
  (szum-instruments-tests--with-workspace
      '(("main.el" .
         "AAA persistent\nBBB context one\nCCC context two\nDDD goal one\nEEE goal two\nFFF late\nGGG region goal\nHHH region context\nIII region persistent\n(defun sample ()\n  nil)\n"))
    (let ((buffer (szum-instruments-tests--open)))
      (unwind-protect
          (with-current-buffer buffer
            (let ((board (szum-pinboard-current)))
              (szum-instruments-tests--add-pin 'persistent 1)
              (szum-instruments-tests--add-pin 'context 3)
              (szum-instruments-tests--add-pin 'context 2)
              (szum-instruments-tests--add-pin 'goal 5)
              (szum-instruments-tests--add-pin 'goal 4)
              (let ((first (szum-instruments-tests--render-text board))
                    (second (szum-instruments-tests--render-text board)))
                (should (equal first second))
                (let ((last -1))
                  (dolist (fragment '("AAA persistent" "CCC context two"
                                      "BBB context one" "EEE goal two"
                                      "DDD goal one"))
                    (let ((position (string-match (regexp-quote fragment)
                                                  first)))
                      (should position)
                      (should (> position last))
                      (setq last position))))
                (should (string-match-p "@@ szum fragment 1 persistent"
                                        first))
                (should (string-match-p "@@ szum fragment 4 goal" first)))
              ;; A pin change re-renders the draft buffer that already exists,
              ;; and the rebuild moves its tick, so an in-flight reply becomes
              ;; stale instead of applying to the changed board.
              (szum-draft-show board)
              (let ((draft (szum-instruments-tests--draft)))
                (should draft)
                (let ((tick (with-current-buffer draft
                              (buffer-chars-modified-tick))))
                  (szum-test-activate-region
                   (car (szum-instruments-tests--line-bounds 6))
                   (cdr (szum-instruments-tests--line-bounds 6)))
                  (call-interactively #'szum-insert-goal)
                  (with-current-buffer draft
                    (should (string-match-p "@@ szum fragment 6 goal"
                                            (buffer-string)))
                    (should (string-match-p "FFF late" (buffer-string)))
                    (should-not (= tick
                                   (buffer-chars-modified-tick)))))
                ;; Region-taking pin commands consume the region and clear its
                ;; highlight; a defun taken at point has none to clear.
                (dolist (case '((szum-insert-goal goal 7 "GGG region goal")
                                (szum-pin-region context 8 "HHH region context")
                                (szum-pin-context persistent 9 "III region persistent")))
                  (let ((command (nth 0 case))
                        (kind (nth 1 case))
                        (line (nth 2 case))
                        (text (nth 3 case)))
                    (szum-test-activate-region
                     (car (szum-instruments-tests--line-bounds line))
                     (cdr (szum-instruments-tests--line-bounds line)))
                    (should (use-region-p))
                    (call-interactively command)
                    (should-not mark-active)
                    (should (cl-find-if
                             (lambda (pin) (eq (plist-get pin :kind) kind))
                             (szum-pinboard-pins (szum-pinboard-current))))
                    (with-current-buffer draft
                      (should (string-match-p (regexp-quote text)
                                              (buffer-string))))))
                ;; A defun at point is captured without an active region.
                (goto-char (point-min))
                (search-forward "(defun sample")
                (forward-line 1)
                (search-forward "nil")
                (deactivate-mark)
                (should-not mark-active)
                (call-interactively #'szum-insert-goal)
                (should-not mark-active)
                (should (cl-find-if
                         (lambda (pin)
                           (string-match-p "defun sample"
                                           (plist-get pin :text)))
                         (szum-pinboard-pins (szum-pinboard-current)))))))
        (set-buffer-modified-p nil)))))

;;; Draft faces

(ert-deftest szum-instruments-test-goal-fragments-highlighted ()
  ;; Goal fragments are the fragments the model may change, so the draft
  ;; highlights their header lines and leaves their bodies and every context
  ;; fragment unhighlighted.  The face is a text property only: the rendered
  ;; characters and the recorded tick stay those of the built rendering.
  (szum-instruments-tests--with-workspace
      '(("main.el" . "CONTEXT read-only\nGOAL changeable\n"))
    (let ((buffer (szum-instruments-tests--open)))
      (unwind-protect
          (with-current-buffer buffer
            (szum-instruments-tests--add-pin 'context 1)
            (szum-instruments-tests--add-pin 'goal 2)
            (let* ((board (szum-pinboard-current))
                   (render (szum-draft-build board))
                   (fragments (szum-draft-render-fragments render))
                   (context (cl-find-if (lambda (fragment)
                                          (eq (plist-get fragment :kind) 'context))
                                        fragments))
                   (goal (cl-find-if (lambda (fragment)
                                       (eq (plist-get fragment :kind) 'goal))
                                     fragments)))
              (with-temp-buffer
                (szum-draft-install render)
                ;; The goal header line carries the face, its body does not.
                (should (szum-instruments-tests--has-face-p
                         (plist-get goal :begin) 'szum-draft-goal))
                (should (szum-instruments-tests--has-face-p
                         (+ 2 (plist-get goal :begin)) 'szum-draft-goal))
                (goto-char (plist-get goal :begin))
                (should (search-forward "GOAL changeable" nil t))
                (should-not (szum-instruments-tests--has-face-p
                             (match-beginning 0) 'szum-draft-goal))
                (should-not (szum-instruments-tests--has-face-p
                             (1- (plist-get goal :end)) 'szum-draft-goal))
                ;; The header keeps its button and pin data.
                (should (eq 'szum-draft-pin
                            (button-type (button-at (plist-get goal :begin)))))
                ;; The context fragment is untouched, header and body.
                (should-not (szum-instruments-tests--has-face-p
                             (plist-get context :begin) 'szum-draft-goal))
                (goto-char (plist-get context :begin))
                (should (search-forward "CONTEXT read-only" nil t))
                (should-not (szum-instruments-tests--has-face-p
                             (match-beginning 0) 'szum-draft-goal))
                (should (= (buffer-chars-modified-tick)
                           (szum-draft-render-tick render)))
                (let ((tick (buffer-chars-modified-tick)))
                  (add-face-text-property (point-min) (point-max)
                                          'szum-draft-goal)
                  (should (= tick (buffer-chars-modified-tick)))))))
        (set-buffer-modified-p nil)))))

;;; Re-anchoring and staleness

(ert-deftest szum-instruments-test-reanchor-and-stale ()
  ;; A pin follows its text when the file shifts, and is reported stale but
  ;; kept when the text disappears.
  (szum-instruments-tests--with-workspace
      '(("main.el" . "header\nTARGET text\nfooter\n"))
    (let ((buffer (szum-instruments-tests--open)))
      (unwind-protect
          (with-current-buffer buffer
            (let* ((board (szum-pinboard-current))
                   (pin (szum-instruments-tests--add-pin 'goal 2))
                   (start (plist-get pin :pos)))
              (should (equal (plist-get pin :text) "TARGET text"))
              ;; Shift the text down by inserting above it.
              (goto-char (point-min))
              (insert "0123456789\n")
              (let ((moved (szum-pin-resolve pin)))
                (should (= (plist-get moved :pos) (+ start 11)))
                (should-not (plist-get moved :stale)))
              ;; Remove the pinned text: stale, not dropped.
              (goto-char (point-min))
              (let ((end (search-forward "TARGET text")))
                (delete-region (- end 11) end))
              (let ((missing (szum-pin-resolve pin)))
                (should (eq (plist-get missing :stale) 'missing)))
              (should (szum-pinboard-find board (plist-get pin :id)))))
        (set-buffer-modified-p nil)))))

(ert-deftest szum-instruments-test-send-resolves-shifted-pin ()
  ;; A pin keeps the :pos it had when it was added and its in-memory :stale
  ;; flag stays nil, so a send must re-resolve the board before rendering: a
  ;; pin shifted by an inserted line is rendered and sent where its text now
  ;; is instead of being refused as stale.
  (szum-instruments-tests--with-workspace
      '(("main.el" . "first line\nDEFINE goal body\n"))
    (let ((buffer (szum-instruments-tests--open)))
      (unwind-protect
          (with-current-buffer buffer
            (let* ((board (szum-pinboard-current))
                   (goal (szum-instruments-tests--add-pin 'goal 2))
                   (opening "inserted line\n")
                   (new-pos (+ (plist-get goal :pos) (length opening))))
              (goto-char (point-min))
              (insert opening)
              (szum-instruments-tests--with-transport
               (szum-instruments-tests--capturing-transport)
               ;; No stale error: the shifted pin resolves before the send.
               (szum-instruments-send 'refine (plist-get goal :id) "opus-5.5")
               (let ((resolved (szum-pinboard-find board (plist-get goal :id))))
                 (should (= (plist-get resolved :pos) new-pos))
                 (should-not (plist-get resolved :stale)))
               ;; The draft header shows the live position, and the rendered
               ;; draft and the request carry the current pinned text.
               (with-current-buffer (szum-instruments-tests--draft)
                 (should (string-match-p
                          (format "main.el:%d-%d" new-pos new-pos)
                          (buffer-string)))
                 (should (string-match-p "DEFINE goal body"
                                         (buffer-string))))
               (should (string-match-p
                        "DEFINE goal body"
                        (szum-instruments-tests--user
                         (car (last szum-test-requests)))))
               ;; The re-resolved position was saved with the board.
               (let ((pinboard-file
                      (expand-file-name ".szum/pinboard.eld"
                                        szum-instruments-tests--workspace)))
                 (should (file-exists-p pinboard-file))
                 (with-temp-buffer
                   (insert-file-contents pinboard-file)
                   (should (string-match-p (format ":pos %d" new-pos)
                                           (buffer-string)))))
               (with-current-buffer (szum-instruments-tests--draft)
                 (szum-transform-cancel)))))
        (set-buffer-modified-p nil)))))

;;; Reply validation

(ert-deftest szum-instruments-test-reply-refused-whole ()
  ;; A reply whose second hunk edits a context pin is refused whole: the reply
  ;; is shown and the buffer is byte-identical.
  (szum-instruments-tests--with-workspace
      '(("main.el" . "DEFINE goal body\nCONTEXT read-only\n"))
    (let ((buffer (szum-instruments-tests--open)))
      (unwind-protect
          (with-current-buffer buffer
            (let* ((goal (szum-instruments-tests--add-pin 'goal 1))
                   (context (szum-instruments-tests--add-pin 'context 2))
                   (reply (concat
                           (format "@@ szum hunk %d\n" (plist-get goal :id))
                           "-DEFINE goal body\n"
                           "+DEFINE goal body refined\n"
                           (format "@@ szum hunk %d\n" (plist-get context :id))
                           "-CONTEXT read-only\n"
                           "+CONTEXT changed\n")))
              (should (equal (plist-get goal :stale) nil))
              (let ((before (buffer-string)))
                (szum-instruments-tests--with-transport
                 (szum-test-transport 'anthropic (list reply))
                 (szum-test-with-messages
                  (szum-instruments-send 'refine (plist-get goal :id)
                                         "opus-5.5")))
                (should (= 1 szum-test-transport-count))
                (should (equal (buffer-string) before))
                (should (equal (buffer-string)
                               "DEFINE goal body\nCONTEXT read-only\n"))
                (should (string-match-p "could not apply"
                                        (or szum-test-last-message "")))
                (let ((result (szum-instruments-tests--result-text)))
                  (should result)
                  (should (string-match-p "szum hunk" result)))
                (let ((draft (szum-instruments-tests--draft)))
                  (should draft)
                  (should-not (buffer-local-value 'szum-transform--pending
                                                  draft))))))
        (set-buffer-modified-p nil)))))

(ert-deftest szum-instruments-test-apply-edits-buffer-not-file ()
  ;; A valid goal hunk changes the visited buffer and leaves the file alone;
  ;; the buffer stays modified until the user saves or undoes.  The reply is
  ;; delivered after `szum-instruments-send' has returned, as the real
  ;; asynchronous transport does, and the resend goes through `szum-send'
  ;; from another workspace's buffer, which must still resolve the draft.
  (szum-instruments-tests--with-workspace
      '(("main.el" . "DEFINE goal body\n"))
    (let ((buffer (szum-instruments-tests--open))
          (file (szum-instruments-tests--file))
          (foreign (szum-instruments-tests--foreign-goal-buffer)))
      (unwind-protect
          (with-current-buffer buffer
            (let* ((goal (szum-instruments-tests--add-pin 'goal 1))
                   (reply (concat
                           (format "@@ szum hunk %d\n" (plist-get goal :id))
                           "-DEFINE goal body\n"
                           "+DEFINE goal body2\n")))
              (szum-instruments-tests--with-transport
               (szum-instruments-tests--capturing-transport)
               ;; The first request only stores the request and the model in
               ;; the draft; cancel it so it does not block the resend.
               (szum-instruments-send 'refine (plist-get goal :id) "opus-5.5")
               (let ((draft (szum-instruments-tests--draft)))
                 (should draft)
                 (with-current-buffer draft
                   (szum-transform-cancel)))
               ;; Resend from the other workspace, via szum-send.
               (with-current-buffer (car foreign)
                 (szum-send))
               (should (= 2 szum-test-transport-count))
               ;; The request names the chosen goal and carries its draft.
               (let ((request (car (last szum-test-requests))))
                 (should (equal (szum-instruments-tests--system request)
                                szum-instruments-constitution))
                 (should (string-match-p "@@ szum fragment 1 goal"
                                         (szum-instruments-tests--user request)))
                 (should (string-match-p "Goal fragment: 1"
                                         (szum-instruments-tests--user request)))
                 (should (string-match-p "DEFINE goal body"
                                         (szum-instruments-tests--user request))))
               ;; The reply arrives after the send call has returned.
               (funcall (car szum-instruments-tests--callbacks)
                        200 (szum-test-response-body 'anthropic reply))
               (should (equal (buffer-string) "DEFINE goal body2\n"))
               (should (buffer-modified-p))
               (should (equal (with-temp-buffer
                                (insert-file-contents file)
                                (buffer-string))
                              "DEFINE goal body\n"))
               ;; The other workspace's buffer is untouched.
               (with-current-buffer (car foreign)
                 (should (equal (buffer-string)
                                "OTHER goal body\nOTHER context\n")))
               ;; Pinning in the other workspace re-renders the single draft
               ;; for that workspace.  The stored request must be dropped with
               ;; it, or a resend would resolve its pin id against the wrong
               ;; board.
               (with-current-buffer (car foreign)
                 (szum-test-activate-region
                  (car (szum-instruments-tests--line-bounds 2))
                  (cdr (szum-instruments-tests--line-bounds 2)))
                 (call-interactively #'szum-pin-region))
               (let ((draft (szum-instruments-tests--draft)))
                 (should draft)
                 (should-not (buffer-local-value 'szum-draft--request draft))
                 (should-not (buffer-local-value 'szum-draft--model draft)))
               (should-error (szum-send) :type 'user-error)
               (should (= 2 szum-test-transport-count))))
        (when (buffer-live-p (car foreign))
          (kill-buffer (car foreign)))
        (when (file-directory-p (cdr foreign))
          (delete-directory (cdr foreign) t))
        (set-buffer-modified-p nil))))))

;;; Holes

(ert-deftest szum-instruments-test-hole-detection ()
  ;; The marker is always a hole; a language token only when passed; the
  ;; description after the marker is captured; "szum-holes" is not a hole.
  (with-temp-buffer
    (fundamental-mode)
    (let ((tokens (szum-hole-tokens-for)))
      (should (member szum-hole-marker tokens))
      (should (= 1 (length (szum-hole-scan "body = szum-hole" tokens))))
      (should-not (szum-hole-scan "value = undefined" tokens))
      (let ((holes (szum-hole-scan "value = undefined"
                                   (append (list "undefined") tokens))))
        (should (= 1 (length holes)))
        (should (equal (plist-get (car holes) :token) "undefined")))
      (let ((holes (szum-hole-scan
                    "body = szum-hole \"parse the header\"" tokens)))
        (should (= 1 (length holes)))
        (should (equal (plist-get (car holes) :description) "parse the header")))
      (should-not (szum-hole-scan "szum-holes is a word" tokens))))
  ;; An unvisited pin file is read through a temporary buffer: its mode is
  ;; detected there, the fill precheck finds the language token, and no
  ;; buffer is left behind.
  (szum-instruments-tests--with-workspace
      '(("main.py" . "body = NotImplementedError\n"))
    (let* ((buffer (szum-instruments-tests--open "main.py"))
           (file (szum-instruments-tests--file "main.py"))
           (pin (with-current-buffer buffer
                  (szum-instruments-tests--add-pin 'goal 1))))
      (unwind-protect
          (progn
            (kill-buffer buffer)
            (should-not (get-file-buffer file))
            (szum-instruments-tests--with-transport
             (szum-instruments-tests--capturing-transport)
             (with-temp-buffer
               (setq default-directory szum-instruments-tests--workspace)
               (szum-instruments-send 'fill (plist-get pin :id)
                                      "deepseek-v4-pro"))
             ;; A hole was found: the request went out.
             (should (= 1 szum-test-transport-count))
             ;; Reading the unvisited file for its mode left no buffer.
             (should-not (get-file-buffer file))
             (let ((draft (szum-instruments-tests--draft)))
               (should draft)
               (with-current-buffer draft
                 (szum-transform-cancel)))))
        (when (buffer-live-p buffer)
          (kill-buffer buffer))))))

;;; Sending

(ert-deftest szum-instruments-test-send-in-flight-guard ()
  ;; The draft belongs to the pinboard lifecycle: the first pin command
  ;; creates and shows it.  `szum-refine' then sends at once; while it is in
  ;; flight a second send is refused, and after cancelling `szum-send' retries
  ;; the stored request.
  (szum-instruments-tests--with-workspace
      '(("main.el" . "DEFINE goal body\n"))
    (let ((buffer (szum-instruments-tests--open)))
      (unwind-protect
          (with-current-buffer buffer
            (szum-instruments-tests--with-transport
             (szum-instruments-tests--capturing-transport)
             ;; The first pin command creates and shows the live draft.
             (szum-test-activate-region
              (car (szum-instruments-tests--line-bounds 1))
              (cdr (szum-instruments-tests--line-bounds 1)))
             (call-interactively #'szum-insert-goal)
             (let ((draft (szum-instruments-tests--draft)))
               (should draft)
               (with-current-buffer draft
                 (should (string-match-p "@@ szum fragment 1 goal"
                                         (buffer-string)))))
             (let ((goal (car (szum-pinboard-goals (szum-pinboard-current)))))
               (should goal)
               ;; The request command sends at once, after target and model.
               (szum-refine (plist-get goal :id) "opus-5.5")
               (should (= 1 szum-test-transport-count))
               (let ((draft (szum-instruments-tests--draft)))
                 (should (equal (buffer-local-value 'szum-transform--pending
                                                    draft)
                                "szum-refine"))
                 (should (equal (buffer-local-value 'szum-draft--request draft)
                                (cons 'refine (list (plist-get goal :id)))))
                 (should (equal (buffer-local-value 'szum-draft--model draft)
                                "opus-5.5"))
                 ;; A second send is refused while one is in flight.
                 (should-error (szum-send) :type 'user-error)
                 (should (= 1 szum-test-transport-count))
                 (with-current-buffer draft
                   (szum-transform-cancel))
                 (should-not (buffer-local-value 'szum-transform--pending
                                                 draft))
                 ;; After cancellation szum-send retries the stored request.
                 (szum-send)
                 (should (= 2 szum-test-transport-count))
                 (should (equal (buffer-local-value 'szum-transform--pending
                                                    draft)
                                "szum-refine"))))))
        (set-buffer-modified-p nil)))))

(ert-deftest szum-instruments-test-fill-without-holes-makes-no-request ()
  ;; The hole check runs at prepare time, before the transport and before the
  ;; draft is shown.
  (szum-instruments-tests--with-workspace
      '(("main.el" . "DEFINE goal body\n"))
    (let ((buffer (szum-instruments-tests--open)))
      (unwind-protect
          (with-current-buffer buffer
            (let ((goal (szum-instruments-tests--add-pin 'goal 1)))
              (szum-instruments-tests--with-transport
               (szum-test-transport 'anthropic '("unused"))
               (should-error
                (szum-fill (plist-get goal :id) "deepseek-v4-pro")
                :type 'user-error)
               (should (= 0 szum-test-transport-count))
               (should-not (szum-instruments-tests--draft)))))
        (set-buffer-modified-p nil)))))

(ert-deftest szum-instruments-test-fill-all-goals-skips-goals-without-holes ()
  ;; With C-u a fill names every goal, then keeps only the goals that have a
  ;; hole and messages the others: one request goes out naming just the
  ;; hole-bearing goal.
  (szum-instruments-tests--with-workspace
      '(("main.el" . "body = szum-hole \"compute it\"\nDEFINE plain body\n"))
    (let ((buffer (szum-instruments-tests--open)))
      (unwind-protect
          (with-current-buffer buffer
            (let ((holed (szum-instruments-tests--add-pin 'goal 1))
                  (plain (szum-instruments-tests--add-pin 'goal 2)))
              (should (szum-instruments--holes holed))
              (should-not (szum-instruments--holes plain))
              (szum-instruments-tests--with-transport
               (szum-instruments-tests--capturing-transport)
               (cl-letf (((symbol-function 'szum-llm-select-model)
                          (lambda (&optional _prompt) "deepseek-v4-pro")))
                 (let ((current-prefix-arg '(4)))
                   (call-interactively #'szum-fill)))
               ;; Exactly one request, before the reply arrives.
               (should (= 1 szum-test-transport-count))
               (let ((user (szum-instruments-tests--user
                            (car (last szum-test-requests)))))
                 (should (string-match-p
                          (format "Goal fragment: %d\\." (plist-get holed :id))
                          user))
                 (should-not (string-match-p "Goal fragments:" user))
                 (should-not (string-match-p
                              (format "Goal fragment: %d\\."
                                      (plist-get plain :id))
                              user)))
               ;; The stored request names only the hole-bearing goal.
               (let ((draft (szum-instruments-tests--draft)))
                 (should draft)
                 (should (equal (buffer-local-value 'szum-draft--request draft)
                                (cons 'fill (list (plist-get holed :id)))))
                 (with-current-buffer draft
                   (szum-transform-cancel))))))
        (set-buffer-modified-p nil)))))

(ert-deftest szum-instruments-test-clear-commands ()
  ;; A deletion shows the draft, creating it when none was on screen; a no-op
  ;; deletion only messages and creates no draft.  Each clear command removes
  ;; its kinds and keeps the others, and a removed goal shows the draft too.
  (szum-instruments-tests--with-workspace
      '(("main.el" . "GOAL one\nGOAL two\nCONTEXT part\nPERSIST part\n"))
    (let ((buffer (szum-instruments-tests--open)))
      (unwind-protect
          (with-current-buffer buffer
            (let ((board (szum-pinboard-current))
                  (kill-draft
                   (lambda ()
                     (let ((draft (szum-instruments-tests--draft)))
                       (when draft (kill-buffer draft))))))
              (szum-instruments-tests--add-pin 'goal 1)
              (szum-instruments-tests--add-pin 'goal 2)
              (szum-instruments-tests--add-pin 'context 3)
              (szum-instruments-tests--add-pin 'persistent 4)
              (cl-letf (((symbol-function 'y-or-n-p)
                         (lambda (_prompt) t)))
                ;; clear-goals with no draft on screen creates the draft.
                (should-not (szum-instruments-tests--draft))
                (szum-clear-goals)
                (should (szum-instruments-tests--draft))
                (should (equal
                         (sort (mapcar (lambda (pin)
                                         (symbol-name (plist-get pin :kind)))
                                       (szum-pinboard-pins board))
                               #'string<)
                         '("context" "persistent")))
                (with-current-buffer (szum-instruments-tests--draft)
                  (should (string-match-p "2 pins" (buffer-string)))
                  (should-not (string-match-p "GOAL" (buffer-string))))
                ;; Removing a goal also creates and shows the draft.
                (szum-instruments-tests--add-pin 'goal 1)
                (funcall kill-draft)
                (should-not (szum-instruments-tests--draft))
                (szum-remove-goal
                 (plist-get (car (szum-pinboard-goals board)) :id))
                (should (szum-instruments-tests--draft))
                (with-current-buffer (szum-instruments-tests--draft)
                  (should (string-match-p "2 pins" (buffer-string)))
                  (should-not (string-match-p "GOAL" (buffer-string))))
                ;; Put goals back: clearing context shows a fresh draft.
                (szum-instruments-tests--add-pin 'goal 1)
                (szum-instruments-tests--add-pin 'goal 2)
                (funcall kill-draft)
                (should-not (szum-instruments-tests--draft))
                (szum-clear-context)
                (should (szum-instruments-tests--draft))
                (should (equal (mapcar (lambda (pin) (plist-get pin :kind))
                                       (szum-pinboard-pins board))
                               '(goal goal)))
                (with-current-buffer (szum-instruments-tests--draft)
                  (should (string-match-p "2 pins" (buffer-string)))
                  (should (string-match-p "GOAL one" (buffer-string)))
                  (should-not (string-match-p "CONTEXT part" (buffer-string))))
                ;; Everything goes: the fresh draft is empty.
                (funcall kill-draft)
                (should-not (szum-instruments-tests--draft))
                (szum-clear-pinboard)
                (should-not (szum-pinboard-pins board))
                (should (szum-instruments-tests--draft))
                (with-current-buffer (szum-instruments-tests--draft)
                  (should (string-match-p "0 pins" (buffer-string)))
                  (should-not (string-match-p "@@ szum fragment"
                                              (buffer-string))))
                ;; Nothing left: a message only, and no draft is created.
                (funcall kill-draft)
                (should-not (szum-instruments-tests--draft))
                (szum-test-with-messages
                 (szum-clear-pinboard)
                 (should (string-match-p "no pins to remove"
                                         (or szum-test-last-message ""))))
                (should-not (szum-instruments-tests--draft)))))
        (set-buffer-modified-p nil)))))

(ert-deftest szum-instruments-test-clear-stale ()
  ;; Staleness is judged after re-resolving against the live buffer: a pin
  ;; whose text is gone is removed while a fresh pin stays, the board is saved
  ;; and the draft is shown; a no-op clear messages and creates no draft.
  (szum-instruments-tests--with-workspace
      '(("main.el" . "GOAL fresh\nSTALE gone\n"))
    (let ((buffer (szum-instruments-tests--open)))
      (unwind-protect
          (with-current-buffer buffer
            (let* ((board (szum-pinboard-current))
                   (fresh (szum-instruments-tests--add-pin 'goal 1))
                   (stale (szum-instruments-tests--add-pin 'goal 2))
                   (pinboard-file
                    (expand-file-name ".szum/pinboard.eld"
                                      szum-instruments-tests--workspace)))
              ;; Delete the second pinned text: that pin no longer resolves.
              (goto-char (point-min))
              (forward-line 1)
              (delete-region (line-beginning-position) (line-end-position))
              (should-not (szum-instruments-tests--draft))
              (let ((confirm nil))
                (cl-letf (((symbol-function 'y-or-n-p)
                           (lambda (_prompt) confirm)))
                  ;; Declining changes nothing and creates no draft.
                  (szum-test-with-messages
                   (szum-clear-stale)
                   (should (string-match-p "cancelled"
                                           szum-test-last-message)))
                  (should (szum-pinboard-find board (plist-get stale :id)))
                  (should-not (szum-instruments-tests--draft))
                  ;; Confirming removes only the stale pin and shows the draft.
                  (setq confirm t)
                  (szum-test-with-messages
                   (szum-clear-stale)
                   (should (string-match-p "removed 1 stale pin"
                                           szum-test-last-message))))
                (should-not (szum-pinboard-find board (plist-get stale :id)))
                (should (szum-pinboard-find board (plist-get fresh :id)))
                (should-not (plist-get (szum-pinboard-find
                                        board (plist-get fresh :id))
                                       :stale))
                (let ((draft (szum-instruments-tests--draft)))
                  (should draft)
                  (with-current-buffer draft
                    (should (string-match-p "1 pins" (buffer-string)))
                    (should (string-match-p "GOAL fresh" (buffer-string)))
                    (should-not (string-match-p "STALE gone"
                                                (buffer-string)))))
                ;; The board was saved without the stale pin.
                (should (file-exists-p pinboard-file))
                (with-temp-buffer
                  (insert-file-contents pinboard-file)
                  (should-not (string-match-p "STALE gone"
                                              (buffer-string)))
                  (should (string-match-p "GOAL fresh" (buffer-string))))
                ;; A second call with nothing stale messages and creates no
                ;; draft when none is shown.
                (kill-buffer (szum-instruments-tests--draft))
                (szum-test-with-messages
                 (szum-clear-stale)
                 (should (string-match-p "no stale pins to remove"
                                         szum-test-last-message)))
                (should-not (szum-instruments-tests--draft)))))
        (set-buffer-modified-p nil)))))

;;; Command surface

(ert-deftest szum-instruments-test-commands-are-interactive ()
  (dolist (command '(szum-insert-goal szum-remove-goal szum-pin-region
                     szum-pin-context szum-unpin szum-refine szum-fill
                     szum-consult szum-send szum-clear-goals
                     szum-clear-context szum-clear-pinboard
                     szum-clear-stale))
    (should (commandp command))
    (should (commandp command t))))

(provide 'szum-instruments-tests)
;;; szum-instruments-tests.el ends here

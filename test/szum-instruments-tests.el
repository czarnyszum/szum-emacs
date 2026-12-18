;;; szum-instruments-tests.el --- Tests for szum-instruments  -*- lexical-binding: t; -*-

;;; Commentary:

;; End-to-end tests for the pinboard instruments, with the HTTP transport
;; stubbed so no network access is needed.  `szum-test-helpers' supplies the
;; transport stub, the response bodies, the message capture and the cleanup
;; helpers.
;;
;; They cover the deterministic render order, live pin text and position,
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
    (szum-pinboard-add kind (car bounds) (cdr bounds))))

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
  (szum-pinboard--reset)
  (when (file-directory-p workspace)
    (delete-directory workspace t)))

(defmacro szum-instruments-tests--with-workspace (files &rest body)
  "Run BODY in a temporary directory holding FILES.
FILES is a list of (NAME . CONTENT) pairs.  No workspace marker is needed:
pins are session-only and not keyed by directory."
  (declare (indent 1))
  `(let ((szum-instruments-tests--workspace
          (file-name-as-directory
           (make-temp-file "szum-instruments-test-" t))))
     (unwind-protect
         (progn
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

(defun szum-instruments-tests--render-text ()
  "Return the draft text rendered from the live pins."
  (with-temp-buffer
    (szum-draft-install (szum-draft-build))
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
  ;; Context pins come first, then goals; each group in id order.  Two builds
  ;; of the same pinboard are byte-identical.
  (szum-instruments-tests--with-workspace
      '(("main.el" .
         "AAA context one\nBBB context two\nCCC goal one\nDDD goal two\nEEE late\nFFF region goal\nGGG region context\n(defun sample ()\n  nil)\n"))
    (let ((buffer (szum-instruments-tests--open)))
      (unwind-protect
          (with-current-buffer buffer
            (szum-instruments-tests--add-pin 'context 2)
            (szum-instruments-tests--add-pin 'context 1)
            (szum-instruments-tests--add-pin 'goal 4)
            (szum-instruments-tests--add-pin 'goal 3)
            (let ((first (szum-instruments-tests--render-text))
                  (second (szum-instruments-tests--render-text)))
              (should (equal first second))
              (let ((last -1))
                (dolist (fragment '("BBB context two" "AAA context one"
                                    "DDD goal two" "CCC goal one"))
                  (let ((position (string-match (regexp-quote fragment)
                                                first)))
                    (should position)
                    (should (> position last))
                    (setq last position))))
              (should (string-match-p "@@ szum pin 1 context"
                                      first))
              (should (string-match-p "@@ szum pin 3 goal" first)))
            ;; A pin change re-renders the draft buffer that already exists,
            ;; and the rebuild moves its tick, so an in-flight reply becomes
            ;; stale instead of applying to the changed pinboard.
            (szum-draft-show)
            (let ((draft (szum-instruments-tests--draft)))
              (should draft)
              (let ((tick (with-current-buffer draft
                            (buffer-chars-modified-tick))))
                (szum-test-activate-region
                 (car (szum-instruments-tests--line-bounds 5))
                 (cdr (szum-instruments-tests--line-bounds 5)))
                (call-interactively #'szum-goal)
                (with-current-buffer draft
                  (should (string-match-p "@@ szum pin 5 goal"
                                          (buffer-string)))
                  (should (string-match-p "EEE late" (buffer-string)))
                  (should-not (= tick
                                 (buffer-chars-modified-tick)))))
              ;; Region-taking pin commands consume the region and clear its
              ;; highlight; a defun taken at point has none to clear.
              (dolist (case '((szum-goal goal 6 "FFF region goal")
                              (szum-pin context 7 "GGG region context")))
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
                           (lambda (pin) (eq (szum-pin-kind pin) kind))
                           (szum-pinboard-pins)))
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
              (call-interactively #'szum-goal)
              (should-not mark-active)
              (should (cl-find-if
                       (lambda (pin)
                         (string-match-p "defun sample"
                                         (szum-pin-text pin)))
                       (szum-pinboard-pins)))))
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
            (let* ((render (szum-draft-build))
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

;;; Live text

(ert-deftest szum-instruments-test-send-renders-live-text ()
  ;; The overlay moves with the text, so an insertion above the pin needs no
  ;; re-resolution: the draft header and the request carry the live position
  ;; and text.
  (szum-instruments-tests--with-workspace
      '(("main.el" . "first line\nDEFINE goal body\n"))
    (let ((buffer (szum-instruments-tests--open)))
      (unwind-protect
          (with-current-buffer buffer
            (let* ((goal (szum-instruments-tests--add-pin 'goal 2))
                   (opening "inserted line\n")
                   (original (szum-pin-start goal)))
              (goto-char (point-min))
              (insert opening)
              (should (= (szum-pin-start goal) (+ original (length opening))))
              (should (equal (szum-pin-text goal) "DEFINE goal body"))
              (szum-instruments-tests--with-transport
               (szum-instruments-tests--capturing-transport)
               ;; No stale check: the live pin is rendered at its new lines.
               (szum-instruments-send 'refine (szum-pin-id goal) "opus-5.5")
               (with-current-buffer (szum-instruments-tests--draft)
                 (should (string-match-p "main.el:3-3" (buffer-string)))
                 (should (string-match-p "DEFINE goal body"
                                         (buffer-string))))
               (should (string-match-p
                        "DEFINE goal body"
                        (szum-instruments-tests--user
                         (car (last szum-test-requests)))))
               (with-current-buffer (szum-instruments-tests--draft)
                 (szum-transform-cancel)))))
        (set-buffer-modified-p nil)))))

;;; Reply validation

(ert-deftest szum-instruments-test-reply-refused-whole ()
  ;; A reply whose second block edits a context pin is refused whole: the
  ;; reply is shown and the buffer is byte-identical.
  (szum-instruments-tests--with-workspace
      '(("main.el" . "DEFINE goal body\nCONTEXT read-only\n"))
    (let ((buffer (szum-instruments-tests--open)))
      (unwind-protect
          (with-current-buffer buffer
            (let* ((goal (szum-instruments-tests--add-pin 'goal 1))
                   (context (szum-instruments-tests--add-pin 'context 2))
                   (reply (concat
                           (format "@@ szum %d replace 1\n"
                                   (szum-pin-id goal))
                           "DEFINE goal body refined\n"
                           (format "@@ szum %d replace 1\n"
                                   (szum-pin-id context))
                           "CONTEXT changed\n"
                           "@@ szum end\n")))
              (let ((before (buffer-string)))
                (szum-instruments-tests--with-transport
                 (szum-test-transport 'anthropic (list reply))
                 (szum-test-with-messages
                  (szum-instruments-send 'refine (szum-pin-id goal)
                                         "opus-5.5")))
                (should (= 1 szum-test-transport-count))
                (should (equal (buffer-string) before))
                (should (equal (buffer-string)
                               "DEFINE goal body\nCONTEXT read-only\n"))
                (should (string-match-p "could not apply"
                                        (or szum-test-last-message "")))
                (should (string-match-p "context and read-only"
                                        (or szum-test-last-message "")))
                (let ((result (szum-instruments-tests--result-text)))
                  (should result)
                  (should (string-match-p "@@ szum 2 replace 1" result)))
                (let ((draft (szum-instruments-tests--draft)))
                  (should draft)
                  (should-not (buffer-local-value 'szum-transform--pending
                                                  draft))))))
        (set-buffer-modified-p nil)))))

(ert-deftest szum-instruments-test-apply-edits-buffer-not-file ()
  ;; A valid goal edit block changes the visited buffer and leaves the file
  ;; alone; the buffer stays modified until the user saves or undoes.  The
  ;; reply is delivered after `szum-instruments-send' has returned, as the
  ;; real asynchronous transport does.
  (szum-instruments-tests--with-workspace
      '(("main.el" . "DEFINE goal body\n"))
    (let ((buffer (szum-instruments-tests--open))
          (file (szum-instruments-tests--file)))
      (unwind-protect
          (with-current-buffer buffer
            (let* ((goal (szum-instruments-tests--add-pin 'goal 1))
                   (reply (format "@@ szum %d replace 1\nDEFINE goal body2\n@@ szum end\n"
                                  (szum-pin-id goal))))
              (szum-instruments-tests--with-transport
               (szum-instruments-tests--capturing-transport)
               (szum-instruments-send 'refine (szum-pin-id goal) "opus-5.5")
               (should (= 1 szum-test-transport-count))
               ;; The request names the chosen goal and carries its draft.
               (let ((request (car (last szum-test-requests))))
                 (should (equal (szum-instruments-tests--system request)
                                szum-instruments-refine-constitution))
                 (should (string-match-p "@@ szum pin 1 goal"
                                         (szum-instruments-tests--user request)))
                 (should (string-match-p "Goal pin: 1"
                                         (szum-instruments-tests--user request)))
                 (should (string-match-p "DEFINE goal body"
                                         (szum-instruments-tests--user request))))
               ;; The reply arrives after the send call has returned.
               (funcall (car szum-instruments-tests--callbacks)
                        200 (szum-test-response-body 'anthropic reply))
               (should (equal (buffer-string) "DEFINE goal body2\n"))
               (should (buffer-modified-p))
               ;; The pin's overlay wrapped the replacement by itself.
               (should (equal (szum-pin-text goal) "DEFINE goal body2"))
              (should (equal (with-temp-buffer
                                (insert-file-contents file)
                                (buffer-string))
                              "DEFINE goal body\n"))))))
        (set-buffer-modified-p nil))))

(ert-deftest szum-instruments-test-refused-reply-shows-reasoning ()
  ;; A rejected reply is shown with its reasoning, so the tokens the model
  ;; spent thinking are not lost with the discarded answer.
  (szum-instruments-tests--with-workspace
      '(("main.el" . "body = szumHole \"compute it\"\n"))
    (let ((buffer (szum-instruments-tests--open)))
      (unwind-protect
          (with-current-buffer buffer
            (let ((goal (szum-instruments-tests--add-pin 'goal 1)))
              (szum-instruments-tests--with-transport
               (lambda (_url _headers _body on-success _on-error)
                 (funcall on-success
                          200
                          (json-encode
                           `(("content" . ((("type" . "thinking")
                                            ("thinking" . "THINKING"))
                                           (("type" . "text")
                                            ("text" . "{\"edits\":[]}"))))
                             ("stop_reason" . "end_turn")))))
               (szum-test-with-messages
                (szum-instruments-send 'fill (szum-pin-id goal)
                                       "opus-5.5" "high")))
              (should (equal (buffer-string)
                             "body = szumHole \"compute it\"\n"))
              (should (string-match-p "could not apply"
                                      (or szum-test-last-message "")))
              (let ((result (szum-instruments-tests--result-text)))
                (should result)
                (should (equal result
                               "THINKING\n\n{\"edits\":[]}")))))
        (set-buffer-modified-p nil)))))

(ert-deftest szum-instruments-test-fill-impossible-report ()
  ;; A fill reply may carry no edits and report a hole line it cannot fill
  ;; with a reason.  Nothing is edited and the reason reaches the user.
  (szum-instruments-tests--with-workspace
      '(("main.el" . "body = szumHole \"compute it\"\n"))
    (let ((buffer (szum-instruments-tests--open)))
      (unwind-protect
          (with-current-buffer buffer
            (let ((goal (szum-instruments-tests--add-pin 'goal 1)))
              (szum-instruments-tests--with-transport
               (szum-test-transport
                'anthropic
                (list (format
                       "{\"impossible\":[{\"pin\":%d,\"line\":1,\"reason\":\"the type is not declared\"}]}"
                       (szum-pin-id goal))))
               (szum-test-with-messages
                (szum-instruments-send 'fill (szum-pin-id goal)
                                       "opus-5.5" "high")))
              (should (equal (buffer-string)
                             "body = szumHole \"compute it\"\n"))
              (should (string-match-p "model reports impossible"
                                      (or szum-test-last-message "")))
              (should (string-match-p "the type is not declared"
                                      (or szum-test-last-message "")))
              (should-not (string-match-p "could not apply"
                                          (or szum-test-last-message "")))))
        (set-buffer-modified-p nil)))))

(ert-deftest szum-instruments-test-fill-edits-and-impossible ()
  ;; A fill reply fills one hole and reports another impossible; the edit is
  ;; applied and both the remaining hole and the reason are reported.
  (szum-instruments-tests--with-workspace
      '(("main.el" . "first = szumHole \"one\"\nsecond = szumHole \"two\"\n"))
    (let ((buffer (szum-instruments-tests--open)))
      (unwind-protect
          (with-current-buffer buffer
            (let ((goal (szum-pinboard-add 'goal (point-min) (point-max))))
              (szum-instruments-tests--with-transport
               (szum-test-transport
                'anthropic
                (list (format
                       "{\"edits\":[{\"pin\":%d,\"verb\":\"replace\",\"from\":1,\"lines\":[\"first = 1\"]}],\"impossible\":[{\"pin\":%d,\"line\":2,\"reason\":\"no definition of two\"}]}"
                       (szum-pin-id goal) (szum-pin-id goal))))
               (szum-test-with-messages
                (szum-instruments-send 'fill (szum-pin-id goal)
                                       "opus-5.5" "high")))
              (should (equal (buffer-string)
                             "first = 1\nsecond = szumHole \"two\"\n"))
              (should (string-match-p "1 of 2 hole lines filled"
                                      (or szum-test-last-message "")))
              (should (string-match-p "line 2 still holds a hole"
                                      (or szum-test-last-message "")))
              (should (string-match-p "model reports impossible"
                                      (or szum-test-last-message "")))
              (should (string-match-p "no definition of two"
                                      (or szum-test-last-message "")))))
        (set-buffer-modified-p nil)))))

(ert-deftest szum-instruments-test-fill-impossible-must-name-hole ()
  ;; An impossible entry that names a line which is not a hole refuses the
  ;; whole reply, including a valid edit in the same reply.
  (szum-instruments-tests--with-workspace
      '(("main.el" . "first = szumHole \"one\"\nsecond = plain\n"))
    (let ((buffer (szum-instruments-tests--open)))
      (unwind-protect
          (with-current-buffer buffer
            (let ((goal (szum-pinboard-add 'goal (point-min) (point-max))))
              (let ((before (buffer-string)))
                (szum-instruments-tests--with-transport
                 (szum-test-transport
                  'anthropic
                  (list (format
                         "{\"edits\":[{\"pin\":%d,\"verb\":\"replace\",\"from\":1,\"lines\":[\"first = 1\"]}],\"impossible\":[{\"pin\":%d,\"line\":2,\"reason\":\"not a hole\"}]}"
                         (szum-pin-id goal) (szum-pin-id goal))))
                 (szum-test-with-messages
                  (szum-instruments-send 'fill (szum-pin-id goal)
                                         "opus-5.5" "high")))
                (should (equal (buffer-string) before))
                (should (string-match-p "could not apply"
                                        (or szum-test-last-message "")))
                (should (string-match-p "not a hole line"
                                        (or szum-test-last-message ""))))))
        (set-buffer-modified-p nil)))))

(ert-deftest szum-instruments-test-fill-impossible-reason-required ()
  ;; An impossible entry without a reason is a malformed reply.
  (szum-instruments-tests--with-workspace
      '(("main.el" . "body = szumHole \"compute it\"\n"))
    (let ((buffer (szum-instruments-tests--open)))
      (unwind-protect
          (with-current-buffer buffer
            (let ((goal (szum-instruments-tests--add-pin 'goal 1)))
              (let ((before (buffer-string)))
                (szum-instruments-tests--with-transport
                 (szum-test-transport
                  'anthropic
                  (list (format
                         "{\"impossible\":[{\"pin\":%d,\"line\":1,\"reason\":\"  \"}]}"
                         (szum-pin-id goal))))
                 (szum-test-with-messages
                  (szum-instruments-send 'fill (szum-pin-id goal)
                                         "opus-5.5" "high")))
                (should (equal (buffer-string) before))
                (should (string-match-p "could not apply"
                                        (or szum-test-last-message "")))
                (should (string-match-p "reason"
                                        (or szum-test-last-message ""))))))
        (set-buffer-modified-p nil)))))

(ert-deftest szum-instruments-test-fill-impossible-stale-discarded ()
  ;; A negative fill answer is checked like an edit reply: if the goal changed
  ;; after the request, the reply is refused instead of reporting stale lines.
  (szum-instruments-tests--with-workspace
      '(("main.el" . "body = szumHole \"compute it\"\n"))
    (let ((buffer (szum-instruments-tests--open)))
      (unwind-protect
          (with-current-buffer buffer
            (let ((goal (szum-instruments-tests--add-pin 'goal 1)))
              (szum-instruments-tests--with-transport
               (szum-instruments-tests--capturing-transport)
               (szum-instruments-send 'fill (szum-pin-id goal)
                                      "opus-5.5" "high")
               (goto-char (point-min))
               (end-of-line)
               (insert "x")
               (szum-test-with-messages
                (funcall (car szum-instruments-tests--callbacks)
                         200
                         (szum-test-response-body
                          'anthropic
                          (format
                           "{\"impossible\":[{\"pin\":%d,\"line\":1,\"reason\":\"no type\"}]}"
                           (szum-pin-id goal)))))
               (should (equal (buffer-string)
                              "body = szumHole \"compute it\"x\n"))
               (should (string-match-p "could not apply"
                                       (or szum-test-last-message "")))
               (should (string-match-p "changed after the request"
                                       (or szum-test-last-message ""))))))
        (set-buffer-modified-p nil)))))

(ert-deftest szum-instruments-test-refine-cannot-report-impossible ()
  ;; Only a fill request lists hole lines, so a refine reply cannot declare
  ;; one impossible.
  (szum-instruments-tests--with-workspace
      '(("main.el" . "DEFINE goal body\n"))
    (let ((buffer (szum-instruments-tests--open)))
      (unwind-protect
          (with-current-buffer buffer
            (let ((goal (szum-instruments-tests--add-pin 'goal 1)))
              (let ((before (buffer-string)))
                (szum-instruments-tests--with-transport
                 (szum-test-transport
                  'anthropic
                  (list (format
                         "{\"impossible\":[{\"pin\":%d,\"line\":1,\"reason\":\"no\"}]}"
                         (szum-pin-id goal))))
                 (szum-test-with-messages
                  (szum-instruments-send 'refine (szum-pin-id goal)
                                         "opus-5.5" "high")))
                (should (equal (buffer-string) before))
                (should (string-match-p "could not apply"
                                        (or szum-test-last-message "")))
                (should (string-match-p "not a fill"
                                        (or szum-test-last-message ""))))))
        (set-buffer-modified-p nil)))))

(ert-deftest szum-instruments-test-fill-constitution-reports-impossible ()
  ;; The fill constitution teaches the negative reply; refine's does not.
  (should (string-match-p "\"impossible\""
                          szum-instruments-fill-constitution))
  (should-not (string-match-p "\"impossible\""
                              szum-instruments-refine-constitution)))

(ert-deftest szum-instruments-test-reasoning-threaded ()
  ;; The explicit reasoning argument reaches the wire and is stored so a
  ;; `szum-send' retry repeats the same level.
  (szum-instruments-tests--with-workspace
      '(("main.el" . "DEFINE goal body\n"))
    (let ((buffer (szum-instruments-tests--open)))
      (unwind-protect
          (with-current-buffer buffer
            (let ((goal (szum-instruments-tests--add-pin 'goal 1)))
              (szum-instruments-tests--with-transport
               (szum-instruments-tests--capturing-transport)
               (szum-instruments-send 'refine (szum-pin-id goal)
                                      "sol-6.2" "high")
               (should (equal (alist-get 'reasoning_effort
                                         (car (last szum-test-requests)))
                              "high"))
               (let ((draft (szum-instruments-tests--draft)))
                 (should (equal (buffer-local-value 'szum-draft--reasoning draft)
                                "high"))
                 (with-current-buffer draft
                   (szum-transform-cancel))))))
        (set-buffer-modified-p nil)))))

(ert-deftest szum-instruments-test-pin-conversion-round-trip ()
  ;; Invoked inside a pin without a region, `szum-pin' and `szum-goal'
  ;; convert its kind in place: id, span and overlay stay, the face follows,
  ;; the draft regroups, and converting to the current kind is a quiet no-op.
  (szum-instruments-tests--with-workspace
      '(("main.el" . "GOAL one\n(provide 'one)\n"))
    (let ((buffer (szum-instruments-tests--open)))
      (unwind-protect
          (with-current-buffer buffer
            (szum-test-activate-region
             (car (szum-instruments-tests--line-bounds 1))
             (cdr (szum-instruments-tests--line-bounds 1)))
            (call-interactively #'szum-goal)
            (let* ((pin (car (szum-pinboard-goals)))
                   (id (szum-pin-id pin))
                   (start (szum-pin-start pin))
                   (end (szum-pin-end pin))
                   (overlay (szum-pin-overlay pin))
                   (draft (szum-instruments-tests--draft)))
              (goto-char start)
              (call-interactively #'szum-pin)
              (should (equal (szum-pin-id (szum-pinboard-find id)) id))
              (should (eq (szum-pin-kind (szum-pinboard-find id)) 'context))
              (should (= start (szum-pin-start (szum-pinboard-find id))))
              (should (= end (szum-pin-end (szum-pinboard-find id))))
              (should (eq overlay (szum-pin-overlay (szum-pinboard-find id))))
              (should (eq (get-char-property start 'face) 'szum-pin-context))
              (should-not (szum-pinboard-goals))
              (with-current-buffer draft
                (should (string-match-p "@@ szum pin 1 context"
                                        (buffer-string)))
                (should-not (string-match-p "@@ szum pin 1 goal"
                                            (buffer-string))))
              (let ((tick (with-current-buffer draft
                            (buffer-chars-modified-tick))))
                (szum-test-with-messages
                  (call-interactively #'szum-pin)
                  (should (string-match-p "pin 1 (context) is already a context"
                                          szum-test-last-message)))
                (should (= tick (with-current-buffer draft
                                  (buffer-chars-modified-tick)))))
              (call-interactively #'szum-goal)
              (should (eq (szum-pin-kind (szum-pinboard-find id)) 'goal))
              (should (memq id (mapcar #'szum-pin-id (szum-pinboard-goals))))
              (should (equal (let ((current-prefix-arg '(4)))
                               (szum-instruments--read-targets 'refine))
                             (list id)))))
        (set-buffer-modified-p nil)))))

;;; Holes

(ert-deftest szum-instruments-test-hole-detection ()
  ;; The marker is always a hole; a language token only when passed; the
  ;; description after the marker is captured; "szumHoles" is not a hole and
  ;; the old hyphenated "szum-hole" spelling no longer matches.
  (with-temp-buffer
    (fundamental-mode)
    (let ((tokens (szum-hole-tokens-for)))
      (should (member szum-hole-marker tokens))
      (should (= 1 (length (szum-hole-scan "body = szumHole" tokens))))
      (should-not (szum-hole-scan "body = szum-hole" tokens))
      (should-not (szum-hole-scan "body = szum-hole \"old\"" tokens))
      (should-not (szum-hole-scan "value = undefined" tokens))
      (let ((holes (szum-hole-scan "value = undefined"
                                   (append (list "undefined") tokens))))
        (should (= 1 (length holes)))
        (should (equal (plist-get (car holes) :token) "undefined")))
      (let ((holes (szum-hole-scan
                    "body = szumHole \"parse the header\"" tokens)))
        (should (= 1 (length holes)))
        (should (equal (plist-get (car holes) :description) "parse the header")))
      (should-not (szum-hole-scan "szumHoles is a word" tokens))))
  ;; The hole tokens come from the pin's own buffer, so a language token in a
  ;; Python goal makes a fill request even when it is sent from elsewhere.
  (szum-instruments-tests--with-workspace
      '(("main.py" . "body = NotImplementedError\n"))
    (let* ((buffer (szum-instruments-tests--open "main.py"))
           (pin (with-current-buffer buffer
                  (szum-instruments-tests--add-pin 'goal 1))))
      (unwind-protect
          (progn
            (should (eq (with-current-buffer buffer major-mode) 'python-mode))
            (szum-instruments-tests--with-transport
             (szum-instruments-tests--capturing-transport)
             (with-temp-buffer
               (szum-instruments-send 'fill (szum-pin-id pin)
                                      "deepseek-flash"))
             ;; A hole was found: the request went out.
             (should (= 1 szum-test-transport-count))
             (let ((draft (szum-instruments-tests--draft)))
               (should draft)
               (with-current-buffer draft
                 (szum-transform-cancel)))))
        (when (buffer-live-p buffer)
          (with-current-buffer buffer
            (set-buffer-modified-p nil))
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
             (call-interactively #'szum-goal)
             (let ((draft (szum-instruments-tests--draft)))
               (should draft)
               (with-current-buffer draft
                 (should (string-match-p "@@ szum pin 1 goal"
                                         (buffer-string)))))
             (let ((goal (car (szum-pinboard-goals))))
               (should goal)
               ;; The request command sends at once, after target and model.
               (szum-refine (szum-pin-id goal) "opus-5.5")
               (should (= 1 szum-test-transport-count))
               (let ((draft (szum-instruments-tests--draft)))
                 (should (equal (buffer-local-value 'szum-transform--pending
                                                    draft)
                                "szum-refine"))
                 (should (equal (buffer-local-value 'szum-draft--request draft)
                                (cons 'refine (list (szum-pin-id goal)))))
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
                (szum-fill (szum-pin-id goal) "deepseek-flash")
                :type 'user-error)
               (should (= 0 szum-test-transport-count))
               (should-not (szum-instruments-tests--draft)))))
        (set-buffer-modified-p nil)))))

(ert-deftest szum-instruments-test-fill-all-goals-skips-goals-without-holes ()
  ;; With C-u a fill names every goal, then keeps only the goals that have a
  ;; hole and messages the others: one request goes out naming just the
  ;; hole-bearing goal.
  (szum-instruments-tests--with-workspace
      '(("main.el" . "body = szumHole \"compute it\"\nDEFINE plain body\n"))
    (let ((buffer (szum-instruments-tests--open)))
      (unwind-protect
          (with-current-buffer buffer
            (let ((holed (szum-instruments-tests--add-pin 'goal 1))
                  (plain (szum-instruments-tests--add-pin 'goal 2)))
              (should (szum-hole-lines (szum-pin-text holed)
                                       (szum-hole-tokens-for buffer)))
              (should-not (szum-hole-lines (szum-pin-text plain)
                                           (szum-hole-tokens-for buffer)))
              (szum-instruments-tests--with-transport
               (szum-instruments-tests--capturing-transport)
               (cl-letf (((symbol-function 'szum-llm-select-model)
                          (lambda (&optional _prompt) "deepseek-flash")))
                 (let ((current-prefix-arg '(4)))
                   (call-interactively #'szum-fill)))
               ;; Exactly one request, before the reply arrives.
               (should (= 1 szum-test-transport-count))
               (let ((user (szum-instruments-tests--user
                            (car (last szum-test-requests)))))
                 (should (string-match-p
                          (format "Goal pin: %d, hole line"
                                  (szum-pin-id holed))
                          user))
                 (should-not (string-match-p "Goal pins:" user))
                 (should-not (string-match-p
                              (format "Goal pin: %d," (szum-pin-id plain))
                              user)))
               ;; The stored request names only the hole-bearing goal.
               (let ((draft (szum-instruments-tests--draft)))
                 (should draft)
                 (should (equal (buffer-local-value 'szum-draft--request draft)
                                (cons 'fill (list (szum-pin-id holed)))))
                 (with-current-buffer draft
                   (szum-transform-cancel))))))
        (set-buffer-modified-p nil)))))

(ert-deftest szum-instruments-test-clear-pins-kinds ()
  ;; One command clears each kind; `all` empties.  `szum-unpin` removes a pin
  ;; of either kind.  A no-op only messages and creates no draft.
  (szum-instruments-tests--with-workspace
      '(("main.el" . "GOAL one\nGOAL two\nCONTEXT part\n"))
    (let ((buffer (szum-instruments-tests--open)))
      (unwind-protect
          (with-current-buffer buffer
            (let ((kill-draft
                   (lambda ()
                     (let ((draft (szum-instruments-tests--draft)))
                       (when draft (kill-buffer draft))))))
              (szum-instruments-tests--add-pin 'goal 1)
              (szum-instruments-tests--add-pin 'goal 2)
              (szum-instruments-tests--add-pin 'context 3)
              (cl-letf (((symbol-function 'y-or-n-p)
                         (lambda (_prompt) t)))
                ;; Clearing goals keeps the context pin and shows the draft.
                (should-not (szum-instruments-tests--draft))
                (szum-test-with-messages
                 (szum-clear 'goal)
                 (should (string-match-p "removed 2 goal pins"
                                         szum-test-last-message)))
                (should (szum-instruments-tests--draft))
                (should (equal (mapcar #'szum-pin-kind (szum-pinboard-pins))
                               '(context)))
                (with-current-buffer (szum-instruments-tests--draft)
                  (should (string-match-p "1 pins" (buffer-string)))
                  (should-not (string-match-p "GOAL" (buffer-string))))
                ;; `szum-unpin` removes a goal too.
                (szum-instruments-tests--add-pin 'goal 1)
                (funcall kill-draft)
                (szum-unpin (szum-pin-id (car (szum-pinboard-goals))))
                (should (equal (mapcar #'szum-pin-kind (szum-pinboard-pins))
                               '(context)))
                (with-current-buffer (szum-instruments-tests--draft)
                  (should (string-match-p "1 pins" (buffer-string)))
                  (should-not (string-match-p "GOAL" (buffer-string))))
                ;; `szum-unpin` removes the context pin as well.
                (szum-instruments-tests--add-pin 'goal 1)
                (szum-instruments-tests--add-pin 'goal 2)
                (funcall kill-draft)
                (szum-unpin (szum-pin-id (car (szum-pinboard-pins))))
                (should (equal (mapcar #'szum-pin-kind (szum-pinboard-pins))
                               '(goal goal)))
                (with-current-buffer (szum-instruments-tests--draft)
                  (should (string-match-p "2 pins" (buffer-string)))
                  (should (string-match-p "GOAL one" (buffer-string)))
                  (should-not (string-match-p "CONTEXT part" (buffer-string))))
                ;; Clearing context keeps the goals.
                (szum-instruments-tests--add-pin 'context 3)
                (funcall kill-draft)
                (szum-test-with-messages
                 (szum-clear 'context)
                 (should (string-match-p "removed 1 context pin"
                                         szum-test-last-message)))
                (should (equal (mapcar #'szum-pin-kind (szum-pinboard-pins))
                               '(goal goal)))
                (with-current-buffer (szum-instruments-tests--draft)
                  (should (string-match-p "2 pins" (buffer-string)))
                  (should (string-match-p "GOAL one" (buffer-string)))
                  (should-not (string-match-p "CONTEXT part" (buffer-string))))
                ;; Everything goes: the fresh draft is empty.
                (funcall kill-draft)
                (szum-test-with-messages
                 (szum-clear 'all)
                 (should (string-match-p "removed 2 pins"
                                         szum-test-last-message)))
                (should-not (szum-pinboard-pins))
                (should (szum-instruments-tests--draft))
                (with-current-buffer (szum-instruments-tests--draft)
                  (should (string-match-p "0 pins" (buffer-string)))
                  (should-not (string-match-p "@@ szum pin"
                                              (buffer-string))))
                ;; Nothing left: a message only, and no draft is created.
                (funcall kill-draft)
                (should-not (szum-instruments-tests--draft))
                (szum-test-with-messages
                 (szum-clear 'all)
                 (should (string-match-p "no pins to remove"
                                         (or szum-test-last-message ""))))
                (should-not (szum-instruments-tests--draft)))))
        (set-buffer-modified-p nil)))))

;;; Command surface

(ert-deftest szum-instruments-test-commands-are-interactive ()
  (dolist (command '(szum-goal szum-pin szum-unpin
                     szum-refine szum-fill szum-consult szum-solve szum-send
                     szum-clear))
    (should (commandp command))
    (should (commandp command t))))

(provide 'szum-instruments-tests)
;;; szum-instruments-tests.el ends here

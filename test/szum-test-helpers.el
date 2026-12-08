;;; szum-test-helpers.el --- Helpers shared by the szum ERT suites  -*- lexical-binding: t; -*-

;;; Commentary:

;; The suites share these helpers instead of each defining them.  The runner
;; only loads `szum-*-tests.el', so this file is loaded with `require' by the
;; suites that need it; it is not a suite itself.

;;; Code:

(require 'cl-lib)
(require 'json)
(require 'subr-x)
(require 'szum-llm)

(defvar szum-test-requests nil
  "Parsed JSON bodies of the requests a test transport received, oldest first.")

(defvar szum-test-transport-count 0
  "Number of requests the test transport has answered.")

(defvar szum-test-messages nil
  "Messages emitted while `szum-test-with-messages' was active, newest first.")

(defvar szum-test-last-message nil
  "Most recent message captured by `szum-test-with-messages'.")

(defun szum-test-reset ()
  "Reset the shared transport and message recording state."
  (setq szum-test-requests nil
        szum-test-transport-count 0
        szum-test-messages nil
        szum-test-last-message nil))

(defun szum-test-response-body (format reply &optional stop)
  "Return a response body of wire FORMAT carrying REPLY and STOP.

FORMAT is `anthropic' or `openai'; STOP is the provider stop reason, a normal
completion by default."
  (json-encode
   (pcase format
     ('anthropic
      `(("content" . ((("type" . "text") ("text" . ,reply))))
        ("stop_reason" . ,(or stop "end_turn"))))
     ('openai
      `(("choices" . ((("message" . (("role" . "assistant")
                                     ("content" . ,reply)))
                       ("finish_reason" . ,(or stop "stop")))))))
     (_ (error "szum-test: unknown wire format %S" format)))))

(defun szum-test-transport (format replies)
  "Return a transport stub answering FORMAT with REPLIES in request order.

Each element of REPLIES is a reply string, or (REPLY STOP) to set the stop
reason.  Every received request body is parsed into `szum-test-requests' and
counted in `szum-test-transport-count'; an unexpected extra request signals."
  (lambda (_url _headers body on-success _on-error)
    (let* ((index szum-test-transport-count)
           (entry (nth index replies))
           (request (szum-llm-parse-json
                     (decode-coding-string body 'utf-8))))
      (setq szum-test-transport-count (1+ index))
      (setq szum-test-requests (append szum-test-requests (list request)))
      (unless entry
        (error "szum-test: no reply configured for request %d" (1+ index)))
      (funcall on-success
               200
               (szum-test-response-body
                format
                (if (consp entry) (car entry) entry)
                (and (consp entry) (cadr entry)))))))

(defun szum-test-request-field (key &optional index)
  "Return KEY from request INDEX (zero-based, oldest first), or nil."
  (alist-get key (nth (or index 0) szum-test-requests)))

(defun szum-test-undo-one-step ()
  "Undo one undo boundary, as a single `undo' command would.
`undo' itself cannot be driven reliably from batch tests."
  (setq buffer-undo-list (primitive-undo 1 buffer-undo-list)))

(defun szum-test-activate-region (beg end)
  "Make BEG..END the active region."
  (goto-char end)
  (set-mark beg)
  (activate-mark))

(defun szum-test-clean-result-buffer ()
  "Kill the shared result buffer so a test starts without one."
  (let ((buffer (get-buffer "*szum-transform result*")))
    (when buffer (kill-buffer buffer))))

(defmacro szum-test-with-messages (&rest body)
  "Run BODY with `message' captured into `szum-test-messages'.

The newest message is also stored in `szum-test-last-message'."
  (declare (indent 0))
  `(progn
     (setq szum-test-messages nil
           szum-test-last-message nil)
     (cl-letf (((symbol-function 'message)
                (lambda (format-string &rest arguments)
                  (let ((text (apply #'format format-string arguments)))
                    (push text szum-test-messages)
                    (setq szum-test-last-message text)))))
       ,@body)))

(provide 'szum-test-helpers)
;;; szum-test-helpers.el ends here

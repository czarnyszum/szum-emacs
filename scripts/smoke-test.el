;;; smoke-test.el --- Make one real request and check the answer is complete  -*- lexical-binding: t; -*-

;;; Commentary:

;; Not part of `make test': this makes one small live request with the
;; configured credential.  It prints the outcome and the granted response
;; budget, and exits non-zero unless the answer came back :complete.  That is
;; the end-to-end check that a real reasoning answer is not truncated.
;;
;;   make smoke
;;   SZUM_SMOKE_MODEL=opus-5.5 make smoke
;;
;; A missing credential is a skip, not a failure: print it and exit 0.
;; SZUM_SMOKE_TIMEOUT bounds the wait in seconds (default 120).

;;; Code:

(require 'szum-llm)
(require 'szum-prompt)

(defconst szum-smoke--model
  (or (getenv "SZUM_SMOKE_MODEL") "deepseek-flash"))

(defun szum-smoke--skip-p (spec)
  "Return non-nil when the credential SPEC needs is unavailable."
  (condition-case nil
      (progn (szum-llm-require-secret (plist-get spec :secret-ref)) nil)
    (user-error t)))

(let* ((spec (szum-llm-model-spec szum-smoke--model)))
  (if (szum-smoke--skip-p spec)
      (progn
        (message "smoke: skipped, no credential for %s" szum-smoke--model)
        (kill-emacs 0))
    (let* ((text "Reply with the single word: smoke.")
           (plan (szum-prompt-plan
                  :constitution
                  "You are a terse assistant. Reply with the requested text and nothing else."
                  :body text))
           (spec (szum-llm-request-budget spec text 1.0
                                          (plist-get plan :system)))
           (timeout (string-to-number (or (getenv "SZUM_SMOKE_TIMEOUT") "120")))
           (deadline (+ (float-time) timeout))
           (answer nil))
      (message "smoke: model %s, granted budget %d tokens"
               szum-smoke--model (szum-llm-granted-tokens spec))
      (szum-llm-complete spec (plist-get plan :system) (plist-get plan :user)
                         (lambda (result) (setq answer result))
                         (lambda (problem)
                           (setq answer (cons 'error problem))))
      (while (and (null answer) (< (float-time) deadline))
        (accept-process-output nil 0.2))
      (cond
       ((null answer)
        (message "smoke: no answer within %s seconds" timeout)
        (kill-emacs 1))
       ((eq (car-safe answer) 'error)
        (message "smoke: request failed: %s" (cdr answer))
        (kill-emacs 1))
       (t
        (message "smoke: outcome %s, granted %d tokens, answer %S"
                 (plist-get answer :outcome)
                 (szum-llm-granted-tokens spec)
                 (plist-get answer :text))
        (kill-emacs (if (eq (plist-get answer :outcome) :complete) 0 1)))))))

;;; smoke-test.el ends here

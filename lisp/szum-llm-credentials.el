;;; szum-llm-credentials.el --- Named-secret resolution for szum-llm  -*- lexical-binding: t; -*-

;; Author: czarnyszum
;; Version: 0.1.0
;; Package-Requires: ((emacs "27.1"))
;; Keywords: tools, convenience
;; URL: https://github.com/czarnyszum/szum-emacs

;;; Commentary:

;; Resolves secrets by name.  Lookup order:
;;
;;   1. the environment variable of the same name;
;;   2. a name under the `refs:' mapping of `szum-llm-credentials-file'
;;      (~/.dsh/.credentials.yaml by default).
;;
;; Only the flat `refs:' block is parsed, which keeps this package free of a
;; YAML dependency.  Secrets are never written to messages, buffers or logs.

;;; Code:

(require 'subr-x)

(defgroup szum-llm nil
  "Call large language models from Emacs."
  :group 'tools
  :prefix "szum-llm-")

(defcustom szum-llm-credentials-file
  (expand-file-name "~/.dsh/.credentials.yaml")
  "YAML file whose `refs:' block maps names to secrets."
  :type 'file
  :group 'szum-llm)

(defun szum-llm-credentials--unquote (value)
  "Return VALUE as a plain string, stripping quotes and a trailing comment."
  (let ((trimmed (string-trim value)))
    (cond
     ((string-match "\\`\"\\(.*\\)\"\\'" trimmed) (match-string 1 trimmed))
     ((string-match "\\`'\\(.*\\)'\\'" trimmed) (match-string 1 trimmed))
     (t (let ((bare (string-trim (car (split-string trimmed "[ \t]+#")))))
          (cond
           ((string-match "\\`\"\\(.*\\)\"\\'" bare) (match-string 1 bare))
           ((string-match "\\`'\\(.*\\)'\\'" bare) (match-string 1 bare))
           (t bare)))))))

(defun szum-llm-credentials--parse-refs (text)
  "Extract the flat `refs:' mapping from YAML TEXT as an alist."
  (let ((refs nil)
        (in-refs nil))
    (dolist (line (split-string text "\n"))
      (setq line (string-trim-right line "\r"))
      (cond
       ((string-match "\\`refs:[ \t]*\\(?:#.*\\)?\\'" line)
        (setq in-refs t))
       ((not in-refs))
       ;; Any column-zero key ends the `refs:' block.
       ((string-match "\\`[^ \t#]" line)
        (setq in-refs nil))
       ;; `  NAME: value`
       ((string-match
         "\\`[ \t]+\\([A-Za-z_][A-Za-z0-9_.-]*\\):[ \t]*\\(.*?\\)[ \t]*\\'"
         line)
        (let ((name (match-string 1 line))
              (value (szum-llm-credentials--unquote (match-string 2 line))))
          (when (and value (not (string-empty-p value)))
            (push (cons name value) refs))))))
    (nreverse refs)))

(defun szum-llm-credentials--refs ()
  "Return the parsed `refs:' alist of `szum-llm-credentials-file'.

The file is small and read on demand; nothing is cached, so a rotated
secret is picked up by the next request."
  (let ((file (expand-file-name szum-llm-credentials-file)))
    (when (file-readable-p file)
      (szum-llm-credentials--parse-refs
       (with-temp-buffer
         (let ((coding-system-for-read 'utf-8))
           (insert-file-contents file))
         (buffer-string))))))

(defun szum-llm-secret (name)
  "Return the secret called NAME, or nil when it cannot be resolved.

NAME is first looked up as an environment variable, then under `refs:' in
`szum-llm-credentials-file'.  No secret is cached in a variable."
  (let ((value (getenv name)))
    (if (and value (not (string-empty-p (string-trim value))))
        (string-trim value)
      (cdr (assoc name (szum-llm-credentials--refs))))))

(defun szum-llm-require-secret (name)
  "Return the secret called NAME, or signal a `user-error'.

The value is checked before use: URL request construction echoes the whole
request in some error messages, so a value with whitespace or non-ASCII
characters could leak into a message."
  (let ((secret (szum-llm-secret name)))
    (cond
     ((null secret)
      (user-error
       "szum-llm: no secret named %s; set $%s or add it under `refs:' in %s"
       name name szum-llm-credentials-file))
     ((not (string-match-p "\\`[!-~]+\\'" secret))
      (user-error
       "szum-llm: the secret named %s contains whitespace or non-ASCII characters"
       name))
     (t secret))))

(provide 'szum-llm-credentials)
;;; szum-llm-credentials.el ends here

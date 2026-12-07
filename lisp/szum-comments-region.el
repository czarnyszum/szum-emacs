;;; szum-comments-region.el --- Rewrite comments of the active region  -*- lexical-binding: t; -*-

;; Author: czarnyszum
;; Version: 0.1.0
;; Package-Requires: ((emacs "27.1") (szum-llm "0.1.0") (szum-comments "0.1.0"))
;; Keywords: tools, convenience
;; URL: https://github.com/czarnyszum/szum-emacs

;;; Commentary:

;; The region-scoped twin of `szum-comments': same constitution, same
;; language conventions, same request path; only the span differs.

;;; Code:

(require 'szum-comments)

;;;###autoload
(defun szum-comments-region (beg end)
  "Rewrite and extend the comments in the region with an LLM.

Comments get correct grammar and spelling plus the extra explanation a
reader needs; code is left untouched.  Prompts for a model and for optional
additional instructions."
  (interactive
   (if (use-region-p)
       (list (region-beginning) (region-end))
     (user-error "szum-comments-region: no active region")))
  (szum-comments--transform beg end "szum-comments-region"))

(provide 'szum-comments-region)
;;; szum-comments-region.el ends here

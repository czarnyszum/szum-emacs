;;; szum-comments-region.el --- Rewrite comments of the active region  -*- lexical-binding: t; -*-

;; Author: czarnyszum
;; Version: 0.1.0
;; Package-Requires: ((emacs "27.1") (szum-llm "0.1.0") (szum-comments "0.1.0"))
;; Keywords: tools, convenience
;; URL: https://github.com/czarnyszum/szum-emacs

;;; Commentary:

;; The region-scoped twin of `szum-comments': same constitutions, same
;; language conventions, same request runner; only the span differs.

;;; Code:

(require 'szum-comments)

(defun szum-comments-region--require-region ()
  "Signal `user-error' unless the region is active."
  (unless (use-region-p)
    (user-error "szum-comments-region: no active region")))

;;;###autoload
(defun szum-comments-region (model &optional reasoning span)
  "Rewrite and extend the comments in the region with an LLM.

Comments get correct grammar and spelling plus the extra explanation a
reader needs; code is left untouched.  MODEL is a model id from
`szum-llm-models'.  REASONING is the level to request, or nil for none;
interactively both are prompted, the level from the model's advertised levels.
SPAN is the target as the cons of markers from
`szum-transform-span-markers'; the interactive form captures it after checking
the region and before the prompts, and a programmatic call without it resolves
the span immediately.  Prompts for optional additional instructions.  Only the
accessible portion of the buffer is used, so narrowing restricts the rewrite."
  (interactive
   (progn
     (szum-comments-region--require-region)
     (let ((span (szum-transform-span-markers)))
       (let* ((model (szum-llm-select-model))
              (reasoning
               (szum-llm-select-reasoning (szum-llm-model-spec model) t)))
         (list model reasoning span)))))
  (let ((span (or span
                  (progn
                    (szum-comments-region--require-region)
                    (szum-transform-span-markers)))))
    (szum-comments--run span "szum-comments-region" model reasoning)))

(provide 'szum-comments-region)
;;; szum-comments-region.el ends here

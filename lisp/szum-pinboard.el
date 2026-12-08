;;; szum-pinboard.el --- Pin fragments of a workspace for LLM requests  -*- lexical-binding: t; -*-

;; Author: czarnyszum
;; Version: 0.1.0
;; Package-Requires: ((emacs "27.1"))
;; Keywords: tools, convenience
;; URL: https://github.com/czarnyszum/szum-emacs

;;; Commentary:

;; A pinboard is the per-workspace source of truth for the fragments an LLM
;; request is built from.  A pin references a span of a file by its text and
;; its remembered position; on load the text is searched for near that
;; position and the pin is re-anchored, or marked stale when the text moved too
;; far, vanished or became ambiguous.  Stale pins are kept so the user can see
;; and repair them.
;;
;; Pins come in three kinds, rendered in this order: persistent, context and
;; goal.  Persistent and context pins are read-only context; goal pins are the
;; fragments the LLM may change.
;;
;; The whole pinboard is persisted to `.szum/pinboard.eld' in the workspace.
;; The file is read with `read', which evaluates `#.' forms on Emacs 27.1.  A
;; file with `#.' or `#@' in data position, outside a string or a comment, is
;; therefore rejected before it is read and the in-memory board becomes empty
;; without the file being touched; the same text inside a string (a pinned
;; line, for example) or a comment is inert and accepted.
;;
;; Boards are cached per workspace; `szum-pinboard-clear-cache' drops them.

;;; Code:

(require 'cl-lib)
(require 'elisp-mode)
(require 'pp)
(require 'subr-x)

(defgroup szum-pinboard nil
  "Pin fragments of a workspace for LLM requests."
  :group 'tools
  :prefix "szum-pinboard-")

(defcustom szum-pinboard-markers '(".szum" ".git")
  "Files that mark the root of a workspace.
The nearest ancestor of a buffer's file that contains one of these is the
workspace directory; without one, the file's own directory is used.  A marker
may be a file or a directory."
  :type '(repeat string)
  :group 'szum-pinboard)

(defcustom szum-pinboard-reanchor-radius 2000
  "How far a pin's text may move, in characters, and still re-anchor.
On load the text is first searched for between POS minus this radius and POS
plus this radius; only when that search fails is a unique occurrence
elsewhere in the file accepted."
  :type 'integer
  :group 'szum-pinboard)

(defconst szum-pinboard--directory ".szum"
  "Directory, relative to the workspace, that holds the pinboard file.")

(defconst szum-pinboard--file-name "pinboard.eld"
  "Name of the pinboard file inside `szum-pinboard--directory'.")

(defconst szum-pinboard--version 1
  "Format version written to the pinboard file.")

(defconst szum-pinboard--kinds '(persistent context goal)
  "Pin kinds, in the order they are rendered.")

(defvar szum-pinboard--cache (make-hash-table :test #'equal)
  "Loaded pinboards, keyed by the normalized workspace directory.")

;; A pin is a plist with :id, :kind, :order, :file, :pos, :text and :stale.
;; `szum-pinboard-workspace' is both a public function and, when called with a
;; board, the struct's workspace reader, so the slots get a private conc-name
;; and the frozen public names are thin wrappers below.
(cl-defstruct (szum-pinboard (:constructor szum-pinboard-create)
                             (:conc-name szum-pinboard--))
  "A workspace's collection of pins.
WORKSPACE is the absolute directory name with a trailing slash, NEXT-ID is the
id of the next new pin, and PINS is the list of pin plists."
  (workspace nil)
  (next-id 1)
  (pins nil))

;;; Workspace detection

(defun szum-pinboard--parent-directory (directory)
  "Return DIRECTORY's parent directory, or nil at the root."
  (let ((parent (file-name-directory (directory-file-name directory))))
    (unless (or (null parent) (equal parent directory))
      parent)))

(defun szum-pinboard--dominant-directory (start)
  "Return the nearest ancestor of START that contains a workspace marker."
  (let ((directory (file-name-as-directory (expand-file-name start)))
        found)
    (while (and (not found) directory)
      (when (catch 'marker
              (dolist (marker szum-pinboard-markers)
                (when (file-exists-p (expand-file-name marker directory))
                  (throw 'marker t))))
        (setq found directory))
      (setq directory (szum-pinboard--parent-directory directory)))
    found))

(defun szum-pinboard--start-directory (buffer)
  "Return the directory a workspace search starts from for BUFFER."
  (let ((file (buffer-file-name buffer)))
    (if file
        (file-name-directory (expand-file-name file))
      (file-name-as-directory
       (expand-file-name (buffer-local-value 'default-directory buffer))))))

;;;###autoload
(defun szum-pinboard-workspace (&optional buffer-or-board)
  "Return the workspace of BUFFER-OR-BOARD.
With a `szum-pinboard' struct, return its workspace slot.  Otherwise
BUFFER-OR-BOARD is a buffer (nil means the current buffer) and the result is
the absolute directory name with a trailing slash: the nearest ancestor of
the buffer's file, or of `default-directory' when the buffer visits no file,
that contains one of `szum-pinboard-markers', else the file's own directory."
  (if (szum-pinboard-p buffer-or-board)
      (szum-pinboard--workspace buffer-or-board)
    (let* ((buffer (or buffer-or-board (current-buffer)))
           (start (szum-pinboard--start-directory buffer))
           (dominant (szum-pinboard--dominant-directory start)))
      (file-name-as-directory (expand-file-name (or dominant start))))))

(defun szum-pinboard--normalize-workspace (workspace)
  "Return WORKSPACE as an absolute directory name with a trailing slash."
  (file-name-as-directory (expand-file-name workspace)))

(defun szum-pinboard--file (workspace)
  "Return the pinboard file name for WORKSPACE."
  (expand-file-name (concat szum-pinboard--directory "/"
                            szum-pinboard--file-name)
                    workspace))

;;; Pinboard struct accessors

;;;###autoload
(defun szum-pinboard-next-id (board)
  "Return the id the next new pin of BOARD gets."
  (szum-pinboard--next-id board))

;;;###autoload
(defun szum-pinboard-pins (board)
  "Return the list of pins of BOARD, in insertion order."
  (szum-pinboard--pins board))

;;;###autoload
(defun szum-pinboard-clear-cache ()
  "Drop every cached pinboard so the next lookup reloads it from disk."
  (interactive)
  (clrhash szum-pinboard--cache))

;;;###autoload
(defun szum-pinboard-for-workspace (workspace)
  "Return the pinboard of WORKSPACE, loading it from disk once and caching it."
  (let* ((workspace (szum-pinboard--normalize-workspace workspace))
         (cached (gethash workspace szum-pinboard--cache)))
    (or cached
        (puthash workspace (szum-pinboard-load workspace)
                 szum-pinboard--cache))))

;;;###autoload
(defun szum-pinboard-current ()
  "Return the pinboard of the current buffer's workspace."
  (szum-pinboard-for-workspace (szum-pinboard-workspace)))

;;; Reading pinboard files

(defun szum-pinboard--read-file (file)
  "Return the text of FILE, or nil when it cannot be read."
  (condition-case nil
      (with-temp-buffer
        (insert-file-contents file)
        (buffer-substring-no-properties (point-min) (point-max)))
    (error nil)))

(defun szum-pinboard--unsafe-read-p (content)
  "Return non-nil when CONTENT has a reader-eval form in data position.
`read' evaluates `#.' forms and skips `#@' forms on Emacs 27.1.  Inside a
string literal or a comment the reader never interprets them, so a pinned line
that contains that text is safe and must not make the board unreadable.  An
occurrence is unsafe only where `syntax-ppss' reports neither a string nor a
comment: (nth 8 (syntax-ppss POS)) is nil."
  (with-temp-buffer
    (insert content)
    (set-syntax-table emacs-lisp-mode-syntax-table)
    (goto-char (point-min))
    (catch 'unsafe
      (while (re-search-forward "#[.@]" nil t)
        (let ((position (match-beginning 0)))
          ;; `syntax-ppss' moves point in Emacs 27, so restore it before the
          ;; next search or the loop would match the same syntax forever.
          (unless (save-excursion
                    (nth 8 (syntax-ppss position)))
            (throw 'unsafe t))))
      nil)))

(defun szum-pinboard--read-data (content)
  "Read one Lisp form from CONTENT and return it.
The caller must have rejected unsafe read syntax in CONTENT first, see
`szum-pinboard--unsafe-read-p'."
  (with-temp-buffer
    (insert content)
    (goto-char (point-min))
    (read (current-buffer))))

(defun szum-pinboard--empty (workspace)
  "Return an empty pinboard for WORKSPACE."
  (szum-pinboard-create :workspace workspace :next-id 1 :pins nil))

(defun szum-pinboard--pin-from-data (raw workspace)
  "Return the pin described by RAW, or nil when RAW is not a valid pin.
File names are expanded against WORKSPACE; pins without a file are skipped
because a pin is a reference to a file, not to a buffer."
  (when (and (listp raw) (consp raw) (keywordp (car raw)))
    (let ((id (plist-get raw :id))
          (kind (plist-get raw :kind))
          (order (plist-get raw :order))
          (file (plist-get raw :file))
          (pos (plist-get raw :pos))
          (text (plist-get raw :text)))
      (when (and (integerp id) (>= id 1)
                 (symbolp kind)
                 (stringp file)
                 (not (string-empty-p file))
                 (stringp text))
        (list :id id
              :kind kind
              :order (if (integerp order) order id)
              :file (expand-file-name file workspace)
              :pos (if (and (integerp pos) (>= pos 1)) pos nil)
              :text (substring-no-properties text)
              :stale nil)))))

(defun szum-pinboard--board-from-data (workspace data)
  "Return the pinboard for WORKSPACE described by the parsed DATA.
Pins are re-anchored with `szum-pin--resolve'; unknown keys and versions are
ignored, and every well-formed pin is kept."
  (unless (listp data)
    (error "not a pinboard"))
  (let* ((stored-next-id (cdr (assq :next-id data)))
         (next-id (if (and (integerp stored-next-id) (>= stored-next-id 1))
                      stored-next-id
                    1))
         (stored-pins (cdr (assq :pins data)))
         (cache (make-hash-table :test #'equal))
         (pins nil)
         (max-id 0))
    (dolist (raw (if (listp stored-pins) stored-pins nil))
      (let ((pin (szum-pinboard--pin-from-data raw workspace)))
        (when pin
          (setq max-id (max max-id (plist-get pin :id)))
          (push (szum-pin--resolve pin cache) pins))))
    (szum-pinboard-create
     :workspace workspace
     :next-id (max next-id (1+ max-id))
     :pins (nreverse pins))))

;;;###autoload
(defun szum-pinboard-load (workspace)
  "Return the pinboard stored for WORKSPACE.
The file is not written, and a file that cannot be read, cannot be parsed or
contains unsafe read syntax (`#.' or `#@') outside a string or a comment is
reported once and replaced by an empty board for this session."
  (let* ((workspace (szum-pinboard--normalize-workspace workspace))
         (file (szum-pinboard--file workspace)))
    (if (not (file-exists-p file))
        (szum-pinboard--empty workspace)
      (let ((content (szum-pinboard--read-file file)))
        (cond
         ((null content)
          (message "szum-pinboard: cannot read %s; using an empty board" file)
          (szum-pinboard--empty workspace))
         ((szum-pinboard--unsafe-read-p content)
          (message "szum-pinboard: refusing to read %s: unsafe read syntax outside a string or comment; using an empty board"
                   file)
          (szum-pinboard--empty workspace))
         (t
          (let ((board (condition-case nil
                           (szum-pinboard--board-from-data
                            workspace (szum-pinboard--read-data content))
                         (error nil))))
            (or board
                (progn
                  (message "szum-pinboard: %s does not read as a pinboard; using an empty board"
                           file)
                  (szum-pinboard--empty workspace))))))))))

(defun szum-pinboard--serialize (board)
  "Return BOARD in the on-disk form."
  (let ((workspace (szum-pinboard--workspace board))
        (pins nil))
    (dolist (pin (szum-pinboard--pins board))
      (let ((file (plist-get pin :file)))
        (when (and (stringp file) (not (string-empty-p file)))
          (push (list :id (plist-get pin :id)
                      :kind (plist-get pin :kind)
                      :order (plist-get pin :order)
                      :file (file-relative-name file workspace)
                      :pos (plist-get pin :pos)
                      :text (substring-no-properties
                             (or (plist-get pin :text) ""))
                      :stale (plist-get pin :stale))
                pins))))
    (list (cons :version szum-pinboard--version)
          (cons :workspace workspace)
          (cons :next-id (szum-pinboard--next-id board))
          (cons :pins (nreverse pins)))))

;;;###autoload
(defun szum-pinboard-save (board)
  "Save BOARD to its workspace's pinboard file.
The file is written atomically through a temporary file and a rename.  Return
non-nil on success.  On failure, message and return nil; the in-memory board
stays authoritative."
  (let* ((workspace (szum-pinboard--workspace board))
         (file (szum-pinboard--file workspace))
         (temporary (concat file ".tmp")))
    (condition-case err
        (progn
          (make-directory (file-name-directory file) t)
          (let ((print-length nil)
                (print-level nil)
                (coding-system-for-write 'utf-8))
            (with-temp-buffer
              (insert (pp-to-string (szum-pinboard--serialize board)))
              (write-region (point-min) (point-max) temporary nil 0)))
          (rename-file temporary file t)
          t)
      (error
       (ignore-errors (delete-file temporary))
       (message "szum-pinboard: could not save %s: %s"
                file (error-message-string err))
       nil))))

;;; Re-anchoring

(defun szum-pinboard--spans (text content)
  "Return all 1-based (START . END) spans of TEXT in CONTENT, in order."
  (unless (string-empty-p text)
    (let ((regexp (regexp-quote text))
          (position 0)
          spans)
      (while (and (< position (length content))
                  (string-match regexp content position))
        (push (cons (1+ (match-beginning 0)) (1+ (match-end 0))) spans)
        (setq position (match-end 0)))
      (nreverse spans))))

(defun szum-pinboard--locate (text pos content)
  "Classify where TEXT anchors near POS in CONTENT.
Return a plist whose :status is one of `adopted', `missing' or `ambiguous',
with the 1-based (START . END) span in :span when adopted.  The first
occurrence at or after POS minus `szum-pinboard-reanchor-radius' wins when it
starts within POS plus the radius; otherwise exactly one occurrence anywhere
in CONTENT is adopted."
  (let* ((pos (or pos 1))
         (start (max 1 (- pos szum-pinboard-reanchor-radius)))
         (limit (+ pos szum-pinboard-reanchor-radius))
         (spans (szum-pinboard--spans text content))
         (window (cl-find-if (lambda (span) (>= (car span) start)) spans)))
    (cond
     ((and window (<= (car window) limit))
      (list :status 'adopted :span window))
     ((= (length spans) 1)
      (list :status 'adopted :span (car spans)))
     ((null spans)
      (list :status 'missing))
     (t
      (list :status 'ambiguous)))))

;;;###autoload
(defun szum-pin-locate (text pos)
  "Return the 1-based (START . END) span of TEXT anchored near POS, or nil.
The current buffer's whole text is searched: the first occurrence at or after
POS minus `szum-pinboard-reanchor-radius' is used when it starts within POS
plus the radius; otherwise a unique occurrence anywhere in the text is used.
Nil means TEXT does not occur, or occurs more than once outside that window.
Positions are 1-based character offsets from the start of the buffer text,
which is what `szum-pinboard-add' stores in a pin."
  (let ((result (szum-pinboard--locate
                 text pos
                 (buffer-substring-no-properties
                  (point-min) (point-max)))))
    (and (eq (plist-get result :status) 'adopted)
         (plist-get result :span))))

(defun szum-pinboard--file-text (file)
  "Return the current text of FILE, or nil when it cannot be read.
An already open buffer is used as it is; otherwise the file is read into a
temporary buffer, so no buffer is visited and nothing is created."
  (let ((buffer (get-file-buffer file)))
    (cond
     ((and buffer (buffer-live-p buffer))
      (with-current-buffer buffer
        (save-restriction
          (widen)
          (buffer-substring-no-properties (point-min) (point-max)))))
     ((file-readable-p file)
      (szum-pinboard--read-file file))
     (t nil))))

(defun szum-pinboard--cached-file-text (file cache)
  "Return the text of FILE, remembering it in CACHE."
  (let ((cached (gethash file cache 'szum-pinboard--unread)))
    (if (not (eq cached 'szum-pinboard--unread))
        cached
      (let ((text (szum-pinboard--file-text file)))
        (puthash file text cache)
        text))))

(defun szum-pin--anchored (pin pos stale)
  "Return PIN with :pos set to POS and :stale set to STALE."
  (let ((copy (copy-sequence pin)))
    (setq copy (plist-put copy :pos pos))
    (plist-put copy :stale stale)))

(defun szum-pin--resolve (pin cache)
  "Return PIN re-anchored, using CACHE to remember file text.
A nil :file or an empty :text leaves PIN's text unanchored and marks it
missing; an unreadable file marks it gone-file; text that moved within
`szum-pinboard-reanchor-radius' or that occurs exactly once is adopted at its
new position.  Stale pins are returned, never dropped."
  (let ((file (plist-get pin :file))
        (text (plist-get pin :text)))
    (cond
     ((not (stringp file)) pin)
     ((not (stringp text)) (szum-pin--anchored pin nil 'missing))
     ((string-empty-p text) (szum-pin--anchored pin nil 'missing))
     (t
      (let ((content (szum-pinboard--cached-file-text file cache)))
        (if (null content)
            (szum-pin--anchored pin nil 'gone-file)
          (let ((result (szum-pinboard--locate
                         text (plist-get pin :pos) content)))
            (pcase (plist-get result :status)
              ('adopted
               (szum-pin--anchored pin (car (plist-get result :span)) nil))
              ('ambiguous
               (szum-pin--anchored pin nil 'ambiguous))
              (_
               (szum-pin--anchored pin nil 'missing))))))))))

;;;###autoload
(defun szum-pin-resolve (pin)
  "Return PIN with :pos and :stale updated by re-anchoring its text.
The text is looked up in the visited buffer of the pin's file when there is
one, else in the file as it is on disk."
  (szum-pin--resolve pin (make-hash-table :test #'equal)))

;;; Mutations

(defun szum-pinboard--kind-rank (kind)
  "Return the rendering rank of KIND.
Unknown kinds sort after the known ones, so a pin written by a newer version
is still shown."
  (pcase kind
    ('persistent 0)
    ('context 1)
    ('goal 2)
    (_ 3)))

(defun szum-pinboard--before-p (a b)
  "Return non-nil when pin A renders before pin B."
  (let ((rank-a (szum-pinboard--kind-rank (plist-get a :kind)))
        (rank-b (szum-pinboard--kind-rank (plist-get b :kind))))
    (if (/= rank-a rank-b)
        (< rank-a rank-b)
      (< (or (plist-get a :order) 0)
         (or (plist-get b :order) 0)))))

;;;###autoload
(defun szum-pinboard-ordered (board)
  "Return BOARD's pins sorted by kind rank and then by order.
The kind order is persistent, context, goal, so a rendered pinboard is
stable between calls."
  (sort (copy-sequence (szum-pinboard--pins board))
        #'szum-pinboard--before-p))

;;;###autoload
(defun szum-pinboard-goals (board)
  "Return BOARD's goal pins in rendering order."
  (cl-remove-if-not (lambda (pin) (eq (plist-get pin :kind) 'goal))
                    (szum-pinboard-ordered board)))

;;;###autoload
(defun szum-pinboard-find (board id)
  "Return the pin of BOARD with ID, or nil."
  (cl-loop for pin in (szum-pinboard--pins board)
           when (equal id (plist-get pin :id))
           return pin))

;;;###autoload
(defun szum-pinboard-add (board kind file beg end)
  "Add a pin of KIND to BOARD for the current buffer's BEG..END.
KIND is `persistent', `context' or `goal'; FILE is the absolute file name of
the buffer, or nil for a buffer that visits no file.  Signal `user-error' when
the region is blank, invalid, or overlaps an existing pin of the same file.
The new pin gets the next id and the same order, is appended, and BOARD is
saved.  Return the new pin."
  (unless (memq kind szum-pinboard--kinds)
    (user-error "szum-pinboard: unknown pin kind %s" kind))
  (let ((beg (if (markerp beg) (marker-position beg) beg))
        (end (if (markerp end) (marker-position end) end))
        text)
    (unless (and (integerp beg) (integerp end) (<= beg end))
      (user-error "szum-pinboard: invalid pin region"))
    (save-restriction
      (widen)
      (unless (and (>= beg (point-min)) (<= end (point-max)))
        (user-error "szum-pinboard: the pin region is outside the buffer"))
      (setq text (buffer-substring-no-properties beg end)))
    (when (string-blank-p text)
      (user-error "szum-pinboard: the pinned region is blank"))
    (let ((file (and (stringp file) (not (string-empty-p file))
                     (expand-file-name file))))
      (when file
        (dolist (pin (szum-pinboard--pins board))
          (let ((other-pos (plist-get pin :pos)))
            (when (and (equal file (plist-get pin :file))
                       (integerp other-pos)
                       (< beg (+ other-pos
                                 (length (or (plist-get pin :text) ""))))
                       (< other-pos end))
              (user-error "szum-pinboard: the region overlaps pin %d"
                          (plist-get pin :id))))))
      (let* ((id (szum-pinboard--next-id board))
             (pin (list :id id :kind kind :order id :file file :pos beg
                        :text text :stale nil)))
        (setf (szum-pinboard--next-id board) (1+ id))
        (setf (szum-pinboard--pins board)
              (append (szum-pinboard--pins board) (list pin)))
        (szum-pinboard-save board)
        pin))))

;;;###autoload
(defun szum-pinboard-remove (board id)
  "Remove the pin with ID from BOARD and save BOARD.
Return the removed pin, or nil when BOARD has no such pin; ids are never
reused."
  (let ((pin (szum-pinboard-find board id)))
    (when pin
      (setf (szum-pinboard--pins board)
            (delq pin (szum-pinboard--pins board)))
      (szum-pinboard-save board)
      pin)))

;;; Description

(defun szum-pinboard--summary (text)
  "Return the first line of TEXT, trimmed and shortened for one line."
  (let ((line (string-trim (or (car (split-string (or text "") "\n")) ""))))
    (if (> (length line) 72)
        (concat (substring line 0 69) "...")
      line)))

;;;###autoload
(defun szum-pinboard-description (pin)
  "Return a one-line completion description of PIN.
The form is \"ID KIND FILE:START-END — TEXT\", with the file name relative to
`default-directory' and TEXT the first line of the pinned text.  Stale pins
carry their staleness in parentheses."
  (let* ((file (plist-get pin :file))
         (pos (plist-get pin :pos))
         (text (or (plist-get pin :text) ""))
         (stale (plist-get pin :stale))
         (location (cond
                    ((and (stringp file) (integerp pos))
                     (format "%s:%d-%d" (file-relative-name file) pos
                             (+ pos (length text))))
                    ((stringp file)
                     (file-relative-name file)))))
    (concat (format "%s %s" (plist-get pin :id) (plist-get pin :kind))
            (if location (format " %s" location) "")
            " — " (szum-pinboard--summary text)
            (if stale (format " (%s)" stale) ""))))

(provide 'szum-pinboard)
;;; szum-pinboard.el ends here

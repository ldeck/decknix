;;; decknix-plan-review.el --- Interactive plan review with pluggable diagram backends -*- lexical-binding: t -*-

;; Author: decknix
;; Maintainer: decknix
;; Package-Requires: ((emacs "29.1"))
;; Keywords: agent, plan, review, mermaid, plantuml, d2, graphviz

;;; Commentary:
;;
;; Interactive plan-review workbench (`*Plan Review: <session>*', #157):
;;
;;   - Extracts phases and steps from ACP `plan' notifications
;;     (`decknix--agent-turn-plan') and/or Markdown plan text (headings,
;;     checkbox items, numbered steps).
;;   - Extracts fenced diagrams (`mermaid', `plantuml'/`puml', `d2',
;;     `dot'/`graphviz') and renders them asynchronously to SVG via
;;     pluggable CLI backends (`mmdc', `plantuml', `d2', `dot'), caching
;;     by SHA-256 content hash.
;;   - Supports inline per-step annotations (`a'/`c'/`RET'), editing (`e'),
;;     deletion (`k'/`d'), verdict cycling (`v': APPROVE -> REVISE -> REJECT),
;;     HTML canvas preview (`V'), `C-c C-c' submit back to the owning
;;     `agent-shell' session, and `C-c C-k' cancel.

;;; Code:

(require 'cl-lib)
(require 'json)
(require 'map)
(require 'seq)
(require 'subr-x)

(defgroup decknix-plan-review nil
  "Interactive plan review surface with pluggable diagram backends."
  :group 'decknix)

(defcustom decknix-plan-review-cache-dir
  (expand-file-name "~/.cache/decknix/plan-diagrams/")
  "Directory where rendered diagram SVGs and state files are cached."
  :type 'directory
  :group 'decknix-plan-review)

(defcustom decknix-plan-review-diagram-backends
  '((mermaid  . (".mmd"  . decknix-plan-review--cmd-mermaid))
    (plantuml . (".puml" . decknix-plan-review--cmd-plantuml))
    (d2       . (".d2"   . decknix-plan-review--cmd-d2))
    (dot      . (".dot"  . decknix-plan-review--cmd-dot)))
  "Alist mapping canonical diagram backend symbols to `(EXT . CMD-FN)'.
CMD-FN is called with `(IN-FILE OUT-SVG)' and returns the command argv list."
  :type '(alist :key-type symbol :value-type sexp)
  :group 'decknix-plan-review)

(defvar decknix-plan-review-runner-function #'decknix-plan-review--run-process
  "Function `(ARGV OUT-SVG CALLBACK)' that executes a diagram CLI asynchronously.
Tests override this to avoid spawning external binaries.")

(defvar decknix-plan-review-send-function nil
  "Optional override `(SESSION-BUF TEXT)' for sending submitted feedback.")

(defconst decknix-plan-review-verdicts '("APPROVE" "REVISE" "REJECT")
  "Verdict cycle order for plan review.")

(defvar-local decknix-plan-review--state nil
  "Buffer-local plist holding the current plan review state:
`:title', `:session-buffer', `:text', `:steps', `:annotations',
`:verdict', `:note', `:diagrams', `:diagram-status'.")

;; ── Diagram backend commands (pure) ──────────────────────────────────

(defun decknix-plan-review--cmd-mermaid (in-file out-svg)
  "Return `mmdc' argv to render IN-FILE to OUT-SVG."
  (list "mmdc" "-i" in-file "-o" out-svg "-b" "transparent"))

(defun decknix-plan-review--cmd-plantuml (in-file _out-svg)
  "Return `plantuml' argv to render IN-FILE to an SVG beside IN-FILE."
  (list "plantuml" "-tsvg" in-file))

(defun decknix-plan-review--cmd-d2 (in-file out-svg)
  "Return `d2' argv to render IN-FILE to OUT-SVG."
  (list "d2" in-file out-svg))

(defun decknix-plan-review--cmd-dot (in-file out-svg)
  "Return Graphviz `dot' argv to render IN-FILE to OUT-SVG."
  (list "dot" "-Tsvg" in-file "-o" out-svg))

(defun decknix-plan-review-normalize-backend (lang)
  "Map fenced-block language tag LANG to a canonical backend symbol, or nil.
Supports `mermaid', `plantuml'/`puml', `d2', and `dot'/`graphviz'.  Pure."
  (when (stringp lang)
    (pcase (downcase (string-trim lang))
      ("mermaid" 'mermaid)
      ((or "plantuml" "puml") 'plantuml)
      ("d2" 'd2)
      ((or "dot" "graphviz") 'dot)
      (_ nil))))

(defun decknix-plan-review-diagram-command (backend in-file out-svg)
  "Return the CLI command list for BACKEND rendering IN-FILE to OUT-SVG.  Pure."
  (when-let* ((entry (alist-get backend decknix-plan-review-diagram-backends))
              (fn (cdr entry)))
    (funcall fn in-file out-svg)))

;; ── Extraction: steps & diagrams (pure) ──────────────────────────────

(defun decknix-plan-review--normalize-status (status)
  "Normalize STATUS string or symbol to `completed', `in_progress', or `pending'."
  (let ((s (downcase (format "%s" (or status "pending")))))
    (cond
     ((member s '("completed" "done" "complete" "x")) "completed")
     ((member s '("in_progress" "in-progress" "working" "active" "~" "-")) "in_progress")
     (t "pending"))))

(defun decknix-plan-review-normalize-acp-plan (acp-plan)
  "Convert ACP-PLAN entries into canonical step plists.  Pure.
Each returned element is `(:index N :title STRING :status STRING :phase nil)'."
  (let ((idx 1)
        (out nil))
    (dolist (item (if (vectorp acp-plan) (append acp-plan nil) acp-plan))
      (let* ((title (or (and (listp item) (or (alist-get 'content item)
                                              (plist-get item :content)
                                              (alist-get 'title item)
                                              (plist-get item :title)))
                        (and (stringp item) item)))
             (status (and (listp item) (or (alist-get 'status item)
                                           (plist-get item :status)))))
        (when (and (stringp title) (not (string-empty-p (string-trim title))))
          (push (list :index idx
                      :title (string-trim title)
                      :status (decknix-plan-review--normalize-status status)
                      :phase nil)
                out)
          (setq idx (1+ idx)))))
    (nreverse out)))

(defun decknix-plan-review-extract-markdown-steps (text)
  "Extract phases and actionable steps from Markdown TEXT.  Pure.
Ignores lines inside fenced code blocks.  Recognises:
  - Headings (`## Phase ...') as phase grouping labels
  - Checkbox items (`- [ ] ...', `- [x] ...', `- [~] ...')
  - Numbered items (`1. ...', `2) ...')"
  (let ((in-fence nil)
        (phase nil)
        (idx 1)
        (steps nil))
    (dolist (line (split-string (or text "") "\n"))
      (cond
       ((string-match-p "^[ \t]*```" line)
        (setq in-fence (not in-fence)))
       ((not in-fence)
        (cond
         ((string-match "^[ \t]*##+[ \t]+\\(.+\\)$" line)
          (setq phase (string-trim (match-string 1 line))))
         ((string-match "^[ \t]*[-*+][ \t]+\\[\\([ xX~-]\\)\\][ \t]+\\(.+\\)$" line)
          (let ((mark (match-string 1 line))
                (title (string-trim (match-string 2 line))))
            (push (list :index idx
                        :title title
                        :status (decknix-plan-review--normalize-status mark)
                        :phase phase)
                  steps)
            (setq idx (1+ idx))))
         ((string-match "^[ \t]*\\([0-9]+\\)[.)][ \t]+\\(.+\\)$" line)
          (let* ((raw (string-trim (match-string 2 line)))
                 (status (cond
                          ((string-prefix-p "✓" raw) "completed")
                          ((string-prefix-p "◐" raw) "in_progress")
                          (t "pending")))
                 (title (string-trim (replace-regexp-in-string "\\`[✓◐○][ \t]*" "" raw))))
            (push (list :index idx
                        :title title
                        :status status
                        :phase phase)
                  steps)
            (setq idx (1+ idx))))))))
    (nreverse steps)))

(defun decknix-plan-review-extract-steps (acp-plan text)
  "Return canonical steps from ACP-PLAN when non-empty, else from TEXT.  Pure."
  (or (decknix-plan-review-normalize-acp-plan acp-plan)
      (decknix-plan-review-extract-markdown-steps text)))

(defun decknix-plan-review-extract-diagrams (text)
  "Extract fenced diagram blocks from TEXT.  Pure.
Supports `mermaid', `plantuml'/`puml', `d2', and `dot'/`graphviz'.
Returns a list of plists:
  `(:index N :lang STRING :backend SYMBOL :source STRING :hash STRING)'."
  (let ((lines (split-string (or text "") "\n"))
        (in-fence nil)
        (fence-lang nil)
        (fence-backend nil)
        (body-lines nil)
        (idx 1)
        (diagrams nil))
    (dolist (line lines)
      (if (not in-fence)
          (when (string-match "^[ \t]*```[ \t]*\\([a-zA-Z0-9_-]+\\)?[ \t]*$" line)
            (let* ((lang (or (match-string 1 line) ""))
                   (backend (decknix-plan-review-normalize-backend lang)))
              (setq in-fence t
                    fence-lang lang
                    fence-backend backend
                    body-lines nil)))
        (if (string-match-p "^[ \t]*```[ \t]*$" line)
            (progn
              (when fence-backend
                (let* ((src (string-trim (string-join (nreverse body-lines) "\n")))
                       (hash (secure-hash 'sha256 (format "%s:%s" fence-backend src))))
                  (unless (string-empty-p src)
                    (push (list :index idx
                                :lang fence-lang
                                :backend fence-backend
                                :source src
                                :hash (substring hash 0 16))
                          diagrams)
                    (setq idx (1+ idx)))))
              (setq in-fence nil
                    fence-lang nil
                    fence-backend nil
                    body-lines nil))
          (push line body-lines))))
    (nreverse diagrams)))

(defun decknix-plan-review-step-counts (steps)
  "Return `(:completed C :in-progress I :pending P :total T)' for STEPS.  Pure."
  (let ((c 0) (i 0) (p 0))
    (dolist (s steps)
      (pcase (plist-get s :status)
        ("completed" (setq c (1+ c)))
        ("in_progress" (setq i (1+ i)))
        (_ (setq p (1+ p)))))
    (list :completed c :in-progress i :pending p :total (+ c i p))))

;; ── Rendering & Feedback Formatting (pure) ───────────────────────────

(defun decknix-plan-review--step-glyph (status)
  "Return propertized status icon for STATUS."
  (pcase status
    ("completed" (propertize "✓" 'face 'success))
    ("in_progress" (propertize "◐" 'face 'warning))
    (_ (propertize "○" 'face 'font-lock-comment-face))))

(defun decknix-plan-review--verdict-badge (verdict)
  "Return propertized VERDICT string."
  (let ((v (or verdict "APPROVE")))
    (propertize v 'face
                (pcase v
                  ("APPROVE" 'success)
                  ("REVISE" 'warning)
                  ("REJECT" 'error)
                  (_ 'bold)))))

(defun decknix-plan-review-render (state)
  "Render `*Plan Review*' buffer text for STATE plist.  Pure."
  (let* ((title (or (plist-get state :title) "Session Plan"))
         (verdict (or (plist-get state :verdict) "APPROVE"))
         (note (string-trim (or (plist-get state :note) "")))
         (steps (plist-get state :steps))
         (annotations (plist-get state :annotations))
         (diagrams (plist-get state :diagrams))
         (diag-status (plist-get state :diagram-status))
         (counts (decknix-plan-review-step-counts steps))
         (last-phase :none))
    (concat
     (propertize (format "Plan Review: %s\n" title) 'face 'bold)
     (propertize
      (format "  verdict   %s\n" (decknix-plan-review--verdict-badge verdict))
      'decknix-plan-review-field 'verdict)
     (format "  progress  %d completed · %d in progress · %d pending (%d total)\n"
             (plist-get counts :completed)
             (plist-get counts :in-progress)
             (plist-get counts :pending)
             (plist-get counts :total))
     "  keys      v verdict · a/c annotate step · e edit · k delete · r render diagrams · V canvas · C-c C-c submit · C-c C-k cancel\n\n"
     (propertize "Overall Note\n" 'face 'bold)
     (propertize
      (concat "  " (if (string-empty-p note) "(none; press e to add an overall note)" note) "\n\n")
      'decknix-plan-review-field 'note)
     (propertize (format "Plan Steps (%d)\n" (length steps)) 'face 'bold)
     (if (null steps)
         "  (no structured steps extracted)\n\n"
       (concat
        (mapconcat
         (lambda (step)
           (let* ((idx (plist-get step :index))
                  (phase (plist-get step :phase))
                  (status (plist-get step :status))
                  (stitle (plist-get step :title))
                  (ann (alist-get idx annotations))
                  (phase-hdr
                   (if (and phase (not (equal phase last-phase)))
                       (progn
                         (setq last-phase phase)
                         (concat "\n  " (propertize phase 'face 'font-lock-function-name-face) "\n"))
                     ""))
                  (step-line
                   (propertize
                    (format "  %s %2d. %s\n"
                            (decknix-plan-review--step-glyph status)
                            idx stitle)
                    'decknix-plan-review-step-idx idx
                    'decknix-plan-review-step step))
                  (ann-line
                   (if (and ann (not (string-empty-p (string-trim ann))))
                       (propertize
                        (format "       ↳ [note] %s\n" (string-trim ann))
                        'face 'font-lock-warning-face
                        'decknix-plan-review-step-idx idx
                        'decknix-plan-review-annotation ann)
                     "")))
             (concat phase-hdr step-line ann-line)))
         steps "")
        "\n"))
     (if (null diagrams)
         ""
       (concat
        (propertize (format "Diagrams (%d)\n" (length diagrams)) 'face 'bold)
        (mapconcat
         (lambda (d)
           (let* ((d-idx (plist-get d :index))
                  (backend (plist-get d :backend))
                  (hash (plist-get d :hash))
                  (src (plist-get d :source))
                  (st (alist-get hash diag-status nil nil #'equal))
                  (status-str
                   (cond
                    ((and (plist-get st :ok) (plist-get st :svg))
                     (propertize (format "✓ SVG (%s)" (plist-get st :svg)) 'face 'success))
                    ((plist-get st :running)
                     (propertize "⋯ rendering..." 'face 'font-lock-comment-face))
                    ((plist-get st :error)
                     (propertize (format "✗ %s" (plist-get st :error)) 'face 'error))
                    (t (propertize "○ press r to render SVG" 'face 'font-lock-comment-face))))
                  (svg-path (and (plist-get st :ok) (plist-get st :svg)))
                  (img-str
                   (if (and svg-path
                            (file-readable-p svg-path)
                            (display-graphic-p)
                            (fboundp 'image-type-available-p)
                            (image-type-available-p 'svg))
                       (concat "    "
                               (propertize "[SVG diagram]"
                                           'display (create-image svg-path 'svg nil :max-width 760))
                               "\n")
                     "")))
             (propertize
              (concat
               (format "  Diagram #%d [%s]  %s\n" d-idx backend status-str)
               img-str
               (mapconcat (lambda (l) (concat "    " l))
                          (split-string src "\n") "\n")
               "\n\n")
              'decknix-plan-review-diagram d)))
         diagrams ""))))))

(defun decknix-plan-review-format-feedback (state)
  "Format STATE (`:verdict', `:note', `:steps', `:annotations') as feedback.
Pure."
  (let* ((verdict (or (plist-get state :verdict) "APPROVE"))
         (note (string-trim (or (plist-get state :note) "")))
         (steps (plist-get state :steps))
         (annotations (plist-get state :annotations))
         (lines nil))
    (dolist (cell (sort (copy-sequence annotations)
                        (lambda (a b) (< (car a) (car b)))))
      (let* ((idx (car cell))
             (ann (string-trim (or (cdr cell) "")))
             (step (seq-find (lambda (s) (eql (plist-get s :index) idx)) steps))
             (stitle (or (plist-get step :title) (format "Step %d" idx))))
        (unless (string-empty-p ann)
          (push (format "- Step %d (%s): %s" idx stitle ann) lines))))
    (setq lines (nreverse lines))
    (cond
     ((and (equal verdict "APPROVE") (string-empty-p note) (null lines))
      "Plan approved. Proceed.")
     ((equal verdict "APPROVE")
      (string-join
       (delq nil
             (list "Plan approved with notes:"
                   (unless (string-empty-p note) (concat "\n" note))
                   (when lines (concat "\n" (string-join lines "\n")))))
       "\n"))
     (t
      (string-join
       (delq nil
             (list (format "Plan review: %s" verdict)
                   (unless (string-empty-p note) (concat "\n" note))
                   (when lines
                     (concat "\nInline step feedback:\n" (string-join lines "\n")))))
       "\n")))))

(defun decknix-plan-review--html-escape (s)
  "HTML-escape string S.  Pure."
  (replace-regexp-in-string
   "\"" "&quot;"
   (replace-regexp-in-string
    ">" "&gt;"
    (replace-regexp-in-string
     "<" "&lt;"
     (replace-regexp-in-string "&" "&amp;" (or s ""))))))

(defun decknix-plan-review-canvas-html (state)
  "Generate self-contained HTML canvas for plan review STATE.  Pure."
  (let* ((esc #'decknix-plan-review--html-escape)
         (title (funcall esc (or (plist-get state :title) "Plan Review")))
         (verdict (funcall esc (or (plist-get state :verdict) "APPROVE")))
         (note (funcall esc (or (plist-get state :note) "")))
         (steps (plist-get state :steps))
         (annotations (plist-get state :annotations))
         (diagrams (plist-get state :diagrams))
         (diag-status (plist-get state :diagram-status))
         (counts (decknix-plan-review-step-counts steps)))
    (concat
     "<!doctype html><html><head><meta charset='utf-8'><title>Plan Review: " title "</title>"
     "<style>"
     "body{font-family:-apple-system,BlinkMacSystemFont,sans-serif;margin:0;background:#f8fafc;color:#1e293b;}"
     "header{background:#fff;border-bottom:1px solid #e2e8f0;padding:16px 24px;display:flex;justify-content:space-between;align-items:center;}"
     ".badge{background:#dbeafe;color:#1d4ed8;padding:4px 12px;border-radius:999px;font-weight:600;font-size:13px;}"
     "main{max-width:1100px;margin:24px auto;padding:0 24px;display:grid;gap:18px;}"
     ".card{background:#fff;border:1px solid #e2e8f0;border-radius:10px;padding:18px;}"
     "h2{margin:0 0 12px;font-size:14px;text-transform:uppercase;letter-spacing:.05em;color:#64748b;}"
     ".step{padding:8px 12px;border-bottom:1px solid #f1f5f9;display:flex;flex-direction:column;gap:4px;}"
     ".ann{border-left:3px solid #f59e0b;padding:6px 10px;background:#fffbeb;border-radius:4px;font-size:13px;}"
     "pre{white-space:pre-wrap;font-family:ui-monospace,SFMono-Regular,monospace;font-size:13px;background:#f8fafc;padding:12px;border-radius:6px;}"
     ".diagram{margin:12px 0;padding:12px;border:1px solid #e2e8f0;border-radius:8px;overflow:auto;}"
     "</style></head><body>"
     "<header><div><strong>Plan Review: " title "</strong>"
     " <span style='color:#64748b;font-size:13px;margin-left:12px;'>"
     (format "%d completed · %d in progress · %d pending"
             (plist-get counts :completed)
             (plist-get counts :in-progress)
             (plist-get counts :pending))
     "</span></div><div class='badge'>Verdict: " verdict "</div></header>"
     "<main>"
     (if (string-empty-p note) ""
       (concat "<div class='card'><h2>Overall Note</h2><pre>" note "</pre></div>"))
     "<div class='card'><h2>Plan Steps (" (number-to-string (length steps)) ")</h2>"
     (mapconcat
      (lambda (s)
        (let* ((idx (plist-get s :index))
               (status (plist-get s :status))
               (stitle (funcall esc (or (plist-get s :title) "")))
               (ann (alist-get idx annotations))
               (icon (pcase status ("completed" "✓") ("in_progress" "◐") (_ "○"))))
          (concat "<div class='step'><div><strong>"
                  (format "%s %d. " icon idx) "</strong>" stitle "</div>"
                  (if (and ann (not (string-empty-p (string-trim ann))))
                      (concat "<div class='ann'><strong>Note:</strong> "
                              (funcall esc (string-trim ann)) "</div>")
                    "")
                  "</div>")))
      steps "")
     "</div>"
     (if (null diagrams) ""
       (concat
        "<div class='card'><h2>Diagrams (" (number-to-string (length diagrams)) ")</h2>"
        (mapconcat
         (lambda (d)
           (let* ((hash (plist-get d :hash))
                  (backend (plist-get d :backend))
                  (src (funcall esc (or (plist-get d :source) "")))
                  (st (alist-get hash diag-status nil nil #'equal))
                  (svg-path (and (plist-get st :ok) (plist-get st :svg)))
                  (svg-inline
                   (if (and svg-path (file-readable-p svg-path))
                       (with-temp-buffer
                         (insert-file-contents svg-path)
                         (buffer-string))
                     nil)))
             (concat "<div class='diagram'><strong>Diagram #"
                     (number-to-string (plist-get d :index))
                     " (" (symbol-name backend) ")</strong>"
                     (or svg-inline (concat "<pre>" src "</pre>"))
                     "</div>")))
         diagrams "")
        "</div>"))
     "</main></body></html>\n")))

;; ── Async Diagram Rendering ──────────────────────────────────────────

(defun decknix-plan-review--run-process (argv out-svg callback)
  "Run ARGV asynchronously; invoke CALLBACK with `(OK PATH-OR-ERR)'."
  (let ((buf (generate-new-buffer " *decknix-plan-diagram*")))
    (condition-case err
        (make-process
         :name "decknix-plan-diagram"
         :buffer buf
         :command argv
         :connection-type 'pipe
         :noquery t
         :sentinel
         (lambda (proc _event)
           (unless (process-live-p proc)
             (let ((ok (and (eql 0 (process-exit-status proc))
                            (file-readable-p out-svg)))
                   (txt (with-current-buffer buf (string-trim (buffer-string)))))
               (kill-buffer buf)
               (funcall callback ok (if ok out-svg (if (string-empty-p txt) "render failed" txt)))))))
      (error
       (kill-buffer buf)
       (funcall callback nil (error-message-string err))))))

(defun decknix-plan-review-render-diagram (diagram callback)
  "Render DIAGRAM plist asynchronously via its configured backend.
Calls CALLBACK with `(OK SVG-OR-ERR)'."
  (let* ((backend (plist-get diagram :backend))
         (hash (plist-get diagram :hash))
         (src (plist-get diagram :source))
         (entry (alist-get backend decknix-plan-review-diagram-backends))
         (ext (or (car entry) ".txt"))
         (dir (file-name-as-directory decknix-plan-review-cache-dir))
         (in-file (expand-file-name (concat hash ext) dir))
         (out-svg (expand-file-name (concat hash ".svg") dir)))
    (if (not entry)
        (funcall callback nil (format "Unsupported backend: %s" backend))
      (make-directory dir t)
      (if (and (file-readable-p out-svg) (> (file-attribute-size (file-attributes out-svg)) 0))
          (funcall callback t out-svg)
        (with-temp-file in-file
          (insert src "\n"))
        (let ((argv (decknix-plan-review-diagram-command backend in-file out-svg)))
          (funcall decknix-plan-review-runner-function argv out-svg callback))))))

;; ── Interactive Workbench Commands ───────────────────────────────────

(defun decknix-plan-review--paint ()
  "Repaint the current `*Plan Review*' buffer, preserving line position."
  (let ((inhibit-read-only t)
        (line (line-number-at-pos)))
    (erase-buffer)
    (insert (decknix-plan-review-render decknix-plan-review--state))
    (goto-char (point-min))
    (forward-line (1- line))))

(defun decknix-plan-review-cycle-verdict ()
  "Cycle the plan review verdict (`APPROVE' -> `REVISE' -> `REJECT')."
  (interactive)
  (let* ((cur (or (plist-get decknix-plan-review--state :verdict) "APPROVE"))
         (pos (seq-position decknix-plan-review-verdicts cur))
         (next (nth (mod (1+ (or pos -1)) (length decknix-plan-review-verdicts))
                    decknix-plan-review-verdicts)))
    (setq decknix-plan-review--state
          (plist-put decknix-plan-review--state :verdict next))
    (decknix-plan-review--paint)
    (message "Plan verdict: %s" next)))

(defun decknix-plan-review-annotate-step (&optional step-idx comment)
  "Add or update an inline annotation COMMENT on STEP-IDX.
Defaults to the step at point."
  (interactive)
  (let* ((steps (plist-get decknix-plan-review--state :steps))
         (idx (or step-idx
                  (get-text-property (line-beginning-position) 'decknix-plan-review-step-idx)
                  (and steps (read-number "Annotate step number: " 1))))
         (anns (copy-sequence (plist-get decknix-plan-review--state :annotations)))
         (old (or (alist-get idx anns) ""))
         (new (or comment (read-string (format "Annotation for step %d: " idx) old))))
    (unless idx (user-error "No step at point"))
    (if (string-empty-p (string-trim new))
        (setq anns (assq-delete-all idx anns))
      (setf (alist-get idx anns) (string-trim new)))
    (setq decknix-plan-review--state
          (plist-put decknix-plan-review--state :annotations anns))
    ;; Adding step feedback automatically flips APPROVE -> REVISE unless user overrides.
    (when (and (not (string-empty-p (string-trim new)))
               (equal (plist-get decknix-plan-review--state :verdict) "APPROVE"))
      (setq decknix-plan-review--state
            (plist-put decknix-plan-review--state :verdict "REVISE")))
    (decknix-plan-review--paint)
    (message "Annotated step %d" idx)))

(defun decknix-plan-review-edit-at-point ()
  "Edit the step annotation at point, or the overall review note."
  (interactive)
  (let ((idx (get-text-property (line-beginning-position) 'decknix-plan-review-step-idx)))
    (if (numberp idx)
        (decknix-plan-review-annotate-step idx)
      (let* ((old (or (plist-get decknix-plan-review--state :note) ""))
             (new (read-string "Overall plan note: " old)))
        (setq decknix-plan-review--state
              (plist-put decknix-plan-review--state :note (string-trim new)))
        (decknix-plan-review--paint)
        (message "Updated overall plan note")))))

(defun decknix-plan-review-delete-annotation ()
  "Delete the inline annotation on the step at point."
  (interactive)
  (let ((idx (get-text-property (line-beginning-position) 'decknix-plan-review-step-idx)))
    (unless (numberp idx)
      (user-error "Move point to an annotated step first"))
    (let ((anns (assq-delete-all idx (copy-sequence (plist-get decknix-plan-review--state :annotations)))))
      (setq decknix-plan-review--state
            (plist-put decknix-plan-review--state :annotations anns))
      (decknix-plan-review--paint)
      (message "Deleted annotation on step %d" idx))))

(defun decknix-plan-review--move-step (direction)
  "Move point to the next step in DIRECTION (1 or -1)."
  (let ((here (get-text-property (point) 'decknix-plan-review-step-idx))
        (pos (point)))
    (while (and (if (> direction 0) (< pos (point-max)) (> pos (point-min)))
                (let ((p (get-text-property pos 'decknix-plan-review-step-idx)))
                  (or (null p) (eql p here))))
      (setq pos (+ pos direction)))
    (when (get-text-property pos 'decknix-plan-review-step-idx)
      (goto-char pos)
      (beginning-of-line))))

(defun decknix-plan-review-next-step ()
  "Move to the next plan step."
  (interactive)
  (decknix-plan-review--move-step 1))

(defun decknix-plan-review-prev-step ()
  "Move to the previous plan step."
  (interactive)
  (decknix-plan-review--move-step -1))

(defun decknix-plan-review-render-diagrams ()
  "Render all extracted diagrams in the current plan asynchronously."
  (interactive)
  (let ((diagrams (plist-get decknix-plan-review--state :diagrams))
        (buf (current-buffer)))
    (if (null diagrams)
        (message "No fenced diagrams (mermaid/plantuml/d2/dot) in this plan")
      (dolist (d diagrams)
        (let ((hash (plist-get d :hash))
              (st (copy-sequence (plist-get decknix-plan-review--state :diagram-status))))
          (setf (alist-get hash st nil nil #'equal) '(:running t))
          (setq decknix-plan-review--state
                (plist-put decknix-plan-review--state :diagram-status st))
          (decknix-plan-review--paint)
          (decknix-plan-review-render-diagram
           d
           (lambda (ok svg-or-err)
             (when (buffer-live-p buf)
               (with-current-buffer buf
                 (let ((cur (copy-sequence (plist-get decknix-plan-review--state :diagram-status))))
                   (setf (alist-get hash cur nil nil #'equal)
                         (if ok (list :ok t :svg svg-or-err) (list :error svg-or-err)))
                   (setq decknix-plan-review--state
                         (plist-put decknix-plan-review--state :diagram-status cur))
                   (decknix-plan-review--paint)))))))))))

(defun decknix-plan-review-open-canvas ()
  "Write an HTML canvas with steps, annotations, and rendered SVGs and open it."
  (interactive)
  (let* ((dir (file-name-as-directory decknix-plan-review-cache-dir))
         (out (expand-file-name "plan-canvas.html" dir))
         (html (decknix-plan-review-canvas-html decknix-plan-review--state)))
    (make-directory dir t)
    (with-temp-file out (insert html))
    (let ((url (concat "file://" out)))
      (if (and (display-graphic-p) (fboundp 'xwidget-webkit-browse-url))
          (xwidget-webkit-browse-url url)
        (browse-url url)))))

(declare-function comint-send-input "comint" (&optional no-newline artificial))

(defun decknix-plan-review--send-to-session (session-buf text)
  "Send TEXT to SESSION-BUF, or copy to `kill-ring' if not live."
  (cond
   (decknix-plan-review-send-function
    (funcall decknix-plan-review-send-function session-buf text))
   ((and (buffer-live-p session-buf)
         (get-buffer-process session-buf))
    (with-current-buffer session-buf
      (goto-char (point-max))
      (insert text)
      (comint-send-input)))
   (t
    (kill-new text)
    (message "Copied plan review feedback to kill-ring (no live session process)"))))

(defun decknix-plan-review-submit ()
  "Confirm and send the plan review verdict and annotations back to the agent."
  (interactive)
  (let* ((verdict (or (plist-get decknix-plan-review--state :verdict) "APPROVE"))
         (anns (plist-get decknix-plan-review--state :annotations))
         (session-buf (plist-get decknix-plan-review--state :session-buffer))
         (feedback (decknix-plan-review-format-feedback decknix-plan-review--state)))
    (when (yes-or-no-p
           (format "Submit plan review (%s, %d step annotation%s)%s? "
                   verdict (length anns) (if (= (length anns) 1) "" "s")
                   (if (buffer-live-p session-buf)
                       (format " to %s" (buffer-name session-buf))
                     " (to kill-ring)")))
      (decknix-plan-review--send-to-session session-buf feedback)
      (quit-window t)
      (message "Submitted plan review (%s)" verdict))))

(defun decknix-plan-review-cancel ()
  "Cancel the plan review and close the window."
  (interactive)
  (when (yes-or-no-p "Cancel plan review and close window? ")
    (quit-window t)
    (message "Cancelled plan review")))

(defvar decknix-plan-review-mode-map
  (let ((map (make-sparse-keymap)))
    (define-key map (kbd "RET") #'decknix-plan-review-annotate-step)
    (define-key map (kbd "a") #'decknix-plan-review-annotate-step)
    (define-key map (kbd "c") #'decknix-plan-review-annotate-step)
    (define-key map (kbd "e") #'decknix-plan-review-edit-at-point)
    (define-key map (kbd "k") #'decknix-plan-review-delete-annotation)
    (define-key map (kbd "d") #'decknix-plan-review-delete-annotation)
    (define-key map (kbd "v") #'decknix-plan-review-cycle-verdict)
    (define-key map (kbd "n") #'decknix-plan-review-next-step)
    (define-key map (kbd "p") #'decknix-plan-review-prev-step)
    (define-key map (kbd "r") #'decknix-plan-review-render-diagrams)
    (define-key map (kbd "g") #'decknix-plan-review-render-diagrams)
    (define-key map (kbd "V") #'decknix-plan-review-open-canvas)
    (define-key map (kbd "C-c C-c") #'decknix-plan-review-submit)
    (define-key map (kbd "C-c C-k") #'decknix-plan-review-cancel)
    (define-key map (kbd "q") #'quit-window)
    map)
  "Keymap for `decknix-plan-review-mode'.")

(define-derived-mode decknix-plan-review-mode special-mode "PlanReview"
  "Interactive workbench for reviewing an agent's plan, diagrams, and steps.
\\{decknix-plan-review-mode-map}"
  (setq truncate-lines nil)
  (buffer-disable-undo))

;; ── Entry Points ─────────────────────────────────────────────────────

(defvar decknix--agent-turn-plan)
(defvar decknix--agent-turn-closing-text)

;;;###autoload
(defun decknix-plan-review-open (title text &optional acp-plan session-buffer)
  "Open `*Plan Review: TITLE*' for TEXT and optional ACP-PLAN.
Associates the review buffer with SESSION-BUFFER when non-nil."
  (let* ((buf (get-buffer-create (format "*Plan Review: %s*" title)))
         (steps (decknix-plan-review-extract-steps acp-plan text))
         (diagrams (decknix-plan-review-extract-diagrams text)))
    (with-current-buffer buf
      (unless (derived-mode-p 'decknix-plan-review-mode)
        (decknix-plan-review-mode))
      (setq decknix-plan-review--state
            (list :title title
                  :session-buffer session-buffer
                  :text text
                  :steps steps
                  :annotations nil
                  :verdict "APPROVE"
                  :note ""
                  :diagrams diagrams
                  :diagram-status nil))
      (decknix-plan-review--paint)
      (when diagrams
        (decknix-plan-review-render-diagrams)))
    (pop-to-buffer buf)
    buf))

;;;###autoload
(defun decknix-plan-review (&optional buffer)
  "Open a plan review workbench for BUFFER.
Defaults to the current buffer or the session at point in the sidebar."
  (interactive)
  (let* ((src (or buffer
                  (get-text-property (line-beginning-position) 'agent-shell-workspace-buffer)
                  (current-buffer)))
         (title (buffer-name src))
         (acp-plan (buffer-local-value 'decknix--agent-turn-plan src))
         (closing (buffer-local-value 'decknix--agent-turn-closing-text src))
         (text (or (and (stringp closing) (not (string-empty-p (string-trim closing))) closing)
                   (with-current-buffer src
                     (buffer-substring-no-properties
                      (max (point-min) (- (point-max) 20000))
                      (point-max))))))
    (decknix-plan-review-open title text acp-plan src)))

(provide 'decknix-plan-review)
;;; decknix-plan-review.el ends here

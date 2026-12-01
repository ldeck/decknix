;;; decknix-task-journey.el --- Per-session subtask-journey timeline view (C-c s j) -*- lexical-binding: t -*-

;; Author: decknix
;; Maintainer: decknix
;; Package-Requires: ((emacs "29.1") (decknix-task-lineage "0.1"))
;; Keywords: agent, journey, timeline, lineage, progress

;;; Commentary:
;;
;; Per-session subtask-journey timeline (`*Task Journey: <session>*',
;; bound to `C-c s j', #155).  Collects the session's task lineage
;; (tickets, ACP/Markdown plan subtasks, primary + subagent sessions,
;; linked PRs, and deployment environments) into a `decknix-task-lineage'
;; structure and renders a horizontal pipeline bar plus per-stage items
;; with jump-to actions (`RET' open URL/buffer, `v' open `*PR Review*',
;; `P' open `*Plan Review*', `a' open `*Agent Resources*').

;;; Code:

(require 'cl-lib)
(require 'seq)
(require 'subr-x)
(require 'decknix-task-lineage)

(declare-function decknix--agent-current-conv-key "ext:decknix-agent-shell-main")
(declare-function decknix--agent-buffer-session-id "decknix-agent-buffer-lookup" (&optional buf))
(declare-function decknix--agent-tags-for-buffer "decknix-agent-tags-read" (buffer))
(declare-function decknix--agent-linked-prs "decknix-agent-link-store" (conv-key))
(declare-function decknix--agent-session-subagents "decknix-agent-session-history" (session-id &optional provider-id))
(declare-function decknix-agent-buffer-status "decknix-agent-auto-close" (buffer))
(declare-function decknix-pr-review-view-open "decknix-pr-review-view" (owner repo number &optional url))
(declare-function decknix-plan-review "decknix-plan-review" (&optional buffer))
(declare-function decknix-agent-resourcing "decknix-agent-resourcing-ui" ())
(declare-function decknix--agent-pr-parse-url "decknix-agent-url-parse" (url))

(defvar decknix--agent-turn-plan)
(defvar decknix--agent-provider-id)
(defvar decknix--hub-wip)
(defvar decknix--hub-reviews)
(defvar decknix--hub-jira-tasks)

(defvar-local decknix-task-journey--source-buffer nil
  "Originating `agent-shell' buffer for this journey view.")

(defvar-local decknix-task-journey--lineage nil
  "Current `decknix-task-lineage' plist rendered in this buffer.")

;; ── Pure rendering ───────────────────────────────────────────────────

(defun decknix-task-journey--state-glyph (state)
  "Return propertized glyph for STATE (`done', `wip', `blocked', `todo')."
  (pcase state
    ('done    (propertize "✓" 'face 'success))
    ('wip     (propertize "◐" 'face 'warning))
    ('blocked (propertize "✗" 'face 'error))
    (_        (propertize "○" 'face 'font-lock-comment-face))))

(defun decknix-task-journey-render-pipeline (stages done-p)
  "Render the horizontal stage pipeline bar for STAGES and DONE-P.  Pure."
  (let ((pills
         (mapcar
          (lambda (s)
            (let* ((st (plist-get s :state))
                   (lbl (plist-get s :label))
                   (items (plist-get s :items))
                   (count (length items)))
              (format "[%s %s%s]"
                      (decknix-task-journey--state-glyph st)
                      lbl
                      (if (> count 0) (format " %d" count) ""))))
          stages))
        (done-pill
         (format "[%s Done]"
                 (decknix-task-journey--state-glyph (if done-p 'done 'todo)))))
    (concat "  " (string-join (append pills (list done-pill)) " ──► ") "\n")))

(defun decknix-task-journey-render (lineage)
  "Render `*Task Journey*' buffer text from LINEAGE plist.  Pure."
  (let* ((id (or (plist-get lineage :id) "session"))
         (title (or (plist-get lineage :title) ""))
         (phase (or (plist-get lineage :phase) 'todo))
         (done-p (plist-get lineage :done-p))
         (stages (plist-get lineage :stages)))
    (concat
     (propertize (format "Task Journey: %s%s\n"
                         id
                         (if (string-empty-p title) "" (format "  (%s)" title)))
                 'face 'bold)
     (format "  phase     %s\n"
             (propertize (symbol-name phase)
                         'face (pcase phase
                                 ('done 'success)
                                 ('blocked 'error)
                                 ((or 'review 'shipping 'in-progress) 'warning)
                                 (_ 'font-lock-comment-face))))
     (decknix-task-journey-render-pipeline stages done-p)
     "  keys      RET open · n/p move · v PR review · P plan review · a resources · g refresh · q quit\n\n"
     (mapconcat
      (lambda (stage)
        (let ((label (plist-get stage :label))
              (st (plist-get stage :state))
              (items (plist-get stage :items)))
          (concat
           (propertize (format "%s %s (%d)\n"
                               (decknix-task-journey--state-glyph st)
                               label (length items))
                       'face 'bold)
           (if (null items)
               (propertize "    (none)\n\n" 'face 'font-lock-comment-face)
             (concat
              (mapconcat
               (lambda (it)
                 (propertize
                  (format "    %s %s\n"
                          (decknix-task-journey--state-glyph (plist-get it :state))
                          (plist-get it :label))
                  'decknix-task-journey-item it))
               items "")
              "\n")))))
      stages ""))))

;; ── Live collection ──────────────────────────────────────────────────

(defun decknix-task-journey--hub-prs ()
  "Return flat list of hub PR alists (WIP + review)."
  (append
   (copy-sequence (alist-get 'items (bound-and-true-p decknix--hub-reviews)))
   (mapcan (lambda (r) (copy-sequence (alist-get 'prs r)))
           (alist-get 'repos (bound-and-true-p decknix--hub-wip)))))

(defun decknix-task-journey--collect (buf)
  "Collect a `decknix-task-lineage' plist for session BUFFER BUF."
  (with-current-buffer buf
    (let* ((bname (buffer-name buf))
           (conv-key (and (fboundp 'decknix--agent-current-conv-key)
                          (decknix--agent-current-conv-key)))
           (sid (and (fboundp 'decknix--agent-buffer-session-id)
                     (decknix--agent-buffer-session-id buf)))
           (provider (bound-and-true-p decknix--agent-provider-id))
           (tags (and (fboundp 'decknix--agent-tags-for-buffer)
                      (decknix--agent-tags-for-buffer buf)))
           (keys (decknix-task-lineage-extract-ticket-keys (cons bname tags)))
           (jira-all (alist-get 'issues (bound-and-true-p decknix--hub-jira-tasks)))
           (tasks (if keys
                      (mapcar
                       (lambda (k)
                         (or (seq-find (lambda (j) (equal (alist-get 'key j) k)) jira-all)
                             (list :key k :title "" :status "in_progress")))
                       keys)
                    nil))
           (plan (bound-and-true-p decknix--agent-turn-plan))
           (subtasks (let ((idx 0))
                       (mapcar (lambda (p)
                                 (setq idx (1+ idx))
                                 (list :index idx
                                       :title (or (alist-get 'content p) (plist-get p :content) "step")
                                       :status (or (alist-get 'status p) (plist-get p :status) "pending")))
                               (if (vectorp plan) (append plan nil) plan))))
           (status (or (and (fboundp 'decknix-agent-buffer-status)
                            (ignore-errors (decknix-agent-buffer-status buf)))
                       "ready"))
           (subs (and sid (fboundp 'decknix--agent-session-subagents)
                      (ignore-errors (decknix--agent-session-subagents sid provider))))
           (sessions
            (cons (list :name bname :status status :buffer buf)
                  (mapcar (lambda (s)
                            (list :name (or (alist-get 'firstUserMessage s)
                                            (alist-get 'sessionId s) "subagent")
                                  :status "done"
                                  :subagent-p t))
                          subs)))
           (linked (and conv-key (fboundp 'decknix--agent-linked-prs)
                        (decknix--agent-linked-prs conv-key)))
           (hub-prs (decknix-task-journey--hub-prs))
           (prs
            (delq nil
                  (mapcar
                   (lambda (lp)
                     (let* ((url (or (and (hash-table-p lp) (gethash "url" lp))
                                     (alist-get 'url lp)))
                            (match (and url (seq-find (lambda (h) (equal (alist-get 'url h) url))
                                                      hub-prs)))
                            (parsed (and url (fboundp 'decknix--agent-pr-parse-url)
                                         (decknix--agent-pr-parse-url url))))
                       (or match
                           (and url
                                (list :url url
                                      :repo (if parsed (nth 1 parsed) "")
                                      :number (if parsed (nth 2 parsed) nil)
                                      :state "OPEN")))))
                   linked)))
           (deploys
            (mapcan
             (lambda (pr)
               (mapcar (lambda (env)
                         (list :env (or (alist-get 'name env) (alist-get 'env env) "env")
                               :status (or (alist-get 'status env) "deployed")
                               :url (alist-get 'url env)))
                       (alist-get 'environments pr)))
             prs)))
      (decknix-task-lineage-build
       (list :id (or (car keys) bname)
             :title (if keys bname "")
             :tasks tasks
             :subtasks subtasks
             :sessions sessions
             :prs prs
             :deploys deploys)))))

;; ── Interactive commands ─────────────────────────────────────────────

(defun decknix-task-journey--paint ()
  "Repaint the current `*Task Journey*' buffer."
  (let ((inhibit-read-only t)
        (line (line-number-at-pos)))
    (erase-buffer)
    (insert (decknix-task-journey-render decknix-task-journey--lineage))
    (goto-char (point-min))
    (forward-line (1- line))))

(defun decknix-task-journey-refresh ()
  "Recompute and repaint the task journey for the source session."
  (interactive)
  (when (buffer-live-p decknix-task-journey--source-buffer)
    (setq decknix-task-journey--lineage
          (decknix-task-journey--collect decknix-task-journey--source-buffer)))
  (decknix-task-journey--paint))

(defun decknix-task-journey-open-at-point ()
  "Open the journey item at point (session buffer, URL, or plan review)."
  (interactive)
  (let ((item (get-text-property (line-beginning-position) 'decknix-task-journey-item)))
    (unless item (user-error "No journey item on this line"))
    (let ((buf (plist-get item :buffer))
          (url (plist-get item :url)))
      (cond
       ((buffer-live-p buf) (pop-to-buffer buf))
       ((and url (not (string-empty-p url))) (browse-url url))
       ((eq (plist-get item :kind) 'subtask)
        (when (and (buffer-live-p decknix-task-journey--source-buffer)
                   (fboundp 'decknix-plan-review))
          (decknix-plan-review decknix-task-journey--source-buffer)))
       (t (message "%s" (plist-get item :label)))))))

(defun decknix-task-journey-open-pr-review ()
  "Open `*PR Review*' for the PR item at point."
  (interactive)
  (let* ((item (get-text-property (line-beginning-position) 'decknix-task-journey-item))
         (url (and item (plist-get item :url)))
         (parsed (and url (fboundp 'decknix--agent-pr-parse-url)
                      (decknix--agent-pr-parse-url url))))
    (unless parsed (user-error "Move point to a PR item with a GitHub URL first"))
    (decknix-pr-review-view-open (nth 0 parsed) (nth 1 parsed) (nth 2 parsed) url)))

(defun decknix-task-journey-open-plan-review ()
  "Open `*Plan Review*' for this journey's session."
  (interactive)
  (unless (buffer-live-p decknix-task-journey--source-buffer)
    (user-error "Source session buffer is no longer live"))
  (decknix-plan-review decknix-task-journey--source-buffer))

(defun decknix-task-journey-open-resources ()
  "Open `*Agent Resources*' for this journey's session."
  (interactive)
  (unless (buffer-live-p decknix-task-journey--source-buffer)
    (user-error "Source session buffer is no longer live"))
  (with-current-buffer decknix-task-journey--source-buffer
    (decknix-agent-resourcing)))

(defun decknix-task-journey--move (direction)
  "Move point to the next journey item in DIRECTION (1 or -1)."
  (let ((here (get-text-property (point) 'decknix-task-journey-item))
        (pos (point)))
    (while (and (if (> direction 0) (< pos (point-max)) (> pos (point-min)))
                (let ((p (get-text-property pos 'decknix-task-journey-item)))
                  (or (null p) (eq p here))))
      (setq pos (+ pos direction)))
    (when (get-text-property pos 'decknix-task-journey-item)
      (goto-char pos)
      (beginning-of-line))))

(defun decknix-task-journey-next ()
  "Move to the next journey item."
  (interactive)
  (decknix-task-journey--move 1))

(defun decknix-task-journey-prev ()
  "Move to the previous journey item."
  (interactive)
  (decknix-task-journey--move -1))

(defvar decknix-task-journey-mode-map
  (let ((map (make-sparse-keymap)))
    (define-key map (kbd "RET") #'decknix-task-journey-open-at-point)
    (define-key map (kbd "o")   #'decknix-task-journey-open-at-point)
    (define-key map (kbd "v")   #'decknix-task-journey-open-pr-review)
    (define-key map (kbd "P")   #'decknix-task-journey-open-plan-review)
    (define-key map (kbd "a")   #'decknix-task-journey-open-resources)
    (define-key map (kbd "n")   #'decknix-task-journey-next)
    (define-key map (kbd "p")   #'decknix-task-journey-prev)
    (define-key map (kbd "g")   #'decknix-task-journey-refresh)
    (define-key map (kbd "q")   #'quit-window)
    map)
  "Keymap for `decknix-task-journey-mode'.")

(define-derived-mode decknix-task-journey-mode special-mode "TaskJourney"
  "Per-session subtask-journey timeline view.
\\{decknix-task-journey-mode-map}"
  (setq truncate-lines nil)
  (buffer-disable-undo))

;;;###autoload
(defun decknix-task-journey (&optional buffer)
  "Open the `*Task Journey*' timeline view for BUFFER (`C-c s j').
Defaults to the current buffer or the session at point in the sidebar."
  (interactive)
  (let* ((src (or buffer
                  (get-text-property (line-beginning-position) 'agent-shell-workspace-buffer)
                  (current-buffer)))
         (lineage (decknix-task-journey--collect src))
         (buf (get-buffer-create (format "*Task Journey: %s*" (plist-get lineage :id)))))
    (with-current-buffer buf
      (unless (derived-mode-p 'decknix-task-journey-mode)
        (decknix-task-journey-mode))
      (setq decknix-task-journey--source-buffer src
            decknix-task-journey--lineage lineage)
      (decknix-task-journey--paint))
    (pop-to-buffer buf)
    buf))

(provide 'decknix-task-journey)
;;; decknix-task-journey.el ends here

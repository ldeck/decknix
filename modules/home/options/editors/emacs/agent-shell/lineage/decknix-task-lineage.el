;;; decknix-task-lineage.el --- Unified task->subtask->session->PR->deploy lineage -*- lexical-binding: t -*-

;; Author: decknix
;; Maintainer: decknix
;; Package-Requires: ((emacs "29.1"))
;; Keywords: agent, lineage, progress, task, pr, deploy

;;; Commentary:
;;
;; Provider-agnostic task lineage model (#154): threads a work unit
;; through `task -> subtasks -> sessions -> PRs -> deploy -> done' as a
;; single addressable structure with roll-up completion and attention.
;;
;; Everything in this file is pure and testable without live buffers or
;; network calls.  See `decknix-task-journey' (#155) for the interactive
;; `C-c s j' timeline view built on top of this model.

;;; Code:

(require 'cl-lib)
(require 'seq)
(require 'subr-x)

(defgroup decknix-task-lineage nil
  "Unified task lineage model across tasks, sessions, PRs, and deploys."
  :group 'decknix)

(defcustom decknix-task-lineage-ticket-regexp
  "\\b\\([A-Z][A-Z0-9]+-[0-9]+\\)\\b"
  "Regexp matching an issue tracker key (e.g. `PROJ-123') in tags or branches."
  :type 'regexp
  :group 'decknix-task-lineage)

(defconst decknix-task-lineage--attention-rank
  '((none . 0) (green . 1) (amber . 2) (red . 3))
  "Priority order for attention roll-up; higher rank wins.")

(defun decknix-task-lineage-attention-max (a b)
  "Return the higher-priority attention symbol of A and B.  Pure."
  (let* ((a (or a 'none))
         (b (or b 'none))
         (ra (alist-get a decknix-task-lineage--attention-rank 0))
         (rb (alist-get b decknix-task-lineage--attention-rank 0)))
    (if (>= ra rb) a b)))

(defun decknix-task-lineage-rollup-attention (items)
  "Return the worst `:attention' symbol across ITEMS.  Pure."
  (let ((acc 'none))
    (dolist (it items acc)
      (setq acc (decknix-task-lineage-attention-max
                 acc (plist-get it :attention))))))

(defun decknix-task-lineage-extract-ticket-keys (strings)
  "Extract unique ticket keys matching `decknix-task-lineage-ticket-regexp'.
STRINGS is a list of strings (tags, branch names, titles).  Pure."
  (let ((keys nil)
        (case-fold-search nil))
    (dolist (s strings)
      (when (stringp s)
        (let ((pos 0))
          (while (string-match decknix-task-lineage-ticket-regexp s pos)
            (let ((k (match-string 1 s)))
              (unless (member k keys)
                (push k keys)))
            (setq pos (match-end 0))))))
    (nreverse keys)))

;; ── Stage item normalisers (pure) ────────────────────────────────────

(defun decknix-task-lineage-task-item (task)
  "Normalize a tracker TASK alist or plist into a lineage item.  Pure."
  (let* ((key (or (plist-get task :key) (alist-get 'key task)
                  (plist-get task :id) (alist-get 'id task) "?"))
         (summary (or (plist-get task :title) (alist-get 'summary task)
                      (alist-get 'title task) ""))
         (url (or (plist-get task :url) (alist-get 'url task)))
         (status-raw (downcase (format "%s" (or (plist-get task :status)
                                                (alist-get 'status task)
                                                (alist-get 'status_category task)
                                                "todo"))))
         (state (cond
                 ((member status-raw '("done" "closed" "resolved" "complete" "completed"))
                  'done)
                 ((member status-raw '("blocked" "impediment"))
                  'blocked)
                 ((member status-raw '("in progress" "in_progress" "indeterminate"
                                       "code review" "review" "wip"))
                  'wip)
                 (t 'todo)))
         (attention (pcase state
                      ('blocked 'red)
                      ('done 'green)
                      ('wip 'amber)
                      (_ 'none))))
    (list :id key
          :kind 'task
          :label (if (string-empty-p summary) key (format "%s  %s" key summary))
          :url url
          :state state
          :attention attention)))

(defun decknix-task-lineage-subtask-item (step)
  "Normalize a plan STEP plist or subtask alist into a lineage item.  Pure."
  (let* ((idx (or (plist-get step :index) (alist-get 'index step) 1))
         (title (or (plist-get step :title) (alist-get 'title step)
                    (alist-get 'content step) (plist-get step :content) "?"))
         (status-raw (downcase (format "%s" (or (plist-get step :status)
                                                (alist-get 'status step) "pending"))))
         (state (cond
                 ((member status-raw '("completed" "done" "complete")) 'done)
                 ((member status-raw '("blocked")) 'blocked)
                 ((member status-raw '("in_progress" "in-progress" "wip")) 'wip)
                 (t 'todo)))
         (attention (pcase state
                      ('blocked 'red)
                      ('done 'green)
                      ('wip 'amber)
                      (_ 'none))))
    (list :id (format "step-%s" idx)
          :kind 'subtask
          :label (format "%d. %s" idx title)
          :url (plist-get step :url)
          :state state
          :attention attention)))

(defun decknix-task-lineage-session-item (session)
  "Normalize a SESSION plist into a lineage item.  Pure.
SESSION has `:name', `:status', `:buffer', `:exchanges', `:subagent-p'."
  (let* ((name (or (plist-get session :name) "session"))
         (status (downcase (format "%s" (or (plist-get session :status) "ready"))))
         (state (cond
                 ((member status '("done" "finished" "completed")) 'done)
                 ((member status '("killed" "error" "blocked")) 'blocked)
                 ((member status '("working" "asking" "waiting")) 'wip)
                 (t 'wip)))
         (attention (cond
                     ((equal status "asking") 'amber)
                     ((equal status "waiting") 'amber)
                     ((equal status "killed") 'red)
                     ((eq state 'done) 'green)
                     (t 'none))))
    (list :id name
          :kind (if (plist-get session :subagent-p) 'subagent 'session)
          :label (format "%s  [%s]" name status)
          :buffer (plist-get session :buffer)
          :state state
          :attention attention)))

(defun decknix-task-lineage-pr-item (pr)
  "Normalize a PR alist/plist into a lineage item.  Pure."
  (let* ((repo (or (plist-get pr :repo) (alist-get 'repo pr) ""))
         (num (or (plist-get pr :number) (alist-get 'number pr)))
         (title (or (plist-get pr :title) (alist-get 'title pr) ""))
         (url (or (plist-get pr :url) (alist-get 'url pr)))
         (state-raw (upcase (format "%s" (or (plist-get pr :state)
                                             (alist-get 'state pr) "OPEN"))))
         (merged (or (plist-get pr :merged)
                     (and (alist-get 'merged_at pr)
                          (not (string-empty-p (format "%s" (alist-get 'merged_at pr)))))
                     (equal state-raw "MERGED")))
         (draft (eq (or (plist-get pr :draft) (alist-get 'draft pr)) t))
         (ci (or (plist-get pr :ci-status)
                 (alist-get 'status (alist-get 'ci pr))))
         (state (cond
                 (merged 'done)
                 ((equal (downcase (format "%s" (or ci ""))) "fail") 'blocked)
                 (draft 'todo)
                 (t 'wip)))
         (attention (cond
                     ((eq state 'blocked) 'red)
                     (merged 'green)
                     ((not draft) 'amber)
                     (t 'none)))
         (ref (if (and (not (string-empty-p repo)) num)
                  (format "%s#%s" repo num)
                (or url "PR"))))
    (list :id ref
          :kind 'pr
          :label (string-trim (format "%s  %s" ref title))
          :url url
          :repo repo
          :number num
          :state state
          :attention attention)))

(defun decknix-task-lineage-deploy-item (deploy)
  "Normalize a DEPLOY target alist/plist into a lineage item.  Pure.
DEPLOY has `:env' (or `name'), `:status', and optional `:url'."
  (let* ((env (or (plist-get deploy :env) (alist-get 'env deploy)
                  (alist-get 'name deploy) "prd"))
         (status-raw (downcase (format "%s" (or (plist-get deploy :status)
                                                (alist-get 'status deploy)
                                                "pending"))))
         (url (or (plist-get deploy :url) (alist-get 'url deploy)))
         (state (cond
                 ((member status-raw '("deployed" "healthy" "succeeded" "done" "merged"))
                  'done)
                 ((member status-raw '("failed" "degraded" "error" "blocked"))
                  'blocked)
                 ((member status-raw '("promoting" "running" "in_progress" "wip"))
                  'wip)
                 (t 'todo)))
         (attention (pcase state
                      ('blocked 'red)
                      ('done 'green)
                      ('wip 'amber)
                      (_ 'none))))
    (list :id (format "deploy-%s" env)
          :kind 'deploy
          :label (format "%s  [%s]" env status-raw)
          :url url
          :state state
          :attention attention)))

;; ── Stage & Overall Roll-up (pure) ───────────────────────────────────

(defun decknix-task-lineage--stage-state (items)
  "Derive aggregate stage state (`todo' | `wip' | `blocked' | `done') from ITEMS."
  (cond
   ((null items) 'todo)
   ((seq-some (lambda (i) (eq (plist-get i :state) 'blocked)) items) 'blocked)
   ((seq-every-p (lambda (i) (eq (plist-get i :state) 'done)) items) 'done)
   ((seq-some (lambda (i) (memq (plist-get i :state) '(wip done))) items) 'wip)
   (t 'todo)))

(defun decknix-task-lineage-build (spec)
  "Build a unified task lineage plist from SPEC.  Pure.
SPEC keys:
  `:id'        primary ticket or conversation identifier
  `:title'     human title
  `:tasks'     list of tracker task alists/plists
  `:subtasks'  list of plan step plists or subtask alists
  `:sessions'  list of session plists
  `:prs'       list of PR alists/plists
  `:deploys'   list of deploy alists/plists"
  (let* ((task-items (mapcar #'decknix-task-lineage-task-item (plist-get spec :tasks)))
         (sub-items (mapcar #'decknix-task-lineage-subtask-item (plist-get spec :subtasks)))
         (sess-items (mapcar #'decknix-task-lineage-session-item (plist-get spec :sessions)))
         (pr-items (mapcar #'decknix-task-lineage-pr-item (plist-get spec :prs)))
         (dep-items (mapcar #'decknix-task-lineage-deploy-item (plist-get spec :deploys)))
         (stages
          (list (list :stage 'task     :label "Task"     :state (decknix-task-lineage--stage-state task-items) :attention (decknix-task-lineage-rollup-attention task-items) :items task-items)
                (list :stage 'subtasks :label "Subtasks" :state (decknix-task-lineage--stage-state sub-items)  :attention (decknix-task-lineage-rollup-attention sub-items)  :items sub-items)
                (list :stage 'sessions :label "Sessions" :state (decknix-task-lineage--stage-state sess-items) :attention (decknix-task-lineage-rollup-attention sess-items) :items sess-items)
                (list :stage 'prs      :label "PRs"      :state (decknix-task-lineage--stage-state pr-items)   :attention (decknix-task-lineage-rollup-attention pr-items)   :items pr-items)
                (list :stage 'deploy   :label "Deploy"   :state (decknix-task-lineage--stage-state dep-items)  :attention (decknix-task-lineage-rollup-attention dep-items)  :items dep-items)))
         (all-items (append task-items sub-items sess-items pr-items dep-items))
         (attention (decknix-task-lineage-rollup-attention all-items))
         (any-blocked (seq-some (lambda (s) (eq (plist-get s :state) 'blocked)) stages))
         (prs-done (and pr-items (eq (decknix-task-lineage--stage-state pr-items) 'done)))
         (deps-done (or (null dep-items) (eq (decknix-task-lineage--stage-state dep-items) 'done)))
         (subs-done (or (null sub-items) (eq (decknix-task-lineage--stage-state sub-items) 'done)))
         (done-p (and (not any-blocked)
                      subs-done
                      (or (and pr-items prs-done deps-done)
                          (and (null pr-items)
                               task-items
                               (eq (decknix-task-lineage--stage-state task-items) 'done)))))
         (phase (cond
                 (any-blocked 'blocked)
                 (done-p 'done)
                 ((and pr-items prs-done (not deps-done)) 'shipping)
                 (pr-items 'review)
                 ((or (eq (decknix-task-lineage--stage-state sub-items) 'wip)
                      (eq (decknix-task-lineage--stage-state sess-items) 'wip))
                  'in-progress)
                 (t 'todo))))
    (list :id (or (plist-get spec :id) "session")
          :title (or (plist-get spec :title) "")
          :phase phase
          :done-p done-p
          :attention attention
          :stages stages)))

(provide 'decknix-task-lineage)
;;; decknix-task-lineage.el ends here

;;; decknix-sidebar-layout-render.el --- Session-first sidebar render -*- lexical-binding: t -*-

;; Author: decknix
;; Maintainer: decknix
;; Package-Requires: ((emacs "29.1") (decknix-sidebar-layout "0.1"))
;; Keywords: agent, hub, sidebar

;;; Commentary:
;;
;; Side-effecting half of `decknix-sidebar-layout': the Reviews and WIP
;; sections, their expansion state, and the row properties the actions read.
;;
;; Gated on `decknix-sidebar-layout-enable'.  With it nil the sidebar renders
;; exactly as before, because this replaces three established sections
;; (Requests, WIP, Live) at once and a single variable is a cheaper rollback
;; than a revert.

;;; Code:

(require 'decknix-sidebar-layout)
(require 'decknix-state-io)
(require 'decknix-attention)
(require 'decknix-hub-icons)
(require 'cl-lib)
(require 'seq)

(declare-function decknix--hub-review-session-snapshot "decknix-agent-shell-hub" ())
(declare-function decknix--hub-requests-attention-visible-p
                  "decknix-hub-attention-filter" (item))
(declare-function decknix--hub-requests-reviewed-visible-p
                  "decknix-hub-attention-filter" (item))
(declare-function decknix--hub-requests-draft-visible-p
                  "decknix-hub-attention-filter" (item))
(declare-function decknix--hub-requests-conflict-visible-p
                  "decknix-hub-attention-filter" (item))
(declare-function decknix--hub-requests-not-mine-visible-p
                  "decknix-hub-attention-filter" (item))
(declare-function agent-shell-workspace-sidebar-refresh "agent-shell-workspace" ())

(defvar decknix-sidebar-layout-enable t
  "When non-nil, render the session-first Reviews/WIP/Unattached sections.
Set nil to fall back to the previous Requests/WIP/Live layout.")

(defvar decknix-sidebar-layout-reviews-attention-only t
  "When non-nil (default), Reviews lists only repos that want something.

That means a blocked session or a PR with no session.  A repo whose
sessions are all `working' or `ready' is in flight and wants nothing; at
the top of the sidebar it competes with the rows that do.  Toggle with
\[decknix-layout-toggle-attention-only]; the count held back is always
shown, so the section never shrinks silently.")

(defvar decknix--layout-expanded (make-hash-table :test 'equal)
  "Repo -> non-nil when its Reviews group is expanded.")

(defvar decknix--layout-state-file
  (expand-file-name "~/.config/decknix/hub/sidebar-layout.el")
  "Where expansion state is persisted across restarts.")

(declare-function decknix--sidebar-render-section-header
                  "decknix-sidebar-format" (title &optional section-id))

(defun decknix--layout-save-state ()
  "Persist which groups are expanded."
  (ignore-errors
    (let ((repos nil))
      (maphash (lambda (k v) (when v (push k repos))) decknix--layout-expanded)
      (with-temp-file decknix--layout-state-file
        (decknix-state-io-prin1 (sort repos #'string<) (current-buffer))))))

(defun decknix--layout-load-state ()
  "Restore expansion state, if any was saved."
  (ignore-errors
    (when (file-readable-p decknix--layout-state-file)
      (let ((repos (decknix-state-io-read-list decknix--layout-state-file
                                               #'stringp)))
        (clrhash decknix--layout-expanded)
        (dolist (r repos) (puthash r t decknix--layout-expanded))))))

(defun decknix--layout-expanded-p (repo)
  "Return non-nil when REPO's group is expanded."
  (gethash repo decknix--layout-expanded))

(defun decknix-layout-toggle-expand ()
  "Expand or collapse the group or held-items row at point."
  (interactive)
  (let ((repo (or (get-text-property (line-beginning-position)
                                     'decknix-layout-repo)
                  (get-text-property (line-beginning-position)
                                     'decknix-layout-expand-key)
                  ;; Only TAB reads this: it sits on a coordinator's row,
                  ;; where RET must still go to the session.
                  (get-text-property (line-beginning-position)
                                     'decknix-layout-collapse-key))))
    (unless repo (user-error "Nothing to expand on this row"))
    (if (decknix--layout-expanded-p repo)
        (remhash repo decknix--layout-expanded)
      (puthash repo t decknix--layout-expanded))
    (decknix--layout-save-state)
    (when (fboundp 'agent-shell-workspace-sidebar-refresh)
      (agent-shell-workspace-sidebar-refresh))))

(defun decknix-layout-toggle-attention-only ()
  "Toggle whether Reviews lists only repos that want something."
  (interactive)
  (setq decknix-sidebar-layout-reviews-attention-only
        (not decknix-sidebar-layout-reviews-attention-only))
  (when (fboundp 'agent-shell-workspace-sidebar-refresh)
    (agent-shell-workspace-sidebar-refresh))
  (message "Reviews: %s"
           (if decknix-sidebar-layout-reviews-attention-only
               "only what wants me" "everything")))

(defun decknix-layout-toggle-enable ()
  "Turn the session-first sidebar layout on or off.

Off restores the previous Requests/WIP/Live sections, which is why the
toggles for those are only offered when it IS off -- under the new layout
their renders are skipped, so they would be switches that change nothing."
  (interactive)
  (setq decknix-sidebar-layout-enable (not decknix-sidebar-layout-enable))
  (when (fboundp 'agent-shell-workspace-sidebar-refresh)
    (agent-shell-workspace-sidebar-refresh))
  (message "Sidebar layout: %s"
           (if decknix-sidebar-layout-enable "session-first" "previous")))

;; Defined above their cyclers: a `setq' on a variable whose `defvar' comes
;; later compiles as a free-variable assignment, which is a warning now and
;; a lexical-binding trap the moment this file is reorganised.
(defvar decknix-sidebar-layout-items-per-repo 5
  "Most PRs plus worktrees to list under one repo, or nil for all.

Listing every item flat gave the two widgetportal sessions eleven rows
each.  A handful per repo restores the visibility the refactor lost without
returning to that; the remainder is reported, never silently dropped.")

(defvar decknix-sidebar-layout-dormant-limit 12
  "Most unattended items to render, or nil for all.
Items, not repo groups: the section lists the individual worktrees and PRs
that want something, having previously listed one row per repo with a
tally that said nothing about whether any of it wanted you.  Unattended
work is a backlog, not a queue, so it stays bounded -- an unbounded list
of every branch ever left behind pushes the sections that need action off
screen.  The number held back is always reported.")

(defconst decknix-sidebar-layout-items-cycle '(3 5 10 nil)
  "Cycle for `decknix-sidebar-layout-items-per-repo'; nil means all.")

(defun decknix-layout-cycle-items-per-repo ()
  "Cycle how many items are listed under one repo in WIP."
  (interactive)
  (let* ((cur decknix-sidebar-layout-items-per-repo)
         (pos (seq-position decknix-sidebar-layout-items-cycle cur))
         (next (nth (mod (1+ (or pos -1))
                         (length decknix-sidebar-layout-items-cycle))
                    decknix-sidebar-layout-items-cycle)))
    (setq decknix-sidebar-layout-items-per-repo next)
    (when (fboundp 'agent-shell-workspace-sidebar-refresh)
      (agent-shell-workspace-sidebar-refresh))
    (message "WIP items per repo: %s" (or next "all"))))

(defconst decknix-sidebar-layout-dormant-cycle '(6 12 24 nil)
  "Cycle for `decknix-sidebar-layout-dormant-limit'; nil means all.")

(defcustom decknix-sidebar-wip-detail-mode 'all
  "How much PR/worktree detail to expand under WIP sessions.
`active'     (Option A) expand claims only for the active session or one asking you.
`actionable' (Option B) expand claims for the active session, asking sessions, or actionable PRs.
`all'        expand every repo and PR under every WIP session."
  :type '(choice (const active) (const actionable) (const all))
  :group 'decknix)

(defconst decknix-sidebar-wip-detail-cycle '(active actionable all)
  "Cycle order for `decknix-sidebar-wip-detail-mode'.")

(defun decknix-layout-cycle-wip-detail ()
  "Cycle WIP detail expansion mode (`active' -> `actionable' -> `all')."
  (interactive)
  (let* ((cur decknix-sidebar-wip-detail-mode)
         (pos (seq-position decknix-sidebar-wip-detail-cycle cur))
         (next (nth (mod (1+ (or pos -1))
                         (length decknix-sidebar-wip-detail-cycle))
                    decknix-sidebar-wip-detail-cycle)))
    (setq decknix-sidebar-wip-detail-mode next)
    (when (fboundp 'agent-shell-workspace-sidebar-refresh)
      (agent-shell-workspace-sidebar-refresh))
    (message "WIP detail mode: %s" next)))

(defcustom decknix-sidebar-strip-coordinator-tags nil
  "When non-nil, strip a coordinator's scope tags from its nested lane labels."
  :type 'boolean
  :group 'decknix)

(defcustom decknix-sidebar-show-engine-badge nil
  "When non-nil, show a compact engine tier badge (`v8', `v10', `v12', `vtx', `cdx') on lanes."
  :type 'boolean
  :group 'decknix)

(defcustom decknix-sidebar-compact-team-lanes nil
  "When non-nil, collapse idle team lanes into a `lanes: 01 02...' pill strip and consolidate team repos beneath."
  :type 'boolean
  :group 'decknix)

(defcustom decknix-sidebar-use-nerd-icons nil
  "When non-nil, use 1-cell Nerd Font Mono icons for Git repos, branches, ship queue, and vendor tasks."
  :type 'boolean
  :group 'decknix)

(defun decknix--layout-nerd-icon (char &optional fg weight)
  "Return 1-cell Nerd Font Mono icon string for CHAR, optionally with FG and WEIGHT."
  (let ((spec (append '(:family "JetBrainsMono Nerd Font Mono")
                      (when fg (list :foreground fg))
                      (when weight (list :weight weight)))))
    (propertize (string char) 'face spec 'font-lock-face spec)))

(defun decknix-layout-toggle-compact-team-lanes ()
  "Toggle compact `lanes: [01][02]...' strip for coordinator teams."
  (interactive)
  (setq decknix-sidebar-compact-team-lanes (not decknix-sidebar-compact-team-lanes))
  (when (fboundp 'agent-shell-workspace-sidebar-refresh)
    (agent-shell-workspace-sidebar-refresh))
  (message "Compact team lanes: %s" (if decknix-sidebar-compact-team-lanes "on" "off")))

(defun decknix-layout-toggle-engine-badge ()
  "Toggle showing engine badges on lane rows in the sidebar."
  (interactive)
  (setq decknix-sidebar-show-engine-badge (not decknix-sidebar-show-engine-badge))
  (when (fboundp 'agent-shell-workspace-sidebar-refresh)
    (agent-shell-workspace-sidebar-refresh))
  (message "Sidebar engine badges: %s" (if decknix-sidebar-show-engine-badge "on" "off")))

(defun decknix-layout-cycle-dormant-limit ()
  "Cycle how many unattended items are listed."
  (interactive)
  (let* ((cur decknix-sidebar-layout-dormant-limit)
         (pos (seq-position decknix-sidebar-layout-dormant-cycle cur))
         (next (nth (mod (1+ (or pos -1))
                         (length decknix-sidebar-layout-dormant-cycle))
                    decknix-sidebar-layout-dormant-cycle)))
    (setq decknix-sidebar-layout-dormant-limit next)
    (when (fboundp 'agent-shell-workspace-sidebar-refresh)
      (agent-shell-workspace-sidebar-refresh))
    (message "Unattended items shown: %s" (or next "all"))))

(defcustom decknix-sidebar-min-width 32
  "Minimum column width used when rendering the sidebar."
  :type 'integer
  :group 'decknix)

(defvar decknix--layout-last-sidebar-width nil
  "Last observed character width of the sidebar window.")

(defun decknix--layout-sidebar-width ()
  "Return the width of the sidebar window, falling back to the last known width or 48.

Resolved from the buffer rather than from `window-width' with no argument:
the render runs with whatever window is selected (and under diff-render inside
the scratch buffer ` *decknix-sidebar-render*'), so we resolve the sidebar
buffer's own window."
  (let ((win (or (get-buffer-window (current-buffer))
                 (get-buffer-window (current-buffer) t)
                 (and (boundp 'agent-shell-workspace-sidebar-buffer-name)
                      (or (get-buffer-window agent-shell-workspace-sidebar-buffer-name)
                          (get-buffer-window agent-shell-workspace-sidebar-buffer-name t))))))
    ;; Not `window-width': that counts the line-number gutter, so with
    ;; `display-line-numbers' on every row ran four columns past the edge
    ;; and its right-hand status was the part cut off.
    (max decknix-sidebar-min-width
         (if (window-live-p win)
             (setq decknix--layout-last-sidebar-width (window-max-chars-per-line win))
           (or decknix--layout-last-sidebar-width 48)))))

(defun decknix-sidebar-layout-setup-buffer ()
  "Give the sidebar buffer its whole window width for rows.
Line numbers are off: under `global-display-line-numbers-mode' the gutter
took four columns the rows had been sized for, so the right-hand status
was clipped to `rea' and `wo'.  Lines never wrap."
  (when (bound-and-true-p display-line-numbers-mode)
    (display-line-numbers-mode -1))
  (setq-local display-line-numbers nil)
  (setq-local truncate-lines t))

(add-hook 'agent-shell-workspace-sidebar-mode-hook #'decknix-sidebar-layout-setup-buffer)
(with-eval-after-load 'display-line-numbers
  (when (boundp 'display-line-numbers-exempt-modes)
    (add-to-list 'display-line-numbers-exempt-modes 'agent-shell-workspace-sidebar-mode)))

(declare-function decknix-board-focus-active-p "decknix-board-focus" ())
(declare-function decknix-board-focus-title "decknix-board-focus" ())
(declare-function decknix-board-focus-sessions "decknix-board-focus" (sessions))
(declare-function decknix-board-focus-repo-p "decknix-board-focus" (repo))
(declare-function decknix-board-focus-path-p "decknix-board-focus" (path))
(declare-function decknix-board-focus-elsewhere-count "decknix-board-focus" (sessions))

(defun decknix--layout-focus-p ()
  "Non-nil when the sidebar is focused on a board."
  (and (fboundp 'decknix-board-focus-active-p) (decknix-board-focus-active-p)))

(defun decknix--layout-focus-repo-p (repo &optional path)
  "Non-nil when REPO (or, failing that, PATH) is inside the board focus.
Always without a focus.  The focus package owns the rule; this layer only
asks, so the sidebar and the board cannot drift apart."
  (or (not (decknix--layout-focus-p))
      (and repo (decknix-board-focus-repo-p repo))
      (and path (decknix-board-focus-path-p path))))

(defun decknix--layout-all-sessions ()
  "Return the live session snapshot, ignoring any focus, or nil."
  (and (fboundp 'decknix--hub-review-session-snapshot)
       (ignore-errors (decknix--hub-review-session-snapshot))))

(defun decknix--layout-sessions ()
  "Return the live session snapshot, narrowed to the board focus if any."
  (let ((all (decknix--layout-all-sessions)))
    (if (decknix--layout-focus-p) (decknix-board-focus-sessions all) all)))

(defun decknix--layout-raw-feed-items ()
  "Return the unfiltered review feed, narrowed to the board focus if any."
  (seq-filter (lambda (item) (decknix--layout-focus-repo-p (alist-get 'repo item)))
              (and (boundp 'decknix--hub-reviews)
                   (alist-get 'items decknix--hub-reviews))))

(defvar decknix--hub-reviews)

(defun decknix--layout-feed-items ()
  "Return the hub's request items, or nil.

Reads the same `decknix--hub-reviews' the old Requests render used, and
applies the SAME visibility filters -- otherwise folding Requests into
Reviews would quietly re-show every draft, conflicted and already-reviewed
PR those filters exist to hide."
  (let ((items (decknix--layout-raw-feed-items)))
    (if (fboundp 'decknix--hub-requests-attention-visible-p)
        (seq-filter
         (lambda (item)
           (and (decknix--hub-requests-attention-visible-p item)
                (decknix--hub-requests-reviewed-visible-p item)
                (decknix--hub-requests-draft-visible-p item)
                (decknix--hub-requests-conflict-visible-p item)
                (or (not (fboundp 'decknix--hub-requests-not-mine-visible-p))
                    (decknix--hub-requests-not-mine-visible-p item))))
         items)
      items)))

(defvar decknix--hub-wip)
(defvar decknix--hub-jira-tasks)
(defvar decknix--hub-kargo-stages)
(defvar decknix--hub-deploys)
(defvar decknix--hub-token-quotas)
(defvar decknix--hub-meta)
(defvar decknix--agent-provider-id)

(declare-function decknix--sidebar-render-subagents
                  "decknix-agent-shell-workspace" (line-num session-id provider-id))
(declare-function decknix--agent-buffer-session-id
                  "decknix-agent-buffer-lookup" (&optional buf))

(defvar decknix-sidebar-layout-subagent-limit 10
  "Most sub-agents listed when a session\'s summary row is expanded.")

(defun decknix--layout-subagents-of (buffer-name)
  "Return ((SUB . STATE) ...) for BUFFER-NAME\'s sub-agents, newest first."
  (let ((buf (and buffer-name (get-buffer buffer-name))))
    (when (and buf (buffer-live-p buf)
               (fboundp 'decknix--agent-session-subagents)
               (fboundp 'decknix--agent-subagent-state))
      (let ((sid (ignore-errors (decknix--agent-buffer-session-id buf)))
            (provider (and (local-variable-p 'decknix--agent-provider-id buf)
                           (buffer-local-value 'decknix--agent-provider-id buf)))
            (now (float-time)))
        (when (and sid provider)
          (mapcar (lambda (s)
                    (cons s (decknix--layout-subagent-state
                             s (decknix--agent-subagent-state s now t))))
                  (ignore-errors (decknix--agent-session-subagents sid provider))))))))

(defun decknix--layout-subagent-row (sub state indent width)
  "Return the row for one SUB in STATE at INDENT, fitted to WIDTH."
  (let* ((age (and (alist-get 'modified sub)
                   (fboundp 'decknix--hub-format-age)
                   (decknix--hub-format-age (alist-get 'modified sub))))
         (left (format "%s↳ %s " indent (decknix--layout-subagent-glyph state)))
         (right (or age ""))
         (room (max 1 (- width (string-width left) (string-width right) 1)))
         (label (decknix--layout-subagent-label sub))
         (label (if (> (string-width label) room)
                    (concat (truncate-string-to-width label (max 1 (1- room))) "…")
                  label)))
    (concat left label
            (make-string (max 1 (- width (string-width left) (string-width label)
                                   (string-width right)))
                         ?\s)
            (propertize right 'face 'shadow))))

(defun decknix--layout-render-subagents (line-num buffer-name &optional width)
  "Render BUFFER-NAME\'s sub-agents under its row.  Returns LINE-NUM.

One child is shown as itself.  Several collapse to one summary row,
`↳ 6 agents ◐2 ■1 ●3\', expanding on RET to a row per child named by its
type and task.  Each child row opens its details on RET.

They had rendered one row per child, every one reading `↳ C\' and the
PARENT\'s name, so six children took six rows and said nothing about which
was doing what.  Unless `decknix-sidebar-show-finished-subagents\' is
set, done and stopped children are left out of both the summary and the
list, so a session whose children have all finished renders no row."
  (let* ((width (or width 48))
         (shown (decknix--layout-visible-subagents
                 (decknix--layout-subagents-of buffer-name)))
         (key (concat "subagents:" (or buffer-name ""))))
    (cl-flet ((child (pair indent)
                (insert (propertize (decknix--layout-subagent-row (car pair) (cdr pair) indent width)
                                    'decknix-layout-subagent (car pair)
                                    'help-echo "RET for this agent's details")
                        "\n")
                (setq line-num (1+ line-num))))
      (cond
       ((null shown))
       ((= 1 (length shown)) (child (car shown) "    "))
       (t
        (insert (propertize (concat "    ↳ " (decknix--layout-subagent-summary (mapcar #'cdr shown)))
                            'decknix-layout-expand-key key
                            'help-echo "RET to list these agents")
                "\n")
        (setq line-num (1+ line-num))
        (when (decknix--layout-expanded-p key)
          ;; Capped: one session had run 156.  Newest first, so the cap
          ;; keeps the ones still likely to matter.
          (dolist (pair (seq-take shown decknix-sidebar-layout-subagent-limit))
            (child pair "      "))
          (when (> (length shown) decknix-sidebar-layout-subagent-limit)
            (insert (propertize (format "        … %d more"
                                        (- (length shown) decknix-sidebar-layout-subagent-limit))
                                'face 'font-lock-comment-face)
                    "\n")
            (setq line-num (1+ line-num))))))))
  line-num)

(defvar-local decknix--layout-subagent-file nil
  "Transcript file of the sub-agent shown in this buffer.")

(defun decknix--layout-subagent-last-text (file)
  "Return the last assistant text in sub-agent transcript FILE, or nil.
Reads only the file\'s tail: a sub-agent transcript can run to megabytes."
  (when (and file (file-readable-p file))
    (let* ((size (file-attribute-size (file-attributes file)))
           (start (max 0 (- size 262144)))
           (last nil))
      (with-temp-buffer
        (insert-file-contents file nil start size)
        (dolist (line (split-string (buffer-string) "\n" t))
          (let ((o (ignore-errors
                     (json-parse-string line :object-type 'alist :array-type 'list
                                        :null-object nil :false-object nil))))
            (when (equal "assistant" (alist-get 'role (alist-get 'message o)))
              (let ((text (mapconcat (lambda (c) (or (and (equal "text" (alist-get 'type c))
                                                           (alist-get 'text c))
                                                      ""))
                                     (let ((c (alist-get 'content (alist-get 'message o))))
                                       (if (listp c) c nil))
                                     "")))
                (unless (string-empty-p (string-trim text)) (setq last text)))))))
      last)))

(defun decknix-layout-subagent-show (sub)
  "Show SUB\'s details: what it was asked to do, its state, and its last word."
  (interactive (list (get-text-property (line-beginning-position) 'decknix-layout-subagent)))
  (unless sub (user-error "No sub-agent on this row"))
  (let* ((file (alist-get 'filePath sub))
         (buf (get-buffer-create (format "*Agent: %s*" (decknix--layout-subagent-label sub)))))
    (with-current-buffer buf
      (let ((inhibit-read-only t))
        (erase-buffer)
        (insert (propertize (decknix--layout-subagent-label sub) 'face 'bold) "\n\n")
        (dolist (row `(("Type" . ,(alist-get 'agentType sub))
                       ("Task" . ,(alist-get 'description sub))
                       ("Stopped by you" . ,(and (eq (alist-get 'stoppedByUser sub) t) "yes"))
                       ("Last active" . ,(alist-get 'modified sub))
                       ("Transcript" . ,(and file (abbreviate-file-name file)))))
          (when (cdr row) (insert (format "%-15s %s\n" (car row) (cdr row)))))
        (insert "\n" (propertize "Last message" 'face 'bold) "\n\n"
                (or (decknix--layout-subagent-last-text file) "(none yet)") "\n"
                "\n" (propertize "o open transcript   q quit" 'face 'shadow) "\n"))
      (special-mode)
      (setq-local decknix--layout-subagent-file file)
      (local-set-key (kbd "o") (lambda () (interactive)
                                 (if decknix--layout-subagent-file
                                     (find-file-read-only decknix--layout-subagent-file)
                                   (user-error "No transcript recorded"))))
      (goto-char (point-min)))
    (pop-to-buffer buf)))

(defun decknix--layout-wip-repos ()
  "Return the hub WIP feed's repos list, narrowed to the focus, or nil."
  (seq-filter (lambda (repo) (decknix--layout-focus-repo-p (alist-get 'repo repo)))
              (and (boundp 'decknix--hub-wip)
                   (alist-get 'repos decknix--hub-wip))))

(declare-function decknix--hub-wt-audit-refresh-if-stale "decknix-hub-wt-stale" ())

(defun decknix--layout-worktrees ()
  "Return cached worktree records, kicking an async audit when stale.

The kick used to live inside `decknix--hub-render-wip', which this layout
no longer calls -- so nothing refreshed the cache and every repo reported
`0 wt' forever.  Measured straight after a switch: `wt-cache-ready' nil,
0 rows, and the worktree a session was actually sitting in invisible.

`-if-stale' is async and self-guarding (one subprocess at a time), so
calling it from the render path cannot queue an audit per paint."
  (when (fboundp 'decknix--hub-wt-audit-refresh-if-stale)
    (ignore-errors (decknix--hub-wt-audit-refresh-if-stale)))
  (seq-filter (lambda (wt) (decknix--layout-focus-repo-p (plist-get wt :repo)
                                                         (plist-get wt :path)))
              (and (fboundp 'decknix-hub-wt-rows)
                   (ignore-errors (decknix-hub-wt-rows)))))

(defun decknix--layout-short-name (buffer-name)
  "Return BUFFER-NAME without the agent wrapper."
  (replace-regexp-in-string
   "\\`\\*\\(Claude\\|Pi\\|Auggie\\|Codex\\|Gemini\\|Antigravity\\)?:? ?\\|\\*\\'" ""
   (or buffer-name "")))

(defun decknix--layout-session-buffer (session)
  "Return SESSION's live agent buffer, or nil."
  (let ((buf (and session (get-buffer (or (nth 0 session) "")))))
    (and (buffer-live-p buf) buf)))

(defun decknix-layout-buffer-at (pos)
  "Return the live agent buffer the sidebar row at POS stands for, or nil.

Rows rendered by this layout name their session three ways, and upstream
only knew the first, so its goto refused every WIP row."
  (let ((b (or (get-text-property pos 'agent-shell-workspace-buffer)
               (get-text-property pos 'decknix-layout-buffer)
               (nth 0 (get-text-property pos 'decknix-layout-session))
               ;; The question line under a blocked session: RET and `i' act
               ;; on its session, though `n'/`p' pass over it.
               (nth 0 (get-text-property pos 'decknix-layout-ask))
               ;; Likewise its current/next lines.
               (nth 0 (get-text-property pos 'decknix-layout-line-of)))))
    (when (stringp b) (setq b (get-buffer b)))
    (and (bufferp b) (buffer-live-p b) b)))

(defun decknix-layout-pr-live-sessions (pr sessions)
  "Return the live buffers of those SESSIONS covering review PR."
  (delq nil (mapcar #'decknix--layout-session-buffer
                    (decknix--layout-pr-sessions sessions (plist-get pr :key)))))

(defun decknix-layout-ret-action (pos)
  "Return what RET should do on a Reviews PR row at POS, or nil.

  (goto BUF)     exactly one live session covers the PR: go to it
  (choose BUFS)  several do: let the user pick
  nil            none, or not a Reviews PR row: the caller's default

The session is what wants attention on a covered PR; the PR itself is a
click away on M-RET.  RET used to open GitHub, which is the one thing a
reader looking at a blocked session did not want."
  (let ((pr (get-text-property pos 'decknix-layout-pr)))
    (when pr
      (let ((bufs (decknix-layout-pr-live-sessions pr (decknix--layout-sessions))))
        (cond ((null bufs) nil)
              ((null (cdr bufs)) (list 'goto (car bufs)))
              (t (list 'choose bufs)))))))

(defconst decknix-layout-actionable-props
  '(agent-shell-workspace-buffer decknix-layout-buffer decknix-layout-session
    decknix-layout-repo decknix-layout-pr decknix-hub-type
    decknix-layout-expand-key decknix-layout-subagent decknix-layout-worktree
    decknix-layout-claim decknix-layout-orphan-prune decknix-previous-session
    decknix-sidebar-saved-session decknix-repo-sync-problem
    decknix-repo-sync-collapsed decknix-layout-lane-pills)
  "Row properties that give RET something to do.
`n' and `p' stop only on rows carrying one, so headers, blank lines and
counted tails are skipped.")

(defun decknix-layout-actionable-p (pos)
  "Return non-nil when the row at POS has an action."
  (seq-some (lambda (prop) (get-text-property pos prop))
            decknix-layout-actionable-props))

(defvar agent-shell-workspace-sidebar-buffer-name "*Agent Sidebar*")

(defun decknix-layout--call-in-sidebar (fn)
  "Call FN with the sidebar current, and its window selected when shown.

These commands are also offered from the `?' menu, which runs its
suffixes from the main window; moving point there would move it in the
wrong buffer."
  (let* ((buf (get-buffer agent-shell-workspace-sidebar-buffer-name))
         (win (and buf (get-buffer-window buf t))))
    (cond ((or (null buf) (eq (current-buffer) buf)) (funcall fn))
          (win (with-selected-window win (funcall fn)))
          (t (with-current-buffer buf (funcall fn))))))

(defun decknix-layout-next-row (&optional n)
  "Move to the Nth next row that has an action; backwards when N is negative."
  (interactive "p")
  (decknix-layout--call-in-sidebar
   (lambda () (decknix-layout--next-row-1 (or n 1)))))

(defun decknix-layout--next-row-1 (n)
  "Move to the Nth next actionable row in the current buffer."
  (let* ((n (or n 1))
         (step (if (< n 0) -1 1))
         (count (abs n))
         (found (line-beginning-position)))
    (save-excursion
      (beginning-of-line)
      (while (and (> count 0) (zerop (forward-line step)) (not (eobp)))
        (when (decknix-layout-actionable-p (point))
          (setq found (point) count (1- count)))))
    (goto-char found)))

(defun decknix-layout-prev-row (&optional n)
  "Move to the Nth previous row that has an action."
  (interactive "p")
  (decknix-layout-next-row (- (or n 1))))

(defun decknix-layout-row-buffers (pos)
  "Return the live session buffers the row at POS stands for."
  (let ((buf (decknix-layout-buffer-at pos))
        (pr (get-text-property pos 'decknix-layout-pr)))
    (cond (buf (list buf))
          (pr (decknix-layout-pr-live-sessions pr (decknix--layout-sessions))))))

(defun decknix-layout--find-row (buffer)
  "Return the start of the best sidebar row standing for BUFFER, or nil.
A session's own row beats a PR row that merely covers it."
  (let (pr-row)
    (save-excursion
      (goto-char (point-min))
      (catch 'found
        (while (not (eobp))
          (let ((bol (point)))
            (cond ((eq buffer (decknix-layout-buffer-at bol)) (throw 'found bol))
                  ((and (null pr-row) (get-text-property bol 'decknix-layout-pr)
                        (memq buffer (decknix-layout-row-buffers bol)))
                   (setq pr-row bol))))
          (forward-line 1))
        pr-row))))

(defun decknix-layout--next-attention-target ()
  "Return the attention buffer after the one at point, in jump order.
Inside a board focus only focused sessions have rows here, so `j' and `J'
stay inside it; the global jump is `C-c A j'."
  (let* ((ordered (decknix-attention-buffers t))
         (here (seq-find (lambda (b) (memq b ordered))
                         (decknix-layout-row-buffers (line-beginning-position)))))
    (decknix-attention-next ordered here)))

(defun decknix-layout-goto-next-attention ()
  "Move point to the next session that needs you.
The order is the attention jump's: `netfail', `waiting', `asking', then
the longest wait.  `J' goes to the session itself."
  (interactive)
  (decknix-layout--call-in-sidebar #'decknix-layout--goto-next-attention-1))

(defun decknix-layout--goto-next-attention-1 ()
  "Move point to the next attention session's row in the current buffer."
  (let ((target (decknix-layout--next-attention-target)))
    (if (null target)
        (message "No session needs you")
      (let ((row (decknix-layout--find-row target)))
        (if row
            (progn (goto-char row)
                   (message "%s: %s" (decknix--layout-short-name (buffer-name target))
                            (or (decknix-attention-observed-state target) "needs you")))
          (message "%s needs you but has no row here; J goes to it"
                   (decknix--layout-short-name (buffer-name target))))))))

(defun decknix-layout-jump-next-attention ()
  "Go straight to the session `j' would have moved to."
  (interactive)
  (let ((target (decknix-layout--call-in-sidebar
                 #'decknix-layout--next-attention-target)))
    (if target
        (decknix-attention-display target)
      (message "No session needs you"))))

(defun decknix--layout-session-pr-gone-p (session raw-keys)
  "Return non-nil when every PR SESSION reviews has left the feed's RAW-KEYS.
Nil when RAW-KEYS is empty: no feed means nothing is known, not that every
PR merged."
  (let ((prs (decknix--layout-session-prs session)))
    (and prs raw-keys
         (seq-every-p (lambda (k) (not (member k raw-keys))) prs))))

(defun decknix--layout-raw-feed-keys ()
  "Return the canonical PR keys of the unfiltered review feed."
  (delq nil (mapcar (lambda (i)
                      (decknix--layout-pr-key (alist-get 'repo i) (alist-get 'number i)))
                    (and (boundp 'decknix--hub-reviews)
                         (alist-get 'items decknix--hub-reviews)))))

(declare-function decknix-agent-turn-closing-text "decknix-agent-turn-signals"
                  (&optional buffer))
(declare-function decknix-agent-turn-question-excerpt "decknix-agent-turn-signals"
                  (text))
(declare-function decknix-agent-turn-closing-ask "decknix-agent-turn-signals"
                  (&optional buffer))
(declare-function decknix-agent-turn-ask-reply-label "decknix-agent-turn-ask" (reply))
(declare-function decknix-agent-turn-quick-reply "decknix-agent-turn-signals" (buffer key))
(declare-function decknix-agent-turn-reply-key "decknix-agent-turn-signals" (event))
(defvar agent-shell-attention--pending)

(defun decknix--layout-permission-label (buf)
  "Return the permission prompt BUF is waiting on, from upstream's table."
  (and (boundp 'agent-shell-attention--pending)
       (hash-table-p agent-shell-attention--pending)
       (let ((e (gethash buf agent-shell-attention--pending)))
         (cond ((and (consp e) (stringp (car e))) (car e))
               ((and (plistp e) (stringp (plist-get e :label))) (plist-get e :label))))))

(defun decknix-layout-session-ask (buf state)
  "Return one line saying what session BUF, in STATE, is asking, or nil.

Read from what is already cached in memory -- the permission prompt
upstream recorded, or the closing text the turn-signals capture keeps --
so it costs no buffer scan and no I/O on the paint path."
  (when (buffer-live-p buf)
    (or (and (equal state "updated") (fboundp 'decknix-attention-flag-reason)
             (decknix-attention-flag-reason buf))
        (and (equal state "waiting") (decknix--layout-permission-label buf))
        (and (fboundp 'decknix-agent-turn-closing-text)
             (fboundp 'decknix-agent-turn-question-excerpt)
             (decknix-agent-turn-question-excerpt
              (decknix-agent-turn-closing-text buf))))))

(defun decknix-layout-session-reply-hint (buf)
  "Return the reply session BUF's question wants, e.g. \"1-3, rec 1\", or nil.
From the closing turn turn-signals has already parsed, so no I/O.  Nil
for a free-text question, which no quick key answers."
  (when-let* (((fboundp 'decknix-agent-turn-closing-ask))
              ((fboundp 'decknix-agent-turn-ask-reply-label))
              (reply (plist-get (decknix-agent-turn-closing-ask buf) :reply))
              ((not (eq (plist-get reply :kind) 'open))))
    (decknix-agent-turn-ask-reply-label reply)))

(defun decknix--layout-ask-row (session text width)
  "Return the dimmed one-line TEXT shown under SESSION, fitted to WIDTH."
  (let* ((lead "      ↳ ")
         (room (max 1 (- width (string-width lead))))
         (text (replace-regexp-in-string "[\n\t]+" " " text))
         (text (if (> (string-width text) room)
                   (concat (truncate-string-to-width text (max 1 (1- room))) "…")
                 text)))
    (propertize (concat lead text)
                'face 'font-lock-comment-face
                'decknix-layout-ask session
                'help-echo "i for the full question")))

(declare-function decknix-agent-net-resume-badge "decknix-agent-net-resume" (buffer))

(defun decknix--layout-session-status (session)
  "Return SESSION's compact right-hand status: `ask 1h', `work', `ready'.
The age is added while it waits on the user, which is when it matters.
The auto-resume badge (`fail ↻…' waiting for the link, `work ↻' resumed
after one) follows, from memory only."
  (let* ((state (nth 3 session))
         (buf (decknix--layout-session-buffer session))
         (age (and (decknix--layout-attention-p state) buf
                   (decknix-attention-age-label (decknix-attention-since buf))))
         (resume (and buf (fboundp 'decknix-agent-net-resume-badge)
                      (decknix-agent-net-resume-badge buf))))
    (string-trim (concat (decknix--layout-state-short state) " " (or age "")
                         " " (or resume "")))))

(defun decknix--layout-attention-row (session width raw-keys &optional indent repo)
  "Return the row for SESSION, blocked on the user, fitted to WIDTH.

INDENT prefixes the glyph; a single space by default.  A review session
whose PR has left RAW-KEYS is still listed -- it IS blocked on a prompt --
but dimmed and marked, since the answer is most likely to close it.
Under REPO's group the name drops what the group already says, so
`auto/#22261/upside/review' reads `#22261'; help text keeps it whole."
  (let* ((state (nth 3 session))
         (buf (decknix--layout-session-buffer session))
         (gone (decknix--layout-session-pr-gone-p session raw-keys))
         (right (concat (decknix--layout-session-status session) (if gone " · PR gone" "")))
         (left (format "%s%s  " (or indent " ") (decknix--layout-state-glyph state)))
         (full (decknix--layout-short-name (nth 0 session)))
         (name (if repo (decknix--layout-review-display-name full repo) full)))
    (propertize (decknix--layout-fit-row left name right width)
                'face (if gone 'font-lock-comment-face
                        (decknix--layout-state-face state))
                'decknix-layout-session session
                'decknix-layout-buffer (nth 0 session)
                'agent-shell-workspace-buffer buf
                'help-echo (concat full "\nRET go to it · j next · i what it asks · y/1-9 answer"))))

(defun decknix--layout-render-ask (line-num width session)
  "Insert what SESSION is asking, with the reply it wants.  Returns LINE-NUM.

Nothing when it is asking nothing that can be read from memory.  So most
questions can be triaged without opening the session, and `y' or a digit
can send the reply named."
  (let* ((buf (decknix--layout-session-buffer session))
         (ask (decknix-layout-session-ask buf (nth 3 session)))
         (hint (decknix-layout-session-reply-hint buf)))
    (if (or (null ask) (string-empty-p ask))
        line-num
      (insert (decknix--layout-ask-row
               session (if hint (concat ask "  · reply " hint) ask) width)
              "\n")
      (1+ line-num))))

(defcustom decknix-sidebar-reviews-board-limit 3
  "Max Needs-You review rows shown in the sidebar when `*Review Board*' is open."
  :type '(choice (const :tag "All" nil) integer)
  :group 'decknix)

(defcustom decknix-sidebar-reviews-compact-limit 5
  "Max Needs-You review rows shown in the compact sidebar Reviews section."
  :type '(choice (const :tag "All" nil) integer)
  :group 'decknix)

(defun decknix--layout-compact-review-row (session repo width raw-keys)
  "Return a compact 1-line priority review row for SESSION under REPO."
  (let* ((state (nth 3 session))
         (buf (decknix--layout-session-buffer session))
         (gone (decknix--layout-session-pr-gone-p session raw-keys))
         (right (concat (decknix--layout-session-status session)
                        (if gone " · PR gone" "")))
         (left (format "  %s " (decknix--layout-state-glyph state)))
         (full (decknix--layout-short-name (nth 0 session)))
         (short (if repo (decknix--layout-review-display-name full repo) full))
         (name (if (and repo (string-prefix-p "#" short))
                   (concat repo " " short)
                 (if repo (concat repo " · " short) full)))
         (ask (and buf (decknix-layout-session-ask buf state)))
         (hint (and buf (decknix-layout-session-reply-hint buf)))
         (row (decknix--layout-fit-row left name right width)))
    (propertize row
                'face (if gone 'font-lock-comment-face
                        (decknix--layout-state-face state))
                'decknix-layout-session session
                'decknix-layout-buffer (nth 0 session)
                'agent-shell-workspace-buffer buf
                'decknix-layout-repo repo
                'help-echo (concat full
                                   (if ask (concat "\n" ask) "")
                                   (if hint (concat " (reply " hint ")") "")
                                   "\nRET go to it · j next · i inspect · y/1-9 answer"))))

(defun decknix--layout-render-attention-session (line-num width session raw-keys
                                                         &optional indent repo)
  "Insert SESSION's attention row and its question.  Returns LINE-NUM.
REPO names the Reviews group it is listed under, if any."
  (insert (decknix--layout-attention-row session width raw-keys indent repo) "\n")
  (decknix--layout-render-ask (1+ line-num) width session))

(defun decknix--layout-attention-reviews (sessions)
  "Return the live review SESSIONS blocked on the user, in jump order.
Flagged sessions count, as they do for the jump and the header count."
  (seq-filter (lambda (s) (and (decknix--layout-session-buffer s)
                               (decknix--layout-review-session-p s)))
              (decknix-attention-ordered-sessions sessions)))

(defun decknix--layout-elsewhere-count ()
  "Return how many sessions outside the board focus need you; 0 unfocused."
  (if (decknix--layout-focus-p)
      (decknix-board-focus-elsewhere-count
       (seq-filter #'decknix--layout-session-buffer (decknix--layout-all-sessions)))
    0))

(defun decknix--layout-elsewhere-row (n)
  "Return the dim row saying N sessions outside the focus need you.
Shown so a focus never hides something blocked on you; `F' clears it."
  (propertize (format " +%d need you elsewhere" n)
              'face 'font-lock-comment-face
              'decknix-layout-elsewhere n
              'help-echo "Outside the board focus: F clears it, C-c A j goes there"))

(defun decknix--layout-render-focus (line-num width)
  "Render the board-focus banner, when focused.  Returns LINE-NUM.

With it, how many sessions outside the focus are blocked on the user, so
a focus never hides one silently."
  (if (not (decknix--layout-focus-p))
      line-num
    (let* ((left (format " Focus: %s" (decknix-board-focus-title)))
           (right "F clear · C-u F switch")
           (pad (max 1 (- width (string-width left) (string-width right))))
           (elsewhere (decknix--layout-elsewhere-count)))
      (insert (propertize left 'face 'bold)
              (propertize (concat (make-string pad ?\s) right) 'face 'font-lock-comment-face)
              "\n")
      (setq line-num (1+ line-num))
      (when (> elsewhere 0)
        (insert (decknix--layout-elsewhere-row elsewhere) "\n")
        (setq line-num (1+ line-num)))
      (insert "\n")
      (1+ line-num))))

(defconst decknix-layout-inspect-buffer "*Sidebar Inspect*"
  "Buffer showing what the session at point is asking.")

(defvar decknix-layout-inspect-lines 40
  "Trailing lines of the session shown under its last message.")

(defvar-local decknix-layout--inspect-target nil
  "The session buffer an inspect buffer describes.")

(defun decknix-layout-inspect-text (buf)
  "Return the inspect text for session BUF.  Reads memory only."
  (let* ((state (or (decknix-attention-observed-state buf) "?"))
         (since (decknix-attention-since buf))
         (ask (decknix-layout-session-ask buf state))
         (closing (and (fboundp 'decknix-agent-turn-closing-text)
                       (decknix-agent-turn-closing-text buf)))
         (tail (with-current-buffer buf
                 (save-excursion
                   (goto-char (point-max))
                   (forward-line (- decknix-layout-inspect-lines))
                   (buffer-substring-no-properties (point) (point-max))))))
    (concat
     (format "state: %s%s\n" state
             (if since (format "   for %s" (decknix-attention-age-label since)) ""))
     (if ask (format "asks:  %s\n" ask) "")
     (if (and closing (not (string-empty-p (string-trim closing))))
         (concat "\n" (propertize "Last message" 'face 'bold) "\n\n"
                 (string-trim closing) "\n")
       "")
     "\n" (propertize "Session tail" 'face 'bold) "\n\n" tail)))

(defun decknix-layout-inspect-go ()
  "Go to the session this inspect buffer describes."
  (interactive)
  (let ((target decknix-layout--inspect-target))
    (quit-window)
    (decknix-attention-display target)))

(defvar decknix-layout-inspect-mode-map
  (let ((map (make-sparse-keymap)))
    (set-keymap-parent map special-mode-map)
    (define-key map (kbd "RET") #'decknix-layout-inspect-go)
    (define-key map (kbd "o") #'decknix-layout-inspect-go)
    map)
  "Keymap for `decknix-layout-inspect-mode'.")

(define-derived-mode decknix-layout-inspect-mode special-mode "Inspect"
  "What a session is asking.  RET goes to it, q closes this.")

(defun decknix-layout-reply ()
  "Answer the question of the session at point with the key just pressed.
`y' for yes, `1'-`9' for a numbered option; always confirms first.  See
`decknix-agent-turn-quick-reply', shared with the Review Board."
  (interactive)
  (let ((buf (car (decknix-layout--call-in-sidebar
                   (lambda () (decknix-layout-row-buffers (line-beginning-position))))))
        (key (and (fboundp 'decknix-agent-turn-reply-key)
                  (decknix-agent-turn-reply-key last-command-event))))
    (unless (buffer-live-p buf) (user-error "No session on this row"))
    (unless (and key (fboundp 'decknix-agent-turn-quick-reply))
      (user-error "Not a reply key"))
    (decknix-agent-turn-quick-reply buf key)))

(defun decknix-layout-inspect ()
  "Show what the session at point is asking, without leaving the sidebar.

Its state and how long it has waited, the question, its whole last
message, and the tail of the session.  Read-only, as on the Review
Board: seeing the question is most of the value, and answering it from a
summary is the risk this avoids.  RET in the window goes to the session."
  (interactive)
  (let ((buf (car (decknix-layout--call-in-sidebar
                   (lambda () (decknix-layout-row-buffers (line-beginning-position)))))))
    (unless (buffer-live-p buf) (user-error "No session on this row"))
    (let ((out (get-buffer-create decknix-layout-inspect-buffer))
          (text (decknix-layout-inspect-text buf)))
      (with-current-buffer out
        (let ((inhibit-read-only t))
          (erase-buffer)
          (insert (propertize (decknix--layout-short-name (buffer-name buf)) 'face 'bold)
                  "\n" (propertize "RET go to it · q close" 'face 'shadow) "\n\n"
                  text)
          (goto-char (point-min)))
        (decknix-layout-inspect-mode)
        (setq decknix-layout--inspect-target buf))
      (let ((main (seq-find
                   (lambda (w)
                     (not (or (window-parameter w 'window-side)
                              (equal (buffer-name (window-buffer w))
                                     agent-shell-workspace-sidebar-buffer-name))))
                   (window-list nil 'no-minibuf))))
        (if main
            (with-selected-window main
              (display-buffer out '((display-buffer-below-selected)
                                    (window-height . 0.45)
                                    (inhibit-same-window . t))))
          (display-buffer out))))))

(defun decknix--layout-render-reviews (line-num width)
  "Render the Reviews section.  Returns the updated LINE-NUM.

Every review session blocked on the user has a row of its own under its
repo, collapsed or not, with what it is asking beneath.  These rows were
a separate Needs-you section listing WIP's blocked sessions too, so each
appeared twice; here each appears once.  A blocked session's repo is
always shown, even when its PR has merged, since a session blocked on
you must never be hidden by a judgement about its PR."
  (let* ((sessions (decknix--layout-sessions))
         (items (decknix--layout-feed-items))
         ;; The unfiltered feed, so a PR the filters hide is not mistaken
         ;; for one that has left the review queue entirely.
         (all-items (decknix--layout-raw-feed-items))
         (all-groups (decknix--layout-review-groups sessions items all-items))
         (attention (decknix--layout-attention-reviews sessions))
         (placed (decknix--layout-place-attention all-groups attention))
         (placed-repos (mapcar #'car placed))
         (split (if (and decknix-sidebar-compact-team-lanes
                         decknix-sidebar-layout-reviews-attention-only
                         (not (decknix--layout-expanded-p "reviews-held")))
                    (let ((vis (seq-filter (lambda (g)
                                             (or (> (or (plist-get g :asking) 0) 0)
                                                 (member (plist-get g :repo) placed-repos)))
                                           all-groups)))
                      (cons vis (- (length all-groups) (length vis))))
                  (decknix--layout-filter-groups
                   all-groups decknix-sidebar-layout-reviews-attention-only
                   placed-repos)))
         (groups (car split))
         (held (cdr split))
         (held-groups (seq-remove (lambda (g) (memq g groups)) all-groups))
         (raw-keys (decknix--layout-raw-feed-keys))
         (dups (decknix--layout-duplicate-prs sessions))
         ;; PRs, not sessions.  The heading counted live review SESSIONS,
         ;; so it read "Reviews (0)" above five repos holding eight PRs
         ;; genuinely awaiting review -- the count said nothing was there
         ;; while the rows said otherwise.
         (total (apply #'+ (mapcar (lambda (g) (length (plist-get g :prs)))
                                   all-groups)))
         (asking (length attention)))
    (when (or groups (> held 0))
      (decknix--sidebar-render-section-header
       (if (> asking 0)
           (format "Reviews (%d) — %d need you" total asking)
         (format "Reviews (%d)" total))
       'reviews)
      (setq line-num (1+ line-num))
      (if (and decknix-sidebar-compact-team-lanes
               decknix-sidebar-layout-reviews-attention-only
               (not (decknix--layout-expanded-p "reviews-held")))
          (let* ((pairs (mapcan (lambda (cell)
                                  (mapcar (lambda (s) (cons (car cell) s)) (cdr cell)))
                                placed))
                 (cap (if (get-buffer "*Review Board*")
                          decknix-sidebar-reviews-board-limit
                        decknix-sidebar-reviews-compact-limit))
                 (shown (if cap (seq-take pairs cap) pairs))
                 (more-asking (- (length pairs) (length shown)))
                 (doing (apply #'+ (mapcar (lambda (g) (or (plist-get g :doing) 0)) all-groups)))
                 (stale (apply #'+ (mapcar (lambda (g) (or (plist-get g :updated) 0)) all-groups)))
                 (queued (apply #'+ (mapcar (lambda (g) (or (plist-get g :uncovered) 0)) all-groups)))
                 (parts (delq nil
                              (list (and (> more-asking 0)
                                         (propertize (format "+%d need you" more-asking)
                                                     'face 'decknix-attention-face))
                                    (and (> doing 0) (format "%d in progress" doing))
                                    (and (> stale 0) (format "%d stale" stale))
                                    (and (> queued 0) (format "%d queued" queued))))))
            (dolist (pair shown)
              (let ((repo (car pair))
                    (session (cdr pair)))
                (insert (decknix--layout-compact-review-row session repo width raw-keys) "\n")
                (setq line-num (1+ line-num))
                (when (decknix--layout-expanded-p repo)
                  (setq line-num (decknix--layout-render-ask line-num width session)))))
            (when parts
              (insert (propertize (concat " ▸  " (string-join parts " · "))
                                  'face 'font-lock-comment-face
                                  'decknix-layout-held (max 1 held)
                                  'decknix-layout-expand-key "reviews-held"
                                  'help-echo "RET or TAB to show all review repos and questions")
                      "\n")
              (setq line-num (1+ line-num))))
        (dolist (group groups)
          (let* ((repo (plist-get group :repo))
                 (glabel (decknix--layout-group-label group width))
                 (gface (decknix--layout-group-face group)))
            (if (and decknix-sidebar-compact-team-lanes
                     (eq gface 'decknix-attention-face))
                (let ((s (propertize glabel
                                     'decknix-layout-repo repo
                                     'decknix-layout-group group)))
                  (when (string-match "\\` *\\([^ ]+\\)" s)
                    (put-text-property (match-beginning 1) (match-end 1) 'face 'decknix-attention-face s))
                  (insert s "\n"))
              (insert (propertize glabel
                                  'face gface
                                  'decknix-layout-repo repo
                                  'decknix-layout-group group)
                      "\n"))
            (setq line-num (1+ line-num))
            (dolist (session (cdr (assoc repo placed)))
              (setq line-num (decknix--layout-render-attention-session
                              line-num width session raw-keys "    " repo)))
            (when (decknix--layout-expanded-p repo)
              (dolist (pr (plist-get group :prs))
                (insert (propertize (decknix--layout-pr-label pr width)
                                    'face (cond ((decknix--layout-attention-p
                                                  (plist-get pr :state))
                                                 'decknix-attention-face)
                                                ((eq 'updated (decknix--layout-review-phase pr))
                                                 (alist-get 'updated decknix-sidebar-layout-group-faces))
                                                (t 'font-lock-comment-face))
                                    'decknix-layout-pr pr
                                    'help-echo "RET its session (or a choice) · M-RET open the PR"
                                    'decknix-hub-type 'request
                                    'decknix-hub-repo (alist-get 'repo (plist-get pr :item))
                                    'decknix-hub-number (plist-get pr :number)
                                    'decknix-hub-url (alist-get 'url (plist-get pr :item)))
                        "\n")
                (setq line-num (1+ line-num))
                ;; A review session is normally implied by its PR row, so
                ;; listing it as well would double every review.  MORE than one
                ;; session on a PR is the exception worth naming: 16 PRs have
                ;; two agents on them, which is invisible from a single row and
                ;; is the thing to act on.
                (let ((covering (decknix--layout-pr-sessions
                                 sessions (plist-get pr :key))))
                  ;; One covering session: the PR row IS that session, so its
                  ;; sub-agents belong directly under it.
                  (when (= (length covering) 1)
                    (setq line-num (decknix--layout-render-subagents
                                    line-num (nth 0 (car covering)) width)))
                  (when (> (length covering) 1)
                    (dolist (cs covering)
                      (insert (propertize
                               (format "      %s %s"
                                       (decknix--layout-state-glyph (nth 3 cs))
                                       (decknix--layout-short-name (nth 0 cs)))
                               'face 'error
                               'decknix-layout-session cs
                               'decknix-layout-buffer (nth 0 cs)
                               'agent-shell-workspace-buffer
                               (decknix--layout-session-buffer cs))
                              "\n")
                      (setq line-num (1+ line-num))
                      (setq line-num (decknix--layout-render-subagents
                                      line-num (nth 0 cs) width)))))))))
        (when (> held 0)
          (let* ((doing (apply #'+ (mapcar (lambda (g) (or (plist-get g :doing) 0)) held-groups)))
                 (stale (apply #'+ (mapcar (lambda (g) (or (plist-get g :updated) 0)) held-groups)))
                 (queued (apply #'+ (mapcar (lambda (g) (or (plist-get g :uncovered) 0)) held-groups)))
                 (parts (delq nil
                              (list (and (> doing 0) (format "%d in progress" doing))
                                    (and (> stale 0) (format "%d stale" stale))
                                    (and (> queued 0) (format "%d queued" queued)))))
                 (summary (if (and decknix-sidebar-compact-team-lanes parts)
                              (format " ▸  %s" (string-join parts " · "))
                            (format " ·  %d more in flight, nothing waiting" held))))
            (insert (propertize summary
                                'face 'font-lock-comment-face
                                'decknix-layout-held held
                                'decknix-layout-expand-key "reviews-held"
                                'help-echo "RET or TAB to show all review repos")
                    "\n")
            (setq line-num (1+ line-num)))))
      (when dups
        (insert (propertize (format " ⚠  %d PRs have 2+ sessions" (length dups))
                            'face 'error
                            'decknix-layout-duplicates dups)
                "\n")
        (setq line-num (1+ line-num)))))
  line-num)

(declare-function decknix-agent-dispatch-last-delivered "decknix-agent-dispatch" (sid))
(defvar decknix-workspaces)

(defvar decknix-sidebar-layout-wip-show-reviews nil
  "When non-nil, WIP lists review sessions too, last in each workspace.
Off by default: Reviews already lists them, and a session shown in both
sections is the duplication the sidebar was reworked to remove.")

(defun decknix-layout-toggle-wip-reviews ()
  "Toggle whether WIP lists review sessions as well as Reviews."
  (interactive)
  (setq decknix-sidebar-layout-wip-show-reviews
        (not decknix-sidebar-layout-wip-show-reviews))
  (when (fboundp 'agent-shell-workspace-sidebar-refresh)
    (agent-shell-workspace-sidebar-refresh))
  (message "WIP review sessions: %s"
           (if decknix-sidebar-layout-wip-show-reviews "shown" "hidden")))

(defun decknix--layout-session-id (session)
  "Return SESSION's agent session id, or nil.  Buffer-local reads only."
  (let ((buf (decknix--layout-session-buffer session)))
    (and buf (fboundp 'decknix--agent-buffer-session-id)
         (ignore-errors (decknix--agent-buffer-session-id buf)))))

(defun decknix--layout-dispatch-senders (sessions)
  "Return a function mapping a session name to who last messaged it.

From the dispatcher's in-memory record of each session's last delivered
message, the same record `decknix session status' exports as
`last_delivered'.  Memory only: no file is read on the paint path."
  (if (not (fboundp 'decknix-agent-dispatch-last-delivered))
      #'ignore
    (let* ((ids (delq nil (mapcar (lambda (s)
                                    (let ((sid (decknix--layout-session-id s)))
                                      (and sid (cons (nth 0 s) sid))))
                                  sessions)))
           (senders (delq nil
                          (mapcar (lambda (cell)
                                    (let* ((from (plist-get (ignore-errors
                                                              (decknix-agent-dispatch-last-delivered
                                                               (cdr cell)))
                                                            :from))
                                           (sender (and from (car (rassoc from ids)))))
                                      (and sender (cons (car cell) sender))))
                                  ids))))
      (lambda (name) (cdr (assoc name senders))))))

(defun decknix--layout-session-workspace-label (session)
  "Return SESSION's workspace label: see `decknix--layout-workspace-label'."
  (decknix--layout-workspace-label (nth 4 session)
                                   (and (boundp 'decknix-workspaces) decknix-workspaces)))

(defun decknix--layout-collapsed-p (key)
  "Return non-nil when WIP group KEY is collapsed.
WIP groups start open, so the stored flag means collapsed."
  (decknix--layout-expanded-p (concat "wip-collapsed:" key)))

(defun decknix--layout-indent-lines (start end prefix &optional first)
  "Prefix every line from START to END with PREFIX, keeping its properties.
FIRST, when given, prefixes the first line instead.  The row actions read
properties at the start of a line, so the prefix takes the properties of
the character it is inserted before."
  (save-excursion
    (goto-char start)
    (let ((end (copy-marker end))
          (lead (or first prefix)))
      (while (< (point) end)
        (insert (apply #'propertize lead (text-properties-at (point))))
        (setq lead prefix)
        (forward-line 1))
      (set-marker end nil))))

(declare-function decknix-agent-turn-plan "decknix-agent-turn-signals" (&optional buffer))

(defcustom decknix-sidebar-item-lines t
  "When non-nil, list what an item is doing and what comes next beneath it.
At most two lines: the current step (amber in progress, red blocked, green
done) and the next one (dim blue).  Sessions take them from their ACP plan,
merged PRs from their deploy stage."
  :type 'boolean
  :group 'decknix-ship)

(defconst decknix-sidebar-item-line-faces
  '((doing   . default)
    (blocked . (:foreground "#ff5f5f"))
    (done    . (:foreground "#87af87"))
    (next    . (:foreground "#5f87af")))
  "Faces for the current and next lines under an item.
Plain in progress, red blocked, green done, dim blue for what comes next.")

(defun decknix--layout-item-line (lead text kind width &rest props)
  "Return LEAD and TEXT as one line fitted to WIDTH in KIND's face.
PROPS are extra text properties."
  (let* ((room (max 1 (- width (string-width lead))))
         (text (replace-regexp-in-string "[\n\t]+" " " text))
         (text (if (> (string-width text) room)
                   (concat (truncate-string-to-width text (max 1 (1- room))) "…")
                 text)))
    (apply #'propertize (concat lead text)
           'face (alist-get kind decknix-sidebar-item-line-faces)
           'decknix-layout-item-line kind
           props)))

(defun decknix--layout-insert-item-lines (line-num width lines indent &rest props)
  "Insert LINES, a list of (KIND . TEXT), under an item.  Returns LINE-NUM.
At most two are drawn; INDENT prefixes each, PROPS are added to each."
  (dolist (l (seq-take (seq-filter #'cdr lines) 2))
    (insert (apply #'decknix--layout-item-line
                   (concat indent (if (eq (car l) 'next) "next: " "▸ "))
                   (cdr l) (car l) width props)
            "\n")
    (setq line-num (1+ line-num)))
  line-num)

(defun decknix--layout-session-lines (session)
  "Return SESSION's current and next lines from its last plan.
A session blocked on the user already shows its question, so only the next
step is added beneath it."
  (let* ((buf (decknix--layout-session-buffer session))
         (plan (and buf (fboundp 'decknix-agent-turn-plan) (decknix-agent-turn-plan buf)))
         (state (nth 3 session))
         (total (plist-get plan :total))
         (complete (and total (> total 0) (equal total (plist-get plan :completed)))))
    (when plan
      (list (cond ((decknix--layout-attention-p state) nil)
                  ((plist-get plan :current) (cons 'doing (plist-get plan :current)))
                  (complete (cons 'done (format "plan done %d/%d" total total))))
            (and (plist-get plan :next) (cons 'next (plist-get plan :next)))))))

(defvar decknix--layout-pr-lines-memo (make-hash-table :test 'eq :weakness 'key)
  "WIP PR plist -> (JIRA-FEED LINES . FOLD-KEY), valid while JIRA-FEED is current.
The plists live in the memoised WIP tree, so they are the same objects on
every paint until a feed changes; without this each paint rebuilt every
merged PR's lines and fold key, which measured 0.7 ms a warm render.")

(defun decknix--layout-pr-ship-info (pr)
  "Return (LINES . FOLD-KEY) for WIP PR, memoised; nil when it has not merged.
The Jira feed is part of the key because it decides `close KEY'."
  (when (plist-get pr :ship)
    (let ((tasks (bound-and-true-p decknix--hub-jira-tasks))
          (hit (gethash pr decknix--layout-pr-lines-memo)))
      (if (and hit (eq (car hit) tasks))
          (cdr hit)
        (let ((lines (decknix-ship-lines (plist-get pr :ship)
                                         (decknix-ship-ticket-key (plist-get pr :pr)))))
          (cdr (puthash pr (cons tasks (cons lines (decknix--layout-pr-fold-key pr lines)))
                        decknix--layout-pr-lines-memo)))))))

(defun decknix--layout-pr-ship-lines (pr)
  "Return merged PR's ship lines (see `decknix-ship-lines'), or nil."
  (car (decknix--layout-pr-ship-info pr)))

(defun decknix--layout-pr-lines (pr &optional lines)
  "Return merged PR's current and next lines from its deploy stage.
LINES, when given, are its already computed ship lines.

The current line is left out when it only restates the badge on the row
above: `US→prd' over `US: deploying prd' said one thing twice, on every
merged PR."
  (let ((lines (or lines (decknix--layout-pr-ship-lines pr))))
    (when lines
      (let ((state (plist-get lines :state))
            (shipped (eq (plist-get pr :visibility) 'shipped)))
        (list (and (not shipped) (not (plist-get lines :restates))
                   (cons (pcase state ('failed 'blocked) ('done 'done) (_ 'doing))
                         (plist-get lines :current)))
              (and (plist-get lines :next) (cons 'next (plist-get lines :next))))))))

(declare-function decknix--agent-session-current-model-id "decknix-agent-session-model" ())
(declare-function decknix--agent-session-model-for-conv-key "decknix-agent-session-model" (conv-key))

(defun decknix--layout-engine-badge-for-model (model)
  "Return a short engine tier badge for MODEL string, or nil.  Pure."
  (when (and (stringp model) (not (string-empty-p model)))
    (let ((m (downcase model)))
      (cond
       ((string-match-p "opus" m) "v12")
       ((string-match-p "fable" m) "v10")
       ((string-match-p "sonnet" m) "v8")
       ((string-match-p "haiku" m) "v6")
       ((string-match-p "argon" m) "vtx")
       ((string-match-p "neon" m) "vtx6")
       ((string-match-p "flash" m) "v4")
       ((string-match-p "codex\\|gpt-" m) "cdx")
       ((string-match-p "llama\\|qwen\\|ollama" m) "loc")
       (t nil)))))

(defun decknix--layout-session-engine-badge (session)
  "Return the compact engine badge for SESSION when enabled, or nil."
  (when decknix-sidebar-show-engine-badge
    (when-let* ((buf (decknix--layout-session-buffer session))
                (model (with-current-buffer buf
                         (or (and (fboundp 'decknix--agent-session-current-model-id)
                                  (ignore-errors (decknix--agent-session-current-model-id)))
                             (and (bound-and-true-p decknix--agent-conv-key)
                                  (fboundp 'decknix--agent-session-model-for-conv-key)
                                  (ignore-errors
                                    (decknix--agent-session-model-for-conv-key
                                     decknix--agent-conv-key)))))))
      (decknix--layout-engine-badge-for-model model))))

(defun decknix--layout-strip-parent-tags (name parent-tags)
  "Return session short NAME with PARENT-TAGS stripped from its `/`-separated segments.  Pure."
  (if (or (null parent-tags) (not (stringp name)) (string-empty-p name))
      name
    (let* ((lower-parents (mapcar #'downcase parent-tags))
           (segs (split-string name "/" t))
           (kept (seq-remove (lambda (s) (member (downcase s) lower-parents)) segs)))
      (if kept (string-join kept "/") name))))

(defun decknix--layout-claims-summary-label (claims)
  "Return a compact `N pr M wt' summary across CLAIMS, or nil.  Pure."
  (let ((prs 0) (wts 0))
    (dolist (c claims)
      (setq prs (+ prs (or (plist-get c :prs) 0))
            wts (+ wts (or (plist-get c :worktrees) 0))))
    (let ((label (string-trim (decknix--layout-count-label prs wts))))
      (and (not (string-empty-p label)) label))))

(defun decknix--layout-should-expand-claims-p (session claims)
  "Return non-nil when SESSION's CLAIMS should expand inline under `decknix-sidebar-wip-detail-mode'."
  (pcase decknix-sidebar-wip-detail-mode
    ('all t)
    ('active
     (let ((buf (decknix--layout-session-buffer session)))
       (or (and buf (eq buf (decknix--layout-active-target)))
           (decknix--layout-attention-p (nth 3 session))
           (decknix--layout-expanded-p (concat "sess:" (nth 0 session))))))
    ('actionable
     (let ((buf (decknix--layout-session-buffer session)))
       (or (and buf (eq buf (decknix--layout-active-target)))
           (decknix--layout-attention-p (nth 3 session))
           (decknix--layout-expanded-p (concat "sess:" (nth 0 session)))
           (seq-some (lambda (c)
                       (> (decknix--layout-worst-severity
                           (plist-get c :pr-items) (plist-get c :wt-items))
                          1))
                     claims))))
    (_ t)))

(defun decknix--layout-render-wip-session (line-num width row &optional right parent-tags group-id)
  "Render WIP session ROW with its question, agents and work.
Returns LINE-NUM.  RIGHT replaces the state word on the right."
  (let* ((session (plist-get row :session))
         (state (nth 3 session))
         (raw-name (decknix--layout-short-name (nth 0 session)))
         (stripped (if (and decknix-sidebar-strip-coordinator-tags parent-tags)
                       (decknix--layout-strip-parent-tags raw-name parent-tags)
                     raw-name))
         (badge (and parent-tags (decknix--layout-session-engine-badge session)))
         (name (if badge (format "%s %s" stripped badge) stripped))
         (claims (plist-get row :repos))
         (expand-claims (decknix--layout-should-expand-claims-p session claims))
         (compact-counts (and (not expand-claims)
                              (decknix--layout-claims-summary-label claims)))
         (base-right (or right (decknix--layout-session-status session)))
         (right (if compact-counts
                    (format "%s · %s" compact-counts base-right)
                  base-right))
         (left (format " %s  " (decknix--layout-state-glyph state)))
         (sbuf (decknix--layout-session-buffer session))
         (block-start (point)))
    ;; Coloured by state as well as worded: the glyph and colour carry it
    ;; even where a narrow window truncates the name.
    (let ((row-str (propertize (decknix--layout-fit-row left name right width)
                               'face (if (and decknix-sidebar-compact-team-lanes
                                              (decknix--layout-attention-p state))
                                         'bold
                                       (decknix--layout-state-face state))
                               'decknix-layout-session session
                               'decknix-layout-buffer (nth 0 session)
                               ;; The property upstream's goto, kill and
                               ;; rename read.  Without it RET on a WIP row
                               ;; said "No live agent buffer at point".
                               'agent-shell-workspace-buffer sbuf)))
      (when (and decknix-sidebar-compact-team-lanes
                 (decknix--layout-attention-p state))
        (put-text-property 0 (length left) 'face 'decknix-attention-face row-str)
        (let ((rstart (- (length row-str) (length base-right))))
          (when (>= rstart 0)
            (put-text-property rstart (length row-str) 'face 'decknix-attention-face row-str)))
        (when (string-match " \\([0-9]+×[^ ]+ · \\)" row-str)
          (put-text-property (match-beginning 1) (match-end 1)
                             'face 'font-lock-comment-face row-str)))
      (when (and parent-tags (string-match "lane-\\([0-9][0-9]\\)" row-str))
        (put-text-property (match-beginning 1) (match-end 1)
                           'face (decknix--layout-lane-pill-face (match-string 1 row-str))
                           row-str))
      (when (and badge (string-match (concat " \\(" (regexp-quote badge) "\\) ") row-str))
        (put-text-property (match-beginning 1) (match-end 1)
                           'face '(:background "#24283b" :foreground "#9aa5ce")
                           row-str))
      (insert row-str "\n"))
    (setq line-num (1+ line-num))
    (when (decknix--layout-attention-p state)
      (setq line-num (decknix--layout-render-ask line-num width session)))
    (when (and decknix-sidebar-item-lines expand-claims)
      (setq line-num (decknix--layout-insert-item-lines
                      line-num width (decknix--layout-session-lines session) "      "
                      'decknix-layout-line-of session)))
    (setq line-num (decknix--layout-render-subagents line-num (nth 0 session) width))
    (when expand-claims
      (dolist (claim claims)
        (setq line-num (decknix--layout-render-claim
                        line-num width claim session (plist-get row :provenance)))))
    (when sbuf
      (put-text-property block-start (point) 'decknix-layout-session-block sbuf))
    (when group-id
      (put-text-property block-start (point) 'decknix-layout-group-id group-id))
    line-num))

(defun decknix--layout-render-wip-blocked (line-num width rows raw-keys indent)
  "Render only the blocked sessions of ROWS, for a collapsed group."
  (dolist (row rows)
    (let ((session (plist-get row :session)))
      (when (decknix--layout-attention-p (nth 3 session))
        (setq line-num (decknix--layout-render-attention-session
                        line-num width session raw-keys indent)))))
  line-num)

(defun decknix--layout-wip-group-header (label n key indent &optional face)
  "Return a collapsible group header LABEL counting N, toggled by KEY."
  (propertize (format "%s%s %s (%d)" indent
                      (if (decknix--layout-collapsed-p key) "▸" "▾") label n)
              'face (or face 'font-lock-type-face)
              'decknix-layout-expand-key (concat "wip-collapsed:" key)
              'help-echo "RET or TAB to collapse or expand"))

(defun decknix--layout-lane-short-code (session)
  "Return the 2-digit lane code (e.g. \"01\") for SESSION, or its short name.  Pure."
  (let* ((tags (nth 2 session))
         (name (decknix--layout-short-name (nth 0 session)))
         (cand (or (seq-find (lambda (tg) (and (stringp tg) (string-match-p "lane-[0-9]+" (downcase tg))))
                             tags)
                   name)))
    (if (and (stringp cand) (string-match "lane-\\([0-9]+\\)" (downcase cand)))
        (format "%02d" (string-to-number (match-string 1 (downcase cand))))
      (truncate-string-to-width name 4))))

(defconst decknix-sidebar-lane-palette-dark
  '(("#1f2d3d" . "#7dcfff")
    ("#1d312c" . "#73daca")
    ("#33291f" . "#e0af68")
    ("#2b2338" . "#bb9af7")
    ("#342229" . "#f7768e")
    ("#1d2e38" . "#2ac3de")
    ("#253022" . "#9ece6a")
    ("#312432" . "#c0caf5"))
  "Dark-background (BG . FG) pairs for lane badges 01..08.")

(defconst decknix-sidebar-lane-palette-light
  '(("#dceeff" . "#0f4c81")
    ("#d8f3dc" . "#1b4332")
    ("#ffedd5" . "#7c2d12")
    ("#ede9fe" . "#4c1d95")
    ("#ffe4e6" . "#881337")
    ("#cffafe" . "#155e75")
    ("#ecfccb" . "#365314")
    ("#fae8ff" . "#701a75"))
  "Light-background (BG . FG) pairs for lane badges 01..08.")

(defun decknix--layout-lane-pill-face (code)
  "Return a subtle background-coloured pill face for lane CODE (e.g. \"02\")."
  (let* ((idx (max 0 (1- (string-to-number (or code "1")))))
         (light (eq (frame-parameter nil 'background-mode) 'light))
         (palette (if light decknix-sidebar-lane-palette-light decknix-sidebar-lane-palette-dark))
         (pair (nth (mod idx (length palette)) palette)))
    (list :background (car pair) :foreground (cdr pair) :weight 'semi-bold)))

(defun decknix--layout-lane-badge (session)
  "Return compact background-coloured `NN' badge for lane SESSION (no brackets)."
  (let ((code (decknix--layout-lane-short-code session)))
    (propertize code 'face (decknix--layout-lane-pill-face code))))

(defun decknix--layout-prominent-lane-p (lane-row)
  "Return non-nil when LANE-ROW should render as its own prominent line."
  (let* ((session (plist-get lane-row :session))
         (state (nth 3 session))
         (buf (decknix--layout-session-buffer session)))
    (or (and buf (eq buf (decknix--layout-active-target)))
        (decknix--layout-attention-p state)
        (equal state "working"))))

(defun decknix--layout-render-lane-pills (line-num idle-lanes group-id)
  "Render IDLE-LANES as a `    lanes: [01][02]...[08]' pill strip (8 per row)."
  (when idle-lanes
    (let* ((sorted (sort (copy-sequence idle-lanes)
                         (lambda (a b)
                           (string< (decknix--layout-lane-short-code (plist-get (car a) :session))
                                    (decknix--layout-lane-short-code (plist-get (car b) :session))))))
           (pills
            (mapcar
             (lambda (lane)
               (let* ((lrow (car lane))
                      (sess (plist-get lrow :session))
                      (code (decknix--layout-lane-short-code sess))
                      (eng (decknix--layout-session-engine-badge sess))
                      (buf (decknix--layout-session-buffer sess))
                      (claims (plist-get lrow :repos))
                      (counts (decknix--layout-claims-summary-label claims))
                      (tip (format "lane-%s%s · %s%s (RET to jump, S session menu, k discard)"
                                   code
                                   (if eng (format " [%s]" eng) "")
                                   (if counts (concat counts " · ") "")
                                   (decknix--layout-session-status sess))))
                 (let* ((st (nth 3 sess))
                        (suffix (cond ((decknix--layout-attention-p st)
                                       (propertize "⚑" 'face 'decknix-attention-face))
                                      ((equal st "working")
                                       (propertize "◐" 'face '(:foreground "#7dcfff")))
                                      (t "")))
                        (chip (concat (propertize code 'face (decknix--layout-lane-pill-face code))
                                      suffix)))
                   (cons (cons (format "lane-%s%s" code (if eng (format " [%s]" eng) "")) buf)
                         (propertize chip
                                     'agent-shell-workspace-buffer buf
                                     'decknix-layout-session sess
                                     'decknix-layout-buffer (nth 0 sess)
                                     'decknix-layout-group-id group-id
                                     'help-echo tip)))))
             sorted))
           (choices (delq nil (mapcar (lambda (p) (and (cdar p) (car p))) pills)))
           (chunks (seq-partition (mapcar #'cdr pills) 8))
           (sep " ")
           (first t))
      (dolist (chunk chunks)
        (let ((prefix (if first "   lanes: " "          "))
              (line-start (point)))
          (setq first nil)
          (insert (propertize prefix 'face 'font-lock-comment-face)
                  (string-join chunk sep)
                  "\n")
          (put-text-property line-start (1+ line-start) 'decknix-layout-lane-pills choices)
          (when group-id
            (put-text-property line-start (point) 'decknix-layout-group-id group-id))
          (setq line-num (1+ line-num))))))
  line-num)

(defun decknix--layout-merge-team-claims (lanes &optional actionable-only)
  "Consolidate repo claims across all LANES, tagging each PR/worktree with its lane badge.
When ACTIONABLE-ONLY is non-nil, drop already-shipped PRs and clean worktrees."
  (let ((by-repo nil))
    (dolist (lane lanes)
      (let* ((lrow (car lane))
             (sess (plist-get lrow :session))
             (code (decknix--layout-lane-short-code sess))
             (badge (decknix--layout-lane-badge sess)))
        (dolist (claim (plist-get lrow :repos))
          (unless (plist-get claim :duplicate)
            (let* ((repo (plist-get claim :repo))
                   (cell (assoc repo by-repo))
                   (raw-prs (if actionable-only
                                (seq-remove (lambda (pr) (eq (plist-get pr :visibility) 'shipped))
                                            (plist-get claim :pr-items))
                              (plist-get claim :pr-items)))
                   (raw-wts (if actionable-only
                                (seq-filter (lambda (wt)
                                              (not (string-empty-p (decknix--layout-wt-markers wt))))
                                            (plist-get claim :wt-items))
                              (plist-get claim :wt-items)))
                   (pr-items (mapcar (lambda (pr)
                                       (let ((c (copy-sequence pr)))
                                         (plist-put c :lane-badge badge)
                                         (plist-put c :lane-session sess)))
                                     raw-prs))
                   (wt-items (mapcar (lambda (wt)
                                       (let ((c (copy-sequence wt)))
                                         (plist-put c :lane-badge badge)
                                         (plist-put c :lane-session sess)))
                                     raw-wts)))
              (if (null cell)
                  (push (cons repo (list :repo repo
                                         :codes (list code)
                                         :pr-items pr-items
                                         :wt-items wt-items
                                         :session sess))
                        by-repo)
                (let ((cur (cdr cell)))
                  (unless (member code (plist-get cur :codes))
                    (plist-put cur :codes (append (plist-get cur :codes) (list code))))
                  (dolist (p pr-items)
                    (unless (seq-find (lambda (ep) (equal (plist-get ep :number) (plist-get p :number)))
                                      (plist-get cur :pr-items))
                      (plist-put cur :pr-items (append (plist-get cur :pr-items) (list p)))))
                  (dolist (w wt-items)
                    (unless (seq-find (lambda (ew) (equal (plist-get ew :path) (plist-get w :path)))
                                      (plist-get cur :wt-items))
                      (plist-put cur :wt-items (append (plist-get cur :wt-items) (list w))))))))))))
    (sort
     (delq nil
           (mapcar
            (lambda (cell)
              (let* ((c (cdr cell))
                     (prs (plist-get c :pr-items))
                     (wts (plist-get c :wt-items)))
                (when (or prs wts)
                  (list :repo (plist-get c :repo)
                        :raw-repo (plist-get c :repo)
                        :prs (length prs)
                        :worktrees (length wts)
                        :pr-items prs
                        :wt-items wts
                        :severity (decknix--layout-worst-severity prs wts)
                        :session (plist-get c :session)))))
            (nreverse by-repo)))
     (lambda (a b)
       (let ((oa (seq-count (lambda (p) (not (plist-get p :ship))) (plist-get a :pr-items)))
             (ob (seq-count (lambda (p) (not (plist-get p :ship))) (plist-get b :pr-items)))
             (sa (or (plist-get a :severity) 4))
             (sb (or (plist-get b :severity) 4)))
         (cond ((and (> oa 0) (= ob 0)) t)
               ((and (= oa 0) (> ob 0)) nil)
               ((/= sa sb) (< sa sb))
               ((/= oa ob) (> oa ob))
               (t (> (or (plist-get a :prs) 0) (or (plist-get b :prs) 0)))))))))

(defun decknix--layout-team-scale-summary (session lanes)
  "Return right-hand summary for coordinator SESSION and its LANES.
When `decknix-sidebar-compact-team-lanes' and `decknix-sidebar-show-engine-badge'
are enabled, summarises scale and engine mix (e.g. \"6×v8 · ready\" or
\"4×v8 2×vtx · ready\")."
  (when lanes
    (if (and decknix-sidebar-compact-team-lanes
             decknix-sidebar-show-engine-badge)
        (let ((counts nil))
          (dolist (lane lanes)
            (let* ((lsess (plist-get (car lane) :session))
                   (eng (or (decknix--layout-session-engine-badge lsess) "v8"))
                   (cell (assoc eng counts)))
              (if cell
                  (setcdr cell (1+ (cdr cell)))
                (push (cons eng 1) counts))))
          (format "%s · %s"
                  (mapconcat (lambda (c) (format "%d×%s" (cdr c) (car c)))
                             (nreverse counts) " ")
                  (decknix--layout-session-status session)))
      (format "%d lane%s %s" (length lanes)
              (if (= 1 (length lanes)) "" "s")
              (decknix--layout-session-status session)))))

(defun decknix--layout-render-team (line-num width team raw-keys)
  "Render a coordinator TEAM: its row, then its lanes nested.  Returns LINE-NUM.

TAB on the coordinator row collapses its lanes; RET still goes to it.  A
collapsed team still lists any lane blocked on the user."
  (let* ((row (plist-get team :row))
         (lanes (plist-get team :lanes))
         (session (plist-get row :session))
         (coord-tags (append (nth 2 session)
                             (split-string (decknix--layout-short-name (nth 0 session)) "/" t)))
         (key (concat "team:" (nth 0 session)))
         (collapsed (decknix--layout-collapsed-p key))
         (team-start (point)))
    (setq line-num (decknix--layout-render-wip-session
                    line-num width row
                    (decknix--layout-team-scale-summary session lanes)
                    nil key))
    (put-text-property team-start (point) 'decknix-layout-collapse-key
                       (concat "wip-collapsed:" key))
    (cond
     (collapsed
      (setq line-num (decknix--layout-render-wip-blocked
                      line-num width (mapcar #'car lanes) raw-keys "   "))
      (insert (propertize (format "     ⋯ %d lane%s, TAB to show"
                                  (length lanes) (if (= 1 (length lanes)) "" "s"))
                          'face 'font-lock-comment-face
                          'decknix-layout-expand-key (concat "wip-collapsed:" key))
              "\n")
      (setq line-num (1+ line-num)))
     ((and decknix-sidebar-compact-team-lanes
           (not (eq decknix-sidebar-wip-detail-mode 'all)))
      (setq line-num (decknix--layout-render-lane-pills line-num lanes key))
      (dolist (lane lanes)
        (let* ((lrow (car lane))
               (lsess (plist-get lrow :session))
               (lstate (nth 3 lsess))
               (lbuf (decknix--layout-session-buffer lsess)))
          (when (decknix--layout-attention-p lstate)
            (let* ((ask (decknix-layout-session-ask lbuf lstate))
                   (hint (decknix-layout-session-reply-hint lbuf))
                   (badge (decknix--layout-lane-badge lsess))
                   (age (and lbuf (decknix-attention-age-label (decknix-attention-since lbuf))))
                   (lead (concat (propertize "     ↳ " 'face 'font-lock-comment-face)
                                 badge " "
                                 (propertize "⚑ " 'face 'decknix-attention-face)))
                   (body (concat (or ask (decknix--layout-session-status lsess))
                                 (if hint (concat " · reply " hint) "")
                                 (if age (concat " (" age ")") "")))
                   (room (max 1 (- width (string-width lead))))
                   (trimmed (if (> (string-width body) room)
                                (concat (truncate-string-to-width body (max 1 (1- room))) "…")
                              body)))
              (insert (propertize (concat lead (propertize trimmed 'face 'font-lock-comment-face))
                                  'decknix-layout-ask lsess
                                  'decknix-layout-session lsess
                                  'decknix-layout-buffer (nth 0 lsess)
                                  'agent-shell-workspace-buffer lbuf
                                  'decknix-layout-group-id key)
                      "\n")
              (setq line-num (1+ line-num))))))
      (when (eq decknix-sidebar-wip-detail-mode 'actionable)
        (dolist (tclaim (decknix--layout-merge-team-claims lanes t))
          (setq line-num (decknix--layout-render-claim-1
                          line-num width tclaim (plist-get tclaim :session) 'observed)))))
     (t
      (dolist (lane lanes)
        (let ((lstart (point)))
          (setq line-num (decknix--layout-render-wip-session
                          line-num (- width 4) (car lane) nil coord-tags key))
          ;; Nested by indenting the lane's whole block, so its PRs and
          ;; worktrees stay beneath it.  A `~' marks a lane placed by its
          ;; tags rather than by a message its coordinator sent; it sits
          ;; inside the indent, beside the glyph, so an inferred lane is
          ;; nested exactly as deep as an observed one.  At two columns
          ;; with the `~' in the first, a lane's glyph sat one column from
          ;; its coordinator's and the nesting did not read.
          (decknix--layout-indent-lines lstart (point) "    "
                                        (if (eq (cdr lane) 'inferred)
                                            (propertize "   ~" 'decknix-layout-guess 'inferred)
                                          "    "))))))
    (put-text-property team-start (point) 'decknix-layout-group-id key)
    line-num))

(defun decknix--layout-render-wip-workspace (line-num width ws raw-keys multi)
  "Render workspace WS of the WIP plan.  Returns LINE-NUM.
MULTI non-nil means several workspaces, so this one gets a header."
  (let* ((label (or (plist-get ws :label) "no workspace"))
         (teams (plist-get ws :teams))
         (individuals (plist-get ws :individuals))
         (reviews (plist-get ws :reviews))
         (all (decknix--layout-plan-rows (list ws)))
         (ws-key (concat "ws:" label)))
    (when multi
      (insert (decknix--layout-wip-group-header label (length all) ws-key " ") "\n")
      (setq line-num (1+ line-num)))
    (if (and multi (decknix--layout-collapsed-p ws-key))
        (decknix--layout-render-wip-blocked line-num width all raw-keys "   ")
      (dolist (team teams)
        (setq line-num (decknix--layout-render-team line-num width team raw-keys)))
      (dolist (sub `((,(concat "alone:" label) "individual" ,individuals)
                     (,(concat "reviews:" label) "reviews" ,reviews)))
        (let ((key (nth 0 sub)) (rows (nth 2 sub)))
          (when rows
            ;; A sub-header only where it separates something: alone in a
            ;; workspace, individual sessions need no heading.
            (when (or teams (and reviews individuals) (equal (nth 1 sub) "reviews"))
              (insert (decknix--layout-wip-group-header
                       (nth 1 sub) (length rows) key " " 'font-lock-comment-face)
                      "\n")
              (setq line-num (1+ line-num)))
            (if (decknix--layout-collapsed-p key)
                (setq line-num (decknix--layout-render-wip-blocked
                                line-num width rows raw-keys "   "))
              (dolist (row rows)
                (setq line-num (decknix--layout-render-wip-session
                                line-num width row nil nil
                                (concat "indiv:" (nth 0 (plist-get row :session)))))))))))
    line-num))

(defun decknix--layout-render-feed-errors (line-num width)
  "Insert one line per hub feed that is partial or stale.  Returns LINE-NUM.
See `decknix--layout-feed-warnings'."
  (dolist (w (decknix--layout-feed-warnings
              (bound-and-true-p decknix--hub-wip)
              (bound-and-true-p decknix--hub-kargo-stages)
              (bound-and-true-p decknix--hub-deploys)
              (float-time)))
    (insert (propertize (truncate-string-to-width (concat "  " (car w)) width nil nil "…")
                        'face 'warning
                        'help-echo (cdr w))
            "\n")
    (setq line-num (1+ line-num)))
  line-num)

(defvar decknix--layout-ship-queue-memo nil
  "Cons of (INPUTS . GROUPS) from the last `decknix--layout-current-ship-queue'.")

(defun decknix--layout-tree-prs (tree)
  "Return every PR plist in WIP TREE once, sessions' first, then unattended."
  (let (seen)
    (dolist (row (plist-get tree :sessions))
      (dolist (p (plist-get row :prs)) (unless (memq p seen) (push p seen))))
    (dolist (p (plist-get (plist-get tree :dormant) :prs))
      (unless (memq p seen) (push p seen)))
    (nreverse seen)))

(defun decknix--layout-current-ship-queue (tree)
  "Return the ship queue for WIP TREE, memoised on the tree and Jira feed.
Both are replaced, never mutated, when their data changes."
  (let ((inputs (list tree (bound-and-true-p decknix--hub-jira-tasks))))
    (if (and decknix--layout-ship-queue-memo
             (cl-every #'eq inputs (car decknix--layout-ship-queue-memo)))
        (cdr decknix--layout-ship-queue-memo)
      (cdr (setq decknix--layout-ship-queue-memo
                 (cons inputs (decknix--layout-ship-queue
                               (decknix--layout-tree-prs tree)
                               #'decknix--layout-pr-ship-lines)))))))

(defconst decknix-sidebar-layout-ship-queue-faces
  '((failed . (:foreground "#ff5f5f" :weight bold))
    (ready  . (:foreground "#7dcfff"))
    (merge  . (:foreground "#73daca"))
    (close  . font-lock-comment-face))
  "Face per ship queue group: red failed, sky-blue promote, teal merge, dim close.")

(defun decknix--layout-jira-url (key)
  "Return Jira issue KEY's URL from the hub's task feed, or nil."
  (alist-get 'url (seq-find (lambda (i) (equal (alist-get 'key i) key))
                            (alist-get 'items (bound-and-true-p decknix--hub-jira-tasks)))))

(defun decknix--layout-render-ship-queue (line-num width groups)
  "Insert the ship queue GROUPS under the WIP heading.  Returns LINE-NUM.

What deploys want of you, in one place: failed stages, stages waiting for
you to promote them, approved PRs no session was told to merge, tickets to
close.  When `decknix-sidebar-compact-team-lanes' is enabled, `:kind \\='close'
items are omitted here and shown as `✓prd' badges on their rows in `Tasks'.
Hidden when there are none.  RET or TAB on a group lists its PRs; RET on a
ticket offers its actions."
  (let ((groups (if decknix-sidebar-compact-team-lanes
                    (seq-remove (lambda (g) (eq (plist-get g :kind) 'close)) groups)
                  groups)))
    (when groups
      (let ((key "ship-queue"))
      (insert (decknix--layout-wip-group-header "ship queue" (length groups) key " "
                                                'font-lock-comment-face)
              "\n")
      (setq line-num (1+ line-num))
      (unless (decknix--layout-collapsed-p key)
        (dolist (g groups)
          (let* ((gkey (concat "shipq:" (plist-get g :label)))
                 (close (eq (plist-get g :kind) 'close))
                 (ticket (and close (substring (plist-get g :label) (length "close "))))
                 (open (decknix--layout-expanded-p gkey))
                 (now (float-time))
                 (raw-text (string-trim-left (decknix--layout-ship-queue-text g (- width 5))))
                 (icon-prefix
                  (if decknix-sidebar-use-nerd-icons
                      (if close
                          (concat "   " (decknix--layout-nerd-icon #xe75c "#2684ff") " ")
                        (concat "   " (decknix--layout-nerd-icon #xf427 "#7dcfff") " "))
                    "  "))
                 (body-text
                  (if (and decknix-sidebar-use-nerd-icons close
                           (string-prefix-p "close " raw-text))
                      (substring raw-text (length "close "))
                    raw-text))
                 (text (concat icon-prefix body-text)))
            ;; Appended, so the stale `?' keeps its grey under the group's colour.
            (add-face-text-property (length icon-prefix) (length text)
                                    (alist-get (plist-get g :kind) decknix-sidebar-layout-ship-queue-faces)
                                    t text)
            (insert (apply #'propertize
                           text
                           'decknix-layout-ship-group g
                           'help-echo (concat (mapconcat
                                               (lambda (p)
                                                 (let ((note (decknix--layout-ship-stale-note
                                                              (plist-get p :ship) now)))
                                                   (format "%s#%s%s" (plist-get p :repo)
                                                           (plist-get p :number)
                                                           (if note (format " (%s)" note) ""))))
                                               (plist-get g :prs) "\n")
                                              (if close "\nRET for the ticket's actions"
                                                "\nRET or TAB to list them"))
                           (if close
                               (list 'decknix-hub-type 'task
                                     'decknix-hub-jira-key ticket
                                     'decknix-hub-url (decknix--layout-jira-url ticket))
                             (list 'decknix-layout-expand-key gkey)))
                    "\n")
            (setq line-num (1+ line-num))
            (when (and open (not close))
              (dolist (pr (plist-get g :prs))
                (setq line-num (decknix--layout-render-pr line-num width pr nil t))))))))))
  line-num)

(defun decknix--layout-render-wip (line-num width)
  "Render WIP: my live sessions with their own work nested beneath each.

Grouped by workspace (a header each when there are several), then each
coordinator with the lanes it drives nested under it, then sessions on
their own, then -- only with `decknix-sidebar-layout-wip-show-reviews' --
review sessions.  See `decknix--layout-wip-plan'.

Nesting rather than a separate PR-centric section: the old layout listed my
PRs and worktrees under a second heading also called \"WIP\", with nothing
stating which session was on which.  An item may appear under two sessions
when both share a workspace, which is preferred over picking a winner and
hiding the sharing.

Review sessions are not listed by default: Reviews owns them, blocked ones
included, so no session is shown in both sections.  A blocked session here
carries its question line, as it does there, and a collapsed group still
lists its blocked sessions."
  (let* ((sessions (decknix-attention-refine (decknix--layout-sessions)))
         (wip (decknix--layout-wip-sessions sessions))
         (shown (if decknix-sidebar-layout-wip-show-reviews
                    (decknix--layout-sort-sessions sessions)
                  wip))
         (tree (decknix--layout-wip-tree shown (decknix--layout-wip-repos)
                                         (decknix--layout-worktrees))))
    (when (or shown (decknix--layout-unattended-p (plist-get tree :dormant)))
      ;; The body first, then the heading above it: the heading counts the
      ;; rows the body actually marked as guesses.
      (let ((top (point-marker))
            (body-lines 0))
        (let* ((rows (plist-get tree :sessions))
               (plan (decknix--layout-wip-plan
                      rows
                      (decknix--layout-controllers
                       (mapcar (lambda (r) (plist-get r :session)) rows)
                       (decknix--layout-dispatch-senders shown))
                      #'decknix--layout-session-workspace-label))
               (ordered (decknix--layout-plan-rows plan))
               ;; Claims are de-duplicated in the order rows are drawn, so
               ;; `shared ↑' always points at a row above it.
               (dedup (make-hash-table :test 'eq))
               (raw-keys (decknix--layout-raw-feed-keys)))
          (cl-mapc (lambda (o d) (puthash o d dedup))
                   ordered (decknix--layout-dedup-claims ordered))
          (cl-flet ((swap (r) (gethash r dedup r)))
            (setq plan
                  (mapcar (lambda (w)
                            (list :label (plist-get w :label)
                                  :teams (mapcar (lambda (team)
                                                   (list :row (swap (plist-get team :row))
                                                         :lanes (mapcar (lambda (l)
                                                                          (cons (swap (car l)) (cdr l)))
                                                                        (plist-get team :lanes))))
                                                 (plist-get w :teams))
                                  :individuals (mapcar #'swap (plist-get w :individuals))
                                  :reviews (mapcar #'swap (plist-get w :reviews))))
                          plan)))
          (dolist (ws plan)
            (setq body-lines (decknix--layout-render-wip-workspace
                              body-lines width ws raw-keys (cdr plan)))))
        (setq body-lines (decknix--layout-render-dormant
                          body-lines width (plist-get tree :dormant)))
        (let ((guesses (decknix--layout-count-guesses top (point)))
              (end (point-marker)))
          (goto-char top)
          (insert "\n")
          (decknix--sidebar-render-section-header
           (decknix--layout-wip-heading
            (length wip)
            (seq-count (lambda (sess) (decknix--layout-attention-p (nth 3 sess))) wip)
            (car guesses) (cdr guesses))
           'wip-sessions)
          (setq line-num (+ line-num 2))
          (setq line-num (decknix--layout-render-feed-errors line-num width))
          (setq line-num (decknix--layout-render-ship-queue
                          line-num width (decknix--layout-current-ship-queue tree)))
          (goto-char end)
          (setq line-num (+ line-num body-lines))
          (set-marker top nil)
          (set-marker end nil)))))
  line-num)

(defun decknix--layout-count-guesses (start end)
  "Return (INFERRED . PENDING): rows from START to END marked `~' and `?'.
A lane placed by its tags carries `decknix-layout-guess'; a repo claim
carries its provenance.  Read off the rendered rows, so the heading
cannot count anything the reader does not see."
  (let ((inferred 0) (pending 0))
    (save-excursion
      (goto-char start)
      (while (< (point) end)
        (let ((bol (point)) (eol (line-end-position)))
          (when (text-property-any bol eol 'decknix-layout-guess 'inferred)
            (setq inferred (1+ inferred)))
          (pcase (get-text-property bol 'decknix-layout-provenance)
            ('inferred (setq inferred (1+ inferred)))
            ('pending (setq pending (1+ pending)))))
        (forward-line 1)))
    (cons inferred pending)))

(defun decknix--layout-wip-heading (sessions need inferred pending)
  "Return the WIP heading: SESSIONS, those that NEED you, and guessed rows.
`~guessed' counts the rows marked `~' (placed or claimed from a session's
name or tags), `?pending' those marked `?' (evidence not gathered yet)."
  (concat (format "WIP (%d" sessions)
          (if (> need 0) (format " · %d need you" need) "")
          (if (> inferred 0) (format " · %d ~guessed" inferred) "")
          (if (> pending 0) (format " · %d ?pending" pending) "")
          ")"))

(defun decknix--layout-item-title (pr)
  "Return PR\='s title, falling back to its branch then its number.

The title rather than the branch: a branch name is mostly the ticket key
repeated from the title, and the old sidebar showed titles."
  (let ((raw (plist-get pr :pr)))
    (or (alist-get 'title raw)
        (plist-get pr :branch)
        (format "#%s" (plist-get pr :number)))))

(defun decknix--layout-compact-pr-glyph (raw merged)
  "Return a 2-column status glyph for RAW PR (MERGED non-nil when merged)."
  (let* ((pri (decknix--hub-primary-status-icon raw 'wip))
         (mod (cond ((not (string-empty-p (decknix--hub-conflict-icon raw)))
                     (decknix--hub-conflict-icon raw))
                    ((not (string-empty-p (decknix--hub-changes-icon raw)))
                     (decknix--hub-changes-icon raw))
                    ((and (not merged)
                          (not (string-empty-p (decknix--hub-reply-icon raw))))
                     (decknix--hub-reply-icon raw))
                    ((not (string-empty-p (decknix--hub-approved-icon raw)))
                     (decknix--hub-approved-icon raw))
                    (t " "))))
    (concat pri mod)))

(defun decknix--layout-pr-row (pr width)
  "Return the rendered line for PR, fitted to WIDTH.

Built from the hub\='s own icon vocabulary -- author provenance, primary
state, activity -- each carrying its OWN colour, rather than one severity
face painted over the whole row.  The row had become a uniformly coloured
string of flat ASCII, which is legible only if you already know what you
are looking at; the glyph colours are what make draft-versus-conflicting
or human-versus-bot readable without decoding.

The title is truncated rather than allowed to push the glyphs out of the
window, since the glyphs are the part worth keeping when space runs out."
  (let* ((raw (plist-get pr :pr))
         (merged (plist-get pr :ship))
         (compact decknix-sidebar-compact-team-lanes)
         (ship merged)
         (shipped (eq (plist-get pr :visibility) 'shipped))
         ;; A merged PR's age says nothing; where it is in the pipeline is
         ;; the one thing left to know about it.
         (age (cond (shipped (if (plist-get ship :no-deploy) "no deploy" "shipped"))
                    (ship (let ((lbl (decknix-ship-label ship)))
                            (if compact
                                (car (split-string lbl " "))
                              lbl)))
                    (t (decknix--hub-format-age (alist-get 'updated raw)))))
         (lbadge (plist-get pr :lane-badge))
         (raw-title (decknix--layout-item-title pr))
         (row
          (if compact
              (let* ((glyph (decknix--layout-compact-pr-glyph raw merged))
                     (lead (concat "     "
                                   (if lbadge (concat lbadge " ") "")
                                   glyph " "
                                   (propertize (format "#%s " (plist-get pr :number))
                                               'face 'default)))
                     (right (concat " " (if ship age (propertize age 'face 'font-lock-comment-face))))
                     (clean-title (replace-regexp-in-string
                                   "\\`[A-Za-z][A-Za-z0-9]+-[0-9]+\\(?:: +\\| +\\)" ""
                                   raw-title))
                     (room (max 1 (- width (string-width lead) (string-width right))))
                     (tstr (if (> (string-width clean-title) room)
                               (concat (truncate-string-to-width clean-title (max 1 (1- room))) "…")
                             clean-title))
                     (pad (max 0 (- width (string-width lead) (string-width tstr) (string-width right)))))
                (concat lead
                        (propertize tstr 'face 'shadow)
                        (make-string pad ?\s)
                        right))
            (let* ((icons (concat (decknix--hub-author-icon raw)
                                  (decknix--hub-primary-status-icon raw 'wip)
                                  (decknix--hub-approved-icon raw)
                                  (decknix--hub-changes-icon raw)
                                  (decknix--hub-conflict-icon raw)
                                  (decknix--hub-stale-approval-icon raw)
                                  (decknix--hub-unresolved-icon raw)
                                  (if merged "" (decknix--hub-reply-icon raw))
                                  (decknix--hub-discussion-icon raw)
                                  (decknix--hub-activity-icons raw)))
                   (lead (concat (format "    %s %-3s " icons age)
                                 (if lbadge (concat lbadge " ") "")
                                 (format "#%s " (plist-get pr :number))))
                   (room (max 1 (- width (string-width lead))))
                   (tstr (if (> (string-width raw-title) room)
                             (concat (truncate-string-to-width raw-title (max 1 (1- room))) "…")
                           raw-title)))
              (concat lead (propertize tstr 'face 'shadow)))))
         (row (if shipped
                  (propertize (substring-no-properties row) 'face 'font-lock-comment-face)
                row)))
    ;; The badge names only the furthest-behind region; every region's
    ;; stage is here.
    (if ship
        (propertize row 'help-echo (concat (substring-no-properties
                                            (decknix-ship-label-full ship))
                                           (let ((note (decknix--layout-ship-stale-note
                                                        ship (float-time))))
                                             (if note (format " (%s)" note) ""))
                                           "\n" (alist-get 'title raw "")))
      (propertize row 'help-echo (or (alist-get 'title raw) raw-title)))))

(defun decknix--layout-render-claim (line-num width claim session
                                             &optional provenance)
  "Render one repo CLAIM under SESSION, with its items.  Returns LINE-NUM.

The repo line takes its colour from the WORST item beneath it, so a
collapsed repo still shows that something in there is blocked."
  (if (plist-get claim :duplicate)
      (decknix--layout-render-duplicate-claim line-num width claim session)
    (decknix--layout-render-claim-1 line-num width claim session provenance)))

(defun decknix--layout-render-duplicate-claim (line-num width claim session)
  "Render CLAIM as one line, its items having been shown under an earlier
session.  Keeps the sharing visible without repeating the whole subtree."
  (let* ((left (format "    ⇡ %s" (plist-get claim :repo)))
         (right "shared ↑")
         (pad (max 1 (- width (string-width left) (string-width right)))))
    (insert (propertize (concat left (make-string pad ?\s) right)
                        'face 'font-lock-comment-face
                        'decknix-layout-claim claim
                        'decknix-layout-session session)
            "\n")
    (1+ line-num)))

(defun decknix--layout-render-claim-1 (line-num width claim session
                                               &optional provenance)
  "Render CLAIM and its nested items.  Returns LINE-NUM.

PROVENANCE marks whether this association is evidence or a guess."
  (let* ((prs (plist-get claim :pr-items))
         (wts (plist-get claim :wt-items))
         (sev (plist-get claim :severity))
         (repo-glyph (if decknix-sidebar-use-nerd-icons
                         (decknix--layout-nerd-icon #xe702 (if (eql sev 0) "#ff5f5f" "#f7768e"))
                       "⇡"))
         (left (format (if decknix-sidebar-compact-team-lanes " %s%s %s" "   %s%s %s")
                       (decknix--layout-provenance-mark provenance)
                       repo-glyph
                       (plist-get claim :repo)))
         (expand-key (concat "items:" (or (plist-get claim :repo) "")))
         (filtered-claim
          (if (and (eq decknix-sidebar-wip-detail-mode 'actionable)
                   (not (decknix--layout-expanded-p expand-key)))
              (let* ((uprs (seq-remove (lambda (pr) (eq (plist-get pr :visibility) 'shipped))
                                       prs))
                     (dwts (seq-filter (lambda (wt)
                                         (not (string-empty-p (decknix--layout-wt-markers wt))))
                                       wts))
                     (c (copy-sequence claim)))
                (when uprs
                  (setq c (plist-put c :pr-items uprs))
                  (setq c (plist-put c :prs (length uprs))))
                (setq c (plist-put c :wt-items dwts))
                (setq c (plist-put c :worktrees (length dwts)))
                c)
            claim))
         (right (decknix--layout-count-label (plist-get filtered-claim :prs)
                                             (plist-get filtered-claim :worktrees)))
         (pad (max 1 (- width (string-width left) (string-width right))))
         (split (decknix--layout-claim-items
                 filtered-claim decknix-sidebar-layout-items-per-repo
                 (decknix--layout-expanded-p expand-key)))
         (shown-prs (nth 0 split))
         (shown-wts (nth 1 split))
         (held (nth 2 split))
         (single-merged-pr (and decknix-sidebar-compact-team-lanes
                                (null shown-wts)
                                (= (length shown-prs) 1)
                                (plist-get (car shown-prs) :ship)
                                (car shown-prs))))
    (ignore prs wts)
    (if single-merged-pr
        (let* ((mpr single-merged-pr)
               (lbadge (plist-get mpr :lane-badge))
               (lsess (or (plist-get mpr :lane-session) session))
               (stage (car (split-string (decknix-ship-label (plist-get mpr :ship)) " ")))
               (mright (concat (if lbadge (concat lbadge " ") "")
                               (propertize (format "#%s " (plist-get mpr :number)) 'face 'shadow)
                               stage))
               (mpad (max 1 (- width (string-width left) (string-width mright))))
               (mhdr (propertize (concat left (make-string mpad ?\s) mright)
                                 'face '(:foreground "#c0caf5")
                                 'decknix-layout-pr mpr
                                 'decknix-layout-session lsess
                                 'agent-shell-workspace-buffer
                                 (and lsess (decknix--layout-session-buffer lsess))
                                 'decknix-hub-type 'wip
                                 'decknix-hub-repo (plist-get mpr :repo)
                                 'decknix-hub-number (plist-get mpr :number)
                                 'decknix-hub-url (alist-get 'url (plist-get mpr :pr))
                                 'help-echo (alist-get 'title (plist-get mpr :pr) ""))))
          (when (and decknix-sidebar-use-nerd-icons (string-match (string #xe702) mhdr))
            (put-text-property (match-beginning 0) (match-end 0)
                               'face (list :family "JetBrainsMono Nerd Font Mono"
                                           :foreground "#f7768e")
                               mhdr))
          (insert mhdr "\n")
          (setq line-num (1+ line-num)))
      (let* ((fsev (plist-get filtered-claim :severity))
             (base-face (cond ((not (eq provenance 'observed))
                               (decknix--layout-provenance-face provenance))
                              (decknix-sidebar-compact-team-lanes
                               '(:foreground "#c0caf5" :weight semi-bold))
                              (t (decknix--layout-severity-face fsev))))
             (hdr (propertize (concat left (make-string pad ?\s) right)
                              'face base-face
                              'decknix-layout-claim claim
                              'decknix-layout-expand-key expand-key
                              'decknix-layout-provenance provenance
                              'decknix-layout-session session
                              'agent-shell-workspace-buffer
                              (and session (decknix--layout-session-buffer session)))))
        (when (and decknix-sidebar-compact-team-lanes (eq provenance 'observed))
          (when (and (not decknix-sidebar-use-nerd-icons) (string-match "⇡" hdr))
            (put-text-property (match-beginning 0) (match-end 0)
                               'face (list :foreground (if (eql fsev 0) "#ff5f5f" "#7dcfff")) hdr))
          (when (and decknix-sidebar-use-nerd-icons (string-match (string #xe702) hdr))
            (put-text-property (match-beginning 0) (match-end 0)
                               'face (list :family "JetBrainsMono Nerd Font Mono"
                                           :foreground (if (eql fsev 0) "#ff5f5f" "#f7768e"))
                               hdr))
          (put-text-property (- (length hdr) (length right)) (length hdr)
                             'face 'font-lock-comment-face hdr))
        (insert hdr "\n")
        (setq line-num (1+ line-num))
        (if (and decknix-sidebar-compact-team-lanes
                 (eq decknix-sidebar-wip-detail-mode 'actionable))
            (let* ((open-prs (seq-remove (lambda (p) (plist-get p :ship)) shown-prs))
                   (merged-prs (seq-filter (lambda (p) (plist-get p :ship)) shown-prs))
                   (mkey (concat "mfold:" (or (nth 0 session) "") ":" (or (plist-get claim :repo) "")))
                   (mopen (decknix--layout-expanded-p mkey)))
              (dolist (opr open-prs)
                (setq line-num (decknix--layout-render-pr line-num width opr nil t)))
              (cond
               ((= (length merged-prs) 1)
                (setq line-num (decknix--layout-render-pr line-num width (car merged-prs) nil t)))
               ((> (length merged-prs) 1)
                (let* ((stages (delete-dups
                                (mapcar (lambda (p)
                                          (car (split-string
                                                (substring-no-properties
                                                 (decknix-ship-label (plist-get p :ship)))
                                                " ")))
                                        merged-prs)))
                       (ftext (truncate-string-to-width
                               (format "     %s %d merged · %s"
                                       (if mopen "▾" "▸")
                                       (length merged-prs)
                                       (string-join stages ", "))
                               width nil nil "…")))
                  (insert (propertize ftext
                                      'face 'font-lock-comment-face
                                      'decknix-layout-expand-key mkey
                                      'help-echo (concat (mapconcat (lambda (p) (format "#%s" (plist-get p :number)))
                                                                    merged-prs " ")
                                                         "\nRET or TAB to expand merged PRs"))
                          "\n")
                  (setq line-num (1+ line-num))
                  (when mopen
                    (dolist (mpr merged-prs)
                      (setq line-num (decknix--layout-render-pr line-num width mpr nil t))))))))
          (let* ((lines-of (mapcar (lambda (pr) (cons pr (decknix--layout-pr-ship-info pr)))
                                   shown-prs))
                 (entries (decknix--layout-fold-prs
                           shown-prs (lambda (pr) (cddr (assq pr lines-of))))))
            (dolist (entry entries)
              (if (plist-get entry :pr)
                  (setq line-num (decknix--layout-render-pr
                                  line-num width (plist-get entry :pr)
                                  (cadr (assq (plist-get entry :pr) lines-of))))
                (setq line-num (decknix--layout-render-fold
                                line-num width entry
                                (cadr (assq (car (plist-get entry :prs)) lines-of))
                                (concat "fold:" (or (nth 0 session) "") ":"
                                        (or (plist-get claim :repo) "") ":"
                                        (format "%S" (plist-get entry :fold)))))))))))
    (dolist (wt shown-wts)
      (let ((lbadge (plist-get wt :lane-badge))
            (lsess (or (plist-get wt :lane-session) session)))
        (insert (propertize
                 (concat (format "    %s %-3s " (decknix--layout-wt-glyph wt)
                                 (decknix--layout-wt-markers wt))
                         (if lbadge (concat lbadge " ") "")
                         (propertize (decknix--layout-wt-label wt #'decknix--layout-review-title)
                                     'face 'shadow))
                 'decknix-layout-worktree wt
                 'decknix-layout-session lsess
                 'decknix-hub-type 'wip-placeholder
                 'decknix-hub-repo (or (plist-get claim :raw-repo) (plist-get claim :repo))
                 'decknix-hub-branch (or (alist-get 'branch wt) (plist-get wt :branch))
                 'agent-shell-workspace-buffer
                 (and lsess (decknix--layout-session-buffer lsess)))
                "\n")
        (setq line-num (1+ line-num))))
    (when (> held 0)
      ;; Carries the expand key: without a property this row was inert, so
      ;; RET on it did nothing and the held worktrees were unreachable.
      (insert (propertize (format "      … %d more worktree%s"
                                  held (if (= 1 held) "" "s"))
                          'face 'font-lock-comment-face
                          'decknix-layout-expand-key expand-key
                          'help-echo "RET to show these worktrees")
              "\n")
      (setq line-num (1+ line-num))))
  line-num)


(defun decknix--layout-render-pr (line-num width pr &optional lines no-lines)
  "Insert WIP PR's row, and unless NO-LINES its current and next lines.
LINES are its ship lines when already computed.  Returns LINE-NUM."
  (let ((lsess (plist-get pr :lane-session)))
    (insert (propertize
             (decknix--layout-pr-row pr width)
             'decknix-layout-pr pr
             'decknix-layout-session lsess
             'agent-shell-workspace-buffer
             (and lsess (decknix--layout-session-buffer lsess))
             'decknix-hub-type 'wip
             'decknix-hub-repo (plist-get pr :repo)
             'decknix-hub-number (plist-get pr :number)
             'decknix-hub-url (alist-get 'url (plist-get pr :pr)))
            "\n"))
  (setq line-num (1+ line-num))
  (when (and decknix-sidebar-item-lines
             (not no-lines)
             (not (eq decknix-sidebar-wip-detail-mode 'actionable)))
    (setq line-num (decknix--layout-insert-item-lines
                    line-num width (decknix--layout-pr-lines pr lines) "        "
                    'decknix-hub-url (alist-get 'url (plist-get pr :pr)))))
  line-num)

(defun decknix--layout-render-fold (line-num width fold lines key)
  "Insert FOLD, merged PRs sharing one stage, as one summary row.
LINES are the first member's ship lines, the same for every member; KEY
toggles the list of members, collapsed by default.  Only the state is
shown: what to do about it is the ship queue's, at the top of WIP, and
repeating it under every fold was most of the section.  Returns LINE-NUM."
  (let* ((prs (plist-get fold :prs))
         (open (decknix--layout-expanded-p key))
         (first (car prs))
         (flags (decknix--layout-pr-flags first))
         (text (format "    %s %d PRs%s · %s" (if open "▾" "▸") (length prs)
                       (if (string-empty-p flags) "" (concat " " flags))
                       (or (plist-get lines :current) "")))
         (text (truncate-string-to-width text width nil nil "…")))
    (let* ((sev (decknix--layout-pr-severity first))
           (fface (cond ((eq (plist-get first :visibility) 'shipped)
                         'font-lock-comment-face)
                        ((and decknix-sidebar-compact-team-lanes (not (eql sev 0)))
                         '(:foreground "#7dcfff"))
                        (t (decknix--layout-severity-face sev)))))
      (insert (propertize text
                          'face fface
                          'decknix-layout-expand-key key
                          'help-echo (concat (mapconcat (lambda (p) (format "#%s" (plist-get p :number)))
                                                        prs " ")
                                             "\n" (substring-no-properties
                                                    (decknix-ship-label-full (plist-get first :ship)))
                                             (let ((note (decknix--layout-ship-stale-note
                                                          (plist-get first :ship) (float-time))))
                                               (if note (format " (%s)" note) ""))
                                             "\nTAB or RET to list them"))
              "\n"))
    (setq line-num (1+ line-num))
    (when open
      (dolist (pr prs)
        (setq line-num (decknix--layout-render-pr line-num width pr lines t))))
    line-num))

(defun decknix--layout-review-title (repo number)
  "Return the title of review request REPO#NUMBER from the reviews feed.
REPO is compared case-insensitively: the worktree audit reports it
lower-cased, the feed as GitHub spells it."
  (when (boundp 'decknix--hub-reviews)
    (let ((item (seq-find
                 (lambda (i)
                   (and (equal number (alist-get 'number i))
                        (string-equal-ignore-case (or repo "")
                                                  (or (alist-get 'repo i) ""))))
                 (alist-get 'items decknix--hub-reviews))))
      (alist-get 'title item))))

(defun decknix--layout-unattended-p (dormant)
  "Return non-nil when DORMANT holds anything the WIP group would show."
  (let ((split (decknix--layout-dormant-split dormant)))
    (or (plist-get split :prs) (plist-get split :worktrees)
        (> (plist-get split :orphans) 0) (> (plist-get split :quiet) 0))))

(defun decknix--layout-render-dormant (line-num width dormant)
  "Render unattended work as the last group of WIP.  Returns LINE-NUM.

Work no live session is on: dirty worktrees and open non-draft PRs.  It
used to be a section of its own whose rows named a PR or branch with no
repo beside them, which was reported as unrecognisable.  As a WIP group it
takes WIP\='s structure: an `unattended (N)\' group heading, collapsible
like `individual\', then one `⇡ repo\' row per repo coloured by its worst
item, then the items.

Orphans and drafts are counted, not listed.  Live numbers when this was
first built: 27 unattended worktrees and 7 PRs, of which 6 dirty and 4
open.  Listing every item produced 24 rows, 14 of them only saying `this
branch is gone from origin\', whose remedy is a bulk prune."
  (let* ((split (decknix--layout-dormant-split dormant))
         (all-prs (plist-get split :prs))
         (all-wts (plist-get split :worktrees))
         (orphans (plist-get split :orphans))
         (quiet (plist-get split :quiet))
         (n (+ (length all-wts) (length all-prs)))
         (limit decknix-sidebar-layout-dormant-limit)
         ;; PRs claim the budget first: someone else is waiting on a PR,
         ;; where a dirty worktree is only waiting on me.
         (prs (if limit (seq-take all-prs limit) all-prs))
         (wts (if limit (seq-take all-wts (max 0 (- limit (length prs)))) all-wts))
         (held (- n (length prs) (length wts)))
         (claims (decknix--layout-group-claims wts prs)))
    (when (or (> n 0) (> orphans 0) (> quiet 0))
      ;; A group heading, like `individual': as a `◌ no session' row it
      ;; stood where a session stands and read as one.
      (insert (propertize (decknix--layout-wip-group-header "unattended" n "unattended" " "
                                                            'font-lock-comment-face)
                          'decknix-layout-unattended t)
              "\n")
      (setq line-num (1+ line-num))
      (unless (decknix--layout-collapsed-p "unattended")
        (dolist (claim claims)
          (setq line-num (decknix--layout-render-claim-1
                          line-num width claim nil 'observed)))
        ;; Every tail is NAMED.  A section that drops rows silently reads as
        ;; "that is all of it", which is the way this one already misled.
        (when (> held 0)
          (insert (propertize (format "    … %d more over the limit" held)
                              'face 'font-lock-comment-face
                              'help-echo "raise `unattended' in the sidebar transient")
                  "\n")
          (setq line-num (1+ line-num)))
        (when (> orphans 0)
          (insert (propertize (format "    ⑂ %d orphaned, RET to prune" orphans)
                              'face 'font-lock-comment-face
                              'decknix-layout-orphan-prune t
                              'help-echo "branch gone from origin -- RET opens the worktree picker")
                  "\n")
          (setq line-num (1+ line-num)))
        (when (> quiet 0)
          (insert (propertize (format "    · %d quiet, nothing wanted" quiet)
                              'face 'font-lock-comment-face)
                  "\n")
          (setq line-num (1+ line-num))))))
  line-num)

(defun decknix--layout-failing-hub-adapters (meta)
  "Return failing `(NAME . ERROR)' pairs from `meta.json' alist META (#153).
Pure.  Only adapters with `ok' nil/false and a non-empty `last_error' are
returned so healthy monitors add no sidebar rows."
  (let ((out nil))
    (dolist (a (alist-get 'adapters meta))
      (let ((ok (alist-get 'ok a))
            (name (alist-get 'name a))
            (err (alist-get 'last_error a)))
        (when (and (or (null ok) (eq ok :false))
                   (stringp name)
                   (stringp err)
                   (not (string-empty-p (string-trim err))))
          (push (cons name (string-trim err)) out))))
    (nreverse out)))

(defun decknix--layout-render-tokens (line-num width)
  "Render the Tokens section: model quotas and any failing hub monitors.
Returns LINE-NUM.  Reads what the hub daemon last wrote, so painting it
costs no network; an absent file renders nothing rather than a guess."
  (let ((accounts (and (boundp 'decknix--hub-token-quotas)
                       (alist-get 'accounts decknix--hub-token-quotas)))
        (failing (and (boundp 'decknix--hub-meta)
                      (decknix--layout-failing-hub-adapters decknix--hub-meta))))
    (when (or accounts failing)
      (insert "\n")
      (setq line-num (1+ line-num))
      (let* ((now (current-time))
             (heading (decknix--layout-quota-heading
                       (alist-get 'updated decknix--hub-token-quotas) now)))
        (decknix--sidebar-render-section-header
         (if (or (cdr heading) failing)
             (propertize (car heading) 'face 'warning)
           (car heading))
         'tokens)
        (setq line-num (1+ line-num)))
      (let ((now (current-time)))
        (dolist (account accounts)
          (let* ((lines (decknix--layout-quota-lines account now width))
                 (worst (decknix--layout-quota-worst account))
                 (has-err (alist-get 'error account))
                 (note (alist-get 'note account)))
            (if (and decknix-sidebar-compact-team-lanes
                     (not has-err)
                     (< worst 80)
                     note
                     (car lines))
                (let ((main (copy-sequence (car lines))))
                  (put-text-property 0 (length main) 'face 'success main)
                  (insert (propertize main
                                      'decknix-layout-quota account
                                      'help-echo note)
                          "\n")
                  (setq line-num (1+ line-num)))
              (dolist (line lines)
                (insert (propertize line 'decknix-layout-quota account) "\n")
                (setq line-num (1+ line-num)))))))
      (dolist (pair failing)
        (let ((line (truncate-string-to-width
                     (format "    ✗ %-10s %s" (car pair) (cdr pair))
                     (max 24 (or width 48)) nil nil "…")))
          (insert (propertize line 'face 'error 'help-echo (cdr pair)) "\n")
          (setq line-num (1+ line-num))))))
  line-num)

;; --- legend -------------------------------------------------------------

(defconst decknix-sidebar-legend
  '(("Colours"
     ("red" "failed or blocked: a stage failed, a conflict, changes requested")
     ("amber" "waiting on you: promote, reply, review, close a ticket; a ⚑ session")
     ("green" "shipped, done, approved")
     ("grey" "quiet or unknown: nothing wanted, a guess, an unreadable feed")
     ("plain" "moving on its own: an agent working, a deploy rolling"))
    ("Sessions"
     ("⚑" "blocked on you: asking, waiting, failed, flagged")
     ("◐" "working")
     ("●" "done or ready")
     ("◌" "closing")
     ("~" "placed or claimed by a guess from its name or tags")
     ("?" "evidence not gathered yet (beside a repo); stage unknown (in a badge)"))
    ("PR rows"
     ("Ω" "a human's PR (bold purple: a bot's PR a human has committed to)")
     ("π" "a bot's PR")
     ("◐" "draft")
     ("●" "open")
     ("■" "merged or closed")
     ("✓" "approved, nothing blocking")
     ("⊖" "a reviewer is waiting on your changes")
     ("↻" "re-review owed: changes made, or approval made stale by a push")
     ("!" "merge conflict")
     ("◆N" "N unresolved human threads")
     ("‥N" "N resolved threads")
     ("↩" "the last word is someone else's: a reply owed (open PRs only)")
     ("i" "a human replied to you (bold) or left something open")
     ("β" "a bot replied to you (bold) or bot activity is pending")
     ("." "you replied and left the thread open: waiting on them"))
    ("Deploy badges"
     ("✓" "stage done: ✓prd shipped there; +2✓ two more regions done")
     ("⇢" "ready for you to promote")
     ("✓" "ship queue: approved and ready to merge, no session told")
     ("→" "deploying or verifying")
     ("·" "waiting for a stage that follows by itself")
     ("✗" "failed")
     ("?" "stage unknown: the deploy feed has never been read")
     ("✗stg?" "as last read; the feed is stale now (hover for its age)")
     ("✓none" "no deploy needed: the merge changes no runtime file"))
    ("Groups and repos"
     ("⇡" "a repo a session is working in")
     ("@" "a human's PR waiting for review (Reviews)")
     ("⑂" "orphaned worktrees: branch gone from origin")
     ("·" "nothing waiting; also separates fields")))
  "Sections of (GLYPH MEANING) shown by `decknix-sidebar-legend'.")

(defun decknix-sidebar-legend-text ()
  "Return the glyph and colour legend as text."
  (mapconcat (lambda (section)
               (concat (car section) "\n"
                       (mapconcat (lambda (e) (format "  %-6s %s" (car e) (cadr e)))
                                  (cdr section) "\n")))
             decknix-sidebar-legend "\n\n"))

(defun decknix-sidebar-legend ()
  "Show what each sidebar glyph and colour means."
  (interactive)
  (with-help-window "*Sidebar Legend*"
    (princ (decknix-sidebar-legend-text))))

;; --- the session you are looking at ------------------------------------

(defface decknix-sidebar-active-group
  '((((background dark)) :background "#1e222a" :extend t)
    (((background light)) :background "#eef1f6" :extend t))
  "Codeblock-style subtle background for the sidebar grouping of the active session."
  :group 'decknix)

(defface decknix-sidebar-active-session
  '((((background dark)) :background "#28344a" :extend t)
    (((background light)) :background "#d8e2f3" :extend t))
  "Face for the sidebar row of the session shown in the selected window."
  :group 'decknix)

(defcustom decknix-sidebar-highlight-active-session t
  "When non-nil, highlight the sidebar row and group of the session you are viewing."
  :type 'boolean
  :group 'decknix)

(defvar decknix--layout-active-buffer nil
  "The buffer last shown in a selected window other than the sidebar.")

(defvar decknix--layout-active-overlay nil
  "The overlay marking that buffer's sidebar row.")

(defvar decknix--layout-active-group-overlay nil
  "The overlay marking that buffer's enclosing sidebar group block.")

(defvar decknix--layout-active-timer nil
  "Pending highlight update, so a burst of window changes runs it once.")

(defun decknix--layout-active-target ()
  "Return the buffer whose sidebar row should be highlighted.
The selected window's buffer, unless that is the sidebar or a minibuffer,
in which case the one before: moving into the sidebar to act on a row
must not lose the mark of where you came from."
  (let ((buf (window-buffer (selected-window))))
    (unless (or (minibufferp buf)
                (equal (buffer-name buf) agent-shell-workspace-sidebar-buffer-name))
      (setq decknix--layout-active-buffer buf))
    decknix--layout-active-buffer))

(defun decknix--layout-own-row (buffer)
  "Return the start of BUFFER's own session row here, or nil.
A session row, not the question line under it nor a PR row covering it;
the scan reads text properties only."
  (save-excursion
    (goto-char (point-min))
    (catch 'found
      (while (not (eobp))
        (let ((bol (point)))
          (when (and (not (get-text-property bol 'decknix-layout-ask))
                     (eq buffer (decknix-layout-buffer-at bol)))
            (throw 'found bol)))
        (forward-line 1))
      nil)))

(defun decknix--layout-group-bounds (pos)
  "Return (START . END) of the `decknix-layout-group-id' region containing POS, or nil."
  (when-let* ((gid (and pos (get-text-property pos 'decknix-layout-group-id))))
    (let ((beg (or (previous-single-property-change (1+ pos) 'decknix-layout-group-id nil (point-min))
                   (point-min)))
          (end (or (next-single-property-change pos 'decknix-layout-group-id nil (point-max))
                   (point-max))))
      (cons beg end))))

(defun decknix-layout-highlight-active (&optional force)
  "Mark the sidebar row and enclosing group of the session in the selected window.
Cheap: one scan of the sidebar's text properties, skipped unless FORCE
when neither the target nor the overlay has moved.  Nothing is rendered."
  (let ((sidebar (get-buffer agent-shell-workspace-sidebar-buffer-name))
        (target (decknix--layout-active-target))
        (ov decknix--layout-active-overlay)
        (gov decknix--layout-active-group-overlay))
    (when (buffer-live-p sidebar)
      (with-current-buffer sidebar
        (let ((prev-target (and ov (eq (overlay-buffer ov) sidebar)
                                (overlay-get ov 'decknix-target))))
          (unless (and (not force) ov (eq (overlay-buffer ov) sidebar)
                       (< (overlay-start ov) (overlay-end ov))
                       (eq prev-target target))
            (let ((row (and decknix-sidebar-highlight-active-session
                            (buffer-live-p target)
                            (decknix--layout-own-row target))))
              (if (null row)
                  (progn
                    (when ov (delete-overlay ov))
                    (when gov (delete-overlay gov)))
                (unless (and ov (eq (overlay-buffer ov) sidebar))
                  (setq ov (make-overlay row row)
                        decknix--layout-active-overlay ov)
                  (overlay-put ov 'face 'decknix-sidebar-active-session)
                  (overlay-put ov 'priority -50))
                (move-overlay ov row (save-excursion (goto-char row)
                                                     (min (point-max) (1+ (line-end-position)))))
                (overlay-put ov 'decknix-target target)
                (let ((gbounds (decknix--layout-group-bounds row)))
                  (if (null gbounds)
                      (when gov (delete-overlay gov))
                    (unless (and gov (eq (overlay-buffer gov) sidebar))
                      (setq gov (make-overlay (car gbounds) (cdr gbounds))
                            decknix--layout-active-group-overlay gov)
                      (overlay-put gov 'face 'decknix-sidebar-active-group)
                      (overlay-put gov 'priority -60))
                    (move-overlay gov (car gbounds) (cdr gbounds)))))
              (when (and (not force)
                         (eq decknix-sidebar-wip-detail-mode 'active)
                         (not (eq prev-target target))
                         (fboundp 'agent-shell-workspace-sidebar-refresh))
                (ignore-errors (agent-shell-workspace-sidebar-refresh))))))))))

(defun decknix--layout-active-timer-fire ()
  "Run the coalesced active-row highlight refresh."
  (setq decknix--layout-active-timer nil)
  (decknix-layout-highlight-active))

(defun decknix--layout-active-schedule (&rest _)
  "Update the highlight shortly, once however many changes arrive."
  (unless (timerp decknix--layout-active-timer)
    (setq decknix--layout-active-timer
          (run-with-timer 0.05 nil #'decknix--layout-active-timer-fire))))

(defun decknix--layout-active-after-render (&rest _)
  "Re-mark the active row after a paint, which erases the sidebar."
  (decknix-layout-highlight-active t))

(defun decknix--layout-on-window-size-change (&rest _)
  "Trigger a sidebar repaint when the sidebar window's character width changes."
  (when-let* ((buf (get-buffer agent-shell-workspace-sidebar-buffer-name))
              (win (or (get-buffer-window buf) (get-buffer-window buf t))))
    (let ((w (max decknix-sidebar-min-width (window-max-chars-per-line win))))
      (unless (eql w decknix--layout-last-sidebar-width)
        (setq decknix--layout-last-sidebar-width w)
        (when (fboundp 'agent-shell-workspace-sidebar-refresh)
          (ignore-errors (agent-shell-workspace-sidebar-refresh)))))))

(define-minor-mode decknix-sidebar-active-highlight-mode
  "Highlight the sidebar row of the session shown in the selected window."
  :global t
  :group 'decknix
  (if decknix-sidebar-active-highlight-mode
      (progn
        (add-hook 'window-selection-change-functions #'decknix--layout-active-schedule)
        (add-hook 'window-buffer-change-functions #'decknix--layout-active-schedule)
        (add-hook 'window-size-change-functions #'decknix--layout-on-window-size-change)
        (advice-add 'agent-shell-workspace-sidebar--render :after
                    #'decknix--layout-active-after-render))
    (remove-hook 'window-selection-change-functions #'decknix--layout-active-schedule)
    (remove-hook 'window-buffer-change-functions #'decknix--layout-active-schedule)
    (remove-hook 'window-size-change-functions #'decknix--layout-on-window-size-change)
    (advice-remove 'agent-shell-workspace-sidebar--render
                   #'decknix--layout-active-after-render)
    (when decknix--layout-active-overlay
      (delete-overlay decknix--layout-active-overlay))))

(provide 'decknix-sidebar-layout-render)
;;; decknix-sidebar-layout-render.el ends here

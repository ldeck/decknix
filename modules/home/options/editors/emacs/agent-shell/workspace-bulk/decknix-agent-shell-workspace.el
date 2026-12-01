;;; decknix-agent-shell-workspace.el --- Workspace sidebar + sessions UI -*- lexical-binding: t -*-

;; Author: decknix
;; Maintainer: decknix
;; Package-Requires: ((emacs "29.1"))
;; Keywords: agent, agent-shell, workspace, sidebar

;;; Commentary:
;;
;; Workspace module extracted from agent-shell.nix as part of PR
;; B-Bulk.3.  Verbatim move of 197 declarations (3,543 lines of forms
;; + commentary) covering the workspace tab-bar tab + sidebar
;; rendering, session row-action menus, worktree submenu, transient
;; toggles, the `decknix--sb-stub' macro and its nine placeholder
;; suffix expansions, sidebar previous/saved sessions persistence, etc.
;;
;; This module is loaded only when
;; `programs.emacs.decknix.agentShell.workspace.enable' is non-nil
;; (the corresponding `(require ...)' lives in the same
;; `optionalString cfg.workspace.enable' block in agent-shell.nix).
;; The 14 cross-feature `fboundp' guards on hub symbols continue to
;; short-circuit when hub.enable=false because the hub bulk module
;; is never loaded and its symbols stay undefined.
;;
;; Side-effects that depend on heredoc-resident runtime state (the
;; `(define-key agent-shell-workspace-sidebar-mode-map ...)' calls,
;; the `with-eval-after-load' wiring, `add-hook' for state save /
;; restore, and the various `advice-add' calls) stay in the heredoc
;; immediately after the require so symbols resolve at byte-compile
;; time.

;; FIXME(arch-debt): this module is a verbatim 197-form bulk
;; extraction.  Follow-up PRs (B.22+) should slice it into
;; individually-tested sub-modules (sidebar render, row actions,
;; worktree submenu, toggles transient, state persistence) using the
;; standard `mkEmacsTestedPackage' pattern.

;;; Code:

(require 'cl-lib)
(require 'decknix-state-io)
(require 'json)
(require 'subr-x)
(require 'transient)
(defvar target-line nil)

(require 'ansi-color)

;; Forward declarations for symbols defined in the heredoc, in
;; agent-shell-workspace upstream, in helper modules, or in the
;; per-feature bulk modules (main, hub, context).
(declare-function decknix-support-dashboard "decknix-support-dashboard")
(declare-function decknix-ship-retention-label "decknix-ship" (seconds))
(declare-function decknix-layout-chore-info "decknix-sidebar-tasks" (uuid))
(declare-function decknix-ship-set-retention "decknix-ship" (seconds))
(defvar decknix-sidebar-shipped-retention)
(declare-function decknix-support-workflow "decknix-support-workflow")
(declare-function agent-shell-workspace-sidebar-refresh "ext:agent-shell-workspace")
(declare-function agent-shell-workspace-sidebar-mode-map "ext:agent-shell-workspace")
(declare-function agent-shell-workspace-toggle "ext:agent-shell-workspace")
(declare-function agent-shell-workspace--get-sidebar-buffer "ext:agent-shell-workspace")
(declare-function agent-shell-buffers "ext:agent-shell")
(declare-function agent-shell-rename-buffer "ext:agent-shell")
(declare-function shell-maker--busy "ext:shell-maker")
;; Helpers in already-extracted modules.
(declare-function decknix-agent-re-review-pr "decknix-agent-re-review" (url))
(declare-function decknix-agent-re-review-needle
                  "decknix-agent-re-review" (repo number))
(declare-function decknix-agent-re-review-target
                  "decknix-agent-re-review" (needle number buffers entries))
(declare-function decknix-agent-re-review-send
                  "decknix-agent-re-review" (target content &optional no-display))
(declare-function decknix-agent-re-review--send-when-ready
                  "decknix-agent-re-review" (needle content &optional tries no-display))
(defvar decknix-agent-re-review-prompt)
(declare-function decknix--agent-pr-parse-url "decknix-agent-url-parse")
(declare-function decknix--agent-parse-pr-url "decknix-agent-url-parse")
(declare-function decknix--agent-repo-parse-url "decknix-agent-url-parse")
(declare-function decknix--agent-pr-url-accessor "decknix-agent-url-parse")
(declare-function decknix--hub-repo-cache-key "decknix-agent-url-parse")
(declare-function decknix--agent-session-time-ago "decknix-agent-format")
(declare-function decknix--agent-session-time-compact "decknix-agent-format")
(declare-function decknix--prompt-truncate-for-display "decknix-agent-format")
(declare-function decknix--agent-conversation-key-raw "decknix-agent-parse")
(declare-function decknix--agent-session-parse "decknix-agent-parse")
(declare-function decknix--vcs-kind "decknix-agent-vcs")
(declare-function decknix--sidebar-abbreviate-workspace "decknix-sidebar-format")
(declare-function decknix--sidebar-session-age-visible-p "decknix-sidebar-format")
(declare-function decknix--hub-age-presets "decknix-hub-age-presets")
(declare-function decknix--hub-age-filter-cycle "decknix-hub-age-presets")
(declare-function decknix--hub-age-filter-label "decknix-hub-age-presets")
(declare-function decknix-auto-review-footer-label "decknix-auto-review")
(defvar decknix-auto-review-mode)
(declare-function decknix-focus-footer-label "decknix-focus")
(declare-function decknix-focus-cycle "decknix-focus")
(defvar decknix-focus-steal)
;; Bulk hub module symbols (gated by cfg.hub.enable).
(declare-function decknix--hub-render-requests "ext:decknix-agent-shell-hub")
(declare-function decknix--hub-render-wip "ext:decknix-agent-shell-hub")
(declare-function decknix--hub-render-status-hint "ext:decknix-agent-shell-hub")
(declare-function decknix--hub-render-tasks "ext:decknix-agent-shell-hub")
(declare-function decknix--hub-write-linked-prs "ext:decknix-agent-shell-hub")
(declare-function decknix--hub-pr-fetch-async "ext:decknix-agent-shell-hub")
(declare-function decknix--hub-repo-fetch-async "ext:decknix-agent-shell-hub")
(declare-function decknix--hub-has-data-p "ext:decknix-agent-shell-hub")
(declare-function decknix--hub-pr-status "ext:decknix-agent-shell-hub")
(declare-function decknix--hub-deploy-indicator "ext:decknix-agent-shell-hub")
(declare-function decknix--hub-tc-build-for-branch "ext:decknix-agent-shell-hub")
(declare-function decknix--hub-repo-status "ext:decknix-agent-shell-hub")
(declare-function decknix--hub-org-filter-summary "decknix-hub-org-filter")
(declare-function decknix--hub-org-filter-dispatch "ext:decknix-agent-shell-hub")
(declare-function decknix--hub-refresh-all "ext:decknix-agent-shell-hub")
;; Main module symbols (always loaded).
(declare-function decknix--header-update "ext:decknix-agent-shell-main")
(declare-function decknix--agent-buffer-session-id "ext:decknix-agent-shell-main")
(declare-function decknix--agent-tags-read "ext:decknix-agent-shell-main")
(declare-function decknix--agent-tags-write "ext:decknix-agent-shell-main")
(declare-function decknix--agent-current-conv-key "ext:decknix-agent-shell-main")
(declare-function decknix--agent-linked-prs "ext:decknix-agent-shell-main")
(declare-function decknix--agent-linked-items "ext:decknix-agent-shell-main")
(declare-function decknix--agent-tags-conversations "ext:decknix-agent-shell-main")
(declare-function decknix--git-remote-url "decknix-agent-vcs")
(declare-function decknix-agent-link-pr "ext:decknix-agent-shell-main")
(declare-function decknix-agent-link-repo "ext:decknix-agent-shell-main")
(declare-function decknix-agent-unlink-pr "ext:decknix-agent-shell-main")
(declare-function decknix-agent-review "ext:decknix-agent-shell-main")
(declare-function decknix--agent-quickaction-start "ext:decknix-agent-shell-main"
                  (name tags workspace command &optional model provider-id mode
                        background review-prs additional-roots))
(declare-function decknix--agent-review-get-params
                  "decknix-agent-shell-main-link" (url))
(declare-function decknix--agent-conversation-set-hidden "ext:decknix-agent-shell-main")
(declare-function decknix--agent-conversation-key-for-session "decknix-agent-conv-resolve")
(declare-function decknix--agent-tags-resolve
                  "decknix-agent-tags-read" (conv-key session-id))
(declare-function decknix--agent-tags-for-conv-key "ext:decknix-agent-shell-main")
(declare-function decknix--agent-find-live-buffer-for-conv-key "ext:decknix-agent-shell-main")
(declare-function decknix-agent-turn-facts "decknix-agent-turn-signals" (&optional buffer))
(declare-function decknix--agent-plan-label "decknix-agent-turn-signals" (progress))
(declare-function decknix--agent-stop-reason-signals "decknix-agent-turn-signals" (stop-reason))
(declare-function decknix--agent-workspace-for-conv-key "ext:decknix-agent-shell-main")
(declare-function decknix--agent-session-display-name "ext:decknix-agent-shell-main")
(declare-function decknix--agent-session-group-by-conversation "ext:decknix-agent-shell-main")
(declare-function decknix--agent-session-list "decknix-agent-session-cache")
(declare-function decknix--agent-session-list-if-warm "decknix-agent-session-cache")
(declare-function decknix--agent-session-refresh-async "decknix-agent-session-cache")
(declare-function decknix--agent-unsorted-table "ext:decknix-agent-shell-main")
;; More bulk hub module symbols.
(declare-function decknix--hub-item-visible-p "ext:decknix-agent-shell-hub")
(declare-function decknix--hub-ci-visible-p "decknix-hub-ci-filter")
(declare-function decknix--hub-ci-filter-summary "decknix-hub-ci-filter")
(declare-function decknix--hub-sort-requests "decknix-hub-attention-filter")
(declare-function decknix--hub-request-activity-time "decknix-hub-attention-filter")
(declare-function decknix--hub-requests-attention-visible-p "decknix-hub-attention-filter")
(declare-function decknix--hub-requests-reviewed-visible-p "decknix-hub-attention-filter")
(declare-function decknix--hub-requests-conflict-visible-p "decknix-hub-attention-filter")
(declare-function decknix--hub-toggle-requests-hide-conflict "decknix-hub-attention-filter")
(declare-function decknix-review-board-review-url "decknix-review-board" (input))
(declare-function decknix--hub-requests-draft-visible-p "decknix-hub-attention-filter")
(declare-function decknix--hub-toggle-requests-hide-draft "decknix-hub-attention-filter")
(declare-function decknix--hub-wip-attention-visible-p "decknix-hub-attention-filter")
(declare-function decknix--hub-request-has-live-session-p "ext:decknix-agent-shell-hub")
(declare-function decknix--hub-request-tint-active "ext:decknix-agent-shell-hub")
(declare-function decknix--hub-pr-badge "ext:decknix-agent-shell-hub")
(declare-function decknix--hub-format-age "decknix-hub-icons")
(declare-function decknix--hub-review-icon "decknix-hub-icons")
(declare-function decknix--hub-wip-review-icon "decknix-hub-icons")
(declare-function decknix--hub-wip-reply-icon "decknix-hub-icons")
(declare-function decknix--hub-icon "decknix-hub-ci")
(declare-function decknix--hub-ci-icon "decknix-hub-ci")
(declare-function decknix--hub-ci-classify "decknix-hub-ci")
(declare-function decknix--hub-request-ready-p "decknix-hub-ready-filter")
(declare-function decknix--hub-review-ready-requests "decknix-hub-ready-filter")
(declare-function decknix--hub-review-entries "decknix-hub-ready-filter")
(declare-function decknix--hub-mention-visible-p "decknix-hub-mention-bot")
(declare-function decknix--hub-mention-filter-label "decknix-hub-mention-bot")
(declare-function decknix--hub-mention-filter-normalize "decknix-hub-mention-bot")
(declare-function decknix--hub-bot-visible-p "decknix-hub-mention-bot")
(declare-function decknix--hub-show-bots-label "decknix-hub-mention-bot")
(declare-function decknix--hub-show-bots-normalize "decknix-hub-mention-bot")
(declare-function decknix--hub-cycle-bot-filter "ext:decknix-agent-shell-hub")
(declare-function decknix--hub-age-visible-p "decknix-hub-age-presets")
(declare-function decknix--hub-worktree-canonical-repo "decknix-hub-worktree-parse")
(declare-function decknix-hub-worktree-list "ext:decknix-agent-shell-main")
(declare-function decknix-hub-worktree-find "ext:decknix-agent-shell-main")
(declare-function decknix-hub-worktree-primary "ext:decknix-agent-shell-main")
;; #165 review worktrees (pure layer in review-worktree/).
(declare-function decknix--review-worktree-plan
                  "decknix-agent-review-worktree" (primary number &optional exists-fn))
(declare-function decknix--review-worktree-fetch-args
                  "decknix-agent-review-worktree" (number))
(declare-function decknix--review-worktree-add-args
                  "decknix-agent-review-worktree" (path))
(declare-function decknix--review-worktree-checkout-args
                  "decknix-agent-review-worktree" ())
(declare-function decknix-review-clone-resolve "decknix-review-clone" (owner repo))
(declare-function decknix-review-clone-ensure "decknix-review-clone"
                  (owner repo target callback &optional args))
(declare-function decknix-workspace-clone-args "decknix-workspace-orgs"
                  (owner &optional workspaces))
(declare-function decknix--review-launch-dirs
                  "decknix-agent-review-worktree" (workspace worktree))
;; Sidebar-toggles symbols (in decknix-sidebar-toggles).
(declare-function decknix-sidebar-toggle-keys "decknix-sidebar-toggles")
(declare-function decknix-sidebar-toggle-saved-sessions "decknix-sidebar-toggles")
(declare-function decknix-sidebar-toggle-sessions-hide-unknown "decknix-sidebar-toggles")
(declare-function decknix--sidebar-session-workspace-visible-p
                  "decknix-sidebar-toggles" (workspace))
(declare-function decknix-sidebar-toggle-sessions-hide-live "decknix-sidebar-toggles")
(declare-function decknix-sidebar-toggle-hide-request-linked-live "decknix-sidebar-toggles")
(declare-function decknix-sidebar-toggle-hidden "decknix-sidebar-toggles")
(declare-function decknix--live-sessions-snapshot-and-truncate "decknix-agent-live-sessions")
(declare-function decknix--live-sessions-dismissed-read "decknix-agent-live-sessions")
(declare-function decknix--live-sessions--write-file "decknix-agent-live-sessions")
(declare-function decknix--live-sessions--read-file "decknix-agent-live-sessions")
(declare-function decknix--live-sessions-filter-dismissed "decknix-agent-live-sessions")

(declare-function decknix-sidebar-cycle-sessions-age-filter "decknix-sidebar-toggles")
(declare-function decknix--sidebar-sessions-age-label "decknix-sidebar-toggles")
;; Worktree toggle commands + label helper (§3.6.12).
(declare-function decknix-sidebar-cycle-wt-age-filter "decknix-sidebar-toggles")
(declare-function decknix-sidebar-toggle-wt-hide-clean "decknix-sidebar-toggles")
(declare-function decknix-sidebar-toggle-wt-live-only "decknix-sidebar-toggles")
(declare-function decknix-sidebar-toggle-wt-hide-merged "decknix-sidebar-toggles")
(declare-function decknix-sidebar-toggle-wt-hide-placeholders "decknix-sidebar-toggles")
(declare-function decknix-sidebar-toggle-wt-group-by-repo "decknix-sidebar-toggles")
(declare-function decknix--sidebar-wt-age-label "decknix-sidebar-toggles")
;; Workspace upstream symbols + xwidget.
(declare-function agent-shell-workspace--tile "ext:agent-shell-workspace")
(declare-function agent-shell-workspace--untile "ext:agent-shell-workspace")
(declare-function agent-shell-workspace-sidebar-toggle-quick-switch "ext:agent-shell-workspace")
(declare-function agent-shell-workspace-sidebar-goto "ext:agent-shell-workspace")
(declare-function agent-shell-workspace-sidebar--buffer-at-point "ext:agent-shell-workspace")
(declare-function consult--read "ext:consult")
(declare-function xwidget-webkit-current-session "xwidget")
(declare-function xwidget-webkit-execute-script-rv "xwidget")

;; Forward defvars for heredoc-resident state.
(defvar decknix-agent-prefix-map)
(defvar decknix--sidebar-state-file)
(defvar decknix--sidebar-refresh-suspended)
(defvar decknix--sidebar-tile-count)
(defvar decknix--sidebar-show-progress)
(defvar decknix--sidebar-sessions-age-filter)
(defvar decknix--hub-org-visibility)
(defvar decknix--hub-show-bots)
(defvar decknix--hub-show-bots-cycle)
(defvar decknix--hub-mention-filter)
(defvar decknix--hub-mention-filter-cycle)
(defvar decknix--hub-requests-hide-needs-reply)
(defvar decknix--hub-requests-hide-bot-pending)
(defvar decknix--hub-requests-only-my-replies)
(defvar decknix--hub-requests-hide-i-replied-last)
(defvar decknix--hub-requests-hide-reviewed)
(defvar decknix--hub-requests-hide-conflict)
(defvar decknix--hub-requests-hide-draft)
(defvar decknix--hub-requests-sort-reverse)
;; Picker-scoped toggle state for `decknix-sidebar-nav-requests-consult'.
;; These variables are only ever `let'-bound by the picker entry point
;; and read back inside `decknix--hub-completing-read-with-mention-toggle'
;; via `symbol-value' / `set'.  They MUST be `defvar'd with an initialiser
;; here so the `let' establishes a dynamic binding under
;; `lexical-binding: t' — without it the symbol's value cell stays empty
;; and the helper raises "Symbol's value as variable is void".
(defvar decknix--req-mention-only nil)
(defvar decknix--req-ready-only nil)
(defvar decknix--hub-wip-hide-needs-reply)
(defvar decknix--hub-wip-hide-bot-pending)
(defvar decknix--hub-wip-only-my-replies)
(defvar decknix--hub-wip-hide-linked)
(defvar decknix--hub-wip-hide-terminal)
(defvar decknix--hub-expand-prs)
(defvar decknix--hub-symbol-style)
(defvar decknix--hub-repo-name-cap)
(defvar decknix--hub-deploys)
(defvar decknix--hub-show-deploys)
(defvar decknix--hub-wip)
(defvar decknix--hub-reviews)
(defvar decknix-hub-eager-clone-probe)
(defvar decknix--sidebar-previous-sessions)
(defvar decknix-agent-session-history-count)
(declare-function decknix--sidebar-previous-dedupe "decknix-sidebar-previous")
(declare-function decknix--sidebar-previous-display-name "decknix-sidebar-previous")
(declare-function decknix--sidebar-previous-history-record
                  "decknix-sidebar-previous" (sessions))
(defvar decknix--sidebar-previous-history)
;; Eager live-sessions persistence layer (own carved package).  The
;; bulk wires the lifecycle hooks (record / forget) and the startup
;; snapshot; the pure read/write/dedupe lives in the package itself.
(declare-function decknix--live-sessions-record
                  "decknix-agent-live-sessions" (entry))
(declare-function decknix--live-sessions-forget
                  "decknix-agent-live-sessions" (conv-key sid))
(declare-function decknix--live-sessions-snapshot-and-truncate
                  "decknix-agent-live-sessions" ())
(declare-function decknix--live-sessions-dismiss
                  "decknix-agent-live-sessions" (key))
(declare-function decknix--live-sessions-dismissed-read
                  "decknix-agent-live-sessions" ())
(declare-function decknix--live-sessions-filter-dismissed
                  "decknix-agent-live-sessions" (entries dismissed))
(declare-function decknix--live-sessions-entry-key
                  "decknix-agent-live-sessions" (entry))
(declare-function decknix--live-sessions-write
                  "decknix-agent-live-sessions" (entries))

;; Buffer-locals from main-bulk
(defvar decknix--agent-provider-id)
(declare-function decknix-agent-provider-glyph
                  "decknix-agent-provider" (id))
(declare-function decknix-agent-net-error-display-face
                  "decknix-agent-net-error" (status fallback))
(declare-function decknix--agent-buffer-session-id
                  "decknix-agent-buffer-lookup" (&optional buf))
(declare-function decknix--agent-session-subagents
                  "decknix-agent-session-history" (session-id &optional provider-id))
(declare-function decknix--agent-subagent-state
                  "decknix-agent-subagent-state"
                  (subagent now &optional parent-live-p))

(defvar decknix--sidebar-show-keys)
(defvar agent-shell-workspace-sidebar-buffer-name)
(declare-function decknix--agent-session-resume "ext:decknix-agent-shell-main")
(declare-function decknix--agent-latest-session-id-for-conv-key "decknix-agent-conv-resolve")
(declare-function decknix--hub-render-session-prs "ext:decknix-agent-shell-hub")
(declare-function decknix--hub-session-attention-icons "ext:decknix-agent-shell-hub")
(declare-function decknix--hub-get-display-mode "ext:decknix-agent-shell-hub" (section))
(defvar agent-shell-display-action)
(defvar agent-shell-workspace-sidebar-width)
(defvar decknix--sidebar-display-mode)



;; -- xwidget-webkit URL opener --
;; Opens URLs in xwidget-webkit (in-Emacs browser) when available,
;; falling back to the system browser.  Used for hub items (PRs, etc.).

(defvar decknix--use-xwidget-webkit t
  "When non-nil, open hub URLs in xwidget-webkit instead of external browser.
Set to nil to always use the system browser.")

(defvar decknix--webkit-shared-buffer nil
  "Buffer holding the shared xwidget-webkit session, or nil.
`decknix--open-url' reuses this buffer so consecutive opens land
in one WebKit window rather than spawning a buffer per URL.
Pass NEW-SESSION non-nil (e.g., a prefix arg) to force a fresh
session.")

(defun decknix--open-url (url &optional new-session)
  "Open URL in xwidget-webkit or external browser based on preference.
With NEW-SESSION non-nil, force a new WebKit buffer rather than
reusing `decknix--webkit-shared-buffer'."
  (if (and decknix--use-xwidget-webkit
           (fboundp 'xwidget-webkit-browse-url))
      (let ((reuse (and (not new-session)
                        decknix--webkit-shared-buffer
                        (buffer-live-p decknix--webkit-shared-buffer))))
        (if reuse
            ;; Drive the existing session to the new URL and surface it.
            (with-current-buffer decknix--webkit-shared-buffer
              (xwidget-webkit-browse-url url)
              (display-buffer (current-buffer)))
          ;; Spawn a fresh session and remember it for next time.
          (xwidget-webkit-browse-url url t)
          (setq decknix--webkit-shared-buffer
                (or (get-buffer "*xwidget-webkit*")
                    (seq-find
                     (lambda (b)
                       (string-match-p "\\*xwidget-webkit"
                                       (buffer-name b)))
                     (buffer-list)))))
        ;; If in the Agents tab, focus the webkit buffer in the main
        ;; (non-side) window so the sidebar keeps its row selection.
        (when (and (fboundp 'agent-shell-workspace--in-agents-tab-p)
                   (agent-shell-workspace--in-agents-tab-p))
          (let ((target nil))
            (walk-windows
             (lambda (win)
               (when (and (not target)
                          (not (window-parameter win 'window-side)))
                 (setq target win)))
             nil nil)
            (when target
              (select-window target)))))
    (browse-url url)))

;; -- xwidget-webkit: helper commands --
;; Top-level defuns so they're discoverable via M-x and apropos.
;; Each operates on the current xwidget-webkit session.

(defun decknix--webkit-copy-url ()
  "Copy the current xwidget-webkit URL to the kill ring."
  (interactive)
  (let ((url (xwidget-webkit-uri (xwidget-webkit-current-session))))
    (kill-new url)
    (message "Copied URL: %s" url)))

(defun decknix--webkit-copy-as-markdown ()
  "Copy the current page as a markdown link `[title](url)`.
Useful for pasting into PR review notes or follow-up stashes."
  (interactive)
  (let* ((session (xwidget-webkit-current-session))
         (url (xwidget-webkit-uri session))
         (raw (ignore-errors
                (xwidget-webkit-execute-script-rv
                 session "document.title")))
         (title (if (and (stringp raw) (not (string-empty-p raw)))
                    raw url))
         (md (format "[%s](%s)" title url)))
    (kill-new md)
    (message "Copied: %s" md)))

(defun decknix--webkit-open-external ()
  "Open the current xwidget-webkit URL in the system browser."
  (interactive)
  (let ((url (xwidget-webkit-uri (xwidget-webkit-current-session))))
    (browse-url url)
    (message "Opened in browser: %s" url)))

(defun decknix--webkit-switch-to-eww ()
  "Open the current xwidget-webkit URL in EWW.
EWW renders the page into a real Emacs buffer so consult-line,
embark, region kill, occur and other buffer-oriented commands all
work natively — useful for read-mode browsing."
  (interactive)
  (let ((url (xwidget-webkit-uri (xwidget-webkit-current-session))))
    (eww url)))

(defun decknix--webkit-focus-input ()
  "Focus the first visible text input or textarea on the current page."
  (interactive)
  (xwidget-webkit-execute-script
   (xwidget-webkit-current-session)
   "(function(){var sel='input:not([type=hidden]):not([type=submit]):not([type=button]),textarea';var els=Array.from(document.querySelectorAll(sel)).filter(function(e){return e.offsetParent!==null;});if(els[0]){els[0].focus();els[0].scrollIntoView({block:'center'});}})()"))

(defun decknix--webkit-next-focusable ()
  "Move focus to the next link, button, or input on the current page."
  (interactive)
  (xwidget-webkit-execute-script
   (xwidget-webkit-current-session)
   "(function(){var sel='a[href],button,input:not([type=hidden]),textarea,select';var els=Array.from(document.querySelectorAll(sel)).filter(function(e){return e.offsetParent!==null;});if(els.length===0)return;var i=els.indexOf(document.activeElement);var next=els[(i+1)%els.length];if(next){next.focus();next.scrollIntoView({block:'center'});}})()"))

(defun decknix--webkit-prev-focusable ()
  "Move focus to the previous link, button, or input on the current page."
  (interactive)
  (xwidget-webkit-execute-script
   (xwidget-webkit-current-session)
   "(function(){var sel='a[href],button,input:not([type=hidden]),textarea,select';var els=Array.from(document.querySelectorAll(sel)).filter(function(e){return e.offsetParent!==null;});if(els.length===0)return;var i=els.indexOf(document.activeElement);var prev=els[(i-1+els.length)%els.length];if(prev){prev.focus();prev.scrollIntoView({block:'center'});}})()"))

;; -- xwidget-webkit: consult-line over page innerText --
;; Bridges Emacs's `consult--read' UI to the WebKit DOM so in-page
;; search feels like consult-line in any other buffer (vertical
;; candidate list, live preview, narrowing) instead of the single-
;; line JS-bridged isearch shim.
;;
;; The two JS-bridge primitives (`decknix--webkit-page-text',
;; `decknix--webkit-find-in-page') and the shared search history
;; defvar (`decknix--webkit-search-history') live in
;; `agent-shell/webkit/decknix-webkit-page.el', packaged as
;; `decknix-webkit-page-el'.  The interactive `consult-line'
;; command stays here because it wires the consult UI and is
;; keymap-bound to the WebKit major-mode in the heredoc.
(declare-function decknix--webkit-page-text    "decknix-webkit-page")
(declare-function decknix--webkit-find-in-page "decknix-webkit-page" (needle))
(defvar decknix--webkit-search-history)

(defun decknix-webkit-consult-line ()
  "Find a line on the current xwidget-webkit page using `consult--read'.
Pulls the page's `innerText', splits into lines, and offers them
as a vertical candidate list with live preview \u2014 selecting a line
scrolls the WebKit view to it via `window.find' and highlights it
natively in the page.

Each line is annotated with its line number so duplicate lines
remain distinguishable in the completion UI; live-preview during
candidate movement uses the line text as the search needle."
  (interactive)
  (unless (derived-mode-p 'xwidget-webkit-mode)
    (user-error "Not in an xwidget-webkit buffer"))
  (unless (require 'consult nil t)
    (user-error "consult is not available"))
  (let* ((text (decknix--webkit-page-text))
         (raw-lines (and text (split-string text "\n" t)))
         (counter 0)
         (candidates
          (delq nil
                (mapcar
                 (lambda (raw)
                   (cl-incf counter)
                   (let ((trimmed (string-trim raw)))
                     (when (>= (length trimmed) 2)
                       ;; Stash the trimmed line in a text property
                       ;; so the :state callback can fetch it
                       ;; directly without parsing the prefix.
                       (propertize
                        (format "%5d  %s" counter trimmed)
                        'decknix-webkit-line trimmed))))
                 raw-lines))))
    (cond
     ((null text)
      (user-error
       "Page has no text yet \u2014 wait for it to finish loading"))
     ((null candidates)
      (user-error "Page has no usable lines to search"))
     (t
      (consult--read
       candidates
       :prompt "Find on page: "
       :category 'decknix-webkit-line
       :require-match nil
       :sort nil
       :history 'decknix--webkit-search-history
       :state
       (lambda (action cand)
         (when (and (eq action 'preview)
                    (stringp cand)
                    (not (string-empty-p cand)))
           (let ((line (or (get-text-property
                            0 'decknix-webkit-line cand)
                           cand)))
             (decknix--webkit-find-in-page line)))))))))

;; Sidebar width cycling (PR B.35) — moved out of this file into
;; agent-shell/sidebar/decknix-sidebar-width.el, packaged as
;; `decknix-sidebar-width-el'.  Owns the cycle state defvar
;; (`decknix--sidebar-width-state') and the two commands that
;; mutate it (`decknix--sidebar-apply-width' applied as advice on
;; the sidebar opener; `decknix-sidebar-cycle-width' bound to `W'
;; in the toggles transient).  Forward declarations here so the
;; transient suffix labels and the persistence read/write sites
;; (~5 references in this file) byte-compile clean.
(defvar decknix--sidebar-width-state)
(declare-function decknix--sidebar-apply-width "decknix-sidebar-width")
(declare-function decknix-sidebar-cycle-width "decknix-sidebar-width")

;; == Forward declarations for byte-compile hygiene ==
;;
;; Defvars and defuns below now live in extracted .el modules
;; (see the `let' block at the top: `decknix-progress-el',
;; `decknix-sidebar-toggles-el', `decknix-hub-age-presets-el',
;; `decknix-hub-teamcity-el', `decknix-hub-org-filter-el',
;; `decknix-hub-jira-tasks-el', `decknix-hub-ci-el',
;; `decknix-hub-mention-bot-el', `decknix-hub-worktree-parse-el',
;; `decknix-agent-url-parse-el', `decknix-hub-icons-el',
;; `decknix-hub-pr-lookup-el').
;; This heredoc references them inside transient suffix lambdas
;; (just below) and Requests / WIP / sessions render code (much
;; further down) at byte-compile time, before the `(require ...)'
;; calls execute, so without these declarations the compiler
;; emits "reference to free variable" / "function not known"
;; warnings on every read site.  A no-init `(defvar X)' is a
;; pure compiler hint — it does NOT bind a value, so module
;; load order remains the source of truth at runtime.  The
;; `declare-function' lines play the same role for symbols
;; whose function cell lives in an extracted module.
(defvar decknix--sidebar-show-progress)
(defvar decknix--sidebar-show-hidden)
(defvar decknix--sidebar-sessions-hide-live)
(defvar decknix--sidebar-sessions-hide-unknown)
(defvar decknix--hub-show-saved-sessions)
(defvar decknix--hub-age-filter)
(defvar decknix--hub-age-presets)
(defvar decknix--hub-org-visibility)
(defvar decknix--hub-mention-filter)
(defvar decknix--hub-mention-filter-cycle)
(defvar decknix--hub-show-bots)
(defvar decknix--hub-show-bots-cycle)
(defvar decknix--hub-bot-patterns)

;; Transient suffix descriptions that show live state
(transient-define-suffix decknix-sidebar-transient--quick-switch ()
  :key "S"
  :description
  (lambda ()
    (format "Quick-switch  %s"
            (propertize
             (if (and (boundp 'agent-shell-workspace-sidebar--quick-switch)
                      agent-shell-workspace-sidebar--quick-switch)
                 "[on]" "[off]")
             'face (if (and (boundp 'agent-shell-workspace-sidebar--quick-switch)
                            agent-shell-workspace-sidebar--quick-switch)
                       'success 'font-lock-comment-face))))
  (interactive)
  (call-interactively #'agent-shell-workspace-sidebar-toggle-quick-switch))

;; Sidebar tile-cycle helpers (PR B.29) -- moved out of this file
;; into agent-shell/sidebar/decknix-sidebar-tile.el, packaged as
;; `decknix-sidebar-tile-el'.  Owns the desired-count defvar, the
;; current-count reader, the one-shot apply helper, the interactive
;; cycle command, and the sidebar-refresh hook that re-tiles once
;; enough live buffers exist.
;;
;; The persistence layer (read/write `decknix--sidebar-tile-count'
;; into `decknix--sidebar-state-file') stays in this file as part
;; of the broader sidebar-state save/restore cluster.  Forward
;; declarations + the existing `defvar' at line 159 keep the
;; persistence and transient call sites in this file resolving
;; clean against the moved symbols.
(declare-function decknix--sidebar-tile-current-count
                  "decknix-sidebar-tile" ())
(declare-function decknix--sidebar-tile-apply
                  "decknix-sidebar-tile" (n))
(declare-function decknix-sidebar-tile-cycle
                  "decknix-sidebar-tile" ())
(declare-function decknix--sidebar-maybe-apply-tile-pref
                  "decknix-sidebar-tile" ())

(transient-define-suffix decknix-sidebar-transient--tile-cycle ()
  :key "t"
  :description
  (lambda ()
    ;; Mirror the footer's `tile' label.  Reads the buffer-local
    ;; `agent-shell-workspace--tiled' flag from the upstream
    ;; sidebar buffer (`*Agent Sidebar*') and shows the desired
    ;; cycle position so the toggle shape is visible at a glance.
    (let* ((n decknix--sidebar-tile-count)
           (active (> (decknix--sidebar-tile-current-count) 0))
           (label (cond ((= n 0) "[off]")
                        (active (format "[%d]" n))
                        (t (format "[%d pending]" n)))))
      (format "tile          %s"
              (propertize label
                          'face (if active 'success 'font-lock-comment-face)))))
  :transient t
  (interactive)
  (call-interactively #'decknix-sidebar-tile-cycle))

(transient-define-suffix decknix-sidebar-transient--live-view-mode ()
  "Cycle live-session view mode."
  :key "z"
  :description
  (lambda ()
    (format "view          %s"
            (propertize
             (format "[%s]" (symbol-name
                             (if (boundp 'decknix--sidebar-live-view-mode)
                                 decknix--sidebar-live-view-mode 'flat)))
             'face 'font-lock-constant-face)))
  :transient t
  (interactive)
  (decknix-sidebar-cycle-live-view-mode))

(transient-define-suffix decknix-sidebar-transient--session-group-mode ()
  "Cycle Live/Previous sub-header grouping."
  :key "G"
  :description
  (lambda ()
    (format "group         %s"
            (propertize
             (format "[%s]"
                     (decknix-sidebar-group-mode-label
                      (if (boundp 'decknix--sidebar-session-group-mode)
                          decknix--sidebar-session-group-mode 'off)))
             'face 'font-lock-constant-face)))
  :transient t
  (interactive)
  (decknix-sidebar-cycle-session-group-mode))

(transient-define-suffix decknix-sidebar-transient--wip-group-mode ()
  "Cycle WIP grouping mode."
  :key "g"
  :description
  (lambda ()
    (format "group         %s"
            (propertize
             (format "[%s]" (symbol-name
                             (if (boundp 'decknix--sidebar-wip-group-mode)
                                 decknix--sidebar-wip-group-mode 'repo)))
             'face 'font-lock-constant-face)))
  :transient t
  (interactive)
  (decknix-sidebar-toggle-wip-group-mode))

(transient-define-suffix decknix-sidebar-transient--pin-keys ()
  "Toggle pinning of keyboard shortcuts in the sidebar footer.
When on, the Navigate/Quick key listing is always shown at the bottom
of the sidebar.  When off, it is hidden to give content more height.
Accessible only via the `?' transient; no standalone key binding."
  :key "k"
  :transient t
  :description
  (lambda ()
    (format "pin shortcuts  %s"
            (propertize
             (format "[%s]" (if decknix--sidebar-show-keys "on" "off"))
             'face 'font-lock-constant-face)))
  (interactive)
  (decknix-sidebar-toggle-keys))

(transient-define-suffix decknix-sidebar-transient--show-toggles ()
  "Toggle Toggles visibility in footer."
  :key "f"
  :description "footer toggles"
  (interactive)
  (decknix-sidebar-toggle-toggles))

(transient-define-suffix decknix-sidebar-transient--sessions-display-mode ()
  :key "e"
  :description
  (lambda ()
    (format "display       %s"
            (propertize
             (format "[%s]" (symbol-name decknix--sidebar-sessions-display-mode))
             'face 'font-lock-constant-face)))
  (interactive)
  (decknix-sidebar-cycle-sessions-display-mode))

(transient-define-suffix decknix-sidebar-transient--requests-display-mode ()
  :key "d"
  :description
  (lambda ()
    (let ((mode decknix--sidebar-requests-display-mode))
      (format "Layout        %s"
              (propertize
               (format "[%s]" (if mode (symbol-name mode) "inherit"))
               'face 'font-lock-constant-face))))
  :transient t
  (interactive)
  (decknix-sidebar-cycle-requests-display-mode))

;; key "d" is reserved for Requests layout above; Live and WIP use
;; distinct keys ("i" and "j") so all three can coexist in the same
;; flat transient keymap without the last definition silently winning.

(transient-define-suffix decknix-sidebar-transient--wip-display-mode ()
  :key "j"
  :description
  (lambda ()
    (let ((mode decknix--sidebar-wip-display-mode))
      (format "Layout        %s"
              (propertize
               (format "[%s]" (if mode (symbol-name mode) "inherit"))
               'face 'font-lock-constant-face))))
  :transient t
  (interactive)
  (decknix-sidebar-cycle-wip-display-mode))

(transient-define-suffix decknix-sidebar-transient--live-display-mode ()
  :key "i"
  :description
  (lambda ()
    (let ((mode decknix--sidebar-live-display-mode))
      (format "Layout        %s"
              (propertize
               (format "[%s]" (if mode (symbol-name mode) "inherit"))
               'face 'font-lock-constant-face))))
  :transient t
  (interactive)
  (decknix-sidebar-cycle-live-display-mode))

(transient-define-suffix decknix-sidebar-transient--hidden-toggle ()
  :key "H"
  :description
  (lambda ()
    (format "Hidden        %s"
            (propertize
             (if decknix--sidebar-show-hidden "[shown]" "[hidden]")
             'face (if decknix--sidebar-show-hidden
                       'warning 'font-lock-comment-face))))
  (interactive)
  (call-interactively #'decknix-sidebar-toggle-hidden))

(transient-define-suffix decknix-sidebar-transient--sessions-age ()
  :key "a"
  :description
  (lambda ()
    (let ((label (decknix--sidebar-sessions-age-label)))
      (format "age           %s"
              (propertize
               (format "[%s]" label)
               'face (if (string= label "all")
                         'font-lock-comment-face
                       'font-lock-constant-face)))))
  :transient t
  (interactive)
  (call-interactively #'decknix-sidebar-cycle-sessions-age-filter))

(transient-define-suffix decknix-sidebar-transient--sessions-hide-live ()
  :key "V"
  :description
  (lambda ()
    (format "live-backed   %s"
            (propertize
             (if decknix--sidebar-sessions-hide-live "[hidden]" "[dim]")
             'face (if decknix--sidebar-sessions-hide-live
                       'font-lock-constant-face
                     'font-lock-comment-face))))
  :transient t
  (interactive)
  (call-interactively #'decknix-sidebar-toggle-sessions-hide-live))

(transient-define-suffix decknix-sidebar-transient--hide-request-linked-live ()
  :key "J"
  :description
  (lambda ()
    (format "request-linked %s"
            (propertize
             (if (bound-and-true-p decknix--sidebar-hide-request-linked-live)
                 "[hidden]" "[shown]")
             'face (if (bound-and-true-p decknix--sidebar-hide-request-linked-live)
                       'font-lock-constant-face
                     'font-lock-comment-face))))
  :transient t
  (interactive)
  (call-interactively #'decknix-sidebar-toggle-hide-request-linked-live))

(transient-define-suffix decknix-sidebar-transient--sessions-hide-unknown ()
  :key "U"
  :description
  (lambda ()
    (format "unknown-ws    %s"
            (propertize
             (if decknix--sidebar-sessions-hide-unknown "[hide]" "[show]")
             'face (if decknix--sidebar-sessions-hide-unknown
                       'font-lock-constant-face
                     'font-lock-comment-face))))
  :transient t
  (interactive)
  (call-interactively #'decknix-sidebar-toggle-sessions-hide-unknown))

(transient-define-suffix decknix-sidebar-transient--show-saved-sessions ()
  :key "h"
  :description
  (lambda ()
    (format "saved         %s"
            (propertize
             (if decknix--hub-show-saved-sessions "[show]" "[hide]")
             'face (if decknix--hub-show-saved-sessions
                       'font-lock-comment-face
                     'font-lock-constant-face))))
  :transient t
  (interactive)
  (call-interactively #'decknix-sidebar-toggle-saved-sessions))

(transient-define-suffix decknix-sidebar-transient--width ()
  :key "W"
  :description
  (lambda ()
    (format "Width         %s"
            (propertize
             (format "[%s]" (symbol-name decknix--sidebar-width-state))
             'face 'font-lock-constant-face)))
  (interactive)
  (call-interactively #'decknix-sidebar-cycle-width))

;; -- Focus toggle suffix (Global section) --
;; Cycles the focus-steal state (off -> attention -> both).  Lives in
;; the Global column because focus-stealing is a frame-level behaviour,
;; not scoped to any one sidebar section.

(transient-define-suffix decknix-sidebar-transient--focus ()
  :key "l"
  :description
  (lambda ()
    (format "focus         %s"
            (propertize
             (if (fboundp 'decknix-focus-footer-label)
                 (decknix-focus-footer-label) "[off]")
             'face (if (and (boundp 'decknix-focus-steal)
                            (not (eq decknix-focus-steal 'off)))
                       'font-lock-constant-face
                     'font-lock-comment-face))))
  :transient t
  (interactive)
  (call-interactively #'decknix-focus-cycle))

(transient-define-suffix decknix-sidebar-transient--view-mode ()
  "Cycle the sidebar view mode: standard -> support -> hybrid."
  :key "k"
  :description
  (lambda ()
    (format "view mode     %s"
            (propertize
             (format "[%s]" (symbol-name
                             (if (boundp 'decknix--sidebar-view-mode)
                                 decknix--sidebar-view-mode 'standard)))
             'face (if (and (boundp 'decknix--sidebar-view-mode)
                            (not (eq decknix--sidebar-view-mode 'standard)))
                       'font-lock-constant-face
                     'font-lock-comment-face))))
  :transient t
  (interactive)
  (decknix-sidebar-cycle-view-mode))

;; -- Worktrees toggle suffixes (§3.6.12) --
;; Ordered alphabetically by display label to match the sidebar footer.

(transient-define-suffix decknix-sidebar-transient--wt-age-filter ()
  :key "a"
  :description
  (lambda ()
    (let ((label (if (fboundp 'decknix--sidebar-wt-age-label)
                     (decknix--sidebar-wt-age-label)
                   "all")))
      (format "age           %s"
              (propertize
               (format "[%s]" label)
               'face (if (string= label "all")
                         'font-lock-comment-face
                       'font-lock-constant-face)))))
  :transient t
  (interactive)
  (call-interactively #'decknix-sidebar-cycle-wt-age-filter))

(transient-define-suffix decknix-sidebar-transient--wt-hide-clean ()
  :key "f"
  :description
  (lambda ()
    (format "dirty-only    %s"
            (propertize
             (if (and (boundp 'decknix--sidebar-wt-hide-clean)
                      decknix--sidebar-wt-hide-clean)
                 "[on]" "[off]")
             'face (if (and (boundp 'decknix--sidebar-wt-hide-clean)
                            decknix--sidebar-wt-hide-clean)
                       'font-lock-constant-face
                     'font-lock-comment-face))))
  :transient t
  (interactive)
  (call-interactively #'decknix-sidebar-toggle-wt-hide-clean))

(transient-define-suffix decknix-sidebar-transient--wt-live-only ()
  :key "l"
  :description
  (lambda ()
    (format "live-only     %s"
            (propertize
             (if (and (boundp 'decknix--sidebar-wt-live-only)
                      decknix--sidebar-wt-live-only)
                 "[on]" "[off]")
             'face (if (and (boundp 'decknix--sidebar-wt-live-only)
                            decknix--sidebar-wt-live-only)
                       'font-lock-constant-face
                     'font-lock-comment-face))))
  :transient t
  (interactive)
  (call-interactively #'decknix-sidebar-toggle-wt-live-only))

(transient-define-suffix decknix-sidebar-transient--wt-hide-merged ()
  :key "o"
  :description
  (lambda ()
    (format "merged        %s"
            (propertize
             (if (and (boundp 'decknix--sidebar-wt-hide-merged)
                      decknix--sidebar-wt-hide-merged)
                 "[hide]" "[show]")
             'face (if (and (boundp 'decknix--sidebar-wt-hide-merged)
                            decknix--sidebar-wt-hide-merged)
                       'font-lock-constant-face
                     'font-lock-comment-face))))
  :transient t
  (interactive)
  (call-interactively #'decknix-sidebar-toggle-wt-hide-merged))

(transient-define-suffix decknix-sidebar-transient--wt-hide-placeholders ()
  :key "p"
  :description
  (lambda ()
    (format "placeholders  %s"
            (propertize
             (if (and (boundp 'decknix--sidebar-wt-hide-placeholders)
                      decknix--sidebar-wt-hide-placeholders)
                 "[hide]" "[show]")
             'face (if (and (boundp 'decknix--sidebar-wt-hide-placeholders)
                            decknix--sidebar-wt-hide-placeholders)
                       'font-lock-constant-face
                     'font-lock-comment-face))))
  :transient t
  (interactive)
  (call-interactively #'decknix-sidebar-toggle-wt-hide-placeholders))

(transient-define-suffix decknix-sidebar-transient--wt-group-by-repo ()
  :key "r"
  :description
  (lambda ()
    (format "repo-grouped  %s"
            (propertize
             (if (and (boundp 'decknix--sidebar-wt-group-by-repo)
                      decknix--sidebar-wt-group-by-repo)
                 "[on]" "[off]")
             'face (if (and (boundp 'decknix--sidebar-wt-group-by-repo)
                            decknix--sidebar-wt-group-by-repo)
                       'font-lock-constant-face
                     'font-lock-comment-face))))
  :transient t
  (interactive)
  (call-interactively #'decknix-sidebar-toggle-wt-group-by-repo))

(defvar transient--suffixes)
(defvar transient-current-suffixes)
(declare-function transient-format-description "transient" (obj))

(defun decknix-sidebar-toggles-describe-key ()
  "Describe a toggle in the minibuffer: press this, then a toggle's key.
Looks the pressed key up among the active transient's suffixes and
echoes that suffix's description (its label plus current state) to the
echo area.  Bound to `?' in the sidebar Toggles transient and its
Worktrees sub-menu, and stays in the transient so you can keep probing
keys.  Press `C-g' to abort."
  (interactive)
  (let* ((k (ignore-errors
              (key-description
               (vector (read-key "Describe toggle — press its key: ")))))
         (obj (and k (cl-find-if
                      (lambda (o)
                        (and (cl-typep o 'transient-suffix)
                             (ignore-errors (equal (oref o key) k))))
                      (or transient--suffixes transient-current-suffixes))))
         (desc (and obj (ignore-errors
                          (string-trim
                           (substring-no-properties
                            (transient-format-description obj)))))))
    (message "%s"
             (cond ((and desc (not (string-empty-p desc)))
                    (format "%s  →  %s" k desc))
                   ((member k '(nil "C-g")) "Describe: cancelled")
                   (t (format "No toggle bound to %s" k))))))

(transient-define-suffix decknix-sidebar-transient--layout-enable ()
  :key "1"
  :description
  (lambda ()
    (format "layout        %s"
            (propertize (if (bound-and-true-p decknix-sidebar-layout-enable)
                            "[session-first]" "[previous]")
                        'face (if (bound-and-true-p decknix-sidebar-layout-enable)
                                  'font-lock-constant-face
                                'font-lock-comment-face))))
  :transient t
  (interactive)
  (call-interactively #'decknix-layout-toggle-enable))

(transient-define-suffix decknix-sidebar-transient--reviews-attention ()
  :key "2"
  :description
  (lambda ()
    (format "reviews       %s"
            (propertize
             (if (bound-and-true-p decknix-sidebar-layout-reviews-attention-only)
                 "[wanting me]" "[all]")
             'face (if (bound-and-true-p decknix-sidebar-layout-reviews-attention-only)
                       'font-lock-constant-face 'font-lock-comment-face))))
  :transient t
  (interactive)
  (call-interactively #'decknix-layout-toggle-attention-only))

(transient-define-suffix decknix-sidebar-transient--wip-reviews ()
  :key "0"
  :description
  (lambda ()
    (format "wip reviews   %s"
            (propertize
             (if (bound-and-true-p decknix-sidebar-layout-wip-show-reviews)
                 "[shown]" "[hidden]")
             'face (if (bound-and-true-p decknix-sidebar-layout-wip-show-reviews)
                       'font-lock-constant-face 'font-lock-comment-face))))
  :transient t
  (interactive)
  (call-interactively #'decknix-layout-toggle-wip-reviews))

(transient-define-suffix decknix-sidebar-transient--shipped-retention ()
  :key "Y"
  :description
  (lambda ()
    (format "shipped       %s"
            (propertize
             (format "[%s]" (if (fboundp 'decknix-ship-retention-label)
                                (decknix-ship-retention-label
                                 (bound-and-true-p decknix-sidebar-shipped-retention))
                              "?"))
             'face 'font-lock-constant-face)))
  :transient t
  (interactive)
  (call-interactively #'decknix-ship-set-retention))

(transient-define-suffix decknix-sidebar-transient--wip-items ()
  :key "3"
  :description
  (lambda ()
    (format "wip items     %s"
            (propertize
             (format "[%s]" (or (bound-and-true-p decknix-sidebar-layout-items-per-repo)
                                "all"))
             'face 'font-lock-constant-face)))
  :transient t
  (interactive)
  (call-interactively #'decknix-layout-cycle-items-per-repo))

(transient-define-suffix decknix-sidebar-transient--dormant-limit ()
  :key "4"
  :description
  (lambda ()
    (format "unattended    %s"
            (propertize
             (format "[%s]" (or (bound-and-true-p decknix-sidebar-layout-dormant-limit)
                                "all"))
             'face 'font-lock-constant-face)))
  :transient t
  (interactive)
  (call-interactively #'decknix-layout-cycle-dormant-limit))

(transient-define-suffix decknix-sidebar-transient--repos-behind ()
  :key "5"
  :description
  (lambda ()
    (format "repos behind  %s"
            (propertize (if (bound-and-true-p decknix-repo-sync-show-behind)
                            "[shown]" "[failures only]")
                        'face (if (bound-and-true-p decknix-repo-sync-show-behind)
                                  'font-lock-constant-face
                                'font-lock-comment-face))))
  :transient t
  (interactive)
  (call-interactively #'decknix-repo-sync-toggle-show-behind))

(transient-define-suffix decknix-sidebar-transient--wt-hide-stale ()
  :key "6"
  :description
  (lambda ()
    (format "stale wt      %s"
            (propertize (if (bound-and-true-p decknix-hub-wt-hide-stale)
                            "[hidden]" "[shown]")
                        'face (if (bound-and-true-p decknix-hub-wt-hide-stale)
                                  'font-lock-constant-face
                                'font-lock-comment-face))))
  :transient t
  (interactive)
  (call-interactively #'decknix-hub-wt-toggle-hide-stale))

(transient-define-suffix decknix-sidebar-transient--show-previous ()
  :key "7"
  :description
  (lambda ()
    (format "previous      %s"
            (propertize (if (bound-and-true-p decknix-sidebar-show-previous)
                            "[shown]" "[hidden]")
                        'face (if (bound-and-true-p decknix-sidebar-show-previous)
                                  'font-lock-constant-face
                                'font-lock-comment-face))))
  :transient t
  (interactive)
  (call-interactively #'decknix-sidebar-toggle-previous))

(transient-define-suffix decknix-sidebar-transient--previous-auto-review ()
  :key "8"
  :description
  (lambda ()
    (format "prev reviews  %s"
            (propertize
             (if (bound-and-true-p decknix-sidebar-previous-hide-auto-review)
                 "[hidden]" "[shown]")
             'face (if (bound-and-true-p decknix-sidebar-previous-hide-auto-review)
                       'font-lock-comment-face 'font-lock-constant-face))))
  :transient t
  (interactive)
  (call-interactively #'decknix-sidebar-toggle-previous-auto-review))

(transient-define-suffix decknix-sidebar-transient--resume-history ()
  :key "9"
  :description
  (lambda ()
    (format "resume hist   %s"
            (propertize
             (let ((n (bound-and-true-p decknix-agent-session-history-count)))
               (if (or (null n) (<= n 0)) "[none]" (format "[%d]" n)))
             'face (let ((n (bound-and-true-p decknix-agent-session-history-count)))
                     (if (or (null n) (<= n 0))
                         'font-lock-comment-face 'font-lock-constant-face)))))
  :transient t
  (interactive)
  (call-interactively #'decknix-agent-session-history-cycle-count))

(defvar decknix-agent-net-resume-enabled)
(declare-function decknix-agent-net-resume-toggle "decknix-agent-net-resume" ())

(transient-define-suffix decknix-sidebar-transient--net-resume ()
  :key "Z"
  :description
  (lambda ()
    (let ((on (bound-and-true-p decknix-agent-net-resume-enabled)))
      (format "net resume    %s"
              (propertize (if on "[on]" "[off]")
                          'face (if on 'font-lock-constant-face
                                  'font-lock-comment-face)))))
  :transient t
  (interactive)
  (if (fboundp 'decknix-agent-net-resume-toggle)
      (call-interactively #'decknix-agent-net-resume-toggle)
    (message "Auto-resume after network loss is not loaded")))

(transient-define-prefix decknix-sidebar-transient--worktrees ()
  "Worktree toggles (nested sub-menu)."
  [:description "Worktree Toggles"
   ["Filter"
    (decknix-sidebar-transient--wt-age-filter)         ;; age (a)
    (decknix-sidebar-transient--wt-hide-clean)         ;; dirty-only (f)
    (decknix-sidebar-transient--wt-live-only)          ;; live-only (l)
    (decknix-sidebar-transient--wt-hide-merged)]       ;; merged (o)
   ["Display"
    (decknix-sidebar-transient--wt-hide-placeholders)  ;; placeholders (p)
    (decknix-sidebar-transient--wt-group-by-repo)]]    ;; repo-grouped (r)
  ["" ("?" "describe key" decknix-sidebar-toggles-describe-key :transient t)
      ("q" "Quit" transient-quit-all)])

(transient-define-prefix decknix-sidebar-toggles-transient ()
  "Sidebar toggles grouped by section.
Suffixes within each section are ordered alphabetically by their
display label (case-insensitive) to match the sidebar footer,
which advertises toggles by label only (no keys).

Sections are laid out as rows of columns so the popup stays compact
instead of stretching into a single tall column.  Row 1: Global /
Shared / Requests / Live.  Row 2: WIP / Sessions / Worktrees.

The Live and WIP columns appear only when `decknix-sidebar-layout-enable'
is nil.  Under the session-first layout both of those renders are
skipped, so every switch in them would change nothing -- and a toggle
that does nothing is worse than a missing one, because it gets tried and
then teaches distrust of the whole panel.  The four toggles from those
columns that ARE read elsewhere (attention style, progress, symbols,
pipeline) moved to Shared rather than disappearing with them."
  :transient-suffix 'transient--do-stay
  [["Global"
    (decknix-sidebar-transient--focus)            ;; focus (l)
    (decknix-sidebar-transient--view-mode)        ;; view mode (k)
    (decknix-sidebar-transient--show-toggles)     ;; footer toggles (f)
    (decknix-sidebar-transient--hub-display-mode) ;; Layout (D)
    (decknix-sidebar-transient--org-filter)       ;; Org filter (O)
    (decknix-sidebar-transient--width)]           ;; Width (W)
   ;; These four are read outside the Requests/Live renders (progress
   ;; sidebar, hub icons, teamcity), so they survive the layout gating below
   ;; rather than disappearing with the column they used to sit in.
   ["Shared"
    (decknix-sidebar-transient--attention-style)  ;; attention (v)
    (decknix-sidebar-transient--show-progress)    ;; progress (p)
    (decknix-sidebar-transient--symbol-style)     ;; symbols (y)
    (decknix-sidebar-transient--deploy-indicator) ;; pipeline (P)
    ;; Sub-agents render under WIP sessions now, not in Live, so this
    ;; toggle has to be reachable with the layout on.  Of 110 sub-agents
    ;; measured across three sessions, 108 were `done' -- the toggle is the
    ;; difference between 2 rows and 110.
    (decknix-sidebar-transient--finished-subagents) ;; sub-agents (K)
    (decknix-sidebar-transient--layout-enable)    ;; layout (1)
    (decknix-sidebar-transient--reviews-attention);; reviews (2)
    (decknix-sidebar-transient--wip-items)        ;; wip items (3)
    (decknix-sidebar-transient--wip-reviews)      ;; wip reviews (0)
    (decknix-sidebar-transient--shipped-retention) ;; shipped (Y)
    (decknix-sidebar-transient--dormant-limit)    ;; dormant (4)
    (decknix-sidebar-transient--repos-behind)     ;; repos behind (5)
    (decknix-sidebar-transient--wt-hide-stale)    ;; stale wt (6)
    (decknix-sidebar-transient--resume-history)   ;; resume hist (9)
    (decknix-sidebar-transient--net-resume)]      ;; net resume (Z)
   ["Requests"
    ;; Order matches the sidebar footer: alphabetical text labels
    ;; (age, bots, ci, layout, mention, reviewed, sort) then emoji-led
    ;; labels by code-point (↩, 💬, 🤖).
    (decknix-sidebar-transient--age-filter)       ;; age (F)
    (decknix-sidebar-transient--auto-review)      ;; auto-review (A)
    (decknix-sidebar-transient--bot-filter)       ;; bots (b)
    (decknix-sidebar-transient--ci-filter)        ;; ci (C)
    (decknix-sidebar-transient--requests-display-mode) ;; Layout (d)
    (decknix-sidebar-transient--mention-filter)   ;; mention (@)
    (decknix-sidebar-transient--req-not-mine)     ;; not mine (r)
    (decknix-sidebar-transient--req-reviewed)     ;; reviewed (R)
    (decknix-sidebar-transient--req-sort)         ;; sort (s)
    (decknix-sidebar-transient--req-my-replies)   ;; ↩ (M)
    (decknix-sidebar-transient--req-needs-reply)  ;; 💬 (c)
    (decknix-sidebar-transient--req-i-replied)    ;; ⏳ waiting on others (o)
    (decknix-sidebar-transient--req-bot-pending)  ;; 🤖 (B)
    (decknix-sidebar-transient--req-conflict)     ;; ⚠ conflict (X)
    (decknix-sidebar-transient--req-draft)]       ;; 📝 draft (x)
   ;; Hidden under the session-first layout: its render is skipped there, so
   ;; every switch in this column would change nothing.  A toggle that does
   ;; nothing is worse than a missing one -- it is tried, has no effect, and
   ;; teaches distrust of the whole panel.
   ["Live"
    :if-not (lambda () (bound-and-true-p decknix-sidebar-layout-enable))
    (decknix-sidebar-transient--live-display-mode) ;; Layout (d)
    (decknix-sidebar-transient--hidden-toggle)    ;; Hidden (H)
    (decknix-sidebar-transient--quick-switch)     ;; Quick-switch (S)
    (decknix-sidebar-transient--repo-name-cap)    ;; repo name (N)
    (decknix-sidebar-transient--expand-prs)       ;; session PRs (E)
    (decknix-sidebar-transient--tile-cycle)       ;; Tile cycle (t)
    (decknix-sidebar-transient--hide-request-linked-live) ;; request-linked (J)
    (decknix-sidebar-transient--session-group-mode) ;; group (G)
    (decknix-sidebar-transient--live-view-mode)]] ;; view (z)
  ;; Also gated: these filter the PR-centric WIP render, which the
  ;; session-first layout replaces with sessions-plus-nested-work.  Under it
  ;; WIP is governed by `wip items' and `dormant' in Shared instead.
  [["WIP"
    :if-not (lambda () (bound-and-true-p decknix-sidebar-layout-enable))
    (decknix-sidebar-transient--wip-bot-pending)  ;; bot review (u)
    (decknix-sidebar-transient--wip-needs-reply)  ;; comments (n)
    (decknix-sidebar-transient--wip-group-mode)   ;; group (g)
    (decknix-sidebar-transient--wip-hide-linked)  ;; hide linked (L)
    (decknix-sidebar-transient--wip-display-mode) ;; Layout (d)
    (decknix-sidebar-transient--wip-my-replies)   ;; replies (r)
    (decknix-sidebar-transient--wip-hide-terminal)] ;; stale (m)
   ["Sessions"
    ;; Alphabetical by display label (case-insensitive):
    ;; age, display, live-backed, saved, unknown-ws.
    (decknix-sidebar-transient--sessions-age)          ;; age (a)
    (decknix-sidebar-transient--sessions-display-mode) ;; display (d)
    (decknix-sidebar-transient--sessions-hide-live)    ;; live-backed (V)
    (decknix-sidebar-transient--show-saved-sessions)   ;; saved (h)
    (decknix-sidebar-transient--sessions-hide-unknown) ;; unknown-ws (U)
    (decknix-sidebar-transient--show-previous)         ;; previous (7)
    (decknix-sidebar-transient--previous-auto-review)] ;; prev reviews (8)
   ["Worktrees"
    ("w" "Worktrees..." decknix-sidebar-transient--worktrees)]]
  ["" ("?" "describe key" decknix-sidebar-toggles-describe-key)
      ("!" "Reset to defaults" decknix-sidebar-reset-toggles)
      ("q" "Done" transient-quit-all)])

(defun decknix-sidebar-refresh ()
  "Refresh the sidebar, first updating the worktree registry via `decknix wt refresh'.
Fires the CLI asynchronously; the sidebar redraws immediately (optimistic)
and again once the registry write completes."
  (interactive)
  (when (fboundp 'agent-shell-workspace-sidebar-refresh)
    (agent-shell-workspace-sidebar-refresh))
  (decknix--wt-cli-async
   (list "refresh")
   (lambda (_out)
     (when (fboundp 'agent-shell-workspace-sidebar-refresh)
       (agent-shell-workspace-sidebar-refresh)))))

(defun decknix-sidebar--support-views-p ()
  "Non-nil when an org package provides the on-support views."
  (and (fboundp 'decknix-support-dashboard)
       (fboundp 'decknix-support-workflow)))

(transient-define-prefix decknix-sidebar-transient ()
  "Sidebar actions and toggles — the `?' / `h' keybinding reference.

Every key shown here is bound in the live
`agent-shell-workspace-sidebar-mode-map' and does the same thing when
pressed directly in the sidebar, so this popup doubles as the complete
key reference.  Keep it faithful to that keymap: when a key is added to
the sidebar map, document it here too (the row-action menus `W'/`R'/`S',
`H' hygiene, `v' review, `D' layout and `P' restore used to be missing).

Note the two on-rotation Support tools live under the `z' prefix
(`z d' / `z w') precisely so the single keys `D' and `W' can mean what
they mean in the sidebar itself (cycle layout / worktree menu)."
  ["Navigate"
   ("j"   "Next needing you" decknix-layout-goto-next-attention)
   ("J"   "Go to it"      decknix-layout-jump-next-attention)
   ("i"   "What it asks"  decknix-layout-inspect)
   ("n"   "Next row"      decknix-layout-next-row)
   ("p"   "Previous row"  decknix-layout-prev-row)
   ("r"   "Requests"      decknix-sidebar-goto-requests)
   ("w"   "WIP"           decknix-sidebar-goto-wip)
   ("l"   "Live"          decknix-sidebar-goto-live)
   ("o"   "Previous (older)" decknix-sidebar-goto-previous)
   ("P"   "Restore previous" decknix--sidebar-restore-all-previous)
   ("s"   "Sessions…"     decknix-sidebar-sessions)]
  ["Quick"
   ;; Sorted alphabetically by description (case-insensitive).
   ("c"     "New session"        agent-shell-workspace-sidebar-new)
   ("RET"   "Open / goto"        agent-shell-workspace-sidebar-goto)
   ("M-RET" "Open primary / URL" decknix-sidebar-primary-action)
   (decknix-sidebar-transient--pin-keys)
   ("g"   "Refresh"       decknix-sidebar-refresh)
   ("K"   "Sub-agents: live / all" decknix-sidebar-toggle-finished-subagents)
   ("F"   "Focus on a board (F clears, C-u F switches)" decknix-board-focus)
   ("q"   "Quit sidebar"  quit-window)]
  ["On the current row"
   ;; Row-action menus + worktree verbs bound directly in the sidebar
   ;; keymap; surfaced here so they are discoverable from `?'.
   ("W" "Worktree menu…"  decknix-sidebar-open-worktree-menu)
   ("R" "Review menu…"    decknix-sidebar-open-review-menu)
   ("S" "Session menu…"   decknix-sidebar-open-session-menu)
   ("v" "Review at point" decknix-sidebar-review-at-point)
   ("N" "New session for this row" decknix-sidebar-launch-session)
   ("G" "Repo-sync action" decknix-repo-sync-row-action)
   ("H" "Worktree hygiene (cross-repo)" decknix-worktree-hygiene)
   ("D" "Cycle layout"    decknix-sidebar-toggle-hub-display-mode)]
  ["Layout"
   :if (lambda () (bound-and-true-p decknix-sidebar-layout-enable))
   ("TAB" "Expand / collapse" decknix-layout-toggle-expand)
   ("A"   "Reviews: wanted / all" decknix-layout-toggle-attention-only)]
  ["Actions (a …)"
   ("a r" "Restart"       agent-shell-workspace-sidebar-restart)
   ("a R" "Rename"        agent-shell-workspace-sidebar-rename)
   ("a k" "Discard (ends agent)" decknix-sidebar-discard-at-point)
   ("a K" "Kill process only" agent-shell-workspace-sidebar-kill)
   ("a d" "Delete killed" agent-shell-workspace-sidebar-delete-killed)
   ("a w" "Set workspace" decknix-sidebar-set-workspace)
   ("a h" "Hide"          decknix-sidebar-hide-conversation)
   ("a u" "Unhide"        decknix-sidebar-unhide-at-point)
   ("a M" "Merge conv"    decknix-sidebar-merge-conversation)
   ("a m" "Set mode"      agent-shell-workspace-sidebar-set-mode)
   ("a a" "Add tile"      agent-shell-workspace-tile-add)
   ("a x" "Remove tile"   agent-shell-workspace-tile-remove)
   ;; The difference people trip over: a closed buffer comes back.
   (:info "C-x k only detaches: the agent runs on and reattaches at restart")]
  ["Support (on-rotation, z …)"
   :if decknix-sidebar--support-views-p
   ("z d" "Dashboard (DoS + alerts)"    decknix-support-dashboard)
   ("z w" "Workflow (what to do, when)" decknix-support-workflow)]
  ["" ("T" "Toggles…"     decknix-sidebar-toggles-transient)
      ("L" "Glyph and colour legend" decknix-sidebar-legend)])

;; -- Enhanced sidebar render: live + saved sessions + key footer --
;; Override the upstream render to add saved sessions grouped by
;; workspace and a vertical key-help footer below the session lists.
(defvar decknix--sidebar-max-saved 8
  "Maximum number of recent saved conversations to show in sidebar.")

(defun decknix--live-buf-tags (buf)
  "Return the tag list for live buffer BUF, or nil.
Resolves via `decknix--agent-tags-for-buffer\', which falls back from a
divergent conv-key to the stable session id -- asking the conv-key alone
left 5de16692 showing no tags at all."
  (when (fboundp 'decknix--agent-tags-for-buffer)
    (decknix--agent-tags-for-buffer buf)))

(defun decknix--live-tags-intersection (tag-lists)
  "Return the intersection of all TAG-LISTS (lists of strings).
Returns nil if any list is nil/empty or the intersection is empty."
  (when (and tag-lists (cl-every #'identity tag-lists))
    (let ((result (car tag-lists)))
      (dolist (lst (cdr tag-lists) result)
        (setq result (seq-filter (lambda (tag) (member tag lst)) result))
        (unless result (cl-return nil))))))

(defun decknix--live-group-by-shared-tags (buffers)
  "Group BUFFERS by their maximal shared-tag subset.
Returns an alist of (GROUP-TAGS . BUFS) where GROUP-TAGS is a list of
strings (the full intersection shared by all BUFS in the group).
Sessions with no tags are placed under a nil key (rendered as Other)."
  ;; Greedy: sort by tag-count descending, then assign each buffer to the
  ;; existing group whose current key intersects most with this buffer's tags.
  ;; When no group fits, start a new group with this buffer's own tags.
  (let ((tagged   (seq-filter (lambda (b) (decknix--live-buf-tags b)) buffers))
        (untagged (seq-remove (lambda (b) (decknix--live-buf-tags b)) buffers))
        (groups   nil))           ; alist of (current-key-list . buf-list)
    (setq tagged (sort tagged
                        (lambda (a b)
                          (> (length (decknix--live-buf-tags a))
                             (length (decknix--live-buf-tags b))))))
    (dolist (buf tagged)
      (let* ((btags (decknix--live-buf-tags buf))
             ;; Score each existing group by the length of the intersection
             ;; that would result if we added this buffer.
             (best-group nil)
             (best-len   0))
        (dolist (grp groups)
          (let* ((cur-key  (car grp))
                 (new-key  (seq-filter (lambda (tag) (member tag btags)) cur-key))
                 (new-len  (length new-key)))
            (when (and (> new-len 0) (>= new-len best-len))
              (setq best-group grp
                    best-len   new-len))))
        (if best-group
            (let* ((new-key (seq-filter
                             (lambda (tag) (member tag btags)) (car best-group))))
              (setcar best-group new-key)
              (setcdr best-group (append (cdr best-group) (list buf))))
          ;; No matching group — start a new one.
          (push (list btags buf) groups))))
    ;; Append untagged as final group under nil key.
    (let ((result (nreverse groups)))
      (if untagged
          (append result (list (cons nil untagged)))
        result))))

(defun decknix--live-group-by-first-tag (buffers)
  "Group BUFFERS by their first tag (tree mode).
Returns an alist of (FIRST-TAG . BUFS).
Sessions with no tags are placed under nil (rendered as Other)."
  (let ((groups  (make-hash-table :test 'equal))
        (key-ord '()))
    (dolist (buf buffers)
      (let* ((tags  (decknix--live-buf-tags buf))
             (key   (car tags)))
        (unless (gethash key groups)
          (push key key-ord))
        (puthash key (append (gethash key groups) (list buf)) groups)))
    (mapcar (lambda (k) (cons k (gethash k groups)))
            (nreverse key-ord))))

(defun decknix--sidebar-group-live-buffers (buffers mode)
  "Group live BUFFERS for the sidebar under MODE (`workspace' or `repo').
Returns (LABEL . BUFFERS) groups; see `decknix-sidebar-group-items'."
  (decknix-sidebar-group-items
   buffers
   (lambda (buf)
     (pcase mode
       ('workspace
        (decknix-sidebar-group-workspace-label
         (with-current-buffer buf default-directory)))
       ('repo
        (decknix-sidebar-group-repo-label
         (with-current-buffer buf
           (let ((ck (bound-and-true-p decknix--agent-conv-key)))
             (and ck (fboundp 'decknix--agent-review-prs-for-conv-key)
                  (ignore-errors
                    (decknix--agent-review-prs-for-conv-key ck)))))))
       (_ nil)))))

(defun decknix--sidebar-render-live-sessions (line-num buffers selected tiled max-name-width)
  "Render the Live Sessions section. Returns updated LINE-NUM.
BUFFERS is the list of live agent-shell buffers.
SELECTED is the currently active buffer.
TILED is the list of buffers participating in tiling.
MAX-NAME-WIDTH is the cap for repo name display."
  (decknix--sidebar-render-section-header
   (format "Live (%d)" (length buffers))
   'live)
  (setq line-num (1+ line-num))
  (if (null buffers)
      (progn
        (insert (propertize "  (none)" 'face 'font-lock-comment-face) "\n")
        (setq line-num (1+ line-num)))
    (let ((view-mode (if (boundp 'decknix--sidebar-live-view-mode)
                         decknix--sidebar-live-view-mode 'flat))
          (group-mode (if (boundp 'decknix--sidebar-session-group-mode)
                          decknix--sidebar-session-group-mode 'off)))
      ;; Sub-header grouping (`G') takes precedence over the older
      ;; view-mode cycle: it is the one the Previous section shares, so
      ;; letting `z' override it would let the two sections file the same
      ;; session differently.
      (when (memq group-mode '(workspace repo))
        (setq view-mode 'decknix-grouped))
      (pcase view-mode
        ('decknix-grouped
         (dolist (group (decknix--sidebar-group-live-buffers buffers group-mode))
           (insert (propertize (format " %s (%d)" (car group) (length (cdr group)))
                               'face 'font-lock-doc-face)
                   "\n")
           (setq line-num (1+ line-num))
           (dolist (buf (cdr group))
             (setq line-num
                   (decknix--sidebar-render-live-buffer
                    line-num buf selected (memq buf tiled) max-name-width)))))
        ('flat
         (dolist (buf buffers)
           (setq line-num
                 (decknix--sidebar-render-live-buffer
                  line-num buf selected (memq buf tiled) max-name-width))))

        ((or 'workspace 'path)
         (let ((groups (make-hash-table :test 'equal))
               (ws-list '()))
           ;; Group buffers by workspace
           (dolist (buf buffers)
             (let* ((ws (with-current-buffer buf default-directory))
                    (ws-norm (directory-file-name (expand-file-name ws))))
               (unless (gethash ws-norm groups)
                 (push ws-norm ws-list))
               (puthash ws-norm (cons buf (gethash ws-norm groups)) groups)))
           ;; Render groups
           (dolist (ws (nreverse ws-list))
             (let* ((group-bufs (nreverse (gethash ws groups)))
                    (ws-label (if (eq view-mode 'path)
                                  (file-name-nondirectory ws)
                                (abbreviate-file-name ws))))
               (insert (propertize (format " %s" ws-label)
                                   'face 'font-lock-doc-face)
                       "\n")
               (setq line-num (1+ line-num))
               (dolist (buf group-bufs)
                 (setq line-num
                       (decknix--sidebar-render-live-buffer
                        line-num buf selected (memq buf tiled)
                        max-name-width (eq view-mode 'path))))))))

        ('tags
         ;; Group by full shared-tag subset.  Group header = common tags;
         ;; each row shows only the session's remaining (unique) tags.
         (let ((tag-groups (decknix--live-group-by-shared-tags buffers)))
           (dolist (grp tag-groups)
             (let* ((grp-tags (car grp))
                    (grp-bufs (cdr grp))
                    (header   (if grp-tags
                                  (mapconcat #'identity grp-tags "/")
                                "Other")))
               (insert (propertize (format " %s" header)
                                   'face 'font-lock-doc-face)
                       "\n")
               (setq line-num (1+ line-num))
               (dolist (buf grp-bufs)
                 (setq line-num
                       (decknix--sidebar-render-live-buffer
                        line-num buf selected (memq buf tiled)
                        max-name-width
                        ;; Suppress the group's tags from each row's label.
                        (or grp-tags t))))))))

        ('tree
         ;; Group by first tag.  Group header = first tag;
         ;; each row shows the remaining tags.
         (let ((first-groups (decknix--live-group-by-first-tag buffers)))
           (dolist (grp first-groups)
             (let* ((first-tag (car grp))
                    (grp-bufs  (cdr grp))
                    (header    (or first-tag "Other")))
               (insert (propertize (format " %s" header)
                                   'face 'font-lock-doc-face)
                       "\n")
               (setq line-num (1+ line-num))
               (dolist (buf grp-bufs)
                 (setq line-num
                       (decknix--sidebar-render-live-buffer
                        line-num buf selected (memq buf tiled)
                        max-name-width
                        ;; Suppress the first tag from each row's label.
                        (when first-tag (list first-tag)))))))))))
    line-num))

(defun decknix--sidebar-turn-badge (buf)
  "Return a turn-end badge for BUF: plan progress and/or an abnormal stop.

Surfaces the two facts `decknix-agent-turn-signals' captures that the
status string alone cannot carry:

  \"4/7\"  the agent's own plan, so a session that stopped with work
          outstanding is distinguishable from one that finished it;
  \"!\"    the last turn ended on something other than `end_turn'
          (truncated, refused, request-capped).  agent-shell renders
          those into a buffer fragment and nowhere else, so a turn that
          DIED looked exactly like one that completed.

Empty string when neither applies, so the row is unchanged for the
common case.  Soft-depends on the turn-signals package."
  (if (not (and (buffer-live-p buf) (fboundp 'decknix-agent-turn-facts)))
      ""
    (let* ((facts (decknix-agent-turn-facts buf))
           (plan (decknix--agent-plan-label (plist-get facts :plan)))
           (stop (plist-get facts :stop-reason))
           (abnormal (plist-get (decknix--agent-stop-reason-signals stop) :attention)))
      (concat
       (if plan (propertize (concat " " plan) 'face 'shadow
                            'help-echo "Agent plan: completed/total")
         "")
       (if abnormal (propertize " !" 'face 'warning
                                'help-echo (format "Last turn stopped: %s" stop))
         "")))))

(defun decknix--sidebar-render-live-buffer (line-num buf selected is-tiled max-name-width
                                            &optional strip-tags)
  "Render a single live buffer row. Returns updated LINE-NUM.
STRIP-TAGS, when non-nil, is either t (strip the tag matching the workspace
basename) or a list of tag strings to suppress from the displayed name."
  (let* ((agent-icon (agent-shell-workspace--agent-icon buf))
         (status (agent-shell-workspace--track-status
                  buf (agent-shell-workspace--buffer-status buf)))
         ;; Upstream's face table answers `default' for any status it does
         ;; not know, which would paint a session dead on the link (#162)
         ;; as ordinary text.  Route it through the net-error helper so
         ;; `netfail' gets the error face.
         (status-face (if (fboundp 'decknix-agent-net-error-display-face)
                          (decknix-agent-net-error-display-face
                           status (agent-shell-workspace--status-face status))
                        (agent-shell-workspace--status-face status)))
         ;; Provider glyph (A/C/P/?) identifies the AI backend per row.
         (provider-id (buffer-local-value 'decknix--agent-provider-id buf))
         ;; Compute conv-key first so we can derive the canonical name from tags.
         (buf-conv-key
          (with-current-buffer buf
            (decknix--agent-current-conv-key)))
         ;; Resolved by BUFFER, not by conv-key alone: a buffer can hold a
         ;; real but untagged key while its tags sit under a sibling entry
         ;; keyed by session id (5de16692), which rendered the row bare.
         (raw-tags (when (fboundp 'decknix--agent-tags-for-buffer)
                     (decknix--agent-tags-for-buffer buf)))
         (display-tags
          (cond
           ((and strip-tags (listp strip-tags))
            ;; Caller supplied an explicit suppress list (tags mode).
            (seq-remove (lambda (tg) (member tg strip-tags)) raw-tags))
           ((and strip-tags raw-tags)
            ;; Boolean t: strip the tag matching the workspace basename.
            (let* ((ws (with-current-buffer buf default-directory))
                   (ws-name (file-name-nondirectory (directory-file-name ws))))
              (seq-remove (lambda (tg) (equal tg ws-name)) raw-tags)))
           (t raw-tags)))
         (name
          (cond
           (display-tags
            ;; Tags available → join first 3 with "/" for a compact label.
            ;; Capping at 3 prevents verbose chains when sessions have many tags.
            (mapconcat #'identity (seq-take display-tags 3) "/"))
           (raw-tags
            ;; All tags were stripped (e.g. path mode where ws-name = only tag).
            (let* ((ws (with-current-buffer buf default-directory)))
              (file-name-nondirectory (directory-file-name ws))))
           (t
            ;; No tags at all → fall back to short-name, stripping provider
            ;; prefix ("Auggie Agent @ workspace" → "workspace").
            (let ((sn (agent-shell-workspace--short-name buf)))
              (if (string-match ".+ @ \\(.+\\)" sn)
                  (match-string 1 sn)
                sn)))))
         (tile-indicator (if is-tiled " ▫" ""))
         (display-face (if (string= status "finished") "cyan" status-face))
         (provider-glyph (if (and provider-id (fboundp 'decknix-agent-provider-glyph))
                             (or (decknix-agent-provider-glyph provider-id) "?")
                           "?"))
         (provider-glyph-str
          (propertize provider-glyph
                      'face (if (facep display-face)
                                display-face
                              `(:foreground ,display-face))))
         (logo-box (agent-shell-workspace--make-logo-box
                    agent-icon display-face))
         (name-box (agent-shell-workspace--make-name-box
                    name display-face max-name-width))
         (name-box-styled
          (cond
           ;; Turn died on the link (#162) — louder still than a permission
           ;; block: this one is not going to move again until it is reset,
           ;; and a dropped link strands several sessions at once.
           ((string= status "netfail")
            (propertize name-box 'face '(:background "#4a0f14")))
           ;; Blocked mid-turn on a permission dialog — the loudest.
           ((string= status "waiting")
            (propertize name-box 'face '(:background "#3a1515")))
           ;; Turn finished but ended on a question: still blocked on you,
           ;; just not blocking a request.  Distinct, quieter tint so the
           ;; two are not confusable at a glance.
           ((string= status "asking")
            (propertize name-box 'face '(:background "#3a2410")))
           (t name-box)))
         (turn-badge (decknix--sidebar-turn-badge buf))
         (selection-indicator (if (eq buf selected) ">" " "))
         (pr-badge (if buf-conv-key
                       (decknix--hub-pr-badge buf-conv-key)
                     ""))
         ;; Review-session staleness: has this session's PR been merged,
         ;; answered by someone else, or pushed to since?  Empty for any
         ;; session that is not a review.  Appended to `pr-badge' so it
         ;; rides the display modes that already show it.
         (pr-badge (if (and buf-conv-key
                            (fboundp 'decknix--hub-session-review-status-badge))
                       (concat pr-badge
                               (let ((b (decknix--hub-session-review-status-badge
                                         buf-conv-key)))
                                 (if (string-empty-p b) "" (concat " " b))))
                     pr-badge))
         (attention-icons
          (if buf-conv-key
              (decknix--hub-session-attention-icons buf-conv-key)
            ""))
         (progress-badge
          (if (and (boundp 'decknix--sidebar-show-progress)
                   decknix--sidebar-show-progress
                   buf-conv-key
                   (fboundp 'decknix-progress--sidebar-badge))
              (decknix-progress--sidebar-badge buf-conv-key)
            ""))
         ;; Live display mode: A (Full) → B (Scoped) → C (Label) → D (Minimal).
         ;; Inherits from `decknix--hub-display-mode' when per-section mode is nil.
         (live-mode (if (fboundp 'decknix--hub-get-display-mode)
                        (decknix--hub-get-display-mode 'live)
                      'A))
         (line (pcase live-mode
                 ('D  ;; Minimal: selector + name only — highest density
                  (concat selection-indicator " " name-box-styled))
                 ('C  ;; Label: status word (coloured) + name — no provider/logo
                  (let* ((status-label (propertize
                                        (format "%-10s" status)
                                        'face (if (facep display-face)
                                                  display-face
                                                `(:foreground ,display-face)))))
                    (concat selection-indicator " " status-label name-box-styled)))
                 ('B  ;; Scoped: provider + name + turn + pr-badge + attention (no logo/progress)
                  (concat selection-indicator " "
                          provider-glyph-str " "
                          name-box-styled tile-indicator turn-badge
                          pr-badge attention-icons))
                 (_   ;; A (Full): all elements — provider logo name tile turn badge attention progress
                  (concat selection-indicator " "
                          provider-glyph-str " "
                          logo-box name-box-styled tile-indicator turn-badge
                          pr-badge attention-icons progress-badge)))))
    (when (eq buf selected)
      (setq target-line line-num))
    (setq line (propertize line
                          'agent-shell-workspace-buffer buf))
    (insert line "\n")
    (setq line-num (1+ line-num))
    ;; Feature 3: Visual linking for sub-agents
    (let* ((sid (decknix--agent-buffer-session-id buf))
           (provider (buffer-local-value 'decknix--agent-provider-id buf)))
      (when (and sid provider)
        (setq line-num (decknix--sidebar-render-subagents line-num sid provider))))
    ;; Expanded PR lines
    (when (and (boundp 'decknix--hub-expand-prs)
               decknix--hub-expand-prs
               buf-conv-key
               (fboundp 'decknix--hub-render-session-prs))
      (setq line-num
            (+ line-num
               (decknix--hub-render-session-prs
                buf-conv-key decknix--hub-expand-prs))))
    line-num))
;; Forward declarations keep the rest of this file's byte-compile
;; clean.  All four are pure formatters that `insert' into the

;; Owned by `decknix-sidebar-layout', which this package does not require:
;; the legacy Live renderer below must honour it with the layout off too.
(defvar decknix-sidebar-show-finished-subagents)
;; Owned by `decknix-board-focus', which this package does not require.
(defvar decknix-board-focus-name)
(declare-function decknix-board-focus "decknix-board-focus" (&optional choose))

(defun decknix-sidebar-toggle-finished-subagents ()
  "Toggle listing done and stopped sub-agents in the sidebar.
Flips `decknix-sidebar-show-finished-subagents', off by default."
  (interactive)
  (setq decknix-sidebar-show-finished-subagents
        (not (bound-and-true-p decknix-sidebar-show-finished-subagents)))
  (when (fboundp 'agent-shell-workspace-sidebar-refresh)
    (agent-shell-workspace-sidebar-refresh))
  (message "Finished sub-agents: %s"
           (if decknix-sidebar-show-finished-subagents "shown" "hidden")))

(transient-define-suffix decknix-sidebar-transient--finished-subagents ()
  "Toggle: list done and stopped sub-agents, or only live ones."
  :key "K"
  :description
  (lambda ()
    (let ((all (bound-and-true-p decknix-sidebar-show-finished-subagents)))
      (format "sub-agents    %s"
              (propertize (if all "[all]" "[live]")
                          'face (if all 'warning 'font-lock-comment-face)))))
  :transient t
  (interactive)
  (call-interactively #'decknix-sidebar-toggle-finished-subagents))

;; Sub-agent state faces (#144).  Deliberately standalone rather than
;; reusing `decknix-progress-attention-*': those live in
;; `decknix-progress-ui', which is hub-gated (`optional cfg.hub.enable
;; decknix-progress-el' in the Nix), so depending on them would leave
;; sub-agent rows uncoloured whenever the hub is off.  Colours mirror
;; the progress palette for visual consistency.
(defface decknix-agent-subagent-running
  '((t :foreground "#98c379"))
  "Face for a sub-agent whose transcript was written very recently.
Signals an actively-streaming sub-agent under a live parent."
  :group 'decknix)

(defface decknix-agent-subagent-active
  '((t :foreground "#e5c07b"))
  "Face for a sub-agent touched recently but not currently streaming."
  :group 'decknix)

(defface decknix-agent-subagent-failed
  '((t :foreground "#e06c75" :weight bold))
  "Face for a failed sub-agent.
Reserved: the state layer does not yet emit `failed' (#144), so this
is unused until a joinable death signal exists."
  :group 'decknix)

(defun decknix--sidebar-subagent-face (state)
  "Return the row face for a sub-agent liveness STATE.
`done' (and any unknown state) keeps the historical `shadow' look so
finished sub-agents stay de-emphasised."
  (pcase state
    ('running 'decknix-agent-subagent-running)
    ('active  'decknix-agent-subagent-active)
    ('failed  'decknix-agent-subagent-failed)
    (_        'shadow)))

(defun decknix--sidebar-render-subagents (line-num session-id provider-id)
  "Insert sub-agent rows for SESSION-ID under PROVIDER-ID; return LINE-NUM.
Each sub-agent row shows the parent provider glyph (A/C/P) to identify
the AI backend, followed by the sub-agent's slug or display name.  The
row is colourised by the sub-agent's derived liveness state (#144):
running (green) / active (amber) / done (shadow).  Called only from the
Live-section renderer, so the parent session is live."
  (let* ((subs (decknix--agent-session-subagents session-id provider-id))
         (parent-glyph (if (and provider-id (fboundp 'decknix-agent-provider-glyph))
                           (or (decknix-agent-provider-glyph provider-id) "?")
                         "?"))
         ;; One clock read for the whole batch so every row in a refresh
         ;; is classified against the same instant.
         (now (float-time)))
    (dolist (s subs)
      (let* (;; Parent is live (Live-section call site), so a fresh
             ;; sub-agent can reach `running'.
             (state (decknix--agent-subagent-state s now t)))
        (unless (and (not (bound-and-true-p decknix-sidebar-show-finished-subagents))
                     (eq state 'done))
          (let* ((name (decknix--agent-session-display-name s))
                 (face (decknix--sidebar-subagent-face state))
                 ;; Indent 4 chars (sel + space + glyph + space).
                 (line (format "    %s %s %s"
                               (propertize "↳" 'face face)
                               (propertize parent-glyph 'face face)
                               (propertize name 'face face))))
            (insert line "\n")
            (setq line-num (1+ line-num))))))
    line-num))

;; current buffer; the heredoc and hub-bulk continue to call them
;; via these declares.
(declare-function decknix--sidebar-render-section-header
                  "decknix-sidebar-format")
(declare-function decknix--sidebar-render-key-group
                  "decknix-sidebar-format")
(declare-function decknix--sidebar-render-key-group-inline
                  "decknix-sidebar-format")
(declare-function decknix--sidebar-render-key-groups-side-by-side
                  "decknix-sidebar-format")

;; -- Sidebar footer Navigate / Quick key alists (PR B.41) --
;; Moved out of this file into
;; agent-shell/sidebar/decknix-sidebar-footer-keys.el, packaged
;; as `decknix-sidebar-footer-keys-el'.  Owns the two pure data
;; builders consumed by the footer renderer at the single call
;; site below (~line 1006).  The third section
;; (`decknix--sidebar-footer-toggle-keys') stays here because it
;; pulls in ~15 hub-bulk free vars and faces -- a follow-up slice
;; would also need to move the toggle state vars.
(declare-function decknix--sidebar-footer-nav-keys
                  "decknix-sidebar-footer-keys")
(declare-function decknix--sidebar-footer-quick-keys
                  "decknix-sidebar-footer-keys")

(defun decknix--sidebar-footer-toggle-keys ()
  "Build the Toggles sections for the footer.
Returns a list of (HEADING . KEYS-ALIST) for sectioned display.
Each section has a heading and its toggle key/value pairs.
All toggle keys are accessed via the T transient prefix."
  (if (not (and (boundp 'decknix--sidebar-show-toggles)
                decknix--sidebar-show-toggles))
      '()
    ;; Items within each section are ordered alphabetically by
    ;; their short label (the text shown in the sidebar); the key
    ;; is intentionally hidden in the footer (press T for keys).
    ;; Emoji-only labels sort after text labels by code-point.
    (let ((global
           (list
            (cons "g" (concat "focus "
                          (if (fboundp 'decknix-focus-footer-label)
                              (propertize
                               (decknix-focus-footer-label)
                               'face (if (and (boundp 'decknix-focus-steal)
                                              (not (eq decknix-focus-steal 'off)))
                                         'font-lock-constant-face
                                       'font-lock-comment-face))
                            (propertize "[off]" 'face 'font-lock-comment-face))))
            (cons "O" (format "org %s"
                          (if (fboundp 'decknix--hub-org-filter-summary)
                              (let ((summary (decknix--hub-org-filter-summary)))
                                (propertize
                                 (format "[%s]" summary)
                                 'face (if (string= summary "all")
                                           'font-lock-comment-face
                                         'font-lock-constant-face)))
                            (propertize "[off]" 'face 'font-lock-comment-face))))
            (cons "W" (format "width %s"
                          (propertize
                           (format "[%s]" (symbol-name decknix--sidebar-width-state))
                           'face 'font-lock-constant-face)))))
          (requests
           (when (fboundp 'decknix--hub-org-filter-dispatch)
             (list
              (cons "F" (concat "age "
                            (let ((label (decknix--hub-age-filter-label)))
                              (propertize
                               (format "[%s]" label)
                               'face (if (string= label "all")
                                         'font-lock-comment-face
                                       'font-lock-constant-face)))))
              (cons "A" (concat "auto-review "
                            (decknix-auto-review-footer-label)))
              (cons "B" (concat "bots "
                            (let ((label (decknix--hub-show-bots-label)))
                              (propertize
                               (format "[%s]" label)
                               'face (if (string= label "hide")
                                         'font-lock-comment-face
                                       'font-lock-constant-face)))))
              (cons "C" (concat "ci "
                            (propertize "[" 'face 'font-lock-comment-face)
                            (decknix--hub-ci-filter-summary)
                            (propertize "]" 'face 'font-lock-comment-face)))
              (cons "d" (format "layout %s"
                            (propertize
                             (format "[%s]" (if decknix--sidebar-requests-display-mode
                                                decknix--sidebar-requests-display-mode
                                              "inherit"))
                             'face 'font-lock-constant-face)))
              (cons "@" (concat "mention "
                            (let ((label (decknix--hub-mention-filter-label)))
                              (propertize
                               (format "[%s]" label)
                               'face (if (string= label "off")
                                         'font-lock-comment-face
                                       'font-lock-constant-face)))))
              (cons "s" (concat "sort "
                            (propertize
                             (if decknix--hub-requests-sort-reverse "[new→old]" "[old→new]")
                             'face (if decknix--hub-requests-sort-reverse
                                       'font-lock-constant-face
                                     'font-lock-comment-face))))
              (cons "M" (concat "↩/👽  "
                            (propertize
                             (if decknix--hub-requests-only-my-replies "[only]" "[all]")
                             'face (if decknix--hub-requests-only-my-replies
                                       'font-lock-constant-face
                                     'font-lock-comment-face))))
              (cons "c" (concat (decknix--hub-icon "💬" 'default) " "
                            (propertize
                             (if decknix--hub-requests-hide-needs-reply "[hide]" "[show]")
                             'face (if decknix--hub-requests-hide-needs-reply
                                       'font-lock-constant-face
                                     'font-lock-comment-face))))
              (cons "o" (concat (decknix--hub-icon "⏳" 'default) " "
                            (propertize
                             (if decknix--hub-requests-hide-i-replied-last "[hide]" "[show]")
                             'face (if decknix--hub-requests-hide-i-replied-last
                                       'font-lock-constant-face
                                     'font-lock-comment-face))))
              (cons "b" (concat (decknix--hub-icon "🤖" 'default) " "
                            (propertize
                             (if decknix--hub-requests-hide-bot-pending "[hide]" "[show]")
                             'face (if decknix--hub-requests-hide-bot-pending
                                       'font-lock-constant-face
                                     'font-lock-comment-face))))
              (cons "X" (concat (decknix--hub-icon "⚠" 'default) " conflict "
                            (propertize
                             (if decknix--hub-requests-hide-conflict "[hide]" "[show]")
                             'face (if decknix--hub-requests-hide-conflict
                                       'font-lock-constant-face
                                     'font-lock-comment-face))))
              (cons "x" (concat (decknix--hub-icon "📝" 'default) " draft "
                            (propertize
                             (if decknix--hub-requests-hide-draft "[hide]" "[show]")
                             'face (if decknix--hub-requests-hide-draft
                                       'font-lock-constant-face
                                     'font-lock-comment-face)))))))
          (live
           (list
            (cons "v" (format "attention %s"
                          (propertize
                           (format "[%s]" (or (bound-and-true-p decknix--sidebar-attention-style) 'compact))
                           'face 'font-lock-constant-face)))
            (cons "H" (format "hidden %s"
                          (propertize
                           (if decknix--sidebar-show-hidden "[shown]" "[hidden]")
                           'face (if decknix--sidebar-show-hidden
                                     'warning 'font-lock-comment-face))))
            (cons "i" (format "layout %s"
                          (propertize
                           (format "[%s]" (if decknix--sidebar-live-display-mode
                                              decknix--sidebar-live-display-mode
                                            "inherit"))
                           'face 'font-lock-constant-face)))
            (cons "p" (format "progress %s"
                          (propertize
                           (if (and (boundp 'decknix--sidebar-show-progress)
                                    decknix--sidebar-show-progress)
                               "[on]" "[off]")
                           'face (if (and (boundp 'decknix--sidebar-show-progress)
                                          decknix--sidebar-show-progress)
                                     'success 'font-lock-comment-face))))
            (cons "S" (format "quick %s"
                          (propertize
                           (if (and (boundp 'agent-shell-workspace-sidebar--quick-switch)
                                    agent-shell-workspace-sidebar--quick-switch)
                               "[on]" "[off]")
                           'face (if (and (boundp 'agent-shell-workspace-sidebar--quick-switch)
                                          agent-shell-workspace-sidebar--quick-switch)
                                     'success 'font-lock-comment-face))))
            (cons "N" (format "repo %s"
                          (propertize
                           (format "[%s]"
                                   (if (boundp 'decknix--hub-repo-name-cap)
                                       decknix--hub-repo-name-cap
                                     "short"))
                           'face 'font-lock-constant-face)))
            (cons "E" (format "session PRs %s"
                          (propertize
                           (pcase decknix--hub-expand-prs
                             ('nil "[off]")
                             ('pr "[PR]")
                             ('pipeline "[pipe]")
                             ('both "[both]")
                             (_ "[off]"))
                           'face (if decknix--hub-expand-prs
                                     'font-lock-constant-face
                                   'font-lock-comment-face))))
            (cons "K" (format "sub-agents %s"
                          (propertize
                           (if (bound-and-true-p decknix-sidebar-show-finished-subagents)
                               "[all]" "[live]")
                           'face (if (bound-and-true-p decknix-sidebar-show-finished-subagents)
                                     'warning 'font-lock-comment-face))))
            (cons "y" (format "symbols %s"
                          (propertize
                           (format "[%s]"
                                   (if (boundp 'decknix--hub-symbol-style)
                                       decknix--hub-symbol-style
                                     "ascii"))
                           'face 'font-lock-constant-face)))
            (cons "t" (format "tile %s"
                          (let* ((n decknix--sidebar-tile-count)
                                 (active (> (decknix--sidebar-tile-current-count) 0))
                                 (label (cond ((= n 0) "[off]")
                                              (active (format "[%d]" n))
                                              (t (format "[%d pending]" n)))))
                            (propertize label
                                        'face (if active 'success 'font-lock-comment-face)))))
            (cons "v" (format "view %s"
                          (propertize
                           (format "[%s]" (symbol-name (if (boundp 'decknix--sidebar-live-view-mode)
                                                           decknix--sidebar-live-view-mode 'flat)))
                           'face 'font-lock-constant-face)))))
          (wip
           (list
            (cons "u" (format "bot review %s %s" (decknix--hub-icon "🤖" 'default)
                          (propertize
                           (if decknix--hub-wip-hide-bot-pending "[hide]" "[show]")
                           'face (if decknix--hub-wip-hide-bot-pending
                                     'font-lock-constant-face
                                   'font-lock-comment-face))))
            (cons "n" (format "comments %s %s" (decknix--hub-icon "💬" 'default)
                          (propertize
                           (if decknix--hub-wip-hide-needs-reply "[hide]" "[show]")
                           'face (if decknix--hub-wip-hide-needs-reply
                                     'font-lock-constant-face
                                   'font-lock-comment-face))))
            (cons "G" (format "group %s"
                          (propertize
                           (format "[%s]" (symbol-name (if (boundp 'decknix--sidebar-wip-group-mode)
                                                           decknix--sidebar-wip-group-mode 'repo)))
                           'face 'font-lock-constant-face)))
            (cons "L" (format "hide linked %s"
                          (propertize
                           (if (and (boundp 'decknix--hub-wip-hide-linked)
                                    decknix--hub-wip-hide-linked)
                               "[hide]" "[show]")
                           'face (if (and (boundp 'decknix--hub-wip-hide-linked)
                                          decknix--hub-wip-hide-linked)
                                     'font-lock-constant-face
                                   'font-lock-comment-face))))
            (cons "j" (format "layout %s"
                          (propertize
                           (format "[%s]" (if decknix--sidebar-wip-display-mode
                                              decknix--sidebar-wip-display-mode
                                            "inherit"))
                           'face 'font-lock-constant-face)))
            (cons "P" (format "pipeline %s"
                          (propertize
                           (if decknix--hub-show-deploys "[show]" "[hide]")
                           'face (if decknix--hub-show-deploys
                                     'font-lock-constant-face
                                   'font-lock-comment-face))))
            (cons "r" (format "replies ↩/👽  %s"
                          (propertize
                           (if decknix--hub-wip-only-my-replies "[only]" "[all]")
                           'face (if decknix--hub-wip-only-my-replies
                                     'font-lock-constant-face
                                   'font-lock-comment-face))))
            (cons "m" (format "stale %s"
                          (propertize
                           (if (and (boundp 'decknix--hub-wip-hide-terminal)
                                    decknix--hub-wip-hide-terminal)
                               "[hide]" "[show]")
                           'face (if (and (boundp 'decknix--hub-wip-hide-terminal)
                                          decknix--hub-wip-hide-terminal)
                                     'font-lock-constant-face
                                   'font-lock-comment-face))))))
          (sessions
           (list
            (cons "a" (format "age %s"
                          (let ((label (decknix--sidebar-sessions-age-label)))
                            (propertize
                             (format "[%s]" label)
                             'face (if (string= label "all")
                                       'font-lock-comment-face
                                     'font-lock-constant-face)))))
            (cons "d" (format "display %s"
                          (propertize
                           (format "[%s]" (symbol-name decknix--sidebar-sessions-display-mode))
                           'face 'font-lock-constant-face)))
            (cons "V" (format "live-backed %s"
                          (propertize
                           (if decknix--sidebar-sessions-hide-live "[hide]" "[dim]")
                           'face (if decknix--sidebar-sessions-hide-live
                                     'font-lock-constant-face
                                   'font-lock-comment-face))))
            (cons "h" (format "saved %s"
                          (propertize
                           (if decknix--hub-show-saved-sessions "[show]" "[hide]")
                           'face (if decknix--hub-show-saved-sessions
                                     'font-lock-comment-face
                                   'font-lock-constant-face))))
            (cons "U" (format "unknown-ws %s"
                          (propertize
                           (if decknix--sidebar-sessions-hide-unknown "[hide]" "[show]")
                           'face (if decknix--sidebar-sessions-hide-unknown
                                     'font-lock-constant-face
                                   'font-lock-comment-face))))))
          (worktrees
           ;; Alphabetical by display label: age, dirty-only, live-only,
           ;; merged, placeholders, repo-grouped.
           (list
            (cons "a" (format "age %s"
                          (let ((label (if (fboundp 'decknix--sidebar-wt-age-label)
                                           (decknix--sidebar-wt-age-label)
                                         "all")))
                            (propertize
                             (format "[%s]" label)
                             'face (if (string= label "all")
                                       'font-lock-comment-face
                                     'font-lock-constant-face)))))
            (cons "d" (format "dirty-only %s"
                          (propertize
                           (if (and (boundp 'decknix--sidebar-wt-hide-clean)
                                    decknix--sidebar-wt-hide-clean)
                               "[on]" "[off]")
                           'face (if (and (boundp 'decknix--sidebar-wt-hide-clean)
                                          decknix--sidebar-wt-hide-clean)
                                     'font-lock-constant-face
                                   'font-lock-comment-face))))
            (cons "l" (format "live-only %s"
                          (propertize
                           (if (and (boundp 'decknix--sidebar-wt-live-only)
                                    decknix--sidebar-wt-live-only)
                               "[on]" "[off]")
                           'face (if (and (boundp 'decknix--sidebar-wt-live-only)
                                          decknix--sidebar-wt-live-only)
                                     'font-lock-constant-face
                                   'font-lock-comment-face))))
            (cons "o" (format "merged %s"
                          (propertize
                           (if (and (boundp 'decknix--sidebar-wt-hide-merged)
                                    decknix--sidebar-wt-hide-merged)
                               "[hide]" "[show]")
                           'face (if (and (boundp 'decknix--sidebar-wt-hide-merged)
                                          decknix--sidebar-wt-hide-merged)
                                     'font-lock-constant-face
                                   'font-lock-comment-face))))
            (cons "p" (format "placeholders %s"
                          (propertize
                           (if (and (boundp 'decknix--sidebar-wt-hide-placeholders)
                                    decknix--sidebar-wt-hide-placeholders)
                               "[hide]" "[show]")
                           'face (if (and (boundp 'decknix--sidebar-wt-hide-placeholders)
                                          decknix--sidebar-wt-hide-placeholders)
                                     'font-lock-constant-face
                                   'font-lock-comment-face))))
            (cons "r" (format "repo-grouped %s"
                          (propertize
                           (if (and (boundp 'decknix--sidebar-wt-group-by-repo)
                                    decknix--sidebar-wt-group-by-repo)
                               "[on]" "[off]")
                           'face (if (and (boundp 'decknix--sidebar-wt-group-by-repo)
                                          decknix--sidebar-wt-group-by-repo)
                                     'font-lock-constant-face
                                   'font-lock-comment-face)))))))
      ;; Return as sectioned list
      (delq nil
            (list
             (cons "Global" global)
             (when requests (cons "Requests" requests))
             (cons "Live" live)
             (cons "WIP" wip)
             (cons "Sessions" sessions)
             (cons "Worktrees" worktrees))))))

(defun decknix--sidebar-render-toggle-sections (sections &optional col-width)
  "Render toggle SECTIONS with sub-headings.
SECTIONS is a list of (HEADING . KEYS-ALIST) from footer-toggle-keys.
When COL-WIDTH is non-nil and >= 24, sections are split into two
independent columns (odd-indexed left, even-indexed right) that flow
without padding — each column's sub-headings appear immediately after
the previous section in that same column, regardless of the other
column's height.  When nil, sections stack vertically (compact)."
  (insert (propertize " Toggles" 'face 'bold) "\n")
  (if (and col-width (>= col-width 24))
      ;; Two-column rendering with independent flow.
      ;; Split sections into left (0, 2, …) and right (1, 3, …).
      ;; Keys are omitted — the T transient shows them interactively.
      (let (left-lines right-lines)
        (seq-do-indexed
         (lambda (section idx)
           (let* ((heading (car section))
                  (keys (cdr section))
                  (lines
                   (cons (propertize (format " %s" heading) 'face 'success)
                         (mapcar
                          (lambda (kv)
                            ;; Show only the value (label + state),
                            ;; not the shortcut key — press T for keys.
                            ;; Indent items 3 spaces beyond heading;
                            ;; use comment face to match Navigate/Quick
                            ;; item sizing.  Build via `concat' so any
                            ;; per-glyph faces inside the value (CI
                            ;; status icons, mention indicator) are
                            ;; preserved instead of being clobbered by
                            ;; a wrapping `propertize'.  Append the
                            ;; comment face so it only fills the
                            ;; un-faced portions (the indent and any
                            ;; plain text); explicit per-icon faces
                            ;; already on the inner string take
                            ;; precedence.
                            (let ((line (concat "   " (cdr kv))))
                              (add-face-text-property
                               0 (length line)
                               'font-lock-comment-face t line)
                              line))
                          keys))))
             (if (= (% idx 2) 0)
                 (setq left-lines (append left-lines lines))
               (setq right-lines (append right-lines lines)))))
         sections)
        ;; Pad the shorter column
        (let ((max-rows (max (length left-lines) (length right-lines))))
          (while (< (length left-lines) max-rows)
            (setq left-lines (append left-lines (list ""))))
          (while (< (length right-lines) max-rows)
            (setq right-lines (append right-lines (list "")))))
        ;; Render side by side
        (cl-mapc
         (lambda (l r)
           (let* ((l-visible (length (substring-no-properties l)))
                  (pad (max 1 (- col-width l-visible))))
             (insert l (make-string pad ?\s) r "\n")))
         left-lines right-lines))
    ;; Compact vertical fallback (indented sub-headings)
    ;; Keys omitted here too — press T for the interactive transient.
    (dolist (section sections)
      (let ((heading (car section))
            (keys (cdr section)))
        (insert (propertize (format "   %s" heading)
                            'face '(:inherit font-lock-type-face :weight normal))
                "\n")
        (dolist (kv keys)
          ;; Same face-preserving construction as the wide branch.
          (let ((line (concat "     " (cdr kv))))
            (add-face-text-property
             0 (length line)
             'font-lock-comment-face t line)
            (insert line "\n")))))))

(defun decknix--sidebar-render-footer ()
  "Insert responsive key listing or compact hint depending on toggle.
When the sidebar is wide enough (>=48 cols), Navigate and Quick render
side-by-side with Toggles below.  When narrow, all groups render with
items inline (horizontal).  Press ? to open the shortcuts transient,
where `k' toggles pinning this footer."
  (insert "\n")
  (if decknix--sidebar-show-keys
      (let* ((win (get-buffer-window (current-buffer)))
             (w (if (and win (window-live-p win))
                    (window-body-width win) 30))
             (nav-keys (decknix--sidebar-footer-nav-keys))
             (quick-keys (decknix--sidebar-footer-quick-keys))
             (toggle-sections (decknix--sidebar-footer-toggle-keys))
             (wide-p (>= w 48)))
        (if wide-p
            ;; ── Wide: Navigate | Quick  side by side, then toggle
            ;;   sections paired 2-wide so Global+Requests and
            ;;   Live+WIP fit on shared rows. ──
            (let ((col (/ w 2)))
              (decknix--sidebar-render-key-groups-side-by-side
               "Navigate" nav-keys "Quick" quick-keys col)
              (when (and (boundp 'decknix--sidebar-show-toggles)
                         decknix--sidebar-show-toggles)
                (decknix--sidebar-render-toggle-sections
                 toggle-sections col)))
          ;; ── Narrow: all groups inline, toggles stack vertically ──
          (decknix--sidebar-render-key-group-inline "Navigate" nav-keys)
          (decknix--sidebar-render-key-group-inline "Quick" quick-keys)
          (when (and (boundp 'decknix--sidebar-show-toggles)
                     decknix--sidebar-show-toggles)
            (decknix--sidebar-render-toggle-sections toggle-sections)))
        ;; Trailing hint (always): ? opens the shortcuts transient, where
        ;; `k' pins/hides this listing.  There is no standalone K binding.
        (insert (propertize " ? " 'face 'font-lock-keyword-face)
                (propertize "all + state" 'face 'font-lock-comment-face)
                "\n"))
    ;; Keys hidden: compact hint.  ? opens the shortcuts transient, which
    ;; carries the `k' pin toggle that reveals this listing.
    (insert (propertize " ?" 'face 'font-lock-keyword-face)
            (propertize " actions" 'face 'font-lock-comment-face)
            "\n")))

;; `decknix--sidebar-abbreviate-workspace' and
;; `decknix--sidebar-session-age-visible-p' live in
;; agent-shell/sidebar/decknix-sidebar-format.el — required
;; alongside the other sidebar packages above.

(defun decknix--sidebar-saved-sessions ()
  "Return recent saved conversations as list of tuples.
Each tuple is (NAME WORKSPACE CONV-KEY SESSION MODIFIED LIVE-P),
where LIVE-P is non-nil when the conversation is already backed by
a live buffer.

Respects these toggles:
- `decknix--sidebar-show-hidden' — include hidden conversations.
- `decknix--sidebar-sessions-hide-live' — drop live-backed entries.
- `decknix--sidebar-sessions-age-filter' — drop entries older than
  the configured window.
- `decknix--sidebar-sessions-hide-unknown' — drop entries without a
  resolvable workspace OR whose workspace directory has been
  deleted from disk (#139, e.g. a `git worktree remove' that ran
  after the session was archived).

Cap of `decknix--sidebar-max-saved' applied after all filters so
the visible count matches the heading."
  (condition-case nil
      (let* (;; Never block the sidebar on the cold-cache session scan
             ;; (`decknix--agent-session-list' does a synchronous ~8.5s
             ;; disk scan of every transcript when the cache is cold,
             ;; which froze the paint tick and `C-c b').  Read only a warm
             ;; cache; on a cold cache render an empty Previous section and
             ;; kick an async warm — its completion repaints with the list.
             (sessions (or (decknix--agent-session-list-if-warm)
                           (progn
                             (ignore-errors (decknix--agent-session-refresh-async))
                             nil)))
             (groups (when sessions
                       (decknix--agent-session-group-by-conversation
                        sessions decknix--sidebar-show-hidden)))
             (result nil)
             (count 0))
        (dolist (group groups)
          (when (< count decknix--sidebar-max-saved)
            (let* ((conv-key (car group))
                   (latest (cadr group))
                   (name (decknix--agent-session-display-name latest))
                   (workspace (when conv-key
                                (decknix--agent-workspace-for-conv-key
                                 conv-key)))
                   (modified (alist-get 'modified latest))
                   (live-p (and conv-key
                                (decknix--agent-find-live-buffer-for-conv-key
                                 conv-key))))
              (when (and
                     ;; hide-live filter
                     (or (not decknix--sidebar-sessions-hide-live)
                         (not live-p))
                     ;; age filter
                     (decknix--sidebar-session-age-visible-p modified)
                     ;; unknown-workspace filter (#139: also drops
                     ;; rows whose workspace dir vanished from disk)
                     (decknix--sidebar-session-workspace-visible-p
                      workspace))
                (push (list name workspace conv-key latest modified
                            (and live-p t))
                      result)
                (setq count (1+ count))))))
        (nreverse result))
    (error nil)))

;; -- Summary header-line --
;; The header-line `:eval' form runs on *every* redisplay of any
;; visible sidebar buffer (many times per second under typing /
;; window-configuration churn).  Computing `saved-count' directly
;; calls `decknix--agent-session-group-by-conversation', which
;; iterates every known session and, per session, invokes
;; `decknix--agent-conv-resolve-key' and
;; `decknix--agent-conversation-hidden-p' — both of which call
;; `decknix--agent-tags-read', which runs `file-exists-p' +
;; `file-attributes' to mtime-check the tag store on every call
;; (even when the in-memory cache is warm).  With N saved
;; conversations that becomes O(N) stat syscalls + regex-heavy
;; `expand-file-name'/`find-file-name-handler' work per redisplay,
;; and the sidebar frame pegs at 100% CPU (see #hub-loop / sample
;; showing 1618/2237 samples inside this chain).
;;
;; Cache the scalar count with a short TTL.  The sidebar itself
;; refreshes every 2s and on hub file-notify events, so a 2s TTL
;; matches the user-visible refresh cadence while capping the
;; redisplay-driven recomputes at 0.5 Hz.
;;
;; CRITICAL: the recompute must NEVER run inside the header-line
;; `:eval' (i.e. on the redisplay path).  The grouping chain fires
;; O(N) `file-attributes' stat syscalls; doing that synchronously
;; during redisplay stalls the very first frame after the sidebar
;; window is selected (cold/expired cache) and manifests as the
;; arrow key "locking up" for a beat when you switch to the sidebar.
;; So `decknix--sidebar-saved-count' only ever *reads* the cached
;; scalar; when the cache is stale it schedules the recompute on an
;; idle timer (off the redisplay path) and repaints the header-line
;; once the fresh value lands.
(defvar decknix--sidebar-saved-count-cache nil
  "Cached length of `decknix--agent-session-group-by-conversation'.
Refreshed off the redisplay path by
`decknix--sidebar-saved-count-recompute'; see the header-line comment
for why this is never computed inside the header-line `:eval'.")

(defvar decknix--sidebar-saved-count-cache-time 0.0
  "`float-time' when `decknix--sidebar-saved-count-cache' was last set.")

(defconst decknix--sidebar-saved-count-ttl 30.0
  "Seconds to trust the cached saved-count before recomputing.
The saved-conversation count changes rarely, and the recompute reads a
warm cache; 30s keeps the header current without needless timer churn.")

(defvar decknix--sidebar-saved-count-refresh-timer nil
  "Idle timer coalescing off-redisplay saved-count recomputes, or nil.")

(defvar decknix--agent-tags-cache)
(defvar decknix--agent-tags-cache-mtime)

(defvar decknix--sidebar-saved-count-inputs nil
  "(SESSIONS TAGS-STORE TAGS-MTIME) the cached saved-count was computed from.")

(defun decknix--sidebar-saved-count-same-inputs-p (inputs sessions)
  "Non-nil when INPUTS still describe SESSIONS and the current tag store.
Sessions compare element by element with `eq': the session cache hands out
the same entry objects until it re-reads them, so an unchanged cache is
recognised without walking any entry."
  (and inputs
       (let ((a (nth 0 inputs)) (b sessions))
         (while (and a b (eq (car a) (car b)))
           (setq a (cdr a) b (cdr b)))
         (and (null a) (null b)))
       (eq (nth 1 inputs) (bound-and-true-p decknix--agent-tags-cache))
       (equal (nth 2 inputs) (bound-and-true-p decknix--agent-tags-cache-mtime))))

(defun decknix--sidebar-saved-count-recompute ()
  "Recompute the saved-count cache, then repaint the header-line.
Runs off the redisplay path (idle timer) so the O(N) stat-syscall
grouping work never blocks cursor motion.  After refreshing the
scalar it marks all mode-lines/header-lines for update so the
sidebar reflects the new value on the next redisplay — which then
just reads the now-fresh cache without recomputing.

The grouping is skipped when neither the session list nor the tag store
changed since the last count: re-grouping identical inputs every 30 s
was up to two seconds of main-thread work for the same number.  While
input is pending the recompute steps aside to the next idle moment."
  (setq decknix--sidebar-saved-count-refresh-timer nil)
  (if (input-pending-p)
      (setq decknix--sidebar-saved-count-refresh-timer
            (run-with-idle-timer 1.0 nil #'decknix--sidebar-saved-count-recompute))
    (setq decknix--sidebar-saved-count-cache-time (float-time))
    ;; Use the WARM-ONLY session list.  `decknix--agent-session-list' does a
    ;; multi-second SYNCHRONOUS filesystem scan when its cache is cold -- and
    ;; the cache goes cold every time a session is created or resumed -- so
    ;; running it on this header-line idle timer froze the whole editor for
    ;; up to 21s per fire.  `-if-warm' never blocks: when the cache is cold it
    ;; returns nil, so we keep the last count and kick a NON-blocking async
    ;; warm; the next tick reads the freshly-warmed cache.
    (let ((sessions (ignore-errors (decknix--agent-session-list-if-warm))))
      (cond
       ((and sessions decknix--sidebar-saved-count-cache
             (decknix--sidebar-saved-count-same-inputs-p
              decknix--sidebar-saved-count-inputs sessions)))
       (sessions
        (setq decknix--sidebar-saved-count-cache
              (condition-case nil
                  (length (decknix--agent-session-group-by-conversation sessions))
                (error (or decknix--sidebar-saved-count-cache 0))))
        (setq decknix--sidebar-saved-count-inputs
              (list sessions
                    (bound-and-true-p decknix--agent-tags-cache)
                    (bound-and-true-p decknix--agent-tags-cache-mtime))))
       ((fboundp 'decknix--agent-session-refresh-async)
        (dolist (entry (bound-and-true-p decknix-agent-provider-registry))
          (ignore-errors (decknix--agent-session-refresh-async (car entry)))))))
    ;; Cheap: just flags buffers for redisplay, does not itself redraw.
    (force-mode-line-update t)))

(defun decknix--sidebar-saved-count ()
  "Return the cached saved-conversation count without blocking redisplay.
Returns the last-computed scalar immediately (0 before the first
recompute lands).  When the cache is missing or older than
`decknix--sidebar-saved-count-ttl', schedule an idle recompute — but
never compute inline, so the header-line `:eval' stays O(1) on the
redisplay path.  See the header-line comment above for the rationale."
  (when (and (or (null decknix--sidebar-saved-count-cache)
                 (>= (- (float-time) decknix--sidebar-saved-count-cache-time)
                     decknix--sidebar-saved-count-ttl))
             (not decknix--sidebar-saved-count-refresh-timer))
    (setq decknix--sidebar-saved-count-refresh-timer
          (run-with-idle-timer
           0.2 nil #'decknix--sidebar-saved-count-recompute)))
  (or decknix--sidebar-saved-count-cache 0))

;; -- New sidebar commands --
(defun decknix-sidebar-set-workspace ()
  "Set or change the workspace for the saved session at point."
  (interactive)
  (let ((conv-key (get-text-property
                   (line-beginning-position)
                   'decknix-sidebar-saved-conv-key)))
    (unless conv-key
      (user-error "No saved session at point"))
    (let* ((new-ws (read-directory-name "Workspace: " nil nil t))
           (store (decknix--agent-tags-read))
           (convs (decknix--agent-tags-conversations store))
           (entry (gethash conv-key convs)))
      (when entry
        (puthash "workspace" new-ws entry)
        (puthash "lastAccessed"
                 (format-time-string "%Y-%m-%dT%H:%M:%S.000Z" nil t) entry)
        (decknix--agent-tags-write store)
        (message "Workspace set to %s"
                 (abbreviate-file-name new-ws))
        (when (fboundp 'agent-shell-workspace-sidebar-refresh)
          (agent-shell-workspace-sidebar-refresh))))))

(defun decknix-sidebar-hide-conversation ()
  "Hide the saved conversation at point from all session lists.
Hidden conversations (e.g., automated git hook reviews) are excluded
from the sidebar, session picker, and recent sessions.  Use
`decknix-sidebar-unhide-conversation' or set hidden=false in
agent-sessions.json to restore."
  (interactive)
  (let ((conv-key (get-text-property
                    (line-beginning-position)
                    'decknix-sidebar-saved-conv-key)))
    (unless conv-key
      (user-error "No saved session at point"))
    (when (yes-or-no-p "Hide this conversation from all session lists? ")
      (decknix--agent-conversation-set-hidden conv-key t)
      (agent-shell-workspace-sidebar-refresh)
      (message "Conversation hidden"))))

(defun decknix-sidebar-merge-conversation ()
  "Merge the conversation at point into another conversation.
Sets a mergedInto redirect so the source conversation resolves to
the target.  Sessions and tags are moved to the target."
  (interactive)
  (let ((source-key
         (or (get-text-property (line-beginning-position)
                                'decknix-sidebar-saved-conv-key)
             (let ((prev (get-text-property (line-beginning-position)
                                            'decknix-previous-session)))
               (when prev (alist-get 'conv-key prev))))))
    (unless source-key
      (user-error "No conversation at point"))
    (let* ((store (decknix--agent-tags-read))
           (convs (decknix--agent-tags-conversations store))
           ;; Build completion candidates: all conversations except source
           ;; and those that already have mergedInto set (avoid chains)
           (candidates nil))
      (maphash
       (lambda (key val)
         (when (and (hash-table-p val)
                    (not (string= key source-key))
                    (not (gethash "mergedInto" val))
                    (not (gethash "hidden" val)))
           (let* ((tags (gethash "tags" val))
                  (ws (gethash "workspace" val))
                  (nsessions (length (gethash "sessions" val)))
                  (label (format "%s  %s  (%d sessions)"
                                 (if tags
                                     (mapconcat (lambda (tag) (concat "#" tag))
                                                tags " ")
                                   "(no tags)")
                                 (or ws "")
                                 nsessions)))
             (push (cons label key) candidates))))
       convs)
      (unless candidates
        (user-error "No other conversations to merge into"))
      ;; Sort by label
      (setq candidates (sort candidates
                             (lambda (a b) (string< (car a) (car b)))))
      (let* ((choice (completing-read "Merge into: " candidates nil t))
             (target-key (cdr (assoc choice candidates))))
        (when (yes-or-no-p
               (format "Merge this conversation into %s? " choice))
          (let* ((src-entry (gethash source-key convs))
                 (tgt-entry (gethash target-key convs))
                 ;; Move sessions
                 (src-sessions (when (hash-table-p src-entry)
                                 (gethash "sessions" src-entry)))
                 (tgt-sessions (when (hash-table-p tgt-entry)
                                 (gethash "sessions" tgt-entry)))
                 ;; Merge tags
                 (src-tags (when (hash-table-p src-entry)
                            (gethash "tags" src-entry)))
                 (tgt-tags (when (hash-table-p tgt-entry)
                             (gethash "tags" tgt-entry))))
            ;; Add source sessions to target
            (dolist (sid (or src-sessions '()))
              (cl-pushnew sid tgt-sessions :test #'string=))
            (puthash "sessions" tgt-sessions tgt-entry)
            ;; Merge tags
            (dolist (tag (or src-tags '()))
              (cl-pushnew tag tgt-tags :test #'string=))
            (puthash "tags" tgt-tags tgt-entry)
            ;; Set redirect
            (puthash "mergedInto" target-key src-entry)
            (decknix--agent-tags-write store)
            ;; Also update previous-sessions list if the source
            ;; was a previous session — remove it since it now
            ;; resolves to the target
            (setq decknix--sidebar-previous-sessions
                  (seq-filter
                   (lambda (e)
                     (not (equal (alist-get 'conv-key e) source-key)))
                   decknix--sidebar-previous-sessions))
            (agent-shell-workspace-sidebar-refresh)
            (message "Conversation merged")))))))

;; -- Previous-sessions history picker --
(defun decknix-sidebar-previous-history ()
  "Pick sessions from all historical Previous snapshots.
Presents a flat `completing-read-multiple' view of every session in the
history ring, annotated with the snapshot run time (e.g. \"3h ago\").
C-SPC marks multiple candidates; RET opens all marked sessions.
Sessions are deduplicated across snapshots by conv-key so the same
conversation shows only once (from its most recent appearance).
Calls `decknix--sidebar-restore-previous-session' for each selection."
  (interactive)
  (let* ((history (and (boundp 'decknix--sidebar-previous-history)
                       decknix--sidebar-previous-history))
         (now (float-time))
         ;; Build a flat deduplicated candidate list from the ring.
         ;; `seen-keys' tracks conv-keys (or session-ids as fallback)
         ;; so the same conversation only appears once, from its most
         ;; recent snapshot.
         (seen-keys (make-hash-table :test 'equal))
         (flat-entries nil))
    (unless history
      (user-error "No previous sessions history available"))
    (dolist (slot history)
      (let* ((ts (alist-get 'timestamp slot))
             (sessions (alist-get 'sessions slot))
             (age-str (decknix--sidebar-previous-history--age-string ts now)))
        (dolist (entry sessions)
          (let* ((ck (alist-get 'conv-key entry))
                 (sid (alist-get 'session-id entry))
                 (dedup-key (or ck (cons :sid sid))))
            (unless (gethash dedup-key seen-keys)
              (puthash dedup-key t seen-keys)
              (let* ((name (or (alist-get 'name entry) "unknown"))
                     (short (if (string-match "\\*Auggie: \\(.*\\)\\*" name)
                                (match-string 1 name) name))
                     (ws (alist-get 'workspace entry))
                     (tags (alist-get 'tags entry))
                     (ws-str (if ws
                                 (let ((abbr (abbreviate-file-name ws)))
                                   (if (string-match "/\\([^/]+\\)/?$" abbr)
                                       (match-string 1 abbr) abbr))
                               "?"))
                     (tag-str (if tags
                                  (mapconcat (lambda (tg) (concat "#" tg))
                                             tags " ")
                                ""))
                     ;; Annotate with run time so the user knows when
                     ;; this set is from.  Pad short to align annotations.
                     (label (format "%s  @%s %s" short ws-str tag-str))
                     (annotation (format "  [%s]" age-str)))
                (push (list label annotation entry) flat-entries)))))))
    (setq flat-entries (nreverse flat-entries))
    (unless flat-entries
      (user-error "No sessions in history"))
    (let* ((labels (mapcar #'car flat-entries))
           (max-label (apply #'max (mapcar #'length labels)))
           (annotator
            (eval
             `(lambda (cand)
                (when-let ((row (cl-find cand ',flat-entries
                                         :key #'car :test #'equal)))
                  (concat (make-string (- ,(+ max-label 2) (length cand)) ?\s)
                          (nth 1 row))))
             t))
           captured-selections
           (setup-fn
            (lambda ()
              (when (fboundp 'embark-select)
                (local-set-key (kbd "C-SPC") 'embark-select))
              (add-hook 'minibuffer-exit-hook
                (lambda ()
                  (when (fboundp 'embark-selected-candidates)
                    (setq captured-selections
                          (embark-selected-candidates))))
                nil t)))
           (choice
            (condition-case nil
                (let ((completion-extra-properties
                       (list :annotation-function annotator)))
                  (minibuffer-with-setup-hook setup-fn
                    (completing-read
                     "History (C-SPC=mark  RET=open  C-g=cancel): "
                     labels nil t)))
              (quit nil)))
           (chosen-labels
            (cond
             ((and captured-selections (consp captured-selections)
                   (> (length captured-selections) 0))
              captured-selections)
             ((and choice (not (string-empty-p choice)))
              (list choice))
             (t nil)))
           (to-restore
            (delq nil
                  (mapcar (lambda (lbl)
                            (nth 2 (cl-find lbl flat-entries
                                            :key #'car :test #'equal)))
                          chosen-labels))))
      (when to-restore
        (decknix--sidebar-restore-previous-session (car to-restore) t)
        (dolist (e (cdr to-restore))
          (decknix--sidebar-restore-previous-session e))
        (message "Restored %d session%s from history"
                 (length to-restore)
                 (if (= 1 (length to-restore)) "" "s"))))))

(defun decknix--sidebar-previous-history--age-string (ts now)
  "Return a human-readable age string for timestamp TS relative to NOW."
  (let ((diff (- now ts)))
    (cond ((< diff 120)    "just now")
          ((< diff 3600)   (format "%dm ago" (round (/ diff 60))))
          ((< diff 86400)  (format "%dh ago" (round (/ diff 3600))))
          ((< diff 604800) (format "%dd ago" (round (/ diff 86400))))
          (t               (format-time-string "%Y-%m-%d" (seconds-to-time ts))))))

;; -- Session transient --
(transient-define-prefix decknix-sidebar-sessions ()
  "Session operations."
  ["Sessions"
   ("s" "Search (picker)" decknix-agent-session-picker)
   ("g" "Grep"           decknix-agent-session-grep)
   ("r" "Recent"         decknix-agent-session-recent)]
  ["Previous"
   ("p" "Restore…"        decknix-sidebar-goto-previous)
   ("P" "Restore all"     decknix--sidebar-restore-all-previous)
   ("H" "History…"        decknix-sidebar-previous-history)])

;; -- Actions prefix keymap (a …) --
;; Displaced commands that gave up their top-level keys to
;; section navigation (r → Requests, w → WIP, a → actions).
(transient-define-prefix decknix-sidebar-actions ()
  "Agent actions on the session at point."
  ["Agent"
   ("r" "Restart"       agent-shell-workspace-sidebar-restart)
   ("R" "Rename"        agent-shell-workspace-sidebar-rename)
   ("k" "Discard (ends agent)" decknix-sidebar-discard-at-point)
   ("K" "Kill process only" agent-shell-workspace-sidebar-kill)
   ("d" "Delete killed" agent-shell-workspace-sidebar-delete-killed)
   ("w" "Set workspace" decknix-sidebar-set-workspace)
   ("h" "Hide"          decknix-sidebar-hide-conversation)
   ("M" "Merge conv"    decknix-sidebar-merge-conversation)
   ("m" "Set mode"      agent-shell-workspace-sidebar-set-mode)
   ("v" "Review"        decknix-sidebar-review-at-point)]
  ["Tiling"
   ("a" "Add tile"      agent-shell-workspace-tile-add)
   ("x" "Remove tile"   agent-shell-workspace-tile-remove)]
  ["Worktree"
   ("F" "Clean fork remotes" decknix--sb-act-clean-fork-remotes)])

;; -- Section navigation: item pickers --
;; Each section key opens a transient showing lettered items.

;; Letter keys for item indexing (a-z)
(defvar decknix--nav-keys
  (mapcar #'char-to-string (number-sequence ?a ?z))
  "Single-letter keys a–z for item selection in section transients.")

;; Sidebar nav transient item-command factory (PR B.38) --
;; moved out of this file into
;; agent-shell/sidebar/decknix-sidebar-nav-cmd.el, packaged as
;; `decknix-sidebar-nav-cmd-el'.  Owns the single defun
;; `decknix--nav-make-item-cmd' called from the four section
;; transients in this file (`decknix-sidebar-nav-requests-
;; consult' / `-wip-consult' / `-live-consult' / `-previous-
;; consult') to mint a transient suffix per visible row.
;; Forward declaration here so those call sites byte-compile
;; clean.
(declare-function decknix--nav-make-item-cmd
                  "decknix-sidebar-nav-cmd" (item-data action-fn))

;; -- Item action menus --
;; Uses read-char-choice after a short delay to avoid conflicts
;; with the transient exit hook / sidebar restore.

(defun decknix--nav-hub-start-review (url &optional background)
  "Start a PR review session for URL without prompting.
Auto-detects workspace and generates session name from the URL.
Prompts for workspace if auto-detection fails.
Overrides `agent-shell-display-action' to target the main window,
preventing extra splits when called from the sidebar.
When BACKGROUND is non-nil the session is spawned undisplayed: no
window is taken and the current layout is left untouched (the same
path unattended auto-review uses).  It surfaces via the sidebar /
attention indicator once ready.

When a review session for this PR already exists -- still open, or
snapshotted from a previous Emacs -- the interactive path hands off
to `decknix-agent-re-review-pr' instead of spawning a second one.
That is what makes GitHub's \"re-request review\" land back in the
session that did the first review, carrying its context, rather
than starting the PR over from scratch.  BACKGROUND keeps the old
behaviour unconditionally: unattended auto-review must not steal a
window via the re-review path's `pop-to-buffer'."
  (let ((parsed (decknix--agent-parse-pr-url url)))
    (cond
     ((not parsed) (message "Not a valid PR URL: %s" url))
     ((and (not background)
           (fboundp 'decknix-agent-re-review-pr)
           (fboundp 'decknix-agent-re-review-target)
           (let* ((needle (decknix-agent-re-review-needle
                           (alist-get 'repo parsed)
                           (alist-get 'number parsed)))
                  (route (decknix-agent-re-review-target
                          needle (alist-get 'number parsed)
                          (and (fboundp 'agent-shell-buffers)
                               (agent-shell-buffers))
                          (and (boundp 'decknix--sidebar-previous-sessions)
                               decknix--sidebar-previous-sessions))))
             (memq (car route) '(live saved))))
      (decknix-agent-re-review-pr url))
       ;; Recorded coordinates say we have reviewed this PR before, even
       ;; though no buffer name or Previous entry matched.  The route above
       ;; asks the two mutable display signals; this asks the fact.
       ((and (fboundp 'decknix--agent-conv-key-for-review-pr)
             (fboundp 'decknix--hub-review-pr-key)
             (decknix--agent-conv-key-for-review-pr
              (decknix--hub-review-pr-key (alist-get 'repo parsed)
                                          (alist-get 'number parsed))))
        (decknix-agent-re-review-pr url))
     (t
      (decknix--nav-hub-start-review-fresh url background parsed)))))

(defun decknix--review-worktree-ensure-then (owner repo number on-ready
                                                    &optional primary)
  "Resolve a review worktree for OWNER/REPO PR NUMBER, then call ON-READY.

PRIMARY, when given, is the checkout to hang the worktree off.  A clone
made moments ago passes it, because the hub's clone discovery only sees a
new clone on its next asynchronous scan.

ON-READY receives the worktree path, or nil to mean \"carry on without
one\".  Nil is passed whenever a worktree cannot be produced -- no local
clone, a fetch that fails, an add that fails -- so a review ALWAYS
launches.  Degrading to the old workspace-root behaviour costs the
Emacs-native diff (#165 step 3); refusing to launch would cost the
review, which is much worse.

Fully asynchronous: `git fetch' hits the network, and per the Emacs
AGENTS.md performance rule no interactive path may block on that.  The
session is started from the callback once the tree is on disk."
  (let* ((slug (format "%s/%s" owner repo))
         (primary (or primary
                      (and (fboundp 'decknix-hub-worktree-primary)
                           (ignore-errors (decknix-hub-worktree-primary slug)))))
         (plan (decknix--review-worktree-plan primary number)))
    (pcase (car plan)
      ('no-clone
       (funcall on-ready nil))
      ('reuse
       ;; Re-review of a PR we already have checked out.  `git worktree
       ;; add' errors on an existing path, so reuse rather than recreate.
       (funcall on-ready (cdr plan)))
      ('create
       (let ((path (cdr plan)))
         (condition-case err
             (progn
               (make-directory (file-name-directory path) t)
               (message "Preparing review worktree for %s#%s…" slug number)
               ;; Plain closures: this file is lexical-binding, so the
               ;; heredoc's `(eval `(lambda ...) t)' capture workaround is
               ;; not needed and would only obscure the chain.
               (decknix--hub-worktree-git-async
                primary (decknix--review-worktree-fetch-args number) slug
                ;; fetch ok -> add the detached worktree
                (lambda (_out)
                  (decknix--hub-worktree-git-async
                   primary (decknix--review-worktree-add-args path) slug
                   (lambda (_o) (funcall on-ready path))
                   ;; add failed -> launch without a worktree
                   (lambda (_o) (funcall on-ready nil))))
                ;; fetch failed (deleted PR ref, offline, no origin) ->
                ;; launch without a worktree rather than not at all.
                (lambda (_out) (funcall on-ready nil))))
           (error
            (message "Review worktree setup failed (%s); continuing without one"
                     (error-message-string err))
            (funcall on-ready nil))))))))

(defun decknix--review-worktree-refresh-then (owner repo number _head on-ready)
  "Move the review worktree for OWNER/REPO PR NUMBER to the PR's head.
Then call ON-READY with its path, or nil when there is none.

For a re-review: the worktree was checked out at the head that was first
reviewed, and the author has pushed since.  An existing worktree fetches
`pull/N/head' and detaches onto it, in the worktree itself (FETCH_HEAD is
per worktree); a missing one is created at the new head.  A failed fetch
or checkout (offline, a dirty tree) still calls ON-READY with the path:
the prompt tells the agent to fetch first, so the re-review is not lost.
HEAD is accepted for the record; the fetched head is the current one."
  (let* ((slug (format "%s/%s" owner repo))
         (primary (and (fboundp 'decknix-hub-worktree-primary)
                       (ignore-errors (decknix-hub-worktree-primary slug))))
         (plan (decknix--review-worktree-plan primary number)))
    (if (not (eq (car plan) 'reuse))
        (decknix--review-worktree-ensure-then owner repo number on-ready)
      (let ((path (cdr plan)))
        (condition-case err
            (decknix--hub-worktree-git-async
             path (decknix--review-worktree-fetch-args number) slug
             (lambda (_out)
               (decknix--hub-worktree-git-async
                path (decknix--review-worktree-checkout-args) slug
                (lambda (_o) (funcall on-ready path))
                (lambda (_o)
                  (message "Review worktree %s: checkout of the new head failed"
                           (file-name-nondirectory (directory-file-name path)))
                  (funcall on-ready path))))
             (lambda (_out) (funcall on-ready path)))
          (error
           (message "Review worktree refresh failed (%s)" (error-message-string err))
           (funcall on-ready path)))))))

(defun decknix--nav-hub-start-review-fresh (url background parsed &optional context)
  "Spawn a brand-new review session for URL.
The original body of `decknix--nav-hub-start-review', split out so the
reuse check above reads as a routing decision rather than a guard
wrapped around 200 lines.  PARSED is the pre-parsed PR URL alist;
BACKGROUND is as documented on the caller.  CONTEXT, when non-nil, is
appended to the review command: a re-review whose earlier session is
gone says what changed since the review this way."
  (let ((parsed parsed))
    (if (not parsed)
        (message "Not a valid PR URL: %s" url)
      (let* ((owner (alist-get 'owner parsed))
             (repo (alist-get 'repo parsed))
             (number (alist-get 'number parsed))
             (name (format "pr-%s-%s" repo number))
             (tags (list "review" repo (format "#%s" number)))
             (detected (when (fboundp 'decknix--agent-pr-detect-workspace)
                         (decknix--agent-pr-detect-workspace owner repo)))
             ;; No checkout found: a repository whose org maps to a
             ;; workspace is cloned there first rather than asking.
             (resolution (and (not detected)
                              (fboundp 'decknix-review-clone-resolve)
                              (decknix-review-clone-resolve owner repo)))
             (workspace (or detected
                            (plist-get resolution :workspace)
                            (read-directory-name
                             (format "Workspace for %s/%s: " owner repo)
                             nil nil t)))
             (params (decknix--agent-review-get-params url))
             (model (nth 0 params))
             (command (if context
                          (format "%s %s\n\n%s" (nth 1 params) url context)
                        (format "%s %s" (nth 1 params) url)))
             (provider (nth 2 params))
             (mode (nth 3 params))
             ;; Target main window to avoid sidebar splits (foreground only)
             (main (window-main-window (selected-frame))))
        (unless background
          (when (and main (window-live-p main))
            (select-window main)))
        ;; #165: check the PR head out in a worktree, so there is a real
        ;; tree to diff against.  Asynchronous (it fetches), and it yields
        ;; nil rather than failing when no worktree can be made.  The
        ;; session still STARTS in the workspace root, with the worktree
        ;; as an additional root (`decknix--review-launch-dirs'): started
        ;; in the worktree it could not see the workspace's own commands.
        (let ((start
               (lambda (&optional primary)
                 (decknix--review-worktree-ensure-then
                  owner repo number
                  (lambda (worktree)
                    (let ((dirs (decknix--review-launch-dirs workspace worktree)))
                      (decknix--agent-quickaction-start
                       name tags (car dirs) command model provider mode background
                       nil (cdr dirs)))
                    (message "Starting review%s: %s/%s#%s%s"
                             (if background " [background]" "") owner repo number
                             (if worktree
                                 (format " [worktree %s]"
                                         (file-name-nondirectory
                                          (directory-file-name worktree)))
                               "")))
                  (or primary (plist-get resolution :primary))))))
          (if (not (eq (plist-get resolution :kind) 'clone))
              (funcall start)
            (message "Cloning %s/%s into %s before reviewing…"
                     owner repo (plist-get resolution :target))
            (decknix-review-clone-ensure
             owner repo (plist-get resolution :target)
             (lambda (ok value)
               (if ok
                   (funcall start value)
                 (message "Review of %s/%s#%s not started: clone failed: %s"
                          owner repo number value)))
             (decknix-workspace-clone-args owner))))))))

;; PR B.51: `decknix--hub-review-ready-requests' and
;; `decknix--hub-review-entries' carved into
;; `decknix-hub-ready-filter' (agent-shell/hub/) alongside
;; `decknix--hub-request-ready-p' (B.50).  The reader returns the
;; ready subset of `decknix--hub-reviews'; the entry builder turns
;; that subset into the `(LABEL . ITEM)' cons cells the `r' picker
;; consumes.  Both forward-declared at the top of this file.

(defun decknix--hub-review-placement-from-char (choice)
  "Map a read-char CHOICE from the launch prompt to a placement symbol.
Returns `:split', `:replace', or `:background', or nil for quit (?q) or
any unrecognised key."
  (pcase choice
    (?s :split)
    (?r :replace)
    (?b :background)
    (_ nil)))

(defun decknix--hub-review-splits-present-p ()
  "Return non-nil when the selected frame already has splits.
Counts windows other than the minibuffer and the agent sidebar; two or
more means a foreground launch would land amid an existing layout."
  (let ((sidebar (or (bound-and-true-p agent-shell-workspace-sidebar-buffer-name)
                     "*Agent Sidebar*")))
    (>= (seq-count
         (lambda (w) (not (equal (buffer-name (window-buffer w)) sidebar)))
         (window-list nil 'no-minibuffer))
        2)))

(defun decknix--hub-review-read-placement (count &optional verb)
  "Read a review-launch placement for COUNT sessions; return a symbol or nil.
VERB labels the prompt (default \"Launch\").  When the frame already has
splits the default (RET) is `:background' so the launch does not disturb
the current layout; with a single window the default is `:split'.
Returns nil when the user quits (?q)."
  (let* ((splits (decknix--hub-review-splits-present-p))
         (default (if splits :background :split))
         (prompt (format "%s %d review%s: [s]plit [r]eplace [b]ackground [p]eople [q]uit (RET=%s) "
                         (or verb "Launch") count (if (= count 1) "" "s")
                         (if splits "background" "split")))
         (choice (read-char-choice prompt '(?s ?r ?b ?p ?q ?\r ?\n))))
    (pcase choice
      ((or ?\r ?\n) default)
      ;; `p' answers "who else is on these?" before committing to N
      ;; sessions -- the same question `p' answers on a single row, and
      ;; the one most likely to change the answer here, since a PR
      ;; somebody already approved may not be worth a session at all.
      ;; Returns `:people' rather than a placement; the caller shows the
      ;; people and re-prompts, so this is a detour, not a choice.
      (?p :people)
      (_ (decknix--hub-review-placement-from-char choice)))))

(defun decknix--hub-launch-review-items (items placement)
  "Launch review sessions for ITEMS with PLACEMENT.
PLACEMENT is one of:
  `:split'      — tile subsequent reviews side-by-side (first reuses the
                  main window),
  `:replace'    — reuse the main window for each,
  `:background' — spawn each session undisplayed (no window taken, the
                  current layout untouched); they surface via the sidebar."
  (let ((launched 0)
        (count (length items)))
    (dolist (item items)
      (let ((url (alist-get 'url item)))
        (when url
          (pcase placement
            (:background (decknix--nav-hub-start-review url t))
            (:split (if (> launched 0)
                        (decknix--nav-hub-start-review-split url)
                      (decknix--nav-hub-start-review url)))
            (_ (decknix--nav-hub-start-review url)))
          (setq launched (1+ launched))
          ;; A background burst needs no inter-spawn settle for window
          ;; placement, but keep the light stagger so several ACP bridges
          ;; don't cold-start in the same tick.
          (when (> count 1) (sit-for 0.3)))))
    (message "Launched %d review%s [%s]"
             launched (if (= launched 1) "" "s")
             (substring (symbol-name (or placement :replace)) 1))))

(defun decknix-hub-launch-reviews (arg)
  "Launch review sessions for ready PRs.

R         — pick one via consult, prompt for layout
C-u R     — launch ALL ready reviews, prompt for layout
C-u N R   — pick N via consult (embark-select to mark, RET to confirm),
    then prompt for layout
C-u C-u R — like R but filtered to @-mentioned items only.
During completion: M-m toggles @-mention, M-b toggles bots, M-s
reverses sort direction.  All three are scoped to the picker."
  (interactive "P")
  ;; Shadow the three toggle variables so M-m / M-b / M-s mutations
  ;; stay local to this picker session and never leak into the
  ;; sidebar's global filter or sort state.
  (let ((decknix--rev-mention-only (equal arg '(16)))  ;; C-u C-u
        (decknix--hub-show-bots (and (boundp 'decknix--hub-show-bots)
                                     decknix--hub-show-bots))
        (decknix--hub-requests-sort-reverse
         (and (boundp 'decknix--hub-requests-sort-reverse)
              decknix--hub-requests-sort-reverse)))
    (catch 'decknix--rev-done
      (while t
        (let ((entries (decknix--hub-review-entries
                        decknix--rev-mention-only)))
          (if (not entries)
              (progn
                (message "No review-ready requests%s"
                         (if decknix--rev-mention-only
                             " (with @-mention)" ""))
                (throw 'decknix--rev-done nil))
            (cond
             ;; C-u: launch all
             ((equal arg '(4))
              (let ((placement (decknix--hub-review-read-placement
                                (length entries) "Launch all")))
                (when placement
                  (decknix--hub-launch-review-items
                   (mapcar #'cdr entries) placement)))
              (throw 'decknix--rev-done nil))
             ;; Numeric prefix (C-u N): multi-select via embark
             ((and (integerp arg) (> arg 1))
              (let ((selected nil)
                    (remaining (mapcar #'car entries)))
                ;; Collect up to ARG selections
                (catch 'done
                  (dotimes (i arg)
                    (if (not remaining)
                        (throw 'done nil)
                      (let* ((prompt (format "Review %d/%d (%d ready): "
                                            (1+ i) arg (length remaining)))
                             (choice (completing-read prompt remaining nil t)))
                        (when choice
                          (push (cdr (assoc choice entries)) selected)
                          (setq remaining (delete choice remaining)))))))
                (setq selected (nreverse selected))
                (when selected
                  (let ((placement (decknix--hub-review-read-placement
                                    (length selected))))
                    (when placement
                      (decknix--hub-launch-review-items
                       selected placement)))))
              (throw 'decknix--rev-done nil))
             ;; No prefix (or C-u C-u): single pick with M-m / M-b toggles
             (t
              (let* ((prompt (format "Review (%d ready): "
                                     (length entries)))
                     (result (decknix--hub-completing-read-with-mention-toggle
                              prompt entries 'decknix--rev-mention-only)))
                (cond
                 ;; M-m / M-b: loop so the outer `while' rebuilds
                 ;; `entries' with the updated filter state.
                 ((eq result 'retry) nil)
                 ;; C-g / ESC: exit cleanly.
                 ((null result)
                  (throw 'decknix--rev-done nil))
                 ;; C-SPC multi-select: launch reviews for every
                 ;; marked candidate with one aggregate confirmation.
                 ((eq (car-safe result) 'multi)
                  (let* ((labels (cdr result))
                         (items (delq nil
                                      (mapcar
                                       (lambda (lbl)
                                         (cdr (assoc lbl entries)))
                                       labels)))
                         (count (length items))
                         (placement (and (> count 0)
                                         (decknix--hub-review-read-placement count))))
                    (when placement
                      (decknix--hub-launch-review-items
                       items placement)))
                  (throw 'decknix--rev-done nil))
                 ;; RET: hand off to the rich action transient so
                 ;; Review / Review (split) / Open / Browser /
                 ;; Copy URL / WIP ops are all one keypress away.
                 ;; Batch mode (C-u R, numeric prefix) keeps the
                 ;; compact [s]plit/[r]eplace prompt above.
                 (t
                  (let* ((base (cdr (assoc (car result) entries)))
                         (item (if (assq 'decknix-type base) base
                                 (cons (cons 'decknix-type 'review)
                                       base))))
                    (when item
                      (decknix--nav-hub-item-actions item))
                    (throw 'decknix--rev-done nil)))))))))))))

(defun decknix--nav-hub-start-review-background (url)
  "Start a review for URL undisplayed, reusing an earlier session if any.

The INTERACTIVE background counterpart to `decknix--nav-hub-start-review'
with BACKGROUND set.  That function deliberately bypasses re-review
routing, because it was written for UNATTENDED auto-review, where the
re-review path's `pop-to-buffer' would steal a window from whatever the
user was doing.

A background review chosen from the sidebar is a different thing: the
user asked for it, and the reason re-review exists -- the earlier agent
still holds the PR's context and the bot argument -- applies just as
much when the session is not on screen.  Bypassing it here would spawn a
second session for exactly the case re-review was built for (GitHub's
\"re-request review\" landing back on an already-reviewed PR).

So this routes the same way the foreground path does, and simply asks
each target not to display."
  (let ((parsed (decknix--agent-parse-pr-url url)))
    (cond
     ((not parsed) (message "Not a valid PR URL: %s" url))
     ((not (and (fboundp 'decknix-agent-re-review-target)
                (fboundp 'decknix-agent-re-review-send)))
      (decknix--nav-hub-start-review url t))
     (t
      (let* ((needle (decknix-agent-re-review-needle
                      (alist-get 'repo parsed) (alist-get 'number parsed)))
             (route (decknix-agent-re-review-target
                     needle (alist-get 'number parsed)
                     (and (fboundp 'agent-shell-buffers) (agent-shell-buffers))
                     (and (boundp 'decknix--sidebar-previous-sessions)
                          decknix--sidebar-previous-sessions))))
        (pcase (car route)
          ('live
           (decknix-agent-re-review-send
            (cdr route) decknix-agent-re-review-prompt t))
          ('saved
           ;; FOCUS nil: restore the snapshot without pulling it on screen.
           (decknix--sidebar-restore-previous-session (cdr route) nil)
           (decknix-agent-re-review--send-when-ready
            needle decknix-agent-re-review-prompt nil t)
           (message "Resuming saved review session for %s in the background…"
                    needle))
          (_ (decknix--nav-hub-start-review url t))))))))

(defun decknix--nav-hub-start-review-split (url)
  "Start a PR review session for URL in a new split window.
Like `decknix--nav-hub-start-review' but splits the main window so
the review appears side-by-side with the current buffer."
  (let ((parsed (decknix--agent-parse-pr-url url)))
    (if (not parsed)
        (message "Not a valid PR URL: %s" url)
      (let* ((owner (alist-get 'owner parsed))
             (repo (alist-get 'repo parsed))
             (number (alist-get 'number parsed))
             (name (format "pr-%s-%s" repo number))
             (tags (list "review" repo (format "#%s" number)))
             (detected (when (fboundp 'decknix--agent-pr-detect-workspace)
                         (decknix--agent-pr-detect-workspace owner repo)))
             (workspace (or detected
                            (read-directory-name
                             (format "Workspace for %s/%s: " owner repo)
                             nil nil t)))
             (params (decknix--agent-review-get-params url))
             (model (nth 0 params))
             (command (format "%s %s" (nth 1 params) url))
             (provider (nth 2 params))
             ;; Split the main window horizontally (side-by-side)
             (main (window-main-window (selected-frame)))
             (new-win (when (and main (window-live-p main))
                        (split-window main nil 'right)))
             (agent-shell-display-action
              (if (and new-win (window-live-p new-win))
                  (eval `(cons (lambda (buffer alist)
                                 (let ((win ,new-win))
                                   (when (window-live-p win)
                                     (window--display-buffer
                                      buffer win 'reuse alist))))
                               nil)
                        t)
                agent-shell-display-action)))
        (when (and new-win (window-live-p new-win))
          (select-window new-win))
        (decknix--agent-quickaction-start
         name tags workspace command model provider)
        (message "Starting review (split): %s/%s#%s"
                 owner repo number)))))

;; -- Hub item action transient --
;; Restores the rich sub-option menu that appears after picking an item
;; from the Requests / WIP pickers or from the sidebar RET handler.
;; The selected item is stashed in `decknix--hub-action-item' so suffix
;; commands can read it without needing closure support (default.el is
;; evaluated under dynamic binding).

(defvar decknix--hub-action-item nil
  "Hub item currently driving `decknix--hub-item-transient'.")

(defun decknix--hub-action-wip-p ()
  "Return non-nil when the current hub action item is a WIP PR."
  (eq (alist-get 'decknix-type decknix--hub-action-item) 'wip))

(defun decknix--hub-action-description ()
  "Return a short header string describing the current hub action item."
  (let* ((repo (or (alist-get 'repo decknix--hub-action-item) ""))
         (short (car (last (split-string repo "/"))))
         (number (alist-get 'number decknix--hub-action-item))
         (title (or (alist-get 'title decknix--hub-action-item) ""))
         (trim (if (> (length title) 60)
                   (concat (substring title 0 59) "…")
                 title)))
    (format "%s#%s  %s"
            (propertize short 'face 'font-lock-type-face)
            number
            (propertize trim 'face 'italic))))

(transient-define-suffix decknix--hub-action-open ()
  "Open the current hub item in Emacs (xwidget-webkit or EWW)."
  :description "Open here"
  (interactive)
  (when-let ((url (alist-get 'url decknix--hub-action-item)))
    (decknix--open-url url)))

(transient-define-suffix decknix--hub-action-browser ()
  "Open the current hub item in an external browser."
  :description "Open in browser"
  (interactive)
  (when-let ((url (alist-get 'url decknix--hub-action-item)))
    (browse-url url)))

(transient-define-suffix decknix--hub-action-copy-url ()
  "Copy the current hub item's URL to the kill ring."
  :description "Copy URL"
  (interactive)
  (when-let ((url (alist-get 'url decknix--hub-action-item)))
    (kill-new url)
    (message "Copied: %s" url)))

(transient-define-suffix decknix--hub-action-review ()
  "Start a PR review session for the current hub item."
  :description "Start review"
  (interactive)
  (when-let ((url (alist-get 'url decknix--hub-action-item)))
    (decknix--nav-hub-start-review url)))

(transient-define-suffix decknix--hub-action-review-split ()
  "Start a PR review session in a split window."
  :description "Start review (split)"
  (interactive)
  (when-let ((url (alist-get 'url decknix--hub-action-item)))
    (decknix--nav-hub-start-review-split url)))

(transient-define-suffix decknix--hub-action-review-background ()
  "Start a PR review session undisplayed, leaving the layout alone.
Bound to `B' rather than `b' only because this menu already spends `b'
on Open-in-browser; the sidebar review submenu, whose key space is free,
uses the `b' that matches the multi-select prompt."
  :description "Start review (background)"
  (interactive)
  (when-let ((url (alist-get 'url decknix--hub-action-item)))
    (decknix--nav-hub-start-review-background url)))

(transient-define-suffix decknix--hub-action-merge ()
  "Merge the current WIP PR via gh CLI."
  :description "Merge"
  (interactive)
  (decknix--hub-wip-merge
   (alist-get 'repo decknix--hub-action-item)
   (alist-get 'number decknix--hub-action-item)))

(transient-define-suffix decknix--hub-action-close ()
  "Close the current WIP PR via gh CLI."
  :description "Close"
  (interactive)
  (decknix--hub-wip-close
   (alist-get 'repo decknix--hub-action-item)
   (alist-get 'number decknix--hub-action-item)))

(transient-define-suffix decknix--hub-action-comment ()
  "Add a comment to the current WIP PR via gh CLI."
  :description "Comment"
  (interactive)
  (decknix--hub-wip-comment
   (alist-get 'repo decknix--hub-action-item)
   (alist-get 'number decknix--hub-action-item)))

(transient-define-suffix decknix--hub-action-people ()
  "Show the people on the hub item (authors, reviewers, approvers, blockers).

Mirrors `p' in the sidebar's row menus.  This transient is what the
Requests picker hands RET to, so without it the picker route was the one
path to a PR that could not answer \"who else is on this?\" -- the
question that decides whether a review is still worth starting."
  :description "People"
  (interactive)
  (let ((repo (alist-get 'repo decknix--hub-action-item))
        (number (alist-get 'number decknix--hub-action-item)))
    (if (and repo number)
        (decknix--sidebar-show-people repo number)
      (message "No PR on this item"))))

(transient-define-prefix decknix--hub-item-transient ()
  "Actions for the hub item stored in `decknix--hub-action-item'."
  [:description decknix--hub-action-description
   ["Navigate"
    ("o" decknix--hub-action-open)
    ("b" decknix--hub-action-browser)
    ("c" decknix--hub-action-copy-url)]
   ["Review"
    ("r" decknix--hub-action-review)
    ("s" decknix--hub-action-review-split)
    ("B" decknix--hub-action-review-background)]
   ["WIP"
    :if decknix--hub-action-wip-p
    ("m" decknix--hub-action-merge)
    ("l" decknix--hub-action-close)
    ("M" decknix--hub-action-comment)]
   ["Other"
    ("p" decknix--hub-action-people)]]
  [("q" "Cancel" transient-quit-all)])

(defun decknix--nav-hub-item-actions (item)
  "Show the action transient for a hub ITEM (review or WIP PR).
Defers the transient by a small delay so the picker's minibuffer is
fully torn down before the menu appears (otherwise the transient can
fight with vertico/consult cleanup and fail to display).  Selects the
main window before showing the transient so it anchors there rather
than the dedicated sidebar (where it cannot open a buffer) — matches
the pattern used by `decknix--sidebar-call-transient'.

The transient is invoked via `call-interactively' from the timer so
transient gets the interactive command context it needs; calling the
prefix as a plain function from a timer can leave the transient
unable to display."
  (setq decknix--hub-action-item item)
  (run-at-time
   0.05 nil
   (lambda ()
     (let ((main (window-main-window (selected-frame))))
       (when (and main (window-live-p main))
         (select-window main)))
     (add-hook 'transient-exit-hook
               #'decknix--sidebar-restore-after-transient)
     (call-interactively #'decknix--hub-item-transient))))

;; -- WIP PR actions via gh CLI --

(defcustom decknix--hub-pr-comment-presets
  '("@dependabot rebase"
    "@dependabot recreate"
    "@dependabot merge"
    "@dependabot squash and merge"
    "auggie review"
    "auggie review --all"
    "@copilot review"
    "please rebase on main")
  "Preset comment bodies offered by `decknix--hub-wip-comment'.
Shown as completions in the minibuffer; free-form text is always
accepted regardless of whether it matches a preset."
  :type '(repeat string)
  :group 'decknix)

(defun decknix--hub-wip-merge (repo number)
  "Merge PR NUMBER in REPO via gh CLI.
Prompts for merge method: rebase, squash, or merge commit."
  (let* ((method (read-char-choice
                  (format "Merge %s#%d: [r]ebase [s]quash [m]erge [q]uit"
                          (car (last (split-string repo "/"))) number)
                  '(?r ?s ?m ?q))))
    (pcase method
      (?q (message "Cancelled"))
      (_
       (let ((flag (pcase method
                     (?r "--rebase")
                     (?s "--squash")
                     (?m "--merge"))))
         (when (yes-or-no-p
                (format "Merge %s#%d with %s?"
                        repo number (substring flag 2)))
           (decknix--hub-gh-async
            "merge" repo number
            (list "pr" "merge" (number-to-string number)
                  "-R" repo flag "--delete-branch"))))))))

(defun decknix--hub-wip-close (repo number)
  "Close PR NUMBER in REPO via gh CLI."
  (when (yes-or-no-p (format "Close %s#%d?" repo number))
    (decknix--hub-gh-async
     "close" repo number
     (list "pr" "close" (number-to-string number)
           "-R" repo))))

(defun decknix--hub-wip-comment (repo number)
  "Add a comment to PR NUMBER in REPO via gh CLI.
Offers preset comment bodies from `decknix--hub-pr-comment-presets'
via `completing-read'; type any text to enter a free-form comment
instead.  Presets are not enforced — arbitrary input is always accepted."
  (let* ((short (car (last (split-string repo "/"))))
         (prompt (format "Comment on %s#%d: " short number))
         (body (completing-read prompt decknix--hub-pr-comment-presets
                                nil nil nil nil nil)))
    (when (and body (not (string-empty-p (string-trim body))))
      (decknix--hub-gh-async
       "comment" repo number
       (list "pr" "comment" (number-to-string number)
             "-R" repo "--body" body)))))

(defun decknix--hub-gh-async (action repo number args)
  "Run gh CLI with ARGS asynchronously for ACTION on REPO#NUMBER.
Shows result in the echo area and triggers a hub refresh on success."
  (let* ((short-repo (car (last (split-string repo "/"))))
         (label (format "%s %s#%d" action short-repo number))
         (buf-name (format " *hub-%s*" label)))
    (message "%s: running..." label)
    (let ((proc (apply #'start-process
                       buf-name buf-name "gh" args)))
      (set-process-sentinel
       proc
       (eval `(lambda (proc event)
                (let ((exit-code (process-exit-status proc))
                      (output (with-current-buffer (process-buffer proc)
                                (string-trim (buffer-string)))))
                  (if (= exit-code 0)
                      (progn
                        (message "%s: done%s" ,label
                                 (if (string-empty-p output) ""
                                   (format " — %s" output)))
                        ;; Trigger hub refresh to update sidebar
                        (when (fboundp 'decknix--hub-refresh-all)
                          (run-at-time 2 nil #'decknix--hub-refresh-all)))
                    (message "%s: failed (exit %d) %s"
                             ,label exit-code output))
                  (when (buffer-live-p (process-buffer proc))
                    (kill-buffer (process-buffer proc)))))
             t)))))

(defun decknix--nav-display-in-main (buf)
  "Display BUF in the main (non-side) window, matching sidebar RET behaviour."
  (when (buffer-live-p buf)
    ;; Update sidebar selection
    (when (boundp 'agent-shell-workspace-sidebar--selected-buffer)
      (setq agent-shell-workspace-sidebar--selected-buffer buf))
    (when (fboundp 'agent-shell-workspace--clear-finished)
      (agent-shell-workspace--clear-finished buf))
    ;; Find a non-side, non-sidebar window and display there
    (let ((target nil))
      (walk-windows
       (lambda (win)
         (when (and (not target)
                    (not (window-parameter win 'window-side))
                    (not (string= (buffer-name (window-buffer win))
                                  (or (bound-and-true-p
                                       agent-shell-workspace-sidebar-buffer-name)
                                      "*Agent Sidebar*"))))
           (setq target win)))
       nil nil)
      (when target
        (set-window-buffer target buf)
        (select-window target)))
    (when (fboundp 'agent-shell-workspace-sidebar-refresh)
      (agent-shell-workspace-sidebar-refresh))))

(defun decknix--nav-live-item-actions (buf)
  "Show an action menu for a live session buffer BUF."
  (let ((name (buffer-name buf)))
    (run-at-time 0.05 nil
      (eval `(lambda ()
               (when (buffer-live-p ,buf)
                 (let ((choice (read-char-choice
                                ,(format "%s: [s]witch [k]ill [r]estart [q]uit" name)
                                '(?s ?k ?r ?q))))
                   (pcase choice
                     (?s (decknix--nav-display-in-main ,buf))
                     (?k (when (buffer-live-p ,buf)
                           (kill-buffer ,buf)
                           (when (fboundp 'agent-shell-workspace-sidebar-refresh)
                             (agent-shell-workspace-sidebar-refresh))))
                     (?r (when (buffer-live-p ,buf)
                           (with-current-buffer ,buf
                             (when (fboundp 'agent-shell-restart)
                               (agent-shell-restart)))))
                     (?q (message "Cancelled")))))) t))))

;; -- Section: Requests --
(defun decknix--nav-requests-children (_)
  "Generate transient children for hub Requests items."
  (if (not (and (boundp 'decknix--hub-reviews) decknix--hub-reviews))
      (list (transient-parse-suffix transient--prefix
              '("q" "No requests" ignore)))
    (let* ((all-items (alist-get 'items decknix--hub-reviews))
           (filtered (seq-filter
                   (lambda (item)
                     (and (decknix--hub-item-visible-p (alist-get 'repo item))
                          ;; Use most-recent-activity time, matching sidebar render.
                          (decknix--hub-age-visible-p
                           (decknix--hub-request-activity-time item))
                          (decknix--hub-ci-visible-p item)
                          (decknix--hub-mention-visible-p item)
                          (decknix--hub-bot-visible-p item)
                          (decknix--hub-requests-attention-visible-p item)
                          (decknix--hub-requests-reviewed-visible-p item)
                          (decknix--hub-requests-conflict-visible-p item)
                          (decknix--hub-requests-draft-visible-p item)))
                   (or all-items '())))
           ;; Apply the shared sort so this transient picker matches the
           ;; sidebar's row order (newest-activity first by default).
           (items (decknix--hub-sort-requests filtered))
           (keys decknix--nav-keys))
      (append
       (cl-loop for item in items
                for key in keys
                collect
                (let* ((age (decknix--hub-format-age
                             (decknix--hub-request-activity-time item)))
                       (repo-full (or (alist-get 'repo item) ""))
                       (repo (car (last (split-string repo-full "/"))))
                       (number (alist-get 'number item))
                       (title (or (alist-get 'title item) ""))
                       (ci-str (decknix--hub-ci-icon (alist-get 'ci item)
                                                      (alist-get 'mergeable item)
                                                      repo-full))
                       (rev-str (decknix--hub-review-icon item))
                       (status-str (if (string-empty-p rev-str)
                                       ci-str
                                     (concat ci-str rev-str)))
                       (active-str (if (decknix--hub-request-has-live-session-p item)
                                       (decknix--hub-icon "◉" '(:foreground "#87d7ff"))
                                     ""))
                       (status-str (if (string-empty-p active-str)
                                       status-str
                                     (concat status-str active-str)))
                       (short (if (> (length title) 30)
                                  (concat (substring title 0 29) "…")
                                title))
                       (tagged (cons (cons 'decknix-type 'review) item))
                       (cmd (decknix--nav-make-item-cmd
                             tagged #'decknix--nav-hub-item-actions))
                       (label (format "%3s %s#%d %s %s"
                                      age repo number status-str short)))
                  ;; Tint the transient suffix label yellow when
                  ;; a live session is already reviewing this PR.
                  (decknix--hub-request-tint-active label item)
                  (transient-parse-suffix
                   transient--prefix
                   (list key label cmd))))
       (list
        ;; The nav keys are generated per row, so a pasted PR url can never
        ;; match one -- it reports "no match" and the user is stuck. This is
        ;; the verb for a PR the board does not list yet, reusing the board's
        ;; own multi-url command.
        (transient-parse-suffix transient--prefix
          '("U" "Review PR url(s)…" decknix-review-board-review-url))
        (transient-parse-suffix transient--prefix
          '("q" "Quit" transient-quit-all)))))))

;; -- Consult-based section pickers --
;; All section navigation (r, w, l, p) uses consult for filtering.

(defvar decknix--hub-picker-captured-selections nil
  "Transient capture cell for `embark-selected-candidates'.
Set by a minibuffer-exit-hook inside
`decknix--hub-completing-read-with-mention-toggle' and read back by
the caller after `completing-read' returns.  Reset at the start of
each picker invocation so stale values never leak across calls.")

(defun decknix--hub-completing-read-with-mention-toggle
    (prompt entries mention-only-var &optional ready-only-var)
  "Run `completing-read' on ENTRIES with live filter toggles.
PROMPT is the base prompt string.  MENTION-ONLY-VAR is a symbol naming
the variable that holds the current mention-only state.  READY-ONLY-VAR,
when non-nil, names a variable holding the `ready-for-review' filter
state — enabling M-r as an additional live toggle.

M-m toggles MENTION-ONLY-VAR; M-r (when enabled) toggles READY-ONLY-VAR;
M-b cycles `decknix--hub-show-bots' (hide → show → mentioned → hide);
M-s toggles `decknix--hub-requests-sort-reverse'.  Each aborts the
current completing-read and returns the sentinel symbol `retry' so the
caller can rebuild ENTRIES and re-invoke this function.

C-SPC marks the current candidate via `embark-select' (multi-select).
When selections exist on RET the function returns a `multi' result so
callers can iterate the chosen action over every selected item.

Callers should let-bind `decknix--hub-show-bots' and
`decknix--hub-requests-sort-reverse' before invoking this function so
M-b / M-s toggles stay picker-scoped and do not leak into the global
sidebar filter or sort state.

Returns one of:
  (CHOICE . MENTION-ONLY)    on a single selection,
  (multi . LABELS)           on a multi-select (>=1 marked),
  `retry'                    when any toggle was pressed,
  nil                        when the user cancelled (C-g / ESC)."
  (setq decknix--hub-picker-captured-selections nil)
  (let* ((mo (symbol-value mention-only-var))
         (ro (and ready-only-var
                  (symbol-value ready-only-var)))
         (bots (and (boundp 'decknix--hub-show-bots)
                    decknix--hub-show-bots))
         (rev (and (boundp 'decknix--hub-requests-sort-reverse)
                   decknix--hub-requests-sort-reverse))
         (hints (concat (if mo "@ " "")
                        (if ro "✓ " "")
                        (pcase bots
                          ('show      "🤖 ")
                          ('mentioned "🤖@ ")
                          (_          ""))
                        (if rev "⇅ " "")))
         (full-prompt (format "%s%s(M-m@ %sM-b🤖 M-s⇅ C-SPC✓) "
                              prompt hints
                              (if ready-only-var "M-r✓ " "")))
         (retry nil)
         ;; Plain lambdas under `lexical-binding: t' are real
         ;; closures over `retry', `mention-only-var',
         ;; `ready-only-var' and the *-fn vars below.  Do NOT wrap
         ;; them in `(eval `(lambda ...) t)' — that evaluates the
         ;; form under an empty lexical environment, so `setq retry'
         ;; would mutate a stray global instead of the outer let's
         ;; binding and the `condition-case' handler at the bottom
         ;; of this function would always observe nil → the picker
         ;; treats every toggle as a cancel and closes.
         (mention-fn
          (lambda ()
            (interactive)
            (set mention-only-var
                 (not (symbol-value mention-only-var)))
            (setq retry t)
            (abort-recursive-edit)))
         (ready-fn
          (when ready-only-var
            (lambda ()
              (interactive)
              (set ready-only-var
                   (not (symbol-value ready-only-var)))
              (setq retry t)
              (abort-recursive-edit))))
         (bot-fn
          (lambda ()
            (interactive)
            (when (and (boundp 'decknix--hub-show-bots)
                       (boundp 'decknix--hub-show-bots-cycle))
              (let* ((cycle decknix--hub-show-bots-cycle)
                     (rest (or (cdr (memq decknix--hub-show-bots cycle))
                               cycle)))
                (setq decknix--hub-show-bots (car rest))))
            (setq retry t)
            (abort-recursive-edit)))
         (sort-fn
          (lambda ()
            (interactive)
            (when (boundp 'decknix--hub-requests-sort-reverse)
              (setq decknix--hub-requests-sort-reverse
                    (not decknix--hub-requests-sort-reverse)))
            (setq retry t)
            (abort-recursive-edit)))
         ;; Attach bindings to the *existing* minibuffer map (the
         ;; one Vertico has already installed) rather than replacing
         ;; it.  Replacing the map stripped Vertico's next-line /
         ;; previous-line remaps, causing up/down to fall through
         ;; to minibuffer history navigation instead of cycling
         ;; candidates.
         (setup-fn
          (lambda ()
            (local-set-key (kbd "M-m") mention-fn)
            (when ready-fn
              (local-set-key (kbd "M-r") ready-fn))
            (local-set-key (kbd "M-b") bot-fn)
            (local-set-key (kbd "M-s") sort-fn)
            (when (fboundp 'embark-select)
              (local-set-key (kbd "C-SPC") 'embark-select))
            ;; Capture embark selections at exit time;
            ;; `embark-selected-candidates' is buffer-local
            ;; to the minibuffer so we must read it before
            ;; completing-read returns.
            (add-hook 'minibuffer-exit-hook
              (lambda ()
                (when (fboundp 'embark-selected-candidates)
                  (setq decknix--hub-picker-captured-selections
                        (embark-selected-candidates))))
              nil t))))
    (condition-case nil
        ;; Wrap the candidate labels in an unsorted completion
        ;; table so Vertico/orderless do not re-sort them — the
        ;; caller has already applied the shared
        ;; `decknix--hub-sort-requests' ordering (honouring
        ;; `decknix--hub-requests-sort-reverse', which M-s
        ;; flips ephemerally).  Without this wrapper, the
        ;; picker's display order would ignore the let-bound
        ;; sort flag even though the prompt hint correctly
        ;; reflects it.
        ;; REQUIRE-MATCH is nil (not t) so a typed value that matches no
        ;; candidate is returned verbatim — this is what lets the caller
        ;; treat a pasted PR URL that isn't in the list as an ad-hoc
        ;; review target (see the RET branch in the requests picker).
        (let ((choice (minibuffer-with-setup-hook setup-fn
                        (completing-read full-prompt
                          (decknix--agent-unsorted-table
                           (mapcar #'car entries))
                          nil nil)))
              (sel decknix--hub-picker-captured-selections))
          (setq decknix--hub-picker-captured-selections nil)
          (cond
           ;; One or more candidates marked with C-SPC.
           ((and sel (listp sel) (> (length sel) 0))
            (cons 'multi sel))
           (t (cons choice mo))))
      (quit (if retry 'retry nil)))))

(defun decknix-sidebar-nav-requests-consult (&optional mention-only limit)
  "Pick a PR review request via consult completion with filtering.
Each candidate shows age, repo, PR number, CI status, and title —
matching the sidebar rendering style.
When MENTION-ONLY is non-nil, show only @-mentioned items.
When LIMIT is a positive integer, show at most that many items.
During completion: M-m toggles @-mention, M-r toggles ready-for-review
(CI passing, not conflicting, not draft, not yet reviewed by me),
M-b toggles bot-author visibility (dependabot/renovate), M-s reverses
sort direction.  All four toggles are scoped to this picker session
and never leak into the sidebar's global filters or sort state.
Interactively: \\[universal-argument] N r limits to N items;
       \\[universal-argument] \\[universal-argument] r shows @-mentioned only."
  (interactive)
  ;; Shadow the toggle variables so M-m / M-r / M-b / M-s mutations
  ;; stay local to this picker session — the sidebar's own filter
  ;; and sort state is restored as soon as this `let' unwinds.
  ;; `decknix--sidebar-refresh-suspended' freezes sidebar re-renders
  ;; while the picker is open so 2-second timer ticks don't paint
  ;; the sidebar with the picker's local toggle state.
  (let ((decknix--sidebar-refresh-suspended t)
        (decknix--req-mention-only mention-only)
        (decknix--req-ready-only nil)
        (decknix--hub-show-bots (and (boundp 'decknix--hub-show-bots)
                                     decknix--hub-show-bots))
        (decknix--hub-requests-sort-reverse
         (and (boundp 'decknix--hub-requests-sort-reverse)
              decknix--hub-requests-sort-reverse)))
    (catch 'decknix--req-done
      (while t
        (let* ((mo decknix--req-mention-only)
               (ro decknix--req-ready-only)
               (all-items (when (boundp 'decknix--hub-reviews)
                            (alist-get 'items decknix--hub-reviews)))
               (filtered (seq-filter
                          (lambda (item)
                            (and (decknix--hub-item-visible-p (alist-get 'repo item))
                                 ;; Mirror sidebar: use most-recent-activity time
                                 ;; (updated takes precedence over created).
                                 (decknix--hub-age-visible-p
                                  (decknix--hub-request-activity-time item))
                                 (decknix--hub-ci-visible-p item)
                                 (decknix--hub-mention-visible-p item)
                                 (decknix--hub-bot-visible-p item)
                                 (decknix--hub-requests-attention-visible-p item)
                                 ;; Global sidebar filters — must match
                                 ;; `decknix--hub-render-requests' exactly so the
                                 ;; picker never shows items the sidebar hides.
                                 (decknix--hub-requests-reviewed-visible-p item)
                                 (decknix--hub-requests-conflict-visible-p item)
                                 (decknix--hub-requests-draft-visible-p item)
                                 ;; Picker-local extra filters (M-m / M-r toggles):
                                 (or (not mo)
                                     (eq (alist-get 'mentioned item) t))
                                 (or (not ro)
                                     (decknix--hub-request-ready-p item))))
                          (or all-items '())))
               ;; Apply shared sort so picker and sidebar stay aligned.
               (sorted (decknix--hub-sort-requests filtered))
               ;; Apply count limit
               (items (if (and limit (integerp limit) (> limit 0))
                          (seq-take sorted limit)
                        sorted)))
          (if (not items)
              ;; Keep the picker open with a synthetic placeholder so
              ;; the user can adjust M-m / M-r / M-b / M-s toggles or
              ;; C-g to quit — instead of the picker closing on them
              ;; the moment a filter produces zero matches.
              (let* ((entries
                      (list (cons (propertize
                                   "(no matches — M-m/M-r/M-b/M-s to adjust, C-g to quit)"
                                   'face 'font-lock-comment-face)
                                  nil)))
                     (prompt (format "Request [0%s%s]: "
                                     (if mo " @" "")
                                     (if ro " ✓" "")))
                     (result (decknix--hub-completing-read-with-mention-toggle
                              prompt entries
                              'decknix--req-mention-only
                              'decknix--req-ready-only)))
                (cond
                 ;; Toggle pressed — loop to rebuild.
                 ((eq result 'retry) nil)
                 ;; C-g / ESC — exit cleanly.
                 ((null result)
                  (throw 'decknix--req-done nil))
                 ;; RET on the placeholder — loop so the user can
                 ;; pick a toggle.
                 (t nil)))
            (let* ((entries
                    (mapcar
                     (lambda (item)
                       (let* ((age (decknix--hub-format-age
                                    (decknix--hub-request-activity-time item)))
                              (repo-full (or (alist-get 'repo item) ""))
                              (repo (car (last (split-string repo-full "/"))))
                              (number (alist-get 'number item))
                              (title (or (alist-get 'title item) ""))
                              (ci-str (decknix--hub-ci-icon
                                       (alist-get 'ci item)
                                       (alist-get 'mergeable item)
                                       repo-full))
                              (rev-str (decknix--hub-review-icon item))
                              (status-str (if (string-empty-p rev-str)
                                              ci-str
                                            (concat ci-str rev-str)))
                              ;; @-mention indicator
                              (mention-str (if (eq (alist-get 'mentioned item) t)
                                               (propertize "@"
                                                 'face '(:foreground "#d7af5f" :weight bold))
                                             ""))
                              (status-str (if (string-empty-p mention-str)
                                              status-str
                                            (concat status-str mention-str)))
                              ;; Active session indicator
                              (active-str (if (decknix--hub-request-has-live-session-p item)
                                              (propertize "◉"
                                                'face '(:foreground "#87d7ff"))
                                            ""))
                              (status-str (if (string-empty-p active-str)
                                              status-str
                                            (concat status-str active-str)))
                              ;; Age colouring matching sidebar
                              (age-face (cond
                                         ((string-match-p "d$" age)
                                          (if (>= (string-to-number age) 3)
                                              'error 'warning))
                                         (t 'font-lock-comment-face)))
                              (label (format " %3s %s#%d %s %s"
                                             (propertize age 'face age-face)
                                             (propertize (or repo "") 'face 'font-lock-type-face)
                                             number
                                             status-str
                                             title)))
                         ;; Tint the picker label yellow when a
                         ;; live session is already reviewing this PR.
                         (decknix--hub-request-tint-active label item)
                         (cons label item)))
                     items))
                   (prompt (format "Request [%d%s%s%s]: "
                                   (length items)
                                   (if (and limit (integerp limit) (> limit 0))
                                       (format " ≤%d" limit)
                                     "")
                                   (if mo " @" "")
                                   (if ro " ✓" "")))
                   (result (decknix--hub-completing-read-with-mention-toggle
                            prompt entries
                            'decknix--req-mention-only
                            'decknix--req-ready-only)))
              (cond
               ;; M-m / M-r / M-b / M-s: loop so the outer `while'
               ;; rebuilds `entries' with the updated filter state
               ;; and re-opens the picker with fresh candidates.
               ((eq result 'retry) nil)
               ;; C-g / ESC: exit cleanly.
               ((null result)
                (throw 'decknix--req-done nil))
               ;; C-SPC multi-select: launch reviews for every marked
               ;; candidate with one aggregate confirmation.
               ((eq (car-safe result) 'multi)
                (let* ((labels (cdr result))
                       (items
                        (delq nil
                              (mapcar
                               (lambda (lbl)
                                 (let ((base (cdr (assoc lbl entries))))
                                   (when base
                                     (if (assq 'decknix-type base) base
                                       (cons (cons 'decknix-type 'review)
                                             base)))))
                               labels)))
                       (count (length items))
                       (placement
                        (and (> count 0)
                             ;; `p' is a detour: show the people on every
                             ;; marked PR, then ask again.  Looping here
                             ;; rather than in the reader keeps the reader
                             ;; a pure choice.
                             (let ((answer nil))
                               (while (progn
                                        (setq answer
                                              (decknix--hub-review-read-placement count))
                                        (eq answer :people))
                                 (dolist (it items)
                                   (let ((repo (alist-get 'repo it))
                                         (number (alist-get 'number it)))
                                     (when (and repo number)
                                       (decknix--sidebar-show-people repo number)))))
                               answer))))
                  (when placement
                    (decknix--hub-launch-review-items
                     items placement)))
                (throw 'decknix--req-done nil))
               ;; RET: hand off to the rich action transient.  When the
               ;; typed text matches no candidate (REQUIRE-MATCH is nil),
               ;; treat it as an ad-hoc PR URL -- but still route it
               ;; through the SAME action transient (review / split /
               ;; open / browser) rather than launching a review
               ;; directly, so an arbitrary URL is handled identically to
               ;; a listed item.  A URL that does not parse as a PR is
               ;; reported and opens nothing.
               (t
                (let ((item (cdr (assoc (car result) entries))))
                  (cond
                   (item
                    (let ((tagged (cons (cons 'decknix-type 'review) item)))
                      (decknix--nav-hub-item-actions tagged)))
                   ((and (stringp (car result))
                         (not (string-empty-p
                               (string-trim (car result)))))
                    (let* ((url (string-trim (car result)))
                           (parsed (decknix--agent-parse-pr-url url)))
                      (if (not parsed)
                          (message "Not a valid PR URL: %s" url)
                        (let ((owner (alist-get 'owner parsed))
                              (repo (alist-get 'repo parsed))
                              (number (alist-get 'number parsed)))
                          (decknix--nav-hub-item-actions
                           (list (cons 'decknix-type 'review)
                                 (cons 'url url)
                                 (cons 'repo (format "%s/%s" owner repo))
                                 (cons 'number number)
                                 (cons 'title (format "%s#%s" repo number))))))))))
                (throw 'decknix--req-done nil))))))))))

(defun decknix-sidebar-nav-wip-consult ()
  "Pick a WIP PR via consult completion with filtering."
  (interactive)
  (let* ((data (when (boundp 'decknix--hub-wip) decknix--hub-wip))
         (all-repos (when data (alist-get 'repos data)))
         (entries nil))
    ;; Flatten repos → PRs into a single list of labelled entries
    (dolist (repo-entry all-repos)
      (let* ((repo-full (or (alist-get 'repo repo-entry) ""))
             (repo (car (last (split-string repo-full "/")))))
        (when (decknix--hub-item-visible-p repo-full)
          (dolist (pr (alist-get 'prs repo-entry))
            (when (and (decknix--hub-age-visible-p (alist-get 'updated pr))
                       (decknix--hub-wip-attention-visible-p pr))
              (let* ((number (alist-get 'number pr))
                     (title (or (alist-get 'title pr) ""))
                     (pr-state (or (alist-get 'state pr) "OPEN"))
                     (merged-p (string= pr-state "MERGED"))
                     (ci (alist-get 'ci pr))
                     (mergeable (alist-get 'mergeable pr))
                     (ci-str (if merged-p
                                (decknix--hub-icon "⏣" 'font-lock-constant-face)
                              (decknix--hub-ci-icon ci mergeable repo-full)))
                     (rev-str (unless merged-p
                                (decknix--hub-wip-review-icon pr)))
                     (reply-str (unless merged-p
                                  (decknix--hub-wip-reply-icon pr)))
                     (status-str (concat ci-str
                                         (or rev-str "")
                                         (or reply-str "")))
                     (age (decknix--hub-format-age
                           (or (alist-get 'merged_at pr)
                               (alist-get 'updated pr))))
                     (label (format "%3s %s#%d %s %s"
                                   age repo number status-str title))
                     (tagged (append
                              (list (cons 'decknix-type 'wip)
                                    (cons 'repo repo-full))
                              pr)))
                (push (cons label tagged) entries)))))))
    (if (not entries)
        (message "No WIP items")
      (setq entries (nreverse entries))
      (let* ((choice (completing-read "WIP: "
                       (mapcar #'car entries) nil t))
             (item (cdr (assoc choice entries))))
        (when item
          (decknix--nav-hub-item-actions item))))))

(defun decknix-sidebar-nav-live-consult ()
  "Pick a live agent-shell session via consult completion."
  (interactive)
  (let* ((buffers (seq-filter #'buffer-live-p
                              (when (fboundp 'agent-shell-buffers)
                                (agent-shell-buffers))))
         (entries
          (mapcar
           (lambda (buf)
             (let* ((name (buffer-name buf))
                    (short (replace-regexp-in-string
                            "\\`\\*[^:]*: *\\|\\*\\'" "" name))
                    ;; Add workspace info for disambiguation
                    (ws (when (buffer-live-p buf)
                          (with-current-buffer buf
                            (abbreviate-file-name default-directory))))
                    (label (if ws
                               (format "%s  @%s" short
                                       (if (string-match "/\\([^/]+\\)/?$" ws)
                                           (match-string 1 ws) ws))
                             short)))
               (cons label buf)))
           buffers)))
    (if (not entries)
        (message "No live sessions")
      (let* ((choice (completing-read "Live: "
                       (mapcar #'car entries) nil t))
             (buf (cdr (assoc choice entries))))
        (when buf
          (decknix--nav-live-item-actions buf))))))

(defun decknix--sidebar-previous-build-entries ()
  "Return an alist of (LABEL . ENTRY) for the current previous sessions.
Filters out sessions already live; dedupes by conv-key."
  (let* ((live-bufs (seq-filter #'buffer-live-p
                                (when (fboundp 'agent-shell-buffers)
                                  (agent-shell-buffers))))
         (live-sids (mapcar #'decknix--agent-buffer-session-id live-bufs))
         (live-conv-keys
          (delq nil
                (mapcar (lambda (b)
                          (with-current-buffer b
                            (and (bound-and-true-p decknix--agent-conv-key)
                                 decknix--agent-conv-key)))
                        live-bufs)))
         (prev (decknix--sidebar-previous-dedupe
                (seq-filter
                 (lambda (e)
                   (let ((sid (alist-get 'session-id e))
                         (ck (alist-get 'conv-key e)))
                     (and (not (member sid live-sids))
                          (not (and ck (member ck live-conv-keys))))))
                 (or decknix--sidebar-previous-sessions '())))))
    (mapcar
     (lambda (entry)
       (let* ((name (or (alist-get 'name entry) "unknown"))
              (short (if (string-match "\\*Auggie: \\(.*\\)\\*" name)
                         (match-string 1 name) name))
              (ws (alist-get 'workspace entry))
              (tags (alist-get 'tags entry))
              (ws-str (if ws
                          (let ((abbr (abbreviate-file-name ws)))
                            (if (string-match "/\\([^/]+\\)/?$" abbr)
                                (match-string 1 abbr) abbr))
                        "?"))
              (tag-str (if tags
                           (mapconcat (lambda (tg) (concat "#" tg)) tags " ")
                         ""))
              (label (format "%s  @%s %s" short ws-str tag-str)))
         (cons label entry)))
     prev)))

(defun decknix-sidebar-nav-previous-consult ()
  "Pick one or more previous sessions to restore.
C-SPC marks additional candidates via embark; RET restores all marked
(or just the highlighted one).  M-RET restores ALL sessions listed
without selecting any individually.  C-g cancels."
  (interactive)
  (let ((entries (decknix--sidebar-previous-build-entries)))
    (if (not entries)
        (message "No previous sessions")
      (let* (captured-selections
             (all-labels (mapcar #'car entries))
             (setup-fn
              (lambda ()
                (when (fboundp 'embark-select)
                  (local-set-key (kbd "C-SPC") 'embark-select))
                ;; M-RET: mark all entries and exit — restores every session.
                (local-set-key (kbd "M-RET")
                               (lambda ()
                                 (interactive)
                                 (setq captured-selections all-labels)
                                 (exit-minibuffer)))
                (add-hook 'minibuffer-exit-hook
                  (lambda ()
                    (when (and (fboundp 'embark-selected-candidates)
                               (null captured-selections))
                      (setq captured-selections
                            (embark-selected-candidates))))
                  nil t)))
             (choice
              (condition-case nil
                  (minibuffer-with-setup-hook setup-fn
                    (completing-read
                     "Restore previous (C-SPC=mark  RET=open  M-RET=all  C-g=cancel): "
                     all-labels nil t))
                (quit nil)))
             (labels
              (cond
               ((and captured-selections (consp captured-selections)
                     (> (length captured-selections) 0))
                captured-selections)
               ((and choice (not (string-empty-p choice)))
                (list choice))
               (t nil)))
             (to-restore
              (delq nil
                    (mapcar (lambda (lbl) (cdr (assoc lbl entries)))
                            labels))))
        (when to-restore
          (decknix--sidebar-restore-previous-session (car to-restore) t)
          (dolist (entry (cdr to-restore))
            (decknix--sidebar-restore-previous-session entry))
          (message "Restored %d session%s"
                   (length to-restore)
                   (if (= 1 (length to-restore)) "" "s")))))))

(transient-define-prefix decknix-sidebar-nav-requests-keys ()
  "Pick a PR review request via shortcut keys."
  [:class transient-column
   :setup-children decknix--nav-requests-children])

;; -- Section: WIP --
(defun decknix--nav-wip-children (_)
  "Generate transient children for hub WIP items."
  (if (not (and (boundp 'decknix--hub-wip) decknix--hub-wip))
      (list (transient-parse-suffix transient--prefix
              '("q" "No WIP items" ignore)))
    (let* ((all-repos (alist-get 'repos decknix--hub-wip))
           (repos (seq-filter
                   (lambda (r)
                     (and (decknix--hub-item-visible-p (alist-get 'repo r))
                          (seq-some
                           (lambda (pr)
                             (and (decknix--hub-age-visible-p (alist-get 'updated pr))
                                  (decknix--hub-wip-attention-visible-p pr)))
                           (alist-get 'prs r))))
                   (or all-repos '())))
           (keys decknix--nav-keys)
           (idx 0)
           (children nil))
      ;; Flatten: repo headers (visual) + PR items (selectable)
      (dolist (repo-entry repos)
        (let* ((repo-full (or (alist-get 'repo repo-entry) ""))
               (repo (car (last (split-string repo-full "/")))))
          (dolist (pr (seq-filter
                       (lambda (pr)
                         (and (decknix--hub-age-visible-p (alist-get 'updated pr))
                              (decknix--hub-wip-attention-visible-p pr)))
                       (alist-get 'prs repo-entry)))
            (when (< idx (length keys))
              (let* ((key (nth idx keys))
                     (number (alist-get 'number pr))
                     (title (or (alist-get 'title pr) ""))
                     (ci-str (decknix--hub-ci-icon (alist-get 'ci pr)
                                                   (alist-get 'mergeable pr)
                                                   repo-full))
                     (rev-str (decknix--hub-wip-review-icon pr))
                     (reply-str (decknix--hub-wip-reply-icon pr))
                     (status-str (concat ci-str rev-str reply-str))
                     (age (decknix--hub-format-age
                           (alist-get 'updated pr)))
                     (short (if (> (length title) 28)
                                (concat (substring title 0 27) "…")
                              title))
                     (tagged (append
                              (list (cons 'decknix-type 'wip)
                                    (cons 'repo repo-full))
                              pr))
                     (cmd (decknix--nav-make-item-cmd
                           tagged #'decknix--nav-hub-item-actions)))
                (push (transient-parse-suffix
                       transient--prefix
                       (list key
                             (format "%3s %s#%d %s %s"
                                     age repo number status-str short)
                             cmd))
                      children)
                (setq idx (1+ idx)))))))
      (append (nreverse children)
              (list (transient-parse-suffix transient--prefix
                      '("q" "Quit" transient-quit-all)))))))

(transient-define-prefix decknix-sidebar-nav-wip ()
  "Pick a WIP PR."
  [:class transient-column
   :setup-children decknix--nav-wip-children])

;; -- Section: Live sessions --
(defun decknix--nav-live-children (_)
  "Generate transient children for live agent-shell sessions."
  (let* ((buffers (seq-filter #'buffer-live-p
                              (when (fboundp 'agent-shell-buffers)
                                (agent-shell-buffers))))
         (keys decknix--nav-keys))
    (if (null buffers)
        (list (transient-parse-suffix transient--prefix
                '("q" "No live sessions" ignore)))
      (append
       (cl-loop for buf in buffers
                for key in keys
                collect
                (let* ((name (buffer-name buf))
                       ;; Strip *Auggie: prefix and trailing *
                       (short (replace-regexp-in-string
                               "\\`\\*[^:]*: *\\|\\*\\'" "" name))
                       (short (if (> (length short) 35)
                                  (concat (substring short 0 34) "…")
                                short))
                       (cmd (decknix--nav-make-item-cmd
                             buf #'decknix--nav-live-item-actions)))
                  (transient-parse-suffix
                   transient--prefix
                   (list key short cmd))))
       (list (transient-parse-suffix transient--prefix
               '("q" "Quit" transient-quit-all)))))))

(transient-define-prefix decknix-sidebar-nav-live ()
  "Pick a live agent session."
  [:class transient-column
   :setup-children decknix--nav-live-children])

;; -- Section: Previous sessions --
(defun decknix--nav-previous-children (_)
  "Generate transient children for previous (restorable) sessions."
  (let* ((live-bufs (seq-filter #'buffer-live-p
                                (when (fboundp 'agent-shell-buffers)
                                  (agent-shell-buffers))))
         (live-sids (mapcar #'decknix--agent-buffer-session-id
                             live-bufs))
         (prev (seq-filter
                (lambda (e)
                  (not (member (alist-get 'session-id e) live-sids)))
                (or decknix--sidebar-previous-sessions '())))
         (keys decknix--nav-keys))
    (if (null prev)
        (list (transient-parse-suffix transient--prefix
                '("q" "No previous sessions" ignore)))
      (append
       (list (transient-parse-suffix transient--prefix
               (list "A" "Restore all"
                     #'decknix--sidebar-restore-all-previous)))
       (cl-loop for entry in prev
                for key in keys
                collect
                (let* ((name (or (alist-get 'name entry) "unknown"))
                       (short (if (string-match "\\*Auggie: \\(.*\\)\\*" name)
                                  (match-string 1 name)
                                name))
                       (short (if (> (length short) 35)
                                  (concat (substring short 0 34) "…")
                                short))
                       (cmd (decknix--nav-make-item-cmd
                             entry #'decknix--nav-previous-item-actions)))
                  (transient-parse-suffix
                   transient--prefix
                   (list key
                         (propertize short 'face 'font-lock-comment-face)
                         cmd))))
       (list (transient-parse-suffix transient--prefix
               '("q" "Quit" transient-quit-all)))))))

(transient-define-prefix decknix-sidebar-nav-previous ()
  "Pick a previous session to restore."
  [:class transient-column
   :setup-children decknix--nav-previous-children])

;; -- Sidebar → transient helper --
;; Now that isolation no longer redirects transient buffers, the
;; transient renders fine from the sidebar.  We just need to
;; re-focus the sidebar after the transient exits.

(defun decknix--sidebar-restore-after-transient ()
  "One-shot hook: re-focus the sidebar after a transient exits.
Also resumes sidebar refreshes that `decknix--sidebar-call-transient'
suspended for the duration of the transient — without this clear
the sidebar would freeze permanently after any RET / a / T menu."
  (remove-hook 'transient-exit-hook #'decknix--sidebar-restore-after-transient)
  ;; Always clear the suspend flag, even if we exit through
  ;; an unusual code path (C-g, error in a suffix, etc.).
  (setq decknix--sidebar-refresh-suspended nil)
  (when (and (fboundp 'agent-shell-workspace--in-agents-tab-p)
             (agent-shell-workspace--in-agents-tab-p))
    ;; Re-show sidebar if it was somehow destroyed
    (when (fboundp 'agent-shell-workspace-sidebar-show)
      (agent-shell-workspace-sidebar-show))
    ;; Focus the sidebar
    (when-let ((sw (get-buffer-window
                    agent-shell-workspace-sidebar-buffer-name)))
      (select-window sw)))
  ;; Run a single refresh so the sidebar catches up on anything
  ;; that changed while suspended (new live session, mention
  ;; cleared, hub data updated).
  (when (fboundp 'agent-shell-workspace-sidebar-refresh)
    (ignore-errors (agent-shell-workspace-sidebar-refresh))))

(defun decknix--sidebar-call-transient (cmd)
  "Invoke transient CMD from the main window to preserve the sidebar.
Selects the main window so transient anchors there and any buffer
changes (e.g., session resume) land in the main area instead of
trying to split the dedicated sidebar.  The isolation advice above
ensures the transient buffer is allowed in the Agents tab (so the
sidebar no longer collapses on tab-switch).

Sets `decknix--sidebar-refresh-suspended' for the lifetime of the
transient so 2-second refresh ticks and hub file-notify callbacks
do not redraw the sidebar (and reset point to top-left) while a
row's Action Menu is open — `decknix--sidebar-restore-after-transient'
clears the flag and triggers a single catch-up refresh on exit."
  ;; Select the main window so transient and its actions display there
  (let ((main (window-main-window (selected-frame))))
    (when (and main (window-live-p main))
      (select-window main)))
  ;; Freeze the sidebar.  call-interactively returns immediately
  ;; once the transient is set up — the modal interaction lives
  ;; on the transient state machine, so we cannot use a `let'
  ;; binding here; the exit hook is responsible for clearing.
  (setq decknix--sidebar-refresh-suspended t)
  (add-hook 'transient-exit-hook #'decknix--sidebar-restore-after-transient)
  (call-interactively cmd))

;; -- Dispatch commands for section keys --
(defun decknix-sidebar-goto-requests (arg)
  "Navigate to hub Requests items via consult.
With \\[universal-argument] N, show at most N items.
With \\[universal-argument] \\[universal-argument], show @-mentioned only."
  (interactive "P")
  (if (and (fboundp 'decknix--hub-has-data-p) (decknix--hub-has-data-p))
      (let ((mention-only (equal arg '(16)))  ;; C-u C-u
            (limit (and (integerp arg) arg)))  ;; C-u N
        (decknix-sidebar-nav-requests-consult mention-only limit))
    (message "Hub: no data — enable with decknix.services.hub.enable = true")))

(defun decknix-sidebar-goto-wip ()
  "Navigate to hub WIP items via consult."
  (interactive)
  (if (and (fboundp 'decknix--hub-has-data-p) (decknix--hub-has-data-p))
      (decknix-sidebar-nav-wip-consult)
    (message "Hub: no data — enable with decknix.services.hub.enable = true")))

(defun decknix-sidebar-goto-live ()
  "Navigate to live sessions via consult."
  (interactive)
  (decknix-sidebar-nav-live-consult))

(defun decknix-sidebar-goto-previous ()
  "Navigate to previous (restorable) sessions via consult."
  (interactive)
  (if decknix--sidebar-previous-sessions
      (decknix-sidebar-nav-previous-consult)
    (message "No previous sessions")))

;; == Unified RET dispatcher (#123) ==
;; RET on any actionable row opens a row-specific action transient
;; (Action Menu).  M-RET / C-u RET runs the row's primary action
;; directly (typically "open URL").  Hub rows are routed via
;; `decknix-hub-type'; non-hub rows (sessions, headers) fall through
;; to the existing `agent-shell-workspace-sidebar-goto' handler.
;; See `specs/sidebar-ret.md' §3.2.1, §3.3.

(defvar decknix--sidebar-action-context nil
  "Alist of `decknix-hub-*' text properties for the active row.
Set by `decknix-sidebar-ret' immediately before invoking a row
transient; suffixes read it via `decknix--sidebar-action-prop'.")

(defun decknix--sidebar-row-context ()
  "Return an alist of `decknix-hub-*' properties at line beginning.
Returns nil when the row carries no hub properties (e.g. a session,
section header, or workspace sub-header)."
  (let* ((pos (line-beginning-position))
         (type (get-text-property pos 'decknix-hub-type)))
    (when type
      (let (ctx)
        (dolist (prop '(decknix-hub-type
                        decknix-hub-url
                        decknix-hub-repo
                        decknix-hub-number
                        decknix-hub-branch
                        decknix-hub-sha
                        decknix-hub-linked-kind
                        decknix-hub-pr-state
                        decknix-hub-ci-status
                        decknix-hub-deploy-url
                        decknix-hub-head-repo
                        decknix-hub-head-branch
                        decknix-hub-conv-key
                        decknix-hub-jira-key
                        decknix-hub-jira-status))
          (let ((v (get-text-property pos prop)))
            (when v (push (cons prop v) ctx))))
        ctx))))

(defun decknix--sidebar-action-prop (key)
  "Return KEY from the active row's context alist."
  (alist-get key decknix--sidebar-action-context))

(defun decknix--sidebar-action-description ()
  "One-line label for the active row, used as the transient header."
  (let* ((repo (decknix--sidebar-action-prop 'decknix-hub-repo))
         (num  (decknix--sidebar-action-prop 'decknix-hub-number))
         (jk   (decknix--sidebar-action-prop 'decknix-hub-jira-key))
         (br   (decknix--sidebar-action-prop 'decknix-hub-branch))
         (url  (decknix--sidebar-action-prop 'decknix-hub-url)))
    (cond
     (jk (format "Task %s" jk))
     ((and repo num) (format "%s#%s" repo num))
     ((and repo br)  (format "%s @ %s" repo br))
     (url url)
     (t "(unknown row)"))))

;; -- Concrete suffixes (verbs with backing implementations) --

(transient-define-suffix decknix--sb-act-open ()
  "Open the row's URL in xwidget/EWW."
  :description "Open here"
  (interactive)
  (let ((url (decknix--sidebar-action-prop 'decknix-hub-url)))
    (if url (decknix--open-url url) (message "No URL"))))

(transient-define-suffix decknix--sb-act-browser ()
  "Open the row's URL in the system browser."
  :description "Open in browser"
  (interactive)
  (let ((url (decknix--sidebar-action-prop 'decknix-hub-url)))
    (if url (browse-url url) (message "No URL"))))

(transient-define-suffix decknix--sb-act-copy-url ()
  "Copy the row's URL to the kill-ring."
  :description "Copy URL"
  (interactive)
  (let ((url (decknix--sidebar-action-prop 'decknix-hub-url)))
    (if url (progn (kill-new url) (message "Copied: %s" url))
      (message "No URL"))))

(transient-define-suffix decknix--sb-act-review ()
  "Start an agent review session for the row's PR URL."
  :description "Start review session"
  (interactive)
  (let ((url (decknix--sidebar-action-prop 'decknix-hub-url)))
    (if (and url (fboundp 'decknix--nav-hub-start-review))
        (decknix--nav-hub-start-review url)
      (message "No URL"))))

(transient-define-suffix decknix--sb-act-review-split ()
  "Start a review session in a split window."
  :description "Start review (split)"
  (interactive)
  (let ((url (decknix--sidebar-action-prop 'decknix-hub-url)))
    (if (and url (fboundp 'decknix--nav-hub-start-review-split))
        (decknix--nav-hub-start-review-split url)
      (message "No URL"))))

(transient-define-suffix decknix--sb-act-review-background ()
  "Start a review session undisplayed, leaving the current layout alone.
The multi-select launcher (`decknix-hub-launch-reviews') has offered
`[b]ackground' since it existed, but reviewing ONE PR -- the far more
common case -- could only replace the main window or split it.  Same
underlying spawn as the `:background' placement there; it surfaces in
the sidebar when it is ready."
  :description "Start review (background)"
  (interactive)
  (let ((url (decknix--sidebar-action-prop 'decknix-hub-url)))
    (if (and url (fboundp 'decknix--nav-hub-start-review-background))
        (decknix--nav-hub-start-review-background url)
      (message "No URL"))))

(transient-define-suffix decknix--sb-act-merge ()
  "Merge the active PR via gh CLI."
  :description "Merge"
  (interactive)
  (let ((repo (decknix--sidebar-action-prop 'decknix-hub-repo))
        (num  (decknix--sidebar-action-prop 'decknix-hub-number)))
    (if (and repo num (fboundp 'decknix--hub-wip-merge))
        (decknix--hub-wip-merge repo num)
      (message "No PR context"))))

(transient-define-suffix decknix--sb-act-close ()
  "Close the active PR via gh CLI."
  :description "Close"
  (interactive)
  (let ((repo (decknix--sidebar-action-prop 'decknix-hub-repo))
        (num  (decknix--sidebar-action-prop 'decknix-hub-number)))
    (if (and repo num (fboundp 'decknix--hub-wip-close))
        (decknix--hub-wip-close repo num)
      (message "No PR context"))))

(transient-define-suffix decknix--sb-act-comment ()
  "Add a comment to the active PR/issue via gh CLI."
  :description "Comment"
  (interactive)
  (let ((repo (decknix--sidebar-action-prop 'decknix-hub-repo))
        (num  (decknix--sidebar-action-prop 'decknix-hub-number)))
    (if (and repo num (fboundp 'decknix--hub-wip-comment))
        (decknix--hub-wip-comment repo num)
      (message "No PR context"))))

(transient-define-suffix decknix--sb-act-copy-jira-key ()
  "Copy the active task's Jira key to the kill-ring."
  :description "Copy Jira key"
  (interactive)
  (let ((k (decknix--sidebar-action-prop 'decknix-hub-jira-key)))
    (if k (progn (kill-new k) (message "Copied: %s" k))
      (message "No Jira key"))))

(transient-define-suffix decknix--sb-act-unlink ()
  "Unlink this PR / repo from its owning agent session."
  :description "Unlink from session"
  (interactive)
  (let* ((conv-key (decknix--sidebar-action-prop 'decknix-hub-conv-key))
         (url      (decknix--sidebar-action-prop 'decknix-hub-url))
         (type     (decknix--sidebar-action-prop 'decknix-hub-type))
         (branch   (decknix--sidebar-action-prop 'decknix-hub-branch)))
    (cond
     ((not conv-key)
      (message "Row not associated with a session"))
     ((eq type 'linked-repo)
      (when (fboundp 'decknix--agent-unlink-repo)
        (decknix--agent-unlink-repo conv-key url branch)))
     (t
      (when (fboundp 'decknix--agent-unlink-pr)
        (decknix--agent-unlink-pr conv-key url))))))

;; -- Stub suffixes (verbs pending follow-up issues) --
;; Placeholders preserve the spec's stable menu shape so the
;; transient layout doesn't shift when each verb lands.

(defmacro decknix--sb-stub (name desc &optional issue)
  "Define a placeholder transient suffix NAME with DESC.
ISSUE, when supplied, is appended as `(#NNN)' to the echo-area
message so users can find the tracking ticket."
  `(transient-define-suffix ,name ()
     :description ,desc
     (interactive)
     (message "%s — pending%s"
              ,desc
              ,(if issue (format " (#%s)" issue) ""))))

(decknix--sb-stub decknix--sb-act-investigate    "Start investigate session")
(decknix--sb-stub decknix--sb-act-review-comment "Review-comment on PR")
(decknix--sb-stub decknix--sb-act-jump-ci        "Jump to CI run")
(decknix--sb-stub decknix--sb-act-jump-deploy    "Jump to deploy")
(decknix--sb-stub decknix--sb-act-transition     "Transition status")
(decknix--sb-stub decknix--sb-act-align-jira     "Align Jira with code")
(decknix--sb-stub decknix--sb-act-analyze        "Analyze (AI)")
(decknix--sb-stub decknix--sb-act-spec           "Define/update spec")
(decknix--sb-stub decknix--sb-act-reveal         "Reveal in Sessions picker")

;; -- Inapt-if predicates (dim, don't hide, per spec §3.1) --

(defun decknix--sb-act-deploy-absent-p ()
  "Non-nil when the active row has no deploy URL (D verb dimmed)."
  (not (decknix--sidebar-action-prop 'decknix-hub-deploy-url)))

(defun decknix--sb-act-not-authored-p ()
  "Non-nil when the active linked PR is not authored by the user."
  (not (eq (decknix--sidebar-action-prop 'decknix-hub-linked-kind)
           'authored)))

;; -- Five hub-row transients (spec §3.2.1) --

(transient-define-prefix decknix-sidebar-request-menu ()
  "Action menu for a Requests row (PR review awaiting me).
Per spec §3.7, review verbs (`r s c R') and the worktree submenu
live under the uppercase category keys `R Review…' / `W Worktree…'
— a one-tap step costs +1 keypress vs. the pre-§3.7 layout but
unifies the menu with the sidebar-global `R W S' fast-paths.
`M comment' mirrors the Task menu so quick comments (dependabot rebase,
auggie review, etc.) are one tap from any PR row."
  [:description decknix--sidebar-action-description
   ["Navigate"
    ("o" decknix--sb-act-open)
    ("b" decknix--sb-act-browser)
    ("c" decknix--sb-act-copy-url)]
   ["Submenus"
    ("R" decknix--sb-act-review-submenu)
    ("W" decknix--sb-act-worktree)]
   ["Direct"
    ("M" decknix--sb-act-comment)]
   ["Pipeline"
    ("C" decknix--sb-act-jump-ci)]
   ["Other"
    ("L" decknix--sb-act-reveal)
    ("p" decknix--sb-act-people)]]
  [("q" "Cancel" transient-quit-all)])

(transient-define-prefix decknix-sidebar-wip-menu ()
  "Action menu for a WIP row (my open PR).
Per spec §3.7, review verbs and the worktree submenu live under
the uppercase category keys `R Review…' / `W Worktree…'.
`M comment' mirrors the Task and Request menus for quick PR comments."
  [:description decknix--sidebar-action-description
   ["Navigate"
    ("o" decknix--sb-act-open)
    ("b" decknix--sb-act-browser)
    ("c" decknix--sb-act-copy-url)]
   ["Submenus"
    ("R" decknix--sb-act-review-submenu)
    ("W" decknix--sb-act-worktree)]
   ["Status"
    ("m" decknix--sb-act-merge)
    ("x" decknix--sb-act-close)
    ("M" decknix--sb-act-comment)]
   ["Pipeline"
    ("C" decknix--sb-act-jump-ci)
    ("D" decknix--sb-act-jump-deploy
     :inapt-if decknix--sb-act-deploy-absent-p)]
   ["Other"
    ("L" decknix--sb-act-reveal)
    ("p" decknix--sb-act-people)]]
  [("q" "Cancel" transient-quit-all)])

(transient-define-prefix decknix-sidebar-task-menu ()
  "Action menu for a Tasks row (Jira issue).
Per spec §3.7, `i investigate' graduated into `S Session…'.  The
spec verb moved from uppercase `S' to lowercase `s' to free `S'
for the Session category key.  `M comment' stays at top level
because Tasks have no Review submenu to receive it."
  [:description decknix--sidebar-action-description
   ["Navigate"
    ("o" decknix--sb-act-open)
    ("b" decknix--sb-act-browser)
    ("c" decknix--sb-act-copy-url)]
   ["Submenus"
    ("S" decknix--sb-act-session-submenu)]
   ["Direct"
    ("M" decknix--sb-act-comment)]
   ["Jira"
    ("k" decknix--sb-act-copy-jira-key)
    ("t" decknix--sb-act-transition)
    ("A" decknix--sb-act-align-jira)
    ("y" decknix--sb-act-analyze)
    ("s" decknix--sb-act-spec)]]
  [("q" "Cancel" transient-quit-all)])

(transient-define-prefix decknix-sidebar-linked-pr-menu ()
  "Action menu for a linked PR row (under a session).
Per spec §3.7, review verbs (`r s c R') and unlink (`u') graduated
into `R Review…' and `S Session…'.  Worktree moved from `w' to
the canonical uppercase `W'."
  [:description decknix--sidebar-action-description
   ["Navigate"
    ("o" decknix--sb-act-open)
    ("b" decknix--sb-act-browser)
    ("c" decknix--sb-act-copy-url)]
   ["Submenus"
    ("R" decknix--sb-act-review-submenu)
    ("W" decknix--sb-act-worktree)
    ("S" decknix--sb-act-session-submenu)]
   ["Status"
    ("m" decknix--sb-act-merge
     :inapt-if decknix--sb-act-not-authored-p)
    ("x" decknix--sb-act-close
     :inapt-if decknix--sb-act-not-authored-p)
    ("M" decknix--sb-act-comment)]
   ["Pipeline"
    ("C" decknix--sb-act-jump-ci)
    ("D" decknix--sb-act-jump-deploy
     :inapt-if decknix--sb-act-deploy-absent-p)]
   ["Other"
    ("L" decknix--sb-act-reveal)
    ("p" decknix--sb-act-people)]]
  [("q" "Cancel" transient-quit-all)])

(transient-define-prefix decknix-sidebar-linked-repo-menu ()
  "Action menu for a linked repo row (under a session).
Per spec §3.7, `i investigate' and `u unlink' graduated into
`S Session…'; worktree moved from `w' to `W'."
  [:description decknix--sidebar-action-description
   ["Navigate"
    ("o" decknix--sb-act-open)
    ("b" decknix--sb-act-browser)
    ("c" decknix--sb-act-copy-url)]
   ["Submenus"
    ("W" decknix--sb-act-worktree)
    ("S" decknix--sb-act-session-submenu)]
   ["Pipeline"
    ("C" decknix--sb-act-jump-ci)
    ("D" decknix--sb-act-jump-deploy
     :inapt-if decknix--sb-act-deploy-absent-p)]
   ["Other"
    ("L" decknix--sb-act-reveal)
    ("p" decknix--sb-act-people)]]
  [("q" "Cancel" transient-quit-all)])

;; -- Worktree submenu (#129; spec §3.6.4) --
;; Surfaces the registry from #128 as a stable-shape transient.
;; All 8 verbs are always rendered; verbs that don't apply for the
;; current `(repo, branch, state)' are dimmed via `:inapt-if'.

(defun decknix--sb-act-wt-repo ()
  "Return canonical \"owner/repo\" for the active row, or nil."
  (let ((r (or (decknix--sidebar-action-prop 'decknix-hub-head-repo)
               (decknix--sidebar-action-prop 'decknix-hub-repo))))
    (when (and r (stringp r))
      (decknix--hub-worktree-canonical-repo r))))

(defun decknix--sb-act-wt-branch ()
  "Return the branch the active row points at, or nil."
  (or (decknix--sidebar-action-prop 'decknix-hub-head-branch)
      (decknix--sidebar-action-prop 'decknix-hub-branch)))

(defun decknix--sb-act-wt-primary ()
  "Return the primary clone path for the active row's repo, or nil."
  (let ((repo (decknix--sb-act-wt-repo)))
    (and repo (decknix-hub-worktree-primary repo))))

(defun decknix--sb-act-wt-path ()
  "Return the worktree path for the active (repo, branch), or nil."
  (let ((repo (decknix--sb-act-wt-repo))
        (branch (decknix--sb-act-wt-branch)))
    (and repo branch (decknix-hub-worktree-find repo branch))))

(defun decknix--sb-act-wt-state ()
  "Return one of `in-worktree', `primary-head', `branch-ref-only',
or `no-clone' for the active row.  `branch-ref-only' covers the case
where the clone exists but the branch isn't checked out anywhere
locally; the registry only tracks worktrees, so this is a reasonable
fallback (a more accurate detector would shell out to
`git rev-parse --verify' but that is deferred to #130)."
  (let* ((repo (decknix--sb-act-wt-repo))
         (branch (decknix--sb-act-wt-branch))
         (primary (and repo (decknix-hub-worktree-primary repo)))
         (worktrees (and repo (decknix-hub-worktree-list repo)))
         (wt (and branch (cdr (assoc branch worktrees)))))
    (cond
     ((not primary) 'no-clone)
     ((and wt (file-equal-p wt primary)) 'primary-head)
     (wt 'in-worktree)
     (t 'branch-ref-only))))

(defun decknix--sb-act-wt-sibling-path (primary branch)
  "Compute the sibling worktree layout path for PRIMARY @ BRANCH.
Layout: <primary-parent>/<primary-basename>-worktrees/<sanitised-branch>.
Slashes in BRANCH are replaced with dashes so nested branch names
(e.g. feature/foo) don't create extra directory levels."
  (when (and primary branch)
    (let* ((primary (directory-file-name (expand-file-name primary)))
           (parent (file-name-directory primary))
           (base (file-name-nondirectory primary))
           (safe-branch (replace-regexp-in-string "/" "-" branch)))
      (expand-file-name
       (concat base "-worktrees/" safe-branch)
       parent))))

(defun decknix--sb-act-wt-sessions-using (path)
  "Return list of (CONV-KEY . WORKSPACE) where workspace = PATH.
Walks `agent-sessions.json' so the interlock survives Emacs restarts
(live-only would miss saved sessions that haven't been resumed yet)."
  (let ((target (file-name-as-directory (expand-file-name path)))
        (out nil))
    (condition-case nil
        (let* ((store (decknix--agent-tags-read))
               (convs (and store
                           (decknix--agent-tags-conversations store))))
          (when convs
            (maphash
             (lambda (k entry)
               (let ((ws (and (hash-table-p entry)
                              (gethash "workspace" entry))))
                 (when (and ws (stringp ws)
                            (file-equal-p
                             (file-name-as-directory
                              (expand-file-name ws))
                             target))
                   (push (cons k ws) out))))
             convs)))
      (error nil))
    out))

;; -- Inapt predicates --

(defun decknix--sb-act-wt-no-worktree-p ()
  "Non-nil when the active (repo, branch) has no worktree.
Used for verbs that operate on an existing worktree: o, x, r, c."
  (null (decknix--sb-act-wt-path)))

(defun decknix--sb-act-wt-no-clone-p ()
  "Non-nil when the active row's repo has no local clone.
Used for verbs that need a clone: n, p, d, s (s only when no clone
*and* no worktree — but with no clone there's nowhere to create one)."
  (null (decknix--sb-act-wt-primary)))

(defun decknix--sb-act-wt-create-disabled-p ()
  "Non-nil when `n' Create worktree should be dimmed.
Disabled when there is no clone OR when the branch already has a
worktree (no point creating it again)."
  (or (decknix--sb-act-wt-no-clone-p)
      (decknix--sb-act-wt-path)))

(defun decknix--sb-act-wt-no-context-p ()
  "Non-nil when the active row has no (repo, branch) context.
Used to dim every verb on rows that don't carry head-repo/head-branch
properties yet (rare — most hub rows do, but e.g. headers wouldn't)."
  (or (null (decknix--sb-act-wt-repo))
      (null (decknix--sb-act-wt-branch))))

;; -- Async wrappers (git and decknix wt CLI) --

(defun decknix--wt-cli-async (args on-success)
  "Run `decknix wt ARGS' asynchronously.
ARGS is a list of strings (e.g. '(\"prune\" \"--repo\" \"owner/repo\")).
ON-SUCCESS is a function of one argument (stdout string) called on
exit-0.  Errors are reported via `message'."
  (let ((buf (generate-new-buffer " *decknix-wt*")))
    (condition-case err
        (let ((proc (apply #'make-process
                           :name "decknix-wt"
                           :buffer buf
                           :connection-type 'pipe
                           :command (append (list "decknix" "wt") args)
                           nil)))
          (set-process-sentinel
           proc
           (lambda (proc _event)
             (when (memq (process-status proc) '(exit signal))
               (let* ((code (process-exit-status proc))
                      (out (when (buffer-live-p (process-buffer proc))
                             (with-current-buffer (process-buffer proc)
                               (buffer-string)))))
                 (unwind-protect
                     (cond
                      ((zerop code)
                       (when on-success
                         (funcall on-success (or out ""))))
                      (t
                       (message "decknix wt %s failed (%d): %s"
                                (car args) code
                                (string-trim (or out "")))))
                   (when (buffer-live-p (process-buffer proc))
                     (kill-buffer (process-buffer proc)))))))))
      (error
       (when (buffer-live-p buf) (kill-buffer buf))
       (message "decknix wt spawn error: %s" (error-message-string err))))))

(defun decknix--hub-worktree-git-async (primary args repo on-success &optional on-failure)
  "Run `git -C PRIMARY ARGS' asynchronously for REPO.
On exit-0 invokes ON-SUCCESS (a function of one argument: stdout).
On non-zero exit invokes ON-FAILURE, when given, with the same argument;
without it the failure is only reported via `message' as before.

ON-FAILURE exists because a caller CHAINING these calls (review worktree
setup fetches, then adds) would otherwise stall silently forever on the
first failing step -- there would be no callback to continue or fall
back from.  Optional, so existing single-shot callers are unaffected."
  (let* ((primary (expand-file-name primary))
         (buf (generate-new-buffer " *hub-worktree-git*")))
    (condition-case err
        (let ((proc (apply #'make-process
                           :name (format "hub-wt-git-%s" repo)
                           :buffer buf
                           :connection-type 'pipe
                           :command (append (list "git" "-C" primary)
                                            args)
                           nil)))
          (set-process-sentinel
           proc
           (eval `(lambda (proc _event)
                    (when (memq (process-status proc) '(exit signal))
                      (let* ((code (process-exit-status proc))
                             (out (when (buffer-live-p
                                         (process-buffer proc))
                                    (with-current-buffer
                                        (process-buffer proc)
                                      (buffer-string)))))
                        (unwind-protect
                            (cond
                             ((zerop code)
                              (when ',on-success
                                (funcall ,on-success
                                         (or out ""))))
                             (t
                              (message "git %s failed (%d): %s"
                                       ',(car args) code
                                       (string-trim
                                        (or out "")))
                              (when ',on-failure
                                (funcall ,on-failure (or out "")))))
                          (when (buffer-live-p
                                 (process-buffer proc))
                            (kill-buffer (process-buffer proc)))
                          (decknix-hub-worktree-registry-refresh
                           ,repo)))))
                 t)))
      (error
       (when (buffer-live-p buf) (kill-buffer buf))
       (message "git spawn error: %s" (error-message-string err))))))

;; -- Suffixes (the 8 worktree verbs) --

(transient-define-suffix decknix--sb-act-wt-open ()
  "Open the worktree directory in dired."
  :description "Open worktree"
  :inapt-if #'decknix--sb-act-wt-no-worktree-p
  (interactive)
  (let ((path (decknix--sb-act-wt-path)))
    (if path
        (dired (expand-file-name path))
      (message "No worktree for this branch — press n to create one"))))

(transient-define-suffix decknix--sb-act-wt-new ()
  "Create a new worktree for the active (repo, branch).
Layout: <primary>-worktrees/<branch>.  Branch name is taken from the
active row; minibuffer prompt confirms the branch and target path."
  :description "Create worktree"
  :inapt-if #'decknix--sb-act-wt-create-disabled-p
  (interactive)
  (let* ((repo (decknix--sb-act-wt-repo))
         (branch (decknix--sb-act-wt-branch))
         (primary (decknix--sb-act-wt-primary))
         (default-path (decknix--sb-act-wt-sibling-path primary branch))
         (path (read-file-name
                (format "Worktree for %s @ %s: " repo branch)
                (file-name-directory default-path)
                nil nil
                (file-name-nondirectory default-path))))
    (when (file-exists-p path)
      (user-error "Path already exists: %s" path))
    (make-directory (file-name-directory path) t)
    (decknix--hub-worktree-git-async
     primary
     (list "worktree" "add" (expand-file-name path) branch)
     repo
     (eval `(lambda (_out)
              (message "Worktree created: %s" ,path))
           t))))

(transient-define-suffix decknix--sb-act-wt-session ()
  "Start an agent session rooted at the worktree.
If no worktree exists yet, create one first (sibling layout) and
start the session in the resulting path."
  :description "Start session in worktree"
  :inapt-if #'decknix--sb-act-wt-no-clone-p
  (interactive)
  (let* ((repo (decknix--sb-act-wt-repo))
         (branch (decknix--sb-act-wt-branch))
         (primary (decknix--sb-act-wt-primary))
         (existing (decknix--sb-act-wt-path)))
    (cond
     (existing
      (decknix--agent-quickaction-start
       (format "%s-%s"
               (replace-regexp-in-string "/" "-" repo)
               (replace-regexp-in-string "/" "-" branch))
       (list (replace-regexp-in-string "/" "-" branch))
       existing nil))
     (t
      (let ((path (decknix--sb-act-wt-sibling-path primary branch)))
        (when (file-exists-p path)
          (user-error "Path already exists: %s" path))
        (make-directory (file-name-directory path) t)
        (decknix--hub-worktree-git-async
         primary
         (list "worktree" "add" (expand-file-name path) branch)
         repo
         (eval `(lambda (_out)
                  (decknix--agent-quickaction-start
                   ,(format "%s-%s"
                            (replace-regexp-in-string "/" "-" repo)
                            (replace-regexp-in-string "/" "-" branch))
                   ',(list (replace-regexp-in-string "/" "-" branch))
                   ,path nil))
               t)))))))

(transient-define-suffix decknix--sb-act-wt-remove ()
  "Remove the worktree for the active (repo, branch).
Aborts if any saved session's workspace points at the worktree.
Prefix arg overrides the dirty/session guard via `git worktree remove --force'."
  :description "Remove (files only)"
  :inapt-if #'decknix--sb-act-wt-no-worktree-p
  (interactive)
  (let* ((repo (decknix--sb-act-wt-repo))
         (primary (decknix--sb-act-wt-primary))
         (path (decknix--sb-act-wt-path))
         (force current-prefix-arg)
         (sessions (decknix--sb-act-wt-sessions-using path)))
    (cond
     ((and sessions (not force))
      (message "Aborted: %d session(s) use this workspace; C-u x to force"
               (length sessions)))
     ((not (yes-or-no-p (format "Remove worktree %s? " path))) nil)
     (t
      (decknix--hub-worktree-git-async
       primary
       (append (list "worktree" "remove")
               (when force (list "--force"))
               (list (expand-file-name path)))
       repo
       (eval `(lambda (_out)
                (message "Worktree removed: %s" ,path))
             t))))))

(transient-define-suffix decknix--sb-act-wt-prune ()
  "Full sweep (sweep branch/dir/metadata) for the active row."
  :description "Prune (sweep branch/dir/metadata)"
  :inapt-if #'decknix--sb-act-wt-no-worktree-p
  (interactive)
  (let ((path (decknix--sb-act-wt-path))
        (branch (decknix--sb-act-wt-branch)))
    (decknix--wt-run-prune-sweep (list path)
                                (format "Prune worktree %s [%s] (sweep branch/dir/metadata)? " path branch))))

(transient-define-suffix decknix--sb-act-wt-prune-metadata ()
  "Prune dead worktree metadata for the active row's repo."
  :description "Prune metadata only"
  :inapt-if #'decknix--sb-act-wt-no-clone-p
  (interactive)
  (let ((repo (decknix--sb-act-wt-repo)))
    (if (or current-prefix-arg (yes-or-no-p (format "Prune dead worktree metadata for %s? " repo)))
        (decknix--wt-cli-async (list "wt" "prune-metadata" "--repo" repo)
                              (lambda (out) (message "Prune %s: %s" repo (string-trim (or out "")))))
      (message "Cancelled"))))

(transient-define-suffix decknix--sb-act-wt-reveal ()
  "Show git status for the worktree (or the primary clone if none).
Uses `magit-status' when available; falls back to `vc-dir' otherwise."
  :description "Status summary"
  :inapt-if #'decknix--sb-act-wt-no-clone-p
  (interactive)
  (let* ((path (or (decknix--sb-act-wt-path)
                   (decknix--sb-act-wt-primary))))
    (cond
     ((not path) (message "No clone for this repo"))
     ((fboundp 'magit-status) (magit-status (expand-file-name path)))
     (t (vc-dir (expand-file-name path))))))

(transient-define-suffix decknix--sb-act-wt-status ()
  "Show uncommitted changes for the worktree (or primary clone if none).
Uses `magit-diff-working-tree' when magit is available, falling back to
a `git status --short' read-only buffer.  Complements `r' which opens
the full `magit-status' interface."
  :description "Diff working tree"
  :inapt-if #'decknix--sb-act-wt-no-clone-p
  (interactive)
  (let* ((path (or (decknix--sb-act-wt-path)
                   (decknix--sb-act-wt-primary))))
    (cond
     ((not path) (message "No clone for this repo"))
     ((fboundp 'magit-diff-working-tree)
      (let ((default-directory (expand-file-name path)))
        (magit-diff-working-tree)))
     (t
      (let ((buf (get-buffer-create "*decknix-wt-status*")))
        (with-current-buffer buf
          (let ((inhibit-read-only t))
            (erase-buffer)
            (call-process "git" nil buf nil
                          "-C" (expand-file-name path)
                          "status" "--short")
            (read-only-mode 1)
            (goto-char (point-min))))
        (display-buffer buf))))))

(transient-define-suffix decknix--sb-act-wt-copy ()
  "Copy the worktree path to the kill-ring."
  :description "Copy worktree path"
  :inapt-if #'decknix--sb-act-wt-no-worktree-p
  (interactive)
  (let ((path (decknix--sb-act-wt-path)))
    (if path
        (let ((expanded (expand-file-name path)))
          (kill-new expanded)
          (message "Copied: %s" expanded))
      (message "No worktree for this branch"))))

;; -- Header + transient --

(defun decknix--sb-act-wt-description ()
  "Header label for the worktree submenu: `repo @ branch — <state>'."
  (let* ((repo (decknix--sb-act-wt-repo))
         (branch (decknix--sb-act-wt-branch))
         (state (decknix--sb-act-wt-state))
         (state-str
          (pcase state
            ('in-worktree     "in worktree")
            ('primary-head    "primary HEAD")
            ('branch-ref-only "branch ref only")
            ('no-clone        "no local clone")
            (_                "unknown"))))
    (cond
     ((and repo branch) (format "%s @ %s — %s" repo branch state-str))
     (repo (format "%s — %s" repo state-str))
     (t "Worktree (no repo context)"))))

(transient-define-suffix decknix--sb-act-clean-fork-remotes ()
  "Clean orphan fork remotes from all live clones.
Prefix arg runs `--dry-run' (shows what would be removed without acting)."
  :description "Fork remotes: remove stale ones"
  (interactive)
  (let* ((dry-run current-prefix-arg)
         (args (append (list "clean-fork-remotes")
                       (when dry-run (list "--dry-run")))))
    (if (or dry-run
            (yes-or-no-p "Remove orphan fork remotes from all live clones? "))
        (decknix--wt-cli-async
         args
         (lambda (out)
           (let ((trimmed (string-trim (or out ""))))
             (if (string-empty-p trimmed)
                 (message "Clean fork remotes: nothing to remove")
               (message "Clean fork remotes:\n%s" trimmed)))))
      (message "Cancelled"))))

;; -- Cross-worktree hygiene transient (spec §3.6.11) --
;;
;; Three read-only / confirmation-gated verbs surface the "what's safe
;; to delete?" audit workflow across ALL repos — not just the one the
;; active sidebar row happens to resolve.
;;
;; Implementation note: `decknix--hyg-audit' and `decknix--hyg-orphans'
;; surface their output in a dedicated *decknix wt …* buffer rather than
;; the minibuffer so multi-line reports are readable.  `decknix--hyg-prune-all'
;; uses message so the result stays ephemeral (it's a short summary).

(defun decknix--hyg-display-output (buf-name out)
  "Show OUT in a buffer named BUF-NAME, or echo a no-results notice."
  (let ((trimmed (string-trim (or out ""))))
    (if (string-empty-p trimmed)
        (message "%s: nothing to report" buf-name)
      (with-current-buffer (get-buffer-create buf-name)
        (let ((inhibit-read-only t))
          (erase-buffer)
          (insert trimmed)
          (ansi-color-apply-on-region (point-min) (point-max))
          (special-mode)
          (goto-char (point-min)))
        (display-buffer (current-buffer))))))

(transient-define-suffix decknix--hyg-audit ()
  "Dry-run report: stale / dirty / orphan-fork / branch-deleted-upstream.
Calls `decknix wt audit'; output appears in *decknix wt audit* buffer."
  :description "Audit: every worktree's state (report)"
  (interactive)
  (message "Running audit…")
  (decknix--wt-cli-async
   (list "audit")
   (lambda (out)
     (decknix--hyg-display-output "*decknix wt audit*" out))))

(transient-define-suffix decknix--hyg-orphans ()
  "List worktrees whose upstream branch has been deleted.
Calls `decknix wt orphans'; output appears in *decknix wt orphans* buffer."
  :description "Orphans: branch gone upstream (report)"
  (interactive)
  (message "Checking for orphan branches…")
  (decknix--wt-cli-async
   (list "orphans")
   (lambda (out)
     (decknix--hyg-display-output "*decknix wt orphans*" out))))

(transient-define-suffix decknix--hyg-clean ()
  "Remove old clean merged worktrees via `decknix wt clean'.
Prompts for the age threshold in days (default 7).  Requires
--apply to actually delete; prefix arg runs a --dry-run preview first.
The underlying CLI skips any worktree that is dirty, has live session
activity, or whose branch is not fully merged (§3.6.6 interlock)."
  :description "Old merged: in main and idle N days"
  (interactive)
  (let* ((dry-run current-prefix-arg)
         (days (read-number
                (if dry-run
                    "Dry-run: remove worktrees inactive for N days: "
                  "Remove clean merged worktrees inactive for N days: ")
                7))
         (args (append (list "clean" "--older-than" (format "%dd" days))
                       (unless dry-run (list "--apply")))))
    (if (or dry-run
            (yes-or-no-p
             (format "Remove clean merged worktrees older than %d days? "
                     days)))
        (decknix--wt-cli-async
         args
         (lambda (out)
           (let ((trimmed (string-trim (or out ""))))
             (if (string-empty-p trimmed)
                 (message "Clean: nothing to remove")
               (message "Clean:\n%s" trimmed)))))
      (message "Cancelled"))))

(declare-function decknix--wt-run-prune-sweep "decknix-worktree-picker")

(transient-define-suffix decknix--hyg-sweep ()
  "Full sweep of all stale worktrees (dir + branch + metadata + remotes)."
  :description "Sweep: branch in main or gone upstream"
  (interactive)
  (decknix--wt-run-prune-sweep nil "Sweep all stale worktrees (merged/orphan)? "))

(transient-define-suffix decknix--hyg-prune-all ()
  "Prune dead worktree metadata across all repos."
  :description "Metadata: forget worktrees deleted from disk"
  (interactive)
  (if (or current-prefix-arg (yes-or-no-p "Prune all dead worktree metadata? "))
      ;; Not '("wt" ...): the runner already prefixes `decknix wt', so this
      ;; ran `decknix wt wt prune-metadata' and failed every time.
      (decknix--wt-cli-async '("prune-metadata")
                            (lambda (out) (message "Prune: %s" (string-trim (or out "")))))
    (message "Cancelled")))


(defun decknix--hyg-finished-render (plan)
  "Return the preview text for PLAN, the parsed `decknix wt finished --json'."
  (let ((home (expand-file-name "~/")))
    (mapconcat
     (lambda (section)
       (let ((rows (seq-filter (lambda (p) (equal (alist-get 'action (alist-get 'decision p)) (car section)))
                               plan)))
         (when rows
           (concat (format "%s (%d)\n" (cdr section) (length rows))
                   (mapconcat (lambda (p)
                                (format "  %-62s %s"
                                        (string-replace home "~/" (alist-get 'path p))
                                        (alist-get 'reason (alist-get 'decision p))))
                              rows "\n")
                   "\n\n"))))
     '(("remove" . "Remove") ("keep" . "Keep, because something would be lost")
       ("skip" . "Not finished, or no PR"))
     "")))

(transient-define-suffix decknix--hyg-finished ()
  "Remove worktrees whose PR is merged or closed, after a preview.

The other verbs judge a worktree by git alone and missed both kinds of
finished work: review worktrees sit on a detached HEAD with no branch to
test, and a squash- or rebase-merged or closed PR of your own never shows
as merged into main.  Of 34 worktrees, 14 were finished and every other
verb kept them.  This asks GitHub for each PR\'s state instead, keeps
anything with uncommitted changes, commits not in the PR, or a live
session, and shows the whole plan before removing anything."
  :description "Finished work: PR merged or closed"
  (interactive)
  (message "Checking each worktree's PR on GitHub…")
  (decknix--wt-cli-async
   (list "finished" "--json")
   (lambda (out)
     (let* ((data (ignore-errors
                    (json-parse-string out :object-type 'alist :array-type 'list
                                       :null-object nil :false-object nil)))
            (plan (alist-get 'plan data))
            (n (seq-count (lambda (p) (equal "remove" (alist-get 'action (alist-get 'decision p))))
                          plan)))
       (decknix--hyg-display-output "*decknix wt finished*" (decknix--hyg-finished-render plan))
       (if (zerop n)
           (message "Finished work: nothing to remove")
         (if (yes-or-no-p (format "Remove the %d finished worktree(s) listed? " n))
             (decknix--wt-cli-async
              (list "finished" "--apply" "--json")
              (lambda (out2)
                (let* ((r (ignore-errors
                            (json-parse-string out2 :object-type 'alist :array-type 'list
                                               :null-object nil :false-object nil)))
                       (fails (alist-get 'failures r)))
                  (when (fboundp 'decknix--hub-wt-audit-refresh)
                    (ignore-errors (decknix--hub-wt-audit-refresh)))
                  (message "Removed %s worktree(s)%s" (alist-get 'removed r)
                           (if fails (format "; %d failed: %s" (length fails) (car fails)) "")))))
           (message "Cancelled")))))))

(transient-define-prefix decknix-worktree-hygiene ()
  "Cross-worktree hygiene transient (spec §3.6.11).
Read-only verbs (a, o) produce reports; mutating verbs (p, c, f)
gate on a C-u dry-run or yes-or-no-p prompt.
Also accessible as `M-x decknix-worktree-hygiene' from any buffer."
  ["Clean up"
   ("d" decknix--hyg-finished)
   ("p" decknix--hyg-sweep)
   ("c" decknix--hyg-clean)
   ("M" decknix--hyg-prune-all)
   ("f" decknix--sb-act-clean-fork-remotes)]
  ["Look first"
   ("a" decknix--hyg-audit)
   ("o" decknix--hyg-orphans)
   ("s" "Pick worktrees by hand…" decknix-worktree-picker)]
  [("q" "Cancel" transient-quit-all)])

(transient-define-prefix decknix-sidebar-worktree-menu ()
  "Worktree submenu (#129; spec §3.6.4).
Eight verbs with stable layout; verbs that don't apply for the
current `(repo, branch, state)' are dimmed via `:inapt-if'.
Press H to open the cross-repo hygiene transient (spec §3.6.11)."
  [:description decknix--sb-act-wt-description
   ["Worktree"
    ("o" decknix--sb-act-wt-open)
    ("n" decknix--sb-act-wt-new)
    ("s" decknix--sb-act-wt-session)
    ("x" decknix--sb-act-wt-prune)
    ("X" decknix--sb-act-wt-remove)]
   ["Inspect"
    ("r" decknix--sb-act-wt-reveal)
    ("d" decknix--sb-act-wt-status)
    ("c" decknix--sb-act-wt-copy)
    ("p" decknix--sb-act-wt-prune-metadata)]]
  [("H" "Hygiene…" decknix-worktree-hygiene)
   ("q" "Cancel" transient-quit-all)])

(transient-define-suffix decknix--sb-act-worktree ()
  "Open the worktree submenu for the active row."
  :description "Worktree…"
  :inapt-if #'decknix--sb-act-wt-no-context-p
  (interactive)
  (decknix--sidebar-call-transient #'decknix-sidebar-worktree-menu))

;; -- People: authors / requested reviewers / approvers / blockers --
;; Forward-declared (not `require'd) so a sibling package sharing this src
;; dir — e.g. decknix-worktree-picker — byte-compiles this file without
;; pulling the dep.  The runtime `(require 'decknix-hub-people)' lives in
;; the heredoc, where the workspace package's other requires live.
(declare-function decknix--hub-people-find-item "decknix-hub-people"
                  (repo number review-items wip-repos))
(declare-function decknix--hub-people-lines "decknix-hub-people" (item))
(defvar decknix--hub-reviews)
(defvar decknix--hub-wip)

(defvar decknix--sidebar-people-lines nil
  "Display lines for `decknix-sidebar-people-menu'.
Set by `decknix--sidebar-show-people' immediately before the transient
is raised; the transient reads it to build its description.")

(defun decknix--sidebar-people-description ()
  "Return the people block for the People transient's heading."
  (if decknix--sidebar-people-lines
      (concat (mapconcat #'identity decknix--sidebar-people-lines "\n")
              "\n\n(copied to kill-ring)")
    "No people data"))

(transient-define-prefix decknix-sidebar-people-menu ()
  "Who is involved on the active PR row.
Read-only: the heading carries the information and the only verb is
dismissal, so this never steals the window the way the previous
`display-buffer' presentation did."
  [:description decknix--sidebar-people-description
   [("q" "Close" transient-quit-all)]])

(defun decknix--sidebar-show-people (repo number)
  "Show who is involved on REPO#NUMBER, from live hub data.
Shows authors (a PR may have several), requested reviewers, approvers, and
blockers — resolved from the Reviews items or the WIP repos, so it works
for Requests, WIP, and worktree linked-PR rows alike."
  (if (not (and repo number))
      (message "No PR on this row")
    (let* ((item (decknix--hub-people-find-item
                  repo number
                  (and (boundp 'decknix--hub-reviews)
                       (alist-get 'items decknix--hub-reviews))
                  (and (boundp 'decknix--hub-wip)
                       (alist-get 'repos decknix--hub-wip))))
           (lines (decknix--hub-people-lines item)))
      (if (not lines)
          (message
           "No people data for %s#%s — refresh the hub (older cache may lack it)"
           repo number)
        ;; Shown as a transient rather than a buffer.  `display-buffer'
        ;; hands the window off to `display-buffer-alist', which under
        ;; tab-bar happily reuses a window on ANOTHER TAB -- so asking who
        ;; is on a PR could yank you out of the tab you were working in.
        ;; A transient draws in its own popup, leaves the window
        ;; configuration and the selected window alone, and dismisses on
        ;; `q' -- the same "tell me, don't move me" behaviour as
        ;; `decknix-agent-session-info' (C-c s i).
        ;;
        ;; The full text also goes to the kill-ring, again mirroring
        ;; C-c s i: a popup cannot be selected from, and handles are the
        ;; part you actually want to paste into Slack or a review.
        ;; Called directly rather than through
        ;; `decknix--sidebar-call-transient': that helper selects the main
        ;; window so a verb's buffer changes land outside the dedicated
        ;; sidebar, but this menu has no verbs -- selecting another window
        ;; would be the very focus change we are removing.  Point stays
        ;; exactly where it was; the popup draws over the bottom.
        (setq decknix--sidebar-people-lines lines)
        (kill-new (mapconcat #'identity lines "\n"))
        (decknix-sidebar-people-menu)))))

(transient-define-suffix decknix--sb-act-people ()
  "Show the people on the active PR row (authors, reviewers, approvers, blockers)."
  :description "People"
  (interactive)
  (decknix--sidebar-show-people
   (decknix--sidebar-action-prop 'decknix-hub-repo)
   (decknix--sidebar-action-prop 'decknix-hub-number)))

;; -- Category submenus (Magit-inspired; spec §3.7) --
;;
;; The Action Menu (RET) advertises uppercase category keys
;; — `R Review… / W Worktree… / S Session…' — that mirror
;; the sidebar-global section keys (`r w l p s').  Pressing
;; the uppercase letter at the sidebar-global level (without
;; opening the Action Menu first) routes straight to the
;; row's matching submenu, giving power users a one-tap path
;; while RET stays the discoverable hub for everyone else.
;;
;; The submenus inherit `decknix--sidebar-action-context'
;; from the dispatching command (RET-via-row-menu or the
;; sidebar-global `R W S' handlers), so suffixes always have
;; a populated context regardless of entry point.

(defun decknix--sb-act-review-rows-p ()
  "Non-nil when the active row supports review verbs."
  (memq (decknix--sidebar-action-prop 'decknix-hub-type)
        '(review wip wip-placeholder linked-pr)))

(defun decknix--sb-act-no-review-p ()
  "Inapt predicate: dim Review submenu entry on rows without review."
  (not (decknix--sb-act-review-rows-p)))

(defun decknix--sb-act-session-rows-p ()
  "Non-nil when the active row supports session verbs.
Phase 1 covers `unlink' (linked-pr/linked-repo) and `investigate'
(task/linked-repo).  Phase 2 will add link/move-to-session for
review/wip rows; until then those rows have no session verbs."
  (memq (decknix--sidebar-action-prop 'decknix-hub-type)
        '(task linked-pr linked-repo)))

(defun decknix--sb-act-no-session-p ()
  "Inapt predicate: dim Session submenu entry on rows without session verbs."
  (not (decknix--sb-act-session-rows-p)))

(defun decknix--sb-act-not-task-p ()
  "Non-nil when the active row is not a task (for `i' investigate)."
  (not (eq (decknix--sidebar-action-prop 'decknix-hub-type) 'task)))

(defun decknix--sb-act-not-linked-p ()
  "Non-nil when the active row is not linked to a session."
  (not (decknix--sidebar-action-prop 'decknix-hub-conv-key)))

(transient-define-prefix decknix-sidebar-review-menu ()
  "Review submenu (spec §3.7).
Five verbs with stable layout; the whole menu is meaningful only
on rows that carry a PR URL (Request, WIP, WIP-placeholder, Linked
PR).  Sidebar-global `R' and the in-menu `R Review…' entry both
route here.

`b' mirrors the `[b]ackground' placement the multi-select launcher
offers, so reviewing one PR and reviewing five have the same set of
placements available."
  [:description decknix--sidebar-action-description
   ["Review"
    ("r" decknix--sb-act-review)
    ("s" decknix--sb-act-review-split)
    ("b" decknix--sb-act-review-background)
    ("c" decknix--sb-act-comment)
    ("R" decknix--sb-act-review-comment)]]
  [("q" "Cancel" transient-quit-all)])

(transient-define-suffix decknix--sb-act-review-submenu ()
  "Open the review submenu for the active row."
  :description "Review…"
  :inapt-if #'decknix--sb-act-no-review-p
  (interactive)
  (decknix--sidebar-call-transient #'decknix-sidebar-review-menu))

(declare-function decknix-agent-toggle-resume-full-context
                  "decknix-agent-resume-native")
(defvar decknix-agent-resume-load-full-context)

(transient-define-suffix decknix-sidebar-transient--resume-full-context ()
  "Toggle whether resume restores prior context natively (#1)."
  :key "c"
  :description
  (lambda ()
    (format "resume context %s"
            (propertize
             (if (bound-and-true-p decknix-agent-resume-load-full-context)
                 "[restored]" "[empty — primer]")
             'face (if (bound-and-true-p decknix-agent-resume-load-full-context)
                       'font-lock-constant-face 'font-lock-comment-face))))
  :transient t
  (interactive)
  (call-interactively #'decknix-agent-toggle-resume-full-context))

(transient-define-prefix decknix-sidebar-session-menu ()
  "Session submenu (spec §3.7).
Stable-shape skeleton — Phase 1 hosts the verbs that graduated from
top-level (`u' unlink, `i' investigate).  Phase 2 will add `l'
link-to-session and `m' move-to-session.  Sidebar-global `S' and the
in-menu `S Session…' entry both route here."
  [:description decknix--sidebar-action-description
   ["Session"
    ("u" decknix--sb-act-unlink :inapt-if decknix--sb-act-not-linked-p)
    ("i" decknix--sb-act-investigate :inapt-if decknix--sb-act-not-task-p)]
   ["Resume"
    (decknix-sidebar-transient--resume-full-context)]]
  [("q" "Cancel" transient-quit-all)])

(transient-define-suffix decknix--sb-act-session-submenu ()
  "Open the session submenu for the active row."
  :description "Session…"
  :inapt-if #'decknix--sb-act-no-session-p
  (interactive)
  (decknix--sidebar-call-transient #'decknix-sidebar-session-menu))


;; -- Dispatcher and primary action --

(declare-function decknix-repo-sync-row-action
                  "decknix-repo-sync-actions" ())
(declare-function decknix-repo-sync-toggle-failed-expanded
                  "decknix-repo-sync-actions" ())
(declare-function decknix-layout-toggle-expand
                  "decknix-sidebar-layout-render" ())

(declare-function decknix-session-assoc-launch-target
                  "decknix-session-assoc" (row))
(declare-function decknix-agent-session-new "decknix-agent-shell-main-session"
                  (&optional quick default-ws default-tags))

(defvar decknix-agent-workspace-root nil
  "Directory holding the checkouts of the repositories the sidebar lists.
A repository row resolves to the subdirectory named after the repository.
nil falls back to the first of `decknix-agent-workspace-roots'; an org
config sets it to its workspace, e.g. \"~/Code/my-org\".")

(defun decknix-sidebar--repo-path (repo)
  "Return the checkout path for REPO under the workspace, or nil."
  (let ((root (or decknix-agent-workspace-root
                  (car (bound-and-true-p decknix-agent-workspace-roots)))))
    (when (and repo (stringp repo) root)
      (let ((dir (expand-file-name (car (last (split-string repo "/" t)))
                                   (expand-file-name root))))
        (and (file-directory-p dir) dir)))))

(defun decknix-sidebar--launch-row ()
  "Return the (PATH . TAGS) a new session here should start from, or nil.

Resolves whichever row kind is at point.  A worktree row carries its own
path; a repo-sync row carries the repo path; a WIP repo claim carries the
repo.  A PR row resolves through the worktree for its branch when there
is one, falling back to the repo checkout -- a PR is not a directory, so
something has to supply one."
  (let ((bol (line-beginning-position)))
    (or
     ;; A worktree: the most specific thing a row can name.
     (when-let* ((wt (get-text-property bol 'decknix-layout-worktree)))
       (decknix-session-assoc-launch-target wt))
     ;; A repo-sync problem row.
     (when-let* ((p (get-text-property bol 'decknix-repo-sync-problem)))
       (decknix-session-assoc-launch-target p))
     ;; A WIP repo claim.
     (when-let* ((claim (get-text-property bol 'decknix-layout-claim))
                 (path (plist-get claim :path)))
       (decknix-session-assoc-launch-target claim))
     ;; A PR row: prefer the worktree checked out on its branch.
     (when-let* ((repo (get-text-property bol 'decknix-hub-repo)))
       (let* ((branch (get-text-property bol 'decknix-hub-branch))
              (wt (and branch (fboundp 'decknix-hub-wt-rows)
                       (seq-find (lambda (r)
                                   (equal branch (alist-get 'branch r)))
                                 (ignore-errors (decknix-hub-wt-rows)))))
              (path (or (and wt (alist-get 'path wt))
                        (decknix-sidebar--repo-path repo))))
         (when path
           (decknix-session-assoc-launch-target
            (list :path path :branch branch))))))))

(defun decknix-sidebar-launch-session ()
  "Start a new agent session for the repo, worktree or PR at point.

Seeds the workspace and suggests tags from the row; the provider,
workspace and tag prompts all still run, so the row is a starting point
rather than a decision."
  (interactive)
  (let ((target (decknix-sidebar--launch-row)))
    (unless target
      (user-error "No repo, worktree or PR on this row to start a session for"))
    (decknix-agent-session-new nil (car target) (cdr target))))

(declare-function decknix-layout-ret-action "decknix-sidebar-layout-render" (pos))
(declare-function agent-shell-workspace--clear-finished "ext:agent-shell-workspace" (buffer))
(defvar agent-shell-workspace-sidebar--selected-buffer)

(defun decknix-sidebar-goto-buffer (buf)
  "Show agent BUF in the main area, as RET on a session row does.

Mirrors upstream `agent-shell-workspace-sidebar-goto', which can only go
to the buffer named by the row at point; a Reviews PR row names a PR, and
its session has to be resolved first."
  (unless (buffer-live-p buf) (user-error "That session is gone"))
  (when (boundp 'agent-shell-workspace-sidebar--selected-buffer)
    (setq agent-shell-workspace-sidebar--selected-buffer buf))
  (when (fboundp 'agent-shell-workspace--clear-finished)
    (ignore-errors (agent-shell-workspace--clear-finished buf)))
  (let ((win (seq-find
              (lambda (w)
                (and (not (window-parameter w 'window-side))
                     (not (string= (buffer-name (window-buffer w))
                                   agent-shell-workspace-sidebar-buffer-name))))
              (window-list nil 'no-minibuf))))
    (when win
      (set-window-buffer win buf)
      (select-window win)))
  (when (fboundp 'agent-shell-workspace-sidebar-refresh)
    (agent-shell-workspace-sidebar-refresh)))

(defconst decknix-sidebar--choose-menu-label "Action menu (open PR, review...)"
  "The non-session choice offered when several sessions cover one PR.")

(defun decknix-sidebar--choose-session (bufs ctx)
  "Ask which of BUFS to go to, or open the request menu for CTX."
  (let ((choice (completing-read
                 "Session: "
                 (append (mapcar #'buffer-name bufs)
                         (list decknix-sidebar--choose-menu-label))
                 nil t)))
    (if (equal choice decknix-sidebar--choose-menu-label)
        (progn (setq decknix--sidebar-action-context ctx)
               (decknix--sidebar-call-transient #'decknix-sidebar-request-menu))
      (decknix-sidebar-goto-buffer (get-buffer choice)))))

(defun decknix-sidebar-ret ()
  "Open the action menu for the row at point.
Hub rows (Request, WIP, Task, Linked PR, Linked Repo) get a row-
specific transient.  Other rows fall through to the existing
primary-action handler so sessions and headers behave as before
until #125/#126/#127 land.  M-RET / C-u RET runs the primary action
directly — see `decknix-sidebar-primary-action'."
  (interactive)
  (let* ((ctx (decknix--sidebar-row-context))
         (type (alist-get 'decknix-hub-type ctx))
         (repo-problem (get-text-property (line-beginning-position)
                                          'decknix-repo-sync-problem))
         (repo-collapsed (get-text-property (line-beginning-position)
                                            'decknix-repo-sync-collapsed))
         (layout-repo (get-text-property (line-beginning-position)
                                         'decknix-layout-repo))
         (expand-key (or (get-text-property (line-beginning-position)
                                            'decknix-layout-expand-key)
                         layout-repo))
         (orphan-prune (get-text-property (line-beginning-position)
                                          'decknix-layout-orphan-prune))
         (subagent (get-text-property (line-beginning-position)
                                      'decknix-layout-subagent))
         (point-buf (and (not (bolp))
                         (get-text-property (point) 'agent-shell-workspace-buffer)))
         (lane-pills (get-text-property (line-beginning-position)
                                        'decknix-layout-lane-pills))
         ;; Session-first: a Reviews PR row with a live session goes to
         ;; it.  Only the layout's rows carry `decknix-layout-pr', so the
         ;; old Requests rows (type `review') keep their menu.
         (session-action (and (eq type 'request)
                              (fboundp 'decknix-layout-ret-action)
                              (decknix-layout-ret-action (line-beginning-position))))
         (cmd (pcase type
                ('review            #'decknix-sidebar-request-menu)
                ;; The session-first Reviews rows.  Matching only `review'
                ;; sent them to the goto fallback, which opened GitHub.
                ('request           #'decknix-sidebar-request-menu)
                ('wip               #'decknix-sidebar-wip-menu)
                ;; Placeholder rows reuse the WIP menu — only the
                ;; worktree submenu (`w') is meaningful since
                ;; there is no PR yet, but the URL-dependent
                ;; verbs all degrade to a "No URL" message rather
                ;; than crashing, so the stable-shape policy
                ;; (spec §3.2.1) is preserved.
                ('wip-placeholder   #'decknix-sidebar-wip-menu)
                ('task              #'decknix-sidebar-task-menu)
                ('linked-pr         #'decknix-sidebar-linked-pr-menu)
                ('linked-repo       #'decknix-sidebar-linked-repo-menu))))
    (cond
     ((buffer-live-p point-buf)
      (decknix-sidebar-goto-buffer point-buf))
     (lane-pills
      (let* ((choice (completing-read "Jump to lane: "
                                      (mapcar #'car lane-pills) nil t))
             (buf (cdr (assoc choice lane-pills))))
        (when (buffer-live-p buf)
          (decknix-sidebar-goto-buffer buf))))
     ((eq (car session-action) 'goto)
      (decknix-sidebar-goto-buffer (cadr session-action)))
     ((eq (car session-action) 'choose)
      (decknix-sidebar--choose-session (cadr session-action) ctx))
     ((and ctx cmd)
      (setq decknix--sidebar-action-context ctx)
      (decknix--sidebar-call-transient cmd))
     ;; Repos rows carry `decknix-repo-sync-problem' rather than a
     ;; `decknix-hub-type', so they matched no branch above and fell
     ;; through to a goto that has no branch for them either -- RET on a
     ;; stale lock did nothing at all, while the remedies to offer had
     ;; been written and simply never bound.
     ;; A sub-agent row: what it was asked to do and what it last said.
     ((and subagent (fboundp 'decknix-layout-subagent-show))
      (decknix-layout-subagent-show subagent))
     ;; Tasks rows that are not Jira issues: an issue opens, a chore
     ;; shows its `task info'.
     ((and (eq type 'issue) (alist-get 'decknix-hub-url ctx))
      (decknix--open-url (alist-get 'decknix-hub-url ctx)))
     ((and (eq type 'chore) (fboundp 'decknix-layout-chore-info))
      (decknix-layout-chore-info (get-text-property (line-beginning-position)
                                                    'decknix-layout-chore)))
     ;; A held-items row: the only thing on it is "show the rest".
     ((and expand-key (fboundp 'decknix-layout-toggle-expand))
      (call-interactively #'decknix-layout-toggle-expand))
     ;; The orphaned-worktrees count: its whole purpose is to reach the
     ;; sweep that clears them, so RET goes there rather than nowhere.
     ((and orphan-prune (fboundp 'decknix-worktree-picker))
      (call-interactively #'decknix-worktree-picker))
     ((and repo-collapsed
           (fboundp 'decknix-repo-sync-toggle-failed-expanded))
      (call-interactively #'decknix-repo-sync-toggle-failed-expanded))
     ((and repo-problem (fboundp 'decknix-repo-sync-row-action))
      (call-interactively #'decknix-repo-sync-row-action))
     (t
      (call-interactively #'agent-shell-workspace-sidebar-goto)))))

(defun decknix-sidebar-primary-action ()
  "Run the row's primary action directly (M-RET / C-u RET).
For hub rows: open the URL in xwidget/EWW.  For other rows: defer to
`agent-shell-workspace-sidebar-goto' which handles sessions and
headers."
  (interactive)
  (let* ((ctx (decknix--sidebar-row-context))
         (url (alist-get 'decknix-hub-url ctx)))
    (if (and ctx url)
        (decknix--open-url url)
      (call-interactively #'agent-shell-workspace-sidebar-goto))))

;; v = review the last exchange of the live session at point.
;; C-u v captures the full session history instead of just the
;; last prompt/response.  Delegates to `decknix-agent-review'
;; with the sidebar's buffer-at-point as the current buffer so
;; session/workspace context are picked up correctly.
(defun decknix-sidebar-review-at-point (&optional all)
  "Open a review buffer for the agent session at point.
With prefix ALL, capture the full history (see `decknix-agent-review')."
  (interactive "P")
  (let ((buffer (agent-shell-workspace-sidebar--buffer-at-point)))
    (unless (and buffer (buffer-live-p buffer))
      (user-error "No live agent buffer at point"))
    (with-current-buffer buffer
      (decknix-agent-review all))))

;; == Category submenu fast-paths (spec §3.7) ==
;; `R W S' at sidebar-global level skip the Action Menu hub
;; and open the row's matching submenu directly.  Mirrors the
;; uppercase category keys advertised inside the Action Menu
;; (RET) so muscle memory carries from "open menu, see R" to
;; "press R from anywhere on the row".  Lowercase `r w l p s'
;; keep their existing sidebar-global meaning (section nav,
;; sessions transient) — the uppercase set is purely additive.

(defun decknix--sidebar-open-category (cmd applies-p label)
  "Open submenu CMD for the row at point if APPLIES-P, else explain.
LABEL names the category for the user-facing message."
  (let* ((ctx (decknix--sidebar-row-context))
         (type (alist-get 'decknix-hub-type ctx)))
    (cond
     ((null type)
      (message "No actionable row at point"))
     ((not (funcall applies-p type))
      (message "No %s actions on this %s row" label type))
     (t
      (setq decknix--sidebar-action-context ctx)
      (decknix--sidebar-call-transient cmd)))))

(defun decknix-sidebar-open-review-menu ()
  "Open the Review submenu for the hub row at point (spec §3.7).
Bound to `R' at sidebar-global level."
  (interactive)
  (decknix--sidebar-open-category
   #'decknix-sidebar-review-menu
   (lambda (type)
     (memq type '(review wip wip-placeholder linked-pr)))
   "review"))

(defun decknix-sidebar-open-worktree-menu ()
  "Open the Worktree submenu for the hub row at point (spec §3.7).
Bound to `W' at sidebar-global level."
  (interactive)
  (decknix--sidebar-open-category
   #'decknix-sidebar-worktree-menu
   (lambda (type)
     (memq type '(review wip wip-placeholder linked-pr linked-repo)))
   "worktree"))

(defun decknix-sidebar-open-session-menu ()
  "Open the Session submenu for the hub row at point (spec §3.7).
Bound to `S' at sidebar-global level."
  (interactive)
  (decknix--sidebar-open-category
   #'decknix-sidebar-session-menu
   (lambda (type)
     (memq type '(task linked-pr linked-repo)))
   "session"))

;; == Sidebar state persistence ==
;; Saves toggle states and previous live sessions across restarts.
;; File: ~/.config/decknix/sidebar-state.el (s-expression format).

(defvar decknix--sidebar-state-file
  (expand-file-name "~/.config/decknix/sidebar-state.el")
  "Path to the file storing sidebar toggle states and previous sessions.")

;; `decknix--sidebar-previous-sessions' (the in-memory list) and
;; `decknix--sidebar-previous-dedupe' (the pure dedupe) carved out
;; into `agent-shell/sidebar/decknix-sidebar-previous.el' as PR B.23.
;; Forward declarations live at the top of this module so the
;; remaining call sites here byte-compile clean.

(defun decknix--sidebar-state-alist ()
  "Return the persisted sidebar toggle + layout state as an alist.
Single source of truth shared by `decknix--sidebar-state-save' (which
writes it) and the debounced eager `decknix--sidebar-state-write'
\(which diffs it to skip redundant disk writes).  Live-session tracking
now lives in the dedicated `decknix--live-sessions-file' (eagerly
updated via lifecycle hooks); this only captures UI preferences so a
fresh-daemon idle save cannot clobber the Previous Sessions snapshot."
  (list
           (cons 'sessions-display-mode decknix--sidebar-sessions-display-mode)
           (cons 'width-state decknix--sidebar-width-state)
           (cons 'show-keys decknix--sidebar-show-keys)
           (cons 'show-finished-subagents
                 (bound-and-true-p decknix-sidebar-show-finished-subagents))
           (cons 'board-focus (bound-and-true-p decknix-board-focus-name))
           (cons 'shipped-retention
                 (bound-and-true-p decknix-sidebar-shipped-retention))
           (cons 'quick-switch
                 (and (boundp 'agent-shell-workspace-sidebar--quick-switch)
                      agent-shell-workspace-sidebar--quick-switch))
           (cons 'age-filter
                 (when (boundp 'decknix--hub-age-filter)
                   decknix--hub-age-filter))
           (cons 'auto-review-mode
                 (when (boundp 'decknix-auto-review-mode)
                   decknix-auto-review-mode))
           (cons 'focus-steal
                 (when (boundp 'decknix-focus-steal)
                   decknix-focus-steal))
           (cons 'org-visibility
                 (when (and (boundp 'decknix--hub-org-visibility)
                            decknix--hub-org-visibility)
                   ;; Serialise hash-table as alist for prin1
                   (let (pairs)
                     (maphash (lambda (k v) (push (cons k v) pairs))
                              decknix--hub-org-visibility)
                     pairs)))
           (cons 'ci-filter
                 (when (boundp 'decknix--hub-ci-filter)
                   decknix--hub-ci-filter))
           (cons 'mention-filter
                 (when (boundp 'decknix--hub-mention-filter)
                   decknix--hub-mention-filter))
           (cons 'show-bots
                 (when (boundp 'decknix--hub-show-bots)
                   decknix--hub-show-bots))
           (cons 'requests-sort-reverse
                 (when (boundp 'decknix--hub-requests-sort-reverse)
                   decknix--hub-requests-sort-reverse))
           ;; Requests attention filters (not persisted before; use
           ;; 'missing-sentinel pattern in restore so nil defaults
           ;; survive an older state file that lacks these keys).
           (cons 'requests-hide-needs-reply
                 (when (boundp 'decknix--hub-requests-hide-needs-reply)
                   decknix--hub-requests-hide-needs-reply))
           (cons 'requests-hide-bot-pending
                 (when (boundp 'decknix--hub-requests-hide-bot-pending)
                   decknix--hub-requests-hide-bot-pending))
           (cons 'requests-only-my-replies
                 (when (boundp 'decknix--hub-requests-only-my-replies)
                   decknix--hub-requests-only-my-replies))
           (cons 'requests-hide-i-replied-last
                 (when (boundp 'decknix--hub-requests-hide-i-replied-last)
                   decknix--hub-requests-hide-i-replied-last))
           (cons 'requests-hide-reviewed
                 (when (boundp 'decknix--hub-requests-hide-reviewed)
                   decknix--hub-requests-hide-reviewed))
           (cons 'requests-hide-conflict
                 (when (boundp 'decknix--hub-requests-hide-conflict)
                   decknix--hub-requests-hide-conflict))
           (cons 'requests-hide-draft
                 (when (boundp 'decknix--hub-requests-hide-draft)
                   decknix--hub-requests-hide-draft))
           ;; WIP attention filters (parallel set for WIP section).
           (cons 'wip-hide-needs-reply
                 (when (boundp 'decknix--hub-wip-hide-needs-reply)
                   decknix--hub-wip-hide-needs-reply))
           (cons 'wip-hide-bot-pending
                 (when (boundp 'decknix--hub-wip-hide-bot-pending)
                   decknix--hub-wip-hide-bot-pending))
           (cons 'wip-only-my-replies
                 (when (boundp 'decknix--hub-wip-only-my-replies)
                   decknix--hub-wip-only-my-replies))
           ;; Per-section display/layout modes.
           (cons 'requests-display-mode decknix--sidebar-requests-display-mode)
           (cons 'wip-display-mode      decknix--sidebar-wip-display-mode)
           (cons 'live-display-mode     decknix--sidebar-live-display-mode)
           ;; WIP grouping mode.
           (cons 'wip-group-mode        decknix--sidebar-wip-group-mode)
           (cons 'expand-prs
                 (when (boundp 'decknix--hub-expand-prs)
                   decknix--hub-expand-prs))
           (cons 'show-deploys
                 (when (boundp 'decknix--hub-show-deploys)
                   decknix--hub-show-deploys))
           (cons 'sessions-hide-live
                 decknix--sidebar-sessions-hide-live)
           (cons 'sessions-age-filter
                 decknix--sidebar-sessions-age-filter)
           (cons 'sessions-hide-unknown
                 decknix--sidebar-sessions-hide-unknown)
           (cons 'show-saved-sessions
                 (when (boundp 'decknix--hub-show-saved-sessions)
                   decknix--hub-show-saved-sessions))
           (cons 'tile-count
                 (when (boundp 'decknix--sidebar-tile-count)
                   decknix--sidebar-tile-count))
           (cons 'show-progress
                 (when (boundp 'decknix--sidebar-show-progress)
                   decknix--sidebar-show-progress))
           ;; Worktree toggles (§3.6.12)
           (cons 'wt-live-only
                 (when (boundp 'decknix--sidebar-wt-live-only)
                   decknix--sidebar-wt-live-only))
           (cons 'wt-group-by-repo
                 (when (boundp 'decknix--sidebar-wt-group-by-repo)
                   decknix--sidebar-wt-group-by-repo))
           (cons 'wt-age-filter
                 (when (boundp 'decknix--sidebar-wt-age-filter)
                   decknix--sidebar-wt-age-filter))
           (cons 'wt-hide-clean
                 (when (boundp 'decknix--sidebar-wt-hide-clean)
                   decknix--sidebar-wt-hide-clean))
           (cons 'wt-hide-placeholders
                 (when (boundp 'decknix--sidebar-wt-hide-placeholders)
                   decknix--sidebar-wt-hide-placeholders))
           (cons 'wt-hide-merged
                 (when (boundp 'decknix--sidebar-wt-hide-merged)
                   decknix--sidebar-wt-hide-merged))
           ;; WIP terminal/linked toggles (added after initial save schema).
           (cons 'wip-hide-terminal
                 (when (boundp 'decknix--hub-wip-hide-terminal)
                   decknix--hub-wip-hide-terminal))
           (cons 'wip-hide-linked
                 (when (boundp 'decknix--hub-wip-hide-linked)
                   decknix--hub-wip-hide-linked))
           ;; Symbol style and repo-name cap (display preferences).
           (cons 'symbol-style
                 (when (boundp 'decknix--hub-symbol-style)
                   decknix--hub-symbol-style))
           (cons 'repo-name-cap
                 (when (boundp 'decknix--hub-repo-name-cap)
                   decknix--hub-repo-name-cap))
           (cons 'attention-style
                 (when (boundp 'decknix--sidebar-attention-style)
                   decknix--sidebar-attention-style))
           ;; -- Toggles that were previously NOT persisted, so they
           ;; reverted to their `defvar' defaults on every restart. --
           (cons 'show-toggles
                 (when (boundp 'decknix--sidebar-show-toggles)
                   decknix--sidebar-show-toggles))
           (cons 'live-view-mode
                 (when (boundp 'decknix--sidebar-live-view-mode)
                   decknix--sidebar-live-view-mode))
           (cons 'show-hidden
                 (when (boundp 'decknix--sidebar-show-hidden)
                   decknix--sidebar-show-hidden))
           (cons 'hub-display-mode
                 (when (boundp 'decknix--hub-display-mode)
                   decknix--hub-display-mode))))

(defvar decknix--sidebar-state-write-signature nil
  "prin1 of the state last written to `decknix--sidebar-state-file'.
Lets the debounced eager save skip a disk write when nothing changed.")

(defvar decknix--sidebar-state-write-timer nil
  "Pending debounce timer for `decknix--sidebar-state-write', or nil.")

(defun decknix--sidebar-state-save ()
  "Write the current sidebar toggle state to `decknix--sidebar-state-file'.
Called from the shutdown/reload hooks and the periodic idle save; the
per-toggle eager path goes through `decknix--sidebar-state-write'."
  (let ((state (decknix--sidebar-state-alist)))
    (make-directory (file-name-directory decknix--sidebar-state-file) t)
    (with-temp-file decknix--sidebar-state-file
      (insert ";; Auto-generated — do not edit\n")
      (decknix-state-io-prin1 state (current-buffer))
      (insert "\n"))
    (setq decknix--sidebar-state-write-signature
          (decknix-state-io-to-string state))))

(defun decknix--sidebar-state-write ()
  "Eagerly persist toggle state after a change, debounced ~1.5s.
Toggle commands (and the sidebar repaint path) call this so a flipped
toggle reaches disk within a second or two of the change — surviving a
hard daemon restart (`launchctl kickstart -k' sends SIGKILL, skipping
`kill-emacs-hook') without waiting for the 30s *idle* save, which never
fires while the user is actively working.  Bursts coalesce to one
write, and the write is skipped when the serialized state is unchanged,
so it is safe to call from the hot refresh path."
  (when (timerp decknix--sidebar-state-write-timer)
    (cancel-timer decknix--sidebar-state-write-timer))
  (setq decknix--sidebar-state-write-timer
        (run-with-timer 1.5 nil #'decknix--sidebar-state-write--flush)))

(defun decknix--sidebar-state-write--flush ()
  "Debounce worker: write eager toggle state only when it changed."
  (setq decknix--sidebar-state-write-timer nil)
  (let ((sig (ignore-errors
               (decknix-state-io-to-string (decknix--sidebar-state-alist)))))
    (when (and sig (not (equal sig decknix--sidebar-state-write-signature)))
      (ignore-errors (decknix--sidebar-state-save)))))

;; == Reset toggles to defaults ==

(defvar decknix--sidebar-toggle-vars
  '(decknix--sidebar-sessions-display-mode
    decknix--sidebar-width-state
    decknix--sidebar-show-keys
    decknix-sidebar-show-finished-subagents
    decknix-board-focus-name
    decknix-sidebar-shipped-retention
    decknix--sidebar-show-toggles
    decknix--sidebar-live-view-mode
    decknix--sidebar-show-hidden
    decknix--hub-display-mode
    agent-shell-workspace-sidebar--quick-switch
    decknix--hub-age-filter
    decknix-auto-review-mode
    decknix-focus-steal
    decknix--hub-org-visibility
    decknix--hub-ci-filter
    decknix--hub-mention-filter
    decknix--hub-show-bots
    decknix--hub-requests-sort-reverse
    decknix--hub-requests-hide-needs-reply
    decknix--hub-requests-hide-bot-pending
    decknix--hub-requests-only-my-replies
    decknix--hub-requests-hide-i-replied-last
    decknix--hub-requests-hide-reviewed
    decknix--hub-requests-hide-conflict
    decknix--hub-requests-hide-draft
    decknix--hub-wip-hide-needs-reply
    decknix--hub-wip-hide-bot-pending
    decknix--hub-wip-only-my-replies
    decknix--sidebar-requests-display-mode
    decknix--sidebar-wip-display-mode
    decknix--sidebar-live-display-mode
    decknix--sidebar-wip-group-mode
    decknix--hub-expand-prs
    decknix--hub-show-deploys
    decknix--sidebar-sessions-hide-live
    decknix--sidebar-sessions-age-filter
    decknix--sidebar-sessions-hide-unknown
    decknix--hub-show-saved-sessions
    decknix--sidebar-tile-count
    decknix--sidebar-show-progress
    decknix--sidebar-wt-live-only
    decknix--sidebar-wt-group-by-repo
    decknix--sidebar-wt-age-filter
    decknix--sidebar-wt-hide-clean
    decknix--sidebar-wt-hide-placeholders
    decknix--sidebar-wt-hide-merged
    decknix--hub-wip-hide-terminal
    decknix--hub-wip-hide-linked
    decknix--hub-symbol-style
    decknix--hub-repo-name-cap
    decknix--sidebar-attention-style)
  "Persisted sidebar toggle variables that `decknix-sidebar-reset-toggles'
restores to their built-in defaults.  Mirrors the keys written by
`decknix--sidebar-state-alist'.")

(defvar decknix--sidebar-toggle-defaults nil
  "Alist of (VAR . DEFAULT) captured before any persisted state is applied.
Populated once by `decknix--sidebar-capture-toggle-defaults', so the
recorded values are the true `defvar' defaults of the running build
rather than whatever the user last persisted.")

(defun decknix--sidebar-capture-toggle-defaults ()
  "Snapshot each toggle var's current (built-in default) value, once.
Runs at the top of `decknix--sidebar-state-restore', before restore
overwrites anything — at that point every eagerly-required toggle var
still holds its `defvar' default.  A var that is not yet bound is
skipped (its owning package loads later); reset then simply leaves it
untouched rather than guessing a default."
  (unless decknix--sidebar-toggle-defaults
    (setq decknix--sidebar-toggle-defaults
          (delq nil
                (mapcar
                 (lambda (var)
                   (when (boundp var)
                     (let ((v (symbol-value var)))
                       (cons var (if (or (consp v) (stringp v))
                                     (copy-tree v)
                                   v)))))
                 decknix--sidebar-toggle-vars)))))

(defun decknix-sidebar-reset-toggles ()
  "Reset every persisted sidebar toggle to its built-in default.
Restores each variable captured in `decknix--sidebar-toggle-defaults',
persists the reset immediately (bypassing the debounce), and repaints
the sidebar.  Prompts for confirmation first."
  (interactive)
  (when (yes-or-no-p "Reset all sidebar toggles to their defaults? ")
    (dolist (cell decknix--sidebar-toggle-defaults)
      (let ((var (car cell)) (default (cdr cell)))
        (when (boundp var)
          (set var (if (or (consp default) (stringp default))
                       (copy-tree default)
                     default)))))
    (decknix--sidebar-state-save)
    (when (fboundp 'agent-shell-workspace-sidebar-refresh)
      (let ((decknix--sidebar-refresh-suspended nil))
        (agent-shell-workspace-sidebar-refresh)))
    (message "Sidebar toggles reset to defaults")))

(defun decknix--sidebar-state-restore ()
  "Restore sidebar toggle states and previous sessions from disk."
  (decknix--sidebar-capture-toggle-defaults)
  (when (file-exists-p decknix--sidebar-state-file)
    (condition-case err
        (let ((state (with-temp-buffer
                       (insert-file-contents decknix--sidebar-state-file)
                       (read (current-buffer)))))
          (when-let ((dm (or (alist-get 'sessions-display-mode state)
                             (alist-get 'display-mode state))))
            (setq decknix--sidebar-sessions-display-mode dm))
          (when-let ((ws (alist-get 'width-state state)))
            (setq decknix--sidebar-width-state ws))
          (let ((sk (alist-get 'show-keys state 'missing)))
            (unless (eq sk 'missing)
              (setq decknix--sidebar-show-keys sk)))
          (let ((sp (alist-get 'show-progress state 'missing)))
            (unless (eq sp 'missing)
              (when (boundp 'decknix--sidebar-show-progress)
                (setq decknix--sidebar-show-progress sp))))
          ;; A new key rather than the old `hide-completed-subagents': that
          ;; one was persisted as nil (show all) by every state file, which
          ;; would have overridden the new hidden-by-default.
          (let ((sf (alist-get 'show-finished-subagents state 'missing)))
            (unless (eq sf 'missing)
              (setq decknix-sidebar-show-finished-subagents sf)))
          ;; Set even before the focus package loads: its `defvar' then
          ;; keeps the restored name.  A board deleted since reads as no
          ;; focus rather than failing the restore.
          (let ((bf (alist-get 'board-focus state 'missing)))
            (when (or (null bf) (stringp bf))
              (setq decknix-board-focus-name bf)))
          (let ((qs (alist-get 'quick-switch state)))
            (when (and qs (boundp 'agent-shell-workspace-sidebar--quick-switch))
              (setq agent-shell-workspace-sidebar--quick-switch t)))
          ;; Hub toggles (restored even if hub loads later)
          (let ((af (alist-get 'age-filter state)))
            (when (and af (boundp 'decknix--hub-age-filter))
              (setq decknix--hub-age-filter af)))
          ;; Auto-review mode: restore the 4-state cycle.  Uses a
          ;; 'missing sentinel so older state files (pre-auto-review)
          ;; don't clobber the `off' default with nil.
          (let ((arm (alist-get 'auto-review-mode state 'missing)))
            (unless (eq arm 'missing)
              (when (and arm (boundp 'decknix-auto-review-mode))
                (setq decknix-auto-review-mode arm))))
          ;; Focus-steal: restore the 3-state cycle.  Uses a 'missing
          ;; sentinel so older state files (pre-focus) keep the Nix-seeded
          ;; default instead of clobbering it with nil.
          (let ((fs (alist-get 'focus-steal state 'missing)))
            (unless (eq fs 'missing)
              (when (and fs (boundp 'decknix-focus-steal))
                (setq decknix-focus-steal fs))))
          (let ((as (alist-get 'attention-style state)))
            (when (and as (boundp 'decknix--sidebar-attention-style))
              (setq decknix--sidebar-attention-style as)))
          ;; Footer/section visibility + view toggles newly added to the
          ;; persisted schema.  'missing sentinel so older state files
          ;; (written before these keys existed) keep the defvar defaults
          ;; rather than clobbering them with nil.
          (let ((st (alist-get 'show-toggles state 'missing)))
            (unless (eq st 'missing)
              (when (boundp 'decknix--sidebar-show-toggles)
                (setq decknix--sidebar-show-toggles st))))
          (let ((sh (alist-get 'show-hidden state 'missing)))
            (unless (eq sh 'missing)
              (when (boundp 'decknix--sidebar-show-hidden)
                (setq decknix--sidebar-show-hidden sh))))
          ;; live-view-mode / hub-display-mode are non-nil symbol toggles;
          ;; also guard against a stray nil so a corrupt value can't leave
          ;; the sidebar in an invalid render mode.
          (let ((lvm (alist-get 'live-view-mode state 'missing)))
            (unless (eq lvm 'missing)
              (when (and lvm (boundp 'decknix--sidebar-live-view-mode))
                (setq decknix--sidebar-live-view-mode lvm))))
          (let ((sr (alist-get 'shipped-retention state)))
            (when (and (integerp sr) (>= sr 0)
                       (boundp 'decknix-sidebar-shipped-retention))
              (setq decknix-sidebar-shipped-retention sr)))
          (let ((hdm (alist-get 'hub-display-mode state 'missing)))
            (unless (eq hdm 'missing)
              (when (and hdm (boundp 'decknix--hub-display-mode))
                (setq decknix--hub-display-mode hdm))))
          ;; Org visibility: restore from alist → hash-table
          ;; Also supports legacy 'org-hidden key for backward compat
          (when-let ((ov (or (alist-get 'org-visibility state)
                             (alist-get 'org-hidden state))))
            (when (and (listp ov)
                       (boundp 'decknix--hub-org-visibility))
              (let ((ht (make-hash-table :test 'equal)))
                (dolist (pair ov)
                  (when (consp pair)
                    (puthash (car pair) (cdr pair) ht)))
                (setq decknix--hub-org-visibility ht))))
          ;; CI filter: restore list of visible statuses.
          ;; Migration: if the saved filter is the old canonical 5-bucket
          ;; all-visible list, upgrade it to the new 6-bucket canonical so
          ;; users who had everything visible keep everything visible.
          ;; Custom filters (with some buckets removed) are restored as-is.
          (let ((cf (alist-get 'ci-filter state)))
            (when (and cf (listp cf)
                       (boundp 'decknix--hub-ci-filter))
              (setq decknix--hub-ci-filter
                    (if (and (= (length cf) 5)
                             (cl-every (lambda (s) (member s cf))
                                       '("pass" "fail" "soft_fail"
                                         "running" "unknown")))
                        ;; Old all-visible — upgrade to new canonical.
                        '("pass" "fail" "soft_fail" "partial_fail"
                          "running" "unknown")
                      ;; Custom filter — preserve the user's choices
                      ;; verbatim.  Restore runs on every `decknix switch'
                      ;; reload, so re-adding partial_fail here would
                      ;; silently undo a user who toggled it off; the
                      ;; one-time all-visible upgrade above covers the
                      ;; common legacy case.
                      cf))))
          ;; Mention filter: restore toggle (4-state cycle).
          ;; Migrates legacy boolean state via normalize helper:
          ;; `t' → `me'; anything unrecognised → `nil'.
          (when (boundp 'decknix--hub-mention-filter)
            (setq decknix--hub-mention-filter
                  (decknix--hub-mention-filter-normalize
                   (alist-get 'mention-filter state))))
          ;; Bot filter: restore toggle (3-state cycle).
          ;; Migrates legacy boolean state via normalize helper:
          ;; `t' → `show'; anything unrecognised → `nil'.
          (when (boundp 'decknix--hub-show-bots)
            (setq decknix--hub-show-bots
                  (decknix--hub-show-bots-normalize
                   (alist-get 'show-bots state))))
          ;; Requests sort direction: restore toggle
          (when (boundp 'decknix--hub-requests-sort-reverse)
            (setq decknix--hub-requests-sort-reverse
                  (alist-get 'requests-sort-reverse state)))
          ;; Requests attention filters: restore using 'missing sentinel
          ;; so older state files that lack these keys don't flip defaults.
          (let ((rhn (alist-get 'requests-hide-needs-reply state 'missing)))
            (unless (eq rhn 'missing)
              (when (boundp 'decknix--hub-requests-hide-needs-reply)
                (setq decknix--hub-requests-hide-needs-reply rhn))))
          (let ((rhb (alist-get 'requests-hide-bot-pending state 'missing)))
            (unless (eq rhb 'missing)
              (when (boundp 'decknix--hub-requests-hide-bot-pending)
                (setq decknix--hub-requests-hide-bot-pending rhb))))
          (let ((rom (alist-get 'requests-only-my-replies state 'missing)))
            (unless (eq rom 'missing)
              (when (boundp 'decknix--hub-requests-only-my-replies)
                (setq decknix--hub-requests-only-my-replies rom))))
          (let ((rir (alist-get 'requests-hide-i-replied-last state 'missing)))
            (unless (eq rir 'missing)
              (when (boundp 'decknix--hub-requests-hide-i-replied-last)
                (setq decknix--hub-requests-hide-i-replied-last rir))))
          (let ((rhr (alist-get 'requests-hide-reviewed state 'missing)))
            (unless (eq rhr 'missing)
              (when (boundp 'decknix--hub-requests-hide-reviewed)
                (setq decknix--hub-requests-hide-reviewed rhr))))
          (let ((rhc (alist-get 'requests-hide-conflict state 'missing)))
            (unless (eq rhc 'missing)
              (when (boundp 'decknix--hub-requests-hide-conflict)
                (setq decknix--hub-requests-hide-conflict rhc))))
          (let ((rhd (alist-get 'requests-hide-draft state 'missing)))
            (unless (eq rhd 'missing)
              (when (boundp 'decknix--hub-requests-hide-draft)
                (setq decknix--hub-requests-hide-draft rhd))))
          ;; WIP attention filters: same pattern.
          (let ((whn (alist-get 'wip-hide-needs-reply state 'missing)))
            (unless (eq whn 'missing)
              (when (boundp 'decknix--hub-wip-hide-needs-reply)
                (setq decknix--hub-wip-hide-needs-reply whn))))
          (let ((whb (alist-get 'wip-hide-bot-pending state 'missing)))
            (unless (eq whb 'missing)
              (when (boundp 'decknix--hub-wip-hide-bot-pending)
                (setq decknix--hub-wip-hide-bot-pending whb))))
          (let ((wom (alist-get 'wip-only-my-replies state 'missing)))
            (unless (eq wom 'missing)
              (when (boundp 'decknix--hub-wip-only-my-replies)
                (setq decknix--hub-wip-only-my-replies wom))))
          ;; Per-section display/layout modes.
          (let ((rdm (alist-get 'requests-display-mode state 'missing)))
            (unless (eq rdm 'missing)
              (setq decknix--sidebar-requests-display-mode rdm)))
          (let ((wdm (alist-get 'wip-display-mode state 'missing)))
            (unless (eq wdm 'missing)
              (setq decknix--sidebar-wip-display-mode wdm)))
          (let ((ldm (alist-get 'live-display-mode state 'missing)))
            (unless (eq ldm 'missing)
              (setq decknix--sidebar-live-display-mode ldm)))
          ;; WIP grouping mode.
          (let ((wgm (alist-get 'wip-group-mode state 'missing)))
            (unless (eq wgm 'missing)
              (setq decknix--sidebar-wip-group-mode wgm)))
          ;; PR expand: restore toggle (normalise legacy boolean t → pr)
          (when (boundp 'decknix--hub-expand-prs)
            (let ((val (alist-get 'expand-prs state)))
              (setq decknix--hub-expand-prs
                    (if (eq val t) 'pr val))))
          ;; Deploy indicator: restore toggle
          (let ((sd (alist-get 'show-deploys state 'missing)))
            (unless (eq sd 'missing)
              (when (boundp 'decknix--hub-show-deploys)
                (setq decknix--hub-show-deploys sd))))
          ;; Saved-sessions visibility: restore toggle.  Use
          ;; the missing sentinel so absence of the key in
          ;; older state files leaves the default (`t') intact
          ;; rather than silently flipping to nil.
          (let ((sv (alist-get 'show-saved-sessions state 'missing)))
            (unless (eq sv 'missing)
              (when (boundp 'decknix--hub-show-saved-sessions)
                (setq decknix--hub-show-saved-sessions sv))))
          ;; Tile count preference: restore as integer 0/2/3/4.
          ;; Auto-apply runs from the sidebar refresh path so
          ;; resuming Previous sessions naturally engages the
          ;; preferred layout once enough buffers exist.
          (let ((tc (alist-get 'tile-count state)))
            (when (and (integerp tc)
                       (boundp 'decknix--sidebar-tile-count))
              (setq decknix--sidebar-tile-count tc)))
          ;; Worktree toggles (§3.6.12): use `missing' sentinel so
          ;; absent keys in older state files leave the defaults intact.
          (let ((wlo (alist-get 'wt-live-only state 'missing)))
            (unless (eq wlo 'missing)
              (when (boundp 'decknix--sidebar-wt-live-only)
                (setq decknix--sidebar-wt-live-only wlo))))
          (let ((wgr (alist-get 'wt-group-by-repo state 'missing)))
            (unless (eq wgr 'missing)
              (when (boundp 'decknix--sidebar-wt-group-by-repo)
                (setq decknix--sidebar-wt-group-by-repo wgr))))
          (let ((waf (alist-get 'wt-age-filter state 'missing)))
            (unless (eq waf 'missing)
              (when (boundp 'decknix--sidebar-wt-age-filter)
                (setq decknix--sidebar-wt-age-filter waf))))
          (let ((whc (alist-get 'wt-hide-clean state 'missing)))
            (unless (eq whc 'missing)
              (when (boundp 'decknix--sidebar-wt-hide-clean)
                (setq decknix--sidebar-wt-hide-clean whc))))
          (let ((whp (alist-get 'wt-hide-placeholders state 'missing)))
            (unless (eq whp 'missing)
              (when (boundp 'decknix--sidebar-wt-hide-placeholders)
                (setq decknix--sidebar-wt-hide-placeholders whp))))
          (let ((whm (alist-get 'wt-hide-merged state 'missing)))
            (unless (eq whm 'missing)
              (when (boundp 'decknix--sidebar-wt-hide-merged)
                (setq decknix--sidebar-wt-hide-merged whm))))
          ;; WIP terminal/linked toggles.
          (let ((wht (alist-get 'wip-hide-terminal state 'missing)))
            (unless (eq wht 'missing)
              (when (boundp 'decknix--hub-wip-hide-terminal)
                (setq decknix--hub-wip-hide-terminal wht))))
          (let ((whl (alist-get 'wip-hide-linked state 'missing)))
            (unless (eq whl 'missing)
              (when (boundp 'decknix--hub-wip-hide-linked)
                (setq decknix--hub-wip-hide-linked whl))))
          ;; Symbol style and repo-name cap.
          (let ((ss (alist-get 'symbol-style state 'missing)))
            (unless (eq ss 'missing)
              (when (boundp 'decknix--hub-symbol-style)
                (setq decknix--hub-symbol-style ss))))
          (let ((rnc (alist-get 'repo-name-cap state 'missing)))
            (unless (eq rnc 'missing)
              (when (boundp 'decknix--hub-repo-name-cap)
                (setq decknix--hub-repo-name-cap rnc)))))
      (error
       (message "sidebar-state: restore failed: %s" (error-message-string err))))))

;; -- Previous sessions: snapshot-and-truncate handoff --
;;
;; This is the new startup contract that replaces the legacy
;; `previous-sessions' branch above (removed in PR live-sessions):
;; read the eagerly-maintained `decknix--live-sessions-file', freeze
;; its contents in `decknix--sidebar-previous-sessions' for the rest
;; of this Emacs run, then truncate the file so the lifecycle hooks
;; in this run rebuild the live set from zero.  See
;; `agent-shell/live-sessions/decknix-agent-live-sessions.el' for
;; the full design rationale (eager add / forget hooks, shutdown
;; suppression flag, atomic writes).
;;
;; Migration: when the live file is missing/empty (typical on the
;; first boot after deploy) but the legacy `sidebar-state.el' still
;; carries a `previous-sessions' field, lift it across once so the
;; user's Previous list isn't lost during the cutover.
(defvar decknix--sidebar-previous-sessions-write-sig nil
  "Cons of (PATH . SERIALIZED) from the last `decknix--sidebar-previous-sessions-save'.")

(defun decknix--sidebar-previous-sessions-save ()
  "Write the current `decknix--sidebar-previous-sessions' to disk when changed.
Uses `decknix--sidebar-previous-sessions-file'.  Atomic write via
`decknix--live-sessions--write-file' (best-effort)."
  (when (and (boundp 'decknix--sidebar-previous-sessions-file)
             decknix--sidebar-previous-sessions-file)
    (let* ((path decknix--sidebar-previous-sessions-file)
           (sig (cons path (ignore-errors
                             (decknix-state-io-to-string
                              decknix--sidebar-previous-sessions)))))
      (unless (and (cdr sig)
                   (equal sig decknix--sidebar-previous-sessions-write-sig)
                   (file-exists-p path))
        (decknix--live-sessions--write-file
         path
         decknix--sidebar-previous-sessions
         ";; Auto-generated by decknix-agent-shell-workspace — do not edit\n")
        (setq decknix--sidebar-previous-sessions-write-sig sig)))))

(defun decknix--sidebar-previous-sessions-restore ()
  "Restore the Previous Sessions list from disk.
Reads `decknix--sidebar-previous-sessions-file' and populates the
in-memory list.  Used to restore state across hot-reloads."
  (when (and (boundp 'decknix--sidebar-previous-sessions-file)
             decknix--sidebar-previous-sessions-file)
    (let ((stored (decknix--live-sessions--read-file
                   decknix--sidebar-previous-sessions-file)))
      (when stored
        (setq decknix--sidebar-previous-sessions stored)))))

(defun decknix--sidebar-snapshot-previous-from-live ()
  "Freeze the prior run's live set as this run's Previous Sessions list.
Reads the eagerly-maintained live-sessions file, snapshots it into
`decknix--sidebar-previous-sessions' (deduped + filtered through the
persisted dismissed-keys set), then truncates the live file so this
run's lifecycle hooks rebuild it from zero.

When the live file is missing (first start after deploy), falls back
to lifting the legacy `previous-sessions' field out of
`decknix--sidebar-state-file' so users do not lose their list during
the cutover.

IMPORTANT — nil-live fallback: when the live file is empty (the
previous run recorded no sessions because the user never opened any
before the daemon was restarted), we do NOT overwrite
`decknix--sidebar-previous-sessions'.  The restore at
`emacs-startup-hook' priority 90 already loaded the most recently
saved list from `decknix--sidebar-previous-sessions-file'; clobbering
it with nil would make the Previous section go blank even though data
is available.  We still re-apply the dismissed filter so any dismissals
that happened after the last file write take effect.

After the snapshot is taken, it is persisted to
`decknix--sidebar-previous-sessions-file' so it survives hot-reloads."
  (let* ((live (decknix--live-sessions-snapshot-and-truncate))
         (snapshot
          (or live
              ;; One-time legacy migration: pull the field out of
              ;; sidebar-state.el if it was written by a pre-cutover
              ;; build.  No-op once the new saver stops emitting it.
              (and (file-exists-p decknix--sidebar-state-file)
                   (condition-case nil
                       (let ((state (with-temp-buffer
                                      (insert-file-contents
                                       decknix--sidebar-state-file)
                                      (read (current-buffer)))))
                         (alist-get 'previous-sessions state))
                     (error nil)))))
         (dismissed (decknix--live-sessions-dismissed-read)))
    (if snapshot
        ;; Non-empty live file (or legacy migration): replace Previous
        ;; with the deduped + dismissed-filtered snapshot.
        (setq decknix--sidebar-previous-sessions
              (decknix--live-sessions-filter-dismissed
               (decknix--sidebar-previous-dedupe snapshot)
               dismissed))
      ;; Empty live file: keep whatever the priority-90 restore set.
      ;; Re-apply dismissed filter so new dismissals take effect even
      ;; though we are not replacing the list wholesale.
      (when dismissed
        (setq decknix--sidebar-previous-sessions
              (decknix--live-sessions-filter-dismissed
               (or decknix--sidebar-previous-sessions '())
               dismissed))))
    ;; Record snapshot to history ring (only when we have new sessions)
    (when (and snapshot decknix--sidebar-previous-sessions
               (fboundp 'decknix--sidebar-previous-history-record))
      (decknix--sidebar-previous-history-record
       decknix--sidebar-previous-sessions))
    ;; Persist the frozen list so reloads can recover it
    (decknix--sidebar-previous-sessions-save)))

;; -- Lifecycle hook entry points (called from agent-shell.nix) --

(defun decknix--sidebar-record-buffer-as-live (&optional buf)
  "Record BUF (default: current buffer) into the live-sessions file.
Best-effort: writes whatever conv-key / sid / workspace are currently
known.  The writer is idempotent on conv-key (or sid as fallback) so
the agent-shell-mode-hook safely calls this twice — once at mode
entry, once after a delay — without producing duplicate rows."
  (let ((b (or buf (current-buffer))))
    (when (and b (buffer-live-p b))
      (with-current-buffer b
        (when (derived-mode-p 'agent-shell-mode)
          (let* ((buffer-sid (decknix--agent-buffer-session-id))
                 (conv-key
                  (or (and (bound-and-true-p decknix--agent-conv-key)
                           decknix--agent-conv-key)
                      (and buffer-sid
                           (ignore-errors
                             (decknix--agent-conversation-key-for-session
                              buffer-sid t)))))
                 ;; The buffer's ACP session-id can still be nil while a new
                 ;; session warms up, even though the conversation is already
                 ;; known.  Persisting a nil session-id is what later breaks
                 ;; restore ("Cannot restore: no session ID"), so backfill it
                 ;; from the conv-key -> session-id store when possible.  Once
                 ;; the session has a file on disk this resolves; until then the
                 ;; delayed re-record retries.
                 (sid (or buffer-sid
                          (and conv-key
                               (ignore-errors
                                 (decknix--agent-latest-session-id-for-conv-key
                                  conv-key)))))
                 ;; Both keys: `sid' is resolved just above, and recording
                 ;; a snapshot with no tags is what makes a Previous row
                 ;; unrecognisable later.
                 (tags (decknix--agent-tags-resolve conv-key sid))
                 (ws (or (when conv-key
                           (decknix--agent-workspace-for-conv-key conv-key))
                         (expand-file-name default-directory))))
            ;; Need at least one identifier to be addressable on disk.
            (when (or sid conv-key)
              (decknix--live-sessions-record
               (list (cons 'session-id sid)
                     (cons 'name (buffer-name b))
                     (cons 'workspace ws)
                     (cons 'conv-key conv-key)
                     (cons 'tags tags))))))))))

(defun decknix--sidebar-forget-buffer-as-live ()
  "Remove the current buffer's row from the live-sessions file.
Wired into `kill-buffer-hook' as a buffer-local hook.  No-ops during
shutdown via `decknix--live-sessions-suppress-write' so the buffer-
kill cascade triggered by `kill-emacs' does not erase the file the
next start needs to read as Previous Sessions."
  (when (derived-mode-p 'agent-shell-mode)
    (let* ((sid (decknix--agent-buffer-session-id))
           (conv-key
            (or (and (bound-and-true-p decknix--agent-conv-key)
                     decknix--agent-conv-key)
                (and sid
                     (ignore-errors
                       (decknix--agent-conversation-key-for-session sid t))))))
      (when (or sid conv-key)
        (decknix--live-sessions-forget conv-key sid)))))

;; -- Previous sessions: sidebar rendering --
(defun decknix--sidebar-group-previous-entries (entries mode)
  "Group Previous ENTRIES under MODE, or one nil-labelled group when off.

Returns (LABEL . ENTRIES); LABEL is nil for the ungrouped case so the
renderer can emit rows with no heading rather than branch twice."
  (if (memq mode '(workspace repo))
      (decknix-sidebar-group-items
       entries
       (lambda (entry)
         (pcase mode
           ('workspace
            (decknix-sidebar-group-workspace-label (alist-get 'workspace entry)))
           ('repo
            (let ((ck (alist-get 'conv-key entry)))
              (decknix-sidebar-group-repo-label
               (and ck (fboundp 'decknix--agent-review-prs-for-conv-key)
                    (ignore-errors
                      (decknix--agent-review-prs-for-conv-key ck))))))
           (_ nil))))
    (list (cons nil entries))))

(defun decknix--sidebar-render-previous-sessions (line-num)
  "Render greyed-out previous live sessions after the Live section.
Returns updated LINE-NUM."
  (let* ((live-bufs (seq-filter #'buffer-live-p (agent-shell-buffers)))
         (live-sids (mapcar #'decknix--agent-buffer-session-id
                             live-bufs))
         (live-conv-keys
          (delq nil
                (mapcar (lambda (b)
                          (with-current-buffer b
                            (and (bound-and-true-p decknix--agent-conv-key)
                                 decknix--agent-conv-key)))
                        live-bufs)))
         ;; Filter out sessions that are already live (match by sid
         ;; OR conv-key — a live buffer may hold a newer snapshot
         ;; than the saved stored-sid), then collapse duplicates
         ;; sharing a conv-key down to one row.
         ;; `-visible' drops auto-dispatched reviews (33 of 40 entries
         ;; measured), applied AFTER the live/dup filters so it only ever
         ;; removes rows that would otherwise have been rendered.
         (prev (decknix--sidebar-previous-visible
                (decknix--sidebar-previous-dedupe
                 (seq-filter
                  (lambda (entry)
                    (let ((sid (alist-get 'session-id entry))
                          (ck (alist-get 'conv-key entry)))
                      (and (not (member sid live-sids))
                           (not (and ck (member ck live-conv-keys))))))
                  decknix--sidebar-previous-sessions)))))
    ;; Off by default: Previous is a history, not a queue, and `C-c s s'
    ;; finds any of it on demand.
    (when (and decknix-sidebar-show-previous prev)
      (insert "\n")
      (setq line-num (1+ line-num))
      (decknix--sidebar-render-section-header
       (format "Previous (%d)" (length prev))
       'previous)
      (setq line-num (1+ line-num))
      (dolist (group (decknix--sidebar-group-previous-entries
                      prev (if (boundp 'decknix--sidebar-session-group-mode)
                               decknix--sidebar-session-group-mode 'off)))
        ;; A nil label is the ungrouped case (`G' off): render the rows
        ;; straight, with no heading, exactly as before.
        (when (car group)
          (insert (propertize (format " %s (%d)" (car group) (length (cdr group)))
                              'face 'font-lock-doc-face)
                  "\n")
          (setq line-num (1+ line-num)))
      (dolist (entry (cdr group))
        (let* (;; Re-derive the label from the *current* tag store
               ;; (keyed by conv-key) so tags added or changed after
               ;; the snapshot was recorded show immediately, matching
               ;; the Saved-Sessions section.  Falls back to the baked
               ;; `name' (sans `*Auggie: ...*' wrapper) then "unknown".
               (short (decknix--sidebar-previous-display-name entry))
               (prev-conv-key (alist-get 'conv-key entry))
               (pr-badge (if prev-conv-key
                             (decknix--hub-pr-badge prev-conv-key)
                           ""))
               (attention-icons
                (if prev-conv-key
                    (decknix--hub-session-attention-icons prev-conv-key)
                  ""))
               (progress-badge
                (if (and decknix--sidebar-show-progress
                         prev-conv-key
                         (fboundp 'decknix-progress--sidebar-badge))
                    (decknix-progress--sidebar-badge prev-conv-key)
                  ""))
               (line (concat "  "
                             (propertize "○" 'face 'font-lock-comment-face)
                             " "
                             (propertize short 'face 'font-lock-comment-face)
                             pr-badge attention-icons progress-badge)))
          (setq line (propertize line
                                'decknix-previous-session entry))
          (insert line "\n")
          (setq line-num (1+ line-num))
          ;; Expanded PR lines when toggle is on — grouped by repo
          (when (and decknix--hub-expand-prs prev-conv-key)
            (setq line-num
                  (+ line-num
                     (decknix--hub-render-session-prs
                      prev-conv-key decknix--hub-expand-prs
                      'font-lock-comment-face)))))))))
  line-num)

;; -- Previous sessions: window helper --
(defun decknix--sidebar-find-main-window ()
  "Return the first live non-side, non-sidebar leaf window.
`window-main-window' can return an internal (non-live) node when
multiple content tiles are open, causing `window-live-p' to return
nil and the sidebar to remain selected.  Walking every leaf window
and picking the first that is not a side window and not the sidebar
buffer is robust to any tiling layout."
  (let ((target nil)
        (sidebar-name (or (bound-and-true-p
                           agent-shell-workspace-sidebar-buffer-name)
                          "*Agent Sidebar*")))
    (walk-windows
     (lambda (win)
       (when (and (not target)
                  (not (window-parameter win 'window-side))
                  (not (string= (buffer-name (window-buffer win))
                                sidebar-name)))
         (setq target win)))
     nil nil)
    target))

;; -- Previous sessions: restore action --
(defun decknix--sidebar-restore-previous-session (entry &optional focus)
  "Resume the previous session described by ENTRY.
When FOCUS is non-nil (or called interactively), switch to the restored
session buffer in the main window after a short delay.

The stored `session-id' in ENTRY is a snapshot of the conversation at
save time; auggie writes a new session file on every interrupt/compose
so by the time the user restores, a newer snapshot for the same
conv-key usually exists.  Resuming the stored session-id would drop
anything added after save, so we first resolve conv-key → latest
session-id and pass that to `--resume'.  The stored sid is used only
as a fallback when no newer snapshot is found (e.g. conv-key missing
or the session list is stale)."
  (let* ((stored-sid (alist-get 'session-id entry))
         (workspace (alist-get 'workspace entry))
         (conv-key (alist-get 'conv-key entry))
         (latest-sid (decknix--agent-latest-session-id-for-conv-key conv-key))
         ;; Prefer the freshest snapshot for this conversation; fall back
         ;; to the stored (possibly stale) sid only when none is found.
         (sid (or latest-sid stored-sid))
         ;; Re-derive from the current tag store (same helper as the
         ;; render path) so the resumed buffer's name hint reflects
         ;; live tags rather than the stale baked-in `name'.
         (display-name (decknix--sidebar-previous-display-name entry)))
    ;; Surface a silent fall-back to the stored snapshot: when a conv-key
    ;; is present but resolves to no fresh session, the resumed context
    ;; may be older than the user expects (e.g. continued work that was
    ;; never linked back to the conversation).  Warn rather than resume
    ;; the stale snapshot invisibly.
    (when (and conv-key (not latest-sid) stored-sid)
      (message
       "decknix: no fresh session for this conversation; resuming stored snapshot %s"
       stored-sid))
    (if (not sid)
        (message "Cannot restore: no session ID")
      ;; Select a non-sidebar content window so agent-session-resume
      ;; captures it as `(selected-window)'.  `window-main-window'
      ;; returns a non-live internal node when multiple tiles exist,
      ;; causing `window-live-p' to fail and leaving the sidebar
      ;; selected — sessions then open inside the sidebar panel.
      ;; `decknix--sidebar-find-main-window' walks leaf windows and is
      ;; immune to the internal-node problem.
      (let ((main (decknix--sidebar-find-main-window)))
        (when (window-live-p main)
          (select-window main)))
      ;; resume now handles display-action override internally.
      ;; When restoring in background (focus=nil), wrap the resume call
      ;; in `save-window-excursion' so the window configuration is
      ;; restored after the buffer is created.  This prevents each
      ;; background restore from replacing the main window's buffer,
      ;; which would otherwise make all-but-the-last session appear
      ;; invisible (the 2s focus timer would then show the first session,
      ;; giving the impression that only 1 was restored).  The buffer IS
      ;; created and appears in the Live section of the sidebar.
      (let ((new-buf (if focus
                         (decknix--agent-session-resume
                          sid 20 display-name workspace conv-key)
                       (save-window-excursion
                         (decknix--agent-session-resume
                          sid 20 display-name workspace conv-key nil t)))))
        ;; Remove from previous list since it's now live.  When
        ;; the entry has a conv-key, clear ALL entries sharing
        ;; that key — auggie writes multiple on-disk snapshots
        ;; per conversation, so the saved state file may carry
        ;; two rows (different sids, same conv-key) that both
        ;; resolve to the same live buffer.  Sid matching is
        ;; kept as a fallback for conv-key-less entries.
        (setq decknix--sidebar-previous-sessions
              (seq-filter (lambda (e)
                            (let ((esid (alist-get 'session-id e))
                                  (eck (alist-get 'conv-key e)))
                              (not (or (and conv-key eck
                                            (equal eck conv-key))
                                       (equal esid stored-sid)
                                       (equal esid sid)))))
                          decknix--sidebar-previous-sessions))
        (when (fboundp 'agent-shell-workspace-sidebar-refresh)
          (agent-shell-workspace-sidebar-refresh))
        ;; Ensure focus moves to the restored buffer after async
        ;; setup (rename, prepopulate) completes.
        (when (and focus new-buf)
          (run-at-time 2.0 nil
            (eval `(lambda ()
                     (let ((buf ,new-buf))
                       (when (and buf (buffer-live-p buf))
                         ;; Use the same leaf-window walker as the
                         ;; synchronous path so multi-tile frames work.
                         (let ((main (decknix--sidebar-find-main-window)))
                           (when (window-live-p main)
                             (set-window-buffer main buf)
                             (select-window main)
                             (with-current-buffer buf
                               (goto-char (point-max)))
                             (set-window-point main (point-max))))))) t)))))))


(defun decknix--sidebar-restore-all-previous ()
  "Restore all previous live sessions.
Focuses the first restored session in the main window."
  (interactive)
  (let ((entries (copy-sequence decknix--sidebar-previous-sessions)))
    (if (null entries)
        (message "No previous sessions to restore")
      ;; Restore first one with focus, rest without
      (decknix--sidebar-restore-previous-session (car entries) t)
      (dolist (entry (cdr entries))
        (decknix--sidebar-restore-previous-session entry))
      (message "Restored %d sessions" (length entries)))))

;; -- Previous session actions --
(defun decknix--nav-previous-item-actions (entry)
  "Show an action menu for a previous session ENTRY."
  (let ((name (or (alist-get 'name entry) "unknown")))
    (run-at-time 0.05 nil
      (eval `(lambda ()
               (let ((choice (read-char-choice
                              ,(format "%s: [r]estore [d]ismiss [q]uit"
                                       (if (string-match "\\*Auggie: \\(.*\\)\\*" name)
                                           (match-string 1 name)
                                         name))
                              '(?r ?d ?q))))
                 (pcase choice
                   (?r (decknix--sidebar-restore-previous-session ',entry t))
                   (?d
                    ;; Persist the dismissal so it survives restarts:
                    ;; now that previous-sessions has its own snapshot
                    ;; file (restored across hot-reloads), the dismissal
                    ;; needs its own file too.
                    (let ((key
                           (decknix--live-sessions-entry-key ',entry)))
                      (when key
                        (decknix--live-sessions-dismiss key)))
                    (setq decknix--sidebar-previous-sessions
                          (seq-filter
                           (lambda (e)
                             (not (equal (alist-get 'session-id e)
                                         ',(alist-get 'session-id entry))))
                           decknix--sidebar-previous-sessions))
                    (when (fboundp 'agent-shell-workspace-sidebar-refresh)
                      (agent-shell-workspace-sidebar-refresh))
                    (message "Dismissed"))
                   (?q (message "Cancelled"))))) t))))

(provide 'decknix-agent-shell-workspace)
;;; decknix-agent-shell-workspace.el ends here

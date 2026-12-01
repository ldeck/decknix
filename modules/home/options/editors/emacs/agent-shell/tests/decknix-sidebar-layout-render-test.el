;;; decknix-sidebar-layout-render-test.el --- Tests for the layout render -*- lexical-binding: t -*-

;;; Commentary:
;;
;; The render is mostly `insert', so what is worth pinning is the part that
;; can silently change meaning: the feed items the Reviews section folds in.
;;
;; Requests used to be its own section behind four visibility filters.
;; Folding it into Reviews without reapplying them would re-show every
;; draft, conflicted and already-reviewed PR those filters exist to hide --
;; a regression that looks like a feature ("more rows!") and would be hard
;; to attribute later.

;;; Code:

(require 'ert)
(require 'cl-lib)
(require 'decknix-sidebar-layout-render)

;; The hub bulk module owns the real special variable, but the isolated
;; layout-render package tests do not load it. A value is required here:
;; a bare `(defvar decknix--hub-reviews)' is only a compiler hint, so the
;; lexical `let' fixtures would never reach the renderer's dynamic read.
(defvar decknix--hub-reviews nil)
(defvar decknix--hub-wip nil)
(defvar decknix--hub-kargo-stages nil)
(defvar decknix--hub-deploys nil)
(defvar decknix--hub-jira-tasks nil)
;; Upstream agent-shell-attention's pending table, special for the same reason.
(defvar agent-shell-attention--pending nil)

(ert-deftest decknix-layout-render--feed-items-obey-the-request-filters ()
  "Every item passes through all five filters, not none of them."
  (let ((decknix--hub-reviews
         '((items . (((repo . "o/a") (number . 1))
                     ((repo . "o/b") (number . 2))
                     ((repo . "o/c") (number . 3)))))))
    (cl-letf (((symbol-function 'decknix--hub-requests-attention-visible-p)
               (lambda (i) (not (equal 1 (alist-get 'number i)))))
              ((symbol-function 'decknix--hub-requests-reviewed-visible-p)
               (lambda (i) (not (equal 2 (alist-get 'number i)))))
              ((symbol-function 'decknix--hub-requests-draft-visible-p)
               (lambda (_i) t))
              ((symbol-function 'decknix--hub-requests-conflict-visible-p)
               (lambda (_i) t))
              ((symbol-function 'decknix--hub-requests-not-mine-visible-p)
               (lambda (_i) t)))
      (should (equal '(3) (mapcar (lambda (i) (alist-get 'number i))
                                  (decknix--layout-feed-items)))))))

(ert-deftest decknix-layout-render--every-filter-is-consulted ()
  "A filter left out of the conjunction is a silent regression; assert each
one can veto on its own."
  (dolist (vetoer '(decknix--hub-requests-attention-visible-p
                    decknix--hub-requests-reviewed-visible-p
                    decknix--hub-requests-draft-visible-p
                    decknix--hub-requests-conflict-visible-p
                    decknix--hub-requests-not-mine-visible-p))
    (let ((decknix--hub-reviews '((items . (((repo . "o/a") (number . 1)))))))
      (cl-letf (((symbol-function 'decknix--hub-requests-attention-visible-p)
                 (lambda (_i) t))
                ((symbol-function 'decknix--hub-requests-reviewed-visible-p)
                 (lambda (_i) t))
                ((symbol-function 'decknix--hub-requests-draft-visible-p)
                 (lambda (_i) t))
                ((symbol-function 'decknix--hub-requests-conflict-visible-p)
                 (lambda (_i) t))
                ((symbol-function 'decknix--hub-requests-not-mine-visible-p)
                 (lambda (_i) t)))
        (should (= 1 (length (decknix--layout-feed-items))))
        (cl-letf (((symbol-function vetoer) (lambda (_i) nil)))
          (should-not (decknix--layout-feed-items)))))))

(ert-deftest decknix-layout-render--no-feed-is-empty-not-an-error ()
  "The sidebar renders before the first hub poll returns."
  (let ((decknix--hub-reviews nil))
    (should-not (decknix--layout-feed-items))))

;; --- expansion state --------------------------------------------------

(ert-deftest decknix-layout-render--expansion-round-trips-through-a-file ()
  "Expansion has to survive a restart, like the other sidebar toggles."
  (let* ((tmp (make-temp-file "decknix-layout" nil ".el"))
         (decknix--layout-state-file tmp)
         (decknix--layout-expanded (make-hash-table :test 'equal)))
    (unwind-protect
        (progn
          (puthash "widget" t decknix--layout-expanded)
          (puthash "metabase" t decknix--layout-expanded)
          (decknix--layout-save-state)
          (clrhash decknix--layout-expanded)
          (should-not (decknix--layout-expanded-p "widget"))
          (decknix--layout-load-state)
          (should (decknix--layout-expanded-p "widget"))
          (should (decknix--layout-expanded-p "metabase"))
          (should-not (decknix--layout-expanded-p "never-expanded")))
      (delete-file tmp))))

(ert-deftest decknix-layout-render--collapsed-repos-are-not-persisted ()
  "Only the expanded set is written, so a collapse actually sticks."
  (let* ((tmp (make-temp-file "decknix-layout" nil ".el"))
         (decknix--layout-state-file tmp)
         (decknix--layout-expanded (make-hash-table :test 'equal)))
    (unwind-protect
        (progn
          (puthash "widget" t decknix--layout-expanded)
          (remhash "widget" decknix--layout-expanded)
          (decknix--layout-save-state)
          (decknix--layout-load-state)
          (should-not (decknix--layout-expanded-p "widget")))
      (delete-file tmp))))

(ert-deftest decknix-layout-render--missing-state-file-is-harmless ()
  (let ((decknix--layout-state-file "/nonexistent/dir/state.el")
        (decknix--layout-expanded (make-hash-table :test 'equal)))
    (should-not (decknix--layout-load-state))
    (should-not (decknix--layout-expanded-p "widget"))))

;; --- session name shortening ------------------------------------------

(ert-deftest decknix-layout-render--strips-the-agent-wrapper ()
  "Row width is 48 columns; `*Claude: ' is nine of them spent on nothing."
  (should (equal "decknix/examplecloud"
                 (decknix--layout-short-name "*Claude: decknix/examplecloud*")))
  (should (equal "pilot/us" (decknix--layout-short-name "*Pi: pilot/us*")))
  (should (equal "" (decknix--layout-short-name nil))))


;; --- row width and colour --------------------------------------------

(ert-deftest decknix-layout-render--width-comes-from-the-sidebar-window ()
  "`window-width' with no argument answers for whichever window is selected
when the render runs.  Measured 95 against the sidebar's 48, which padded
every row 47 columns too wide and pushed its right-hand value out of view."
  (let ((buf (generate-new-buffer " sb")))
    (unwind-protect
        (with-current-buffer buf
          (let ((win (display-buffer-in-side-window buf '((side . left)))))
            (should (window-live-p win))
            (with-selected-window win
              (ignore-errors (window-resize win (- 40 (window-width win)) t t)))
            ;; Selected window is NOT the sidebar here, which is the case
            ;; that broke: the bare call would answer for the other one.
            (should (= (window-max-chars-per-line win) (decknix--layout-sidebar-width)))
            ;; The line-number gutter is not row width: counting it pushed
            ;; every row's right-hand status past the edge.
            (setq-local display-line-numbers t)
            (should (<= (decknix--layout-sidebar-width)
                        (- (window-width win)
                           (with-selected-window win (ceiling (line-number-display-width 'columns))))))))
      (ignore-errors (delete-window (get-buffer-window buf)))
      (kill-buffer buf))))

(ert-deftest decknix-layout-render--width-falls-back-when-undisplayed ()
  "A render into a buffer no window is showing must not error."
  (with-temp-buffer
    (should (integerp (decknix--layout-sidebar-width)))))

(ert-deftest decknix-layout-render--pr-row-is-not-one-uniform-face ()
  "The whole row used to be painted a single severity face, which is what
made draft-versus-conflicting and human-versus-bot unreadable without
decoding the glyph shapes."
  (let* ((pr (list :number 240 :repo "widget" :branch "b"
                   :pr '((title . "ship scenario spec") (draft . t)
                         (author_kind . "human")
                         (ci . ((status . "pass"))))))
         (row (decknix--layout-pr-row pr 48))
         (faces (let (acc (i 0))
                  (while (< i (length row))
                    (push (get-text-property i 'face row) acc)
                    (setq i (1+ i)))
                  (delete-dups acc))))
    (should (> (length faces) 1))))

(ert-deftest decknix-layout-render--pr-row-prefers-the-title-over-the-branch ()
  (let ((pr (list :number 240 :branch "enhancement/PLAT-1039-envelope"
                  :pr '((title . "ship scenario spec")))))
    (should (string-match-p "ship scenario spec"
                            (decknix--layout-pr-row pr 60)))))

(ert-deftest decknix-layout-render--pr-row-falls-back-to-the-branch ()
  "A feed item with no title must still identify its row."
  (let ((pr (list :number 240 :branch "my-branch" :pr nil)))
    (should (string-match-p "my-branch" (decknix--layout-pr-row pr 60)))))

(ert-deftest decknix-layout-render--pr-row-never-exceeds-its-width ()
  "The glyphs are the part worth keeping when space runs out, so the title
truncates rather than pushing them off the end."
  (let ((pr (list :number 12345 :branch "b"
                  :pr (list (cons 'title (make-string 300 ?x))))))
    (dolist (w '(24 32 48 80))
      (should (<= (string-width (decknix--layout-pr-row pr w)) w)))))

(ert-deftest decknix-layout-render--a-worktree-is-a-hollow-shape ()
  "Hollow, because a worktree is the stage before a PR.  Dotted while
nothing is known about its build -- which is every worktree today, since
the audit records no build status at all."
  (should (equal "◌" (substring-no-properties
                      (decknix--layout-wt-glyph '(:branch "b"))))))

(ert-deftest decknix-layout-render--a-worktree-is-grey-until-a-build-is-known ()
  "Grey means nothing reported, which is honest: nothing runs or records
a per-worktree build."
  (should (eq 'shadow (get-text-property
                       0 'face (decknix--layout-wt-glyph '(:branch "b"))))))

(ert-deftest decknix-layout-render--a-merged-worktree-is-a-square ()
  (should (equal "■" (substring-no-properties
                      (decknix--layout-wt-glyph '(:merged t))))))

(ert-deftest decknix-layout-render--dirty-and-orphan-are-markers-not-the-shape ()
  "Both can be true at once.  As a single glyph one hid the other, and
uncommitted work is the state here that can actually be lost; as separate
markers both are visible."
  (let ((m (substring-no-properties
            (decknix--layout-wt-markers '(:dirty t :orphan t)))))
    (should (string-match-p "✎" m))
    (should (string-match-p "⑂" m))))

(ert-deftest decknix-layout-render--a-clean-worktree-has-no-markers ()
  (should (equal "" (substring-no-properties
                     (decknix--layout-wt-markers '(:branch "b"))))))

(ert-deftest decknix-layout-render--dirty-is-amber-and-orphan-is-red ()
  "They mean different things and must not read alike."
  (let ((d (decknix--layout-wt-markers '(:dirty t)))
        (o (decknix--layout-wt-markers '(:orphan t))))
    (should (eq 'warning (get-text-property 0 'face d)))
    (should (eq 'error (get-text-property 0 'face o)))))

;; --- the unattended section's summary rows ---------------------------
;;
;; The repo rows this section replaced carried NO text property, so RET on
;; one did nothing.  A count row that cannot reach its own remedy repeats
;; that in a smaller space, which is why the property is pinned here.

(defun decknix-lr-test--render-dormant (dormant)
  "Return the rendered unattended WIP group for DORMANT."
  (with-temp-buffer
    (decknix--layout-render-dormant 0 48 dormant)
    (buffer-string)))

(ert-deftest decknix-layout-render--orphan-count-can-reach-its-remedy ()
  (let* ((out (decknix-lr-test--render-dormant
               (list :worktrees (list (list :branch "a" :orphan t)))))
         (pos (string-match "orphaned" out)))
    (should pos)
    (should (get-text-property pos 'decknix-layout-orphan-prune out))))

(ert-deftest decknix-layout-render--a-clean-worktree-gets-no-row ()
  "Only the counted summary, so the section cannot fill up with rows that
hold no decision."
  (let ((out (decknix-lr-test--render-dormant
              (list :worktrees (list (list :branch "quiet-branch"))))))
    (should-not (string-match-p "quiet-branch" out))
    (should (string-match-p "1 quiet" out))))

(ert-deftest decknix-layout-render--a-dirty-worktree-is-named ()
  "Uncommitted work is the one thing here that can be lost, so it is never
reduced to a count."
  (let ((out (decknix-lr-test--render-dormant
              (list :worktrees (list (list :branch "has-work" :dirty t))))))
    (should (string-match-p "has-work" out))))

(ert-deftest decknix-layout-render--nothing-unattended-renders-nothing ()
  (should (equal "" (decknix-lr-test--render-dormant nil))))

(ert-deftest decknix-layout-render--the-limit-bounds-rows-and-names-the-tail ()
  (let* ((decknix-sidebar-layout-dormant-limit 2)
         (out (decknix-lr-test--render-dormant
               (list :worktrees (list (list :branch "w1" :dirty t)
                                      (list :branch "w2" :dirty t)
                                      (list :branch "w3" :dirty t))))))
    (should (string-match-p "w1" out))
    (should-not (string-match-p "w3" out))
    (should (string-match-p "1 more over the limit" out))))

(ert-deftest decknix-layout-render--unattended-items-sit-under-their-repo ()
  "Unattended rows used to name a PR or branch with no repo beside it."
  (let ((out (decknix-lr-test--render-dormant
              (list :worktrees (list (list :branch "has-work" :dirty t
                                           :repo "exampleowner/feedx-integration"))))))
    (should (string-match-p "\\` ▾ unattended (1)" out))
    (should-not (string-match-p "no session" out))
    (should (string-match-p "⇡ feedx-integration" out))
    (should (< (string-match "feedx-integration" out) (string-match "has-work" out)))))

(ert-deftest decknix-layout-render--unattended-work-folds-under-its-heading ()
  (let ((decknix--layout-expanded (make-hash-table :test 'equal))
        (dormant (list :worktrees (list (list :branch "has-work" :dirty t :repo "o/r")))))
    (puthash "wip-collapsed:unattended" t decknix--layout-expanded)
    (let ((out (decknix-lr-test--render-dormant dormant)))
      (should (string-match-p "\\` ▸ unattended (1)\n\\'" out)))))

(ert-deftest decknix-layout-render--the-sidebar-has-no-line-number-gutter ()
  "The gutter took four columns the rows were sized for: `rea', `wo'."
  (with-temp-buffer
    (setq-local display-line-numbers t)
    (decknix-sidebar-layout-setup-buffer)
    (should-not display-line-numbers)
    (should truncate-lines))
  (should (memq #'decknix-sidebar-layout-setup-buffer
                (default-value 'agent-shell-workspace-sidebar-mode-hook))))

(ert-deftest decknix-layout-render--the-legend-names-every-glyph ()
  (let ((text (decknix-sidebar-legend-text)))
    (dolist (g '("Ω" "π" "◐" "●" "■" "✓" "⊖" "↻" "!" "◆N" "↩" "‥N" "i" "β" "." "@" "~"
                 "⇢" "→" "·" "✗" "?" "⚑" "⑂" "⇡" "✓none"))
      (should (string-match-p (concat "^ *" (regexp-quote g) " ") text)))
    (dolist (c '("red" "amber" "green" "grey" "plain"))
      (should (string-match-p c text)))
    (should (string-match-p "^ *amber .*⚑" text))
    (should-not (string-match-p "^ *purple " text))))

(ert-deftest decknix-layout-render--a-review-worktree-row-names-its-pr ()
  (let ((out (decknix-lr-test--render-dormant
              (list :worktrees (list (list :branch "dfebdad" :dirty t :repo "o/r"
                                           :path "/r/x-worktrees/pr-301"))))))
    (should (string-match-p "review #301" out))
    (should-not (string-match-p "dfebdad" out))))

(ert-deftest decknix-layout-render--review-title-matches-repo-case-insensitively ()
  (let ((decknix--hub-reviews
         '((items . (((repo . "ExampleOwner/widget") (number . 20742) (title . "Tidy")))))))
    (should (equal "Tidy" (decknix--layout-review-title "exampleowner/widget" 20742)))
    (should-not (decknix--layout-review-title "exampleowner/widget" 1))))

;; --- sub-agent rows ----------------------------------------------------

(defun decknix-lr-test--render-subagents (pairs &optional expanded hide-finished)
  "Render PAIRS, listing finished sub-agents unless HIDE-FINISHED."
  (let ((decknix-sidebar-show-finished-subagents (not hide-finished)))
    (cl-letf (((symbol-function 'decknix--layout-subagents-of) (lambda (_b) pairs))
              ((symbol-function 'decknix--layout-expanded-p) (lambda (_k) expanded)))
      (with-temp-buffer
        (decknix--layout-render-subagents 0 "*parent*" 48)
        (buffer-string)))))

(defconst decknix-lr-test--subs
  (list (cons '((agentType . "pr-implementer") (description . "Contacts 01.2 to ready")) 'running)
        (cons '((agentType . "pr-shepherd") (description . "dry draft-to-ready #1051")) 'done)
        (cons '((agentType . "Explore") (description . "find the enqueuer")) 'stopped)))

;; --- finished sub-agents hidden by default --------------------------------

(ert-deftest decknix-layout-render--finished-subagents-are-hidden-by-default ()
  (should-not (eval (car (get 'decknix-sidebar-show-finished-subagents 'standard-value)) t)))

(ert-deftest decknix-layout-render--all-finished-subagents-take-no-row ()
  (let ((out (decknix-lr-test--render-subagents (cdr decknix-lr-test--subs) t t)))
    (should (equal "" out))))

(ert-deftest decknix-layout-render--hidden-finished-leaves-a-lone-live-child-as-itself ()
  (let ((out (decknix-lr-test--render-subagents decknix-lr-test--subs nil t)))
    (should (= 1 (length (split-string out "\n" t))))
    (should (string-match-p "pr-implementer: Contacts" out))
    (should-not (string-match-p "agents" out))))

(ert-deftest decknix-layout-render--hidden-finished-counts-and-lists-only-live-ones ()
  (let* ((subs (cons (cons '((agentType . "Explore") (description . "map callers")) 'active)
                     decknix-lr-test--subs))
         (collapsed (decknix-lr-test--render-subagents subs nil t))
         (expanded (decknix-lr-test--render-subagents subs t t)))
    (should (string-match-p "2 agents ◐1 ◐1" collapsed))
    (should-not (string-match-p "[●■]" collapsed))
    (should (= 3 (length (split-string expanded "\n" t))))
    (should (string-match-p "Explore: map callers" expanded))
    (should-not (string-match-p "pr-shepherd\\|find the enqueuer" expanded))))

(ert-deftest decknix-layout-render--shown-finished-subagents-are-counted-and-listed ()
  (let ((out (decknix-lr-test--render-subagents (cdr decknix-lr-test--subs) t)))
    (should (string-match-p "2 agents ■1 ●1" out))
    (should (string-match-p "pr-shepherd: dry draft-to-ready" out))))

(ert-deftest decknix-layout-render--several-subagents-take-one-row ()
  (let ((out (decknix-lr-test--render-subagents decknix-lr-test--subs)))
    (should (= 1 (length (split-string out "\n" t))))
    (should (string-match-p "3 agents" out))
    (should-not (string-match-p "pr-implementer" out))))

(ert-deftest decknix-layout-render--expanded-subagents-say-what-each-is-doing ()
  (let ((out (decknix-lr-test--render-subagents decknix-lr-test--subs t)))
    (should (= 4 (length (split-string out "\n" t))))
    (should (string-match-p "pr-implementer: Contacts 01.2" out))
    (should (string-match-p "pr-shepherd: dry draft-to-ready" out))
    (should (string-match-p "Explore: find the enqueuer" out))
    (should-not (string-match-p "?" out))))

(ert-deftest decknix-layout-render--one-subagent-is-shown-as-itself ()
  (let ((out (decknix-lr-test--render-subagents (list (car decknix-lr-test--subs)))))
    (should (= 1 (length (split-string out "\n" t))))
    (should (string-match-p "pr-implementer: Contacts" out))))

(ert-deftest decknix-layout-render--subagent-rows-never-exceed-the-width ()
  (let ((out (decknix-lr-test--render-subagents
              (list (cons '((agentType . "pr-implementer")
                            (description . "an extremely long task description that cannot possibly fit"))
                          'running)))))
    (dolist (l (split-string out "\n" t)) (should (<= (string-width l) 48)))))

(ert-deftest decknix-layout-render--the-last-assistant-message-is-read-from-the-tail ()
  (let ((f (make-temp-file "dk-sub-" nil ".jsonl")))
    (unwind-protect
        (progn
          (with-temp-file f
            (insert (json-encode '((message . ((role . "user") (content . "go"))))) "\n"
                    (json-encode '((message . ((role . "assistant") (content . [((type . "text") (text . "first"))]))))) "\n"
                    (json-encode '((message . ((role . "assistant") (content . [((type . "text") (text . "PR #1051 is ready"))]))))) "\n"))
          (should (equal "PR #1051 is ready" (decknix--layout-subagent-last-text f))))
      (delete-file f))))

(ert-deftest decknix-layout-render--a-long-subagent-list-is-capped ()
  "One session had run 156."
  (let* ((decknix-sidebar-layout-subagent-limit 10)
         (many (cl-loop for i below 25
                        collect (cons `((agentType . "x") (description . ,(format "task %d" i))) 'done)))
         (out (decknix-lr-test--render-subagents many t)))
    (should (= 12 (length (split-string out "\n" t))))
    (should (string-match-p "25 agents" out))
    (should (string-match-p "15 more" out))))

;; --- RET on session-bearing rows ---------------------------------------

(defmacro decknix-lr-test--with-buffers (names &rest body)
  "Run BODY with live buffers called NAMES, killed afterwards."
  (declare (indent 1))
  `(let ((bufs (mapcar #'get-buffer-create ,names)))
     (unwind-protect (progn ,@body)
       (mapc #'kill-buffer bufs))))

(defun decknix-lr-test--render-wip (sessions)
  "Return the rendered WIP section for SESSIONS."
  (cl-letf (((symbol-function 'decknix--layout-sessions) (lambda () sessions))
            ((symbol-function 'decknix--layout-wip-repos) (lambda () nil))
            ((symbol-function 'decknix--layout-worktrees) (lambda () nil))
            ((symbol-function 'decknix--layout-subagents-of) (lambda (_b) nil))
            ((symbol-function 'decknix--sidebar-render-section-header)
             (lambda (title &optional _id) (insert " " title "\n"))))
    (decknix-layout-invalidate-wip)
    (with-temp-buffer
      (decknix--layout-render-wip 0 48)
      (buffer-string))))

(ert-deftest decknix-layout-render--a-wip-row-carries-the-upstream-buffer-property ()
  "Upstream goto reads `agent-shell-workspace-buffer'; a WIP row without it
answered \"No live agent buffer at point\"."
  (decknix-lr-test--with-buffers '("*Claude: dk-wip*")
    (let* ((out (decknix-lr-test--render-wip
                 '(("*Claude: dk-wip*" nil nil "asking" nil nil))))
           (pos (string-match "dk-wip" out)))
      (should pos)
      (should (eq (get-buffer "*Claude: dk-wip*")
                  (get-text-property pos 'agent-shell-workspace-buffer out))))))

(ert-deftest decknix-layout-render--buffer-at-falls-back-to-the-layout-name ()
  (decknix-lr-test--with-buffers '("*Claude: dk-a*")
    (with-temp-buffer
      (insert (propertize "row" 'decknix-layout-buffer "*Claude: dk-a*") "\n"
              (propertize "row" 'decknix-layout-session '("*Claude: dk-a*")) "\n"
              (propertize "row" 'decknix-layout-buffer "*gone*") "\n")
      (should (eq (get-buffer "*Claude: dk-a*") (decknix-layout-buffer-at 1)))
      (should (eq (get-buffer "*Claude: dk-a*") (decknix-layout-buffer-at 5)))
      (should-not (decknix-layout-buffer-at 9)))))

(defun decknix-lr-test--ret-on-pr (key sessions)
  "Return `decknix-layout-ret-action' on a PR row for KEY given SESSIONS."
  (cl-letf (((symbol-function 'decknix--layout-sessions) (lambda () sessions)))
    (with-temp-buffer
      (insert (propertize "pr" 'decknix-layout-pr (list :key key)
                          'decknix-hub-type 'request))
      (decknix-layout-ret-action 1))))

(ert-deftest decknix-layout-render--ret-on-a-covered-pr-goes-to-its-session ()
  (decknix-lr-test--with-buffers '("*Claude: pr-widget-1*")
    (should (equal (list 'goto (get-buffer "*Claude: pr-widget-1*"))
                   (decknix-lr-test--ret-on-pr
                    "widget#1" '(("*Claude: pr-widget-1*" nil ("widget#1") "asking")))))))

(ert-deftest decknix-layout-render--ret-on-a-doubly-covered-pr-offers-a-choice ()
  (decknix-lr-test--with-buffers '("*Claude: a*" "*Claude: b*")
    (let ((action (decknix-lr-test--ret-on-pr
                   "widget#1" '(("*Claude: a*" nil ("widget#1") "asking")
                                ("*Claude: b*" nil ("widget#1") "ready")))))
      (should (eq 'choose (car action)))
      (should (= 2 (length (cadr action)))))))

(ert-deftest decknix-layout-render--ret-on-an-uncovered-pr-is-the-default ()
  "No session: nil, so the caller opens the request menu."
  (should-not (decknix-lr-test--ret-on-pr "widget#1" nil))
  (should-not (decknix-lr-test--ret-on-pr
               "widget#1" '(("*Claude: not-live*" nil ("widget#1") "asking")))))

;; --- row motion and the next session needing you ---------------------

(defun decknix-lr-test--rows ()
  "Insert a sidebar-like buffer: header, session rows, a tail, a PR row."
  (insert " Needs you\n"
          (propertize " ⚑  a" 'decknix-layout-buffer "*Claude: a*") "\n"
          "\n"
          (propertize " ·  3 quiet" 'face 'shadow) "\n"
          (propertize " ⚑  b" 'decknix-layout-buffer "*Claude: b*") "\n"
          (propertize "    #9" 'decknix-layout-pr '(:key "r#9")) "\n")
  (goto-char (point-min)))

(ert-deftest decknix-layout-render--n-and-p-skip-rows-without-an-action ()
  (with-temp-buffer
    (decknix-lr-test--rows)
    (decknix-layout-next-row)
    (should (looking-at " ⚑  a"))
    (decknix-layout-next-row)
    (should (looking-at " ⚑  b"))
    (decknix-layout-next-row)
    (should (looking-at "    #9"))
    ;; At the last actionable row, n stays put rather than running off.
    (decknix-layout-next-row)
    (should (looking-at "    #9"))
    (decknix-layout-prev-row)
    (should (looking-at " ⚑  b"))
    (decknix-layout-prev-row 2)
    (should (looking-at " ⚑  a"))))

(ert-deftest decknix-layout-render--j-walks-sessions-in-jump-order ()
  (decknix-lr-test--with-buffers '("*Claude: a*" "*Claude: b*")
    (let ((decknix-attention--seen (make-hash-table :test 'eq :weakness 'key)))
      (cl-letf (((symbol-function 'decknix--hub-review-session-snapshot)
                 (lambda () '(("*Claude: a*" nil nil "asking")
                              ("*Claude: b*" nil nil "netfail")))))
        (with-temp-buffer
          (decknix-lr-test--rows)
          ;; netfail outranks asking, so b first, then a, then round again.
          (decknix-layout-goto-next-attention)
          (should (looking-at " ⚑  b"))
          (decknix-layout-goto-next-attention)
          (should (looking-at " ⚑  a"))
          (decknix-layout-goto-next-attention)
          (should (looking-at " ⚑  b")))))))

(ert-deftest decknix-layout-render--j-finds-a-session-through-its-pr-row ()
  "A review session with no row of its own is reached through its PR."
  (decknix-lr-test--with-buffers '("*Claude: pr-r-9*")
    (let ((decknix-attention--seen (make-hash-table :test 'eq :weakness 'key))
          (sessions '(("*Claude: pr-r-9*" nil ("r#9") "asking"))))
      (cl-letf (((symbol-function 'decknix--hub-review-session-snapshot)
                 (lambda () sessions))
                ((symbol-function 'decknix--layout-sessions) (lambda () sessions)))
        (with-temp-buffer
          (decknix-lr-test--rows)
          (decknix-layout-goto-next-attention)
          (should (looking-at "    #9")))))))

;; --- blocked sessions live in Reviews or WIP ---------------------------
;;
;; There is no Needs-you section.  It listed every blocked session first,
;; and each one again in Reviews or WIP.  These pin that nothing it showed
;; is lost: every blocked session has exactly one row, with its question.

(defun decknix-lr-test--render-reviews (sessions &optional feed)
  "Return the rendered Reviews section for SESSIONS with review FEED items."
  (let ((decknix--hub-reviews (and feed (list (cons 'items feed))))
        (decknix-attention--seen (make-hash-table :test 'eq :weakness 'key))
        (decknix--layout-expanded (make-hash-table :test 'equal)))
    (cl-letf (((symbol-function 'decknix--layout-sessions) (lambda () sessions))
              ((symbol-function 'decknix--layout-subagents-of) (lambda (_b) nil))
              ((symbol-function 'decknix--sidebar-render-section-header)
               (lambda (title &optional _id) (insert " " title "\n"))))
      (decknix-layout-invalidate-groups)
      (with-temp-buffer
        (decknix--layout-render-reviews 0 48)
        (buffer-string)))))

(defun decknix-lr-test--row-buffers (text)
  "Return the names of the session rows in rendered TEXT, in order."
  (let (names)
    (with-temp-buffer
      (insert text)
      (goto-char (point-min))
      (while (not (eobp))
        (let ((b (get-text-property (point) 'decknix-layout-buffer)))
          (when (and b (not (get-text-property (point) 'decknix-layout-ask)))
            (push b names)))
        (forward-line 1)))
    (nreverse names)))

(defconst decknix-lr-test--mixed
  '(("*Claude: mine*" nil nil "asking" nil nil)
    ("*Claude: pr-widget-1*" nil ("widget#1") "waiting" nil nil)
    ("*Claude: pr-widget-2*" nil ("widget#2") "ready" nil nil)
    ("*Claude: pr-gone-7*" nil ("gone#7") "asking" nil nil)
    ("*Claude: idle*" nil nil "ready" nil nil))
  "Own and review sessions, blocked and not, one on a merged PR.")

(defconst decknix-lr-test--mixed-feed
  '(((repo . "ExampleOwner/widget") (number . 1))
    ((repo . "ExampleOwner/widget") (number . 2)))
  "The review feed for `decknix-lr-test--mixed': gone#7 has merged.")

(ert-deftest decknix-layout-render--every-blocked-session-has-exactly-one-row ()
  (decknix-lr-test--with-buffers (mapcar #'car decknix-lr-test--mixed)
    (let* ((reviews (decknix-lr-test--row-buffers
                     (decknix-lr-test--render-reviews decknix-lr-test--mixed
                                                      decknix-lr-test--mixed-feed)))
           (wip (decknix-lr-test--row-buffers
                 (let ((decknix--hub-reviews (list (cons 'items decknix-lr-test--mixed-feed))))
                   (decknix-lr-test--render-wip decknix-lr-test--mixed))))
           (both (append reviews wip)))
      (dolist (name '("*Claude: mine*" "*Claude: pr-widget-1*" "*Claude: pr-gone-7*"))
        (should (= 1 (seq-count (lambda (n) (equal n name)) both))))
      (should-not (seq-intersection reviews wip)))))

(ert-deftest decknix-layout-render--a-blocked-review-has-a-row-in-a-collapsed-group ()
  (decknix-lr-test--with-buffers '("*Claude: pr-widget-1*")
    (let* ((out (decknix-lr-test--render-reviews
                 '(("*Claude: pr-widget-1*" nil ("widget#1") "waiting"))
                 '(((repo . "ExampleOwner/widget") (number . 1)))))
           (pos (string-match "#1" out)))
      (should (string-match-p "Reviews (1) — 1 need you" out))
      (should pos)
      ;; Named by its PR alone: the repo is the group it sits under.
      (should (string-match-p (concat "^    " decknix-attention-glyph "  #1 +wait") out))
      (should (string-match-p "pr-widget-1" (get-text-property pos 'help-echo out)))
      (should (eq (get-buffer "*Claude: pr-widget-1*")
                  (get-text-property pos 'agent-shell-workspace-buffer out)))
      ;; Collapsed: no PR rows, so `#1' is only the session's.
      (should (= 1 (with-temp-buffer (insert out) (count-matches "#1" (point-min) (point-max))))))))

(ert-deftest decknix-layout-render--a-blocked-review-on-a-merged-pr-is-not-hidden ()
  "The bug: pr-widget-21531 and friends asked for a decision, their PRs had
left the feed, and their repo folded into \"N more in flight\"."
  (decknix-lr-test--with-buffers '("*Claude: pr-widget-21531*")
    (let* ((out (decknix-lr-test--render-reviews
                 '(("*Claude: pr-widget-21531*" nil ("widget#21531") "asking"))
                 '(((repo . "ExampleOwner/other") (number . 5)))))
           (pos (string-match "#21531" out)))
      (should pos)
      (should (string-match-p "PR gone" out))
      (should (eq (get-buffer "*Claude: pr-widget-21531*")
                  (get-text-property pos 'agent-shell-workspace-buffer out))))))

(ert-deftest decknix-layout-render--no-feed-does-not-call-a-pr-gone ()
  (decknix-lr-test--with-buffers '("*Claude: pr-widget-1*")
    (let ((out (decknix-lr-test--render-reviews
                '(("*Claude: pr-widget-1*" nil ("widget#1") "asking")))))
      (should (string-match-p "#1" out))
      (should-not (string-match-p "PR gone" out)))))

(ert-deftest decknix-layout-render--reviews-blocked-rows-are-ranked ()
  (decknix-lr-test--with-buffers '("*Claude: pr-widget-1*" "*Claude: pr-widget-2*")
    (let ((out (decknix-lr-test--render-reviews
                '(("*Claude: pr-widget-1*" nil ("widget#1") "asking")
                  ("*Claude: pr-widget-2*" nil ("widget#2") "netfail"))
                '(((repo . "ExampleOwner/widget") (number . 1))
                  ((repo . "ExampleOwner/widget") (number . 2))))))
      (should (< (string-match "#2 " out) (string-match "#1 " out))))))

(ert-deftest decknix-layout-render--attention-rows-fit-the-width ()
  (decknix-lr-test--with-buffers '("*Claude: a-very-long-session-name/with/many/tags/indeed*")
    (dolist (indent '(nil "    "))
      (should (<= (string-width
                   (decknix--layout-attention-row
                    '("*Claude: a-very-long-session-name/with/many/tags/indeed*"
                      nil nil "netfail")
                    48 nil indent))
                  48)))))

(ert-deftest decknix-layout-render--wip-heading-counts-who-needs-you ()
  (decknix-lr-test--with-buffers '("*Claude: a*" "*Claude: b*")
    (let ((out (decknix-lr-test--render-wip
                '(("*Claude: a*" nil nil "asking" nil nil)
                  ("*Claude: b*" nil nil "working" nil nil)))))
      (should (string-match-p "WIP (2 · 1 need you)" out)))))

(ert-deftest decknix-layout-render--the-heading-counts-exactly-the-guessed-rows ()
  "`2 inferred' in the heading sat above three `~' rows: it counted
something else.  It now counts the rows marked `~', and says so."
  (decknix-lr-test--with-buffers '("*Claude: coordinator/hx/us*" "*Claude: us/lane-01*"
                                   "*Claude: us/lane-02*")
    (let* ((out (decknix-lr-test--render-wip
                 '(("*Claude: coordinator/hx/us*" ("coordinator" "hx" "us") nil "working" nil nil)
                   ("*Claude: us/lane-01*" ("us" "lane-01") nil "asking" nil nil)
                   ("*Claude: us/lane-02*" ("us" "lane-02") nil "ready" nil nil))))
           (marked (seq-count (lambda (l) (string-match-p "\\`\\s-*~" l))
                              (decknix-lr-test--lines out))))
      (should (= marked 2))
      (should (string-match-p "WIP (3 · 1 need you · 2 ~guessed)" out))
      (should-not (string-match-p "inferred" out)))))

(ert-deftest decknix-layout-render--a-flagged-session-is-flagged-in-wip ()
  "Flagged sessions were listed under Needs you; WIP now has to say so."
  (decknix-lr-test--with-buffers '("*Claude: a*")
    (let ((decknix-attention--flags (make-hash-table :test 'eq)))
      (decknix-attention-flag (get-buffer "*Claude: a*") "new commits")
      (let ((out (decknix-lr-test--render-wip '(("*Claude: a*" nil nil "ready" nil nil)))))
        (should (string-match-p (concat "^ " decknix-attention-glyph "  a ") out))
        (should (string-match-p "↳ new commits" out))))))

;; --- WIP groups ---------------------------------------------------------

(defconst decknix-lr-test--team
  '(("*Claude: coordinator/hx/us*" ("coordinator" "hx" "us") nil "ready" "/c/org/" nil)
    ("*Claude: us/lane-01*" ("us" "lane-01") nil "asking" "/c/org/" nil)
    ("*Claude: lane-03/us*" ("lane-03" "us") nil "working" "/c/org/" nil)
    ("*Claude: solo*" ("solo") nil "ready" "/c/org/" nil)
    ("*Claude: pr-widget-1*" ("review") ("widget#1") "ready" "/c/org/" nil))
  "A coordinator with two lanes, one blocked; a solo session; a review.")

(defmacro decknix-lr-test--with-team (&rest body)
  "Run BODY with the team's buffers live and every WIP group open."
  (declare (indent 0))
  `(decknix-lr-test--with-buffers (mapcar #'car decknix-lr-test--team)
     (let ((decknix--layout-expanded (make-hash-table :test 'equal))
           (decknix-attention--seen (make-hash-table :test 'eq :weakness 'key))
           (decknix-sidebar-layout-wip-show-reviews nil))
       ,@body)))

(defun decknix-lr-test--lines (text)
  "Return TEXT's lines."
  (split-string text "\n" t))

(ert-deftest decknix-layout-render--lanes-nest-under-their-coordinator ()
  (decknix-lr-test--with-team
    (let* ((out (decknix-lr-test--render-wip decknix-lr-test--team))
           (lines (decknix-lr-test--lines out))
           (at (lambda (re) (seq-position lines re (lambda (l re) (string-match-p re l))))))
      ;; Coordinator, its lanes (indented, `~' as placed by tags), then the
      ;; individual sessions under their own heading.
      (should (< (funcall at "coordinator/hx/us") (funcall at "us/lane-01")
                 (funcall at "lane-03/us") (funcall at "individual (1)")
                 (funcall at "solo")))
      ;; Nested four columns in, `~' or not: the coordinator's glyph is in
      ;; column 1, every lane's in column 5.
      (should (string-match-p "^   ~ ⚑  us/lane-01" (nth (funcall at "us/lane-01") lines)))
      (should (= 1 (string-match "[^ ]" (nth (funcall at "coordinator/hx/us") lines))))
      (should (= 5 (string-match "◐" (nth (funcall at "lane-03/us") lines))))
      (should (string-match-p "2 lanes" (nth (funcall at "coordinator/hx/us") lines)))
      ;; One workspace: no workspace heading.
      (should-not (string-match-p "▾ org" out))
      ;; Review sessions stay in Reviews.
      (should-not (string-match-p "pr-widget-1" out)))))

(ert-deftest decknix-layout-render--an-indented-lane-row-still-acts-on-its-session ()
  (decknix-lr-test--with-team
    (let ((out (decknix-lr-test--render-wip decknix-lr-test--team)))
      (with-temp-buffer
        (insert out)
        (goto-char (point-min))
        (re-search-forward "^   ~ ⚑  us/lane-01")
        (should (eq (get-buffer "*Claude: us/lane-01*")
                    (decknix-layout-buffer-at (line-beginning-position))))
        (should (decknix-layout-actionable-p (line-beginning-position)))))))

(ert-deftest decknix-layout-render--a-collapsed-team-still-shows-a-blocked-lane ()
  (decknix-lr-test--with-team
    (puthash "wip-collapsed:team:*Claude: coordinator/hx/us*" t decknix--layout-expanded)
    (let ((out (decknix-lr-test--render-wip decknix-lr-test--team)))
      (should (string-match-p "us/lane-01" out))
      (should-not (string-match-p "lane-03/us" out))
      (should (string-match-p "⋯ 2 lanes, TAB to show" out)))))

(ert-deftest decknix-layout-render--tab-on-a-coordinator-collapses-its-lanes ()
  "TAB toggles the team; RET is left to go to the session."
  (decknix-lr-test--with-team
    (let ((out (decknix-lr-test--render-wip decknix-lr-test--team)))
      (with-temp-buffer
        (insert out)
        (goto-char (point-min))
        (re-search-forward "coordinator/hx/us")
        (should-not (get-text-property (line-beginning-position) 'decknix-layout-expand-key))
        (cl-letf (((symbol-function 'decknix--layout-save-state) #'ignore))
          (decknix-layout-toggle-expand))
        (should (decknix--layout-collapsed-p "team:*Claude: coordinator/hx/us*"))))))

(ert-deftest decknix-layout-render--several-workspaces-get-a-heading-each ()
  (decknix-lr-test--with-buffers '("*Claude: a*" "*Claude: b*")
    (let* ((decknix--layout-expanded (make-hash-table :test 'equal))
           (out (decknix-lr-test--render-wip
                 '(("*Claude: a*" nil nil "ready" "/c/org/" nil)
                   ("*Claude: b*" nil nil "asking" "/t/tools/" nil)))))
      (should (< (string-match "▾ org (1)" out) (string-match "  a " out)
                 (string-match "▾ tools (1)" out) (string-match "  b " out)))
      ;; Collapsed, a workspace still lists who is blocked in it.
      (puthash "wip-collapsed:ws:tools" t decknix--layout-expanded)
      (let ((out (decknix-lr-test--render-wip
                  '(("*Claude: a*" nil nil "ready" "/c/org/" nil)
                    ("*Claude: b*" nil nil "asking" "/t/tools/" nil)))))
        (should (string-match-p "▸ tools (1)" out))
        (should (string-match-p "b +ask" out))))))

(ert-deftest decknix-layout-render--the-review-toggle-lists-review-sessions-last ()
  (decknix-lr-test--with-team
    (let* ((decknix-sidebar-layout-wip-show-reviews t)
           (out (decknix-lr-test--render-wip decknix-lr-test--team)))
      (should (< (string-match "solo" out) (string-match "reviews (1)" out)
                 (string-match "pr-widget-1" out)))
      ;; The heading still counts my own sessions.
      (should (string-match-p "WIP (4" out)))))

;; --- what each session is asking --------------------------------------

(ert-deftest decknix-layout-render--a-blocked-session-shows-what-it-asks ()
  (decknix-lr-test--with-buffers '("*Claude: q*")
    (cl-letf (((symbol-function 'decknix-agent-turn-closing-text)
               (lambda (&optional _b) "Rebased.\nForce-push or open a fresh PR?"))
              ((symbol-function 'decknix-agent-turn-question-excerpt)
               (lambda (text) (car (last (split-string text "\n" t))))))
      (let* ((out (decknix-lr-test--render-wip '(("*Claude: q*" nil nil "asking" nil nil))))
             (pos (string-match "↳ Force-push" out)))
        (should pos)
        (should (eq 'font-lock-comment-face (get-text-property pos 'face out)))
        ;; RET and `i' reach the session from the question line...
        (with-temp-buffer
          (insert out)
          (should (eq (get-buffer "*Claude: q*") (decknix-layout-buffer-at (1+ pos))))
          ;; ...but `n'/`p' pass over it.
          (should-not (decknix-layout-actionable-p (1+ pos))))))))

(ert-deftest decknix-layout-render--a-permission-prompt-names-what-it-wants ()
  (decknix-lr-test--with-buffers '("*Claude: w*")
    (let ((agent-shell-attention--pending (make-hash-table :test 'eq)))
      (puthash (get-buffer "*Claude: w*") (cons "Permission: Run gh pr merge (execute)" 1.0)
               agent-shell-attention--pending)
      (should (equal "Permission: Run gh pr merge (execute)"
                     (decknix-layout-session-ask (get-buffer "*Claude: w*") "waiting"))))))

(ert-deftest decknix-layout-render--the-ask-line-fits-the-width ()
  (let ((row (decknix--layout-ask-row '("x") (make-string 200 ?a) 48)))
    (should (<= (string-width row) 48))
    (should (string-suffix-p "…" row))))

(ert-deftest decknix-layout-render--nothing-to-say-means-no-ask-line ()
  (decknix-lr-test--with-buffers '("*Claude: q*")
    (cl-letf (((symbol-function 'decknix-agent-turn-closing-text) (lambda (&optional _b) nil))
              ((symbol-function 'decknix-agent-turn-question-excerpt) (lambda (_t) nil)))
      (should-not (string-match-p
                   "↳" (decknix-lr-test--render-wip '(("*Claude: q*" nil nil "asking" nil nil))))))))

(ert-deftest decknix-layout-render--inspect-shows-the-question-and-the-tail ()
  (decknix-lr-test--with-buffers '("*Claude: q*")
    (let ((decknix-attention--seen (make-hash-table :test 'eq :weakness 'key))
          (buf (get-buffer "*Claude: q*")))
      (with-current-buffer buf (insert "earlier output\nthe last line\n"))
      (decknix-attention-observe buf "asking" (- (float-time) 600))
      (cl-letf (((symbol-function 'decknix-agent-turn-closing-text)
                 (lambda (&optional _b) "Merge it?"))
                ((symbol-function 'decknix-agent-turn-question-excerpt)
                 (lambda (text) text)))
        (let ((text (decknix-layout-inspect-text buf)))
          (should (string-match-p "state: asking   for 10m" text))
          (should (string-match-p "asks:  Merge it?" text))
          (should (string-match-p "the last line" text)))))))

;; --- board focus ---------------------------------------------------------
;;
;; The focus package is not on this package's load path; its interface is
;; stubbed so these pin only what the sidebar does with the answers.

(defvar decknix--hub-wip nil)

(declare-function decknix-board-focus-sessions "decknix-board-focus" (sessions))

(defmacro decknix-lr-test--focused (in-repos in-sessions &rest body)
  "Run BODY focused on a board covering IN-REPOS and the IN-SESSIONS names."
  (declare (indent 2))
  `(let ((repos ,in-repos) (names ,in-sessions))
     (cl-letf (((symbol-function 'decknix-board-focus-active-p) (lambda () t))
               ((symbol-function 'decknix-board-focus-title) (lambda () "US Pilot"))
               ((symbol-function 'decknix-board-focus-repo-p)
                (lambda (r) (member (downcase r) repos)))
               ((symbol-function 'decknix-board-focus-path-p)
                (lambda (p) (string-match-p "widget" p)))
               ((symbol-function 'decknix-board-focus-sessions)
                (lambda (ss) (seq-filter (lambda (s) (member (car s) names)) ss)))
               ((symbol-function 'decknix-board-focus-elsewhere-count)
                (lambda (ss) (seq-count (lambda (s) (and (decknix-attention-state-p (nth 3 s))
                                                         (not (member (car s) names))))
                                        ss))))
       ,@body)))

(ert-deftest decknix-layout-render--focus-narrows-sessions-feed-wip-and-worktrees ()
  (let ((decknix--hub-reviews '((items . (((repo . "ExampleOwner/widget") (number . 1))
                                          ((repo . "ExampleOwner/other") (number . 2))))))
        (decknix--hub-wip '((repos . (((repo . "ExampleOwner/widget") (prs . nil))
                                      ((repo . "ExampleOwner/other") (prs . nil)))))))
    (cl-letf (((symbol-function 'decknix--hub-review-session-snapshot)
               (lambda () '(("in" nil nil "idle") ("out" nil nil "idle"))))
              ((symbol-function 'decknix-hub-wt-rows)
               (lambda () (list '(:repo "widget" :path "/c/widget-worktrees/a")
                                '(:repo "other" :path "/c/other-worktrees/b")
                                '(:path "/c/widget-worktrees/c")))))
      (decknix-lr-test--focused '("exampleowner/widget" "widget") '("in")
        (should (equal (mapcar #'car (decknix--layout-sessions)) '("in")))
        (should (equal (mapcar (lambda (i) (alist-get 'number i)) (decknix--layout-raw-feed-items))
                       '(1)))
        (should (equal (mapcar (lambda (r) (alist-get 'repo r)) (decknix--layout-wip-repos))
                       '("ExampleOwner/widget")))
        (should (equal (mapcar (lambda (w) (plist-get w :path)) (decknix--layout-worktrees))
                       '("/c/widget-worktrees/a" "/c/widget-worktrees/c"))))
      ;; Unfocused, everything shows.
      (should (= 2 (length (decknix--layout-sessions))))
      (should (= 2 (length (decknix--layout-raw-feed-items))))
      (should (= 3 (length (decknix--layout-worktrees)))))))

(ert-deftest decknix-layout-render--focus-banner-names-the-board-and-the-keys ()
  (with-temp-buffer
    (should (= 0 (decknix--layout-render-focus 0 48)))
    (should (equal "" (buffer-string))))
  (decknix-lr-test--focused nil nil
    (with-temp-buffer
      (should (= 2 (decknix--layout-render-focus 0 48)))
      (should (string-match-p "\\` Focus: US Pilot +F clear · C-u F switch\n\n\\'"
                              (buffer-string))))))

(ert-deftest decknix-layout-render--focus-counts-who-needs-you-elsewhere ()
  "The banner says how many outside the focus are blocked, so a focus never
hides one silently; Reviews and WIP list only the board's sessions."
  (decknix-lr-test--with-buffers '("*Claude: in*" "*Claude: out*" "*Claude: out2*")
    (let ((all '(("*Claude: in*" nil nil "asking")
                 ("*Claude: out*" nil nil "waiting")
                 ("*Claude: out2*" nil nil "asking"))))
      (cl-letf (((symbol-function 'decknix--hub-review-session-snapshot) (lambda () all)))
        (decknix-lr-test--focused nil '("*Claude: in*")
          (with-temp-buffer
            (should (= 3 (decknix--layout-render-focus 0 48)))
            (should (string-match-p "^ \\+2 need you elsewhere$" (buffer-string))))
          (let ((out (decknix-lr-test--render-wip
                      (decknix-board-focus-sessions all))))
            (should (string-match-p "  in " out))
            (should-not (string-match-p "out" out))))))))

(ert-deftest decknix-layout-render--a-blocked-review-names-the-reply-it-wants ()
  (decknix-lr-test--with-buffers '("*Claude: pr-widget-1*")
    (cl-letf (((symbol-function 'decknix-agent-turn-closing-text)
               (lambda (&optional _b) "CHOOSE ONE\n1. approve\n2. comment"))
              ((symbol-function 'decknix-agent-turn-question-excerpt)
               (lambda (_text) "Which one?"))
              ((symbol-function 'decknix-layout-session-reply-hint)
               (lambda (_b) "1-2, rec 1")))
      (let* ((out (decknix-lr-test--render-reviews
                   '(("*Claude: pr-widget-1*" nil ("widget#1") "asking"))
                   '(((repo . "ExampleOwner/widget") (number . 1)))))
             (pos (string-match "↳ Which one?" out)))
        (should pos)
        (should (string-match-p "reply 1-2, rec 1" out))
        (with-temp-buffer
          (insert out)
          ;; `y' and the digits act on the session the question line is under.
          (should (equal (list (get-buffer "*Claude: pr-widget-1*"))
                         (decknix-layout-row-buffers (1+ pos)))))))))

(ert-deftest decknix-layout-render--j-stays-inside-the-focus ()
  (decknix-lr-test--with-buffers '("*Claude: in*" "*Claude: out*")
    (let ((all '(("*Claude: in*" nil nil "asking") ("*Claude: out*" nil nil "netfail")))
          (decknix-attention--seen (make-hash-table :test 'eq :weakness 'key))
          (decknix-attention-focus-function
           (lambda (ss) (seq-filter (lambda (s) (equal (car s) "*Claude: in*")) ss))))
      (cl-letf (((symbol-function 'decknix--hub-review-session-snapshot) (lambda () all)))
        (with-temp-buffer
          (should (eq (decknix-layout--next-attention-target)
                      (get-buffer "*Claude: in*"))))))))

;; --- the session you are looking at ------------------------------------

(defmacro decknix-lr-test--with-sidebar (text &rest body)
  "Run BODY with a sidebar buffer holding TEXT, and the highlight reset."
  (declare (indent 1))
  `(let ((sidebar (get-buffer-create agent-shell-workspace-sidebar-buffer-name))
         (decknix--layout-active-buffer nil)
         (decknix--layout-active-overlay nil))
     (unwind-protect
         (progn (with-current-buffer sidebar (erase-buffer) (insert ,text))
                ,@body)
       (kill-buffer sidebar))))

(defun decknix-lr-test--highlighted-text ()
  "Return the text under the active-row overlay, or nil."
  (let ((ov decknix--layout-active-overlay))
    (and ov (overlay-buffer ov)
         (with-current-buffer (overlay-buffer ov)
           (buffer-substring-no-properties (overlay-start ov) (overlay-end ov))))))

(defun decknix-lr-test--active-rows ()
  "Sidebar text with an ask line above the session row it belongs to."
  (concat " WIP (2)\n"
          (propertize "      ↳ ask a" 'decknix-layout-ask '("*Claude: a*")) "\n"
          (propertize " ●  a" 'decknix-layout-buffer "*Claude: a*") "\n"
          (propertize " ●  b" 'decknix-layout-buffer "*Claude: b*") "\n"))

(ert-deftest decknix-layout-render--the-viewed-session-row-is-highlighted ()
  (decknix-lr-test--with-buffers '("*Claude: a*" "*Claude: b*")
    (decknix-lr-test--with-sidebar (decknix-lr-test--active-rows)
      (cl-letf (((symbol-function 'selected-window) (lambda () 'w))
                ((symbol-function 'window-buffer) (lambda (_w) (get-buffer "*Claude: a*"))))
        (decknix-layout-highlight-active)
        ;; Its own row, not the question line.
        (should (equal " ●  a\n" (decknix-lr-test--highlighted-text)))
        (should (eq 'decknix-sidebar-active-session
                    (overlay-get decknix--layout-active-overlay 'face)))))))

(ert-deftest decknix-layout-render--the-highlight-follows-the-selection ()
  (decknix-lr-test--with-buffers '("*Claude: a*" "*Claude: b*" "notes.txt")
    (decknix-lr-test--with-sidebar (decknix-lr-test--active-rows)
      (let ((shown "*Claude: a*"))
        (cl-letf (((symbol-function 'selected-window) (lambda () 'w))
                  ((symbol-function 'window-buffer) (lambda (_w) (get-buffer shown))))
          (decknix-layout-highlight-active)
          (setq shown "*Claude: b*")
          (decknix-layout-highlight-active)
          (should (equal " ●  b\n" (decknix-lr-test--highlighted-text)))
          ;; Into the sidebar: the mark stays where you came from.
          (setq shown agent-shell-workspace-sidebar-buffer-name)
          (decknix-layout-highlight-active)
          (should (equal " ●  b\n" (decknix-lr-test--highlighted-text)))
          ;; A buffer with no row: nothing is marked.
          (setq shown "notes.txt")
          (decknix-layout-highlight-active)
          (should-not (decknix-lr-test--highlighted-text)))))))

(ert-deftest decknix-layout-render--a-repaint-keeps-the-highlight ()
  (decknix-lr-test--with-buffers '("*Claude: a*" "*Claude: b*")
    (decknix-lr-test--with-sidebar (decknix-lr-test--active-rows)
      (cl-letf (((symbol-function 'selected-window) (lambda () 'w))
                ((symbol-function 'window-buffer) (lambda (_w) (get-buffer "*Claude: b*"))))
        (decknix-layout-highlight-active)
        (with-current-buffer agent-shell-workspace-sidebar-buffer-name
          (erase-buffer)
          (insert (propertize " ●  b" 'decknix-layout-buffer "*Claude: b*") "\n"
                  (propertize " ●  a" 'decknix-layout-buffer "*Claude: a*") "\n"))
        (decknix--layout-active-after-render)
        (should (equal " ●  b\n" (decknix-lr-test--highlighted-text)))))))

(ert-deftest decknix-layout-render--the-highlight-can-be-turned-off ()
  (decknix-lr-test--with-buffers '("*Claude: a*")
    (decknix-lr-test--with-sidebar (decknix-lr-test--active-rows)
      (cl-letf (((symbol-function 'selected-window) (lambda () 'w))
                ((symbol-function 'window-buffer) (lambda (_w) (get-buffer "*Claude: a*"))))
        (let ((decknix-sidebar-highlight-active-session nil))
          (decknix-layout-highlight-active t)
          (should-not (decknix-lr-test--highlighted-text)))))))

(ert-deftest decknix-layout-render--window-changes-coalesce-into-one-update ()
  (let ((decknix--layout-active-timer nil) (calls 0))
    (cl-letf (((symbol-function 'run-with-timer)
               (lambda (&rest _) (setq calls (1+ calls)) (timer-create))))
      (decknix--layout-active-schedule)
      (decknix--layout-active-schedule 'frame)
      (should (= 1 calls)))))

;; --- merged PR rows ----------------------------------------------------

(ert-deftest decknix-layout-render--a-merged-pr-row-shows-its-stage ()
  (let ((row (decknix--layout-pr-row
              (list :repo "o/x" :number 9 :pr '((state . "MERGED") (title . "t"))
                    :ship '(:state deploying :next "stable" :kind teamcity)
                    :visibility 'shipping)
              48)))
    (should (string-match-p "→stg #9 t" row))))

(ert-deftest decknix-layout-render--a-shipped-pr-row-is-dimmed ()
  (let ((row (decknix--layout-pr-row
              (list :repo "o/x" :number 9 :pr '((state . "MERGED") (title . "t"))
                    :ship '(:state done :current "production" :kind teamcity)
                    :visibility 'shipped)
              48)))
    (should (string-match-p "shipped #9" row))
    (should (eq 'font-lock-comment-face (get-text-property 0 'face row)))))

(ert-deftest decknix-layout-render--kargo-errors-get-their-own-line ()
  (let ((decknix--hub-wip nil)
        (decknix--hub-deploys nil)
        (decknix--hub-kargo-stages '((errors . ("kargo not runnable")))))
    (with-temp-buffer
      (should (= 1 (decknix--layout-render-feed-errors 0 60)))
      (should (string-match-p "Kargo partial: kargo not runnable" (buffer-string))))))

(ert-deftest decknix-layout--stale-feeds-say-how-old-and-why-in-one-line ()
  "A login expiry is one compact line with the data's age, not a raw error."
  (let* ((now (float-time (date-to-time "2026-11-24T04:00:00Z")))
         (kargo '((errors . ("login expired, run `kargo login --sso` (Error: ...)"))
                  (stale . (((repo . "o/a") (error . "login expired, run `kargo login --sso` (x)")
                             (since . "2026-11-24T02:30:00Z") (last_ok . "2026-11-24T02:00:00Z"))
                            ((repo . "o/b") (error . "login expired, run `kargo login --sso` (x)")
                             (since . "2026-11-24T02:30:00Z"))))))
         (deploys '((stale . (((repo . "o/m") (error . "TC HTTP: refused")
                               (since . "2026-11-24T03:50:00Z"))))))
         (lines (decknix--layout-feed-warnings nil kargo deploys now)))
    (should (equal (mapcar #'car lines)
                   '("⚠ Kargo stale 2h · 2 repos · login expired, run `kargo login --sso`"
                     "⚠ TeamCity failing 10m · o/m · TC HTTP: refused")))
    (should-not (decknix--layout-feed-warnings nil '((stale . nil)) nil now))))

(ert-deftest decknix-layout-render--feed-errors-are-named-once ()
  (let ((decknix--hub-wip '((errors . ("author merged: boom" "assignee open: bang")))))
    (with-temp-buffer
      (should (= 1 (decknix--layout-render-feed-errors 0 60)))
      (should (string-match-p "WIP feed partial: author merged: boom" (buffer-string)))
      (should-not (string-match-p "bang" (buffer-substring-no-properties
                                          (point-min) (point-max))))))
  (let ((decknix--hub-wip nil))
    (with-temp-buffer
      (should (= 0 (decknix--layout-render-feed-errors 0 60)))
      (should (= 0 (buffer-size))))))

;; --- current / next lines -----------------------------------------------

(ert-deftest decknix-layout-render--a-working-session-shows-now-and-next ()
  (decknix-lr-test--with-buffers '("*Claude: dk-plan*")
    (cl-letf (((symbol-function 'decknix-agent-turn-plan)
               (lambda (_b) '(:total 3 :completed 1 :current "run the tests" :next "open the PR"))))
      (let* ((out (decknix-lr-test--render-wip '(("*Claude: dk-plan*" nil nil "working" nil nil))))
             (lines (decknix-lr-test--lines out))
             (row (seq-position lines "dk-plan" (lambda (l re) (string-match-p re l)))))
        (should (string-match-p "▸ run the tests" (nth (+ 1 row) lines)))
        (should (string-match-p "next: open the PR" (nth (+ 2 row) lines)))
        (let ((pos (string-match "▸ run" out)))
          (should (eq 'default (get-text-property pos 'face out)))
          (should (eq (get-buffer "*Claude: dk-plan*")
                      (with-temp-buffer (insert out) (decknix-layout-buffer-at (1+ pos)))))
          (should-not (with-temp-buffer (insert out) (decknix-layout-actionable-p (1+ pos)))))))))

(ert-deftest decknix-layout-render--a-blocked-session-shows-only-its-next-step ()
  (decknix-lr-test--with-buffers '("*Claude: dk-ask*")
    (cl-letf (((symbol-function 'decknix-agent-turn-plan)
               (lambda (_b) '(:total 2 :completed 0 :current "deciding" :next "ship"))))
      (let ((out (decknix-lr-test--render-wip '(("*Claude: dk-ask*" nil nil "asking" nil nil)))))
        (should-not (string-match-p "▸ deciding" out))
        (should (string-match-p "next: ship" out))))))

(ert-deftest decknix-layout-render--lines-can-be-turned-off ()
  (decknix-lr-test--with-buffers '("*Claude: dk-off*")
    (cl-letf (((symbol-function 'decknix-agent-turn-plan)
               (lambda (_b) '(:total 1 :completed 0 :current "x" :next "y"))))
      (let ((decknix-sidebar-item-lines nil))
        (should-not (string-match-p "next: y"
                                    (decknix-lr-test--render-wip
                                     '(("*Claude: dk-off*" nil nil "working" nil nil)))))))))

(ert-deftest decknix-layout-render--a-merged-pr-ends-with-closing-its-ticket ()
  (let ((decknix-ship-ticket-open-function (lambda (k) (equal k "HX-1610"))))
    ;; The current line restates the badge, so only the next step is drawn.
    (should (equal (decknix--layout-pr-lines
                    (list :pr '((title . "HX-1610 thing"))
                          :ship '(:state pending :current "us-stg" :next "us-prd"
                                  :stages ("us-dev" "us-stg" "us-prd"))
                          :visibility 'shipping))
                   '(nil (next . "promote us-prd"))))
    (should (equal (decknix--layout-pr-lines
                    (list :pr '((title . "HX-1610 thing"))
                          :ship '(:state done :current "us-prd") :visibility 'shipped))
                   '(nil (next . "close HX-1610"))))
    (should (equal '(nil (next . "fix and redeploy us-stg"))
                   (decknix--layout-pr-lines
                    (list :pr nil :ship '(:state failed :next "us-stg")
                          :visibility 'shipping))))
    ;; Verifying looks like deploying on the badge, so its line stays.
    (should (equal '(doing . "verifying us-prd")
                   (car (decknix--layout-pr-lines
                         (list :pr nil :ship '(:state verifying :current "us-stg" :next "us-prd"
                                               :kind gitops :manual nil
                                               :stages ("us-dev" "us-stg" "us-prd"))
                               :visibility 'shipping)))))))

(ert-deftest decknix-layout-render--never-more-than-two-lines ()
  (with-temp-buffer
    (should (= 2 (decknix--layout-insert-item-lines
                  0 40 '((doing . "a") (next . "b") (next . "c")) "  ")))
    (should (= 1 (decknix--layout-insert-item-lines 0 40 '(nil (next . "b")) "  ")))))

;; --- folded merged PRs, compact badge, unclipped status ----------------

(defun decknix-lr-test--merged (n ship &optional extra visibility)
  "A merged WIP PR plist numbered N with SHIP status and EXTRA raw fields."
  (list :repo "o/mono" :number n :branch (format "b-%d" n)
        :pr (append extra `((number . ,n) (state . "MERGED") (title . ,(format "HX-%d thing" n))))
        :ship ship :visibility (or visibility 'shipping)))

(defconst decknix-lr-test--deploying
  '(:kind gitops :region "US" :state deploying :current "us-stg" :next "us-prd"
    :stages ("us-dev" "us-stg" "us-prd") :manual nil))

(defun decknix-lr-test--render-claim (prs)
  "Return PRS rendered as one claim under a session."
  (with-temp-buffer
    (decknix--layout-render-claim-1
     0 60 (list :repo "mono" :prs (length prs) :worktrees 0 :pr-items prs :wt-items nil)
     '("*Claude: lane*") 'observed)
    (buffer-string)))

(ert-deftest decknix-layout-render--merged-prs-at-one-stage-fold-into-one-row ()
  (let* ((decknix--layout-expanded (make-hash-table :test 'equal))
         (decknix-ship-ticket-open-function (lambda (k) (equal k "HX-3")))
         (prs (list (decknix-lr-test--merged 1 decknix-lr-test--deploying)
                    (decknix-lr-test--merged 2 decknix-lr-test--deploying)
                    (decknix-lr-test--merged 3 '(:kind gitops :state done :current "us-prd"
                                                 :stages ("us-dev" "us-stg" "us-prd"))
                                             nil 'shipped)
                    (decknix-lr-test--merged 4 decknix-lr-test--deploying)
                    (decknix-lr-test--merged 5 decknix-lr-test--deploying '((needs_reply . t)))))
         (out (decknix-lr-test--render-claim prs))
         (pos (string-match "▸ 4 PRs · US: deploying prd" out)))
    (should pos)
    (should-not (string-match-p "#2 HX-2" out))
    ;; A ticket to close and an owed reply keep their own rows.
    (should (string-match-p "#3 HX-3" out))
    (should (string-match-p "next: close HX-3" out))
    (should (string-match-p "#1 #2 #4 #5" (get-text-property pos 'help-echo out)))
    (should-not (string-match-p "↩" out))
    ;; Two owing a reply fold together, marked, apart from the rest.
    (let ((replied (decknix-lr-test--render-claim
                    (list (decknix-lr-test--merged 6 decknix-lr-test--deploying '((needs_reply . t)))
                          (decknix-lr-test--merged 7 decknix-lr-test--deploying '((needs_reply . t)))
                          (decknix-lr-test--merged 8 decknix-lr-test--deploying)))))
      (should (string-match-p "▸ 3 PRs · US: deploying prd" replied))
      (should-not (string-match-p "↩" replied)))
    ;; TAB or RET on the summary lists the members.
    (puthash (get-text-property pos 'decknix-layout-expand-key out) t decknix--layout-expanded)
    (let ((open (decknix-lr-test--render-claim prs)))
      (should (string-match-p "▾ 4 PRs" open))
      (should (string-match-p "#2 HX-2" open)))))

(ert-deftest decknix-layout-render--a-fold-shows-its-state-and-no-next-line ()
  "The ship queue carries the action; a fold under a lane only says where."
  (let* ((decknix--layout-expanded (make-hash-table :test 'equal))
         (ready '(:kind gitops :region "UK" :state ready :current "uk-stg" :next "uk-prd"
                  :stages ("uk-dev" "uk-stg" "uk-prd") :manual ("uk-prd")))
         (out (decknix-lr-test--render-claim (list (decknix-lr-test--merged 1 ready)
                                                   (decknix-lr-test--merged 2 ready)))))
    (should (string-match-p "▸ 2 PRs · UK: ready to promote prd" out))
    (should-not (string-match-p "next:" out))))

(ert-deftest decknix-layout-render--a-merged-pr-owes-no-reply-marker ()
  (let ((row (decknix--layout-pr-row (decknix-lr-test--merged 9 decknix-lr-test--deploying
                                                              '((needs_reply . t)))
                                     60)))
    (should-not (string-match-p "↩" row))))

(ert-deftest decknix-layout-render--a-multi-region-badge-is-compact-with-detail-in-help ()
  (let* ((us decknix-lr-test--deploying)
         (au '(:kind teamcity :region "AU" :state done :current "production"
               :stages ("development" "production")))
         (uk '(:kind teamcity :region "UK" :state done :current "uk_production"
               :stages ("uk_production")))
         (pr (decknix-lr-test--merged 9 (decknix-ship-combine (list us au uk))))
         (row (decknix--layout-pr-row pr 60)))
    (should (string-match-p "US→prd \\+2✓ #9" row))
    (should-not (string-match-p "AU✓" row))
    (should (string-match-p "US→prd AU✓prd UK✓prd"
                            (get-text-property (string-match "#9" row) 'help-echo row)))))

(ert-deftest decknix-layout-render--a-session-status-is-never-clipped ()
  (decknix-lr-test--with-buffers '("*Claude: a-very-long-lane-name/us/spike/onboard/more*")
    (let* ((out (decknix-lr-test--render-wip
                 '(("*Claude: a-very-long-lane-name/us/spike/onboard/more*" nil nil "asking" nil nil))))
           (row (seq-find (lambda (l) (string-match-p "a-very" l)) (decknix-lr-test--lines out))))
      (should (<= (string-width row) 48))
      (should (string-match-p "… +ask\\( [0-9]+[smhd]\\)?\\'" row)))))

(ert-deftest decknix-layout-render--memoised-lines-follow-the-jira-feed ()
  "Lines are memoised per PR, but a ticket closing must still drop `close'."
  (let* ((pr (decknix-lr-test--merged 3 '(:kind gitops :state done :current "us-prd"
                                          :stages ("us-dev" "us-prd"))
                                      nil 'shipped))
         (decknix--hub-jira-tasks '((items . (((key . "HX-3") (status_category . "indeterminate")))))))
    (should (equal "close HX-3" (plist-get (decknix--layout-pr-ship-lines pr) :next)))
    (should (eq (decknix--layout-pr-ship-info pr) (decknix--layout-pr-ship-info pr)))
    (setq decknix--hub-jira-tasks '((items . (((key . "HX-3") (status_category . "done"))))))
    (should-not (plist-get (decknix--layout-pr-ship-lines pr) :next))))

(ert-deftest decknix-layout-render--strips-parent-coordinator-tags-and-maps-engine-badges ()
  "Child lanes strip their parent coordinator's scope tags and map models to compact badges."
  (should (equal "lane-01" (decknix--layout-strip-parent-tags "us/lane-01" '("coordinator" "hx" "us"))))
  (should (equal "lane-06/spike" (decknix--layout-strip-parent-tags "lane-06/us/spike" '("coordinator" "hx" "us"))))
  (should (equal "v12" (decknix--layout-engine-badge-for-model "claude-opus-5-5")))
  (should (equal "v10" (decknix--layout-engine-badge-for-model "claude-fable-5-2")))
  (should (equal "v8" (decknix--layout-engine-badge-for-model "claude-sonnet-5-5")))
  (should (equal "v6" (decknix--layout-engine-badge-for-model "claude-haiku-5-5")))
  (should (equal "vtx" (decknix--layout-engine-badge-for-model "google-vertex/gemini-4-argon:high")))
  (should (equal "cdx" (decknix--layout-engine-badge-for-model "openai-codex/gpt-6.2-sol")))
  (should (equal "03" (decknix--layout-lane-short-code '("*Claude: lane-03/us*" nil ("lane-03" "us") "ready" "/c" nil))))
  (with-temp-buffer
    (let ((decknix-sidebar-show-engine-badge nil))
      (decknix--layout-render-lane-pills
       0
       (list (cons '(:session ("*Claude: lane-01*" nil ("lane-01") "ready" "/c" nil) :repos nil) 'observed)
             (cons '(:session ("*Claude: lane-02*" nil ("lane-02") "ready" "/c" nil) :repos nil) 'observed))
       "team:coord")
      (should (string-match-p "lanes: 01 02" (buffer-string)))
      (should (plist-get (decknix--layout-lane-pill-face "02") :background))))
  (let ((decknix-sidebar-compact-team-lanes t)
        (decknix-sidebar-show-engine-badge t))
    (should (equal "2×v8 · ready"
                   (decknix--layout-team-scale-summary
                    '("*Claude: coord*" nil nil "ready" "/c" nil)
                    (list (cons '(:session ("*Claude: lane-01*" nil ("lane-01") "ready" "/c" nil)) 'observed)
                          (cons '(:session ("*Claude: lane-02*" nil ("lane-02") "ready" "/c" nil)) 'observed)))))))

(ert-deftest decknix-layout-render--group-overlay-highlights-enclosing-block ()
  "The active session gets both a row overlay and an enclosing group overlay."
  (decknix-lr-test--with-buffers '("*Claude: a*" "*Claude: b*")
    (let ((text (concat " WIP (2)\n"
                        (propertize " ●  a\n    ↳ child a\n"
                                    'decknix-layout-buffer "*Claude: a*"
                                    'decknix-layout-group-id "team:a")
                        (propertize " ●  b\n"
                                    'decknix-layout-buffer "*Claude: b*"
                                    'decknix-layout-group-id "team:b"))))
      (decknix-lr-test--with-sidebar text
        (cl-letf (((symbol-function 'selected-window) (lambda () 'w))
                  ((symbol-function 'window-buffer) (lambda (_w) (get-buffer "*Claude: a*"))))
          (decknix-layout-highlight-active t)
          (should (equal " ●  a\n" (decknix-lr-test--highlighted-text)))
          (should decknix--layout-active-group-overlay)
          (should (eq 'decknix-sidebar-active-group
                      (overlay-get decknix--layout-active-group-overlay 'face)))
          (should (equal " ●  a\n    ↳ child a\n"
                         (with-current-buffer (overlay-buffer decknix--layout-active-group-overlay)
                           (buffer-substring-no-properties
                            (overlay-start decknix--layout-active-group-overlay)
                            (overlay-end decknix--layout-active-group-overlay))))))))))

(ert-deftest decknix-layout-render--failing-hub-adapters-extracts-only-broken-monitors ()
  (let ((meta '((adapters . (((name . "jira-tasks")
                              (ok . nil)
                              (last_error . "Jira auth expired/invalid (HTTP 401)"))
                             ((name . "teamcity-builds")
                              (ok . t)
                              (last_error . nil))
                             ((name . "kargo-stages")
                              (ok . :false)
                              (last_error . "kargo login expired")))))))
    (should (equal '(("jira-tasks" . "Jira auth expired/invalid (HTTP 401)")
                     ("kargo-stages" . "kargo login expired"))
                   (decknix--layout-failing-hub-adapters meta)))))

(ert-deftest decknix-layout-render--compact-review-row-combines-repo-and-pr-on-one-line ()
  (let* ((session '("*Claude: auto/#413/fub-integration/review*"
                    "c1" ("review") "asking" "/tmp"))
         (row (decknix--layout-compact-review-row session "fub-integration" 48
                                                  '("fub-integration#413"))))
    (should (= 48 (string-width row)))
    (should (string-match-p "fub-integration #413" row))
    (should (string-suffix-p "ask" row))))

(provide 'decknix-sidebar-layout-render-test)
;;; decknix-sidebar-layout-render-test.el ends here

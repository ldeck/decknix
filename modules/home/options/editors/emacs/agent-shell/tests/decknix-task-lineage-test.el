;;; decknix-task-lineage-test.el --- Tests for task lineage and journey -*- lexical-binding: t -*-

;;; Code:

(require 'ert)
(require 'cl-lib)
(require 'decknix-task-lineage)
(require 'decknix-task-journey)

(ert-deftest decknix-task-lineage/extract-ticket-keys-finds-unique-keys ()
  (should (equal '("HX-1666" "CONN-876")
                 (decknix-task-lineage-extract-ticket-keys
                  '("*Claude: HX-1666/us*" "CONN-876-helm-deltas" "HX-1666 again")))))

(ert-deftest decknix-task-lineage/build-rolls-up-phases-across-lifecycle ()
  ;; 1. In-progress when session/subtasks are working and no PR yet
  (let ((l1 (decknix-task-lineage-build
             '(:id "HX-100"
               :tasks ((:key "HX-100" :title "Migrate table" :status "In Progress"))
               :subtasks ((:index 1 :title "Write migration" :status "completed")
                          (:index 2 :title "Add tests" :status "in_progress"))
               :sessions ((:name "*Claude: HX-100*" :status "working"))))))
    (should (eq 'in-progress (plist-get l1 :phase)))
    (should-not (plist-get l1 :done-p))
    (should (eq 'amber (plist-get l1 :attention))))

  ;; 2. Review phase when an open PR exists
  (let ((l2 (decknix-task-lineage-build
             '(:id "HX-100"
               :subtasks ((:index 1 :title "Done step" :status "completed"))
               :prs ((:repo "svc" :number 42 :title "Add handler" :state "OPEN"))))))
    (should (eq 'review (plist-get l2 :phase)))
    (should-not (plist-get l2 :done-p)))

  ;; 3. Shipping phase when PR is merged but deploy is still promoting
  (let ((l3 (decknix-task-lineage-build
             '(:id "HX-100"
               :subtasks ((:index 1 :title "Done step" :status "completed"))
               :prs ((:repo "svc" :number 42 :state "MERGED" :merged t))
               :deploys ((:env "AU·prd" :status "promoting"))))))
    (should (eq 'shipping (plist-get l3 :phase)))
    (should-not (plist-get l3 :done-p)))

  ;; 4. Done when subtasks, PRs, and deploys are all done
  (let ((l4 (decknix-task-lineage-build
             '(:id "HX-100"
               :tasks ((:key "HX-100" :title "Migrate table" :status "Done"))
               :subtasks ((:index 1 :title "Done step" :status "completed"))
               :prs ((:repo "svc" :number 42 :state "MERGED" :merged t))
               :deploys ((:env "AU·prd" :status "deployed"))))))
    (should (eq 'done (plist-get l4 :phase)))
    (should (plist-get l4 :done-p))
    (should (eq 'green (plist-get l4 :attention))))

  ;; 5. Blocked when any stage fails (e.g. CI fail on PR)
  (let ((l5 (decknix-task-lineage-build
             '(:id "HX-100"
               :prs ((:repo "svc" :number 42 :state "OPEN" :ci-status "fail"))))))
    (should (eq 'blocked (plist-get l5 :phase)))
    (should (eq 'red (plist-get l5 :attention)))))

(ert-deftest decknix-task-journey/renders-pipeline-and-navigates-items ()
  (let* ((lineage
          (decknix-task-lineage-build
           '(:id "HX-200"
             :title "*Claude: HX-200*"
             :tasks ((:key "HX-200" :title "Feature" :status "In Progress"
                      :url "https://example.org/browse/HX-200"))
             :subtasks ((:index 1 :title "Slice 1" :status "completed"))
             :sessions ((:name "*Claude: HX-200*" :status "ready"))
             :prs ((:repo "svc" :number 99 :title "Ship it" :state "MERGED" :merged t
                    :url "https://github.com/org/svc/pull/99"))
             :deploys ((:env "US·prd" :status "deployed")))))
         (text (decknix-task-journey-render lineage)))
    (dolist (want '("Task Journey: HX-200"
                    "[◐ Task 1] ──► [✓ Subtasks 1] ──► [◐ Sessions 1] ──► [✓ PRs 1] ──► [✓ Deploy 1] ──► [✓ Done]"
                    "HX-200  Feature"
                    "1. Slice 1"
                    "svc#99  Ship it"
                    "US·prd  [deployed]"))
      (should (string-match-p (regexp-quote want) text)))
    (with-temp-buffer
      (decknix-task-journey-mode)
      (setq decknix-task-journey--lineage lineage)
      (decknix-task-journey--paint)
      (goto-char (point-min))
      (decknix-task-journey-next)
      (let ((opened nil))
        (cl-letf (((symbol-function 'browse-url) (lambda (u &rest _) (setq opened u))))
          (decknix-task-journey-open-at-point)
          (should (equal "https://example.org/browse/HX-200" opened)))))))

(provide 'decknix-task-lineage-test)
;;; decknix-task-lineage-test.el ends here

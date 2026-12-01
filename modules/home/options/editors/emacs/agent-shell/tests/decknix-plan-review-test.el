;;; decknix-plan-review-test.el --- Tests for decknix-plan-review -*- lexical-binding: t -*-

;;; Code:

(require 'ert)
(require 'cl-lib)
(require 'decknix-plan-review)

(ert-deftest decknix-plan-review/normalize-backend-maps-all-four-engines ()
  (should (eq 'mermaid (decknix-plan-review-normalize-backend "mermaid")))
  (should (eq 'mermaid (decknix-plan-review-normalize-backend "  MERMAID ")))
  (should (eq 'plantuml (decknix-plan-review-normalize-backend "plantuml")))
  (should (eq 'plantuml (decknix-plan-review-normalize-backend "puml")))
  (should (eq 'd2 (decknix-plan-review-normalize-backend "d2")))
  (should (eq 'dot (decknix-plan-review-normalize-backend "dot")))
  (should (eq 'dot (decknix-plan-review-normalize-backend "graphviz")))
  (should-not (decknix-plan-review-normalize-backend "python"))
  (should-not (decknix-plan-review-normalize-backend nil)))

(ert-deftest decknix-plan-review/diagram-commands-match-each-cli ()
  (should (equal '("mmdc" "-i" "/tmp/a.mmd" "-o" "/tmp/a.svg" "-b" "transparent")
                 (decknix-plan-review-diagram-command 'mermaid "/tmp/a.mmd" "/tmp/a.svg")))
  (should (equal '("plantuml" "-tsvg" "/tmp/a.puml")
                 (decknix-plan-review-diagram-command 'plantuml "/tmp/a.puml" "/tmp/a.svg")))
  (should (equal '("d2" "/tmp/a.d2" "/tmp/a.svg")
                 (decknix-plan-review-diagram-command 'd2 "/tmp/a.d2" "/tmp/a.svg")))
  (should (equal '("dot" "-Tsvg" "/tmp/a.dot" "-o" "/tmp/a.svg")
                 (decknix-plan-review-diagram-command 'dot "/tmp/a.dot" "/tmp/a.svg"))))

(ert-deftest decknix-plan-review/extract-steps-from-acp-and-markdown ()
  (let ((acp '(((content . "Inspect schema") (status . "completed"))
               ((content . "Write migration") (status . "in_progress"))
               ((content . "Run tests") (status . "pending")))))
    (should (equal '((:index 1 :title "Inspect schema" :status "completed" :phase nil)
                     (:index 2 :title "Write migration" :status "in_progress" :phase nil)
                     (:index 3 :title "Run tests" :status "pending" :phase nil))
                   (decknix-plan-review-extract-steps acp ""))))
  (let* ((md (concat "## Phase 1: Discovery\n"
                     "- [x] Audit existing endpoints\n"
                     "- [~] Trace auth flow\n"
                     "```mermaid\n"
                     "graph TD\n"
                     "  1. Fake step inside code fence\n"
                     "```\n"
                     "## Phase 2: Execution\n"
                     "1. Add handler\n"))
         (steps (decknix-plan-review-extract-steps nil md)))
    (should (equal '((:index 1 :title "Audit existing endpoints" :status "completed" :phase "Phase 1: Discovery")
                     (:index 2 :title "Trace auth flow" :status "in_progress" :phase "Phase 1: Discovery")
                     (:index 3 :title "Add handler" :status "pending" :phase "Phase 2: Execution"))
                   steps))
    (should (equal '(:completed 1 :in-progress 1 :pending 1 :total 3)
                   (decknix-plan-review-step-counts steps)))))

(ert-deftest decknix-plan-review/extract-diagrams-finds-supported-fences-only ()
  (let* ((md (concat "Intro\n"
                     "```mermaid\n"
                     "graph LR\n  A --> B\n"
                     "```\n"
                     "```kotlin\n"
                     "val x = 1\n"
                     "```\n"
                     "```d2\n"
                     "x -> y\n"
                     "```\n"
                     "```graphviz\n"
                     "digraph G { a -> b }\n"
                     "```\n"))
         (diags (decknix-plan-review-extract-diagrams md)))
    (should (= 3 (length diags)))
    (should (equal '(mermaid d2 dot)
                   (mapcar (lambda (d) (plist-get d :backend)) diags)))
    (should (equal '(1 2 3)
                   (mapcar (lambda (d) (plist-get d :index)) diags)))))

(ert-deftest decknix-plan-review/interactive-annotation-verdict-and-feedback ()
  (let* ((decknix-plan-review-cache-dir (make-temp-file "plan-rev" t))
         (decknix-plan-review-runner-function
          (lambda (_argv out-svg cb)
            (with-temp-file out-svg (insert "<svg><text>diagram</text></svg>"))
            (funcall cb t out-svg)))
         (sent nil)
         (decknix-plan-review-send-function
          (lambda (_buf text) (setq sent text)))
         (md (concat "## Phase 1\n"
                     "1. First step\n"
                     "2. Second step\n"
                     "```d2\n"
                     "a -> b\n"
                     "```\n")))
    (unwind-protect
        (cl-letf (((symbol-function 'pop-to-buffer) #'ignore)
                  ((symbol-function 'yes-or-no-p) (lambda (&rest _) t))
                  ((symbol-function 'quit-window) #'ignore))
          (let ((buf (decknix-plan-review-open "test-session" md)))
            (unwind-protect
                (with-current-buffer buf
                  (should (string-match-p "Plan Review: test-session" (buffer-string)))
                  (should (string-match-p "SVG" (buffer-string)))
                  ;; Annotating step 2 flips verdict from APPROVE to REVISE
                  (decknix-plan-review-annotate-step 2 "Split this into two commits")
                  (should (equal "REVISE" (plist-get decknix-plan-review--state :verdict)))
                  (should (string-match-p "Split this into two commits" (buffer-string)))
                  ;; Canvas HTML includes step annotation and inline SVG
                  (let ((html (decknix-plan-review-canvas-html decknix-plan-review--state)))
                    (should (string-match-p "Split this into two commits" html))
                    (should (string-match-p "<svg><text>diagram</text></svg>" html)))
                  ;; Submit formats structured feedback
                  (decknix-plan-review-submit)
                  (should (string-match-p "Plan review: REVISE" sent))
                  (should (string-match-p "- Step 2 (Second step): Split this into two commits" sent)))
              (kill-buffer buf))))
      (delete-directory decknix-plan-review-cache-dir t))))

(provide 'decknix-plan-review-test)
;;; decknix-plan-review-test.el ends here

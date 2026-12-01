;;; decknix-agent-welcome-test.el --- Tests for the compact welcome + setup group -*- lexical-binding: t -*-

;;; Commentary:
;;
;; Two independent trims to the top of every agent-shell buffer:
;;
;;   1. The welcome banner.  Upstream prepends ~14 lines of ASCII art to
;;      `shell-maker-welcome-message'.  On a resumed buffer that is the
;;      first screenful, before any of the conversation.
;;
;;   2. The bootstrapping sections.  Capabilities / config options /
;;      models / modes / commands are five separate top-level fragments;
;;      folded into one collapsed group they cost one line.
;;
;; Only the pure layers are unit-tested per AGENTS.md Rule 2: the string
;; builder, the name resolution, and the argument injection.  The advice
;; that installs them lives in the heredoc.

;;; Code:

(require 'ert)
(require 'decknix-agent-welcome)

;; -- agent name resolution ---------------------------------------

(ert-deftest decknix-agent-welcome-name--prefers-mode-line-name ()
  "The short provider name is what reads well mid-sentence."
  (should (equal "Claude"
                 (decknix--agent-welcome-name
                  '((:mode-line-name . "Claude") (:buffer-name . "Claude-x"))))))

(ert-deftest decknix-agent-welcome-name--falls-back-to-buffer-name ()
  "A provider that sets only `:buffer-name' still names itself."
  (should (equal "Pi" (decknix--agent-welcome-name '((:buffer-name . "Pi"))))))

(ert-deftest decknix-agent-welcome-name--degrades-to-generic ()
  "No config at all still produces a sentence, never nil."
  (should (equal "agent" (decknix--agent-welcome-name nil)))
  (should (equal "agent" (decknix--agent-welcome-name '((:other . "x"))))))

;; -- the welcome string ------------------------------------------

(ert-deftest decknix-agent-welcome-format--names-the-agent-type ()
  "Reads `Welcome to <agent> agent shell'."
  (should (string-match-p "Welcome to Claude agent shell"
                          (decknix--agent-welcome-format "Claude" "RET" "sponsoring"))))

(ert-deftest decknix-agent-welcome-format--keeps-help-and-sponsor-lines ()
  "The two upstream affordances survive the trim."
  (let ((s (decknix--agent-welcome-format "Claude" "RET" "sponsoring")))
    (should (string-match-p "Type help and press RET for details\\." s))
    (should (string-match-p "Like this package\\? Consider ✨sponsoring✨" s))))

(ert-deftest decknix-agent-welcome-format--carries-no-ascii-art ()
  "The banner is the whole point: no box-drawing characters may appear.
Pinned so a future re-wire to an upstream welcome function that
reintroduces the art fails here rather than in a screenshot."
  (let ((s (decknix--agent-welcome-format "Claude" "RET" "sponsoring")))
    (should-not (string-match-p "[█╗╔╝╚║═]" s))))

(ert-deftest decknix-agent-welcome-format--stays-short ()
  "Ten lines or fewer, versus ~24 for the art version.
The exact count is the spacing the user asked for; the bound is here to
catch a regrowth, not to pin whitespace."
  (should (<= (length (split-string (decknix--agent-welcome-format "Claude" "RET" "s") "\n"))
              10)))

(ert-deftest decknix-agent-welcome-format--agent-name-is-bold ()
  "The agent type is colourised AND bold, as requested."
  (let* ((s (decknix--agent-welcome-format "Claude" "RET" "sponsoring"))
         (start (string-match "Claude" s))
         (face (get-text-property start 'font-lock-face s)))
    (should face)
    (should (eq 'decknix-agent-welcome-name face))))

;; -- setup group membership --------------------------------------

(ert-deftest decknix-agent-setup-group--covers-the-five-sections ()
  "Every section the user asked to fold is in the group."
  (dolist (id '("agent_capabilities" "available_config_options"
                "available_models" "available_modes"
                "available_commands_update"))
    (should (decknix--agent-setup-group-block-p id))))

(ert-deftest decknix-agent-setup-group--excludes-resumed-session ()
  "`✓ Resuming session' stays visible at top level, outside the group.

Possible only because decknix owns that write and defers it until after
`agent-shell--finalize-session-init', so the marker lands BELOW the
setup run instead of splitting it -- see
`decknix--agent-resume-native-send'.  `agent-shell-ui' groups only a
contiguous run, so excluding a block that still renders mid-run would
break the group in half rather than move the block out of it."
  (should-not (decknix--agent-setup-group-block-p "resumed_session")))

(ert-deftest decknix-agent-setup-group--keeps-forked-session ()
  "`forked_session' stays IN the group, unlike `resumed_session'.

Not an inconsistency: upstream writes that fragment mid-run, before
`agent-shell--finalize-session-init', and we do not own the call site.
Excluding it would split the fork flow's group into two headers, which
is worse than folding one extra line."
  (should (decknix--agent-setup-group-block-p "forked_session")))

(ert-deftest decknix-agent-setup-group--excludes-progress-and-content ()
  "Blocks the user still wants to see at top level stay out."
  (dolist (id '("starting" "set-model" "set-session-mode" "plan" "Error"))
    (should-not (decknix--agent-setup-group-block-p id))))

;; -- argument injection ------------------------------------------

(ert-deftest decknix-agent-setup-group-args--injects-collapsed-group ()
  "A qualifying block gains the group keys, collapsed by default."
  (let ((out (decknix--agent-setup-group-args
              '(:block-id "available_models" :label-left "Available models"))))
    (should (equal "available_models" (plist-get out :block-id)))
    (should (equal "Agent shell setup" (plist-get out :group-label)))
    (should (plist-get out :group-id))
    (should (eq nil (plist-get out :group-expanded)))))

(ert-deftest decknix-agent-setup-group-args--leaves-other-blocks-alone ()
  "A non-setup block is returned untouched, not merely un-grouped."
  (let ((in '(:block-id "starting" :body "Ready")))
    (should (equal in (decknix--agent-setup-group-args in)))))

(ert-deftest decknix-agent-setup-group-args--does-not-clobber-an-existing-group ()
  "A caller that already chose a group keeps it."
  (let ((out (decknix--agent-setup-group-args
              '(:block-id "available_models" :group-id "mine"))))
    (should (equal "mine" (plist-get out :group-id)))))

(ert-deftest decknix-agent-setup-group-args--tolerates-a-blockless-call ()
  "No `:block-id' must not error out of the advice."
  (should (equal '(:body "x") (decknix--agent-setup-group-args '(:body "x")))))

;; -- no input affordance until the agent can accept input ----------
;;
;; Upstream shows the prompt at shell creation, deliberately, "so shell
;; always has a prompt to type into regardless of strategy".  With
;; `agent-shell-chat-mode' that prompt is drawn as the ` Me ' badge and
;; `❯' marker -- the exact signal the user reads as "ready" -- while the
;; agent is still handshaking, resuming and setting its session mode.
;;
;; Blanking the label is not the same as removing the overlay.  The
;; overlay's `display' property is what hides the raw `Claude> ' text; drop
;; the overlay and the bare prompt string appears instead, which is worse
;; than the badge.  So the suppression clears `before-string' only, and
;; leaves `display' alone.

(ert-deftest decknix-chat-blank-labels--clears-the-me-badge ()
  "The ` Me '/`❯' before-string is emptied."
  (with-temp-buffer
    (insert "Claude> ")
    (let ((o (make-overlay 1 (point-max))))
      (overlay-put o 'category 'agent-shell-chat-me)
      (overlay-put o 'display "")
      (overlay-put o 'before-string "\n Me \n\n  ❯ ")
      (decknix--agent-chat-blank-prompt-labels)
      (should (equal "" (overlay-get o 'before-string))))))

(ert-deftest decknix-chat-blank-labels--keeps-the-prompt-text-hidden ()
  "`display' survives, so the raw `Claude> ' does not become visible.
Dropping the overlay outright would show the bare prompt string, which
is a worse regression than the premature badge."
  (with-temp-buffer
    (insert "Claude> ")
    (let ((o (make-overlay 1 (point-max))))
      (overlay-put o 'category 'agent-shell-chat-me)
      (overlay-put o 'display "")
      (overlay-put o 'before-string "\n Me \n\n  ❯ ")
      (decknix--agent-chat-blank-prompt-labels)
      (should (equal "" (overlay-get o 'display)))
      (should (overlay-buffer o)))))

(ert-deftest decknix-chat-blank-labels--leaves-the-agent-label-alone ()
  "Only the user-side prompt label is suppressed.
The agent's own ` Claude ' label marks output that has genuinely
happened, so it stays."
  (with-temp-buffer
    (insert "response")
    (let ((o (make-overlay 1 (point-max))))
      (overlay-put o 'category 'agent-shell-chat-agent)
      (overlay-put o 'before-string "\n Claude \n")
      (decknix--agent-chat-blank-prompt-labels)
      (should (equal "\n Claude \n" (overlay-get o 'before-string))))))

(ert-deftest decknix-chat-blank-labels--tolerates-a-bare-buffer ()
  "No overlays at all must not error -- this runs on every relabel."
  (with-temp-buffer
    (insert "nothing here")
    (should (progn (decknix--agent-chat-blank-prompt-labels) t))))

;; -- scope: only the LIVE prompt, never a sent message ----------------
;;
;; The suppression blanked EVERY `agent-shell-chat-me' overlay in the
;; buffer.  A resumed session restores its history, so the buffer is full
;; of past user messages carrying that same category -- measured on the
;; #453 review session: 19 of them left permanently `before=""'.
;;
;; The damage is wider than a missing badge because one `before-string'
;; carries three things at once:
;;
;;   sent message   "\n Me \n\n"        position + label
;;   live prompt    "\n Me \n\n  ❯ "    position + label + input marker
;;
;; Blanking it destroys the leading newlines (so the message loses its
;; spacing and renders jammed against whatever precedes it), the ` Me '
;; label that distinguishes a user turn from an agent turn, AND the
;; marker.  Only the marker is meant to go.

(ert-deftest decknix-chat-blank-labels--spares-sent-messages ()
  "A sent user message keeps its label and spacing; only the prompt is blanked.

Observed: after submitting, the message rendered with no ` Me ' badge and
jammed against the preceding line, because its `before-string' had been
emptied along with the prompt's."
  (with-temp-buffer
    (insert "Please re-review\n\nClaude> ")
    (let ((sent (make-overlay 1 17))
          (prompt (make-overlay 19 (point-max))))
      (overlay-put sent 'category 'agent-shell-chat-me)
      (overlay-put sent 'before-string "\n Me \n\n")
      (overlay-put prompt 'category 'agent-shell-chat-me)
      (overlay-put prompt 'before-string "\n Me \n\n  ❯ ")
      (decknix--agent-chat-blank-prompt-labels)
      ;; The sent turn is history: untouched.
      (should (equal "\n Me \n\n" (overlay-get sent 'before-string)))
      ;; The live prompt is the input affordance: suppressed.
      (should (equal "" (overlay-get prompt 'before-string))))))

(ert-deftest decknix-chat-blank-labels--spares-restored-history ()
  "A resumed session's restored history is never touched.
Every past turn keeps its label, however many there are."
  (with-temp-buffer
    (insert "aaaa bbbb cccc dddd")
    (let ((history (list (make-overlay 1 5) (make-overlay 6 10) (make-overlay 11 15)))
          (prompt (make-overlay 16 (point-max))))
      (dolist (o history)
        (overlay-put o 'category 'agent-shell-chat-me)
        (overlay-put o 'before-string "\n Me \n\n"))
      (overlay-put prompt 'category 'agent-shell-chat-me)
      (overlay-put prompt 'before-string "\n Me \n\n  ❯ ")
      (decknix--agent-chat-blank-prompt-labels)
      (dolist (o history)
        (should (equal "\n Me \n\n" (overlay-get o 'before-string))))
      (should (equal "" (overlay-get prompt 'before-string))))))

(ert-deftest decknix-chat-blank-labels--single-overlay-is-the-prompt ()
  "With only one chat-me overlay it IS the prompt, so it is blanked.
This is the fresh-session case the suppression was written for."
  (with-temp-buffer
    (insert "Claude> ")
    (let ((o (make-overlay 1 (point-max))))
      (overlay-put o 'category 'agent-shell-chat-me)
      (overlay-put o 'before-string "\n Me \n\n  ❯ ")
      (decknix--agent-chat-blank-prompt-labels)
      (should (equal "" (overlay-get o 'before-string))))))


(ert-deftest decknix-chat-blank-labels--spares-a-just-sent-message ()
  "A sent turn is never blanked, even when it is the ONLY overlay.

Measured on a resumed session at the moment of the first prompt:

    [blank] init-finished=nil overlays=1 last=5904..5913 point-max=5913

`agent-shell-chat--label-prompts' runs after submission but BEFORE the
next prompt's overlay exists, so the sole candidate is the message just
sent.  Picking \"the last overlay\" then blanked the user's own message,
taking its ` Me ' badge and leading newlines with it -- the reported
symptom, on both new and resumed sessions.

The overlay must reach the process mark to count as the input prompt."
  (with-temp-buffer
    (insert "Where are we up to?\n\nClaude> ")
    (let ((sent (make-overlay 1 20)))
      (overlay-put sent 'category 'agent-shell-chat-me)
      (overlay-put sent 'before-string "\n Me \n\n")
      ;; A live process whose mark sits AFTER the sent overlay.
      (cl-letf (((symbol-function 'get-buffer-process) (lambda (&rest _) 'proc))
                ((symbol-function 'process-live-p) (lambda (&rest _) t))
                ((symbol-function 'process-mark) (lambda (&rest _) (copy-marker 22))))
        (should-not (decknix--agent-chat-live-prompt-overlay))
        (decknix--agent-chat-blank-prompt-labels)
        (should (equal "\n Me \n\n" (overlay-get sent 'before-string)))))))

(ert-deftest decknix-chat-blank-labels--prompt-at-the-mark-is-blanked ()
  "An overlay reaching the process mark IS the prompt and is suppressed."
  (with-temp-buffer
    (insert "Claude> ")
    (let ((prompt (make-overlay 1 (point-max))))
      (overlay-put prompt 'category 'agent-shell-chat-me)
      (overlay-put prompt 'before-string "\n Me \n\n  \u276f ")
      (cl-letf (((symbol-function 'get-buffer-process) (lambda (&rest _) 'proc))
                ((symbol-function 'process-live-p) (lambda (&rest _) t))
                ((symbol-function 'process-mark)
                 (lambda (&rest _) (copy-marker (point-max)))))
        (decknix--agent-chat-blank-prompt-labels)
        (should (equal "" (overlay-get prompt 'before-string)))))))

(ert-deftest decknix-chat-blank-labels--no-process-falls-back ()
  "With no live process nothing has been sent, so the last overlay is the prompt.
The label still has to carry the input marker to be emptied -- the
fallback picks the overlay, it does not license blanking a sent turn."
  (with-temp-buffer
    (insert "Claude> ")
    (let ((o (make-overlay 1 (point-max))))
      (overlay-put o 'category 'agent-shell-chat-me)
      (overlay-put o 'before-string "\n Me \n\n  ❯ ")
      (cl-letf (((symbol-function 'get-buffer-process) (lambda (&rest _) nil)))
        (decknix--agent-chat-blank-prompt-labels)
        (should (equal "" (overlay-get o 'before-string)))))))


;; -- Agents-tab isolation: buffers that belong beside their session ---
;;
;; agent-shell isolates the Agents tab via a `display-buffer-alist' entry
;; (`agent-shell-workspace--redirect-display'), which switches to the
;; previous tab for any buffer `--agent-buffer-p' does not recognise.
;; `display-buffer-alist' is consulted BEFORE the action argument, so no
;; action a caller passes can prevent it -- measured during a real
;; `C-c s c':
;;
;;     tab 1 -> 0  frame unchanged  action-fns=(display-buffer-below-selected)
;;
;; Two earlier fixes tuned that action list and were therefore both
;; inert.  The fix is to classify the viewer correctly instead.

(ert-deftest decknix-tab-resident--context-viewer-stays ()
  "The context viewer belongs on the Agents tab beside its session."
  (let ((b (generate-new-buffer "*Agent Context: *Claude: foo**")))
    (unwind-protect (should (decknix--agent-tab-resident-p b))
      (kill-buffer b))))

(ert-deftest decknix-tab-resident--ordinary-buffers-are-not-exempt ()
  "Isolation still applies to genuinely foreign buffers.
The mechanism is deliberate; this only corrects a misclassification."
  (dolist (n '("*scratch*" "README.md" "*Messages*" "*decknix*"))
    (let ((b (generate-new-buffer n)))
      (unwind-protect (should-not (decknix--agent-tab-resident-p b))
        (kill-buffer b)))))

(ert-deftest decknix-tab-resident--advice-widens-never-narrows ()
  "The advice only ADDS to what upstream already accepts."
  (let ((b (generate-new-buffer "*Agent Context: x*"))
        (other (generate-new-buffer "*random*")))
    (unwind-protect
        (progn
          ;; upstream says yes -> still yes
          (should (decknix--agent-tab-resident-advice (lambda (_) t) other))
          ;; upstream says no, ours says yes -> yes
          (should (decknix--agent-tab-resident-advice (lambda (_) nil) b))
          ;; both say no -> no
          (should-not (decknix--agent-tab-resident-advice (lambda (_) nil) other)))
      (kill-buffer b) (kill-buffer other))))

(ert-deftest decknix-tab-resident--tolerates-dead-and-nil ()
  "Runs on every display-buffer decision, so it must never error."
  (let ((dead (generate-new-buffer "*Agent Context: gone*")))
    (kill-buffer dead)
    (should-not (decknix--agent-tab-resident-p dead))
    (should-not (decknix--agent-tab-resident-p nil))))


;; -- upstream must not blank a label that already exists ---------------

(ert-deftest decknix-preserve-label--drops-a-blanking-write ()
  "A `before-string' of \"\" over a real label is removed from PROPS."
  (let ((props '((before-string . "") (display . "") (line-prefix . ""))))
    (should-not (assq 'before-string
                      (decknix--agent-chat-preserve-label "\n Me \n\n" props)))
    ;; the other properties are untouched
    (should (assq 'display
                  (decknix--agent-chat-preserve-label "\n Me \n\n" props)))))

(ert-deftest decknix-preserve-label--allows-setting-a-label ()
  "Setting or changing a label is always allowed; only emptying is blocked."
  (let ((props '((before-string . "\n Me \n\n"))))
    (should (equal props (decknix--agent-chat-preserve-label nil props)))
    (should (equal props (decknix--agent-chat-preserve-label "" props)))
    (should (equal props (decknix--agent-chat-preserve-label "\n Me \n\n  x" props)))))

(ert-deftest decknix-preserve-label--blank-over-blank-is-fine ()
  "Emptying an already-empty label changes nothing and is left alone."
  (let ((props '((before-string . ""))))
    (should (equal props (decknix--agent-chat-preserve-label "" props)))
    (should (equal props (decknix--agent-chat-preserve-label nil props)))))

(ert-deftest decknix-preserve-label--does-not-mutate-the-caller-props ()
  "The guard copies: upstream reuses its props list across runs."
  (let ((props (list (cons 'before-string "") (cons 'display ""))))
    (decknix--agent-chat-preserve-label "\n Me \n\n" props)
    (should (assq 'before-string props))))

;; --- an empty label span must not reach upstream ----------------------
;;
;; `agent-shell-chat--upsert-overlay' creates its overlay and then sets
;; `evaporate', and Emacs deletes an ALREADY-empty overlay the moment that
;; property is set.  The next line dereferences it:
;;
;;     (unless (and (= (overlay-start overlay) beg) ...)
;;
;; `overlay-start' on a detached overlay is nil, so a beg=end call raises
;; (wrong-type-argument number-or-marker-p nil).
;;
;; The cost is not the error, it is where the error lands.  It escapes
;; `agent-shell-chat--label-responses' mid-loop, so every LATER response in
;; the buffer goes unlabeled.  Measured on *Claude: decknix/examplecloud*:
;; 7 end-of-prompt markers, 2 agent labels, and the timer erroring once per
;; relabel (hundreds of entries in *Messages*).

(ert-deftest decknix-chat-span--empty-span-is-unusable ()
  "A zero-width span cannot carry a label."
  (should-not (decknix--agent-chat-label-span-usable-p 100 100)))

(ert-deftest decknix-chat-span--real-span-is-usable ()
  "An ordinary span passes through."
  (should (decknix--agent-chat-label-span-usable-p 100 143)))

(ert-deftest decknix-chat-span--inverted-span-is-unusable ()
  "A reversed span is not a span either."
  (should-not (decknix--agent-chat-label-span-usable-p 143 100)))

(ert-deftest decknix-chat-span--nil-positions-are-unusable ()
  "Missing positions must not be compared, only rejected."
  (should-not (decknix--agent-chat-label-span-usable-p nil 100))
  (should-not (decknix--agent-chat-label-span-usable-p 100 nil)))

(ert-deftest decknix-chat-upsert--skips-an-empty-span ()
  "The advice declines to call upstream with a zero-width span."
  (let ((called nil))
    (should-not
     (decknix--agent-chat-upsert-advice
      (lambda (&rest _) (setq called t) 'overlay)
      'agent-shell-chat-agent 100615 100643 100643 100643
      (list (cons 'before-string "\n Claude \n\n") (cons 'display ""))))
    (should-not called)))

(ert-deftest decknix-chat-upsert--passes-a-real-span-through ()
  "A genuine span still reaches upstream, guard or no guard.
Without this the fix could silently disable every agent label."
  (let ((seen nil))
    (should (eq 'overlay
                (decknix--agent-chat-upsert-advice
                 (lambda (&rest args) (setq seen args) 'overlay)
                 'agent-shell-chat-agent 100615 100643 100620 100643
                 (list (cons 'before-string "\n Claude \n\n")))))
    (should (equal (list 'agent-shell-chat-agent 100615 100643 100620 100643
                         (list (cons 'before-string "\n Claude \n\n")))
                   seen))))


;; --- preserve-label must not protect a STALE prompt's label -----------
;;
;; Observed on pi session 01a083eb after a `session/load' resume: the tail
;; had two prompt runs (an empty submission left a stale bare prompt above
;; the live one), and BOTH carried a ` Me ' label, so the buffer showed no
;; usable labelled prompt.
;;
;; chat-mode blanks the stale prompt (writes before-string "") and labels
;; only the live one.  `preserve-label' was refusing every blanking write,
;; so the stale prompt kept its ` Me ' -- the guard that rescued a resumed
;; LIVE prompt was also freezing a stale one.  It must protect only the
;; overlay covering `comint-last-prompt'.

(ert-deftest decknix-chat-upsert--blanks-a-stale-prompt-not-covering-live ()
  "A blanking write is ALLOWED when the span does not cover the live prompt."
  (with-temp-buffer
    (insert "Pi> 

Pi> ")
    (setq-local comint-last-prompt (cons (copy-marker 7) (copy-marker 11)))
    (let ((stale (make-overlay 1 5)))
      (overlay-put stale 'category 'agent-shell-chat-me)
      (overlay-put stale 'before-string " Me ")   ; a real label already sits here
      (let ((seen 'unset))
        (decknix--agent-chat-upsert-advice
         (lambda (&rest args) (setq seen args) 'ov)
         'agent-shell-chat-me 1 5 1 5           ; stale span [1,5); live prompt is at 7
         (list (cons 'before-string "")))
        ;; span does not cover the live prompt (7), so the blank must survive
        (should (equal "" (alist-get 'before-string (nth 5 seen))))))))

(ert-deftest decknix-chat-upsert--preserves-the-live-prompt-label ()
  "A blanking write is DROPPED when the span covers the live prompt."
  (with-temp-buffer
    (insert "Pi> 

Pi> ")
    (setq-local comint-last-prompt (cons (copy-marker 7) (copy-marker 11)))
    (let ((existing (make-overlay 7 11)))
      (overlay-put existing 'category 'agent-shell-chat-me)
      (overlay-put existing 'before-string "\n Me \n\n  ❯ ")
      (let ((seen 'unset))
        (decknix--agent-chat-upsert-advice
         (lambda (&rest args) (setq seen args) 'ov)
         'agent-shell-chat-me 7 11 7 11        ; span covers the live prompt (7..11)
         (list (cons 'before-string "")))
        ;; the blank must have been dropped, so the real label survives
        (should-not (assq 'before-string (nth 5 seen)))))))

;; -- the marker, not the geometry, identifies the prompt ----------------
;;
;; The process-mark rule above is still wrong for the FIRST submission,
;; which is exactly what was reported: *"the first prompt's Me label
;; disappears after entry, whether resumed or not"*.
;;
;; Re-read the measurement that motivated the mark rule:
;;
;;     overlays=1 last=5904..5913 point-max=5913
;;
;; The sent overlay ENDS AT `point-max'.  A process mark cannot exceed
;; `point-max', so `overlay-end >= mark' is necessarily true and the sent
;; turn is classified live and blanked.  The rule only ever worked from the
;; SECOND turn on, where agent output has been appended after the sent
;; overlay and the mark genuinely sits beyond it.  Hence "only the first".
;;
;; Geometry cannot separate the two cases.  The `before-string' can, and
;; already does -- the shapes differ by the input marker itself:
;;
;;     sent message   "\n Me \n\n"        label only
;;     live prompt    "\n Me \n\n  <marker> "  label + input marker
;;
;; Requiring the marker makes blanking structurally incapable of touching a
;; sent turn, at any geometry.  Failing the other way is benign: a premature
;; badge is cosmetic, a destroyed user message is not.

(ert-deftest decknix-chat-blank-labels--spares-a-sent-turn-ending-at-point-max ()
  "The reported first-prompt case: sent overlay ends at the mark."
  (with-temp-buffer
    (insert "Where are we up to?")
    (let ((sent (make-overlay 1 (point-max))))
      (overlay-put sent 'category 'agent-shell-chat-me)
      (overlay-put sent 'before-string "\n Me \n\n")
      (cl-letf (((symbol-function 'get-buffer-process) (lambda (&rest _) 'proc))
                ((symbol-function 'process-live-p) (lambda (&rest _) t))
                ((symbol-function 'process-mark)
                 (lambda (&rest _) (copy-marker (point-max)))))
        (decknix--agent-chat-blank-prompt-labels)
        (should (equal "\n Me \n\n" (overlay-get sent 'before-string)))))))

(ert-deftest decknix-chat-blank-labels--marker-is-required ()
  "Only a label carrying the input marker is ever emptied."
  (should (decknix--agent-chat-prompt-label-suppressable-p "\n Me \n\n  ❯ "))
  (should-not (decknix--agent-chat-prompt-label-suppressable-p "\n Me \n\n"))
  (should-not (decknix--agent-chat-prompt-label-suppressable-p ""))
  (should-not (decknix--agent-chat-prompt-label-suppressable-p nil)))

;; -- Chat relabel pacing ---------------------------------------------

(defvar agent-shell-chat--relabel-timer nil)

(ert-deftest decknix-agent-chat-relabel/wait-scales-with-cost-and-is-capped ()
  (let ((decknix-agent-chat-relabel-spacing-factor 4)
        (decknix-agent-chat-relabel-max-spacing 3.0))
    (should (= 0 (decknix--agent-chat-relabel-wait 100.0 0.01 99.0 nil)))
    (should (< 1.9 (decknix--agent-chat-relabel-wait 100.0 0.5 99.9 nil) 2.0))
    (should (= 3.0 (decknix--agent-chat-relabel-wait 100.0 10.0 100.0 nil)))
    (should (= 3.0 (decknix--agent-chat-relabel-wait 100.0 0.0 100.0 t)))))

(defmacro decknix-agent-chat-relabel-test--with (spec &rest body)
  "Run BODY in a temp buffer with SPEC = (RAN TIMED HIDDEN INPUT) stubbed."
  (declare (indent 1))
  (let ((ran (nth 0 spec)) (timed (nth 1 spec)))
    `(with-temp-buffer
       (let ((,ran 0) (,timed nil) (agent-shell-chat--relabel-timer nil))
         (cl-letf (((symbol-function 'get-buffer-window)
                    (lambda (&rest _) (not ,(nth 2 spec))))
                   ((symbol-function 'input-pending-p) (lambda (&rest _) ,(nth 3 spec)))
                   ((symbol-function 'run-at-time)
                    (lambda (secs _rep _fn &rest _) (setq ,timed secs) 'relabel-timer)))
           (let ((orig (lambda (_b) (cl-incf ,ran))))
             ,@body))))))

(ert-deftest decknix-agent-chat-relabel/a-first-relabel-runs-now ()
  (decknix-agent-chat-relabel-test--with (ran timed nil nil)
    (decknix--agent-chat-relabel-pace-advice orig (current-buffer))
    (should (= 1 ran))
    (should-not timed)
    (should (> decknix--agent-chat-relabel-end 0))))

(ert-deftest decknix-agent-chat-relabel/a-costly-relabel-defers-the-next ()
  "The next rescan re-arms upstream's own timer slot, so coalescing holds."
  (decknix-agent-chat-relabel-test--with (ran timed nil nil)
    (setq decknix--agent-chat-relabel-cost 0.5
          decknix--agent-chat-relabel-end (float-time))
    (decknix--agent-chat-relabel-pace-advice orig (current-buffer))
    (should (= 0 ran))
    (should (< 1.5 timed 2.1))
    (should (eq 'relabel-timer agent-shell-chat--relabel-timer))))

(ert-deftest decknix-agent-chat-relabel/a-hidden-buffer-waits-the-cap ()
  (decknix-agent-chat-relabel-test--with (ran timed t nil)
    (setq decknix--agent-chat-relabel-end (float-time))
    (decknix--agent-chat-relabel-pace-advice orig (current-buffer))
    (should (= 0 ran))
    (should (< 2.5 timed 3.1))))

(ert-deftest decknix-agent-chat-relabel/pending-input-defers-briefly ()
  (decknix-agent-chat-relabel-test--with (ran timed nil t)
    (decknix--agent-chat-relabel-pace-advice orig (current-buffer))
    (should (= 0 ran))
    (should (= 0.2 timed))))

(ert-deftest decknix-agent-chat-upsert/advances-beg-past-invisible-newline ()
  "An overlay anchored on `<shell-maker-failed-command>\\n' (`invisible t')
must advance BEG to the visible prompt start so Emacs renders `before-string'."
  (with-temp-buffer
    (insert "  ✓ Resuming session\n\n")
    (let ((inv-start (point)))
      (insert (propertize "\n<shell-maker-failed-command>\n" 'invisible t))
      (let ((prompt-start (point)))
        (insert "Pi> ")
        (let* ((prompt-end (point))
               (captured-beg nil)
               (orig (lambda (_cat _ab _ae beg _end _props)
                       (setq captured-beg beg))))
          ;; `beg' is `1- prompt-start' (the invisible trailing newline).
          (decknix--agent-chat-upsert-advice
           orig 'agent-shell-chat-me prompt-start prompt-end
           (1- prompt-start) prompt-end
           '((before-string . "\n\n Me \n\n  ❯ ") (display . "")))
          (should (= prompt-start captured-beg))
          (should-not (get-text-property captured-beg 'invisible))
          (should (get-text-property inv-start 'invisible)))))))

(provide 'decknix-agent-welcome-test)
;;; decknix-agent-welcome-test.el ends here

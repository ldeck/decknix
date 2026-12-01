{ config, lib, pkgs, ... }:

with lib;

let
  cfg = config.programs.emacs.decknix.ui;
in
{
  options.programs.emacs.decknix.ui = {
    enable = mkOption {
      type = types.bool;
      default = true;
      description = "Enable UI enhancements (which-key, helpful, nerd-icons).";
    };

    icons.enable = mkOption {
      type = types.bool;
      default = true;
      description = "Enable all-the-icons for file icons in completion and dired.";
    };

    macosShortcuts = {
      enable = mkOption {
        type = types.bool;
        default = true;
        description = ''
          Enable standard macOS keyboard shortcuts (Cmd+C/V/X/W/Q/A/S/Z).
          Makes Emacs more accessible for newcomers from other macOS apps.
        '';
      };
    };

    frame = {
      centerOnStartup = mkOption {
        type = types.bool;
        default = true;
        description = "Center the Emacs frame on screen at startup.";
      };

      width = mkOption {
        type = types.int;
        default = 120;
        description = "Default frame width in columns.";
      };

      height = mkOption {
        type = types.int;
        default = 50;
        description = "Default frame height in lines.";
      };

      maxWidthPercent = mkOption {
        type = types.int;
        default = 85;
        description = "Maximum frame width as percentage of screen width.";
      };

      maxHeightPercent = mkOption {
        type = types.int;
        default = 85;
        description = "Maximum frame height as percentage of screen height.";
      };
    };

    focus = {
      steal = mkOption {
        type = types.enum [ "off" "attention" "both" ];
        default = "off";
        description = ''
          Focus-stealing behaviour for backgrounded agent sessions.

          - "off": never raise the Emacs frame (default).
          - "attention": raise the frame when a backgrounded agent
            session starts needing you: waiting on a permission
            prompt, asking a question, or dead on a network failure.
          - "both": "attention" plus raise the frame when a new session
            is created (e.g. an auto-review dispatch).

          Cycle at runtime via the sidebar Toggles transient
          (T -> Global -> focus). Runtime changes persist across reloads
          and override this default.
        '';
      };
    };
  };

  config = mkIf cfg.enable {
    programs.emacs = {
      extraPackages = epkgs: with epkgs; [
        which-key         # Show available keybindings
        helpful           # Better *help* buffers
      ] ++ (optionals cfg.icons.enable [
        all-the-icons             # Icons (auto-installs fonts)
        all-the-icons-completion  # Icons in minibuffer completion
        all-the-icons-dired       # Icons in dired
      ]);

      extraConfig = ''
        ;;; UI Enhancements

        ;; == macOS keyboard settings ==
        (when (eq system-type 'darwin)
          ;; Ensure right-option is available for special characters (€, £, ©, etc.)
          (when (boundp 'ns-right-alternate-modifier)
            (setq ns-right-alternate-modifier 'none))
          (when (boundp 'mac-right-option-modifier)
            (setq mac-right-option-modifier 'none))

          ;; === emacs-mac port specific settings ===
          (when (boundp 'mac-option-modifier)
            (setq mac-option-modifier 'meta)         ; Option = Meta
            (setq mac-command-modifier 'super)       ; Command = Super
            (setq mac-control-modifier 'control)     ; Control = Control
            ;; Enable pixel-based scrolling for smoother experience
            (setq mac-mouse-wheel-smooth-scroll t))

          ;; === Standard NS Emacs settings (fallback) ===
          (when (and (boundp 'ns-command-modifier)
                     (not (boundp 'mac-option-modifier)))
            (setq ns-command-modifier 'super)
            (setq ns-option-modifier 'meta)
            (setq ns-control-modifier 'control)))

        ;; == macOS toolbar ==
        ;; Emacs.app shows the toolbar by default; keyboard-driven workflows
        ;; don't use it, so disable it on darwin.
        ;;
        ;; Two layers are required under the daemon (bin/emacs --fg-daemon):
        ;;   1. `tool-bar-mode -1' switches off the toolbar for any frame that
        ;;      exists when default.el runs.  Under the daemon NO GUI frame
        ;;      exists at startup, so this only covers the non-daemon /
        ;;      Emacs.app case.
        ;;   2. GUI frames created later by `emacsclient -c' are built from
        ;;      `default-frame-alist', which still carries the platform default
        ;;      toolbar.  Pushing `(tool-bar-lines . 0)' there makes every
        ;;      client frame inherit the hidden toolbar.  Setting both keeps
        ;;      the daemon and standalone paths consistent.
        (when (eq system-type 'darwin)
          (when (fboundp 'tool-bar-mode)
            (tool-bar-mode -1))
          (add-to-list 'default-frame-alist '(tool-bar-lines . 0)))

        ;; == macOS scroll bars — DISABLED to prevent an NS-port crash ==
        ;; Emacs 30's NS port aborts the WHOLE process (SIGABRT) inside
        ;; `ns_judge_scroll_bars' during ordinary redisplay on macOS 26+: it
        ;; messages a scroll-bar object with a selector the newer AppKit
        ;; NSScroller no longer recognises (`doesNotRecognizeSelector:' ->
        ;; `objc_exception_throw' -> `abort'), taking the daemon and every
        ;; session down.  Captured 2026-08-07 (crash in a 4-day-old daemon,
        ;; stack: redisplay_internal -> ns_judge_scroll_bars -> forwarding ->
        ;; doesNotRecognizeSelector).  We can't patch Emacs' C from here; the
        ;; reliable, reproducible mitigation is to carry NO native scroll bars
        ;; so `ns_judge_scroll_bars' has nothing to message.  Two layers, like
        ;; the toolbar above: mode off for frames that exist when this runs,
        ;; `default-frame-alist' off for `emacsclient -c' frames.  Position is
        ;; still visible via the mode line / fringe.  If a future Emacs or
        ;; macOS fixes the port this is a one-line revert.  NOTE: `org.nix'
        ;; must not force `scroll-bar-mode' back on (it previously did).
        (when (eq system-type 'darwin)
          (when (fboundp 'scroll-bar-mode)
            (scroll-bar-mode -1))
          (when (fboundp 'horizontal-scroll-bar-mode)
            (horizontal-scroll-bar-mode -1))
          (add-to-list 'default-frame-alist '(vertical-scroll-bars . nil))
          (add-to-list 'default-frame-alist '(horizontal-scroll-bars . nil)))

        ;; == macOS Window menu ==
        ;; Emacs.app has no built-in Window menu (unlike Safari, Xcode,
        ;; Terminal, etc.).  This adds one listing every open frame with a
        ;; radio-button checkmark on the active frame — the standard macOS
        ;; Window-menu pattern.
        ;;
        ;; The per-frame command uses `eval ... t' (lexical closure) so the
        ;; index captured by each lambda is stable even though default.el
        ;; runs under dynamic binding.  The :button form is re-evaluated on
        ;; every menu-open so the checkmark is always current.
        ;;
        ;; decknix--update-window-menu uses define-key-after on first call
        ;; to place "Window" after "Buffers" (matching macOS menu-bar order),
        ;; then plain define-key on subsequent calls so the position stays put.

        (defun decknix--build-window-menu ()
          "Return a fresh keymap listing all current Emacs frames."
          (let ((menu (make-sparse-keymap "Window")))
            (define-key menu [wm-new-frame]
              '(menu-item "New Window" make-frame-command))
            (define-key menu [wm-minimize]
              '(menu-item "Minimize"   iconify-frame))
            (define-key menu [wm-zoom]
              '(menu-item "Zoom"       toggle-frame-maximized))
            (define-key menu [wm-sep1] menu-bar-separator)
            (let ((frames (reverse (frame-list))))
              (dotimes (i (length frames))
                (let* ((frame (nth i frames))
                       (name  (frame-parameter frame 'name))
                       (key   (intern (format "decknix-wm-%d" i))))
                  (define-key menu (vector key)
                    `(menu-item
                      ,name
                      ,(eval `(lambda ()
                                (interactive)
                                (let ((f (nth ,i (reverse (frame-list)))))
                                  (when f
                                    (select-frame-set-input-focus f)))) t)
                      :button (:radio . (eq (selected-frame)
                                            (nth ,i (reverse (frame-list))))))))))
            menu))

        ;; `menu-bar-update-hook' runs on every menu-bar redisplay, which
        ;; on macOS is most redisplays.  Rebuilding (an `eval' per frame
        ;; plus a `define-key' into `global-map') each time was 8.5% of the
        ;; daemon's main thread in an external `sample', so the menu is
        ;; rebuilt only when the frames or their names change.  The radio
        ;; button reads `selected-frame' when the menu opens, so focus
        ;; changes need no rebuild.
        (defvar decknix--window-menu-key nil
          "Frames and names the Window menu was last built from.")

        (defun decknix--window-menu-key ()
          (mapcar (lambda (f) (cons f (frame-parameter f 'name))) (frame-list)))

        (defun decknix--update-window-menu ()
          "Rebuild the Window menu entry in the global menu bar when frames changed."
          (let ((key (decknix--window-menu-key)))
            (unless (and (equal key decknix--window-menu-key)
                         (lookup-key global-map [menu-bar window]))
              (setq decknix--window-menu-key key)
              (let ((entry (cons "Window" (decknix--build-window-menu))))
                (if (lookup-key global-map [menu-bar window])
                    ;; Already placed: update in place (preserves position).
                    (define-key global-map [menu-bar window] entry)
                  ;; First call: insert after Buffers to match macOS menu order.
                  (define-key-after global-map [menu-bar window] entry 'buffers))))))

        (when (eq system-type 'darwin)
          (add-hook 'menu-bar-update-hook #'decknix--update-window-menu)
          (decknix--update-window-menu))

        ${optionalString cfg.frame.centerOnStartup ''
        ;; == Frame sizing and centering ==
        (defun decknix-center-frame ()
          "Center the frame on screen with appropriate size for the welcome screen."
          (let* ((screen-width (display-pixel-width))
                 (screen-height (display-pixel-height))
                 ;; Calculate max dimensions based on screen percentage
                 (max-width-px (/ (* screen-width ${toString cfg.frame.maxWidthPercent}) 100))
                 (max-height-px (/ (* screen-height ${toString cfg.frame.maxHeightPercent}) 100))
                 ;; Get character dimensions
                 (char-width (frame-char-width))
                 (char-height (frame-char-height))
                 ;; Calculate desired size in pixels
                 (desired-width-px (* ${toString cfg.frame.width} char-width))
                 (desired-height-px (* ${toString cfg.frame.height} char-height))
                 ;; Use smaller of desired or max
                 (frame-width-px (min desired-width-px max-width-px))
                 (frame-height-px (min desired-height-px max-height-px))
                 ;; Convert back to characters for set-frame-size
                 (frame-cols (/ frame-width-px char-width))
                 (frame-rows (/ frame-height-px char-height))
                 ;; Calculate centered position
                 (left (/ (- screen-width frame-width-px) 2))
                 (top (/ (- screen-height frame-height-px) 2)))
            ;; Apply size and position
            (set-frame-size (selected-frame) frame-cols frame-rows)
            (set-frame-position (selected-frame) left top)))

        ;; Center frame on startup
        (add-hook 'emacs-startup-hook #'decknix-center-frame)
        ''}
        ;; == Windmove: Shift+Arrow directional window navigation ==
        ;; Populates `windmove-mode-map' with `S-<left>', `S-<right>', `S-<up>',
        ;; and `S-<down>' and enables `windmove-mode' globally (including in
        ;; `agent-shell-mode' buffers).  In `org-mode', the minor-mode map is
        ;; suppressed buffer-locally (`org.nix') so Org's own `S-<arrow>'
        ;; bindings take precedence on headings/timestamps/tables while falling
        ;; back to `windmove' via `org-shift*-final-hook'.
        (require 'windmove)
        (windmove-default-keybindings)

        ;; == Which-key: Show available keybindings ==
        (which-key-mode 1)
        (setq which-key-idle-delay 0.3
              which-key-idle-secondary-delay 0.05
              which-key-popup-type 'side-window
              which-key-side-window-location 'bottom
              which-key-side-window-max-height 0.25
              which-key-max-display-columns nil
              which-key-min-display-lines 5
              which-key-separator " → "
              which-key-prefix-prefix "+"
              which-key-show-early-on-C-h t
              which-key-sort-order 'which-key-key-order-alpha)

        ;; Custom prefix descriptions
        (which-key-add-key-based-replacements
          "C-c p" "cape/project"
          "C-c !" "flycheck"
          "C-c Y" "yasnippet"
          "C-x p" "project"
          "C-x r" "register/bookmark"
          "M-g" "goto"
          "M-s" "search")

        ;; == Helpful: Better help buffers ==
        ;; Replace standard help commands with helpful versions
        (global-set-key [remap describe-function] 'helpful-callable)
        (global-set-key [remap describe-variable] 'helpful-variable)
        (global-set-key [remap describe-key] 'helpful-key)
        (global-set-key [remap describe-command] 'helpful-command)
        (global-set-key [remap describe-symbol] 'helpful-symbol)

        ;; Additional helpful bindings
        (global-set-key (kbd "C-h F") 'helpful-function)  ; Actual functions only
        (global-set-key (kbd "C-h C") 'helpful-command)   ; Interactive commands
        (global-set-key (kbd "C-c C-d") 'helpful-at-point)

        ;; Make helpful buffers pop up in a side window
        (setq helpful-switch-buffer-function
              (lambda (buf) (pop-to-buffer buf '(display-buffer-in-side-window))))
      ''
      + optionalString cfg.icons.enable ''

        ;; == All The Icons ==
        ;; Auto-install fonts if not present (first run only)
        (when (and (display-graphic-p)
                   (not (member "all-the-icons" (font-family-list))))
          (all-the-icons-install-fonts t))

        ;; Enable icons in minibuffer completion (Vertico/Marginalia)
        (add-hook 'marginalia-mode-hook #'all-the-icons-completion-marginalia-setup)
        (all-the-icons-completion-mode 1)

        ;; Enable icons in dired
        (add-hook 'dired-mode-hook #'all-the-icons-dired-mode)
      ''
      + optionalString (cfg.macosShortcuts.enable && pkgs.stdenv.isDarwin) ''

        ;; == Standard macOS Keyboard Shortcuts ==
        ;; Makes Emacs more accessible for users coming from other macOS apps
        ;; Command key is mapped to 'super' (s-)

        ;; Editing shortcuts
        (global-set-key (kbd "s-c") 'kill-ring-save)        ; Cmd+C = Copy
        (global-set-key (kbd "s-v") 'yank)                   ; Cmd+V = Paste
        (global-set-key (kbd "s-x") 'kill-region)            ; Cmd+X = Cut
        (global-set-key (kbd "s-z") 'undo-fu-only-undo)      ; Cmd+Z = Undo
        (global-set-key (kbd "s-Z") 'undo-fu-only-redo)      ; Cmd+Shift+Z = Redo
        (global-set-key (kbd "s-a") 'mark-whole-buffer)      ; Cmd+A = Select All
        (global-set-key (kbd "s-s") 'save-buffer)            ; Cmd+S = Save
        (global-set-key (kbd "s-S") 'write-file)             ; Cmd+Shift+S = Save As

        ;; Window/frame management
        (defun decknix-close-window-or-frame ()
          "Close the current window if split exists, otherwise close the frame."
          (interactive)
          (if (> (count-windows) 1)
              (delete-window)
            (delete-frame)))

        (global-set-key (kbd "M-o") 'ace-window)              ; M-o = ace-window (quick switch)
        (global-set-key (kbd "s-t") 'split-window-right)     ; Cmd+T = Split window right
        (global-set-key (kbd "s-T") 'split-window-below)     ; Cmd+Shift+T = Split below
        (global-set-key (kbd "s-w") 'decknix-close-window-or-frame) ; Cmd+W = Close window/frame
        (global-set-key (kbd "s-W") 'delete-frame)           ; Cmd+Shift+W = Close frame (force)
        (global-set-key (kbd "s-q") 'save-buffers-kill-emacs) ; Cmd+Q = Quit
        (global-set-key (kbd "s-n") 'make-frame-command)     ; Cmd+N = New frame

        ;; Search/Find
        (global-set-key (kbd "s-f") 'consult-line)           ; Cmd+F = Find (in buffer)
        (global-set-key (kbd "s-F") 'consult-ripgrep)        ; Cmd+Shift+F = Find in project
        (global-set-key (kbd "s-g") 'consult-line)           ; Cmd+G = Find next (same as find)

        ;; Open/Navigation
        (global-set-key (kbd "s-o") 'find-file)              ; Cmd+O = Open file
        (global-set-key (kbd "s-p") 'project-find-file)      ; Cmd+P = Quick open (project file)
        (global-set-key (kbd "s-b") 'consult-buffer)         ; Cmd+B = Switch buffer
        (global-set-key (kbd "s-,") 'customize)              ; Cmd+, = Preferences

        ;; Font size (zoom)
        (global-set-key (kbd "s-=") 'text-scale-increase)    ; Cmd+= = Zoom in
        (global-set-key (kbd "s--") 'text-scale-decrease)    ; Cmd+- = Zoom out
        (global-set-key (kbd "s-0") 'text-scale-adjust)      ; Cmd+0 = Reset zoom

        ;; == Update menu bar to show macOS shortcuts ==
        ;; == Update menu bar to show both Emacs and macOS shortcuts ==
        ;; Format: "C-x C-s  │   ⌘ S" (Emacs binding │ Apple logo ⌘ Key)

        (defvar decknix-macos-menu-shortcuts
          '((menu-bar-file-menu
             ;; File menu - based on Pages/TextEdit/Xcode conventions
             (new-file . " ⌘ N")           ; Visit New File...
             (open-file . " ⌘ O")          ; Open File...
             (dired . " ⌘ ⇧ O")            ; Open Directory...
             (save-buffer . " ⌘ S")        ; Save
             (write-file . " ⌘ ⇧ S")       ; Save As...
             (revert-buffer . " ⌘ U")      ; Revert Buffer
             (recover-session . " ⌘ ⇧ R")  ; Recover Crashed Session
             (insert-file . " ⌘ ⇧ V")      ; Insert File... (like Paste Special)
             (make-frame . " ⌘ ⇧ N")       ; New Frame (New Window in Xcode)
             (delete-frame . " ⌘ ⇧ W")     ; Delete Frame (Close Window variant)
             (delete-this-frame . " ⌘ ⇧ W") ; Delete Frame alternate key
             (make-tab . " ⌘ T")           ; New Tab (standard macOS)
             (close-tab . " ⌘ W")          ; Close Tab
             (print-buffer . " ⌘ P")       ; Print
             (exit-emacs . " ⌘ Q"))        ; Quit
            (menu-bar-edit-menu
             ;; Edit menu - based on Pages/TextEdit/Xcode conventions
             (undo . " ⌘ Z")               ; Undo
             (redo . " ⌘ ⇧ Z")             ; Redo
             (cut . " ⌘ X")                ; Cut
             (copy . " ⌘ C")               ; Copy
             (paste . " ⌘ V")              ; Paste
             (paste-from-menu . " ⌘ ⌥ ⇧ V") ; Paste Special
             (clear . " ⌫")                ; Delete/Clear
             (select-all . " ⌘ A")         ; Select All
             (search . " ⌘ F")             ; Search submenu / Find
             (replace . " ⌘ ⌥ F")          ; Find and Replace (Xcode style)
             (goto . " ⌘ L")               ; Go to Line (standard IDE)
             (fill . " ⌘ ⌥ Q")             ; Fill/Reflow paragraph
             (spell . " ⌘ ;"))             ; Check Spelling
            (menu-bar-options-menu
             ;; Options menu
             (highlight-paren-mode . " ⌘ ⇧ P")  ; Highlight Matching Parens
             (blink-cursor-mode . " ⌘ ⌥ C")    ; Blink Cursor Mode
             (save-place-mode . " ⌘ ⌥ S"))     ; Save Place Mode
            (menu-bar-buffer-menu
             ;; Buffer menu
             (next-buffer . " ⌘ }")        ; Next Buffer (like Pages next tab)
             (previous-buffer . " ⌘ {")    ; Previous Buffer
             (select-named-buffer . " ⌘ B") ; Select Buffer
             (list-all-buffers . " ⌘ ⌥ B")) ; List Buffers
            (menu-bar-tools-menu
             ;; Tools menu
             (compile . " ⌘ B")            ; Build/Compile (Xcode style)
             (shell . " ⌘ ⌥ T")            ; Terminal/Shell
             (gdb . " ⌘ ⌥ D")              ; Debugger
             (eshell . " ⌘ ⌥ E")           ; Eshell
             (calendar . " ⌘ ⌥ K")         ; Calendar
             (compose-mail . " ⌘ ⌥ M"))    ; Compose Mail
            (menu-bar-showhide-menu
             ;; Show/Hide menu
             (showhide-tool-bar . " ⌘ ⌥ T")   ; Tool Bar
             (showhide-scroll-bar . " ⌘ ⌥ R") ; Scroll Bar
             (showhide-fringe . " ⌘ ⌥ G")))   ; Fringe
          "Alist mapping menu items to their macOS shortcuts.
Based on standard macOS conventions from Pages, TextEdit, and Xcode.")

        (defvar decknix-menu-shortcuts-applied nil
          "Whether macOS shortcuts have been applied to menus.")

        (defun decknix-format-menu-keys (emacs-keys macos-key)
          "Format keyboard shortcut string with Emacs binding and macOS shortcut.
Pads the Emacs binding for better alignment."
          (let* ((emacs-str (or emacs-keys ""))
                 ;; Pad Emacs keys to ~12 chars for alignment
                 (padded-emacs (if (< (length emacs-str) 12)
                                   (concat emacs-str (make-string (- 12 (length emacs-str)) ?\s))
                                 emacs-str)))
            (concat padded-emacs " │ " macos-key)))

        (defun decknix-apply-macos-menu-shortcuts ()
          "Apply macOS shortcuts to menu items by replacing :keys property."
          (unless decknix-menu-shortcuts-applied
            (dolist (menu-spec decknix-macos-menu-shortcuts)
              (when (boundp (car menu-spec))
                (let ((menu (symbol-value (car menu-spec))))
                  (when menu
                    (dolist (item-spec (cdr menu-spec))
                      (let* ((key (car item-spec))
                             (macos-key (cdr item-spec))
                             ;; Use assq instead of lookup-key to get full menu-item form
                             (item (cdr (assq key menu))))
                        ;; Only modify full menu-item forms to preserve original labels
                        (when (and item (consp item) (eq (car item) 'menu-item))
                          (let* ((label (nth 1 item))
                                 (command (nth 2 item))
                                 (binding (where-is-internal command nil t))
                                 (emacs-keys (when binding (key-description binding)))
                                 (new-keys (decknix-format-menu-keys emacs-keys macos-key))
                                 (new-props
                                  (let ((props (nthcdr 3 item))
                                        (result nil))
                                    (while props
                                      (unless (eq (car props) :keys)
                                        (push (car props) result)
                                        (when (cdr props)
                                          (push (cadr props) result)))
                                      (setq props (cddr props)))
                                    (nreverse result))))
                            (define-key menu (vector key)
                              `(menu-item ,label ,command :keys ,new-keys ,@new-props))))))))))
            (setq decknix-menu-shortcuts-applied t)))

        ;; Apply on first menu bar update (ensures menus exist)
        (add-hook 'menu-bar-update-hook #'decknix-apply-macos-menu-shortcuts)
      '';
    };
  };
}


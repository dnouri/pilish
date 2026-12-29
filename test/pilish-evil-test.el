;;; pilish-evil-test.el --- Tests for pilish-evil -*- lexical-binding: t; -*-

;; Copyright (C) 2026 Daniel Nouri

;; Author: Daniel Nouri <daniel.nouri@gmail.com>

;;; Commentary:

;; Tests for the optional Evil integration: initial states, keymap
;; registrations, and the copy-raw-markdown default.  All tests are
;; skipped when Evil is not installed.

;;; Code:

(require 'ert)
(require 'pilish)
(require 'pilish-test-common)
(when (require 'evil nil t)
  (require 'pilish-evil)
  ;; Requiring `pilish-evil' runs `pilish-evil-setup' at load time,
  ;; which installs global mode hooks.  The suite's default-behavior
  ;; tests (for example kill-ring stripping) must observe the
  ;; non-Evil defaults, so undo the copy-raw-markdown hook; every
  ;; test below re-runs `pilish-evil-setup' inside
  ;; `pilish-evil-test--with-evil', which snapshots the hooks.
  (remove-hook 'pilish-chat-mode-hook
               #'pilish-evil--copy-raw-markdown-in-chat))

;; Mark evil-snipe's hook variables special before any test code runs.
;; `add-hook' in `pilish-evil-setup' gives them global values without
;; declaring them special, so under this file's lexical binding the
;; `let' snapshot in `pilish-evil-test--with-evil' would bind them
;; lexically instead — and loading evil-snipe.elc inside that scope
;; then errors with "Defining as dynamic an already lexical var"
;; when its first real `defvar' executes.  `defvar' on already-bound
;; variables only marks them special, so this is safe either way.
(defvar evil-snipe-local-mode-hook nil)
(defvar evil-snipe-override-local-mode-hook nil)

(defmacro pilish-evil-test--with-evil (&rest body)
  "Skip the test when Evil is unavailable, else run BODY.
`pilish-evil-setup' installs global mode hooks (copy-raw-markdown,
snipe disabling); snapshot them so one test cannot pollute the rest
of the suite."
  (declare (indent 0) (debug t))
  `(if (not (featurep 'evil))
       (ert-skip "Evil not installed")
     (let ((pilish-chat-mode-hook pilish-chat-mode-hook)
           (evil-snipe-local-mode-hook evil-snipe-local-mode-hook)
           (evil-snipe-override-local-mode-hook
            evil-snipe-override-local-mode-hook))
       ,@body)))

(ert-deftest pilish-evil-test-initial-states ()
  "Chat buffers start in motion state; input and editor buffers in insert state."
  (pilish-evil-test--with-evil
   (pilish-evil-setup)
   (should (eq (evil-initial-state 'pilish-chat-mode)
               pilish-evil-chat-state))
   (should (eq (evil-initial-state 'pilish-input-mode)
               pilish-evil-input-state))
   (should (eq (evil-initial-state 'pilish-editor-mode)
               pilish-evil-input-state))))

(ert-deftest pilish-evil-test-chat-motion-bindings ()
  "Motion state bindings in the chat buffer."
  (pilish-evil-test--with-evil
   (pilish-evil-setup)
   (let ((map (evil-get-auxiliary-keymap pilish-chat-mode-map
                                         'motion)))
     (should map)
     (should (eq (lookup-key map "n") #'pilish-next-message))
     (should (eq (lookup-key map "p") #'pilish-previous-message))
     (should (eq (lookup-key map "f") #'pilish-fork-at-point))
     (should (eq (lookup-key map "w") #'pilish-copy-file-path))
     (should (eq (lookup-key map "?") #'pilish-menu))
     (should (eq (lookup-key map "q") #'pilish-quit))
     (should (eq (lookup-key map "i") #'pilish-evil-insert-input))
     (should (eq (lookup-key map "a") #'pilish-evil-append-input))
     (should (eq (lookup-key map (kbd "RET")) #'pilish-visit-file))
     (should (eq (lookup-key map (kbd "TAB"))
                 #'pilish-toggle-tool-section))
     (should (eq (lookup-key map [tab])
                 #'pilish-toggle-tool-section)))))

(ert-deftest pilish-evil-test-browse-initial-states ()
  "Browser buffers start in the configured browse state."
  (pilish-evil-test--with-evil
   (pilish-evil-setup)
   (dolist (mode '(pilish-browse-mode
                   pilish-session-browser-mode
                   pilish-tree-browser-mode))
     (should (eq (evil-initial-state mode)
                 pilish-evil-browse-state)))))

(ert-deftest pilish-evil-test-session-browser-motion-bindings ()
  "Motion state reclaims the documented session browser keys."
  (pilish-evil-test--with-evil
   (pilish-evil-setup)
   (let ((map (evil-get-auxiliary-keymap pilish-session-browser-mode-map
                                         'motion)))
     (should map)
     (should (eq (lookup-key map "n") #'magit-section-forward))
     (should (eq (lookup-key map "p") #'magit-section-backward))
     (should (eq (lookup-key map (kbd "TAB"))
                 #'pilish-browse-toggle-fold))
     (should (eq (lookup-key map [tab])
                 #'pilish-browse-toggle-fold))
     (should (eq (lookup-key map (kbd "<backtab>"))
                 #'pilish-browse-fold-all))
     (should (eq (lookup-key map [backtab])
                 #'pilish-browse-fold-all))
     (should (eq (lookup-key map "^")
                 #'pilish-browse-goto-parent-row))
     (should (eq (lookup-key map "s")
                 #'pilish-session-browser-cycle-view))
     (should (eq (lookup-key map "f")
                 #'pilish-session-browser-toggle-named))
     (should (eq (lookup-key map "t")
                 #'pilish-session-browser-toggle-scope))
     (should (eq (lookup-key map "/")
                 #'pilish-session-browser-search))
     (should (eq (lookup-key map "r")
                 #'pilish-session-browser-rename))
     (should (eq (lookup-key map "d")
                 #'pilish-session-browser-delete))
     (should (eq (lookup-key map "?")
                 #'pilish-session-browser-dispatch))
     (should (eq (lookup-key map "h")
                 #'pilish-session-browser-dispatch))
     (should (eq (lookup-key map "g") #'pilish-browse-refresh))
     (should (eq (lookup-key map "q") #'quit-window))
     (should (eq (lookup-key map (kbd "RET"))
                 #'pilish-session-browser-switch)))))

(ert-deftest pilish-evil-test-tree-browser-motion-bindings ()
  "Motion state reclaims the documented tree browser keys."
  (pilish-evil-test--with-evil
   (pilish-evil-setup)
   (let ((map (evil-get-auxiliary-keymap pilish-tree-browser-mode-map
                                         'motion)))
     (should map)
     (should (eq (lookup-key map "n") #'magit-section-forward))
     (should (eq (lookup-key map "p") #'magit-section-backward))
     (should (eq (lookup-key map (kbd "TAB"))
                 #'pilish-browse-toggle-fold))
     (should (eq (lookup-key map [tab])
                 #'pilish-browse-toggle-fold))
     (should (eq (lookup-key map (kbd "<backtab>"))
                 #'pilish-browse-fold-all))
     (should (eq (lookup-key map [backtab])
                 #'pilish-browse-fold-all))
     (should (eq (lookup-key map "^")
                 #'pilish-browse-goto-parent-row))
     (should (eq (lookup-key map "f")
                 #'pilish-tree-browser-cycle-filter))
     (should (eq (lookup-key map "l")
                 #'pilish-tree-browser-set-label))
     (should (eq (lookup-key map "/")
                 #'pilish-tree-browser-search))
     (should (eq (lookup-key map "?")
                 #'pilish-tree-browser-dispatch))
     (should (eq (lookup-key map "h")
                 #'pilish-tree-browser-dispatch))
     (should (eq (lookup-key map "g") #'pilish-browse-refresh))
     (should (eq (lookup-key map "q") #'quit-window))
     (should (eq (lookup-key map (kbd "RET"))
                 #'pilish-tree-browser-navigate)))))

(ert-deftest pilish-evil-test-input-normal-bindings ()
  "Normal state bindings in the input buffer."
  (pilish-evil-test--with-evil
   (pilish-evil-setup)
   (let ((map (evil-get-auxiliary-keymap pilish-input-mode-map
                                         'normal)))
     (should map)
     (should (eq (lookup-key map (kbd "RET")) #'pilish-send))
     (should (eq (lookup-key map "q") #'pilish-evil-close-input))
     (should (eq (lookup-key map "?") #'pilish-menu)))))

(ert-deftest pilish-evil-test-clipboard-yank-insert-only ()
  "Insert C-y attaches an image or copies from above; normal C-y still scrolls."
  (pilish-evil-test--with-evil
   (pilish-evil-setup)
   (save-window-excursion
     (with-temp-buffer
       (switch-to-buffer (current-buffer))
       (pilish-input-mode)
       (evil-local-mode 1)
       (evil-insert-state)
       (insert "Above\n")
       (let ((window-system 'x) (select-enable-clipboard t)
             (interprogram-paste-function #'ignore)
             (targets [image/png])
             (png (pilish-test--prompt-image-base64 'png)))
         (cl-letf (((symbol-function 'gui-get-selection)
                    (lambda (_selection type)
                      (pcase type
                        ('TARGETS targets)
                        ('image/png (base64-decode-string png))))))
           (execute-kbd-macro (kbd "C-y"))
           (should (equal (buffer-string) "Above\n"))
           (should (equal (pilish--prompt-image-data (pilish--get-prompt-image)) png))
           (setq targets [UTF8_STRING image/png])
           (execute-kbd-macro (kbd "C-y"))
           (should (equal (buffer-string) "Above\nA"))
           (should (equal (pilish--prompt-image-data (pilish--get-prompt-image)) png))))
       (evil-normal-state)
       (should (eq (key-binding (kbd "C-y")) #'evil-scroll-line-up))))))

(ert-deftest pilish-evil-test-clipboard-yank-prefix ()
  "An insert-state prefix still tells Evil how many characters to copy."
  (pilish-evil-test--with-evil
   (pilish-evil-setup)
   (with-temp-buffer
     (pilish-input-mode)
     (evil-local-mode 1)
     (evil-insert-state)
     (insert "First\nSecond\n")
     (let ((window-system 'x) (current-prefix-arg 2)
           (this-command (key-binding (kbd "C-y"))))
       (cl-letf (((symbol-function 'gui-get-selection)
                  (lambda (&rest _) (ert-fail "Probed despite prefix"))))
         (call-interactively this-command))
       (should (eq this-command #'evil-copy-from-above))
       (should (equal (buffer-string) "First\nSecond\nSe"))))))

(ert-deftest pilish-evil-test-copy-file-path-first-visible-character ()
  "Motion onto the first displayed link character lets `w' copy its target."
  (pilish-evil-test--with-evil
   (pilish-evil-setup)
   (save-window-excursion
     (with-temp-buffer
       (switch-to-buffer (current-buffer))
       (pilish-chat-mode)
       (evil-local-mode 1)
       (evil-motion-state)
       (pilish--set-chat-session-identity "/tmp/project/")
       (let ((inhibit-read-only t))
         (insert "See [repo](https://example.org) and [notes](/tmp/a.md).\n"
                 "See **[bold](https://example.org/bold)**.\n"
                 "See ![Logo](images/logo.png)."))
       (font-lock-ensure)
       (dolist (case '(("[repo" . "https://example.org")
                       ("[notes" . "/tmp/a.md")
                       ("**[bold" . "https://example.org/bold")
                       ("![Logo" . "/tmp/project/images/logo.png")))
         (goto-char (point-min))
         (search-forward (car case))
         (let ((opening (match-beginning 0)))
           ;; Emacs 29 can leave outer emphasis visible.  Model the hidden
           ;; wrapper explicitly, keeping plain links fontified as-is.
           (when (memq (char-after opening) '(?* ?!))
             (goto-char opening)
             (search-forward "[")
             (with-silent-modifications
               (put-text-property opening (point) 'invisible 'md-ts--markup)))
           (goto-char (1- opening))
           (dolist (motion '("l" "lh"))
             (execute-kbd-macro motion)
             (should (= (point) opening))
             (should (invisible-p (point)))
             (let ((kill-ring nil)
                   (kill-ring-yank-pointer nil))
               (execute-kbd-macro "w")
               (should (equal (car kill-ring) (cdr case)))
               (should (= (point) opening))))))))))

(ert-deftest pilish-evil-test-copy-raw-markdown-default ()
  "Setup copies raw markdown buffer-locally in chat buffers by default."
  (pilish-evil-test--with-evil
   (let ((pilish-chat-mode-hook nil))
     (pilish-evil-setup)
     (should (memq #'pilish-evil--copy-raw-markdown-in-chat
                   pilish-chat-mode-hook)))
   (with-temp-buffer
     (pilish-evil--copy-raw-markdown-in-chat)
     (should (and (local-variable-p 'pilish-copy-raw-markdown)
                  pilish-copy-raw-markdown)))))

(ert-deftest pilish-evil-test-enter-input-state-respects-option ()
  "Focusing the input window enters `pilish-evil-input-state'."
  (pilish-evil-test--with-evil
   (dolist (state '(insert normal emacs))
     (let ((pilish-evil-input-state state))
       (with-temp-buffer
         (evil-local-mode 1)
         (pilish-evil--enter-input-state)
         (should (eq evil-state state)))))))

(ert-deftest pilish-evil-test-snipe-disabled-in-chat ()
  "Setup hooks snipe disablement, which turns snipe off in chat buffers."
  (pilish-evil-test--with-evil
   (pilish-evil-setup)
   (should (memq #'pilish-evil--maybe-disable-snipe
                 (default-value 'evil-snipe-local-mode-hook)))
   (should (memq #'pilish-evil--maybe-disable-snipe
                 (default-value 'evil-snipe-override-local-mode-hook)))))

(ert-deftest pilish-evil-test-snipe-hook-disables-in-chat ()
  "The snipe hook turns snipe off in chat buffers only."
  (pilish-evil-test--with-evil
   (skip-unless (require 'evil-snipe nil t))
   (with-temp-buffer
     (evil-snipe-local-mode 1)
     (evil-snipe-override-local-mode 1)
     (setq major-mode 'pilish-chat-mode)
     (pilish-evil--maybe-disable-snipe)
     (should-not evil-snipe-local-mode)
     (should-not evil-snipe-override-local-mode))
   (with-temp-buffer
     (evil-snipe-local-mode 1)
     (evil-snipe-override-local-mode 1)
     (setq major-mode 'text-mode)
     (pilish-evil--maybe-disable-snipe)
     (should evil-snipe-local-mode)
     (should evil-snipe-override-local-mode))))

(ert-deftest pilish-evil-test-snipe-hook-disables-in-browse-buffers ()
  "The snipe hook turns snipe off in both browser modes."
  (pilish-evil-test--with-evil
   (skip-unless (require 'evil-snipe nil t))
   (dolist (mode '(pilish-session-browser-mode pilish-tree-browser-mode))
     (with-temp-buffer
       (evil-snipe-local-mode 1)
       (evil-snipe-override-local-mode 1)
       (setq major-mode mode)
       (pilish-evil--maybe-disable-snipe)
       (should-not evil-snipe-local-mode)
       (should-not evil-snipe-override-local-mode)))))

(ert-deftest pilish-evil-test-copy-raw-markdown-opt-out ()
  "Setup does not add the chat mode hook when opted out."
  (pilish-evil-test--with-evil
   (let ((pilish-evil-copy-raw-markdown nil)
         (pilish-chat-mode-hook nil))
     (pilish-evil-setup)
     (should-not (memq #'pilish-evil--copy-raw-markdown-in-chat
                       pilish-chat-mode-hook)))))

(ert-deftest pilish-evil-test-snapshot-motion-bindings ()
  "Motion state binds the documented snapshot observer keys."
  (pilish-evil-test--with-evil
   (pilish-evil-setup)
   (let ((map (evil-get-auxiliary-keymap pilish-snapshot-mode-map
                                         'motion)))
     (should map)
     (should (eq (lookup-key map "g") #'pilish-snapshot-refresh))
     (should (eq (lookup-key map "q") #'pilish-snapshot-quit))
     (should (eq (lookup-key map "n") #'pilish-next-message)))))

(ert-deftest pilish-evil-test-browser-yank-preserves-hidden-source ()
  "Evil yanks keep folded rows and literal triangles without gutter paint."
  (pilish-evil-test--with-evil
   (require 'pilish-browse-test)
   (pilish-evil-setup)
   (dolist (mode '(pilish-session-browser-mode pilish-tree-browser-mode))
     (with-temp-buffer
       (pilish-test--browse-disclosure-fixture mode)
       (evil-local-mode 1)
       (evil-motion-state)
       (goto-char (point-min))
       (pilish-browse-toggle-fold)
       (let ((kill-ring nil)
             (kill-ring-yank-pointer nil)
             (source (buffer-substring-no-properties (point-min) (point-max))))
         (evil-yank (point-min) (point-max) 'char)
         (let ((copy (current-kill 0 t)))
           (should (equal copy source))
           (should (string-match-p "Child ▾" copy))
           (should (= (cl-count ?▸ copy) 1))
           (should (= (cl-count ?▾ copy) 1))
           (should-not (text-property-not-all 0 (length copy) 'pilish-disclosure-hit nil copy))))))))

(provide 'pilish-evil-test)
;;; pilish-evil-test.el ends here

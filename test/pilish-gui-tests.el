;;; pilish-gui-tests.el --- GUI integration tests for Pilish -*- lexical-binding: t; -*-

;;; Commentary:
;;
;; ERT tests that require a real Emacs GUI (windows, frames, scrolling).
;; Run with: make test-gui [SELECTOR=pattern]
;;
;; These tests focus on behavior that CANNOT be tested with unit tests:
;; - Real window scrolling during streamed updates in a displayed buffer
;; - Auto-scroll vs scroll-preservation with deterministic fake scenarios
;; - Tool-block overlays and extension UI behavior through the subprocess seam
;;
;; Many behaviors (history, spacing, and linked-buffer teardown) are covered
;; more directly by unit tests.
;;
;; For quick fake-backed debugging with a visible window:
;;   ./test/run-gui-tests.sh pilish-gui-test-scroll-auto-when-at-end

;;; Code:

(require 'ert)
(require 'pilish-answer-test-common)
(require 'pilish-gui-test-utils)
(require 'pilish-test-common)

(defun pilish-gui-test--table-display-strings (beg end)
  "Return ordered table overlay display strings between BEG and END."
  (when-let* ((buf (plist-get pilish-gui-test--session :chat-buffer)))
    (with-current-buffer buf
      (mapcar (lambda (ov) (overlay-get ov 'display))
              (sort (seq-filter
                     (lambda (ov) (overlay-get ov 'pilish-table-display))
                     (overlays-in beg end))
                    (lambda (left right)
                      (< (overlay-start left) (overlay-start right))))))))

(defun pilish-gui-test--thinking-scroll-lines (prefix count)
  "Return COUNT newline-separated lines starting with PREFIX."
  (mapconcat (lambda (n) (format "%s %02d" prefix n))
             (number-sequence 1 count)
             "\n"))

(defun pilish-gui-test--thinking-scroll-messages ()
  "Return canonical history that exercises thinking-display scroll behavior."
  (vector
   (list :role "user"
         :content (vector (list :type "text" :text "Question one"))
         :timestamp 1704067200000)
   (list :role "assistant"
         :content (vector (list :type "text"
                                :text (concat
                                       (pilish-gui-test--thinking-scroll-lines
                                        "Earlier assistant line" 18)
                                       "\n\nShort bridge.")))
         :timestamp 1704067200500)
   (list :role "user"
         :content (vector (list :type "text" :text "Question two"))
         :timestamp 1704067200800)
   (list :role "assistant"
         :content (vector
                   (list :type "text"
                         :text "Prelude line A\nPrelude line B\nPrelude line C")
                   (list :type "thinking"
                         :thinking (concat
                                    (pilish-gui-test--thinking-scroll-lines
                                     "Thinking detail" 30)
                                    "\n\nConclusion thought"))
                   (list :type "text"
                         :text (concat "\n"
                                       (pilish-gui-test--thinking-scroll-lines
                                        "Final answer line" 12))))
         :timestamp 1704067201000)))

(defun pilish-gui-test--thinking-scroll-hidden-stub ()
  "Return the collapsed thinking stub used by the scroll-history fixture."
  (pilish--thinking-hidden-stub
   (pilish--thinking-normalize-text
    (concat
     (pilish-gui-test--thinking-scroll-lines
      "Thinking detail" 30)
     "\n\nConclusion thought"))))

(defun pilish-gui-test--render-thinking-scroll-history (buffer display-mode)
  "Render scroll-regression history into BUFFER using DISPLAY-MODE."
  (with-current-buffer buffer
    (pilish-chat-mode)
    (setq pilish--status 'idle
          pilish--thinking-display display-mode
          pilish--canonical-messages
          (pilish-gui-test--thinking-scroll-messages))
    (pilish--display-session-history pilish--canonical-messages
                                              buffer)
    (font-lock-ensure)
    (redisplay)))

(defun pilish-gui-test--window-visible-screen-lines (window)
  "Return how many screen lines WINDOW currently shows from buffer text."
  (count-screen-lines (window-start window) (window-end window t) nil window))

(defun pilish-gui-test--window-point-row (window)
  "Return WINDOW point's screen-line row within the current viewport."
  (count-screen-lines (window-start window) (window-point window) nil window))

(defun pilish-gui-test--window-current-line (window)
  "Return WINDOW point's current line without text properties."
  (with-selected-window window
    (buffer-substring-no-properties (line-beginning-position)
                                    (line-end-position))))

(defun pilish-gui-test--window-thinking-block-order (window)
  "Return the completed-thinking block order at WINDOW point, or nil."
  (with-selected-window window
    (pilish--thinking-block-at-pos (point))))

(defun pilish-gui-test--window-substantially-filled-p (window)
  "Return non-nil when WINDOW shows nearly a full body of buffer text."
  (>= (pilish-gui-test--window-visible-screen-lines window)
      (- (window-body-height window) 2)))

(defun pilish-gui-test--inspect-block-with-keys (command expected)
  "Use quick help and inspector COMMAND to show EXPECTED, then quit only Help."
  (let ((source (current-buffer))
        (original-message (symbol-function 'message))
        shown help)
    (cl-letf (((symbol-function 'message)
               (lambda (fmt &rest args)
                 (when fmt (setq shown (apply #'format fmt args)))
                 (apply original-message fmt args))))
      (execute-kbd-macro (kbd "C-h .")))
    (should (equal shown expected))
    (execute-kbd-macro (kbd command))
    (setq help (current-buffer))
    (should (derived-mode-p 'help-mode))
    (should (eq help (window-buffer (selected-window))))
    (should buffer-read-only)
    (should (string-prefix-p (concat expected "\n") (buffer-string)))
    (execute-kbd-macro (kbd "q"))
    (should (eq (current-buffer) source))
    help))

;;;; Session Tests

(ert-deftest pilish-gui-test-session-starts ()
  "Test that a fake-backed pi session starts with proper layout."
  (pilish-gui-test-with-fresh-session
    (:backend fake :fake-scenario "prompt-lifecycle")
    (should (pilish-gui-test-session-active-p))
    (should (pilish-gui-test-chat-window))
    (should (pilish-gui-test-input-window))
    (should (pilish-gui-test-verify-layout))))

(ert-deftest pilish-gui-test-session-browser-focuses-live-session ()
  (pilish-gui-test-with-fresh-session
    (:backend fake :fake-scenario "prompt-lifecycle")
    (let* ((source-chat (plist-get pilish-gui-test--session :chat-buffer))
           (source-input (plist-get pilish-gui-test--session :input-buffer))
           (source-proc (plist-get pilish-gui-test--session :process))
           (dir (plist-get pilish-gui-test--session :directory))
           (backend (plist-get pilish-gui-test--session :backend))
           (pilish-executable (plist-get backend :executable))
           (pilish-extra-args (plist-get backend :extra-args))
           (default-directory dir)
           (pilish-quit-without-confirmation t)
           target-chat target-input target-proc browser)
      (should (pilish-test-wait-until
               (lambda ()
                 (with-current-buffer source-chat
                   (plist-get pilish--state :session-file)))
               pilish-test-gui-timeout pilish-test-poll-interval source-proc))
      (let ((source-file (with-current-buffer source-chat
                           (plist-get pilish--state :session-file))))
        (unwind-protect
            (let ((target-file
                   (expand-file-name "already-live-target.jsonl"
                                     (file-name-directory source-file))))
              (with-temp-file target-file
                (dolist (record
                         `((:type "session" :version 3 :id "already-live-target"
                            :timestamp "2026-03-01T10:00:00.000Z" :cwd ,dir)
                           (:type "message" :id "target-message" :parentId :null
                            :timestamp "2026-03-01T10:00:01.000Z"
                            :message (:role "user"
                                      :content "Target session is already live"))
                           (:type "session_info" :id "target-name"
                            :parentId "target-message"
                            :timestamp "2026-03-01T10:00:02.000Z"
                            :name "Already running target")))
                  (insert (json-encode record) "\n")))
              (pilish "browser-live-target")
              (setq target-chat (pilish--find-session dir "browser-live-target"))
              (should (buffer-live-p target-chat))
              (setq target-input
                    (buffer-local-value 'pilish--input-buffer target-chat))
              (should (pilish-test-wait-until
                       (lambda ()
                         (process-live-p
                          (buffer-local-value 'pilish--process target-chat)))
                       pilish-test-gui-timeout pilish-test-poll-interval))
              (setq target-proc
                    (buffer-local-value 'pilish--process target-chat))
              (with-current-buffer target-chat
                (pilish--resume-selected-session
                 target-proc target-chat target-file))
              (should (pilish-test-wait-until
                       (lambda ()
                         (with-current-buffer target-chat
                           (and (not (pilish--session-transition-active-p))
                                (equal (plist-get pilish--state :session-file)
                                       target-file)
                                (string-match-p "Target session is already live"
                                                (buffer-string)))))
                       pilish-test-gui-timeout pilish-test-poll-interval
                       target-proc))
              (pilish--show-session-buffers source-chat source-input)
              (select-window (get-buffer-window source-input))
              (execute-kbd-macro (kbd "C-c C-r"))
              (setq browser (current-buffer))
              (should (derived-mode-p 'pilish-session-browser-mode))
              (should (pilish-test-wait-until
                       (lambda ()
                         (with-current-buffer browser
                           (and (not pilish--session-browser-loading)
                                (progn
                                  (goto-char (point-min))
                                  (search-forward "Already running target" nil t)))))
                       pilish-test-gui-timeout pilish-test-poll-interval
                       source-proc))
              (with-current-buffer browser
                (beginning-of-line)
                (should (equal (pilish--session-browser-path-at-point)
                               target-file)))
              (should (eq (pilish--browse-live-session-chat-buffer target-file)
                          target-chat))
              (let ((original-rpc (symbol-function 'pilish--rpc-async))
                    source-commands target-commands)
                (cl-letf (((symbol-function 'pilish--rpc-async)
                           (lambda (proc command &rest args)
                             (cond
                              ((eq proc source-proc)
                               (push command source-commands))
                              ((eq proc target-proc)
                               (push command target-commands)))
                             (apply original-rpc proc command args))))
                  (execute-kbd-macro (kbd "RET"))
                  (let ((source-switch
                         (seq-find
                          (lambda (command)
                            (equal (plist-get command :type) "switch_session"))
                          source-commands)))
                    (when source-switch
                      (should
                       (pilish-test-wait-until
                        (lambda ()
                          (with-current-buffer source-chat
                            (not (pilish--session-transition-active-p))))
                        pilish-test-gui-timeout pilish-test-poll-interval
                        source-proc)))
                    (pilish-gui-test--large-evidence
                     "browser-live-target"
                     (list :source-commands (reverse source-commands)
                           :target-commands (reverse target-commands)
                           :selected-buffer (buffer-name (current-buffer))
                           :source-file-before source-file
                           :source-file-after
                           (with-current-buffer source-chat
                             (plist-get pilish--state :session-file))
                           :source-process-preserved
                           (eq (buffer-local-value 'pilish--process source-chat)
                               source-proc)
                           :target-process-preserved
                           (eq (buffer-local-value 'pilish--process target-chat)
                               target-proc)))
                    (should-not source-switch))
                  (should-not
                   (seq-find
                    (lambda (command)
                      (equal (plist-get command :type) "switch_session"))
                    target-commands))
                  (should (eq (current-buffer) target-input))
                  (should (eq (window-buffer (selected-window)) target-input))
                  (should (get-buffer-window target-chat))
                  (should (eq (buffer-local-value 'pilish--process source-chat)
                              source-proc))
                  (should (eq (buffer-local-value 'pilish--process target-chat)
                              target-proc))
                  (should (process-live-p source-proc))
                  (should (process-live-p target-proc))
                  (should (equal
                           (with-current-buffer source-chat
                             (plist-get pilish--state :session-file))
                           source-file)))))
          (pilish-test--kill-live-buffers browser target-input target-chat))))))

(ert-deftest pilish-gui-test-seed-history-from-opened-session ()
  "Open and reload saved prompts, restore a draft, and resend a recalled prompt.
A reload while browsing history keeps the draft that `M-n' restores."
  (let ((pilish-gui-test--large-trace nil)
        (file (make-temp-file "pilish-gui-seed-history-" nil ".jsonl")))
    (unwind-protect
        (pilish-gui-test-with-fresh-session
         (:backend fake :fake-scenario "prompt-lifecycle")
         (let* ((chat (plist-get pilish-gui-test--session :chat-buffer))
                (input (plist-get pilish-gui-test--session :input-buffer))
                (dir (plist-get pilish-gui-test--session :directory))
                (backend (plist-get pilish-gui-test--session :backend))
                (pilish-executable (plist-get backend :executable))
                (pilish-extra-args (plist-get backend :extra-args))
                (first "Inspect the launch configuration")
                (latest "Explain the shutdown path")
                (draft "Compare both paths without editing files"))
           (with-temp-file file
             (dolist (record
                      `((:type "session" :version 3 :id "seed-history"
                         :timestamp "2026-02-03T04:05:00.000Z" :cwd ,dir)
                        (:type "message" :id "first" :parentId :null
                         :timestamp "2026-02-03T04:05:01.000Z"
                         :message (:role "user" :content ,first))
                        (:type "message" :id "latest" :parentId "first"
                         :timestamp "2026-02-03T04:05:02.000Z"
                         :message (:role "user"
                                   :content [(:type "text" :text ,latest)]))))
               (insert (json-encode record) "\n")))
           (let ((bytes (with-temp-buffer
                          (insert-file-contents-literally file)
                          (buffer-string))))
             (should (pilish-test-wait-until
                      (lambda ()
                        (with-current-buffer chat
                          (not (pilish--session-busy-p)))) 8 0.01))
             (select-window (get-buffer-window input))
             (should-not (buffer-local-value 'pilish--input-ring input))
             (pilish--history-add "Local-only prompt")
             (execute-kbd-macro
              (vconcat (kbd "M-x pilish-open-session-file RET") file (kbd "RET")))
             (should (pilish-test-wait-until
                      (lambda ()
                        (with-current-buffer chat
                          (and (not (pilish--session-transition-active-p))
                               (equal (plist-get pilish--state :session-file) file)
                               (string-match-p latest (buffer-string))))) 8 0.01))
             (select-window (get-buffer-window input))
             (insert draft)
             (goto-char 7)
             (dotimes (_ 2)
               (let ((old-proc (buffer-local-value 'pilish--process chat)))
                 (execute-kbd-macro (kbd "M-x pilish-reload RET"))
                 (push '(reload "M-x pilish-reload RET")
                       pilish-gui-test--large-trace)
                 (should (pilish-test-wait-until
                          (lambda ()
                            (with-current-buffer chat
                              (and (not (eq pilish--process old-proc))
                                   (process-live-p pilish--process)
                                   (not (pilish--session-transition-active-p))
                                   (string-match-p latest (buffer-string)))))
                          8 0.01)))
               (select-window (get-buffer-window input))
               (should (equal (buffer-string) draft))
               (should (= (point) 7))
               (should (equal (ring-elements pilish--input-ring)
                              (list latest first "Local-only prompt"))))
             (pilish-gui-test--large-evidence
              "seed-history-reloaded"
              (list :input (buffer-string) :point (point)
                    :history (ring-elements pilish--input-ring)
                    :commands (reverse pilish-gui-test--large-trace)))
             (pilish-gui-test--large-command (kbd "M-p") 'pilish-previous-input)
             (should (equal (buffer-string) latest))
             (pilish-gui-test--large-evidence
              "seed-history-recalled"
              (list :input (buffer-string)
                    :history (ring-elements pilish--input-ring)
                    :commands (reverse pilish-gui-test--large-trace)))
             (pilish-gui-test--large-command (kbd "M-p") 'pilish-previous-input)
             (should (equal (buffer-string) first))
             (let ((old-proc (buffer-local-value 'pilish--process chat)))
               (execute-kbd-macro (kbd "M-x pilish-reload RET"))
               (push '(reload "M-x pilish-reload RET")
                     pilish-gui-test--large-trace)
               (should (pilish-test-wait-until
                        (lambda ()
                          (with-current-buffer chat
                            (and (not (eq pilish--process old-proc))
                                 (process-live-p pilish--process)
                                 (not (pilish--session-transition-active-p))
                                 (string-match-p latest (buffer-string)))))
                        8 0.01)))
             (select-window (get-buffer-window input))
             (should (equal (buffer-string) first))
             (should (equal pilish--input-saved draft))
             (pilish-gui-test--large-evidence
              "seed-history-browsing-reloaded"
              (list :input (buffer-string) :saved-draft pilish--input-saved
                    :ring-index pilish--input-ring-index
                    :history (ring-elements pilish--input-ring)
                    :commands (reverse pilish-gui-test--large-trace)))
             (pilish-gui-test--large-command (kbd "M-n") 'pilish-next-input)
             (should (equal (buffer-string) latest))
             (pilish-gui-test--large-command (kbd "M-n") 'pilish-next-input)
             (should (equal (buffer-string) draft))
             (should-not pilish--input-ring-index)
             (pilish-gui-test--large-evidence
              "seed-history-draft"
              (list :input (buffer-string)
                    :commands (reverse pilish-gui-test--large-trace)))
             (should (equal bytes (with-temp-buffer
                                    (insert-file-contents-literally file)
                                    (buffer-string))))
             (pilish-gui-test--large-command (kbd "M-p") 'pilish-previous-input)
             (should (equal (buffer-string) latest))
             (pilish-gui-test--large-command (kbd "C-c C-c") 'pilish-send)
             (should (pilish-test-wait-until
                      (lambda ()
                        (and (pilish-gui-test-chat-contains
                              (concat "Fake reply for: " latest))
                             (pilish-gui-test-idle-p))) 8 0.01))
             (should (string-empty-p (buffer-string)))
             (pilish-gui-test--large-evidence
              "seed-history-resent"
              (list :input (buffer-string) :prompt latest
                    :commands (reverse pilish-gui-test--large-trace))))))
      (delete-file file))))

(ert-deftest pilish-gui-test-session-identity-observes-new-and-resume ()
  "Observers follow new-session, resume and buffer rename across path spellings.
The fake's session directory is reached through a symlink, as macOS's
$TMPDIR is, and the fake reports resolved saved-file spellings after every
switch, so a reload without a change must not notify."
  (let* ((real (file-name-as-directory
                (file-truename (make-temp-file "pilish-identity-" t))))
         (link (concat (directory-file-name real) "-link"))
         (dir (file-name-as-directory (expand-file-name "project" real)))
         (store (file-name-as-directory (expand-file-name "store" link)))
         (pilish-test--fake-pi-session-dir store)
         (seen nil)
         (pilish-session-identity-functions
          (list (lambda (_chat &rest identity) (push identity seen)))))
    (make-directory dir)
    (make-directory (expand-file-name "store" real))
    (make-symbolic-link (directory-file-name real) link)
    (setq pilish-gui-test--failure-snapshot nil)
    (pilish-gui-test-end-session)
    (unwind-protect
        (progn
          (pilish-gui-test-start-session
           dir '(:backend fake :fake-scenario "prompt-lifecycle"))
          (let* ((chat (plist-get pilish-gui-test--session :chat-buffer))
                 (process (plist-get pilish-gui-test--session :process))
                 (backend (plist-get pilish-gui-test--session :backend))
                 (pilish-executable (plist-get backend :executable))
                 (pilish-extra-args (plist-get backend :extra-args))
                 (initial-file (with-current-buffer chat
                                 (plist-get pilish--state :session-file)))
                 (reload
                  (lambda ()
                    (let ((old (buffer-local-value 'pilish--process chat)))
                      (with-current-buffer chat
                        (call-interactively #'pilish-reload))
                      (should (pilish-test-wait-until
                               (lambda ()
                                 (with-current-buffer chat
                                   (and (not (eq pilish--process old))
                                        (process-live-p pilish--process)
                                        (not (pilish--session-transition-active-p))
                                        (not pilish--session-identity-state-pending))))
                               8 0.01))))))
            (should (string-prefix-p store initial-file))
            (should (equal seen (list (list initial-file dir (buffer-name chat)))))
            (pilish-gui-test-send "Observe this session identity")
            (select-window (pilish-gui-test-chat-window))
            (pilish-gui-test--large-command (kbd "C-c C-n") 'pilish-new-session)
            (should (pilish-test-wait-until
                     (lambda () (= (length seen) 2)) 5 0.01 process))
            (should-not (file-equal-p (caar seen) initial-file))
            (should (equal (cdar seen) (cdadr seen)))
            ;; Reload switches to the resolved spelling of the same saved file.
            (funcall reload)
            (should (= (length seen) 2))
            (should-not (equal (with-current-buffer chat
                                 (plist-get pilish--state :session-file))
                               (caar seen)))
            (pilish-gui-test--large-evidence "identity-after-new" (reverse seen))
            ;; Opening the original saved file uses the same session buffer pair.
            (should (eq (pilish-open-session-file initial-file) chat))
            (should (pilish-test-wait-until
                     (lambda () (= (length seen) 3)) 5 0.01))
            (should (file-equal-p (caar seen) initial-file))
            (with-current-buffer chat
              (rename-buffer " *identity-observer-renamed*" t))
            ;; Reload's state refresh observes the ordinary Emacs buffer rename.
            (funcall reload)
            (should (= (length seen) 4))
            (should (file-equal-p (caar seen) initial-file))
            (should (equal (nth 2 (car seen)) " *identity-observer-renamed*"))
            (pilish-gui-test--large-evidence "identity-after-resume-and-rename"
                                             (reverse seen))))
      (pilish-gui-test--capture-failure-snapshot)
      (pilish-gui-test-end-session)
      (delete-file link)
      (delete-directory real t))))

(ert-deftest pilish-gui-test-symlinked-directory-reuses-session-pair ()
  "A session started through a symlinked directory keeps one buffer pair.
Pi records the resolved cwd in the saved file, so opening that file and
running `pilish' from the resolved directory reach the session through
another spelling of its directory."
  (let* ((real (file-name-as-directory
                (file-truename (make-temp-file "pilish-alias-project-" t))))
         (link (file-name-as-directory
                (concat (directory-file-name real) "-link")))
         (source (find-file-noselect (expand-file-name "notes.txt" real))))
    (make-symbolic-link (directory-file-name real) (directory-file-name link))
    (setq pilish-gui-test--failure-snapshot nil)
    (pilish-gui-test-end-session)
    (unwind-protect
        (progn
          (pilish-gui-test-start-session
           link '(:backend fake :fake-scenario "prompt-lifecycle"))
          (let* ((chat (plist-get pilish-gui-test--session :chat-buffer))
                 (input (plist-get pilish-gui-test--session :input-buffer))
                 (process (plist-get pilish-gui-test--session :process))
                 (backend (plist-get pilish-gui-test--session :backend))
                 (pilish-executable (plist-get backend :executable))
                 (pilish-extra-args (plist-get backend :extra-args))
                 (file (with-current-buffer chat
                         (plist-get pilish--state :session-file)))
                 (pairs (lambda ()
                          (seq-filter
                           (lambda (buffer)
                             (with-current-buffer buffer
                               (and (derived-mode-p 'pilish-chat-mode
                                                    'pilish-input-mode)
                                    (file-equal-p default-directory real))))
                           (buffer-list)))))
            (pilish-gui-test-send "Remember this aliased session")
            ;; Precondition: Pi saved the resolved spelling, not the link.
            (should (equal (file-name-as-directory
                            (pilish--session-file-cwd-or-error file))
                           real))
            (should (eq (pilish-open-session-file file) chat))
            (should (pilish-test-wait-until
                     (lambda ()
                       (with-current-buffer chat
                         (not (pilish--session-transition-active-p))))
                     8 0.01 process))
            (with-current-buffer source
              (cl-letf (((symbol-function 'project-current)
                         (lambda (&rest _) nil)))
                (call-interactively #'pilish)))
            (should (eq (window-buffer (pilish-gui-test-chat-window)) chat))
            (should (eq (buffer-local-value 'pilish--process chat) process))
            (should (equal (buffer-name chat) (pilish--buffer-name :chat link)))
            (should (equal (buffer-name input) (pilish--buffer-name :input link)))
            (should (equal (sort (mapcar #'buffer-name (funcall pairs)) #'string<)
                           (sort (list (buffer-name chat) (buffer-name input))
                                 #'string<)))
            (pilish-gui-test--large-evidence
             "alias-directory-one-pair"
             (list :link link :real real :saved-cwd real
                   :pair (mapcar #'buffer-name (funcall pairs))))))
      (pilish-gui-test--capture-failure-snapshot)
      (pilish-gui-test-end-session)
      (when (buffer-live-p source)
        (with-current-buffer source (set-buffer-modified-p nil))
        (kill-buffer source))
      (ignore-errors (delete-file (directory-file-name link)))
      (delete-directory real t))))

(ert-deftest pilish-gui-test-input-isearch-does-not-recall-history ()
  "C-r searches the draft without replacing it with a history entry."
  (let ((pilish-gui-test--large-trace nil))
    (pilish-gui-test-with-fresh-session
     (:backend fake :fake-scenario "prompt-lifecycle")
     (let ((input (plist-get pilish-gui-test--session :input-buffer))
           (draft "Keep this draft: the needle remains here."))
       (select-window (get-buffer-window input))
       (pilish--history-add "Recalled prompt from history")
       (insert draft)
       (goto-char (point-max))
       (push '(local-search "C-r needle RET") pilish-gui-test--large-trace)
       (execute-kbd-macro (vconcat (kbd "C-r") "needle" (kbd "RET")))
       (should (equal (buffer-string) draft))
       (should (looking-at-p "needle"))
       (pilish-gui-test--large-evidence
        "input-isearch-in-draft"
        (list :input (buffer-string) :point (point)
              :history-active pilish--history-isearch-active
              :commands (reverse pilish-gui-test--large-trace)))
       (goto-char (point-max))
       (push '(history-only-query "C-r Recalled RET")
             pilish-gui-test--large-trace)
       ;; Native failing isearch rings the bell, which `execute-kbd-macro'
       ;; reports as a user error.  Accept the failed search afterwards.
       (condition-case nil
           (execute-kbd-macro (vconcat (kbd "C-r") "Recalled" (kbd "RET")))
         (user-error nil))
       (when isearch-mode
         (execute-kbd-macro (kbd "RET")))
       (pilish-gui-test--large-evidence
        "input-isearch-history-only-query"
        (list :input (buffer-string) :expected-draft draft
              :history-active pilish--history-isearch-active
              :commands (reverse pilish-gui-test--large-trace)))
       (should (equal (buffer-string) draft))
       (should-not pilish--history-isearch-active)))))

(ert-deftest pilish-gui-test-history-isearch-restores-draft-with-next-input ()
  "Explicit history recall keeps the unsent draft recoverable with M-n."
  (let ((pilish-gui-test--large-trace nil))
    (pilish-gui-test-with-fresh-session
     (:backend fake :fake-scenario "prompt-lifecycle")
     (let ((input (plist-get pilish-gui-test--session :input-buffer))
           (draft "An unsent draft that must survive history recall."))
       (select-window (get-buffer-window input))
       (pilish--history-add "Recalled prompt from history")
       (insert draft)
       (goto-char (point-max))
       (push '(history-search "M-r Recalled RET")
             pilish-gui-test--large-trace)
       (execute-kbd-macro
        (vconcat (kbd "M-r") "Recalled" (kbd "RET")))
       (should (equal (buffer-string) "Recalled prompt from history"))
       (should (= pilish--input-ring-index 0))
       (should (equal pilish--input-saved draft))
       (pilish-gui-test--large-evidence
        "history-isearch-recalled"
        (list :input (buffer-string) :saved-draft pilish--input-saved
              :ring-index pilish--input-ring-index
              :commands (reverse pilish-gui-test--large-trace)))
       (push '(restore-draft "M-n") pilish-gui-test--large-trace)
       (execute-kbd-macro (kbd "M-n"))
       (should (equal (buffer-string) draft))
       (should-not pilish--input-ring-index)
       (pilish-gui-test--large-evidence
        "history-isearch-draft-restored"
        (list :input (buffer-string) :ring-index pilish--input-ring-index
              :commands (reverse pilish-gui-test--large-trace)))))))

(ert-deftest pilish-gui-test-session-switch-ignores-delayed-state ()
  "Native New Session survives delayed startup and thinking-state responses."
  (let ((dispatch (symbol-function 'pilish--dispatch-response))
        (hold-next t)
        held)
    ;; Keep the real fake subprocess and request correlation; control only
    ;; delivery of one get_state reply across each native New Session action.
    (cl-letf (((symbol-function 'pilish--dispatch-response)
               (lambda (proc response)
                 (if (and hold-next
                          (equal (plist-get response :command) "get_state"))
                     (setq held (cons proc response) hold-next nil)
                   (funcall dispatch proc response)))))
      (pilish-gui-test-with-fresh-session
        (:backend fake :fake-scenario "prompt-lifecycle")
        (let* ((chat (plist-get pilish-gui-test--session :chat-buffer))
               (input (plist-get pilish-gui-test--session :input-buffer))
               (proc (plist-get pilish-gui-test--session :process)))
          (dolist (kind '(startup thinking))
            (when (eq kind 'thinking)
              (setq held nil hold-next t)
              (pilish--refresh-thinking-level-state proc chat))
            (should (pilish-test-wait-until
                     (lambda () held) pilish-test-gui-timeout
                     pilish-test-poll-interval proc))
            (let ((old-file (plist-get (plist-get (cdr held) :data) :sessionFile)))
              (should (stringp old-file))
              (select-window (get-buffer-window chat))
              (pilish-gui-test--large-command (kbd "C-c C-n") 'pilish-new-session)
              (should
               (pilish-test-wait-until
                (lambda ()
                  (with-current-buffer chat
                    (and (not (pilish--session-transition-active-p))
                         (stringp (plist-get pilish--state :session-file))
                         (not (equal old-file
                                     (plist-get pilish--state :session-file))))))
                pilish-test-gui-timeout pilish-test-poll-interval proc))
              (let ((new-state (copy-tree (buffer-local-value 'pilish--state chat))))
                (funcall dispatch (car held) (cdr held))
                (should (equal new-state (buffer-local-value 'pilish--state chat)))
                (pilish-gui-test--large-evidence
                 (format "delayed-%s-state" kind)
                 (list :old-file old-file :new-state new-state
                       :generation (buffer-local-value
                                    'pilish--session-transition-generation chat))))))
          (pilish-gui-test-send "The switched session stays current")
          (should (pilish-gui-test-chat-contains
                   "Fake reply for: The switched session stays current"))
          (with-current-buffer input
            (insert "Unsent draft remains here"))
          (pilish-gui-test--large-evidence
           "switched-session-current"
           (list :state (buffer-local-value 'pilish--state chat)
                 :draft (with-current-buffer input (buffer-string)))))))))

(ert-deftest pilish-gui-test-background-session-start-and-resume ()
  "Background sessions start and resume without touching the layout.
Neither start sends a prompt; the resumed session shows the saved
conversation once it is displayed."
  (pilish-gui-test-with-fresh-session
    (:backend fake :fake-scenario "prompt-lifecycle")
    (pilish-gui-test-send "Remember the background check")
    (let* ((visible (plist-get pilish-gui-test--session :chat-buffer))
           (backend (plist-get pilish-gui-test--session :backend))
           (dir (plist-get pilish-gui-test--session :directory))
           (file (plist-get (buffer-local-value 'pilish--state visible)
                            :session-file))
           (pilish-executable (plist-get backend :executable))
           (pilish-extra-args (plist-get backend :extra-args))
           (sent nil)
           (record (lambda (proc command &rest _)
                     (unless (eq proc (buffer-local-value
                                       'pilish--process visible))
                       (push (plist-get command :type) sent))))
           (selected (selected-window))
           (config (current-window-configuration))
           fresh resumed)
      (should (file-exists-p file))
      (advice-add 'pilish--rpc-async :before record)
      (unwind-protect
          (progn
            (setq fresh (pilish-start-session dir "background")
                  resumed (pilish-start-session nil "resumed"
                                                :session-file file))
            (should (pilish-test-wait-until
                     (lambda ()
                       (and (plist-get (buffer-local-value 'pilish--state fresh)
                                       :session-file)
                            (not (with-current-buffer resumed
                                   (pilish--session-transition-active-p)))
                            (with-current-buffer resumed
                              (string-match-p "Remember the background check"
                                              (buffer-string)))))
                     pilish-test-gui-timeout pilish-test-poll-interval))
            (redisplay t)
            (should (eq selected (selected-window)))
            (should (compare-window-configurations
                     config (current-window-configuration)))
            (should-not (get-buffer-window fresh t))
            (should-not (get-buffer-window resumed t))
            (should (equal (plist-get (buffer-local-value 'pilish--state resumed)
                                      :session-file)
                           file))
            (should-not (with-current-buffer fresh
                          (string-match-p "Remember the background check"
                                          (buffer-string))))
            (should-not (seq-intersection sent '("prompt" "steer" "follow_up")))
            (should (member "switch_session" sent))
            (pilish-gui-test--large-evidence
             "background-layout-unchanged"
             (list :sent (reverse sent)
                   :windows (mapcar (lambda (window)
                                      (buffer-name (window-buffer window)))
                                    (window-list))
                   :background (list (buffer-name fresh) (buffer-name resumed))))
            ;; Showing it needs no `default-directory' in its project.
            (delete-other-windows)
            (let ((default-directory temporary-file-directory))
              (pilish-show-session resumed))
            (should (get-buffer-window resumed))
            (with-selected-window (get-buffer-window resumed)
              (goto-char (point-min))
              (should (search-forward "Remember the background check" nil t))
              (recenter 2))
            (redisplay t)
            (pilish-gui-test--large-evidence
             "background-resumed-shown"
             (list :windows (mapcar (lambda (window)
                                      (buffer-name (window-buffer window)))
                                    (window-list)))))
        (advice-remove 'pilish--rpc-async record)
        (let ((pilish-quit-without-confirmation t))
          (dolist (chat (list fresh resumed))
            (when (buffer-live-p chat)
              (kill-buffer (buffer-local-value 'pilish--input-buffer chat))
              (kill-buffer chat))))))))

(defun pilish-gui-test--window-header-p (window)
  "Return non-nil when WINDOW displays a header line.
A window shows a header line exactly when its total height exceeds
its body height by more than the mode line."
  (> (- (window-total-height window) (window-body-height window)) 1))

(ert-deftest pilish-gui-test-session-header-line-lives-in-chat-window ()
  "The session header line renders above the chat, not the input.
Setting `pilish-header-line-location' to `input' moves the header
line between the live windows."
  (pilish-gui-test-with-fresh-session
    (:backend fake :fake-scenario "prompt-lifecycle")
    (let* ((chat (plist-get pilish-gui-test--session :chat-buffer))
           (input (plist-get pilish-gui-test--session :input-buffer))
           (chat-win (pilish-gui-test-chat-window))
           (input-win (pilish-gui-test-input-window)))
      (should (pilish-gui-test-session-active-p))
      ;; Default: the chat window owns and paints the header line.
      (should (equal '(:eval (pilish--header-line-string))
                     (buffer-local-value 'header-line-format chat)))
      (should-not (buffer-local-value 'header-line-format input))
      (should (pilish-gui-test--window-header-p chat-win))
      (should-not (pilish-gui-test--window-header-p input-win))
      (let ((text (with-selected-window chat-win
                    (format-mode-line header-line-format))))
        (should (string-match-p "Fake Model" text))
        (should (string-match-p "idle" text)))
      (pilish-gui-test--large-evidence
       "header-in-chat"
       (list :chat-header (with-selected-window chat-win
                            (format-mode-line header-line-format))
             :chat-has-header (pilish-gui-test--window-header-p chat-win)
             :input-has-header (pilish-gui-test--window-header-p input-win)))
      ;; Moving the option relocates the header line in live windows.
      (customize-set-variable 'pilish-header-line-location 'input)
      (redisplay t)
      (should-not (buffer-local-value 'header-line-format chat))
      (should (equal '(:eval (pilish--header-line-string))
                     (buffer-local-value 'header-line-format input)))
      (should-not (pilish-gui-test--window-header-p chat-win))
      (should (pilish-gui-test--window-header-p input-win))
      (let ((text (with-selected-window input-win
                    (format-mode-line header-line-format))))
        (should (string-match-p "Fake Model" text))
        (should (string-match-p "idle" text)))
      (pilish-gui-test--large-evidence
       "header-in-input"
       (list :input-header (with-selected-window input-win
                             (format-mode-line header-line-format))
             :chat-has-header (pilish-gui-test--window-header-p chat-win)
             :input-has-header (pilish-gui-test--window-header-p input-win)))
      ;; `none' removes the header line from both live windows.
      (customize-set-variable 'pilish-header-line-location 'none)
      (redisplay t)
      (should-not (buffer-local-value 'header-line-format chat))
      (should-not (buffer-local-value 'header-line-format input))
      (should-not (pilish-gui-test--window-header-p chat-win))
      (should-not (pilish-gui-test--window-header-p input-win))
      ;; Leave the global option at its default for later tests.
      (customize-set-variable 'pilish-header-line-location 'chat))))

(ert-deftest pilish-gui-test-reply-details-keyboard-help-and-safe-quit ()
  "Production keys select Help, reuse its window, and leave a live draft alone."
  (pilish-gui-test-with-fresh-session
    (:backend fake :fake-scenario "prompt-lifecycle")
    (pilish-gui-test-send "reply details keyboard")
    (let* ((chat (plist-get pilish-gui-test--session :chat-buffer))
           (input (plist-get pilish-gui-test--session :input-buffer))
           (process (plist-get pilish-gui-test--session :process))
           (file (with-current-buffer chat (plist-get pilish--state :session-file)))
           (bytes (with-temp-buffer
                    (insert-file-contents-literally file) (buffer-string)))
           (draft "An unsent draft stays here.\nAnd on this line.")
           (help-window-select nil)
           help reused-window)
      (unwind-protect
          (progn
            (when (get-buffer "*Help*") (kill-buffer "*Help*"))
            (with-current-buffer input (erase-buffer) (insert draft))
            (select-window (pilish-gui-test-chat-window))
            (goto-char (point-min))
            (search-forward "Fake reply for: reply details keyboard")
            (backward-char)
            (let ((original-message (symbol-function 'message)) shown)
              (cl-letf (((symbol-function 'message)
                         (lambda (fmt &rest args)
                           (when fmt (setq shown (apply #'format fmt args)))
                           (apply original-message fmt args))))
                (execute-kbd-macro (kbd "C-h .")))
              (should (string-prefix-p "Reply · " shown))
              (should (string-match-p "ollama / qwen3:1.7b" shown))
              (should (string-match-p "Message tokens: input 0 · output 0" shown))
              (should-not (string-match-p "Stream:" shown)))
            (dolist (reuse '(nil t))
              (when reuse
                (setq reused-window
                      (display-buffer
                       help '((display-buffer-reuse-window display-buffer-pop-up-window)
                              (inhibit-same-window . t))))
                (should (window-live-p reused-window))
                (should (eq (window-buffer reused-window) help))
                (should (eq (current-buffer) chat))
                (should (eq (window-buffer (selected-window)) chat)))
              (execute-kbd-macro (kbd "C-c C-p d"))
              (should (derived-mode-p 'help-mode))
              (should (eq (current-buffer) (window-buffer (selected-window))))
              (setq help (current-buffer))
              (when reused-window (should (eq (selected-window) reused-window)))
              (should buffer-read-only)
              (should (string-prefix-p "Reply · " (buffer-string)))
              (should (string-match-p "ollama / qwen3:1.7b" (buffer-string)))
              (should (string-match-p "Message tokens: input 0 · output 0" (buffer-string)))
              (should (string-match-p "Cache: read 0 · write 0" (buffer-string)))
              (should-not (string-match-p "Stream:\\|Fake reply for:" (buffer-string)))
              (execute-kbd-macro (kbd "q"))
              (should (eq (current-buffer) chat))
              (should (process-live-p process))
              (should (eq (buffer-local-value 'pilish--process chat) process))
              (should (equal (with-current-buffer input (buffer-string)) draft))
              (should (equal (with-temp-buffer
                               (insert-file-contents-literally file) (buffer-string))
                             bytes)))
            (let ((pilish-bash-preview-lines 2))
              (pilish--set-chat-thinking-display 'visible)
              (pilish--display-history-messages
               [(:role "assistant" :timestamp 1784817120000 :provider "saved"
                 :model "literal\\[find-file]%"
                 :content [(:type "thinking" :thinking "GUI private first\nGUI private second\nGUI private third")
                           (:type "toolCall" :id "gui-details" :name "bash"
                            :arguments (:command "printf '\\[find-file]' %"))])
                (:role "toolResult" :toolCallId "gui-details" :timestamp 1784817120000
                 :content [(:type "text" :text "GUI output one\nGUI output two\nGUI output three\nGUI output four")])])
              (goto-char (point-min))
              (search-forward "GUI private first")
              (backward-char)
              (let ((expected (pilish--details-at-point)))
                (should (string-prefix-p "Thinking · " expected))
                (should (string-match-p "3 lines" expected))
                (setq help (pilish-gui-test--inspect-block-with-keys "C-c C-p d" expected))
                (execute-kbd-macro (kbd "TAB"))
                (should (eq (plist-get (pilish--thinking-block-metadata-at-pos (point)) :display) 'hidden))
                (setq help (pilish-gui-test--inspect-block-with-keys "C-c C-p d" expected))
                (execute-kbd-macro (kbd "TAB")))
              (goto-char (point-min))
              (search-forward "GUI output one")
              (backward-char)
              (let* ((expected (pilish--details-at-point))
                     (overlay (car (pilish--tool-block-overlays-in-region (point) (1+ (point))))))
                (should (string-prefix-p "Bash · " expected))
                (should (string-match-p (regexp-quote "printf '\\[find-file]' %") expected))
                (setq help (pilish-gui-test--inspect-block-with-keys "C-c C-p d" expected))
                (execute-kbd-macro (kbd "TAB"))
                (search-forward "GUI output four")
                (backward-char)
                (setq help (pilish-gui-test--inspect-block-with-keys "C-c C-p d" expected))
                (execute-kbd-macro (kbd "TAB"))
                (goto-char (overlay-start overlay))
                (setq help (pilish-gui-test--inspect-block-with-keys "C-c C-p d" expected))
                (should (pilish--cool-tool-overlay overlay))
                (goto-char (point-min))
                (search-forward "GUI output one")
                (backward-char)
                (should (get-text-property (point) 'pilish-cold-tool-block))
                (setq help (pilish-gui-test--inspect-block-with-keys "C-c C-p d" expected))))
            (should (process-live-p process))
            (should (eq (buffer-local-value 'pilish--process chat) process))
            (should (equal (with-current-buffer input (buffer-string)) draft))
            (should (equal (with-temp-buffer
                             (insert-file-contents-literally file) (buffer-string)) bytes)))
        (when (buffer-live-p help) (kill-buffer help))))))

(ert-deftest pilish-gui-test-send-waits-for-turn-start ()
  "Regression for issue #303: send waits until the submitted turn starts.
With a pre-start delay between the prompt ack and `agent_start', the
helpers previously returned while the status was still `sending', so
the next `pilish-send' queued its prompt as a follow-up and assertions
raced a turn that was never submitted."
  (pilish-gui-test-with-fresh-session
    (:backend fake :fake-scenario "prompt-lifecycle"
              :fake-extra-args ("--pre-start-delay-ms=100"))
    (pilish-gui-test-send "first turn")
    (pilish-gui-test-send "second turn")
    (should (pilish-gui-test-chat-contains "Fake reply for: second turn"))
    (should (pilish-gui-test-idle-p))))

(defun pilish-gui-test--send-while-busy-state ()
  "Return send-while-busy observations for the current session."
  (let ((chat-buf (plist-get pilish-gui-test--session :chat-buffer))
        (input-buf (plist-get pilish-gui-test--session :input-buffer)))
    (list :window-system window-system
          :send-while-busy pilish-send-while-busy
          :status (buffer-local-value 'pilish--status chat-buf)
          :followup-queue (buffer-local-value 'pilish--followup-queue chat-buf)
          :draft (with-current-buffer input-buf (buffer-string))
          :chat (with-current-buffer chat-buf
                  (buffer-substring-no-properties (point-min) (point-max))))))

(ert-deftest pilish-gui-test-send-while-busy-steers-and-meta-return-queues ()
  "With `pilish-send-while-busy' set to `steer', keys steer or queue.
While Pi streams, \\`C-c C-c' steers the run and Alt+Enter queues a
follow-up that is sent as the next prompt once Pi finishes."
  (let ((pilish-send-while-busy 'steer)
        (width (frame-width))
        (height (frame-height)))
    (unwind-protect
        (progn
          (set-frame-size nil 80 45)
          (sit-for 0.1)
          (pilish-gui-test-with-fresh-session
            (:backend fake :fake-scenario "input-dispositions")
            (let ((chat-buf (plist-get pilish-gui-test--session :chat-buffer))
                  (input-buf (plist-get pilish-gui-test--session :input-buffer))
                  (proc (plist-get pilish-gui-test--session :process)))
              (select-window (pilish-gui-test-input-window))
              (execute-kbd-macro (kbd "f i r s t SPC t u r n C-c C-c"))
              (should (pilish-test-wait-until
                       (lambda () (eq (buffer-local-value 'pilish--status chat-buf)
                                      'streaming))
                       pilish-test-gui-timeout pilish-test-poll-interval proc))
              (execute-kbd-macro (kbd "s t e e r SPC n o w C-c C-c"))
              (should (equal (with-current-buffer input-buf (buffer-string)) ""))
              (should-not (buffer-local-value 'pilish--followup-queue chat-buf))
              (execute-kbd-macro (kbd "t h e n SPC s u m m a r i z e M-<return>"))
              (should (equal (with-current-buffer input-buf (buffer-string)) ""))
              (should (equal (buffer-local-value 'pilish--followup-queue chat-buf)
                             '("then summarize")))
              (pilish-gui-test--large-evidence
               "busy-sends" (pilish-gui-test--send-while-busy-state))
              (should (pilish-test-wait-until
                       (lambda ()
                         (and (eq (buffer-local-value 'pilish--status chat-buf) 'idle)
                              (pilish-gui-test-chat-contains
                               "Fake reply for: then summarize")))
                       pilish-test-gui-timeout pilish-test-poll-interval proc))
              (should (pilish-gui-test-wait-for-chat-settled))
              ;; The steering joins the first run; the follow-up starts the
              ;; next run after that run returns control.
              (with-current-buffer chat-buf
                (let ((case-fold-search nil)
                      (text (buffer-substring-no-properties (point-min) (point-max))))
                  (should (< (string-match "^steer now$" text)
                             (string-match "Steered fake reply for: steer now" text)
                             (string-match "^ *Returned " text)
                             (string-match "^then summarize$" text)))))
              (with-selected-window (pilish-gui-test-chat-window)
                (goto-char (point-min))
                (re-search-forward "^first turn$")
                (forward-line -3)
                (set-window-start nil (point)))
              (pilish-gui-test--large-evidence
               "after-run" (pilish-gui-test--send-while-busy-state)))))
      (set-frame-size nil width height)
      (sit-for 0.1))))

(defun pilish-gui-test--submission-draft-state (input)
  "Return INPUT's protected draft, image and history state."
  (with-current-buffer input
    (list :text (buffer-string) :point (point) :modified (buffer-modified-p)
          :image (copy-tree pilish--draft-prompt-image)
          :history (and pilish--input-ring (ring-elements pilish--input-ring))
          :history-index pilish--input-ring-index :saved-input pilish--input-saved)))

(ert-deftest pilish-gui-test-submit-prompt-preserves-draft ()
  "API and steering replies preserve a typed draft, real image and focus."
  (let* ((root (pilish-test--make-temp-directory "pilish-gui-submit-"))
         (fixture (pilish-test--read-json-fixture "fake-pi/input-dispositions.json"))
         (image-file (expand-file-name "draft.png" root))
         (width (frame-width)) (height (frame-height)))
    (unwind-protect
        (progn
          (set-frame-size nil 104 34)
          ;; Fixture pacing leaves time to observe the queue; waits below use
          ;; events, not a delay as evidence that the request has completed.
          (plist-put (plist-get fixture :prompt) :delay_ms 100)
          (plist-put (plist-get fixture :prompt) :chunk_count 20)
          (with-temp-file (expand-file-name "api.json" root)
            (insert (json-serialize fixture)))
          (pilish-test--write-prompt-image image-file 'png)
          (pilish-gui-test-end-session)
          (pilish-gui-test-start-session
           nil (list :backend 'fake :fake-scenario "api"
                     :fake-extra-args (list "--scenario-dir" root)))
          (let* ((chat (plist-get pilish-gui-test--session :chat-buffer))
                 (input (plist-get pilish-gui-test--session :input-buffer))
                 (proc (plist-get pilish-gui-test--session :process))
                 (window (get-buffer-window input))
                 started queued handled rejected)
            (select-window window)
            (execute-kbd-macro "This draft belongs to the user.")
            (execute-kbd-macro (kbd "RET"))
            (execute-kbd-macro "It must stay here while the API sends other text.")
            (pilish-test--attach-image image-file)
            (goto-char 5)
            (pilish--history-add "Earlier local prompt")
            (let ((before (pilish-gui-test--submission-draft-state input)))
              (pilish-gui-test--large-evidence "api-draft-before" before)
              (pilish-submit-prompt chat "API initial request"
                                    (lambda (r) (setq started r)))
              (should (pilish-test-wait-until
                       (lambda () (and started
                                       (eq (buffer-local-value 'pilish--status chat)
                                           'streaming)))
                       5 0.01 proc))
              (should (equal (plist-get (plist-get started :data) :disposition) "started"))
              (pilish-submit-prompt chat "Busy API follow-up"
                                    (lambda (r) (setq rejected r)))
              (should (pilish-test-wait-until (lambda () rejected) 5 0.01 proc))
              (should (eq (plist-get rejected :success) :false))
              (pilish-submit-prompt chat "API steering message"
                                    (lambda (r) (setq queued r)) "steer")
              (should (pilish-test-wait-until
                       (lambda ()
                         (and queued
                              (equal (plist-get (pilish--process-queue-snapshot proc)
                                                :steering)
                                     ["API steering message"])))
                       5 0.01 proc))
              (should (equal (plist-get (plist-get queued :data) :disposition) "queued"))
              (should (equal before (pilish-gui-test--submission-draft-state input)))
              (should (eq (selected-window) window))
              (pilish-gui-test--large-evidence
               "api-draft-with-queue"
               (list :draft (pilish-gui-test--submission-draft-state input)
                     :queue (pilish--process-queue-snapshot proc) :response queued))
              (pilish-submit-prompt chat "consume without a run"
                                    (lambda (r) (setq handled r)))
              (should (pilish-test-wait-until (lambda () handled) 5 0.01 proc))
              (should (equal (plist-get (plist-get handled :data) :disposition) "handled"))
              (should (pilish-test-wait-until
                       (lambda ()
                         (and (eq (buffer-local-value 'pilish--status chat) 'idle)
                              (not (buffer-local-value 'pilish--prompt-waits chat))
                              (pilish-gui-test-chat-contains
                               "Steered fake reply for: API steering message")))
                       8 0.01 proc))
              (should (equal before (pilish-gui-test--submission-draft-state input)))
              (should (eq (selected-window) window))
              (should-not (buffer-local-value 'pilish--followup-queue chat))
              (should (equal (plist-get (pilish--process-queue-snapshot proc) :steering) []))
              (pilish-gui-test--large-evidence
               "api-draft-after"
               (list :draft (pilish-gui-test--submission-draft-state input)
                     :started started :queued queued :handled handled :rejected rejected
                     :queue (pilish--process-queue-snapshot proc))))))
      (pilish-gui-test-end-session)
      (delete-directory root t)
      (set-frame-size nil width height))))

(ert-deftest pilish-gui-test-submit-prompt-interleaves-user-send ()
  "A pre-start API reserves submission; user send queues without losing a new draft."
  (let ((width (frame-width)) (height (frame-height)))
    (unwind-protect
        (progn
          (set-frame-size nil 104 34)
          (pilish-gui-test-with-fresh-session
            (:backend fake :fake-scenario "prompt-lifecycle"
                      :fake-extra-args ("--pre-start-delay-ms=1000"))
            (let* ((chat (plist-get pilish-gui-test--session :chat-buffer))
                   (input (plist-get pilish-gui-test--session :input-buffer))
                   (proc (plist-get pilish-gui-test--session :process))
                   (window (get-buffer-window input))
                   response)
              (select-window window)
              (execute-kbd-macro "User follow-up before the API run starts")
              (pilish-submit-prompt chat "API request before agent_start"
                                    (lambda (r) (setq response r)))
              (should (eq (buffer-local-value 'pilish--status chat) 'sending))
              (execute-kbd-macro (kbd "C-c C-c"))
              (with-current-buffer chat
                (should (eq pilish--status 'sending))
                (should (equal pilish--followup-queue
                               '("User follow-up before the API run starts")))
                (should-not pilish--prompt-wait)
                (should (= 1 (length pilish--prompt-waits))))
              (execute-kbd-macro "New draft stays while both requests complete.")
              (goto-char 4)
              (let ((protected (pilish-gui-test--submission-draft-state input)))
                (pilish-gui-test--large-evidence
                 "api-pre-start-user-queued"
                 (list :draft protected
                       :requests (length (buffer-local-value 'pilish--prompt-waits chat))
                       :local-queue (buffer-local-value 'pilish--followup-queue chat)))
                (should (pilish-test-wait-until
                         (lambda ()
                           (and response
                                (eq (buffer-local-value 'pilish--status chat) 'idle)
                                (not (buffer-local-value 'pilish--prompt-waits chat))
                                (not (buffer-local-value 'pilish--followup-queue chat))
                                (pilish-gui-test-chat-contains
                                 "Fake reply for: User follow-up before the API run starts")))
                         10 0.01 proc))
                (should (equal (plist-get (plist-get response :data) :disposition) "started"))
                (should (equal protected (pilish-gui-test--submission-draft-state input)))
                (should (eq (selected-window) window))
                (pilish-gui-test--large-evidence
                 "api-interleaved-after"
                 (list :draft protected :response response
                       :queue (pilish--process-queue-snapshot proc)))))))
      (set-frame-size nil width height))))

(defun pilish-gui-test--settle-input-fit (input-buf)
  "Wait until INPUT-BUF's pending fit has run, then redisplay."
  (should (pilish-test-wait-until
           (lambda ()
             (not (buffer-local-value 'pilish--fit-input-timer input-buf)))
           pilish-test-gui-timeout pilish-test-poll-interval))
  (redisplay t))

(defun pilish-gui-test--input-fit-state (input-win chat-win)
  "Return INPUT-WIN's fit observations next to CHAT-WIN."
  (list :window-system window-system
        :package-user-dir package-user-dir
        :pilish-ui (symbol-file 'pilish-fit-input-window 'defun)
        :md-ts-mode (symbol-file 'md-ts-mode 'defun)
        :frame-width (frame-width (window-frame input-win))
        :input-width (window-body-width input-win)
        :input-start (window-start input-win)
        :input-point (window-point input-win)
        :input-body (window-body-height input-win)
        :input-total (window-total-height input-win)
        :chat-total (window-total-height chat-win)
        :draft-lines (with-current-buffer (window-buffer input-win)
                       (count-lines (point-min) (point-max)))))

(ert-deftest pilish-gui-test-custom-input-layout-keeps-sizing ()
  "A right-side placement owns its height after opening and frame resizing."
  (let ((pilish-input-window-height 0.25)
        (pilish-split-input-window-function
         (lambda (chat input)
           (let ((window (split-window chat nil 'right)))
             (set-window-buffer window input)
             (set-window-dedicated-p window 'side)
             window)))
        (width (frame-width)) (height (frame-height)))
    (unwind-protect
        (pilish-gui-test-with-fresh-session
          (:backend fake :fake-scenario "prompt-lifecycle")
          (let ((chat (pilish-gui-test-chat-window))
                (input (pilish-gui-test-input-window)))
            (dolist (size '((104 . 30) (120 . 40)))
              (set-frame-size nil (car size) (cdr size))
              (should (pilish-test-wait-until
                       (lambda () (and (= (frame-width) (car size))
                                       (= (frame-height) (cdr size))))
                       pilish-test-gui-timeout pilish-test-poll-interval))
              (sit-for 0.1)
              (should (eq (window-in-direction 'right chat) input))
              (should (= (window-total-height chat) (window-total-height input)))
              (should (= (window-total-height input)
                         (window-total-height (frame-root-window))))
              (let ((before (mapcar #'window-edges (list chat input))))
                (pilish--rebalance-input-window chat input)
                (pilish--maybe-rebalance-windows (selected-frame))
                (should (equal before (mapcar #'window-edges (list chat input))))
                (pilish-gui-test--large-evidence
                 (format "custom-side-%d" (car size))
                 (list :window-system window-system :package-user-dir package-user-dir
                       :pilish-ui (symbol-file 'pilish--rebalance-input-window 'defun)
                       :frame-size size :edges before))))))
      (set-frame-size nil width height)
      (sit-for 0.1))))

(ert-deftest pilish-gui-test-input-rebalance-stays-on-resized-frame ()
  "A nonselected frame's pair rebalances without changing the selected pair."
  (let ((pilish-input-window-height 0.25)
        (original (selected-frame))
        frame)
    (unwind-protect
        (pilish-gui-test-with-fresh-session
          (:backend fake :fake-scenario "prompt-lifecycle")
          (let* ((chat (pilish-gui-test-chat-window))
                 (input (pilish-gui-test-input-window))
                 (chat-buffer (window-buffer chat))
                 (input-buffer (window-buffer input)))
            (setq frame (make-frame '((width . 104) (height . 40))))
            (with-selected-frame frame
              (set-window-buffer (selected-window) chat-buffer)
              (let ((other-input (split-window nil -12 'below)))
                (set-window-buffer other-input input-buffer)))
            (select-frame original)
            (window-resize input (- 10 (window-total-height input)) nil t)
            (let* ((before (mapcar #'window-edges (list chat input)))
                   (other-chat (frame-selected-window frame))
                   (other-input (get-buffer-window input-buffer frame))
                   (other-before (mapcar #'window-edges (list other-chat other-input))))
              (should-not (= (window-total-height input)
                             (pilish--input-height-for-window-height
                              (+ (window-total-height chat) (window-total-height input)))))
              (should-not (= (window-total-height other-input)
                             (pilish--input-height-for-window-height
                              (+ (window-total-height other-chat)
                                 (window-total-height other-input)))))
              (pilish--maybe-rebalance-windows frame)
              (should (eq (selected-frame) original))
              (should (equal before (mapcar #'window-edges (list chat input))))
              (should (= (window-total-height other-input)
                         (pilish--input-height-for-window-height
                          (+ (window-total-height other-chat)
                             (window-total-height other-input)))))
              (pilish-gui-test--large-evidence
               "frame-scoped-selected"
               (list :window-system window-system :before before
                     :after (mapcar #'window-edges (list chat input))))
              (with-selected-frame frame
                (redisplay t)
                (pilish-gui-test--large-evidence
                 "frame-scoped-resized"
                 (list :before other-before
                       :after (mapcar #'window-edges (list other-chat other-input))
                       :input-height (window-total-height other-input)
                       :target (pilish--input-height-for-window-height
                                (+ (window-total-height other-chat)
                                   (window-total-height other-input)))))))))
      (when (frame-live-p frame) (delete-frame frame))
      (select-frame original))))

(ert-deftest pilish-gui-test-input-window-fits-draft ()
  "A `fit' input window follows a typed draft, stops at its cap, and shrinks.
The session opens with a one-line input.  Typing three lines grows it to
three, typing past the cap stops at `pilish-input-window-max-height',
and sending with \\`C-c C-c' returns it to one line."
  (let ((pilish-input-window-height 'fit)
        (pilish-input-window-max-height 0.3))
    (pilish-gui-test-with-fresh-session
      (:backend fake :fake-scenario "prompt-lifecycle")
      (let* ((input-buf (plist-get pilish-gui-test--session :input-buffer))
             (input-win (pilish-gui-test-input-window))
             (chat-win (pilish-gui-test-chat-window))
             (pair-height (lambda ()
                            (+ (window-total-height chat-win)
                               (window-total-height input-win)))))
        (redisplay t)
        (should (= (window-body-height input-win) 1))
        (pilish-gui-test--large-evidence
         "fit-empty" (pilish-gui-test--input-fit-state input-win chat-win))
        (select-window input-win)
        (execute-kbd-macro (kbd "o n e RET t w o RET t h r e e"))
        (pilish-gui-test--settle-input-fit input-buf)
        (should (= (window-body-height input-win) 3))
        (should (= (window-start input-win) 1))
        (pilish-gui-test--large-evidence
         "fit-three-lines" (pilish-gui-test--input-fit-state input-win chat-win))
        (dotimes (_ (funcall pair-height))
          (execute-kbd-macro (kbd "RET x")))
        (pilish-gui-test--settle-input-fit input-buf)
        ;; The echo area can change the pair's height, so take it now.
        (should (= (window-total-height input-win)
                   (round (* 0.3 (funcall pair-height)))))
        (should (>= (window-total-height chat-win) window-min-height))
        ;; The grown window ends at point's line instead of leaving
        ;; empty rows below it.
        (should (= (with-current-buffer input-buf
                     (count-screen-lines (window-start input-win) (point-max)
                                         t input-win))
                   (window-body-height input-win)))
        (pilish-gui-test--large-evidence
         "fit-capped" (pilish-gui-test--input-fit-state input-win chat-win))
        (execute-kbd-macro (kbd "C-c C-c"))
        (should (pilish-gui-test-wait-for-idle))
        (should (pilish-gui-test-wait-for-chat-settled))
        (pilish-gui-test--settle-input-fit input-buf)
        (should (equal (with-current-buffer input-buf (buffer-string)) ""))
        (should (= (window-body-height input-win) 1))
        (should (pilish-gui-test-chat-contains "Fake reply for: one"))
        (pilish-gui-test--large-evidence
         "fit-after-send" (pilish-gui-test--input-fit-state input-win chat-win))))))

(ert-deftest pilish-gui-test-input-fit-refits-on-frame-resize ()
  "Real frame width changes rewrap an unchanged draft and refit its window."
  (let ((pilish-input-window-height 'fit)
        (pilish-input-window-max-height 0.3)
        (width (frame-width))
        (height (frame-height)))
    (unwind-protect
        (progn
          (set-frame-size nil 104 45)
          (sit-for 0.1)
          (pilish-gui-test-with-fresh-session
            (:backend fake :fake-scenario "prompt-lifecycle")
            (let* ((input-buf (plist-get pilish-gui-test--session :input-buffer))
                   (input-win (pilish-gui-test-input-window))
                   (chat-win (pilish-gui-test-chat-window)))
              (select-window input-win)
              (execute-kbd-macro (make-string 180 ?x))
              (pilish-gui-test--settle-input-fit input-buf)
              (should (= (window-body-height input-win) 2))
              (pilish-gui-test--large-evidence
               "fit-wide" (pilish-gui-test--input-fit-state input-win chat-win))
              (dolist (size '((54 . 4) (104 . 2)))
                (set-frame-width nil (car size))
                (should (pilish-test-wait-until
                         (lambda ()
                           (redisplay t)
                           (and (= (frame-width) (car size))
                                (= (window-body-height input-win) (cdr size))))
                         pilish-test-gui-timeout pilish-test-poll-interval))
                (should (= (window-start input-win) 1))
                (should (equal (with-current-buffer input-buf (buffer-string))
                               (make-string 180 ?x)))
                (pilish-gui-test--large-evidence
                 (if (= (car size) 54) "fit-narrow" "fit-wide-again")
                 (pilish-gui-test--input-fit-state input-win chat-win))))))
      (set-frame-size nil width height)
      (sit-for 0.1))))

(ert-deftest pilish-gui-test-input-fit-shows-extension-widgets ()
  "Extension widget lines show above a fitted draft and rewrap with the frame.
The fake does not emit setWidget, so the test feeds Pi's JSON lines
through the session process's own filter.  Each fitted window starts at
the first widget row, shows the whole draft and has no empty rows."
  (let ((pilish-input-window-height 'fit)
        (pilish-input-window-max-height 0.5)
        (width (frame-width))
        (height (frame-height)))
    (unwind-protect
        (progn
          (set-frame-size nil 104 45)
          (sit-for 0.1)
          (pilish-gui-test-with-fresh-session
            (:backend fake :fake-scenario "prompt-lifecycle")
            (let* ((input-buf (plist-get pilish-gui-test--session :input-buffer))
                   (proc (plist-get pilish-gui-test--session :process))
                   (input-win (pilish-gui-test-input-window))
                   (chat-win (pilish-gui-test-chat-window))
                   (progress (mapconcat #'identity (make-list 30 "step") " ")))
              (cl-labels
                  ((widget (lines)
                     (funcall (process-filter proc) proc
                              (concat
                               (json-serialize
                                (append
                                 (list :type "extension_ui_request" :id "w"
                                       :method "setWidget" :widgetKey "plan")
                                 (and lines (list :widgetLines (vconcat lines)))))
                               "\n")))
                   (widget-rows ()
                     ;; The draft's first character follows the widget rows.
                     (cdr (posn-col-row (posn-at-point 1 input-win))))
                   (check (name draft-rows)
                     (pilish-gui-test--settle-input-fit input-buf)
                     (should (= (window-start input-win) 1))
                     (should (= (window-body-height input-win)
                                (+ (widget-rows) draft-rows)))
                     (should (pos-visible-in-window-p
                              (with-current-buffer input-buf (point-max))
                              input-win))
                     (pilish-gui-test--large-evidence
                      name
                      (append (list :widget-rows (widget-rows)
                                    :widgets (with-current-buffer input-buf
                                               (overlay-get
                                                (pilish--extension-widget-overlay)
                                                'before-string)))
                              (pilish-gui-test--input-fit-state
                               input-win chat-win)))))
                (select-window input-win)
                (execute-kbd-macro (kbd "o n e RET t w o"))
                (widget (list "Plan: 2 of 5" progress))
                (check "widget-wide" 2)
                (should (>= (widget-rows) 3))
                (let ((wide-rows (widget-rows)))
                  (set-frame-width nil 54)
                  (should (pilish-test-wait-until
                           (lambda ()
                             (redisplay t)
                             (> (widget-rows) wide-rows))
                           pilish-test-gui-timeout pilish-test-poll-interval)))
                (check "widget-narrow" 2)
                (execute-kbd-macro (kbd "C-c C-c"))
                (should (pilish-gui-test-wait-for-idle))
                (should (pilish-gui-test-chat-contains "Fake reply for: one"))
                (should (equal (with-current-buffer input-buf (buffer-string)) ""))
                (check "widget-after-send" 1)
                (widget nil)
                (pilish-gui-test--settle-input-fit input-buf)
                (should (= (window-body-height input-win) 1))
                (should (= (widget-rows) 0))))))
      (set-frame-size nil width height)
      (sit-for 0.1))))

(ert-deftest pilish-gui-test-input-fit-with-hide-after-send ()
  "Fitting composes with both on-demand and hidden input display."
  (let ((pilish-input-window-height 'fit))
    (dolist (pilish-input-window-display '(on-demand hidden))
      (pilish-gui-test-with-fresh-session
        (:backend fake :fake-scenario "prompt-lifecycle")
        (let ((input-buf (plist-get pilish-gui-test--session :input-buffer))
              (chat-win (pilish-gui-test-chat-window)))
          (should (eq (not (null (pilish-gui-test-input-window)))
                      (eq pilish-input-window-display 'on-demand)))
          ;; `i' is a chat-window gesture; in the input buffer it keeps
          ;; typing.  Select the chat window first, as a reader would.
          (select-window chat-win)
          (execute-kbd-macro (kbd "i"))
          (should (eq (current-buffer) input-buf))
          (should (= (window-body-height (selected-window)) 1))
          (execute-kbd-macro (kbd "o n e RET t w o RET t h r e e"))
          (pilish-gui-test--settle-input-fit input-buf)
          (should (= (window-body-height (selected-window)) 3))
          (execute-kbd-macro (kbd "C-x 0"))
          (should-not (pilish-gui-test-input-window))
          (execute-kbd-macro (kbd "i"))
          (should (= (window-body-height (selected-window)) 3))
          (should (equal (buffer-string) "one\ntwo\nthree"))
          (pilish-gui-test--large-evidence
           (format "fit-%s-draft" pilish-input-window-display)
           (pilish-gui-test--input-fit-state (selected-window) chat-win))
          (execute-kbd-macro (kbd "C-c C-c"))
          (should (pilish-gui-test-wait-for-idle))
          (should (pilish-gui-test-wait-for-chat-settled))
          (should-not (pilish-gui-test-input-window))
          (should (eq (selected-window) chat-win))
          (should (pilish-gui-test-chat-contains "Fake reply for: one"))
          (pilish-gui-test--large-evidence
           (format "fit-%s-sent" pilish-input-window-display)
           (list :input-visible nil :chat-selected t))
          (execute-kbd-macro (kbd "i"))
          (should (eq (current-buffer) input-buf))
          (should (equal (buffer-string) ""))
          (should (= (window-body-height (selected-window)) 1))
          (pilish-gui-test--large-evidence
           (format "fit-%s-reopened" pilish-input-window-display)
           (pilish-gui-test--input-fit-state (selected-window) chat-win)))))))

(ert-deftest pilish-gui-test-snapshot-recursive-tree-keyboard-journey ()
  "One recursive body tree survives folds and opens all five exact saved chats."
  (pilish-gui-test-with-fresh-session
    (:backend fake :fake-scenario "prompt-lifecycle")
    (pilish-test--with-snapshot-files
      (let* ((parent (plist-get pilish-gui-test--session :chat-buffer))
             (input (plist-get pilish-gui-test--session :input-buffer))
             (process (plist-get pilish-gui-test--session :process))
             (parent-window (get-buffer-window parent))
             (declaration (pilish-test--recursive-conversation-declaration root))
             (items (plist-get declaration :items))
             (expected (mapcar (lambda (index) (plist-get (aref items index) :sessionId)) '(0 1 2 3 5)))
             (files '("coordinator.jsonl" "explorer.jsonl" "reviewer-a.jsonl" "tester.jsonl" "reviewer-b.jsonl"))
             (pilish-tool-preview-lines 1)
             (frame-width (frame-width)) (frame-height (frame-height))
             saved-bytes snapshot block)
        (unwind-protect
            (progn
              (cl-loop for id in expected for file in files
                       do (let ((path (expand-file-name file root)))
                            (pilish-test--snapshot-write
                             path (list (list :type "session" :version 3 :id id :cwd directory)
                                        (pilish-test--snapshot-message "answer" nil (concat "GUI exact chat " id))))
                            (push (cons path (with-temp-buffer (insert-file-contents-literally path) (buffer-string)))
                                  saved-bytes)))
              (with-current-buffer input (insert "Unsent recursive-tree draft"))
              (select-window parent-window)
              (setq pilish--state (plist-put pilish--state :session-file anchor))
              (setq block (pilish--display-tool-start "subagent" '(:task "Review the saved tree") "recursive-call"))
              (pilish--display-tool-end
               "subagent" nil [(:type "text" :text "Recursive review finished\nOutput folds independently")]
               (list :savedConversations declaration) nil block (pilish--recorded-tool-time 3400))
              (dolist (width '(104 54))
                (set-frame-size nil width frame-height)
                (goto-char (overlay-start (pilish--tool-block-overlay block)))
                (set-window-start parent-window (point) t)
                (font-lock-flush)
                (font-lock-ensure)
                (redisplay t)
                (should (equal expected (pilish-test--conversation-action-ids)))
                (let ((visible (pilish--visible-text (point-min) (point-max))))
                  (should (string-match-p
                           (regexp-quote (concat "Pi sessions · 5 chats\n"
                                                 "Coordinate review (coordinator) · 6 turns · 42% ctx\n"
                                                 "├─ Explore files (explorer) · 2 turns · ? ctx\n"
                                                 "├─ Review protocol (reviewer #a17c) · 4 turns · 18% ctx\n"
                                                 "│  ├─ Run tests (tester) · 3 turns · 25% ctx\n"
                                                 "│  └─ Rerun tests (tester) · resumed · same chat · 2 turns · 31% ctx\n"
                                                 "└─ Review interface (reviewer #b92e)")) visible))
                  (should-not (string-match-p "Pi session:" visible)))
                (execute-kbd-macro (kbd "C-c ]"))
                (should (looking-at "Coordinate review"))
                (should (pos-visible-in-window-p (point) parent-window))
                (save-excursion
                  (dotimes (_ 4)
                    (execute-kbd-macro (kbd "C-c ]"))
                    (redisplay t)
                    (should (pos-visible-in-window-p (point) parent-window))))
                (pilish-gui-test--large-evidence
                 (format "recursive-tree-%d-preview" width)
                 (list :actions expected :visible (substring-no-properties
                                                   (pilish--visible-text (point-min) (point-max))))))
              (set-frame-size nil 104 frame-height)
              (goto-char (point-min))
              (execute-kbd-macro (kbd "C-c ]"))
              (execute-kbd-macro (kbd "C-i"))
              (redisplay t)
              (should (string-match-p "Output folds independently" (pilish--visible-text (point-min) (point-max))))
              (should (equal expected (pilish-test--conversation-action-ids)))
              (goto-char (point-min))
              (execute-kbd-macro (kbd "C-c ]"))
              (execute-kbd-macro (kbd "C-i"))
              (redisplay t)
              (should-not (string-match-p "Output folds independently" (pilish--visible-text (point-min) (point-max))))
              (should (equal expected (pilish-test--conversation-action-ids)))
              (goto-char (point-min))
              (cl-loop for id in expected for file in files
                       do (execute-kbd-macro (kbd "C-c ]"))
                       do (let ((position (point))
                                (target (get-text-property (point) 'pilish-subagent-name)))
                            (should (equal (pilish--snapshot-target-session-id target) id))
                            (should (eq (get-text-property (point) 'face) 'link))
                            (execute-kbd-macro (kbd "RET"))
                            (setq snapshot (current-buffer))
                            (redisplay t)
                            (should (derived-mode-p 'pilish-snapshot-mode))
                            (should buffer-read-only)
                            (should (equal pilish--snapshot-source-file (expand-file-name file root)))
                            (should (string-match-p (concat "GUI exact chat " id) (buffer-string)))
                            (should-not (pilish--get-process))
                            (should-not (eq (selected-window) parent-window))
                            (should (eq (window-buffer parent-window) parent))
                            (when (equal file "tester.jsonl")
                              (pilish-gui-test--large-evidence
                               "recursive-tree-observer"
                               (list :opened-id id :opened-file pilish--snapshot-source-file
                                     :read-only buffer-read-only
                                     :parent-actions (with-current-buffer parent (pilish-test--conversation-action-ids)))))
                            (execute-kbd-macro "q")
                            (should-not (buffer-live-p snapshot))
                            (select-window parent-window)
                            (goto-char position)))
              (should-error (call-interactively #'pilish-next-subagent-name) :type 'user-error)
              (dotimes (_ 4) (execute-kbd-macro (kbd "C-c [")))
              (should (looking-at "Coordinate review"))
              (goto-char (point-min))
              (search-forward "│  └─ Rerun tests (tester)")
              (backward-char)
              (should-not (button-at (point)))
              (should-error (execute-kbd-macro (kbd "RET")) :type 'user-error)
              (pilish--cool-tool-overlay (pilish--tool-block-overlay block))
              (font-lock-flush)
              (font-lock-ensure)
              (should (equal expected (pilish-test--conversation-action-ids)))
              (goto-char (text-property-not-all (point-min) (point-max) 'pilish-cold-tool-block nil))
              (set-window-start parent-window (point) t)
              (redisplay t)
              (pilish-gui-test--large-evidence
               "recursive-tree-cold" (list :actions expected :visible (substring-no-properties
                                                                     (pilish--visible-text (point-min) (point-max)))))
              (should (process-live-p process))
              (should (eq (buffer-local-value 'pilish--process parent) process))
              (should (equal (with-current-buffer input (buffer-string)) "Unsent recursive-tree draft"))
              (dolist (saved saved-bytes)
                (should (equal (with-temp-buffer (insert-file-contents-literally (car saved)) (buffer-string)) (cdr saved)))))
          (when (buffer-live-p snapshot) (kill-buffer snapshot))
          (set-frame-size nil frame-width frame-height))))))

(ert-deftest pilish-gui-test-snapshot-keyboard-other-window ()
  "Open an observer, inspect each completed block, and quit only the observer."
  (pilish-gui-test-with-fresh-session
    (:backend fake :fake-scenario "prompt-lifecycle")
    (pilish-test--with-snapshot-files
      (pilish-test--snapshot-write
       child (list header
                   (pilish-test--snapshot-message "leaf" nil "GUI saved child answer")
                   '(:type "message" :id "assistant" :parentId "leaf"
                     :message (:role "assistant" :timestamp 0 :provider "saved"
                               :model "observer-model" :usage (:input 2 :output 3)
                               :content [(:type "text" :text "GUI saved assistant metadata")
                                         (:type "thinking" :thinking "GUI saved private reasoning")
                                         (:type "toolCall" :id "A" :name "bash"
                                          :arguments (:command "printf '\\[find-file]' %"))]))
                   '(:type "message" :id "result" :parentId "assistant"
                     :message (:role "toolResult" :toolCallId "A" :timestamp 0
                               :content [(:type "text" :text "GUI saved private output")]))))
      (let* ((parent (plist-get pilish-gui-test--session :chat-buffer))
             (input (plist-get pilish-gui-test--session :input-buffer))
             (process (plist-get pilish-gui-test--session :process))
             (parent-window (get-buffer-window parent))
             (saved-bytes (with-temp-buffer (insert-file-contents-literally child) (buffer-string)))
             snapshot help)
        (unwind-protect
            (progn
              (with-current-buffer input (insert "Unsent GUI draft"))
              (select-window parent-window)
              (setq pilish--state (plist-put pilish--state :session-file anchor))
              (let ((block (pilish--display-tool-start "subagent" '(:agent "alias") "snapshot-call")))
                (pilish--display-tool-end
                 "subagent" '(:agent "alias") [(:type "text" :text "## Subagent resolved result\nSaved")]
                 details nil block))
              (goto-char (point-min))
              (redisplay t)
              (execute-kbd-macro (kbd "C-c ]"))
              (redisplay t)
              (should (looking-at "saved child"))
              (should (pos-visible-in-window-p (point) parent-window))
              (let ((original-message (symbol-function 'message)) shown)
                (cl-letf (((symbol-function 'message)
                           (lambda (fmt &rest args)
                             (when fmt (setq shown (apply #'format fmt args)))
                             (apply original-message fmt args))))
                  (execute-kbd-macro (kbd "C-h .")))
                (should (equal shown "Open Pi session read-only in another window")))
              (execute-kbd-macro (kbd "RET"))
              (setq snapshot (current-buffer))
              (redisplay t)
              (should (derived-mode-p 'pilish-snapshot-mode))
              (should buffer-read-only)
              (should (equal pilish--snapshot-source-file child))
              (should-not (eq (selected-window) parent-window))
              (should (eq (window-buffer parent-window) parent))
              (search-forward "GUI saved child answer")
              (redisplay t)
              (should (pos-visible-in-window-p (match-beginning 0) (selected-window)))
              (should-not (pilish--get-process))
              (should (process-live-p process))
              (should (eq (buffer-local-value 'pilish--process parent) process))
              (should (equal (with-current-buffer input (buffer-string)) "Unsent GUI draft"))
              (search-forward "GUI saved assistant metadata")
              (backward-char)
              (let ((original-message (symbol-function 'message)) shown)
                (cl-letf (((symbol-function 'message)
                           (lambda (fmt &rest args)
                             (when fmt (setq shown (apply #'format fmt args)))
                             (apply original-message fmt args))))
                  (execute-kbd-macro (kbd "C-h .")))
                (should (string-prefix-p "Reply · " shown))
                (should (string-match-p "saved / observer-model" shown))
                (should (string-match-p "Message tokens: input 2 · output 3" shown))
                (should-not (string-match-p "Stream:\\|GUI saved assistant metadata" shown)))
              (execute-kbd-macro (kbd "M-x pilish-describe-reply RET"))
              (setq help (current-buffer))
              (should (derived-mode-p 'help-mode))
              (should (eq (window-buffer (selected-window)) help))
              (should buffer-read-only)
              (should (string-match-p "saved / observer-model" (buffer-string)))
              (should (string-match-p "Message tokens: input 2 · output 3" (buffer-string)))
              (should-not (string-match-p "Stream:\\|GUI saved assistant metadata" (buffer-string)))
              (execute-kbd-macro "q")
              (should (eq (current-buffer) snapshot))
              (dolist (target '(("GUI saved private reasoning" . "Thinking · ")
                                ("GUI saved private output" . "Bash · ")))
                (goto-char (point-min))
                (search-forward (car target))
                (backward-char)
                (let ((expected (pilish--details-at-point)))
                  (should (string-prefix-p (cdr target) expected))
                  (should-not (string-match-p "Stream:\\|Execution time:\\|private" expected))
                  (setq help (pilish-gui-test--inspect-block-with-keys
                              "M-x pilish-describe-reply RET" expected))))
              (should (process-live-p process))
              (should (eq (buffer-local-value 'pilish--process parent) process))
              (should (equal (with-current-buffer input (buffer-string)) "Unsent GUI draft"))
              (execute-kbd-macro "q")
              (should-not (buffer-live-p snapshot))
              (should (process-live-p process))
              (should (buffer-live-p parent))
              (should (eq (buffer-local-value 'pilish--process parent) process))
              (should (buffer-live-p input))
              (should (equal (with-current-buffer input (buffer-string)) "Unsent GUI draft"))
              (should (equal (with-temp-buffer (insert-file-contents-literally child) (buffer-string))
                             saved-bytes)))
          (when (buffer-live-p help) (kill-buffer help))
          (when (buffer-live-p snapshot) (kill-buffer snapshot)))))))

(ert-deftest pilish-gui-test-view-session-file-keyboard ()
  "File viewing, refresh and quit preserve the live parent and unsent draft."
  (let ((width (frame-width)) (height (frame-height)))
    (unwind-protect
        (progn
          (set-frame-size nil 104 45)
          (pilish-gui-test-with-fresh-session
            (:backend fake :fake-scenario "prompt-lifecycle")
            (pilish-gui-test-send "Prepare a saved-file observer")
            (pilish-test--with-snapshot-files
              (pilish-test--snapshot-write
               child (list header (pilish-test--snapshot-message "leaf" nil "Saved API answer")))
              (let* ((chat (plist-get pilish-gui-test--session :chat-buffer))
                     (input (plist-get pilish-gui-test--session :input-buffer))
                     (process (plist-get pilish-gui-test--session :process))
                     (parent-window (get-buffer-window chat))
                     (session-file (plist-get (buffer-local-value 'pilish--state chat)
                                              :session-file))
                     (parent-text (with-current-buffer chat (buffer-string)))
                     (parent-bytes (with-temp-buffer
                                     (insert-file-contents-literally session-file)
                                     (buffer-string)))
                     (saved-bytes (with-temp-buffer
                                    (insert-file-contents-literally child) (buffer-string)))
                     (draft "Unsent API draft\nStill here")
                     (send-string (symbol-function 'pilish--send-string))
                     commands snapshots snapshot first observer-window)
                (unwind-protect
                    (progn
                      (select-window (pilish-gui-test-input-window))
                      (execute-kbd-macro (vconcat "Unsent API draft" (kbd "RET") "Still here"))
                      (cl-letf (((symbol-function 'pilish--send-string)
                                 (lambda (proc line)
                                   (push (pilish--parse-json-line line) commands)
                                   (funcall send-string proc line))))
                        (dotimes (_ 2)
                          (select-window parent-window)
                          (execute-kbd-macro
                           (vconcat (kbd "M-x pilish-view-session-file RET C-a C-k")
                                    child (kbd "RET")))
                          (setq snapshot (current-buffer))
                          (push snapshot snapshots)
                          (unless first (setq first snapshot))
                          (setq observer-window (selected-window))
                          (should (derived-mode-p 'pilish-snapshot-mode))
                          (should buffer-read-only)
                          (should-not buffer-file-name)
                          (should-not (derived-mode-p 'pilish-chat-mode))
                          (should-not pilish--process)
                          (should-not (eq observer-window parent-window))
                          (should (eq (window-buffer parent-window) chat))
                          (should (string-match-p "Saved API answer" (buffer-string))))
                        (should-not (eq snapshot first))
                        (should (equal (with-temp-buffer
                                         (insert-file-contents-literally child) (buffer-string))
                                       saved-bytes))
                        (pilish-gui-test--large-evidence
                         "view-session-file-observer"
                         (list :independent-observers (length (delete-dups (copy-sequence snapshots)))
                               :selected-mode major-mode :read-only buffer-read-only
                               :parent-live (process-live-p process)
                               :draft-hash (with-current-buffer input (secure-hash 'sha256 (buffer-string)))
                               :commands commands))
                        (execute-kbd-macro (kbd "g"))
                        (should (eq snapshot (current-buffer)))
                        (pilish-test--snapshot-write
                         child (list header
                                     (pilish-test--snapshot-message "leaf" nil "Saved API answer")
                                     (pilish-test--snapshot-message "later" "leaf" "Refreshed API answer")))
                        (execute-kbd-macro (kbd "g"))
                        (should-not (buffer-live-p snapshot))
                        (setq snapshot (window-buffer observer-window))
                        (push snapshot snapshots)
                        (should (eq (current-buffer) snapshot))
                        (should (string-match-p "Refreshed API answer" (buffer-string)))
                        (should (with-current-buffer first
                                  (not (string-match-p "Refreshed API answer" (buffer-string)))))
                        (pilish-gui-test--large-evidence
                         "view-session-file-refreshed"
                         (list :selected-mode major-mode :read-only buffer-read-only
                               :content (buffer-substring-no-properties (point-min) (point-max))
                               :first-observer-unchanged t :commands commands))
                        (execute-kbd-macro (kbd "q"))
                        (should-not (buffer-live-p snapshot))
                        (should (buffer-live-p first))
                        (should-not commands))
                      (should (process-live-p process))
                      (should (eq (buffer-local-value 'pilish--process chat) process))
                      (should (equal (plist-get (buffer-local-value 'pilish--state chat)
                                               :session-file)
                                     session-file))
                      (should (equal (with-current-buffer chat (buffer-string)) parent-text))
                      (should (equal (with-current-buffer input (buffer-string)) draft))
                      (should (equal (with-temp-buffer
                                       (insert-file-contents-literally session-file) (buffer-string))
                                     parent-bytes)))
                  (apply #'pilish-test--kill-live-buffers snapshots))))))
      (set-frame-size nil width height))))

(ert-deftest pilish-gui-test-session-accessors-preserve-draft-and-focus ()
  "Read-only inspection agrees from chat and input without sending or focusing."
  (pilish-gui-test-with-fresh-session
    (:backend fake :fake-scenario "prompt-lifecycle")
    (pilish-gui-test-send "Check session inspection")
    (let* ((chat (plist-get pilish-gui-test--session :chat-buffer))
           (input (plist-get pilish-gui-test--session :input-buffer))
           (process (plist-get pilish-gui-test--session :process))
           (session-file (pilish-session-file chat))
           (parent-text (with-current-buffer chat (buffer-string)))
           (parent-bytes (with-temp-buffer
                           (insert-file-contents-literally session-file)
                           (buffer-string)))
           (draft "Unsent API draft\nStill here")
           (accessors '(pilish-session-directory pilish-session-name
                        pilish-session-title pilish-session-file
                        pilish-session-model pilish-session-context-usage
                        pilish-session-queued-prompts pilish-session-busy-p
                        pilish-session-running-tools pilish-session-extension-status)))
      (select-window (pilish-gui-test-input-window))
      (execute-kbd-macro (vconcat "Unsent API draft" (kbd "RET") "Still here"))
      (let ((selected (selected-window))
            (point (point)))
        (cl-letf (((symbol-function 'pilish--send-string)
                   (lambda (&rest _) (ert-fail "Inspection sent RPC"))))
          (dolist (buffer (list chat input (buffer-name chat) (buffer-name input)))
            (should (eq (pilish-session-chat-buffer buffer) chat))
            (should (eq (pilish-session-input-buffer buffer) input))
            (should (eq (pilish-session-process buffer) process)))
          (dolist (accessor accessors)
            (should (equal (funcall accessor chat) (funcall accessor input)))
            (should (equal (funcall accessor) (funcall accessor input))))
          (should (pilish-session-exists-p (pilish-session-directory)))
          (should (plist-get (pilish-session-model) :id))
          (should-not (pilish-session-busy-p)))
        (should (eq (selected-window) selected))
        (should (= (point) point)))
      (pilish-gui-test--large-evidence
       "session-api-inspection"
       (list :selected-buffer (buffer-name (window-buffer (selected-window)))
             :directory (pilish-session-directory input)
             :file session-file :model (pilish-session-model input)
             :draft-hash (with-current-buffer input (secure-hash 'sha256 (buffer-string)))
             :window-system window-system :package-user-dir package-user-dir
             :api-library (symbol-file 'pilish-session-chat-buffer)))
      (should (process-live-p process))
      (should (equal (with-current-buffer chat (buffer-string)) parent-text))
      (should (equal (with-current-buffer input (buffer-string)) draft))
      (should (equal (with-temp-buffer
                       (insert-file-contents-literally session-file) (buffer-string))
                     parent-bytes)))))

(ert-deftest pilish-gui-test-snapshot-refresh-keyboard-g ()
  "Pressing g in a snapshot observer rereads and republishes it in place."
  (pilish-gui-test-with-fresh-session
    (:backend fake :fake-scenario "prompt-lifecycle")
    (pilish-test--with-snapshot-files
      (pilish-test--snapshot-write
       child (list header (pilish-test--snapshot-message "leaf" nil "GUI saved child answer")))
      (let* ((parent (plist-get pilish-gui-test--session :chat-buffer))
             (input (plist-get pilish-gui-test--session :input-buffer))
             (process (plist-get pilish-gui-test--session :process))
             (parent-window (get-buffer-window parent))
             snapshot replacement snapshot-window)
        (unwind-protect
            (progn
              (with-current-buffer input (insert "Unsent GUI draft"))
              (select-window parent-window)
              (setq pilish--state (plist-put pilish--state :session-file anchor))
              (let ((block (pilish--display-tool-start "subagent" '(:agent "alias") "snapshot-call")))
                (pilish--display-tool-end
                 "subagent" '(:agent "alias") [(:type "text" :text "## Subagent resolved result\nSaved")]
                 details nil block))
              (goto-char (point-min))
              (redisplay t)
              (execute-kbd-macro (kbd "C-c ]"))
              (execute-kbd-macro (kbd "RET"))
              (setq snapshot (current-buffer))
              (setq snapshot-window (selected-window))
              (set-window-margins snapshot-window 3 2)
              (redisplay t)
              (should (string-match-p "GUI saved child answer" (buffer-string)))
              (execute-kbd-macro (kbd "g"))
              (redisplay t)
              (should (eq (current-buffer) snapshot))
              (should (eq (window-buffer snapshot-window) snapshot))
              (should (equal (window-margins snapshot-window) '(3 . 2)))
              (pilish-test--snapshot-write
               child (list header
                           (pilish-test--snapshot-message "leaf" nil "GUI saved child answer")
                           (pilish-test--snapshot-message "later" "leaf" "GUI refreshed text")))
              (execute-kbd-macro (kbd "g"))
              (setq replacement (window-buffer snapshot-window))
              (redisplay t)
              (should-not (eq replacement snapshot))
              (should-not (buffer-live-p snapshot))
              (should (equal (window-margins snapshot-window) '(3 . 2)))
              (with-selected-window snapshot-window
                (should (string-match-p "GUI refreshed text" (buffer-string)))
                (should (string-match-p "g rereads" (format-mode-line header-line-format)))
                (goto-char (point-min))
                (search-forward "GUI refreshed text")
                (redisplay t)
                (should (pos-visible-in-window-p (match-beginning 0) snapshot-window)))
              (delete-file child)
              (with-current-buffer replacement
                (should-error (pilish-snapshot-refresh) :type 'user-error))
              (redisplay t)
              (should (buffer-live-p replacement))
              (should (eq (window-buffer snapshot-window) replacement))
              (with-current-buffer replacement
                (should (string-match-p "Refresh failed:"
                                        (format-mode-line header-line-format))))
              (pilish-test--snapshot-write
               child (list header
                           (pilish-test--snapshot-message "leaf" nil "GUI saved child answer")
                           (pilish-test--snapshot-message "later" "leaf" "GUI refreshed text")))
              (with-current-buffer replacement
                (pilish-snapshot-refresh))
              (redisplay t)
              (with-current-buffer replacement
                (should-not (string-match-p "Refresh failed:"
                                            (format-mode-line header-line-format))))
              (execute-kbd-macro "q")
              (redisplay t)
              (should-not (buffer-live-p replacement))
              (should (process-live-p process))
              (should (buffer-live-p parent))
              (should (eq (window-buffer parent-window) parent))
              (should (equal (with-current-buffer input (buffer-string)) "Unsent GUI draft")))
          (when (buffer-live-p replacement) (kill-buffer replacement))
          (when (buffer-live-p snapshot) (kill-buffer snapshot)))))))

(ert-deftest pilish-gui-test-snapshot-refresh-preserves-markdown-display ()
  "Changed refreshes preserve Markdown faces and hidden delimiters."
  (pilish-test--with-snapshot-files
    (save-window-excursion
      (let (snapshot snapshot-window buffers messages)
        (unwind-protect
            (dolist (phase '((open "Initial") (g "Keyboard") (revert "Reverted")))
              (ert-info ((format "Snapshot Markdown display after %s" (car phase)))
                (let ((label (cadr phase))
                      (previous snapshot))
                  (pilish-test--snapshot-write
                   child (list header
                               (pilish-test--snapshot-message
                                "leaf" nil
                                (format "## %s heading\n\nA **%s bold answer**.\n" label label))))
                  (setq messages nil)
                  (cl-letf (((symbol-function 'message)
                             (lambda (fmt &rest args)
                               (push (apply #'format fmt args) messages))))
                    (pcase (car phase)
                      ('open
                       (setq snapshot (pilish-open-subagent-snapshot target)
                             snapshot-window (selected-window)))
                      ('g (execute-kbd-macro (kbd "g")))
                      ('revert (revert-buffer nil t))))
                  (setq snapshot (window-buffer snapshot-window))
                  (push snapshot buffers)
                  (when previous
                    (should-not (eq snapshot previous))
                    (should-not (buffer-live-p previous))
                    (should (member "Saved conversation updated" messages)))
                  (with-selected-window snapshot-window
                    (goto-char (point-min))
                    (set-window-start snapshot-window (point-min))
                    (redisplay t)
                    (should (search-forward (concat "## " label " heading") nil t))
                    (let ((marker (match-beginning 0)))
                      (should (pos-visible-in-window-p (+ marker 3) snapshot-window))
                      (should (invisible-p marker))
                      (should (memq 'md-ts-heading-2
                                    (ensure-list (get-text-property (+ marker 3) 'face)))))
                    (should (search-forward (concat "**" label " bold answer**") nil t))
                    (let ((marker (match-beginning 0))
                          (end (match-end 0)))
                      (should (pos-visible-in-window-p (+ marker 2) snapshot-window))
                      (should (invisible-p marker))
                      (should (invisible-p (- end 2)))
                      (should (memq 'bold
                                    (ensure-list (get-text-property (+ marker 2) 'face)))))))))
          (apply #'pilish-test--kill-live-buffers buffers))))))

(ert-deftest pilish-gui-test-snapshot-refresh-header-repaints-failure-and-recovery ()
  "Failed and unchanged-success rereads repaint the displayed observer header."
  (skip-unless (fboundp 'x-export-frames))
  (pilish-test--with-snapshot-files
    (pilish-test--snapshot-write
     child (list header (pilish-test--snapshot-message "leaf" nil "Last good saved text")))
    (save-window-excursion
      (let (snapshot messages)
        (unwind-protect
            (progn
              (setq snapshot (pilish-open-subagent-snapshot target))
              (delete-other-windows)
              (setq-local cursor-type nil)
              (redisplay t)
              (let ((clean (secure-hash 'sha256 (x-export-frames nil 'png))))
                (should (equal clean (secure-hash 'sha256 (x-export-frames nil 'png))))
                (delete-file child)
                (should-error (pilish-snapshot-refresh) :type 'user-error)
                (redisplay t)
                (should-not (equal clean (secure-hash 'sha256 (x-export-frames nil 'png))))
                (should (string-match-p "Last good saved text" (buffer-string)))
                (pilish-test--snapshot-write
                 child (list header (pilish-test--snapshot-message "leaf" nil "Last good saved text")))
                (cl-letf (((symbol-function 'message)
                           (lambda (fmt &rest args)
                             (push (apply #'format fmt args) messages))))
                  (should (eq (pilish-snapshot-refresh) snapshot)))
                (should (member "Saved conversation unchanged" messages))
                (redisplay t)
                (should (equal clean (secure-hash 'sha256 (x-export-frames nil 'png))))))
          (pilish-test--kill-live-buffers snapshot))))))

(ert-deftest pilish-gui-test-snapshot-refresh-header-literal-percents ()
  "Formatted and painted refresh notes preserve literal percent constructs."
  (skip-unless (fboundp 'x-export-frames))
  (save-window-excursion
    (let ((snapshot (generate-new-buffer " *snapshot-percent-header*"))
          (width (frame-width))
          (note "Refresh failed: /tmp/child%s%d.jsonl"))
      (unwind-protect
          (progn
            (set-frame-width nil 140)
            (sit-for 0.1)
            (switch-to-buffer snapshot)
            (delete-other-windows)
            (pilish-snapshot-mode)
            (setq-local cursor-type nil)
            (pilish--set-snapshot-refresh-note note)
            (redisplay t)
            (should (equal (format-mode-line header-line-format)
                           (concat "Pi session, read-only.  g rereads, q closes.  " note)))
            (let ((painted (secure-hash 'sha256 (x-export-frames nil 'png))))
              (pilish--set-snapshot-refresh-note note)
              (redisplay t)
              (should (equal pilish--snapshot-refresh-note note))
              (should (equal painted (secure-hash 'sha256 (x-export-frames nil 'png))))
              (setq-local header-line-format
                          '("Pi session, read-only.  g rereads, q closes."
                            (:eval (propertize "  Refresh failed: /tmp/child%%s%%d.jsonl"
                                               'face 'pilish-error-notice))))
              (force-mode-line-update)
              (redisplay t)
              (should (equal painted (secure-hash 'sha256 (x-export-frames nil 'png))))))
        (pilish-test--kill-live-buffers snapshot)
        (set-frame-width nil width)
        (sit-for 0.1)))))

;;;; Scroll Preservation Tests

(defun pilish-gui-test--check-bounded-screen-lines (window regions)
  (dolist (region regions)
    (dolist (endpoints (list region (cons (cdr region) (car region))))
      (dolist (final-newline '(nil t))
        (let* ((start (car endpoints))
               (finish (cdr endpoints))
               (exact (count-screen-lines start finish final-newline window))
               (before (list (point) (point-min) (point-max) (selected-window)
                             (window-start window) (window-point window)
                             (window-hscroll window) (window-vscroll window))))
          (dolist (limit (delete-dups (list 0 1 (max 0 (1- exact)) exact
                                          (1+ exact) (+ exact 2))))
            (ert-info ((format "width=%S hscroll=%S region=%S final=%S limit=%S"
                               (window-body-width window) (window-hscroll window)
                               endpoints final-newline limit))
              (should (= (min limit exact)
                         (pilish--count-screen-lines-up-to
                          start finish limit window final-newline)))
              (should (equal before
                             (list (point) (point-min) (point-max) (selected-window)
                                   (window-start window) (window-point window)
                                   (window-hscroll window) (window-vscroll window)))))))))))

(ert-deftest pilish-gui-test-bounded-screen-lines-wrapping ()
  (should (display-graphic-p))
  (save-window-excursion
    (delete-other-windows)
    (with-temp-buffer
      (switch-to-buffer (current-buffer))
      (setq-local word-wrap t
                  truncate-lines nil
                  truncate-partial-width-windows nil)
      (insert (apply #'concat (make-list 60 "wrap words ")) "\n")
      (let ((long-end (point))
            (window (selected-window))
            counts)
        (insert "hidden markup\nreplacement\nlast\n")
        (put-text-property long-end (+ long-end 14) 'invisible t)
        (put-text-property (+ long-end 14) (+ long-end 25)
                           'display "displayed\non two rows")
        (goto-char 20)
        (set-window-start window (point-min) t)
        (dolist (partial '(nil t))
          (when partial (split-window-right))
          (redisplay t)
          (let ((exact (count-screen-lines (point-min) (point-max) nil window)))
            (should (> exact (count-lines (point-min) (point-max))))
            (push exact counts))
          (pilish-gui-test--check-bounded-screen-lines
           window (list (cons (point-min) (point-max)) (cons 17 (- long-end 9))
                        (cons long-end (point-max)) (cons long-end long-end)))
          (save-restriction
            (narrow-to-region 10 (- long-end 3))
            (pilish-gui-test--check-bounded-screen-lines
             window (list (cons (point-min) (point-max))
                          (cons 22 (1- (point-max)))))))
        (should (> (car counts) (cadr counts)))))))

(ert-deftest pilish-gui-test-bounded-screen-lines-truncation-and-hscroll ()
  (should (display-graphic-p))
  (save-window-excursion
    (delete-other-windows)
    (with-temp-buffer
      (switch-to-buffer (current-buffer))
      (setq-local truncate-lines t
                  truncate-partial-width-windows t
                  auto-hscroll-mode nil)
      (insert (make-string (* 4 (window-body-width)) ?x))
      (let ((long-end (point))
            (window (selected-window)))
        (insert "\nshort\n")
        (goto-char (point-min))
        (set-window-start window (point-min) t)
        (dolist (partial '(nil t))
          (when partial
            (split-window-right)
            (setq truncate-lines nil)
            (should (truncated-partial-width-window-p window)))
          (dolist (hscroll '(0 7 25))
            (set-window-hscroll window hscroll)
            (redisplay t)
            (should (= hscroll (window-hscroll window)))
            (should (= 1 (count-screen-lines 1 long-end nil window)))
            (let ((edge (+ 1 hscroll (window-body-width window))))
              (pilish-gui-test--check-bounded-screen-lines
               window (list (cons 1 long-end) (cons 1 (point-max))
                            (cons 1 (1- edge)) (cons 1 edge) (cons 1 (1+ edge))
                            (cons 12 long-end) (cons (1+ long-end) (point-max)))))
            (save-restriction
              (narrow-to-region 3 (1- (point-max)))
              (pilish-gui-test--check-bounded-screen-lines
               window (list (cons (point-min) (point-max)) (cons 10 long-end))))))))))

(ert-deftest pilish-gui-test-bounded-thinking-end-preserves-non-tail-reader ()
  (let ((chat (generate-new-buffer " *pi-bounded-thinking-reader*"))
        (input (generate-new-buffer " *pi-bounded-thinking-input*")))
    (unwind-protect
        (save-window-excursion
          (delete-other-windows)
          (switch-to-buffer chat)
          (pilish-chat-mode)
          (setq pilish--thinking-display 'visible)
          (let ((inhibit-read-only t))
            (dotimes (index 150)
              (insert (format "History %03d with enough words to wrap in a narrow reader window.\n"
                              index))))
          (pilish--display-agent-start)
          (pilish--display-thinking-start)
          (pilish--display-thinking-delta "Visible thinking stays visible.\nAnother thought.")
          (let ((inhibit-read-only t))
            (save-excursion
              (goto-char pilish--thinking-marker)
              (pilish--ensure-blank-line-separator)))
          (let* ((reader (selected-window))
                 (input-window (split-window reader -5 'below))
                 (tail (split-window reader nil 'right))
                 (motion (symbol-function 'vertical-motion))
                 (restore (symbol-function 'pilish--restore-window-rewrite-states))
                 (thinking-start (marker-position pilish--thinking-start-marker))
                 (text (buffer-substring-no-properties (point-min) (point-max)))
                 (chars-tick (buffer-chars-modified-tick))
                 requests (restorations 0))
            (set-window-buffer tail chat)
            (with-selected-window tail (goto-char (point-max)) (recenter -1))
            (goto-char (point-min))
            (forward-line 7)
            (recenter 3)
            (set-window-buffer input-window input)
            (select-window input-window)
            (insert "An unsent draft.\nStill here.")
            (goto-char 5)
            (redisplay t)
            (let ((start (window-start reader))
                  (point (window-point reader)))
              (with-current-buffer chat
                (should-not (pilish--window-following-p reader))
                (cl-letf (((symbol-function 'vertical-motion)
                           (lambda (rows &rest args)
                             (push (list rows (car args)) requests)
                             (apply motion rows args)))
                          ((symbol-function 'pilish--restore-window-rewrite-states)
                           (lambda (&rest args)
                             (cl-incf restorations)
                             (apply restore args))))
                  (pilish--display-thinking-end ""))
                (should (= restorations 1))
                (should requests)
                (dolist (request requests)
                  (should (<= (car request)
                              (1+ (window-body-height (cadr request))))))
                (should (equal text (buffer-substring-no-properties
                                     (point-min) (point-max))))
                (should (= chars-tick (buffer-chars-modified-tick)))
                (should (pilish--thinking-block-at-pos thinking-start)))
              (redisplay t)
              (should (= start (window-start reader)))
              (should (= point (window-point reader)))
              (should (eq (selected-window) input-window))
              (should (= (point) 5))
              (should (equal (buffer-string) "An unsent draft.\nStill here."))
              (with-current-buffer chat
                (should-not (pilish--window-following-p reader))
                (should (pilish--window-following-p tail))
                (should (pilish-gui-test--window-substantially-filled-p tail))))))
      (kill-buffer chat)
      (kill-buffer input))))

(ert-deftest pilish-gui-test-scroll-preserved-streaming ()
  "Test scroll position is preserved while a fake stream updates below."
  (pilish-gui-test-with-fresh-session
    (:backend fake :fake-scenario "scrolling-text")
    (pilish-gui-test-send "first turn")
    ;; The fake stream is usually tall enough already, but large frames can make
    ;; the buffer barely non-scrollable.  Top off with dummy lines so the test
    ;; exercises scroll preservation rather than frame geometry.
    (pilish-gui-test-ensure-scrollable)
    (pilish-gui-test-scroll-up 20)
    (should-not (pilish-gui-test-at-end-p))
    (let ((line-before (pilish-gui-test-top-line-number)))
      (should (> line-before 1))
      (pilish-gui-test-send "second turn")
      (should (= line-before (pilish-gui-test-top-line-number)))
      (should (pilish-gui-test-chat-contains "Scroll line 24 for second turn")))))

(ert-deftest pilish-gui-test-wheel-scroll-back-keeps-end-visible ()
  "A wheel scroll back that keeps the end in view stays put while output streams.
Blank rows below the end, as after the chat window grows or
`scroll-margin' recenters it, let a wheel scroll back keep the end and
point visible.  The window must read, not follow."
  (pilish-gui-test-with-fresh-session
    (:backend fake :fake-scenario "scrolling-text")
    (pilish-gui-test-send "first turn")
    (let ((chat (plist-get pilish-gui-test--session :chat-buffer))
          (window (pilish-gui-test-chat-window))
          (mouse-wheel-scroll-amount '(1))
          (mouse-wheel-progressive-speed nil))
      (should (pilish-gui-test-window-point-at-end-p))
      ;; Leave two blank rows below the end.
      (set-window-start window (with-current-buffer chat
                                 (save-excursion
                                   (goto-char (window-start window))
                                   (forward-line 2)
                                   (point))))
      (redisplay t)
      (let ((start (window-start window)))
        (should (pilish-gui-test-window-point-at-end-p))
        (execute-kbd-macro
         (vector `(wheel-up (,window ,start (0 . 0) 0))))
        (redisplay t)
        (with-current-buffer chat
          (should (< (window-start window) start))
          (should (pos-visible-in-window-p (point-max) window))
          (should-not (pilish--window-following-p window))
          (should (pos-visible-in-window-p (window-point window) window))))
      (let ((scrolled (window-start window)))
        (pilish-gui-test-send "second turn")
        (should (= scrolled (window-start window)))
        (should (pilish-gui-test-chat-contains
                 "Scroll line 24 for second turn"))))))

(defun pilish-gui-test--expected-row-height (window)
  "Return WINDOW's expected canonical row height in pixels from Emacs primitives."
  (let* ((buf (window-buffer window))
         (frame (window-frame window))
         (char-h (frame-char-height frame))
         (spacing (or (buffer-local-value 'line-spacing buf)
                      (default-value 'line-spacing)
                      (frame-parameter frame 'line-spacing))))
    (max 1 (+ char-h
              (cond
               ((and (integerp spacing) (>= spacing 0)) spacing)
               ((and (floatp spacing) (>= spacing 0))
                (truncate (+ (* char-h spacing) 0.5)))
               (t 0))))))

(defun pilish-gui-test--tail-margin-rows (window &optional row-height)
  "Return WINDOW's expected scroll-margin rows from Emacs primitives.
Optional ROW-HEIGHT overrides the canonical line pixel height."
  (let ((sm (buffer-local-value 'scroll-margin (window-buffer window))))
    (if (<= sm 0)
        0
      (let* ((line-h (or row-height
                         (pilish-gui-test--expected-row-height window)))
             (rows (/ (window-body-height window t) (max 1 line-h)))
             (ratio (if (floatp maximum-scroll-margin)
                        (min 0.5 (max 0.0 maximum-scroll-margin))
                      0.25)))
        (max 0 (min sm (/ (1- rows) 2) (truncate (* rows ratio))))))))

(defun pilish-gui-test--call-with-tail-buffer (name margin fn &optional chat-mode)
  "Run FN in a fresh single-window buffer NAME with scroll-margin MARGIN.
When CHAT-MODE is non-nil, enable `pilish-chat-mode' first."
  (let ((scroll-margin margin)
        (maximum-scroll-margin 0.25)
        (buf (generate-new-buffer name)))
    (unwind-protect
        (save-window-excursion
          (delete-other-windows)
          (switch-to-buffer buf)
          (when chat-mode
            (pilish-chat-mode))
          (redisplay t)
          (funcall fn (selected-window)))
      (when (buffer-live-p buf)
        (with-current-buffer buf (set-buffer-modified-p nil))
        (kill-buffer buf)))))

(ert-deftest pilish-gui-test-tail-stays-filled-with-scroll-margin ()
  "A following chat stays filled after each turn with a `scroll-margin'."
  (let ((scroll-margin 2)
        (maximum-scroll-margin 0.25))
    (pilish-gui-test-with-fresh-session
      (:backend fake :fake-scenario "scrolling-text")
      (pilish-gui-test-ensure-scrollable)
      (dolist (prompt '("first turn" "second turn" "third turn"))
        (pilish-gui-test-send prompt)
        (redisplay t)
        (let* ((window (pilish-gui-test-chat-window))
               (body (window-body-height window))
               (margin (pilish-gui-test--tail-margin-rows window)))
          (should (> margin 0))
          (with-current-buffer (window-buffer window)
            (should (pilish--window-following-p window))
            (should (= (count-screen-lines (window-start window) (point-max)
                                           t window)
                       (- body margin)))))))))

(ert-deftest pilish-gui-test-tail-stays-filled-with-line-spacing-and-scroll-margin ()
  "A following chat with `line-spacing' stays filled above `scroll-margin'."
  (let ((scroll-margin 2)
        (maximum-scroll-margin 0.25)
        (width (frame-width))
        (height (frame-height)))
    (unwind-protect
        (progn
          (set-frame-size nil (max width 80) (max height 39))
          (sit-for 0.1)
          (pilish-gui-test-with-fresh-session
            (:backend fake :fake-scenario "scrolling-text")
            (let ((window (pilish-gui-test-chat-window)))
              (with-current-buffer (window-buffer window)
                (setq-local line-spacing 1))
              (pilish-gui-test-ensure-scrollable)
              (redisplay t)
              (let* ((body-rows (window-body-height window))
                     (row-h (pilish-gui-test--expected-row-height window))
                     (visible-rows (/ (window-body-height window t) row-h))
                     (margin (pilish-gui-test--tail-margin-rows window row-h))
                     (expected-rows (- visible-rows margin)))
                (should (= margin scroll-margin))
                (should (< visible-rows body-rows))
                (dolist (prompt '("first turn" "second turn" "third turn"))
                  (pilish-gui-test-send prompt)
                  (redisplay t)
                  (with-current-buffer (window-buffer window)
                    (should (pilish--window-following-p window))
                    (should (pos-visible-in-window-p (point-max) window))
                    (should (= expected-rows
                               (count-screen-lines (window-start window)
                                                   (point-max) t window)))))))))
      (set-frame-size nil width height)
      (sit-for 0.1))))

(ert-deftest pilish-gui-test-restore-tail-window-uses-target-frame-metrics ()
  "Tail restoration and tail-fit checks use target frame metrics and buffer-local margin."
  (let ((scroll-margin 0)
        (maximum-scroll-margin 0.25)
        (target-frame (selected-frame))
        target-buffer other-buffer target-window other-frame)
    (unwind-protect
        (save-window-excursion
          (delete-other-windows)
          (setq target-buffer (generate-new-buffer " *pilish-gui-target-frame*")
                other-buffer (generate-new-buffer " *pilish-gui-other-frame*"))
          (switch-to-buffer target-buffer)
          (setq-local scroll-margin 2)
          (setq target-window (selected-window))
          (redisplay t)
          (let* ((body (window-body-height target-window))
                 (margin (pilish-gui-test--tail-margin-rows target-window))
                 (expected-rows (- body margin))
                 (total-lines (max 100 (* 3 body)))
                 (height-attr (face-attribute 'default :height target-frame))
                 (base-height (if (integerp height-attr) height-attr 100))
                 (other-height (max 400 (* base-height (max 4 (1+ (/ body 5))))))
                 (test-vscroll (min 7 (max 1 (/ (frame-char-height target-frame) 2)))))
            (should (display-graphic-p target-frame))
            (should (= margin 2))
            (dotimes (i total-lines) (insert (format "line %03d\n" i)))
            (redisplay t)
            (let* ((saved-point (save-excursion
                                  (goto-char (point-min))
                                  (forward-line 10)
                                  (point)))
                   (candidate (save-excursion
                                (goto-char (point-max))
                                (forward-line (- expected-rows))
                                (point)))
                   (narrow-beg (save-excursion
                                 (goto-char (point-min))
                                 (forward-line 5)
                                 (point)))
                   (narrow-end (save-excursion
                                 (goto-char (point-max))
                                 (forward-line -5)
                                 (point))))
              (setq other-frame (make-frame '((width . 80) (height . 22))))
              (select-frame other-frame)
              (switch-to-buffer other-buffer)
              (insert "other frame buffer\n")
              (set-face-attribute 'default other-frame :height other-height)
              (redisplay t)
              (should (= scroll-margin 0))
              (should (> (frame-char-height other-frame)
                         (frame-char-height target-frame)))
              (should (< (truncate (* (/ (window-body-height target-window t)
                                         (frame-char-height other-frame))
                                      maximum-scroll-margin))
                         margin))
              (let ((other-window (selected-window)))
                (with-current-buffer target-buffer
                  (save-restriction
                    (narrow-to-region narrow-beg narrow-end)
                    (let* ((win-start (save-excursion
                                        (goto-char (point-min))
                                        (forward-line 2)
                                        (point)))
                           (win-point (save-excursion
                                        (goto-char (point-min))
                                        (forward-line 4)
                                        (point)))
                           (buf-point (save-excursion
                                        (goto-char (point-min))
                                        (forward-line 6)
                                        (point)))
                           (fit-start (save-excursion
                                        (goto-char (point-max))
                                        (forward-line (- 1 expected-rows))
                                        (point)))
                           (overflow-start (save-excursion
                                             (goto-char (point-max))
                                             (forward-line (- expected-rows))
                                             (point)))
                           saved-vscroll)
                      (goto-char buf-point)
                      (set-window-start target-window win-start t)
                      (set-window-point target-window win-point)
                      (set-window-vscroll target-window test-vscroll t)
                      (setq saved-vscroll (window-vscroll target-window t))
                      (should (buffer-narrowed-p))
                      (should (> saved-vscroll 0))
                      (should (= (pilish--screen-line-start
                                  target-window (point-max))
                                 (point-max)))
                      (should (< overflow-start fit-start (point-max)))
                      (with-current-buffer other-buffer
                        (goto-char (point-min))
                        (dolist (case (list (cons fit-start t)
                                            (cons overflow-start nil)))
                          (should (eq (not (null (pilish--window-tail-fits-p
                                                  target-window (car case))))
                                      (cdr case)))
                          (should (eq (selected-frame) other-frame))
                          (should (eq (selected-window) other-window))
                          (should (eq (current-buffer) other-buffer))
                          (should (= (point) (point-min)))
                          (with-current-buffer target-buffer
                            (should (= (point) buf-point))
                            (should (= (window-start target-window) win-start))
                            (should (= (window-point target-window) win-point))
                            (should (buffer-narrowed-p))
                            (should (= (point-min) narrow-beg))
                            (should (= (point-max) narrow-end))
                            (should (= (window-vscroll target-window t)
                                       saved-vscroll))))))
                    (set-window-vscroll target-window 0 t))
                  (goto-char saved-point))
                (with-current-buffer other-buffer
                  (pilish--restore-tail-window target-window candidate)
                  (should (eq (selected-frame) other-frame))
                  (should (eq (selected-window) other-window))
                  (should (eq (current-buffer) other-buffer)))
                (with-current-buffer target-buffer
                  (should (= (point) saved-point))
                  (should (= (window-point target-window) (point-max))))
                (select-frame target-frame)
                (select-window target-window)
                (let ((start-before (window-start target-window)))
                  (redisplay t)
                  (with-current-buffer target-buffer
                    (should (= (window-start target-window) start-before))
                    (should (pos-visible-in-window-p (point-max) target-window))
                    (should (= expected-rows
                               (count-screen-lines (window-start target-window)
                                                   (point-max) t target-window)))))
                (select-frame other-frame)
                (select-window other-window)
                (with-current-buffer other-buffer
                  (erase-buffer)
                  (setq-local line-spacing nil)
                  (setq-local scroll-margin 2)
                  (dotimes (i 80) (insert (format "spaced %02d\n" i)))
                  (set-face-attribute 'default other-frame :height (* base-height 2))
                  (redisplay t)
                  (set-frame-parameter other-frame 'line-spacing 0.5)
                  (redisplay t)
                  (set-face-attribute 'default other-frame :height base-height)
                  (goto-char (point-max))
                  (redisplay t)
                  (let* ((small-char-h (frame-char-height other-frame))
                         (frozen-row-h (line-pixel-height))
                         (naive-row-h (+ small-char-h
                                         (truncate (+ (* small-char-h 0.5) 0.5))))
                         (frozen-visible (/ (window-body-height other-window t)
                                            frozen-row-h))
                         (frozen-margin (pilish-gui-test--tail-margin-rows
                                         other-window frozen-row-h))
                         (frozen-expected (- frozen-visible frozen-margin)))
                    (should (floatp (frame-parameter other-frame 'line-spacing)))
                    (should (> frozen-row-h naive-row-h))
                    (should (> frozen-margin 0))
                    (pilish--restore-tail-window other-window (point-min))
                    (let ((start-before (window-start other-window)))
                      (redisplay t)
                      (should (= (window-start other-window) start-before))
                      (should (= (window-point other-window) (point-max)))
                      (should (pos-visible-in-window-p (point-max) other-window))
                      (should (= (count-screen-lines (window-start other-window)
                                                     (point-max) t other-window)
                                 frozen-expected)))))))))
      (when (frame-live-p other-frame)
        (delete-frame other-frame))
      (when (buffer-live-p other-buffer)
        (kill-buffer other-buffer))
      (when (buffer-live-p target-buffer)
        (kill-buffer target-buffer))
      (when (frame-live-p target-frame)
        (select-frame target-frame)))))

(ert-deftest pilish-gui-test-restore-tail-window-tall-nonempty-final-row ()
  "Tail restoration stays stable and filled with a tall nonempty final row."
  (pilish-gui-test--call-with-tail-buffer
   " *pilish-gui-tall-final*" 2
   (lambda (window)
     (let* ((body (window-body-height window))
            (margin (pilish-gui-test--tail-margin-rows window))
            (char-h (frame-char-height (window-frame window)))
            (body-px (window-body-height window t))
            final-start)
       (should (= margin scroll-margin))
       (dotimes (i (max 50 (* 3 body)))
         (insert (format "line %03d\n" i)))
       (setq final-start (point))
       (insert "TALL FINAL LINE")
       (put-text-property final-start (point) 'face '(:height 4.0))
       (goto-char (point-max))
       (redisplay t)
       (let* ((end-h (cdr (window-text-pixel-size
                           window final-start (point-max))))
              (max-y (max 0 (- body-px (* margin char-h) end-h)))
              (expected-rows (1+ (/ max-y char-h)))
              (candidate (save-excursion
                           (goto-char (point-max))
                           (forward-line (- 1 (- body margin)))
                           (point))))
         (should (> end-h (* 2 char-h)))
         (pilish--restore-tail-window window candidate)
         (let ((start-before (window-start window)))
           (redisplay t)
           (should (pos-visible-in-window-p (point-max) window))
           (should (= (point-max) (window-point window)))
           (should (= start-before (window-start window)))
           (should (>= (count-screen-lines (window-start window)
                                           (point-max) t window)
                       (max 2 (1- expected-rows))))))))))

(ert-deftest pilish-gui-test-restore-tail-window-long-line-with-scroll-margin ()
  "Tail restoration stays stable and filled after a 60,000-character line."
  (pilish-gui-test--call-with-tail-buffer
   " *pilish-gui-long-line*" 2
   (lambda (window)
     (setq-local line-spacing 1)
     (redisplay t)
     (let* ((body (window-body-height window))
            (row-h (pilish-gui-test--expected-row-height window))
            (visible-rows (/ (window-body-height window t) row-h))
            (margin (pilish-gui-test--tail-margin-rows window row-h))
            (expected-rows (- visible-rows margin)))
       (should (> margin 0))
       (dotimes (i 80) (insert (format "line %03d\n" i)))
       (insert (make-string 60000 ?x) "\n")
       (dotimes (i (max 20 (+ body 5)))
         (insert (format "tail %02d\n" i)))
       (goto-char (point-max))
       (redisplay t)
       (pilish--restore-tail-window window (point-min))
       (let ((start-before (window-start window)))
         (redisplay t)
         (should (pos-visible-in-window-p (point-max) window))
         (should (= (point-max) (window-point window)))
         (should (= start-before (window-start window)))
         (should (= (count-screen-lines (window-start window)
                                        (point-max) t window)
                    expected-rows)))))))

(ert-deftest pilish-gui-test-append-tall-row-with-top-scroll-margin ()
  "Appending after a tall display row stays stable with a top `scroll-margin'."
  (dolist (kind '(valid-band straddles-band too-tall))
    (pilish-gui-test--call-with-tail-buffer
     " *pilish-gui-tall-top-margin*" 4
     (lambda (window)
       (let* ((inhibit-read-only t)
              (body-px (window-body-height window t))
              (hdr-px (window-header-line-height window))
              (line-h (pilish-gui-test--expected-row-height window))
              (margin (pilish-gui-test--tail-margin-rows window line-h))
              (min-y (* margin line-h))
              (full-max-y (- body-px line-h))
              (max-y (- full-max-y min-y))
              (tall-px
               (pcase kind
                 ('valid-band (- max-y (* 2 line-h)))
                 ('straddles-band (- (+ max-y (/ min-y 2)) line-h))
                 ('too-tall (+ body-px hdr-px line-h))))
              tall-start after-tall-start)
         (should (>= min-y (* 2 line-h)))
         (dotimes (i 50)
           (insert (format "line %02d\n" i)))
         (setq tall-start (point))
         (insert (propertize
                  "X" 'display
                  `(space :width 10 :ascent 100 :height (,tall-px)))
                 "\n")
         (setq after-tall-start (point))
         (goto-char (point-max))
         (redisplay t)
         (should (pilish--window-following-p window))
         (pilish--append-to-chat "last\n")
         (let* ((end (point-max))
                (end-bol (pilish--screen-line-start window end))
                (start-before (window-start window))
                (tall-y (pilish--pixel-span-height-up-to
                         window tall-start end-bol (+ body-px hdr-px (* 4 line-h))))
                (after-y (pilish--pixel-span-height-up-to
                          window after-tall-start end-bol (1+ body-px))))
           (should (< after-y min-y))
           (pcase kind
             ('valid-band (should (<= min-y tall-y max-y)))
             ('straddles-band (should (and (> tall-y max-y)
                                           (<= tall-y full-max-y))))
             ('too-tall (should (> tall-y (+ body-px hdr-px)))))
           (redisplay t)
           (let* ((start-after (window-start window))
                  (y-top (pilish--pixel-span-height-up-to
                          window start-after end-bol (1+ body-px))))
             (should (equal (list kind start-before)
                            (list kind start-after)))
             (should (= (window-point window) end))
             (should (pos-visible-in-window-p end window))
             (pcase kind
               ('valid-band
                (should (<= min-y y-top max-y)))
               ('straddles-band
                (should (= start-after tall-start))
                (should (and (> y-top max-y) (<= y-top full-max-y))))
               ('too-tall
                (should (= start-after end-bol))))))))
     t)))

(ert-deftest pilish-gui-test-restore-tail-window-display-at-end-bol-with-scroll-margin ()
  "Display properties at `end-bol' must not inflate span measurement."
  (dolist (kind '(svg space display-string))
    (pilish-gui-test--call-with-tail-buffer
     " *pilish-gui-display-end-bol*" 2
     (lambda (window)
       (let* ((line-h (pilish-gui-test--expected-row-height window))
              (body-px (window-body-height window t))
              (margin (pilish-gui-test--tail-margin-rows window line-h))
              (margin-px (* margin line-h))
              (available (- body-px margin-px))
              (svg-px (min 120 (max (* 4 line-h) (- available (* 6 line-h)))))
              (space-px (max (1+ (* 6 line-h)) (- available (* 6 line-h))))
              end-bol)
         (should (> margin-px 0))
         (should (> available (* 10 line-h)))
         (dotimes (i 60)
           (insert (format "line %02d\n" i)))
         (setq end-bol (point))
         (pcase kind
           ('svg
            (should (image-type-available-p 'svg))
            (let ((svg (format "<svg xmlns=\"http://www.w3.org/2000/svg\" width=\"100\" height=\"%d\"><rect width=\"100\" height=\"%d\" fill=\"red\"/></svg>"
                               svg-px svg-px)))
              (insert (propertize " " 'display (create-image svg 'svg t)))))
           ('space
            (insert (propertize
                     "X" 'display
                     `(space :width 10 :ascent 100 :height (,space-px)))))
           ('display-string
            (insert (propertize "X" 'display "FINAL-DISPLAY"))))
         (goto-char (point-max))
         (redisplay t)
         (let* ((end-h (cdr (window-text-pixel-size window end-bol (point-max))))
                (max-y (max 0 (- body-px margin-px end-h)))
                (expected-rows (1+ (/ max-y line-h))))
           (pcase kind
             ('svg (should (= end-h svg-px)))
             ('space
              (should (= end-h space-px))
              (should (> end-h max-y)))
             ('display-string (should (>= end-h line-h))))
           (should (>= expected-rows 6))
           (pilish--restore-tail-window window (point-min))
           (let ((start-before (window-start window)))
             (redisplay t)
             (should (equal (list kind start-before)
                            (list kind (window-start window))))
             (should (= (window-point window) (point-max)))
             (should (pos-visible-in-window-p (point-max) window))
             (should (equal (list kind
                                  (count-screen-lines
                                   (window-start window) (point-max)
                                   t window))
                            (list kind expected-rows)))
             (pilish--restore-tail-window window start-before)
             (should (equal (list kind start-before)
                            (list kind (window-start window)))))))))))

(ert-deftest pilish-gui-test-restore-tail-window-candidate-slack-display-string-with-scroll-margin ()
  "A display string at candidate START must not inflate prior-row slack measurement."
  (pilish-gui-test--call-with-tail-buffer
   " *pilish-gui-slack-display*" 2
   (lambda (window)
     (let* ((line-h (pilish-gui-test--expected-row-height window))
            (body (window-body-height window))
            (margin (pilish-gui-test--tail-margin-rows window line-h))
            (target-rows (- body margin)))
       (should (= margin scroll-margin))
       (dotimes (i (max 50 (* 3 body)))
         (insert (format "line %03d\n" i)))
       (let* ((end (point-max))
              (geom (pilish--measure-tail-geometry window))
              (end-bol (pilish--tail-geometry-end-bol geom))
              (max-y (pilish--tail-geometry-max-y geom))
              (cand (save-excursion
                      (goto-char end-bol)
                      (forward-line (- 2 target-rows))
                      (point)))
              (prev (save-excursion
                      (goto-char cand)
                      (forward-line -1)
                      (point))))
         (should (= end-bol end))
         (put-text-property cand (1+ cand) 'display "DISPLAY-AT-START")
         (redisplay t)
         (let ((y-top (pilish--pixel-span-height-up-to
                       window cand end-bol (1+ max-y))))
           (should (= (- max-y y-top) line-h)))
         (should (= (pilish--pixel-span-height-up-to
                     window prev cand (1+ line-h))
                    line-h))
         (should-not (pilish--tail-start-keep-p window cand geom))
         (pilish--restore-tail-window window cand)
         (let ((start-before (window-start window)))
           (redisplay t)
           (should (= start-before (window-start window)))
           (should (= (window-point window) end))
           (should (pos-visible-in-window-p end window))
           (should (= (count-screen-lines (window-start window) end
                                          t window)
                      target-rows))))))))

(ert-deftest pilish-gui-test-restore-tail-window-wrapped-final-line-wrap-prefix-with-scroll-margin ()
  "A wrapped final line with `wrap-prefix' must not add an extra row to span height."
  (pilish-gui-test--call-with-tail-buffer
   " *pilish-gui-wrap-prefix-tail*" 2
   (lambda (window)
     (let* ((line-h (pilish-gui-test--expected-row-height window))
            (body-w (window-body-width window))
            (body-h (window-body-height window))
            (margin (pilish-gui-test--tail-margin-rows window line-h))
            (expected-rows (- body-h margin))
            (prior-lines 3)
            span-start end-bol)
       (should (= margin scroll-margin))
       (dotimes (i (max 40 (* 2 body-h)))
         (insert (format "line %03d\n" i)))
       (setq span-start (save-excursion
                          (forward-line (- prior-lines))
                          (point)))
       (insert (propertize (make-string (+ body-w 20) ?a)
                           'wrap-prefix ">> "))
       (goto-char (point-max))
       (redisplay t)
       (setq end-bol (pilish--screen-line-start window (point-max)))
       (should (< (line-beginning-position) end-bol (point-max)))
       (should (= (pilish--pixel-span-height-up-to
                   window span-start end-bol (* (+ prior-lines 3) line-h))
                  (* (1+ prior-lines) line-h)))
       (pilish--restore-tail-window window (point-min))
       (let ((start-before (window-start window)))
         (redisplay t)
         (should (= start-before (window-start window)))
         (should (= (window-point window) (point-max)))
         (should (pos-visible-in-window-p (point-max) window))
         (should (= (count-screen-lines (window-start window) (point-max)
                                        t window)
                    expected-rows)))))))

(ert-deftest pilish-gui-test-window-tail-fits-near-fit-trailing-display-with-scroll-margin ()
  "A near-fit answer ending in display content must report fitting and preserve state."
  (pilish-gui-test--call-with-tail-buffer
   " *pilish-gui-near-fit-display*" 2
   (lambda (window)
     (let* ((body (window-body-height window))
            (margin (pilish-gui-test--tail-margin-rows window))
            (target-rows (- body margin))
            narrow-beg ans-start overflow-start)
       (should (= margin scroll-margin))
       (dotimes (i 10)
         (insert (format "earlier %02d\n" i)))
       (setq narrow-beg (save-excursion
                          (goto-char (point-min))
                          (forward-line 3)
                          (point)))
       (setq overflow-start (save-excursion
                              (forward-line -1)
                              (point)))
       (setq ans-start (point))
       (dotimes (i (1- target-rows))
         (insert (format "answer %02d\n" i)))
       (insert (propertize "receipt" 'display "DONE · 1.2s"))
       (goto-char (point-max))
       (redisplay t)
       (save-restriction
         (narrow-to-region narrow-beg (point-max))
         (let ((saved-point (point-max))
               (saved-start (window-start window))
               (saved-wpt (window-point window)))
           (goto-char saved-point)
           (should (pilish--window-tail-fits-p window ans-start))
           (should (pilish--answer-visible-p window ans-start))
           (should-not (pilish--window-tail-fits-p window overflow-start))
           (should-not (pilish--answer-visible-p window overflow-start))
           (should (buffer-narrowed-p))
           (should (= (point-min) narrow-beg))
           (should (= (point-max) saved-point))
           (should (= (point) saved-point))
           (should (= (window-start window) saved-start))
           (should (= (window-point window) saved-wpt))))))))

(ert-deftest pilish-gui-test-restore-tail-window-tall-final-row-multi-row-no-band-with-scroll-margin ()
  "A tall final row with `0 <= max-y < min-y <= full-max-y' keeps multi-row context."
  (dolist (kind '(positive-max-y zero-max-y overflow-above))
    (pilish-gui-test--call-with-tail-buffer
     " *pilish-gui-tall-final-no-band*" 4
     (lambda (window)
       (let* ((line-h (pilish-gui-test--expected-row-height window))
              (body-px (window-body-height window t))
              (margin-rows (pilish-gui-test--tail-margin-rows window line-h))
              (min-y (* margin-rows line-h))
              (tall-px (pcase kind
                         ('positive-max-y (- body-px min-y line-h))
                         ('zero-max-y (- body-px min-y))
                         ('overflow-above (- body-px min-y))))
              (tall-above-px (max (1+ (/ min-y 2))
                                  (- min-y (/ line-h 2))))
              end-bol)
         (should (= margin-rows scroll-margin))
         (should (> tall-px min-y))
         (dotimes (i 50)
           (insert (format "line %02d\n" i)))
         (when (eq kind 'overflow-above)
           (dotimes (_ 4)
             (insert (propertize
                      "M" 'display
                      `(space :width 10 :ascent 100
                              :height (,tall-above-px)))
                     "\n")))
         (setq end-bol (point))
         (insert (propertize
                  "X" 'display
                  `(space :width 10 :ascent 100 :height (,tall-px))))
         (goto-char (point-max))
         (redisplay t)
         (let* ((end-h (cdr (window-text-pixel-size window end-bol (point-max))))
                (full-max-y (max 0 (- body-px end-h)))
                (max-y (max 0 (- full-max-y min-y)))
                (expected-rows (if (eq kind 'overflow-above)
                                   1
                                 (1+ margin-rows))))
           (should (= end-h tall-px))
           (pcase kind
             ('positive-max-y
              (should (and (> max-y 0) (< max-y min-y) (< min-y full-max-y))))
             ((or 'zero-max-y 'overflow-above)
              (should (= max-y 0))
              (should (= full-max-y min-y))))
           (pilish--restore-tail-window window (point-min))
           (let ((start-before (window-start window)))
             (redisplay t)
             (let* ((start-after (window-start window))
                    (rows (count-screen-lines
                           start-after (point-max) t window))
                    (y-top (pilish--pixel-span-height-up-to
                            window start-after end-bol (1+ body-px))))
               (should (equal (list kind start-before)
                              (list kind start-after)))
               (should (= (window-point window) (point-max)))
               (should (pos-visible-in-window-p (point-max) window))
               (should (equal (list kind rows)
                              (list kind expected-rows)))
               (if (eq kind 'overflow-above)
                   (should (= start-after end-bol))
                 (should (<= min-y y-top full-max-y)))
               (pilish--restore-tail-window window start-after)
               (should (equal (list kind start-after)
                              (list kind (window-start window))))))))))))

(ert-deftest pilish-gui-test-restore-tail-window-invisible-prefix-and-overshoot-with-scroll-margin ()
  "Tail-local alignment normalizes invisible/display prefixes and recovers from overshoot."
  (dolist (kind '(invisible display-empty))
    (pilish-gui-test--call-with-tail-buffer
     " *pilish-gui-invis-prefix*" 2
     (lambda (window)
       (dotimes (i 60)
         (let ((p0 (point)))
           (insert (format "#### heading %02d\n" i))
           (pcase kind
             ('invisible
              (overlay-put (make-overlay p0 (+ p0 5)) 'invisible t))
             ('display-empty
              (put-text-property p0 (+ p0 5) 'display "")))))
       (goto-char (point-max))
       (redisplay t)
       (pilish--restore-tail-window window (point-min))
       (let ((start (window-start window)))
         (should (= start (pilish--screen-line-start window start)))
         (redisplay t)
         (should (equal (list kind start) (list kind (window-start window))))
         (should (= (window-point window) (point-max)))
         (should (pos-visible-in-window-p (point-max) window))
         (should (pilish--tail-start-keep-p
                  window start (pilish--measure-tail-geometry window)))
         (pilish--restore-tail-window window start)
         (should (= (window-start window) start))))))
  (pilish-gui-test--call-with-tail-buffer
   " *pilish-gui-invis-noband*" 4
   (lambda (window)
     (let* ((line-h (pilish-gui-test--expected-row-height window))
            (margin (pilish-gui-test--tail-margin-rows window line-h))
            (body-px (window-body-height window t))
            (tall-px (- body-px (* (1+ margin) line-h)))
            end-bol)
       (should (= margin scroll-margin))
       (dotimes (i 30) (insert (format "line %02d\n" i)))
       (dotimes (i 12)
         (let ((p0 (point)))
           (insert (format "**bold %02d**\n" i))
           (overlay-put (make-overlay p0 (+ p0 2)) 'invisible t)))
       (setq end-bol (point))
       (insert (propertize
                "X" 'display
                `(space :width 10 :ascent 100 :height (,tall-px))))
       (goto-char (point-max))
       (redisplay t)
       (pilish--restore-tail-window window (point-min))
       (let ((start (window-start window)))
         (should (< start end-bol))
         (should (= start (pilish--screen-line-start window start)))
         (redisplay t)
         (should (= start (window-start window)))
         (should (= (window-point window) (point-max)))
         (should (pos-visible-in-window-p (point-max) window))))))
  (pilish-gui-test--call-with-tail-buffer
   " *pilish-gui-overshoot*" 2
   (lambda (window)
     (let ((orig-pixel-size (symbol-function 'window-text-pixel-size))
           (probes nil)
           long-line-start)
       (dotimes (i 40) (insert (format "head %02d\n" i)))
       (setq long-line-start (point))
       (insert (make-string 60000 ?x) "\n")
       (dotimes (_ 6)
         (insert (propertize
                  "T" 'display
                  '(space :width 10 :ascent 100 :height (90)))
                 "\n"))
       (dotimes (i 3) (insert (format "tail %02d\n" i)))
       (goto-char (point-max))
       (redisplay t)
       (cl-letf (((symbol-function 'window-text-pixel-size)
                  (lambda (win from to &rest rest)
                    (push from probes)
                    (apply orig-pixel-size win from to rest))))
         (pilish--restore-tail-window window nil))
       (let ((start (window-start window)))
         (should probes)
         (should (<= (length probes) 12))
         (should-not (cl-some (lambda (pos) (< pos long-line-start)) probes))
         (should (= start (pilish--screen-line-start window start)))
         (redisplay t)
         (should (= start (window-start window)))
         (should (= (window-point window) (point-max)))
         (should (pos-visible-in-window-p (point-max) window))
         (should (pilish--tail-start-keep-p
                  window start (pilish--measure-tail-geometry window)))
         (pilish--restore-tail-window window start)
         (should (= (window-start window) start)))))))

(ert-deftest pilish-gui-test-scroll-preserved-tool-use ()
  "Test scroll position is preserved while fake tool output arrives."
  (pilish-gui-test-with-fresh-session
    (:backend fake :fake-scenario "tool-read")
    ;; The helper provides three window heights of content.  Scroll one,
    ;; not a fixed 20 lines that reaches the beginning in a short window.
    (pilish-gui-test-ensure-scrollable)
    (pilish-gui-test-scroll-up
     (window-body-height (pilish-gui-test-chat-window)))
    (should-not (pilish-gui-test-at-end-p))
    (let ((line-before (pilish-gui-test-top-line-number)))
      (should (> line-before 1))
      (pilish-gui-test-send "Use the fake read tool")
      (should (= line-before (pilish-gui-test-top-line-number)))
      (should (pilish-gui-test-chat-contains "fake tool output")))))

(ert-deftest pilish-gui-test-submit-returns-chat-to-end ()
  "With `pilish-jump-to-end-on-submit', \\`C-c C-c' follows the new reply.
Typing leaves the scrolled-back chat alone; input keeps focus."
  (let ((pilish-jump-to-end-on-submit t))
    (pilish-gui-test-with-fresh-session
      (:backend fake :fake-scenario "scrolling-text")
      (pilish-gui-test-send "first turn")
      (pilish-gui-test-ensure-scrollable)
      (pilish-gui-test-scroll-up 20)
      (should-not (pilish-gui-test-at-end-p))
      (let ((line-before (pilish-gui-test-top-line-number))
            (input-window (pilish-gui-test-input-window)))
        (should (> line-before 1))
        (select-window input-window)
        (execute-kbd-macro "second turn")
        (redisplay t)
        (should (= line-before (pilish-gui-test-top-line-number)))
        (pilish-gui-test--large-evidence
         "submit-draft-while-reading"
         (list :top-line (pilish-gui-test-top-line-number)
               :at-end (pilish-gui-test-at-end-p)))
        (execute-kbd-macro (kbd "C-c C-c"))
        (should (eq (selected-window) input-window))
        (should (pilish-gui-test-window-point-at-end-p))
        (should (pilish-gui-test-wait-for-idle))
        (should (pilish-gui-test-wait-for-chat-settled))
        (redisplay t)
        (should (pilish-gui-test-chat-contains "Scroll line 24 for second turn"))
        (should (pilish-gui-test-at-end-p))
        (should (eq (selected-window) input-window))
        (should (string-empty-p (with-current-buffer (window-buffer input-window)
                                  (buffer-string))))
        (pilish-gui-test--large-evidence
         "submit-returned-to-end"
         (list :top-line (pilish-gui-test-top-line-number)
               :at-end (pilish-gui-test-at-end-p)
               :input-selected (eq (selected-window) input-window)))))))

(ert-deftest pilish-gui-test-busy-submit-returns-chat-to-end-with-scroll-margin ()
  "With `pilish-jump-to-end-on-submit', busy \\`C-c C-c' stays filled above margin.
When a queued follow-up is accepted without an immediate chat append,
positive buffer-local `scroll-margin' and `line-spacing' must not leave
`point-max' inside the bottom margin where the next redisplay half fills
the chat window."
  (let ((pilish-jump-to-end-on-submit t)
        (scroll-margin 0)
        (maximum-scroll-margin 0.25)
        (long-line-threshold 200)
        (width (frame-width))
        (height (frame-height)))
    (unwind-protect
        (progn
          (set-frame-size nil (max width 80) (max height 39))
          (sit-for 0.1)
          (pilish-gui-test-with-fresh-session
            (:backend fake :fake-scenario "prompt-lifecycle"
                      :fake-extra-args ("--pre-start-delay-ms=3000"))
            (let* ((chat-buf (plist-get pilish-gui-test--session :chat-buffer))
                   (input-buf (plist-get pilish-gui-test--session :input-buffer))
                   (proc (plist-get pilish-gui-test--session :process))
                   (chat-window (pilish-gui-test-chat-window))
                   (input-window (pilish-gui-test-input-window)))
              (select-window input-window)
              (execute-kbd-macro "first turn")
              (execute-kbd-macro (kbd "C-c C-c"))
              (should (pilish-test-wait-until
                       (lambda ()
                         (pilish-gui-test-chat-contains "first turn"))
                       pilish-test-gui-timeout pilish-test-poll-interval proc))
              (should (eq (buffer-local-value 'pilish--status chat-buf) 'sending))
              (with-current-buffer chat-buf
                (setq-local scroll-margin 2)
                (setq-local line-spacing 1)
                (let ((inhibit-read-only t)
                      (body-rows (window-body-height chat-window)))
                  (goto-char (point-max))
                  (insert "\n\n")
                  (dotimes (i 40)
                    (insert (format "head %02d\n" i)))
                  (insert (make-string 500 ?x) "\n")
                  (dotimes (i (max 40 (+ body-rows 15)))
                    (insert (format "tail %02d\n" i))))
                (set-window-start chat-window (point-min))
                (set-window-point chat-window (point-min)))
              (redisplay t)
              (should-not (pilish-gui-test-at-end-p))
              (let* ((body-rows (window-body-height chat-window))
                     (row-h (pilish-gui-test--expected-row-height chat-window))
                     (visible-rows (/ (window-body-height chat-window t) row-h))
                     (margin (pilish-gui-test--tail-margin-rows chat-window row-h))
                     (expected-rows (- visible-rows margin))
                     (end-before (with-current-buffer chat-buf (point-max))))
                (should (= margin 2))
                (should (< visible-rows body-rows))
                (select-window input-window)
                (execute-kbd-macro "queued follow-up")
                (execute-kbd-macro (kbd "C-c C-c"))
                (should (eq (selected-window) input-window))
                (should (string-empty-p (with-current-buffer input-buf
                                          (buffer-string))))
                (should (equal (buffer-local-value 'pilish--followup-queue chat-buf)
                               '("queued follow-up")))
                (should (eq (buffer-local-value 'pilish--status chat-buf) 'sending))
                (should (= (with-current-buffer chat-buf (point-max)) end-before))
                (let ((start-before (window-start chat-window)))
                  (with-current-buffer chat-buf
                    (redisplay t)
                    (should (eq (selected-window) input-window))
                    (should (= (window-point chat-window) (point-max)))
                    (should (pos-visible-in-window-p (point-max) chat-window))
                    (should (equal (list :start (window-start chat-window)
                                         :rows (count-screen-lines
                                                (window-start chat-window)
                                                (point-max) t chat-window))
                                   (list :start start-before
                                         :rows expected-rows)))
                    (should (pilish--window-following-p chat-window))))))))
      (set-frame-size nil width height)
      (sit-for 0.1))))

(ert-deftest pilish-gui-test-tool-streaming-preserves-point-after-block ()
  "Tool growth and contraction keep point on text after the block."
  (let ((buf (get-buffer-create "*pi-gui-tool-point-stability*")))
    (unwind-protect
        (progn
          (switch-to-buffer buf)
          (pilish-chat-mode)
          (let ((block (pilish--display-tool-start
                        "bash" '(:command "demo") "point-stability"))
                (inhibit-read-only t)
                after-expansion after-contraction)
            (goto-char (point-max))
            (insert "AFTER-TOOL sentinel\n")
            (goto-char (point-min))
            (search-forward "AFTER-TOOL sentinel")
            (beginning-of-line)
            (set-window-point (selected-window) (point))
            (redisplay)
            (pilish--display-tool-update
             '(:content [(:type "text" :text "one\ntwo\nthree\n")])
             block)
            (redisplay)
            (setq after-expansion
                  (pilish-gui-test--window-current-line (selected-window)))
            (pilish--display-tool-end
             "bash" '(:command "demo")
             '[(:type "text" :text "final\n")] nil nil block)
            (redisplay)
            (setq after-contraction
                  (pilish-gui-test--window-current-line (selected-window)))
            (should (equal '("AFTER-TOOL sentinel" "AFTER-TOOL sentinel")
                           (list after-expansion after-contraction)))))
      (kill-buffer buf))))

(ert-deftest pilish-gui-test-tool-streaming-restores-deleted-point-to-body-start ()
  (let ((buf (get-buffer-create "*pi-gui-tool-deleted-preview-point*")))
    (unwind-protect
        (progn
          (switch-to-buffer buf)
          (pilish-chat-mode)
          (let ((block (pilish--display-tool-start
                        "bash" '(:command "demo") "deleted-preview-point"))
                body-start)
            (pilish--display-tool-update
             '(:content [(:type "text" :text "old preview text\n")])
             block)
            (setq body-start
                  (marker-position (pilish--tool-block-header-end block)))
            (goto-char (point-min))
            (search-forward "old pre")
            (pilish--display-tool-update
             '(:content [(:type "text" :text "new result text\n")])
             block)
            (redisplay)
            (should (= (point) body-start))))
      (kill-buffer buf))))

(ert-deftest pilish-gui-test-tool-completion-restores-deleted-point-to-body-start ()
  (let ((buf (get-buffer-create "*pi-gui-tool-deleted-final-point*")))
    (unwind-protect
        (progn
          (switch-to-buffer buf)
          (pilish-chat-mode)
          (let ((block (pilish--display-tool-start
                        "bash" '(:command "demo") "deleted-final-point"))
                body-start)
            (pilish--display-tool-update
             '(:content [(:type "text"
                          :text "first\nstreaming text that will disappear\nlast\n")])
             block)
            (setq body-start
                  (marker-position (pilish--tool-block-header-end block)))
            (goto-char (point-min))
            (search-forward "streaming text ")
            (pilish--display-tool-end
             "bash" '(:command "demo")
             (vector (list :type "text" :text "Short final result"))
             nil nil block)
            (redisplay)
            (should (= (point) body-start))))
      (kill-buffer buf))))

(ert-deftest pilish-gui-test-append-keeps-tail-filled ()
  (let ((buf (get-buffer-create "*pi-gui-append-tail*")))
    (unwind-protect
        (save-window-excursion
          (delete-other-windows)
          (switch-to-buffer buf)
          (pilish-chat-mode)
          (let ((window (selected-window))
                (inhibit-read-only t))
            (dotimes (index 45)
              (insert (format "Earlier transcript line %02d\n" index)))
            (redisplay t)
            (sit-for 0.2)
            (goto-char (point-max))
            (recenter -1)
            (redisplay)
            (should (pilish-gui-test--window-substantially-filled-p window))
            (pilish--append-to-chat "Next streamed line\n")
            (redisplay)
            (should (>= (window-point window) (1- (point-max))))
            (should (>= (window-end window t) (1- (point-max))))
            (should (pilish-gui-test--window-substantially-filled-p window))))
      (kill-buffer buf))))

(ert-deftest pilish-gui-test-streaming-delta-keeps-tail-filled ()
  (let ((buf (get-buffer-create "*pi-gui-delta-tail*")))
    (unwind-protect
        (save-window-excursion
          (delete-other-windows)
          (switch-to-buffer buf)
          (pilish-chat-mode)
          (let ((window (selected-window))
                (inhibit-read-only t))
            (dotimes (index 45)
              (insert (format "Earlier transcript line %02d\n" index)))
            (pilish--display-agent-start)
            (redisplay t)
            (sit-for 0.2)
            (goto-char (point-max))
            (recenter -1)
            (redisplay)
            (should (pilish-gui-test--window-substantially-filled-p window))
            (pilish--display-message-delta "Next streamed line\n")
            (redisplay)
            (should (>= (window-point window) (1- (point-max))))
            (should (>= (window-end window t) (1- (point-max))))
            (should (pilish-gui-test--window-substantially-filled-p window))))
      (kill-buffer buf))))

(ert-deftest pilish-gui-test-tool-completion-keeps-independent-views-filled ()
  (let ((buf (get-buffer-create "*pi-gui-tool-tail-contraction*")))
    (unwind-protect
        (save-window-excursion
          (delete-other-windows)
          (switch-to-buffer buf)
          (pilish-chat-mode)
          (let ((tail-window (selected-window))
                (inhibit-read-only t)
                block reader-window reader-start reader-point)
            (dotimes (index 45)
              (insert (format "Earlier transcript line %02d\n" index)))
            (setq block
                  (pilish--display-tool-start
                   "bash" '(:command "demo") "tail-contraction"))
            (pilish--display-tool-update
             (list :content
                   (vector
                    (list :type "text"
                          :text (mapconcat
                                 (lambda (index)
                                   (format "Streaming output line %02d" index))
                                 (number-sequence 1 50) "\n"))))
             block)
            (goto-char (point-max))
            (recenter -1)
            (setq reader-window (split-window-right))
            (set-window-buffer reader-window buf)
            (set-window-start reader-window (point-min) t)
            (set-window-point reader-window (point-min))
            (setq reader-start (window-start reader-window)
                  reader-point (window-point reader-window))
            (redisplay)
            (pilish--display-tool-end
             "bash" '(:command "demo")
             (vector (list :type "text" :text "Short final result"))
             nil nil block)
            (redisplay)
            (should (>= (window-point tail-window) (1- (point-max))))
            (should (pilish-gui-test--window-substantially-filled-p tail-window))
            (should (= (window-start reader-window) reader-start))
            (should (= (window-point reader-window) reader-point))
            (pilish--append-to-chat "Next streamed line\n")
            (redisplay)
            (should (>= (window-point tail-window) (1- (point-max))))
            (should (pilish-gui-test--window-substantially-filled-p tail-window))
            (should (= (window-start reader-window) reader-start))
            (should (= (window-point reader-window) reader-point))))
      (kill-buffer buf))))

(defun pilish-gui-test--call-with-tool-toggle-windows (name margin fn)
  "Run FN in a two-window chat with a collapsed read tool and scroll-margin MARGIN.
FN receives (FOLLOWER READER BLOCK READER-START OUTPUT-LINE-3)."
  (let ((scroll-margin margin)
        (maximum-scroll-margin 0.25)
        (pilish-tool-preview-lines 3)
        (buf (generate-new-buffer name)))
    (unwind-protect
        (save-window-excursion
          (delete-other-windows)
          (switch-to-buffer buf)
          (pilish-chat-mode)
          (let ((follower (selected-window))
                (inhibit-read-only t)
                block overlay reader reader-start output-line-3)
            (dotimes (index 50)
              (insert (format "Earlier line %02d\n" index)))
            (setq block (pilish--display-tool-start
                         "read" '(:path "/tmp/demo.txt") name))
            (pilish--display-tool-end
             "read" '(:path "/tmp/demo.txt")
             (vector (list :type "text"
                           :text (mapconcat
                                  (lambda (index)
                                    (format "Output line %02d" index))
                                  (number-sequence 1 5) "\n")))
             nil nil block)
            (setq overlay (pilish--tool-block-overlay block))
            (pilish--append-to-chat "Tail line 01\nTail line 02\n")
            (save-excursion
              (goto-char (point-min))
              (search-forward "Earlier line 46")
              (setq reader-start (line-beginning-position))
              (goto-char (overlay-start overlay))
              (search-forward "Output line 03")
              (setq output-line-3 (line-beginning-position)))
            (setq reader (split-window-right))
            (set-window-buffer reader buf)
            (set-window-start reader reader-start t)
            (set-window-point reader output-line-3)
            (select-window follower)
            (funcall fn follower reader block reader-start output-line-3)))
      (when (buffer-live-p buf)
        (with-current-buffer buf (set-buffer-modified-p nil))
        (kill-buffer buf)))))

(ert-deftest pilish-gui-test-tool-toggle-keeps-follower-filled-with-scroll-margin ()
  "Expanding a tool in a reader keeps a follower filled above `scroll-margin'."
  (pilish-gui-test--call-with-tool-toggle-windows
   " *pilish-gui-tool-toggle-scroll-margin*" 2
   (lambda (follower reader block reader-start output-line-3)
     (let ((overlay (pilish--tool-block-overlay block)))
       (redisplay t)
       (pilish--restore-tail-window follower (point-min))
       (redisplay t)
       (let* ((body (window-body-height follower))
              (margin (pilish-gui-test--tail-margin-rows follower))
              (expected-rows (- body margin))
              (pre-start (window-start follower))
              (button (pilish--find-toggle-button-in-region
                       (overlay-start overlay) (overlay-end overlay)))
              (hit (and button
                        (pilish-gui-test--tool-margin-position
                         reader (button-start button)))))
         (should (= margin 2))
         (should button)
         (should (equal (button-label button) "… 2 more lines"))
         (should-not (string-match-p "Output line 05" (buffer-string)))
         (should (pilish--window-following-p follower))
         (should (= (window-point follower) (point-max)))
         (should (pos-visible-in-window-p (point-max) follower))
         (redisplay t)
         (should (= (window-start follower) pre-start))
         (should (= (count-screen-lines (window-start follower) (point-max)
                                        t follower)
                    expected-rows))
         (should-not (pilish--window-following-p reader))
         (should (= (window-start reader) reader-start))
         (should (= (window-point reader) output-line-3))
         (should hit)
         (execute-kbd-macro (vector 'left-margin (list 'down-mouse-1 hit)
                                    'left-margin (list 'mouse-1 hit)))
         (redisplay t)
         (let ((section-anchor
                (marker-position (pilish--tool-block-header-end block)))
               (after-expand-start (window-start follower)))
           (should (eq (selected-window) follower))
           (should (string-match-p "Output line 05" (buffer-string)))
           (should (pilish--window-following-p follower))
           (should (= (window-point follower) (point-max)))
           (should (pos-visible-in-window-p (point-max) follower))
           (redisplay t)
           (should (= (window-start follower) after-expand-start))
           (should (= (count-screen-lines (window-start follower) (point-max)
                                          t follower)
                      expected-rows))
           (should-not (pilish--window-following-p reader))
           (should (= (window-start reader) reader-start))
           (should (= (window-point reader) section-anchor))
           (should (eq (get-text-property (window-point reader)
                                          'pilish-tool-section)
                       'output))
           (pilish--append-to-chat "Next streamed line\n")
           (redisplay t)
           (let ((after-append-start (window-start follower)))
             (should (pilish--window-following-p follower))
             (should (= (window-point follower) (point-max)))
             (should (pos-visible-in-window-p (point-max) follower))
             (redisplay t)
             (should (= (window-start follower) after-append-start))
             (should (= (count-screen-lines (window-start follower) (point-max)
                                            t follower)
                        expected-rows)))
           (should-not (pilish--window-following-p reader))
           (should (= (window-start reader) reader-start))
           (should (= (window-point reader) section-anchor))))))))

(ert-deftest pilish-gui-test-tool-toggle-keeps-mapped-start-with-zero-scroll-margin ()
  "Expanding a tool in a reader keeps a zero-margin follower's mapped start."
  (pilish-gui-test--call-with-tool-toggle-windows
   " *pilish-gui-tool-toggle-zero-margin*" 0
   (lambda (follower reader block reader-start output-line-3)
     (let* ((overlay (pilish--tool-block-overlay block))
            (tail-start (save-excursion
                          (goto-char (overlay-end overlay))
                          (search-forward "Tail line 01")
                          (line-beginning-position))))
       (set-window-start follower tail-start t)
       (set-window-point follower (point-max))
       (redisplay t)
       (let* ((pre-start (window-start follower))
              (size-before (point-max))
              (button (pilish--find-toggle-button-in-region
                       (overlay-start overlay) (overlay-end overlay)))
              (hit (and button
                        (pilish-gui-test--tool-margin-position
                         reader (button-start button)))))
         (should (= pre-start tail-start))
         (should button)
         (should (equal (button-label button) "… 2 more lines"))
         (should-not (string-match-p "Output line 05" (buffer-string)))
         (should (pilish--window-following-p follower))
         (should (= (window-point follower) (point-max)))
         (should-not (pilish--window-following-p reader))
         (should (= (window-start reader) reader-start))
         (should (= (window-point reader) output-line-3))
         (should hit)
         (execute-kbd-macro (vector 'left-margin (list 'down-mouse-1 hit)
                                    'left-margin (list 'mouse-1 hit)))
         (redisplay t)
         (let ((delta (- (point-max) size-before))
               (section-anchor
                (marker-position (pilish--tool-block-header-end block))))
           (should (> delta 0))
           (should (eq (selected-window) follower))
           (should (string-match-p "Output line 05" (buffer-string)))
           (should (pilish--window-following-p follower))
           (should (= (window-start follower) (+ pre-start delta)))
           (should (= (window-point follower) (point-max)))
           (should (pos-visible-in-window-p (point-max) follower))
           (should-not (pilish--window-following-p reader))
           (should (= (window-start reader) reader-start))
           (should (= (window-point reader) section-anchor))
           (should (eq (get-text-property (window-point reader)
                                          'pilish-tool-section)
                       'output))))))))

(defun pilish-gui-test--call-with-argument-toggle-windows (kind fn)
  "Run FN in a two-window chat with collapsible tool arguments for KIND.
KIND is `root', `child', or `in-flight'.  FN receives
\(FOLLOWER READER READER-START ARG-POS)."
  (let ((scroll-margin 2)
        (maximum-scroll-margin 0.25)
        (buf (generate-new-buffer
              (format " *pilish-gui-arg-toggle-scroll-margin-%s*" kind))))
    (unwind-protect
        (save-window-excursion
          (delete-other-windows)
          (switch-to-buffer buf)
          (pilish-chat-mode)
          (let ((follower (selected-window))
                (inhibit-read-only t)
                reader reader-start arg-pos)
            (dotimes (index 50)
              (insert (format "Earlier line %02d\n" index)))
            (pcase kind
              ('in-flight
               (pilish--handle-display-event
                '(:type "tool_execution_start" :toolCallId "root" :toolName "custom"
                  :args (:first "A1\nA2\nA3" :second "B1"))))
              ('root
               (pilish--handle-display-event
                '(:type "tool_execution_start" :toolCallId "root" :toolName "custom"
                  :args (:first "A1\nA2\nA3" :second "B1")))
               (pilish--handle-display-event
                '(:type "tool_execution_end" :toolCallId "root" :toolName "custom"
                  :result (:content [(:type "text" :text "Output line 01")])))
               (pilish--append-to-chat "Tail line 01\nTail line 02\n"))
              ('child
               (pilish--handle-display-event
                '(:type "tool_execution_start" :toolCallId "root" :toolName "codemode"
                  :args (:code "1+1")))
               (pilish--handle-display-event
                '(:type "tool_execution_start" :toolCallId "child" :parentToolCallId "root"
                  :toolName "custom" :args (:first "A1\nA2\nA3" :second "B1")))
               (pilish--handle-display-event
                '(:type "tool_execution_end" :toolCallId "child" :parentToolCallId "root"
                  :toolName "custom"
                  :result (:content [(:type "text" :text "Child output 01")])))
               (pilish--handle-display-event
                '(:type "tool_execution_end" :toolCallId "root" :toolName "codemode"
                  :result (:content [(:type "text" :text "Parent output 01")])))
               (pilish--append-to-chat "Tail line 01\nTail line 02\n")))
            (save-excursion
              (goto-char (point-min))
              (search-forward "Earlier line 46")
              (setq reader-start (line-beginning-position))
              (search-forward "first=")
              (setq arg-pos (+ (match-beginning 0) 2)))
            (setq reader (split-window-right))
            (set-window-buffer reader buf)
            (set-window-start reader reader-start t)
            (set-window-point reader arg-pos)
            (select-window follower)
            (redisplay t)
            (pilish--restore-tail-window follower (point-min))
            (funcall fn follower reader reader-start arg-pos)))
      (when (buffer-live-p buf)
        (with-current-buffer buf (set-buffer-modified-p nil))
        (kill-buffer buf)))))

(ert-deftest pilish-gui-test-argument-toggle-keeps-follower-filled-with-scroll-margin ()
  "Expanding an argument in a reader keeps a follower filled above `scroll-margin'."
  (dolist (kind '(root child))
    (pilish-gui-test--call-with-argument-toggle-windows
     kind
     (lambda (follower reader reader-start arg-pos)
       (redisplay t)
       (let* ((body (window-body-height follower))
              (margin (pilish-gui-test--tail-margin-rows follower))
              (expected-rows (- body margin))
              (pre-start (window-start follower))
              (expected-locator (if (eq kind 'child)
                                    '(argument "child" 0)
                                  '(argument nil 0))))
         (should (= margin 2))
         (should-not (string-match-p "A3" (buffer-string)))
         (should (equal (get-text-property arg-pos 'pilish-argument-locator)
                        expected-locator))
         (should (pilish--window-following-p follower))
         (should (= (window-point follower) (point-max)))
         (should (pos-visible-in-window-p (point-max) follower))
         (redisplay t)
         (should (= (window-start follower) pre-start))
         (should (= (count-screen-lines (window-start follower) (point-max)
                                        t follower)
                    expected-rows))
         (should-not (pilish--window-following-p reader))
         (should (= (window-start reader) reader-start))
         (should (= (window-point reader) arg-pos))
         (select-window reader)
         (redisplay t)
         (should (eq (selected-window) reader))
         (should (= (window-start reader) reader-start))
         (should (= (window-point reader) arg-pos))
         (should (eq (key-binding (kbd "TAB")) #'pilish-toggle-tool-section))
         (execute-kbd-macro (kbd "TAB"))
         (let ((after-expand-start (window-start follower))
               (expected-reader-point
                (save-excursion
                  (goto-char (point-min))
                  (search-forward "first=")
                  (+ (match-beginning 0) 2))))
           (should (eq (selected-window) reader))
           (should (string-match-p "A3" (buffer-string)))
           (should (pilish--window-following-p follower))
           (should (= (window-point follower) (point-max)))
           (redisplay t)
           (should (pos-visible-in-window-p (point-max) follower))
           (should (equal (list kind (window-start follower))
                          (list kind after-expand-start)))
           (should (equal (list kind (count-screen-lines
                                      (window-start follower) (point-max)
                                      t follower))
                          (list kind expected-rows)))
           (should-not (pilish--window-following-p reader))
           (should (= (window-start reader) reader-start))
           (should (= (window-point reader) expected-reader-point))
           (should (equal (get-text-property (window-point reader)
                                             'pilish-argument-locator)
                          expected-locator))
           (pilish--append-to-chat "Next streamed line\n")
           (let ((after-append-start (window-start follower)))
             (redisplay t)
             (should (pilish--window-following-p follower))
             (should (= (window-point follower) (point-max)))
             (should (pos-visible-in-window-p (point-max) follower))
             (should (equal (list kind (window-start follower))
                            (list kind after-append-start)))
             (should (equal (list kind (count-screen-lines
                                        (window-start follower) (point-max)
                                        t follower))
                            (list kind expected-rows))))
           (should-not (pilish--window-following-p reader))
           (should (= (window-start reader) reader-start))
           (should (= (window-point reader) expected-reader-point))))))))

(ert-deftest pilish-gui-test-argument-toggle-keeps-trailing-newline-follower ()
  "Toggling an in-flight tool argument preserves a follower on the final newline."
  (pilish-gui-test--call-with-argument-toggle-windows
   'in-flight
   (lambda (follower reader reader-start arg-pos)
     (let ((block (pilish--tool-block-get "root")))
       (should block)
       (should (= (marker-position (pilish--tool-block-header-end block))
                  (point-max)))
       (should (eq (char-after (1- (point-max))) ?\n))
       (set-window-point follower (1- (point-max)))
       (redisplay t)
       (let* ((body (window-body-height follower))
              (margin (pilish-gui-test--tail-margin-rows follower))
              (expected-rows (- body margin))
              (pre-start (window-start follower))
              (expected-locator '(argument nil 0)))
         (should (= margin 2))
         (should-not (string-match-p "A3" (buffer-string)))
         (should (equal (get-text-property arg-pos 'pilish-argument-locator)
                        expected-locator))
         (should (= (window-point follower) (1- (point-max))))
         (should (eq (char-after (window-point follower)) ?\n))
         (should (pilish--window-following-p follower))
         (should (pos-visible-in-window-p (point-max) follower))
         (redisplay t)
         (should (= (window-start follower) pre-start))
         (should (= (count-screen-lines (window-start follower) (point-max)
                                        t follower)
                    expected-rows))
         (should-not (pilish--window-following-p reader))
         (should (= (window-start reader) reader-start))
         (should (= (window-point reader) arg-pos))
         (select-window reader)
         (redisplay t)
         (should (eq (selected-window) reader))
         (should (= (window-start reader) reader-start))
         (should (= (window-point reader) arg-pos))
         (should (eq (key-binding (kbd "TAB")) #'pilish-toggle-tool-section))
         (execute-kbd-macro (kbd "TAB"))
         (let ((after-expand-start (window-start follower))
               (expected-reader-point
                (save-excursion
                  (goto-char (point-min))
                  (search-forward "first=")
                  (+ (match-beginning 0) 2))))
           (should (eq (selected-window) reader))
           (should (string-match-p "A3" (buffer-string)))
           (should (pilish--window-following-p follower))
           (should (= (window-point follower) (point-max)))
           (redisplay t)
           (should (pos-visible-in-window-p (point-max) follower))
           (should (= (window-start follower) after-expand-start))
           (should (= (count-screen-lines (window-start follower) (point-max)
                                          t follower)
                      expected-rows))
           (should-not (pilish--window-following-p reader))
           (should (= (window-start reader) reader-start))
           (should (= (window-point reader) expected-reader-point))
           (should (equal (get-text-property (window-point reader)
                                             'pilish-argument-locator)
                          expected-locator))
           (pilish--append-to-chat "Next streamed line\n")
           (let ((after-append-start (window-start follower)))
             (redisplay t)
             (should (pilish--window-following-p follower))
             (should (= (window-point follower) (point-max)))
             (should (pos-visible-in-window-p (point-max) follower))
             (should (= (window-start follower) after-append-start))
             (should (= (count-screen-lines (window-start follower) (point-max)
                                            t follower)
                        expected-rows)))
           (should-not (pilish--window-following-p reader))
           (should (= (window-start reader) reader-start))
           (should (= (window-point reader) expected-reader-point))))))))

(ert-deftest pilish-gui-test-scroll-auto-when-at-end ()
  "Test auto-scroll when user is at end across deterministic fake turns.
Regression: `pilish--display-agent-end' must leave window-point at
buffer end so the next streamed turn still follows automatically."
  (pilish-gui-test-with-fresh-session
    (:backend fake :fake-scenario "scrolling-text")
    (pilish-gui-test-send "first turn")
    (should (pilish-gui-test-window-point-at-end-p))
    (should (pilish-gui-test-at-end-p))
    (pilish-gui-test-send "second turn")
    (should (pilish-gui-test-window-point-at-end-p))
    (should (pilish-gui-test-at-end-p))
    (should (pilish-gui-test-chat-contains "Scroll line 24 for second turn"))))

(ert-deftest pilish-gui-test-selected-chat-follows-tool-duration ()
  "A selected chat follows output when a tool duration footer appears."
  (let ((pilish-jump-to-answer nil))
    (pilish-gui-test-with-fresh-session
      (:backend fake :fake-scenario "tool-duration")
      (pilish-gui-test-send "Watch from the chat" t)
      (let ((window (pilish-gui-test-chat-window)))
        (select-window window)
        (goto-char (point-max))
        (recenter -1)
        (should
         (pilish-test-wait-until
          (lambda ()
            (with-current-buffer (window-buffer window)
              pilish--running-tool-blocks))
          pilish-test-gui-timeout pilish-test-poll-interval
          (plist-get pilish-gui-test--session :process)))
        (redisplay)
        (should (pilish-gui-test-window-point-at-end-p))
        (should (pilish-gui-test-at-end-p))
        (should (pilish-gui-test-wait-for-idle))
        (should (pilish-gui-test-wait-for-chat-settled))
        (redisplay)
        (should (pilish-gui-test-window-point-at-end-p))
        (should (pilish-gui-test-at-end-p))
        (should (pilish-gui-test-chat-contains "Duration fixture complete."))))))

(defun pilish-gui-test--last-answer-start ()
  "Return the start of the newest fake answer's first line in the chat."
  (with-current-buffer (plist-get pilish-gui-test--session :chat-buffer)
    (save-excursion
      (goto-char (point-max))
      (re-search-backward "^Answer line 01$")
      (line-beginning-position))))

(ert-deftest pilish-gui-test-jump-to-answer-lands-on-final-answer ()
  "A finished turn shows its long final answer from the first line.
The answer follows a tool call and lands after its return receipt.
An unmoved landed window follows the next run and lands on that run's
answer.  Toggling the session off with its command leaves the next
turn's window at the end.  The journey runs with and without
`pilish-jump-to-end-on-submit'."
  (let ((pilish-jump-to-answer t))
    (dolist (pilish-jump-to-end-on-submit '(nil t))
      (pilish-gui-test-with-fresh-session
        (:backend fake :fake-scenario "tool-long-answer")
        (let ((suffix (if pilish-jump-to-end-on-submit
                          "-with-submit-jump"
                        "")))
          (dolist (turn '("first" "second"))
            (pilish-gui-test-send (format "%s turn" turn))
            (let ((window (pilish-gui-test-chat-window))
                  (start (pilish-gui-test--last-answer-start)))
              (with-current-buffer (window-buffer window)
                (should (text-property-any start (point-max)
                                           'pilish-run-receipt t))
                (should (equal (assq window pilish--answer-windows)
                               (cons window pilish--answer-target)))
                (should (= (cdr (assq window pilish--answer-windows)) start)))
              (pilish-gui-test--large-evidence
               (format "jump-to-answer%s-%s" suffix turn)
               (list :answer-start start
                     :submit-jump pilish-jump-to-end-on-submit
                     :window-start (window-start window)
                     :window-point (window-point window)
                     :point-max (with-current-buffer (window-buffer window)
                                  (point-max))))
              (should (= (window-start window) start))
              (should (= (window-point window) start))
              (should (pos-visible-in-window-p start window))))
        (with-current-buffer (plist-get pilish-gui-test--session :input-buffer)
          (call-interactively #'pilish-toggle-jump-to-answer))
        (pilish-gui-test-send "third turn")
        (should (pilish-gui-test-window-point-at-end-p))
        (should (pilish-gui-test-at-end-p)))))))

(defun pilish-gui-test--call-with-margin-answer-turn (rows-over-tail fn)
  "Run FN after a `scroll-margin' 2 answer sized to tail + ROWS-OVER-TAIL rows.
FN receives (WINDOW START) in the chat buffer after redisplay."
  (let ((scroll-margin 2)
        (maximum-scroll-margin 0.25))
    (pilish-answer-test--with-chat
      (redisplay t)
      (let* ((body (window-body-height window))
             (margin (pilish-gui-test--tail-margin-rows window))
             (receipt-and-eob-rows 3)
             (expected-rows (+ (- body margin) rows-over-tail))
             (answer-lines (- expected-rows receipt-and-eob-rows))
             (start (progn
                      (should (= margin scroll-margin))
                      (should (>= answer-lines 1))
                      (pilish-answer-test--turn answer-lines))))
        (redisplay t)
        (should (text-property-any start (point-max) 'pilish-run-receipt t))
        (should (= (count-screen-lines start (point-max) t window)
                   expected-rows))
        (funcall fn window start)))))

(ert-deftest pilish-gui-test-jump-to-answer-near-fit-lands-with-scroll-margin ()
  "A near-fit answer overflowing the above-margin tail lands on its start."
  (pilish-gui-test--call-with-margin-answer-turn
   1
   (lambda (window start)
     (should (pos-visible-in-window-p start window))
     (should (= (window-point window) start))
     (should (equal (assq window pilish--answer-windows)
                    (cons window pilish--answer-target)))
     (should (= (marker-position (cdr (assq window pilish--answer-windows)))
                start)))))

(ert-deftest pilish-gui-test-jump-to-answer-fitting-companion-keeps-following-with-scroll-margin ()
  "A one-line-shorter answer fitting above `scroll-margin' keeps following."
  (pilish-gui-test--call-with-margin-answer-turn
   0
   (lambda (window start)
     (should (pilish--window-following-p window))
     (should (= (window-point window) (point-max)))
     (should (pos-visible-in-window-p start window))
     (should (pos-visible-in-window-p (point-max) window))
     (should-not (assq window pilish--answer-windows)))))

(ert-deftest pilish-gui-test-jump-to-answer-revived-short-answer-stale-start-keeps-following ()
  "A revived window with a stale start keeps following a short fitting answer."
  (let ((scroll-margin 2)
        (maximum-scroll-margin 0.25)
        (other (generate-new-buffer " *pilish-gui-answer-other*")))
    (unwind-protect
        (pilish-answer-test--with-chat
          (should (memq #'pilish--answer-window-buffer-change
                        window-buffer-change-functions))
          (redisplay t)
          (set-window-buffer window other)
          (redisplay t)
          (with-current-buffer buffer
            (let ((start (pilish-answer-test--turn 3)))
              (should pilish--answer-target)
              (should-not (assq window pilish--answer-windows))
              (set-window-buffer window buffer)
              (set-window-start window (point-min) t)
              (set-window-point window (point-max))
              (should-not (pos-visible-in-window-p start window))
              (redisplay t)
              (should (pilish--window-following-p window))
              (should (= (window-point window) (point-max)))
              (should-not (assq window pilish--answer-windows))
              (should (pos-visible-in-window-p start window))
              (should (pos-visible-in-window-p (point-max) window)))))
      (when (buffer-live-p other)
        (kill-buffer other)))))

(ert-deftest pilish-gui-test-jump-to-answer-long-answer-with-top-margin-refollows ()
  "A long answer lands with top `scroll-margin' and re-follows on next turn."
  (let ((scroll-margin 2)
        (maximum-scroll-margin 0.25))
    (pilish-answer-test--with-chat
      (redisplay t)
      (let* ((answer-lines (max 40 (+ (window-body-height window) 10)))
             (start (pilish-answer-test--turn answer-lines)))
        (redisplay t)
        (should (text-property-any start (point-max) 'pilish-run-receipt t))
        (should (= (window-point window) start))
        (should (pos-visible-in-window-p start window))
        (should (<= (window-start window) start))
        (should (equal (assq window pilish--answer-windows)
                       (cons window pilish--answer-target)))
        (should (= (marker-position (cdr (assq window pilish--answer-windows)))
                   start))
        (pilish--handle-display-event '(:type "agent_start"))
        (pilish-answer-test--message "Next turn output")
        (redisplay t)
        (should (pilish--window-following-p window))
        (should (= (window-point window) (point-max)))
        (should (pos-visible-in-window-p (point-max) window))
        (should-not pilish--answer-windows)))))

(ert-deftest pilish-gui-test-thinking-initial-whitespace-keeps-point ()
  (let ((buf (get-buffer-create "*pi-gui-thinking-initial-point*")))
    (unwind-protect
        (progn
          (switch-to-buffer buf)
          (pilish-chat-mode)
          (pilish--display-agent-start)
          (pilish--display-thinking-start)
          (let ((position (1+ (marker-position pilish--thinking-start-marker))))
            (goto-char position)
            (pilish--display-thinking-delta "\n")
            (pilish--display-thinking-delta "alpha")
            (redisplay)
            (should (equal (buffer-substring-no-properties
                            (line-beginning-position) (line-end-position))
                           "> alpha"))
            (should (= (point) position))))
      (kill-buffer buf))))

(ert-deftest pilish-gui-test-thinking-display-toggle-keeps-tail-filled ()
  "Toggling completed thinking keeps a tail-following chat window filled.
After the toggle, a new streamed turn should still auto-scroll from the tail."
  (let ((buf (get-buffer-create "*pi-gui-thinking-tail*")))
    (unwind-protect
        (progn
          (switch-to-buffer buf)
          (pilish-gui-test--render-thinking-scroll-history buf 'visible)
          (let ((win (selected-window)))
            (goto-char (point-max))
            (recenter -1)
            (redisplay)
            (should (>= (window-point win) (1- (point-max))))
            (should (pilish-gui-test--window-substantially-filled-p win))
            (pilish-toggle-thinking-display)
            (redisplay)
            (should (string-match-p
                     (regexp-quote
                      (pilish-gui-test--thinking-scroll-hidden-stub))
                     (buffer-string)))
            (should (>= (window-point win) (1- (point-max))))
            (should (>= (window-end win t) (1- (point-max))))
            (should (pilish-gui-test--window-substantially-filled-p win))
            (pilish--display-agent-start)
            (pilish--display-message-delta "Streaming tail line 01\n")
            (redisplay)
            (should (>= (window-point win) (1- (point-max))))
            (should (>= (window-end win t) (1- (point-max))))
            (pilish--display-message-delta "Streaming tail line 02\n")
            (pilish--display-agent-end)
            (redisplay)
            (should (>= (window-point win) (1- (point-max))))
            (should (>= (window-end win t) (1- (point-max))))
            (should (string-match-p "Streaming tail line 02" (buffer-string)))))
      (kill-buffer buf))))

(ert-deftest pilish-gui-test-thinking-display-toggle-keeps-context-window-usable ()
  "Toggling completed thinking keeps a non-tail chat window usable.
Point should stay on the same logical thinking block and the window should
remain substantially filled even when the collapsed tail is shorter."
  (let ((buf (get-buffer-create "*pi-gui-thinking-context*")))
    (unwind-protect
        (progn
          (switch-to-buffer buf)
          (pilish-gui-test--render-thinking-scroll-history buf 'visible)
          (let ((win (selected-window))
                block-before)
            (goto-char (point-min))
            (should (search-forward "Thinking detail 25" nil t))
            (beginning-of-line)
            (recenter 10)
            (redisplay)
            (setq block-before
                  (pilish-gui-test--window-thinking-block-order win))
            (should block-before)
            (should (pilish-gui-test--window-substantially-filled-p win))
            (should (equal "> Thinking detail 25"
                           (pilish-gui-test--window-current-line win)))
            (pilish-toggle-thinking-display)
            (redisplay)
            (should (string-match-p
                     (regexp-quote
                      (pilish-gui-test--thinking-scroll-hidden-stub))
                     (buffer-string)))
            (should (equal (car (split-string (pilish-gui-test--thinking-scroll-hidden-stub) "\n"))
                           (pilish-gui-test--window-current-line win)))
            (should (equal block-before
                           (pilish-gui-test--window-thinking-block-order win)))
            (should (pilish-gui-test--window-substantially-filled-p win))))
      (kill-buffer buf))))

(ert-deftest pilish-gui-test-thinking-display-toggle-expands-same-block-from-hidden-stub ()
  "Expanding a hidden thinking stub restores the same logical block.
Point should land back on the same completed-thinking block rather than an
unrelated raw offset in the conversation."
  (let ((buf (get-buffer-create "*pi-gui-thinking-expand*")))
    (unwind-protect
        (progn
          (switch-to-buffer buf)
          (pilish-gui-test--render-thinking-scroll-history buf 'hidden)
          (let ((win (selected-window))
                block-before)
            (goto-char (point-min))
            (should (search-forward
                     (pilish-gui-test--thinking-scroll-hidden-stub)
                     nil t))
            (goto-char (match-beginning 0))
            (recenter 10)
            (redisplay)
            (setq block-before
                  (pilish-gui-test--window-thinking-block-order win))
            (should block-before)
            (should (equal (car (split-string (pilish-gui-test--thinking-scroll-hidden-stub) "\n"))
                           (pilish-gui-test--window-current-line win)))
            (pilish-toggle-thinking-display)
            (redisplay)
            (should (string-match-p "Thinking detail 25" (buffer-string)))
            (should (equal block-before
                           (pilish-gui-test--window-thinking-block-order win)))
            (should (string-match-p
                     "^> Thinking detail [0-9][0-9]$"
                     (pilish-gui-test--window-current-line win)))
            (should (pilish-gui-test--window-substantially-filled-p win))))
      (kill-buffer buf))))

(ert-deftest pilish-gui-test-thinking-display-toggle-restores-each-visible-window ()
  "Toggling completed thinking preserves each visible window's own context.
The tail window should stay at the end, while the context window keeps its
logical block and should not start following later streamed output."
  (let ((buf (get-buffer-create "*pi-gui-thinking-multi-window*")))
    (unwind-protect
        (progn
          (delete-other-windows)
          (switch-to-buffer buf)
          (pilish-gui-test--render-thinking-scroll-history buf 'visible)
          (let* ((tail-win (selected-window))
                 (context-win (split-window-below)))
            (set-window-buffer context-win buf)
            (with-selected-window tail-win
              (goto-char (point-max))
              (recenter -1)
              (redisplay))
            (with-selected-window context-win
              (goto-char (point-min))
              (should (search-forward "Thinking detail 25" nil t))
              (beginning-of-line)
              (recenter 8)
              (redisplay))
            (let ((context-line-before
                   (pilish-gui-test--window-current-line context-win))
                  context-start-after-toggle)
              (with-selected-window tail-win
                (pilish-toggle-thinking-display))
              (redisplay)
              (should (eq (selected-window) tail-win))
              (should (>= (window-point tail-win) (1- (with-current-buffer buf (point-max)))))
              (should (>= (window-end tail-win t)
                          (1- (with-current-buffer buf (point-max)))))
              (should (pilish-gui-test--window-substantially-filled-p tail-win))
              (should (equal "> Thinking detail 25" context-line-before))
              (should (equal (car (split-string (pilish-gui-test--thinking-scroll-hidden-stub) "\n"))
                             (pilish-gui-test--window-current-line context-win)))
              (should (pilish-gui-test--window-substantially-filled-p context-win))
              (setq context-start-after-toggle (window-start context-win))
              (with-current-buffer buf
                (pilish--display-agent-start)
                (pilish--display-message-delta "Dual window tail line\n"))
              (redisplay)
              (should (>= (window-point tail-win) (1- (with-current-buffer buf (point-max)))))
              (should (>= (window-end tail-win t)
                          (1- (with-current-buffer buf (point-max)))))
              (should (= context-start-after-toggle (window-start context-win)))
              (should (equal (car (split-string (pilish-gui-test--thinking-scroll-hidden-stub) "\n"))
                             (pilish-gui-test--window-current-line context-win))))))
      (kill-buffer buf))))

(ert-deftest pilish-gui-test-thinking-display-toggle-long-line-with-scroll-margin ()
  "Toggling thinking display keeps a long-line tail filled with `scroll-margin'."
  (let ((scroll-margin 2)
        (maximum-scroll-margin 0.25)
        (buf (generate-new-buffer " *pi-gui-thinking-long-line*")))
    (unwind-protect
        (save-window-excursion
          (delete-other-windows)
          (switch-to-buffer buf)
          (pilish-chat-mode)
          (setq-local line-spacing 1)
          (redisplay t)
          (let* ((tail-win (selected-window))
                 (reader-win (split-window-right))
                 (body (window-body-height tail-win))
                 (messages
                  (vector
                   (list :role "user"
                         :content (vector (list :type "text" :text "Question"))
                         :timestamp 1704067200000)
                   (list :role "assistant"
                         :content
                         (vector
                          (list :type "text"
                                :text (pilish-gui-test--thinking-scroll-lines
                                       "Prelude line" 10))
                          (list :type "thinking"
                                :thinking (concat
                                           (pilish-gui-test--thinking-scroll-lines
                                            "Thinking detail" 30)
                                           "\n\nConclusion thought"))
                          (list :type "text"
                                :text
                                (concat
                                 "\n"
                                 (pilish-gui-test--thinking-scroll-lines
                                  "Bridge line" 25)
                                 "\n"
                                 (make-string 60000 ?x)
                                 "\n"
                                 (pilish-gui-test--thinking-scroll-lines
                                  "Tail answer line" (max 40 (+ body 10))))))
                         :timestamp 1704067201000))))
            (set-window-buffer reader-win buf)
            (setq pilish--status 'idle
                  pilish--thinking-display 'visible
                  pilish--canonical-messages messages)
            (pilish--display-session-history messages buf)
            (pilish--fontify-visible-transcript-windows)
            (redisplay t)
            (let* ((line-h (pilish-gui-test--expected-row-height tail-win))
                   (body-px (window-body-height tail-win t))
                   (visible-rows (/ body-px line-h))
                   (margin (pilish-gui-test--tail-margin-rows tail-win line-h))
                   (expected-rows (- visible-rows margin))
                   reader-start-before
                   reader-point-before
                   size-before)
              (should (= margin scroll-margin))
              (pilish--restore-tail-window tail-win (point-min))
              (redisplay t)
              (should (= (window-point tail-win) (point-max)))
              (should (pos-visible-in-window-p (point-max) tail-win))
              (should (= (count-screen-lines (window-start tail-win)
                                             (point-max) t tail-win)
                         expected-rows))
              (with-selected-window reader-win
                (goto-char (point-min))
                (should (search-forward "Bridge line 01" nil t))
                (setq reader-start-before (line-beginning-position))
                (should (search-forward "Bridge line 08" nil t))
                (setq reader-point-before (line-beginning-position))
                (set-window-start reader-win reader-start-before t)
                (set-window-point reader-win reader-point-before))
              (redisplay t)
              (should (= (window-start reader-win) reader-start-before))
              (should (= (window-point reader-win) reader-point-before))
              (should (equal "Bridge line 08"
                             (pilish-gui-test--window-current-line reader-win)))
              (setq size-before (point-max))
              (with-selected-window tail-win
                (pilish-toggle-thinking-display))
              (let ((tail-start-before (window-start tail-win))
                    (delta (- (point-max) size-before)))
                (redisplay t)
                (should (< delta 0))
                (let* ((tail-start-after (window-start tail-win))
                       (tail-rows-after (count-screen-lines
                                         tail-start-after (point-max)
                                         t tail-win)))
                  (should (equal (list :start tail-start-after
                                       :rows tail-rows-after)
                                 (list :start tail-start-before
                                       :rows expected-rows))))
                (should (= (window-point tail-win) (point-max)))
                (should (pos-visible-in-window-p (point-max) tail-win))
                (should (= (window-start reader-win)
                           (+ reader-start-before delta)))
                (should (= (window-point reader-win)
                           (+ reader-point-before delta)))
                (should (equal "Bridge line 08"
                               (pilish-gui-test--window-current-line
                                reader-win))))
              (with-selected-window tail-win
                (pilish-toggle-thinking-display))
              (let ((tail-start-before (window-start tail-win)))
                (redisplay t)
                (let* ((tail-start-after (window-start tail-win))
                       (tail-rows-after (count-screen-lines
                                         tail-start-after (point-max)
                                         t tail-win)))
                  (should (equal (list :start tail-start-after
                                       :rows tail-rows-after)
                                 (list :start tail-start-before
                                       :rows expected-rows))))
                (should (= (window-point tail-win) (point-max)))
                (should (pos-visible-in-window-p (point-max) tail-win))
                (should (= (window-start reader-win) reader-start-before))
                (should (= (window-point reader-win) reader-point-before))
                (should (equal "Bridge line 08"
                               (pilish-gui-test--window-current-line
                                reader-win)))))))
      (when (buffer-live-p buf)
        (with-current-buffer buf (set-buffer-modified-p nil))
        (kill-buffer buf)))))

(ert-deftest pilish-gui-test-table-resize-refreshes-hot-tail-only ()
  "Resizing rewraps hot tables only and preserves context below the table."
  (pilish-gui-test-with-fresh-session
    (:backend fake :fake-scenario "prompt-lifecycle")
    (let* ((chat-buf (plist-get pilish-gui-test--session :chat-buffer))
           (frame (selected-frame))
           (orig-width (frame-width))
           chat-win
           initial-chat-width
           (cold-table
            "| Feature | Notes |\n|---------|-------|\n| Cold history | This older table was wrapped at the original wide width and should stay frozen after resize |\n")
           (hot-table
            "| Feature | Notes |\n|---------|-------|\n| Hot tail | This recent table should rewrap when the window narrows so the columns remain readable |\n")
           cold-before
           hot-before
           cold-start
           hot-start
           filler-start)
      (unwind-protect
          (progn
            (with-current-buffer chat-buf
              (let ((inhibit-read-only t))
                (erase-buffer)
                (insert "You · 10:00\n===========\n")
                (setq cold-start (point))
                (insert cold-table "\nAssistant\n=========\nRecent reply\n\nYou · 10:05\n===========\n")
                (setq hot-start (point))
                ;; Terminate the Markdown table before adding scrollable context.
                ;; Without the blank line, tree-sitter treats every filler line
                ;; as a lazy continuation row inside one giant table.
                (insert hot-table "\n")
                (setq filler-start (point))
                (dotimes (i 80)
                  (insert (format "filler line %d\n" i))))
              (font-lock-ensure)
              (setq chat-win (pilish-gui-test-chat-window)
                    initial-chat-width (window-width chat-win))
              (pilish--decorate-tables-in-region
               (point-min) (point-max) initial-chat-width)
              (move-marker pilish--hot-tail-start hot-start)
              (setq cold-before
                    (pilish-gui-test--table-display-strings
                     cold-start hot-start)
                    hot-before
                    (pilish-gui-test--table-display-strings
                     hot-start filler-start))
              (should cold-before)
              (should hot-before)
              (should-not
               (pilish-gui-test--table-display-strings
                filler-start (point-max))))
            (redisplay)
            (pilish-gui-test-scroll-up 20)
            (let ((line-before (pilish-gui-test-top-line-number)))
              (set-frame-size frame (- orig-width 30) (frame-height))
              (redisplay)
              (unless (pilish-test-wait-until
                       (lambda ()
                         (< (window-width chat-win) initial-chat-width))
                       2 0.05)
                (ert-skip
                 (format
                  (concat "Window manager did not honor resize request from "
                          "frame width %d to %d: chat window width %d is not "
                          "narrower than its initial width %d")
                  orig-width (- orig-width 30)
                  (window-width chat-win) initial-chat-width)))
              ;; X11 can report the new width while a synchronous ERT body has
              ;; not re-entered the command-loop redisplay that delivers this
              ;; buffer-local hook.  Exercise our registered callback in the
              ;; same selected-window context Emacs documents for the hook.
              (with-selected-window chat-win
                (should
                 (memq #'pilish--maybe-refresh-hot-tail-tables
                       window-configuration-change-hook))
                (run-hooks 'window-configuration-change-hook)
                (should (= pilish--last-table-display-width
                           (pilish--chat-window-width))))
              (should-not
               (equal hot-before
                      (pilish-gui-test--table-display-strings
                       hot-start filler-start)))
              (should (equal cold-before
                             (pilish-gui-test--table-display-strings
                              cold-start hot-start)))
              (should (= line-before (pilish-gui-test-top-line-number)))))
        (set-frame-size frame orig-width (frame-height))
        (redisplay)))))

(ert-deftest pilish-gui-test-table-kill-line-moves-cursor-to-visual-end ()
  (let ((buf (get-buffer-create "*pi-gui-table-kill-line*")))
    (unwind-protect
        (progn
          (switch-to-buffer buf)
          (pilish-chat-mode)
          (remove-hook 'window-configuration-change-hook
                       #'pilish--maybe-refresh-hot-tail-tables t)
          (let ((inhibit-read-only t))
            (insert "before\n"
                    "| Name | Description |\n"
                    "|------|-------------|\n"
                    "| Auth | OAuth2 with refresh tokens and renewal |\n"
                    "| Other | short |\n"
                    "after\n"))
          (font-lock-ensure)
          (pilish--decorate-tables-in-region (point-min) (point-max) 30)
          (goto-char (point-min))
          (search-forward "| Auth |")
          (let* ((window (selected-window))
                 (raw-before (buffer-substring-no-properties
                              (point-min) (point-max)))
                 (row-start (line-beginning-position))
                 (row-end (line-end-position))
                 (overlay (cl-find-if
                           (lambda (candidate)
                             (and (overlay-get candidate 'pilish-table-display)
                                  (= (overlay-start candidate) row-start)))
                           (overlays-in row-start (1+ row-start))))
                 (display-lines (and overlay
                                     (split-string
                                      (string-trim-right
                                       (overlay-get overlay 'display) "\n+")
                                      "\n")))
                 (expected-copy (buffer-substring-no-properties (point) row-end))
                 before-y after-y)
            (should (> (length display-lines) 1))
            (redisplay)
            (setq before-y (cdr (posn-x-y (posn-at-point (point) window))))
            (let ((kill-read-only-ok t)
                  (kill-ring nil)
                  (kill-ring-yank-pointer nil)
                  (last-command nil))
              (execute-kbd-macro (kbd "C-k"))
              (should (= (point) row-end))
              (should (equal (current-kill 0) expected-copy)))
            (redisplay)
            (setq after-y (cdr (posn-x-y (posn-at-point (point) window))))
            (should (= (point) row-end))
            (should (> after-y before-y))
            (should (equal raw-before
                           (buffer-substring-no-properties
                            (point-min) (point-max))))))
      (kill-buffer buf))))

;;;; Content Tests

(ert-deftest pilish-gui-test-terminal-image-mode-preserves-graphical-preview ()
  "Opting into terminal images leaves graphical previews unchanged."
  (unless (and (display-images-p) (image-type-available-p 'png))
    (ert-skip "This display cannot render PNG images"))
  (let ((buffer (generate-new-buffer " *pilish-gui-terminal-mode*"))
        (was-enabled pilish-terminal-image-mode))
    (unwind-protect
        (save-window-excursion
          (switch-to-buffer buffer)
          (pilish-chat-mode)
          (pilish--display-tool-end
           "generate" nil
           (list (list :type "image" :mimeType "image/png"
                       :data (pilish-test--prompt-image-base64 'png)))
           nil nil)
          (let* ((position (text-property-any (point-min) (point-max)
                                              'pilish-image-preview t))
                 (spec (get-text-property position 'display)))
            (execute-kbd-macro (kbd "M-x pilish-terminal-image-mode RET"))
            (should pilish-terminal-image-mode)
            (pilish--terminal-image-update)
            (should-not pilish--terminal-image-overlays)
            (should (eq spec (get-char-property position 'display (selected-window))))
            (should (> (car (image-size spec t)) 0))
            (goto-char (point-min))
            (redisplay t)
            (pilish-gui-test--large-evidence
             "terminal-mode-graphical"
             (list :enabled pilish-terminal-image-mode
                   :same-image-spec t :terminal-overlays nil))
            (execute-kbd-macro (kbd "M-x pilish-terminal-image-mode RET"))
            (should-not pilish-terminal-image-mode)
            (should (eq spec (get-text-property position 'display)))))
      (pilish-terminal-image-mode (if was-enabled 1 -1))
      (when (buffer-live-p buffer)
        (with-current-buffer buffer (set-buffer-modified-p nil))
        (kill-buffer buffer)))))

(ert-deftest pilish-gui-test-tool-result-image-has-real-display-property ()
  "A real PNG result inserts an image display property in graphical Emacs."
  (unless (and (display-images-p) (image-type-available-p 'png))
    (ert-skip "This Emacs display cannot render PNG images"))
  (let ((buffer (get-buffer-create "*pi-gui-image-preview*")))
    (unwind-protect
        (progn
          (switch-to-buffer buffer)
          (pilish-chat-mode)
          (let ((block (pilish--display-tool-start
                        "generate" nil "gui-image")))
            (pilish--display-tool-end
             "generate" nil
             '((:type "image"
                :mimeType "image/png"
                :data "iVBORw0KGgoAAAANSUhEUgAAAAIAAAABCAYAAAD0In+KAAAADklEQVR4nGP4z8DwHwQBEPgD/U6VwW8AAAAASUVORK5CYII="))
             nil nil block))
          (redisplay)
          (let* ((position
                  (text-property-any (point-min) (point-max)
                                     'pilish-image-preview t))
                 (display (and position
                               (get-text-property position 'display)))
                 (size (and display (image-size display t))))
            (should position)
            (should (eq 'image (car-safe display)))
            (should (consp size))
            (should (> (car size) 0))
            (should (> (cdr size) 0))))
      (kill-buffer buffer))))

(ert-deftest pilish-gui-test-image-render-before-graphical-display ()
  "Images prepared without a graphical window display without history reload."
  (unless (and (display-images-p)
               (image-type-available-p 'png)
               (image-type-available-p 'svg))
    (ert-skip "This Emacs display cannot render PNG and SVG images"))
  (save-window-excursion
    (dolist (type '(png svg))
      (let ((buffer (generate-new-buffer " *pilish-gui-hidden-image*"))
            (source "<svg xmlns=\"http://www.w3.org/2000/svg\" width=\"600\" height=\"200\"><rect width=\"600\" height=\"200\" fill=\"#369\"/></svg>")
            display position)
        (unwind-protect
            (progn
              (with-current-buffer buffer
                (pilish-chat-mode)
                ;; Emulate rendering before any graphical client connects.
                ;; Use real image decoders, not a fabricated display spec.
                (cl-letf (((symbol-function 'display-images-p)
                           (lambda (&rest _) nil)))
                  (if (eq type 'png)
                      (pilish--display-tool-end
                       "generate" nil
                       (list (list :type "image" :mimeType "image/png"
                                   :data (pilish-test--prompt-image-base64 'png)))
                       nil nil)
                    (pilish--display-tool-end
                     "read" '(:path "/missing/returned.svg")
                     (list (list :type "text" :text source)) nil nil)))
                (setq position (text-property-any (point-min) (point-max)
                                                  'pilish-image-preview t)
                      display (and position (get-text-property position 'display)))
                (should (eq 'image (car-safe display))))
              ;; This is the only action needed to show the prepared image:
              ;; no tool toggle, new result or history rebuild.
              (switch-to-buffer buffer)
              (delete-other-windows)
              (goto-char (point-min))
              (font-lock-ensure)
              (redisplay t)
              (should (eq display (get-text-property position 'display)))
              (let ((size (image-size display t)))
                (should (> (car size) 0))
                (should (> (cdr size) 0))
                (when (eq type 'svg)
                  (should (= (car size) 600))
                  (should (= (cdr size) 200)))
                (pilish-gui-test--large-evidence
                 (format "image-before-gui-%s" type)
                 (list :action 'switch-to-buffer :type type
                       :rendered-without-graphical-window t
                       :same-display-spec t :pixel-size size
                       :package-user-dir package-user-dir :window-system window-system
                       :render-library (symbol-file 'pilish--render-content-image-preview)))))
          (when (buffer-live-p buffer)
            (with-current-buffer buffer (set-buffer-modified-p nil))
            (kill-buffer buffer)))))))

(ert-deftest pilish-gui-test-startup-logo-renders-real-image ()
  "The startup heading renders the real SVG logo on image-capable displays.
The 1.5em image glyph makes the heading row taller than a text row and
pushes the heading text right of the logo box."
  (unless (and (display-images-p) (image-type-available-p 'svg))
    (ert-skip "This Emacs display cannot render SVG images"))
  (let ((buffer (get-buffer-create "*pi-gui-startup-logo*")))
    (unwind-protect
        (progn
          (switch-to-buffer buffer)
          (pilish-chat-mode)
          (let ((inhibit-read-only t))
            (insert (pilish--format-startup-header))
            (font-lock-ensure)
            (goto-char (point-min))
            (set-window-start (selected-window) (point-min))
            (redisplay)
            (should (get-text-property 1 'line-prefix))
            ;; A rendered 1.5em image makes this row taller than a text row.
            (should (> (line-pixel-height) (frame-char-height)))
            ;; Heading text starts right of the logo box plus gap.
            (should (> (car (posn-x-y (posn-at-point (point-min))))
                       (frame-char-width)))))
      (kill-buffer buffer))))

(ert-deftest pilish-gui-test-read-svg-has-real-display-property ()
  "A complete standalone SVG returned by read renders graphically."
  (unless (and (display-images-p) (image-type-available-p 'svg))
    (ert-skip "This Emacs display cannot render SVG images"))
  (let ((buffer (get-buffer-create "*pi-gui-svg-preview*"))
        (source
         "<svg xmlns=\"http://www.w3.org/2000/svg\" width=\"2\" height=\"1\"><rect width=\"2\" height=\"1\" fill=\"#369\"/></svg>"))
    (unwind-protect
        (progn
          (switch-to-buffer buffer)
          (pilish-chat-mode)
          (pilish--display-tool-end
           "read" '(:path "/missing/returned.svg")
           (list (list :type "text" :text source)) nil nil)
          (redisplay)
          (let* ((position
                  (text-property-any (point-min) (point-max)
                                     'pilish-image-preview t))
                 (display (and position
                               (get-text-property position 'display)))
                 (size (and display (image-size display t))))
            (should position)
            (should (eq 'image (car-safe display)))
            (should (consp size))
            (should (> (car size) 0))
            (should (> (cdr size) 0))))
      (kill-buffer buffer))))

(ert-deftest pilish-gui-test-content-tool-output-shown ()
  "Test that fake-backed tool output appears in chat and in the tool block."
  (pilish-gui-test-with-fresh-session
    (:backend fake :fake-scenario "tool-read")
    (pilish-gui-test-send "Use the fake read tool")
    (should (pilish-gui-test-chat-contains "read /tmp/fake-tool.txt"))
    (should (pilish-gui-test-chat-text-in-tool-block-p "fake tool output"))
    (should (pilish-gui-test-chat-contains "Tool finished"))))

(ert-deftest pilish-gui-test-tool-overlay-bounded ()
  "Test that the tool overlay stops before later assistant text.
Regression: `pilish--tool-overlay-finalize' must replace the
rear-advance overlay before assistant text continues after the tool block."
  (pilish-gui-test-with-fresh-session
    (:backend fake :fake-scenario "tool-read")
    (pilish-gui-test-send "Use the fake read tool")
    (with-current-buffer (plist-get pilish-gui-test--session :chat-buffer)
      (goto-char (point-min))
      (search-forward "fake tool output")
      (let* ((tool-pos (match-beginning 0))
             (tool-overlay (seq-find
                            (lambda (ov) (overlay-get ov 'pilish-tool-block))
                            (overlays-at tool-pos))))
        (should tool-overlay))
      (goto-char (point-min))
      (search-forward "Tool finished")
      (let* ((assistant-pos (match-beginning 0))
             (tool-overlay (seq-find
                            (lambda (ov) (overlay-get ov 'pilish-tool-block))
                            (overlays-at assistant-pos))))
        (should-not tool-overlay)))))

(ert-deftest pilish-gui-test-markup-toggle-through-menu ()
  "Real menu keys reveal and re-hide Markdown source."
  (pilish-gui-test-with-fresh-session
    (:backend fake :fake-scenario "prompt-lifecycle")
    (let ((chat (plist-get pilish-gui-test--session :chat-buffer))
          (raw "A **bold** [link](https://example.org).")
          (rendered "A bold link."))
      (with-current-buffer chat
        (pilish--display-history-messages
         (vector
          (list :role "assistant" :timestamp 1784817120000 :provider "saved"
                :model "m"
                :content (vector (list :type "text" :text raw)))))
        (font-lock-ensure))
      (select-window (pilish-gui-test-chat-window))
      (let ((visible (pilish--visible-text (point-min) (point-max))))
        (should (string-match-p (regexp-quote rendered) visible))
        (should-not (string-match-p (regexp-quote raw) visible)))
      (execute-kbd-macro (kbd "C-c C-p v"))
      (font-lock-ensure)
      (redisplay)
      (should-not md-ts-hide-markup)
      (should (string-match-p
               (regexp-quote raw)
               (pilish--visible-text (point-min) (point-max))))
      (execute-kbd-macro (kbd "C-c C-p v"))
      (font-lock-ensure)
      (redisplay)
      (should md-ts-hide-markup)
      (should (string-match-p (regexp-quote raw) (buffer-string)))
      (let ((visible (pilish--visible-text (point-min) (point-max))))
        (should (string-match-p (regexp-quote rendered) visible))
        (should-not (string-match-p (regexp-quote raw) visible))))))

(ert-deftest pilish-gui-test-copy-link-targets-with-w ()
  "`w' copies URL and local-file link targets from a live chat."
  (pilish-gui-test-with-fresh-session
    (:backend fake :fake-scenario "prompt-lifecycle")
    (let ((chat (plist-get pilish-gui-test--session :chat-buffer)))
      (with-current-buffer chat
        (pilish--display-history-messages
         [(:role "assistant" :timestamp 1784817120000 :provider "saved"
           :model "m"
           :content [(:type "text" :text
                            "Links: [repo](https://github.com/dnouri/pilish), [report](file:///tmp/gui-report.md), and [notes](/tmp/gui-notes.md).")])])
        (font-lock-ensure))
      (select-window (pilish-gui-test-chat-window))
      (dolist (case '(("repo" . "https://github.com/dnouri/pilish")
                      ("report" . "file:///tmp/gui-report.md")
                      ("notes" . "/tmp/gui-notes.md")))
        (let ((kill-ring nil)
              (kill-ring-yank-pointer nil))
          (goto-char (point-min))
          (search-forward (car case))
          (goto-char (match-beginning 0))
          (execute-kbd-macro "w")
          (should (equal (car kill-ring) (cdr case))))))))

;;;; Session Teardown Tests

(defun pilish-gui-test--tool-block-fingerprint (chat)
  "Return CHAT's hot and cold tool block positions."
  (with-current-buffer chat
    (list :hot (sort (mapcar #'overlay-start
                             (seq-filter
                              (lambda (ov) (overlay-get ov 'pilish-tool-block))
                              (overlays-in (point-min) (point-max))))
                     #'<)
          :cold (let (starts (pos (point-min)))
                  (while (setq pos (text-property-not-all
                                    pos (point-max) 'pilish-cold-tool-block nil))
                    (push pos starts)
                    (setq pos (or (next-single-property-change
                                   pos 'pilish-cold-tool-block)
                                  (point-max))))
                  (nreverse starts)))))

(ert-deftest pilish-gui-test-killing-session-keeps-other-chat-tool-blocks ()
  "`C-x k' on one session's chat leaves another session's tool blocks intact.
With `hidden' input display each session shows only its chat, so the
other session's chat is the most recent buffer when one is killed."
  (let ((pilish-input-window-display 'hidden))
    (pilish-gui-test-with-fresh-session
      (:backend fake :fake-scenario "tool-read")
      (pilish-gui-test-send "read the fake file")
      (let* ((chat-c (plist-get pilish-gui-test--session :chat-buffer))
             (before (pilish-gui-test--tool-block-fingerprint chat-c))
             (backend (pilish-gui-test--backend-spec 'fake "prompt-lifecycle"))
             (pilish-executable (plist-get backend :executable))
             (pilish-extra-args (plist-get backend :extra-args))
             (default-directory "/tmp/")
             (pilish-quit-without-confirmation t)
             (others nil))
        (should (or (plist-get before :hot) (plist-get before :cold)))
        (pilish-gui-test--large-evidence
         "kill-before" (list :chat (buffer-name chat-c) :tool-blocks before))
        (unwind-protect
            (progn
              ;; Open two more sessions; each shows its own chat and input.
              (dolist (name '("kill-b" "kill-a"))
                (pilish name)
                (let ((chat (get-buffer
                             (format "*pilish-chat:/tmp/<%s>*" name))))
                  (should (pilish-test-wait-until
                           (lambda ()
                             (and chat (process-live-p
                                        (buffer-local-value 'pilish--process chat))))
                           pilish-test-gui-timeout pilish-test-poll-interval))
                  (push chat others)))
              (let ((chat-a (car others)))
                (should (get-buffer-window chat-a))
                (select-window (get-buffer-window chat-a))
                (execute-kbd-macro (kbd "C-x k RET"))
                (should-not (buffer-live-p chat-a)))
              (should (equal (pilish-gui-test--tool-block-fingerprint chat-c)
                             before))
              (switch-to-buffer chat-c)
              (redisplay t)
              (pilish-gui-test--large-evidence
               "kill-after"
               (list :chat (buffer-name chat-c)
                     :tool-blocks (pilish-gui-test--tool-block-fingerprint
                                   chat-c))))
          (apply #'pilish-test--kill-live-buffers others))))))

;;;; Extension Command Tests

(ert-deftest pilish-gui-test-extension-command-returns-to-idle ()
  "Fake extension command without a visible turn returns to idle."
  (pilish-gui-test-with-fresh-session
    (:backend fake :fake-scenario "extension-noop")
    (pilish-gui-test-send "/test-noop" t)
    (should (pilish-gui-test-wait-for-idle 2))))

(ert-deftest pilish-gui-test-extension-custom-message-displayed ()
  "Fake extension command displays a custom message in chat."
  (pilish-gui-test-with-fresh-session
    (:backend fake :fake-scenario "extension-message")
    (pilish-gui-test-send "/test-message")
    (should (pilish-gui-test-chat-contains "Test message from extension"))))

(ert-deftest pilish-gui-test-extension-session-metadata-updates-header ()
  "An extension's rename and thinking change show in the live header line."
  (pilish-gui-test-with-fresh-session
    (:backend fake :fake-scenario "extension-session-metadata")
    (let* ((chat-win (pilish-gui-test-chat-window))
           (header (lambda ()
                     (with-selected-window chat-win
                       (format-mode-line header-line-format)))))
      (redisplay t)
      (should-not (string-match-p "Named by extension" (funcall header)))
      (should-not (string-match-p "high" (funcall header)))
      (pilish-gui-test--large-evidence
       "session-metadata-before" (list :chat-header (funcall header)))
      (pilish-gui-test-send "/test-session-metadata" t)
      (should (pilish-test-wait-until
               (lambda ()
                 (redisplay t)
                 (let ((text (funcall header)))
                   (and (string-match-p "Named by extension" text)
                        (string-match-p "high" text))))
               pilish-test-gui-timeout pilish-test-poll-interval))
      (should (pilish-gui-test-wait-for-idle 2))
      (pilish-gui-test--large-evidence
       "session-metadata-after" (list :chat-header (funcall header))))))

(ert-deftest pilish-gui-test-extension-status-functions-follow-header ()
  "Status functions see each change the header line shows, and the reset."
  (pilish-gui-test-with-fresh-session
    (:backend fake :fake-scenario "extension-status")
    (let* ((chat (plist-get pilish-gui-test--session :chat-buffer))
           (chat-win (pilish-gui-test-chat-window))
           (calls nil)
           (record (lambda (buffer key text)
                     (push (list (eq buffer chat) key text) calls)))
           (header (lambda ()
                     (redisplay t)
                     (with-selected-window chat-win
                       (format-mode-line header-line-format)))))
      (add-hook 'pilish-extension-status-functions record)
      (unwind-protect
          (progn
            (pilish-gui-test-send "/test-status")
            (should (pilish-gui-test-chat-contains "Statuses set"))
            (should (string-match-p "⏸ plan · synced" (funcall header)))
            (should (equal (pilish-session-extension-status chat)
                           '(("plan" . "⏸ plan") ("git" . "synced"))))
            ;; Clearing the never-set "stale" status reports nothing.
            (should (equal (reverse calls)
                           '((t "git" "synced") (t "plan" "⏸ plan"))))
            (pilish-gui-test--large-evidence
             "status-set"
             (list :header (funcall header)
                   :statuses (pilish-session-extension-status chat)
                   :calls (reverse calls)))
            ;; The same statuses again change nothing and report nothing.
            (setq calls nil)
            (pilish-gui-test-send "/test-status")
            (should-not calls)
            (should (string-match-p "⏸ plan · synced" (funcall header)))
            ;; A new session clears the header and reports each cleared key.
            (select-window chat-win)
            (pilish-gui-test--large-command (kbd "C-c C-n") 'pilish-new-session)
            (should (pilish-test-wait-until
                     (lambda ()
                       (with-current-buffer chat
                         (and (not (pilish--session-transition-active-p))
                              (not (pilish-session-extension-status chat)))))
                     pilish-test-gui-timeout pilish-test-poll-interval))
            (should (equal (reverse calls) '((t "plan" nil) (t "git" nil))))
            (let ((text (funcall header)))
              (should-not (string-match-p "synced\\|plan" text))
              (should (string-match-p "idle" text)))
            (pilish-gui-test--large-evidence
             "status-cleared"
             (list :header (funcall header)
                   :statuses (pilish-session-extension-status chat)
                   :calls (reverse calls))))
        (remove-hook 'pilish-extension-status-functions record)))))

(ert-deftest pilish-gui-test-extension-confirm-response-displayed ()
  "Fake extension confirm response triggers the displayed follow-up message."
  (pilish-gui-test-with-fresh-session
    (:backend fake :fake-scenario "extension-confirm")
    (cl-letf (((symbol-function 'yes-or-no-p) (lambda (_prompt) t)))
      (pilish-gui-test-send "/test-confirm")
      (should (pilish-gui-test-chat-contains "CONFIRMED")))))

;; The editor scenario answers asynchronously, so these tests drive the editor
;; buffer with real keys while the fake waits for the response.
(defun pilish-gui-test--editor-buffer ()
  "Return the live extension editor buffer, waiting for it to appear."
  (let (editor)
    (should (pilish-test-wait-until
             (lambda ()
               (setq editor (seq-find
                             (lambda (buffer)
                               (eq (buffer-local-value 'major-mode buffer)
                                   'pilish-editor-mode))
                             (buffer-list))))
             pilish-test-gui-timeout pilish-test-poll-interval))
    editor))

(defmacro pilish-gui-test--with-editor-responses (var &rest body)
  "Run BODY with VAR collecting the extension UI responses Pilish sends.
Responses still reach the fake subprocess."
  (declare (indent 1) (debug (symbolp body)))
  (let ((advice (make-symbol "advice")))
    `(let* ((,var nil)
            (,advice (lambda (orig process response)
                       (push response ,var)
                       (funcall orig process response))))
       (advice-add 'pilish--send-extension-ui-response :around ,advice)
       (unwind-protect (progn ,@body)
         (advice-remove 'pilish--send-extension-ui-response ,advice)))))

(defun pilish-gui-test--editor-open-with-draft (draft)
  "Run the editor command, then type DRAFT into the input while it is open.
Return the selected editor buffer."
  (pilish-gui-test-send "/test-editor" t)
  (let ((editor (pilish-gui-test--editor-buffer))
        (input-buf (plist-get pilish-gui-test--session :input-buffer)))
    (with-current-buffer input-buf
      (insert draft))
    (should (get-buffer-window editor))
    (select-window (get-buffer-window editor))
    (should (eq (current-buffer) editor))
    (redisplay)
    editor))

(defun pilish-gui-test--editor-evidence (name editor responses)
  "Capture editor lifecycle state NAME for EDITOR and sent RESPONSES."
  (let ((input (plist-get pilish-gui-test--session :input-buffer)))
    (pilish-gui-test--large-evidence
     name
     (list :windows (mapcar (lambda (window) (buffer-name (window-buffer window)))
                           (window-list))
           :editor-live (buffer-live-p editor)
           :editor-text (when (buffer-live-p editor)
                          (with-current-buffer editor (buffer-string)))
           :input-mode (buffer-local-value 'major-mode input)
           :input-text (with-current-buffer input (buffer-string))
           :draft-hash (with-current-buffer input (secure-hash 'sha256 (buffer-string)))
           :responses responses :package-user-dir package-user-dir
           :window-system window-system
           :render-library (symbol-file 'pilish--extension-ui-editor)))))

(ert-deftest pilish-gui-test-extension-editor-submits-edited-text ()
  "The editor opens prefilled, sends the edited text, and keeps the draft."
  (pilish-gui-test-with-fresh-session
    (:backend fake :fake-scenario "extension-editor")
    (pilish-gui-test--with-editor-responses responses
      (let* ((input-buf (plist-get pilish-gui-test--session :input-buffer))
             (editor (pilish-gui-test--editor-open-with-draft "unsent draft"))
             (draft-hash (with-current-buffer input-buf
                           (secure-hash 'sha256 (buffer-string)))))
        (should (string-prefix-p "*pilish-editor: Spike Editor*" (buffer-name editor)))
        (should (equal (with-current-buffer editor (buffer-string))
                       "first line\nsecond line"))
        (let ((mode (buffer-local-value 'major-mode input-buf)))
          (pilish-gui-test--editor-evidence "submit-before" editor responses)
          (execute-kbd-macro (kbd "RET e d i t e d"))
          (execute-kbd-macro (kbd "C-c C-c"))
          (should (eq mode (buffer-local-value 'major-mode input-buf))))
        (pilish-gui-test--editor-evidence "submit-after" editor responses)
        (should (= 2 (length (window-list))))
        (should-not (buffer-live-p editor))
        (should (pilish-gui-test-wait-for-idle))
        (should (pilish-test-wait-until
                 (lambda () (pilish-gui-test-chat-contains "EDITOR SUBMITTED"))
                 pilish-test-gui-timeout pilish-test-poll-interval))
        (should (= (length responses) 1))
        (should (equal (plist-get (car responses) :value)
                       "first line\nsecond line\nedited"))
        (should (equal (with-current-buffer input-buf
                         (secure-hash 'sha256 (buffer-string)))
                       draft-hash))))))

(ert-deftest pilish-gui-test-extension-editor-cancel-keeps-draft ()
  "Cancelling the editor sends one cancellation and keeps the draft."
  (pilish-gui-test-with-fresh-session
    (:backend fake :fake-scenario "extension-editor")
    (pilish-gui-test--with-editor-responses responses
      (let* ((input-buf (plist-get pilish-gui-test--session :input-buffer))
             (editor (pilish-gui-test--editor-open-with-draft "unsent draft"))
             (draft-hash (with-current-buffer input-buf
                           (secure-hash 'sha256 (buffer-string)))))
        (let ((mode (buffer-local-value 'major-mode input-buf)))
          (pilish-gui-test--editor-evidence "cancel-before" editor responses)
          (execute-kbd-macro (kbd "d i s c a r d e d"))
          (execute-kbd-macro (kbd "C-c C-k"))
          (should (eq mode (buffer-local-value 'major-mode input-buf))))
        (pilish-gui-test--editor-evidence "cancel-after" editor responses)
        (should (= 2 (length (window-list))))
        (should-not (buffer-live-p editor))
        (should (pilish-test-wait-until
                 (lambda () (pilish-gui-test-chat-contains "EDITOR CANCELLED"))
                 pilish-test-gui-timeout pilish-test-poll-interval))
        (should (equal responses
                       (list (list :type "extension_ui_response"
                                   :id (plist-get (car responses) :id)
                                   :cancelled t))))
        (should (string-prefix-p "ext-" (plist-get (car responses) :id)))
        (should (equal (with-current-buffer input-buf
                         (secure-hash 'sha256 (buffer-string)))
                       draft-hash))))))

(defun pilish-gui-test--editor-lifecycle (action)
  "Drive editor lifecycle ACTION while protecting the session prompt."
  (pilish-gui-test-with-fresh-session
    (:backend fake :fake-scenario "extension-editor")
    (pilish-gui-test--with-editor-responses responses
      (let* ((input (plist-get pilish-gui-test--session :input-buffer))
             (editor (pilish-gui-test--editor-open-with-draft "unsent draft"))
             (draft (with-current-buffer input (buffer-string)))
             (mode (buffer-local-value 'major-mode input))
             (text (with-current-buffer editor (buffer-string)))
             (retained (memq action '(mode reinitialize))))
        (unwind-protect
            (progn
              (pilish-gui-test--editor-evidence (format "%s-before" action) editor responses)
              (pcase action
                ('kill (execute-kbd-macro (kbd "M-x kill-buffer RET RET")))
                ('stop
                 (select-window (get-buffer-window input))
                 (execute-kbd-macro (kbd "C-c C-k")))
                ('exit (delete-process (plist-get pilish-gui-test--session :process)))
                ('mode (execute-kbd-macro (kbd "M-x text-mode RET")))
                ('reinitialize (execute-kbd-macro (kbd "M-x pilish-editor-mode RET"))))
              (pilish-gui-test--editor-evidence (format "%s-after" action) editor responses)
              (should (eq (buffer-live-p editor) (and retained t)))
              (should-not (get-buffer-window editor t))
              (should (= 2 (length (window-list))))
              (should (eq mode (buffer-local-value 'major-mode input)))
              (should (equal (if (eq action 'exit)
                                 (concat "/test-editor\n\n" draft)
                               draft)
                             (with-current-buffer input (buffer-string))))
              (if (eq action 'exit)
                  (should-not responses)
                (should (= 1 (length responses)))
                (should (eq t (plist-get (car responses) :cancelled)))
                (should (pilish-test-wait-until
                         (lambda () (pilish-gui-test-chat-contains "EDITOR CANCELLED"))
                         pilish-test-gui-timeout pilish-test-poll-interval)))
              (when retained
                (should (equal text (with-current-buffer editor (buffer-string))))
                (should (eq (buffer-local-value 'major-mode editor)
                            (if (eq action 'mode) 'text-mode 'pilish-editor-mode)))
                (should-not (memq #'pilish--editor-release
                                  (buffer-local-value 'kill-buffer-hook editor)))
                (should-not (memq #'pilish--editor-release
                                  (buffer-local-value 'change-major-mode-hook editor)))
                (kill-buffer editor)
                (should (= 1 (length responses)))))
          (when (buffer-live-p editor) (kill-buffer editor)))))))

(ert-deftest pilish-gui-test-extension-editor-kill-restores-layout ()
  "Killing the editor cancels once and restores the two session windows."
  (pilish-gui-test--editor-lifecycle 'kill))

(ert-deftest pilish-gui-test-extension-editor-stop-restores-layout ()
  "Stop cancels a non-streaming extension command and restores its windows."
  (pilish-gui-test--editor-lifecycle 'stop))

(ert-deftest pilish-gui-test-extension-editor-exit-restores-layout ()
  "Process exit restores the session windows without sending to a dead peer."
  (pilish-gui-test--editor-lifecycle 'exit))

(ert-deftest pilish-gui-test-extension-editor-mode-change-keeps-text ()
  "Changing mode cancels once and retains editor text without changing the prompt."
  (pilish-gui-test--editor-lifecycle 'mode))

(ert-deftest pilish-gui-test-extension-editor-reinitialize-keeps-text ()
  "Reinitializing editor mode releases its request but retains the text buffer."
  (pilish-gui-test--editor-lifecycle 'reinitialize))

;;;; Tool Toggle Tests

(ert-deftest pilish-gui-test-tool-toggle-expand-collapse-cycle ()
  "Tool controls and thinking carets accept keyboard and mouse toggles.
Capture text/image ordering, completed thinking and both cold projections."
  (require 'pilish-arguments-test)
  (let ((width (frame-width)) (height (frame-height))
        (pilish-tool-preview-lines 2))
    (unwind-protect
        (dolist (columns '(104 54))
          (set-frame-size nil columns 45)
          (sit-for 0.1)
          (let ((buf (generate-new-buffer " *pilish-gui-bottom-controls*")))
            (unwind-protect
                (save-window-excursion
                  (delete-other-windows)
                  (switch-to-buffer buf)
                  (pilish-chat-mode)
                  (setq pilish--thinking-display 'hidden)
                  (pilish--render-history-thinking "\nPlan the work\n\n\nRead the file\n\nCheck the result\n\n")
                  (let* ((block (pilish--display-tool-start "read" '(:path "/tmp/test.txt") "root"))
                         (overlay (pilish--tool-block-overlay block))
                         (window (selected-window)))
                    (pilish--display-tool-end
                     "read" '(:path "/tmp/test.txt")
                     (list (list :type "text" :text
                                 (mapconcat (lambda (n) (format "Line %02d of file" n))
                                            (number-sequence 1 20) "\n"))
                           (list :type "image" :mimeType "image/png"
                                 :data (pilish-test--prompt-image-base64 'png)))
                     nil nil block)
                    (cl-labels
                        ((footer ()
                           (goto-char (button-start (pilish--find-toggle-button-in-region
                                                     (overlay-start overlay) (overlay-end overlay)))))
                         (capture (state)
                           (goto-char (point-min))
                           (set-window-start window (point-min) t)
                           (redisplay t)
                           (pilish-gui-test--large-evidence
                            (format "bottom-%d-%s" columns state)
                            (list :width (window-body-width) :state state
                                  :raw (buffer-substring-no-properties (point-min) (point-max))
                                  :visible (pilish-arguments-test--visible-text)
                                  :window-start (window-start) :point (point)
                                  :package-user-dir package-user-dir :window-system window-system
                                  :render-library (symbol-file 'pilish--insert-tool-output-section)))))
                      (font-lock-ensure)
                      (should-not (string-match-p "Line 20" (buffer-string)))
                      (footer)
                      (should (looking-at-p "… 18 more lines"))
                      (should (equal (pilish-arguments-test--gutter (point)) "▸"))
                      (should (> (point) (text-property-any (point-min) (point-max)
                                                           'pilish-image-preview t)))
                      (should-not (pilish--file-target-at-point))
                      (should (pilish-gui-test--tool-margin-position window (point)))
                      (capture "collapsed")
                      (footer)
                      (execute-kbd-macro (kbd "<tab>"))
                      (should (string-match-p "Line 20" (buffer-string)))
                      (footer)
                      (should (looking-at-p "Show less"))
                      (should (equal (pilish-arguments-test--gutter (point)) "▾"))
                      (capture "expanded")
                      (footer)
                      (let ((hit (pilish-gui-test--tool-margin-position window (point))))
                        (should hit)
                        (pilish--disclosure-click (list 'mouse-1 hit)))
                      (should-not (string-match-p "Line 20" (buffer-string)))
                      ;; Re-expansion from the newly shortened block must remain local.
                      (execute-kbd-macro (kbd "TAB"))
                      (should (string-match-p "Line 20" (buffer-string)))
                      (footer)
                      (execute-kbd-macro (kbd "RET"))
                      (should-not (string-match-p "Line 20" (buffer-string)))
                      (footer)
                      (execute-kbd-macro (kbd "RET"))
                      (should (string-match-p "Line 20" (buffer-string)))
                      (goto-char (point-min))
                      (re-search-forward "^> Thinking: Plan the work… (2 more lines)$")
                      (beginning-of-line)
                      (should-not (button-at (point)))
                      (should (get-text-property (point) 'pilish-disclosure-hit))
                      (let ((hit (pilish-gui-test--tool-margin-position window (point))))
                        (should hit)
                        (pilish--disclosure-click (list 'mouse-1 hit)))
                      (should (string-match-p "> Check the result\n\nread /tmp/test\\.txt"
                                              (buffer-string)))
                      (capture "thinking-expanded")
                      (re-search-forward "^> Check the result$")
                      (beginning-of-line)
                      (execute-kbd-macro (kbd "TAB"))
                      (should-not (string-match-p "^> Check the result" (buffer-string)))
                      (let ((other (pilish--display-tool-start "read" '(:path "/tmp/second.txt") "other")))
                        (pilish--display-tool-end "read" '(:path "/tmp/second.txt")
                                                  [(:type "text" :text "A\nB\nC\nD")] nil nil other)
                        (pilish--cool-completed-tool-blocks
                         (list overlay (pilish--tool-block-overlay other))))
                      (should (string-match-p "Line 20" (buffer-string)))
                      (should-not (string-match-p "Show less\\|^Output$" (buffer-string)))
                      (should-not (pilish--tool-block-output-view block))
                      (let ((start (text-property-not-all (point-min) (point-max) 'pilish-cold-tool-block nil)))
                        (should-not (text-property-not-all start (point-max) 'pilish-tool-toggle nil))
                        (should-not (text-property-not-all start (point-max) 'pilish-disclosure-hit nil)))
                      (capture "cooled"))))
              (when (buffer-live-p buf)
                (with-current-buffer buf (set-buffer-modified-p nil))
                (kill-buffer buf)))))
      (set-frame-size nil width height)
      (sit-for 0.1))))

(ert-deftest pilish-gui-test-short-thinking-stays-visible-without-caret ()
  "Hidden display collapses long thinking but leaves a short summary readable.
The summary has no margin caret, and TAB on it reaches the turn outline."
  (require 'pilish-arguments-test)
  (let ((buf (generate-new-buffer " *pilish-gui-short-thinking*")))
    (unwind-protect
        (save-window-excursion
          (delete-other-windows)
          (switch-to-buffer buf)
          (pilish-chat-mode)
          (pilish--set-chat-thinking-display 'hidden)
          (pilish--display-history-messages
           [(:role "user" :content "Review the build" :timestamp 1784817120000)
            (:role "assistant" :timestamp 1784817120000
             :content [(:type "thinking" :thinking "**Reading first 80 lines**")
                       (:type "text" :text "The header is fine.")
                       (:type "thinking"
                        :thinking "Compare the flags.\n\nCheck the linker.\n\nRead the log.")
                       (:type "text" :text "The linker flags differ.")])])
          (font-lock-ensure)
          (let ((window (selected-window))
                (outline-called nil))
            (cl-labels ((capture (state)
                          (pilish-gui-test--large-evidence
                           (format "short-thinking-%s" state)
                           (list :state state
                                 :visible (pilish-arguments-test--visible-text)
                                 :window-system window-system))))
              (goto-char (point-min))
              (search-forward "> **Reading first 80 lines**")
              (beginning-of-line)
              (should-not (get-text-property (point) 'pilish-disclosure-hit))
              (should-not (pilish-gui-test--tool-margin-position window (point)))
              (re-search-forward "^> Thinking: Compare the flags\\.… (2 more lines)$")
              (beginning-of-line)
              (should (pilish-gui-test--tool-margin-position window (point)))
              (capture "hidden")
              (goto-char (point-min))
              (search-forward "Reading first 80 lines")
              (let ((before (buffer-string)))
                (cl-letf (((symbol-function 'outline-cycle)
                           (lambda (&rest _) (setq outline-called t))))
                  (execute-kbd-macro (kbd "TAB")))
                (should outline-called)
                (should (equal before (buffer-string))))
              (pilish-toggle-thinking-display)
              (should (string-match-p "^> Read the log\\.$" (buffer-string)))
              (should (string-match-p "^> \\*\\*Reading first 80 lines\\*\\*$"
                                      (buffer-string)))
              (capture "visible"))))
      (when (buffer-live-p buf)
        (with-current-buffer buf (set-buffer-modified-p nil))
        (kill-buffer buf)))))

(defun pilish-gui-test--duration-geometry (window block &optional stacked)
  "Assert BLOCK's actual footer coordinates in WINDOW, expecting STACKED rows.
With nil BLOCK, inspect the buffer's inert cold footer instead.
Return observations suitable for the graphical evidence file."
  (let* ((footer (if block
                     (marker-position (pilish--tool-output-view-footer-start
                                       (pilish--tool-block-output-view block)))
                   (text-property-not-all (point-min) (point-max) 'pilish-tool-output-footer nil)))
         (end (next-single-property-change footer 'pilish-tool-output-footer nil (point-max)))
         (duration-property (if block 'pilish-tool-duration 'font-lock-face))
         (duration (or (text-property-any footer end duration-property (or block 'pilish-tool-duration))
                       (error "Missing duration geometry: footer=%S end=%S props=%S text=%S"
                              footer end (text-properties-at footer) (buffer-string))))
         (duration-end (next-single-property-change duration duration-property nil end))
         (button (button-at footer))
         (control-end (if button (button-end button)
                        (text-property-not-all footer end 'pilish-tool-footer-break-width nil)))
         (first (posn-at-point duration window))
         (last (posn-at-point (1- duration-end) window))
         (control (and control-end (posn-at-point (1- control-end) window)))
         (cell (and last (car (posn-object-width-height last))))
         (right-gap (and last (- (window-body-width window t)
                                (+ (car (posn-x-y last)) (car (posn-object-width-height last)))))))
    (should first)
    (should last)
    ;; The duration remains intact, with one face cell at the text area's edge.
    (should (= (cdr (posn-x-y first)) (cdr (posn-x-y last))))
    (should (<= (abs (- right-gap cell)) 1))
    (when control-end
      (should control)
      (if stacked
          (should (> (cdr (posn-x-y first)) (cdr (posn-x-y control))))
        (should (= (cdr (posn-x-y first)) (cdr (posn-x-y control)))))
      (when (not stacked)
        (should (>= (car (posn-x-y first))
                    (+ (car (posn-x-y control)) (car (posn-object-width-height control)) cell)))))
    (list :body-columns (window-body-width window) :body-pixels (window-body-width window t)
          :minimum-columns pilish--tool-footer-min-columns :face-cell cell
          :duration-start (posn-x-y first) :duration-last (posn-x-y last)
          :control-last (and control (posn-x-y control)) :right-gap right-gap
          :stacked stacked :margins (window-margins window))))

(ert-deftest pilish-gui-test-recorded-duration-responsive-footer-geometry ()
  "Final footer text aligns at both standard widths and across unequal windows."
  (let ((original-width (frame-width)) (original-height (frame-height))
        (pilish-bash-preview-lines 2))
    (unwind-protect
        (dolist (shape '(collapsed expanded short empty))
          (let ((buffer (generate-new-buffer " *pilish-duration-geometry*")))
            (unwind-protect
                (save-window-excursion
                  (delete-other-windows)
                  (set-frame-size nil 104 45)
                  (switch-to-buffer buffer)
                  (pilish-chat-mode)
                  (let* ((window (selected-window))
                         (block (pilish--display-tool-start "bash" '(:command "geometry") "geometry"))
                         (output (pcase shape
                                   ((or 'collapsed 'expanded) "FIRST\nSECOND\nTHIRD\nFOURTH\nFIFTH\nSIXTH")
                                   ('short "SHORT") (_ ""))))
                    (pilish--display-tool-end "bash" nil (list (list :type "text" :text output))
                                              nil nil block (pilish--recorded-tool-time 3400))
                    (when (eq shape 'expanded)
                      (goto-char (pilish--tool-output-view-footer-start (pilish--tool-block-output-view block)))
                      (execute-kbd-macro (kbd "TAB")))
                    (font-lock-ensure)
                    (dolist (columns '(104 54))
                      (let ((tick (buffer-chars-modified-tick))
                            (snapshot (pilish--tool-output-view-snapshot (pilish--tool-block-output-view block))))
                        (set-frame-size nil columns 45)
                        (goto-char (point-min))
                        (set-window-start window (point-min) t)
                        (sit-for 0.15)
                        (redisplay t)
                        (should (= (frame-width) columns))
                        (should (<= (- columns 6) (window-body-width window) columns))
                        (should (= tick (buffer-chars-modified-tick)))
                        (should (eq snapshot (pilish--tool-output-view-snapshot (pilish--tool-block-output-view block))))
                        (pilish-gui-test--large-evidence
                         (format "duration-%d-%s" columns shape)
                         (list :geometry (pilish-gui-test--duration-geometry window block)
                               :shape shape :frame-columns (frame-width)
                               :raw (buffer-substring-no-properties (point-min) (point-max))
                               :package-user-dir package-user-dir :window-system window-system
                               :render-library (symbol-file 'pilish--insert-tool-output-section)))))
                    (when (eq shape 'collapsed)
                      ;; Redisplay must stack in both siblings when either cannot
                      ;; fit the labels, without a body rewrite or per-window paint.
                      (set-frame-size nil 104 45)
                      (sit-for 0.15)
                      (let* ((overhead (- (window-total-width window) (window-body-width window)))
                             (narrow (split-window window (- (+ 24 overhead)) 'right))
                             (tick (buffer-chars-modified-tick))
                             (snapshot (pilish--tool-output-view-snapshot
                                        (pilish--tool-block-output-view block))))
                        (set-window-buffer narrow buffer)
                        (goto-char (point-min))
                        (set-window-start window (point-min) t)
                        (set-window-start narrow (point-min) t)
                        (set-window-point narrow (point-min))
                        (sit-for 0.15)
                        (window-resize narrow (- 24 (window-body-width narrow)) t)
                        (sit-for 0.15)
                        (redisplay t)
                        (should (= (window-body-width narrow) 24))
                        (should (= pilish--tool-footer-min-columns 24))
                        (should (> (window-body-width window) 54))
                        (should (= tick (buffer-chars-modified-tick)))
                        (should (eq snapshot (pilish--tool-output-view-snapshot
                                              (pilish--tool-block-output-view block))))
                        (pilish-gui-test--large-evidence
                         "duration-narrow-sibling"
                         (list :wide (pilish-gui-test--duration-geometry window block t)
                               :narrow (pilish-gui-test--duration-geometry narrow block t)
                               :raw (buffer-substring-no-properties (point-min) (point-max))))
                        ;; Both now fit, but each stretch space uses its own edge.
                        (set-frame-size nil 166 45)
                        (sit-for 0.15)
                        (window-resize narrow (- 54 (window-body-width narrow)) t)
                        (sit-for 0.15)
                        (redisplay t)
                        (should (= (window-body-width narrow) 54))
                        (should (> (window-body-width window) 100))
                        (should (= pilish--tool-footer-min-columns 54))
                        (let ((wide (pilish-gui-test--duration-geometry window block))
                              (small (pilish-gui-test--duration-geometry narrow block)))
                          (should (> (car (plist-get wide :duration-start))
                                     (car (plist-get small :duration-start))))
                          (pilish-gui-test--large-evidence "duration-independent-edges"
                                                         (list :wide wide :narrow small)))
                        (text-scale-increase 2)
                        (sit-for 0.15)
                        (redisplay t)
                        (should (< pilish--tool-footer-min-columns 54))
                        (pilish-gui-test--large-evidence
                         "duration-text-scale"
                         (list :scale text-scale-mode-amount
                               :wide (pilish-gui-test--duration-geometry window block)
                               :narrow (pilish-gui-test--duration-geometry narrow block)))
                        (should (= tick (buffer-chars-modified-tick)))
                        (text-scale-set 0)
                        (delete-window narrow)
                        (sit-for 0.15)
                        (should (= pilish--tool-footer-min-columns (window-body-width window)))))
                    (pilish--cool-tool-overlay (pilish--tool-block-overlay block))
                    (should-not (pilish--tool-block-output-view block))
                    (should-not (text-property-not-all (point-min) (point-max) 'pilish-tool-duration nil))
                    (font-lock-ensure)
                    (dolist (columns '(104 54))
                      (set-frame-size nil columns 45)
                      (goto-char (point-min))
                      (set-window-start window (point-min) t)
                      (sit-for 0.15)
                      (redisplay t)
                      (should (= (frame-width) columns))
                      (pilish-gui-test--large-evidence
                       (format "duration-%d-%s-cold" columns shape)
                       (list :geometry (pilish-gui-test--duration-geometry window nil)
                             :raw (buffer-substring-no-properties (point-min) (point-max)))))))
              (when (buffer-live-p buffer)
                (with-current-buffer buffer (set-buffer-modified-p nil))
                (kill-buffer buffer)))))
      (set-frame-size nil original-width original-height)
      (sit-for 0.1))))

(defun pilish-gui-test--run-return-receipt-geometry (window)
  "Return and check the return receipt's actual coordinates in WINDOW."
  (with-current-buffer (window-buffer window)
    (let* ((spacer (or (text-property-not-all (point-min) (point-max)
                                              'pilish-run-receipt nil)
                       (error "Missing run return receipt")))
           (start (1+ spacer))
           (end (next-single-property-change spacer 'pilish-run-receipt nil (point-max)))
           (first (posn-at-point start window))
           (last (posn-at-point (1- end) window))
           (object-width (and last (car (posn-object-width-height last))))
           (cell (if (and object-width (> object-width 0))
                     object-width
                   (pilish--tool-duration-cell-width window)))
           (right-gap (and last (- (window-body-width window t)
                                   (+ (car (posn-x-y last)) cell)))))
      (should first)
      (should last)
      (should (string-prefix-p "Returned " (buffer-substring-no-properties start end)))
      (should (= (cdr (posn-x-y first)) (cdr (posn-x-y last))))
      (unless (<= (abs (- right-gap cell)) 1)
        (ert-fail (list :alignment-mismatch :right-gap right-gap :face-cell cell
                        :first (posn-x-y first) :last (posn-x-y last)
                        :body-pixels (window-body-width window t)
                        :label (buffer-substring-no-properties start end)
                        :align-width (get-text-property spacer 'pilish-tool-footer-align-width)
                        :label-face (get-text-property start 'face))))
      (list :body-columns (window-body-width window)
            :body-pixels (window-body-width window t)
            :receipt (buffer-substring-no-properties start end)
            :receipt-start (posn-x-y first) :receipt-last (posn-x-y last)
            :face-cell cell :right-gap right-gap))))

(ert-deftest pilish-gui-test-run-return-receipt-responsive-and-transient ()
  "Run receipts align in real windows, precede new work, and vanish on reload."
  (let ((original-width (frame-width)) (original-height (frame-height))
        (pilish-gui-test--large-trace nil))
    (unwind-protect
        (progn
          (set-frame-size nil 104 45)
          (pilish-gui-test-with-fresh-session
           (:backend fake :fake-scenario "run-return-receipt")
           (let* ((backend (plist-get pilish-gui-test--session :backend))
                  (pilish-executable (plist-get backend :executable))
                  (pilish-extra-args (plist-get backend :extra-args))
                  (chat (plist-get pilish-gui-test--session :chat-buffer))
                  (proc (plist-get pilish-gui-test--session :process))
                  tick first-receipt)
             (cl-labels
                 ((wait (predicate)
                    (unless (pilish-test-wait-until predicate 10 0.01)
                      (ert-fail (list :wait-failed
                                      :messages (with-current-buffer "*Messages*"
                                                  (buffer-string))))))
                  (receipt-count ()
                    (with-current-buffer chat
                      (pilish-test--count-matches "Returned " (buffer-string))))
                  (receipt-labels ()
                    (with-current-buffer chat
                      (save-excursion
                        (goto-char (point-min))
                        (let (labels)
                          (while (re-search-forward "^ Returned " nil t)
                            (push (buffer-substring-no-properties
                                   (line-beginning-position) (line-end-position))
                                  labels))
                          (nreverse labels)))))
                  (send (text expected-count)
                    (select-window (pilish-gui-test-input-window))
                    (insert text)
                    (pilish-gui-test--large-command (kbd "C-c C-c") 'pilish-send)
                    (wait (lambda ()
                            (with-current-buffer chat
                              (and (eq pilish--status 'idle)
                                   (not pilish--run-started-at)
                                   (= (receipt-count) expected-count))))))
                  (capture (name &optional geometry)
                    (with-current-buffer chat
                      (font-lock-ensure)
                      (redisplay t)
                      (pilish-gui-test--large-evidence
                       name
                       (list :backend "fake/run-return-receipt"
                             :receipt-count (receipt-count)
                             :geometry geometry
                             :raw (buffer-substring-no-properties (point-min) (point-max))
                             :visible (pilish--visible-text (point-min) (point-max))
                             :run-clock pilish--run-started-at
                             :frame-columns (frame-width)
                             :package-user-dir package-user-dir
                             :window-system window-system
                             :render-library (symbol-file 'pilish--display-run-return)
                             :commands (reverse pilish-gui-test--large-trace))))))
               (wait (lambda () (with-current-buffer chat
                                  (not (pilish--session-transition-active-p)))))
               (send "Check the rendering fix and run its tests" 1)
               (setq tick (with-current-buffer chat (buffer-chars-modified-tick)))
               (with-current-buffer chat
                 (should (= (receipt-count) 1))
                 (should (string-match-p "Took 1.2s" (buffer-string)))
                 (should (string-match-p
                          "Returned [0-9]\\{4\\}-[0-9]\\{2\\}-[0-9]\\{2\\} [0-9]\\{2\\}:[0-9]\\{2\\} · Took "
                          (buffer-string)))
                 (let ((receipt (text-property-any (point-min) (point-max)
                                                   'pilish-run-receipt t)))
                   (should-not (get-text-property receipt 'pilish-tool-duration))
                   (should-not (button-at receipt))))
               (setq first-receipt (car (receipt-labels)))
               (let ((window (get-buffer-window chat)))
                 (select-window window)
                 (goto-char (point-max))
                 (set-window-point window (point-max))
                 (capture "run-return-wide"
                          (pilish-gui-test--run-return-receipt-geometry window))
                 (set-frame-size nil 54 45)
                 (sit-for 0.15)
                 (redisplay t)
                 (should (= (frame-width) 54))
                 (capture "run-return-narrow"
                          (pilish-gui-test--run-return-receipt-geometry window))
                 (should (= tick (buffer-chars-modified-tick)))
                 ;; Unequal windows use their own right edges without text edits.
                 (set-frame-size nil 166 45)
                 (sit-for 0.15)
                 (let* ((overhead (- (window-total-width window)
                                     (window-body-width window)))
                        (narrow (split-window window (- (+ 54 overhead)) 'right)))
                   (set-window-buffer narrow chat)
                   (set-window-start window (point-min) t)
                   (set-window-start narrow (point-min) t)
                   (window-resize narrow (- 54 (window-body-width narrow)) t)
                   (sit-for 0.15)
                   (redisplay t)
                   (should (= (window-body-width narrow) 54))
                   (should (> (window-body-width window) 100))
                   (let ((wide-geometry (pilish-gui-test--run-return-receipt-geometry window))
                         (narrow-geometry (pilish-gui-test--run-return-receipt-geometry narrow)))
                     (should (> (car (plist-get wide-geometry :receipt-start))
                                (car (plist-get narrow-geometry :receipt-start))))
                     (capture "run-return-independent-edges"
                              (list :wide wide-geometry :narrow narrow-geometry)))
                   (should (= tick (buffer-chars-modified-tick)))
                   (delete-window narrow)))
               ;; A second run retains the first receipt and appends after it.
               (send "Run the focused tests once more" 2)
               (should (equal first-receipt (car (receipt-labels))))
               (capture "run-return-second")
               ;; Reload restores recorded tool time but cannot restore the
               ;; deliberately transient lifecycle observations.
               (select-window (get-buffer-window chat))
               (execute-kbd-macro (kbd "M-x pilish-reload RET"))
               (wait (lambda ()
                       (with-current-buffer chat
                         (and (not (eq pilish--process proc))
                              (not (pilish--session-transition-active-p))
                              (string-match-p "Took 1.2s" (buffer-string))))))
               (with-current-buffer chat
                 (should-not (string-match-p "Returned " (buffer-string)))
                 (should-not (text-property-any (point-min) (point-max)
                                                'pilish-run-receipt t))
                 (should-not pilish--run-started-at))
               (capture "run-return-reloaded")))))
      (set-frame-size nil original-width original-height)
      (sit-for 0.1))))

(ert-deftest pilish-gui-test-notify-in-chat-follows-streamed-reply ()
  "Mid-stream warnings and errors wait for the reply, stay literal, and are transient."
  (let ((original-width (frame-width)) (original-height (frame-height))
        (pilish-notify-in-chat t)
        (pilish-gui-test--large-trace nil))
    (unwind-protect
        (progn
          (set-frame-size nil 104 45)
          (pilish-gui-test-with-fresh-session
           (:backend fake :fake-scenario "notify-notices")
           (let* ((backend (plist-get pilish-gui-test--session :backend))
                  (pilish-executable (plist-get backend :executable))
                  (pilish-extra-args (plist-get backend :extra-args))
                  (chat (plist-get pilish-gui-test--session :chat-buffer))
                  (proc (plist-get pilish-gui-test--session :process))
                  (reply "The deployment check finished. Every service reports healthy.")
                  (warning "⚠ Quota at 90%: run `pi usage` *today*")
                  (error-text "✗ MCP server docs disconnected\n```\nretrying in 30s"))
             (cl-labels
                 ((wait (predicate)
                    (unless (pilish-test-wait-until predicate 10 0.01)
                      (ert-fail (list :wait-failed
                                      :messages (with-current-buffer "*Messages*"
                                                  (buffer-string))))))
                  (echoed-p (text)
                    (with-current-buffer "*Messages*"
                      (string-search text (buffer-string))))
                  (capture (name)
                    (with-current-buffer chat
                      (font-lock-ensure)
                      (redisplay t)
                      (pilish-gui-test--large-evidence
                       name
                       (list :backend "fake/notify-notices"
                             :status pilish--status
                             :held (length pilish--held-chat-notices)
                             :raw (buffer-substring-no-properties (point-min) (point-max))
                             :visible (pilish--visible-text (point-min) (point-max))
                             :package-user-dir package-user-dir
                             :window-system window-system
                             :render-library (symbol-file 'pilish--add-chat-notice)
                             :commands (reverse pilish-gui-test--large-trace))))))
               (wait (lambda () (with-current-buffer chat
                                  (not (pilish--session-transition-active-p)))))
               (select-window (pilish-gui-test-input-window))
               (insert "Check the deployment")
               (pilish-gui-test--large-command (kbd "C-c C-c") 'pilish-send)
               ;; The warning is echoed at once but held while the reply streams.
               (wait (lambda () (echoed-p "Pi: ⚠ Quota at 90%")))
               (with-current-buffer chat
                 (should (eq pilish--status 'streaming))
                 (should-not (string-search "Quota at 90%" (buffer-string))))
               (capture "notify-held")
               (wait (lambda ()
                       (with-current-buffer chat
                         (and (eq pilish--status 'idle)
                              (not pilish--run-started-at)
                              (string-search "Returned " (buffer-string))))))
               (should (echoed-p "Pi: ✗ MCP server docs disconnected"))
               (let ((window (get-buffer-window chat)))
                 (select-window window)
                 (goto-char (point-max))
                 (set-window-point window (point-max))
                 (recenter -1))
               (capture "notify-settled")
               (with-current-buffer chat
                 (font-lock-ensure)
                 (let* ((visible (pilish--visible-text (point-min) (point-max)))
                        (reply-pos (string-search reply visible))
                        (warning-pos (string-search warning visible))
                        (error-pos (string-search error-text visible))
                        (receipt-pos (string-search "Returned " visible)))
                   ;; Literal notices between the complete reply and its receipt.
                   (should (and reply-pos warning-pos error-pos receipt-pos))
                   (should (< reply-pos warning-pos error-pos receipt-pos))
                   (should (= 1 (pilish-test--count-matches "Quota at 90%" visible))))
                 (let ((warning-at (save-excursion
                                     (goto-char (point-min))
                                     (search-forward "`pi usage`")
                                     (match-beginning 0)))
                       (error-at (save-excursion
                                   (goto-char (point-min))
                                   (search-forward "retrying in 30s")
                                   (match-beginning 0))))
                   (should (eq (get-text-property warning-at 'face) 'pilish-retry-notice))
                   (should (eq (get-text-property error-at 'face) 'pilish-error-notice))))
               ;; Raw saves retain the local copy even though Pi history does not.
               (let ((save-file (make-temp-file "pilish-notices-" nil ".md")))
                 (unwind-protect
                     (progn
                       (with-current-buffer chat
                         (write-region nil nil save-file nil 'silent))
                       (with-temp-buffer
                         (insert-file-contents save-file)
                         (should (string-search warning (buffer-string)))
                         (should (string-search error-text (buffer-string)))))
                   (delete-file save-file)))
               ;; Pi's history has no notices, so a reloaded chat omits them.
               (select-window (get-buffer-window chat))
               (execute-kbd-macro (kbd "M-x pilish-reload RET"))
               (wait (lambda ()
                       (with-current-buffer chat
                         (and (not (eq pilish--process proc))
                              (not (pilish--session-transition-active-p))
                              (string-search reply (buffer-string))))))
               (with-current-buffer chat
                 (should-not (string-search "Quota at 90%" (buffer-string)))
                 (should-not (string-search "MCP server docs" (buffer-string))))
               (capture "notify-reloaded")))))
      (set-frame-size nil original-width original-height)
      (sit-for 0.1))))

(ert-deftest pilish-gui-test-reload-keeps-draft-and-reports-once ()
  "Reload replaces Pi under a draft and reports each Lisp reload once."
  (pilish-gui-test-with-fresh-session
    (:backend fake :fake-scenario "prompt-lifecycle")
    (let* ((backend (plist-get pilish-gui-test--session :backend))
           (pilish-executable (plist-get backend :executable))
           (pilish-extra-args (plist-get backend :extra-args))
           (chat (plist-get pilish-gui-test--session :chat-buffer))
           (input (plist-get pilish-gui-test--session :input-buffer))
           (first-proc (plist-get pilish-gui-test--session :process))
           (draft "An unsent draft that reload must keep")
           (pilish-gui-test--large-trace nil)
           outcomes failures)
      (cl-labels
          ((wait (predicate)
             (unless (pilish-test-wait-until predicate 10 0.01)
               (ert-fail (list :wait-failed
                               :outcomes outcomes :failures failures
                               :messages (with-current-buffer "*Messages*"
                                           (buffer-string))))))
           (current-process ()
             (buffer-local-value 'pilish--process chat))
           (settled-p ()
             (with-current-buffer chat
               (not (pilish--session-transition-active-p))))
           (history-p ()
             (with-current-buffer chat
               (and (string-match-p "Fake reply for: Remember this turn"
                                    (buffer-string))
                    t)))
           (capture (name)
             (redisplay t)
             (pilish-gui-test--large-evidence
              name
              (list :outcomes (reverse outcomes)
                    :failures (reverse failures)
                    :draft (with-current-buffer input (buffer-string))
                    :process (format "%S" (current-process))
                    :process-live (process-live-p (current-process))
                    :transition-active (not (settled-p))
                    :chat (with-current-buffer chat
                            (buffer-substring-no-properties
                             (point-min) (point-max)))
                    :window-system window-system
                    :reload-library (symbol-file 'pilish-reload)
                    :commands (reverse pilish-gui-test--large-trace)))))
        (wait #'settled-p)
        (pilish-gui-test-send "Remember this turn")
        (should (history-p))
        (select-window (pilish-gui-test-input-window))
        (insert draft)
        ;; The interactive command keeps its behavior.
        (execute-kbd-macro (kbd "M-x pilish-reload RET"))
        (wait (lambda () (and (not (eq (current-process) first-proc))
                              (settled-p) (history-p))))
        (should (pilish-test-wait-for-process-exit first-proc))
        (should (equal (with-current-buffer input (buffer-string)) draft))
        (capture "reload-interactive")
        ;; A Lisp caller hears about the reload exactly once.
        (let ((second-proc (current-process)))
          (with-current-buffer input
            (pilish-reload
             (lambda (outcome)
               (push (list :outcome outcome
                           :process-changed
                           (not (eq (current-process) second-proc))
                           :history-shown (history-p)
                           :transition-active (not (settled-p)))
                     outcomes))))
          (wait (lambda () (and outcomes (settled-p))))
          (should (equal outcomes
                         '((:outcome nil :process-changed t
                            :history-shown t :transition-active nil))))
          (should (pilish-test-wait-for-process-exit second-proc))
          (should (process-live-p (current-process)))
          (should (equal (with-current-buffer input (buffer-string)) draft))
          (capture "reload-callback-success"))
        ;; A fresh Pi that exits keeps the working session and reports once.
        (let ((live-proc (current-process))
              (pilish-executable '("false"))
              (pilish-extra-args nil))
          (with-current-buffer input
            (pilish-reload (lambda (outcome) (push outcome failures))))
          (wait (lambda () (and failures (settled-p))))
          (should (= (length failures) 1))
          ;; Pi may exit before or after the switch request is written:
          ;; a pending request reports `exited', a failed write `failed'.
          (should (memq (car (car failures)) '(exited failed)))
          (should (string-match-p "Process exited\\|not running"
                                  (cdr (car failures))))
          (should (eq (current-process) live-proc))
          (should (process-live-p live-proc))
          (should (history-p))
          (should (equal (with-current-buffer input (buffer-string)) draft))
          (capture "reload-callback-failure"))
        (should (= (length outcomes) 1))
        (should (= (length failures) 1))))))

(ert-deftest pilish-gui-test-live-duration-advances-and-settles ()
  "Real one-second ticks preserve live footers, folds and responsive geometry."
  (let ((original-width (frame-width)) (original-height (frame-height))
        (pilish-bash-preview-lines 2) (pilish-tool-preview-lines 2))
    (unwind-protect
        (dolist (shape '(empty tail compound))
          (let ((buffer (generate-new-buffer " *pilish-live-duration*")))
            (unwind-protect
                (save-window-excursion
                  (delete-other-windows)
                  (set-frame-size nil 104 45)
                  (switch-to-buffer buffer)
                  (pilish-chat-mode)
                  (let* ((window (selected-window))
                         (name (if (eq shape 'compound) "subagent" "bash"))
                         (output (if (eq shape 'empty) "" "FIRST\nSECOND\nTHIRD\nFOURTH\nFIFTH\nSIXTH"))
                         (started (float-time)) narrow)
                    (pilish--handle-display-event
                     (list :type "tool_execution_start" :toolCallId "live-clock" :toolName name
                           :args '(:command "live duration observation")))
                    (let* ((block (pilish--tool-block-get "live-clock"))
                           (overlay (pilish--tool-block-overlay block)))
                      (cl-labels
                          ((label ()
                             (let* ((footer (or (pilish--tool-output-view-footer-start (pilish--tool-block-output-view block))
                                                (error "Missing %s footer: text=%S" shape (buffer-string))))
                                    (duration (text-property-any footer (overlay-end overlay) 'pilish-tool-duration block)))
                               (unless duration
                                 (error "Missing %s duration: footer=%S, end=%S, text=%S" shape footer (overlay-end overlay) (buffer-string)))
                               (buffer-substring-no-properties
                                duration (next-single-property-change duration 'pilish-tool-duration nil (overlay-end overlay)))))
                           (capture (phase &optional stacked)
                             (goto-char (point-min))
                             (set-window-start window (point-min) t)
                             (when narrow
                               (set-window-start narrow (point-min) t)
                               (set-window-point narrow (point-min)))
                             (redisplay t)
                             (pilish-gui-test--large-evidence
                              (format "elapsed-%s-%s" shape phase)
                              (list :label (label) :observed-at (float-time)
                                    :seconds-since-start (- (float-time) started)
                                    :timer-armed (timerp pilish--tool-time-timer)
                                    :running-owners (length pilish--running-tool-blocks)
                                    :wide (pilish-gui-test--duration-geometry window block stacked)
                                    :narrow (and narrow (pilish-gui-test--duration-geometry narrow block stacked))
                                    :raw (buffer-substring-no-properties (point-min) (point-max))
                                    :package-user-dir package-user-dir :window-system window-system
                                    :render-library (symbol-file 'pilish--refresh-tool-duration)))))
                        (should (equal (label) "Elapsed 0s"))
                        (should-not (pilish--find-toggle-button-in-region (overlay-start overlay) (overlay-end overlay)))
                        (capture "no-output")
                        (unless (eq shape 'empty)
                          (when (eq shape 'compound)
                            (pilish--handle-display-event
                             '(:type "tool_execution_start" :toolCallId "child" :parentToolCallId "live-clock"
                               :toolName "read" :args (:path "/tmp/live-clock.el")))
                            (pilish--handle-display-event
                             '(:type "tool_execution_end" :toolCallId "child" :parentToolCallId "live-clock"
                               :toolName "read" :result (:content [(:type "text" :text "CHILD\nHIDDEN")]))))
                          (pilish--display-tool-update
                           (list :content (vector (list :type "text" :text output))) block)
                          (when (eq shape 'compound)
                            (pilish--cancel-tool-update-flush)
                            (pilish--redraw-compound-tool block)
                            (let ((button (pilish--find-toggle-button-in-region
                                           (overlay-start overlay) (overlay-end overlay) 'output)))
                              (should (equal (button-label button) "Show output"))
                              (goto-char (button-start button))
                              (pilish-gui-test--large-command (kbd "TAB") 'pilish-toggle-tool-section)
                              (should (eq (pilish--tool-output-view-selection (pilish--tool-block-output-view block)) 'all)))))
                        (let ((before (label))
                              (snapshot (pilish--tool-output-view-snapshot (pilish--tool-block-output-view block)))
                              (wait-start (float-time)))
                          (sit-for 1.15)
                          (should (>= (- (float-time) wait-start) 1.0))
                          (should-not (equal before (label)))
                          (should (string-match-p "\\`Elapsed [1-9][0-9]*s\\'" (label)))
                          (should (eq snapshot (pilish--tool-output-view-snapshot (pilish--tool-block-output-view block))))
                          (capture "advanced"))
                        (when (eq shape 'compound)
                          (goto-char (pilish--tool-output-view-footer-start (pilish--tool-block-output-view block)))
                          (pilish-gui-test--large-command (kbd "TAB") 'pilish-toggle-tool-section)
                          (let ((overhead (- (window-total-width window) (window-body-width window))))
                            (setq narrow (split-window window (- (+ 22 overhead)) 'right)))
                          (set-window-buffer narrow buffer)
                          (sit-for 0.15)
                          (window-resize narrow (- 22 (window-body-width narrow)) t)
                          (sit-for 0.15)
                          (should (= pilish--tool-footer-min-columns 22))
                          (capture "narrow-fold" t)
                          (let ((before (label))
                                (snapshot (pilish--tool-output-view-snapshot (pilish--tool-block-output-view block))))
                            (sit-for 1.15)
                            (should-not (equal before (label)))
                            (should (eq snapshot (pilish--tool-output-view-snapshot (pilish--tool-block-output-view block))))
                            (capture "narrow-advanced" t))
                          (set-frame-size nil 166 45)
                          (sit-for 0.15)
                          (window-resize narrow (- 54 (window-body-width narrow)) t)
                          (sit-for 0.15)
                          (should (= pilish--tool-footer-min-columns 54))
                          (capture "independent-edges"))
                        ;; Deliberately unlike the few seconds on the local clock.
                        (pilish--handle-display-event
                         (list :type "tool_execution_end" :toolCallId "live-clock" :toolName name
                               :durationMs 125000 :result (list :content (vector (list :type "text" :text output)))))
                        (should (equal (label) "Took 2m 5s"))
                        (should-not pilish--tool-time-timer)
                        (should-not pilish--running-tool-blocks)
                        (capture "recorded")
                        (let ((before (buffer-string)) (tick (buffer-chars-modified-tick))
                              (snapshot (pilish--tool-output-view-snapshot (pilish--tool-block-output-view block))))
                          (sit-for 1.15)
                          (should (equal-including-properties before (buffer-string)))
                          (should (= tick (buffer-chars-modified-tick)))
                          (should (eq snapshot (pilish--tool-output-view-snapshot (pilish--tool-block-output-view block))))
                          (capture "settled"))))))
              (when (buffer-live-p buffer)
                (with-current-buffer buffer (set-buffer-modified-p nil))
                (kill-buffer buffer)))))
      (set-frame-size nil original-width original-height)
      (sit-for 0.1))))

(ert-deftest pilish-gui-test-live-duration-formats-long-values ()
  "Real scheduled ticks paint intact minute/hour labels beside collapsed output."
  (let ((width (frame-width)) (height (frame-height))
        (pilish-bash-preview-lines 2)
        (buffer (generate-new-buffer " *pilish-long-live-duration*")))
    (unwind-protect
        (save-window-excursion
          (delete-other-windows)
          (set-frame-size nil 104 45)
          (should (pilish-test-wait-until
                   (lambda () (and (= (frame-width) 104) (= (frame-height) 45))) 1 0.01))
          (switch-to-buffer buffer)
          (pilish-chat-mode)
          (let* ((window (selected-window))
                 (block (pilish--display-tool-start "bash" '(:command "long duration observation")
                                                   "long-live-clock"))
                 (overlay (pilish--tool-block-overlay block))
                 (duration-label (symbol-function 'pilish--tool-duration-label)))
            ;; Prepare a real collapsed output control before starting execution.
            ;; Ordinary bash streaming has a tail hint rather than a fold button.
            (let ((inhibit-read-only t))
              (goto-char (pilish--tool-block-header-end block))
              (pilish--insert-tool-output-section
               block nil (pilish--tool-result-presentation
                          "bash" nil [(:type "text" :text "FIRST\nSECOND\nTHIRD\nFOURTH\nFIFTH\nSIXTH")]
                          nil nil))
              (set-marker (pilish--tool-block-end-marker block) (point))
              (pilish--tool-block-refresh-overlay block))
            (pilish--handle-display-event
             '(:type "tool_execution_start" :toolCallId "long-live-clock" :toolName "bash"
               :args (:command "long duration observation")))
            (let* ((started (pilish--running-tool-time-started-at (pilish--tool-block-timing block)))
                   (clock (seconds-to-time started))
                   (view (pilish--tool-block-output-view block))
                   (snapshot (pilish--tool-output-view-snapshot view))
                   (selection (pilish--tool-output-view-selection view))
                   (button (pilish--find-toggle-button-in-region (overlay-start overlay) (overlay-end overlay)))
                   (control-label (and button (button-label button))))
              (should button)
              (should (eq selection 'head))
              (should (equal control-label "Show output"))
              (cl-labels
                  ((label ()
                     (let* ((footer (pilish--tool-output-view-footer-start view))
                            (end (overlay-end overlay))
                            (start (text-property-any footer end 'pilish-tool-duration block)))
                       (should start)
                       (buffer-substring-no-properties
                        start (next-single-property-change start 'pilish-tool-duration nil end))))
                   (capture (name expected &optional narrow)
                     (goto-char (point-min))
                     (set-window-start window (point-min) t)
                     (when narrow
                       (set-window-start narrow (point-min) t)
                       (set-window-point narrow (point-min)))
                     (font-lock-ensure)
                     (redisplay t)
                     (should (equal (label) expected))
                     (should (eq view (pilish--tool-block-output-view block)))
                     (should (eq snapshot (pilish--tool-output-view-snapshot view)))
                     (should (eq selection (pilish--tool-output-view-selection view)))
                     (should (= (button-start button)
                                (button-start (pilish--find-toggle-button-in-region
                                               (overlay-start overlay) (overlay-end overlay)))))
                     (should (equal control-label (button-label button)))
                     (pilish-gui-test--large-evidence
                      name (list :label (label) :local-elapsed (- (float-time clock) started)
                                 :timer-armed (timerp pilish--tool-time-timer)
                                 :running-owners (length pilish--running-tool-blocks)
                                 :snapshot-identical (eq snapshot (pilish--tool-output-view-snapshot view))
                                 :selection (pilish--tool-output-view-selection view)
                                 :control-label (button-label button)
                                 :wide (pilish-gui-test--duration-geometry window block narrow)
                                 :narrow (and narrow (pilish-gui-test--duration-geometry narrow block t))
                                 :raw (buffer-substring-no-properties (point-min) (point-max))
                                 :package-user-dir package-user-dir :window-system window-system
                                 :render-library (symbol-file 'pilish--refresh-tool-duration)))))
                ;; Change only the clock used by duration calculation.  In
                ;; particular, run-at-time and its one-shot deadlines stay real.
                (cl-letf (((symbol-function 'pilish--tool-duration-label)
                           (lambda (owner)
                             (cl-letf (((symbol-function 'current-time) (lambda () clock)))
                               (funcall duration-label owner)))))
                  (dolist (case '((268 "Elapsed 4m 28s" "elapsed-minutes")
                                  (3661 "Elapsed 1h 1m 1s" "elapsed-hours")))
                    (let ((before (label)) (timer pilish--tool-time-timer)
                          (expected (cadr case)) (name (caddr case)))
                      (should (timerp timer))
                      (setq clock (seconds-to-time (+ started (car case) 0.25)))
                      ;; Moving the clock alone must not paint a label.  Only
                      ;; real timer delivery may change it and rearm the clock.
                      (should (equal before (label)))
                      (should (pilish-test-wait-until
                               (lambda () (and (equal (label) expected)
                                               (timerp pilish--tool-time-timer)
                                               (not (eq timer pilish--tool-time-timer)))) 3 0.01))
                      (capture name expected)
                      (set-frame-size nil 54 45)
                      (should (pilish-test-wait-until (lambda () (= (frame-width) 54)) 1 0.01))
                      (capture (concat name "-54") expected)
                      (set-frame-size nil 104 45)
                      (should (pilish-test-wait-until (lambda () (= (frame-width) 104)) 1 0.01))
                      (let* ((overhead (- (window-total-width window) (window-body-width window)))
                             (narrow (split-window window (- (+ 24 overhead)) 'right)))
                        (unwind-protect
                            (progn
                              (set-window-buffer narrow buffer)
                              (redisplay t)
                              (window-resize narrow (- 24 (window-body-width narrow)) t)
                              (redisplay t)
                              (should (= (window-body-width narrow) 24))
                              (should (= pilish--tool-footer-min-columns 24))
                              (capture (concat name "-narrow") expected narrow))
                          (when (window-live-p narrow) (delete-window narrow)))))))))))
      (when (buffer-live-p buffer)
        (with-current-buffer buffer
          (pilish--cancel-tool-times)
          (should-not pilish--tool-time-timer)
          (should-not pilish--running-tool-blocks)
          (set-buffer-modified-p nil))
        (kill-buffer buffer))
      (set-frame-size nil width height)
      (should (pilish-test-wait-until
               (lambda () (and (= (frame-width) width) (= (frame-height) height))) 1 0.01)))))

(ert-deftest pilish-gui-test-fake-duration-live-reload-and-resume ()
  "Fake RPC drives real ticks, bottom-control keys, browser resume and reload."
  (let ((pilish-bash-preview-lines 2)
        (pilish-gui-test--large-trace nil)
        (width (frame-width)) (height (frame-height))
        browser)
    (unwind-protect
        (progn
          (set-frame-size nil 104 45)
          (pilish-gui-test-with-fresh-session
           (:backend fake :fake-scenario "tool-duration")
           (let* ((backend (plist-get pilish-gui-test--session :backend))
                  ;; Startup's bindings end when the helper returns.  Reload must
                  ;; keep this journey at the same fake executable boundary.
                  (pilish-executable (plist-get backend :executable))
                  (pilish-extra-args (plist-get backend :extra-args))
                  (chat (plist-get pilish-gui-test--session :chat-buffer))
                  (proc (plist-get pilish-gui-test--session :process))
                  (handler (process-get proc 'pilish-display-handler))
                  (started (float-time))
                  block file bytes wire)
             (process-put proc 'pilish-display-handler
                          (lambda (event) (push event wire) (funcall handler event)))
             (cl-labels
                 ((wait (predicate)
                    (unless (pilish-test-wait-until predicate 8 0.01)
                      (ert-fail (list :wait-failed
                                      :messages (with-current-buffer "*Messages*" (buffer-string))
                                      :processes (mapcar (lambda (p) (list (process-name p) (process-command p)))
                                                         (process-list))))))
                  (capture (phase)
                    (select-window (get-buffer-window chat))
                    (goto-char (point-min))
                    (search-forward "bash printf")
                    (beginning-of-line)
                    (set-window-start (selected-window) (point) t)
                    (font-lock-ensure)
                    (redisplay t)
                    (pilish-gui-test--large-evidence
                     (concat "fake-duration-" phase)
                     (list :backend "fake/tool-duration" :phase phase
                           :seconds-since-send (- (float-time) started)
                           :visible (pilish--visible-text (point-min) (point-max))
                           :raw (buffer-substring-no-properties (point-min) (point-max))
                           :timer-armed (timerp pilish--tool-time-timer)
                           :running-owners (length pilish--running-tool-blocks)
                           :session-file (plist-get pilish--state :session-file)
                           :wire (reverse wire) :commands (reverse pilish-gui-test--large-trace)
                           :package-user-dir package-user-dir :window-system window-system
                           :render-library (symbol-file 'pilish--refresh-tool-duration)
                           :process-command (process-command proc))))
                  (quiet ()
                    (with-current-buffer chat
                      (should-not pilish--tool-time-timer)
                      (should-not pilish--running-tool-blocks)
                      (should-not (string-match-p "Elapsed" (buffer-string)))
                      (should (= 1 (pilish-test--count-matches "Took 2m 5s" (buffer-string))))))
                  (bottom (key selection)
                    (select-window (get-buffer-window chat))
                    (let* ((overlay (pilish--tool-block-overlay block))
                           (button (pilish--find-toggle-button-in-region
                                    (overlay-start overlay) (overlay-end overlay) 'output)))
                      (should button)
                      (goto-char (button-start button))
                      (pilish-gui-test--large-command
                       (kbd key) (if (equal key "RET") 'pilish--dispatch-button 'pilish-toggle-tool-section))
                      (should (eq (pilish--tool-output-view-selection
                                   (pilish--tool-block-output-view block)) selection))
                      (quiet))))
               (wait (lambda () (with-current-buffer chat
                                  (not (pilish--session-transition-active-p)))))
               (should (member "tool-duration" (process-command proc)))
               (select-window (pilish-gui-test-input-window))
               (insert "Observe the scripted duration")
               (pilish-gui-test--large-command (kbd "C-c C-c") 'pilish-send)
               (wait (lambda () (with-current-buffer chat
                                  (setq block (car pilish--running-tool-blocks))
                                  (and block (equal (pilish--tool-duration-label block) "Elapsed 0s")))))
               (capture "elapsed-0")
               (wait (lambda () (with-current-buffer chat
                                  (string-match-p "Elapsed 1s" (buffer-string)))))
               (capture "elapsed-1")
               (capture "running-tail")
               (wait (lambda () (with-current-buffer chat (eq pilish--status 'idle))))
               (quiet)
               (capture "recorded")
               (bottom "TAB" 'all)
               (capture "recorded-expanded")
               (bottom "TAB" 'head)
               (capture "recorded-collapsed")
               (bottom "RET" 'all)
               (capture "recorded-ret-expanded")
               (with-current-buffer chat
                 (let ((text (buffer-string)) (tick (buffer-chars-modified-tick)))
                   (sit-for 1.2)
                   (should (= tick (buffer-chars-modified-tick)))
                   (should (equal-including-properties text (buffer-string)))))
               (quiet)
               (capture "settled")
               (setq file (with-current-buffer chat (plist-get pilish--state :session-file))
                     bytes (with-temp-buffer (insert-file-contents-literally file) (buffer-string)))
               (should (string-match-p "\"durationMs\":[[:space:]]*125000" bytes))
               ;; Keep the saved JSONL as evidence outside the disposable fake root.
               (when-let* ((directory (getenv "G1_CAPTURE")))
                 (copy-file file (expand-file-name "duration-session.jsonl" directory) t))
               (select-window (get-buffer-window chat))
               (pilish-gui-test--large-command (kbd "C-c C-n") 'pilish-new-session)
               (wait (lambda () (with-current-buffer chat
                                  (and (not (pilish--session-transition-active-p))
                                       (not (equal file (plist-get pilish--state :session-file)))))))
               (should-not (with-current-buffer chat (string-match-p "Took" (buffer-string))))
               (pilish-gui-test--large-command (kbd "C-c C-r") 'pilish-session-browser)
               (setq browser (current-buffer))
               (should (derived-mode-p 'pilish-session-browser-mode))
               (wait (lambda () (with-current-buffer browser
                                  (goto-char (point-min))
                                  (search-forward "Observe the scripted duration" nil t))))
               (beginning-of-line)
               (pilish-gui-test--large-evidence "fake-duration-browser"
                                                (list :browser (buffer-string)))
               (pilish-gui-test--large-command (kbd "RET") 'pilish-session-browser-switch)
               (wait (lambda () (with-current-buffer chat
                                  (and (not (pilish--session-transition-active-p))
                                       (equal file (plist-get pilish--state :session-file))
                                       (string-match-p "Took 2m 5s" (buffer-string))))))
               (quiet)
               (capture "resumed")
               (select-window (get-buffer-window chat))
               (execute-kbd-macro (kbd "M-x pilish-reload RET"))
               (wait (lambda () (with-current-buffer chat
                                  (and (not (eq pilish--process proc))
                                       (not (pilish--session-transition-active-p))
                                       (string-match-p "Took 2m 5s" (buffer-string))))))
               (should (pilish-test-wait-for-process-exit proc))
               (setq proc (buffer-local-value 'pilish--process chat))
               (setf (plist-get pilish-gui-test--session :process) proc)
               (should (member "tool-duration" (process-command proc)))
               (let ((reload-handler (process-get proc 'pilish-display-handler)))
                 (process-put proc 'pilish-display-handler
                              (lambda (event) (push event wire) (funcall reload-handler event))))
               (let* ((response (pilish--rpc-sync proc '(:type "get_messages") 5))
                      (message (seq-find (lambda (item) (equal (plist-get item :role) "toolResult"))
                                         (plist-get (plist-get response :data) :messages))))
                 (should (= (plist-get message :durationMs) 125000)))
               (quiet)
               (capture "reloaded")
               (should (equal bytes (with-temp-buffer
                                      (insert-file-contents-literally file) (buffer-string))))))))
      (when (buffer-live-p browser) (kill-buffer browser))
      (set-frame-size nil width height)
      (should (pilish-test-wait-until
               (lambda () (and (= (frame-width) width) (= (frame-height) height))) 1 0.01)))))

(ert-deftest pilish-gui-test-saved-button-keyboard ()
  "Saved-name GUI TAB folds locally without changing RET's captured target."
  (require 'pilish-arguments-test)
  (dolist (key '("<tab>" "C-i"))
    (ert-info ((format "key=%s" key))
      (pilish-arguments-test--saved-button-keyboard (kbd key)))))

(ert-deftest pilish-gui-test-output-button-keyboard-ordinary ()
  "Native <tab> on an ordinary bottom control toggles locally, as does RET."
  (require 'pilish-arguments-test)
  (dolist (key '("<tab>" "C-i"))
    (ert-info ((format "key=%s" key))
      (pilish-arguments-test--output-button-keyboard 'ordinary (kbd key)))))

(ert-deftest pilish-gui-test-output-button-keyboard-compound ()
  "Native <tab> on a compound bottom control toggles locally, as does RET."
  (require 'pilish-arguments-test)
  (dolist (key '("<tab>" "C-i"))
    (ert-info ((format "key=%s" key))
      (pilish-arguments-test--output-button-keyboard 'compound (kbd key)))))

(ert-deftest pilish-gui-test-output-button-keyboard-child ()
  "Native <tab> on a child bottom control keeps its argument fold independent."
  (require 'pilish-arguments-test)
  (dolist (key '("<tab>" "C-i"))
    (ert-info ((format "key=%s" key))
      (pilish-arguments-test--output-button-keyboard 'child (kbd key)))))

;;;; Streaming Fontification Tests

(ert-deftest pilish-gui-test-streamed-reference-definition-refreshes-distant-link ()
  "A streamed definition refontifies an offscreen reference link."
  (pilish-gui-test-with-fresh-session
    (:backend fake :fake-scenario "prompt-lifecycle")
    (let* ((chat (plist-get pilish-gui-test--session :chat-buffer))
           (window (pilish-gui-test-chat-window))
           doc-position)
      (with-current-buffer chat
        (let ((inhibit-read-only t))
          (erase-buffer)
          (insert "See [Doc][id].\n\n")
          (dotimes (i (+ 20 (* 2 (window-body-height window))))
            (insert (format "Filler line %03d.\n" i)))
          (insert "\n"))
        (goto-char (point-min))
        (search-forward "Doc")
        (setq doc-position (match-beginning 0))
        (setq pilish--assistant-header-shown nil)
        (pilish--handle-display-event '(:type "agent_start"))
        (pilish--handle-display-event
         '(:type "message_start" :message (:role "assistant"))))
      (with-selected-window window
        (goto-char (point-min))
        (set-window-start window (point-min))
        (redisplay t)
        (should-not (pos-visible-in-window-p (point-max) window))
        (should (eq t (get-text-property doc-position 'fontified)))
        (should-not (button-at doc-position)))
      (with-selected-window window
        (goto-char (point-max))
        (recenter -1)
        (redisplay t)
        (should-not (pos-visible-in-window-p doc-position window)))
      (with-current-buffer chat
        (pilish--handle-display-event
         '(:type "message_update"
           :assistantMessageEvent
           (:type "text_delta" :delta "[id]: https://added.example\n")))
        (pilish--flush-stream-deltas))
      (with-selected-window window
        (goto-char doc-position)
        (set-window-start window (point-min))
        (redisplay t)
        (let ((button (button-at doc-position)))
          (should button)
          (should (equal "https://added.example"
                         (button-get button 'help-echo))))))))

(ert-deftest pilish-gui-test-streaming-no-fences ()
  "Streaming write content shows no fence markers to the user.
Fences exist in the buffer for tree-sitter parsing, but
`md-ts-hide-markup' makes them invisible.  Uses a displayed
buffer (jit-lock active) to verify under real GUI conditions."
  (let ((buf (get-buffer-create "*pi-gui-fontify-test*")))
    (unwind-protect
        (progn
          (switch-to-buffer buf)
          (pilish-chat-mode)
          (pilish--handle-display-event '(:type "agent_start"))
          (pilish--handle-display-event
           '(:type "message_start" :message (:role "assistant" :content [])))
          (pilish-test--send-assistant-message-update
           '(:type "toolcall_start" :contentIndex 0
             :id "call_1" :toolName "write"))
          (redisplay)
          (pilish-test--send-assistant-message-update
           '(:type "toolcall_delta" :contentIndex 0
             :delta "{\"path\":\"/tmp/test.py\",\"content\":\"def hello():\\n    return 42\\n\"}"))
          (pilish--flush-stream-deltas)
          (font-lock-ensure)
          ;; Fences are in the buffer (for tree-sitter) but invisible
          (let ((visible (pilish--visible-text
                          (point-min) (point-max))))
            (should-not (string-match-p "```" visible)))
          ;; Content is present with syntax faces
          (goto-char (point-min))
          (should (search-forward "def" nil t))
          (let ((face (get-text-property (match-beginning 0) 'face)))
            (should (or (eq face 'font-lock-keyword-face)
                        (and (listp face)
                             (memq 'font-lock-keyword-face face))))))
      (kill-buffer buf))))

(defun pilish-gui-test--display-prefix (line width)
  "Return LINE's prefix occupying the first WIDTH display columns."
  (let ((chars nil) (w 0))
    (catch 'done
      (dotimes (i (length line))
        (let ((cw (string-width (substring line i (1+ i)))))
          (when (> (+ w cw) width) (throw 'done nil))
          (push (aref line i) chars)
          (setq w (+ w cw)))))
    (concat (nreverse chars))))

(ert-deftest pilish-gui-test-session-browser-narrow-visibility ()
  "All-projects identity and live status stay visible on a real narrow
window.
Renders the session browser in a dedicated buffer and frame whose
window body is exactly 32 columns wide — the text area of a
53-column terminal next to the browser's 21 columns of combined margins
\\(`window-body-width' already excludes margins) — and checks
visibility with display widths (`string-width'), not character
offsets.  Adversarial fixtures: two projects sharing a long common
prefix (ordinal-front tokens), a wide-character project name, a
depth-18 threaded connector with the live marker behind it, and long
identical titles.  On every row the bounded token field and the
two-column live field must end inside the visible columns, with
`truncate-lines' on and no horizontal scroll; empty-state hint lines
keep their recovery keys on screen too."
  (let* ((long-title (make-string 60 ?x))
         (deep-dir "/home/u/long-common-prefix-abcdef")
         (token-width 16)
         (items
          (append
           (list (list :path "/a/one.jsonl" :cwd (concat deep-dir "/app")
                       :name (concat "One " long-title)
                       :messageCount 2 :modified "2026-03-11T10:00:00Z")
                 (list :path "/a/two.jsonl"
                       :cwd "/home/u/long-common-prefix-abcdeg/app"
                       :name (concat "Two " long-title)
                       :messageCount 4 :modified "2026-03-11T11:00:00Z")
                 (list :path "/a/wide.jsonl" :cwd "/home/u/\u4e2d\u6587\u9879\u76ee"
                       :name (concat "Wide " long-title)
                       :messageCount 1 :modified "2026-03-11T12:00:00Z")
                 ;; A malformed row: recorded cwd is rejected, but the
                 ;; bounded field is still reserved for it.
                 (list :path "/a/broken.jsonl" :cwd "/a\0b"
                       :name (concat "Broken " long-title)
                       :messageCount 1 :modified "2026-03-11T13:00:00Z"))
           ;; A depth-18 chain under the first project whose last
           ;; child is the live session: its connector alone would
           ;; far exceed the body.
           (let ((chain nil) (parent "/a/one.jsonl"))
             (dotimes (i 18)
               (let ((path (format "/a/deep-%02d.jsonl" i)))
                 (push (list :path path :cwd (concat deep-dir "/app")
                             :name (format "Deep %02d" i)
                             :parentSessionPath parent
                             :messageCount 1
                             :modified "2026-03-11T10:00:00Z")
                       chain)
                 (setq parent path)))
             (nreverse chain))))
         (live-line-title "Deep 17")
         frame win buffer chat-buf proc)
    ;; Enter cleanup protection before acquiring any GUI/process
    ;; resource, so a failure halfway through setup cannot leak those
    ;; already created.
    (unwind-protect
        (progn
          (setq frame (make-frame '((width . 53) (height . 22))))
          (setq win (frame-selected-window frame))
          (setq buffer (generate-new-buffer " *pilish-gui-narrow*"))
          (setq chat-buf
                (generate-new-buffer " *pilish-gui-narrow-chat*"))
          (setq proc (start-process "pilish-gui-narrow" nil "sleep" "30"))
          (set-process-query-on-exit-flag proc nil)
          (process-put proc 'pilish-chat-buffer chat-buf)
          (with-current-buffer chat-buf
            (setq pilish--process proc
                  pilish--state
                  (list :session-file "/a/deep-17.jsonl")))
          (set-window-buffer win buffer)
          (with-current-buffer buffer
            (pilish-session-browser-mode)
            ;; Bounded resize: let the mode's window-configuration
            ;; hook apply the right margin, then adjust the frame
            ;; until the body is exactly 32 columns; the assertion
            ;; catches an oscillating or stuck body.
            (redisplay)
            (let ((attempts 0))
              (while (not (= 32 (window-body-width win)))
                (cl-assert (< (cl-incf attempts) 60) t
                           "body width stuck at %d"
                           (window-body-width win))
                (set-frame-width
                 frame (+ (frame-width frame)
                          (- 32 (window-body-width win))))
                (redisplay)))
            (setq pilish--session-browser-scope 'all
                  pilish--session-browser-items items
                  pilish--session-browser-view 'threaded)
            (pilish--session-browser-rerender)
            (redisplay)
            (let* ((usable (window-body-width win))
                   (rows
                    (seq-remove
                     (lambda (line)
                       (or (string-empty-p line)
                           (not (string-match-p
                                 "One x\\|Two x\\|Wide x\\|Broken x\\|Deep "
                                 line))))
                     (split-string
                      (buffer-substring-no-properties
                       (point-min) (point-max))
                      "\n"))))
              (should (= usable 32))
              (should truncate-lines)
              (should (zerop (window-hscroll win)))
              (should (= (length rows) (length items)))
              (dolist (line rows)
                ;; Token field is exactly the fixed display width on
                ;; every row, and the two-column live field follows at
                ;; one constant column before any unbounded content.
                (let* ((tok (pilish-gui-test--display-prefix
                             line token-width))
                       (marker
                        (substring-no-properties
                         line (length tok) (+ (length tok) 2))))
                  (should (= (string-width tok) token-width))
                  (should (member marker '("\u25cf " "  ")))
                  ;; The visible invariant: identity plus live field
                  ;; end inside the narrow body.
                  (should (<= (+ token-width 2) usable))))
              ;; The malformed row keeps the placeholder field —
              ;; bounded and truthful even behind a long title.
              (let ((broken (cl-find "Broken " rows :test #'string-match-p)))
                (should broken)
                (should (string-prefix-p
                         "?"
                         (string-trim-right
                          (pilish-gui-test--display-prefix
                           broken token-width)))))
              ;; The live marker really is on the depth-18 child.
              (let ((live-line (cl-find live-line-title rows
                                        :test #'string-match-p)))
                (should live-line)
                (should (string-prefix-p
                         "\u25cf "
                         (substring-no-properties
                          live-line
                          (length (pilish-gui-test--display-prefix
                                   live-line token-width))
                          (+ (length (pilish-gui-test--display-prefix
                                      live-line token-width))
                             2))))))
            ;; Empty state: every hint line fits the same narrow body.
            (setq pilish--session-browser-search-query "zzz-no-match"
                  pilish--session-browser-search-tokens '("zzz-no-match"))
            (pilish--session-browser-rerender)
            (redisplay)
            (goto-char (point-min))
            (while (< (point) (point-max))
              (should (<= (string-width
                           (buffer-substring-no-properties
                            (line-beginning-position) (line-end-position)))
                          (window-body-width win)))
              (forward-line 1))))
      (when (and proc (process-live-p proc))
        (delete-process proc))
      (when (buffer-live-p chat-buf)
        (kill-buffer chat-buf))
      (when (buffer-live-p buffer)
        (kill-buffer buffer))
      (when (and frame (frame-live-p frame))
        (delete-frame frame)))))

(ert-deftest pilish-gui-test-argument-two-window-row-geometry ()
  "TAB preserves the active screen row and the other reader's surviving row."
  (let ((chat (generate-new-buffer " *pilish-gui-arguments*")))
    (unwind-protect
        (save-window-excursion
          (delete-other-windows)
          (switch-to-buffer chat)
          (pilish-chat-mode)
          (pilish--render-history-text
           (mapconcat (lambda (n) (format "Prelude %d" n)) (number-sequence 0 20) "\n"))
          (pilish--handle-display-event
           '(:type "tool_execution_start" :toolCallId "r" :toolName "custom"
             :args (:first "A1\nA2" :second "B1\nB2")))
          (pilish--handle-display-event
           '(:type "tool_execution_end" :toolCallId "r" :toolName "custom"
             :result (:content [(:type "text" :text "RESULT")])))
          (pilish--render-history-text
           (mapconcat (lambda (n) (format "Tail %d" n)) (number-sequence 0 60) "\n"))
          (let ((active (selected-window))
                (other (split-window-below)))
            (set-window-buffer other chat)
            (goto-char (point-min))
            (search-forward "second=")
            (set-window-point other (- (point) 4))
            (set-window-start other (line-beginning-position) t)
            (goto-char (point-min))
            (search-forward "first=")
            (goto-char (match-beginning 0))
            (set-window-start active (save-excursion (forward-line -3) (point)) t)
            (redisplay t)
            (let ((active-y (cdr (posn-x-y (posn-at-point (point) active))))
                  (other-y (cdr (posn-x-y (posn-at-point (window-point other) other)))))
              (dotimes (_ 2)
                (pilish-toggle-tool-section)
                (redisplay t)
                (should (= active-y (cdr (posn-x-y (posn-at-point (window-point active) active)))))
                (should (= other-y (cdr (posn-x-y (posn-at-point (window-point other) other)))))
                (save-excursion
                  (goto-char (point-min))
                  (search-forward "second=")
                  (should (= (window-point other) (- (point) 4)))
                  (should (= (window-start other) (line-beginning-position))))))))
      (when (buffer-live-p chat)
        (with-current-buffer chat (set-buffer-modified-p nil))
        (kill-buffer chat)))))

(ert-deftest pilish-gui-test-argument-child-output-two-window ()
  "Argument TAB keeps another native window on its unchanged child output line."
  (require 'pilish-arguments-test)
  (pilish-arguments-test--child-output-two-window))

(ert-deftest pilish-gui-test-missing-result-header-only-cooling ()
  "Missing-result history releases its completed overlay without adding output."
  (let ((chat (generate-new-buffer " *pilish-gui-missing-result*")))
    (unwind-protect
        (save-window-excursion
          (switch-to-buffer chat)
          (pilish-chat-mode)
          (pilish--render-history-tool
           '(:type "toolCall" :id "missing" :name "codemode"
             :arguments (:code "return 'missing result';")) nil)
          (let* ((overlays (pilish--tool-block-overlays-in-region (point-min) (point-max)))
                 (overlay (car overlays))
                 (block (pilish--tool-block-from-overlay overlay))
                 (before (pilish--visible-text (point-min) (point-max))))
            (should (= (length overlays) 1))
            (should (pilish--completed-tool-overlay-p overlay))
            (pilish--cool-completed-tool-blocks overlays)
            (font-lock-flush)
            (font-lock-ensure)
            (redisplay t)
            (should-not (pilish--tool-block-overlays-in-region (point-min) (point-max)))
            (should-not (pilish--tool-block-argument-view block))
            (should-not (text-property-not-all (point-min) (point-max) 'pilish-argument-locator nil))
            (should (equal before (pilish--visible-text (point-min) (point-max))))))
      (when (buffer-live-p chat)
        (with-current-buffer chat (set-buffer-modified-p nil))
        (kill-buffer chat)))))

(ert-deftest pilish-gui-test-browser-disclosure-native-gutter ()
  "Browser gutter hits fold only their row and leave ordinary copy intact."
  (require 'pilish-browse-test)
  (dolist (mode '(pilish-session-browser-mode pilish-tree-browser-mode))
    (let ((buffer (generate-new-buffer " *pilish-gui-browser-gutter*")))
      (unwind-protect
          (save-window-excursion
            (delete-other-windows)
            (switch-to-buffer buffer)
            (pilish-test--browse-disclosure-fixture mode)
            (let* ((window (selected-window))
                   (parent (car pilish--browse-fold-rows))
                   (child (cadr pilish--browse-fold-rows))
                   (p (oref (plist-get parent :section) start))
                   (c (oref (plist-get child :section) start))
                   (source (buffer-substring-no-properties (point-min) (point-max))))
              (set-window-margins window 3 (if (eq mode 'pilish-session-browser-mode) 24 20))
              (goto-char p)
              (set-window-start window (point-min) t)
              (redisplay t)
              (let* ((pixel (pos-visible-in-window-p p window t))
                     (edge (window-pixel-edges window))
                     (inside (window-inside-pixel-edges window))
                     (y (+ (nth 1 edge) (cadr pixel) (/ (frame-char-height) 2)))
                     (hit (cl-loop for x from (car edge) below (car inside)
                                   for position = (posn-at-x-y x y (window-frame window) t)
                                   when (and position (eq (posn-area position) 'left-margin)
                                             (posn-string position))
                                   return position)))
                (should hit)
                (should (eq (key-binding (vector 'left-margin 'mouse-1)) #'pilish--disclosure-click))
                (dolist (kind '(double-mouse-1 double-mouse-2))
                  (should-not (eq (key-binding (vector 'left-margin kind)) #'magit-mouse-toggle-section)))
                (pilish--disclosure-click (list 'mouse-1 hit))
                (should (pilish--browse-folded-p (plist-get parent :value)))
                (should (invisible-p c))
                (pilish--disclosure-click (list 'mouse-1 hit))
                (should (pilish--browse-folded-p (plist-get parent :value)))
                (should (equal source (filter-buffer-substring (point-min) (point-max))))
                (let ((kill-ring nil) (kill-ring-yank-pointer nil))
                  (goto-char (point-min))
                  (push-mark (point-max) t t)
                  (execute-kbd-macro (kbd "M-w"))
                  (should (equal source (current-kill 0 t)))
                  (should-not (text-property-not-all 0 (length (current-kill 0 t))
                                                      'pilish-disclosure-hit nil (current-kill 0 t))))
                (goto-char p)
                (pilish-browse-toggle-fold)
                (redisplay t)
                (let* ((pixel (pos-visible-in-window-p c window t))
                       (blank (posn-at-x-y (1+ (car edge))
                                           (+ (nth 1 edge) (cadr pixel) (/ (frame-char-height) 2))
                                           (window-frame window) t)))
                  (should-not (posn-string blank))
                  (pilish--disclosure-click (list 'mouse-1 blank))
                  (should-not (pilish--browse-folded-p (plist-get parent :value)))))))
        (when (buffer-live-p buffer)
          (with-current-buffer buffer (set-buffer-modified-p nil))
          (kill-buffer buffer))))))

(defun pilish-gui-test--tool-margin-position (window position &optional row-offset)
  "Return a native margin hit on WINDOW's POSITION plus ROW-OFFSET screen rows."
  (redisplay t)
  (let* ((pixel (pos-visible-in-window-p position window t))
         (inside (window-inside-pixel-edges window))
         (edges (window-pixel-edges window))
         ;; Probe WINDOW directly so coordinates never depend on which
         ;; window is selected.  X is relative to the window's left edge
         ;; (WHOLE=t); Y is relative to the window's text area, whose top
         ;; includes any header line exactly like `pos-visible-in-window-p'
         ;; does, so the position's own Y needs no adjustment.
         (y (+ (nth 1 pixel) (/ (frame-char-height) 2)
               (* (or row-offset 0) (frame-char-height))))
         (right (- (car inside) (car edges))))
    (cl-loop for x from 0 below right
             for hit = (posn-at-x-y x y window t)
             when (and hit (eq (posn-window hit) window)
                       (eq (posn-area hit) 'left-margin)
                       (posn-string hit))
             return hit)))

(ert-deftest pilish-gui-test-polish-tool-gutter-native-row-actions ()
  "Native margin rows invoke exact argument actions and ignore continuations."
  (require 'pilish-arguments-test)
  (let ((chat (generate-new-buffer " *pilish-gui-tool-gutter*")))
    (unwind-protect
        (save-window-excursion
          (delete-other-windows)
          (switch-to-buffer chat)
          (pilish-chat-mode)
          (let ((window (selected-window)))
            (set-window-fringes window 0 0)
            (set-window-margins window 3 2)
            (pilish-arguments-test--execute
             "r" "bash" (list :command (concat "printf '" (make-string 180 ?x) "'\n  echo SECOND")) "OUT")
            (pilish-arguments-test--goto-text "printf")
            (let ((hit (pilish-gui-test--tool-margin-position window (point))))
              (should hit)
              (should (integerp (posn-point hit)))
              (pilish--disclosure-click (list 'mouse-1 hit))
              (let ((expanded (buffer-string)))
                (pilish--disclosure-click (list 'mouse-1 hit))
                (should (equal-including-properties expanded (buffer-string)))))
            (pilish-arguments-test--goto-text "printf")
            (should (string-match-p "  echo SECOND" (pilish-arguments-test--visible-text)))
            (should-not (pilish-gui-test--tool-margin-position window (point) 1))
            (let* ((edges (window-pixel-edges window))
                   (inside (window-inside-pixel-edges window))
                   (pixel (pos-visible-in-window-p (point) window t))
                   ;; See `pilish-gui-test--tool-margin-position': Y is
                   ;; window-relative, not text-edge-relative.
                   (y (+ (nth 1 pixel) (/ (frame-char-height) 2)))
                   (blank (posn-at-x-y (1+ (car edges)) (- y (frame-char-height)) (window-frame window) t))
                   (continuation (posn-at-x-y (1+ (car edges)) (+ y (frame-char-height)) (window-frame window) t)))
              (should-not (posn-string blank))
              (pilish--disclosure-click (list 'mouse-1 blank))
              (pilish--disclosure-click (list 'mouse-1 continuation))
              (should (string-match-p "  echo SECOND" (pilish-arguments-test--visible-text))))
            (pilish-arguments-test--goto-text "SECOND")
            (should-not (pilish-gui-test--tool-margin-position window (point)))
            (pilish--cool-completed-tool-blocks (pilish-arguments-test--all-tool-overlays))
            (pilish-arguments-test--goto-text "printf")
            (should-not (pilish-gui-test--tool-margin-position window (point)))
            (should-not (pilish--toggle-tool-argument-at-point))
            (should (equal (window-margins window) '(3 . 2)))))
      (when (buffer-live-p chat)
        (with-current-buffer chat (set-buffer-modified-p nil))
        (kill-buffer chat)))))

(ert-deftest pilish-gui-test-polish-empty-first-row-native-gutter ()
  "Empty first argument lines keep a native value-row control without changing data."
  (require 'pilish-arguments-test)
  (let ((chat (generate-new-buffer " *pilish-gui-empty-tool-row*")))
    (unwind-protect
        (save-window-excursion
          (delete-other-windows)
          (switch-to-buffer chat)
          (pilish-chat-mode)
          (pilish-arguments-test--execute "r" "bash" '(:command "\n  echo SECOND\nlast") "OUT")
          (pilish-arguments-test--goto-text "bash")
          (execute-kbd-macro (kbd "TAB"))
          (pilish-arguments-test--goto-text "bash")
          (let* ((start (text-property-any (point-min) (point-max) 'pilish-argument-value t))
                 (hit (pilish-gui-test--tool-margin-position (selected-window) start)))
            (should hit)
            (should-not (pilish-gui-test--tool-margin-position (selected-window) (point)))
            (should-not (pilish-gui-test--tool-margin-position (selected-window) (1+ start)))
            (pilish--disclosure-click (list 'mouse-1 hit))
            (should-not (string-match-p "SECOND" (pilish-arguments-test--visible-text)))))
      (when (buffer-live-p chat)
        (with-current-buffer chat (set-buffer-modified-p nil))
        (kill-buffer chat)))))

(ert-deftest pilish-gui-test-polish-compound-controls-share-native-gutter ()
  "Heading and bottom controls invoke their exact owners through native margins."
  (require 'pilish-arguments-test)
  (let ((chat (generate-new-buffer " *pilish-gui-compound-gutter*"))
        (pilish-tool-preview-lines 2))
    (unwind-protect
        (save-window-excursion
          (delete-other-windows)
          (switch-to-buffer chat)
          (pilish-chat-mode)
          (pilish--handle-display-event
           '(:type "tool_execution_start" :toolCallId "r" :toolName "codemode"
             :args (:code "one();\ntwo();\nthree();\nfour();")))
          (dotimes (n 4)
            (pilish--handle-display-event
             (list :type "tool_execution_end" :toolCallId (format "c%d" n) :parentToolCallId "r"
                   :toolName "read" :result '(:content [(:type "text" :text "CHILD-ONE\nCHILD-TWO")]))))
          (pilish--handle-display-event
           '(:type "tool_execution_end" :toolCallId "r" :toolName "codemode"
             :result (:content [(:type "text" :text "ROOT-ONE\nROOT-TWO\nROOT-THREE\nROOT-FOUR")])))
          (let ((block (pilish--nested-tool-owner "r")))
            (dolist (section '(script output children (child . "c3")))
              (let* ((overlay (pilish--tool-block-overlay block))
                     (button (pilish--find-toggle-button-in-region (overlay-start overlay) (overlay-end overlay) section)))
                (should button)
                (goto-char (button-start button))
                (set-window-start (selected-window) (line-beginning-position) t)
                (let ((hit (pilish-gui-test--tool-margin-position (selected-window) (point))))
                  (should hit)
                  (pilish--disclosure-click (list 'mouse-1 hit)))
                (if (memq section '(script children))
                    (should (member section (pilish--tool-block-folds block)))
                  (should (eq 'all (pilish--tool-output-view-selection
                                    (pilish-test--output-view
                                     (pilish--find-toggle-button-in-region
                                      (overlay-start overlay) (overlay-end overlay) section))))))))
            (should (= 1 (pilish-test--count-matches "^Child calls" (buffer-string))))
            (should-not (string-match-p "[▸▾]" (buffer-string)))
            (pilish--cool-completed-tool-blocks (list (pilish--tool-block-overlay block)))
            (goto-char (point-min))
            (while (< (point) (point-max))
              (should-not (pilish-arguments-test--gutter (point)))
              (forward-char 1))))
      (when (buffer-live-p chat)
        (with-current-buffer chat (set-buffer-modified-p nil))
        (kill-buffer chat)))))

(ert-deftest pilish-gui-test-polish-tool-gutter-two-window-action ()
  "A second reader's exact margin control never acts in the selected input window."
  (require 'pilish-arguments-test)
  (let ((chat (generate-new-buffer " *pilish-gui-gutter-chat*"))
        (input (generate-new-buffer " *pilish-gui-gutter-input*")))
    (unwind-protect
        (save-window-excursion
          (delete-other-windows)
          (switch-to-buffer chat)
          (pilish-chat-mode)
          (pilish-arguments-test--child "bash" '(:command "printf FIRST\n  printf SECOND" :timeout 10) "CHILD")
          (let* ((first (selected-window))
                 (second (split-window-right 28))
                 (input-window (split-window first -5 'below)))
            (set-window-buffer second chat)
            (set-window-margins first 3 2)
            (with-current-buffer input
              (pilish-input-mode)
              (insert "Unsent draft"))
            (set-window-buffer input-window input)
            (pilish-arguments-test--goto-text "printf FIRST")
            (set-window-start second (line-beginning-position) t)
            (let ((row (point))
                  (input-margins (window-margins input-window)))
              (set-window-point first (point-min))
              (select-window input-window)
              (let ((hit (pilish-gui-test--tool-margin-position second row)))
                (should hit)
                (pilish--disclosure-click (list 'mouse-1 hit)))
              (should (eq (selected-window) input-window))
              (should (equal (buffer-string) "Unsent draft"))
              (should (equal (window-margins input-window) input-margins))
              (should (equal (window-margins first) '(3 . 2)))
              (should (equal (window-margins second) '(1)))
              (should (= (window-point first) 1))
              (with-current-buffer chat
                (should (string-match-p "printf FIRST\n  printf SECOND" (pilish-arguments-test--visible-text)))
                (should (member '(argument "child" 0) (pilish--tool-block-folds (pilish--nested-tool-owner "root"))))))))
      (dolist (buffer (list chat input))
        (when (buffer-live-p buffer)
          (with-current-buffer buffer (set-buffer-modified-p nil))
          (kill-buffer buffer))))))

(defun pilish-gui-test--initial-tool-transcript (command)
  "Render a compound transcript with COMMAND and all four controls in view."
  (setq-local pilish-tool-preview-lines 2 pilish-bash-preview-lines 2)
  (pilish--handle-display-event
   '(:type "tool_execution_start" :toolCallId "r" :toolName "codemode"
     :args (:code "one();\ntwo();\nthree();\nfour();")))
  (pilish--handle-display-event
   (list :type "tool_execution_start" :toolCallId "c" :parentToolCallId "r"
         :toolName "bash" :args (list :command command :timeout 10)))
  (pilish--handle-display-event
   '(:type "tool_execution_end" :toolCallId "c" :parentToolCallId "r" :toolName "bash"
     :result (:content [(:type "text" :text "CHILD-ONE\nCHILD-TWO\nCHILD-THREE") ])))
  (pilish--handle-display-event
   '(:type "tool_execution_end" :toolCallId "r" :toolName "codemode"
     :result (:content [(:type "text" :text "ROOT-ONE\nROOT-TWO\nROOT-THREE\nROOT-FOUR")])))
  (let ((block (pilish--nested-tool-owner "r")))
    (pilish--argument-toggle block '(argument "c" 0))
    block))

(defun pilish-gui-test--initial-tool-controls (block window)
  "Assert all four BLOCK controls have distinct native hits in WINDOW's initial view."
  (let* ((overlay (pilish--tool-block-overlay block))
         (start (overlay-start overlay)) (end (overlay-end overlay))
         (primary (text-property-any start end 'pilish-argument-value t))
         (positions (append
                     (mapcar (lambda (section)
                               (button-start (pilish--find-toggle-button-in-region start end section)))
                             '(script output))
                     (list primary
                           (button-start (pilish--find-toggle-button-in-region start end '(child . "c"))))))
         hits)
    (should (= (window-start window) (point-min)))
    (dolist (position positions)
      (let ((hit (pilish-gui-test--tool-margin-position window position)))
        (should hit)
        (should (integerp (posn-point hit)))
        (should (get-text-property (cdr (posn-string hit)) 'pilish-disclosure-hit (car (posn-string hit))))
        (push (cdr (posn-x-y hit)) hits)))
    (should (= (length (delete-dups hits)) 4))
    (let ((inside (window-inside-pixel-edges window))
          (edges (window-pixel-edges window)))
      (should
       (= 4 (cl-loop for y from (+ (nth 1 inside) (/ (frame-char-height) 2))
                     below (nth 3 inside) by (frame-char-height)
                     count (cl-loop for x from (car edges) below (car inside)
                                    for hit = (posn-at-x-y x y (window-frame window) t)
                                    thereis (and hit (eq (posn-window hit) window)
                                                 (eq (posn-area hit) 'left-margin) (posn-string hit)))))))
    (should (= (window-start window) (point-min)))
    primary))

(ert-deftest pilish-gui-test-correction-initial-view-hidden-wrapper-controls ()
  "Earlier hidden fences cannot swallow controls or the first value's indentation."
  (require 'pilish-arguments-test)
  (let ((chat (generate-new-buffer " *pilish-initial-tool-controls*"))
        (width (frame-width)) (height (frame-height)))
    (unwind-protect
        (save-window-excursion
          (delete-other-windows)
          (switch-to-buffer chat)
          (pilish-chat-mode)
          (let ((block (pilish-gui-test--initial-tool-transcript "echo FIRST\n  echo SECOND\nlast")))
            (dolist (columns '(104 54))
              (set-frame-size nil columns 55)
              (sit-for 0.1)
              (goto-char (point-min))
              (set-window-start nil (point-min) t)
              (dotimes (_ 2)
                (font-lock-flush)
                (font-lock-ensure)
                (redisplay t)
                (let* ((primary (pilish-gui-test--initial-tool-controls block (selected-window)))
                       (pixel (pos-visible-in-window-p primary nil t)))
                  (should (= (car pixel) (* 2 (frame-char-width)))))
                (let ((before (copy-tree (pilish--tool-block-folds block))))
                  (dolist (section '(script output (argument "c" 0) (child . "c")))
                    (let* ((overlay (pilish--tool-block-overlay block))
                           (position (if (eq (car-safe section) 'argument)
                                         (text-property-any (overlay-start overlay) (overlay-end overlay) 'pilish-argument-value t)
                                       (button-start (pilish--find-toggle-button-in-region
                                                      (overlay-start overlay) (overlay-end overlay) section))))
                           (hit (pilish-gui-test--tool-margin-position (selected-window) position))
                           (output (when (or (eq section 'output) (eq (car-safe section) 'child))
                                     (pilish-test--output-view (button-at position))))
                           (selection (and output (pilish--tool-output-view-selection output))))
                      (pilish--disclosure-click (list 'mouse-1 hit))
                      (if output
                          (should-not (eq selection (pilish--tool-output-view-selection output)))
                        (should-not (equal before (pilish--tool-block-folds block))))
                      (if (eq (car-safe section) 'argument)
                          (pilish--argument-toggle block section)
                        (button-activate
                         (pilish--find-toggle-button-in-region (overlay-start overlay) (overlay-end overlay) section)))
                      (should (equal before (pilish--tool-block-folds block)))
                      (when output
                        (should (eq selection (pilish--tool-output-view-selection output)))))))))))
      (set-frame-size nil width height)
      (sit-for 0.1)
      (when (buffer-live-p chat)
        (with-current-buffer chat (set-buffer-modified-p nil))
        (kill-buffer chat)))))

(ert-deftest pilish-gui-test-correction-first-value-rows-and-two-windows ()
  "Empty, combining and wide first characters retain one glyph and exact data."
  (require 'pilish-arguments-test)
  (let ((width (frame-width)) (height (frame-height)))
    (unwind-protect
        (dolist (columns '(104 54))
          (set-frame-size nil columns 55)
          (sit-for 0.1)
          (dolist (command (list "\n  echo SECOND\nlast"
                                 (concat "écho 'first' " (make-string 150 ?x) "\n  echo SECOND\nlast")
                                 (concat "界 echo 'first' " (make-string 150 ?x) "\n  echo SECOND\nlast")))
            (let ((chat (generate-new-buffer " *pilish-first-tool-row*")))
              (unwind-protect
                  (save-window-excursion
                    (delete-other-windows)
                    (switch-to-buffer chat)
                    (pilish-chat-mode)
                    (let* ((block (pilish-gui-test--initial-tool-transcript command))
                           (first (selected-window))
                           (second (split-window-below 25)))
                      (font-lock-ensure)
                      (goto-char (point-min))
                      (set-window-start first (point-min) t)
                      (set-window-point first (point-min))
                      (let ((primary (text-property-any (point-min) (point-max) 'pilish-argument-value t)))
                        (set-window-start second primary t)
                        (set-window-point second primary)
                        (dotimes (_ 2)
                          (font-lock-flush)
                          (font-lock-ensure)
                          (redisplay t)
                          (pilish-gui-test--initial-tool-controls block first)
                          (dolist (window (list first second))
                            (should (pilish-gui-test--tool-margin-position window primary))
                            (should-not (pilish-gui-test--tool-margin-position window (+ primary 1 (string-match-p "\n" command))))
                            (should (= (car (pos-visible-in-window-p primary window t)) (* 2 (frame-char-width)))))
                          (should (equal (buffer-substring-no-properties primary (+ primary (length command))) command)))
                        (let ((copy (pilish--filter-buffer-substring (point-min) (point-max))))
                          (delete-other-windows first)
                          (pilish--cool-completed-tool-blocks (list (pilish--tool-block-overlay block)))
                          (font-lock-flush)
                          (font-lock-ensure)
                          (goto-char (point-min))
                          (set-window-start first (point-min) t)
                          (redisplay t)
                          (setq primary (text-property-any (point-min) (point-max) 'pilish-argument-value t))
                          (should (= (car (pos-visible-in-window-p primary first t)) (* 2 (frame-char-width))))
                          (should-not (pilish-gui-test--tool-margin-position first primary))
                          (should (equal copy (pilish--filter-buffer-substring (point-min) (point-max))))))))
                (when (buffer-live-p chat)
                  (with-current-buffer chat (set-buffer-modified-p nil))
                  (kill-buffer chat))))))
      (set-frame-size nil width height)
      (sit-for 0.1))))

(ert-deftest pilish-gui-test-polish-multiline-exact-width-teaser ()
  "Exact-boundary root and child teasers fit the real gutter-bearing window."
  (require 'pilish-arguments-test)
  (let ((width (frame-width)) (height (frame-height)))
    (unwind-protect
        (dolist (columns '(54 104))
          (set-frame-size nil columns 40)
          (sit-for 0.1)
          (dolist (nested '(nil t))
            (dolist (named '(nil t))
              (let ((chat (generate-new-buffer " *pilish-exact-width-teaser*")))
                (unwind-protect
                    (save-window-excursion
                      (delete-other-windows)
                      (switch-to-buffer chat)
                      (pilish-chat-mode)
                      (let* ((window (selected-window))
                             (usable (pilish--chat-window-width))
                             (key-part (if named "payload=" ""))
                             (value (concat (make-string (- usable 2 (length key-part)) ?x) "\nSECOND…"))
                             (tool (if named "custom" "bash"))
                             (args (list (if named :payload :command) value)))
                        (should (>= (car (window-margins window)) 1))
                        (should-not truncate-lines)
                        (should word-wrap)
                        (if nested (pilish-arguments-test--child tool args "OUT")
                          (pilish-arguments-test--execute "r" tool args "OUT"))
                        (goto-char (point-min))
                        (set-window-start window (point-min) t)
                        (font-lock-ensure)
                        (redisplay t)
                        (pilish-arguments-test--goto-text "xxxx")
                        (let* ((start (point))
                               (end (line-end-position))
                               (first (pos-visible-in-window-p start window t))
                               (last (pos-visible-in-window-p (1- end) window t)))
                          (should (= usable (pilish--chat-window-width)))
                          (should (eq (char-before end) ?…))
                          (should first)
                          (should last)
                          (should (= (cadr first) (cadr last)))
                          (should (pilish-gui-test--tool-margin-position window start))
                          (pilish-toggle-tool-section)
                          (let ((start (text-property-any (point-min) (point-max) 'pilish-argument-value t)))
                            (should start)
                            (should (equal (pilish--filter-buffer-substring start (+ start (length value))) value))))))
                  (when (buffer-live-p chat)
                    (with-current-buffer chat (set-buffer-modified-p nil))
                    (kill-buffer chat)))))))
      (set-frame-size nil width height)
      (sit-for 0.1))))

(ert-deftest pilish-gui-test-r1-primary-literal-parser-native-cycle ()
  "Bound TAB and native margin collapse preserve literal rows and later Markdown."
  (require 'pilish-arguments-test)
  (let ((width (frame-width)) (height (frame-height)))
    (unwind-protect
        (dolist (columns '(104 54))
          (set-frame-size nil columns 45)
          (sit-for 0.1)
          (dolist (nested '(nil t))
            (dolist (first '("```" "~~~" "<!--"))
              (let ((chat (generate-new-buffer " *pilish-literal-primary*")))
                (unwind-protect
                    (save-window-excursion
                      (delete-other-windows)
                      (switch-to-buffer chat)
                      (pilish-chat-mode)
                      (let* ((window (selected-window))
                             (command (concat first "\n  echo SECOND '▸ ▾'"))
                             (teaser (concat first "…")))
                        (if nested (pilish-arguments-test--child "bash" (list :command command) "CHILD")
                          (pilish-arguments-test--execute "r" "bash" (list :command command) "ROOT" t))
                        (pilish--render-history-text
                         "\nAFTER-PARAGRAPH **bold**.\n\n```elisp\n(message \"AFTER-CODE\")\n```")
                        (goto-char (point-min))
                        (set-window-start window (point-min) t)
                        (pilish-arguments-test--assert-following-markdown)
                        (redisplay t)
                        (pilish-arguments-test--goto-text teaser)
                        (should (= (car (pos-visible-in-window-p (point) window t)) (* 2 (frame-char-width))))
                        (should (pilish-gui-test--tool-margin-position window (point)))
                        (pilish-arguments-test--goto-text "bash")
                        (cl-letf (((symbol-function 'message) #'ignore))
                          (execute-kbd-macro (kbd "TAB")))
                        (pilish-arguments-test--assert-following-markdown)
                        (pilish-arguments-test--goto-text command)
                        (let ((start (point)))
                          (should (equal (buffer-substring-no-properties start (+ start (length command))) command))
                          (dolist (pilish-copy-raw-markdown '(nil t))
                            (should (equal (pilish--filter-buffer-substring start (+ start (length command))) command)))
                          (redisplay t)
                          (should (= (car (pos-visible-in-window-p start window t)) (* 2 (frame-char-width))))
                          (let ((hit (pilish-gui-test--tool-margin-position window start)))
                            (should hit)
                            (pilish--disclosure-click (list 'mouse-1 hit))))
                        (pilish-arguments-test--assert-following-markdown)
                        (should (string-match-p (regexp-quote (concat "bash\n" teaser "\n"))
                                                (pilish-arguments-test--visible-text)))
                        (pilish-arguments-test--goto-text teaser)
                        (cl-letf (((symbol-function 'message) #'ignore))
                          (should-error (execute-kbd-macro (kbd "RET")) :type 'user-error))
                        (let ((copy (pilish--filter-buffer-substring (point-min) (point-max))))
                          (pilish--cool-completed-tool-blocks (pilish-arguments-test--all-tool-overlays))
                          (pilish-arguments-test--assert-following-markdown)
                          (should (equal copy (pilish--filter-buffer-substring (point-min) (point-max)))))
                        (pilish-arguments-test--goto-text teaser)
                        (should-not (get-text-property (point) 'pilish-argument-locator))
                        (redisplay t)
                        (should-not (pilish-gui-test--tool-margin-position window (point)))))
                  (when (buffer-live-p chat)
                    (with-current-buffer chat (set-buffer-modified-p nil))
                    (kill-buffer chat)))))))
      (set-frame-size nil width height)
      (sit-for 0.1))))

(ert-deftest pilish-gui-test-r1-short-equal-text-live-history-and-cold ()
  "Short command and path data remain exact through native refontification."
  (require 'pilish-arguments-test)
  (let ((width (frame-width)) (height (frame-height)))
    (unwind-protect
        (dolist (columns '(104 54))
          (set-frame-size nil columns 45)
          (sit-for 0.1)
          (dolist (history '(nil t))
            (dolist (tool '("bash" "read"))
              (let ((chat (generate-new-buffer " *pilish-short-literal*")))
                (unwind-protect
                    (save-window-excursion
                      (delete-other-windows)
                      (switch-to-buffer chat)
                      (pilish-chat-mode)
                      (let* ((value (concat (if (equal tool "bash") "echo " "src/")
                                            "[launch](https://example.com) **bold**"))
                             (args (list (if (equal tool "bash") :command :path) value))
                             (heading (concat tool " " value)))
                        (if history
                            (pilish--render-history-tool
                             (list :name tool :id "r" :arguments args)
                             '(:content [(:type "text" :text "OUT")]))
                          (pilish-arguments-test--execute "r" tool args "OUT"))
                        (pilish--render-history-text "\nA real [link](https://example.org).\n")
                        (dolist (cold '(nil t))
                          (when cold (pilish--cool-completed-tool-blocks (pilish-arguments-test--all-tool-overlays)))
                          (font-lock-flush)
                          (font-lock-ensure)
                          (goto-char (point-min))
                          (set-window-start nil (point-min) t)
                          (redisplay t)
                          (should (equal (car (split-string (pilish-arguments-test--visible-text) "\n")) heading))
                          (dolist (pilish-copy-raw-markdown '(nil t))
                            (should (equal (pilish--filter-buffer-substring (point-min) (+ (point-min) (length heading))) heading)))
                          (pilish-arguments-test--goto-text value)
                          (dotimes (offset (length value)) (should-not (button-at (+ (point) offset))))
                          (pilish-arguments-test--goto-text "link")
                          (should (button-at (point))))))
                  (when (buffer-live-p chat)
                    (with-current-buffer chat (set-buffer-modified-p nil))
                    (kill-buffer chat)))))))
      (set-frame-size nil width height)
      (sit-for 0.1))))


(defvar pilish-gui-test--large-trace nil)

(defun pilish-gui-test--large-evidence (name value)
  "Save test-owned VALUE under NAME when graphical evidence is requested."
  (when-let* ((directory (getenv "G1_CAPTURE")))
    (make-directory directory t)
    (with-temp-file (expand-file-name (concat name ".el") directory)
      (prin1 value (current-buffer)))
    (when (fboundp 'x-export-frames)
      (redisplay t)
      (let ((coding-system-for-write 'binary))
        (write-region (x-export-frames nil 'png) nil
                      (expand-file-name (concat name ".png") directory) nil 'silent)))))

(defun pilish-gui-test--large-command (keys command &optional failure)
  "Dispatch KEYS, observe native COMMAND hooks, then force redisplay.
FAILURE permits an expected user error, whose native post hook may not run."
  (let* (events caught
         (observe (lambda (phase)
                    (push (list phase this-command (current-buffer)
                                (selected-window) (point)
                                (window-start (selected-window))) events)))
         (pre (lambda () (funcall observe 'pre)))
         (post (lambda () (funcall observe 'post))))
    (add-hook 'pre-command-hook pre)
    (add-hook 'post-command-hook post)
    (unwind-protect
        (condition-case err (execute-kbd-macro keys)
          (user-error (setq caught err)))
      (remove-hook 'pre-command-hook pre)
      (remove-hook 'post-command-hook post)
      (redisplay t))
    (setq events (nreverse events))
    (push events pilish-gui-test--large-trace)
    (should (cl-find-if (lambda (event) (equal (seq-take event 2) (list 'pre command))) events))
    (if failure (should caught)
      (should-not caught)
      (should (cl-find-if (lambda (event) (equal (seq-take event 2) (list 'post command))) events)))))

(defun pilish-gui-test--large-goto (text)
  "Find exact TEXT in the current transcript, leaving point at its start."
  (goto-char (point-min))
  (should (search-forward text nil t))
  (goto-char (match-beginning 0)))

(defun pilish-gui-test--large-fixture ()
  "Return fixed canonical messages, execution specs and independent outputs."
  (let (history roots children)
    (dotimes (n 180)
      (let* ((id (format "G1-history-%03d" n))
             (tool (pcase n (0 "write") (1 "edit") (_ "custom")))
             (args (pcase n
                     (0 '(:path "/tmp/G1-write" :content "G1-OMITTED-WRITE"))
                     (1 '(:path "/tmp/G1-edit" :oldText "G1-OMITTED-OLD" :newText "G1-OMITTED-NEW"))
                     (2 '(:diagnostic "G1-MISSING-DIAGNOSTIC\nSECOND"))
                     (_ '(:literal "```\n▸ ▾ <!-- literal -->\n~~~")))))
        (push (list :role "user" :content (format "G1 question %03d" n)) history)
        (push (list :role "assistant" :content
                    (vector (list :type "text" :text
                                  (mapconcat (lambda (line)
                                               (format "G1-PROSE-%03d-%02d %s" n line (make-string 52 ?x)))
                                             (number-sequence 0 39) "\n"))
                            (list :type "toolCall" :id id :name tool :arguments args))) history)
        (unless (= n 2)
          (push (list :role "toolResult" :toolCallId id :toolName tool
                      :content (vector (list :type "text" :text (concat "G1-OUTPUT-" id)))
                      :details (if (= n 1) '(:diff "- 1 old\n+ 1 G1-HISTORY-DIFF") :null)) history))))
    (dotimes (n 32)
      (push (list :id (format "G1-hot-%02d" n)
                  :name (cond ((= n 0) "codemode") ((= n 1) "bash") (t "custom"))
                  :arguments
                  (cond ((= n 0) '(:code "await tools();" :root "G1-ROOT-FIRST\nG1-ROOT-SECOND"))
                        ((= n 1) (list :command (concat "printf 'G1-BASH ▸ ▾'\n" (make-string 40000 ?b))))
                        ((= n 31) (cl-loop for k below 12 append
                                          (list (intern (format ":payload%d" k)) (make-string 40000 ?z))))
                        (t (list :payload (format "G1-VALUE-%02d-FIRST\nG1-VALUE-%02d-SECOND" n n))))
                  :result (list :content (vector (list :type "text" :text (format "G1-HOT-OUTPUT-%02d" n))))) roots))
    (setq history (vconcat (nreverse history)) roots (nreverse roots)
          children
          (list (list :id "G1-child-edit" :name "edit"
                      :arguments '(:path "/tmp/G1-child" :note "```\nG1-CHILD-LITERAL ▸ ▾\n~~~"
                                   :oldText "G1-OMITTED-CHILD-OLD" :newText "G1-OMITTED-CHILD-NEW")
                      :result '(:content [(:type "text" :text "G1-CHILD-OUTPUT")]
                                :details (:diff "- 1 old\n+ 1 G1-CHILD-DIFF\n  2 G1-CHILD-TAIL")))
                (list :id "G1-child-bash" :name "bash"
                      :arguments (list :command (concat "echo G1-CHILD-BASH\n" (make-string 40000 ?c)))
                      :result '(:content [(:type "text" :text "G1-CHILD-BASH-OUTPUT")]))
                (list :id "G1-child-budget" :name "custom"
                      :arguments (cl-loop for k below 12 append
                                          (list (intern (format ":child%d" k)) (make-string 40000 ?d)))
                      :result '(:content [(:type "text" :text "G1-CHILD-BUDGET-OUTPUT")]))))
    (list :history history :roots roots :children children
          :messages
          (vconcat history
                   (vector '(:role "user" :content "G1 hot cohort")
                           (list :role "assistant" :content
                                 (vconcat (mapcar (lambda (spec)
                                                   (append '(:type "toolCall")
                                                           (seq-take spec 6))) roots))))
                   (mapcar (lambda (spec)
                             (append (list :role "toolResult" :toolCallId (plist-get spec :id)
                                           :toolName (plist-get spec :name))
                                     (plist-get spec :result)
                                     (when (equal (plist-get spec :id) "G1-hot-00")
                                       (list :nestedCalls
                                             (list :complete t :calls
                                                   (vconcat (mapcar (lambda (c)
                                                                      (list :id (plist-get c :id) :name (plist-get c :name)
                                                                            :status "ok" :arguments (plist-get c :arguments))) children))))))) roots)))))

(defun pilish-gui-test--large-execute (spec &optional parent)
  "Render SPEC through ordinary execution display events, under PARENT if given."
  (dolist (type '("tool_execution_start" "tool_execution_end"))
    (pilish--handle-display-event
     (append (list :type type :toolCallId (plist-get spec :id) :toolName (plist-get spec :name))
             (when parent (list :parentToolCallId parent))
             (if (equal type "tool_execution_start")
                 (list :args (plist-get spec :arguments))
               (list :result (plist-get spec :result)))))))

(defun pilish-gui-test--large-handles (ids)
  "Find exactly one overlay-backed owner per member of IDS."
  (mapcar (lambda (id)
            (let ((blocks (mapcar #'pilish--tool-block-from-overlay
                                 (pilish--tool-block-overlays-in-region (point-min) (point-max)))))
              (should (= 1 (cl-count id blocks :key #'pilish--tool-block-tool-call-id :test #'equal)))
              (let ((block (cl-find id blocks :key #'pilish--tool-block-tool-call-id :test #'equal)))
                (list block
                      (copy-sequence (pilish--tool-block-nested-calls block))
                      (copy-marker (overlay-start (pilish--tool-block-overlay block))))))) ids))

(defun pilish-gui-test--large-cold-ranges ()
  "Check released cold text and return its physical bounds."
  (let ((p (point-min)) ranges)
    (while (< p (point-max))
      (let* ((metadata (get-text-property p 'pilish-cold-tool-block))
             (end (next-single-property-change p 'pilish-cold-tool-block nil (point-max))))
        (when metadata
          (should (stringp (plist-get metadata :tool-name)))
          (push (list p end) ranges)
          (dolist (property '(pilish-argument-locator pilish-argument-address pilish-disclosure-hit))
            (should-not (text-property-not-all p end property nil)))
          (let ((q p))
            (while (< q end)
              (dolist (property '(line-prefix wrap-prefix))
                (when-let* ((prefix (get-text-property q property)))
                  (when (stringp prefix)
                    (should-not (text-property-not-all 0 (length prefix) 'pilish-disclosure-hit nil prefix)))))
              (setq q (next-property-change q nil end)))))
        (setq p end)))
    (nreverse ranges)))

(defun pilish-gui-test--large-retention (handles cold)
  "Check bounded hot or released cold HANDLES and their owned text."
  (let ((ranges (when cold (pilish-gui-test--large-cold-ranges))))
    (dolist (handle handles)
      (let* ((block (car handle)) (view (pilish--tool-block-argument-view block)))
        (if (not cold)
            (progn
              (should view)
              (should (<= (pilish--argument-view-chars view) 32768))
              (should (<= (pilish--argument-view-bytes view) 65536))
              (should (<= (pilish--argument-view-nodes view) 1024))
              (should (<= (pilish--argument-view-keys view) 256)))
          (should-not view)
          (dolist (call (cadr handle))
            (should-not (pilish--nested-call-argument-rows call))
            (should-not (pilish--nested-call-argument-charge call)))
          (should-not (seq-some (lambda (fold) (eq (car-safe fold) 'argument))
                               (pilish--tool-block-folds block)))
          (let ((start (marker-position (nth 2 handle))))
            (should start)
            (should (cl-find start ranges :key #'car))))))))

(ert-deftest pilish-gui-test-large-arguments-scroll-and-cool ()
  "Large transcripts retain independent readers and release old display views."
  (let ((chat (generate-new-buffer " *G1-large-chat*"))
        (fixture (pilish-gui-test--large-fixture))
        (width (frame-width)) (height (frame-height))
        (pilish-hot-tail-turn-count 3) (pilish-gui-test--large-trace nil))
    (unwind-protect
        (save-window-excursion
          (delete-other-windows)
          (switch-to-buffer chat)
          (pilish-chat-mode)
          (pilish--display-session-history (plist-get fixture :history) chat)
          (should (>= (string-bytes (buffer-string)) 409600))
          (pilish--display-user-message "G1 live hot cohort")
          (dolist (spec (plist-get fixture :roots))
            (pilish-gui-test--large-execute spec)
            (when (equal (plist-get spec :id) "G1-hot-00")
              (dolist (child (plist-get fixture :children))
                (pilish-gui-test--large-execute child "G1-hot-00"))))
          (pilish--render-history-text
           (concat "\n" (pilish-gui-test--thinking-scroll-lines "G1 trailing" 65)))
          (let* ((handles (pilish-gui-test--large-handles (mapcar (lambda (s) (plist-get s :id)) (plist-get fixture :roots))))
                 (compound (caar handles))
                 (active (selected-window)) (other (split-window-below)))
            (pilish-gui-test--large-retention handles nil)
            (should (= 3 (length (cadar handles))))
            (should (pilish--argument-view-truncated-p (pilish--tool-block-argument-view compound)))
            (should (pilish--argument-view-truncated-p (pilish--tool-block-argument-view (car (car (last handles))))))
            (let* ((overlay (pilish--tool-block-overlay compound))
                   (button (pilish--find-toggle-button-in-region
                            (overlay-start overlay) (overlay-end overlay) '(child . "G1-child-edit"))))
              (should button)
              (goto-char (button-start button))
              (pilish-gui-test--large-command (kbd "TAB") 'pilish-toggle-tool-section))
            (pilish-gui-test--large-goto "G1-CHILD-DIFF")
            (let ((output (copy-marker (point)))
                  (identity (list 'G1-output)) (mutations 0)
                  (diffs (seq-filter (lambda (ov) (overlay-get ov 'pilish-diff-overlay))
                                     (overlays-in (point-min) (point-max)))))
              (should diffs)
              (let ((inhibit-read-only t))
                (add-text-properties output (+ output 13)
                                     (list 'pilish-g1-identity identity
                                           'modification-hooks (list (lambda (&rest _) (cl-incf mutations))))))
              (dolist (columns '(104 54))
                (set-frame-size nil columns 55)
                (sit-for 0.1)
                (set-window-buffer other chat)
                (set-window-point other (+ output 3))
                (set-window-start other (save-excursion (goto-char output) (line-beginning-position)) t)
                (dotimes (_ 4)
                  (select-window active)
                  (pilish-gui-test--large-goto "G1-PROSE-090-00")
                  (set-window-start active (line-beginning-position) t)
                  (redisplay t)
                  (let ((start (window-start active)))
                    (pilish-gui-test--large-command (kbd "C-v") 'scroll-up-command)
                    (should (> (window-start active) start))
                    (let ((down (window-start active)))
                      (pilish-gui-test--large-command (kbd "M-v") 'scroll-down-command)
                      (should (< (window-start active) down)))
                    (pilish-gui-test--large-command (kbd "C-l") 'recenter-top-bottom)))
                (dolist (needle (if (= columns 104)
                                    '("G1-ROOT-FIRST" "note=" "printf 'G1-BASH" "G1-VALUE-02-FIRST")
                                  '("echo G1-CHILD-BASH" "G1-VALUE-03-FIRST" "G1-VALUE-04-FIRST" "G1-VALUE-05-FIRST")))
                  (pilish-gui-test--large-goto needle)
                  (set-window-start active (line-beginning-position) t)
                  (redisplay t)
                  (let* ((owner (pilish--tool-block-from-overlay (pilish--tool-overlay-at-point)))
                         (folds (copy-tree (pilish--tool-block-folds owner)))
                         (active-y (cdr (posn-x-y (posn-at-point (point) active))))
                         (other-y (cdr (posn-x-y (posn-at-point (window-point other) other)))))
                    (dotimes (toggle 2)
                      (pilish-gui-test--large-command (kbd "TAB") 'pilish-toggle-tool-section)
                      (should (eq (selected-window) active))
                      (should (= active-y (cdr (posn-x-y (posn-at-point (point) active)))))
                      (should (eq (zerop toggle) (not (equal folds (pilish--tool-block-folds owner)))))
                      (should (eq (window-buffer other) chat))
                      (should (= (window-point other) (+ output 3)))
                      (should (= (window-start other) (save-excursion (goto-char output) (line-beginning-position))))
                      (should (= other-y (cdr (posn-x-y (posn-at-point (window-point other) other)))))
                      (should (= mutations 0))
                      (should (eq identity (get-text-property output 'pilish-g1-identity)))
                      (should (equal (buffer-substring-no-properties output (+ output 13)) "G1-CHILD-DIFF"))
                      (should (equal diffs (seq-filter (lambda (ov) (overlay-get ov 'pilish-diff-overlay))
                                                      (overlays-in (point-min) (point-max))))))
                    (should (equal folds (pilish--tool-block-folds owner)))))
                (pilish-gui-test--large-goto "note=")
                (set-window-start active (line-beginning-position) t)
                (redisplay t)
                (pilish-gui-test--large-evidence (format "chat-%d" columns)
                                               (list :bytes (string-bytes (buffer-string)) :roots (length handles)
                                                     :commands (reverse pilish-gui-test--large-trace))))
              (set-marker output nil))
            (should-not (string-match-p "content=G1-OMITTED-WRITE\\|oldText=G1-OMITTED-CHILD-OLD"
                                        (buffer-substring-no-properties (point-min) (point-max))))
            (should (= 1 (pilish-test--count-matches "G1-OMITTED-WRITE" (buffer-string))))
            (pilish-gui-test--large-goto "note=")
            (pilish-gui-test--large-command (kbd "TAB") 'pilish-toggle-tool-section)
            (pilish-gui-test--large-goto "G1-CHILD-LITERAL ▸ ▾")
            (should (get-text-property (point) 'pilish-argument-literal))
            (should-not (button-at (point)))
            (should (equal (filter-buffer-substring (point) (+ (point) 21)) "G1-CHILD-LITERAL ▸ ▾\n"))
            (should (string-match-p "G1-MISSING-DIAGNOSTIC" (buffer-string)))
            (dotimes (n 4) (pilish--display-user-message (format "G1 later headed turn %d" n)))
            (pilish-gui-test--large-execute
             '(:id "G1-recent" :name "custom" :arguments (:payload "RECENT-A\nRECENT-B")
               :result (:content [(:type "text" :text "G1-RECENT-OUTPUT")])))
            (let ((recent (pilish-gui-test--large-handles '("G1-recent"))))
              (pilish--handle-display-event '(:type "agent_end"))
              (should (timerp pilish--tool-cooling-timer))
              (dolist (handle handles) (should (memq (pilish--tool-block-overlay (car handle)) pilish--tool-cooling-queue)))
              (should (pilish-test-wait-until
                       (lambda () (with-current-buffer chat
                                    (and (null pilish--tool-cooling-timer) (null pilish--tool-cooling-queue))))
                       60 0.02))
              (pilish-gui-test--large-retention handles t)
              (pilish-gui-test--large-retention recent nil)
              (should (text-property-not-all (point-min) (point-max) 'pilish-argument-guard nil))
              (should (text-property-not-all (point-min) (point-max) 'pilish-argument-literal nil))
              (should (string-match-p "G1-CHILD-DIFF" (buffer-string)))
              (dotimes (n 32)
                (should (= 1 (pilish-test--count-matches (format "G1-HOT-OUTPUT-%02d" n) (buffer-string)))))
              (pilish-gui-test--large-goto "G1-CHILD-LITERAL ▸ ▾")
              (should (get-text-property (point) 'pilish-argument-literal))
              (should (get-text-property (point) 'line-prefix))
              (should (get-text-property (point) 'pilish-cold-tool-block))
              (should-not (get-text-property (point) 'pilish-argument-locator))
              (redisplay t)
              (should (= (* (+ 2 (length "note=")) (frame-char-width))
                         (car (pos-visible-in-window-p (point) active t))))
              (let ((views (mapcar (lambda (w) (list (window-point w) (window-start w))) (list active other))))
                (redisplay t)
                (should (equal views (mapcar (lambda (w) (list (window-point w) (window-start w))) (list active other)))))
              (pilish-gui-test--large-retention handles t)
              (pilish-gui-test--large-retention recent nil)
              (pilish-gui-test--large-evidence "chat-cooled"
                                             (list :cold (length (pilish-gui-test--large-cold-ranges))
                                                   :released (length handles) :recent-hot 1
                                                   :commands (reverse pilish-gui-test--large-trace))))))
      (set-frame-size nil width height)
      (when (buffer-live-p chat)
        (with-current-buffer chat (set-buffer-modified-p nil)) (kill-buffer chat)))))

(defun pilish-gui-test--large-browser (mode)
  "Render 100 independent families with 19 children using MODE's rerenderer."
  (funcall mode)
  (let (nodes items)
    (dotimes (r 100)
      (let ((root (format "G1-r%03d" r)) children)
        (push (list :path (concat "/G1/" root ".jsonl") :name (concat root " Family ▸")
                    :modified "2026-01-01T00:00:00Z") items)
        (dotimes (c 19)
          (let ((id (format "%s-c%02d" root c)))
            (push (list :id id :parentId root :type "message" :role "assistant"
                        :preview (concat id " Family ▾") :children []) children)
            (push (list :path (concat "/G1/" id ".jsonl") :name (concat id " Family ▾")
                        :parentSessionPath (concat "/G1/" root ".jsonl")
                        :modified "2026-01-01T00:00:00Z") items)))
        (push (list :id root :type "message" :role "user" :preview (concat root " Family ▸")
                    :children (vconcat (nreverse children))) nodes)))
    (if (eq mode 'pilish-tree-browser-mode)
        (setq pilish--tree-browser-tree (vconcat (nreverse nodes))
              pilish--tree-browser-leaf-id "G1-r099-c18" pilish--tree-browser-filter 'default)
      (setq pilish--session-browser-items (nreverse items)
            pilish--session-browser-include-search-text t
            pilish--session-browser-view 'threaded))
    (funcall (if (eq mode 'pilish-tree-browser-mode)
                 #'pilish--tree-browser-rerender #'pilish--session-browser-rerender))))

(ert-deftest pilish-gui-test-session-browser-first-search-from-disk ()
  "The / key gathers late saved text after a metadata-only opening."
  (let* ((root (pilish-test--make-temp-directory "pi-gui-search"))
         (default-directory (file-name-as-directory root))
         (process-environment (copy-sequence process-environment))
         (pilish-gui-test--large-trace nil)
         browser)
    (setenv "PI_CODING_AGENT_DIR" root)
    (setenv "PI_CODING_AGENT_SESSION_DIR" nil)
    (let* ((dir (pilish-jsonl-session-dir-for-cwd root))
           (path (expand-file-name "session.jsonl" dir)))
      (make-directory dir t)
      (with-temp-file path
        (dolist (entry
                 (list (list :type "session" :version 3 :id "gui-search"
                             :cwd root :timestamp "2026-01-01T00:00:00Z")
                       '(:type "message" :id "first"
                         :message (:role "user" :content "Ordinary opening"))
                       '(:type "message" :id "late" :parentId "first"
                         :message (:role "assistant" :content "late-search-token"))))
          (insert (json-encode entry) "\n")))
      (unwind-protect
          (save-window-excursion
            (cl-letf (((symbol-function 'project-current) (lambda (&rest _) nil)))
              (pilish-session-browser)
              (setq browser (current-buffer))
              (should (pilish-test-wait-until
                       (lambda () (not pilish--session-browser-loading))))
              (should-not pilish--session-browser-error)
              (should (= (length pilish--session-browser-items) 1))
              (should-not (plist-member (car pilish--session-browser-items) :searchText))
              (should (string-match-p "Ordinary opening" (buffer-string)))
              (pilish-gui-test--large-command
               (vconcat (kbd "/") "late-search-token" (kbd "RET"))
               'pilish-session-browser-search)
              (should (pilish-test-wait-until
                       (lambda () (not pilish--session-browser-loading))))
              (should-not pilish--session-browser-error)
              (should pilish--session-browser-include-search-text)
              (should (string-match-p "late-search-token"
                                      (plist-get (car pilish--session-browser-items)
                                                 :searchText)))
              (should (string-match-p "Ordinary opening" (buffer-string)))
              (should-not (string-match-p "No matching sessions" (buffer-string)))
              (pilish-gui-test--large-command
               (vconcat (kbd "/ C-a C-k") "missing-search-token" (kbd "RET"))
               'pilish-session-browser-search)
              (should-not pilish--session-browser-loading)
              (should (string-match-p "No matching sessions" (buffer-string)))
              (pilish-gui-test--large-command
               (kbd "/ C-a C-k RET") 'pilish-session-browser-search)
              (pilish-gui-test--large-command (kbd "g") 'pilish-browse-refresh)
              (should (pilish-test-wait-until
                       (lambda () (not pilish--session-browser-loading))))
              (should-not pilish--session-browser-error)
              (should (plist-member (car pilish--session-browser-items) :searchText))
              (should (string-match-p "Ordinary opening" (buffer-string)))))
        (when (buffer-live-p browser) (kill-buffer browser))))))

(ert-deftest pilish-gui-test-session-browser-env-directory-without-chat ()
  (let* ((sandbox (pilish-test--make-temp-directory "pi-gui-env-"))
         (agent (expand-file-name "agent" sandbox))
         (custom (expand-file-name "custom-sessions" sandbox))
         (project-a (expand-file-name "project-a" sandbox))
         (project-b (expand-file-name "project-b" sandbox))
         (path-a (expand-file-name "a.jsonl" custom))
         (path-b (expand-file-name "b.jsonl" custom))
         (process-environment (copy-sequence process-environment))
         (pilish-session-browser-default-scope 'current)
         (pilish-session-browser-default-named-only nil)
         (pilish-gui-test--large-trace nil)
         browser)
    (unwind-protect
        (progn
          (make-directory project-a)
          (make-directory project-b)
          (setenv "PI_CODING_AGENT_DIR" agent)
          (setenv "PI_CODING_AGENT_SESSION_DIR" (concat custom "/"))
          (let ((decoy (expand-file-name
                        "decoy.jsonl"
                        (pilish-jsonl-session-dir-for-cwd project-a))))
            (dolist (fixture (list (list path-a project-a "Env project A")
                                   (list path-b project-b "Env project B")
                                   (list decoy project-a "Default tree decoy")))
              (pcase-let ((`(,path ,cwd ,title) fixture))
                (make-directory (file-name-directory path) t)
                (with-temp-file path
                  (insert (json-encode
                           (list :type "session" :version 3 :id title
                                 :cwd cwd :timestamp "2026-01-01T00:00:00Z"))
                          "\n"
                          (json-encode
                           (list :type "message" :id "first"
                                 :message (list :role "user" :content title)))
                          "\n")))))
          (save-window-excursion
            (with-temp-buffer
              (switch-to-buffer (current-buffer))
              (setq default-directory (file-name-as-directory project-a))
              (let ((project-find-functions nil))
                (cl-letf (((symbol-function 'make-process)
                           (lambda (&rest _) (ert-fail "Browser started a process"))))
                  (should-not (pilish--get-chat-buffer))
                  (execute-kbd-macro (kbd "M-x pilish-session-browser RET"))
                  (should (derived-mode-p 'pilish-session-browser-mode))
                  (push '("M-x pilish-session-browser RET") pilish-gui-test--large-trace)
                  (setq browser (current-buffer))
                  (dolist (scope '(current all))
                    (when (eq scope 'all)
                      (pilish-gui-test--large-command
                       (kbd "t") 'pilish-session-browser-toggle-scope))
                    (should (pilish-test-wait-until
                             (lambda () (not pilish--session-browser-loading))))
                    (should-not pilish--session-browser-error)
                    (should-not (pilish--get-chat-buffer))
                    (should-not (get-buffer-process browser))
                    (should (eq scope pilish--session-browser-scope))
                    (let ((paths (sort (mapcar (lambda (item) (plist-get item :path))
                                               pilish--session-browser-items)
                                       #'string<)))
                      (should (equal paths (if (eq scope 'current)
                                              (list path-a)
                                            (list path-a path-b))))
                      (should (string-match-p "Env project A" (buffer-string)))
                      (should (eq (and (string-match-p "Env project B" (buffer-string)) t)
                                  (eq scope 'all)))
                      (should-not (string-match-p "Default tree decoy" (buffer-string)))
                      (pilish-gui-test--large-evidence
                       (format "env-browser-%s" scope)
                       (list :scope scope :paths paths :directory custom
                             :chat (pilish--get-chat-buffer)
                             :process-start-guard 'make-process-rejected
                             :text (buffer-string)
                             :commands (reverse pilish-gui-test--large-trace))))))))))
      (when (buffer-live-p browser) (kill-buffer browser))
      (delete-directory sandbox t))))

(ert-deftest pilish-gui-test-large-browser-fold-and-copy ()
  "Both broad browsers preserve canonical folds, hidden data and live margin hits."
  (let ((pilish-gui-test--large-trace nil))
    (dolist (mode '(pilish-session-browser-mode pilish-tree-browser-mode))
      (let ((buffer (generate-new-buffer " *G1-large-browser*")))
        (unwind-protect
            (save-window-excursion
              (delete-other-windows)
              (switch-to-buffer buffer)
              (pilish-gui-test--large-browser mode)
              (should (= 2000 (length pilish--browse-fold-rows)))
              (let* ((state pilish--browse-fold-state)
                     (first (car pilish--browse-fold-rows))
                     (id (plist-get first :value))
                     (source (buffer-substring-no-properties (point-min) (point-max))))
                (goto-char (oref (plist-get first :section) start))
                (set-window-start nil (point-min) t)
                (redisplay t)
                (let* ((window (selected-window))
                       (pixel (pos-visible-in-window-p (point) window t))
                       (edge (window-pixel-edges window))
                       (inside (window-inside-pixel-edges window))
                       (y (+ (nth 1 edge) (cadr pixel) (/ (frame-char-height) 2)))
                       (hit (cl-loop for x from (car edge) below (car inside)
                                     for pos = (posn-at-x-y x y (window-frame window) t)
                                     when (and pos (eq (posn-area pos) 'left-margin) (posn-string pos))
                                     return pos)))
                  (should hit)
                  (pilish--disclosure-click (list 'mouse-1 hit))
                  (redisplay t)
                  (should (pilish--browse-folded-p id))
                  (pilish--disclosure-click (list 'mouse-1 hit))
                  (redisplay t)
                  (should (pilish--browse-folded-p id)))
                (pilish-gui-test--large-command (kbd "TAB") 'pilish-browse-toggle-fold)
                (should-not (pilish--browse-folded-p id))
                (dotimes (_ 4)
                  (goto-char (oref (plist-get (car pilish--browse-fold-rows) :section) start))
                  (pilish-gui-test--large-command (kbd "TAB") 'pilish-browse-toggle-fold)
                  (should (pilish--browse-folded-p id))
                  (pilish-gui-test--large-command (kbd "TAB") 'pilish-browse-toggle-fold)
                  (should-not (pilish--browse-folded-p id))
                  (goto-char (oref (plist-get (cadr pilish--browse-fold-rows) :section) start))
                  (pilish-gui-test--large-command (kbd "<backtab>") 'pilish-browse-fold-all)
                  (should (equal id (plist-get (pilish--browse-current-fold-row) :value)))
                  (should (= 100 (length pilish--browse-fold-overlays)))
                  (dolist (row pilish--browse-fold-rows)
                    (should (eq (and (invisible-p (oref (plist-get row :section) start)) t)
                                (not (plist-get row :foldable)))))
                  (let ((kill-ring nil) (kill-ring-yank-pointer nil))
                    (goto-char (point-min)) (push-mark (point-max) t t)
                    (pilish-gui-test--large-command (kbd "M-w") 'kill-ring-save)
                    (let ((copy (current-kill 0 t)))
                      (should (equal copy source))
                      (should (= 1900 (cl-count ?▾ copy)))
                      (should (= 100 (cl-count ?▸ copy)))
                      (should-not (text-property-not-all 0 (length copy) 'pilish-disclosure-hit nil copy))))
                  (pilish-gui-test--large-evidence (format "browser-%s-folded" mode)
                                                 (list :rows 2000 :overlays (length pilish--browse-fold-overlays)))
                  (pilish-gui-test--large-command (kbd "C-u <backtab>") 'pilish-browse-fold-all)
                  (should-not pilish--browse-fold-overlays)
                  (goto-char (point-min)) (set-window-start nil (point-min) t) (redisplay t)
                  (let ((start (window-start)))
                    (pilish-gui-test--large-command (kbd "C-v") 'scroll-up-command)
                    (should (> (window-start) start))
                    (let ((down (window-start)))
                      (pilish-gui-test--large-command (kbd "M-v") 'scroll-down-command)
                      (should (< (window-start) down)))))
                (let* ((expected-point (plist-get (pilish--browse-current-fold-row) :value))
                       (root (nth 1000 pilish--browse-fold-rows))
                       (root-id (plist-get root :value))
                       (command (if (eq mode 'pilish-tree-browser-mode)
                                    'pilish-tree-browser-search 'pilish-session-browser-search)))
                  (goto-char (oref (plist-get root :section) start))
                  (pilish-gui-test--large-command (kbd "TAB") 'pilish-browse-toggle-fold)
                  (should (gethash root-id state))
                  (goto-char (oref (plist-get (cl-find expected-point pilish--browse-fold-rows
                                                      :key (lambda (row) (plist-get row :value)) :test #'equal) :section) start))
                  (pilish-gui-test--large-command (vconcat (kbd "/") "-c" (kbd "RET")) command)
                  (should (= 1900 (length pilish--browse-fold-rows)))
                  (should (zerop (cl-count-if (lambda (row) (plist-get row :foldable)) pilish--browse-fold-rows)))
                  (should (gethash root-id state))
                  (pilish-gui-test--large-command (vconcat (kbd "/ C-a C-k RET")) command)
                  (should (gethash root-id state))
                  (should (= 1 (length pilish--browse-fold-overlays)))
                  (should (equal expected-point (plist-get (pilish--browse-current-fold-row) :value))))
                (should (eq state pilish--browse-fold-state))
                (should (equal source (buffer-substring-no-properties (point-min) (point-max))))
                (should (= 2000 (length pilish--browse-fold-rows)))
                (pilish-gui-test--large-evidence (format "browser-%s-unfolded" mode)
                                               (reverse pilish-gui-test--large-trace))))
          (when (buffer-live-p buffer) (kill-buffer buffer)))))))

(ert-deftest pilish-gui-test-large-snapshot-refresh ()
  "Strict large saved observers refresh independently of a fake-backed parent."
  (pilish-gui-test-with-fresh-session
    (:backend fake :fake-scenario "prompt-lifecycle")
    (pilish-test--with-snapshot-files
      (let* ((fixture (pilish-gui-test--large-fixture))
             (messages (plist-get fixture :messages))
             (parent (plist-get pilish-gui-test--session :chat-buffer))
             (input (plist-get pilish-gui-test--session :input-buffer))
             (process (plist-get pilish-gui-test--session :process))
             (width (frame-width)) (height (frame-height))
             (pilish-hot-tail-turn-count 3) (pilish-gui-test--large-trace nil)
             (coding-system-for-write 'utf-8-unix)
             records previous snapshot replacement notices)
        (dotimes (n (length messages))
          (let ((id (format "G1-record-%04d" n)))
            (push (list :type "message" :id id :parentId (or previous :null) :message (aref messages n)) records)
            (setq previous id)))
        (setq records (cons header (nreverse records)))
        (pilish-test--snapshot-write child records)
        (with-temp-buffer
          (insert-file-contents child)
          (forward-line 1)
          (should (eq :g1-null (plist-get (json-parse-string
                                          (buffer-substring-no-properties (line-beginning-position) (line-end-position))
                                          :object-type 'plist :null-object :g1-null) :parentId))))
        (should (equal messages (pilish-jsonl-snapshot-messages (pilish-jsonl-read-snapshot target))))
        (unwind-protect
            (progn
              (with-current-buffer input (insert "G1 independent unsent draft"))
              (let ((parent-text (with-current-buffer parent (buffer-string))))
                (setq snapshot (pilish-open-subagent-snapshot target))
                (delete-other-windows)
                (let* ((first (selected-window)) (second (split-window-below))
                       (ids (mapcar (lambda (s) (plist-get s :id)) (plist-get fixture :roots)))
                       (handles (pilish-gui-test--large-handles ids)))
                  (set-window-buffer second snapshot)
                  (set-window-margins first 3 2) (set-window-margins second 4 3)
                  (should (>= (string-bytes (buffer-string)) 409600))
                  (pilish-gui-test--large-retention handles nil)
                  (should (= 179 (length (pilish-gui-test--large-cold-ranges))))
                  (should (= 33 (length (pilish--tool-block-overlays-in-region (point-min) (point-max)))))
                  (pilish-gui-test--large-goto "G1-VALUE-02-FIRST")
                  (pilish-gui-test--large-command (kbd "TAB") 'pilish-toggle-tool-section)
                  (let ((folds (copy-tree (pilish--tool-block-folds (car (nth 2 handles))))))
                    (dolist (columns '(104 54))
                      (set-frame-size nil columns 55) (sit-for 0.1)
                      (select-window first)
                      (pilish-gui-test--large-goto "G1-PROSE-090-00")
                      (set-window-start first (line-beginning-position) t)
                      (set-window-point second (point-max))
                      (with-selected-window second (goto-char (point-max)) (recenter -1))
                      (redisplay t)
                      (let ((views (mapcar (lambda (w) (list (window-point w) (window-start w) (window-margins w)))
                                           (list first second))))
                        (setq notices nil)
                        (cl-letf (((symbol-function 'message)
                                   (lambda (fmt &rest args) (push (apply #'format fmt args) notices))))
                          (pilish-gui-test--large-command (kbd "g") 'pilish-snapshot-refresh))
                        (should (member "Saved conversation unchanged" notices))
                        (should (eq snapshot (window-buffer first)))
                        (should (eq snapshot (window-buffer second)))
                        (should (equal views (mapcar (lambda (w) (list (window-point w) (window-start w) (window-margins w)))
                                                     (list first second))))
                        (should (equal folds (pilish--tool-block-folds (car (nth 2 handles))))))
                      (pilish-gui-test--large-evidence (format "observer-%d-unchanged" columns)
                                                     (list :bytes (string-bytes (buffer-string)) :messages (length messages))))
                    (pilish-test--snapshot-write
                     child (append records (list (pilish-test--snapshot-message "G1-change" previous "G1-INDEPENDENT-REFRESH-MARKER"))))
                    (setq notices nil)
                    (cl-letf (((symbol-function 'message)
                               (lambda (fmt &rest args) (push (apply #'format fmt args) notices))))
                      (pilish-gui-test--large-command (kbd "g") 'pilish-snapshot-refresh))
                    (should (member "Saved conversation updated" notices))
                    (setq replacement (window-buffer first))
                    (should-not (eq snapshot replacement))
                    (should-not (buffer-live-p snapshot))
                    (should (eq replacement (window-buffer second)))
                    (should (equal (window-margins first) '(3 . 2)))
                    (should (equal (window-margins second) '(4 . 3)))
                    (with-selected-window first
                      (should (string-match-p "G1-PROSE-090-" (pilish-gui-test--window-current-line first)))
                      (should (string-match-p "G1-INDEPENDENT-REFRESH-MARKER" (buffer-string)))
                      (should-not (pilish--tool-block-folds (caar (pilish-gui-test--large-handles '("G1-hot-02")))))
                      (pilish-gui-test--large-retention (pilish-gui-test--large-handles ids) nil)
                      (should (= 180 (length (pilish-gui-test--large-cold-ranges))))
                      (should (= 32 (length (pilish--tool-block-overlays-in-region (point-min) (point-max)))))
                      (pilish-gui-test--large-evidence "observer-changed" (reverse pilish-gui-test--large-trace))
                      (let ((last-good (buffer-substring-no-properties (point-min) (point-max))))
                        (delete-file child)
                        (cl-letf (((symbol-function 'message) #'ignore))
                          (pilish-gui-test--large-command (kbd "g") 'pilish-snapshot-refresh t))
                        (should (eq replacement (window-buffer first)))
                        (should (eq replacement (window-buffer second)))
                        (should (equal last-good (buffer-substring-no-properties (point-min) (point-max))))
                        (should (string-match-p "Refresh failed:" (format-mode-line header-line-format)))
                        (pilish-gui-test--large-evidence "observer-failed" (reverse pilish-gui-test--large-trace))))
                    (should (pos-visible-in-window-p (with-current-buffer replacement (point-max)) second)))
                  (should (process-live-p process))
                  (should (eq (buffer-local-value 'pilish--process parent) process))
                  (should (equal parent-text (with-current-buffer parent (buffer-string))))
                  (should (equal "G1 independent unsent draft" (with-current-buffer input (buffer-string)))))))
          (set-frame-size nil width height)
          (dolist (buffer (list snapshot replacement))
            (when (buffer-live-p buffer) (kill-buffer buffer))))))))

(provide 'pilish-gui-tests)
;;; pilish-gui-tests.el ends here

;;; pilish-answer-test-common.el --- Shared answer test fixtures -*- lexical-binding: t; -*-

;;; Commentary:

;; Shared chat-buffer and turn-streaming fixtures used by both the batch
;; answer unit suite (`pilish-answer-test.el') and GUI answer tests
;; (`pilish-gui-tests.el') without loading unit `ert-deftest' definitions
;; into the GUI suite.

;;; Code:

(require 'pilish)
(require 'pilish-test-common)

(defmacro pilish-answer-test--with-chat (&rest body)
  "Run BODY in a chat buffer shown in the only window, `window'.
`pilish-jump-to-answer' is on."
  (declare (indent 0) (debug t))
  `(let ((buffer (generate-new-buffer "*pilish-answer-test*"))
         (pilish-jump-to-answer t))
     (save-window-excursion
       (unwind-protect
           (progn
             (delete-other-windows)
             (switch-to-buffer buffer)
             (pilish-chat-mode)
             (let ((window (selected-window)))
               (ignore window)
               ,@body))
         (kill-buffer buffer)))))

(defun pilish-answer-test--lines (prefix count)
  "Return COUNT lines of text, each starting with PREFIX."
  (mapconcat (lambda (n) (format "%s %d" prefix n))
             (number-sequence 1 count) "\n"))

(defun pilish-answer-test--message (text)
  "Stream one assistant message with TEXT."
  (let ((message `(:role "assistant"
                   :content [(:type "text" :text ,text)])))
    (pilish--handle-display-event `(:type "message_start" :message ,message))
    (pilish-test--send-assistant-message-update
     '(:type "text_start" :contentIndex 0))
    (pilish-test--send-assistant-message-update
     `(:type "text_delta" :contentIndex 0 :delta ,text))
    (pilish-test--send-assistant-message-update
     `(:type "text_end" :contentIndex 0 :content ,text))
    (pilish--handle-display-event `(:type "message_end" :message ,message))
    message))

(defun pilish-answer-test--turn (answer-lines)
  "Run a turn with a long first message and an answer of ANSWER-LINES lines.
Return the start of the answer's first line."
  (pilish--handle-display-event '(:type "agent_start"))
  (pilish-answer-test--message (pilish-answer-test--lines "Working" 60))
  (let ((answer (pilish-answer-test--message
                 (pilish-answer-test--lines "Answer" answer-lines))))
    (pilish--handle-display-event `(:type "agent_end" :messages [,answer])))
  (pilish--handle-display-event '(:type "agent_settled"))
  (save-excursion
    (goto-char (point-max))
    (re-search-backward "^Answer 1$")
    (point)))

(provide 'pilish-answer-test-common)
;;; pilish-answer-test-common.el ends here

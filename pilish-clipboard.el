;;; pilish-clipboard.el --- Read desktop clipboard images -*- lexical-binding: t; -*-

;; Copyright (C) 2026 Daniel Nouri

;; Author: Daniel Nouri <daniel.nouri@gmail.com>
;; Maintainer: Daniel Nouri <daniel.nouri@gmail.com>
;; URL: https://github.com/dnouri/pilish

;; SPDX-License-Identifier: GPL-3.0-or-later

;; This file is not part of GNU Emacs.

;; This program is free software: you can redistribute it and/or modify
;; it under the terms of the GNU General Public License as published by
;; the Free Software Foundation, either version 3 of the License, or
;; (at your option) any later version.
;;
;; This program is distributed in the hope that it will be useful,
;; but WITHOUT ANY WARRANTY; without even the implied warranty of
;; MERCHANTABILITY or FITNESS FOR A PARTICULAR PURPOSE.  See the
;; GNU General Public License for more details.
;;
;; You should have received a copy of the GNU General Public License
;; along with this program.  If not, see <https://www.gnu.org/licenses/>.

;;; Commentary:

;; `pilish--clipboard-image-read' checks desktop formats without calling
;; `gui-selection-value'.  That function records clipboard text as already
;; seen and would change the user's next ordinary yank.  No image data
;; passes through a file or the kill ring.

;;; Code:

(require 'cl-lib)
(require 'json)
(require 'select)

(defvar x-selection-timeout)
(defvar pgtk-selection-timeout)

(defconst pilish--clipboard-native-timeout 5000
  "Maximum milliseconds to wait for a native selection reply.")

(defconst pilish--clipboard-timeout 5
  "Maximum seconds to wait for a clipboard helper.")

(defconst pilish--clipboard-target-limit (* 64 1024)
  "Maximum bytes in a helper's list of clipboard formats.")

(defun pilish--clipboard-run (command limit)
  "Run local COMMAND and return at most LIMIT bytes of binary stdout."
  (with-temp-buffer
    (set-buffer-multibyte nil)
    (let ((default-directory data-directory)
          (deadline (+ (float-time) pilish--clipboard-timeout))
          (program (file-name-nondirectory (car command)))
          process stderr overflow)
      (unwind-protect
          (progn
            (setq stderr (make-pipe-process
                          :name "pilish-clipboard-stderr" :buffer nil :noquery t
                          :coding 'no-conversion :filter #'ignore :sentinel #'ignore)
                  process (make-process
                           :name "pilish-clipboard" :command command
                           :buffer (current-buffer) :connection-type 'pipe
                           :coding 'no-conversion :noquery t :stderr stderr
                           :sentinel #'ignore
                           :filter (lambda (proc chunk)
                                     (with-current-buffer (process-buffer proc)
                                       (if (> (+ (buffer-size) (length chunk)) limit)
                                           (setq overflow t)
                                         (insert chunk))))))
            (while (and (not overflow)
                        (or (accept-process-output process 0.05)
                            (process-live-p process)))
              (when (> (float-time) deadline)
                (user-error "Clipboard helper %s timed out" program)))
            (when overflow
              (user-error "Clipboard data exceeds the %d byte limit" limit))
            (unless (and (eq (process-status process) 'exit)
                         (zerop (process-exit-status process)))
              (user-error "Cannot read clipboard with %s" program))
            (buffer-string))
        (when process (delete-process process))
        (when stderr (delete-process stderr))))))

(defmacro pilish--clipboard-with-native-timeouts (&rest body)
  "Run BODY with bounded native selection waits and dynamic restoration."
  (declare (indent 0) (debug t))
  `(let ((x-selection-timeout pilish--clipboard-native-timeout)
         (pgtk-selection-timeout pilish--clipboard-native-timeout))
     ,@body))

(defun pilish--clipboard-text-p (target)
  "Return non-nil if TARGET advertises plain text, not markup or a URI."
  (let ((name (downcase target)))
    (or (member name '("utf8_string" "string" "text" "compound_text"
                       "unicodetext" "oemtext" "system.string"
                       "nsstringpboardtype" "next plain ascii pasteboard type"
                       "public.plain-text" "public.utf8-plain-text"
                       "public.utf16-plain-text" "public.utf16-external-plain-text"))
        (string-match-p (rx string-start "text/plain" (or ";" string-end)) name))))

(defun pilish--clipboard-offer (targets formats &optional bitmaps)
  "Choose (MIME . TARGET) from TARGETS in FORMATS order.
Prefer encoded images over native BITMAPS that need conversion to PNG."
  (unless (seq-some #'pilish--clipboard-text-p targets)
    (or (cl-loop for aliases in formats
                 thereis (cl-loop for alias in aliases
                                  for target = (car (member-ignore-case alias targets))
                                  when target return (cons (car aliases) target)))
        (when-let* ((bitmap (seq-find (lambda (name) (member name bitmaps)) targets)))
          (cons "image/png" bitmap))
        (when-let* ((other (seq-find
                            (lambda (name)
                              (or (string-prefix-p "image/" name t)
                                  (member name '("TIFF" "PIXMAP" "BITMAP"
                                                 "EnhancedMetafile" "MetaFilePict"))))
                            targets)))
          (user-error "Unsupported clipboard image format: %s" other)))))

(defun pilish--clipboard-selection (type)
  "Request only TYPE, without decoding binary data as clipboard text."
  (let ((selection-coding-system nil)
        (next-selection-coding-system nil))
    (pilish--clipboard-with-native-timeouts
      (gui-get-selection 'CLIPBOARD type))))

(defun pilish--clipboard-selection-owner-p ()
  "Return whether CLIPBOARD has an owner, with a bounded native wait."
  (pilish--clipboard-with-native-timeouts
    (gui-backend-selection-exists-p 'CLIPBOARD)))

(defun pilish--clipboard-linux-helper (target limit)
  "Read TARGET with the display's helper, or list targets when nil.
Reject output larger than LIMIT bytes."
  ;; The selected frame can be on a different display from the daemon.
  (let* ((display (frame-parameter nil 'display))
         (wayland (and (eq window-system 'pgtk)
                       (not (equal (getenv "GDK_BACKEND") "x11"))
                       (if display (not (string-search ":" display))
                         (or (getenv "WAYLAND_DISPLAY")
                             (equal (getenv "GDK_BACKEND") "wayland")))))
         (process-environment (copy-sequence process-environment)))
    (when display (setenv (if wayland "WAYLAND_DISPLAY" "DISPLAY") display))
    (pilish--clipboard-run
     (if wayland
         (if target (list "wl-paste" "--type" target "--no-newline")
           '("wl-paste" "--list-types"))
       (list "xclip" "-selection" "clipboard" "-t" (or target "TARGETS") "-o"))
     limit)))

(defun pilish--clipboard-linux-targets (&optional helper)
  "Read target names natively or via HELPER.
Return `helper' on failed native inspection or owner-present empty metadata,
not on a clipboard confirmed empty by the absence of an owner."
  (if helper
      (split-string (pilish--clipboard-linux-helper nil pilish--clipboard-target-limit)
                    "[\r\n]+" t)
    (condition-case nil
        (let ((targets (pilish--clipboard-selection 'TARGETS)))
          (cond
           ((consp targets)
            (mapcar (lambda (name) (if (stringp name) name (symbol-name name))) targets))
           ((and (vectorp targets) (> (length targets) 0))
            (mapcar (lambda (name) (if (stringp name) name (symbol-name name))) targets))
           ((and targets (not (vectorp targets))) 'helper)
           ;; PGTK can return an empty vector when conversion failed despite
           ;; an owner still being present.  Only no owner confirms empty.
           ((pilish--clipboard-selection-owner-p) 'helper)))
      (error 'helper))))

(defun pilish--clipboard-timestamp (helper)
  "Read an advertised clipboard timestamp natively or via HELPER."
  (if helper (pilish--clipboard-linux-helper "TIMESTAMP" 64)
    (pilish--clipboard-selection 'TIMESTAMP)))

(defun pilish--clipboard-linux-image (formats limit guard)
  "Read a native image matching FORMATS and LIMIT, checking GUARD first."
  (let* ((native (pilish--clipboard-linux-targets))
         (helper (eq native 'helper))
         (targets (if helper (pilish--clipboard-linux-targets t) native))
         (offer (pilish--clipboard-offer targets formats)))
    (when offer
      (funcall guard)
      (let* ((target (cdr offer))
             (timestamp-advertised (member "TIMESTAMP" targets))
             (timestamp (and timestamp-advertised
                             (or (pilish--clipboard-timestamp helper)
                                 (user-error "Cannot read clipboard image timestamp"))))
             (data (unless helper
                     (ignore-errors (pilish--clipboard-selection (intern target)))))
             (bytes (if (and (stringp data) (not (multibyte-string-p data)))
                        data
                      (pilish--clipboard-linux-helper target limit))))
        (unless (and (equal targets (pilish--clipboard-linux-targets helper))
                     ;; Owners that never advertise TIMESTAMP provide no
                     ;; portable token with which to detect a replacement.
                     (or (not timestamp-advertised)
                         (equal timestamp (pilish--clipboard-timestamp helper))))
          (user-error "Clipboard changed while reading the image"))
        (cons (car offer) bytes)))))

(defconst pilish--clipboard-appkit
  "ObjC.import('AppKit');
function run() {
  const env = $.NSProcessInfo.processInfo.environment;
  const request = JSON.parse(ObjC.unwrap(env.objectForKey('PILISH_CLIPBOARD_REQUEST')));
  const board = $.NSPasteboard.generalPasteboard;
  const version = board.changeCount;
  if (!request.type) {
    const types = ObjC.deepUnwrap(board.types) || [];
    const images = ObjC.deepUnwrap($.NSImage.imageTypes) || [];
    if (types.some(t => images.indexOf(t) >= 0)) types.push('image/unknown');
    return JSON.stringify([version].concat(types));
  }
  if (version !== request.version) throw Error('Clipboard changed');
  let data = board.dataForType(request.type);
  if (request.bitmap) {
    const rep = $.NSBitmapImageRep.imageRepWithData(data);
    data = rep.representationUsingTypeProperties($.NSBitmapImageFileTypePNG, $({}));
  }
  if (board.changeCount !== version || !data.length) throw Error('Cannot read image');
  $.NSFileHandle.fileHandleWithStandardOutput.writeData(data);
}"
  "List AppKit pasteboard types or write one image, converting TIFF in memory.")

(defconst pilish--clipboard-windows
  "$ErrorActionPreference = 'Stop'
Add-Type -AssemblyName System.Windows.Forms,System.Drawing
Add-Type -Namespace Pilish -Name Clipboard -MemberDefinition '
  [DllImport(\"user32.dll\")] public static extern uint GetClipboardSequenceNumber();'
$request = ConvertFrom-Json -InputObject $env:PILISH_CLIPBOARD_REQUEST
$version = [Pilish.Clipboard]::GetClipboardSequenceNumber()
$source = [Windows.Forms.Clipboard]::GetDataObject()
$out = [Console]::OpenStandardOutput()
if (!$request.type) {
  $types = @($version)
  if ($source) { $types += $source.GetFormats($false) }
  $json = ConvertTo-Json -InputObject $types -Compress
  $bytes = [Text.Encoding]::UTF8.GetBytes($json)
  $out.Write($bytes, 0, $bytes.Length)
  exit 0
}
if ($version -ne $request.version) { throw 'Clipboard changed' }
if ($request.bitmap) {
  $image = [Windows.Forms.Clipboard]::GetImage()
  $data = New-Object IO.MemoryStream
  $image.Save($data, [Drawing.Imaging.ImageFormat]::Png)
  $image.Dispose()
} else {
  $data = $source.GetData($request.type, $false)
}
if ($data -is [IO.Stream]) {
  $data.Position = 0
  $data.CopyTo($out)
  $data.Dispose()
} elseif ($data -is [byte[]]) {
  $out.Write($data, 0, $data.Length)
} else { throw 'Cannot read image' }
if ([Pilish.Clipboard]::GetClipboardSequenceNumber() -ne $version) {
  throw 'Clipboard changed'
}"
  "List native clipboard types or write an encoded image or bitmap as bytes.")

(defun pilish--clipboard-desktop-run (command limit &optional request)
  "Run desktop COMMAND with output LIMIT and optional image REQUEST.
Pass data outside the fixed script so clipboard names never become code."
  (let ((process-environment (copy-sequence process-environment)))
    (setenv "PILISH_CLIPBOARD_REQUEST" (if request (json-serialize request) "{}"))
    (pilish--clipboard-run command limit)))

(defun pilish--clipboard-desktop-image (formats limit guard)
  "Read a macOS or Windows image matching FORMATS and LIMIT after GUARD."
  (let* ((windows (eq window-system 'w32))
         (command
          (if windows
              (list "powershell.exe" "-NoProfile" "-NonInteractive" "-STA"
                    "-EncodedCommand" (base64-encode-string
                                       (encode-coding-string pilish--clipboard-windows
                                                             'utf-16le) t))
            (list "/usr/bin/osascript" "-l" "JavaScript" "-e" pilish--clipboard-appkit)))
         (bitmaps (if windows
                      '("Bitmap" "DeviceIndependentBitmap" "Format17" "System.Drawing.Bitmap")
                    '("public.tiff" "NSTIFFPboardType" "NeXT TIFF v4.0 pasteboard type")))
         (reply (json-parse-string
                 (pilish--clipboard-desktop-run command pilish--clipboard-target-limit)
                 :array-type 'list)))
    (unless (and (consp reply) (natnump (car reply)) (seq-every-p #'stringp (cdr reply)))
      (user-error "Cannot inspect desktop clipboard formats"))
    (when-let* ((offer (pilish--clipboard-offer (cdr reply) formats bitmaps)))
      (funcall guard)
      (cons (car offer)
            (pilish--clipboard-desktop-run
             command limit (list :version (car reply) :type (cdr offer)
                                 :bitmap (if (member (cdr offer) bitmaps) t :false)))))))

(defun pilish--clipboard-image-read (formats limit guard)
  "Return (MIME . BYTES) for an image or nil to run the ordinary text command.
FORMATS lists (MIME . ALIASES) in preference order.  Call GUARD after
selecting an image, before fetching its bytes.  Bound helper output to
LIMIT bytes.  Failed inspection or retrieval signals `user-error'."
  (condition-case err
      (pcase window-system
        ((or 'x 'pgtk) (pilish--clipboard-linux-image formats limit guard))
        ((or 'ns 'mac 'w32) (pilish--clipboard-desktop-image formats limit guard)))
    (user-error (signal (car err) (cdr err)))
    (error (user-error "Cannot read clipboard: %s" (error-message-string err)))))

(provide 'pilish-clipboard)
;;; pilish-clipboard.el ends here

;;; hazkey.el --- Native Emacs client for hazkey-community-server -*- lexical-binding: t -*-

;; This file is part of Hazkey Community
;; (https://github.com/presire/hazkey-community).

;; The faces, and the code under "Display" below, which draws the preedit
;; and the candidate box, are derived from mozc.el
;; (https://github.com/google/mozc), which is distributed under the
;; following terms:
;;
;; Copyright 2010-2021, Google Inc. All rights reserved.
;;
;; Redistribution and use in source and binary forms, with or without
;; modification, are permitted provided that the following conditions are
;; met:
;;
;;     * Redistributions of source code must retain the above copyright
;; notice, this list of conditions and the following disclaimer.
;;     * Redistributions in binary form must reproduce the above
;; copyright notice, this list of conditions and the following disclaimer
;; in the documentation and/or other materials provided with the
;; distribution.
;;     * Neither the name of Google Inc. nor the names of its
;; contributors may be used to endorse or promote products derived from
;; this software without specific prior written permission.
;;
;; THIS SOFTWARE IS PROVIDED BY THE COPYRIGHT HOLDERS AND CONTRIBUTORS
;; "AS IS" AND ANY EXPRESS OR IMPLIED WARRANTIES, INCLUDING, BUT NOT
;; LIMITED TO, THE IMPLIED WARRANTIES OF MERCHANTABILITY AND FITNESS FOR
;; A PARTICULAR PURPOSE ARE DISCLAIMED. IN NO EVENT SHALL THE COPYRIGHT
;; OWNER OR CONTRIBUTORS BE LIABLE FOR ANY DIRECT, INDIRECT, INCIDENTAL,
;; SPECIAL, EXEMPLARY, OR CONSEQUENTIAL DAMAGES (INCLUDING, BUT NOT
;; LIMITED TO, PROCUREMENT OF SUBSTITUTE GOODS OR SERVICES; LOSS OF USE,
;; DATA, OR PROFITS; OR BUSINESS INTERRUPTION) HOWEVER CAUSED AND ON ANY
;; THEORY OF LIABILITY, WHETHER IN CONTRACT, STRICT LIABILITY, OR TORT
;; (INCLUDING NEGLIGENCE OR OTHERWISE) ARISING IN ANY WAY OUT OF THE USE
;; OF THIS SOFTWARE, EVEN IF ADVISED OF THE POSSIBILITY OF SUCH DAMAGE.

;;; Commentary:

;; A minor mode that talks directly to hazkey-community-server over its
;; native Unix-domain-socket protocol, the way mozc.el talks to
;; mozc_server, instead of going through fcitx5 or IBus.
;;
;; The server keeps a separate composing session per connection, so Emacs
;; shares the one per-user server with the other frontends: the
;; dictionary/Zenzai model is loaded once, and the learning data has a
;; single writer.  If no server is running yet, one is started; it is left
;; running when Emacs exits, since other frontends may be using it.
;;
;; Requires Emacs 29.1 or later.
;;
;; Usage (if this file wasn't installed by a package, first add its
;; directory to `load-path'):
;;
;;   (require 'hazkey)
;;
;;   (setq default-input-method "japanese-hazkey")
;;
;; then toggle with C-\, or bind separate on/off keys the way fcitx5-mozc
;; users have them:
;;
;;   (global-set-key [hiragana] #'hazkey-on)
;;   (global-set-key [hiragana-katakana] #'hazkey-on)
;;   (global-set-key [muhenkan] #'hazkey-off)
;;
;; See README.md in this directory for the keys and settings (in Japanese).

;;; Code:

(require 'subr-x)
(require 'pcase)
(require 'cl-lib)

(defgroup hazkey nil
  "Native Emacs client for hazkey-community-server."
  :group 'leim)

(defcustom hazkey-server-executable "hazkey-community-server"
  "Name or path of the server executable to start if none is running."
  :type 'string
  :group 'hazkey)

(defcustom hazkey-candidates-per-page 3
  "How many candidates to show at once in the inline candidate list."
  :type 'integer
  :group 'hazkey)

(defcustom hazkey-live-conversion t
  "Non-nil means show the conversion result in the preedit while typing.
When it appears (always, or from some number of characters on) follows
the live conversion setting in Hazkey Community's settings window, and if
that is off, it never does. Set this to nil to turn it off in Emacs only."
  :type 'boolean
  :group 'hazkey)

(defgroup hazkey-faces nil
  "Faces for hazkey-mode."
  :group 'hazkey)

(defface hazkey-preedit-face
  '((t :underline t))
  "Face for the (non-cursor) part of the preedit."
  :group 'hazkey-faces)

(defface hazkey-preedit-selected-face
  '((((class color) (background dark)) (:foreground "white" :background "brown"))
    (((class color) (background light)) (:foreground "white" :background "brown"))
    (t (:inverse-video t)))
  "Face for the part of the preedit that the focused candidate converts."
  :group 'hazkey-faces)

(defface hazkey-cand-overlay-focused-face
  '((((class color) (background dark)) (:foreground "#191970" :background "#ffa500"))
    (((class color) (background light)) (:foreground "#0f0f0f" :background "#ffa500"))
    (t (:inverse-video t)))
  "Face for the focused candidate in the overlay candidate window."
  :group 'hazkey-faces)

(defface hazkey-cand-overlay-odd-face
  '((((class color) (background dark)) (:foreground "#fffacd" :background "#27408b"))
    (((class color) (background light)) (:foreground "#0f0f0f" :background "#bfefff"))
    (t (:underline t)))
  "Face for candidates on odd rows in the overlay candidate window."
  :group 'hazkey-faces)

(defface hazkey-cand-overlay-even-face
  '((((class color) (background dark)) (:foreground "#fffacd" :background "#27408b"))
    (((class color) (background light)) (:foreground "#0f0f0f" :background "#bfefff"))
    (t (:underline t)))
  "Face for candidates on even rows in the overlay candidate window."
  :group 'hazkey-faces)

(defface hazkey-cand-overlay-footer-face
  '((((class color) (background dark)) (:foreground "#fffacd" :background "#4169e1"))
    (((class color) (background light)) (:foreground "#0f0f0f" :background "#b0e2ff"))
    (t (:inverse-video t)))
  "Face for the footer line (\"N/total\") of the overlay candidate window."
  :group 'hazkey-faces)

;;; Wire protocol: 4-byte big-endian length prefix + raw protobuf bytes,
;;; one request/response pair per round trip, over a Unix domain socket.
;;; See protocol/base.proto and protocol/commands.proto in the hazkey
;;; repo for the message/field-number catalog this mirrors.

(defun hazkey--pb-encode-varint (n)
  "Encode non-negative integer N as a protobuf varint, as a unibyte string."
  (let ((bytes nil))
    (while (>= n 128)
      (push (logior (logand n #x7f) #x80) bytes)
      (setq n (ash n -7)))
    (push n bytes)
    (apply #'unibyte-string (nreverse bytes))))

(defun hazkey--pb-encode-int32 (n)
  "Encode possibly-negative int32 N using protobuf's plain `int32' rule:
sign-extend to 64 bits, then varint-encode as unsigned."
  (hazkey--pb-encode-varint (if (< n 0) (+ n (ash 1 64)) n)))

(defun hazkey--pb-tag (field-number wire-type)
  (hazkey--pb-encode-varint (logior (ash field-number 3) wire-type)))

(defun hazkey--pb-varint-field (field-number n)
  (concat (hazkey--pb-tag field-number 0) (hazkey--pb-encode-varint n)))

(defun hazkey--pb-int32-field (field-number n)
  (concat (hazkey--pb-tag field-number 0) (hazkey--pb-encode-int32 n)))

(defun hazkey--pb-bool-field (field-number b)
  (hazkey--pb-varint-field field-number (if b 1 0)))

(defun hazkey--pb-string-field (field-number s)
  (let ((bytes (encode-coding-string s 'utf-8)))
    (concat (hazkey--pb-tag field-number 2)
            (hazkey--pb-encode-varint (length bytes))
            bytes)))

(defun hazkey--pb-embedded-field (field-number inner-bytes)
  "Wrap already-encoded submessage INNER-BYTES as embedded FIELD-NUMBER.
Used both for real submessages and for the empty request messages
(NewComposingText, DeleteLeft, ...), which serialize as a zero-length
embedded message."
  (concat (hazkey--pb-tag field-number 2)
          (hazkey--pb-encode-varint (length inner-bytes))
          inner-bytes))

(defun hazkey--pb-decode-varint (bytes pos)
  "Decode a varint from unibyte string BYTES at POS. Return (VALUE . NEW-POS)."
  (let ((result 0) (shift 0) (p pos) byte)
    (catch 'done
      (while t
        (setq byte (aref bytes p))
        (setq result (logior result (ash (logand byte #x7f) shift)))
        (setq p (1+ p))
        (setq shift (+ shift 7))
        (when (= (logand byte #x80) 0)
          (throw 'done (cons result p)))))))

(defun hazkey--pb-parse (bytes)
  "Parse unibyte string BYTES into an alist of (FIELD-NUMBER . VALUES).
Each value is an integer for a varint (wire type 0) field, or a unibyte
substring for a length-delimited (wire type 2) field. Order within a
field's VALUES list matches encounter order, for repeated fields."
  (let ((pos 0) (len (length bytes)) (fields nil))
    (while (< pos len)
      (pcase-let ((`(,tag . ,p1) (hazkey--pb-decode-varint bytes pos)))
        (let ((field-number (ash tag -3))
              (wire-type (logand tag 7)))
          (pcase wire-type
            (0 (pcase-let ((`(,val . ,p2) (hazkey--pb-decode-varint bytes p1)))
                 (push val (alist-get field-number fields))
                 (setq pos p2)))
            (2 (pcase-let ((`(,vlen . ,p2) (hazkey--pb-decode-varint bytes p1)))
                 (push (substring bytes p2 (+ p2 vlen)) (alist-get field-number fields))
                 (setq pos (+ p2 vlen))))
            (_ (error "hazkey: unsupported protobuf wire type %d" wire-type))))))
    (dolist (entry fields) (setcdr entry (nreverse (cdr entry))))
    fields))

(defun hazkey--pb-get-int (fields field-number)
  (car (alist-get field-number fields)))

(defun hazkey--pb-get-int32 (fields field-number)
  "Like `hazkey--pb-get-int', but signed, and 0 if the field is absent
(proto3 doesn't send fields that have their default value)."
  (let ((n (or (hazkey--pb-get-int fields field-number) 0)))
    (if (>= n (ash 1 63)) (- n (ash 1 64)) n)))

(defun hazkey--pb-get-string (fields field-number)
  (let ((v (car (alist-get field-number fields))))
    (when v (decode-coding-string v 'utf-8))))

(defun hazkey--parse-candidates-result (bytes)
  "Parse a CandidatesResult from BYTES into a plist.
Its page_size isn't used, so that isn't surfaced here."
  (let ((fields (hazkey--pb-parse bytes)))
    (list :candidates
          (mapcar (lambda (cb)
                    (let ((cfields (hazkey--pb-parse cb)))
                      (list :text (hazkey--pb-get-string cfields 1)
                            :sub-hiragana (hazkey--pb-get-string cfields 2))))
                  (alist-get 1 fields))
          :live-text (hazkey--pb-get-string fields 2)
          :live-index (hazkey--pb-get-int32 fields 3))))

(defun hazkey--parse-response (bytes)
  "Parse a ResponseEnvelope from BYTES into a plist."
  (let* ((fields (hazkey--pb-parse bytes))
         (clause-bytes (car (alist-get 7 fields)))
         (candidates-bytes
          (if clause-bytes
              (car (alist-get 1 (hazkey--pb-parse clause-bytes)))
            (car (alist-get 4 fields))))
         (cursor-bytes (car (alist-get 5 fields)))
         (commit-bytes (car (alist-get 10 fields))))
    (append
     (list :status (hazkey--pb-get-int fields 1)
           :error-message (hazkey--pb-get-string fields 2)
           :text (hazkey--pb-get-string fields 3)
           :config (car (alist-get 100 fields))
           :config-revision (or (hazkey--pb-get-int fields 103) 0)
           :full-commit (and commit-bytes
                             (eq (hazkey--pb-get-int (hazkey--pb-parse commit-bytes) 1) 1)))
     (when cursor-bytes
       (let ((parts (hazkey--pb-parse cursor-bytes)))
         (list :before-cursor (or (hazkey--pb-get-string parts 1) "")
               :after-cursor (concat (hazkey--pb-get-string parts 2)
                                     (hazkey--pb-get-string parts 3)))))
     (when candidates-bytes
       (hazkey--parse-candidates-result candidates-bytes)))))

(defconst hazkey--status-success 1)

;;; Request builders. Field numbers below must match protocol/base.proto's
;;; RequestEnvelope oneof exactly, since the wire format carries no names.

(defun hazkey--build-new-composing-text ()
  (hazkey--pb-embedded-field 1 ""))

(defun hazkey--build-set-context (text cursor)
  "Tell the server that TEXT surrounds the composing text.
CURSOR is the number of characters of TEXT that precede it."
  (hazkey--pb-embedded-field
   2 (concat (hazkey--pb-string-field 1 text)
             (hazkey--pb-int32-field 2 cursor))))

(defun hazkey--build-input-char (text bypass-keymap)
  "Request input of the character TEXT.
Non-nil BYPASS-KEYMAP means to take it as it is, without applying the
input style's replacements such as full-width digits."
  (hazkey--pb-embedded-field
   3 (concat (hazkey--pb-string-field 1 text)
             (when bypass-keymap (hazkey--pb-bool-field 2 t)))))

(defun hazkey--build-move-cursor (offset)
  (hazkey--pb-embedded-field 5 (hazkey--pb-int32-field 1 offset)))

(defun hazkey--build-get-config ()
  (hazkey--pb-embedded-field 100 ""))

(defconst hazkey--commit-candidate 1)
(defconst hazkey--commit-live 2)
(defconst hazkey--commit-raw 3)

(defun hazkey--build-commit (kind index text)
  "Request CommitComposition of TEXT, the surface of candidate INDEX.
KIND is one of the `hazkey--commit-*' constants; INDEX is -1 for
`hazkey--commit-raw', which uses no candidate."
  (hazkey--pb-embedded-field
   18 (concat (hazkey--pb-varint-field 1 kind)
              (hazkey--pb-int32-field 2 index)
              (hazkey--pb-string-field 3 text))))

(defun hazkey--build-adjust-clause-boundary (offset)
  (hazkey--pb-embedded-field 14 (hazkey--pb-int32-field 1 offset)))

(defun hazkey--build-delete-left ()
  (hazkey--pb-embedded-field 7 ""))

(defun hazkey--build-delete-right ()
  (hazkey--pb-embedded-field 8 ""))

(defun hazkey--build-get-hiragana-with-cursor ()
  (hazkey--pb-embedded-field 10 ""))

(defun hazkey--build-undo-last-commit (text live)
  "Request to go back to before TEXT was committed.
LIVE means that it was shown by live conversion, and should be again."
  (hazkey--pb-embedded-field
   19 (concat (hazkey--pb-string-field 1 text)
              (hazkey--pb-bool-field 2 live))))

;; GetComposingString's CharType.
(defconst hazkey--hiragana 0)
(defconst hazkey--katakana-full 1)
(defconst hazkey--katakana-half 2)
(defconst hazkey--alphabet-full 3)
(defconst hazkey--alphabet-half 4)

(defun hazkey--build-get-composing-string (char-type current-preedit)
  "Request the composing text as CHAR-TYPE, one of the constants above.
For the alphabet types, the server cycles through lower case, upper case
and capitalized based on CURRENT-PREEDIT."
  (hazkey--pb-embedded-field
   9 (concat (hazkey--pb-varint-field 1 char-type)
             (hazkey--pb-string-field 2 current-preedit))))

(defun hazkey--build-get-candidates (is-suggest)
  (hazkey--pb-embedded-field 11 (hazkey--pb-bool-field 1 is-suggest)))

;;; Transport

(defvar hazkey--process nil
  "Network process connected to hazkey-community-server.")
(defconst hazkey--server-start-timeout 30.0
  "Seconds to wait for a server we started to listen, and to warm up.")
(defvar hazkey--recv-buffer ""
  "Unibyte bytes received from `hazkey--process' but not yet consumed.")

(defvar hazkey--config-revision nil
  "Revision of the settings in use, as of the server's last response.")
(defvar hazkey--keypad-mode nil
  "Cached result of `hazkey--keypad-mode', as (REVISION . MODE).")

(defun hazkey--private-directory-p (dir &optional follow)
  "Return non-nil if DIR is a directory only the current user can access.
A symlink is rejected unless FOLLOW is non-nil."
  (let ((attrs (file-attributes (if follow (file-truename dir) dir) 'integer)))
    (and attrs
         (eq (file-attribute-type attrs) t)
         (= (file-attribute-user-id attrs) (user-uid))
         (string-suffix-p "------" (file-attribute-modes attrs)))))

(defun hazkey--socket-path ()
  "Path of hazkey-community-server's socket.
Mirrors the server's own ServerRuntimeDirectory: XDG_RUNTIME_DIR is used
only if it is absolute and private to the user."
  (let* ((xdg (getenv "XDG_RUNTIME_DIR"))
         (dir (if (and xdg (string-prefix-p "/" xdg)
                       (hazkey--private-directory-p xdg t))
                  xdg
                (format "/tmp/hazkey-community-runtime-%d" (user-uid)))))
    ;; The fallback lives in world-writable /tmp, so never send keystrokes
    ;; to a socket in a directory somebody else could have created.
    (when (and (not (equal dir xdg))
               (file-attributes dir)
               (not (hazkey--private-directory-p dir)))
      (error "hazkey: untrusted runtime directory: %s" dir))
    (expand-file-name
     (format "hazkey-community-server.%d.sock" (user-uid)) dir)))

(defun hazkey--process-filter (_proc chunk)
  (setq hazkey--recv-buffer (concat hazkey--recv-buffer chunk)))

(defun hazkey--try-connect ()
  "Try to connect to the hazkey-community-server socket.
Return non-nil and set `hazkey--process' on success."
  (when (and hazkey--process (process-live-p hazkey--process))
    (delete-process hazkey--process))
  (setq hazkey--process nil
        hazkey--recv-buffer ""
        hazkey--keypad-mode nil)
  (condition-case nil
      (progn
        (setq hazkey--process
              (make-network-process
               :name "hazkey"
               :family 'local
               :service (hazkey--socket-path)
               :coding 'binary
               :filter #'hazkey--process-filter
               ;; Don't ask "Active processes exist; kill them and exit
               ;; anyway?" on quit: the server ends our session by itself
               ;; when the connection drops.
               :noquery t))
        t)
    (file-error nil)))

(defun hazkey--ensure-server ()
  "Make sure `hazkey--process' is connected, starting the server first if
nothing is listening yet.

Does nothing if already connected: `hazkey--try-connect' always tears
down and replaces any existing connection, so this must stay idempotent
across repeated calls (once per request) or every request would reset
the link and race the previous one's response."
  (unless (or (and hazkey--process (process-live-p hazkey--process))
              (hazkey--try-connect))
    ;; Destination 0 detaches the server from Emacs: it is shared with the
    ;; other frontends, so it must outlive this Emacs.  If another frontend
    ;; starts one at the same moment, the server's own lock picks a winner.
    (let ((default-directory "~/"))
      (call-process hazkey-server-executable nil 0))
    (let ((deadline (+ (float-time) hazkey--server-start-timeout)))
      (while (and (not (hazkey--try-connect)) (< (float-time) deadline))
        (sleep-for 0.1)))
    (unless (and hazkey--process (process-live-p hazkey--process))
      (error "hazkey: failed to connect to %s after starting it"
             hazkey-server-executable))
    ;; The server accepts connections before it has warmed up the neural
    ;; model, so wait that out here instead of on the first keystroke.
    (hazkey--transact (hazkey--build-new-composing-text)
                      hazkey--server-start-timeout)))

(defun hazkey--encode-uint32-be (n)
  (unibyte-string (logand (ash n -24) #xff) (logand (ash n -16) #xff)
                   (logand (ash n -8) #xff) (logand n #xff)))

(defun hazkey--decode-uint32-be (s)
  (logior (ash (aref s 0) 24) (ash (aref s 1) 16) (ash (aref s 2) 8) (aref s 3)))

(defun hazkey--wait-for-output ()
  (unless (or (accept-process-output hazkey--process 0.1)
              (process-live-p hazkey--process))
    (error "hazkey: connection closed by the server")))

(defun hazkey--read-frame (timeout)
  "Block until a full length-prefixed frame has arrived, then remove and
return its payload bytes from `hazkey--recv-buffer'."
  (let ((deadline (+ (float-time) timeout)))
    (while (and (< (length hazkey--recv-buffer) 4) (< (float-time) deadline))
      (hazkey--wait-for-output))
    (when (< (length hazkey--recv-buffer) 4)
      (error "hazkey: timed out waiting for response length"))
    (let ((len (hazkey--decode-uint32-be hazkey--recv-buffer)))
      (while (and (< (length hazkey--recv-buffer) (+ 4 len)) (< (float-time) deadline))
        (hazkey--wait-for-output))
      (when (< (length hazkey--recv-buffer) (+ 4 len))
        (error "hazkey: timed out waiting for response body"))
      (prog1 (substring hazkey--recv-buffer 4 (+ 4 len))
        (setq hazkey--recv-buffer (substring hazkey--recv-buffer (+ 4 len)))))))

(defun hazkey--transact (envelope-bytes &optional timeout)
  "Send ENVELOPE-BYTES (an encoded RequestEnvelope) and return the
parsed ResponseEnvelope plist. Wait up to TIMEOUT (default 5) seconds."
  (hazkey--ensure-server)
  (let (resp)
    (unwind-protect
        (progn
          (process-send-string
           hazkey--process
           (concat (hazkey--encode-uint32-be (length envelope-bytes)) envelope-bytes))
          (setq resp (hazkey--parse-response (hazkey--read-frame (or timeout 5.0)))))
      ;; On an error or C-g the response may still arrive later and would be
      ;; taken for the next request's, so give up on this connection.
      (unless resp
        (delete-process hazkey--process)))
    (setq hazkey--config-revision (plist-get resp :config-revision))
    (unless (eq (plist-get resp :status) hazkey--status-success)
      (message "hazkey: server error: %s" (plist-get resp :error-message)))
    resp))

(defun hazkey--req-new-composing-text ()
  (hazkey--transact (hazkey--build-new-composing-text)))

(defconst hazkey--context-length 256
  "How many characters before point to send as context.
The server doesn't keep more.")
(defconst hazkey--context-length-after 40
  "Like `hazkey--context-length', but for the characters after point.")

(defun hazkey--req-set-context ()
  "Send the text around point, for the server to convert in its context.
Whether it uses that is up to Hazkey Community's settings window. It
forgets the context when the composing text is reset."
  (let* ((start (max (- (point) hazkey--context-length)
                     ;; Leave out the minibuffer's prompt.
                     (if (minibufferp) (minibuffer-prompt-end) (point-min))))
         (end (min (+ (point) hazkey--context-length-after) (point-max)))
         (text (buffer-substring-no-properties (min start (point)) end)))
    (hazkey--transact
     (hazkey--build-set-context
      ;; Raw bytes and surrogates can't be encoded in UTF-8.
      (replace-regexp-in-string "[^\x1-\xd7ff\xe000-\x10ffff]" " " text t t)
      (- (point) (min start (point)))))))

(defun hazkey--req-input-char (text &optional bypass-keymap)
  (hazkey--transact (hazkey--build-input-char text bypass-keymap)))

(defun hazkey--req-delete-left ()
  (hazkey--transact (hazkey--build-delete-left)))

(defun hazkey--req-delete-right ()
  (hazkey--transact (hazkey--build-delete-right)))

(defun hazkey--req-get-hiragana-with-cursor ()
  (hazkey--transact (hazkey--build-get-hiragana-with-cursor)))

(defun hazkey--req-undo-last-commit (text live)
  (hazkey--transact (hazkey--build-undo-last-commit text live)))

(defun hazkey--req-get-composing-string (&optional char-type current-preedit)
  (hazkey--transact (hazkey--build-get-composing-string
                     (or char-type hazkey--hiragana) (or current-preedit ""))))

(defun hazkey--req-get-candidates (is-suggest)
  (hazkey--transact (hazkey--build-get-candidates is-suggest)))

(defun hazkey--req-move-cursor (offset)
  (hazkey--transact (hazkey--build-move-cursor offset)))

(defconst hazkey--far 1024
  "An offset that takes the cursor to the end of any composing text.")

(defun hazkey--req-adjust-clause-boundary (offset)
  (hazkey--transact (hazkey--build-adjust-clause-boundary offset)))

(defun hazkey--keypad-mode ()
  "Return how the keypad should input characters: `half', `full', or nil
to bypass conversion, as set in Hazkey Community's settings window."
  (unless (and hazkey--keypad-mode
               (eql (car hazkey--keypad-mode) hazkey--config-revision))
    (let* ((resp (hazkey--transact (hazkey--build-get-config)))
           (config (hazkey--pb-parse (or (plist-get resp :config) "")))
           ;; The first profile is the current one.
           (profile (hazkey--pb-parse (or (car (alist-get 2 config)) ""))))
      (setq hazkey--keypad-mode
            (cons hazkey--config-revision
                  (pcase (hazkey--pb-get-int profile 135)
                    (2 'half)
                    (3 'full))))))
  (cdr hazkey--keypad-mode))

(defun hazkey--req-commit (kind index text)
  (hazkey--transact (hazkey--build-commit kind index text)))

;;; Display. Ported from emacs-mozc's (google/mozc, src/unix/emacs/mozc.el)
;;; overlay-based preedit/candidate-box renderer: it emulates a floating
;;; box using plain overlays (no child-frame/posframe dependency) by
;;; temporarily inserting invisible placeholder characters and covering
;;; them with overlays carrying 'display/face properties, with manual
;;; pixel-position math (posn-at-point/posn-x-y) to find where to draw.
;;; Only the renderer is ported; hazkey's own IPC/transport layer above
;;; is unrelated to mozc.el's (incompatible) session/helper-process
;;; protocol and is untouched.

;;;; Macros

(defmacro hazkey--with-undo-list-unchanged (&rest body)
  "Evaluate BODY forms without changing the undo list."
  `(let ((buffer-undo-list t))
     ,@body))

(defmacro hazkey--with-buffer-modified-p-unchanged (&rest body)
  "Evaluate BODY forms without changing the buffer modified status."
  `(let ((buffer-modified (buffer-modified-p)))
     (unwind-protect
         (progn ,@body)
       (if (and (not buffer-modified) (buffer-modified-p))
           (restore-buffer-modified-p nil)))))

(define-error 'hazkey-draw-error "hazkey: drawing error")

;;;; Modifications on the buffer

(defvar hazkey--buffer-placeholder-char ?*
  "The default character to be used as a placeholder of overlays.")

(defmacro hazkey--buffer-placeholder-setq (symbol &rest args)
  "Insert a placeholder and store its region in SYMBOL."
  `(progn
     (hazkey--buffer-delete-region ,symbol)
     (setq ,symbol (hazkey--buffer-insert ,@args))))

(defmacro hazkey--buffer-placeholder-push-char (symbol &optional character count)
  "Insert a placeholder and add its region to SYMBOL."
  `(push (hazkey--buffer-insert-char ,character ,count) ,symbol))

(defmacro hazkey--buffer-placeholder-delete (symbol)
  "Delete a placeholder pointed to by SYMBOL. SYMBOL is set to nil after."
  `(progn
     (hazkey--buffer-delete-region ,symbol)
     (setq ,symbol nil)))

(defmacro hazkey--buffer-placeholder-delete-all (symbol)
  "Delete all placeholders in SYMBOL. SYMBOL is set to nil after."
  `(progn
     (hazkey--buffer-delete-all-regions ,symbol)
     (setq ,symbol nil)))

(defun hazkey--buffer-insert (&rest args)
  "Insert ARGS (strings/characters) without touching the undo list.
Return a cons of markers spanning the inserted text."
  (let ((beg (point-marker)))
    (hazkey--with-buffer-modified-p-unchanged
     (hazkey--with-undo-list-unchanged
      (if args (apply #'insert args) (insert hazkey--buffer-placeholder-char))))
    (cons beg (point-marker))))

(defun hazkey--buffer-insert-char (&optional character count)
  "Insert COUNT copies of CHARACTER without touching the undo list.
Return a cons of markers spanning the inserted text."
  (let ((beg (point-marker)))
    (hazkey--with-undo-list-unchanged
     (insert-char (or character hazkey--buffer-placeholder-char) (or count 1)))
    (cons beg (point-marker))))

(defun hazkey--buffer-delete-region (region)
  "Delete the text in REGION (a cons of markers), if any."
  (when region
    (hazkey--with-buffer-modified-p-unchanged
     (hazkey--with-undo-list-unchanged
      (delete-region (car region) (cdr region))))))

(defun hazkey--buffer-delete-all-regions (regions)
  (mapc #'hazkey--buffer-delete-region regions))

;;;; Utilities for position and window coordinates

(defun hazkey--posn-at-point (&optional pos window)
  "Like `posn-at-point', fixed for terminals at the start of a wrapped line."
  (let ((posn (posn-at-point pos window)))
    (if window-system
        posn
      (let* ((pos (cond ((numberp pos) pos)
                        ((markerp pos) (marker-position pos))
                        (t (point))))
             (posn-next (posn-at-point (1+ pos) window))
             (row (cdr (posn-actual-col-row posn)))
             (row-next (cdr (posn-actual-col-row posn-next))))
        (if (or (= pos (line-end-position))
                (listp row) (listp row-next) (= row row-next)
                (eq (car (posn-actual-col-row posn-next)) 0))
            posn
          (setcar (nthcdr 5 posn) pos)
          (setcar (nth 6 posn) 0)
          (setcdr (nth 6 posn) (cdr (nth 6 posn-next)))
          (setcar (nth 2 posn) 0)
          (setcdr (nth 2 posn) (cdr (nth 2 posn-next)))
          posn)))))

(defsubst hazkey--posn-col (position) (car (posn-actual-col-row position)))
(defsubst hazkey--posn-row (position) (cdr (posn-actual-col-row position)))
(defsubst hazkey--posn-x (position) (car (posn-x-y position)))

(defsubst hazkey--posn-y (position)
  "Y offset from the top of the buffer area, including header/tab lines."
  (+ (cdr (posn-x-y position))
     (window-tab-line-height) (window-header-line-height)))

(defsubst hazkey--window-width (&optional window)
  "Return the width of WINDOW in pixels."
  (let ((rect (window-inside-pixel-edges window)))
    (- (nth 2 rect) (nth 0 rect))))

;;;; Preedit overlay

(defvar-local hazkey--preedit-in-session-flag nil
  "Non-nil means the current buffer has a live preedit session.")

(defvar-local hazkey--preedit-point-origin nil
  "Marker at the insertion point of the current composing text.")

(defvar-local hazkey--preedit-posn-origin nil
  "Cached `hazkey--posn-at-point' result at `hazkey--preedit-point-origin'.")

(defvar-local hazkey--preedit-overlay nil "Overlay which shows the preedit.")

(defvar-local hazkey--preedit-overlay-placeholder-region nil
  "Region of the invisible placeholder character backing the preedit overlay.")

(defvar-local hazkey--candidates nil
  "Current candidate list (list of plists), or nil.")
(defvar-local hazkey--candidate-index 0
  "Index of the currently highlighted candidate.")

(defvar hazkey--composing-buffer nil
  "The buffer with a live preedit session, if any.
All buffers share the server's one composing text, so only one can have it.")

(defvar-local hazkey--preedit-text nil "Text currently shown in the preedit.")

(defvar-local hazkey--live-index nil
  "Index of the candidate shown in the preedit by live conversion, or nil.
It refers to the last candidate list the server sent, so it's only valid
until the next one is requested.")

(defvar-local hazkey--clause-adjusted nil
  "Non-nil if the clause boundary was moved since conversion started.
The server represents the boundary by its cursor in the composing text,
so that has to go back to the end before editing the text.")

(defvar-local hazkey--char-type-converted nil
  "Non-nil if the preedit shows the result of `hazkey--convert-char-type'.")

(defvar-local hazkey--cursor nil
  "Position of the cursor in the preedit, or nil if it is at the end.
While it isn't, the preedit is the reading, without live conversion.")

(defvar hazkey--last-commit nil
  "What `hazkey-undo-commit' can undo, or nil.
A list (BUFFER TICK START END TEXT LIVE), where TICK is the buffer's
`buffer-chars-modified-tick' after inserting TEXT from START to END.")

(defun hazkey--composing-p ()
  hazkey--preedit-in-session-flag)

(defun hazkey--preedit-overlay-make-overlay (origin)
  (hazkey--preedit-overlay-delete-overlay)
  (save-excursion
    (goto-char origin)
    (hazkey--buffer-placeholder-setq hazkey--preedit-overlay-placeholder-region))
  (setq hazkey--preedit-overlay
        (make-overlay (car hazkey--preedit-overlay-placeholder-region)
                      (cdr hazkey--preedit-overlay-placeholder-region)
                      (marker-buffer origin))))

(defun hazkey--preedit-overlay-put-text (text)
  (overlay-put hazkey--preedit-overlay 'display text))

(defun hazkey--preedit-overlay-delete-overlay ()
  (when hazkey--preedit-overlay
    (delete-overlay hazkey--preedit-overlay)
    (setq hazkey--preedit-overlay nil))
  (hazkey--buffer-placeholder-delete hazkey--preedit-overlay-placeholder-region))

(defun hazkey--preedit-init ()
  (hazkey--preedit-clean-up)
  (setq hazkey--preedit-point-origin (copy-marker (point)))
  (hazkey--preedit-overlay-make-overlay hazkey--preedit-point-origin)
  (setq hazkey--preedit-in-session-flag t
        hazkey--composing-buffer (current-buffer))
  (add-hook 'pre-command-hook #'hazkey--before-command nil t)
  (add-hook 'before-save-hook #'hazkey--settle nil t))

(defun hazkey--preedit-clean-up ()
  "End the current preedit session, discarding any uncommitted text."
  (hazkey--preedit-overlay-delete-overlay)
  (when hazkey--preedit-in-session-flag
    (goto-char hazkey--preedit-point-origin))
  (when (eq hazkey--composing-buffer (current-buffer))
    (setq hazkey--composing-buffer nil))
  (remove-hook 'pre-command-hook #'hazkey--before-command t)
  (remove-hook 'before-save-hook #'hazkey--settle t)
  (setq hazkey--preedit-point-origin nil
        hazkey--preedit-in-session-flag nil
        hazkey--preedit-text nil
        hazkey--cursor nil
        hazkey--live-index nil
        hazkey--clause-adjusted nil
        hazkey--char-type-converted nil))

(defun hazkey--preedit-make-text (text)
  "Return TEXT as shown in the preedit."
  (propertize text 'face 'hazkey-preedit-face))

(defun hazkey--preedit-draw (text)
  "Show TEXT, already propertized, in the preedit, and place the cursor."
  (let ((start (marker-position hazkey--preedit-point-origin)))
    (if (not hazkey--cursor)
        (goto-char (1+ start))
      ;; With point at the overlay, the character with this property in its
      ;; string gets the cursor.
      (setq text (copy-sequence text))
      (put-text-property hazkey--cursor (1+ hazkey--cursor) 'cursor t text)
      (goto-char start))
    (hazkey--preedit-overlay-put-text text)))

(defun hazkey--fetch-preedit-text ()
  "Return the text to show in the preedit.
This is the live conversion result if there is one, otherwise the
composing text as hiragana. Set `hazkey--live-index' accordingly, and
`hazkey--cursor' to nil if the cursor has got to the end."
  (setq hazkey--live-index nil)
  (or (hazkey--fetch-text-with-cursor)
      (hazkey--fetch-live-text)
      (plist-get (hazkey--req-get-composing-string) :text)
      ""))

(defun hazkey--fetch-text-with-cursor ()
  "Return the composing text if the cursor isn't at its end, else nil."
  (when hazkey--cursor
    (let* ((resp (hazkey--req-get-hiragana-with-cursor))
           (before (plist-get resp :before-cursor))
           (after (plist-get resp :after-cursor)))
      (if (string-empty-p (or after ""))
          (setq hazkey--cursor nil)
        (setq hazkey--cursor (length before))
        (concat before after)))))

(defun hazkey--fetch-live-text ()
  "Return the live conversion result, or nil if there is none."
  (when hazkey-live-conversion
    (let* ((resp (hazkey--req-get-candidates t))
           (text (or (plist-get resp :live-text) "")))
      (unless (string-empty-p text)
        (when (>= (plist-get resp :live-index) 0)
          (setq hazkey--live-index (plist-get resp :live-index)))
        text))))

(defun hazkey--preedit-update ()
  "Fetch the preedit text and show it, starting a session if necessary.
If nothing is left of the composing text, end the session."
  (unless hazkey--preedit-in-session-flag
    (hazkey--preedit-init))
  (let ((text (hazkey--fetch-preedit-text)))
    (setq hazkey--preedit-text text
          hazkey--char-type-converted nil)
    (if (string-empty-p text)
        (hazkey--preedit-clean-up)
      (hazkey--preedit-overlay-put-text nil)
      (setq hazkey--preedit-posn-origin (hazkey--posn-at-point hazkey--preedit-point-origin))
      (hazkey--preedit-draw (hazkey--preedit-make-text text)))))

;;;; Candidate window (overlay box, ported from mozc-cand-overlay-*)

(defvar-local hazkey--cand-overlay-placeholder-regions nil
  "Regions temporarily added for showing the candidate box.")

(defvar-local hazkey--cand-overlay-overlays nil "Overlays used for the candidate box.")

(defsubst hazkey--cand-overlay-make-overlay (beg end)
  (let ((overlay (make-overlay beg end)))
    (push overlay hazkey--cand-overlay-overlays)
    overlay))

(defsubst hazkey--cand-overlay-put-text (overlay text &optional face)
  (overlay-put overlay 'display text)
  (when face (overlay-put overlay 'face face)))

(defsubst hazkey--cand-overlay-put-space (overlay width &optional face)
  (overlay-put overlay 'display `(space . (:width (,(max 0 width)))))
  (when face (overlay-put overlay 'face face)))

(defun hazkey--cand-overlay-delete-overlays ()
  (mapc #'delete-overlay hazkey--cand-overlay-overlays)
  (setq hazkey--cand-overlay-overlays nil))

(defun hazkey--cand-overlay-clear ()
  (hazkey--cand-overlay-delete-overlays)
  (hazkey--with-buffer-modified-p-unchanged
   (hazkey--buffer-placeholder-delete-all hazkey--cand-overlay-placeholder-regions)))

(defun hazkey--candidates-on-page (function)
  "Call FUNCTION on each candidate on the page with the focused one.
Its arguments are the candidate's number, counting from 1, its text, the
reading it leaves unconverted, and whether it is the focused one. Return
a list of the results."
  (let* ((start (* (/ hazkey--candidate-index hazkey-candidates-per-page)
                   hazkey-candidates-per-page))
         (page (seq-take (nthcdr start hazkey--candidates)
                         hazkey-candidates-per-page)))
    (cl-loop for candidate in page
             for i from start
             collect (funcall function
                              (1+ i)
                              (plist-get candidate :text)
                              (plist-get candidate :sub-hiragana)
                              (= i hazkey--candidate-index)))))

(defun hazkey--cand-overlay-make-contents ()
  "Return the rows of the candidate box, as (LEFT-TEXT RIGHT-TEXT FACE).
The last one is a footer with the position in the whole list."
  (append
   (hazkey--candidates-on-page
    (lambda (number text rest focused)
      (list (format "%d. %s" number text)
            rest
            (cond (focused 'hazkey-cand-overlay-focused-face)
                  ((cl-oddp number) 'hazkey-cand-overlay-odd-face)
                  (t 'hazkey-cand-overlay-even-face)))))
   (list (list nil
               (format "%d/%d" (1+ hazkey--candidate-index)
                       (length hazkey--candidates))
               'hazkey-cand-overlay-footer-face))))

(defun hazkey--string-width (string face)
  "Return the width of STRING displayed in FACE, in pixels.
Unlike mozc.el, which draws the text at point to measure it, this isn't
thrown off by the text wrapping when point is near the window's edge."
  (let ((string (propertize string 'face face)))
    (if (>= emacs-major-version 31)
        ;; Take the current buffer's face remapping (text scale) into account.
        (string-pixel-width string (current-buffer))
      (string-pixel-width string))))

(defun hazkey--cand-overlay-max-width (contents)
  "Return the width in pixels needed to show all rows of CONTENTS."
  (apply #'max
         (mapcar (pcase-lambda (`(,left-text ,right-text ,face))
                   (+ (hazkey--string-width (concat left-text right-text) face)
                      (if (and left-text right-text) (frame-char-width) 0)))
                 contents)))

(defun hazkey--cand-overlay-insert-placeholder-newlines (contents-lines)
  (save-excursion
    (let ((lines-short (- contents-lines (vertical-motion contents-lines))))
      (when (> lines-short 0)
        (goto-char (point-max))
        (hazkey--buffer-placeholder-push-char
         hazkey--cand-overlay-placeholder-regions ?\n lines-short)))))

(defun hazkey--cand-overlay-draw-row (left-text right-text face x width)
  "Draw one row of the candidate box at X (pixels) spanning WIDTH pixels,
using up to 6 small overlays (left/right margin, left text, right text,
padding, and an optional wrapped-line break)."
  (let* ((x1 x) (x2 (+ x width))
         (y (or (hazkey--posn-y (hazkey--posn-at-point))
                (signal 'hazkey-draw-error (list left-text right-text))))
         (posn1 (posn-at-x-y x1 y)) (posn2 (posn-at-x-y x2 y))
         (p1 (posn-point posn1)) (p2 (posn-point posn2))
         (p1x (hazkey--posn-x (hazkey--posn-at-point p1)))
         (p2x (hazkey--posn-x (hazkey--posn-at-point p2)))
         (just-in-pos (or (= p2 (line-end-position)) (= p2x x2)))
         (p2 (if just-in-pos p2 (min (line-end-position) (1+ p2))))
         (p2x (if just-in-pos p2x (hazkey--posn-x (hazkey--posn-at-point p2))))
         (cols (- p2 p1)) (min-cols 6)
         (p2 (if (>= cols min-cols)
                 p2
               (goto-char p2)
               (hazkey--buffer-placeholder-push-char
                hazkey--cand-overlay-placeholder-regions nil (- min-cols cols))
               (+ p1 min-cols))))
    (goto-char p1)
    ;; At the start of a wrapped row, an overlay narrower than what was left
    ;; of the row above would be drawn there; break the line to prevent it.
    ;; (The column can't tell: it includes the line number, if displayed.)
    (if (or (bolp)
            (/= p1 (save-excursion (vertical-motion 0) (point))))
        (let ((overlay (hazkey--cand-overlay-make-overlay (+ p1 0) (+ p1 2))))
          (hazkey--cand-overlay-put-space overlay (- x1 p1x)))
      (let ((overlay (hazkey--cand-overlay-make-overlay (+ p1 0) (+ p1 1))))
        (hazkey--cand-overlay-put-text overlay "\n"))
      (goto-char (1+ p1))
      (let ((overlay (hazkey--cand-overlay-make-overlay (+ p1 1) (+ p1 2))))
        (hazkey--cand-overlay-put-space overlay (- x1 p1x))))
    (let ((overlay (hazkey--cand-overlay-make-overlay (+ p1 2) (+ p1 3))))
      (if left-text
          (hazkey--cand-overlay-put-text overlay left-text face)
        (hazkey--cand-overlay-put-space overlay 0 face)))
    (let ((overlay (hazkey--cand-overlay-make-overlay (+ p1 4) (+ p1 5))))
      (if right-text
          (hazkey--cand-overlay-put-text overlay right-text face)
        (hazkey--cand-overlay-put-space overlay 0 face)))
    (let ((overlay (hazkey--cand-overlay-make-overlay (+ p1 3) (+ p1 4))))
      (hazkey--cand-overlay-put-space overlay 0 face)
      (let ((width (- x2 (hazkey--posn-x (hazkey--posn-at-point (+ 5 p1))))))
        (hazkey--cand-overlay-put-space overlay width face)))
    (let ((overlay (hazkey--cand-overlay-make-overlay (+ p1 5) p2)))
      (hazkey--cand-overlay-put-space overlay (- p2x x2)))))

(defun hazkey--cand-overlay-draw-internal (contents x width relative-start-row
                                                      &optional max-scroll-lines)
  (let ((window-start-pos (and max-scroll-lines (window-start)))
        (scrolled-lines 0))
    (condition-case nil
        (save-excursion
          (when (>= relative-start-row 0)
            (hazkey--cand-overlay-insert-placeholder-newlines (length contents)))
          (vertical-motion relative-start-row)
          (while contents
            (while (and max-scroll-lines (< scrolled-lines max-scroll-lines)
                        (not (pos-visible-in-window-p)))
              (save-excursion (vertical-motion -1) (scroll-up 1))
              (cl-incf scrolled-lines))
            (let* ((content (car contents))
                   (left-text (car content)) (right-text (cadr content))
                   (face (caddr content)))
              (hazkey--cand-overlay-draw-row left-text right-text face x width))
            (pop contents)
            (vertical-motion 1))
          t)
      (hazkey-draw-error
       (hazkey--cand-overlay-clear)
       (when window-start-pos (set-window-start nil window-start-pos))
       nil))))

(defun hazkey--cand-overlay-draw (contents)
  "Find room near `hazkey--preedit-point-origin' and draw the candidate
box there (below, or above, or by scrolling up), signaling
`hazkey-draw-error' if there's truly no room (e.g. `truncate-lines')."
  (save-excursion
    ;; Count rows from the end of the preedit: if it wraps, the rows below
    ;; its beginning are its own.
    (goto-char (1+ hazkey--preedit-point-origin))
    (let* ((contents-lines (length contents))
           (contents-width (hazkey--cand-overlay-max-width contents))
           (window-width (hazkey--window-width))
           (posn1 (hazkey--posn-at-point))
           (row0 (hazkey--posn-row hazkey--preedit-posn-origin))
           (row1 (hazkey--posn-row posn1))
           (x0 (hazkey--posn-x hazkey--preedit-posn-origin))
           ;; Keep clear of the right edge. If the line under the box wrapped
           ;; right where the box ends, the start of the next row would be
           ;; taken for the end of this one, and two rows drawn as one. Four
           ;; columns leave room for a double-width character cut by the
           ;; box's edge, one more after it, and a terminal's wrap mark.
           (max-x (- window-width contents-width (* 4 (frame-char-width))))
           (x (min x0 max-x)))
      (if (or (< max-x 0) truncate-lines)
          (signal 'hazkey-draw-error "no space to show a candidate window")
        (or (hazkey--cand-overlay-draw-internal contents x contents-width 1)
            (and (<= contents-lines row0)
                 (hazkey--cand-overlay-draw-internal
                  contents x contents-width (- 0 contents-lines (- row1 row0))))
            (hazkey--cand-overlay-draw-internal contents x contents-width 1 row0)
            (signal 'hazkey-draw-error "failed to show a candidate window"))))))

(defun hazkey--cand-fallback-string (indent-column)
  "Return the candidates as plain lines, for when there is no room for the box.
Indent them by INDENT-COLUMN to line up with the preedit."
  (let ((indent (make-string indent-column ?\s)))
    (concat "\n"
            (string-join
             (hazkey--candidates-on-page
              (lambda (number text _rest focused)
                (concat indent
                        (propertize (format "%d:%s" number text)
                                    'face (if focused
                                              'hazkey-cand-overlay-focused-face
                                            'hazkey-cand-overlay-odd-face)))))
             "\n"))))

(defvar-local hazkey--cand-fallback-overlay nil
  "Overlay used for the degraded fallback candidate display, if active.")

(defun hazkey--cand-fallback-clear ()
  (when (overlayp hazkey--cand-fallback-overlay)
    (delete-overlay hazkey--cand-fallback-overlay)
    (setq hazkey--cand-fallback-overlay nil)))

(defun hazkey--cand-fallback-update ()
  (hazkey--cand-fallback-clear)
  (setq hazkey--cand-fallback-overlay (make-overlay (point) (point) (current-buffer)))
  (overlay-put hazkey--cand-fallback-overlay 'before-string
               (hazkey--cand-fallback-string (current-column))))

(defun hazkey--candidates-clear ()
  "Forget the candidate list and remove any on-screen box/fallback for it."
  (setq hazkey--candidates nil hazkey--candidate-index 0)
  (hazkey--cand-overlay-clear)
  (hazkey--cand-fallback-clear))

(defun hazkey--candidates-dismiss ()
  "Go back from choosing a candidate to editing the composing text.
The caller must redraw the preedit."
  (hazkey--candidates-clear)
  (when hazkey--clause-adjusted
    (setq hazkey--clause-adjusted nil)
    (hazkey--req-move-cursor hazkey--far)))

(defun hazkey--preedit-show-candidate ()
  "Show the focused candidate, followed by the reading it leaves
unconverted, in the preedit."
  (let* ((candidate (nth hazkey--candidate-index hazkey--candidates))
         (text (plist-get candidate :text))
         (rest (or (plist-get candidate :sub-hiragana) "")))
    (setq hazkey--preedit-text (concat text rest))
    (hazkey--preedit-draw
     (concat (propertize text 'face 'hazkey-preedit-selected-face)
             (hazkey--preedit-make-text rest)))))

(defun hazkey--candidates-update ()
  "(Re)draw the candidate box for `hazkey--candidates', falling back to
`hazkey--cand-fallback-update' if there's no room to draw it (mirrors
`mozc-cand-overlay-update' falling back to its echo-area renderer)."
  (hazkey--cand-overlay-clear)
  (hazkey--cand-fallback-clear)
  (hazkey--preedit-show-candidate)
  (let ((contents (hazkey--cand-overlay-make-contents)))
    (condition-case nil
        (hazkey--with-buffer-modified-p-unchanged
         (hazkey--cand-overlay-draw contents))
      (error
       (hazkey--cand-overlay-clear)
       (hazkey--cand-fallback-update)))))

(defun hazkey--clean-up-changes-on-buffer ()
  "Discard the preedit and candidate box, the way `hazkey-cancel' needs."
  (hazkey--preedit-clean-up)
  (hazkey--candidates-clear))

;;; Commands

(defvar hazkey-mode)

;; While composing, the buffer contains placeholders for the overlays, which
;; other commands would take for text, or even save. Commit before they run.

(defun hazkey--insert (text)
  "Insert the committed TEXT, filling the line if `auto-fill-mode' is on."
  (insert text)
  (when auto-fill-function
    (funcall auto-fill-function)))

(defun hazkey--settle-locally ()
  "Insert the preedit as shown, without involving the server."
  (let ((text hazkey--preedit-text)
        (origin (marker-position hazkey--preedit-point-origin)))
    (hazkey--clean-up-changes-on-buffer)
    (when text
      (hazkey--insert text))
    (dolist (window (get-buffer-window-list nil nil t))
      (when (= (window-point window) origin)
        (set-window-point window (point))))))

(defun hazkey--settle ()
  "Commit the whole composing text of the current buffer, if any.
If the server can't be told, insert the preedit as shown regardless."
  (when (hazkey--composing-p)
    (when (and (process-live-p hazkey--process)
               (eq (current-buffer) (window-buffer)))
      (with-demoted-errors "hazkey: %S"
        (hazkey--commit-all)))
    (when (hazkey--composing-p)
      (hazkey--settle-locally))))

(defun hazkey--before-command ()
  "Commit the composing text unless the next command is one of ours."
  (unless (or (memq this-command '(nil undefined ignore))
              (and (symbolp this-command)
                   (string-prefix-p "hazkey-" (symbol-name this-command))))
    (hazkey--settle)))

(defun hazkey--start-composing ()
  "Prepare the server for a new composing text in the current buffer."
  (barf-if-buffer-read-only)
  ;; The buffer may have been switched by something else than a command.
  (when (buffer-live-p hazkey--composing-buffer)
    (with-current-buffer hazkey--composing-buffer
      (hazkey--settle)))
  ;; Something may be left over, such as from a buffer that was killed.
  (hazkey--req-new-composing-text))

(defun hazkey--fix-number-separator ()
  "Make the 。 or 、 just typed after a half-width digit a . or , instead.
Call this before entering another digit: only then is it clear that it
belongs to a number, as in 3.14 or 1,000, and doesn't end a sentence."
  (when (hazkey--composing-p)
    (let ((text (if hazkey--cursor
                    (substring hazkey--preedit-text 0 hazkey--cursor)
                  (or (plist-get (hazkey--req-get-composing-string) :text) ""))))
      (when (string-match "[0-9]\\([。．]\\|[、，]\\)\\'" text)
        (hazkey--req-delete-left)
        (hazkey--req-input-char
         (if (string-match-p "[。．]" (match-string 1 text)) "." ",") t)))))

(defun hazkey-input-char (&optional bypass-keymap)
  "Forward the character that invoked this command to hazkey-server as
romaji input. See `hazkey--build-input-char' for BYPASS-KEYMAP."
  (interactive)
  ;; Like fcitx5-hazkey, take typing on after F6-F10 as confirming the result.
  (when hazkey--char-type-converted
    (hazkey--commit-preedit))
  ;; If the connection was lost, so was the composing text.
  (unless (process-live-p hazkey--process)
    (hazkey--settle))
  ;; Editing the composing text invalidates any candidate list already
  ;; fetched for it, so the stale box must go before the preedit refresh
  ;; or it would keep showing alongside the updated preedit.
  (hazkey--candidates-dismiss)
  (unless (hazkey--composing-p)
    (hazkey--start-composing)
    (hazkey--req-set-context))
  (when (<= ?0 last-command-event ?9)
    (hazkey--fix-number-separator))
  (hazkey--req-input-char (char-to-string last-command-event) bypass-keymap)
  (hazkey--preedit-update))

(defun hazkey-delete-backward ()
  "Delete the last composed romaji character if composing; otherwise
fall back to ordinary backward delete."
  (interactive)
  (if (hazkey--composing-p)
      (progn
        (hazkey--candidates-dismiss)
        (hazkey--req-delete-left)
        (hazkey--preedit-update))
    (call-interactively #'delete-backward-char)))

(defun hazkey-delete-forward ()
  "Delete the character at the cursor in the composing text."
  (interactive)
  (when (hazkey--composing-p)
    (hazkey--candidates-dismiss)
    (hazkey--req-delete-right)
    (hazkey--preedit-update)))

(defun hazkey--move-cursor (offset)
  "Move the cursor in the composing text by OFFSET characters.
The server stops at either end."
  (when (hazkey--composing-p)
    (hazkey--candidates-dismiss)
    (hazkey--req-move-cursor offset)
    ;; Anything but nil, for it to be fetched.
    (setq hazkey--cursor 0)
    (hazkey--preedit-update)))

(defun hazkey--move-cursor-to-end ()
  "Put the cursor back at the end, for converting the whole composing text.
The caller must redraw the preedit."
  (when hazkey--cursor
    (hazkey--req-move-cursor hazkey--far)
    (setq hazkey--cursor nil)))

(defun hazkey-backward ()
  "Move back a character in the composing text.
While choosing a candidate, go to the previous page instead."
  (interactive)
  (if hazkey--candidates
      (hazkey-previous-page)
    (hazkey--move-cursor -1)))

(defun hazkey-forward ()
  "Move forward a character in the composing text.
While choosing a candidate, go to the next page instead."
  (interactive)
  (if hazkey--candidates
      (hazkey-next-page)
    (hazkey--move-cursor 1)))

(defun hazkey-beginning ()
  "Move to the beginning of the composing text."
  (interactive)
  (hazkey--move-cursor (- hazkey--far)))

(defun hazkey-end ()
  "Move to the end of the composing text."
  (interactive)
  (hazkey--move-cursor hazkey--far))

(defun hazkey--set-candidates (candidates)
  "Show CANDIDATES, just received from the server, with the first focused."
  (setq hazkey--live-index nil
        hazkey--char-type-converted nil
        hazkey--candidates candidates
        hazkey--candidate-index 0)
  (when candidates
    (hazkey--candidates-update)))

(defun hazkey--convert ()
  "Show the candidates for the current composing text."
  (hazkey--move-cursor-to-end)
  (hazkey--set-candidates
   (plist-get (hazkey--req-get-candidates nil) :candidates)))

(defun hazkey-show-candidates ()
  "Fetch and display candidates for the current composing text, move to
the next candidate if they are already showing, or self-insert if nothing
is being composed."
  (interactive)
  (cond
   ((not (hazkey--composing-p)) (self-insert-command 1))
   (hazkey--candidates (hazkey-next-candidate))
   (t (hazkey--convert))))

(defun hazkey--adjust-clause (offset)
  "Move the end of the clause being converted by OFFSET characters."
  (let ((resp (hazkey--req-adjust-clause-boundary offset)))
    (when (eq (plist-get resp :status) hazkey--status-success)
      (setq hazkey--clause-adjusted t)
      (hazkey--set-candidates (plist-get resp :candidates)))))

(defun hazkey-shrink-clause ()
  "Shorten the clause being converted by one character.
Committing it then goes on to convert the rest."
  (interactive)
  (when (hazkey--composing-p)
    (hazkey--move-cursor-to-end)
    (hazkey--adjust-clause -1)))

(defun hazkey--first-clause (candidates)
  "Return the one of CANDIDATES that converts just the first clause.
CANDIDATES must be for the whole composing text, best first. Return nil
if none of them converts only a part of it.

The server doesn't tell where the clauses are, but its candidates include
the beginnings of the best conversion, such as 新製品の開発の, 新製品の,
新製品 and 新. Take the shortest that ends like a clause, in hiragana or
punctuation following something else, which is to say 新製品の. If there
is none, as in 東京特許許可局, take the longest."
  (let* ((best (plist-get (car candidates) :text))
         (partial (seq-filter (lambda (c)
                                (not (string-empty-p (or (plist-get c :sub-hiragana) ""))))
                              candidates))
         (beginnings (sort (seq-filter (lambda (c)
                                         (string-prefix-p (plist-get c :text) best))
                                       partial)
                           (lambda (a b) (< (length (plist-get a :text))
                                            (length (plist-get b :text)))))))
    (or (seq-find (lambda (c)
                    (string-match-p "[^ぁ-ん][ぁ-ん、。，．！？!?,.]+\\'" (plist-get c :text)))
                  beginnings)
        (car (last beginnings))
        (car partial))))

(defun hazkey-extend-clause ()
  "Lengthen the clause being converted by one character.
If it already extends to the end of the composing text, go back to the
first clause instead."
  (interactive)
  (when (hazkey--composing-p)
    (unless hazkey--candidates
      (hazkey--convert))
    (let* ((at-end (string-empty-p
                    (or (plist-get (car hazkey--candidates) :sub-hiragana) "")))
           (first (and at-end (hazkey--first-clause hazkey--candidates))))
      (hazkey--adjust-clause
       (if first (- (length (plist-get first :sub-hiragana))) 1)))))

(defun hazkey--move-candidate (offset)
  "Focus the candidate OFFSET places further on, wrapping around."
  (when hazkey--candidates
    (setq hazkey--candidate-index (mod (+ hazkey--candidate-index offset)
                                       (length hazkey--candidates)))
    (hazkey--candidates-update)))

(defun hazkey-next-candidate ()
  "Focus the next candidate."
  (interactive)
  (hazkey--move-candidate 1))

(defun hazkey-previous-candidate ()
  "Focus the previous candidate."
  (interactive)
  (hazkey--move-candidate -1))

(defun hazkey--move-page (offset)
  "Focus the first candidate OFFSET pages further on, wrapping around."
  (when hazkey--candidates
    (let* ((size hazkey-candidates-per-page)
           (pages (ceiling (length hazkey--candidates) size))
           (page (mod (+ (/ hazkey--candidate-index size) offset) pages)))
      (setq hazkey--candidate-index (* page size))
      (hazkey--candidates-update))))

(defun hazkey-next-page ()
  "Show the next page of candidates."
  (interactive)
  (hazkey--move-page 1))

(defun hazkey-previous-page ()
  "Show the previous page of candidates."
  (interactive)
  (hazkey--move-page -1))

(defun hazkey--finish-commit (text live)
  "Finish committing all of the composing text by inserting TEXT.
LIVE is as in `hazkey--build-undo-last-commit'. The server waits for the
next composing text before it learns from this, in case it is undone."
  (let ((start (point)))
    (hazkey--insert text)
    (setq hazkey--last-commit
          ;; Filling may have changed it.
          (and (equal (buffer-substring-no-properties start (point)) text)
               (list (current-buffer) (buffer-chars-modified-tick)
                     start (point) text live)))))

(defun hazkey--undoable-p ()
  "Return non-nil if the last commit can be undone.
It must have been the last thing to happen in the current buffer."
  (pcase hazkey--last-commit
    (`(,buffer ,tick ,_start ,end . ,_)
     (and (eq buffer (current-buffer))
          (= tick (buffer-chars-modified-tick))
          (= end (point))
          (not (hazkey--composing-p))
          (process-live-p hazkey--process)))))

(defun hazkey-undo-commit ()
  "Go back to composing the text just committed."
  (interactive "*")
  (unless (hazkey--undoable-p)
    (user-error "No commit to undo"))
  (pcase-let ((`(,_buffer ,_tick ,start ,end ,text ,live) hazkey--last-commit))
    (setq hazkey--last-commit nil)
    (when (eq (plist-get (hazkey--req-undo-last-commit text live) :status)
              hazkey--status-success)
      (delete-region start end)
      (hazkey--preedit-init)
      ;; The cursor may not have been at the end.
      (setq hazkey--cursor 0)
      (hazkey--preedit-update))))

(defun hazkey--commit-candidate (index)
  "Commit candidate INDEX. If it covers only the beginning of the reading,
keep composing the rest and show the candidates for it."
  (let* ((text (plist-get (nth index hazkey--candidates) :text))
         (resp (hazkey--req-commit hazkey--commit-candidate index text)))
    (if (not (eq (plist-get resp :status) hazkey--status-success))
        (progn
          (hazkey--candidates-dismiss)
          (hazkey--preedit-update))
      (hazkey--clean-up-changes-on-buffer)
      (if (plist-get resp :full-commit)
          (hazkey--finish-commit text nil)
        (hazkey--insert text)
        ;; What was just committed is now context for the rest.
        (hazkey--req-set-context)
        (hazkey--preedit-update)
        (when (hazkey--composing-p)
          (hazkey-show-candidates))))))

(defun hazkey--commit-preedit ()
  "Commit the text shown in the preedit, converted or not."
  (let* ((text hazkey--preedit-text)
         (live hazkey--live-index)
         ;; Tell the server which candidate this was so that it can learn from
         ;; it. Whatever it answers, insert what the user saw and confirmed.
         (resp (if live
                   (hazkey--req-commit hazkey--commit-live live text)
                 (hazkey--req-commit hazkey--commit-raw -1 text))))
    (hazkey--clean-up-changes-on-buffer)
    (if (plist-get resp :full-commit)
        (hazkey--finish-commit text (and live t))
      (hazkey--insert text)
      (hazkey--req-new-composing-text))))

(defun hazkey-select-candidate-by-digit ()
  "Pick the Nth candidate for the digit that invoked this command, or
treat the digit as ordinary input if no candidate list is showing."
  (interactive)
  (let ((digit (- last-command-event ?0)))
    (if (and hazkey--candidates (<= 1 digit (length hazkey--candidates)))
        (hazkey--commit-candidate (1- digit))
      (hazkey-input-char))))

(defconst hazkey--keypad-chars
  (append '((kp-decimal . ?.) (kp-add . ?+) (kp-subtract . ?-) (kp-multiply . ?*)
            (kp-divide . ?/) (kp-equal . ?=) (kp-separator . ?,))
          (cl-loop for c from ?0 to ?9
                   collect (cons (intern (format "kp-%c" c)) c)))
  "Alist from the events of the keypad's keys to the characters on them.")

(defun hazkey-keypad-char ()
  "Input the character on the keypad key that invoked this command.
Its width, and whether it takes part in conversion at all, follow the
keypad setting in Hazkey Community's settings window."
  (interactive)
  (let* ((char (cdr (assq last-command-event hazkey--keypad-chars)))
         (last-command-event char))
    (if (and hazkey--candidates (<= ?1 char ?9))
        (hazkey-select-candidate-by-digit)
      (pcase (hazkey--keypad-mode)
        ('half (hazkey-input-char t))
        ('full (let ((last-command-event (+ char (- ?！ ?!))))
                 (hazkey-input-char t)))
        (_ (hazkey--commit-all)
           (self-insert-command 1))))))

(defun hazkey-space ()
  "Convert if composing; otherwise insert a space.
It is full-width or half-width as set in Hazkey Community's settings
window. Use `hazkey-halfwidth-space' to always get a half-width one."
  (interactive)
  (if (hazkey--composing-p)
      (hazkey-show-candidates)
    (let ((command (let ((hazkey-mode nil)) (key-binding " ")))
          text)
      ;; Leave it alone where it does something else than insert a space.
      (when (memq command '(self-insert-command org-self-insert-command))
        (hazkey--start-composing)
        (hazkey--req-input-char " ")
        (setq text (plist-get (hazkey--req-get-composing-string) :text))
        (hazkey--req-new-composing-text))
      (if (member text '(nil "" " "))
          (when command (call-interactively command))
        (insert text)))))

(defun hazkey-halfwidth-space ()
  "Insert a half-width space, into the composing text if there is any."
  (interactive)
  (let ((last-command-event ?\s))
    (if (hazkey--composing-p)
        (hazkey-input-char t)
      (self-insert-command 1))))

(defun hazkey--convert-char-type (char-type)
  "Show the whole composing text as CHAR-TYPE in the preedit."
  (when (hazkey--composing-p)
    (hazkey--candidates-dismiss)
    (hazkey--move-cursor-to-end)
    (let ((text (plist-get (hazkey--req-get-composing-string
                            char-type hazkey--preedit-text)
                           :text)))
      (if (string-empty-p (or text ""))
          (hazkey--preedit-update)
        (setq hazkey--preedit-text text
              hazkey--live-index nil
              hazkey--char-type-converted t)
        (hazkey--preedit-draw
         (propertize text 'face 'hazkey-preedit-selected-face))))))

(defun hazkey-convert-to-hiragana ()
  "Convert the composing text to hiragana."
  (interactive)
  (hazkey--convert-char-type hazkey--hiragana))

(defun hazkey-convert-to-katakana ()
  "Convert the composing text to katakana."
  (interactive)
  (hazkey--convert-char-type hazkey--katakana-full))

(defun hazkey-convert-to-halfwidth-katakana ()
  "Convert the composing text to half-width katakana."
  (interactive)
  (hazkey--convert-char-type hazkey--katakana-half))

(defun hazkey-convert-to-fullwidth-alphabet ()
  "Convert the composing text to the letters typed, in full width.
Repeat to switch between lower case, upper case and capitalized."
  (interactive)
  (hazkey--convert-char-type hazkey--alphabet-full))

(defun hazkey-convert-to-alphabet ()
  "Convert the composing text to the letters typed.
Repeat to switch between lower case, upper case and capitalized."
  (interactive)
  (hazkey--convert-char-type hazkey--alphabet-half))

(defun hazkey-commit ()
  "Confirm the highlighted candidate if a candidate list is showing,
otherwise confirm the preedit as shown, otherwise a plain newline."
  (interactive)
  (cond
   (hazkey--candidates (hazkey--commit-candidate hazkey--candidate-index))
   ((hazkey--composing-p) (hazkey--commit-preedit))
   (t (newline))))

(defun hazkey--commit-all ()
  "Commit the whole composing text, if any."
  (when (hazkey--composing-p)
    (hazkey-commit))
  ;; If the candidate covered only the beginning of the reading, the rest
  ;; is still composing; commit that as it is.
  (when (hazkey--composing-p)
    (hazkey--candidates-dismiss)
    (hazkey--preedit-update)
    (hazkey--commit-preedit)))

(defun hazkey-cancel ()
  "Abandon the current composing text and/or candidate list."
  (interactive)
  (let ((composing (hazkey--composing-p)))
    (hazkey--clean-up-changes-on-buffer)
    ;; Don't start a server just for this, nor disturb what another buffer
    ;; may be composing.
    (when (and composing (process-live-p hazkey--process))
      (hazkey--req-new-composing-text))))

;; Typing replaces the region in `delete-selection-mode'.
(dolist (command '(hazkey-input-char hazkey-select-candidate-by-digit
                   hazkey-keypad-char hazkey-space hazkey-halfwidth-space))
  (put command 'delete-selection t))

;;; Minor mode

(defun hazkey--key-when (predicate command)
  "Return a key binding for COMMAND that is only active if PREDICATE holds,
so that the key keeps its usual meaning otherwise."
  `(menu-item "" ,command
              :filter ,(lambda (cmd) (and (funcall predicate) cmd))))

(defvar hazkey-mode-map
  (let ((map (make-sparse-keymap)))
    ;; Every printable ASCII character is input, including punctuation, as
    ;; in fcitx5-hazkey. Digits also choose from the candidate list.
    (cl-loop for c from ?! to ?~
             do (define-key map (vector c)
                            (if (<= ?0 c ?9)
                                #'hazkey-select-candidate-by-digit
                              #'hazkey-input-char)))
    (pcase-dolist (`(,key . ,command)
                   '(("DEL" . hazkey-delete-backward)
                     ("TAB" . hazkey-show-candidates)
                     ("RET" . hazkey-commit)
                     ("C-g" . hazkey-cancel)
                     ("C-n" . hazkey-next-candidate)
                     ("C-p" . hazkey-previous-candidate)
                     ("<down>" . hazkey-next-candidate)
                     ("<up>" . hazkey-previous-candidate)
                     ("<left>" . hazkey-backward)
                     ("C-b" . hazkey-backward)
                     ("<right>" . hazkey-forward)
                     ("C-f" . hazkey-forward)
                     ("<home>" . hazkey-beginning)
                     ("C-a" . hazkey-beginning)
                     ("<end>" . hazkey-end)
                     ("C-e" . hazkey-end)
                     ("<delete>" . hazkey-delete-forward)
                     ("<deletechar>" . hazkey-delete-forward)
                     ("C-d" . hazkey-delete-forward)
                     ("S-<left>" . hazkey-shrink-clause)
                     ("S-<right>" . hazkey-extend-clause)
                     ("<f6>" . hazkey-convert-to-hiragana)
                     ("<f7>" . hazkey-convert-to-katakana)
                     ("<f8>" . hazkey-convert-to-halfwidth-katakana)
                     ("<f9>" . hazkey-convert-to-fullwidth-alphabet)
                     ("<f10>" . hazkey-convert-to-alphabet)))
      (define-key map (kbd key)
                  (hazkey--key-when #'hazkey--composing-p command)))
    (pcase-dolist (`(,key . ,command)
                   '(("<next>" . hazkey-next-page)
                     ("C-v" . hazkey-next-page)
                     ("<prior>" . hazkey-previous-page)
                     ("M-v" . hazkey-previous-page)))
      (define-key map (kbd key)
                  (hazkey--key-when (lambda () hazkey--candidates) command)))
    ;; The default key in fcitx5-hazkey.
    (define-key map (kbd "C-M-u")
                (hazkey--key-when #'hazkey--undoable-p #'hazkey-undo-commit))
    (define-key map (kbd "SPC") #'hazkey-space)
    (define-key map (kbd "S-SPC") #'hazkey-halfwidth-space)
    (pcase-dolist (`(,key . ,_) hazkey--keypad-chars)
      (define-key map (vector key) #'hazkey-keypad-char))
    map)
  "Keymap active while `hazkey-mode' is enabled.")

(defconst hazkey--input-method "japanese-hazkey")

(defvar hazkey--switching-input-method nil
  "Non-nil while Emacs is turning our input method on or off, as opposed
to `hazkey-mode' being toggled directly.")

;;;###autoload
(define-minor-mode hazkey-mode
  "Toggle hazkey native input in the current buffer.

While enabled, typed romaji is forwarded to hazkey-community-server
for conversion instead of being inserted directly.

This is the same as turning the input method \"japanese-hazkey\" on or
off; each keeps the other in step."
  ;; The input method's title is displayed in the mode line instead.
  :lighter nil
  :keymap hazkey-mode-map
  (if hazkey-mode
      (hazkey--ensure-server)
    (hazkey-cancel))
  (unless hazkey--switching-input-method
    (let ((ours (equal current-input-method hazkey--input-method)))
      (cond
       ((and hazkey-mode (not ours))
        (activate-input-method hazkey--input-method))
       ((and ours (not hazkey-mode))
        (deactivate-input-method))))))

;; Changing the major mode keeps the input method, so it has to keep this.
(put 'hazkey-mode 'permanent-local t)

;;;###autoload
(defun hazkey-on ()
  "Turn on `hazkey-mode' in the current buffer, if it is off."
  (interactive)
  (unless hazkey-mode
    (hazkey-mode 1)))

;;;###autoload
(defun hazkey-off ()
  "Turn off `hazkey-mode' in the current buffer, if it is on.
Unlike turning the mode off directly, which discards the composing text,
this first commits it (or the highlighted candidate) as `hazkey-commit'
does."
  (interactive)
  (when hazkey-mode
    (hazkey--commit-all)
    (hazkey-mode -1)))

;;;###autoload
(defun hazkey-activate-input-method (_name)
  "Turn on `hazkey-mode' as an input method; see `register-input-method'."
  (setq deactivate-current-input-method-function #'hazkey--deactivate-input-method)
  (let ((hazkey--switching-input-method t))
    (hazkey-on)))

(defun hazkey--deactivate-input-method ()
  (let ((hazkey--switching-input-method t))
    (hazkey-off)))

;;;###autoload
(register-input-method
 "japanese-hazkey" "Japanese" 'hazkey-activate-input-method "葉"
 "Japanese input with live conversion, using hazkey-community-server.")

;;;; Minibuffer

(defun hazkey--exit-minibuffer ()
  "Turn our input method off in the minibuffer being exited.
Emacs reuses its buffer, so it would still be on in the next one, even
one that isn't supposed to inherit the input method, such as M-x."
  (when hazkey-mode
    (hazkey-mode -1)))

(add-hook 'minibuffer-exit-hook #'hazkey--exit-minibuffer)

;;;; Incremental search

;; Isearch reads text from an input method in the minibuffer, by calling
;; `input-method-function' with the first key typed. We have no such
;; function, as we work through a keymap instead, so lend it one.

(defun hazkey--isearch-input (key)
  "Compose text starting with KEY in Isearch's minibuffer.
Return when it is committed or cancelled. It is inserted directly, so
there are no events to return to the caller."
  (let ((input-method-function nil)
        (last-command-event key)
        (done (lambda ()
                (unless (hazkey--composing-p)
                  (exit-recursive-edit)))))
    (call-interactively (or (key-binding (vector key)) #'self-insert-command))
    (when (hazkey--composing-p)
      (add-hook 'post-command-hook done t t)
      (unwind-protect
          (recursive-edit)
        (remove-hook 'post-command-hook done t))))
  nil)

(defun hazkey--isearch-update ()
  "Make Isearch use `hazkey--isearch-input' if our input method is on."
  (when (equal current-input-method hazkey--input-method)
    (setq isearch-input-method-function #'hazkey--isearch-input)))

(defun hazkey--isearch-setup-minibuffer ()
  (when (and (eq isearch-input-method-function #'hazkey--isearch-input)
             ;; `isearch-mode' is only set in the buffer being searched.
             (let ((window (minibuffer-selected-window)))
               (and window
                    (buffer-local-value 'isearch-mode (window-buffer window)))))
    (setq-local input-method-function #'hazkey--isearch-input)))

(defun hazkey--isearch-end ()
  ;; Isearch leaves its input method function behind in the buffer.
  (when (eq input-method-function #'hazkey--isearch-input)
    (kill-local-variable 'input-method-function)))

(add-hook 'isearch-update-post-hook #'hazkey--isearch-update)
(add-hook 'minibuffer-setup-hook #'hazkey--isearch-setup-minibuffer)
(add-hook 'isearch-mode-end-hook #'hazkey--isearch-end)

(provide 'hazkey)

;;; hazkey.el ends here

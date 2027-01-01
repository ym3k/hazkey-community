;;; hazkey-test.el --- Tests for hazkey.el -*- lexical-binding: t -*-

;;; Commentary:

;; Run from the top of the repository with
;;
;;   emacs -Q --batch -L emacs -l hazkey-test -f ert-run-tests-batch-and-exit
;;
;; This starts a server of its own, with default settings, no learning data
;; and no neural model, so it neither needs nor affects the one in use.  Set
;; HAZKEY_TEST_SERVER to test with another executable than the installed one.
;;
;; The candidate box isn't covered: in batch mode there is no display to draw
;; it on, and the plain list is shown instead.

;;; Code:

(require 'ert)
(require 'hazkey)

;;;; Server

(defvar hazkey-test--directory
  ;; The path of a socket can't be long, so don't use a deep TMPDIR.
  (let ((temporary-file-directory "/tmp/"))
    (make-temp-file "hazkey-test-" t)))

(dolist (variable '("HOME" "XDG_RUNTIME_DIR" "XDG_CONFIG_HOME" "XDG_DATA_HOME"
                    "XDG_STATE_HOME" "XDG_CACHE_HOME"))
  (setenv variable hazkey-test--directory))

(when-let* ((server (getenv "HAZKEY_TEST_SERVER")))
  (setq hazkey-server-executable (expand-file-name server)))

(defun hazkey-test--stop-server ()
  (let ((lock (concat (file-name-sans-extension (hazkey--socket-path)) ".lock")))
    (when (file-exists-p lock)
      (with-temp-buffer
        (insert-file-contents lock)
        (let ((pid (string-to-number (buffer-string))))
          (when (> pid 0)
            (signal-process pid 'TERM)
            ;; It saves its data on exit.
            (with-timeout (5)
              (while (process-attributes pid)
                (sleep-for 0.05))))))))
  (delete-directory hazkey-test--directory t))

(add-hook 'kill-emacs-hook #'hazkey-test--stop-server)

;;;; Helpers

(defmacro hazkey-test--with-buffer (text &rest body)
  "Evaluate BODY in a selected buffer containing TEXT, with our mode on.
Point is at the | in TEXT, or at its end."
  (declare (indent 1))
  `(let ((buffer (generate-new-buffer "hazkey-test")))
     (unwind-protect
         (save-window-excursion
           (switch-to-buffer buffer)
           (insert ,text)
           (when (search-backward "|" nil t)
             (delete-char 1))
           (hazkey-on)
           ,@body)
       (when (buffer-live-p buffer)
         (with-current-buffer buffer
           (setq buffer-read-only nil)
           (hazkey-cancel)
           (set-buffer-modified-p nil))
         (kill-buffer buffer)))))

(defun hazkey-test--type (&rest keys)
  "Type KEYS, each in the syntax of `kbd' if a vector, else literally."
  (dolist (key keys)
    (execute-kbd-macro (if (vectorp key) (kbd (aref key 0)) key))))

(defun hazkey-test--text ()
  (buffer-substring-no-properties (point-min) (point-max)))

(defun hazkey-test--convert (&rest keys)
  "Return what typing KEYS and then RET inserts."
  (hazkey-test--with-buffer ""
    (apply #'hazkey-test--type keys)
    (hazkey-test--type ["RET"])
    (hazkey-test--text)))

;;;; Protocol

(ert-deftest hazkey-test-varint ()
  (dolist (n '(0 1 127 128 300 65535 4294967296))
    (let ((bytes (hazkey--pb-encode-varint n)))
      (should (equal (hazkey--pb-decode-varint bytes 0)
                     (cons n (length bytes)))))))

(ert-deftest hazkey-test-negative-int32 ()
  (let ((fields (hazkey--pb-parse (hazkey--pb-int32-field 3 -1))))
    (should (= (hazkey--pb-get-int32 fields 3) -1))
    (should (= (hazkey--pb-get-int32 fields 4) 0))))

(ert-deftest hazkey-test-string-field ()
  (let ((fields (hazkey--pb-parse (concat (hazkey--pb-string-field 1 "日本語")
                                          (hazkey--pb-string-field 1 "二つ目")))))
    (should (equal (hazkey--pb-get-string fields 1) "日本語"))
    (should (= (length (alist-get 1 fields)) 2))))

;;;; Input and conversion

(ert-deftest hazkey-test-live-conversion ()
  (should (equal (hazkey-test--convert "nihongo") "日本語"))
  (let ((hazkey-live-conversion nil))
    (should (equal (hazkey-test--convert "nihongo") "にほんご"))))

(ert-deftest hazkey-test-cancel ()
  (hazkey-test--with-buffer "前|後"
    (hazkey-test--type "nihongo" ["C-g"])
    (should-not (hazkey--composing-p))
    (should (equal (hazkey-test--text) "前後"))
    (should (= (point) 2))))

(ert-deftest hazkey-test-delete-backward ()
  (hazkey-test--with-buffer ""
    (hazkey-test--type "ai" ["DEL"])
    (should (equal hazkey--preedit-text "あ"))
    (hazkey-test--type ["DEL"])
    (should-not (hazkey--composing-p))
    (should (equal (hazkey-test--text) ""))))

(ert-deftest hazkey-test-number-separators ()
  ;; By default, digits are full-width, except on the keypad.
  (should (equal (hazkey-test--convert "3.1") "３。１"))
  (should (equal (hazkey-test--convert ["<kp-3>"] "." ["<kp-1>"]) "3.1"))
  (should (equal (hazkey-test--convert ["<kp-1>"] "," ["<kp-0>"]) "1,0"))
  (should (equal (hazkey-test--convert "kotaeha" ["<kp-3>"] ".") "答えは3。")))

(ert-deftest hazkey-test-char-types ()
  (should (equal (hazkey-test--convert "hazukii" ["<f6>"]) "はずきい"))
  (should (equal (hazkey-test--convert "hazukii" ["<f7>"]) "ハズキイ"))
  (should (equal (hazkey-test--convert "hazukii" ["<f8>"]) "ﾊｽﾞｷｲ"))
  (should (equal (hazkey-test--convert "emacs" ["<f9>"]) "ｅｍａｃｓ"))
  (should (equal (hazkey-test--convert "emacs" ["<f10>"]) "emacs")))

(ert-deftest hazkey-test-typing-commits-char-type ()
  (hazkey-test--with-buffer ""
    (hazkey-test--type "emacs" ["<f10>"] "ai")
    (should (equal hazkey--preedit-text "あい"))
    (hazkey-test--type ["RET"])
    (should (equal (hazkey-test--text) "emacsあい"))))

(ert-deftest hazkey-test-candidates ()
  (hazkey-test--with-buffer ""
    (hazkey-test--type "nihongo" ["SPC"])
    (should hazkey--candidates)
    (let ((second (plist-get (nth 1 hazkey--candidates) :text)))
      (hazkey-test--type ["C-n"])
      (should (= hazkey--candidate-index 1))
      (hazkey-test--type ["C-p"])
      (should (= hazkey--candidate-index 0))
      (hazkey-test--type "2")
      (should (string-prefix-p second (hazkey-test--text))))))

(ert-deftest hazkey-test-first-clause ()
  (let ((candidates (mapcar (pcase-lambda (`(,text ,rest))
                              (list :text text :sub-hiragana rest))
                            '(("新製品の開発" "") ("新製品の" "かいはつ")
                              ("新製品" "のかいはつ") ("新" "せいひんのかいはつ")))))
    (should (equal (plist-get (hazkey--first-clause candidates) :text)
                   "新製品の"))))

(ert-deftest hazkey-test-clauses ()
  (hazkey-test--with-buffer ""
    (cl-flet ((rest-length ()
                (length (plist-get (car hazkey--candidates) :sub-hiragana))))
      ;; From the end, go back to the first clause.
      (hazkey-test--type "shinseihinnnokaihatsu" ["S-<right>"])
      (let ((first (rest-length)))
        (should (> first 0))
        (hazkey-test--type ["S-<left>"])
        (should (= (rest-length) (1+ first)))
        (hazkey-test--type ["S-<right>"])
        (should (= (rest-length) first)))
      ;; Committing it leaves the rest to be converted.
      (let ((clause (plist-get (car hazkey--candidates) :text)))
        (hazkey-test--type ["RET"])
        (should (string-prefix-p clause (hazkey-test--text)))
        (should (hazkey--composing-p))
        (should hazkey--candidates)
        (hazkey-test--type ["RET"])
        (should-not (hazkey--composing-p))
        (should (equal (hazkey-test--text) "新製品の開発"))))))

(ert-deftest hazkey-test-space ()
  (hazkey-test--with-buffer ""
    (hazkey-test--type ["SPC"] ["S-SPC"])
    (should (equal (hazkey-test--text) "　 "))))

(ert-deftest hazkey-test-context ()
  (let (sent)
    (cl-letf* ((build (symbol-function 'hazkey--build-set-context))
               ((symbol-function 'hazkey--build-set-context)
                (lambda (text cursor)
                  (setq sent (list text cursor))
                  (funcall build text cursor))))
      (hazkey-test--with-buffer "前の文。|後の文。"
        (hazkey-test--type "ai")
        (should (equal sent '("前の文。後の文。" 4))))
      (hazkey-test--with-buffer (string ?あ #x3fff80 #xd800 ?い)
        (hazkey-test--type "ai")
        (should (equal sent '("あ  い" 4)))
        (should (equal hazkey--preedit-text "あい")))
      (hazkey-test--with-buffer (make-string 1000 ?あ)
        (hazkey-test--type "ai")
        (should (= (cadr sent) hazkey--context-length))))))

;;;; Moving the cursor

(ert-deftest hazkey-test-cursor ()
  (hazkey-test--with-buffer "前|後"
    (hazkey-test--type "nihongo" ["<left>"])
    ;; Live conversion is suspended.
    (should (equal hazkey--preedit-text "にほんご"))
    (should (= hazkey--cursor 3))
    (should (= (point) hazkey--preedit-point-origin))
    (let ((shown (overlay-get hazkey--preedit-overlay 'display)))
      (should (equal (text-property-any 0 (length shown) 'cursor t shown) 3)))
    (hazkey-test--type ["C-a"] "a")
    (should (equal hazkey--preedit-text "あにほんご"))
    (should (= hazkey--cursor 1))
    (hazkey-test--type ["DEL"] ["C-d"] ["C-f"])
    (should (equal hazkey--preedit-text "ほんご"))
    (should (= hazkey--cursor 1))
    (hazkey-test--type ["RET"])
    (should (equal (hazkey-test--text) "前ほんご後"))))

(ert-deftest hazkey-test-cursor-back-at-end ()
  (dolist (keys '(["<right>"] ["C-e"] ["<end>"]))
    (hazkey-test--with-buffer ""
      (hazkey-test--type "nihongo" ["<left>"] keys)
      (should-not hazkey--cursor)
      (should (equal hazkey--preedit-text "日本語"))
      (should (= (point) (1+ hazkey--preedit-point-origin))))))

(ert-deftest hazkey-test-convert-from-middle ()
  (should (equal (hazkey-test--convert "nihongo" ["C-a"] ["SPC"]) "日本語"))
  (should (equal (hazkey-test--convert "nihongo" ["C-a"] ["<f7>"]) "ニホンゴ"))
  (should (equal (hazkey-test--convert "nihongo" ["C-a"] ["S-<left>"] ["C-g"])
                 "\n")))

(ert-deftest hazkey-test-number-separator-in-middle ()
  (should (equal (hazkey-test--convert ["<kp-3>"] "." "en" ["C-b"] ["C-b"]
                                       ["<kp-1>"])
                 "3.1えn")))

(ert-deftest hazkey-test-pages ()
  (let ((hazkey-candidates-per-page 3))
    (hazkey-test--with-buffer ""
      (hazkey-test--type "kisha" ["SPC"])
      (let ((last-page (* 3 (/ (1- (length hazkey--candidates)) 3))))
        (should (> last-page 3))
        (hazkey-test--type ["C-n"] ["<right>"])
        (should (= hazkey--candidate-index 3))
        (hazkey-test--type ["<prior>"])
        (should (= hazkey--candidate-index 0))
        (hazkey-test--type ["<left>"])
        (should (= hazkey--candidate-index last-page))
        (hazkey-test--type ["C-v"])
        (should (= hazkey--candidate-index 0))))))

;;;; Undoing a commit

(ert-deftest hazkey-test-undo-commit ()
  (hazkey-test--with-buffer "前|後"
    (hazkey-test--type "nihongo" ["RET"] ["C-M-u"])
    (should (hazkey--composing-p))
    (should (equal hazkey--preedit-text "日本語"))
    (hazkey-test--type ["DEL"] "go" ["RET"])
    (should (equal (hazkey-test--text) "前日本語後"))
    (hazkey-test--type ["C-M-u"] ["C-g"])
    (should (equal (hazkey-test--text) "前後"))))

(ert-deftest hazkey-test-undo-candidate ()
  (hazkey-test--with-buffer ""
    (hazkey-test--type "kisha" ["SPC"] ["C-n"] ["RET"] ["C-M-u"])
    (should (hazkey--composing-p))
    (hazkey-test--type ["<f6>"] ["RET"])
    (should (equal (hazkey-test--text) "きしゃ"))))

(ert-deftest hazkey-test-not-undoable ()
  "The key must keep its usual meaning unless a commit was just made."
  (hazkey-test--with-buffer "文"
    (should-not (hazkey--undoable-p))
    (hazkey-test--type "nihongo" ["RET"])
    (should (eq (key-binding (kbd "C-M-u")) #'hazkey-undo-commit))
    (hazkey-test--type ["<left>"])
    (should-not (eq (key-binding (kbd "C-M-u")) #'hazkey-undo-commit))
    (hazkey-test--type ["<right>"] ["DEL"])
    (should-not (hazkey--undoable-p))
    (should-error (hazkey-undo-commit) :type 'user-error)
    (should (equal (hazkey-test--text) "文日本"))))

;;;; Turning it on and off

(ert-deftest hazkey-test-input-method ()
  (hazkey-test--with-buffer ""
    (should (equal current-input-method "japanese-hazkey"))
    (deactivate-input-method)
    (should-not hazkey-mode)
    (activate-input-method "japanese-hazkey")
    (should hazkey-mode)
    (hazkey-test--type "nihongo")
    (hazkey-off)
    (should-not current-input-method)
    (should (equal (hazkey-test--text) "日本語"))))

;;;; Other commands while composing

(ert-deftest hazkey-test-save-while-composing ()
  (let ((file (make-temp-file "hazkey-test-")))
    (unwind-protect
        (dolist (save (list (lambda () (hazkey-test--type ["C-x C-s"]))
                            ;; Not as a command, like `auto-save-visited-mode'.
                            (lambda () (save-buffer))))
          (hazkey-test--with-buffer "本文"
            (set-visited-file-name file t)
            (hazkey-test--type "nihongo")
            (let ((inhibit-message t)
                  (make-backup-files nil))
              (set-buffer-modified-p t)
              (funcall save))
            (should-not (hazkey--composing-p))
            (should (equal (with-temp-buffer
                             (insert-file-contents file)
                             (buffer-string))
                           "本文日本語"))))
      (delete-file file))))

(ert-deftest hazkey-test-motion-while-composing ()
  (hazkey-test--with-buffer "前|後"
    (hazkey-test--type "nihongo" ["M-<"])
    (should-not (hazkey--composing-p))
    (should (equal (hazkey-test--text) "前日本語後"))
    (should (= (point) 1))))

(ert-deftest hazkey-test-command-while-choosing ()
  "The reading left over by the candidate must not be lost."
  (hazkey-test--with-buffer ""
    (hazkey-test--type "shinseihinnnokaihatsu" ["S-<right>"] ["M-<"])
    (should-not (hazkey--composing-p))
    (should (equal (hazkey-test--text) "新製品の開発"))))

(ert-deftest hazkey-test-unbound-key-while-composing ()
  (hazkey-test--with-buffer ""
    (hazkey-test--type "nihongo")
    (let ((this-command 'undefined))
      (run-hooks 'pre-command-hook))
    (should (hazkey--composing-p))))

(ert-deftest hazkey-test-two-buffers ()
  (hazkey-test--with-buffer ""
    (let ((first (current-buffer)))
      (hazkey-test--type "nihongo")
      ;; Not by a command, so nothing was committed yet.
      (hazkey-test--with-buffer ""
        (should (buffer-local-value 'hazkey--preedit-in-session-flag first))
        (hazkey-test--type "eigo")
        (should (equal hazkey--preedit-text "英語"))
        (should (equal (with-current-buffer first (hazkey-test--text)) "日本語"))))
    (should-not (hazkey--composing-p))))

(ert-deftest hazkey-test-killed-buffer ()
  (hazkey-test--with-buffer ""
    (hazkey-test--type "nihongo")
    (set-buffer-modified-p nil)
    (kill-buffer))
  (should (equal (hazkey-test--convert "eigo") "英語")))

(ert-deftest hazkey-test-read-only ()
  (hazkey-test--with-buffer "元"
    (setq buffer-read-only t)
    (should-error (hazkey-test--type "a") :type 'buffer-read-only)
    (setq buffer-read-only nil)
    (hazkey-test--type "i")
    (should (equal hazkey--preedit-text "い"))))

(ert-deftest hazkey-test-lost-connection ()
  (hazkey-test--with-buffer ""
    (hazkey-test--type "nihongo")
    (delete-process hazkey--process)
    (hazkey-test--type "eigo")
    (should (equal hazkey--preedit-text "英語"))
    (hazkey-test--type ["RET"])
    (should (equal (hazkey-test--text) "日本語英語"))))

(ert-deftest hazkey-test-delete-selection ()
  (let ((mode delete-selection-mode))
    (unwind-protect
        (hazkey-test--with-buffer "|消す文"
          (delete-selection-mode 1)
          (transient-mark-mode 1)
          (push-mark (+ (point) 2) t t)
          (hazkey-test--type "ai" ["RET"])
          (should (equal (hazkey-test--text) "あい文")))
      (delete-selection-mode (if mode 1 -1)))))

(ert-deftest hazkey-test-auto-fill ()
  (hazkey-test--with-buffer ""
    (setq fill-column 20)
    (auto-fill-mode 1)
    (dotimes (_ 6)
      (hazkey-test--type "nihongo" ["RET"]))
    (should (equal (replace-regexp-in-string "\n" "" (hazkey-test--text))
                   (apply #'concat (make-list 6 "日本語"))))
    (goto-char (point-min))
    (while (not (eobp))
      (end-of-line)
      (should (<= (current-column) 20))
      (forward-line))))

(provide 'hazkey-test)

;;; hazkey-test.el ends here

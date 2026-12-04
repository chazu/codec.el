;;; codec-test.el --- Tests for codec -*- lexical-binding: t; -*-

;; Copyright (C) 2026 Chaz Straney

;; SPDX-License-Identifier: GPL-3.0-or-later

;;; Commentary:

;; ERT tests for codec.el.  They need neither agent-shell, a microphone,
;; a Whisper model nor audio: test/fake-listener.sh stands in for the
;; listener, test/fake-tts.sh for say, Piper and the audio player, and
;; the agent-shell functions are stubbed.

;;; Code:

(require 'cl-lib)
(require 'ert)
(require 'codec)

(unless (fboundp 'agent-shell-mode)
  (define-derived-mode agent-shell-mode fundamental-mode "Agent-Shell"
    "Stand-in for agent-shell's major mode."))

(defconst codec-test--directory
  (file-name-directory (or load-file-name buffer-file-name)))

(defvar codec-test--sent nil "The `agent-shell-insert' calls, newest first.")
(defvar codec-test--subscriptions nil
  "The `agent-shell-subscribe-to' calls, as (TOKEN BUFFER EVENT FUNCTION).")
(defvar codec-test--unsubscribed nil "Tokens given to `agent-shell-unsubscribe'.")
(defvar codec-test--busy nil "What the stubbed `shell-maker-busy' returns.")
(defvar codec-test--messages nil "Messages shown, newest first.")
(defvar codec-test--commands nil "Commands sent to the listener, newest first.")
(defvar codec-test--tts-log nil "The file where test/fake-tts.sh logs its runs.")

(defun codec-test--wait-for (predicate &optional timeout)
  "Wait up to TIMEOUT seconds for PREDICATE to return non-nil."
  (let ((deadline (+ (float-time) (or timeout 5))))
    (while (and (not (funcall predicate)) (< (float-time) deadline))
      (accept-process-output nil 0.02))
    (funcall predicate)))

(defun codec-test--fire (buffer event &optional data)
  "Deliver agent-shell EVENT with DATA in BUFFER to its subscribers."
  (dolist (sub codec-test--subscriptions)
    (pcase-let ((`(,token ,sub-buffer ,sub-event ,function) sub))
      (when (and (eq sub-buffer buffer) (eq sub-event event)
                 (not (memq token codec-test--unsubscribed)))
        (funcall function `((:data . ,data) (:event . ,event)))))))

(defun codec-test--sent-texts ()
  "Return the texts sent to agent-shell, oldest first."
  (mapcar (lambda (call) (plist-get call :text))
          (seq-filter (lambda (call) (plist-get call :submit))
                      (reverse codec-test--sent))))

(defun codec-test--held-inserts ()
  "Return the texts put in the prompt without sending, oldest first."
  (mapcar (lambda (call) (plist-get call :text))
          (seq-remove (lambda (call) (plist-get call :submit))
                      (reverse codec-test--sent))))

(defmacro codec-test--with-env (&rest body)
  "Run BODY with stubs, the fake listener, and a clean `codec-mode'."
  (declare (indent 0) (debug t))
  `(let ((codec-test--sent nil)
         (codec-test--subscriptions nil)
         (codec-test--unsubscribed nil)
         (codec-test--busy nil)
         (codec-test--messages nil)
         (codec-listener-command
          (list "sh" (expand-file-name "fake-listener.sh" codec-test--directory)))
         (codec-listener-directory codec-test--directory)
         (codec-shutdown-timeout 3)
         (codec-queue-retry-interval 0.05)
         (codec-hold-phrases '("hold please"))
         (codec-send-trigger 'silence)
         (codec-send-phrases '("send it"))
         (codec-after-send-functions nil)
         (codec-pedal-repeat-guard nil)
         (codec-capture 'continuous)
         (codec-pedal-action 'mode)
         (codec-push-to-talk-max-hold nil)
         (codec--push-to-talk-timer nil)
         (codec-media-pause-function nil)
         (codec-media-resume-function nil)
         (codec-media-pause-for '(speaking capturing))
         (codec-media-spotify-program
          (expand-file-name "fake-osascript.sh" codec-test--directory))
         (codec--media-reasons nil)
         (codec--media-paused nil)
         (codec--media-error-shown nil)
         ;; Resume at once, as the old music tests expect.
         (codec-media-resume-delay 0)
         (codec--media-resume-timer nil)
         (codec--media-resumed-at nil)
         (codec--media-spotify-check-delay 0.05)
         (codec--media-spotify-check-timer nil)
         (kill-emacs-hook nil)
         (codec--pedal-times nil)
         (codec-test--commands nil)
         (codec-test--tts-log (make-temp-file "codec-tts-log"))
         (codec-tts-backend 'say)
         (codec-say-program (expand-file-name "fake-tts.sh" codec-test--directory))
         (codec-say-voice nil)
         (codec-say-rate nil)
         (codec-spoken-max-chars 400)
         (codec-no-summary-text "Reply ready.")
         (codec-hide-spoken nil)
         (codec-target-policy (quote fixed))
         (codec-spoken-position 'top)
         (codec-voice-preamble nil)
         (process-environment process-environment)
         (original-send (symbol-function 'codec--send))
         (counter 0)
         (buffers-before (buffer-list)))
     (ignore counter)
     (setenv "CODEC_FAKE_TTS_LOG" codec-test--tts-log)
     (cl-letf (((symbol-function 'agent-shell-insert)
                (cl-function
                 (lambda (&rest args &key text submit shell-buffer
                                &allow-other-keys)
                   (push args codec-test--sent)
                   ;; Like agent-shell: an unsent insert goes at the end
                   ;; of the prompt, after a blank line.
                   (unless submit
                     (with-current-buffer shell-buffer
                       (let ((start (point-max)))
                         (goto-char start)
                         (insert "\n\n" text)
                         `((:buffer . ,shell-buffer)
                           (:start . ,start)
                           (:end . ,(point)))))))))
               ((symbol-function 'agent-shell-subscribe-to)
                (cl-function
                 (lambda (&key shell-buffer event on-event)
                   (push (list (cl-incf counter) shell-buffer event on-event)
                         codec-test--subscriptions)
                   counter)))
               ((symbol-function 'agent-shell-unsubscribe)
                (cl-function
                 (lambda (&key subscription)
                   (push subscription codec-test--unsubscribed))))
               ((symbol-function 'shell-maker-busy)
                (lambda () codec-test--busy))
               ((symbol-function 'codec--send)
                (lambda (command)
                  (push command codec-test--commands)
                  (funcall original-send command)))
               ((symbol-function 'message)
                (lambda (format-string &rest args)
                  (when format-string
                    (push (apply #'format-message format-string args)
                          codec-test--messages)))))
       (unwind-protect
           (progn ,@body)
         (codec-mode -1)
         (codec--reset-speech)
         ;; No timer may run after the test, with the real osascript.
         (dolist (timer (list codec--media-resume-timer
                              codec--media-spotify-check-timer
                              codec--push-to-talk-timer))
           (when timer
             (cancel-timer timer)))
         (delete-file codec-test--tts-log)
         (dolist (buffer (buffer-list))
           (unless (memq buffer buffers-before)
             (kill-buffer buffer)))))))

(defun codec-test--shell (name)
  "Return a new stand-in agent-shell buffer called NAME."
  (with-current-buffer (generate-new-buffer name)
    (agent-shell-mode)
    (current-buffer)))

(defun codec-test--start (&optional target)
  "Turn on `codec-mode' with TARGET current and wait for the listener."
  (with-current-buffer (or target (current-buffer))
    (codec-mode 1))
  (should (codec-test--wait-for (lambda () codec--ready))))

(defun codec-test--say (text)
  "Make the fake listener report TEXT as an utterance."
  (codec--send (concat "say " text)))

;;;; Wrapping

(ert-deftest codec-test-wrap-prepends-preamble-with-tags ()
  (let ((codec-voice-preamble "[voice] End with %ohi%c.  100%%.")
        (codec-spoken-open "<say>")
        (codec-spoken-close "</say>")
        (codec-preamble-position 'prepend))
    (should (equal (codec-wrap-transcript "run the tests")
                   "[voice] End with <say>hi</say>.  100%.\n\nrun the tests"))))

(ert-deftest codec-test-wrap-appends-preamble ()
  (let ((codec-voice-preamble "[voice] note")
        (codec-preamble-position 'append))
    (should (equal (codec-wrap-transcript "hello")
                   "hello\n\n[voice] note"))))

(ert-deftest codec-test-wrap-empty-preamble ()
  (let ((codec-voice-preamble ""))
    (should (equal (codec-wrap-transcript "hello") "hello"))))

(ert-deftest codec-test-preamble-follows-spoken-position ()
  (let ((codec-voice-preamble nil)
        (codec-preamble-position 'prepend))
    (let ((codec-spoken-position 'top))
      (should (string-match-p "Start with <spoken>"
                              (codec-wrap-transcript "x"))))
    (let ((codec-spoken-position 'bottom))
      (should (string-match-p "then end with <spoken>"
                              (codec-wrap-transcript "x"))))
    ;; The built-in texts are short, since every voice prompt has one.
    (let ((codec-spoken-position 'top))
      (should (equal (codec-wrap-transcript "x")
                     (concat "[voice] Start with <spoken>one or two plain "
                             "sentences: result, then next step</spoken>, "
                             "then answer in full. No code or markdown in "
                             "<spoken>. Transcript may have errors.\n\nx"))))
    (let ((codec-spoken-position 'bottom))
      (should (equal (codec-wrap-transcript "x")
                     (concat "[voice] Answer in full, then end with <spoken>"
                             "one or two plain sentences: result, then next "
                             "step</spoken>. No code or markdown in <spoken>. "
                             "Transcript may have errors.\n\nx"))))
    ;; A string of the user's own wins over both.
    (let ((codec-spoken-position 'bottom)
          (codec-voice-preamble "[voice] mine"))
      (should (equal (codec-wrap-transcript "x") "[voice] mine\n\nx")))))

(ert-deftest codec-test-default-preamble-names-the-tags ()
  (let ((text (codec-wrap-transcript "x")))
    (should (string-prefix-p "[voice] " text))
    (should (string-match-p (regexp-quote codec-spoken-open) text))
    (should (string-match-p (regexp-quote codec-spoken-close) text))
    (should (string-suffix-p "\n\nx" text))))

;;;; Sending

(ert-deftest codec-test-utterance-is-wrapped-and-sent ()
  (codec-test--with-env
    (let ((shell (codec-test--shell "*agent-shell a*"))
          (hooked nil))
      (add-hook 'codec-after-send-functions
                (lambda (buffer text) (push (list buffer text) hooked)))
      (codec-test--start shell)
      (codec-test--say "Run the tests.")
      (should (codec-test--wait-for (lambda () codec-test--sent)))
      (let ((call (car codec-test--sent)))
        (should (equal (plist-get call :text)
                       (codec-wrap-transcript "Run the tests.")))
        (should (eq (plist-get call :submit) t))
        (should (eq (plist-get call :no-focus) t))
        (should (eq (plist-get call :shell-buffer) shell)))
      (should (equal hooked (list (list shell "Run the tests.")))))))

(ert-deftest codec-test-utterances-queue-while-busy ()
  (codec-test--with-env
    (let ((shell (codec-test--shell "*agent-shell a*")))
      (codec-test--start shell)
      (setq codec-test--busy t)
      (codec--handle-utterance "first")
      (codec--handle-utterance "second")
      (should-not codec-test--sent)
      (should (equal codec--queue '("first" "second")))
      (should (member "codec: agent busy; queued 2 utterance(s)"
                      codec-test--messages))
      ;; Still busy: a completed turn sends nothing yet.
      (codec-test--fire shell 'turn-complete)
      (accept-process-output nil 0.05)
      (should-not codec-test--sent)
      (setq codec-test--busy nil)
      (codec-test--fire shell 'turn-complete)
      (should (codec-test--wait-for (lambda () codec-test--sent)))
      (should (equal (codec-test--sent-texts)
                     (list (codec-wrap-transcript "first\n\nsecond"))))
      (should-not codec--queue))))

;; agent-shell clears the busy flag before turn-complete, but a failed
;; turn ends with no turn-complete, so codec must check again later.
(ert-deftest codec-test-queue-sent-when-busy-clears-later ()
  (codec-test--with-env
    (let ((shell (codec-test--shell "*agent-shell a*"))
          (hooked 0))
      (add-hook 'codec-after-send-functions
                (lambda (&rest _) (cl-incf hooked)))
      (codec-test--start shell)
      (setq codec-test--busy t)
      (codec--handle-utterance "first")
      (codec--handle-utterance "second")
      (codec-test--fire shell 'turn-complete '((:stop-reason . "end_turn")))
      (accept-process-output nil 0.2)
      (should-not codec-test--sent)
      (should codec--flush-timer)
      ;; The busy flag clears with no event after it.
      (setq codec-test--busy nil)
      (should (codec-test--wait-for (lambda () codec-test--sent)))
      (should (equal (codec-test--sent-texts)
                     (list (codec-wrap-transcript "first\n\nsecond"))))
      (should (= hooked 1))
      (should-not codec--queue)
      (should-not codec--flush-timer)
      (let ((log (with-current-buffer codec-log-buffer (buffer-string))))
        (should (string-match-p "deferred 2 queued utterance(s)" log))
        (should (string-match-p "sent 2 utterance(s) to \\*agent-shell a\\*"
                                log))))))

(ert-deftest codec-test-queue-sent-once-on-both-events ()
  (codec-test--with-env
    (let ((shell (codec-test--shell "*agent-shell a*"))
          (hooked 0))
      (add-hook 'codec-after-send-functions
                (lambda (&rest _) (cl-incf hooked)))
      (codec-test--start shell)
      (setq codec-test--busy t)
      (codec--handle-utterance "first")
      (codec--handle-utterance "second")
      (setq codec-test--busy nil)
      (codec-test--fire shell 'turn-complete '((:stop-reason . "end_turn")))
      (codec-test--fire shell 'prompt-ready)
      (should (codec-test--wait-for (lambda () codec-test--sent)))
      (accept-process-output nil 0.3)
      (should (equal (codec-test--sent-texts)
                     (list (codec-wrap-transcript "first\n\nsecond"))))
      (should (= hooked 1))
      (should-not codec--flush-timer))))

(ert-deftest codec-test-queue-sent-after-speech-error ()
  (codec-test--with-env
    (let ((shell (codec-test--shell "*agent-shell a*")))
      (codec-test--start shell)
      (setq codec-test--busy t)
      (codec--handle-utterance "first")
      (cl-letf (((symbol-function 'codec--finish-voice-turn)
                 (lambda (&rest _) (error "Boom"))))
        (setq codec-test--busy nil)
        (ignore-errors (codec--turn-complete shell nil)))
      (should (equal (codec-test--sent-texts)
                     (list (codec-wrap-transcript "first")))))))

(ert-deftest codec-test-retry-stops-when-mode-off ()
  (codec-test--with-env
    (let ((shell (codec-test--shell "*agent-shell a*")))
      (codec-test--start shell)
      (setq codec-test--busy t)
      (codec--handle-utterance "first")
      (should codec--flush-timer)
      (codec-mode -1)
      (should-not codec--flush-timer)
      (should-not codec--queue)
      (should-not (memq #'codec--flush-retry
                        (mapcar #'timer--function timer-list)))
      (setq codec-test--busy nil)
      (accept-process-output nil 0.2)
      (should-not codec-test--sent))))

(ert-deftest codec-test-retry-stops-if-it-fires-after-mode-off ()
  (codec-test--with-env
    (let ((shell (codec-test--shell "*agent-shell a*")))
      (codec-test--start shell)
      (setq codec-test--busy t)
      (codec--handle-utterance "first")
      (setq codec-test--busy nil)
      (let ((codec-mode nil))
        (codec--flush-retry))
      (should-not codec--flush-timer)
      (should-not codec--queue)
      (should-not codec-test--sent))))

(ert-deftest codec-test-retry-stops-when-target-killed ()
  (codec-test--with-env
    (let ((shell (codec-test--shell "*agent-shell a*")))
      (codec-test--start shell)
      (setq codec-test--busy t)
      (codec--handle-utterance "first")
      (should codec--flush-timer)
      ;; No clean-up event: the retry finds the dead buffer.
      (kill-buffer shell)
      (should (codec-test--wait-for (lambda () (null codec--flush-timer))))
      (should-not codec--queue)
      (should-not codec--target)
      (should (eq (codec-state) 'muted))
      (should-not codec-test--sent))))

(ert-deftest codec-test-cancel-while-busy-stops-retry ()
  (codec-test--with-env
    (let ((shell (codec-test--shell "*agent-shell a*")))
      (codec-test--start shell)
      (setq codec-test--busy t)
      (codec--handle-utterance "Delete the build directory.")
      (should codec--flush-timer)
      (codec--handle-utterance "Scratch that.")
      (should-not codec--queue)
      (should-not codec--flush-timer)
      (setq codec-test--busy nil)
      (codec-test--fire shell 'turn-complete '((:stop-reason . "end_turn")))
      (accept-process-output nil 0.2)
      (should-not codec-test--sent))))

(ert-deftest codec-test-cancel-phrase-discards ()
  (codec-test--with-env
    (let ((shell (codec-test--shell "*agent-shell a*")))
      (codec-test--start shell)
      (setq codec-test--busy t)
      (codec--handle-utterance "Delete the build directory.")
      (codec--handle-utterance "Scratch that.")
      (should-not codec--queue)
      (should (equal (car codec-test--messages) "codec: discarded"))
      (setq codec-test--busy nil)
      (codec--handle-utterance "  CANCEL! ")
      (should (equal (car codec-test--messages) "codec: discarded"))
      (should-not codec-test--sent)
      (codec--handle-utterance "Cancel the deploy.")
      (should (equal (codec-test--sent-texts)
                     (list (codec-wrap-transcript "Cancel the deploy.")))))))

(ert-deftest codec-test-trailing-cancel-discards-utterance ()
  (codec-test--with-env
    (let ((shell (codec-test--shell "*agent-shell a*")))
      (codec-test--start shell)
      (codec--handle-utterance "run the tests on staging, scratch that")
      (should (equal (car codec-test--messages) "codec: discarded"))
      (codec--handle-utterance "Deploy it. Scratch that!")
      (codec--handle-utterance "Open the log... NEVER MIND.")
      (should (equal (car codec-test--messages) "codec: discarded"))
      (should-not codec--queue)
      (should-not codec-test--sent))))

(ert-deftest codec-test-trailing-cancel-keeps-queue ()
  (codec-test--with-env
    (let ((shell (codec-test--shell "*agent-shell a*")))
      (codec-test--start shell)
      (setq codec-test--busy t)
      (codec--handle-utterance "first")
      (codec--handle-utterance "second")
      (codec--handle-utterance "third, scratch that.")
      (should (equal codec--queue '("first" "second")))
      (should (equal (car codec-test--messages)
                     "codec: discarded (2 still queued)"))
      ;; A whole-utterance cancel still empties the queue.
      (codec--handle-utterance "Scratch that.")
      (should-not codec--queue)
      (should (equal (car codec-test--messages) "codec: discarded")))))

(ert-deftest codec-test-cancel-phrase-elsewhere-is-text ()
  (codec-test--with-env
    (let ((shell (codec-test--shell "*agent-shell a*")))
      (codec-test--start shell)
      (dolist (text '("what does scratch that do"
                      "how do I cancel?"
                      "please don't cancel"
                      "rescratch that"))
        (codec--handle-utterance text))
      (should (equal (codec-test--sent-texts)
                     (mapcar #'codec-wrap-transcript
                             '("what does scratch that do"
                               "how do I cancel?"
                               "please don't cancel"
                               "rescratch that")))))))

(ert-deftest codec-test-muted-drops-utterances ()
  (codec-test--with-env
    (let ((shell (codec-test--shell "*agent-shell a*")))
      (codec-test--start shell)
      (codec-mute)
      (codec--handle-utterance "hello")
      (should-not codec-test--sent)
      (should-not codec--queue)
      (codec-unmute)
      (codec--handle-utterance "hello")
      (should (equal (length codec-test--sent) 1)))))

(ert-deftest codec-test-filter-buffers-partial-lines ()
  (codec-test--with-env
    (let ((shell (codec-test--shell "*agent-shell a*")))
      (codec-test--start shell)
      (codec--filter codec--process "{\"type\":\"utter")
      (should-not codec-test--sent)
      (codec--filter codec--process "ance\",\"text\":\"caf\\u00e9\"}\nnot json\n{\"ty")
      (should (equal (codec-test--sent-texts)
                     (list (codec-wrap-transcript "café"))))
      (should (equal (process-get codec--process 'codec-pending) "{\"ty"))
      (with-current-buffer codec-log-buffer
        (should (string-match-p "not a protocol line: not json"
                                (buffer-string)))))))

(ert-deftest codec-test-stderr-goes-to-log-buffer ()
  (codec-test--with-env
    (codec-test--start (codec-test--shell "*agent-shell a*"))
    (should (codec-test--wait-for
             (lambda ()
               (with-current-buffer codec-log-buffer
                 (string-match-p "fake listener: --model" (buffer-string))))))))

;;;; Target

(ert-deftest codec-test-target-is-current-agent-shell ()
  (codec-test--with-env
    (let ((a (codec-test--shell "*agent-shell a*"))
          (b (codec-test--shell "*agent-shell b*")))
      (switch-to-buffer a)
      (codec-test--start b)
      (should (eq codec--target b))
      (should (equal (sort (mapcar (lambda (s) (nth 2 s))
                                   codec-test--subscriptions)
                           #'string<)
                     '(agent-message-chunk clean-up prompt-ready
                                           turn-complete))))))

(ert-deftest codec-test-target-is-most-recently-selected ()
  (codec-test--with-env
    (let ((a (codec-test--shell "*agent-shell a*"))
          (b (codec-test--shell "*agent-shell b*")))
      (switch-to-buffer a)
      (switch-to-buffer b)
      (with-temp-buffer
        (codec-test--start))
      (should (eq codec--target b)))))

(ert-deftest codec-test-no-target-starts-muted ()
  (codec-test--with-env
    (with-temp-buffer
      (codec-test--start))
    (should-not codec--target)
    (should (eq (codec-state) 'muted))
    (should (string-match-p "no agent-shell buffer" (car codec-test--messages)))
    (should-error (codec-unmute) :type 'user-error)
    (let ((shell (codec-test--shell "*agent-shell a*")))
      (codec-set-target shell)
      (should (eq codec--target shell))
      (should (eq (codec-state) 'listening)))))

(ert-deftest codec-test-set-target-moves-subscriptions ()
  (codec-test--with-env
    (let ((a (codec-test--shell "*agent-shell a*"))
          (b (codec-test--shell "*agent-shell b*")))
      (codec-test--start a)
      (codec-set-target b)
      (should (eq codec--target b))
      (should (equal (length codec-test--unsubscribed) 4))
      (should-error (codec-set-target (get-buffer-create "*scratch*"))
                    :type 'user-error)
      ;; Events from the old target are ignored.
      (setq codec-test--busy t)
      (codec--handle-utterance "hello")
      (setq codec-test--busy nil)
      (codec-test--fire a 'turn-complete)
      (accept-process-output nil 0.05)
      (should-not codec-test--sent)
      (codec-test--fire b 'turn-complete)
      (should (codec-test--wait-for (lambda () codec-test--sent))))))

(ert-deftest codec-test-dead-target-mutes ()
  (codec-test--with-env
    (let ((shell (codec-test--shell "*agent-shell a*")))
      (codec-test--start shell)
      (setq codec-test--busy t)
      (codec--handle-utterance "queued")
      (codec-test--fire shell 'clean-up)
      (kill-buffer shell)
      (should (codec-test--wait-for (lambda () (eq (codec-state) 'muted))))
      (should-not codec--target)
      (should-not codec--queue)
      (should (string-match-p "gone" (car codec-test--messages)))
      ;; It stays muted, and an utterance that was on its way is dropped.
      (codec--handle-utterance "hello")
      (should-not codec-test--sent)
      (should (eq (codec-state) 'muted)))))

(ert-deftest codec-test-target-killed-without-event ()
  (codec-test--with-env
    (let ((shell (codec-test--shell "*agent-shell a*")))
      (codec-test--start shell)
      (codec-unmute)
      (kill-buffer shell)
      (codec--handle-utterance "hello")
      (should-not codec-test--sent)
      (should (eq (codec-state) 'muted)))))

;;;; Hold

(ert-deftest codec-test-hold-phrase-matching ()
  (let ((codec-hold-phrases '("hold please")))
    (should (equal (codec--strip-hold "Fix the login bug, hold please.")
                   "Fix the login bug"))
    (should (equal (codec--strip-hold "Fix it. HOLD, please!") "Fix it."))
    (should (equal (codec--strip-hold "Hold please.") ""))
    (should-not (codec--hold-start "what does hold please do"))
    (should-not (codec--hold-start "behold please"))
    (should-not (codec--hold-start "hold pleases"))))

(ert-deftest codec-test-trailing-hold-inserts-without-sending ()
  (codec-test--with-env
    (let ((shell (codec-test--shell "*agent-shell a*")))
      (codec-test--start shell)
      (codec--handle-utterance "Fix the login bug, hold please.")
      (should-not (codec-test--sent-texts))
      (let ((call (car codec-test--sent)))
        (should (equal (plist-get call :text) "Fix the login bug"))
        (should-not (plist-get call :submit))
        (should (eq (plist-get call :no-focus) t))
        (should (eq (plist-get call :shell-buffer) shell)))
      (should (equal (with-current-buffer shell (buffer-string))
                     "\n\nFix the login bug"))
      (should (eq (codec-state) 'held))
      (should (equal (substring-no-properties (codec--mode-line))
                     " Codec:held"))
      (should (equal (car codec-test--messages)
                     "codec: held — keep talking; I send when you stop")))))

(ert-deftest codec-test-whole-hold-inserts-queue ()
  (codec-test--with-env
    (let ((shell (codec-test--shell "*agent-shell a*")))
      (codec-test--start shell)
      (setq codec-test--busy t)
      (codec--handle-utterance "first")
      (codec--handle-utterance "second")
      (setq codec-test--busy nil)
      (codec--handle-utterance "Hold please.")
      (should-not codec--queue)
      (should-not codec--flush-timer)
      (should-not (codec-test--sent-texts))
      (should (equal (codec-test--held-inserts) '("first\n\nsecond")))
      (should (eq (codec-state) 'held)))))

(ert-deftest codec-test-hold-phrase-in-middle-is-text ()
  (codec-test--with-env
    (let ((shell (codec-test--shell "*agent-shell a*")))
      (codec-test--start shell)
      (codec--handle-utterance "what does hold please do")
      (should (equal (codec-test--sent-texts)
                     (list (codec-wrap-transcript "what does hold please do"))))
      (should-not (codec-test--held-inserts))
      (should (eq (codec-state) 'listening)))))

(ert-deftest codec-test-held-text-sent-with-next-utterance ()
  (codec-test--with-env
    (let ((shell (codec-test--shell "*agent-shell a*"))
          (hooked nil))
      (add-hook 'codec-after-send-functions
                (lambda (buffer text) (push (list buffer text) hooked)))
      (codec-test--start shell)
      (codec--handle-utterance "Fix the login bug, hold please.")
      (codec--handle-utterance "and add a test.")
      (should (equal (codec-test--sent-texts)
                     (list (codec-wrap-transcript
                            "Fix the login bug\n\nand add a test."))))
      (should (equal (plist-get (car codec-test--sent) :submit) t))
      ;; The held text left the prompt; it went with the send.
      (should (equal (with-current-buffer shell (buffer-string)) ""))
      (should (equal hooked
                     (list (list shell "Fix the login bug\n\nand add a test."))))
      (should (eq (plist-get codec--voice-turn :buffer) shell))
      (should (eq (codec-state) 'listening)))))

(ert-deftest codec-test-hold-twice-then-send ()
  (codec-test--with-env
    (let ((shell (codec-test--shell "*agent-shell a*")))
      (codec-test--start shell)
      (codec--handle-utterance "first hold please")
      (codec--handle-utterance "second, hold please")
      (should (eq (codec-state) 'held))
      (should-not (codec-test--sent-texts))
      (should (equal (codec-test--held-inserts) '("first" "second")))
      (codec--handle-utterance "third")
      (should (equal (codec-test--sent-texts)
                     (list (codec-wrap-transcript
                            "first\n\nsecond\n\nthird"))))
      (should (eq (codec-state) 'listening)))))

(ert-deftest codec-test-cancel-while-held ()
  (codec-test--with-env
    (let ((shell (codec-test--shell "*agent-shell a*")))
      (codec-test--start shell)
      (codec--handle-utterance "Delete the build, hold please.")
      (codec--handle-utterance "that too, never mind")
      (should (eq (codec-state) 'held))
      (should (equal (car codec-test--messages)
                     "codec: discarded (still held)"))
      (codec--handle-utterance "Scratch that.")
      (should (equal (car codec-test--messages) "codec: discarded"))
      (should (equal (with-current-buffer shell (buffer-string)) ""))
      (should (eq (codec-state) 'listening))
      (codec--handle-utterance "Run the tests.")
      (should (equal (codec-test--sent-texts)
                     (list (codec-wrap-transcript "Run the tests.")))))))

(ert-deftest codec-test-cancel-command-discards-held ()
  (codec-test--with-env
    (let ((shell (codec-test--shell "*agent-shell a*")))
      (codec-test--start shell)
      (codec--handle-utterance "Delete the build, hold please.")
      (should (eq (codec-state) 'held))
      (codec-cancel)
      (should (equal (car codec-test--messages) "codec: discarded"))
      (should (equal (with-current-buffer shell (buffer-string)) ""))
      (should-not codec--held)
      (should (eq (codec-state) 'listening))
      (should-not (codec-test--sent-texts)))))

(ert-deftest codec-test-cancel-command-discards-queue ()
  (codec-test--with-env
    (let ((shell (codec-test--shell "*agent-shell a*")))
      (codec-test--start shell)
      (setq codec-test--busy t)
      (codec--handle-utterance "Delete the build directory.")
      (should codec--queue)
      (should codec--flush-timer)
      (codec-cancel)
      (should-not codec--queue)
      (should-not codec--flush-timer)
      (should (equal (car codec-test--messages) "codec: discarded"))
      (setq codec-test--busy nil)
      (codec-test--fire shell 'turn-complete)
      (accept-process-output nil 0.1)
      (should-not codec-test--sent))))

(ert-deftest codec-test-cancel-command-nothing-to-cancel ()
  (codec-test--with-env
    (codec-test--start (codec-test--shell "*agent-shell a*"))
    (codec-cancel)
    (should (equal (car codec-test--messages) "codec: nothing to cancel"))
    ;; It works with `codec-mode' off too.
    (codec-mode -1)
    (setq codec-test--messages nil)
    (codec-cancel)
    (should (equal codec-test--messages '("codec: nothing to cancel")))))

(ert-deftest codec-test-held-send-while-busy-queues ()
  (codec-test--with-env
    (let ((shell (codec-test--shell "*agent-shell a*")))
      (codec-test--start shell)
      (codec--handle-utterance "first, hold please")
      (setq codec-test--busy t)
      (codec--handle-utterance "second")
      (should-not (codec-test--sent-texts))
      (should (equal codec--queue '("first\n\nsecond")))
      (should codec--flush-timer)
      (should (equal (with-current-buffer shell (buffer-string)) ""))
      (should (eq (codec-state) 'listening))
      (setq codec-test--busy nil)
      (should (codec-test--wait-for (lambda () (codec-test--sent-texts))))
      (should (equal (codec-test--sent-texts)
                     (list (codec-wrap-transcript "first\n\nsecond")))))))

(ert-deftest codec-test-hold-while-busy-waits-for-turn ()
  (codec-test--with-env
    (let ((shell (codec-test--shell "*agent-shell a*")))
      (codec-test--start shell)
      (setq codec-test--busy t)
      (codec--handle-utterance "first, hold please")
      (should (eq (codec-state) 'held))
      (should-not codec-test--sent)
      ;; The prompt gets the text when the turn completes.
      (setq codec-test--busy nil)
      (codec-test--fire shell 'turn-complete '((:stop-reason . "end_turn")))
      (should (codec-test--wait-for (lambda () (codec-test--held-inserts))))
      (should (equal (codec-test--held-inserts) '("first")))
      (codec--handle-utterance "second")
      (should (equal (codec-test--sent-texts)
                     (list (codec-wrap-transcript "first\n\nsecond")))))))

(defun codec-test--prompt (shell)
  "Give SHELL a prompt and a process whose mark is at its end."
  (with-current-buffer shell
    (insert "agent> ")
    (let ((process (make-pipe-process :name "codec-test-shell" :buffer shell
                                      :noquery t)))
      (set-marker (process-mark process) (point-max))
      process)))

(ert-deftest codec-test-held-cancel-keeps-typed-text ()
  (codec-test--with-env
    (let ((shell (codec-test--shell "*agent-shell a*")))
      (codec-test--prompt shell)
      (codec-test--start shell)
      (with-current-buffer shell (insert "typed"))
      (codec--handle-utterance "spoken, hold please")
      (with-current-buffer shell (goto-char (point-max)) (insert " more"))
      (should (equal (with-current-buffer shell (buffer-string))
                     "agent> typed\n\nspoken more"))
      (codec--handle-utterance "Scratch that.")
      (should (equal (with-current-buffer shell (buffer-string))
                     "agent> typed more"))
      (should (eq (codec-state) 'listening))
      (should-not (codec-test--sent-texts)))))

(ert-deftest codec-test-held-cancel-keeps-edited-text ()
  (codec-test--with-env
    (let ((shell (codec-test--shell "*agent-shell a*")))
      (codec-test--prompt shell)
      (codec-test--start shell)
      (codec--handle-utterance "spoken words, hold please")
      ;; An edit inside codec's text makes it the user's.
      (with-current-buffer shell
        (goto-char (point-min))
        (search-forward "spoken")
        (insert " typed"))
      (codec--handle-utterance "Scratch that.")
      (should (equal (with-current-buffer shell (buffer-string))
                     "agent> \n\nspoken typed words"))
      (should (string-match-p "edited" (car codec-test--messages)))
      (should (eq (codec-state) 'listening)))))

(ert-deftest codec-test-held-send-includes-typed-text ()
  (codec-test--with-env
    (let ((shell (codec-test--shell "*agent-shell a*")))
      (codec-test--prompt shell)
      (codec-test--start shell)
      (with-current-buffer shell (insert "typed"))
      (codec--handle-utterance "spoken, hold please")
      (codec--handle-utterance "last")
      (should (equal (codec-test--sent-texts)
                     (list (codec-wrap-transcript
                            "typed\n\nspoken\n\nlast"))))
      (should (equal (with-current-buffer shell (buffer-string)) "agent> ")))))

(ert-deftest codec-test-mute-releases-hold ()
  (codec-test--with-env
    (let ((shell (codec-test--shell "*agent-shell a*")))
      (codec-test--start shell)
      (codec--handle-utterance "spoken, hold please")
      (codec-mute)
      (should-not codec--held)
      (should (eq (codec-state) 'muted))
      (should (equal (with-current-buffer shell (buffer-string)) "\n\nspoken"))
      (should (string-match-p "muted: left the held text in the prompt"
                              (with-current-buffer codec-log-buffer
                                (buffer-string))))
      (codec-unmute)
      (codec--handle-utterance "next")
      (should (equal (codec-test--sent-texts)
                     (list (codec-wrap-transcript "next"))))
      ;; Mode off also leaves the text.
      (codec--handle-utterance "again, hold please")
      (codec-mode -1)
      (should-not codec--held)
      (should (string-match-p "again" (with-current-buffer shell
                                        (buffer-string)))))))

(ert-deftest codec-test-target-change-releases-hold ()
  (codec-test--with-env
    (let ((a (codec-test--shell "*agent-shell a*"))
          (b (codec-test--shell "*agent-shell b*")))
      (codec-test--start a)
      (codec--handle-utterance "spoken, hold please")
      (codec-set-target b)
      (should-not codec--held)
      (should (equal (with-current-buffer a (buffer-string)) "\n\nspoken"))
      (codec--handle-utterance "next")
      (should (equal (codec-test--sent-texts)
                     (list (codec-wrap-transcript "next"))))
      (should (eq (plist-get (car codec-test--sent) :shell-buffer) b)))))


;;;; Send phrase

(ert-deftest codec-test-send-trigger-defaults ()
  (should (eq (eval (car (get 'codec-send-trigger 'standard-value)) t)
              'silence))
  (should (equal (eval (car (get 'codec-send-phrases 'standard-value)) t)
                 '("send it"))))

(ert-deftest codec-test-silence-mode-send-phrase-is-text ()
  (codec-test--with-env
    (let ((shell (codec-test--shell "*agent-shell a*")))
      (codec-test--start shell)
      (codec--handle-utterance "Fix the bug and send it")
      (codec--handle-utterance "Send it.")
      (should (equal (codec-test--sent-texts)
                     (list (codec-wrap-transcript "Fix the bug and send it")
                           (codec-wrap-transcript "Send it."))))
      (should-not (codec-test--held-inserts))
      (should (eq (codec-state) 'listening)))))

(ert-deftest codec-test-silence-mode-send-phrase-sends-held ()
  (codec-test--with-env
    (let ((shell (codec-test--shell "*agent-shell a*")))
      (codec-test--start shell)
      (codec--handle-utterance "first, hold please")
      (codec--handle-utterance "second, send it.")
      (should (equal (codec-test--sent-texts)
                     (list (codec-wrap-transcript "first\n\nsecond"))))
      (codec--handle-utterance "third, hold please")
      (codec--handle-utterance "Send it!")
      (should (equal (cadr (codec-test--sent-texts))
                     (codec-wrap-transcript "third")))
      (should (eq (codec-state) 'listening)))))

(ert-deftest codec-test-phrase-mode-trailing-send ()
  (codec-test--with-env
    (let ((shell (codec-test--shell "*agent-shell a*"))
          (codec-send-trigger 'phrase))
      (codec-test--start shell)
      (codec--handle-utterance "Fix the login bug.")
      (should (eq (codec-state) 'held))
      (should (equal (substring-no-properties (codec--mode-line))
                     " Codec:held"))
      (should (equal (car codec-test--messages)
                     "codec: held — say \"send it\" to send"))
      (codec--handle-utterance "Add a test.")
      (should-not (codec-test--sent-texts))
      (should (equal (codec-test--held-inserts)
                     '("Fix the login bug." "Add a test.")))
      (codec--handle-utterance "Then run it, send it.")
      (should (equal (codec-test--sent-texts)
                     (list (codec-wrap-transcript
                            "Fix the login bug.\n\nAdd a test.\n\nThen run it"))))
      (should (equal (with-current-buffer shell (buffer-string)) ""))
      (should (eq (codec-state) 'listening))
      ;; The next utterance is held again.
      (codec--handle-utterance "More.")
      (should (eq (codec-state) 'held))
      (should (= (length (codec-test--sent-texts)) 1)))))

(ert-deftest codec-test-phrase-mode-whole-send ()
  (codec-test--with-env
    (let ((shell (codec-test--shell "*agent-shell a*"))
          (codec-send-trigger 'phrase))
      (codec-test--start shell)
      (codec--handle-utterance "one")
      (codec--handle-utterance "two")
      (codec--handle-utterance "three")
      (should-not (codec-test--sent-texts))
      (codec--handle-utterance "Send it.")
      (should (equal (codec-test--sent-texts)
                     (list (codec-wrap-transcript "one\n\ntwo\n\nthree"))))
      (should (eq (codec-state) 'listening))
      (codec--handle-utterance "Send it.")
      (should (= (length (codec-test--sent-texts)) 1))
      (should (equal (car codec-test--messages) "codec: nothing to send")))))

(ert-deftest codec-test-phrase-mode-hold-phrase-appends ()
  (codec-test--with-env
    (let ((shell (codec-test--shell "*agent-shell a*"))
          (codec-send-trigger 'phrase))
      (codec-test--start shell)
      (codec--handle-utterance "one, hold please")
      (codec--handle-utterance "two")
      (should-not (codec-test--sent-texts))
      (should (equal (codec-test--held-inserts) '("one" "two")))
      (codec--handle-utterance "send it")
      (should (equal (codec-test--sent-texts)
                     (list (codec-wrap-transcript "one\n\ntwo")))))))

(ert-deftest codec-test-phrase-mode-cancel ()
  (codec-test--with-env
    (let ((shell (codec-test--shell "*agent-shell a*"))
          (codec-send-trigger 'phrase))
      (codec-test--prompt shell)
      (codec-test--start shell)
      (with-current-buffer shell (insert "typed"))
      (codec--handle-utterance "one")
      (codec--handle-utterance "two, never mind")
      (should (equal (car codec-test--messages) "codec: discarded (still held)"))
      (codec--handle-utterance "three")
      (codec--handle-utterance "Scratch that.")
      (should (equal (car codec-test--messages) "codec: discarded"))
      (should (equal (with-current-buffer shell (buffer-string)) "agent> typed"))
      (should (eq (codec-state) 'listening))
      (should-not (codec-test--sent-texts))
      (codec--handle-utterance "four, send it")
      (should (equal (codec-test--sent-texts)
                     (list (codec-wrap-transcript "typed\n\nfour")))))))

(ert-deftest codec-test-phrase-mode-send-while-busy-queues ()
  (codec-test--with-env
    (let ((shell (codec-test--shell "*agent-shell a*"))
          (codec-send-trigger 'phrase))
      (codec-test--start shell)
      (codec--handle-utterance "one")
      (setq codec-test--busy t)
      (codec--handle-utterance "two, send it")
      (should-not (codec-test--sent-texts))
      (should (equal codec--queue '("one\n\ntwo")))
      (should codec--flush-timer)
      (should (eq (codec-state) 'listening))
      ;; What comes next is held; the sent prompt stays queued.
      (codec--handle-utterance "three")
      (should (equal codec--queue '("one\n\ntwo")))
      (should (eq (codec-state) 'held))
      (setq codec-test--busy nil)
      (should (codec-test--wait-for (lambda () (codec-test--sent-texts))))
      (should (equal (codec-test--sent-texts)
                     (list (codec-wrap-transcript "one\n\ntwo"))))
      (codec--handle-utterance "send it")
      (should (equal (codec-test--sent-texts)
                     (list (codec-wrap-transcript "one\n\ntwo")
                           (codec-wrap-transcript "three")))))))

(ert-deftest codec-test-toggle-send-trigger ()
  (codec-test--with-env
    (codec-toggle-send-trigger)
    (should (eq codec-send-trigger 'phrase))
    (should (equal (car codec-test--messages)
                   "codec: send mode is on; say \"send it\" to send"))
    (codec-toggle-send-trigger)
    (should (eq codec-send-trigger 'silence))
    (should (equal (car codec-test--messages)
                   "codec: send when you stop talking"))))

;;;; Mode line and lifecycle

(ert-deftest codec-test-mode-line-states ()
  (codec-test--with-env
    (let ((shell (codec-test--shell "*agent-shell a*")))
      (should (eq (codec-state) 'off))
      (with-current-buffer shell (codec-mode 1))
      (should (eq (codec-state) 'starting))
      (should (equal (substring-no-properties (codec--mode-line))
                     (alist-get 'starting codec-mode-line-states)))
      (should (codec-test--wait-for (lambda () (eq (codec-state) 'listening))))
      (should (equal (substring-no-properties (codec--mode-line)) " Codec:on"))
      (codec-mute)
      (should (eq (codec-state) 'muted))
      (codec-unmute)
      (should (eq (codec-state) 'listening))
      (codec-mode -1)
      (should (eq (codec-state) 'off)))))

(ert-deftest codec-test-listener-failure-is-error-state ()
  (codec-test--with-env
    (let ((process-environment
           (cons "CODEC_FAKE_FAIL=model load failed" process-environment)))
      (with-current-buffer (codec-test--shell "*agent-shell a*")
        (codec-mode 1))
      (should (codec-test--wait-for (lambda () (eq (codec-state) 'error))))
      (should (equal codec--error "model load failed"))
      (should (eq (get-text-property 0 'face (codec--mode-line)) 'error))
      (should (string-match-p "listener stopped" (car codec-test--messages)))
      ;; Turning the mode off and on again starts afresh.
      (codec-mode -1)
      (should-not codec--error))))

(ert-deftest codec-test-clean-shutdown ()
  (codec-test--with-env
    (let ((shell (codec-test--shell "*agent-shell a*")))
      (codec-test--start shell)
      (let ((process codec--process)
            (stderr codec--stderr-process))
        (codec-mode -1)
        (should-not (process-live-p process))
        ;; It quit by itself, not by a signal.
        (should (eq (process-status process) 'exit))
        (should (equal (process-exit-status process) 0))
        (should-not (process-live-p stderr))
        (should-not codec--process)
        (should-not codec--target)
        (should-not codec--error)
        (should (equal (length codec-test--unsubscribed) 4))
        (should-not (seq-some (lambda (m) (string-match-p "stopped" m))
                              codec-test--messages))))))

(ert-deftest codec-test-mute-requires-mode ()
  (should-not codec-mode)
  (should-error (codec-mute) :type 'user-error)
  (should-error (codec-unmute) :type 'user-error))

;;;; Spoken replies

(defun codec-test--voice-reply (shell chunks &optional stop-reason)
  "Send a voice prompt to SHELL, stream CHUNKS as the reply, end the turn.
STOP-REASON defaults to \"end_turn\".  Wait until codec handled the
end of the turn."
  (codec--handle-utterance "What happened?")
  (should codec--voice-turn)
  (codec-test--fire-reply shell chunks stop-reason)
  (should (codec-test--wait-for (lambda () (null codec--voice-turn)))))

(defun codec-test--fire-reply (shell chunks &optional stop-reason)
  "Stream CHUNKS from SHELL as agent text, then complete the turn.
STOP-REASON defaults to \"end_turn\"."
  (dolist (chunk chunks)
    (codec-test--fire shell 'agent-message-chunk `((:text-chunk . ,chunk))))
  (codec-test--fire shell 'turn-complete
                    `((:stop-reason . ,(or stop-reason "end_turn")))))

(defun codec-test--speech ()
  "Return the text the current speech process speaks."
  (car (last (process-command codec--tts-process))))

(defun codec-test--tts-runs ()
  "Return the runs of test/fake-tts.sh, each a list of its arguments."
  (with-temp-buffer
    (insert-file-contents codec-test--tts-log)
    (mapcar (lambda (line) (split-string line "|" t))
            (split-string (buffer-string) "\n" t))))

(defun codec-test--spoken-overlays (buffer)
  "Return codec's overlays in BUFFER."
  (with-current-buffer buffer
    (seq-filter (lambda (overlay) (overlay-get overlay 'codec-spoken))
                (overlays-in (point-min) (point-max)))))

(ert-deftest codec-test-extract-last-spoken-block ()
  (should (equal (codec-extract-spoken
                  "a <spoken>one</spoken> b <spoken>two</spoken> c")
                 "two"))
  (should (equal (codec-extract-spoken
                  "<spoken>one</spoken> then <spoken>unclosed")
                 "one"))
  (should-not (codec-extract-spoken "no block here"))
  (should-not (codec-extract-spoken "</spoken> backwards <spoken>"))
  (let ((codec-spoken-open "[[")
        (codec-spoken-close "]]"))
    (should (equal (codec-extract-spoken "x [[hi]] y") "hi"))))

(ert-deftest codec-test-extract-first-spoken-block ()
  (should (equal (codec-extract-spoken
                  "a <spoken>one</spoken> b <spoken>two</spoken> c" t)
                 "one"))
  (should-not (codec-extract-spoken "<spoken>unclosed so far" t))
  (should-not (codec-extract-spoken "no block here" t))
  (should-not (codec-extract-spoken "</spoken> backwards <spoken>" t)))

(ert-deftest codec-test-speakable-strips-markdown ()
  (let ((codec-spoken-max-chars 400))
    (should (equal (codec--speakable
                    (concat "\n**Done.**  Ran `make test`;\n"
                            "- see [the log](http://x/y).\n"
                            "```\ncode\n```\n# Next: _push_ it <b>now</b> "))
                   "Done. Ran make test; see the log. Next: push it now"))))

(ert-deftest codec-test-speakable-caps-length ()
  (should (equal (codec--cap "Tests pass now. Push it later today." 24)
                 "Tests pass now."))
  (should (equal (codec--cap "One two. Three four five." 20)
                 "One two. Three four"))
  (should (equal (codec--cap "short" 20) "short"))
  (should (equal (codec--cap "no limit at all" nil) "no limit at all"))
  (let ((codec-spoken-max-chars 10))
    (should (<= (length (codec--speakable "word word word word")) 10))))

(ert-deftest codec-test-bottom-reply-is-spoken-at-end ()
  (codec-test--with-env
    (let ((shell (codec-test--shell "*agent-shell a*"))
          (codec-spoken-position 'bottom))
      (codec-test--start shell)
      ;; The tags are split across chunks, and the last block wins.
      (codec-test--voice-reply
       shell '("First <spoken>old</spoken>.  All done. <spo"
               "ken>Tests **pass**.</spo" nil "ken> trailing"))
      (should (codec--speaking-p))
      (should (equal (codec-test--speech) "Tests pass."))
      (should (codec-test--wait-for (lambda () (not (codec--speaking-p)))))
      (should (equal (codec-test--tts-runs) '(("Tests pass.")))))))

(ert-deftest codec-test-say-voice-and-rate ()
  (codec-test--with-env
    (let ((codec-say-voice "Samantha")
          (codec-say-rate 200))
      (codec-speak "Hi.")
      (should (equal (cdr (process-command codec--tts-process))
                     '("-v" "Samantha" "-r" "200" "Hi."))))))

(ert-deftest codec-test-reply-without-summary ()
  (codec-test--with-env
    (let ((shell (codec-test--shell "*agent-shell a*")))
      (codec-test--start shell)
      (codec-test--voice-reply shell '("No summary here."))
      (should (equal (codec-test--speech) "Reply ready."))
      (codec-stop-speaking)
      ;; A block with nothing speakable in it counts as none.
      (codec-test--voice-reply shell '("<spoken>```x```</spoken>"))
      (should (equal (codec-test--speech) "Reply ready."))
      (codec-stop-speaking)
      (let ((codec-no-summary-text nil))
        (codec-test--voice-reply shell '("Still none."))
        (should-not (codec--speaking-p))))))

(ert-deftest codec-test-cancelled-turn-is-not-spoken ()
  (codec-test--with-env
    (let ((shell (codec-test--shell "*agent-shell a*"))
          (codec-spoken-position 'bottom))
      (codec-test--start shell)
      (codec-test--voice-reply shell '("<spoken>Half.</spoken>") "cancelled")
      (should-not (codec--speaking-p)))))

(ert-deftest codec-test-typed-turn-is-not-spoken ()
  (codec-test--with-env
    (let ((shell (codec-test--shell "*agent-shell a*")))
      (codec-test--start shell)
      (codec-test--fire-reply shell '("<spoken>typed</spoken>"))
      (accept-process-output nil 0.1)
      (should-not (codec--speaking-p))
      ;; After a voice turn, the next typed turn is silent too.
      (codec-test--voice-reply shell '("<spoken>voice</spoken>"))
      (should (equal (codec-test--speech) "voice"))
      (should (codec-test--wait-for (lambda () (not (codec--speaking-p)))))
      (codec-test--fire-reply shell '("<spoken>typed again</spoken>"))
      (accept-process-output nil 0.1)
      (should-not (codec--speaking-p))
      (should (equal (codec-test--tts-runs) '(("voice")))))))

(ert-deftest codec-test-old-target-reply-is-not-spoken ()
  (codec-test--with-env
    (let ((a (codec-test--shell "*agent-shell a*"))
          (b (codec-test--shell "*agent-shell b*")))
      (codec-test--start a)
      (codec--handle-utterance "hello")
      (codec-set-target b)
      (should-not codec--voice-turn)
      (codec-test--fire-reply b '("<spoken>b</spoken>"))
      (accept-process-output nil 0.1)
      (should-not (codec--speaking-p)))))

(ert-deftest codec-test-mutes-while-speaking ()
  (codec-test--with-env
    (let ((shell (codec-test--shell "*agent-shell a*")))
      (codec-test--start shell)
      (setq codec-test--commands nil)
      (codec-test--voice-reply shell '("<spoken>Hi.</spoken>"))
      (should (equal codec-test--commands '("mute")))
      (should (eq (codec-state) 'speaking))
      (should (equal (substring-no-properties (codec--mode-line))
                     " Codec:speaking"))
      (should (codec-test--wait-for (lambda () (not (codec--speaking-p)))))
      (should (equal codec-test--commands '("unmute" "mute")))
      (should (eq (codec-state) 'listening)))))

(ert-deftest codec-test-failed-speech-unmutes ()
  (codec-test--with-env
    (codec-test--start (codec-test--shell "*agent-shell a*"))
    (setenv "CODEC_FAKE_TTS_EXIT" "1")
    (setq codec-test--commands nil)
    (codec-speak "Hi.")
    (should (codec-test--wait-for (lambda () (not (codec--speaking-p)))))
    (should (equal codec-test--commands '("unmute" "mute")))
    (with-current-buffer codec-log-buffer
      (should (string-match-p "fake-tts.sh failed: 1" (buffer-string))))
    ;; A program that does not exist mutes nothing.
    (setq codec-test--commands nil)
    (let ((codec-say-program "/nonexistent/say"))
      (codec-speak "Hi."))
    (should-not (codec--speaking-p))
    (should-not codec-test--commands)
    (should (string-match-p "cannot speak" (car codec-test--messages)))))

(ert-deftest codec-test-stop-speaking-barges-in ()
  (codec-test--with-env
    (codec-test--start (codec-test--shell "*agent-shell a*"))
    (setenv "CODEC_FAKE_TTS_SLEEP" "10")
    (setq codec-test--commands nil)
    (codec-speak "A long summary.")
    (let ((process codec--tts-process))
      (should (process-live-p process))
      (codec-stop-speaking)
      (should-not (process-live-p process))
      (should-not (codec--speaking-p))
      (should (equal codec-test--commands '("unmute" "mute")))
      (should (eq (codec-state) 'listening))
      ;; The sentinel of the killed process unmutes nothing more.
      (accept-process-output nil 0.1)
      (should (equal codec-test--commands '("unmute" "mute"))))))

(ert-deftest codec-test-manual-mute-survives-speech ()
  (codec-test--with-env
    (codec-test--start (codec-test--shell "*agent-shell a*"))
    (setenv "CODEC_FAKE_TTS_SLEEP" "10")
    (codec-speak "One.")
    (codec-mute)
    (setq codec-test--commands nil)
    (codec-stop-speaking)
    (should-not (member "unmute" codec-test--commands))
    (should (eq (codec-state) 'muted))
    ;; Nor does speech that ends by itself unmute.
    (setenv "CODEC_FAKE_TTS_SLEEP" "0.1")
    (codec-speak "Two.")
    (should (codec-test--wait-for (lambda () (not (codec--speaking-p)))))
    (should-not (member "unmute" codec-test--commands))
    (should (eq (codec-state) 'muted))
    ;; `codec-unmute' while codec speaks waits for the speech to end.
    (setenv "CODEC_FAKE_TTS_SLEEP" "0.3")
    (codec-speak "Three.")
    (setq codec-test--commands nil)
    (codec-unmute)
    (should (equal codec-test--commands '("mute")))
    (should (codec-test--wait-for (lambda () (not (codec--speaking-p)))))
    (should (equal codec-test--commands '("unmute" "mute")))
    (should (eq (codec-state) 'listening))))

(ert-deftest codec-test-new-speech-interrupts-old ()
  (codec-test--with-env
    (codec-test--start (codec-test--shell "*agent-shell a*"))
    (setenv "CODEC_FAKE_TTS_SLEEP" "10")
    (setq codec-test--commands nil)
    (codec-speak "First.")
    (let ((first codec--tts-process))
      (codec-speak "Second.")
      (should-not (process-live-p first))
      (should (process-live-p codec--tts-process))
      (should (equal (codec-test--speech) "Second."))
      (accept-process-output nil 0.1)
      ;; No unmute between the two.
      (should (equal codec-test--commands '("mute")))
      (should (eq (codec-state) 'speaking)))))

(ert-deftest codec-test-mode-off-stops-speech ()
  (codec-test--with-env
    (codec-test--start (codec-test--shell "*agent-shell a*"))
    (setenv "CODEC_FAKE_TTS_SLEEP" "10")
    (codec-speak "Hi.")
    (let ((process codec--tts-process))
      (setq codec-test--commands nil)
      (codec-mode -1)
      (should-not (process-live-p process))
      (accept-process-output nil 0.1)
      (should-not codec-test--commands)
      (should-not codec--speech-muted))))

(ert-deftest codec-test-pedal ()
  (codec-test--with-env
    (with-current-buffer (codec-test--shell "*agent-shell a*")
      (codec-pedal))
    (should codec-mode)
    (should (codec-test--wait-for (lambda () codec--ready)))
    (setenv "CODEC_FAKE_TTS_SLEEP" "10")
    (codec-speak "Hi.")
    ;; Speaking: barge in, and stay on.
    (codec-pedal)
    (should codec-mode)
    (should-not (codec--speaking-p))
    (should (eq (codec-state) 'listening))
    ;; Not speaking: toggle.
    (codec-pedal)
    (should-not codec-mode)))

(ert-deftest codec-test-spoken-block-gets-overlay ()
  (codec-test--with-env
    (let ((shell (codec-test--shell "*agent-shell a*"))
          (reply "Reply. <spoken>Done.</spoken>\n"))
      (codec-test--start shell)
      (with-current-buffer shell
        (insert "Prompt: end with <spoken>a summary</spoken>.\n"))
      (codec--handle-utterance "hi")
      (codec-test--fire shell 'agent-message-chunk `((:text-chunk . ,reply)))
      (with-current-buffer shell (insert reply))
      (let ((text (with-current-buffer shell (buffer-string))))
        (codec-test--fire shell 'turn-complete '((:stop-reason . "end_turn")))
        (should (codec-test--wait-for (lambda () (null codec--voice-turn))))
        (let ((overlays (codec-test--spoken-overlays shell)))
          (should (= (length overlays) 1))
          (with-current-buffer shell
            (should (equal (buffer-substring (overlay-start (car overlays))
                                             (overlay-end (car overlays)))
                           "<spoken>Done.</spoken>"))
            ;; The text is unchanged.
            (should (equal (buffer-string) text)))
          (should (eq (overlay-get (car overlays) 'face) 'codec-spoken-face))
          (should-not (overlay-get (car overlays) 'invisible))))
      ;; A reply without a block marks nothing, not even the prompt.
      (codec-stop-speaking)
      (with-current-buffer shell (delete-all-overlays))
      (codec--handle-utterance "hi")
      (codec-test--fire shell 'agent-message-chunk '((:text-chunk . "None.")))
      (with-current-buffer shell (insert "None.\n"))
      (codec-test--fire shell 'turn-complete '((:stop-reason . "end_turn")))
      (should (codec-test--wait-for (lambda () (null codec--voice-turn))))
      (should-not (codec-test--spoken-overlays shell)))))

(ert-deftest codec-test-hide-spoken ()
  (codec-test--with-env
    (let ((shell (codec-test--shell "*agent-shell a*"))
          (codec-hide-spoken t))
      (codec-test--start shell)
      (codec--handle-utterance "hi")
      (codec-test--fire shell 'agent-message-chunk
                        '((:text-chunk . "<spoken>Hidden.</spoken>")))
      (with-current-buffer shell (insert "<spoken>Hidden.</spoken>"))
      (codec-test--fire shell 'turn-complete '((:stop-reason . "end_turn")))
      (should (codec-test--wait-for (lambda () (null codec--voice-turn))))
      (let ((overlays (codec-test--spoken-overlays shell)))
        (should (= (length overlays) 1))
        (should (overlay-get (car overlays) 'invisible))))))

;;;; Summary at the top

(ert-deftest codec-test-top-summary-is-spoken-early ()
  (codec-test--with-env
    (let ((shell (codec-test--shell "*agent-shell a*")))
      (codec-test--start shell)
      (codec--handle-utterance "What happened?")
      (setq codec-test--busy t)
      ;; Both tags are split across chunks.
      (dolist (chunk '("<spo" "ken>Tests **pass**." nil "</spo"))
        (codec-test--fire shell 'agent-message-chunk `((:text-chunk . ,chunk)))
        (should-not (codec--speaking-p)))
      (codec-test--fire shell 'agent-message-chunk '((:text-chunk . "ken>\nMore")))
      ;; Spoken at once, while the agent still writes.
      (should (codec--speaking-p))
      (should (equal (codec-test--speech) "Tests pass."))
      (should codec--voice-turn)
      (should (codec-test--wait-for (lambda () (not (codec--speaking-p)))))
      (should (equal (codec-test--tts-runs) '(("Tests pass.")))))))

(ert-deftest codec-test-top-summary-is-spoken-once ()
  (codec-test--with-env
    (let ((shell (codec-test--shell "*agent-shell a*")))
      (codec-test--start shell)
      (setenv "CODEC_FAKE_TTS_SLEEP" "10")
      (codec--handle-utterance "What happened?")
      (codec-test--fire shell 'agent-message-chunk
                        '((:text-chunk . "<spoken>First.</spoken> Body. ")))
      (let ((process codec--tts-process))
        (should (equal (codec-test--speech) "First."))
        ;; A later block in the same turn and the end of the turn neither
        ;; kill nor restart the speech.
        (codec-test--fire-reply shell '("<spoken>Second.</spoken> end"))
        (should (codec-test--wait-for (lambda () (null codec--voice-turn))))
        (accept-process-output nil 0.1)
        (should (eq codec--tts-process process))
        (should (process-live-p process))
        (should (equal (codec-test--speech) "First."))))))

(ert-deftest codec-test-top-without-summary-falls-back ()
  (codec-test--with-env
    (let ((shell (codec-test--shell "*agent-shell a*")))
      (codec-test--start shell)
      (codec--handle-utterance "What happened?")
      (codec-test--fire shell 'agent-message-chunk
                        '((:text-chunk . "No summary here.")))
      (should-not (codec--speaking-p))
      (codec-test--fire shell 'turn-complete '((:stop-reason . "end_turn")))
      (should (codec-test--wait-for (lambda () (null codec--voice-turn))))
      (should (equal (codec-test--speech) "Reply ready."))
      (codec-stop-speaking)
      ;; A first block with nothing speakable counts as none, and a later
      ;; block does not stand in for it.
      (codec--handle-utterance "Again?")
      (codec-test--fire shell 'agent-message-chunk
                        '((:text-chunk . "<spoken>```x```</spoken> b ")))
      (codec-test--fire shell 'agent-message-chunk
                        '((:text-chunk . "<spoken>Later.</spoken>")))
      (should-not (codec--speaking-p))
      (codec-test--fire shell 'turn-complete '((:stop-reason . "end_turn")))
      (should (codec-test--wait-for (lambda () (null codec--voice-turn))))
      (should (equal (codec-test--speech) "Reply ready.")))))

(ert-deftest codec-test-bottom-summary-waits-for-turn-end ()
  (codec-test--with-env
    (let ((shell (codec-test--shell "*agent-shell a*"))
          (codec-spoken-position 'bottom))
      (codec-test--start shell)
      (codec--handle-utterance "What happened?")
      (codec-test--fire shell 'agent-message-chunk
                        '((:text-chunk . "<spoken>Early.</spoken> body ")))
      (should-not (codec--speaking-p))
      (codec-test--fire shell 'agent-message-chunk
                        '((:text-chunk . "<spoken>Late.</spoken>")))
      (should-not (codec--speaking-p))
      (codec-test--fire shell 'turn-complete '((:stop-reason . "end_turn")))
      (should (codec-test--wait-for (lambda () (null codec--voice-turn))))
      (should (equal (codec-test--speech) "Late.")))))

(ert-deftest codec-test-top-block-gets-overlay ()
  (codec-test--with-env
    (let ((shell (codec-test--shell "*agent-shell a*"))
          (reply "<spoken>Done.</spoken>\nDetails.  <spoken>Not this.</spoken>\n"))
      (codec-test--start shell)
      (with-current-buffer shell
        (insert "Prompt: begin with <spoken>a summary</spoken>.\n"))
      (codec--handle-utterance "hi")
      (codec-test--fire shell 'agent-message-chunk `((:text-chunk . ,reply)))
      (with-current-buffer shell (insert reply))
      (codec-test--fire shell 'turn-complete '((:stop-reason . "end_turn")))
      (should (codec-test--wait-for (lambda () (null codec--voice-turn))))
      (let ((overlays (codec-test--spoken-overlays shell)))
        (should (= (length overlays) 1))
        (with-current-buffer shell
          (should (equal (buffer-substring (overlay-start (car overlays))
                                           (overlay-end (car overlays)))
                         "<spoken>Done.</spoken>")))
        (should (eq (overlay-get (car overlays) 'face) 'codec-spoken-face))))))

(ert-deftest codec-test-unmute-while-agent-busy-queues ()
  (codec-test--with-env
    (let ((shell (codec-test--shell "*agent-shell a*")))
      (codec-test--start shell)
      (codec--handle-utterance "What happened?")
      (setq codec-test--busy t
            codec-test--sent nil
            codec-test--commands nil)
      (codec-test--fire shell 'agent-message-chunk
                        '((:text-chunk . "<spoken>Done.</spoken> More")))
      (should (equal codec-test--commands '("mute")))
      ;; The speech ends before the turn: the listener is on again.
      (should (codec-test--wait-for (lambda () (not (codec--speaking-p)))))
      (should (equal codec-test--commands '("unmute" "mute")))
      (should (eq (codec-state) 'listening))
      ;; An utterance now waits for the turn to end.
      (codec--handle-utterance "Next step.")
      (should (equal codec--queue '("Next step.")))
      (should-not codec-test--sent)
      (setq codec-test--busy nil)
      (codec-test--fire shell 'turn-complete '((:stop-reason . "end_turn")))
      (should (codec-test--wait-for (lambda () codec-test--sent)))
      (should (equal (codec-test--sent-texts)
                     (list (codec-wrap-transcript "Next step."))))
      (should-not codec--queue)
      ;; The end of the turn spoke nothing more.
      (should-not (codec--speaking-p))
      (should (equal (codec-test--tts-runs) '(("Done.")))))))

(ert-deftest codec-test-piper-backend ()
  (codec-test--with-env
    (let* ((fake (expand-file-name "fake-tts.sh" codec-test--directory))
           (codec-tts-backend 'piper)
           (codec-piper-program fake)
           (codec-piper-model "/tmp/voice.onnx")
           (codec-piper-extra-args '("--length_scale" "0.9"))
           (codec-audio-player (list fake "-q")))
      (setenv "CODEC_FAKE_TTS_SLEEP" "0.5")
      (codec-speak "Hello there.")
      (should (codec--speaking-p))
      ;; Piper is done and the player plays its file.
      (should (codec-test--wait-for
               (lambda ()
                 (and codec--tts-process
                      (not (process-get codec--tts-process 'codec-then-play))))))
      (let ((wav (car (last (process-command codec--tts-process)))))
        (should (equal (with-temp-buffer
                         (insert-file-contents wav)
                         (buffer-string))
                       "Hello there.\n"))
        (should (codec-test--wait-for (lambda () (not (codec--speaking-p)))))
        (should (equal (codec-test--tts-runs)
                       `(("--model" "/tmp/voice.onnx" "--output_file" ,wav
                          "--length_scale" "0.9")
                         ("-q" ,wav))))
        (should-not (file-exists-p wav)))
      ;; Without a model, it tells the user.
      (let ((codec-piper-model nil))
        (codec-speak "Hi."))
      (should-not (codec--speaking-p))
      (should (string-match-p "codec-piper-model" (car codec-test--messages))))))

(ert-deftest codec-test-stop-piper-deletes-file ()
  (codec-test--with-env
    (let* ((fake (expand-file-name "fake-tts.sh" codec-test--directory))
           (codec-tts-backend 'piper)
           (codec-piper-program fake)
           (codec-piper-model "/tmp/voice.onnx")
           (codec-audio-player (list fake)))
      (setenv "CODEC_FAKE_TTS_SLEEP" "10")
      (codec-speak "Hello.")
      (let ((wav (process-get codec--tts-process 'codec-wav)))
        (should (file-exists-p wav))
        (codec-stop-speaking)
        (should-not (file-exists-p wav))))))

(ert-deftest codec-test-pedal-repeat-guard-default ()
  (should (equal (default-value 'codec-pedal-repeat-guard) 300)))

(ert-deftest codec-test-pedal-repeat-guard ()
  (codec-test--with-env
    (let ((codec-pedal-repeat-guard 300))
      (with-current-buffer (codec-test--shell "*agent-shell a*")
        ;; A held key: the second call is a repeat and toggles nothing.
        (codec-pedal)
        (codec-pedal)
        (should codec-mode)
        ;; Each repeat starts the time again.
        (setf (alist-get 'codec-pedal codec--pedal-times)
              (- (float-time) 0.2))
        (codec-pedal)
        (should codec-mode)
        ;; After the guard time, a press counts.
        (setf (alist-get 'codec-pedal codec--pedal-times)
              (- (float-time) 0.5))
        (codec-pedal)
        (should-not codec-mode)
        ;; The cancel pedal has its own time.
        (codec-cancel)
        (should (equal (car codec-test--messages) "codec: nothing to cancel"))
        (setq codec-test--messages nil)
        (codec-cancel)
        (should-not codec-test--messages)))))

(ert-deftest codec-test-pedal-repeat-guard-off ()
  (codec-test--with-env
    (let ((codec-pedal-repeat-guard nil))
      (with-current-buffer (codec-test--shell "*agent-shell a*")
        (codec-pedal)
        (should codec-mode)
        (codec-pedal)
        (should-not codec-mode)))))

;;;; Push-to-talk

(ert-deftest codec-test-push-to-talk-continuous ()
  (codec-test--with-env
    (codec-test--start (codec-test--shell "*agent-shell a*"))
    (should-not (member "--no-autostart" (process-command codec--process)))
    (should (eq (codec-state) 'listening))
    (setq codec-test--commands nil)
    (codec-push-to-talk-start)
    (should (equal codec-test--commands '("hold")))
    (should (eq (codec-state) 'listening))
    ;; A repeat of the start sends nothing.
    (codec-push-to-talk-start)
    (should (equal codec-test--commands '("hold")))
    ;; The release sends the held utterance, and the listener captures
    ;; again by itself.
    (codec-push-to-talk-stop)
    (should (equal codec-test--commands '("release" "hold")))
    (should (eq (codec-state) 'listening))
    ;; A stop without a start does nothing.
    (codec-push-to-talk-stop)
    (should (equal codec-test--commands '("release" "hold")))))

(ert-deftest codec-test-push-to-talk-capture ()
  (codec-test--with-env
    (let ((codec-capture 'push-to-talk)
          (shell (codec-test--shell "*agent-shell a*")))
      (codec-test--start shell)
      (should (member "--no-autostart" (process-command codec--process)))
      (should (eq (codec-state) 'stopped))
      (should (equal (substring-no-properties (codec--mode-line))
                     " Codec:ready"))
      (setq codec-test--commands nil)
      (codec-push-to-talk-start)
      (should (equal codec-test--commands '("hold")))
      (should (eq (codec-state) 'listening))
      (codec-test--say "Run the tests.")
      (should (codec-test--wait-for (lambda () codec-test--sent)))
      (codec-push-to-talk-stop)
      (should (equal codec-test--commands '("release" "say Run the tests." "hold")))
      (should (eq (codec-state) 'stopped))
      (codec-push-to-talk-stop)
      (should (equal (length codec-test--commands) 3)))))

(ert-deftest codec-test-push-to-talk-arguments ()
  (let ((codec-capture 'push-to-talk)
        (codec-drop-phrases nil)
        (codec-filler-words nil)
        (codec-listener-extra-args '("--beam-size" "1")))
    (should (equal (last (codec--listener-arguments) 3)
                   '("--no-autostart" "--beam-size" "1"))))
  (let ((codec-capture 'continuous))
    (should-not (member "--no-autostart" (codec--listener-arguments)))))

(ert-deftest codec-test-push-to-talk-turns-mode-on ()
  (codec-test--with-env
    (let ((codec-capture 'push-to-talk))
      (with-current-buffer (codec-test--shell "*agent-shell a*")
        (codec-push-to-talk-start))
      (should codec-mode)
      (should (equal codec-test--commands '("hold")))
      (should (codec-test--wait-for (lambda () codec--ready)))
      (should (eq (codec-state) 'listening))
      (codec-push-to-talk-stop)
      (should (eq (codec-state) 'stopped))
      ;; Mode off forgets a held pedal.
      (codec-push-to-talk-start)
      (codec-mode -1)
      (should-not codec--push-to-talk)
      (setq codec-test--commands nil)
      (codec-push-to-talk-stop)
      (should-not codec-test--commands))))

(ert-deftest codec-test-push-to-talk-max-hold-stops-lost-release ()
  (codec-test--with-env
    (codec-test--start (codec-test--shell "*agent-shell a*"))
    (codec-test--with-media t
      (let ((codec-push-to-talk-max-hold 0.05))
        (setq codec-test--commands nil)
        (codec-push-to-talk-start)
        (should codec--push-to-talk-timer)
        (should (equal codec-test--media '(pause)))
        ;; Emacs never gets the release.
        (should (codec-test--wait-for (lambda () (not codec--push-to-talk))))
        (should-not codec--push-to-talk-timer)
        (should (equal codec-test--commands '("release" "hold")))
        (should (equal codec-test--media '(resume pause)))
        (should-not codec--media-reasons)
        (with-current-buffer codec-log-buffer
          (should (string-match-p "no pedal release after 0.05 seconds"
                                  (buffer-string))))
        ;; A late release does nothing more.
        (codec-push-to-talk-stop)
        (should (equal codec-test--commands '("release" "hold")))))))

(ert-deftest codec-test-push-to-talk-release-cancels-max-hold ()
  (codec-test--with-env
    (codec-test--start (codec-test--shell "*agent-shell a*"))
    (let ((codec-push-to-talk-max-hold 0.05))
      (setq codec-test--commands nil)
      (codec-push-to-talk-start)
      (let ((timer codec--push-to-talk-timer))
        (should timer)
        ;; A repeat of the start keeps the timer and sends nothing.
        (codec-push-to-talk-start)
        (should (eq codec--push-to-talk-timer timer)))
      (codec-push-to-talk-stop)
      (should-not codec--push-to-talk-timer)
      (codec-test--idle 0.15)
      (should (equal codec-test--commands '("release" "hold")))
      (with-current-buffer codec-log-buffer
        (should-not (string-match-p "no pedal release" (buffer-string))))
      ;; nil means no limit.
      (let ((codec-push-to-talk-max-hold nil))
        (codec-push-to-talk-start)
        (should-not codec--push-to-talk-timer)
        (codec-push-to-talk-stop)))))

(ert-deftest codec-test-push-to-talk-mode-off-clears-hold ()
  (codec-test--with-env
    (let ((codec-capture 'push-to-talk)
          (codec-push-to-talk-max-hold 0.05)
          (shell (codec-test--shell "*agent-shell a*")))
      (codec-test--with-media t
        (codec-test--start shell)
        (codec-push-to-talk-start)
        (codec-mode -1)
        (should-not codec--push-to-talk)
        (should-not codec--capturing)
        (should-not codec--push-to-talk-timer)
        (should-not codec--media-reasons)
        (should (equal codec-test--media '(resume pause)))
        ;; A restart of the mode clears a hold too.
        (setq codec-test--media nil)
        (codec-test--start shell)
        (codec-push-to-talk-start)
        (codec-test--start shell)
        (should-not codec--push-to-talk)
        (should-not codec--capturing)
        (should-not codec--push-to-talk-timer)
        (should-not codec--media-reasons)
        (should (equal codec-test--media '(resume pause)))
        ;; So does a listener that stops.
        (setq codec-test--media nil)
        (codec-push-to-talk-start)
        (delete-process codec--process)
        (should (codec-test--wait-for (lambda () (not codec--push-to-talk))))
        (should-not codec--capturing)
        (should-not codec--push-to-talk-timer)
        (should-not codec--media-reasons)
        (should (equal codec-test--media '(resume pause)))))))

(ert-deftest codec-test-push-to-talk-stops-speech ()
  (codec-test--with-env
    (codec-test--start (codec-test--shell "*agent-shell a*"))
    (setenv "CODEC_FAKE_TTS_SLEEP" "10")
    (codec-speak "A long summary.")
    (should (eq (codec-state) 'speaking))
    (setq codec-test--commands nil)
    (codec-push-to-talk-start)
    (should-not (codec--speaking-p))
    (should (equal codec-test--commands '("hold" "unmute")))
    (should (eq (codec-state) 'listening))))

(ert-deftest codec-test-push-to-talk-keeps-mute ()
  (codec-test--with-env
    (codec-test--start (codec-test--shell "*agent-shell a*"))
    (codec-mute)
    (setq codec-test--commands nil)
    (codec-push-to-talk-start)
    (codec-push-to-talk-stop)
    (should codec--muted)
    (should (eq (codec-state) 'muted))
    (should (equal codec-test--commands '("release" "hold")))))

;;;; Hands-free listening

(defvar codec-test--listener-states nil
  "The state events of the listener, newest first.")

(defun codec-test--note-listener-state (event)
  "Note the state in the listener EVENT, if it is a state event."
  (let ((type (plist-get event :type)))
    (when (member type '("listening" "muted" "stopped"))
      (push type codec-test--listener-states))))

(defmacro codec-test--with-listener-states (&rest body)
  "Run BODY and note the listener's state events."
  (declare (indent 0) (debug t))
  `(let ((codec-test--listener-states nil))
     (advice-add 'codec--handle-event :before
                 #'codec-test--note-listener-state)
     (unwind-protect
         (progn ,@body)
       (advice-remove 'codec--handle-event
                      #'codec-test--note-listener-state))))

(ert-deftest codec-test-pedal-action-default ()
  (should (eq (default-value 'codec-pedal-action) 'mode)))

(ert-deftest codec-test-pedal-mode-action-ignores-hands-free ()
  (codec-test--with-env
    (with-current-buffer (codec-test--shell "*agent-shell a*")
      (codec-push-to-talk-start))
    ;; As before: the mode starts with `codec-capture'.
    (should-not (member "--no-autostart" (process-command codec--process)))
    (should (codec-test--wait-for (lambda () codec--ready)))
    (codec-push-to-talk-stop)
    (should (eq (codec-state) 'listening))
    (codec-pedal)
    (should-not codec-mode)))

(ert-deftest codec-test-pedal-capture-toggles-hands-free ()
  (codec-test--with-env
    (let ((codec-pedal-action 'capture))
      ;; Mode off: turn it on, with hands-free listening on.
      (with-current-buffer (codec-test--shell "*agent-shell a*")
        (codec-pedal))
      (should codec-mode)
      (should (member "codec: hands-free listening on" codec-test--messages))
      (should-not (member "--no-autostart" (process-command codec--process)))
      (should (codec-test--wait-for (lambda () codec--ready)))
      (should (eq (codec-state) 'listening))
      (let ((process codec--process))
        ;; On and listening: stop the capture, keep the listener.
        (setq codec-test--commands nil)
        (codec-pedal)
        (should codec-mode)
        (should (equal codec-test--commands '("stop")))
        (should (eq (codec-state) 'stopped))
        (should (equal (substring-no-properties (codec--mode-line))
                       " Codec:ready"))
        (should (equal (car codec-test--messages)
                       "codec: hands-free listening off"))
        (should (eq codec--process process))
        (should (process-live-p process))
        ;; On and stopped: start the capture.
        (codec-pedal)
        (should (equal codec-test--commands '("start" "stop")))
        (should (eq (codec-state) 'listening))
        (should (equal (car codec-test--messages)
                       "codec: hands-free listening on"))
        (should (eq codec--process process))
        (should (process-live-p process))))))

(ert-deftest codec-test-pedal-capture-stops-speech ()
  (codec-test--with-env
    (let ((codec-pedal-action 'capture))
      (codec-test--start (codec-test--shell "*agent-shell a*"))
      (setenv "CODEC_FAKE_TTS_SLEEP" "10")
      (codec-speak "Hi.")
      (codec-pedal)
      (should-not (codec--speaking-p))
      (should codec--hands-free)
      (should (eq (codec-state) 'listening)))))

(ert-deftest codec-test-pedal-capture-repeat-guard ()
  (codec-test--with-env
    (let ((codec-pedal-action 'capture)
          (codec-pedal-repeat-guard 300))
      (with-current-buffer (codec-test--shell "*agent-shell a*")
        (codec-pedal)
        (should (codec-test--wait-for (lambda () codec--ready)))
        ;; A held key: the repeat changes nothing.
        (setq codec-test--commands nil)
        (setf (alist-get 'codec-pedal codec--pedal-times)
              (- (float-time) 0.2))
        (codec-pedal)
        (should codec--hands-free)
        (should-not codec-test--commands)
        ;; After the guard time, a press counts.
        (setf (alist-get 'codec-pedal codec--pedal-times)
              (- (float-time) 0.5))
        (codec-pedal)
        (should-not codec--hands-free)
        (should (equal codec-test--commands '("stop")))))))

(ert-deftest codec-test-toggle-capture-command ()
  (codec-test--with-env
    (let ((codec-pedal-repeat-guard 300))
      (with-current-buffer (codec-test--shell "*agent-shell a*")
        (codec-toggle-capture))
      (should codec-mode)
      (should (codec-test--wait-for (lambda () codec--ready)))
      (should (eq (codec-state) 'listening))
      ;; No repeat guard: two quick calls switch twice.
      (setq codec-test--commands nil)
      (codec-toggle-capture)
      (codec-toggle-capture)
      (should (equal codec-test--commands '("start" "stop")))
      (should (eq (codec-state) 'listening))
      ;; A listener that stopped is started again.
      (codec-toggle-capture)
      (should (eq (codec-state) 'stopped))
      (let ((process codec--process))
        (delete-process process)
        (should (codec-test--wait-for (lambda () codec--error)))
        (codec-toggle-capture)
        (should-not (eq codec--process process))
        (should (codec-test--wait-for (lambda () codec--ready)))
        (should (eq (codec-state) 'listening))))))

(ert-deftest codec-test-toggle-capture-keeps-mute ()
  (codec-test--with-env
    (codec-test--start (codec-test--shell "*agent-shell a*"))
    (codec-mute)
    (codec-toggle-capture)
    (should (eq (codec-state) 'muted))
    (codec-unmute)
    (should (eq (codec-state) 'stopped))
    (codec-toggle-capture)
    (codec-mute)
    (should (eq (codec-state) 'muted))
    (codec-unmute)
    (should (eq (codec-state) 'listening))))

(ert-deftest codec-test-push-to-talk-hands-free-off ()
  (codec-test--with-env
    (codec-test--start (codec-test--shell "*agent-shell a*"))
    (codec-toggle-capture)
    (should (eq (codec-state) 'stopped))
    (codec-test--with-media t
      (setq codec-test--commands nil)
      (codec-push-to-talk-start)
      (should (equal codec-test--commands '("hold")))
      (should (eq (codec-state) 'listening))
      (should (equal codec-test--media '(pause)))
      (codec-test--say "Run the tests.")
      (should (codec-test--wait-for (lambda () codec-test--sent)))
      (codec-push-to-talk-stop)
      ;; Back to the state before the press: not capturing.
      (should (equal codec-test--commands
                     '("release" "say Run the tests." "hold")))
      (should (eq (codec-state) 'stopped))
      (should (equal codec-test--media '(resume pause))))))

(ert-deftest codec-test-push-to-talk-hands-free-on ()
  (codec-test--with-env
    (let ((codec-capture 'push-to-talk))
      (codec-test--start (codec-test--shell "*agent-shell a*"))
      (should (eq (codec-state) 'stopped))
      (codec-toggle-capture)
      (should (eq (codec-state) 'listening))
      (setq codec-test--commands nil)
      (codec-push-to-talk-start)
      (codec-push-to-talk-stop)
      ;; Hands-free is on now, so the capture goes on.
      (should (equal codec-test--commands '("release" "hold")))
      (should (eq (codec-state) 'listening)))))

(ert-deftest codec-test-push-to-talk-capture-action-from-mode-off ()
  (codec-test--with-env
    (let ((codec-pedal-action 'capture))
      (with-current-buffer (codec-test--shell "*agent-shell a*")
        (codec-push-to-talk-start))
      (should codec-mode)
      (should (member "--no-autostart" (process-command codec--process)))
      (should (equal codec-test--commands '("hold")))
      (should (codec-test--wait-for (lambda () codec--ready)))
      (should (eq (codec-state) 'listening))
      (codec-push-to-talk-stop)
      (should codec-mode)
      (should-not codec--hands-free)
      (should (eq (codec-state) 'stopped))
      ;; The toggle pedal now turns hands-free listening on.
      (setq codec-test--commands nil)
      (codec-pedal)
      (should (equal codec-test--commands '("start")))
      (should (eq (codec-state) 'listening)))))

(ert-deftest codec-test-push-to-talk-from-mode-off-reply-is-spoken ()
  (codec-test--with-env
    (let ((codec-pedal-action 'capture)
          (shell (codec-test--shell "*agent-shell a*")))
      (setenv "CODEC_FAKE_TTS_SLEEP" "0.1")
      (codec-test--with-media t
        (codec-test--with-listener-states
          ;; The center pedal turns codec on.
          (with-current-buffer shell
            (codec-push-to-talk-start))
          (should (codec-test--wait-for (lambda () codec--ready)))
          (codec-push-to-talk-stop)
          (should (eq (codec-state) 'stopped))
          (should (equal codec-test--media '(resume pause)))
          ;; The transcript comes after the release.
          (codec-test--say "What happened?")
          (should (codec-test--wait-for
                   (lambda () (codec-test--sent-texts))))
          (should codec--voice-turn)
          (should (eq (codec-state) 'stopped))
          ;; The reply is spoken, with the music paused.
          (setq codec-test--media nil
                codec-test--commands nil)
          (codec-test--fire-reply shell '("<spoken>Tests pass.</spoken>"))
          (should (codec--speaking-p))
          (should (equal (codec-test--speech) "Tests pass."))
          (should (eq (codec-state) 'speaking))
          (should (equal codec-test--media '(pause)))
          (should (codec-test--wait-for (lambda () (not (codec--speaking-p)))))
          (should (equal (codec-test--tts-runs) '(("Tests pass."))))
          (should (equal codec-test--media '(resume pause)))
          ;; After the speech codec still does not listen.
          (should (equal codec-test--commands '("unmute" "mute")))
          (should-not codec--capturing)
          (should (eq (codec-state) 'stopped))
          (should (equal (substring-no-properties (codec--mode-line))
                         " Codec:ready"))
          (should (codec-test--wait-for
                   (lambda () (equal (seq-take codec-test--listener-states 2)
                                     '("stopped" "muted"))))))))))

(ert-deftest codec-test-pedal-during-push-to-talk ()
  (codec-test--with-env
    (let ((codec-pedal-action 'capture))
      (codec-test--start (codec-test--shell "*agent-shell a*"))
      (codec-test--with-listener-states
        ;; Hands-free on: a press during the hold keeps the capture,
        ;; since a stop would end the hold.
        (setq codec-test--commands nil)
        (codec-push-to-talk-start)
        (codec-pedal)
        (should (equal codec-test--commands '("hold")))
        (should-not codec--hands-free)
        (should codec--capturing)
        (should (eq (codec-state) 'listening))
        ;; The release applies the switch.
        (codec-push-to-talk-stop)
        (should (equal codec-test--commands '("stop" "release" "hold")))
        (should (eq (codec-state) 'stopped))
        (codec-test--idle 0.1)
        (should (equal (car codec-test--listener-states) "stopped"))
        ;; Hands-free off: the release starts hands-free listening.
        (setq codec-test--commands nil
              codec-test--listener-states nil)
        (codec-push-to-talk-start)
        (codec-pedal)
        (should (equal codec-test--commands '("hold")))
        (should (eq (codec-state) 'listening))
        (codec-push-to-talk-stop)
        (should (equal codec-test--commands '("start" "release" "hold")))
        (should (eq (codec-state) 'listening))
        (codec-test--idle 0.1)
        ;; The release went back to stopped, the start to listening.
        (should (equal codec-test--listener-states
                       '("listening" "stopped" "listening")))
        ;; Two presses during a hold send nothing more.
        (setq codec-test--commands nil)
        (codec-push-to-talk-start)
        (codec-pedal)
        (codec-pedal)
        (codec-push-to-talk-stop)
        (should (equal codec-test--commands '("release" "hold")))
        (should (eq (codec-state) 'listening))))))

(ert-deftest codec-test-speech-unmute-keeps-hands-free-off ()
  (codec-test--with-env
    (codec-test--start (codec-test--shell "*agent-shell a*"))
    (codec-toggle-capture)
    ;; Let the listener's answer to the stop come in first.
    (codec-test--idle 0.1)
    (setenv "CODEC_FAKE_TTS_SLEEP" "0.1")
    (codec-test--with-media t
      (codec-test--with-listener-states
        (setq codec-test--commands nil)
        (codec-speak "Hi.")
        (should (eq (codec-state) 'speaking))
        (should (codec-test--wait-for (lambda () (not (codec--speaking-p)))))
        ;; The unmute after the speech starts no capture.
        (should (equal codec-test--commands '("unmute" "mute")))
        (should-not codec--capturing)
        (should (eq (codec-state) 'stopped))
        ;; The listener itself stays stopped.
        (should (codec-test--wait-for
                 (lambda () (equal codec-test--listener-states
                                   '("stopped" "muted")))))
        (should (equal codec-test--media '(resume pause)))))))

;;;; Music

(defvar codec-test--media nil "The calls of the music stubs, newest first.")

(defmacro codec-test--with-media (playing &rest body)
  "Run BODY with stub music functions; the pause returns PLAYING.
The stubs record their calls in `codec-test--media'."
  (declare (indent 1) (debug t))
  `(let ((codec-test--media nil)
         (codec-media-pause-function
          (lambda () (push 'pause codec-test--media) ,playing))
         (codec-media-resume-function
          (lambda () (push 'resume codec-test--media))))
     ,@body))

(ert-deftest codec-test-media-defaults ()
  (should-not (default-value 'codec-media-pause-function))
  (should-not (default-value 'codec-media-resume-function))
  (should (equal (default-value 'codec-media-pause-for)
                 '(speaking capturing))))

(ert-deftest codec-test-media-pause-while-speaking ()
  (codec-test--with-env
    (codec-test--start (codec-test--shell "*agent-shell a*"))
    (setenv "CODEC_FAKE_TTS_SLEEP" "0.1")
    (codec-test--with-media t
      (codec-speak "Hi.")
      (should (equal codec-test--media '(pause)))
      (should (codec-test--wait-for (lambda () (not (codec--speaking-p)))))
      (should (equal codec-test--media '(resume pause)))
      ;; A new speech that interrupts the old one pauses nothing more.
      (setq codec-test--media nil)
      (setenv "CODEC_FAKE_TTS_SLEEP" "10")
      (codec-speak "One.")
      (codec-speak "Two.")
      (should (equal codec-test--media '(pause)))
      (codec-stop-speaking)
      (should (equal codec-test--media '(resume pause))))))

(ert-deftest codec-test-media-not-playing-is-not-resumed ()
  (codec-test--with-env
    (codec-test--start (codec-test--shell "*agent-shell a*"))
    (setenv "CODEC_FAKE_TTS_SLEEP" "0.1")
    (codec-test--with-media nil
      (codec-speak "Hi.")
      (should (codec-test--wait-for (lambda () (not (codec--speaking-p)))))
      (should (equal codec-test--media '(pause)))
      (setq codec-test--media nil)
      (codec-push-to-talk-start)
      (codec-push-to-talk-stop)
      (should (equal codec-test--media '(pause))))))

(ert-deftest codec-test-media-pause-while-capturing ()
  (codec-test--with-env
    (codec-test--start (codec-test--shell "*agent-shell a*"))
    (codec-test--with-media t
      (codec-push-to-talk-start)
      (should (equal codec-test--media '(pause)))
      (codec-push-to-talk-start)
      (should (equal codec-test--media '(pause)))
      (codec-push-to-talk-stop)
      (should (equal codec-test--media '(resume pause)))
      ;; Mode off while the pedal is held resumes the music.
      (setq codec-test--media nil)
      (codec-push-to-talk-start)
      (codec-mode -1)
      (should (equal codec-test--media '(resume pause))))))

(ert-deftest codec-test-media-overlapping-reasons ()
  (codec-test--with-env
    (codec-test--start (codec-test--shell "*agent-shell a*"))
    (setenv "CODEC_FAKE_TTS_SLEEP" "0.1")
    (codec-test--with-media t
      ;; Speech starts and ends while the pedal is held.
      (codec-push-to-talk-start)
      (codec-speak "Hi.")
      (should (codec-test--wait-for (lambda () (not (codec--speaking-p)))))
      (should (equal codec-test--media '(pause)))
      (codec-push-to-talk-stop)
      (should (equal codec-test--media '(resume pause)))
      ;; The pedal barges in while codec speaks.
      (setq codec-test--media nil)
      (setenv "CODEC_FAKE_TTS_SLEEP" "10")
      (codec-speak "A long summary.")
      (codec-push-to-talk-start)
      (should-not (codec--speaking-p))
      (should (equal codec-test--media '(pause)))
      (codec-push-to-talk-stop)
      (should (equal codec-test--media '(resume pause))))))

(ert-deftest codec-test-media-pause-for-filters-reasons ()
  (codec-test--with-env
    (codec-test--start (codec-test--shell "*agent-shell a*"))
    (setenv "CODEC_FAKE_TTS_SLEEP" "0.1")
    (codec-test--with-media t
      (let ((codec-media-pause-for '(capturing)))
        (codec-speak "Hi.")
        (should (codec-test--wait-for (lambda () (not (codec--speaking-p)))))
        (should-not codec-test--media)
        (codec-push-to-talk-start)
        (codec-push-to-talk-stop)
        (should (equal codec-test--media '(resume pause)))))))

(ert-deftest codec-test-media-nil-functions ()
  (codec-test--with-env
    (codec-test--start (codec-test--shell "*agent-shell a*"))
    (setenv "CODEC_FAKE_TTS_SLEEP" "0.1")
    (codec-speak "Hi.")
    (should (codec--speaking-p))
    (should (codec-test--wait-for (lambda () (not (codec--speaking-p)))))
    (codec-push-to-talk-start)
    (codec-push-to-talk-stop)
    ;; A pause function without a resume function.
    (let* ((paused 0)
           (codec-media-pause-function (lambda () (cl-incf paused) t)))
      (codec-push-to-talk-start)
      (codec-push-to-talk-stop)
      (should (= paused 1)))
    (should-not codec--media-reasons)))

(ert-deftest codec-test-media-error-does-not-break-speech ()
  (codec-test--with-env
    (codec-test--start (codec-test--shell "*agent-shell a*"))
    (setenv "CODEC_FAKE_TTS_SLEEP" "0.1")
    (let ((codec-media-pause-function (lambda () (error "Spotify is gone")))
          (codec-media-resume-function (lambda () (error "Not called"))))
      (codec-speak "Hi.")
      (should (codec--speaking-p))
      (should (equal (codec-test--speech) "Hi."))
      (should (equal (car codec-test--messages)
                     "codec: cannot pause the music: Spotify is gone"))
      (should (codec-test--wait-for (lambda () (not (codec--speaking-p)))))
      ;; It did not pause, so there is nothing to resume.
      (should-not codec--media-paused)
      ;; The second error goes only to the log.
      (setq codec-test--messages nil)
      (codec-push-to-talk-start)
      (should codec--push-to-talk)
      (codec-push-to-talk-stop)
      (should-not (seq-some (lambda (m) (string-match-p "music" m))
                            codec-test--messages))
      (with-current-buffer codec-log-buffer
        (should (string-match-p "cannot pause the music: Spotify is gone"
                                (buffer-string)))))
    ;; An error in the resume function is caught too.
    (let ((codec-media-pause-function (lambda () t))
          (codec-media-resume-function (lambda () (error "No resume"))))
      (codec-push-to-talk-start)
      (codec-push-to-talk-stop)
      (should-not codec--media-paused)
      (with-current-buffer codec-log-buffer
        (should (string-match-p "cannot resume the music: No resume"
                                (buffer-string)))))))

(defun codec-test--idle (seconds)
  "Wait SECONDS and run the timers that are due."
  (codec-test--wait-for #'ignore seconds))

(ert-deftest codec-test-media-resume-delay-keeps-paused ()
  (codec-test--with-env
    (codec-test--start (codec-test--shell "*agent-shell a*"))
    (codec-test--with-media t
      (let ((codec-media-resume-delay 0.05))
        (codec-push-to-talk-start)
        (codec-push-to-talk-stop)
        (should codec--media-resume-timer)
        (should (equal codec-test--media '(pause)))
        ;; A new reason in the delay: no resume, and no second pause.
        (codec-push-to-talk-start)
        (should-not codec--media-resume-timer)
        (should codec--media-paused)
        (codec-test--idle 0.15)
        (should (equal codec-test--media '(pause)))
        ;; A new speech that interrupts the old one does the same.
        (setenv "CODEC_FAKE_TTS_SLEEP" "10")
        (codec-speak "One.")
        (codec-push-to-talk-stop)
        (codec-speak "Two.")
        (codec-test--idle 0.15)
        (should (equal codec-test--media '(pause)))
        ;; The last release resumes once.
        (codec-stop-speaking)
        (should (equal codec-test--media '(pause)))
        (should (codec-test--wait-for
                 (lambda () (equal codec-test--media '(resume pause)))))
        (codec-test--idle 0.15)
        (should (equal codec-test--media '(resume pause)))
        (should-not codec--media-paused)))))

(ert-deftest codec-test-media-resume-delay-resumes-once ()
  (codec-test--with-env
    (codec-test--start (codec-test--shell "*agent-shell a*"))
    (codec-test--with-media t
      (let ((codec-media-resume-delay 0.05))
        (codec-push-to-talk-start)
        (codec-push-to-talk-stop)
        (should (equal codec-test--media '(pause)))
        (should (memq #'codec--media-stop kill-emacs-hook))
        (should (codec-test--wait-for
                 (lambda () (equal codec-test--media '(resume pause)))))
        (codec-test--idle 0.15)
        (should (equal codec-test--media '(resume pause)))
        (should-not codec--media-resume-timer)
        (should-not codec--media-paused)
        (should-not (memq #'codec--media-stop kill-emacs-hook))))))

(ert-deftest codec-test-media-mode-off-resumes-at-once ()
  (codec-test--with-env
    (codec-test--start (codec-test--shell "*agent-shell a*"))
    (codec-test--with-media t
      (let ((codec-media-resume-delay 0.05))
        (codec-push-to-talk-start)
        (codec-push-to-talk-stop)
        (should codec--media-resume-timer)
        (codec-mode -1)
        (should (equal codec-test--media '(resume pause)))
        (should-not codec--media-resume-timer)
        (codec-test--idle 0.15)
        (should (equal codec-test--media '(resume pause)))
        ;; Emacs exit resumes too.
        (setq codec-test--media nil)
        (codec--media-hold 'speaking)
        (should (equal codec-test--media '(pause)))
        (run-hooks 'kill-emacs-hook)
        (should (equal codec-test--media '(resume pause)))
        (should-not codec--media-reasons)))))

(ert-deftest codec-test-media-resume-delay-nil-functions ()
  (codec-test--with-env
    (let ((codec-media-resume-delay 0.05)
          (codec-media-pause-function (lambda () t)))
      (codec--media-hold 'capturing)
      (codec--media-release 'capturing)
      (should codec--media-resume-timer)
      (should (codec-test--wait-for (lambda () (not codec--media-paused))))
      (should-not codec--media-resumed-at))
    (codec--media-stop)
    (should-not codec--media-paused)))

(defun codec-test--osascript-runs (log)
  "Return the runs of test/fake-osascript.sh in LOG, as argument lists."
  (with-temp-buffer
    (insert-file-contents log)
    (mapcar (lambda (line) (split-string line "|" t))
            (split-string (buffer-string) "\n" t))))

(ert-deftest codec-test-media-spotify ()
  (codec-test--with-env
    (let ((log (make-temp-file "codec-osascript-log")))
      (unwind-protect
          (progn
            (setenv "CODEC_FAKE_OSASCRIPT_LOG" log)
            (setenv "CODEC_FAKE_OSASCRIPT_OUTPUT" "paused")
            (should (codec-media-spotify-pause))
            (setenv "CODEC_FAKE_OSASCRIPT_OUTPUT" "")
            (should-not (codec-media-spotify-pause))
            (should-not (codec-media-spotify-resume))
            (let ((runs (codec-test--osascript-runs log)))
              (should (= (length runs) 3))
              (let ((pause (string-join (car runs) "\n")))
                (should (string-match-p "tell application \"Spotify\"" pause))
                (should (string-match-p "if it is running then" pause))
                (should (string-match-p "if player state is playing then"
                                        pause))
                (should (equal (seq-filter (lambda (a) (equal a "-e"))
                                           (car runs))
                               (make-list 9 "-e"))))
              (should (equal (nth 2 runs)
                             '("-e" "tell application \"Spotify\" to if it is running then play"))))
            ;; A failure is an error, which codec logs.
            (setenv "CODEC_FAKE_OSASCRIPT_EXIT" "1")
            (setenv "CODEC_FAKE_OSASCRIPT_OUTPUT" "not allowed")
            (should-error (codec-media-spotify-pause))
            (let ((codec-media-pause-function #'codec-media-spotify-pause))
              (codec-push-to-talk-start)
              (codec-push-to-talk-stop))
            (with-current-buffer codec-log-buffer
              (should (string-match-p "cannot pause the music: .*not allowed"
                                      (buffer-string)))))
        (delete-file log)))))

(defconst codec-test--spotify-play
  '("-e" "tell application \"Spotify\" to if it is running then play")
  "The run of test/fake-osascript.sh for a Spotify play.")

(ert-deftest codec-test-media-spotify-pause-after-resume ()
  (codec-test--with-env
    (codec-test--start (codec-test--shell "*agent-shell a*"))
    (let ((log (make-temp-file "codec-osascript-log"))
          (codec-media-pause-function #'codec-media-spotify-pause)
          (codec-media-resume-function #'codec-media-spotify-resume))
      (unwind-protect
          (progn
            (setenv "CODEC_FAKE_OSASCRIPT_LOG" log)
            (setenv "CODEC_FAKE_OSASCRIPT_OUTPUT" "paused")
            (codec-push-to-talk-start)
            (codec-push-to-talk-stop)
            (should codec--media-resumed-at)
            ;; Spotify still says it does not play: pause all the same.
            (setenv "CODEC_FAKE_OSASCRIPT_OUTPUT" "")
            (codec-push-to-talk-start)
            (should codec--media-paused)
            (let ((runs (codec-test--osascript-runs log)))
              (should (= (length runs) 3))
              (should (equal (nth 1 runs) codec-test--spotify-play))
              (should (equal (nth 2 runs)
                             '("-e" "tell application \"Spotify\" to if it is running then pause"))))
            (codec-push-to-talk-stop)
            (should (= (length (codec-test--osascript-runs log)) 4))
            ;; Long after the resume, the pause checks the state again.
            (setq codec--media-resumed-at (- (float-time) 5))
            (should-not (codec-media-spotify-pause))
            (let ((runs (codec-test--osascript-runs log)))
              (should (= (length runs) 5))
              (should (string-match-p "if player state is playing then"
                                      (string-join (nth 4 runs) "\n")))))
        (delete-file log)))))

(ert-deftest codec-test-media-spotify-resume-retry ()
  (codec-test--with-env
    (let ((log (make-temp-file "codec-osascript-log")))
      (unwind-protect
          (progn
            (setenv "CODEC_FAKE_OSASCRIPT_LOG" log)
            ;; Spotify does not play after the play: play once more.
            (setenv "CODEC_FAKE_OSASCRIPT_OUTPUT" "paused")
            (should-not (codec-media-spotify-resume))
            (should (equal (codec-test--osascript-runs log)
                           (list codec-test--spotify-play)))
            (should (codec-test--wait-for
                     (lambda ()
                       (= (length (codec-test--osascript-runs log)) 3))))
            (codec-test--idle 0.15)
            (let ((runs (codec-test--osascript-runs log)))
              (should (= (length runs) 3))
              (should (string-match-p "if player state is playing then"
                                      (string-join (nth 1 runs) "\n")))
              (should (equal (nth 2 runs) codec-test--spotify-play)))
            (with-current-buffer codec-log-buffer
              (should (string-match-p "Spotify does not play after a resume"
                                      (buffer-string))))
            ;; Spotify plays: no second play.
            (delete-file log)
            (setenv "CODEC_FAKE_OSASCRIPT_OUTPUT" "playing")
            (codec-media-spotify-resume)
            (should (codec-test--wait-for
                     (lambda ()
                       (= (length (codec-test--osascript-runs log)) 2))))
            (codec-test--idle 0.15)
            (should (= (length (codec-test--osascript-runs log)) 2))
            ;; A reason is active again: no check, no second play.
            (delete-file log)
            (setenv "CODEC_FAKE_OSASCRIPT_OUTPUT" "paused")
            (codec-media-spotify-resume)
            (setq codec--media-reasons '(speaking))
            (codec-test--idle 0.15)
            (should-not codec--media-spotify-check-timer)
            (should (equal (codec-test--osascript-runs log)
                           (list codec-test--spotify-play))))
        (when (file-exists-p log)
          (delete-file log))))))

;;;; Listener command

(ert-deftest codec-test-listener-arguments ()
  (let ((codec-model "base.en")
        (codec-device 'auto)
        (codec-compute-type 'auto)
        (codec-silence-ms 700)
        (codec-drop-phrases '("okay" "bye"))
        (codec-filler-words '("like" "so"))
        (codec-listener-extra-args '("--beam-size" "1")))
    (should (equal (codec--listener-arguments)
                   '("--model" "base.en" "--device" "auto"
                     "--compute-type" "auto" "--silence-ms" "700"
                     "--drop-phrase" "okay" "--drop-phrase" "bye"
                     "--filler-word" "like" "--filler-word" "so"
                     "--beam-size" "1")))))

(ert-deftest codec-test-listener-arguments-no-filler-words ()
  (let ((codec-drop-phrases nil)
        (codec-filler-words nil)
        (codec-listener-extra-args nil))
    (should (eq (default-value 'codec-filler-words) nil))
    (should-not (member "--filler-word" (codec--listener-arguments)))))

(ert-deftest codec-test-listener-arguments-device ()
  (let ((codec-drop-phrases nil)
        (codec-listener-extra-args nil))
    (dolist (case '((cpu auto "cpu" "auto")
                    (mps "float16" "mps" "float16")
                    ("cuda" "int8_float16" "cuda" "int8_float16")))
      (let ((codec-device (nth 0 case))
            (codec-compute-type (nth 1 case)))
        (let ((args (codec--listener-arguments)))
          (should (equal (cadr (member "--device" args)) (nth 2 case)))
          (should (equal (cadr (member "--compute-type" args))
                         (nth 3 case))))))))

(ert-deftest codec-test-device-defaults ()
  (should (eq (default-value 'codec-device) 'auto))
  (should (eq (default-value 'codec-compute-type) 'auto)))

(ert-deftest codec-test-ready-names-the-device ()
  (codec-test--with-env
    (let ((shell (codec-test--shell "*agent-shell a*")))
      (codec-test--start shell)
      (should (equal codec--device "mps, int8_float16"))
      (should (member "codec: ready on mps, int8_float16" codec-test--messages))
      (should (string-match-p "listening on mps, int8_float16"
                              (plist-get (text-properties-at
                                          0 (codec--mode-line))
                                         'help-echo)))
      (with-current-buffer codec-log-buffer
        (should (string-match-p "ready on mps, int8_float16"
                                (buffer-string))))
      (codec-mode -1)
      (should-not codec--device))))

(ert-deftest codec-test-ready-without-device ()
  (codec-test--with-env
    (let ((codec--ready nil)
          (codec--muted-for-target nil)
          (codec--device 'stale))
      (codec--handle-line "{\"type\":\"ready\"}")
      (should codec--ready)
      (should-not codec--device)
      (should (member "codec: ready" codec-test--messages))
      (codec--handle-line "{\"type\":\"ready\",\"device\":\"cpu\",\"x\":[1]}")
      (should (equal codec--device "cpu")))))

(ert-deftest codec-test-default-command-uses-uv ()
  (let ((codec-listener-command nil)
        (codec-listener-directory "/tmp/codec-listener/")
        (codec-uv-program "sh"))
    (should (equal (codec--listener-base-command)
                   '("sh" "run" "--project" "/tmp/codec-listener/" "--frozen"
                     "--quiet" "python" "/tmp/codec-listener/codec_listener.py")))))

(ert-deftest codec-test-default-listener-directory ()
  (let ((codec-listener-directory nil))
    (should (file-exists-p (expand-file-name "codec_listener.py"
                                             (codec--listener-directory))))))

;;;; Mode line indicator

(defconst codec-test--states
  '(off starting listening muted stopped held speaking error)
  "Every value of `codec-state'.")

(defmacro codec-test--with-state (state &rest body)
  "Run BODY with `codec-state' stubbed to return STATE."
  (declare (indent 1) (debug t))
  `(cl-letf (((symbol-function 'codec-state) (lambda () ,state)))
     ,@body))

(defmacro codec-test--with-nerd-icons (icons &rest body)
  "Run BODY as if nerd-icons were loaded with only the ICONS names.
The stubbed `nerd-icons-mdicon' returns a string with a font family,
as nerd-icons does, and signals an error for other names."
  (declare (indent 1) (debug t))
  `(let ((original-featurep (symbol-function 'featurep)))
     (cl-letf (((symbol-function 'featurep)
                (lambda (feature &rest args)
                  (or (eq feature 'nerd-icons)
                      (apply original-featurep feature args))))
               ((symbol-function 'nerd-icons-mdicon)
                (lambda (name &rest _args)
                  (unless (member name ,icons)
                    (error "Unable to find icon with name `%s'" name))
                  (propertize (concat "<" name ">")
                              'face '(:family "Symbols Nerd Font Mono")))))
       ,@body)))

(defun codec-test--indicator-faces (string)
  "Return the face of the first character of the indicator STRING."
  (let ((face (get-text-property 1 'face string)))
    (if (and (consp face) (not (keywordp (car face)))) face (list face))))

(ert-deftest codec-test-indicator-listening-p ()
  (should (codec-indicator-listening-p 'listening))
  (should (codec-indicator-listening-p 'held))
  (dolist (state '(off starting muted stopped speaking error))
    (should-not (codec-indicator-listening-p state)))
  (codec-test--with-state 'listening
    (should (codec-indicator-listening-p)))
  (codec-test--with-state 'speaking
    (should-not (codec-indicator-listening-p))))

(ert-deftest codec-test-indicator-text-without-icons ()
  (let ((codec-indicator-use-icons nil))
    (dolist (state codec-test--states)
      (codec-test--with-state state
        (let ((indicator (codec-indicator)))
          (should (equal (substring-no-properties indicator)
                         (concat " " (alist-get state codec-indicator-text))))
          (should (memq (pcase state
                          ('listening 'success)
                          ('held 'warning)
                          ('error 'error)
                          (_ 'shadow))
                        (codec-test--indicator-faces indicator))))))
    ;; Each state has its own text.
    (should (= (length (delete-dups
                        (mapcar (lambda (state)
                                  (alist-get state codec-indicator-text))
                                codec-test--states)))
               (length codec-test--states)))))

(ert-deftest codec-test-indicator-text-when-nerd-icons-absent ()
  (let ((codec-indicator-use-icons t)
        (original-featurep (symbol-function 'featurep)))
    (cl-letf (((symbol-function 'featurep)
               (lambda (feature &rest args)
                 (and (not (eq feature 'nerd-icons))
                      (apply original-featurep feature args)))))
      (codec-test--with-state 'listening
        (should (equal (substring-no-properties (codec-indicator)) " mic:ON")))
      (codec-test--with-state 'off
        (should (equal (substring-no-properties (codec-indicator))
                       " mic:off"))))))

(ert-deftest codec-test-indicator-icons ()
  (let ((codec-indicator-use-icons t))
    (codec-test--with-nerd-icons (mapcar #'cdr codec-indicator-icons)
      (dolist (state codec-test--states)
        (codec-test--with-state state
          (let* ((indicator (codec-indicator))
                 (faces (codec-test--indicator-faces indicator)))
            (should (equal (substring-no-properties indicator)
                           (format " <%s>"
                                   (alist-get state codec-indicator-icons))))
            ;; The icon's font family stays, and the state's face is added.
            (should (member '(:family "Symbols Nerd Font Mono") faces))
            (should (memq (if (codec-indicator-listening-p state)
                              (if (eq state 'held) 'warning 'success)
                            (if (eq state 'error) 'error 'shadow))
                          faces))))))
    ;; An unknown icon name falls back to the text.
    (codec-test--with-nerd-icons '("nf-md-microphone")
      (codec-test--with-state 'muted
        (should (equal (substring-no-properties (codec-indicator))
                       " mic:muted"))))
    ;; With icons turned off, nerd-icons is not used.
    (let ((codec-indicator-use-icons nil))
      (codec-test--with-nerd-icons (mapcar #'cdr codec-indicator-icons)
        (codec-test--with-state 'listening
          (should (equal (substring-no-properties (codec-indicator))
                         " mic:ON")))))))

(ert-deftest codec-test-indicator-icon-names-exist ()
  "Each icon in `codec-indicator-icons' exists in the installed nerd-icons."
  (let ((directory (expand-file-name "straight/build/nerd-icons"
                                     user-emacs-directory)))
    (skip-unless (or (featurep 'nerd-icons) (file-directory-p directory)))
    (let ((load-path (cons directory load-path)))
      (require 'nerd-icons))
    (dolist (icon codec-indicator-icons)
      (should (assoc (cdr icon) (symbol-value 'nerd-icons/mdicon-alist))))))

(ert-deftest codec-test-indicator-help-and-click ()
  (codec-test--with-env
    (let ((codec-indicator-use-icons nil)
          (shell (codec-test--shell "*agent-shell a*")))
      (let ((indicator (codec-indicator)))
        (should (eq (lookup-key (get-text-property 1 'local-map indicator)
                                [mode-line mouse-1])
                    #'codec-mode))
        (should (equal (get-text-property 1 'mouse-face indicator)
                       'mode-line-highlight))
        (should (string-match-p "off, not listening"
                                (get-text-property 1 'help-echo indicator)))
        (should (string-match-p "Target: none"
                                (get-text-property 1 'help-echo indicator)))
        (should (string-match-p "turn codec on"
                                (get-text-property 1 'help-echo indicator))))
      (codec-test--start shell)
      (let ((indicator (codec-indicator)))
        (should (equal (substring-no-properties indicator) " mic:ON"))
        (should (string-match-p "^codec: listening"
                                (get-text-property 1 'help-echo indicator)))
        (should (string-match-p "Target: \\*agent-shell a\\*"
                                (get-text-property 1 'help-echo indicator)))
        (should (string-match-p "turn codec off"
                                (get-text-property 1 'help-echo indicator))))
      (codec-mute)
      (should (equal (substring-no-properties (codec-indicator))
                     " mic:muted")))))

(defun codec-test--render (construct)
  "Return the text of the mode line CONSTRUCT of strings and :eval forms.
`format-mode-line' returns an empty string in batch mode."
  (pcase construct
    ((pred stringp) construct)
    (`(:eval ,form) (codec-test--render (eval form t)))
    ((pred consp) (mapconcat #'codec-test--render construct ""))
    (_ "")))

(ert-deftest codec-test-indicator-mode-adds-one-entry ()
  (let ((global-mode-string nil)
        (codec-indicator-mode nil)
        (codec-indicator-use-icons nil)
        (count (lambda ()
                 (seq-count (lambda (entry)
                              (equal entry '(:eval (codec-indicator))))
                            global-mode-string))))
    (codec-indicator-mode 1)
    (should codec-indicator-mode)
    (should (= (funcall count) 1))
    (codec-indicator-mode 1)
    (should (= (funcall count) 1))
    ;; It works with codec-mode never started.
    (should (equal (codec-test--render global-mode-string) " mic:off"))
    (codec-indicator-mode -1)
    (should-not codec-indicator-mode)
    (should (= (funcall count) 0))
    ;; Other entries stay, and a string value is kept.
    (setq global-mode-string '("" "a" (:eval "b")))
    (codec-indicator-mode 1)
    (should (equal global-mode-string
                   '("" "a" (:eval "b") (:eval (codec-indicator)))))
    (codec-indicator-mode -1)
    (should (equal global-mode-string '("" "a" (:eval "b"))))
    (setq global-mode-string "x")
    (codec-indicator-mode 1)
    (should (= (funcall count) 1))
    (should (equal (codec-test--render global-mode-string) "x mic:off"))
    (codec-indicator-mode -1)
    (should (= (funcall count) 0))
    (should (equal (codec-test--render global-mode-string) "x"))))

(ert-deftest codec-test-target-change-updates-mode-line ()
  (codec-test--with-env
    (let ((shell (codec-test--shell "*agent-shell a*"))
          (updates 0))
      (codec-test--start shell)
      (cl-letf (((symbol-function 'force-mode-line-update)
                 (lambda (&optional all)
                   (when all (cl-incf updates)))))
        (codec--set-target nil)
        (should (> updates 0))
        (setq updates 0)
        (codec--set-target shell)
        (should (> updates 0))))))

;;;; Visible target

(defmacro codec-test--with-visible (&rest body)
  "Run BODY as `codec-test--with-env' does, with the policy `visible'.
BODY starts with one window, and the windows come back after it."
  (declare (indent 0) (debug t))
  `(codec-test--with-env
     (let ((codec-target-policy 'visible))
       (save-window-excursion
         (delete-other-windows)
         ,@body))))

(defun codec-test--show-below (buffer)
  "Show BUFFER in a new window below the selected one; return that window."
  (let ((window (split-window)))
    (set-window-buffer window buffer)
    window))

(defun codec-test--sent-buffers ()
  "Return the buffers that got a voice prompt, oldest first."
  (mapcar (lambda (call) (plist-get call :shell-buffer))
          (seq-filter (lambda (call) (plist-get call :submit))
                      (reverse codec-test--sent))))

(defun codec-test--target-log-lines ()
  "Return the \"target:\" lines of `codec-log-buffer', oldest first."
  (with-current-buffer (get-buffer-create codec-log-buffer)
    (seq-filter (lambda (line) (string-match-p "codec: target: " line))
                (split-string (buffer-string) "\n" t))))

(ert-deftest codec-test-visible-is-default ()
  (should (eq (default-value 'codec-target-policy) 'visible)))

(ert-deftest codec-test-visible-target-follows-selected-window ()
  (codec-test--with-visible
    (with-current-buffer (get-buffer-create codec-log-buffer)
      (erase-buffer))
    (let* ((a (codec-test--shell "*agent-shell a*"))
           (b (codec-test--shell "*agent-shell b*"))
           (window-a (progn (switch-to-buffer a) (selected-window)))
           (window-b (codec-test--show-below b)))
      ;; The current buffer does not count, only the windows.
      (codec-test--start b)
      (should (eq codec--target a))
      (codec--handle-utterance "first")
      (codec--handle-utterance "second")
      (select-window window-b)
      (codec--handle-utterance "third")
      (should (eq codec--target b))
      (select-window window-a)
      (codec--handle-utterance "fourth")
      (should (equal (codec-test--sent-buffers) (list a a b a)))
      ;; One log line for each change, not for each send.
      (should (equal (length (codec-test--target-log-lines)) 3))
      (should (string-suffix-p "target: *agent-shell b*"
                               (nth 1 (codec-test--target-log-lines))))
      ;; b keeps its subscriptions while its voice turn is open.
      (should (equal (length (seq-filter (lambda (s) (eq (car s) a))
                                         codec--subscriptions))
                     4))
      (should (assq b codec--subscriptions))
      (codec-test--fire b 'turn-complete '((:stop-reason . "cancelled")))
      (should (codec-test--wait-for (lambda () (null (codec--voice-turn-in b)))))
      (should-not (assq b codec--subscriptions))
      (should (equal (length codec-test--unsubscribed) 4)))))

(ert-deftest codec-test-visible-target-order ()
  (codec-test--with-visible
    (let* ((a (codec-test--shell "*agent-shell a*"))
           (b (codec-test--shell "*agent-shell b*"))
           (notes (get-buffer-create "*codec notes*"))
           (window-a (progn (switch-to-buffer a) (selected-window)))
           (window-b (codec-test--show-below b))
           (window-notes (codec-test--show-below notes)))
      ;; The selected window wins.
      (select-window window-b)
      (should (eq (codec--visible-target) b))
      ;; Else the window of the frame selected last.
      (select-window window-notes)
      (should (eq (codec--visible-target) b))
      (select-window window-a)
      (select-window window-notes)
      (should (eq (codec--visible-target) a))
      ;; Else the last target, if it is live.
      (delete-other-windows)
      (let ((codec--target b))
        (should (eq (codec--visible-target) b)))
      ;; Else the agent-shell buffer used last.
      (switch-to-buffer b)
      (switch-to-buffer a)
      (switch-to-buffer notes)
      (should (eq (codec--visible-target) a))
      (kill-buffer a)
      (kill-buffer b)
      (should-not (codec--visible-target)))))

(ert-deftest codec-test-visible-new-shell-after-kill ()
  (codec-test--with-visible
    (let ((old (codec-test--shell "*agent-shell old*")))
      (switch-to-buffer old)
      (codec-test--start)
      (should (eq codec--target old))
      ;; As when rat-kingdom restarts its king.
      (codec-test--fire old 'clean-up)
      (kill-buffer old)
      (let ((new (codec-test--shell "*agent-shell new*")))
        (switch-to-buffer new)
        (accept-process-output nil 0.05)
        (should (eq codec--target new))
        (should-not codec--muted)
        (codec--handle-utterance "hello")
        (should (equal (codec-test--sent-texts)
                       (list (codec-wrap-transcript "hello"))))
        (should (equal (codec-test--sent-buffers) (list new)))
        (should (eq (codec-state) 'listening))))))

(ert-deftest codec-test-visible-killed-target-without-event ()
  (codec-test--with-visible
    (let ((old (codec-test--shell "*agent-shell old*")))
      (switch-to-buffer old)
      (codec-test--start)
      (kill-buffer old)
      (let ((new (codec-test--shell "*agent-shell new*")))
        (switch-to-buffer new)
        (codec--handle-utterance "hello")
        (should (equal (codec-test--sent-buffers) (list new)))
        (should-not codec--muted)))))

(ert-deftest codec-test-visible-no-shell-mutes-until-one-is-shown ()
  (codec-test--with-visible
    (with-temp-buffer
      (codec-test--start))
    (should-not codec--target)
    (should (eq (codec-state) 'muted))
    (should codec--muted-for-target)
    (should (string-match-p "no agent-shell buffer; muted until there is one"
                            (car codec-test--messages)))
    (should-error (codec-unmute) :type 'user-error)
    (codec--handle-utterance "lost")
    (should-not codec-test--sent)
    (should (eq (codec-state) 'muted))
    (let ((shell (codec-test--shell "*agent-shell a*")))
      (switch-to-buffer shell)
      (codec--handle-utterance "hello")
      (should (equal (codec-test--sent-texts)
                     (list (codec-wrap-transcript "hello"))))
      (should (equal (codec-test--sent-buffers) (list shell)))
      (should-not codec--muted-for-target)
      (should (eq (codec-state) 'listening))
      (should (equal (car codec-test--commands) "unmute")))))

(ert-deftest codec-test-visible-new-shell-unmutes-at-once ()
  (codec-test--with-visible
    (let ((old (codec-test--shell "*agent-shell old*")))
      (switch-to-buffer old)
      (codec-test--start)
      (codec-test--fire old 'clean-up)
      (kill-buffer old)
      ;; No agent-shell buffer is left.
      (should (codec-test--wait-for (lambda () codec--muted-for-target)))
      (should (string-match-p "muted until there is one"
                              (car codec-test--messages)))
      ;; A new one unmutes codec, before any utterance.
      (let ((new (codec-test--shell "*agent-shell new*")))
        (should (codec-test--wait-for (lambda () (eq (codec-state) 'listening))))
        (should (eq codec--target new))
        (should (equal (car codec-test--commands) "unmute"))))))

(ert-deftest codec-test-visible-user-mute-stays ()
  (codec-test--with-visible
    (let ((shell (codec-test--shell "*agent-shell a*")))
      (switch-to-buffer shell)
      (codec-test--start)
      (codec-mute)
      (codec--handle-utterance "hello")
      (should-not codec-test--sent)
      (should (eq (codec-state) 'muted)))))

(ert-deftest codec-test-visible-reply-spoken-from-earlier-buffer ()
  (codec-test--with-visible
    (let* ((a (codec-test--shell "*agent-shell a*"))
           (b (codec-test--shell "*agent-shell b*"))
           (window-b (progn (switch-to-buffer a) (codec-test--show-below b))))
      (codec-test--start)
      (codec--handle-utterance "Question for a.")
      (select-window window-b)
      (codec--handle-utterance "Question for b.")
      (should (equal (codec-test--sent-buffers) (list a b)))
      (should (eq codec--target b))
      ;; Both turns are open, and codec gets the events of both buffers.
      (should (codec--voice-turn-in a))
      (should (eq (plist-get codec--voice-turn :buffer) b))
      (should (assq a codec--subscriptions))
      (should (assq b codec--subscriptions))
      (codec-test--fire-reply a '("<spoken>From a.</spoken> More."))
      (should (codec-test--wait-for (lambda () (null (codec--voice-turn-in a)))))
      (should (equal (codec-test--speech) "From a."))
      (should (codec-test--wait-for (lambda () (not (codec--speaking-p)))))
      ;; a is not the target and has no open turn now.
      (should-not (assq a codec--subscriptions))
      (codec-test--fire-reply b '("<spoken>From b.</spoken> More."))
      (should (codec-test--wait-for (lambda () (null codec--voice-turn))))
      (should (codec-test--wait-for (lambda () (not (codec--speaking-p)))))
      (should (equal (codec-test--tts-runs) '(("From a.") ("From b.")))))))

(ert-deftest codec-test-visible-new-prompt-replaces-turn-in-same-buffer ()
  (codec-test--with-visible
    (let ((a (codec-test--shell "*agent-shell a*")))
      (switch-to-buffer a)
      (codec-test--start)
      (codec--handle-utterance "first")
      (codec--handle-utterance "second")
      (should (equal (length (codec--voice-turns)) 1))
      (codec-test--fire-reply a '("<spoken>Done.</spoken>"))
      (should (codec-test--wait-for (lambda () (null (codec--voice-turns)))))
      (should (equal (codec-test--speech) "Done.")))))

(ert-deftest codec-test-visible-reply-in-killed-buffer-is-forgotten ()
  (codec-test--with-visible
    (let* ((a (codec-test--shell "*agent-shell a*"))
           (b (codec-test--shell "*agent-shell b*"))
           (window-b (progn (switch-to-buffer a) (codec-test--show-below b))))
      (codec-test--start)
      (codec--handle-utterance "Question for a.")
      (select-window window-b)
      (codec--handle-utterance "Question for b.")
      (codec-test--fire a 'clean-up)
      (kill-buffer a)
      (should (codec-test--wait-for (lambda () (null (codec--voice-turn-in a)))))
      (should (eq codec--target b))
      (should (codec--voice-turn-in b)))))

(ert-deftest codec-test-visible-hold-keeps-target ()
  (codec-test--with-visible
    (let* ((a (codec-test--shell "*agent-shell a*"))
           (b (codec-test--shell "*agent-shell b*"))
           (window-b (progn (switch-to-buffer a) (codec-test--show-below b))))
      (codec-test--start)
      (codec--handle-utterance "Fix the login bug, hold please.")
      (select-window window-b)
      (codec--handle-utterance "and add a test.")
      ;; The held prompt went to the buffer that holds it.
      (should (equal (codec-test--sent-texts)
                     (list (codec-wrap-transcript
                            "Fix the login bug\n\nand add a test."))))
      (should (equal (codec-test--sent-buffers) (list a)))
      ;; Then codec follows the visible buffer again.
      (codec--handle-utterance "next")
      (should (equal (codec-test--sent-buffers) (list a b))))))

(ert-deftest codec-test-visible-target-change-releases-hold-when-gone ()
  (codec-test--with-visible
    (let* ((a (codec-test--shell "*agent-shell a*"))
           (b (codec-test--shell "*agent-shell b*")))
      (switch-to-buffer a)
      (codec-test--show-below b)
      (codec-test--start)
      (codec--handle-utterance "Fix the login bug, hold please.")
      (should codec--held)
      (kill-buffer a)
      (codec--handle-utterance "hello")
      (should-not codec--held)
      (should (equal (codec-test--sent-buffers) (list b)))
      (should (equal (codec-test--sent-texts)
                     (list (codec-wrap-transcript "hello")))))))

(ert-deftest codec-test-visible-set-target-pins ()
  (codec-test--with-visible
    (let* ((a (codec-test--shell "*agent-shell a*"))
           (b (codec-test--shell "*agent-shell b*")))
      (switch-to-buffer a)
      (codec-test--start)
      (should (eq codec--target a))
      ;; Pinned: b gets the prompt although a is in the selected window.
      (codec-set-target b)
      (should codec--pinned)
      (codec--handle-utterance "one")
      ;; nil ends the pin.
      (codec-set-target nil)
      (should-not codec--pinned)
      (should (eq codec--target a))
      (codec--handle-utterance "two")
      ;; A pinned buffer that is killed ends the pin too.
      (codec-set-target b)
      (kill-buffer b)
      (codec--handle-utterance "three")
      (should-not codec--pinned)
      (should (equal (codec-test--sent-buffers) (list b a a)))
      (should-not codec--muted))))

(ert-deftest codec-test-fixed-set-target-nil-is-error ()
  (codec-test--with-env
    (let ((a (codec-test--shell "*agent-shell a*")))
      (codec-test--start a)
      (should-error (codec-set-target nil) :type 'user-error)
      (should (eq codec--target a)))))

(ert-deftest codec-test-fixed-ignores-windows ()
  (codec-test--with-env
    (save-window-excursion
      (delete-other-windows)
      (let* ((a (codec-test--shell "*agent-shell a*"))
             (b (codec-test--shell "*agent-shell b*")))
        (switch-to-buffer a)
        (codec-test--start b)
        (should (eq codec--target b))
        (codec--handle-utterance "hello")
        (should (equal (codec-test--sent-buffers) (list b)))))))

(provide 'codec-test)
;;; codec-test.el ends here

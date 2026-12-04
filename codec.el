;;; codec.el --- Hands-free voice input for agent-shell -*- lexical-binding: t; -*-

;; Copyright (C) 2026 Chaz Straney

;; Author: Chaz Straney <chaz.straney@gmail.com>
;; Maintainer: Chaz Straney <chaz.straney@gmail.com>
;; URL: https://github.com/chazu/codec.el
;; Version: 0.1.0
;; Package-Requires: ((emacs "29.1") (agent-shell "0.76.1"))
;; Keywords: convenience, multimedia
;; SPDX-License-Identifier: GPL-3.0-or-later

;; This file is not part of GNU Emacs.

;; This program is free software: you can redistribute it and/or modify
;; it under the terms of the GNU General Public License as published by
;; the Free Software Foundation, either version 3 of the License, or
;; (at your option) any later version.

;; This program is distributed in the hope that it will be useful,
;; but WITHOUT ANY WARRANTY; without even the implied warranty of
;; MERCHANTABILITY or FITNESS FOR A PARTICULAR PURPOSE.  See the
;; GNU General Public License for more details.

;; You should have received a copy of the GNU General Public License
;; along with this program.  If not, see <https://www.gnu.org/licenses/>.

;;; Commentary:

;; Talk to an agent-shell agent without touching the keyboard.
;;
;; `codec-mode' is a global minor mode.  While it is on, a local Python
;; listener (Silero VAD and faster-whisper, in the listener/ directory)
;; captures the microphone.  A pause of `codec-silence-ms' ends an
;; utterance; the listener transcribes it and codec sends the text to
;; the target agent-shell buffer as a new prompt.  Nothing leaves the
;; machine.
;;
;; Each voice prompt gets `codec-voice-preamble', which asks the agent
;; to begin its reply with a short summary between `codec-spoken-open'
;; and `codec-spoken-close'.  Typed prompts are left alone.  As soon as
;; the summary of a reply to a voice prompt has streamed in, codec
;; speaks it with `codec-tts-backend' (macOS say, or Piper) and mutes
;; the listener while it speaks.  Set `codec-spoken-position' to bottom
;; to ask for the summary at the end and hear it when the turn ends.
;;
;; Suggested binding, for a foot pedal that sends S-<f12>:
;;
;;   (keymap-global-set "S-<f12>" #'codec-pedal)
;;
;; The pedal stops the speech if codec speaks, and otherwise toggles
;; `codec-mode'.  With more pedals, bind `codec-cancel' to discard
;; what is not sent yet, and `codec-push-to-talk-start' and
;; `codec-push-to-talk-stop' to the press and release of a pedal that
;; sends a mouse button; see `codec-capture'.  Then set
;; `codec-pedal-action' to capture, so that the toggle pedal only
;; switches hands-free listening, and push-to-talk works at all
;; times.  codec can pause your
;; music while it speaks; see `codec-media-pause-function'.
;;
;; See README.md for setup, the microphone permission on macOS, and
;; the listener protocol.

;;; Code:

(require 'format-spec)
(require 'seq)
(require 'subr-x)

(declare-function agent-shell-insert "agent-shell")
(declare-function agent-shell-subscribe-to "agent-shell")
(declare-function agent-shell-unsubscribe "agent-shell")
(declare-function shell-maker-busy "shell-maker" ())
(declare-function nerd-icons-mdicon "nerd-icons")
(defvar agent-shell-prefer-viewport-interaction)

;;;; Customization

(defgroup codec nil
  "Hands-free voice input for agent-shell."
  :group 'convenience
  :prefix "codec-")

(defcustom codec-uv-program "uv"
  "The uv program that runs the listener."
  :type 'string)

(defcustom codec-listener-directory nil
  "The directory with codec_listener.py and its pyproject.toml.
nil means the listener/ directory next to the real file of codec.el.
uv keeps the listener's virtual environment in .venv inside it."
  :type '(choice (const :tag "Next to codec.el" nil) directory))

(defcustom codec-listener-command nil
  "The program and arguments that start the listener, or nil.
nil means run listener/codec_listener.py with `codec-uv-program'.
The arguments made from the options below are appended either way."
  :type '(choice (const :tag "Run with uv" nil) (repeat string)))

(defcustom codec-model "small.en"
  "The Whisper model the listener uses.
A faster-whisper model name such as \"base.en\", \"small.en\" or
\"medium.en\", or the path of a converted model.  Smaller models are
faster and less accurate.  The model is downloaded on first use; see
`codec-download-model'."
  :type 'string)

(defcustom codec-device 'auto
  "The device that runs the Whisper model.
auto means the Apple GPU (mps) on Apple Silicon, and CTranslate2's
own choice elsewhere.  If the model fails to load on mps, the
listener uses the CPU."
  :type '(choice (const :tag "Automatic" auto)
                 (const :tag "Apple GPU" mps)
                 (const :tag "CPU" cpu)
                 (string :tag "Other CTranslate2 device")))

(defcustom codec-compute-type 'auto
  "The CTranslate2 compute type of the Whisper model.
auto means int8_float16 on mps and int8 on the CPU."
  :type '(choice (const :tag "Automatic" auto)
                 (string :tag "Compute type")))

(defcustom codec-silence-ms 900
  "Milliseconds of silence that end an utterance."
  :type 'natnum)

(defcustom codec-drop-phrases nil
  "Transcripts the listener drops, as well as its built-in list.
The built-in list holds the phrases Whisper invents on silence, such
as \"you\" and \"Thank you.\".  Case and punctuation do not matter."
  :type '(repeat string))

(defcustom codec-filler-words nil
  "Filler words for the listener, as well as its built-in list.
The listener drops a transcript whose words are all filler words.
The built-in list holds hesitation sounds such as \"um\", \"uh\" and
\"hmm\".  A transcript with any other word, such as \"Um, run the
tests\", is sent.  Case and punctuation do not matter."
  :type '(repeat string))

(defcustom codec-listener-extra-args nil
  "More arguments for the listener, such as (\"--beam-size\" \"1\").
Run the listener with --help for the full list."
  :type '(repeat string))

(defcustom codec-capture 'continuous
  "When the listener captures the microphone.
`continuous' captures all the time while `codec-mode' is on.
`push-to-talk' captures only while you hold a pedal down, from
`codec-push-to-talk-start' to `codec-push-to-talk-stop'; `codec-mode'
on only means ready.  A change takes effect when `codec-mode' starts;
`codec-toggle-capture' switches hands-free listening while it is on."
  :type '(choice (const :tag "All the time" continuous)
                 (const :tag "While a pedal is held" push-to-talk)))

(defcustom codec-push-to-talk-max-hold 60
  "Seconds after which codec stops a push-to-talk capture, or nil.
Emacs can lose the release event of the pedal.  Then codec stops the
capture after this time, as `codec-push-to-talk-stop' does, and
resumes the music.  nil means no limit."
  :type '(choice (const :tag "No limit" nil) number))

(defcustom codec-pedal-action 'mode
  "What `codec-pedal' toggles when codec does not speak.
`mode' turns `codec-mode' on and off, which starts and stops the
listener.  `capture' switches only hands-free listening, see
`codec-toggle-capture': the listener stays loaded, so that
`codec-push-to-talk-start' captures at once also while hands-free
listening is off.  `capture' suits three pedals, `mode' one pedal."
  :type '(choice (const :tag "Toggle codec-mode" mode)
                 (const :tag "Toggle hands-free listening" capture)))

(defcustom codec-spoken-open "<spoken>"
  "The tag that opens the spoken summary in a reply to a voice prompt."
  :type 'string)

(defcustom codec-spoken-close "</spoken>"
  "The tag that closes the spoken summary in a reply to a voice prompt."
  :type 'string)

(defcustom codec-spoken-position 'top
  "Where the agent puts the spoken summary in its reply.
top asks for the summary first, and codec speaks it as soon as its
close tag arrives, while the agent writes the rest.  bottom asks for
it last, and codec speaks it when the turn completes."
  :type '(choice (const :tag "At the start of the reply" top)
                 (const :tag "At the end of the reply" bottom)))

(defconst codec-voice-preambles
  `((top
     . ,(concat "[voice] Start with %oone or two plain sentences: result, "
                "then next step%c, then answer in full. No code or "
                "markdown in %o. Transcript may have errors."))
    (bottom
     . ,(concat "[voice] Answer in full, then end with %oone or two plain "
                "sentences: result, then next step%c. No code or markdown "
                "in %o. Transcript may have errors.")))
  "The built-in voice preamble for each `codec-spoken-position'.
It goes with every voice prompt, so it is kept short.")

(defcustom codec-voice-preamble nil
  "Instructions added to each voice prompt, and to no typed prompt.
nil means the text in `codec-voice-preambles' for
`codec-spoken-position'.  In a string, %o stands for
`codec-spoken-open' and %c for `codec-spoken-close'; write %% for a
literal %.  An empty string adds nothing."
  :type '(choice (const :tag "Built-in text for `codec-spoken-position'" nil)
                 string))

(defcustom codec-preamble-position 'prepend
  "Where `codec-voice-preamble' goes relative to the transcript."
  :type '(choice (const :tag "Before the transcript" prepend)
                 (const :tag "After the transcript" append)))

(defcustom codec-cancel-phrases '("scratch that" "cancel")
  "Utterances that send nothing and discard queued utterances.
An utterance matches when it equals a phrase, ignoring case and
punctuation.  See also `codec-cancel-trailing-phrases'."
  :type '(repeat string))

(defcustom codec-cancel-trailing-phrases '("scratch that" "never mind")
  "Phrases that discard the utterance they end.
An utterance that ends with one of these phrases, as whole words and
ignoring case and punctuation, is not sent.  Queued utterances stay
queued.  Keep words such as \"cancel\" out of this list, because
\"how do I cancel\" is a real prompt."
  :type '(repeat string))

(defcustom codec-hold-phrases '("hold please")
  "Phrases that put what you said in the prompt without sending it.
An utterance that is one of these phrases, or ends with one as whole
words, ignoring case and punctuation, is held: codec puts it and the
queued utterances in the target's prompt, and sends nothing.  The
next utterance that does not end with a hold phrase is added, and
the whole prompt goes as one voice prompt.  A cancel phrase discards
the held text.  In the middle of an utterance, the phrase is text."
  :type '(repeat string))

(defcustom codec-send-trigger 'silence
  "What sends a voice prompt.
`silence' sends each utterance when you stop talking.  `phrase' holds
every utterance in the target's prompt, as `codec-hold-phrases' does,
and sends the prompt only when an utterance ends with a phrase in
`codec-send-phrases'.  With `silence', such a phrase at the end of an
utterance sends a held prompt at once.  Use
`codec-toggle-send-trigger' to change it."
  :type '(choice (const :tag "When you stop talking" silence)
                 (const :tag "When you say a send phrase" phrase)))

(defcustom codec-send-phrases '("send it")
  "Phrases that send the held prompt; see `codec-send-trigger'.
An utterance that is one of these phrases, or ends with one as whole
words, ignoring case and punctuation, sends the prompt without the
phrase.  With `codec-send-trigger' `silence', and no held prompt, the
phrase is text."
  :type '(repeat string))

(defcustom codec-mode-line-states
  '((off . "")
    (starting . " Codec:…")
    (listening . " Codec:on")
    (muted . " Codec:muted")
    (stopped . " Codec:ready")
    (held . " Codec:held")
    (speaking . " Codec:speaking")
    (error . " Codec:err"))
  "Mode line text for each state of `codec-mode'."
  :type '(alist :key-type symbol :value-type string))

(defcustom codec-indicator-icons
  '((off . "nf-md-microphone_off")
    (starting . "nf-md-timer_sand")
    (listening . "nf-md-microphone")
    (muted . "nf-md-microphone_variant_off")
    (stopped . "nf-md-microphone_outline")
    (held . "nf-md-microphone_plus")
    (speaking . "nf-md-volume_high")
    (error . "nf-md-alert"))
  "The nerd-icons Material Design icon for each state of `codec-mode'.
`codec-indicator-mode' shows them when nerd-icons is installed and
`codec-indicator-use-icons' is non-nil.  A state without an icon, or
with a name that nerd-icons does not know, gets its text in
`codec-indicator-text'."
  :type '(alist :key-type symbol :value-type string))

(defcustom codec-indicator-text
  '((off . "mic:off")
    (starting . "mic:...")
    (listening . "mic:ON")
    (muted . "mic:muted")
    (stopped . "mic:ready")
    (held . "mic:held")
    (speaking . "mic:speak")
    (error . "mic:ERR"))
  "The text of `codec-indicator-mode' for each state, without icons."
  :type '(alist :key-type symbol :value-type string))

(defcustom codec-indicator-use-icons t
  "Non-nil means `codec-indicator-mode' shows nerd-icons if it can.
nil means it always shows `codec-indicator-text'."
  :type 'boolean)

(defcustom codec-shutdown-timeout 2
  "Seconds to wait for the listener to quit before it is killed."
  :type 'number)

(defcustom codec-target-policy 'visible
  "How codec chooses the agent-shell buffer that gets voice prompts.
`visible' means the agent-shell buffer that you see.  codec chooses
it again each time it sends, in this order: the one in the selected
window; one in a window of the selected frame, the window selected
last first; one in a window of any frame; the last target, if it is
live; the agent-shell buffer used last.  While codec holds a prompt,
see `codec-hold-phrases', the target stays.  codec mutes itself only
when there is no agent-shell buffer, and unmutes when one exists.

`fixed' means the buffer chosen when `codec-mode' starts: the current
agent-shell buffer, or else the one selected last.  If that buffer is
killed, codec mutes itself until `codec-set-target'.

`codec-set-target' pins a buffer with either value."
  :type '(choice (const :tag "The agent-shell buffer you see" visible)
                 (const :tag "The buffer chosen at start" fixed)))

(defcustom codec-queue-retry-interval 1
  "Seconds between checks of a busy agent while utterances are queued.
codec also sends the queue when the agent's turn completes, but a
failed turn can end without that event."
  :type 'number)

(defcustom codec-after-send-functions nil
  "Functions called after a voice prompt is sent.
Each is called with the agent-shell buffer and the transcript, without
the preamble."
  :type 'hook)

(defconst codec-log-buffer "*codec-listener-log*"
  "The buffer that gets the listener's stderr and codec's own log.")

;;;; State

(defvar codec--process nil "The listener process.")
(defvar codec--stderr-process nil "The pipe that carries the listener's stderr.")
(defvar codec--ready nil "Non-nil once the listener said it is ready.")
(defvar codec--device nil
  "The device and compute type of the listener, such as \"mps, float16\".")
(defvar codec--muted nil "Non-nil while voice input is muted.")
(defvar codec--muted-for-target nil
  "Non-nil if codec muted itself because it had no live target.")
(defvar codec--error nil "The message of the error that stopped the listener.")
(defvar codec--last-error nil "The message of the listener's last error event.")
(defvar codec--target nil "The agent-shell buffer that gets voice prompts.")
(defvar codec--pinned nil
  "Non-nil if `codec-set-target' pinned the target.
Then codec does not follow the visible agent-shell buffer; see
`codec-target-policy'.")
(defvar codec--subscriptions nil
  "The agent-shell event subscriptions, as (BUFFER . TOKEN) pairs.")
(defvar codec--queue nil
  "Transcripts that wait for the target agent to finish its turn.")
(defvar codec--flush-timer nil
  "The timer that tries again to send the queue while the agent is busy.")
(defvar codec--held nil
  "Non-nil while codec holds a prompt; see `codec-hold-phrases'.")
(defvar codec--held-ranges nil
  "The text that codec put in the target's prompt while held, oldest first.
Each element is (START END TEXT): markers around the text, and the text
as codec inserted it.")
(defvar codec--capture nil
  "The value of `codec-capture' when the listener started.")
(defvar codec--capturing nil
  "Non-nil while codec has the listener capture the microphone.")
(defvar codec--hands-free nil
  "Non-nil while hands-free listening is on.
Then the listener captures also while the push-to-talk pedal is up.
`codec-capture' gives the value when `codec-mode' starts, and
`codec-toggle-capture' changes it.")
(defvar codec--hands-free-at-hold nil
  "The value of `codec--hands-free' when the push-to-talk pedal went down.
The listener goes back to this state on release.")
(defvar codec--push-to-talk nil
  "Non-nil while the push-to-talk pedal is held down.")
(defvar codec--push-to-talk-timer nil
  "The timer that stops a push-to-talk capture after a lost release.
See `codec-push-to-talk-max-hold'.")
(defvar codec--held-pending nil
  "Held transcripts that are not in the prompt yet, oldest first.
codec cannot insert text while the agent is busy.")

;;;; Mode

;;;###autoload
(define-minor-mode codec-mode
  "Toggle hands-free voice input for agent-shell.

When on, a local listener captures the microphone and each utterance
is sent to the target agent-shell buffer as a prompt, with
`codec-voice-preamble'.  The target is the agent-shell buffer that
you see; see `codec-target-policy'.  Pin another one with
`codec-set-target'.  While the agent is in a turn, utterances wait
and go out when the turn completes.  Say a phrase in
`codec-cancel-phrases' to discard them.  End an utterance with a
phrase in `codec-cancel-trailing-phrases' to discard only that
utterance.  End an utterance with a phrase in `codec-hold-phrases' to
put it in the prompt without sending; the next utterance sends it.
With `codec-send-trigger' set to `phrase', every utterance goes in the
prompt, and a phrase in `codec-send-phrases' at the end sends it.

When the agent replies to a voice prompt, codec speaks the summary
in the reply with `codec-tts-backend', and mutes the listener while
it speaks.  Typed prompts get no speech.

\\[codec-mute] and \\[codec-unmute] pause and resume listening.
\\[codec-stop-speaking] stops the speech at once, and \\[codec-pedal]
does that or toggles the mode.  \\[codec-cancel] discards what is not
sent yet.  With `codec-capture' set to `push-to-talk', codec captures
only from \\[codec-push-to-talk-start] to \\[codec-push-to-talk-stop].
\\[codec-toggle-capture] switches hands-free listening on and off;
see `codec-pedal-action'.

For a foot pedal that sends S-<f12>:

  (keymap-global-set \"S-<f12>\" #\\='codec-pedal)"
  :global t
  :lighter (:eval (codec--mode-line))
  (if codec-mode
      (codec--start)
    (codec--stop)))

(defun codec-state ()
  "Return the state of `codec-mode'.
One of the symbols off, starting, listening, muted, stopped, held,
speaking or error.  stopped means ready, but the listener does not
capture; see `codec-capture'."
  (cond ((not codec-mode) 'off)
        (codec--error 'error)
        ((not codec--ready) 'starting)
        ((codec--speaking-p) 'speaking)
        (codec--muted 'muted)
        ((not codec--capturing) 'stopped)
        (codec--held 'held)
        (t 'listening)))

(defun codec--mode-line ()
  "Return the mode line text for the state of `codec-mode'."
  (let ((state (codec-state)))
    (propertize (or (alist-get state codec-mode-line-states) "")
                'face (pcase state
                        ('error 'error)
                        ('listening 'success)
                        ('held 'warning)
                        (_ nil))
                'help-echo (cond (codec--error
                                  (format "codec: %s" codec--error))
                                 (codec--device
                                  (format "codec: %s on %s" state codec--device))
                                 (t (format "codec: %s" state))))))

;;;; Mode line indicator

(defconst codec--indicator-entry '(:eval (codec-indicator))
  "The entry that `codec-indicator-mode' puts in `global-mode-string'.")

(defvar codec-indicator-map
  (let ((map (make-sparse-keymap)))
    (keymap-set map "<mode-line> <mouse-1>" #'codec-mode)
    (keymap-set map "<header-line> <mouse-1>" #'codec-mode)
    map)
  "The keymap of the indicator of `codec-indicator-mode'.")

;;;###autoload
(define-minor-mode codec-indicator-mode
  "Show whether codec listens in the mode line, at all times.
The indicator goes in `global-mode-string', which the default mode
line and doom-modeline's misc-info segment show.  It shows the state
of `codec-mode', also when that mode is off: an icon from
`codec-indicator-icons' if nerd-icons is installed, else the text in
`codec-indicator-text'.  Click it to toggle `codec-mode'."
  :global t
  (if codec-indicator-mode
      (progn
        (when codec-indicator-use-icons
          (require 'nerd-icons nil t))
        (codec--indicator-add))
    (codec--indicator-remove))
  (force-mode-line-update t))

(defun codec--indicator-add ()
  "Add the indicator to `global-mode-string', unless it is there."
  (let ((entry codec--indicator-entry))
    (cond ((null global-mode-string)
           (setq global-mode-string (list "" entry)))
          ((and (consp global-mode-string)
                (not (symbolp (car global-mode-string)))
                (not (integerp (car global-mode-string))))
           (unless (member entry global-mode-string)
             (setq global-mode-string
                   (append global-mode-string (list entry)))))
          ;; A string, a symbol or a construct such as (:eval ...).
          (t (setq global-mode-string
                   (list "" global-mode-string entry))))))

(defun codec--indicator-remove ()
  "Remove the indicator from `global-mode-string'."
  (when (consp global-mode-string)
    (setq global-mode-string
          (remove codec--indicator-entry global-mode-string))))

(defun codec-indicator-listening-p (&optional state)
  "Return non-nil if the listener acts on speech in STATE.
STATE is a value of `codec-state', and defaults to the current one.
Only listening and held are on; in the other states codec ignores
what you say."
  (and (memq (or state (codec-state)) '(listening held)) t))

(defun codec--indicator-face (state)
  "Return the face of the indicator in STATE."
  (pcase state
    ('listening 'success)
    ('held 'warning)
    ('error 'error)
    (_ 'shadow)))

(defun codec--indicator-icon (state)
  "Return the nerd-icons icon for STATE, or nil if there is none."
  (when (and codec-indicator-use-icons
             (featurep 'nerd-icons)
             (fboundp 'nerd-icons-mdicon))
    (let* ((name (alist-get state codec-indicator-icons))
           (icon (and name (ignore-errors (nerd-icons-mdicon name)))))
      (and (stringp icon) (not (string-empty-p icon)) icon))))

(defun codec--indicator-help (state)
  "Return the help text of the indicator in STATE."
  (format "codec: %s\nTarget: %s\nmouse-1: turn codec %s"
          (pcase state
            ('listening (if codec--device
                            (format "listening on %s" codec--device)
                          "listening"))
            ('held "listening, the prompt is held")
            ('muted "muted, not listening")
            ('stopped "ready, not listening; hold the push-to-talk pedal")
            ('speaking "speaking, the listener is muted")
            ('starting "starting, not listening yet")
            ('error (format "error, not listening: %s" codec--error))
            (_ "off, not listening"))
          (if (buffer-live-p codec--target)
              (buffer-name codec--target)
            "none")
          (if codec-mode "off" "on")))

(defun codec-indicator ()
  "Return the indicator of `codec-indicator-mode' for the current state.
The face tells if codec listens: `success' when it listens, `warning'
when it holds a prompt, `error' after an error, and `shadow' when it
does not listen."
  (let* ((state (codec-state))
         (text (copy-sequence
                (or (codec--indicator-icon state)
                    (alist-get state codec-indicator-text)
                    (symbol-name state)))))
    ;; Append, so that the icon's font family stays.
    (add-face-text-property 0 (length text) (codec--indicator-face state)
                            t text)
    (concat " "
            (propertize text
                        'help-echo (codec--indicator-help state)
                        'mouse-face 'mode-line-highlight
                        'local-map codec-indicator-map))))

(defun codec--start ()
  "Start the listener and choose the target."
  (codec--stop)
  (setq codec--capture codec-capture
        codec--hands-free (not (eq codec-capture 'push-to-talk))
        codec--capturing codec--hands-free)
  (codec--set-target (if (codec--follow-visible-p)
                         (codec--visible-target)
                       (codec--pick-target)))
  (add-hook 'after-change-major-mode-hook #'codec--major-mode-changed)
  (condition-case err
      (setq codec--process (codec--make-process))
    (error
     (setq codec--error (error-message-string err))
     (message "codec: cannot start the listener: %s" codec--error)))
  (unless codec--target
    (codec--mute-for-target
     (concat "codec: no agent-shell buffer; " (codec--muted-until))))
  (force-mode-line-update t))

(defun codec--stop ()
  "Stop the listener and the speech, and forget the target and the queue."
  (codec--release-hold "codec-mode is off")
  (codec--reset-speech)
  (codec--push-to-talk-cancel-timer)
  (codec--media-release 'capturing)
  (codec--media-stop)
  (codec--drop-voice-turn)
  (codec--unsubscribe)
  (codec--stop-process)
  (codec--clear-queue)
  (remove-hook 'after-change-major-mode-hook #'codec--major-mode-changed)
  (setq codec--target nil
        codec--pinned nil
        codec--ready nil
        codec--device nil
        codec--muted nil
        codec--muted-for-target nil
        codec--capture nil
        codec--capturing nil
        codec--hands-free nil
        codec--hands-free-at-hold nil
        codec--push-to-talk nil
        codec--error nil
        codec--last-error nil)
  (force-mode-line-update t))

;;;; Commands

(defun codec-mute ()
  "Stop sending utterances until `codec-unmute'.
The listener discards audio while muted."
  (interactive)
  (unless codec-mode
    (user-error "`codec-mode' is off"))
  (codec--set-muted t)
  (setq codec--muted-for-target nil)
  (message "codec: muted"))

(defun codec-unmute ()
  "Resume sending utterances after `codec-mute'."
  (interactive)
  (unless codec-mode
    (user-error "`codec-mode' is off"))
  (codec--resolve-target)
  (unless (codec--target-live-p)
    (user-error (if (codec--follow-visible-p)
                    "There is no agent-shell buffer"
                  "No agent-shell target; use `codec-set-target'")))
  (codec--set-muted nil)
  (setq codec--muted-for-target nil)
  (message "codec: listening"))

(defun codec-set-target (buffer)
  "Send voice prompts to the agent-shell BUFFER, and pin it.
Then codec sends to BUFFER also when you see another agent-shell
buffer, until `codec-mode' stops.  With `codec-target-policy'
`visible', codec follows the visible agent-shell buffer again when
BUFFER is killed, or when BUFFER is nil.  Interactively, read the
buffer, with the current one as default if it is an agent-shell
buffer; with a prefix argument, BUFFER is nil.  If codec muted itself
because it had no target, unmute it.  The reply to a voice prompt
that is in progress in the old target is not spoken."
  (interactive (list (unless current-prefix-arg (codec--read-target))))
  (cond
   (buffer
    (unless (codec--agent-shell-buffer-p buffer)
      (user-error "%s is not an agent-shell buffer" buffer))
    (codec--drop-voice-turn)
    (setq codec--pinned t)
    (codec--set-target buffer)
    (when (and codec--muted codec--muted-for-target)
      (setq codec--muted-for-target nil)
      (codec--set-muted nil))
    (message "codec: sending to %s" (buffer-name buffer)))
   ((not (eq codec-target-policy 'visible))
    (user-error "`codec-target-policy' is not `visible'; give a buffer"))
   (t
    (setq codec--pinned nil)
    (codec--resolve-target)
    (message "codec: sending to the agent-shell buffer you see (now %s)"
             (if codec--target (buffer-name codec--target) "none")))))

(defun codec-cancel ()
  "Discard what codec did not send yet, as \"scratch that\" does.
Discard the held prompt, see `codec-hold-phrases', and the utterances
that wait for a busy agent.  A prompt that codec already sent stays.
Bind this to a pedal.  A repeat within `codec-pedal-repeat-guard'
does nothing."
  (interactive)
  (unless (codec--pedal-repeat-p 'codec-cancel)
    (if (or codec--held codec--held-pending codec--queue codec--flush-timer)
        (codec--discard)
      (message "codec: nothing to cancel"))))

(defun codec-push-to-talk-start (&optional _event)
  "Capture the microphone until `codec-push-to-talk-stop'.
Turn on `codec-mode' first if it is off, and stop the speech if codec
speaks.  A call while the pedal is held does nothing.  Bind this to
the down event of a pedal that sends a mouse button, since only a
mouse button tells Emacs when it is released; the mouse EVENT is
ignored.  See `codec-capture'.  With `codec-pedal-action' `capture',
a start that turns `codec-mode' on leaves hands-free listening off."
  (interactive)
  (unless codec--push-to-talk
    (unless codec-mode
      (let ((codec-capture (if (eq codec-pedal-action 'capture)
                               'push-to-talk
                             codec-capture)))
        (codec-mode 1)))
    (setq codec--push-to-talk t
          codec--hands-free-at-hold codec--hands-free
          codec--capturing t)
    (codec--push-to-talk-cancel-timer)
    (when (and (numberp codec-push-to-talk-max-hold)
               (> codec-push-to-talk-max-hold 0))
      (setq codec--push-to-talk-timer
            (run-at-time codec-push-to-talk-max-hold nil
                         #'codec--push-to-talk-timeout)))
    ;; Before the speech stops, so that the music stays paused.
    (codec--media-hold 'capturing)
    (when (codec--speaking-p)
      (codec-stop-speaking))
    (codec--send "hold")
    (force-mode-line-update t)))

(defun codec-push-to-talk-stop (&optional _event)
  "Stop the capture that `codec-push-to-talk-start' started.
The listener sends all you said while the pedal was held as one
utterance, and goes back to its capture state from before the hold.
If hands-free listening is on now, it captures again at once; see
`codec-toggle-capture'.  A call without a start does nothing.  Bind
this to the click and drag events of the mouse button that the pedal
sends; the mouse EVENT is ignored."
  (interactive)
  (codec--push-to-talk-cancel-timer)
  (when codec--push-to-talk
    (setq codec--push-to-talk nil)
    (codec--send "release")
    ;; The listener restored its state from before the hold.  Apply a
    ;; switch of hands-free listening during the hold now.
    (unless (eq codec--hands-free codec--hands-free-at-hold)
      (codec--send (if codec--hands-free "start" "stop")))
    (setq codec--capturing codec--hands-free)
    (force-mode-line-update t))
  ;; Always, so that a stop clears a hold fully.
  (codec--media-release 'capturing))

(defun codec--push-to-talk-cancel-timer ()
  "Cancel the timer of `codec-push-to-talk-max-hold', if any."
  (when codec--push-to-talk-timer
    (cancel-timer codec--push-to-talk-timer)
    (setq codec--push-to-talk-timer nil)))

(defun codec--push-to-talk-timeout ()
  "Stop a push-to-talk capture whose pedal release Emacs lost."
  (setq codec--push-to-talk-timer nil)
  (when codec--push-to-talk
    (codec--log "push-to-talk: no pedal release after %s seconds; \
stopped the capture" codec-push-to-talk-max-hold)
    (codec-push-to-talk-stop)))

(defun codec-toggle-send-trigger ()
  "Switch `codec-send-trigger' between `silence' and `phrase'."
  (interactive)
  (setq codec-send-trigger
        (if (eq codec-send-trigger 'phrase) 'silence 'phrase))
  (force-mode-line-update t)
  (message "%s" (if (eq codec-send-trigger 'phrase)
                    (format "codec: send mode is on; say \"%s\" to send"
                            (or (car codec-send-phrases) "send it"))
                  "codec: send when you stop talking")))

(defun codec-download-model ()
  "Install the listener's Python packages and download `codec-model'.
Runs in a compilation buffer.  Needs network access once; after that
the listener works offline."
  (interactive)
  (let ((default-directory (codec--listener-directory)))
    (compile (mapconcat #'shell-quote-argument
                        (append (codec--listener-base-command)
                                (codec--listener-arguments)
                                '("--download-only"))
                        " "))))

;;;; Target

(defun codec--agent-shell-buffer-p (buffer)
  "Return non-nil if BUFFER is a live agent-shell buffer."
  (and (buffer-live-p buffer)
       (provided-mode-derived-p (buffer-local-value 'major-mode buffer)
                                'agent-shell-mode)))

(defun codec--target-live-p ()
  "Return non-nil if the target is a live agent-shell buffer."
  (codec--agent-shell-buffer-p codec--target))

(defun codec--pick-target ()
  "Return the current agent-shell buffer, or the one selected last."
  (seq-find #'codec--agent-shell-buffer-p
            (cons (current-buffer) (buffer-list))))

(defun codec--follow-visible-p ()
  "Return non-nil if the target follows the visible agent-shell buffer."
  (and (eq codec-target-policy 'visible) (not codec--pinned)))

(defun codec--muted-until ()
  "Return the end of the message that tells why codec is muted."
  (if (codec--follow-visible-p)
      "muted until there is one"
    "muted until `codec-set-target'"))

(defun codec--window-shell (windows)
  "Return the agent-shell buffer in the window of WINDOWS selected last.
Only windows that show an agent-shell buffer count.  Return nil if
there is none."
  (let (best best-time)
    (dolist (window windows)
      (let ((buffer (window-buffer window))
            (time (or (window-use-time window) 0)))
        (when (and (codec--agent-shell-buffer-p buffer)
                   (or (null best) (> time best-time)))
          (setq best buffer
                best-time time))))
    best))

(defun codec--visible-target ()
  "Return the agent-shell buffer that `codec-target-policy' `visible' gives.
Return nil if there is no agent-shell buffer."
  (or (codec--window-shell (list (selected-window)))
      (codec--window-shell (window-list nil 'never))
      (codec--window-shell (window-list-1 nil 'never t))
      (and (codec--target-live-p) codec--target)
      (seq-find #'codec--agent-shell-buffer-p (buffer-list))))

(defvar codec--keep-target nil
  "Non-nil while `codec--resolve-target' must not change the target.")

(defun codec--resolve-target ()
  "Choose the target again, if it follows the visible agent-shell buffer.
With `codec-target-policy' `visible', a pinned target that is gone
is no longer pinned.  While codec holds a prompt, the live target
stays.  If codec muted itself for lack of a target and there is one
now, unmute.  If there is no agent-shell buffer, discard the queue
and mute.  Return the target."
  (when (and codec-mode codec--pinned (eq codec-target-policy 'visible)
             (not (codec--target-live-p)))
    (setq codec--pinned nil)
    (codec--log "the pinned target is gone; following the visible \
agent-shell buffer"))
  (when (and codec-mode (codec--follow-visible-p)
             (not (and (or codec--held codec--keep-target)
                       (codec--target-live-p))))
    (let ((buffer (codec--visible-target)))
      (unless (eq buffer codec--target)
        (codec--set-target buffer))
      (cond ((and buffer codec--muted-for-target)
             (setq codec--muted-for-target nil)
             (codec--set-muted nil)
             (message "codec: sending to %s" (buffer-name buffer)))
            ((and (null buffer) (not codec--muted))
             (when codec--queue
               (codec--log "discarded %d queued utterance(s)"
                           (length codec--queue)))
             (codec--clear-queue)
             (codec--mute-for-target
              (concat "codec: no agent-shell buffer; "
                      (codec--muted-until)))))))
  codec--target)

(defun codec--major-mode-changed ()
  "Unmute soon if a new agent-shell buffer ends a mute for lack of target."
  (when (and codec-mode codec--muted-for-target (codec--follow-visible-p)
             (derived-mode-p 'agent-shell-mode))
    (run-at-time 0 nil #'codec--resolve-target)))

(defun codec--read-target ()
  "Read an agent-shell buffer in the minibuffer."
  (let ((default (codec--pick-target)))
    (unless default
      (user-error "There is no agent-shell buffer"))
    (get-buffer
     (read-buffer "codec target: " default t
                  (lambda (candidate)
                    (codec--agent-shell-buffer-p
                     (get-buffer (if (consp candidate)
                                     (car candidate)
                                   candidate))))))))

(defun codec--set-target (buffer)
  "Make BUFFER the target and subscribe to its events.
BUFFER nil means no target.  A voice turn in the old target stays
open, so that codec speaks its reply."
  (unless (eq buffer codec--target)
    (codec--release-hold "the target changed")
    (codec--log "target: %s" (if buffer (buffer-name buffer) "none")))
  (setq codec--target buffer)
  (codec--sync-subscriptions)
  (force-mode-line-update t))

(defun codec--watched-p (buffer)
  "Return non-nil if codec needs the events of BUFFER.
That is the target, and each buffer with an open voice turn."
  (and buffer
       (or (eq buffer codec--target)
           (codec--voice-turn-in buffer))
       t))

(defun codec--sync-subscriptions ()
  "Subscribe to the buffers that `codec--watched-p' gives, and no others.
Forget the voice turns in dead buffers first."
  (dolist (turn (codec--voice-turns))
    (unless (buffer-live-p (plist-get turn :buffer))
      (codec--forget-voice-turn turn)))
  (let (kept)
    (pcase-dolist ((and subscription `(,buffer . ,token)) codec--subscriptions)
      (if (and (buffer-live-p buffer) (codec--watched-p buffer))
          (push subscription kept)
        (when (buffer-live-p buffer)
          (with-current-buffer buffer
            (ignore-errors (agent-shell-unsubscribe :subscription token))))))
    (setq codec--subscriptions (nreverse kept)))
  (dolist (buffer (delete-dups
                   (cons codec--target
                         (mapcar (lambda (turn) (plist-get turn :buffer))
                                 (codec--voice-turns)))))
    (when (and (buffer-live-p buffer)
               (not (assq buffer codec--subscriptions)))
      (codec--subscribe-buffer buffer))))

(defun codec--subscribe-buffer (buffer)
  "Subscribe to the agent-shell events of BUFFER that codec needs."
  ;; Not from inside agent-shell's own handling.
  (codec--subscribe buffer 'turn-complete
                    (lambda (event)
                      (run-at-time 0 nil #'codec--turn-complete buffer
                                   (alist-get :data event))))
  (codec--subscribe buffer 'prompt-ready
                    (lambda (_event)
                      (run-at-time 0 nil #'codec--flush)))
  (codec--subscribe buffer 'agent-message-chunk
                    (lambda (event)
                      (codec--add-chunk
                       buffer (alist-get :text-chunk
                                         (alist-get :data event)))))
  (codec--subscribe buffer 'clean-up
                    (lambda (_event)
                      (run-at-time 0 nil #'codec--buffer-cleaned-up buffer))))

(defun codec--subscribe (buffer event function)
  "Call FUNCTION on each EVENT in agent-shell BUFFER while codec needs it.
See `codec--watched-p'."
  (push (cons buffer
              (agent-shell-subscribe-to
               :shell-buffer buffer :event event
               :on-event (lambda (data)
                           (when (codec--watched-p buffer)
                             (funcall function data)))))
        codec--subscriptions))

(defun codec--buffer-cleaned-up (buffer)
  "Forget the voice turn in BUFFER if it is dead, and check the target."
  (unless (buffer-live-p buffer)
    (codec--drop-voice-turn buffer))
  (codec--check-target))

(defun codec--unsubscribe ()
  "Remove all of codec's agent-shell event subscriptions."
  (pcase-dolist (`(,buffer . ,token) codec--subscriptions)
    (when (buffer-live-p buffer)
      (with-current-buffer buffer
        (ignore-errors (agent-shell-unsubscribe :subscription token)))))
  (setq codec--subscriptions nil))

(defun codec--check-target ()
  "Choose another target, or mute and tell the user, if the target is gone.
With `codec-target-policy' `visible', a pinned target that is gone
is no longer pinned, and codec chooses the visible agent-shell buffer.
With `fixed', codec mutes until `codec-set-target'."
  (when (and codec-mode (not (codec--target-live-p)))
    (cond
     ((eq codec-target-policy 'visible)
      (codec--resolve-target))
     (codec--target
      (codec--set-target nil)
      (when codec--queue
        (codec--log "discarded %d queued utterance(s)" (length codec--queue)))
      (codec--clear-queue)
      (codec--mute-for-target
       (concat "codec: the target agent-shell is gone; "
               (codec--muted-until)))))))

(defun codec--mute-for-target (message)
  "Mute because there is no live target, and show MESSAGE."
  (codec--set-muted t)
  (setq codec--muted-for-target t)
  (message "%s" message))

;;;; Sending

(defun codec-wrap-transcript (transcript)
  "Return TRANSCRIPT with `codec-voice-preamble' added."
  (let ((preamble (string-trim
                   (format-spec (or codec-voice-preamble
                                    (alist-get codec-spoken-position
                                               codec-voice-preambles))
                                `((?o . ,codec-spoken-open)
                                  (?c . ,codec-spoken-close))))))
    (cond ((string-empty-p preamble) transcript)
          ((eq codec-preamble-position 'append)
           (concat transcript "\n\n" preamble))
          (t (concat preamble "\n\n" transcript)))))

(defun codec--normalize (text)
  "Return TEXT lowercased, without punctuation, single-spaced."
  (string-join (split-string
                (downcase (replace-regexp-in-string "[^[:alnum:]']+" " " text))
                nil t)
               " "))

(defun codec--cancel-phrase-p (text)
  "Return non-nil if TEXT is one of `codec-cancel-phrases'."
  (member (codec--normalize text)
          (mapcar #'codec--normalize codec-cancel-phrases)))

(defun codec--trailing-cancel-p (text)
  "Return non-nil if TEXT ends with one of `codec-cancel-trailing-phrases'.
The phrase must start at a word boundary."
  (let ((text (concat " " (codec--normalize text))))
    (seq-some (lambda (phrase)
                (let ((phrase (codec--normalize phrase)))
                  (and (not (string-empty-p phrase))
                       (string-suffix-p (concat " " phrase) text))))
              codec-cancel-trailing-phrases)))

(defun codec--busy-p (buffer)
  "Return non-nil if the agent in BUFFER is in a turn."
  (with-current-buffer buffer
    (and (fboundp 'shell-maker-busy)
         (ignore-errors (shell-maker-busy)))))

(defun codec--handle-utterance (text)
  "Send TEXT to the target, queue it, or discard it."
  (let ((text (string-trim (or text ""))))
    (unless (string-empty-p text)
      (codec--resolve-target))
    (cond
     ((string-empty-p text))
     (codec--muted
      (codec--log "dropped while muted: %s" text))
     ((codec--cancel-phrase-p text)
      (codec--discard))
     ((codec--trailing-cancel-p text)
      (codec--log "discarded: %s" text)
      (cond (codec--held (message "codec: discarded (still held)"))
            (codec--queue
             (message "codec: discarded (%d still queued)" (length codec--queue)))
            (t (message "codec: discarded"))))
     ((not (codec--target-live-p))
      (codec--log "dropped, no target: %s" text)
      (codec--check-target))
     ((and (codec--send-start text)
           (or codec--held (eq codec-send-trigger 'phrase)))
      (codec--send-held (codec--strip-send text)))
     ((codec--hold-start text)
      (codec--hold (codec--strip-hold text)))
     ((eq codec-send-trigger 'phrase)
      (codec--hold text))
     (codec--held
      (codec--send-held text))
     (t
      (setq codec--queue (append codec--queue (list text)))
      (codec--flush)
      (when codec--queue
        (message "codec: agent busy; queued %d utterance(s)"
                 (length codec--queue)))))))

(defun codec--discard ()
  "Discard the queued transcripts and the held prompt, and say so.
This is what a phrase in `codec-cancel-phrases' does."
  (codec--clear-queue)
  (if (and codec--held (not (codec--cancel-held)))
      (message "codec: discarded; your edited text stays in the prompt")
    (message "codec: discarded")))

(defun codec--clear-queue ()
  "Discard the queued transcripts and stop trying to send them."
  (setq codec--queue nil)
  (codec--cancel-flush-timer))

(defun codec--cancel-flush-timer ()
  "Stop trying again to send the queue."
  (when codec--flush-timer
    (cancel-timer codec--flush-timer)
    (setq codec--flush-timer nil)))

(defun codec--flush-retry ()
  "Try again to send the queue, or stop trying if `codec-mode' is off."
  (if codec-mode
      (codec--flush t)
    (codec--clear-queue)))

(defun codec--flush (&optional retry)
  "Send the queued transcripts to the target if it is not busy.
They go as one voice prompt.  While the target is busy, try again
every `codec-queue-retry-interval' seconds.  RETRY non-nil means this
is such a try, which does not log the deferral again.  Choose the
target again first; see `codec-target-policy'."
  (when codec--queue
    (codec--resolve-target))
  (cond
   ((null codec--queue) (codec--cancel-flush-timer))
   ((not (codec--target-live-p))
    (codec--cancel-flush-timer)
    (codec--check-target))
   ((codec--busy-p codec--target)
    (unless retry
      (codec--log "agent busy; deferred %d queued utterance(s)"
                  (length codec--queue)))
    (unless codec--flush-timer
      (setq codec--flush-timer
            (run-at-time codec-queue-retry-interval codec-queue-retry-interval
                         #'codec--flush-retry))))
   (t
    (codec--cancel-flush-timer)
    (let ((transcript (string-join codec--queue "\n\n"))
          (count (length codec--queue))
          (buffer codec--target))
      (setq codec--queue nil)
      (codec--log "sent %d utterance(s) to %s" count (buffer-name buffer))
      (with-current-buffer buffer
        (let ((agent-shell-prefer-viewport-interaction nil))
          (agent-shell-insert :text (codec-wrap-transcript transcript)
                              :submit t :no-focus t :shell-buffer buffer)))
      (codec--begin-voice-turn buffer)
      (run-hook-with-args 'codec-after-send-functions buffer transcript)))))

;;;; Hold

(defun codec--hold-start (text)
  "Return where a phrase in `codec-hold-phrases' that ends TEXT starts.
The phrase must start at a word boundary.  Return nil if there is
none."
  (codec--phrase-start text codec-hold-phrases))

(defun codec--strip-hold (text)
  "Return TEXT without the hold phrase at its end, or \"\" if nothing is left."
  (codec--strip-phrase text (codec--hold-start text)))

(defun codec--send-start (text)
  "Return where a phrase in `codec-send-phrases' that ends TEXT starts.
The phrase must start at a word boundary.  Return nil if there is
none."
  (codec--phrase-start text codec-send-phrases))

(defun codec--strip-send (text)
  "Return TEXT without the send phrase at its end, or \"\" if nothing is left."
  (codec--strip-phrase text (codec--send-start text)))

(defun codec--phrase-start (text phrases)
  "Return where a phrase in PHRASES that ends TEXT starts, or nil.
The phrase must start at a word boundary.  Case and punctuation do
not matter."
  (let ((case-fold-search t)
        (sep "[^[:alnum:]']+"))
    (seq-some
     (lambda (phrase)
       (let ((words (split-string (codec--normalize phrase) " " t)))
         (when (and words
                    (string-match
                     (concat "\\(?:\\`\\|[^[:alnum:]']\\)\\("
                             (mapconcat #'regexp-quote words sep)
                             "\\)[^[:alnum:]']*\\'")
                     text))
           (match-beginning 1))))
     phrases)))

(defun codec--strip-phrase (text start)
  "Return TEXT up to START, without the separators before it.
Return \"\" if nothing is left."
  (string-trim-right (substring text 0 start) "[[:space:],;:-]+"))

(defun codec--hold (text)
  "Hold TEXT in the target's prompt, and send nothing.
TEXT can be empty.  With `codec-send-trigger' `silence', the queued
transcripts are held too; with `phrase', they were sent with a send
phrase, so they stay queued."
  (let* ((phrase (eq codec-send-trigger 'phrase))
         (texts (append (and (not phrase) codec--queue)
                        (and (not (string-empty-p text)) (list text)))))
    (unless phrase
      (codec--clear-queue))
    (setq codec--held t
          codec--held-pending (append codec--held-pending texts))
    (codec--log "held: %s" text)
    (codec--held-sync)
    (message "%s" (if phrase
                      (format "codec: held — say \"%s\" to send"
                              (or (car codec-send-phrases) "send it"))
                    "codec: held — keep talking; I send when you stop"))
    (force-mode-line-update t)))

(defun codec--held-sync ()
  "Put the held transcripts that wait in the target's prompt, unsent.
Do nothing while the target is busy."
  (when (and codec--held codec--held-pending (codec--target-live-p)
             (not (codec--busy-p codec--target)))
    (let ((text (string-join codec--held-pending "\n\n"))
          (buffer codec--target))
      (condition-case err
          (let ((result (with-current-buffer buffer
                          (let ((agent-shell-prefer-viewport-interaction nil))
                            (agent-shell-insert :text text :submit nil
                                                :no-focus t
                                                :shell-buffer buffer)))))
            (setq codec--held-pending nil)
            (let ((start (and (listp result) (alist-get :start result)))
                  (end (and (listp result) (alist-get :end result))))
              (if (and (integer-or-marker-p start) (integer-or-marker-p end)
                       (eq (alist-get :buffer result) buffer))
                  (with-current-buffer buffer
                    (let ((start (copy-marker start t))
                          (end (copy-marker end)))
                      (setq codec--held-ranges
                            (append codec--held-ranges
                                    (list (list start end
                                                (buffer-substring-no-properties
                                                 start end)))))))
                (codec--log "cannot track the held text in %s"
                            (buffer-name buffer)))))
        (error
         (codec--log "cannot put the held text in the prompt: %s"
                     (error-message-string err)))))))

(defun codec--prompt-input-start (buffer)
  "Return where the prompt input of the agent-shell BUFFER starts.
That is the process mark, as for `comint-send-input'.  Without a
process, it is the start of the first held text, or the end of BUFFER."
  (with-current-buffer buffer
    (let ((process (get-buffer-process buffer)))
      (min (point-max)
           (cond (process (marker-position (process-mark process)))
                 ((seq-some (lambda (range)
                              (and (eq (marker-buffer (car range)) buffer)
                                   (marker-position (car range))))
                            codec--held-ranges))
                 (t (point-max)))))))

(defun codec--remove-held-ranges ()
  "Delete the held text that codec put in the prompt, and forget it.
Delete a range only if it is still in the prompt input and has the
text codec inserted, so typed text stays.  Return the transcripts
deleted, oldest first, and keep the ranges left in `codec--held-ranges'."
  (let (removed kept)
    (pcase-dolist ((and range `(,start ,end ,text)) codec--held-ranges)
      (let ((buffer (marker-buffer start)))
        (if (and (buffer-live-p buffer) (eq buffer (marker-buffer end))
                 (>= start (codec--prompt-input-start buffer))
                 (equal (with-current-buffer buffer
                          (buffer-substring-no-properties start end))
                        text))
            (progn
              (with-current-buffer buffer
                (let ((inhibit-read-only t))
                  (delete-region start end)))
              (set-marker start nil)
              (set-marker end nil)
              (push (string-trim text) removed))
          (push range kept))))
    (setq codec--held-ranges (nreverse kept))
    (nreverse removed)))

(defun codec--forget-held ()
  "Leave the held state, and forget the held text but leave it in place."
  (pcase-dolist (`(,start ,end . ,_) codec--held-ranges)
    (set-marker start nil)
    (set-marker end nil))
  (setq codec--held nil
        codec--held-ranges nil
        codec--held-pending nil)
  (force-mode-line-update t))

(defun codec--cancel-held ()
  "Discard the held text and leave the held state.
Return nil if some held text stays in the prompt because it was
edited."
  (codec--remove-held-ranges)
  (let ((left (length codec--held-ranges)))
    (when (> left 0)
      (codec--log "cancel: left %d edited held part(s) in the prompt" left))
    (codec--forget-held)
    (zerop left)))

(defun codec--release-hold (reason)
  "Leave the held state for REASON, and keep the held text in the prompt."
  (when codec--held
    (codec--log "%s: left the held text in the prompt, not sent" reason)
    (when codec--held-pending
      (codec--log "%s: dropped held text not yet in the prompt: %s" reason
                  (string-join codec--held-pending " / ")))
    (codec--forget-held)))

(defun codec--send-held (text)
  "Send the held prompt with TEXT added, as one voice prompt.
The prompt input goes as it is, with typed text.  While the target is
busy, the held text goes to the queue instead."
  (let* ((buffer codec--target)
         (busy (codec--busy-p buffer))
         (parts
          (if busy
              ;; The prompt cannot change now; take codec's own text.
              (append (codec--remove-held-ranges) codec--held-pending)
            (cons (with-current-buffer buffer
                    (let ((start (codec--prompt-input-start buffer))
                          (inhibit-read-only t))
                      (prog1 (string-trim (buffer-substring-no-properties
                                           start (point-max)))
                        (delete-region start (point-max)))))
                  codec--held-pending)))
         (transcript (string-join (seq-remove #'string-empty-p
                                              (append parts (list text)))
                                  "\n\n")))
    (when (and busy codec--held-ranges)
      (codec--log "left %d edited held part(s) in the prompt"
                  (length codec--held-ranges)))
    (codec--forget-held)
    (if (string-empty-p transcript)
        (message "codec: nothing to send")
      (setq codec--queue (append codec--queue (list transcript)))
      ;; The held prompt goes to the buffer that held it.
      (let ((codec--keep-target t))
        (codec--flush))
      (when codec--queue
        (message "codec: agent busy; queued %d utterance(s)"
                 (length codec--queue))))))

;;;; Spoken replies

(defface codec-spoken-face
  '((t :inherit shadow))
  "Face of the spoken summary in an agent-shell buffer.")

(defcustom codec-hide-spoken nil
  "Non-nil means make the spoken summary in the buffer invisible.
nil shows it with `codec-spoken-face'.  The buffer text does not
change either way."
  :type 'boolean)

(defcustom codec-spoken-max-chars 400
  "The longest summary codec speaks, in characters.
A longer summary is cut at a sentence end or a word.  nil means no
limit."
  :type '(choice (const :tag "No limit" nil) natnum))

(defcustom codec-no-summary-text "Reply ready."
  "What codec says when a reply to a voice prompt has no summary.
nil means say nothing."
  :type '(choice (const :tag "Nothing" nil) string))

(defvar codec--voice-turn nil
  "The reply to the last voice prompt, while the agent writes it.
A plist with :buffer, the agent-shell buffer; :chunks, the text
chunks so far, newest first; :start, a marker at the start of the
reply, or nil before the first chunk; :position, the value of
`codec-spoken-position' when the prompt was sent; and :spoken,
non-nil once codec started to speak the summary before the end of
the turn.")

(defvar codec--earlier-voice-turns nil
  "Open voice turns in buffers other than that of `codec--voice-turn'.
Each is a plist as `codec--voice-turn' is, at most one per buffer.")

(defun codec--voice-turns ()
  "Return all open voice turns, the last one first."
  (if codec--voice-turn
      (cons codec--voice-turn codec--earlier-voice-turns)
    codec--earlier-voice-turns))

(defun codec--voice-turn-in (buffer)
  "Return the open voice turn in BUFFER, or nil."
  (seq-find (lambda (turn) (eq (plist-get turn :buffer) buffer))
            (codec--voice-turns)))

(defun codec--begin-voice-turn (buffer)
  "Start to collect the reply in BUFFER to a voice prompt.
This replaces an open voice turn in BUFFER.  An open voice turn in
another buffer stays open."
  (when-let* ((turn (codec--voice-turn-in buffer)))
    (codec--forget-voice-turn turn))
  (when codec--voice-turn
    (push codec--voice-turn codec--earlier-voice-turns))
  ;; Every key is present, so that `plist-put' changes the turn in place.
  (setq codec--voice-turn (list :buffer buffer :chunks nil :start nil
                                :position codec-spoken-position
                                :spoken nil))
  (codec--sync-subscriptions))

(defun codec--forget-voice-turn (turn)
  "Forget the voice TURN, without a change to the subscriptions."
  (when-let* ((start (plist-get turn :start)))
    (set-marker start nil))
  (if (eq turn codec--voice-turn)
      (setq codec--voice-turn nil)
    (setq codec--earlier-voice-turns (delq turn codec--earlier-voice-turns))))

(defun codec--drop-voice-turn (&optional buffer)
  "Forget the open voice turn in BUFFER, or all of them if BUFFER is nil.
Stop the subscriptions that only that turn needed."
  (dolist (turn (codec--voice-turns))
    (when (or (null buffer) (eq buffer (plist-get turn :buffer)))
      (codec--forget-voice-turn turn)))
  (codec--sync-subscriptions))

(defun codec--add-chunk (buffer chunk)
  "Add the text CHUNK of the reply in BUFFER if it is a voice turn.
CHUNK is nil for a block that is not text."
  (let ((turn (codec--voice-turn-in buffer)))
    (when (and turn (stringp chunk))
      (unless (plist-get turn :start)
        (plist-put turn :start (with-current-buffer buffer
                                 (copy-marker (point-max)))))
      (plist-put turn :chunks (cons chunk (plist-get turn :chunks)))
      (codec--maybe-speak-early turn chunk))))

(defun codec--maybe-speak-early (turn chunk)
  "Speak the first summary of the voice TURN if CHUNK completed it.
Only when the summary goes at the top; see `codec-spoken-position'.
A summary with nothing speakable in it is left for the end of the
turn, which then says `codec-no-summary-text'."
  (let ((close codec-spoken-close))
    (when (and codec-mode
               (eq (plist-get turn :position) 'top)
               (not (plist-get turn :spoken))
               (not (string-empty-p close))
               ;; The close tag can only end in a chunk with its last char.
               (string-search (substring close -1) chunk))
      (when-let* ((spoken (codec-extract-spoken
                           (apply #'concat (reverse (plist-get turn :chunks)))
                           t))
                  (speech (codec--speakable spoken))
                  ((not (string-empty-p speech))))
        (plist-put turn :spoken t)
        (codec-speak speech)))))

(defun codec--turn-complete (buffer data)
  "Speak the reply in BUFFER if it was a voice turn, then send the queue.
DATA is the data of agent-shell's turn-complete event."
  ;; An error in the speech must not leave the queue behind.
  (unwind-protect
      (when codec-mode
        (codec--finish-voice-turn buffer data))
    (codec--flush)
    (codec--held-sync)))

(defun codec--finish-voice-turn (buffer data)
  "Speak the summary of the voice turn in BUFFER and mark it in BUFFER.
DATA is the data of the turn-complete event.  Speak nothing if the
turn was cancelled, or if codec already speaks the summary from the
top of the reply."
  (when-let* ((turn (codec--voice-turn-in buffer)))
    (let* ((first (eq (plist-get turn :position) 'top))
           (text (apply #'concat (reverse (plist-get turn :chunks))))
           (spoken (codec-extract-spoken text first))
           (speech (and spoken (codec--speakable spoken)))
           (start (plist-get turn :start)))
      (when (and spoken start (buffer-live-p buffer))
        (codec--mark-spoken buffer start first))
      (codec--drop-voice-turn buffer)
      (unless (or (plist-get turn :spoken)
                  (equal (alist-get :stop-reason data) "cancelled"))
        (cond ((and speech (not (string-empty-p speech)))
               (codec-speak speech))
              (codec-no-summary-text
               (codec-speak codec-no-summary-text)))))))

(defun codec--first-index (needle haystack &optional start)
  "Return where the first NEEDLE in HAYSTACK at or after START starts.
Return nil if there is none."
  (unless (string-empty-p needle)
    (string-search needle haystack (or start 0))))

(defun codec--last-index (needle haystack &optional end)
  "Return where the last NEEDLE in HAYSTACK starts, or nil.
With END, the match must end at or before END."
  (unless (string-empty-p needle)
    (let ((pos 0) last)
      (while (and (setq pos (string-search needle haystack pos))
                  (or (null end) (<= (+ pos (length needle)) end)))
        (setq last pos
              pos (1+ pos)))
      last)))

(defun codec-extract-spoken (text &optional first)
  "Return the text of the last spoken summary in TEXT, or nil.
With FIRST non-nil, return the first complete one instead.  The
summary is between `codec-spoken-open' and `codec-spoken-close'."
  (if first
      (when-let* ((open (codec--first-index codec-spoken-open text))
                  (from (+ open (length codec-spoken-open)))
                  (close (codec--first-index codec-spoken-close text from)))
        (substring text from close))
    (when-let* ((close (codec--last-index codec-spoken-close text))
                (open (codec--last-index codec-spoken-open text close)))
      (substring text (+ open (length codec-spoken-open)) close))))

(defun codec--speakable (text)
  "Return TEXT without markdown or code, at most `codec-spoken-max-chars' long."
  (let ((text text))
    (pcase-dolist (`(,regexp . ,replacement)
                   '(("```\\(?:.\\|\n\\)*?```" . " ")           ; code blocks
                     ("`\\([^`\n]*\\)`" . "\\1")                 ; inline code
                     ("!?\\[\\([^]\n]*\\)\\]([^)\n]*)" . "\\1") ; links
                     ("<[^<>\n]*>" . " ")                       ; tags
                     ("^[ \t]*\\(?:#+\\|>+\\|[-*+]\\|[0-9]+[.)]\\)[ \t]+" . "")
                     ("[*`~]+" . "")
                     ("_+" . " ")
                     ("[[:space:]]+" . " ")
                     ("\\`[ -]+\\| +\\'" . "")))
      (setq text (replace-regexp-in-string regexp replacement text t)))
    (codec--cap text codec-spoken-max-chars)))

(defun codec--cap (text max)
  "Return TEXT cut to at most MAX characters at a sentence end or a word.
MAX nil means no limit."
  (if (or (null max) (<= (length text) max))
      text
    (let ((cut (substring text 0 max))
          (start 0)
          sentence-end)
      (while (string-match "[.!?]\\(?: \\|\\'\\)" cut start)
        (setq sentence-end (1+ (match-beginning 0))
              start (match-end 0)))
      (string-trim-right
       (cond ((and sentence-end (> sentence-end (/ max 2)))
              (substring cut 0 sentence-end))
             ((string-match " [^ ]*\\'" cut)
              (substring cut 0 (match-beginning 0)))
             (t cut))))))

(defun codec--mark-spoken (buffer start &optional first)
  "Give the last spoken summary in BUFFER after START an overlay.
With FIRST non-nil, mark the first one instead.  The overlay has
`codec-spoken-face', and is invisible if `codec-hide-spoken' is
non-nil.  Return the overlay, or nil."
  (with-current-buffer buffer
    (save-excursion
      (when-let* ((bounds (codec--spoken-bounds start first)))
        (let ((overlay (make-overlay (car bounds) (cdr bounds))))
          (overlay-put overlay 'codec-spoken t)
          (overlay-put overlay 'face 'codec-spoken-face)
          (overlay-put overlay 'evaporate t)
          (when codec-hide-spoken
            (overlay-put overlay 'invisible t))
          overlay)))))

(defun codec--spoken-bounds (start first)
  "Return (OPEN . END) of the last spoken summary after START, or nil.
With FIRST non-nil, return the first complete one instead.  Move point."
  (let ((case-fold-search nil))
    (if first
        (progn
          (goto-char start)
          (when-let* ((open (and (search-forward codec-spoken-open nil t)
                                 (match-beginning 0)))
                      (end (search-forward codec-spoken-close nil t)))
            (cons open end)))
      (goto-char (point-max))
      (when-let* ((end (and (search-backward codec-spoken-close start t)
                            (match-end 0)))
                  (open (search-backward codec-spoken-open start t)))
        (cons open end)))))

;;;; Speech

(defcustom codec-tts-backend 'say
  "The program that speaks the summaries.
say is the macOS say command; see `codec-say-program'.  piper is
Piper, which writes a WAV file that `codec-audio-player' plays; see
`codec-piper-program'.  nil means speak nothing."
  :type '(choice (const :tag "macOS say" say)
                 (const :tag "Piper" piper)
                 (const :tag "Do not speak" nil)))

(defcustom codec-say-program "say"
  "The say program, /usr/bin/say on macOS."
  :type 'string)

(defcustom codec-say-voice nil
  "The voice for say, as for say -v, or nil for the system voice.
Run say -v ? for the list."
  :type '(choice (const :tag "System voice" nil) string))

(defcustom codec-say-rate nil
  "The speech rate for say in words per minute, or nil for the default."
  :type '(choice (const :tag "Default" nil) natnum))

(defcustom codec-piper-program "piper"
  "The Piper program.  It reads text on stdin and writes a WAV file."
  :type 'string)

(defcustom codec-piper-model nil
  "The Piper voice model, an .onnx file with its .onnx.json next to it."
  :type '(choice (const :tag "Not set" nil) file))

(defcustom codec-piper-extra-args nil
  "More arguments for Piper, such as (\"--length_scale\" \"0.9\")."
  :type '(repeat string))

(defcustom codec-audio-player '("afplay")
  "The program and arguments that play Piper's WAV file.
The file name is appended.  For example (\"aplay\" \"-q\") on Linux."
  :type '(repeat string))

(defvar codec--tts-process nil "The process that speaks now, or nil.")
(defvar codec--speech-muted nil
  "Non-nil while codec mutes the listener because it speaks.")

(defun codec--speaking-p ()
  "Return non-nil if codec speaks now."
  (and codec--tts-process t))

(defun codec-speak (text)
  "Speak TEXT with `codec-tts-backend', and stop any speech before it.
The listener is muted until the speech ends."
  (interactive "sSay: ")
  (codec--kill-speech)
  (let ((text (string-trim text)))
    (if (or (string-empty-p text) (null codec-tts-backend))
        (codec--speech-ended)
      (codec--run-tts
       (lambda ()
         (pcase codec-tts-backend
           ('say (codec--say text))
           ('piper (codec--piper text))
           (backend (error "Unknown `codec-tts-backend': %s" backend))))))))

(defun codec-stop-speaking ()
  "Stop the speech at once, and unmute the listener.
The listener stays muted if you muted it with `codec-mute'."
  (interactive)
  (let ((speaking (codec--speaking-p)))
    (codec--kill-speech)
    (codec--speech-ended)
    (when (called-interactively-p 'interactive)
      (message (if speaking "codec: stopped speaking" "codec: not speaking")))))

(defcustom codec-pedal-repeat-guard 300
  "Milliseconds in which `codec-pedal' and `codec-cancel' ignore a repeat.
A pedal that sends a keyboard key repeats the key while you hold it
down.  A call of one of these commands less than this time after its
previous call does nothing, and starts the time again.  nil means
act on each call."
  :type '(choice (const :tag "Act on each call" nil) natnum))

(defvar codec--pedal-times nil
  "When each pedal command was last called, as (COMMAND . FLOAT-TIME).")

(defun codec--pedal-repeat-p (command)
  "Return non-nil if COMMAND is a repeat, and note the time of this call.
A repeat is a call within `codec-pedal-repeat-guard' milliseconds of
the previous call of COMMAND."
  (let ((now (float-time))
        (last (alist-get command codec--pedal-times)))
    (setf (alist-get command codec--pedal-times) now)
    (and codec-pedal-repeat-guard last
         (< (* 1000 (- now last)) codec-pedal-repeat-guard))))

(defun codec-pedal ()
  "Stop the speech if codec speaks, else toggle `codec-mode'.
Bind this to a foot pedal: one press interrupts the agent's summary
and lets you speak at once.  With `codec-pedal-action' `capture', a
press toggles hands-free listening in place of `codec-mode'; see
`codec-toggle-capture'.  A repeat within `codec-pedal-repeat-guard'
does nothing."
  (interactive)
  (unless (codec--pedal-repeat-p 'codec-pedal)
    (cond ((codec--speaking-p) (codec-stop-speaking))
          ((eq codec-pedal-action 'capture) (codec-toggle-capture))
          (t (codec-mode 'toggle)))))

(defun codec-toggle-capture ()
  "Switch hands-free listening on or off.
If `codec-mode' is off, or its listener stopped, turn it on with
hands-free listening on.  Else stop or start the capture; the
listener stays loaded, so that `codec-push-to-talk-start' captures
at once.  While the push-to-talk pedal is held, only note the new
state, since a stop would end the hold; `codec-push-to-talk-stop'
applies it."
  (interactive)
  (if (not (and codec-mode (process-live-p codec--process)))
      (let ((codec-capture 'continuous))
        (codec-mode 1))
    (setq codec--hands-free (not codec--hands-free))
    (unless codec--push-to-talk
      (setq codec--capturing codec--hands-free)
      (codec--send (if codec--hands-free "start" "stop")))
    (force-mode-line-update t))
  ;; Keep the message of a start that failed or has no target.
  (unless (or codec--error codec--muted-for-target)
    (message "codec: hands-free listening %s"
             (if codec--hands-free "on" "off"))))

(defun codec--run-tts (start)
  "Make the speech process with START, a function, and make it current.
Mute the listener for it.  On error, log it and end the speech."
  (condition-case err
      (progn
        (setq codec--tts-process (funcall start))
        (codec--speech-started))
    (error
     (setq codec--tts-process nil)
     (codec--log "cannot speak: %s" (error-message-string err))
     (message "codec: cannot speak: %s" (error-message-string err))
     (codec--speech-ended))))

(defun codec--speech-started ()
  "Mute the listener because codec speaks, and pause the music."
  (codec--media-hold 'speaking)
  (unless codec--speech-muted
    (setq codec--speech-muted t)
    (when (and codec-mode (not codec--muted))
      (codec--send "mute")))
  (force-mode-line-update t))

(defun codec--speech-ended ()
  "Unmute the listener after speech, unless the user muted it.
Resume the music if codec paused it for nothing else."
  (when codec--speech-muted
    (setq codec--speech-muted nil)
    (when (and codec-mode (not codec--muted))
      (codec--send "unmute")))
  (codec--media-release 'speaking)
  (force-mode-line-update t))

(defun codec--kill-speech ()
  "Kill the speech process, if any, but leave the listener muted."
  (let ((process codec--tts-process))
    (setq codec--tts-process nil)
    (when process
      (delete-process process)
      (codec--delete-file (process-get process 'codec-wav)))))

(defun codec--reset-speech ()
  "Kill the speech process and forget the speech mute, without unmuting."
  (codec--kill-speech)
  (setq codec--speech-muted nil)
  (codec--media-release 'speaking))

(defun codec--delete-file (file)
  "Delete FILE if it is non-nil and exists."
  (when (and file (file-exists-p file))
    (ignore-errors (delete-file file))))

(defun codec--tts-make-process (command)
  "Start the speech COMMAND and return its process.
Its output goes to `codec-log-buffer'."
  (let ((default-directory temporary-file-directory))
    (codec--log "speaking: %s" (mapconcat #'shell-quote-argument command " "))
    (make-process :name "codec-tts"
                  :command command
                  :buffer (get-buffer-create codec-log-buffer)
                  :connection-type 'pipe
                  :coding 'utf-8
                  :noquery t
                  :sentinel #'codec--tts-sentinel)))

(defun codec--say (text)
  "Start say for TEXT and return its process."
  (codec--tts-make-process
   (append (list codec-say-program)
           (and codec-say-voice (list "-v" codec-say-voice))
           (and codec-say-rate (list "-r" (number-to-string codec-say-rate)))
           (list text))))

(defun codec--piper (text)
  "Start Piper for TEXT and return its process.
When Piper is done, the sentinel plays its WAV file."
  (unless codec-piper-model
    (error "Set `codec-piper-model' to a Piper voice"))
  (let* ((wav (make-temp-file "codec-" nil ".wav"))
         (process (condition-case err
                      (codec--tts-make-process
                       (append (list codec-piper-program
                                     "--model" (expand-file-name codec-piper-model)
                                     "--output_file" wav)
                               codec-piper-extra-args))
                    (error (codec--delete-file wav)
                           (signal (car err) (cdr err))))))
    (process-put process 'codec-wav wav)
    (process-put process 'codec-then-play t)
    (process-send-string process (concat text "\n"))
    (process-send-eof process)
    process))

(defun codec--play (wav)
  "Start `codec-audio-player' for the file WAV and return its process."
  (let ((process (codec--tts-make-process
                  (append codec-audio-player (list wav)))))
    (process-put process 'codec-wav wav)
    process))

(defun codec--tts-sentinel (process _event)
  "Go on when the speech PROCESS exits.
After Piper, play its file; after the last step, unmute the listener."
  (unless (process-live-p process)
    (let ((current (eq process codec--tts-process))
          (ok (and (eq (process-status process) 'exit)
                   (zerop (process-exit-status process))))
          (wav (process-get process 'codec-wav)))
      (when (and current (not ok))
        (codec--log "%s failed: %s" (car (process-command process))
                    (process-exit-status process)))
      (if (and current ok (process-get process 'codec-then-play))
          (codec--run-tts
           (lambda ()
             (condition-case err
                 (codec--play wav)
               (error (codec--delete-file wav)
                      (signal (car err) (cdr err))))))
        (codec--delete-file wav)
        (when current
          (setq codec--tts-process nil)
          (codec--speech-ended))))))

;;;; Music

(defcustom codec-media-pause-function nil
  "A function that pauses the music, or nil.
It takes no arguments, and returns non-nil only if music played and
it paused it; then codec calls `codec-media-resume-function' later.
codec calls it when a reason in `codec-media-pause-for' starts.  For
Spotify on macOS, use `codec-media-spotify-pause'."
  :type '(choice (const :tag "None" nil) function))

(defcustom codec-media-resume-function nil
  "A function that resumes the music, or nil.
It takes no arguments.  codec calls it `codec-media-resume-delay'
seconds after the last reason in `codec-media-pause-for' ends, and
only if
`codec-media-pause-function' paused the music.  For Spotify on macOS,
use `codec-media-spotify-resume'."
  :type '(choice (const :tag "None" nil) function))

(defcustom codec-media-pause-for '(speaking capturing)
  "When codec pauses the music; see `codec-media-pause-function'.
A list of reasons: `speaking' while codec speaks a summary, and
`capturing' while the push-to-talk pedal is held."
  :type '(set (const :tag "While codec speaks" speaking)
              (const :tag "While the push-to-talk pedal is held" capturing)))

(defcustom codec-media-resume-delay 0.4
  "Seconds to wait before codec resumes the music, or nil.
When the last reason in `codec-media-pause-for' ends, codec waits
this long before it calls `codec-media-resume-function'.  If a
reason starts again in this time, the music stays paused, and codec
does not call the pause function again.  This prevents a pause soon
after a resume, which some players, such as Spotify, do not see
correctly.  nil or 0 resumes at once."
  :type '(choice (const :tag "At once" nil) number))

(defcustom codec-media-spotify-program "osascript"
  "The osascript program that `codec-media-spotify-pause' runs."
  :type 'string)

(defvar codec--media-reasons nil
  "The reasons in `codec-media-pause-for' that are active now.")
(defvar codec--media-paused nil
  "Non-nil if codec paused the music and must resume it.")
(defvar codec--media-error-shown nil
  "Non-nil once codec showed an error of the music functions.")
(defvar codec--media-resume-timer nil
  "The timer that resumes the music after `codec-media-resume-delay'.")
(defvar codec--media-resumed-at nil
  "The `float-time' when codec last resumed the music, or nil.")
(defvar codec--media-settle-time 1.0
  "Seconds after a resume in which a player can report a stale state.")

(defun codec--media-call (function action)
  "Call FUNCTION to ACTION the music, and return its value.
If it signals an error, log it, show it once, and return nil."
  (condition-case err
      (funcall function)
    (error
     (let ((text (error-message-string err)))
       (codec--log "cannot %s the music: %s" action text)
       (unless codec--media-error-shown
         (setq codec--media-error-shown t)
         (message "codec: cannot %s the music: %s" action text)))
     nil)))

(defun codec--media-cancel-resume ()
  "Cancel the pending resume of the music, if any.
Return non-nil if a resume was pending."
  (when codec--media-resume-timer
    (cancel-timer codec--media-resume-timer)
    (setq codec--media-resume-timer nil)
    t))

(defun codec--media-hold (reason)
  "Note that REASON starts, and pause the music if it is the first.
If a resume is pending, cancel it; the music stays paused.  Do
nothing if REASON is not in `codec-media-pause-for'."
  (when (and (memq reason codec-media-pause-for)
             (not (memq reason codec--media-reasons)))
    (let ((first (null codec--media-reasons)))
      (push reason codec--media-reasons)
      (when (and first
                 (not (codec--media-cancel-resume))
                 codec-media-pause-function)
        (setq codec--media-paused
              (and (codec--media-call codec-media-pause-function "pause")
                   t))
        (when codec--media-paused
          (add-hook 'kill-emacs-hook #'codec--media-stop))))))

(defun codec--media-release (reason)
  "Note that REASON ends, and resume the music if no reason is left.
Resume only music that codec paused, after `codec-media-resume-delay'."
  (when (memq reason codec--media-reasons)
    (setq codec--media-reasons (delq reason codec--media-reasons))
    (when (and (null codec--media-reasons) codec--media-paused)
      (codec--media-cancel-resume)
      (if (and (numberp codec-media-resume-delay)
               (> codec-media-resume-delay 0))
          (setq codec--media-resume-timer
                (run-at-time codec-media-resume-delay nil
                             #'codec--media-resume-timeout))
        (codec--media-resume)))))

(defun codec--media-resume-timeout ()
  "Resume the music when `codec-media-resume-delay' is over.
Do nothing if a reason in `codec-media-pause-for' is active."
  (setq codec--media-resume-timer nil)
  (unless codec--media-reasons
    (codec--media-resume)))

(defun codec--media-resume ()
  "Resume the music now if codec paused it, and cancel a pending resume."
  (codec--media-cancel-resume)
  (when codec--media-paused
    (setq codec--media-paused nil)
    (remove-hook 'kill-emacs-hook #'codec--media-stop)
    (when codec-media-resume-function
      (setq codec--media-resumed-at (float-time))
      (codec--media-call codec-media-resume-function "resume"))))

(defun codec--media-stop ()
  "Forget all reasons, and resume the music now if codec paused it.
For `codec-mode' off and Emacs exit."
  (setq codec--media-reasons nil)
  (codec--media-resume))

(defun codec--media-resumed-recently-p ()
  "Return non-nil if codec resumed the music a short time ago.
Then a player can still report the state from before the resume; see
`codec--media-settle-time'."
  (and codec--media-resumed-at
       (< (- (float-time) codec--media-resumed-at)
          codec--media-settle-time)))

(defun codec--osascript (&rest lines)
  "Run the AppleScript LINES with `codec-media-spotify-program'.
Return its output, trimmed.  Signal an error if it fails."
  (with-temp-buffer
    (let ((status (apply #'call-process codec-media-spotify-program nil t nil
                         (mapcan (lambda (line) (list "-e" line))
                                 (copy-sequence lines))))
          (output (string-trim (buffer-string))))
      (unless (eql status 0)
        (error "%s failed: %s %s" codec-media-spotify-program status output))
      output)))

(defvar codec--media-spotify-check-delay 0.5
  "Seconds after a play until `codec-media-spotify-resume' checks it.")
(defvar codec--media-spotify-check-timer nil
  "The timer that checks that Spotify plays after a resume.")

(defun codec-media-spotify-pause ()
  "Pause Spotify on macOS, and return non-nil if it was playing.
Do not start Spotify if it is not running.  For
`codec-media-pause-function'.  macOS asks once if Emacs may control
Spotify.  Spotify reports its new state some time after a play, so
if codec resumed the music a short time ago, pause without a check
and return non-nil."
  (if (codec--media-resumed-recently-p)
      (progn
        (codec--osascript
         "tell application \"Spotify\" to if it is running then pause")
        t)
    (equal (codec--osascript
            "tell application \"Spotify\""
            "if it is running then"
            "if player state is playing then"
            "pause"
            "return \"paused\""
            "end if"
            "end if"
            "end tell"
            "return \"\"")
           "paused")))

(defun codec-media-spotify-resume ()
  "Play Spotify on macOS if it is running.
For `codec-media-resume-function'.  Spotify can miss a play that
comes soon after a pause, so check the state a short time later, and
play again if it does not play."
  (when codec--media-spotify-check-timer
    (cancel-timer codec--media-spotify-check-timer)
    (setq codec--media-spotify-check-timer nil))
  (codec--osascript
   "tell application \"Spotify\" to if it is running then play")
  (setq codec--media-spotify-check-timer
        (run-at-time codec--media-spotify-check-delay nil
                     #'codec--media-spotify-check))
  nil)

(defun codec--media-spotify-check ()
  "Play Spotify again if it does not play after a resume.
Do nothing if codec paused the music again in the meantime."
  (setq codec--media-spotify-check-timer nil)
  (unless (or codec--media-reasons codec--media-paused)
    (codec--media-call
     (lambda ()
       (let ((state (codec--osascript
                     "tell application \"Spotify\""
                     "if it is running then"
                     "if player state is playing then"
                     "return \"playing\""
                     "end if"
                     "return \"paused\""
                     "end if"
                     "end tell"
                     "return \"\"")))
         (unless (member state '("" "playing"))
           (codec--log "Spotify does not play after a resume; play again")
           (setq codec--media-resumed-at (float-time))
           (codec--osascript
            "tell application \"Spotify\" to if it is running then play"))))
     "resume")))

;;;; Listener process

(defun codec--listener-directory ()
  "Return the listener directory."
  (file-name-as-directory
   (expand-file-name
    (or codec-listener-directory
        (let ((library (or (locate-library "codec.el" t)
                           load-file-name
                           buffer-file-name)))
          ;; Through straight's symlink to the repository, where
          ;; listener/ lives.
          (expand-file-name "listener" (file-name-directory
                                        (file-truename library))))))))

(defun codec--listener-base-command ()
  "Return the command that runs the listener, without options."
  (or codec-listener-command
      (let ((dir (codec--listener-directory)))
        (unless (executable-find codec-uv-program)
          (error "Cannot find %s; install uv or set `codec-uv-program'"
                 codec-uv-program))
        (list codec-uv-program "run" "--project" dir "--frozen" "--quiet"
              "python" (expand-file-name "codec_listener.py" dir)))))

(defun codec--listener-arguments ()
  "Return the listener options made from the customization options."
  (append (list "--model" codec-model
                "--device" (format "%s" codec-device)
                "--compute-type" (format "%s" codec-compute-type)
                "--silence-ms" (number-to-string codec-silence-ms))
          (mapcan (lambda (phrase) (list "--drop-phrase" phrase))
                  (copy-sequence codec-drop-phrases))
          (mapcan (lambda (word) (list "--filler-word" word))
                  (copy-sequence codec-filler-words))
          (and (eq codec-capture 'push-to-talk) (list "--no-autostart"))
          codec-listener-extra-args))

(defun codec--make-process ()
  "Start the listener and return its process."
  (let* ((dir (codec--listener-directory))
         ;; A local directory, also when the current buffer is remote.
         (default-directory (if (file-directory-p dir)
                                dir
                              (expand-file-name "~/")))
         (process-environment (cons "PYTHONUNBUFFERED=1" process-environment))
         (command (append (codec--listener-base-command)
                          (codec--listener-arguments)))
         (stderr (make-pipe-process :name "codec-listener-stderr"
                                    :buffer (get-buffer-create codec-log-buffer)
                                    :noquery t
                                    :sentinel #'ignore)))
    (setq codec--stderr-process stderr)
    (codec--log "starting: %s" (mapconcat #'shell-quote-argument command " "))
    (make-process :name "codec-listener"
                  :command command
                  :connection-type 'pipe
                  :coding 'utf-8
                  :noquery t
                  :stderr stderr
                  :filter #'codec--filter
                  :sentinel #'codec--sentinel)))

(defun codec--stop-process ()
  "Ask the listener to quit, and kill it if it does not."
  (let ((process codec--process)
        (stderr codec--stderr-process))
    ;; Clear first, so that the sentinel takes the exit as expected.
    (setq codec--process nil
          codec--stderr-process nil)
    (when (process-live-p process)
      (ignore-errors (process-send-string process "quit\n"))
      (let ((deadline (+ (float-time) codec-shutdown-timeout)))
        (while (and (process-live-p process) (< (float-time) deadline))
          (accept-process-output process 0.05)))
      (when (process-live-p process)
        (codec--log "listener did not quit; killing it")
        (delete-process process)))
    (when (process-live-p stderr)
      (accept-process-output stderr 0)
      (delete-process stderr))))

(defun codec--send (command)
  "Send COMMAND to the listener if it is running."
  (when (process-live-p codec--process)
    (process-send-string codec--process (concat command "\n"))))

(defun codec--set-muted (flag)
  "Mute the listener if FLAG is non-nil, else unmute it.
The listener stays muted while codec speaks."
  (when flag
    (codec--release-hold "muted"))
  (setq codec--muted flag)
  (codec--send (if (or flag codec--speech-muted) "mute" "unmute"))
  (force-mode-line-update t))

(defun codec--filter (process output)
  "Handle each whole line of OUTPUT from the listener PROCESS."
  (let ((pending (concat (process-get process 'codec-pending) output))
        (start 0))
    (while (string-match "\n" pending start)
      (let ((line (substring pending start (match-beginning 0))))
        (setq start (match-end 0))
        (when (eq process codec--process)
          (codec--handle-line line))))
    (process-put process 'codec-pending (substring pending start))))

(defun codec--handle-line (line)
  "Handle one protocol LINE from the listener."
  (let ((event (and (not (string-blank-p line))
                    (ignore-errors
                      (json-parse-string line :object-type 'plist
                                         :null-object nil
                                         :false-object nil)))))
    (if (and (plistp event) (plist-get event :type))
        (codec--handle-event event)
      (unless (string-blank-p line)
        (codec--log "not a protocol line: %s" line)))))

(defun codec--handle-event (event)
  "Act on the listener EVENT, a plist."
  (pcase (plist-get event :type)
    ("ready" (codec--handle-ready event))
    ("utterance" (codec--handle-utterance (plist-get event :text)))
    ("error"
     (let ((text (or (plist-get event :message) "unknown error")))
       (setq codec--last-error text)
       (codec--log "error: %s" text)
       (message "codec: %s" text)))
    ((or "listening" "muted" "stopped"))
    (type (codec--log "unknown event: %s" type)))
  (force-mode-line-update t))

(defun codec--handle-ready (event)
  "Note that the listener is ready, and on which device, from EVENT.
The device and compute type are absent from older listeners."
  (setq codec--ready t
        codec--device (let ((device (plist-get event :device))
                            (type (plist-get event :compute_type)))
                        (and (stringp device)
                             (if (stringp type)
                                 (format "%s, %s" device type)
                               device))))
  (codec--log "ready on %s" (or codec--device "an unknown device"))
  ;; Keep the hint that `codec--mute-for-target' showed.
  (unless codec--muted-for-target
    (message "codec: ready%s"
             (if codec--device (format " on %s" codec--device) ""))))

(defun codec--sentinel (process event)
  "Report an unexpected exit of the listener PROCESS with EVENT."
  (when (and (eq process codec--process)
             (not (process-live-p process)))
    (setq codec--process nil
          codec--error (or codec--last-error (string-trim event)))
    ;; No capture without a listener: forget a held pedal.
    (codec--push-to-talk-cancel-timer)
    (setq codec--push-to-talk nil
          codec--capturing codec--hands-free)
    (codec--media-release 'capturing)
    (message "codec: the listener stopped: %s (see %s)"
             codec--error codec-log-buffer)
    (force-mode-line-update t)))

(defun codec--log (format-string &rest args)
  "Add a line made from FORMAT-STRING and ARGS to `codec-log-buffer'."
  (with-current-buffer (get-buffer-create codec-log-buffer)
    (save-excursion
      (goto-char (point-max))
      (insert (format-time-string "%T codec: ")
              (apply #'format format-string args)
              "\n"))))

(provide 'codec)
;;; codec.el ends here

# codec.el

Hands-free voice input for [agent-shell](https://github.com/xenodium/agent-shell).
Turn on `codec-mode`, speak, pause. The pause sends what you said to the
agent. When the agent replies, codec speaks a short summary of the
reply. Everything runs on your machine.

[![License: GPL v3+](https://img.shields.io/badge/License-GPL%20v3%2B-blue.svg)](LICENSE)

Status: input and output work. You speak, the agent gets a prompt,
and you hear a summary of the reply. Push-to-talk works with a pedal
that you hold down; see [Three pedals](#three-pedals).

## How it works

```
mic ─► listener (Python) ─► JSON lines ─► codec-mode (Emacs) ─► agent-shell
        Silero VAD                         adds the voice preamble,
        faster-whisper                     queues while the agent works
                                                  │
speaker ◄─ say or Piper ◄─ <spoken> summary ◄─────┘
```

1. `codec-mode` starts `listener/codec_listener.py` as a subprocess.
2. The listener reads the microphone. Silero VAD finds speech. After
   900 ms of silence (`codec-silence-ms`) the utterance ends.
3. faster-whisper transcribes the utterance. The listener drops empty
   transcripts, the phrases Whisper invents on silence ("you",
   "Thank you."), and transcripts made only of filler words ("Um...",
   "Uh, hmm."). It sends a transcript with any other word, such as
   "Um, run the tests", as is. Case and punctuation do not matter.
   The filler words are um, uh, umm, uhh, hmm, hm, mm, mhm, erm, er,
   ah, eh and oh. Yes/no words such as "yeah" are not filler words,
   because they can be real answers. Add more with `codec-drop-phrases`
   and `codec-filler-words`. To disable the built-in lists, add
   `--no-default-drop-phrases` to `codec-listener-extra-args`.
4. codec adds `codec-voice-preamble` to the transcript and submits it
   in the target agent-shell buffer. If the agent is in a turn, codec
   queues the utterance and sends it when the turn completes. If the
   turn ends with no completion event, such as after an error, codec
   finds the idle agent within `codec-queue-retry-interval` seconds.
5. The preamble asks the agent to begin its reply with a summary
   between `<spoken>` and `</spoken>`. When the summary has streamed
   in, codec speaks it and mutes the listener while it speaks. The
   agent writes the rest of the reply at the same time. See [Spoken
   replies](#spoken-replies).

## Requirements

- Emacs 29.1 or later, with agent-shell.
- [uv](https://docs.astral.sh/uv/). uv installs Python and the
  listener's packages. The listener works with Python 3.12 or later and
  is pinned to 3.14 in `listener/.python-version`.
- A microphone. Tested on macOS on Apple Silicon. The sounddevice wheel
  includes PortAudio on macOS; on Linux, install PortAudio
  (`libportaudio2`).
- For spoken replies: macOS `say` (built in), or optionally
  [Piper](#piper).

## Installation

### straight.el and use-package

```elisp
(use-package codec
  :straight (codec :type git :host github :repo "chazu/codec.el")
  :after agent-shell
  :commands (codec-mode codec-pedal codec-stop-speaking codec-set-target
             codec-mute codec-unmute codec-indicator-mode codec-cancel
             codec-push-to-talk-start codec-push-to-talk-stop
             codec-toggle-capture)
  :init
  ;; A USB foot pedal that sends S-<f12>:
  (keymap-global-set "S-<f12>" #'codec-pedal)
  ;; Show in the mode line at all times whether codec listens:
  (codec-indicator-mode 1))
```

straight links only the `.el` files into its build directory. codec
follows the symlink of `codec.el` back to the repository and finds
`listener/` there. If you install codec another way, set
`codec-listener-directory` to the `listener` directory of your copy.

### Manual

Clone the repository, add it to `load-path`, and `(require 'codec)`.

### First run: Python packages and the Whisper model

The listener keeps its virtual environment in `listener/.venv`, inside
the package directory, managed by uv. Whisper models go to the Hugging
Face cache (`~/.cache/huggingface/hub`). Both need network access
once; after that, codec works offline.

Do one of these:

- `M-x codec-download-model`. It runs uv and downloads `codec-model`
  in a compilation buffer.
- From the repository (for straight,
  `~/.emacs.d/straight/repos/codec.el`): `make model`.

If you skip this step, the first `codec-mode` does the same work. The
mode line shows `Codec:…` until the model is loaded.

### macOS: Microphone permission

macOS gives microphone access per app. The listener is a child process
of Emacs, so it uses the permission of Emacs.app (or of your terminal,
if Emacs runs in a terminal).

1. Turn on `codec-mode`. macOS asks whether Emacs can use the
   microphone. Click **Allow**.
2. If you get no prompt, open **System Settings → Privacy & Security →
   Microphone** and turn on Emacs.

Without the permission, macOS does not give an error. The listener
gets silence and nothing happens. To ask again, run
`tccutil reset Microphone org.gnu.Emacs` and restart Emacs. If Emacs is
not in the list at all, your Emacs build may lack
`NSMicrophoneUsageDescription` in its `Info.plist`.

## Usage

| Command            | What it does                                                  |
|--------------------|---------------------------------------------------------------|
| `codec-mode`       | Toggle voice input. Starts or stops the listener.             |
| `codec-pedal`      | Stop the speech if codec speaks; else toggle `codec-mode` (or hands-free listening, see `codec-pedal-action`). |
| `codec-toggle-capture` | Turn hands-free listening on or off. The listener stays loaded. |
| `codec-cancel`     | Discard the held prompt and the queued utterances, as "scratch that" does. |
| `codec-push-to-talk-start` | Capture the microphone while the pedal is held. Turns `codec-mode` on if it is off. |
| `codec-push-to-talk-stop`  | Stop the capture and send what you said as one message. |
| `codec-stop-speaking` | Stop the speech at once and listen again (barge-in).       |
| `codec-set-target` | Pin the agent-shell buffer that gets voice prompts. With `C-u`, follow the buffer you see again. |
| `codec-mute`       | Stop sending. The listener discards audio.                    |
| `codec-unmute`     | Start sending again.                                          |
| `codec-speak`      | Speak a text. Use it to test the TTS setup.                   |
| `codec-download-model` | Install the listener's packages and download the model.   |

codec binds no keys. For a foot pedal that sends `S-<f12>`, bind
`codec-pedal`, not `codec-mode`:

```elisp
(keymap-global-set "S-<f12>" #'codec-pedal)
```

With `codec-pedal`, a press while codec speaks stops the speech and you
can talk at once (barge-in). codec stays on. A press while codec does
not speak turns `codec-mode` on or off.

To find what your pedal sends, press `C-h k` and then the pedal.

A pedal that sends a keyboard key repeats the key while you hold it.
`codec-pedal` and `codec-cancel` ignore a call that comes less than
`codec-pedal-repeat-guard` milliseconds (default 300) after the
previous one. Set it to `nil` to act on each call.

### Three pedals

codec works with two three-pedal USB foot switches: a PCsensor pedal
and the Kinesis Savant Elite2. Program either one to send the same
events. Then the same Emacs bindings work for both.

**PCsensor.** Program the pedals with
[footswitch](https://github.com/rgerganov/footswitch):

```sh
footswitch -1 -m shift -k f10 -2 -b mouse_middle -3 -m shift -k f12
```

**Kinesis Savant Elite2.** This pedal needs no extra software. It keeps
its settings in a text file on a small built-in drive. The factory
settings are left click, double left click and right click. To program
it:

1. Move the slide switch on the bottom of the pedal to program mode. A
   drive with the name `KINESIS FP` mounts.
2. Open `active/pedals.txt` on that drive.
3. Replace the `lpedal`, `mpedal` and `rpedal` lines with these lines:

   ```
   {lpedal}>{-shift}{F10}{+shift}
   [mpedal]>[mmouse]
   {rpedal}>{-shift}{F12}{+shift}
   ```

4. Save the file as plain text.
5. Eject the drive.
6. Move the slide switch back to play mode.

`[mmouse]` holds the middle button while you hold the center pedal, so
push to talk works. The left and right lines are macros (in curly
braces). A held macro does not repeat, so one press gives one event.
The drive keeps the factory settings in
`active/backup of default pedals.txt`.

Then bind the pedals:

```elisp
(keymap-global-set "S-<f10>" #'codec-cancel)
(keymap-global-set "<down-mouse-2>" #'codec-push-to-talk-start)
(keymap-global-set "<mouse-2>" #'codec-push-to-talk-stop)
(keymap-global-set "<drag-mouse-2>" #'codec-push-to-talk-stop)
(keymap-global-set "S-<f12>" #'codec-pedal)
(setopt codec-pedal-action 'capture)
```

- The left pedal discards what codec did not send yet, as "scratch
  that" does. With nothing to discard, it shows `codec: nothing to
  cancel`.
- Hold the center pedal to talk. Release it to send what you said.
- The right pedal is `codec-pedal`. With `codec-pedal-action` set to
  `capture`, it turns hands-free listening on and off. It does not stop
  the listener.

The center pedal is a mouse button because Emacs gets no event when a
keyboard key is released. A middle click gives `down-mouse-2` on press
and `mouse-2` (or `drag-mouse-2` if the pointer moved) on release.

Use the plain middle button, without a modifier. On the tested
PCsensor pedal, a modifier with a mouse button (ctrl + middle click)
does not get to Emacs on macOS. We did not test a modifier with a
mouse button on the Savant Elite2.

- These bindings replace the middle-click paste
  (`mouse-yank-primary`) in Emacs.
- A mode can bind `mouse-2` on links and buttons. When the pointer is
  on such text, Emacs uses that binding and not codec. Keep the
  pointer on plain text.
- When `codec-mode` is off, the first press also loads the model.
  This takes 1 to 2 seconds, and codec loses the speech in that time.

While you hold the center pedal, codec sends nothing, also when you
stop to think. When you release the pedal, codec sends all you said
during the hold as one message. A hold longer than 5 minutes is cut
into parts.

We recommend `codec-pedal-action` `capture` for three pedals. Then
the center pedal works at all times:

- The right pedal turns hands-free listening on and off. When it is
  off, `codec-mode` stays on and the model stays loaded. The mode line
  shows `Codec:ready`.
- A press of the center pedal captures at once, also when hands-free
  listening is off. The release sends what you said and puts codec
  back in the state from before the press: listening if hands-free
  listening is on, ready if it is off.
- A press of the right pedal while you hold the center pedal does not
  stop the capture. The release applies the new state.
- If `codec-mode` is off, a press of the center pedal turns it on with
  hands-free listening off. A press of the right pedal turns it on
  with hands-free listening on.

The first press after Emacs starts still loads the model (1 to 2
seconds), unless you turned `codec-mode` on before. To load it at
start with hands-free listening off, set `codec-capture` to
`push-to-talk` and put `(codec-mode 1)` in your init file.

With the default `codec-pedal-action` `mode`, the right pedal turns
`codec-mode` on and off. This suits a single pedal. Then the center
pedal must first start `codec-mode` when it is off, and after the
release codec listens hands-free (with `codec-capture` `continuous`).

`codec-capture` sets the hands-free state when `codec-mode` starts.
By default (`continuous`), codec listens all the time, also when the
pedal is up. Set `codec-capture` to `push-to-talk` to start with
hands-free listening off. Then `codec-mode` on means ready: the mode
line shows `Codec:ready` until you press the pedal. A press of the
center pedal turns `codec-mode` on if it is off, and stops the speech
if codec speaks.

Sometimes Emacs does not get the release of the center pedal. Then
codec stops the capture after `codec-push-to-talk-max-hold` seconds
(60 by default), as a release does, resumes the music, and writes a
line to `*codec-listener-log*`. To stop it before that time, press and
release the center pedal again, or turn `codec-mode` off.

**Target.** codec sends each voice prompt to the agent-shell buffer
that you see. It chooses the target again each time it sends, in this
order:

1. The agent-shell buffer in the selected window.
2. An agent-shell buffer in a window of the selected frame. If there
   are more, the window that you selected last wins.
3. An agent-shell buffer in a window of another frame.
4. The last target, if it is live.
5. The agent-shell buffer that you used last.

If you kill the target buffer, the next voice prompt goes to the next
buffer in this list. If there is no agent-shell buffer, codec mutes
itself. It unmutes as soon as an agent-shell buffer exists, so you do
not have to run `codec-set-target` after a restart.
`*codec-listener-log*` records each change of the target.

While codec holds a prompt (see **Hold**), the target stays. codec
speaks the reply to a voice prompt also when the target changed before
the reply ended. If two replies end at the same time, the speech of the
second stops the first.

Run `codec-set-target` to pin one buffer. Then codec sends to it also
when you see another one. The pin stops when you kill that buffer,
when you turn `codec-mode` off, or when you run `C-u M-x
codec-set-target`. After `codec-set-target`, codec does not speak a
reply that is still in progress in the old target.

To get the old behaviour, set `codec-target-policy` to `fixed`. Then
the target is the agent-shell buffer that is current when you turn on
`codec-mode`, or else the one that you selected last. If you kill it,
codec stays muted until you run `codec-set-target`.

**Cancel.** Say "scratch that" or "cancel" (`codec-cancel-phrases`) as
a whole utterance. codec sends nothing, discards queued utterances, and
shows `codec: discarded`.

End an utterance with "scratch that" or "never mind"
(`codec-cancel-trailing-phrases`) to discard only that utterance, as in
"run the tests on staging, scratch that". Case and punctuation do not
matter. Queued utterances stay queued, and the message gives their
number, such as `codec: discarded (2 still queued)`. "cancel" is not in
this list, so "how do I cancel" goes to the agent. A phrase in the
middle of an utterance, as in "what does scratch that do", is ordinary
text.

**Hold.** End an utterance with "hold please" (`codec-hold-phrases`),
or say only "hold please", to stop and think before codec sends. codec
removes the phrase and puts what you said, with any queued utterances,
in the agent-shell prompt. It does not send the prompt. The mode line
shows `Codec:held`, and the message is `codec: held — keep talking; I
send when you stop`.

- The next utterance that ends with silence goes at the end of the held
  text. Then codec sends the full prompt as one voice prompt, with the
  preamble.
- An utterance that ends with "hold please" again adds its text and
  keeps the prompt held.
- A cancel phrase, such as "scratch that", removes the held text from
  the prompt and stops the hold. A trailing cancel phrase discards only
  its utterance, and the prompt stays held.
- If the agent is busy when codec must send, the prompt goes to the
  queue, as other utterances do. If the agent is busy when you say
  "hold please", codec keeps the text and puts it in the prompt when the
  turn completes.
- You can type in the prompt while it is held. codec sends the full
  prompt input, with your typed text. A cancel removes only the text
  that codec inserted. If you edit inside that text, the cancel leaves
  it in the prompt.
- Mute, `codec-mode` off, or a new target stops the hold. The held text
  stays in the prompt, and `*codec-listener-log*` records it.

Case and punctuation do not matter. In the middle of an utterance, as
in "what does hold please do", the phrase is ordinary text.

**Send it.** By default, codec sends each utterance when you stop
talking. Set `codec-send-trigger` to `phrase`, or run
`M-x codec-toggle-send-trigger`, to send only when you say "send it"
(`codec-send-phrases`). The toggle command shows which mode is on.

- In `phrase` mode, codec holds every utterance: it puts the text at
  the end of the agent-shell prompt and does not send it. The mode line
  shows `Codec:held`, and the message is `codec: held — say "send it"
  to send`.
- End an utterance with "send it", or say only "send it", to send the
  full prompt as one voice prompt, with the preamble. codec removes the
  phrase. If the agent is busy, the prompt goes to the queue.
- A cancel phrase removes the text that codec inserted, as for a hold.
  "hold please" only adds its utterance, as all utterances do.
- In `silence` mode, "send it" at the end of an utterance sends a held
  prompt at once. If nothing is held, the phrase is ordinary text.

**Mode line.**

| Text          | State     |
|---------------|-----------|
| `Codec:…`     | starting: loading the model |
| `Codec:on`    | listening |
| `Codec:muted` | muted     |
| `Codec:ready` | ready, but not capturing: hands-free listening is off and the pedal is up |
| `Codec:held`  | holding a prompt; the next utterance (or "send it" in `phrase` mode) sends it |
| `Codec:speaking` | speaking a summary; the listener is muted |
| `Codec:err`   | the listener stopped; see `*codec-listener-log*` |

The `Codec:` lighter is not shown when `codec-mode` is off, and some
mode lines, such as doom-modeline with `doom-modeline-minor-modes` set
to `nil`, do not show minor mode lighters.

**Indicator.** For an indicator that is always shown, add this to your
init file:

```elisp
(codec-indicator-mode 1)
```

`codec-indicator-mode` is autoloaded, so you can turn it on before
codec loads. It puts one entry in `global-mode-string`. The default
mode line shows it, and doom-modeline shows it in its misc-info segment.
The indicator shows the state of `codec-mode`, also when the mode is
off or was never started. Click it with mouse-1 to toggle `codec-mode`.
Move the mouse on it to see the state and the target buffer.

| State       | Icon (`codec-indicator-icons`) | Text (`codec-indicator-text`) | Face |
|-------------|--------------------------------|-------------------------------|------|
| `listening` | `nf-md-microphone`             | `mic:ON`    | `success` |
| `held`      | `nf-md-microphone_plus`        | `mic:held`  | `warning` |
| `off`       | `nf-md-microphone_off`         | `mic:off`   | `shadow`  |
| `muted`     | `nf-md-microphone_variant_off` | `mic:muted` | `shadow`  |
| `stopped`   | `nf-md-microphone_outline`     | `mic:ready` | `shadow`  |
| `speaking`  | `nf-md-volume_high`            | `mic:speak` | `shadow`  |
| `starting`  | `nf-md-timer_sand`             | `mic:...`   | `shadow`  |
| `error`     | `nf-md-alert`                  | `mic:ERR`   | `error`   |

codec listens only in `listening` and `held`. In the other states it
ignores what you say, and the indicator is dim (`shadow`) or red
(`error`). The icons come from
[nerd-icons](https://github.com/rainstormstudio/nerd-icons.el), if it
is installed. codec does not require nerd-icons. Without it, or with
`codec-indicator-use-icons` set to `nil`, the indicator shows the
plain text. A name that nerd-icons does not know also gives the text.

The listener's stderr and codec's own log go to `*codec-listener-log*`.

## Configuration

```elisp
(use-package codec
  :straight (codec :type git :host github :repo "chazu/codec.el")
  :custom
  (codec-model "base.en")               ; faster, less accurate
  (codec-silence-ms 1200)               ; wait longer before sending
  (codec-drop-phrases '("okay"))        ; more noise to drop
  (codec-filler-words '("like"))        ; "Like, like." alone is dropped
  (codec-device 'cpu)                   ; skip the Apple GPU
  (codec-cancel-phrases '("scratch that" "never mind"))
  (codec-say-voice "Samantha")          ; say -v '?' lists the voices
  (codec-say-rate 220)                  ; words per minute
  :init
  (keymap-global-set "S-<f12>" #'codec-pedal))
```

| Option                      | Default         | Purpose |
|-----------------------------|-----------------|---------|
| `codec-model`               | `"small.en"`    | faster-whisper model name or path. |
| `codec-device`              | `auto`          | `auto`, `mps`, `cpu`, or another CTranslate2 device. |
| `codec-compute-type`        | `auto`          | `auto`, or a CTranslate2 compute type such as `int8`. |
| `codec-silence-ms`          | `900`           | Silence that ends an utterance. |
| `codec-capture`             | `continuous`    | `continuous`, or `push-to-talk` to start with hands-free listening off and capture only while the pedal is held. See [Three pedals](#three-pedals). |
| `codec-pedal-action`        | `mode`          | What `codec-pedal` toggles: `mode` turns `codec-mode` on and off, `capture` only hands-free listening. Use `capture` with three pedals. See [Three pedals](#three-pedals). |
| `codec-push-to-talk-max-hold` | `60`          | Seconds after which codec stops a push-to-talk capture, if Emacs lost the pedal release; `nil` means no limit. |
| `codec-pedal-repeat-guard`  | `300`           | Milliseconds in which `codec-pedal` and `codec-cancel` ignore a repeat; `nil` acts on each call. |
| `codec-drop-phrases`        | `nil`           | Transcripts to drop, besides the built-in list. |
| `codec-filler-words`        | `nil`           | Filler words, besides the built-in list. A transcript of only filler words is dropped. |
| `codec-listener-extra-args` | `nil`           | More listener options (`--help` lists them). |
| `codec-spoken-position`     | `top`           | `top` or `bottom`: where the agent puts the summary. See [Summary position](#summary-position). |
| `codec-voice-preamble`      | `nil` (built in)| Instructions added to each voice prompt. `%o`/`%c` are the tags. |
| `codec-preamble-position`   | `prepend`       | `prepend` or `append` the preamble. |
| `codec-spoken-open`         | `"<spoken>"`    | Tag that opens the spoken summary. |
| `codec-spoken-close`        | `"</spoken>"`   | Tag that closes the spoken summary. |
| `codec-cancel-phrases`      | `("scratch that" "cancel")` | Whole utterances that discard the queue. |
| `codec-cancel-trailing-phrases` | `("scratch that" "never mind")` | Phrases that discard the utterance they end. |
| `codec-hold-phrases`        | `("hold please")` | Phrases that put the utterance in the prompt without sending. |
| `codec-send-trigger`        | `silence`       | `silence` sends when you stop talking; `phrase` holds each utterance until a send phrase. |
| `codec-send-phrases`        | `("send it")`   | Phrases that send the held prompt. |
| `codec-mode-line-states`    | see above       | Mode line text for each state. |
| `codec-indicator-icons`     | see above       | nerd-icons name for each state of `codec-indicator-mode`. |
| `codec-indicator-text`      | see above       | Text for each state, without nerd-icons. |
| `codec-indicator-use-icons` | `t`             | `nil` shows the text, also with nerd-icons. |
| `codec-target-policy`       | `visible`       | `visible` sends to the agent-shell buffer you see; `fixed` keeps the buffer chosen at start. See **Target**. |
| `codec-queue-retry-interval`| `1`             | Seconds between checks of a busy agent while utterances are queued. |
| `codec-after-send-functions`| `nil`           | Called with the buffer and transcript after each voice prompt. |
| `codec-tts-backend`         | `say`           | `say`, `piper`, or `nil` to speak nothing. |
| `codec-say-program`         | `"say"`         | The say program (`/usr/bin/say` on macOS). |
| `codec-say-voice`           | `nil`           | Voice for `say -v`; `nil` is the system voice. |
| `codec-say-rate`            | `nil`           | Words per minute for `say -r`. |
| `codec-piper-program`       | `"piper"`       | The Piper program. |
| `codec-piper-model`         | `nil`           | Piper voice, an `.onnx` file. Needed for `piper`. |
| `codec-piper-extra-args`    | `nil`           | More Piper arguments. |
| `codec-audio-player`        | `("afplay")`    | Plays Piper's WAV file; the file name is appended. |
| `codec-spoken-max-chars`    | `400`           | Longest summary to speak; cut at a sentence or word. |
| `codec-no-summary-text`     | `"Reply ready."`| Said when a reply has no summary; `nil` says nothing. |
| `codec-hide-spoken`         | `nil`           | Make the summary in the buffer invisible. |
| `codec-spoken-face`         | `shadow`        | Face of the summary in the buffer. |
| `codec-uv-program`          | `"uv"`          | The uv executable. |
| `codec-listener-directory`  | `nil` (auto)    | Where `codec_listener.py` is. |
| `codec-listener-command`    | `nil` (uv)      | Run the listener with another command. |
| `codec-shutdown-timeout`    | `2`             | Seconds to wait for the listener to quit. |
| `codec-media-pause-function`| `nil`           | Pauses the music; returns non-nil if music played. See [Music](#music). |
| `codec-media-resume-function`| `nil`          | Resumes the music. |
| `codec-media-pause-for`     | `(speaking capturing)` | When to pause: while codec speaks, and while the push-to-talk pedal is held. |
| `codec-media-resume-delay`  | `0.4`           | Seconds to wait before codec resumes the music; `nil` or `0` resumes at once. |
| `codec-media-spotify-program`| `"osascript"`  | The program that the Spotify functions run. |

### Music

codec can pause your music while it speaks a summary and while you hold
the push-to-talk pedal. For Spotify on macOS:

```elisp
(setq codec-media-pause-function #'codec-media-spotify-pause
      codec-media-resume-function #'codec-media-spotify-resume)
```

codec resumes the music only if it paused it. If you paused Spotify
yourself, it stays paused. If Spotify is not running, codec does not
start it. The first time, macOS asks if Emacs may control Spotify
(Automation permission). If the pause or resume function fails, codec
logs the error to `*codec-listener-log*`, shows it once, and goes on.

codec does not resume the music at once. It waits
`codec-media-resume-delay` seconds (0.4 by default). If codec speaks
again or you press the pedal again in this time, the music stays
paused. Thus a short pedal press, a double press, or a new speech
that stops the old one does not pause the music right after a resume.
When you turn off `codec-mode` or quit Emacs, codec resumes the music
at once.

Spotify reports its new state some hundred milliseconds after a play
or a pause. The Spotify functions know this:

- Less than 1 second after codec resumed Spotify, the pause function
  pauses without a check of the state.
- About 0.5 seconds after a play, the resume function checks that
  Spotify plays. If it does not, and codec did not pause the music
  again, it plays once more and writes a line to the log.

For another player, set the two options to your own functions. The
pause function takes no arguments and returns non-nil only if music
played and it paused it.

### The voice preamble

Only voice prompts get the preamble. Typed prompts stay as they are.
When `codec-voice-preamble` is `nil` (the default), codec uses the
built-in text for `codec-spoken-position`, from
`codec-voice-preambles`. It goes with every voice prompt, so it is
kept short. For `top`:

> [voice] Start with `<spoken>`one or two plain sentences: result, then
> next step`</spoken>`, then answer in full. No code or markdown in
> `<spoken>`. Transcript may have errors.

For `bottom`:

> [voice] Answer in full, then end with `<spoken>`one or two plain
> sentences: result, then next step`</spoken>`. No code or markdown in
> `<spoken>`. Transcript may have errors.

Set `codec-voice-preamble` to a string to use your own text. Your text
then does not change with `codec-spoken-position`, so make sure that it
asks for the summary in the same position.

### Model choice

The listener uses **faster-whisper** (CTranslate2), not mlx-whisper:

- Utterances are short, and the models are small (`small.en`,
  `base.en`). CTranslate2's Metal backend (below) makes them fast on
  Apple Silicon. The GPU speed of mlx-whisper matters most for long
  audio and large models.
- faster-whisper ships the Silero VAD model as ONNX. The listener runs
  it with onnxruntime, so there is no PyTorch download.
- It runs the same on Linux and macOS.

### Apple Silicon

On macOS on Apple Silicon, `codec-device` `auto` uses CTranslate2's
experimental Metal backend (`mps`). CTranslate2's own `auto` never
picks it, so the listener does. Elsewhere, `auto` is CTranslate2's
choice (CUDA or the CPU).

`codec-compute-type` `auto` means `int8_float16` on `mps` (CTranslate2
runs it as `float16`) and `int8` on the CPU.

Measured with `small.en` on a 7.3 s clip, on one Apple Silicon Mac
(2026-11-18). All three gave the same transcript:

| Device and compute type | First run | Best run |
|-------------------------|-----------|----------|
| `cpu`, `int8`           |           | 1.19 s   |
| `mps`, `float16`        | 0.84 s    | 0.38 s   |
| `mps`, `int8_float16`   | 0.40 s    | 0.38 s   |

If the model does not load on `mps`, the listener logs the reason and
uses `cpu` with `int8`. The `ready` event and `*codec-listener-log*`
show the device it uses. To use the CPU always:

```elisp
(setq codec-device 'cpu)
```

From a shell, give the listener `--device cpu`.

## Spoken replies

Only replies to voice prompts are spoken. Replies to typed prompts are
not.

1. codec collects the text of the reply from agent-shell's
   `agent-message-chunk` events.
2. codec finds the block between `codec-spoken-open` and
   `codec-spoken-close`. A tag can be split across chunks. Which block,
   and when, depends on `codec-spoken-position`; see [Summary
   position](#summary-position).
3. codec removes markdown and code from the block and cuts it to
   `codec-spoken-max-chars`.
4. If the reply has no block, codec says `codec-no-summary-text`
   ("Reply ready.") when the turn completes. If the turn was cancelled
   before codec started to speak, codec says nothing.
5. codec mutes the listener, speaks, and unmutes the listener when the
   speech ends. If you muted with `codec-mute`, codec does not unmute.
6. A new summary stops the summary that is playing.

The speech runs in a subprocess. Emacs does not wait for it.

### Summary position

`codec-spoken-position` has two values:

| Value    | The agent puts the summary | codec speaks |
|----------|----------------------------|--------------|
| `top`    | first in the reply         | the **first** block, as soon as its close tag streams in |
| `bottom` | last in the reply          | the **last** block, when the turn completes |

With `top` (the default), you hear the summary a few seconds after the
agent starts to reply. You do not wait for the full reply, tool calls
and all. codec speaks one summary for each voice prompt, and ignores
the blocks that come after it. The end of the turn does not stop or
restart that speech.

If the speech ends while the agent still writes, codec unmutes the
listener. Utterances that you speak then wait in the queue, and go to
the agent when its turn completes.

With `bottom`, the summary can describe the full reply, but you hear it
only after the agent has finished.

In the buffer, the `<spoken>` block stays visible. When the turn
completes, codec shows it in `codec-spoken-face` (dim). Set `codec-hide-spoken` to `t` to make it
invisible. codec uses an overlay and does not change the buffer text.

### say (default)

macOS has `say`. Nothing to install. To select a voice and speed:

```elisp
(setq codec-say-voice "Samantha"   ; say -v '?' lists the voices
      codec-say-rate 220)          ; words per minute
```

### Piper

[Piper](https://github.com/OHF-Voice/piper1-gpl) is a local neural TTS
with more natural voices. It is optional; codec works without it.

1. Install the `piper` command with uv (or pip):

   ```sh
   uv tool install piper-tts       # or: pip install piper-tts
   ```

2. Download a voice. This writes `en_US-lessac-medium.onnx` and its
   `.onnx.json` to the current directory:

   ```sh
   mkdir -p ~/.local/share/piper && cd ~/.local/share/piper
   uv tool run --from piper-tts python -m piper.download_voices en_US-lessac-medium
   ```

3. Configure codec:

   ```elisp
   (setq codec-tts-backend 'piper
         codec-piper-model "~/.local/share/piper/en_US-lessac-medium.onnx")
   ```

codec runs `piper --model MODEL --output_file TMP.wav`, sends the text
on stdin, and plays the file with `codec-audio-player` (`afplay` on
macOS). On Linux, set `codec-audio-player` to `("aplay" "-q")` or
`("paplay")`. To test the setup, run `M-x codec-speak`.

## Listener protocol

The listener is a plain program; you can run it from a shell:

```sh
uv run --project listener python listener/codec_listener.py --help
```

**Stdout** has one JSON object per line and nothing else:

```json
{"type":"ready","device":"mps","compute_type":"int8_float16"}
{"type":"listening"}
{"type":"muted"}
{"type":"stopped"}
{"type":"utterance","text":"Run the tests and tell me what failed."}
{"type":"error","message":"microphone failed: ..."}
```

`ready` comes once, after the model loads. It names the device the
model runs on and the compute type. Readers must ignore keys they do
not know. `listening`, `muted` and
`stopped` come after each state change. An `error` followed by exit is
fatal; other errors (one bad transcription) are not.

**Stdin** takes one command per line:

| Command  | Effect |
|----------|--------|
| `mute`   | Discard audio and any utterance in progress. |
| `unmute` | Listen again. |
| `stop`   | Stop capture, and transcribe the utterance in progress. |
| `start`  | Start capture. |
| `hold`   | Start capture, and keep the utterance going until `release`: silence does not end it. |
| `release` | End the hold, transcribe all its speech as one utterance, and go back to the capture state from before the hold. |
| `quit`   | Exit. End of file on stdin also exits. |

codec uses `hold` and `release` for push-to-talk: it sends `hold` on
pedal press and `release` on pedal release. With `codec-capture` set
to `push-to-talk`, it starts the listener with `--no-autostart`, so
the listener is stopped again after `release`. An utterance in
progress when `hold` comes becomes the start of the held one. `stop`
or `mute` during a hold ends the hold. A `release` without a hold, or
a second `hold`, does nothing.

`codec-toggle-capture` sends `stop` or `start` for hands-free
listening. During a hold it sends nothing, since `stop` would end the
hold: after `release`, it sends `start` or `stop` if you switched
hands-free listening during the hold. After `stop`, `unmute` does not
start the capture again.

**Stderr** has the logs.

## Development

```sh
make deps    # uv sync into listener/.venv
make test    # ERT tests and Python tests; no microphone or model needed
make lint    # byte-compile with warnings as errors, checkdoc, package-lint
```

`make lint` runs package-lint when it finds it in straight's or
package.el's directory, or in `PACKAGE_LINT_DIR`.

The ERT tests use `test/fake-listener.sh` in place of the listener,
`test/fake-tts.sh` in place of say, Piper and the audio player,
`test/fake-osascript.sh` in place of osascript, and stub the
agent-shell functions. They play no audio. The Python tests feed synthetic frames
and fake models to the listener.

## Known issues

- With faster-whisper 1.2.1 and the PyAV in `listener/uv.lock`,
  `WhisperModel.transcribe` on a file path fails with `TypeError:
  open() got an unexpected keyword argument 'metadata_errors'`; the
  listener gives it NumPy arrays, so it is not affected.

## Next

- Kokoro as a third TTS backend.

## License

GPL-3.0-or-later. See [LICENSE](LICENSE).

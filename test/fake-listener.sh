#!/bin/sh
# A stand-in for codec_listener.py in the ERT tests.  Of its arguments
# it reads only --no-autostart.  It speaks the protocol, and takes one
# test-only command: "say TEXT" prints TEXT as an utterance.  Between
# hold and release, $held is the state from before the hold.
echo "fake listener: $*" >&2
if [ -n "$CODEC_FAKE_FAIL" ]; then
  printf '{"type":"error","message":"%s"}\n' "$CODEC_FAKE_FAIL"
  exit 3
fi
state=listening
held=
for arg in "$@"; do
  [ "$arg" = "--no-autostart" ] && state=stopped
done
echo '{"type":"ready","device":"mps","compute_type":"int8_float16","extra":1}'
echo "{\"type\":\"$state\"}"
while IFS= read -r command; do
  case "$command" in
    mute) [ -n "$held" ] && { state=$held; held=; }; echo '{"type":"muted"}' ;;
    unmute) echo "{\"type\":\"$state\"}" ;;
    start) state=listening; [ -n "$held" ] && held=listening; echo '{"type":"listening"}' ;;
    stop) held=; state=stopped; echo '{"type":"stopped"}' ;;
    hold) [ -z "$held" ] && { held=$state; state=listening; }; echo '{"type":"listening"}' ;;
    release) [ -n "$held" ] && { state=$held; held=; }; echo "{\"type\":\"$state\"}" ;;
    "say "*) printf '{"type":"utterance","text":"%s"}\n' "${command#say }" ;;
    noise) echo 'this is not json' ;;
    quit) echo "fake listener: bye" >&2; exit 0 ;;
  esac
done

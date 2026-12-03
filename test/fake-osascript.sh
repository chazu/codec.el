#!/bin/sh
# A stand-in for osascript in the ERT tests.  It logs its arguments,
# "|"-separated, to $CODEC_FAKE_OSASCRIPT_LOG, prints
# $CODEC_FAKE_OSASCRIPT_OUTPUT, and exits $CODEC_FAKE_OSASCRIPT_EXIT.
if [ -n "$CODEC_FAKE_OSASCRIPT_LOG" ]; then
  (IFS='|'; printf '%s\n' "$*") >> "$CODEC_FAKE_OSASCRIPT_LOG"
fi
printf '%s\n' "$CODEC_FAKE_OSASCRIPT_OUTPUT"
exit "${CODEC_FAKE_OSASCRIPT_EXIT:-0}"

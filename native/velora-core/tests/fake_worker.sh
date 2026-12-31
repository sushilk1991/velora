#!/bin/sh
# Speaks the stdio protocol of native/cleanup/worker.cpp without a model.
# $1 is how it starts; words in the transcript decide how it answers. It
# reports its own pid as elapsed_ms, so a test can tell a restart happened.
case "$1" in
  never-ready) sleep 60; exit ;;
  wrong-protocol) echo '{"event":"ready","protocol":99}' ;;
  fatal) echo '{"event":"fatal","error":"model SHA256 mismatch"}'; exit 1 ;;
  *) echo "{\"event\":\"ready\",\"protocol\":1,\"pid\":$$}" ;;
esac

field() { printf '%s' "$line" | sed "s/.*\"$1\":\"\([^\"]*\)\".*/\1/"; }
result() { echo "{\"event\":\"result\",\"id\":\"$1\",\"status\":\"$2\",\"text\":\"$3\",\"elapsed_ms\":$$}"; }

while IFS= read -r line; do
  id=$(field id)
  case "$line" in
    *'"op":"shutdown"'*) [ -n "$2" ] && echo clean > "$2"; exit 0 ;;
    *'"op":"cancel"'*) echo "{\"event\":\"cancel_ack\",\"id\":\"$id\",\"matched\":false}" ;;
    *'please crash'*) exit 9 ;;
    *'please hang'*) trap '' TERM; sleep 60 ;;
    *'please babble'*) echo 'not json' ;;
    *'please fail'*) echo '{"event":"error","error":"invalid user"}' ;;
    *'please stop short'*) result "$id" length "" ;;
    *'please rewrite'*) result "$id" eos "Entirely different content nobody ever said." ;;
    *'please wait'*)
      # Busy until cancelled, like a long generation.
      while IFS= read -r line; do
        case "$line" in *'"op":"cancel"'*) break ;; esac
      done
      echo "{\"event\":\"cancel_ack\",\"id\":\"$id\",\"matched\":true}"
      result "$id" cancelled "" ;;
    *) result "stale" eos "someone else's answer"; result "$id" eos "$(field draft_text)." ;;
  esac
done

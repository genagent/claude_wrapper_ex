#!/bin/sh
# Fake `claude` for claudew tests. Logs argv, answers --version, json and stream-json.
[ -n "$FAKE_CLAUDE_LOG" ] && printf '%s\n' "$@" > "$FAKE_CLAUDE_LOG"
case " $* " in
  *" --version "*) echo "2.1.340 (Claude Code)"; exit 0 ;;
esac
case " $* " in
  *" stream-json "*)
    echo '{"type":"system","subtype":"init","session_id":"sess-1"}'
    echo '{"type":"stream_event","event":{"type":"content_block_start","index":0,"content_block":{"type":"text","text":""}}}'
    echo '{"type":"stream_event","event":{"type":"content_block_delta","index":0,"delta":{"type":"text_delta","text":"Hello, "}}}'
    echo '{"type":"stream_event","event":{"type":"content_block_delta","index":0,"delta":{"type":"text_delta","text":"world"}}}'
    echo '{"type":"stream_event","event":{"type":"content_block_stop","index":0}}'
    echo '{"type":"result","subtype":"success","is_error":false,"result":"Hello, world","session_id":"sess-1","total_cost_usd":0.0012,"duration_ms":42,"num_turns":1}'
    ;;
  *)
    echo '{"type":"result","subtype":"success","is_error":false,"result":"Hello, world","session_id":"sess-1","total_cost_usd":0.0012,"duration_ms":42,"num_turns":1}'
    ;;
esac

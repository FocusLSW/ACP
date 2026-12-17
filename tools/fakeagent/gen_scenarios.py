#!/usr/bin/env python3
"""Generates Tests/scenarios/*.json (FakeAgent v2 scenario scripts).

The JSON files are committed; this generator is the source of truth for the
values that are awkward to write by hand (byte offsets for write_plan.split_at).
Run:  python3 -I tools/fakeagent/gen_scenarios.py [--check]
With --check it only verifies that the committed files are up to date.
"""
import json
import os
import sys

HERE = os.path.dirname(os.path.abspath(__file__))
sys.path.insert(0, HERE)
import acpscript as A  # noqa: E402

REPO = os.path.dirname(os.path.dirname(HERE))
OUT = os.path.join(REPO, "Tests", "scenarios")

DEFAULTS = {"initialize": "auto", "session_new": "auto", "session_prompt": "manual",
            "unknown_request": "method_not_found", "cancel": "honor"}


def upd(update, sid="${sid}"):
    return {"jsonrpc": "2.0", "method": "session/update",
            "params": {"sessionId": sid, "update": update}}


def chunk(text, mid=None):
    u = {"sessionUpdate": "agent_message_chunk", "content": {"type": "text", "text": text}}
    if mid:
        u["messageId"] = mid
    return upd(u)


def script(name, description, steps, seed=1, defaults=None, **extra):
    d = dict(DEFAULTS)
    d.update(defaults or {})
    s = {"version": 1, "name": name, "description": description, "seed": seed,
         "profile": "spec-v1", "defaults": d}
    s.update(extra)
    s["steps"] = steps
    return s


EXPECT_PROMPT = {"op": "expect", "method": "session/prompt", "timeout_ms": 15000,
                 "capture": {"prompt_id": "$.id"}}


def reply_prompt(reason="end_turn", var="prompt_id"):
    return {"op": "reply", "to": "${%s}" % var, "result": {"stopReason": reason}}


def normal_prompt():
    return script(
        "normal_prompt",
        "One prompt turn with the common v1 update kinds, then end_turn.",
        [
            EXPECT_PROMPT,
            {"op": "send", "message": chunk("Hello from FakeAgentV2", "msg_1")},
            {"op": "send", "message": upd({"sessionUpdate": "tool_call", "toolCallId": "call_1",
                                           "title": "Read README", "kind": "read",
                                           "status": "pending"})},
            {"op": "send", "message": upd({"sessionUpdate": "tool_call_update",
                                           "toolCallId": "call_1", "status": "completed"})},
            {"op": "send", "message": upd({"sessionUpdate": "plan", "entries": [
                {"content": "Read the code", "priority": "high", "status": "completed"},
                {"content": "Answer", "priority": "medium", "status": "in_progress"}]})},
            {"op": "send", "message": upd({"sessionUpdate": "usage_update",
                                           "used": 1200, "size": 200000})},
            reply_prompt(),
            {"op": "mark", "label": "turn_done"},
        ])


def fragmented_utf8_sticky():
    seed = 7
    sid = A.session_id_for(seed, 1)
    m1 = chunk("你好，世界")
    m1_bytes = A.canonical_bytes(A.render(m1, {"sid": sid}))
    first = m1_bytes.index("你".encode("utf-8"))
    # cuts: after byte 1; inside the 3-byte sequence of the first CJK char
    # (after its 1st and 2nd byte); 5 bytes into the second message, i.e. after
    # '{"jso'. The second message starts right after message 1 and its LF; its
    # first bytes do not depend on the client's prompt id.
    second_start = len(m1_bytes) + 1
    split_at = [1, first + 1, first + 2, second_start + 5]
    return script(
        "fragmented_utf8_sticky",
        "Update and prompt result written in one buffer (sticky) and cut inside a UTF-8 "
        "sequence and inside the second message (TEST_COVERAGE_GAP B.3.9 example 2). "
        "split_at computed by tools/fakeagent/gen_scenarios.py for seed 7.",
        [
            EXPECT_PROMPT,
            {"op": "write_plan", "join": "sticky", "split_at": split_at, "delay_ms": 20,
             "messages": [m1, {"jsonrpc": "2.0", "id": "${prompt_id}",
                               "result": {"stopReason": "end_turn"}}]},
            {"op": "mark", "label": "written"},
        ], seed=seed)


def out_of_order_replies():
    return script(
        "out_of_order_replies",
        "Holds two session/prompt requests and answers them in reverse order. "
        "results[i] belongs to the i-th request received.",
        [
            {"op": "hold", "method": "session/prompt", "count": 2, "as": "p", "timeout_ms": 15000},
            {"op": "mark", "label": "both_held"},
            {"op": "release", "as": "p", "order": "reverse", "delay_ms": 50,
             "results": [{"stopReason": "end_turn"}, {"stopReason": "max_tokens"}]},
        ])


def duplicate_and_late_reply():
    return script(
        "duplicate_and_late_reply",
        "Turn 1 is answered three times (two duplicates). Turn 2 is answered 1500 ms late, "
        "after the client gave up. Turn 3 must still get its own answer (max_tokens).",
        [
            dict(EXPECT_PROMPT, capture={"p1": "$.id"}),
            reply_prompt("end_turn", "p1"),
            {"op": "duplicate_reply", "to": "${p1}", "times": 2, "delay_ms": 50},
            {"op": "mark", "label": "duplicates_sent"},
            dict(EXPECT_PROMPT, capture={"p2": "$.id"}),
            {"op": "sleep_ms", "ms": 1500},
            reply_prompt("end_turn", "p2"),
            {"op": "mark", "label": "late_reply_sent"},
            dict(EXPECT_PROMPT, capture={"p3": "$.id"}),
            reply_prompt("max_tokens", "p3"),
        ])


def malformed_json_lines():
    bad_utf8 = bytes([0xC3, 0x28]) + b'{"jsonrpc":"2.0"}'
    bom_line = b"\xef\xbb\xbf" + b'{"jsonrpc":"2.0","method":"session/update","params":{}}'
    import base64
    return script(
        "malformed_json_lines",
        "Garbage, non-object JSON, invalid UTF-8, a BOM, an id:null error and a response "
        "for an unknown id, followed by a valid update and the prompt result.",
        [
            EXPECT_PROMPT,
            {"op": "send_raw", "intent": "invalid", "text": "this is not valid JSON {{{"},
            {"op": "send_raw", "intent": "invalid", "text": "[1,2,3]"},
            {"op": "send_raw", "intent": "invalid", "text": "42"},
            {"op": "send_raw", "intent": "invalid", "text": ""},
            {"op": "send_raw", "intent": "invalid",
             "text": '{"jsonrpc":"2.0","method":"session/update"}'},
            {"op": "send_raw", "intent": "invalid",
             "bytes_b64": base64.b64encode(bad_utf8).decode("ascii")},
            {"op": "send_raw", "intent": "invalid",
             "bytes_b64": base64.b64encode(bom_line).decode("ascii")},
            {"op": "send_raw", "intent": "valid",
             "text": '{"jsonrpc":"2.0","id":null,"error":{"code":-32700,"message":"Parse error"}}'},
            {"op": "send_raw", "intent": "valid",
             "answers": "authenticate",
             "note": "well-formed response, but for an id the client never used",
             "text": '{"jsonrpc":"2.0","id":987654,"result":{}}'},
            {"op": "send", "message": chunk("still alive")},
            reply_prompt(),
        ])


def large_message(name, ascii_bytes, cjk_chars, description):
    return script(
        name, description,
        [
            EXPECT_PROMPT,
            {"op": "write_plan", "chunk_size": 65536,
             "messages": [chunk("${fill:%d:a}" % ascii_bytes)]},
            {"op": "send", "message": chunk("${fill:%d:你}" % cjk_chars)},
            reply_prompt(),
        ])


def crash_mid_stream(name, how):
    return script(
        name,
        "Two updates, then the agent dies (%s) while the prompt is outstanding." % how,
        [
            EXPECT_PROMPT,
            {"op": "send", "message": chunk("part 1")},
            {"op": "send", "message": chunk("part 2")},
            {"op": "mark", "label": "before_crash"},
            {"op": "sleep_ms", "ms": 200},
            {"op": "crash", "how": how},
        ])


def stderr_flood(name, newline, description):
    st = {"op": "stderr", "text": "stderr flood line 0123456789 abcdefghijklmnopqrstuvwxyz",
          "newline": newline}
    if newline:
        st["repeat"] = 20000
    else:
        st["total_bytes"] = 1048576
    return script(name, description,
                  [EXPECT_PROMPT, st, {"op": "send", "message": chunk("after flood")},
                   reply_prompt()])


def cancel_honored():
    return script(
        "cancel_honored",
        "The client cancels a running turn; the default cancel handler answers the prompt with "
        "stopReason cancelled. The script's own late end_turn reply is suppressed. A second "
        "turn must work normally.",
        [
            EXPECT_PROMPT,
            {"op": "send", "message": chunk("working...")},
            {"op": "mark", "label": "streaming"},
            {"op": "expect", "method": "session/cancel", "timeout_ms": 15000,
             "params_subset": {"sessionId": "${sid}"}},
            {"op": "sleep_ms", "ms": 100},
            reply_prompt("end_turn"),
            dict(EXPECT_PROMPT, capture={"p2": "$.id"}),
            reply_prompt("end_turn", "p2"),
        ])


def agent_request_unknown_method():
    return script(
        "agent_request_unknown_method",
        "Agent asks the client for a method the client does not implement and records the "
        "client's answer as a verdict (expected: JSON-RPC error -32601).",
        [
            EXPECT_PROMPT,
            {"op": "request", "method": "fs/read_text_file", "id": 5001,
             "params": {"sessionId": "${sid}", "path": "${WS}/README.md"},
             "await_response": {"timeout_ms": 5000, "expect_error": {"code": -32601}}},
            reply_prompt(),
        ])


def early_update_after_session_new():
    return script(
        "early_update_after_session_new",
        "session/new answered by the script; an available_commands_update is written in the "
        "same buffer right after the response (shape seen in OpenCode main tests).",
        [
            {"op": "expect", "method": "session/new", "timeout_ms": 15000,
             "capture": {"new_id": "$.id"}},
            {"op": "write_plan", "join": "sticky", "messages": [
                {"jsonrpc": "2.0", "id": "${new_id}", "result": {"sessionId": "${sid}"}},
                upd({"sessionUpdate": "available_commands_update", "availableCommands": [
                    {"name": "review", "description": "Review changes"}]})]},
            EXPECT_PROMPT,
            {"op": "send", "message": chunk("first turn")},
            reply_prompt(),
        ], defaults={"session_new": "manual"})


def fixture_replay():
    return script(
        "fixture_replay",
        "Sends every message of the golden fixture file given by --var FIXTURE=<path> "
        "(sessionId placeholders are ${sid}; paths use ${WS}), then ends the turn.",
        [
            EXPECT_PROMPT,
            {"op": "send_fixture", "path": "${FIXTURE}"},
            reply_prompt(),
        ])


def selftest_ops():
    """Exercises the remaining ops so the reference client can check them."""
    return script(
        "selftest_ops",
        "Interpreter self-test: loop, sleep jitter, line endings, chunk_size, release by "
        "explicit index, exit code.",
        [
            EXPECT_PROMPT,
            {"op": "loop", "times": 3, "steps": [
                {"op": "send", "message": chunk("loop")},
                {"op": "sleep_ms", "ms": 5, "jitter_ms": 5}]},
            {"op": "write_plan", "line_ending": "crlf", "chunk_size": 7,
             "messages": [chunk("crlf framed")]},
            {"op": "write_plan", "line_ending": "none", "messages": [chunk("no newline yet")]},
            {"op": "send_raw", "text": "",
             "note": "terminates the line left open by line_ending none"},
            reply_prompt(),
            {"op": "hold", "method": "session/prompt", "count": 2, "as": "h", "timeout_ms": 15000},
            {"op": "release", "as": "h", "order": [1, 0],
             "result": {"stopReason": "end_turn"}},
            {"op": "mark", "label": "before_exit"},
            {"op": "expect", "method": "session/prompt", "timeout_ms": 15000,
             "capture": {"last": "$.id"}},
            {"op": "reply", "to": "${last}", "result": {"stopReason": "refusal"}},
            {"op": "exit", "code": 7},
        ])


ALL = [
    normal_prompt(),
    fragmented_utf8_sticky(),
    out_of_order_replies(),
    duplicate_and_late_reply(),
    malformed_json_lines(),
    large_message("large_message", 2 * 1024 * 1024, 100000,
                  "A 2 MiB ASCII agent_message_chunk written in 64 KiB pieces, then a "
                  "100000-character CJK chunk (about 300 KB of UTF-8)."),
    large_message("large_message_8mb", 8 * 1024 * 1024, 10,
                  "An 8 MiB agent_message_chunk written in 64 KiB pieces (framing cost)."),
    crash_mid_stream("crash_mid_stream", "terminate"),
    crash_mid_stream("crash_mid_stream_av", "access_violation"),
    stderr_flood("stderr_flood", True,
                 "About 1 MB of newline-terminated stderr lines before the prompt result."),
    stderr_flood("stderr_flood_nonl", False,
                 "1 MiB of stderr without any newline before the prompt result."),
    cancel_honored(),
    agent_request_unknown_method(),
    early_update_after_session_new(),
    fixture_replay(),
    selftest_ops(),
]


def main():
    check = "--check" in sys.argv[1:]
    os.makedirs(OUT, exist_ok=True)
    stale = []
    for s in ALL:
        A.check_script(s)
        text = json.dumps(s, ensure_ascii=False, indent=2) + "\n"
        path = os.path.join(OUT, s["name"] + ".json")
        if check:
            try:
                with open(path, encoding="utf-8") as f:
                    if f.read() != text:
                        stale.append(path)
            except OSError:
                stale.append(path)
        else:
            with open(path, "w", encoding="utf-8", newline="\n") as f:
                f.write(text)
            print("wrote", os.path.relpath(path, REPO))
    if check:
        if stale:
            print("STALE:", *stale, sep="\n  ")
            sys.exit(1)
        print("scenarios up to date (%d files)" % len(ALL))


if __name__ == "__main__":
    main()

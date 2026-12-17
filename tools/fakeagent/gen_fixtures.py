#!/usr/bin/env python3
"""Writes Tests/fixtures/agents/<agent>/<version>/<case>.json (golden updates).

Only non-permission session/update shapes are collected here.  Every shape is
reconstructed from published documentation or from the agent's own source /
test code (the origin field names the file and lines); none was captured
from live traffic.  Session ids are the placeholder ${sid}; paths use ${WS}.

Fixture layout:
  source  : agent, version, origin, captured_from_live_traffic (false),
            reviewed_on, confidence (high | medium | low), confidence_note,
            notes
  messages: session/update notifications, sent in order by the
            fixture_replay scenario (op send_fixture)
  expect  : event_kinds -- the TAcpEvent kind names (AcpEventKindToString) the
            Delphi client should produce, in order; assert -- what a test may
            check (see ASSERT_FOR); pending_bug -- set when the current client
            is known to produce something else.

Confidence limits what a test may assert (README.md, "Fixtures"):
  high   -> event_kinds  (exact kinds, in order)
  medium -> event_kinds  (kinds come from the sessionUpdate tag defined in the
                          source; field values are illustrative and never
                          asserted)
  low    -> replay_only  (only that the replay completes; no assertion on
                          the delivered events)
"""
import json
import os
import sys

HERE = os.path.dirname(os.path.abspath(__file__))
REPO = os.path.dirname(os.path.dirname(HERE))
OUT = os.path.join(REPO, "Tests", "fixtures", "agents")
REVIEWED_ON = "2026-12-14"


def upd(update):
    return {"jsonrpc": "2.0", "method": "session/update",
            "params": {"sessionId": "${sid}", "update": update}}


# Strongest assertion a fixture of each confidence level may carry.
ASSERT_FOR = {"high": "event_kinds", "medium": "event_kinds", "low": "replay_only"}


def fixture(agent, version, case, origin, confidence, confidence_note, messages, kinds,
            notes="", pending_bug=None):
    if confidence not in ASSERT_FOR:
        raise ValueError("%s/%s/%s: unknown confidence %r" % (agent, version, case, confidence))
    src = {"agent": agent, "version": version, "origin": origin,
           "captured_from_live_traffic": False, "reviewed_on": REVIEWED_ON,
           "confidence": confidence, "confidence_note": confidence_note}
    if notes:
        src["notes"] = notes
    exp = {"event_kinds": kinds, "assert": ASSERT_FOR[confidence]}
    if pending_bug:
        exp["pending_bug"] = pending_bug
    return (agent, version, case, {"source": src, "messages": [upd(u) for u in messages], "expect": exp})


SPEC = "acp-spec"
SPEC_V = "6cfd016"
OC = "opencode-rs"
OC_V = "2e3ad81"

ALL = [
    fixture(
        SPEC, SPEC_V, "prompt_turn_updates",
        "agentclientprotocol/agent-client-protocol @6cfd016 docs/protocol/v1/prompt-turn.mdx "
        "(examples in sections 3-5: plan, agent_message_chunk, tool_call, tool_call_update x2, "
        "usage_update)",
        "high", "copied from the specification examples; sessionId replaced",
        [
            {"sessionUpdate": "plan", "entries": [
                {"content": "Check for syntax errors", "priority": "high", "status": "pending"},
                {"content": "Identify potential type issues", "priority": "medium", "status": "pending"},
                {"content": "Suggest improvements", "priority": "low", "status": "pending"}]},
            {"sessionUpdate": "agent_message_chunk", "messageId": "msg_agent_c42b9",
             "content": {"type": "text",
                         "text": "I'll analyze your code for potential issues. Let me examine it..."}},
            {"sessionUpdate": "tool_call", "toolCallId": "call_001",
             "title": "Analyzing Python code", "kind": "other", "status": "pending"},
            {"sessionUpdate": "tool_call_update", "toolCallId": "call_001", "status": "in_progress"},
            {"sessionUpdate": "tool_call_update", "toolCallId": "call_001", "status": "completed",
             "content": [{"type": "content", "content": {
                 "type": "text", "text": "Analysis complete:\n- No syntax errors found"}}]},
            {"sessionUpdate": "usage_update", "used": 53000, "size": 200000,
             "cost": {"amount": 0.045, "currency": "USD"}},
        ],
        ["plan", "agent_message_chunk", "tool_call", "tool_call_update", "tool_call_update",
         "usage_update"]),
    fixture(
        SPEC, SPEC_V, "available_commands_update",
        "agentclientprotocol/agent-client-protocol @6cfd016 docs/protocol/v1/slash-commands.mdx "
        "(first example)",
        "high", "copied from the specification example",
        [{"sessionUpdate": "available_commands_update", "availableCommands": [
            {"name": "web", "description": "Search the web for information",
             "input": {"hint": "query to search for"}},
            {"name": "test", "description": "Run tests for the current project"}]}],
        ["available_commands_update"]),
    fixture(
        SPEC, SPEC_V, "current_mode_update",
        "agentclientprotocol/agent-client-protocol @6cfd016 docs/protocol/v1/session-modes.mdx "
        "(current_mode_update example)",
        "high", "copied from the specification example",
        [{"sessionUpdate": "current_mode_update", "currentModeId": "code"}],
        ["current_mode_update"]),
    fixture(
        SPEC, SPEC_V, "user_message_chunk_replay",
        "agentclientprotocol/agent-client-protocol @6cfd016 docs/protocol/v1/session-setup.mdx "
        "(session/load replay example)",
        "high", "copied from the specification example",
        [{"sessionUpdate": "user_message_chunk", "messageId": "msg_user_8f7a1",
          "content": {"type": "text", "text": "What's the capital of France?"}},
         {"sessionUpdate": "agent_message_chunk", "messageId": "msg_agent_c42b9",
          "content": {"type": "text", "text": "The capital of France is Paris."}}],
        ["user_message_chunk", "agent_message_chunk"],
        notes="The current client reports user_message_chunk as an unknown event.",
        pending_bug="BUG-42"),
    fixture(
        OC, OC_V, "turn_tool_calls",
        "sst/opencode main 2e3ad81, packages/cli-rs/crates/acp: src/update.rs (serde shapes of "
        "Chunk, ToolCall, ToolCallUpdate) and tests/acp/prompt.rs (expected update sequence of a "
        "turn with reasoning, text and a shell tool call)",
        "medium", "reconstructed from source and the project's own test expectations; "
        "field values partly illustrative",
        [
            {"sessionUpdate": "agent_thought_chunk", "messageId": "msg_assistant:reasoning:0",
             "content": {"type": "text", "text": "think-1"}},
            {"sessionUpdate": "agent_message_chunk", "messageId": "msg_assistant",
             "content": {"type": "text", "text": "hello"}},
            {"sessionUpdate": "tool_call", "toolCallId": "call_ok", "name": "shell",
             "title": "shell", "kind": "execute", "status": "pending", "locations": []},
            {"sessionUpdate": "tool_call_update", "toolCallId": "call_ok", "status": "in_progress",
             "kind": "execute", "title": "printf done",
             "locations": [{"path": "${WS}/sub"}],
             "rawInput": {"command": "printf done", "workdir": "sub"}},
            {"sessionUpdate": "tool_call_update", "toolCallId": "call_ok", "status": "completed",
             "locations": [],
             "content": [{"type": "content", "content": {"type": "text", "text": "done"}}],
             "rawOutput": {"metadata": {"exit": 0}}},
            {"sessionUpdate": "tool_call_update", "toolCallId": "call_fail", "status": "failed",
             "locations": [],
             "content": [{"type": "content", "content": {"type": "text", "text": "not found"}}],
             "rawOutput": {"error": "not found"}},
        ],
        ["agent_thought_chunk", "agent_message_chunk", "tool_call", "tool_call_update",
         "tool_call_update", "tool_call_update"]),
    fixture(
        OC, OC_V, "usage_update_cost",
        "sst/opencode main 2e3ad81, packages/cli-rs/crates/acp/tests/acp/prompt.rs "
        "(usage_update assertion, about L178-L183)",
        "high", "literal value from the project's test",
        [{"sessionUpdate": "usage_update", "used": 171, "size": 200000,
          "cost": {"amount": 3.5, "currency": "USD"}}],
        ["usage_update"]),
    fixture(
        OC, OC_V, "available_commands_update",
        "sst/opencode main 2e3ad81, packages/cli-rs/crates/acp/tests/acp/prompt.rs "
        "(available_commands_update assertion, about L209-L220); tests/acp/session.rs shows it "
        "is sent right after the session/new response (see BUG-18)",
        "high", "literal value from the project's test",
        [{"sessionUpdate": "available_commands_update", "availableCommands": [
            {"name": "review", "description": "Review changes"},
            {"name": "compact", "description": "Compact the session"}]}],
        ["available_commands_update"]),
]


def main():
    check = "--check" in sys.argv[1:]
    stale = []
    for agent, version, case, body in ALL:
        d = os.path.join(OUT, agent, version)
        path = os.path.join(d, case + ".json")
        text = json.dumps(body, ensure_ascii=False, indent=2) + "\n"
        if check:
            try:
                with open(path, encoding="utf-8") as f:
                    if f.read() != text:
                        stale.append(path)
            except OSError:
                stale.append(path)
            continue
        os.makedirs(d, exist_ok=True)
        with open(path, "w", encoding="utf-8", newline="\n") as f:
            f.write(text)
        print("wrote", os.path.relpath(path, REPO))
    if check:
        expected = {os.path.normcase(os.path.join(OUT, a, v, c + ".json")) for a, v, c, _ in ALL}
        for root, _, files in os.walk(OUT):
            for name in files:
                path = os.path.join(root, name)
                if os.path.normcase(path) not in expected:
                    stale.append(path + " (not produced by this generator)")
        if stale:
            print("STALE:", *stale, sep="\n  ")
            sys.exit(1)
        print("fixtures up to date (%d files)" % len(ALL))


if __name__ == "__main__":
    main()

"""Shared helpers for FakeAgent v2 scenario scripts (Python side).

This module defines the parts of the script format that the Delphi
interpreter (Tests/Acp.Test.ScriptEngine.pas) must reproduce exactly and that
the Python tools in this folder (generators, validator) rely on:

* canonical JSON serialisation (byte offsets in ``write_plan.split_at`` refer
  to these bytes),
* template rendering (``${name}``, ``${req.id}``, ``${fill:N:TEXT}``),
* the splitmix64 generator used for session ids, jitter and random order,
* the small JSONPath subset used by ``capture``,
* the deep-subset match used by ``params_subset`` / ``expect_outcome``.

Script format summary (version 1)
---------------------------------
Top level: version, name, description, seed (default 1), profile
("spec-v1"), defaults, vars, steps, on_end ("wait_eof" | "exit").

defaults:
  initialize      "auto" | "manual"            (default auto)
  session_new     "auto" | "manual"            (default auto)
  session_prompt  "auto" | "manual"            (default manual)
  unknown_request "method_not_found" | "ignore" | "hang"   (default method_not_found)
  cancel          "honor" | "ignore"           (default honor)
  client_response "record"                     (only value)
  initialize_result  optional object that replaces the default result

A client request is routed to the script inbox only when its method is named
by some ``expect`` or ``hold`` step; ``initialize`` / ``session/new`` /
``session/prompt`` in auto mode are answered by the defaults; every other
request is an "unknown request".

Ops: expect, reply, send, request, write_plan, send_raw, send_fixture, hold,
release, duplicate_reply, sleep_ms, stderr, close_stdout, exit, crash, loop,
mark.  ``spawn`` and ``stop_reading`` are reserved and rejected at load time
as "not implemented".

Exit codes: 0 normal end, 2 bad arguments / bad script, 3 an expect or hold
failed with on_fail=exit, 4 script uses an op that is not implemented,
99 crash how=terminate; ``exit`` uses its own code.
"""

import base64
import json
import re

MASK64 = (1 << 64) - 1
GOLDEN = 0x9E3779B97F4A7C15
C1 = 0xBF58476D1CE4E5B9
C2 = 0x94D049BB133111EB
MISC_STREAM_XOR = 0x5DEECE66D

ACP_SCRIPT_VERSION = 1

IMPLEMENTED_OPS = {
    "expect", "reply", "send", "request", "write_plan", "send_raw",
    "send_fixture", "hold", "release", "duplicate_reply", "sleep_ms",
    "stderr", "close_stdout", "exit", "crash", "loop", "mark",
}
NOT_IMPLEMENTED_OPS = {"spawn", "stop_reading"}


class ScriptError(Exception):
    pass


class NotImplementedOp(ScriptError):
    pass


# --------------------------------------------------------------------------
# splitmix64
# --------------------------------------------------------------------------
class SplitMix64:
    def __init__(self, seed):
        self.state = seed & MASK64

    def next(self):
        self.state = (self.state + GOLDEN) & MASK64
        z = self.state
        z = ((z ^ (z >> 30)) * C1) & MASK64
        z = ((z ^ (z >> 27)) * C2) & MASK64
        return z ^ (z >> 31)

    def below(self, n):
        if n <= 0:
            return 0
        return self.next() % n


def session_id_for(seed, index):
    """Session id handed out by the index-th (1-based) auto session/new."""
    g = SplitMix64(seed)
    v = 0
    for _ in range(index):
        v = g.next()
    return "sess_%016x" % v


# --------------------------------------------------------------------------
# canonical JSON
# --------------------------------------------------------------------------
def canonical(value):
    """Compact JSON, document key order, raw UTF-8 for non-ASCII.

    Escapes exactly what Python's json module escapes with
    ensure_ascii=False: '"', '\\', \\b \\f \\n \\r \\t and other control
    characters below U+0020 as \\u00xx (lower-case hex)."""
    return json.dumps(value, ensure_ascii=False, separators=(",", ":"))


def canonical_bytes(value):
    return canonical(value).encode("utf-8")


# --------------------------------------------------------------------------
# templates
# --------------------------------------------------------------------------
_PLACEHOLDER = re.compile(r"\$\{([^}]*)\}")


def _lookup(name, variables):
    if name.startswith("fill:"):
        parts = name.split(":", 2)
        if len(parts) != 3 or not parts[1].isdigit():
            raise ScriptError("bad fill placeholder: ${%s}" % name)
        return parts[2] * int(parts[1])
    if name not in variables:
        raise ScriptError("undefined variable: ${%s}" % name)
    return variables[name]


def render(value, variables):
    """Return a new JSON value with placeholders in string values replaced."""
    if isinstance(value, dict):
        return {k: render(v, variables) for k, v in value.items()}
    if isinstance(value, list):
        return [render(v, variables) for v in value]
    if isinstance(value, str):
        m = _PLACEHOLDER.fullmatch(value)
        if m:
            return _lookup(m.group(1), variables)

        def repl(mm):
            v = _lookup(mm.group(1), variables)
            return v if isinstance(v, str) else canonical(v)

        return _PLACEHOLDER.sub(repl, value)
    return value


# --------------------------------------------------------------------------
# JSONPath subset: $, .name, [index]
# --------------------------------------------------------------------------
_PATH_TOKEN = re.compile(r"\.([A-Za-z_][A-Za-z0-9_\-]*)|\[(\d+)\]")


def json_path(root, path):
    """Returns (found, value)."""
    if not path.startswith("$"):
        raise ScriptError("JSONPath must start with $: " + path)
    pos = 1
    cur = root
    while pos < len(path):
        m = _PATH_TOKEN.match(path, pos)
        if not m:
            raise ScriptError("unsupported JSONPath: " + path)
        if m.group(1) is not None:
            if not isinstance(cur, dict) or m.group(1) not in cur:
                return False, None
            cur = cur[m.group(1)]
        else:
            idx = int(m.group(2))
            if not isinstance(cur, list) or idx >= len(cur):
                return False, None
            cur = cur[idx]
        pos = m.end()
    return True, cur


# --------------------------------------------------------------------------
# deep subset
# --------------------------------------------------------------------------
def is_subset(pattern, actual):
    if isinstance(pattern, dict):
        if not isinstance(actual, dict):
            return False
        return all(k in actual and is_subset(v, actual[k]) for k, v in pattern.items())
    if isinstance(pattern, list):
        if not isinstance(actual, list) or len(pattern) != len(actual):
            return False
        return all(is_subset(p, a) for p, a in zip(pattern, actual))
    if isinstance(pattern, bool) or isinstance(actual, bool):
        return pattern is actual
    if isinstance(pattern, (int, float)) and isinstance(actual, (int, float)):
        return float(pattern) == float(actual)
    return pattern == actual


def id_key(v):
    if isinstance(v, bool) or v is None:
        return None
    if isinstance(v, int):
        return "i:%d" % v
    if isinstance(v, str):
        return "s:" + v
    return None


# --------------------------------------------------------------------------
# write_plan
# --------------------------------------------------------------------------
LINE_ENDINGS = {"lf": b"\n", "crlf": b"\r\n", "cr": b"\r", "none": b""}


def plan_segments(message_bytes, step):
    """Turns rendered messages into the list of byte segments to write."""
    le = step.get("line_ending", "lf")
    if le not in LINE_ENDINGS:
        raise ScriptError("bad line_ending: %r" % le)
    join = step.get("join", "separate")
    if join not in ("separate", "sticky"):
        raise ScriptError("bad join: %r" % join)
    stream = b""
    boundaries = set()
    for mb in message_bytes:
        stream += mb + LINE_ENDINGS[le]
        if join == "separate":
            boundaries.add(len(stream))
    if "split_at" in step:
        for off in step["split_at"]:
            if not isinstance(off, int) or off <= 0 or off >= len(stream):
                raise ScriptError("split_at offset %r outside 1..%d" % (off, len(stream) - 1))
            boundaries.add(off)
    cs = step.get("chunk_size", 0)
    if cs:
        boundaries.update(range(cs, len(stream), cs))
    boundaries.discard(len(stream))
    cuts = [0] + sorted(b for b in boundaries if 0 < b < len(stream)) + [len(stream)]
    return [stream[cuts[i]:cuts[i + 1]] for i in range(len(cuts) - 1)]


def raw_bytes(step):
    if "bytes_b64" in step:
        data = base64.b64decode(step["bytes_b64"])
    elif "text" in step:
        data = step["text"].encode("utf-8")
    else:
        raise ScriptError("send_raw needs text or bytes_b64")
    if step.get("newline", True):
        data += b"\n"
    return data


# --------------------------------------------------------------------------
# load-time checks shared by the interpreter and the validator
# --------------------------------------------------------------------------
def iter_steps(steps, prefix=""):
    for i, st in enumerate(steps):
        label = st.get("id") or "#%s%d" % (prefix, i)
        yield label, st
        if st.get("op") == "loop":
            yield from iter_steps(st.get("steps", []), "%s%d." % (prefix, i))


def check_script(script):
    if script.get("version") != ACP_SCRIPT_VERSION:
        raise ScriptError("unsupported script version: %r" % script.get("version"))
    if not isinstance(script.get("steps"), list):
        raise ScriptError("steps must be an array")
    for label, st in iter_steps(script["steps"]):
        op = st.get("op")
        if op in NOT_IMPLEMENTED_OPS:
            raise NotImplementedOp("op %r is not implemented (step %s)" % (op, label))
        if op not in IMPLEMENTED_OPS:
            raise ScriptError("unknown op %r (step %s)" % (op, label))
        need = {"expect": ["method"], "reply": ["to"], "send": ["message"],
                "request": ["method"], "write_plan": ["messages"],
                "send_fixture": ["path"], "hold": ["method", "as"],
                "release": ["as"], "duplicate_reply": ["to"], "sleep_ms": ["ms"],
                "mark": ["label"], "loop": ["steps"]}.get(op, [])
        for k in need:
            if k not in st:
                raise ScriptError("step %s (%s) needs %r" % (label, op, k))


def scripted_methods(script):
    return {st["method"] for _, st in iter_steps(script["steps"])
            if st.get("op") in ("expect", "hold")}


DEFAULT_INITIALIZE_RESULT = {
    "protocolVersion": 1,
    "agentCapabilities": {
        "loadSession": False,
        "promptCapabilities": {"image": False, "audio": False, "embeddedContext": False},
        "mcpCapabilities": {"http": False, "sse": False},
    },
    "agentInfo": {"name": "FakeAgentV2", "version": "2.0.0-test"},
    "authMethods": [],
}

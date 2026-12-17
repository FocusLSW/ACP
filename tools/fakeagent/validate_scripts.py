#!/usr/bin/env python3
"""Schema check for FakeAgent v2 scenario scripts, golden fixtures and
FakeAgentV2 transcripts (Linux-side helper; NOT a Delphi test).

  python3 -I tools/fakeagent/validate_scripts.py [--schema=PATH | --schema PATH]
          [--scenarios=DIR] [--fixtures=AGENTS_DIR] [--transcript=FILE.jsonl]...

--fixtures takes the folder that holds <agent>/<version>/<case>.json
(default Tests/fixtures/agents).

The ACP JSON schema is NOT part of this repository. Pass the path of a local
copy with --schema, or set the ACP_SCHEMA_JSON environment variable. Where to
get it (URL, commit, SHA-256, licence) is described in tools/fakeagent/README.md.
Without a schema the script falls back to minimal structural checks
(JSON-RPC envelope and a few required fields) and says so loudly: in that
mode "ok" does NOT mean "valid against the ACP schema", and intent=invalid
messages that the structural checks cannot reject are reported NOT-CHECKED.

What it does
  * Renders every agent->client message that a scenario can emit (send,
    write_plan, request, reply, release, duplicate_reply with result, send_raw,
    the default initialize / session/new / auto-prompt answers) with sample
    values for captured variables, and validates it against the official ACP
    v1 JSON schema (given with --schema / ACP_SCHEMA_JSON) using the
    `jsonschema` package (Draft 2020-12).
  * intent != "invalid" messages must validate; intent == "invalid" messages
    must FAIL (parse error, wrong envelope or schema error), otherwise the
    script itself is wrong.  send_raw without an intent is reported as
    "not checked".
  * Every fixture under Tests/fixtures/agents/<agent>/<version>/<case>.json:
    the `source` block must be complete, captured_from_live_traffic must be
    false, expect.assert must not be stronger than source.confidence allows,
    strings must not contain machine paths, and every message must
    validate.
  * --transcript: re-assembles the a2c byte stream of a transcript written by
    FakeAgentV2.exe and validates every complete line
    by shape (no method context is available there).

Exit code 0 when every check passed, 1 otherwise, 2 on usage errors.
If a schema is given but the jsonschema package is missing, or the schema
file cannot be read, the script stops with exit code 2; it does not silently
fall back to the weaker check.
"""
import hashlib
import base64
import glob
import json
import os
import re
import sys

HERE = os.path.dirname(os.path.abspath(__file__))
sys.path.insert(0, HERE)
import acpscript as A  # noqa: E402

REPO = os.path.dirname(os.path.dirname(HERE))

SCHEMA_ENV = "ACP_SCHEMA_JSON"
# The schema file this repository's scenarios were last checked against
# (see tools/fakeagent/README.md). Another file is accepted with a warning.
PINNED_SCHEMA_SHA256 = "20733502ca057586f264ace225f4ce8145fbf2ad7eeef7634cdd09bc86223fd2"

RESULT_DEF = {
    "initialize": "InitializeResponse",
    "authenticate": "AuthenticateResponse",
    "session/new": "NewSessionResponse",
    "session/load": "LoadSessionResponse",
    "session/prompt": "PromptResponse",
    "session/set_mode": "SetSessionModeResponse",
    "session/set_config_option": "SetSessionConfigOptionResponse",
}
REQUEST_DEF = {
    "session/request_permission": "RequestPermissionRequest",
    "fs/read_text_file": "ReadTextFileRequest",
    "fs/write_text_file": "WriteTextFileRequest",
    "terminal/create": "CreateTerminalRequest",
}
NOTIFICATION_DEF = {"session/update": "SessionNotification"}

# Strongest assertion per fixture confidence (see gen_fixtures.ASSERT_FOR and
# README.md, "Fixtures"); replay_only < event_kinds.
FIXTURE_ASSERT_FOR = {"high": "event_kinds", "medium": "event_kinds", "low": "replay_only"}
FIXTURE_ASSERT_RANK = {"replay_only": 0, "event_kinds": 1}
MACHINE_PATH = re.compile(r"([A-Za-z]:\\\\?Users|/home/|/Users/|C:\\\\Windows|AppData)", re.I)


class Validator:
    """Full check against the ACP v1 JSON schema."""
    full_schema = True

    def __init__(self, schema_path):
        try:
            import jsonschema
            from referencing import Registry, Resource
        except ImportError:
            sys.stderr.write("validate_scripts.py: --schema needs the 'jsonschema' package (>= 4.18).\n")
            sys.exit(2)
        with open(schema_path, encoding="utf-8") as f:
            root = json.load(f)
        self.defs = root["$defs"]
        res = Resource.from_contents(root)
        self.registry = Registry().with_resource("urn:acp-v1", res)
        self.cls = jsonschema.validators.validator_for(root)
        self.cache = {}

    def errors(self, defname, instance):
        if defname not in self.defs:
            return ["schema has no $defs/" + defname]
        v = self.cache.get(defname)
        if v is None:
            v = self.cls({"$ref": "urn:acp-v1#/$defs/" + defname}, registry=self.registry)
            self.cache[defname] = v
        return ["at %s: %s" % (list(e.absolute_path), e.message[:200])
                for e in v.iter_errors(instance)]

    def check_message(self, msg, method_hint=None):
        """Returns (checked_against, errors)."""
        if not isinstance(msg, dict):
            return "envelope", ["message is not a JSON object"]
        errs = []
        if msg.get("jsonrpc") != "2.0":
            errs.append('jsonrpc must be "2.0"')
        has_id = "id" in msg
        if "method" in msg:
            method = msg["method"]
            if has_id:
                env = "AgentRequest"
                d = REQUEST_DEF.get(method)
            else:
                env = "AgentNotification"
                d = NOTIFICATION_DEF.get(method)
            errs += self.errors(env, msg)
            if d is None:
                return env, errs + ["no schema mapping for agent->client method %r" % method]
            if "params" not in msg:
                return d, errs + ["params missing"]
            return d, errs + self.errors(d, msg["params"])
        if not has_id:
            return "envelope", errs + ["neither method nor id"]
        errs += self.errors("AgentResponse", msg)
        if "error" in msg:
            return "Error", errs + self.errors("Error", msg["error"])
        if "result" not in msg:
            return "envelope", errs + ["response without result or error"]
        d = RESULT_DEF.get(method_hint) if method_hint else None
        if d is None:
            d = guess_result_def(msg["result"])
        if d is None:
            return "AgentResponse", errs + ["cannot tell which method this result answers"]
        return d, errs + self.errors(d, msg["result"])


def guess_result_def(result):
    if isinstance(result, dict):
        if "protocolVersion" in result:
            return "InitializeResponse"
        if "stopReason" in result:
            return "PromptResponse"
        if "sessionId" in result:
            return "NewSessionResponse"
    return None


STOP_REASONS = {"end_turn", "max_tokens", "max_turn_requests", "refusal", "cancelled"}
# sessionUpdate kind -> fields that must be present in the update object.
UPDATE_REQUIRED = {
    "agent_message_chunk": ("content",),
    "user_message_chunk": ("content",),
    "agent_thought_chunk": ("content",),
    "tool_call": ("toolCallId", "title"),
    "tool_call_update": ("toolCallId",),
    "plan": ("entries",),
    "available_commands_update": ("availableCommands",),
    "current_mode_update": ("currentModeId",),
    "usage_update": ("used", "size"),
}


class StructuralValidator:
    """Fallback used when no schema is available: JSON-RPC envelope plus a few
    required fields. Much weaker than the schema; see the module docstring."""
    full_schema = False

    def check_message(self, msg, method_hint=None):
        if not isinstance(msg, dict):
            return "envelope", ["message is not a JSON object"]
        errs = []
        if msg.get("jsonrpc") != "2.0":
            errs.append('jsonrpc must be "2.0"')
        if "method" in msg:
            if not isinstance(msg["method"], str):
                return "envelope", errs + ["method is not a string"]
            if "id" in msg and not isinstance(msg["id"], (int, str)):
                errs.append("id must be a number or a string")
            params = msg.get("params")
            if msg["method"] == "session/update":
                if not isinstance(params, dict):
                    return "session/update (structural)", errs + ["params missing or not an object"]
                if not isinstance(params.get("sessionId"), str):
                    errs.append("params.sessionId missing or not a string")
                u = params.get("update")
                if not isinstance(u, dict) or not isinstance(u.get("sessionUpdate"), str):
                    return "session/update (structural)", errs + ["params.update.sessionUpdate missing"]
                for field in UPDATE_REQUIRED.get(u["sessionUpdate"], ()):
                    if field not in u:
                        errs.append("update.%s missing for %s" % (field, u["sessionUpdate"]))
                if u["sessionUpdate"] == "usage_update":
                    for field in ("used", "size"):
                        if field in u and not isinstance(u[field], int):
                            errs.append("update.%s is not an integer" % field)
                return "session/update (structural)", errs
            if params is not None and not isinstance(params, dict):
                errs.append("params is not an object")
            return "request/notification (structural)", errs
        if "id" not in msg:
            return "envelope", errs + ["neither method nor id"]
        if "error" in msg:
            e = msg["error"]
            if not isinstance(e, dict) or not isinstance(e.get("code"), int) \
                    or not isinstance(e.get("message"), str):
                errs.append("error must be an object with integer code and string message")
            return "Error (structural)", errs
        if "result" not in msg:
            return "envelope", errs + ["response without result or error"]
        r = msg["result"]
        method = method_hint
        if method is None:
            d = guess_result_def(r)
            method = {"InitializeResponse": "initialize", "PromptResponse": "session/prompt",
                      "NewSessionResponse": "session/new"}.get(d)
        if method in ("initialize", "session/prompt", "session/new") and not isinstance(r, dict):
            return "result (structural)", errs + ["result is not an object"]
        if method == "initialize" and not isinstance(r.get("protocolVersion"), int):
            errs.append("result.protocolVersion missing or not an integer")
        elif method == "session/prompt" and r.get("stopReason") not in STOP_REASONS:
            errs.append("result.stopReason missing or not one of %s" % sorted(STOP_REASONS))
        elif method == "session/new" and not isinstance(r.get("sessionId"), str):
            errs.append("result.sessionId missing or not a string")
        return "result (structural)", errs


class Report:
    def __init__(self):
        self.lines = []
        self.fail = 0
        self.ok = 0
        self.unchecked = 0

    def add(self, status, text, details=()):
        self.lines.append("[%s] %s" % (status, text))
        for d in list(details)[:4]:
            self.lines.append("      - " + d)
        if status in ("FAIL", "UNEXPECTED"):
            self.fail += 1
        elif status == "NOT-CHECKED":
            self.unchecked += 1
        else:
            self.ok += 1


def sample_vars(script, extra):
    seed = script.get("seed", 1)
    v = {"sid": A.session_id_for(seed, 1), "req.id": 3}
    v.update(script.get("vars", {}))
    methods = {}
    next_id = 101
    for _, st in A.iter_steps(script["steps"]):
        for name, path in ((st.get("capture") or {}).items()):
            if path == "$.id":
                v[name] = next_id
                next_id += 1
                methods[name] = st.get("method")
            else:
                v[name] = "sample-" + name
        aw = st.get("await_response") or {}
        for name in (aw.get("capture") or {}):
            v[name] = "sample-" + name
    v.update(extra)
    return v, methods


def method_of_to(to, methods):
    m = re.fullmatch(r"\$\{([^}]+)\}", to) if isinstance(to, str) else None
    return methods.get(m.group(1)) if m else None


def emitted(script, variables, methods, fixture_sample):
    """Yields (label, intent, kind, payload, method_hint).

    kind = "json" (payload is a rendered JSON value) or "bytes".  A step may
    carry "answers": "<client method>" to name the request a raw response
    answers, so the matching result schema is used."""
    d = script.get("defaults", {})
    if d.get("initialize", "auto") == "auto":
        yield ("default:initialize", "valid", "json",
               {"jsonrpc": "2.0", "id": 1,
                "result": d.get("initialize_result", A.DEFAULT_INITIALIZE_RESULT)}, "initialize")
    if d.get("session_new", "auto") == "auto":
        yield ("default:session_new", "valid", "json",
               {"jsonrpc": "2.0", "id": 2, "result": {"sessionId": variables["sid"]}}, "session/new")
    if d.get("unknown_request", "method_not_found") == "method_not_found":
        yield ("default:unknown_request", "valid", "json",
               {"jsonrpc": "2.0", "id": 9, "error": {"code": -32601,
                                                     "message": "Method not found: x"}}, None)
    if d.get("cancel", "honor") == "honor" or d.get("session_prompt") == "auto":
        yield ("default:prompt_result", "valid", "json",
               {"jsonrpc": "2.0", "id": 3, "result": {"stopReason": "cancelled"}}, "session/prompt")
    if d.get("session_prompt", "manual") == "auto":
        for u in ({"sessionUpdate": "agent_message_chunk", "content": {"type": "text", "text": "ok"}},
                  {"sessionUpdate": "usage_update", "used": 10, "size": 200000}):
            yield ("default:session_prompt", "valid", "json",
                   {"jsonrpc": "2.0", "method": "session/update",
                    "params": {"sessionId": variables["sid"], "update": u}}, None)

    def R(x):
        return A.render(x, variables)

    for label, st in A.iter_steps(script["steps"]):
        op = st["op"]
        intent = st.get("intent", "valid")
        if op == "send":
            yield label, intent, "json", R(st["message"]), None
        elif op == "write_plan":
            for i, m in enumerate(st["messages"]):
                hint = method_of_to(m.get("id"), methods) if isinstance(m, dict) else None
                yield "%s[%d]" % (label, i), intent, "json", R(m), hint
        elif op == "request":
            msg = {"jsonrpc": "2.0", "id": R(st.get("id", 1000)), "method": st["method"]}
            if "params" in st:
                msg["params"] = R(st["params"])
            yield label, intent, "json", msg, None
        elif op in ("reply", "duplicate_reply") and ("result" in st or "error" in st):
            msg = {"jsonrpc": "2.0", "id": R(st["to"])}
            if "error" in st:
                msg["error"] = R(st["error"])
            else:
                msg["result"] = R(st["result"])
            yield label, intent, "json", msg, method_of_to(st["to"], methods)
        elif op == "reply":
            yield label, intent, "json", {"jsonrpc": "2.0", "id": R(st["to"]), "result": {}}, \
                method_of_to(st["to"], methods)
        elif op == "release":
            hold_method = None
            for _, h in A.iter_steps(script["steps"]):
                if h.get("op") == "hold" and h.get("as") == st["as"]:
                    hold_method = h["method"]
            items = []
            for key in ("results", "errors"):
                for i, r in enumerate(st.get(key, [])):
                    items.append(("%s.%s[%d]" % (label, key, i), key[:-1], r))
            for key in ("result", "error"):
                if key in st:
                    items.append(("%s.%s" % (label, key), key, st[key]))
            for lab, field, val in items:
                yield lab, intent, "json", {"jsonrpc": "2.0", "id": 7, field: R(val)}, hold_method
        elif op == "send_raw":
            yield (label, intent if "intent" in st else None, "bytes", A.raw_bytes(st),
                   st.get("answers"))
        elif op == "send_fixture":
            if fixture_sample:
                with open(fixture_sample, encoding="utf-8") as f:
                    fx = json.load(f)
                for i, m in enumerate(fx["messages"]):
                    yield "%s[%d]" % (label, i), intent, "json", R(m), None


def check_scenario(val, rep, path, extra_vars, fixture_sample):
    name = os.path.relpath(path, REPO)
    try:
        with open(path, encoding="utf-8") as f:
            script = json.load(f)
        A.check_script(script)
    except (A.ScriptError, ValueError) as e:
        rep.add("FAIL", "%s: cannot load: %s" % (name, e))
        return
    variables, methods = sample_vars(script, extra_vars)
    for label, intent, kind, payload, hint in emitted(script, variables, methods, fixture_sample):
        where = "%s %s" % (name, label)
        if kind == "bytes":
            data = payload
            if data.endswith(b"\n"):
                data = data[:-1]
            try:
                msg = json.loads(data.decode("utf-8"))
                parse_err = None
                if data.startswith(b"\xef\xbb\xbf"):
                    parse_err = "line starts with a UTF-8 BOM"
            except (UnicodeDecodeError, ValueError) as e:
                msg, parse_err = None, "not parseable: %s" % str(e)[:80]
            if intent is None:
                rep.add("NOT-CHECKED", "%s: send_raw without intent (%d bytes)" % (where, len(payload)))
                continue
            if parse_err:
                defn, errs = "parse", [parse_err]
            else:
                defn, errs = val.check_message(msg, hint)
        else:
            defn, errs = val.check_message(payload, hint)
        if intent == "invalid":
            if errs:
                rep.add("OK", "%s: intent=invalid, rejected as expected (%s)" % (where, defn), errs[:1])
            elif not val.full_schema:
                rep.add("NOT-CHECKED", "%s: intent=invalid, not rejected by the structural "
                        "checks (needs the schema)" % where)
            else:
                rep.add("UNEXPECTED", "%s: intent=invalid but the message is VALID (%s)" % (where, defn))
        else:
            if errs:
                rep.add("FAIL", "%s: INVALID against %s" % (where, defn), errs)
            else:
                rep.add("OK", "%s: valid (%s)" % (where, defn))


def walk_strings(v):
    if isinstance(v, dict):
        for x in v.values():
            yield from walk_strings(x)
    elif isinstance(v, list):
        for x in v:
            yield from walk_strings(x)
    elif isinstance(v, str):
        yield v


def check_fixture(val, rep, path, extra_vars, fx_dir):
    name = os.path.relpath(path, REPO)
    try:
        with open(path, encoding="utf-8") as f:
            fx = json.load(f)
    except ValueError as e:
        rep.add("FAIL", "%s: not JSON: %s" % (name, e))
        return
    src = fx.get("source") or {}
    missing = [k for k in ("agent", "version", "origin", "captured_from_live_traffic", "reviewed_on")
               if k not in src]
    if missing:
        rep.add("FAIL", "%s: source block missing %s" % (name, missing))
    elif src["captured_from_live_traffic"] is not False:
        rep.add("FAIL", "%s: captured_from_live_traffic must be false" % name)
    else:
        rep.add("OK", "%s: source block complete (%s %s)" % (name, src["agent"], src["version"]))
    conf = src.get("confidence")
    exp = fx.get("expect") or {}
    allowed = FIXTURE_ASSERT_FOR.get(conf)
    if allowed is None:
        rep.add("FAIL", "%s: source.confidence must be one of %s, got %r"
                % (name, sorted(FIXTURE_ASSERT_FOR), conf))
    elif not src.get("confidence_note"):
        rep.add("FAIL", "%s: source.confidence_note is missing" % name)
    elif exp.get("assert") not in FIXTURE_ASSERT_RANK:
        rep.add("FAIL", "%s: expect.assert must be one of %s, got %r"
                % (name, sorted(FIXTURE_ASSERT_RANK), exp.get("assert")))
    elif FIXTURE_ASSERT_RANK[exp["assert"]] > FIXTURE_ASSERT_RANK[allowed]:
        rep.add("FAIL", "%s: expect.assert %r is stronger than confidence %r allows (%r)"
                % (name, exp["assert"], conf, allowed))
    else:
        rep.add("OK", "%s: confidence %s, assert %s" % (name, conf, exp["assert"]))
    parts = os.path.relpath(path, fx_dir).split(os.sep)
    if len(parts) == 3 and (parts[0] != src.get("agent") or parts[1] != src.get("version")):
        rep.add("FAIL", "%s: directory does not match source.agent/version" % name)
    leaks = [s for s in walk_strings(fx.get("messages")) if MACHINE_PATH.search(s)]
    if leaks:
        rep.add("FAIL", "%s: looks like a machine path: %r" % (name, leaks[0][:80]))
    if any(m.get("method") == "session/request_permission" for m in fx.get("messages", [])
           if isinstance(m, dict)):
        rep.add("FAIL", "%s: permission requests do not belong in the public fixture set" % name)
    variables = {"sid": "sess_fixture0000000", "req.id": 3}
    variables.update(extra_vars)
    for i, m in enumerate(fx.get("messages", [])):
        try:
            rendered = A.render(m, variables)
        except A.ScriptError as e:
            rep.add("FAIL", "%s messages[%d]: %s" % (name, i, e))
            continue
        defn, errs = val.check_message(rendered)
        if errs:
            rep.add("FAIL", "%s messages[%d]: INVALID against %s" % (name, i, defn), errs)
        else:
            rep.add("OK", "%s messages[%d]: valid (%s)" % (name, i, defn))


def check_transcript(val, rep, path):
    name = os.path.relpath(path, REPO) if path.startswith(REPO) else path
    stream = b""
    with open(path, encoding="utf-8") as f:
        for n, line in enumerate(f, 1):
            line = line.strip()
            if not line:
                continue
            try:
                rec = json.loads(line)
            except ValueError:
                rep.add("FAIL", "%s line %d: transcript line is not JSON" % (name, n))
                continue
            if rec.get("dir") == "a2c":
                if rec.get("truncated"):
                    rep.add("NOT-CHECKED", "%s line %d: a2c segment truncated in transcript (%d bytes)"
                            % (name, n, rec.get("bytes_len", 0)))
                    stream = b""
                    continue
                stream += base64.b64decode(rec.get("bytes_b64", ""))
            elif rec.get("dir") == "verdict":
                st = "OK" if rec.get("ok") else "FAIL"
                rep.add(st, "%s line %d: verdict %s step %s" % (name, n, rec.get("check"), rec.get("step")))
    for i, raw in enumerate(stream.split(b"\n")):
        raw = raw.rstrip(b"\r")
        if not raw:
            continue
        try:
            msg = json.loads(raw.decode("utf-8"))
        except (UnicodeDecodeError, ValueError):
            rep.add("NOT-CHECKED", "%s a2c line %d: not JSON (fault injection?)" % (name, i))
            continue
        defn, errs = val.check_message(msg)
        if errs:
            rep.add("NOT-CHECKED" if "cannot tell" in " ".join(errs) else "FAIL",
                    "%s a2c line %d: %s" % (name, i, defn), errs)
        else:
            rep.add("OK", "%s a2c line %d: valid (%s)" % (name, i, defn))


def self_check(val, rep):
    """Proves the checker is not vacuous: known-bad messages must be rejected."""
    def upd(u):
        return {"jsonrpc": "2.0", "method": "session/update",
                "params": {"sessionId": "s1", "update": u}}
    cases = [
        ("legacy FakeAgent usage_update without used/size (BUG-34)", False,
         upd({"sessionUpdate": "usage_update"}), None),
        ("agent_message_chunk without content", False,
         upd({"sessionUpdate": "agent_message_chunk"}), None),
        ("prompt result with unknown stopReason", False,
         {"jsonrpc": "2.0", "id": 3, "result": {"stopReason": "done"}}, "session/prompt"),
        ("usage_update with used/size (fixed FakeAgent shape)", True,
         upd({"sessionUpdate": "usage_update", "used": 110, "size": 200000}), None),
    ]
    for label, should_pass, msg, hint in cases:
        defn, errs = val.check_message(msg, hint)
        if (not errs) == should_pass:
            rep.add("OK", "self-check: %s -> %s" % (label, "valid" if not errs else "rejected"))
        else:
            rep.add("FAIL", "self-check: %s -> checker gave the wrong answer" % label, errs)


def main(argv):
    schema = os.environ.get(SCHEMA_ENV, "").strip() or None
    scen_dir = os.path.join(REPO, "Tests", "scenarios")
    fx_dir = os.path.join(REPO, "Tests", "fixtures", "agents")
    transcripts = []
    argv = list(argv)
    while argv:
        a = argv.pop(0)
        if a == "--schema":
            if not argv:
                sys.stderr.write("--schema needs a path\n")
                return 2
            schema = argv.pop(0)
        elif a.startswith("--schema="):
            schema = a.split("=", 1)[1]
        elif a.startswith("--scenarios="):
            scen_dir = a.split("=", 1)[1]
        elif a.startswith("--fixtures="):
            fx_dir = a.split("=", 1)[1]
        elif a.startswith("--transcript="):
            transcripts.append(a.split("=", 1)[1])
        else:
            sys.stderr.write("unknown argument %s\n" % a)
            return 2
    if schema:
        if not os.path.isfile(schema):
            sys.stderr.write("schema file not found: %s\n" % schema)
            return 2
        with open(schema, "rb") as f:
            digest = hashlib.sha256(f.read()).hexdigest()
        val = Validator(schema)
        print("schema: %s (sha256 %s; jsonschema %s, Draft 2020-12 via $defs refs)" % (
            schema, digest, __import__("importlib.metadata").metadata.version("jsonschema")))
        if digest != PINNED_SCHEMA_SHA256:
            print("WARNING: this is not the schema file the scenarios were last checked against "
                  "(expected sha256 %s); see tools/fakeagent/README.md" % PINNED_SCHEMA_SHA256)
    else:
        val = StructuralValidator()
        print("=" * 72)
        print("NOTE: full ACP JSON-schema validation was NOT performed.")
        print("      No --schema PATH and no %s; only minimal structural checks" % SCHEMA_ENV)
        print("      (JSON-RPC envelope and a few required fields) are run.")
        print("      See tools/fakeagent/README.md for where to get the schema.")
        print("=" * 72)
    rep = Report()
    self_check(val, rep)
    fixtures = sorted(glob.glob(os.path.join(fx_dir, "*", "*", "*.json")))
    extra = {"WS": "C:\\ws", "OUTSIDE": "C:\\outside"}
    fixture_sample = fixtures[0] if fixtures else None
    scenarios = sorted(glob.glob(os.path.join(scen_dir, "*.json")))
    # A wrong --scenarios/--fixtures path must not look like a clean run.
    if not scenarios:
        rep.add("FAIL", "no scenario scripts found in %s" % scen_dir)
    if not fixtures:
        rep.add("FAIL", "no fixtures found in %s (expected <agent>/<version>/<case>.json)" % fx_dir)
    for p in scenarios:
        check_scenario(val, rep, p, extra, fixture_sample)
    for p in fixtures:
        check_fixture(val, rep, p, extra, fx_dir)
    for p in transcripts:
        check_transcript(val, rep, p)
    print("\n".join(rep.lines))
    if not val.full_schema:
        print("\nNOTE: full ACP JSON-schema validation was NOT performed (structural checks only).")
    mode = "full ACP schema" if val.full_schema else "STRUCTURAL ONLY - full schema validation NOT performed"
    print("\nSUMMARY: ok=%d fail=%d not_checked=%d (%s)" % (rep.ok, rep.fail, rep.unchecked, mode))
    return 1 if rep.fail else 0


if __name__ == "__main__":
    sys.exit(main(sys.argv[1:]))

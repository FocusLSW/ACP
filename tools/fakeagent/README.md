# tools/fakeagent - helpers for FakeAgent v2 scenarios

These Python scripts support the scripted fake agent used by the Delphi test
suite (`Tests/FakeAgentV2.dpr`, `Tests/Acp.Test.ScriptEngine.pas`,
`Tests/Acp.Tests.FakeAgentV2.pas`). They need Python 3.8+; run them with
`python3 -I` from the repository root.

| Script | What it does |
|---|---|
| `acpscript.py` | Shared definition of the script format (rendering, canonical JSON, session ids). |
| `gen_scenarios.py` | Writes `Tests/scenarios/*.json`. `--check` fails when a file is out of date. |
| `gen_fixtures.py` | Writes `Tests/fixtures/agents/<agent>/<version>/*.json`. `--check` also fails on files it does not produce. |
| `validate_scripts.py` | Checks every message a scenario or fixture can send against the ACP JSON schema (see below). |

## What these results do and do not show

None of these scripts compiles or runs Delphi code.

- `gen_scenarios.py --check` / `gen_fixtures.py --check` show only that the
  committed JSON files are what the generators produce.
- `validate_scripts.py` shows that the scenario and fixture messages match the
  ACP schema (or, without a schema, only basic JSON-RPC structure).
- Delphi client behaviour is tested only by `AcpTestSuite.exe` (FA2-* tests),
  for example through `tools/windows/validate.cmd`.

## ACP JSON schema (not stored in this repository)

`validate_scripts.py` validates against the official Agent Client Protocol v1
schema. The file is third-party and is deliberately not committed here.

| | |
|---|---|
| Repository | https://github.com/agentclientprotocol/agent-client-protocol |
| File | `schema/v1/schema.json` |
| Commit | `6cfd016aa671d049c7ae35a0354f09b68168050c` (release 1.25.0) |
| Raw URL | https://raw.githubusercontent.com/agentclientprotocol/agent-client-protocol/6cfd016aa671d049c7ae35a0354f09b68168050c/schema/v1/schema.json |
| SHA-256 | `20733502ca057586f264ace225f4ce8145fbf2ad7eeef7634cdd09bc86223fd2` |
| Licence | Apache License 2.0 according to the upstream repository's `LICENSE` file. Check that file at the commit above before copying the schema anywhere; do not commit it to this repository. |

Getting it (any of these), then checking the hash:

```
git clone https://github.com/agentclientprotocol/agent-client-protocol acp-spec
git -C acp-spec checkout 6cfd016aa671d049c7ae35a0354f09b68168050c
sha256sum acp-spec/schema/v1/schema.json        # Windows: certutil -hashfile <file> SHA256
```

Using it:

```
python3 -I tools/fakeagent/validate_scripts.py --schema <path>/schema.json
# or
ACP_SCHEMA_JSON=<path>/schema.json python3 -I tools/fakeagent/validate_scripts.py
```

`validate_scripts.py` prints the schema's SHA-256 and warns when it is not the
file above. It needs the `jsonschema` package (>= 4.18) only when a schema is
given.

Without `--schema` / `ACP_SCHEMA_JSON` the script still runs, but only minimal
structural checks (JSON-RPC envelope, `session/update` shape, a few required
fields, prompt stop reasons). It prints a banner and a summary line saying
that full schema validation was NOT performed; messages marked
`intent: invalid` that the structural checks cannot reject are reported as
NOT-CHECKED rather than OK.

## Test data folder used by the Delphi tests

The FA2-* tests read `Tests\scenarios` and `Tests\fixtures` from the folder
that the test runner resolves (see `Tests/Acp.TestFramework.pas`):
`--data-dir=<repo>\Tests`, else the `ACP_TEST_DATA` environment variable,
else the nearest `<folder>\Tests\scenarios` above the executable. When none is
found the tests are reported SKIP with a message starting with
`test data not found`. The Windows validation kit always passes `--data-dir`.

## Fixtures

Fixtures are reconstructed from published documentation or an agent's own
source or tests (each file's `source.origin` names where); none was captured
from live traffic. Permission requests are not part of the public fixture set
and `validate_scripts.py` rejects them.

Each fixture states how far it can be trusted:

| `source.confidence` | Meaning | `expect.assert` | What FA2-S12 / FA2-P04 check |
|---|---|---|---|
| `high` | Copied from a specification example or a literal value in the agent's own tests. | `event_kinds` | The client delivers exactly the listed event kinds, in order. |
| `medium` | Reconstructed from the agent's source and tests; field values are partly illustrative. | `event_kinds` | Only the event kinds (taken from the `sessionUpdate` tag, which the source defines). Field values are never asserted. |
| `low` | Unverified shape. | `replay_only` | Only that the replay completes with `end_turn`; nothing about the delivered events. |

`source.confidence_note` says why. `gen_fixtures.py` and `validate_scripts.py`
reject a fixture whose `expect.assert` is stronger than its confidence allows,
and the Delphi test refuses one as well. A `low` fixture must never be used
for a stronger assertion; raise its confidence first, with a better source.

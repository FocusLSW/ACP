# tools/model - interleaving model of the peer lifetime

`peer_lifetime.py` explores every interleaving of N caller threads and one
Stop thread over a model of `TAcpAgent.Stop` and the calls that use the
JSON-RPC peer, before and after the fix in `ACP/Acp.Session.pas`. It checks
use after free, nil dereference, freed exactly once, no deadlock and a
defined outcome for every call, and it checks that the model detects the
defect before the fix and two deliberately broken versions of the fix.

It is a model written by reading the Pascal source. It is not a test of the
compiled code; a mistake in transcribing the code into the model is not
detected. Compiled-code evidence comes only from the PSL tests on Windows.

```
python3 -I tools/model/peer_lifetime.py --callers 3
```

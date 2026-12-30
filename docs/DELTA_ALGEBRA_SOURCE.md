# Isolated native delta-state CRDT algebra

This source kit packages the local Elixir PN-counter, add-wins set and
compressed causal context, together with the boundary regression suite and
the independent literal event-history oracle. It does not package or verify
a networked Helix cluster, a distributed transaction service, or a transport.

Use Elixir 1.15.8 and Erlang/OTP 25.3 as in the hosted CI.

```sh
elixir scripts/verify_delta_source.exs
python3 scripts/package_delta_source.py /tmp/helix-delta-source.tar
```

The isolated verifier starts ExUnit, loads only the four pure library modules
from its own extracted directory, and runs the same native tests as the
repository's standard suite. It does not start the application or download
dependencies. The source-only tar contains the MIT license, this guide,
explicit source paths and SHA-256 manifest. Repack an extracted copy to
obtain identical bytes. Hosted CI checks the manifest and performs this
relocated reproduction before executing the isolated tests.

The tests cover positive integer counter mutations, both signs and replica
coordinates, pending mutations preserved across incoming merges, replacement
adds that retire old observed dots, concurrent add-wins, sparse context
allocation without claiming missing events, and 7,225 finite two-replica
set histories against a literal event-set reference plus 81 signed counter
histories. These are bounded mathematical and behavioral checks, not a
claim about network delivery or fault-tolerant production operation.

The [native browser explorer](https://aneesh495.github.io/helix/) displays
81 counter join receipts and eight set delivery scenarios captured from the
same Elixir modules. It is a precomputed local example, not a live cluster.

# Local consensus integrity diagnostics

All inbound PreAccept and Accept requests must name a configured peer and
a ballot owned by that peer, with a nonnegative instance sequence owned by
a member. A recovery coordinator may operate on another member's instance.
Invalid phase requests are ignored before mutating the instance or conflict
index. This is fixed-membership identity/shape checking, not authentication.

Learned commit messages still preserve the first finalized triple (command,
sequence and dependency set). An exact repeat is idempotent. A configured
peer's different triple is a local integrity contradiction: increment a
counter and retain only the last sender and instance ID, without rewriting
the command or dispatching a second execution. Operators can inspect these
bounded diagnostics through the replica API. The counter is not evidence of
a quorum, authenticated network origin or Byzantine safety.

The native actor controls test rejected requests and a valid recovery sender,
then exact replay and three distinct conflicting triples after finalization.

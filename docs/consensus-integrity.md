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

## Local prepare promise

For an instance, the promise is the greater of the last local phase ballot
and a separately stored prepare/rejection fence. A Prepare for a configured
member's instance at or above that fence records the new promise, but never
changes the voted command, sequence, dependency set, or ballot. PrepareOK
returns the requested ballot, local status, last voted ballot (only for
preaccepted/accepted states), and the observed triple. An unseen instance
returns an explicit empty state with no vote. Older Prepare, PreAccept and
Accept requests cannot cross the fence. A higher PreAccept must not erase an
already accepted value; recovery of that value uses an explicit Accept. A higher promise also releases a
local waiting caller as outcome unknown, not aborted. Finalized triples
remain immutable; the legacy Commit message does not carry a ballot.
Local proposals skip already observed or promised instance IDs.

These are in-memory acceptor-side mechanics. No distributed recovery
coordinator, quorum recovery selection, durable promise log, authenticated
transport, or safe no-op decision is established by this implementation.

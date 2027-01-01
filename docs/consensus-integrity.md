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

## Recovering a candidate from a promise quorum

The selector accepts the exact PrepareOK wire tuples, a fixed set of
distinct member identities, instance ID, and round ballot. It needs
floor(N/2)+1 distinct configured replies to that same instance and round.
A repeated identical response contributes once; conflicting duplicate
responses and replies outside the configured round are errors. A reported
phase ballot cannot exceed the queried promise.

Among accepted reports, lexicographic maximum of the **last voted**
ballot determines the candidate, not arrival order or the promise ballot.
Multiple reports at that maximum must agree on the entire triple. Learned
committed/executed reports likewise must agree. For example, an accepted
vote (0, 8, n2) wins over (0, 1, n1) independent of reply order. The
selection itself scans at most N reports. Validation uses the configured
membership list, so for R received reports and D dependency IDs it costs
O(N(R + D)) membership comparisons, plus payload comparisons for repeated
or tied reports. The report map retains at most N entries.

A higher preaccept, an empty quorum, and preaccepted-only evidence return
an explicit unresolved outcome; a classic quorum alone is not a proof of
safe EPaxos no-op selection. The old unscoped two-argument API now rejects
input rather than returning an unsafe candidate. The helper consumes native
replica replies in tests, but no automatic recovery coordinator or durable
failover is claimed.

## Bounded prepare queries

`Replica.query_recovery/4` is an explicit prepare-only actor API. It
records its own fresh promise, sends Prepare to fixed peers, collects
their matching response tuples, and passes the distinct evidence to the
selector. A local candidate and one matching peer suffice in a three-node
membership only when the selector returns a candidate. Undecided evidence
waits for more responses up to the bounded deadline. Duplicate and stale
replies cannot complete a query, and a strictly higher promise fences it.
Timeout removes the outstanding query without reusing its round or undoing
promises. The API is capped at 128 concurrent instance queries and 30
seconds per call. It returns a candidate to the caller but sends no Accept
or Commit, creates no execution, and makes no durability or full recovery
claim.

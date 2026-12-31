# Phase reply membership and fencing

The local actor transport has explicit replica IDs. A configured peer is either a named ID or an ID paired with a PID target; a bare PID cannot establish a voting identity. Duplicate or self IDs are rejected at startup. Transport targets and counted voting identities remain separate. This is a trusted in-process actor model, not sender authentication.

A positive preaccept or accept reply includes the ballot of the request it acknowledges. Only a configured non-self peer, an exact ballot, the matching pending phase and a live local coordinator can contribute a vote. A duplicate vote still counts once. Old tuple shapes and stale or unrelated replies cannot move the local phase. Slow-path broadcast uses the instance ballot rather than a mutable global value.

A higher-ballot rejection from a configured peer in the corresponding pending phase fences that local round; pending votes are discarded and a waiting caller receives outcome_unknown. The instance and its candidate value remain recorded. An incoming accepted remote phase likewise relinquishes the old local coordinator. Neither transition asserts that the old value was aborted; learning a committed value remains possible. This does not implement persisted ballots, authenticated transport, complete recovery, or arbitrary multi-host consensus safety.

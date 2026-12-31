# Local consensus commit benchmark

The public benchmark creates three independent replica GenServers and connects
them with a local ETS-backed routing table. Each replica executes its normal
proposal, preaccept, voting and final-commit handlers. Synthetic commands
write different keys so the workload exercises the uncontended fast path.
For each synchronous proposal, the caller's returned instance identity and
committed state are checked, then all three actors must learn the same
command, sequence and dependency set within a bounded deadline.

Each sample measures the caller's proposal-to-commit latency with the BEAM
monotonic timer. Command construction, replica startup and the independent
all-replica learned-value check occur outside that interval. Percentiles
use nearest rank over the actual samples; counters capture real protocol
messages. A standard native test verifies sixteen commands, two preaccepts
and two commit messages per command, no accept round on this workload, and
the reported percentiles against the raw samples. Timing is not a gate.

The benchmark does not claim network RTT, distributed host performance,
persisted quorum or state execution throughput. It exercises real local
consensus actor paths rather than simulating a result or measuring only
enqueue operations.

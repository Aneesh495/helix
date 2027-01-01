# Deferred graph resolution and execution history

Committed instances may depend on placeholders that have no committed
command yet. After a resolution pass, every ready component has executed.
If a newly committed instance directly depends on an uncommitted vertex,
its own component cannot execute: either that vertex is outside and
unsatisfied, or inside and not committed. No component can gain an executed
dependency from this arrival without executing the new instance. The queue
can therefore defer the whole-graph resolution, keeping the graph and
commit intact. An arrival with all direct dependencies committed or already
executed still runs the full SCC/readiness pass; explicit drain also does.

This is a sufficient deferral condition, not a complete incremental SCC
algorithm. Indirect blocking can still cause graph scans. The standard
native chain fixture enqueues 383 blocked members followed by their last
dependency and counts actual passes and visited graph vertices, asserts no
early dispatch, then verifies each subscriber notification in dependency
order. Cycle and explicit-drain controls exercise the boundary.

Chronological execution history is stored newest-first internally, with
each completed batch prepended in reverse chronological order, avoiding
copying the entire old history on each execution. The public read returns
the reversed list. This moves O(history length) work to the diagnostic read
rather than to each committed batch. No network throughput claim is made.

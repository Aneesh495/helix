# Canonical dependency components

Edges point from a consumer to a dependency. Tarjan assigns a discovery index
and lowlink to each vertex; the component stack holds discovered vertices not
yet emitted. The explicit DFS stack holds one frame per active vertex, with the
unvisited successor tail. On a DFS child return, propagate its lowlink to its
parent. On an edge to a vertex still on the component stack, propagate the
neighbor's discovery index, not its lowlink. An edge to an already emitted
component has no effect. When a frame's lowlink equals its discovery index,
pop through that exact root and emit one maximal component. The result is
reverse topological order: every external dependency precedes its consumer.

Root and successor sorting makes traversal canonical across delivery/list
permutations. BEAM exact identity distinguishes integer and floating-point
map keys even when their term ordering compares equal; deterministic term
encoding breaks those comparison ties. List-valued keys remain atomic.
The traversal itself visits each vertex and edge once with O(V+E) graph and
O(V) state, plus map operations and root/successor sorting (O(V log V +
sum_v d_v log d_v) comparisons). No universal wall-clock gain is claimed.

The native suite compares each component with an independent mutual
reachability oracle on bounded graphs, checks every dependency rank, verifies
permutation invariance and exact term identity, and times 12,000-node chain
and ring workloads with all memberships checked. This is an execution graph
algorithm, not proof of complete distributed consensus or external durability.

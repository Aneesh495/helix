# Run only pure local algebra and its permanent native tests from any directory.
root = Path.expand("..", __DIR__)
ExUnit.start()

for file <- [
  "lib/helix/crdt/type.ex",
  "lib/helix/crdt/causal_context.ex",
  "lib/helix/crdt/pn_counter.ex",
  "lib/helix/crdt/aw_set.ex",
  "test/helix/crdt_delta_laws_test.exs",
  "test/helix/crdt_delta_model_test.exs"
] do
  Code.require_file(Path.join(root, file))
end

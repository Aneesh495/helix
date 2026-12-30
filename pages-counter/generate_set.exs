alias Helix.CRDT.AWSet

# Fixed fictional local replicas. Every record contains real native states
# and the exact join, including observed event identities for each element.
scenarios = [
  ["empty", "No changes", [], [], []],
  ["add-remove", "Add then remove before delivery", [], ["+x", "-x"], []],
  ["concurrent", "Concurrent remove and re-add", ["x"], ["-x"], ["+x"]],
  ["replace-remove", "Replacement add then remove", ["x"], ["+x", "-x"], []],
  ["batch", "Multiple pending changes and concurrent re-add", ["x"], ["-x", "+y", "+z"], ["+x"]],
  ["union", "Independent additions with shared element", [], ["+x", "+y"], ["+y", "+z"]],
  ["both-remove", "Both replicas remove the observed element", ["x"], ["-x"], ["-x"]],
  ["repeat", "Repeated add and an independent remove", [], ["+x", "+x"], ["+x", "-x"]]
]

play = fn initial, ops, node ->
  Enum.reduce(ops, initial, fn
    <<"+", element::binary>>, state -> AWSet.add(state, element, node)
    <<"-", element::binary>>, state -> AWSet.remove(state, element)
  end)
end

deliver = fn
  state, nil -> state
  state, delta -> AWSet.merge(state, delta)
end

dots = fn state ->
  state.elements
  |> Enum.sort()
  |> Enum.map(fn {element, ids} ->
    [element, ids |> Enum.sort() |> Enum.map(fn {node, counter} -> [node, counter] end)]
  end)
end

value = fn state -> state |> AWSet.value() |> Enum.sort() end

cases =
  Enum.map(scenarios, fn [id, label, initial, left_ops, right_ops] ->
    base =
      Enum.reduce(initial, AWSet.new(), fn element, state -> AWSet.add(state, element, "seed") end)
      |> AWSet.reset_delta()

    left = play.(base, left_ops, "a")
    right = play.(base, right_ops, "b")
    forward = base |> deliver.(AWSet.delta(left)) |> deliver.(AWSet.delta(right))
    reverse = base |> deliver.(AWSet.delta(right)) |> deliver.(AWSet.delta(left))
    full = AWSet.merge(left, right)

    if dots.(forward) != dots.(reverse) or dots.(forward) != dots.(full) or
       dots.(deliver.(forward, AWSet.delta(left))) != dots.(forward) do
      raise "set delta delivery disagrees with full state"
    end

    [id, label, initial, left_ops, right_ops, value.(left), value.(right), value.(forward),
     dots.(left), dots.(right), dots.(forward)]
  end)

{source, 0} = System.cmd("git", ["rev-parse", "HEAD"])
receipt = [String.trim(source), cases]
json = inspect(receipt, charlists: :as_lists, limit: :infinity, printable_limit: :infinity, pretty: false)
File.write!("build-counter/set-cases.json", json <> "\n")
IO.puts("Verified #{length(cases)} native Elixir add-wins set delivery examples.")

alias Helix.CRDT.PNCounter, as: Counter

# Fixed, fictional integer-coordinate examples; no cluster or application is started.
coordinates = for a <- [0, 2, 5], b <- [0, 1, 4], do: {a, b}
make = fn [ap, an, bp, bn] ->
  Enum.zip([{:a, :increment}, {:a, :decrement}, {:b, :increment}, {:b, :decrement}], [ap, an, bp, bn])
  |> Enum.reduce(Counter.new(), fn
    {_, 0}, counter -> counter
    {{node, :increment}, value}, counter -> Counter.increment(counter, node, value)
    {{node, :decrement}, value}, counter -> Counter.decrement(counter, node, value)
  end)
end
vector = fn c -> Enum.map([{:pos, :a}, {:neg, :a}, {:pos, :b}, {:neg, :b}], fn {k, n} -> Map.get(Map.fetch!(c, k), n, 0) end) end
net = fn [ap, an, bp, bn] -> ap - an + bp - bn end
cases = for {a, b} <- coordinates, {c, d} <- coordinates do
  left = [a, b, c, d]
  right = [d, c, b, a]
  l = make.(left)
  r = make.(right)
  joined = Counter.merge(l, r)
  reverse = Counter.merge(r, l)
  idempotent = Counter.merge(joined, joined)
  expected = Enum.zip_with(left, right, &max/2)
  if vector.(joined) != expected or vector.(reverse) != expected or vector.(idempotent) != expected or
     Counter.value(joined) != net.(expected) or Counter.value(l) != net.(left) or Counter.value(r) != net.(right) do
    raise "counter law mismatch"
  end
  [left, right, vector.(joined), Counter.value(l), Counter.value(r), Counter.value(joined)]
end
json = fn row -> inspect(row, charlists: :as_lists, limit: :infinity, pretty: false) end
File.write!("build-counter/cases.json", "[" <> Enum.map_join(cases, ",", json) <> "]\n")
IO.puts("Verified #{length(cases)} native Elixir PN-counter join cases (coordinatewise max, commutativity, idempotence, signed value).")

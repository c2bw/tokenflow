defmodule TokenFlow.Store.UsageTest do
  use TokenFlow.StoreCase, async: true

  alias TokenFlow.Store

  @now now()
  @day 86_400
  @none %{input: 0, cache_write: 0, cache_read: 0, output: 0}

  describe "usage" do
    @ranges [
      {"5m", 30, 10},
      {"30m", 30, 60},
      {"1h", 30, 120},
      {"6h", 36, 600},
      {"24h", 24, 3600},
      {"7d", 28, 6 * 3600},
      {"30d", 30, @day},
      {"1y", 52, 7 * @day}
    ]

    for {range, count, length} <- @ranges do
      test "#{range} has #{count} bars of #{length} seconds", context do
        {range, count, length} = {unquote(range), unquote(count), unquote(length)}
        store = start!(context)
        newest = div(@now, length) * length
        from = newest - (count - 1) * length
        # The detail does not reach further back than 30 days.
        second = max(from, @now - 30 * @day + 600)

        calls = [
          call(from - 1, input: 1),
          call(second, input: 10, cache_write: 1, cache_read: 2, output: 3),
          call(newest, input: 100),
          call(@now, input: 1000, harness: :agy)
        ]

        :ok = Store.commit(calls, %{}, store)

        # The same from the points and from the hourly totals.
        for summed? <- [false, true] do
          if summed?, do: maintain(store)
          usage = usage(store, range)

          assert %{range: ^range, from: ^from, bar: ^length} = usage

          assert usage.models == %{
                   "claude" => [
                     %{model: "model-a", input: 110, cache_write: 1, cache_read: 2, output: 3}
                   ],
                   "codex" => [],
                   "agy" => [Map.put(%{@none | input: 1000}, :model, "model-a")],
                   "pi" => []
                 }

          assert usage.to == newest + length
          assert Enum.map(usage.bars, & &1.start) == Enum.to_list(from..newest//length)
          assert length(usage.bars) == count

          expected = %{input: 110, cache_write: 1, cache_read: 2, output: 3}

          assert usage.totals == %{
                   "claude" => expected,
                   "codex" => @none,
                   "agy" => %{@none | input: 1000},
                   "pi" => @none
                 }

          at = Enum.find(usage.bars, &(second in &1.start..(&1.start + length - 1)))
          assert %{input: 10, cache_write: 1, cache_read: 2, output: 3} = at.harnesses["claude"]

          # The models of a bar add up to its harnesses.
          assert at.models["codex"] == []

          assert Enum.find(at.models["claude"], &(&1.cache_read == 2)) ==
                   Map.put(at.harnesses["claude"], :model, "model-a")

          for bar <- usage.bars, {harness, counts} <- bar.harnesses, {field, sum} <- counts do
            assert sum == bar.models[harness] |> Enum.map(& &1[field]) |> Enum.sum()
          end

          assert %{"claude" => %{input: 100}, "agy" => %{input: 1000}} =
                   List.last(usage.bars).harnesses

          for %{harnesses: harnesses} <- usage.bars,
              do:
                assert(harnesses |> Map.keys() |> Enum.sort() == ["agy", "claude", "codex", "pi"])
        end
      end
    end

    test "has the models of each harness, the most used first", context do
      store = start!(context)

      calls = [
        # Cache reads do not count for the order.
        call(@now, model: "model-a", input: 1, cache_read: 9_999),
        call(@now - 700, model: "model-b", input: 1, cache_write: 5, output: 4),
        call(@now, model: "model-b", input: 1),
        call(@now, model: "model-d", input: 5),
        call(@now, model: "model-c", input: 5),
        call(@now, model: nil, input: 2),
        # Without any tokens it is left out.
        call(@now, model: "model-e", input: 0),
        call(@now, model: "model-a", harness: :codex, output: 7)
      ]

      :ok = Store.commit(calls, %{}, store)

      for {range, _, _} <- @ranges, range not in ["5m"] do
        %{models: models, totals: totals} = usage(store, range)

        assert Enum.map(models["claude"], & &1.model) ==
                 ["model-b", "model-c", "model-d", "unknown", "model-a"]

        assert hd(models["claude"]) ==
                 %{model: "model-b", input: 2, cache_write: 5, cache_read: 0, output: 4}

        assert models["codex"] ==
                 [%{model: "model-a", input: 1, cache_write: 0, cache_read: 0, output: 7}]

        assert models["agy"] == []

        for {harness, total} <- totals, {field, sum} <- total do
          assert sum == models[harness] |> Enum.map(& &1[field]) |> Enum.sum()
        end
      end

      # Each bar has its own, in its own order.
      bars = Enum.reject(usage(store, "30m").bars, &(&1.models["claude"] == []))

      assert [["model-b"], ["model-c", "model-d", "unknown", "model-a", "model-b"]] =
               for(bar <- bars, do: Enum.map(bar.models["claude"], & &1.model))

      # Only those of the range.
      assert Enum.find(usage(store, "5m").models["claude"], &(&1.model == "model-b")) ==
               Map.put(%{@none | input: 1}, :model, "model-b")
    end

    test "is all zero without any calls", context do
      store = start!(context)

      for {range, count, _} <- @ranges do
        usage = usage(store, range)
        assert usage.models == %{"claude" => [], "codex" => [], "agy" => [], "pi" => []}

        assert usage.totals == %{
                 "claude" => @none,
                 "codex" => @none,
                 "agy" => @none,
                 "pi" => @none
               }

        assert length(usage.bars) == count
      end
    end

    test "refuses an unknown range", context do
      store = start!(context)
      assert Store.usage("2h", store) == {:error, :unknown_range}
      assert Store.usage(nil, store) == {:error, :unknown_range}
    end

    test "of a year still answers after the detail has expired", context do
      store = start!(context)

      calls = [
        # In an hour whose start had expired already when it was written.
        call(@now - 30 * @day + 300, input: 1),
        call(@now, input: 10, cache_write: 20, cache_read: 30, output: 40)
      ]

      :ok = Store.commit(calls, %{}, store)
      # The service is off before TempoDB has moved the points to files.
      GenServer.stop(store)

      set_clock(context, @now + 200 * @day)
      store = start!(context)
      :ok = Store.commit([call(@now + 200 * @day, input: 100)], %{}, store)
      maintain(store)
      maintain(store)

      assert [{_, _, %{"input" => 100}}] = points(store)

      expected = %{input: 111, cache_write: 20, cache_read: 30, output: 40}
      assert usage(store, "1y").totals["claude"] == expected
      assert usage(store, "1y").models["claude"] == [Map.put(expected, :model, "model-a")]
      assert usage(store, "30d").totals["claude"] == %{@none | input: 100}

      # A year later the hourly totals are gone too.
      set_clock(context, @now + 570 * @day)
      assert usage(store, "1y").totals["claude"] == @none
    end
  end

  describe "rates" do
    test "are of the calls that came in the last 30 seconds, at once", context do
      store = start!(context)

      calls = [
        call(@now, input: 30, cache_write: 15, cache_read: 999, output: 3),
        # Harnesses write a call down up to minutes after the time that they give it.
        call(@now - 299, input: 15, output: 3),
        # As in an import.
        call(@now - 300, input: 6000, output: 6000),
        # The clock of the harness may be ahead.
        call(@now + 100, harness: :codex, input: 3)
      ]

      :ok = Store.commit(calls, %{}, store)

      assert Store.rates(store) ==
               {:ok,
                %{
                  "claude" => %{input: 2.0, output: 0.2},
                  "codex" => %{input: 0.1, output: 0.0},
                  "agy" => %{input: 0.0, output: 0.0},
                  "pi" => %{input: 0.0, output: 0.0}
                }}

      set_clock(context, @now + 29)
      assert {:ok, %{"claude" => %{input: 2.0, output: 0.2}}} = Store.rates(store)

      set_clock(context, @now + 30)
      none = %{input: 0.0, output: 0.0}
      assert Store.rates(store) == {:ok, Map.new(~w(claude codex agy pi), &{&1, none})}
    end

    test "count a call once, and none that isn't accepted or too large", context do
      {faults, opts} = faults()
      store = start!(context, opts)
      call = call(@now, output: 30)
      :ok = Store.commit([call, call], %{}, store)
      :ok = Store.commit([call, call(@now, input: 2 ** 63)], %{}, store)
      assert {:ok, %{"claude" => %{output: 1.0}}} = Store.rates(store)

      # Accepted, although it is not in TempoDB yet, and the one after it is not.
      Agent.update(faults, fn _ -> [:append] end)
      {:error, _} = Store.commit([call(@now, output: 30)], %{}, store)
      {:error, _} = Store.commit([call(@now, output: 30)], %{}, store)
      assert {:ok, %{"claude" => %{output: 2.0}}} = Store.rates(store)

      Agent.update(faults, fn _ -> [] end)
      :ok = Store.commit([], %{}, store)
      assert {:ok, %{"claude" => %{output: 2.0}}} = Store.rates(store)
    end

    test "leave out what is ahead of a clock that went back", context do
      store = start!(context)
      :ok = Store.commit([call(@now, output: 30)], %{}, store)
      set_clock(context, @now - 100)
      assert {:ok, %{"claude" => %{output: +0.0}}} = Store.rates(store)
      :ok = Store.commit([call(@now - 100, output: 60)], %{}, store)
      assert {:ok, %{"claude" => %{output: 2.0}}} = Store.rates(store)
    end

    test "of a steady flow are the same at every second", context do
      store = start!(context)

      for second <- 1..45 do
        set_clock(context, @now + second)
        # Written down a while after its time.
        :ok = Store.commit([call(@now + second - 35, output: 50)], %{}, store)
        {:ok, %{"claude" => %{output: output}}} = Store.rates(store)
        assert output == min(second, 30) * 50 / 30
      end
    end

    test "are zero without any calls", context do
      store = start!(context)
      assert {:ok, %{"claude" => %{input: +0.0, output: +0.0}}} = Store.rates(store)
    end
  end
end

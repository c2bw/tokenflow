defmodule TokenFlow.Store.IdsTest do
  use TokenFlow.StoreCase, async: true

  alias TokenFlow.Store

  @now now()
  @day 86_400

  describe "a call with an id" do
    test "counts once in a commit, in later ones and after a restart", context do
      store = start!(context)
      call = call(@now - 100, id: "msg_a")

      assert Store.commit([call, call(@now), call], %{"a" => %{"offset" => 1}}, store) == :ok
      assert total(store) == 2
      # As in a forked file, that also has something new.
      calls = [call, call(@now, input: 10)]
      assert Store.commit(calls, %{"b" => %{"offset" => 1}}, store) == :ok
      assert total(store) == 12

      GenServer.stop(store)
      store = start!(context)
      assert Store.commit([call, call], %{"c" => %{"offset" => 1}}, store) == :ok
      assert total(store) == 12
      assert Store.positions(store) |> Map.keys() == ["a", "b", "c"]
    end

    test "is another one than that of another harness, or than one without an id", context do
      store = start!(context)
      calls = for harness <- [:claude, :codex], do: call(@now, id: "same", harness: harness)
      none = call(@now, id: nil, input: 10)

      assert Store.commit(calls ++ [none, none], %{}, store) == :ok
      assert Store.commit([none], %{}, store) == :ok
      assert %{"claude" => %{input: 31}, "codex" => %{input: 1}} = usage(store, "1h").totals
    end

    test "leaves only a hash behind, at the time of its window", context do
      store = start!(context)
      :ok = Store.commit([call(@now - 100, id: "SECRET-MARKER")], %{}, store)

      assert {:ok, [point]} = TempoDB.query(:sys.get_state(store).db, "seen")
      assert %{"hash" => hash} = point.fields
      assert map_size(point.fields) == 1 and point.tags == %{}
      assert hash in 0..(2 ** 63 - 1)
      assert DateTime.to_unix(point.timestamp) == @now - 106

      for path <- Path.wildcard(context.dir <> "/**", match_dot: true), File.regular?(path) do
        refute File.read!(path) =~ "SECRET-MARKER"
      end
    end

    test "is dropped when it is too old, and its id not kept", context do
      store = start!(context)
      :ok = Store.commit([call(@now - 30 * @day - 10)], %{}, store)
      assert seen(store) == []
      assert :sys.get_state(store).seen == %{}
    end

    for {name, id} <- [with: "msg_a", without: nil], step <- [:journaled, :written] do
      test "#{name} an id: a stop after the step #{step} does not double it", context do
        store = start!(context, dies_at(unquote(step)))
        call = call(@now, id: unquote(id))
        catch_exit(Store.commit([call], %{"a" => %{"offset" => 1}}, store))

        for n <- 1..2 do
          store = start!(context)
          # A forked file.
          again = if unquote(id), do: [call, call], else: []
          assert Store.commit(again, %{"b" => %{"offset" => n}}, store) == :ok
          assert total(store) == 1
          GenServer.stop(store)
        end
      end
    end

    for {name, days} <- [split: 1, crowded: 0] do
      test "counts once in a #{name} commit, also after a stop in it", context do
        calls = for n <- 1..12_000, do: call(@now - 20 - n * 10 * unquote(days), id: "msg_#{n}")
        store = start!(context, dies_at(:written))
        catch_exit(Store.commit(calls, %{}, store))

        {:ok, journal} = TokenFlow.Journal.read(Path.join(context.dir, "journal.json"))
        assert length(journal.batches) > 1

        for {_, points, seen} <- journal.batches do
          # A count and its hash are never apart.
          assert points |> Enum.map(&elem(&1, 3)) |> Enum.sum() == length(seen)
          assert length(points) + length(seen) + 1 <= 10_000
        end

        for _ <- 1..2 do
          store = start!(context)
          assert total(store) == 12_000
          assert Store.commit(Enum.reverse(calls), %{}, store) == :ok
          assert total(store) == 12_000
          assert length(seen(store)) == 12_000
          GenServer.stop(store)
        end
      end
    end

    for {name, steps} <- [landed: [:wal_sync, :truncate], lost: [:append]],
        restart? <- [false, true] do
      test "of a write that #{name} counts once, restart: #{restart?}", context do
        {faults, opts} = faults()
        store = start!(context, opts)
        first = call(@now)
        second = call(@now, input: 10)
        :ok = Store.commit([first], %{}, store)

        Agent.update(faults, fn _ -> unquote(steps) end)
        {:error, {:unknown_outcome, _}} = Store.commit([second], %{}, store)
        Agent.update(faults, fn _ -> [] end)

        store =
          if unquote(restart?) do
            GenServer.stop(store)
            start!(context)
          else
            store
          end

        assert Store.commit([first, second, call(@now, input: 100)], %{}, store) == :ok
        assert total(store) == 111
      end
    end

    test "that was not accepted counts when it comes again", context do
      store = start!(context)
      blocked = Path.join(context.dir, "journal.json.tmp")
      File.mkdir!(blocked)
      call = call(@now)
      assert Store.commit([call], %{}, store) == {:error, :eisdir}
      File.rmdir!(blocked)
      assert Store.commit([call], %{}, store) == :ok
      assert total(store) == 1
    end

    # The detail is refused from 30 days on, so an id is needed no longer.
    test "is remembered for 32 days", context do
      store = start!(context)
      :ok = Store.commit([call(@now)], %{}, store)

      set_clock(context, @now + 31 * @day)
      :ok = Store.commit([call(@now + 31 * @day)], %{}, store)
      assert map_size(:sys.get_state(store).seen) == 2
      assert length(seen(store)) == 2

      set_clock(context, @now + 33 * @day)
      :ok = Store.commit([call(@now + 33 * @day)], %{}, store)
      assert map_size(:sys.get_state(store).seen) == 2
      assert length(seen(store)) == 2
    end

    test "whose hash TempoDB refuses is dropped and does not block", context do
      store = start!(context)
      :ok = Store.commit([call(@now, id: "msg_a")], %{}, store)
      # The journal has the ids of the last commit.
      :ok = Store.commit([call(@now)], %{}, store)
      GenServer.stop(store)

      # Only the ids have expired, for good.
      db =
        start_supervised!(
          {TempoDB,
           path: Path.join(context.dir, "db"),
           lock_timeout: 10_000,
           clock: fn -> (@now + 40 * @day) * 1_000_000 end,
           retention: :infinity,
           measurement_retention: %{"seen" => {:days, 32}},
           rollups: [{"usage", {:hours, 1}, retention: {:days, 800}}]}
        )

      :ok = TempoDB.maintain(db)
      stop_supervised!({TempoDB, Path.join(context.dir, "db")})

      store = start!(context)
      before = total(store)

      log =
        log_of(store, fn ->
          assert Store.commit([call(@now, id: "msg_a")], %{"a" => %{"offset" => 1}}, store) == :ok
        end)

      assert log =~ "Dropped 1 "
      assert total(store) == before
      later = @now + 9 * @day
      set_clock(context, later)
      assert Store.commit([call(later, input: 100)], %{}, store) == :ok
      assert total(store) == before + 100
    end
  end
end

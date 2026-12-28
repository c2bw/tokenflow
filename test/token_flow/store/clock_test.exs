defmodule TokenFlow.Store.ClockTest do
  use TokenFlow.StoreCase, async: true

  alias TokenFlow.Store

  @now now()
  @day 86_400

  describe "a clock that was ahead" do
    # Runs with maintenance, so that TempoDB lets points expire for good.
    defp jump(context, store, ahead) do
      set_clock(context, @now + ahead)
      maintain(store)
      set_clock(context, @now)
    end

    defp restart(context, store) do
      GenServer.stop(store)
      start!(context)
    end

    for restart? <- [false, true] do
      test "by 10 minutes drops only what TempoDB refuses, restart: #{restart?}", context do
        store = start!(context)
        :ok = Store.commit([call(@now, input: 1)], %{}, store)
        jump(context, store, 600)
        store = if unquote(restart?), do: restart(context, store), else: store

        calls = [
          call(@now - 30 * @day + 300, input: 10),
          call(@now - 30 * @day + 900, input: 100),
          call(@now, input: 1000)
        ]

        log =
          log_of(store, fn ->
            assert Store.commit(calls, %{"a" => %{"offset" => 1}}, store) == :ok
          end)

        assert log =~ "Dropped 1 "
        refute log =~ "model-a"
        assert total(store, "1y") == 1101

        store = restart(context, store)
        assert total(store, "1y") == 1101
        assert Store.commit([call(@now, input: 10_000)], %{}, store) == :ok
        assert total(store, "1y") == 11_101
      end

      # 40 days: only counts are refused. 400: the batch numbers too.
      for days <- [40, 400, 4000] do
        test "by #{days} days does not block, restart: #{restart?}", context do
          store = start!(context)
          :ok = Store.commit([call(@now, input: 1)], %{}, store)
          jump(context, store, unquote(days) * @day)
          store = if unquote(restart?), do: restart(context, store), else: store

          for n <- 1..3 do
            assert Store.commit([call(@now)], %{"a" => %{"offset" => n}}, store) == :ok
          end

          store = restart(context, store)
          assert Store.positions(store) == %{"a" => %{"offset" => 3}}

          # Once the clock is where it had been, calls count again.
          later = @now + unquote(days) * @day
          set_clock(context, later)
          assert Store.commit([call(later, input: 10)], %{}, store) == :ok
          store = restart(context, store)
          assert total(store) == 10
        end
      end
    end

    # The days ahead at each start before the clock is corrected.
    for starts <- [[0, 40], [0, 400], [400]] do
      test "at starts before the first call does not block, days: #{inspect(starts)}", context do
        for days <- unquote(starts) do
          set_clock(context, @now + days * @day)
          GenServer.stop(start!(context))
        end

        set_clock(context, @now)
        store = start!(context)
        assert Store.commit([call(@now)], %{"a" => %{"offset" => 1}}, store) == :ok
        store = restart(context, store)
        assert Store.positions(store) == %{"a" => %{"offset" => 1}}

        # Calls count again once TempoDB takes their time.
        later = @now + Enum.max(unquote(starts)) * @day
        set_clock(context, later)
        assert Store.commit([call(later, input: 10)], %{}, store) == :ok
        assert total(store) == 10
        assert total(store, "1y") == 10
      end
    end

    # The start with the wrong clock settles the batch, and maintenance expires
    # what it must. A year has what TempoDB had summed up before.
    for {step, ahead, expected} <- [
          {:journaled, 600, 11},
          {:written, 600, 11},
          {:journaled, 40 * @day, 0},
          {:written, 40 * @day, 10},
          {:written, 400 * @day, 0}
        ] do
      test "by #{ahead} seconds at the start after #{step} does not double a batch", context do
        store = start!(context, dies_at(unquote(step)))
        catch_exit(Store.commit([call(@now, input: 10)], %{"a" => %{"offset" => 1}}, store))

        set_clock(context, @now + unquote(ahead))
        store = start!(context)
        maintain(store)
        set_clock(context, @now)

        store = restart(context, store)
        store = restart(context, store)
        assert Store.commit([call(@now)], %{"a" => %{"offset" => 2}}, store) == :ok
        assert total(store, "1y") == unquote(expected)
      end
    end

    # The number of the batch is gone then, but not what it had counted.
    test "only when the numbers were read does not double a batch", context do
      store = start!(context, dies_at(:written))
      catch_exit(Store.commit([call(@now, input: 10)], %{}, store))

      # As TempoDB is left when just the numbers are looked at in that time.
      db =
        start_supervised!(
          {TempoDB,
           path: Path.join(context.dir, "db"),
           lock_timeout: 10_000,
           clock: fn -> (@now + 380 * @day) * 1_000_000 end,
           retention: :infinity,
           measurement_retention: %{"commits" => {:days, 365}},
           rollups: [{"usage", {:hours, 1}, retention: {:days, 800}}]}
        )

      :ok = TempoDB.maintain(db)
      stop_supervised!({TempoDB, Path.join(context.dir, "db")})

      set_clock(context, @now + 20 * @day)
      store = start!(context)
      assert total(store) == 10
      assert Store.commit([call(@now + 20 * @day, input: 1)], %{}, store) == :ok
      assert total(store) == 11
    end

    test "when a batch was numbered does not make later numbers look lost", context do
      set_clock(context, @now + 100 * @day)
      store = start!(context)
      :ok = Store.commit([call(@now + 100 * @day)], %{}, store)
      GenServer.stop(store)

      set_clock(context, @now)
      store = start!(context)
      :ok = Store.commit([call(@now)], %{}, store)
      :ok = Store.commit([], %{"a" => %{"offset" => 1}}, store)
      GenServer.stop(store)

      set_clock(context, @now + 370 * @day)
      store = start!(context)
      assert Store.commit([call(@now + 370 * @day)], %{}, store) == :ok
    end
  end

  describe "a commit while the clock was ahead" do
    # How often the hashes are read from TempoDB.
    defp count_loads(context) do
      test = self()
      db = Path.join(context.dir, "db")
      id = "loads-#{System.unique_integer([:positive])}"

      :telemetry.attach(
        id,
        [:tempo_db, :query, :stop],
        fn _, _, meta, _ ->
          if meta.path == db and meta[:measurement] == "seen", do: send(test, :loaded)
        end,
        nil
      )

      on_exit(fn -> :telemetry.detach(id) end)
    end

    defp commit_ahead(context, store, days, id \\ "msg_ahead") do
      set_clock(context, @now + days * @day)
      :ok = Store.commit([call(@now + days * @day, id: id)], %{}, store)
      set_clock(context, @now)
    end

    for days <- [40, 400] do
      test "by #{days} days does not drop new calls, nor double old ones", context do
        store = start!(context)
        old = for n <- [0, 1, 10, 29], do: call(@now - n * @day)
        :ok = Store.commit(old, %{}, store)
        ahead = call(@now + unquote(days) * @day, id: "msg_ahead")
        commit_ahead(context, store, unquote(days))
        before = total(store, "1y")
        assert before == 4
        count_loads(context)

        new = [call(@now, input: 10), call(@now - 29 * @day, input: 100)]
        log = log_of(store, fn -> assert Store.commit(new ++ old, %{}, store) == :ok end)
        refute log =~ "Dropped"
        assert total(store, "1y") == before + 110

        # The one of the wrong time is still known too.
        assert Store.commit([ahead | new ++ old], %{}, store) == :ok
        assert Store.commit([call(@now, input: 1000)], %{}, store) == :ok
        assert total(store, "1y") == before + 1110

        # Once for the correction, not for each commit.
        assert_received :loaded
        refute_received :loaded
      end
    end

    # On opening, TempoDB lets the hashes expire, but notes it on disk only when
    # it deletes a file.
    test "or a start is made good by a restart if no file has expired", context do
      store = start!(context)
      old = call(@now - @day)
      :ok = Store.commit([old], %{}, store)
      GenServer.stop(store)
      set_clock(context, @now + 40 * @day)
      store = start!(context)
      set_clock(context, @now)
      GenServer.stop(store)

      store = start!(context)
      assert Store.commit([old, call(@now, input: 10)], %{}, store) == :ok
      assert total(store) == 11
    end

    test "does not load again and again when TempoDB has expired the hashes", context do
      store = start!(context)
      old = call(@now - @day)
      :ok = Store.commit([old], %{}, store)
      set_clock(context, @now + 40 * @day)
      :ok = Store.commit([call(@now + 40 * @day)], %{}, store)
      maintain(store)
      set_clock(context, @now)
      count_loads(context)
      before = total(store, "1y")

      for n <- 1..5 do
        assert Store.commit([old, call(@now)], %{"a" => %{"offset" => n}}, store) == :ok
      end

      assert total(store, "1y") == before
      refute_received :loaded
    end

    # The limit of TempoDB then has a fraction too, unlike the times of windows.
    for scenario <- [:started_ahead, :restarted_after_deletion] do
      test "nor with fractions of a second, #{scenario}", context do
        half = &Agent.update(context.clock, fn _ -> &1 * 1_000_000 + 500_000 end)
        half.(@now)
        store = start!(context)
        old = call(@now - @day)
        :ok = Store.commit([old], %{}, store)
        # In a file, which can expire.
        maintain(store)
        GenServer.stop(store)

        half.(@now + 40 * @day)
        store = start!(context)
        maintain(store)
        half.(@now)

        store =
          if unquote(scenario) == :restarted_after_deletion do
            GenServer.stop(store)
            start!(context)
          else
            store
          end

        {:ok, info} = TempoDB.info(:sys.get_state(store).db)
        assert %DateTime{microsecond: {500_000, 6}} = info.measurements["seen"].expired_before
        count_loads(context)

        for n <- 1..5 do
          assert Store.commit([old, call(@now)], %{"a" => %{"offset" => n}}, store) == :ok
        end

        refute_received :loaded
      end
    end

    test "small steps back load nothing", context do
      store = start!(context)
      count_loads(context)

      for step <- [0, -5, -3600] do
        set_clock(context, @now + step)
        assert Store.commit([call(@now + step)], %{}, store) == :ok
      end

      assert total(store) == 3
      refute_received :loaded
    end

    test "is not accepted while the hashes cannot be loaded, and then counts once", context do
      # With one reader at a time, another one keeps the store from reading.
      store = start!(context, db_options: [max_readers: 1])
      old = call(@now - @day)
      :ok = Store.commit([old], %{"a" => %{"offset" => 1}}, store)
      commit_ahead(context, store, 40)

      db = :sys.get_state(store).db
      test = self()

      {:ok, reader} =
        Task.start_link(fn ->
          "commits"
          |> TempoDB.Query.new()
          |> TempoDB.stream(db)
          |> Enum.each(fn _ ->
            send(test, :reading)
            receive do: (:go -> :ok)
          end)

          send(test, :done)
        end)

      assert_receive :reading
      calls = [old, call(@now, input: 10)]

      for _ <- 1..2 do
        assert Store.commit(calls, %{"a" => %{"offset" => 2}}, store) == {:error, :busy}
        assert Store.positions(store) == %{"a" => %{"offset" => 1}}
      end

      for _ <- 1..2, do: send(reader, :go)
      assert_receive :done
      assert Store.commit(calls, %{"a" => %{"offset" => 2}}, store) == :ok
      assert total(store) == 11
      assert Store.positions(store) == %{"a" => %{"offset" => 2}}
    end
  end
end

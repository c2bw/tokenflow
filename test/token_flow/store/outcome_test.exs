defmodule TokenFlow.Store.OutcomeTest do
  use TokenFlow.StoreCase, async: true

  alias TokenFlow.Store

  @now now()

  describe "a write to TempoDB with an unknown outcome" do
    # The points reach the log, but not its sync, and the log cannot be cut back.
    @landed [:wal_sync, :truncate]
    @lost [:append]

    for {name, steps} <- [landed: @landed, lost: @lost] do
      test "that #{name} is settled by the next commit", context do
        {faults, opts} = faults()
        store = start!(context, opts)
        :ok = Store.commit([call(@now, input: 1)], %{}, store)

        Agent.update(faults, fn _ -> unquote(steps) end)

        assert {:error, {:unknown_outcome, _}} =
                 Store.commit([call(@now, input: 10)], %{"a" => %{"offset" => 1}}, store)

        assert Store.positions(store) == %{"a" => %{"offset" => 1}}

        Agent.update(faults, fn _ -> [] end)
        assert Store.commit([call(@now, input: 100)], %{"a" => %{"offset" => 2}}, store) == :ok
        assert total(store) == 111
        assert Store.positions(store) == %{"a" => %{"offset" => 2}}
      end

      test "that #{name} is settled by the next start", context do
        {faults, opts} = faults()
        store = start!(context, opts)
        :ok = Store.commit([call(@now, input: 1)], %{}, store)

        Agent.update(faults, fn _ -> unquote(steps) end)
        {:error, {:unknown_outcome, _}} = Store.commit([call(@now, input: 10)], %{}, store)
        GenServer.stop(store)

        store = start!(context)
        assert total(store) == 11
      end
    end

    test "is settled by a commit without news", context do
      {faults, opts} = faults()
      store = start!(context, opts)
      Agent.update(faults, fn _ -> @lost end)
      {:error, {:unknown_outcome, _}} = Store.commit([call(@now)], %{}, store)

      Agent.update(faults, fn _ -> [] end)
      assert Store.commit([], %{}, store) == :ok
      assert total(store) == 1
    end

    test "is settled once TempoDB opens again", context do
      {faults, opts} = faults()
      store = start!(context, opts)
      Agent.update(faults, fn _ -> @lost end)
      {:error, {:unknown_outcome, _}} = Store.commit([call(@now)], %{}, store)

      # A file in its place keeps TempoDB from opening.
      db = Path.join(context.dir, "db")
      File.rename!(db, db <> "-away")
      File.write!(db, "")
      Agent.update(faults, fn _ -> [] end)

      for _ <- 1..2 do
        assert {:error, _} = Store.commit([call(@now, input: 10)], %{}, store)
        assert Store.usage("1h", store) == {:error, :closed}
      end

      File.rm!(db)
      File.rename!(db <> "-away", db)
      assert Store.commit([call(@now, input: 100)], %{}, store) == :ok
      assert total(store) == 101
    end

    test "keeps later calls out until it is settled", context do
      {faults, opts} = faults()
      store = start!(context, opts)
      :ok = Store.commit([call(@now, input: 1)], %{}, store)
      Agent.update(faults, fn _ -> @lost end)

      {:error, {:unknown_outcome, _}} =
        Store.commit([call(@now, input: 10)], %{"a" => %{"offset" => 1}}, store)

      # Settling fails too, so this one is not accepted.
      assert {:error, _} =
               Store.commit([call(@now, input: 100)], %{"a" => %{"offset" => 2}}, store)

      assert Store.positions(store) == %{"a" => %{"offset" => 1}}

      Agent.update(faults, fn _ -> [] end)
      assert Store.commit([call(@now, input: 100)], %{"a" => %{"offset" => 2}}, store) == :ok
      assert total(store) == 111
    end
  end
end

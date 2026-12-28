defmodule TokenFlow.Store.StartTest do
  use TokenFlow.StoreCase, async: true

  alias TokenFlow.Store

  @now now()
  @day 86_400

  describe "start" do
    test "works after a first start that ended at any step", context do
      steps = :counters.new(1, [])

      hook = fn last ->
        fn _, _ ->
          :counters.add(steps, 1, 1)
          if :counters.get(steps, 1) == last, do: Process.exit(self(), :kill), else: :ok
        end
      end

      start!(%{context | dir: Path.join(context.dir, "all")}, db_options: [fault_hook: hook.(-1)])
      count = :counters.get(steps, 1)
      assert count > 10

      for last <- 1..count//3 do
        context = %{context | dir: Path.join(context.dir, "#{last}")}
        :counters.put(steps, 1, 0)
        start(context, db_options: [fault_hook: hook.(last)])
        stop_all()

        store = start!(context)
        assert Store.commit([call(@now - 30 * @day + 300)], %{}, store) == :ok
        assert total(store, "1y") == 1
        stop_all()
      end
    end

    defp stop_all do
      # Children of the test, apart from the clock.
      for {id, _, _, _} <- Supervisor.which_children(ExUnit.fetch_test_supervisor() |> elem(1)),
          is_reference(id),
          do: stop_supervised(id)
    end

    test "stops when the database is gone", context do
      store = start!(context)
      :ok = Store.commit([call(@now)], %{"a" => %{"offset" => 1}}, store)
      GenServer.stop(store)

      db = Path.join(context.dir, "db")
      File.rename!(db, db <> "-away")
      assert {:error, {:missing_database, _}} = start(context)
      refute File.exists?(db)

      File.mkdir!(db)
      assert {:error, {:missing_database, _}} = start(context)

      # Another database without any counts.
      {:ok, other} = TempoDB.open(db)
      :ok = TempoDB.close(other)
      assert {:error, {:missing_database, _}} = start(context)

      File.rm_rf!(db)
      File.rename!(db <> "-away", db)
      assert total(start!(context)) == 1
    end

    test "stops when the database is older than the journal explains", context do
      db = Path.join(context.dir, "db")
      store = start!(context)
      GenServer.stop(store)
      File.cp_r!(db, db <> "-0")

      for n <- 1..3 do
        store = start!(context)
        :ok = Store.commit([call(@now)], %{"a" => %{"offset" => n}}, store)
        GenServer.stop(store)
        File.cp_r!(db, db <> "-#{n}")
      end

      for {n, result} <- [{0, :error}, {1, :error}, {2, :ok}, {3, :ok}] do
        File.rm_rf!(db)
        File.cp_r!(db <> "-#{n}", db)

        case result do
          :error ->
            assert {:error, {:outdated_database, _}} = start(context)

          :ok ->
            store = start!(context)
            assert total(store) == 3
            GenServer.stop(store)
        end
      end
    end

    test "begins anew without a database if nothing was ever counted", context do
      store = start!(context)
      :ok = Store.commit([], %{"a" => %{"offset" => 1}}, store)
      GenServer.stop(store)
      File.rm_rf!(Path.join(context.dir, "db"))

      store = start!(context)
      assert Store.positions(store) == %{"a" => %{"offset" => 1}}
      assert Store.commit([call(@now)], %{}, store) == :ok
      GenServer.stop(store)
      set_clock(context, @now + 40 * @day)
      assert total(start!(context), "1y") == 1
    end

    test "stops at a damaged journal and leaves it as it is", context do
      store = start!(context)
      :ok = Store.commit([call(@now)], %{"a" => %{"offset" => 1}}, store)
      GenServer.stop(store)

      path = Path.join(context.dir, "journal.json")
      File.write!(path, "{")
      assert {:error, {:damaged_journal, _}} = start(context)
      assert File.read!(path) == "{"
    end

    # Its positions would be older than the counts, so calls would be counted twice.
    test "stops when the journal is missing or older than TempoDB", context do
      path = Path.join(context.dir, "journal.json")
      store = start!(context)
      :ok = Store.commit([call(@now)], %{"a" => %{"offset" => 1}}, store)
      old = File.read!(path)
      :ok = Store.commit([call(@now)], %{"a" => %{"offset" => 2}}, store)
      GenServer.stop(store)

      File.write!(path, old)
      assert {:error, {:outdated_journal, _}} = start(context)
      File.rm!(path)
      assert {:error, {:outdated_journal, _}} = start(context)
    end

    test "that was stopped before the first journal is repeated", context do
      {faults, opts} = faults()
      blocked = Path.join(context.dir, "journal.json.tmp")
      File.mkdir_p!(blocked)
      assert {:error, {:eisdir, _}} = start(context, opts)
      File.rmdir!(blocked)

      Agent.update(faults, fn _ -> [:rename] end)
      assert {:error, _} = start(context, opts)

      store = start!(context)
      assert Store.commit([call(@now - 30 * @day + 300)], %{}, store) == :ok
      set_clock(context, @now + 40 * @day)
      maintain(store)
      assert total(store, "1y") == 1
    end

    test "registers a name", context do
      start!(context, name: :store_test_name)
      assert Store.positions(:store_test_name) == %{}
    end
  end
end

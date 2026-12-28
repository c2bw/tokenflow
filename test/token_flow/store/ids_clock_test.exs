defmodule TokenFlow.Store.IdsClockTest do
  use TokenFlow.StoreCase, async: true

  alias TokenFlow.Store

  @now now()
  @day 86_400

  describe "a call with an id" do
    # `commit` and `start` forget ids by the wrong clock, and TempoDB expires
    # nothing for good before its maintenance.
    for ahead <- [10 * 60, 3 * @day, 40 * @day, 400 * @day],
        maintained? <- [false, true],
        during <- [:commit, :start] do
      test "is not doubled by a clock #{ahead} seconds ahead at a #{during}, " <>
             "maintained: #{maintained?}",
           context do
        store = start!(context)
        old = for n <- 0..29, do: call(@now - n * @day)
        :ok = Store.commit(old, %{}, store)
        maintain(store)

        set_clock(context, @now + unquote(ahead))

        store =
          if unquote(during) == :start do
            GenServer.stop(store)
            start!(context)
          else
            :ok = Store.commit([], %{"a" => %{"offset" => 1}}, store)
            store
          end

        if unquote(maintained?), do: maintain(store)
        set_clock(context, @now)

        before = total(store, "1y")
        assert Store.commit(old, %{"b" => %{"offset" => 1}}, store) == :ok
        assert total(store, "1y") == before

        GenServer.stop(store)
        store = start!(context)
        assert Store.commit(old, %{"c" => %{"offset" => 1}}, store) == :ok
        assert total(store, "1y") == before
      end
    end
  end
end

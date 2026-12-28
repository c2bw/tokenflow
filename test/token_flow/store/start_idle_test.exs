defmodule TokenFlow.Store.StartIdleTest do
  use TokenFlow.StoreCase, async: true

  alias TokenFlow.Store

  @now now()
  @day 86_400

  describe "start" do
    for days <- [20, 31, 364, 366, 400, 800], open <- [:nothing, :written, :journaled] do
      test "works after #{days} idle days, with #{open} left open", context do
        store = start!(context)
        for n <- 1..3, do: :ok = Store.commit([call(@now)], %{"a" => %{"offset" => n}}, store)

        if unquote(open) == :nothing do
          :ok = Store.commit([], %{"a" => %{"offset" => 4}}, store)
          GenServer.stop(store)
        else
          GenServer.stop(store)
          store = start!(context, dies_at(unquote(open)))
          catch_exit(Store.commit([call(@now)], %{"a" => %{"offset" => 4}}, store))
        end

        later = @now + unquote(days) * @day
        set_clock(context, later)

        for n <- 1..3 do
          store = start!(context)
          assert Store.positions(store)["a"] == %{"offset" => if(n == 1, do: 4, else: n + 3)}
          maintain(store)

          assert Store.commit([call(later, input: 100)], %{"a" => %{"offset" => n + 4}}, store) ==
                   :ok

          assert usage(store, "5m").totals["claude"].input == n * 100
          GenServer.stop(store)
        end
      end
    end
  end
end

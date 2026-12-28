defmodule TokenFlow.Store.IdsIdleTest do
  use TokenFlow.StoreCase, async: true

  alias TokenFlow.Store

  @now now()
  @day 86_400

  describe "a call with an id" do
    for days <- [20, 29, 31, 33, 400], open <- [:nothing, :journaled, :written] do
      test "does not count again after #{days} idle days, #{open} left open", context do
        store =
          start!(context, if(unquote(open) == :nothing, do: [], else: dies_at(unquote(open))))

        call = call(@now)

        if unquote(open) == :nothing do
          :ok = Store.commit([call], %{}, store)
          GenServer.stop(store)
        else
          catch_exit(Store.commit([call], %{}, store))
        end

        later = @now + unquote(days) * @day
        set_clock(context, later)
        store = start!(context)
        maintain(store)
        assert Store.commit([call, call(later, input: 10)], %{}, store) == :ok
        # What was only in the journal had expired by then.
        lost = if unquote(open) == :journaled and unquote(days) > 30, do: 1, else: 0
        assert usage(store, "5m").totals["claude"].input == 10
        if unquote(days) < 365, do: assert(total(store, "1y") == 11 - lost)
      end
    end
  end
end

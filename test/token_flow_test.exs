defmodule TokenFlowTest do
  use ExUnit.Case, async: true

  alias TokenFlow.Call

  test "the application starts its supervisor" do
    assert {:ok, _} = Application.ensure_all_started(:token_flow)
    assert TokenFlow.Supervisor |> Process.whereis() |> is_pid()
  end

  test "a call's counts default to zero" do
    call = struct!(Call, harness: :claude, model: "m", at: 1_700_000_000_000_000)

    assert %{input: 0, cache_write: 0, cache_read: 0, output: 0} = call
  end

  test "a call requires harness, model and at" do
    fields = [harness: :codex, model: "m", at: 1]

    for key <- Keyword.keys(fields) do
      assert_raise ArgumentError, fn -> struct!(Call, Keyword.delete(fields, key)) end
    end
  end
end

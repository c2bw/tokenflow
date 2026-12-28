defmodule TokenFlow.Readers.CodexTest do
  use ExUnit.Case, async: true

  alias TokenFlow.Call
  alias TokenFlow.Readers.Codex

  @moduletag :tmp_dir

  setup %{tmp_dir: tmp_dir} do
    %{path: Path.join(tmp_dir, "rollout.jsonl")}
  end

  defp usage(input, cached, output, write \\ 0) do
    %{
      "input_tokens" => input,
      "cached_input_tokens" => cached,
      "cache_write_input_tokens" => write,
      "output_tokens" => output,
      "reasoning_output_tokens" => 3,
      "total_tokens" => input + output
    }
  end

  defp line(type, second, payload) do
    Jason.encode!(%{
      "timestamp" => "2026-12-27T22:11:#{second}.473Z",
      "type" => type,
      "payload" => payload
    }) <> "\n"
  end

  defp record(id, second, usage, payload \\ %{}) do
    line(
      "token_usage_record",
      second,
      Map.merge(%{"response_id" => id, "model" => "gpt-test", "usage" => usage}, payload)
    )
  end

  defp token_count(second, total) do
    info = total && %{"total_token_usage" => total, "last_token_usage" => usage(1, 1, 1)}
    line("event_msg", second, %{"type" => "token_count", "info" => info})
  end

  defp turn_context(model), do: line("turn_context", 10, %{"model" => model})

  defp at(second) do
    DateTime.to_unix(~U[2026-12-27 22:11:00.473Z], :microsecond) + second * 1_000_000
  end

  defp counts(calls), do: Enum.map(calls, &{&1.input, &1.cache_write, &1.cache_read, &1.output})

  test "maps a record to a call, taking cached input out of the input", %{path: path} do
    File.write!(path, record("resp_1", 10, usage(100, 80, 15)))

    assert {:ok, [call], position} = Codex.read(path, nil)

    assert call == %Call{
             harness: :codex,
             model: "gpt-test",
             at: at(10),
             id: "resp_1",
             input: 20,
             cache_write: 0,
             cache_read: 80,
             output: 15
           }

    assert position["offset"] == File.stat!(path).size
    assert position |> Jason.encode!() |> Jason.decode!() == position
    assert Codex.read(path, position) == {:ok, [], position}
  end

  test "takes cache writes out of the input, never below zero", %{path: path} do
    File.write!(path, [
      record("resp_1", 10, usage(100, 60, 1, 30)),
      record("resp_2", 11, usage(10, 8, 1, 5)),
      record("resp_3", 12, %{"input_tokens" => 7, "output_tokens" => 2})
    ])

    assert {:ok, calls, _} = Codex.read(path, nil)
    assert counts(calls) == [{10, 30, 60, 1}, {0, 5, 8, 1}, {7, 0, 0, 2}]
  end

  test "skips a record that repeats the previous response id, also across reads", %{path: path} do
    File.write!(path, [
      record("resp_1", 10, usage(1, 0, 1)),
      record("resp_1", 11, usage(1, 0, 1))
    ])

    assert {:ok, [_], position} = Codex.read(path, nil)

    File.write!(
      path,
      [record("resp_1", 12, usage(1, 0, 1)), record("resp_2", 13, usage(2, 0, 1))],
      [:append]
    )

    assert {:ok, [%Call{input: 2}], _} = Codex.read(path, position)
  end

  test "counts the increases of an old file, skipping null info and repeats", %{path: path} do
    File.write!(path, [
      token_count(10, nil),
      token_count(11, usage(100, 80, 10)),
      token_count(12, usage(100, 80, 10)),
      token_count(13, nil),
      token_count(14, usage(250, 180, 25, 20))
    ])

    assert {:ok, [first, second], position} = Codex.read(path, nil)
    assert first.model == "unknown"
    assert {first.id, second.id} == {nil, nil}
    assert {first.harness, first.at, second.at} == {:codex, at(11), at(14)}
    assert counts([first, second]) == [{20, 0, 80, 10}, {30, 20, 100, 15}]
    assert position |> Jason.encode!() |> Jason.decode!() == position

    File.write!(path, [token_count(15, usage(250, 180, 25, 20))], [:append])
    assert {:ok, [], position} = Codex.read(path, position)

    File.write!(path, token_count(16, usage(260, 180, 26, 20)), [:append])
    assert {:ok, [call], _} = Codex.read(path, position)
    assert counts([call]) == [{10, 0, 0, 1}]
  end

  test "counts from zero when any running total falls", %{path: path} do
    File.write!(path, [
      token_count(10, usage(100, 80, 10)),
      token_count(11, usage(300, 200, 5))
    ])

    assert {:ok, calls, _} = Codex.read(path, nil)
    assert counts(calls) == [{20, 0, 80, 10}, {100, 0, 200, 5}]
  end

  test "takes the model of an old file from the latest turn_context", %{path: path} do
    File.write!(path, [turn_context("gpt-a"), token_count(10, usage(1, 0, 1))])
    assert {:ok, [%Call{model: "gpt-a"}], position} = Codex.read(path, nil)

    File.write!(path, token_count(11, usage(2, 0, 2)), [:append])
    assert {:ok, [%Call{model: "gpt-a"}], position} = Codex.read(path, position)

    File.write!(path, [turn_context("gpt-b"), token_count(12, usage(3, 0, 3))], [:append])
    assert {:ok, [%Call{model: "gpt-b"}], _} = Codex.read(path, position)
  end

  test "ignores token_count lines after the first record, also across reads", %{path: path} do
    File.write!(path, [
      token_count(10, usage(10, 0, 1)),
      record("resp_1", 11, usage(20, 0, 2)),
      token_count(12, usage(30, 0, 3))
    ])

    assert {:ok, calls, position} = Codex.read(path, nil)
    assert counts(calls) == [{10, 0, 0, 1}, {20, 0, 0, 2}]

    File.write!(path, token_count(13, usage(90, 0, 9)), [:append])
    assert {:ok, [], _} = Codex.read(path, position)
  end

  test "skips bad lines without moving the running totals", %{path: path} do
    no_time =
      Jason.encode!(%{
        "type" => "event_msg",
        "payload" => %{
          "type" => "token_count",
          "info" => %{"total_token_usage" => usage(9, 0, 9)}
        }
      })

    File.write!(path, [
      token_count(10, usage(10, 0, 1)),
      for bad <- [-1, 1.5, "3", false] do
        token_count(11, %{usage(50, 0, 5) | "output_tokens" => bad})
      end,
      token_count("xx", usage(50, 0, 5)),
      no_time <> "\n",
      token_count(12, "usage"),
      line("event_msg", 13, %{"type" => "agent_message", "message" => "invented"}),
      "{\"token_count\": broken\n",
      token_count(14, usage(30, 0, 3))
    ])

    assert {:ok, calls, _, 7} = Codex.read(path, nil)
    assert counts(calls) == [{10, 0, 0, 1}, {20, 0, 0, 2}]
  end

  test "skips records with a bad response id, count or time", %{path: path} do
    File.write!(path, [
      record("resp_bad", 10, %{"output_tokens" => -1}),
      record(7, 11, usage(1, 0, 1)),
      record("resp_3", 13, nil),
      record("resp_4", "xx", usage(1, 0, 1)),
      for(payload <- [nil, "text", [], 1], do: line("token_usage_record", 14, payload))
    ])

    assert {:ok, [], %{"last_at" => nil}, 8} = Codex.read(path, nil)
  end

  test "counts a record without a model, using the latest turn_context", %{path: path} do
    no_model =
      line("token_usage_record", 10, %{"response_id" => "resp_1", "usage" => usage(1, 0, 1)})

    File.write!(path, [no_model, turn_context("gpt-a")])
    assert {:ok, [%Call{model: "unknown"}], position} = Codex.read(path, nil)

    File.write!(
      path,
      [
        record("resp_2", 11, usage(1, 0, 1), %{"model" => nil}),
        record("resp_3", 12, usage(1, 0, 1), %{"model" => 7}),
        record("resp_4", 13, usage(1, 0, 1))
      ],
      [:append]
    )

    assert {:ok, calls, _} = Codex.read(path, position)
    assert Enum.map(calls, & &1.model) == ["gpt-a", "gpt-a", "gpt-test"]
  end

  test "counts every record without a response id", %{path: path} do
    no_id = line("token_usage_record", 11, %{"model" => "m", "usage" => usage(2, 0, 1)})

    File.write!(path, [
      record("resp_1", 10, usage(1, 0, 1)),
      no_id,
      no_id,
      record(nil, 12, usage(3, 0, 1)),
      # The record before this one has another id, or none.
      record("resp_1", 13, usage(4, 0, 1))
    ])

    assert {:ok, calls, position} = Codex.read(path, nil)
    assert Enum.map(calls, & &1.input) == [1, 2, 2, 3, 4]
    assert Enum.map(calls, & &1.id) == ["resp_1", nil, nil, nil, "resp_1"]
    assert position["last_id"] == "resp_1"
  end

  test "a skipped record still switches token_count off", %{path: path} do
    # Without a usable time.
    File.write!(path, record("resp_1", "xx", usage(1, 0, 1)))
    assert {:ok, [], position, 1} = Codex.read(path, nil)

    File.write!(path, token_count(11, usage(10, 0, 1)), [:append])
    assert {:ok, [], _} = Codex.read(path, position)
  end

  @bad_usage [
    nil,
    %{},
    %{"input_tokens" => 1},
    %{"output_tokens" => 1},
    %{"input_tokens" => 1, "output_tokens" => "1"},
    %{"input" => 1, "output" => 1}
  ]

  test "takes records without any usable usage for a changed format", %{path: path} do
    for usage <- @bad_usage do
      File.write!(path, record("resp_1", 10, usage))
      assert Codex.read(path, nil) == {:error, :unexpected_format}

      # Good running totals do not make up for it.
      File.write!(path, token_count(11, usage(10, 0, 1)), [:append])
      assert Codex.read(path, nil) == {:error, :unexpected_format}

      File.write!(path, record("resp_2", 12, usage(1, 0, 1)), [:append])
      assert {:ok, [%Call{id: "resp_2"}], _, 1} = Codex.read(path, nil)
    end
  end

  test "takes running totals that are all unusable for a changed format", %{path: path} do
    for usage <- @bad_usage do
      File.write!(path, [token_count(10, nil), token_count(11, %{"x" => 1})])
      assert Codex.read(path, nil) == {:error, :unexpected_format}

      File.write!(
        path,
        line("event_msg", 11, %{"type" => "token_count", "info" => %{"t" => usage}})
      )

      assert Codex.read(path, nil) == {:error, :unexpected_format}

      # They are not in use in a file with records.
      File.write!(path, record("resp_1", 12, usage(1, 0, 1)), [:append])
      assert {:ok, [_], position} = Codex.read(path, nil)
      File.write!(path, token_count(13, usage), [:append])
      assert {:ok, [], _} = Codex.read(path, position)
    end

    File.write!(path, [token_count(10, nil), turn_context("gpt-a")])
    assert {:ok, [], _} = Codex.read(path, nil)
  end

  test "takes a total without input or output tokens as a bad line", %{path: path} do
    File.write!(path, [
      token_count(10, usage(100, 0, 10)),
      token_count(11, %{}),
      token_count(12, Map.delete(usage(100, 0, 10), "input_tokens")),
      token_count(13, %{usage(100, 0, 10) | "output_tokens" => nil}),
      token_count(14, usage(130, 0, 12))
    ])

    assert {:ok, calls, _, 3} = Codex.read(path, nil)
    assert counts(calls) == [{100, 0, 0, 10}, {30, 0, 0, 2}]
  end

  test "does not count old calls again after an old file is replaced", %{
    tmp_dir: tmp_dir,
    path: path
  } do
    lines = [
      turn_context("gpt-a"),
      token_count(10, usage(10, 0, 1)),
      token_count(20, usage(30, 0, 3))
    ]

    File.write!(path, lines)
    assert {:ok, [_, _], position} = Codex.read(path, nil)

    other = Path.join(tmp_dir, "other")
    File.write!(other, [lines, token_count(30, usage(60, 0, 6))])
    File.rename!(other, path)

    # The skipped calls still move the running totals.
    assert {:ok, [%Call{model: "gpt-a"} = call], position} = Codex.read(path, position)
    assert call.at == at(30)
    assert counts([call]) == [{30, 0, 0, 3}]

    File.write!(path, token_count(40, usage(70, 0, 7)), [:append])
    assert {:ok, [next], _} = Codex.read(path, position)
    assert counts([next]) == [{10, 0, 0, 1}]
  end

  test "starts afresh when the file is cut", %{path: path} do
    File.write!(path, [
      turn_context("gpt-a"),
      token_count(10, usage(100, 0, 1)),
      record("resp_1", 20, usage(1, 0, 1))
    ])

    assert {:ok, [_, _], position} = Codex.read(path, nil)

    # Without the record, the running total, the model and the response id.
    File.write!(path, token_count(30, usage(200, 0, 2)))

    assert {:ok, [%Call{model: "unknown"} = call], _} = Codex.read(path, position)
    assert counts([call]) == [{200, 0, 0, 2}]
  end

  test "returns file errors as bare atoms", %{path: path} do
    assert Codex.read(path, nil) == {:error, :enoent}
  end

  test "finds session files in the date folders", %{tmp_dir: tmp_dir} do
    wanted = Path.join(tmp_dir, "2026/12/27/rollout-1.jsonl")
    File.mkdir_p!(Path.dirname(wanted))
    File.write!(wanted, "")
    File.write!(Path.join(tmp_dir, "2026/notes.txt"), "")

    assert Codex.files(tmp_dir) == [wanted]
  end
end

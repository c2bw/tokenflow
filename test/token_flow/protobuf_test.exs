defmodule TokenFlow.ProtobufTest do
  use ExUnit.Case, async: true

  alias TokenFlow.Protobuf

  test "decodes an empty message" do
    assert Protobuf.decode("") == {:ok, %{}}
  end

  test "decodes the four wire types" do
    data =
      <<0x08, 0x96, 0x01>> <>
        <<0x11, 5::little-64>> <>
        <<0x1A, 3, "abc">> <>
        <<0x25, 7::little-32>>

    assert Protobuf.decode(data) == {:ok, %{1 => [150], 2 => [5], 3 => ["abc"], 4 => [7]}}
  end

  test "keeps repeated fields in order and reads field numbers above 15" do
    assert Protobuf.decode(<<0x9A, 0x01, 1, "a", 0x08, 1, 0x9A, 0x01, 1, "b">>) ==
             {:ok, %{1 => [1], 19 => ["a", "b"]}}
  end

  test "decodes varints up to 64 bits, and no larger ones" do
    ones = :binary.copy(<<0xFF>>, 9)

    assert Protobuf.decode(<<0x08, ones::binary, 0x01>>) ==
             {:ok, %{1 => [0xFFFF_FFFF_FFFF_FFFF]}}

    assert Protobuf.decode(<<0x08, ones::binary, 0x02>>) == :error
    assert Protobuf.decode(<<0x08, ones::binary, 0x81, 0x00>>) == :error
  end

  test "refuses truncated input" do
    for data <- [
          <<0x80>>,
          <<0x08>>,
          <<0x08, 0x80>>,
          <<0x11, 0::56>>,
          <<0x1A>>,
          <<0x1A, 3, "ab">>,
          <<0x25, 0::24>>
        ] do
      assert Protobuf.decode(data) == :error
    end
  end

  test "refuses field number 0 and other wire types" do
    assert Protobuf.decode(<<0x00, 0x01>>) == :error

    for wire_type <- [3, 4, 6, 7] do
      assert Protobuf.decode(<<1::5, wire_type::3, 0::64>>) == :error
    end
  end
end

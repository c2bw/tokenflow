defmodule TokenFlow.Protobuf do
  @moduledoc """
  Decodes one level of a protobuf message without knowing its schema.
  """

  import Bitwise

  @max_varint 0xFFFF_FFFF_FFFF_FFFF

  @doc """
  Returns the values of each field, in the order in which they were written.

  Varints and fixed-size numbers come as unsigned integers. Strings, bytes and
  nested messages come as binaries, and a nested message is decoded by another
  call. These binaries are parts of `data` and keep it in memory; copy what is
  to be kept.

  Truncated input, field number 0, varints of more than 64 bits and the old
  group wire types give `:error`.
  """
  @spec decode(binary()) :: {:ok, %{pos_integer() => [non_neg_integer() | binary()]}} | :error
  def decode(data) when is_binary(data), do: fields(data, %{})

  defp fields("", fields) do
    {:ok, Map.new(fields, fn {field, values} -> {field, Enum.reverse(values)} end)}
  end

  defp fields(data, fields) do
    with {:ok, key, rest} when key >= 8 <- varint(data, 0, 0),
         {:ok, value, rest} <- value(key &&& 7, rest) do
      fields(rest, Map.update(fields, key >>> 3, [value], &[value | &1]))
    else
      _ -> :error
    end
  end

  defp value(0, data), do: varint(data, 0, 0)
  defp value(1, <<value::little-64, rest::binary>>), do: {:ok, value, rest}

  defp value(2, data) do
    with {:ok, size, rest} when size <= byte_size(rest) <- varint(data, 0, 0) do
      <<value::binary-size(^size), rest::binary>> = rest
      {:ok, value, rest}
    else
      _ -> :error
    end
  end

  defp value(5, <<value::little-32, rest::binary>>), do: {:ok, value, rest}
  defp value(_wire_type, _data), do: :error

  defp varint(<<more::1, bits::7, rest::binary>>, shift, value) when shift < 64 do
    case value ||| bits <<< shift do
      value when value > @max_varint -> :error
      value when more == 1 -> varint(rest, shift + 7, value)
      value -> {:ok, value, rest}
    end
  end

  defp varint(_data, _shift, _value), do: :error
end

defmodule TokenFlow.Config do
  @moduledoc """
  Reads the settings from environment variables, for `config/runtime.exs`.

  A variable that is empty counts as unset. The README lists them all.

  The token is not kept, only its hash. A message about a bad setting names the
  variable and never its value, as that could be the token put in the wrong
  place.
  """

  @min_token 32

  # Beyond the time that `TokenFlow.Store.rates/2` looks back, it would miss calls.
  @max_interval 30

  @type t :: %{
          token_hash: binary(),
          data_dir: Path.t(),
          bind: :inet.ip_address(),
          port: :inet.port_number(),
          interval: pos_integer(),
          claude_dir: Path.t(),
          codex_dir: Path.t(),
          agy_dir: Path.t(),
          pi_dir: Path.t()
        }

  @doc "Returns the settings in `env`, a map as of `System.get_env/0`."
  @spec load(%{String.t() => String.t()}) :: {:ok, t()} | {:error, String.t()}
  def load(env) do
    with {:ok, token} <- token(env),
         {:ok, bind} <- bind(env),
         {:ok, port} <- port(env),
         {:ok, interval} <- interval(env) do
      {:ok,
       %{
         token_hash: token_hash(token),
         data_dir: dir(env, "TOKEN_FLOW_DATA_DIR", "./data"),
         bind: bind,
         port: port,
         interval: interval,
         claude_dir: dir(env, "TOKEN_FLOW_CLAUDE_DIR", "~/.claude/projects"),
         codex_dir: dir(env, "TOKEN_FLOW_CODEX_DIR", "~/.codex/sessions"),
         agy_dir: dir(env, "TOKEN_FLOW_AGY_DIR", "~/.gemini/antigravity-cli/conversations"),
         pi_dir: dir(env, "TOKEN_FLOW_PI_DIR", "~/.pi/agent/sessions")
       }}
    end
  end

  @doc "Like `load/1`, but raises the message."
  @spec load!(%{String.t() => String.t()}) :: t()
  def load!(env) do
    case load(env) do
      {:ok, settings} -> settings
      {:error, message} -> raise "token_flow cannot start: " <> message
    end
  end

  @doc "The hash by which tokens are compared, all of the same length."
  @spec token_hash(binary()) :: binary()
  def token_hash(token), do: :crypto.hash(:sha256, token)

  defp token(env) do
    case {value(env, "TOKEN_FLOW_TOKEN"), value(env, "TOKEN_FLOW_TOKEN_FILE")} do
      {nil, nil} ->
        {:error, "Set TOKEN_FLOW_TOKEN or TOKEN_FLOW_TOKEN_FILE"}

      {token, nil} ->
        check_token(token, "TOKEN_FLOW_TOKEN")

      {nil, path} ->
        case File.read(path) do
          {:ok, content} ->
            check_token(content, "TOKEN_FLOW_TOKEN_FILE")

          {:error, reason} ->
            {:error, "TOKEN_FLOW_TOKEN_FILE names a file that cannot be read (#{reason})"}
        end

      _ ->
        {:error, "Set only one of TOKEN_FLOW_TOKEN and TOKEN_FLOW_TOKEN_FILE"}
    end
  end

  defp check_token(token, name) do
    with true <- String.valid?(token),
         token = String.trim(token),
         true <- String.length(token) >= @min_token do
      {:ok, token}
    else
      false -> {:error, "#{name} must hold a token of at least #{@min_token} characters"}
    end
  end

  defp bind(env) do
    address = value(env, "TOKEN_FLOW_BIND") || "127.0.0.1"

    case :inet.parse_strict_address(:binary.bin_to_list(address)) do
      {:ok, address} -> {:ok, address}
      {:error, _} -> {:error, "TOKEN_FLOW_BIND must be an IPv4 or IPv6 address"}
    end
  end

  defp port(env) do
    case Integer.parse(value(env, "TOKEN_FLOW_PORT") || "4100") do
      {port, ""} when port in 1..65_535 -> {:ok, port}
      _ -> {:error, "TOKEN_FLOW_PORT must be a number from 1 to 65535"}
    end
  end

  # In seconds.
  defp interval(env) do
    case Integer.parse(value(env, "TOKEN_FLOW_INTERVAL") || "5") do
      {interval, ""} when interval in 1..@max_interval ->
        {:ok, interval}

      _ ->
        {:error, "TOKEN_FLOW_INTERVAL must be a number of seconds from 1 to #{@max_interval}"}
    end
  end

  defp dir(env, name, default), do: Path.expand(value(env, name) || default)

  defp value(env, name) do
    case env[name] do
      "" -> nil
      value -> value
    end
  end
end

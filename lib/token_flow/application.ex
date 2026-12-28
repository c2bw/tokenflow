defmodule TokenFlow.Application do
  @moduledoc false

  use Application

  alias TokenFlow.Collector
  alias TokenFlow.CrashReport
  alias TokenFlow.Readers
  alias TokenFlow.Router
  alias TokenFlow.Store

  @impl true
  def start(_type, _args) do
    Logger.add_translator({CrashReport, :translate})
    children = children(Application.get_env(:token_flow, :settings))
    Supervisor.start_link(children, strategy: :rest_for_one, name: TokenFlow.Supervisor)
  end

  # There are no settings in tests, see `config/runtime.exs`.
  def children(nil), do: []

  def children(settings) do
    readers = [
      {:claude, Readers.Claude, settings.claude_dir},
      {:codex, Readers.Codex, settings.codex_dir},
      {:agy, Readers.Agy, settings.agy_dir},
      {:pi, Readers.Pi, settings.pi_dir}
    ]

    [
      {Store, dir: settings.data_dir},
      {Collector, readers: readers, interval: settings.interval * 1_000},
      {
        Bandit,
        # Bandit's messages about a bad request can quote a header line, and so
        # the token.
        plug: {Router, token_hash: settings.token_hash},
        ip: settings.bind,
        port: settings.port,
        http_options: [log_protocol_errors: false],
        http_2_options: [enabled: false],
        websocket_options: [enabled: false]
      }
    ]
  end
end

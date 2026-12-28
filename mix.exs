defmodule TokenFlow.MixProject do
  use Mix.Project

  def project do
    [
      app: :token_flow,
      version: "0.1.0",
      elixir: "~> 1.18",
      start_permanent: Mix.env() == :prod,
      deps: deps()
    ]
  end

  def application do
    [
      extra_applications: [:logger],
      mod: {TokenFlow.Application, []}
    ]
  end

  defp deps do
    [
      {:tempo_db, "~> 0.2"},
      {:exqlite, "~> 0.27"},
      {:bandit, "~> 1.5"},
      {:plug, "~> 1.16"},
      {:jason, "~> 1.2"}
    ]
  end
end

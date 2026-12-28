import Config

# Tests start their own processes, on folders of their own, and need no settings.
if config_env() != :test do
  config :token_flow, settings: TokenFlow.Config.load!(System.get_env())
end

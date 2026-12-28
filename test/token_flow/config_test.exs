defmodule TokenFlow.ConfigTest do
  use ExUnit.Case, async: true

  alias TokenFlow.Config

  @token String.duplicate("t0ken-", 6)
  @env %{"TOKEN_FLOW_TOKEN" => @token}

  defp error(env) do
    assert {:error, message} = Config.load(env)
    refute message =~ "t0ken"
    message
  end

  test "only the token is required, the rest has defaults" do
    assert {:ok, settings} = Config.load(@env)

    assert settings == %{
             token_hash: :crypto.hash(:sha256, @token),
             data_dir: Path.expand("./data"),
             bind: {127, 0, 0, 1},
             port: 4100,
             interval: 5,
             claude_dir: Path.expand("~/.claude/projects"),
             codex_dir: Path.expand("~/.codex/sessions"),
             agy_dir: Path.expand("~/.gemini/antigravity-cli/conversations"),
             pi_dir: Path.expand("~/.pi/agent/sessions")
           }
  end

  test "every setting can be set" do
    env =
      Map.merge(@env, %{
        "TOKEN_FLOW_DATA_DIR" => "/srv/data",
        "TOKEN_FLOW_BIND" => "::",
        "TOKEN_FLOW_PORT" => "8080",
        "TOKEN_FLOW_INTERVAL" => "2",
        "TOKEN_FLOW_CLAUDE_DIR" => "/in/claude",
        "TOKEN_FLOW_CODEX_DIR" => "/in/codex",
        "TOKEN_FLOW_AGY_DIR" => "/in/agy",
        "TOKEN_FLOW_PI_DIR" => "/in/pi"
      })

    assert {:ok, settings} = Config.load(env)

    assert %{data_dir: "/srv/data", bind: {0, 0, 0, 0, 0, 0, 0, 0}, port: 8080, interval: 2} =
             settings

    assert %{
             claude_dir: "/in/claude",
             codex_dir: "/in/codex",
             agy_dir: "/in/agy",
             pi_dir: "/in/pi"
           } =
             settings
  end

  test "an empty variable counts as unset" do
    env =
      Map.merge(@env, %{
        "TOKEN_FLOW_PORT" => "",
        "TOKEN_FLOW_INTERVAL" => "",
        "TOKEN_FLOW_TOKEN_FILE" => ""
      })

    assert {:ok, %{port: 4100, interval: 5}} = Config.load(env)
  end

  test "the token is trimmed" do
    assert {:ok, %{token_hash: hash}} = Config.load(%{"TOKEN_FLOW_TOKEN" => " \t#{@token}\r\n"})
    assert hash == :crypto.hash(:sha256, @token)
  end

  @tag :tmp_dir
  test "the token can come from a file", %{tmp_dir: dir} do
    path = Path.join(dir, "token")
    File.write!(path, "#{@token}\n")

    assert {:ok, %{token_hash: hash}} = Config.load(%{"TOKEN_FLOW_TOKEN_FILE" => path})
    assert hash == :crypto.hash(:sha256, @token)

    File.write!(path, "t0ken-short\n")

    assert error(%{"TOKEN_FLOW_TOKEN_FILE" => path}) =~
             "TOKEN_FLOW_TOKEN_FILE must hold a token of at least 32 characters"
  end

  test "a token file that cannot be read is named, its value is not" do
    message = error(%{"TOKEN_FLOW_TOKEN_FILE" => "/no/such/t0ken"})

    assert message == "TOKEN_FLOW_TOKEN_FILE names a file that cannot be read (enoent)"
  end

  test "a missing, short or doubled token is refused" do
    assert error(%{}) =~ "Set TOKEN_FLOW_TOKEN or TOKEN_FLOW_TOKEN_FILE"
    assert error(%{"TOKEN_FLOW_TOKEN" => "  "}) =~ "at least 32 characters"

    short = String.duplicate("t0ken-", 5) <> "x "
    assert error(%{"TOKEN_FLOW_TOKEN" => short}) =~ "TOKEN_FLOW_TOKEN must hold a token"

    both = Map.put(@env, "TOKEN_FLOW_TOKEN_FILE", "/run/secrets/token")
    assert error(both) =~ "Set only one of TOKEN_FLOW_TOKEN and TOKEN_FLOW_TOKEN_FILE"
  end

  test "a bad address or port names the variable" do
    for bind <- ["localhost", "127.1", "1.2.3.4:80", "t0ken", <<255>>] do
      assert error(Map.put(@env, "TOKEN_FLOW_BIND", bind)) =~ "TOKEN_FLOW_BIND"
    end

    for port <- ["0", "65536", "-1", "80x", "t0ken"] do
      assert error(Map.put(@env, "TOKEN_FLOW_PORT", port)) =~ "TOKEN_FLOW_PORT"
    end
  end

  test "an interval is of 1 to 30 whole seconds" do
    for good <- [1, 30] do
      env = Map.put(@env, "TOKEN_FLOW_INTERVAL", "#{good}")
      assert {:ok, %{interval: ^good}} = Config.load(env)
    end

    for bad <- ["0", "31", "-1", "2.5", "5s", "t0ken"] do
      assert error(Map.put(@env, "TOKEN_FLOW_INTERVAL", bad)) =~
               "TOKEN_FLOW_INTERVAL must be a number of seconds from 1 to 30"
    end
  end

  test "load! raises the message" do
    assert_raise RuntimeError, ~r/token_flow cannot start: Set TOKEN_FLOW_TOKEN/, fn ->
      Config.load!(%{})
    end
  end
end

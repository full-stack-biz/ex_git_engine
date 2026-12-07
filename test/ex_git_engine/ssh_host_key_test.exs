defmodule ExGitEngine.SshHostKeyTest do
  @moduledoc """
  SSH clone and fetch with a PEM key verify the server against the given host keys, or
  against `~/.ssh/known_hosts` without them.

  libgit2 reads `HOME` once, when the NIF loads, so each call runs in its own VM.
  """
  use ExUnit.Case, async: true

  alias ExGitEngine.Git

  defmodule KeyCallback do
    @moduledoc "SSH daemon keys: one RSA host key; accepts any client key and reports it."
    @behaviour :ssh_server_key_api

    @impl true
    def host_key(alg, opts) when alg in [:"rsa-sha2-256", :"rsa-sha2-512"],
      do: {:ok, opts[:key_cb_private][:host_key]}

    def host_key(_alg, _opts), do: {:error, :no_key}

    @impl true
    def is_auth_key(_key, _user, opts) do
      send(opts[:key_cb_private][:test], :client_key_offered)
      true
    end
  end

  setup do
    {:ok, _} = Application.ensure_all_started(:ssh)
    host_key = rsa_key()

    {:ok, daemon} =
      :ssh.daemon({127, 0, 0, 1}, 0,
        key_cb: {KeyCallback, host_key: host_key, test: self()},
        auth_methods: ~c"publickey",
        shell: :disabled,
        exec: :disabled,
        subsystems: []
      )

    {:ok, info} = :ssh.daemon_info(daemon)

    home = Path.join(System.tmp_dir!(), "ssh-host-key-#{System.unique_integer([:positive])}")
    File.mkdir_p!(Path.join(home, ".ssh"))

    pem = :public_key.pem_encode([:public_key.pem_entry_encode(:RSAPrivateKey, rsa_key())])
    File.write!(Path.join(home, "client.pem"), pem)

    on_exit(fn ->
      :ssh.stop_daemon(daemon)
      File.rm_rf!(home)
    end)

    %{home: home, port: info[:port], host_key: host_key}
  end

  for operation <- [:clone, :fetch] do
    describe "#{operation}" do
      @describetag operation: operation

      test "refuses a host that is not in known_hosts", ctx do
        assert run(ctx) =~ "invalid or unknown remote ssh hostkey"
        refute_received :client_key_offered
      end

      test "refuses a host whose key differs from known_hosts", ctx do
        trust(ctx, rsa_key())

        assert run(ctx) =~ "invalid or unknown remote ssh hostkey"
        refute_received :client_key_offered
      end

      test "authenticates to a host whose key is in known_hosts", ctx do
        trust(ctx, ctx.host_key)

        refute run(ctx) =~ "hostkey"
        assert_received :client_key_offered
      end

      test "authenticates to a host whose key is in the given host keys", ctx do
        refute run(ctx, [public_blob(rsa_key()), public_blob(ctx.host_key)]) =~ "hostkey"
        assert_received :client_key_offered
      end

      test "given host keys replace known_hosts", ctx do
        trust(ctx, ctx.host_key)

        for host_keys <- [[], [public_blob(rsa_key())]] do
          assert run(ctx, host_keys) =~ "invalid or unknown remote ssh hostkey"
          refute_received :client_key_offered
        end
      end
    end
  end

  test "raises when the host keys are not a list of binaries", %{home: home} do
    url = "ssh://git@127.0.0.1:1/repo.git"

    for auth <- [{"pem", :any}, {"pem", ["key", :any]}, {"pem", ["key" | "tail"]}, {:pem, []}] do
      assert_raise ArgumentError, fn -> Git.repository_clone(url, home, true, [], auth) end
      assert_raise ArgumentError, fn -> Git.repository_fetch(home, url, [], auth) end
    end
  end

  defp rsa_key, do: :public_key.generate_key({:rsa, 2048, 65_537})

  defp public_blob({:RSAPrivateKey, _, n, e, _, _, _, _, _, _, _}),
    do: :ssh_message.ssh2_pubkey_encode({:RSAPublicKey, n, e})

  defp trust(%{home: home, port: port}, key) do
    key = Base.encode64(public_blob(key))
    File.write!(Path.join(home, ".ssh/known_hosts"), "[127.0.0.1]:#{port} ssh-rsa #{key}\n")
  end

  defp run(%{home: home, port: port, operation: operation}, host_keys \\ nil) do
    url = "ssh://git@127.0.0.1:#{port}/repo.git"

    code = """
    alias ExGitEngine.Git
    pem = File.read!(#{inspect(Path.join(home, "client.pem"))})
    path = #{inspect(Path.join(home, "repo"))}
    host_keys = #{inspect(host_keys, limit: :infinity)}
    auth = if host_keys, do: {pem, host_keys}, else: pem

    result =
      case #{inspect(operation)} do
        :clone ->
          Git.repository_clone(#{inspect(url)}, path, true, [], auth)

        :fetch ->
          {:ok, _} = Git.repository_init(path, true)
          Git.repository_fetch(path, #{inspect(url)}, ["+refs/heads/*:refs/heads/*"], auth)
      end

    {:error, _} = result
    IO.inspect(result)
    """

    script = Path.join(home, "run.exs")
    File.write!(script, code)

    # erl directly: version manager shims for `elixir` need the real HOME
    erl = Path.join([:code.root_dir(), "bin", "erl"])
    paths = Enum.flat_map([:elixir, :ex_git_engine], &["-pa", Application.app_dir(&1, "ebin")])

    eval =
      ~s|{ok,_}=application:ensure_all_started(elixir),'Elixir.Code':require_file(<<"#{script}">>),halt(0).|

    {output, status} =
      System.cmd(erl, ["-noshell"] ++ paths ++ ["-eval", eval],
        env: [{"HOME", home}],
        stderr_to_stdout: true
      )

    assert status == 0, output
    output
  end
end

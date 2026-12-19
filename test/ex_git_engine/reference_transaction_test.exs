defmodule ExGitEngine.ReferenceTransactionTest do
  use ExUnit.Case, async: true

  alias ExGitEngine.{Git, GitAgent}
  alias ExGitEngine.WireProtocol.ReceivePack

  defmodule Repo do
    defstruct []
  end

  defimpl ExGitEngine.GitRepo, for: Repo do
    def get_agent(_repo), do: {:error, :unused}
    def pre_push(_repo, _cmds), do: :ok
    def push(repo, _cmds), do: {:ok, repo}
  end

  setup do
    path = Path.join(System.tmp_dir(), "ex_git_engine-cas-#{:erlang.unique_integer([:positive])}")
    File.mkdir_p!(path)
    cmd = fn args -> System.cmd("git", ["-C", path | args], stderr_to_stdout: true) end
    cmd.(["init", "-q", "--initial-branch=main"])
    cmd.(["config", "user.email", "test@example.com"])
    cmd.(["config", "user.name", "Test"])

    oids =
      for n <- 1..3 do
        File.write!(Path.join(path, "file.txt"), "v#{n}\n")
        cmd.(["add", "."])
        cmd.(["commit", "-q", "-m", "commit #{n}"])
        {oid, 0} = cmd.(["rev-parse", "HEAD"])
        Git.oid_parse(String.trim(oid))
      end

    [a, b, c] = oids
    {_, 0} = cmd.(["update-ref", "refs/heads/main", Git.oid_fmt(a)])
    on_exit(fn -> File.rm_rf!(path) end)

    {:ok, repo} = Git.repository_open(path)
    %{path: path, repo: repo, a: a, b: b, c: c}
  end

  defp tip(repo), do: Git.reference_to_id(repo, "refs/heads/main")

  describe "GitAgent.reference_transaction/3" do
    test "swaps through the agent and refuses a stale expectation", %{
      path: path,
      a: a,
      b: b,
      c: c
    } do
      {:ok, agent} = GitAgent.start_link(path)
      assert :ok = GitAgent.reference_transaction(agent, [{"refs/heads/main", a, b}])

      assert {:error, {:stale_ref, "refs/heads/main"}} =
               GitAgent.reference_transaction(agent, [{"refs/heads/main", a, c}])

      assert {:ok, %{oid: ^b}} = GitAgent.reference(agent, "refs/heads/main")
    end
  end

  describe "Git.reference_transaction/2" do
    test "writes every ref when all still hold their expected oids", %{repo: repo, a: a, b: b} do
      assert :ok =
               Git.reference_transaction(repo, [
                 {"refs/heads/main", a, b},
                 {"refs/heads/new", :undefined, a}
               ])

      assert {:ok, ^b} = tip(repo)
      assert {:ok, ^a} = Git.reference_to_id(repo, "refs/heads/new")
    end

    test "writes nothing when a later ref has moved", %{repo: repo, a: a, b: b, c: c} do
      :ok = Git.reference_transaction(repo, [{"refs/heads/other", :undefined, c}])

      assert {:error, {:stale_ref, "refs/heads/other"}} =
               Git.reference_transaction(repo, [
                 {"refs/heads/main", a, b},
                 {"refs/heads/other", a, b}
               ])

      assert {:ok, ^a} = tip(repo)
      assert {:ok, ^c} = Git.reference_to_id(repo, "refs/heads/other")
    end

    test "a create refuses an existing ref", %{repo: repo, b: b} do
      assert {:error, {:stale_ref, "refs/heads/main"}} =
               Git.reference_transaction(repo, [{"refs/heads/main", :undefined, b}])
    end

    test "a delete happens only from the expected oid", %{repo: repo, a: a, b: b} do
      assert {:error, {:stale_ref, "refs/heads/main"}} =
               Git.reference_transaction(repo, [{"refs/heads/main", b, :undefined}])

      assert {:ok, ^a} = tip(repo)
      assert :ok = Git.reference_transaction(repo, [{"refs/heads/main", a, :undefined}])
      assert {:error, _} = tip(repo)
    end

    test "rejects malformed updates", %{repo: repo, a: a} do
      assert_raise ArgumentError, fn -> Git.reference_transaction(repo, []) end

      assert_raise ArgumentError, fn ->
        Git.reference_transaction(repo, [{"refs/heads/main", binary_part(a, 0, 19), a}])
      end
    end
  end

  describe "push_cmds/4 writes with compare-and-swap" do
    test "a stale delete is refused", %{path: path, a: a, b: b} do
      {:ok, agent} = GitAgent.start_link(path)

      assert {:ok, %{"refs/heads/main" => :stale_ref}} =
               ReceivePack.push_cmds(%Repo{}, agent, [{:delete, b, "refs/heads/main"}])

      assert {:ok, %{oid: ^a}} = GitAgent.reference(agent, "refs/heads/main")
    end

    test "an atomic push writes all refs", %{path: path, a: a} do
      {:ok, agent} = GitAgent.start_link(path)
      new = commit_on(path, a, "next")

      cmds = [{:update, a, new, "refs/heads/main"}, {:create, new, "refs/heads/topic"}]
      assert {:ok, %{}} = ReceivePack.push_cmds(%Repo{}, agent, cmds, true)
      assert {:ok, %{oid: ^new}} = GitAgent.reference(agent, "refs/heads/main")
      assert {:ok, %{oid: ^new}} = GitAgent.reference(agent, "refs/heads/topic")
    end

    test "an ordinary update still lands", %{path: path, a: a} do
      {:ok, agent} = GitAgent.start_link(path)
      new = commit_on(path, a, "next")

      assert {:ok, %{}} =
               ReceivePack.push_cmds(%Repo{}, agent, [{:update, a, new, "refs/heads/main"}])

      assert {:ok, %{oid: ^new}} = GitAgent.reference(agent, "refs/heads/main")
    end
  end

  # A commit with parent `parent`, written without moving any ref.
  defp commit_on(path, parent, message) do
    {tree, 0} = System.cmd("git", ["-C", path, "rev-parse", "#{Git.oid_fmt(parent)}^{tree}"])

    {oid, 0} =
      System.cmd(
        "git",
        ["-C", path, "commit-tree", String.trim(tree), "-p", Git.oid_fmt(parent), "-m", message],
        env: [
          {"GIT_AUTHOR_NAME", "T"},
          {"GIT_AUTHOR_EMAIL", "t@e"},
          {"GIT_COMMITTER_NAME", "T"},
          {"GIT_COMMITTER_EMAIL", "t@e"}
        ]
      )

    Git.oid_parse(String.trim(oid))
  end
end

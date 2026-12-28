defmodule ExGitEngine.GitAgent do
  @moduledoc ~S"""
  High-level API for running Git commands on a repository.

  This module provides an API to manipulate Git repositories. In contrast to `ExGitEngine.Git`, it offers
  an abstraction for serializing Git commands via message passing. By doing so it allows multiple processes
  to manipulate a single repository simultaneously (see “Thread safety” in `ExGitEngine.Git` module).

  At it core `ExGitEngine.GitAgent` implements `GenServer`. Therefore it makes it easy to fit into a supervision
  tree and furthermore, in a distributed environment.

  An other major benefit is support for caching command results. In their nature Git objects are immutable;
  that is, once they have been created and stored in the data store, they cannot be modified. This allows for
  very naive caching strategy implementations without having to deal with cache invalidation.

  ## Example

  Let's start by rewriting the example exposed in the `ExGitEngine.Git` module:

  ```elixir
  alias ExGitEngine.GitAgent

  # load repository
  {:ok, agent} = GitAgent.start_link("tmp/my-repo.git")

  # fetch master branch
  {:ok, branch} = GitAgent.branch(agent, "master")

  # fetch commit pointed by master
  {:ok, commit} = GitAgent.peel(agent, branch)

  # fetch commit author & message
  {:ok, author} = GitAgent.commit_author(agent, commit)
  {:ok, message} = GitAgent.commit_message(agent, commit)

  IO.puts "Last commit by #{author.name} <#{author.email}>:"
  IO.puts message
  ```

  This look very similar to the original example altought the API slightly differs.

  You might have noticed that the first argument of each Git function is `agent`. In our example the agent is
  a PID referencing a dedicated process started with `start_link/1`.

  Note that replacing `start_link/1` with `ExGitEngine.Git.repository_open/1` would print the exact same output.
  This works because `t:agent/0` can be either a process id (PID) or a `t:ExGitEngine.Git.repo/0`.

  ## Transactions

  You can execute a serie of commands inside a transaction.

  In the following example, we use `transaction/2` to retrieve all informations for a given commit:

  ```
  def commit_info(agent, commit) do
    GitAgent.transaction(agent, fn agent ->
      with {:ok, author} <- GitAgent.commit_author(agent, commit),
           {:ok, committer} <- GitAgent.commit_committer(agent, commit),
           {:ok, message} <- GitAgent.commit_message(agent, commit),
           {:ok, parents} <- GitAgent.commit_parents(agent, commit),
           {:ok, timestamp} <- GitAgent.commit_timestamp(agent, commit),
           {:ok, gpg_sig} <- GitAgent.commit_gpg_signature(agent, commit) do
        {:ok, %{
          oid: commit.oid,
          author: author,
          committer: committer,
          message: message,
          parents: Enum.to_list(parents),
          timestamp: timestamp,
          gpg_sig: gpg_sig
        }}
      end
    end)
  end
  ```

  Transactions provide a simple entry point for implementing more complex commands. The function is
  executed by the agent in a single request; avoiding the costs of making six consecutive `GenServer.call/3`.

  ## Caching

  You can also use transactions to cache the result of a function.

  Let's rewrite the previous example and give the transaction a cache key for this purpose:

  ```
  def commit_info(agent, commit) do
    GitAgent.transaction(agent, {:commit_info, commit.oid}, fn agent -> ...  end)
  end
  ```

  By passing a cache key as 2nd argument, we tell `ExGitEngine.GitAgent` to leverage caching for the transaction.
  In our case we are using the commit oid to store and retrieve additional informations.

  Here's the log output for two consecutive `commit_info/2` calls with the same commit:

  ```log
  [debug] [Git Agent] transaction(:commit_info, "b662d32") executed in 361 µs
  [debug] [Git Agent] > commit_author(<GitCommit:b662d32>) executed in 6 µs
  [debug] [Git Agent] > commit_committer(<GitCommit:b662d32>) executed in 5 µs
  [debug] [Git Agent] > commit_message(<GitCommit:b662d32>) executed in 1 µs
  [debug] [Git Agent] > commit_parents(<GitCommit:b662d32>) executed in 4 µs
  [debug] [Git Agent] > commit_timestamp(<GitCommit:b662d32>) executed in 11 µs
  [debug] [Git Agent] > commit_gpg_signature(<GitCommit:b662d32>) executed in 6 µs
  [debug] [Git Agent] transaction(:commit_info, "b662d32") executed in ⚡ 3 µs
  ```

  We can observe that the first call executes the different commands one by one and cache the result while
  the second call fetches the result directly from the cache without having to actually run the transaction.

  Note that `transaction/3` can be called recursively and still benefit from caching at each stage.

  ## Lazy enumerables

  Functions such as `references/2`, `history/3`, `tree_entries/3`, `commit_parents/2` return streamable
  Git resources (see `ExGitEngine.GitStream`). Due to their laziness, these functions do not actually compute any
  operations. Instead they return a stream meant to be enumerated at a later moment.

  Here's a brief example:

  ```
  # fetch HEAD
  {:ok, head} = GitAgent.head(agent)

  # fetch commit history
  {:ok, stream} = GitAgent.history(agent, head)

  # iterate and print first 10 commits
  for commit <- Enum.take(stream, 10), commit_info = commit_info!(agent, commit) do
    IO.puts "commit #{Git.oid_fmt(commit.oid)}"
    IO.puts "Author: #{commit_info.author.name} <#{commit_info.author.email}>"
    IO.puts "Date: #{commit_info.timestamp}"
    IO.puts commit_info.message
  end
  ```

  Let's have a look at the logs when running the previous example:

  ```log
  [debug] [Git Agent] head() executed in 5.83 ms
  [debug] [Git Agent] history(<GitRef:refs/heads/master>, [], stream_chunk_size: 1000) executed in 1.52 ms
  [debug] [Git Agent] history(<GitRef:refs/heads/master>, [], stream_chunk_size: 1000) streamed 1000 items in 20.81 ms
  [debug] [Git Agent] transaction(#Function<0.117787472/1 in commit_info/2>) executed in 6.42 ms
  [debug] [Git Agent] > commit_author(<GitCommit:13b8228>) executed in 4.59 ms
  [debug] [Git Agent] > commit_committer(<GitCommit:13b8228>) executed in 7 µs
  [debug] [Git Agent] > commit_message(<GitCommit:13b8228>) executed in 1 µs
  [debug] [Git Agent] > commit_parents(<GitCommit:13b8228>, []) executed in 8 µs
  [debug] [Git Agent] > commit_timestamp(<GitCommit:13b8228>) executed in 3 µs
  [debug] [Git Agent] > commit_gpg_signature(<GitCommit:13b8228>) executed in 8 µs
  commit 13b822815a1b321dbe1a97e685c2c2ffe2e6beef
  Author: Mario Flach <m.flach@almightycouch.com>
  Date: 2021-10-02 19:55:09Z
  Small fix in GitGud.Web.CodebaseController

  [debug] [Git Agent] transaction(#Function<0.117787472/1 in commit_info/2>) executed in 316 µs
  [debug] [Git Agent] > commit_author(<GitCommit:79de857>) executed in 10 µs
  [debug] [Git Agent] > commit_committer(<GitCommit:79de857>) executed in 5 µs
  [debug] [Git Agent] > commit_message(<GitCommit:79de857>) executed in 3 µs
  [debug] [Git Agent] > commit_parents(<GitCommit:79de857>, []) executed in 4 µs
  [debug] [Git Agent] > commit_timestamp(<GitCommit:79de857>) executed in 4 µs
  [debug] [Git Agent] > commit_gpg_signature(<GitCommit:79de857>) executed in 10 µs
  commit 79de8573d20a1ebd51b0e2c793b390112f6f4c09
  Author: Mario Flach <m.flach@almightycouch.com>
  Date: 2021-10-02 19:47:50Z
  Small fix in GitGud.Web.BranchSelectLive

  ...
  ```

  To understand how `ExGitEngine.GitAgent` handles streams, the 2nd and third lines are quite relevant:

  ```log
  [debug] [Git Agent] history(<GitRef:refs/heads/master>, [], stream_chunk_size: 1000) executed in 1.52 ms
  [debug] [Git Agent] history(<GitRef:refs/heads/master>, [], stream_chunk_size: 1000) streamed 1000 items in 20.81 ms
  ```

  We can deduce that our `history/2` call coresponds to the 1st line while enumerating the stream with
  `Enum.take/2` corresponds to the 2nd line. You might have noticed that we actually streamed 1000
  commits event though we only asked for 10. We'll solve that mistery in a bit but first, let's see
  what's happening under the hood.

  Internally, `ExGitEngine.GitAgent` ensures that the stream computation happens on the dedicated `agent`
  process. This involves streaming items between processes.
  Each time you pull data from the `ExGitEngine.GitStream`, an internal `GenServer.call/2` will fetch new
  data from the associated `agent`. This happens in a seamless and transparent manner.

  Stream related functions like `history/3` take an optional `:stream_chunk_size` option which is used
  to reduced the amount of round-trips between processes. It's default to 1000 but can be overwritten:

  ```
  {:ok, stream} = GitAgent.history(agent, head, stream_chunk_size: 3)
  for commit <- Enum.take(stream, 10) do
    IO.puts "commit #{Git.oid_fmt(commit.oid)}"
  end
  ```

  ```logs
  [debug] [Git Agent] history(<GitRef:refs/heads/master>, [], stream_chunk_size: 3) executed in 138 µs
  [debug] [Git Agent] history(<GitRef:refs/heads/master>, [], stream_chunk_size: 3) streamed 3 items in 139 µs
  [debug] [Git Agent] history(<GitRef:refs/heads/master>, [], stream_chunk_size: 3) streamed 3 items in 127 µs
  [debug] [Git Agent] history(<GitRef:refs/heads/master>, [], stream_chunk_size: 3) streamed 3 items in 86 µs
  [debug] [Git Agent] history(<GitRef:refs/heads/master>, [], stream_chunk_size: 3) streamed 3 items in 88 µs
  commit 13b822815a1b321dbe1a97e685c2c2ffe2e6beef
  commit 79de8573d20a1ebd51b0e2c793b390112f6f4c09
  commit cb7ce2e33cfe8dc21b54b95afce12cd390ef3ca6
  commit 3a43dea794d15d0f991824ebce176025715a5d24
  commit 272c85c2c0198ea0da62db28350d6adabaffc650
  commit 3b0575b43678826f4bd0b487151552443487a557
  commit f1e09e7e7c59d5eed32af3b2d3520e8c1f310282
  commit d9f0ab452985f6a4d8cdc5f72675d308c8c87255
  commit 5253d6d5b7068e88beaf7d8254f76881ca909eba
  commit 171d3b53bdb83cf1a10ed96d79fcc703e3c7ee27
  ```

  ## Garbage collector

  A small note about memory management and garbage collection.

  The basic idea behind `ExGitEngine.GitAgent` is to provide a enhanced experience for `ExGitEngine.Git` functions
  by running commands on a repository in a dedicated `GenServer`.

  You pay a small latency penalty due to process comunication but have a safe way for interacting with
  repositories in a concurrent environment out of the box.

  Erlang relies on a reference counting garbage collection for NIF resources. This implies that resources
  such as `ExGitEngine.GitCommit`, `ExGitEngine.GitTag`, `ExGitEngine.GitBlob`, and `ExGitEngine.GitTree` are not deallocated
  until the last reference is garbage collected by the VM.

  Note that this does not apply accross nodes. But don't worry, `ExGitEngine.GitAgent` has you covered and will
  automatically track resources for client processes running on different nodes for you.
  """
  use GenServer

  alias ExGitEngine.{
    Git,
    GitBlob,
    GitCommit,
    GitDiff,
    GitError,
    GitIndex,
    GitIndexEntry,
    GitOdb,
    GitPatch,
    GitRef,
    GitRepo,
    GitStream,
    GitTag,
    GitTree,
    GitTreeEntry,
    GitWritePack,
    JobLimiter
  }

  @behaviour ExGitEngine.Cache

  @type agent :: pid | Git.repo()

  @type git_object :: GitCommit.t() | GitBlob.t() | GitTree.t() | GitTag.t()
  @type git_revision :: GitRef.t() | GitTag.t() | GitCommit.t()

  @default_config Map.new(
                    Application.compile_env(:ex_git_engine, __MODULE__, %{
                      stream_chunk_size: 1_000,
                      timeout: 5_000,
                      idle_timeout: :infinity
                    })
                  )

  @exec_opts [:timeout]
  @diff_files_page 1_000
  @diff_files_max_page 5_000

  @doc """
  Starts a Git agent linked to the current process for the repository at the given `path`.
  """
  @spec start_link(Path.t(), keyword) :: GenServer.on_start()
  def start_link(path, opts \\ []) do
    {agent_opts, server_opts} = Keyword.split(opts, [:cache | Map.keys(@default_config)])
    GenServer.start_link(__MODULE__, {path, agent_opts}, server_opts)
  end

  @doc """
  Returns `true` if the repository is empty; otherwise returns `false`.
  """
  @spec empty?(agent, keyword) :: {:ok, boolean} | {:error, term}
  def empty?(agent, opts \\ []), do: exec(agent, :empty?, opts)

  @doc """
  Returns the ODB.
  """
  @spec odb(agent, keyword) :: {:ok, GitOdb.t()}
  def odb(agent, opts \\ []), do: exec(agent, :odb, opts)

  @doc """
  Return the raw data of the `odb` object with the given `oid`.
  """
  @spec odb_read(agent, GitOdb.t(), Git.oid(), keyword) ::
          {:ok, {Git.obj_type(), binary}} | {:error, term}
  def odb_read(agent, odb, oid, opts \\ []), do: exec(agent, {:odb_read, odb, oid}, opts)

  @doc """
  Writes the given `data` into the `odb`.
  """
  @spec odb_write(agent, GitOdb.t(), binary, atom, keyword) :: {:ok, Git.oid()} | {:error, term}
  def odb_write(agent, odb, data, type, opts \\ []),
    do: exec(agent, {:odb_write, odb, data, type}, opts)

  @doc """
  Returns `true` if the given `oid` exists in `odb`; elsewise returns `false`.
  """
  @spec odb_object_exists?(agent, GitOdb.t(), Git.oid(), keyword) ::
          {:ok, boolean} | {:error, term}
  def odb_object_exists?(agent, odb, oid, opts \\ []),
    do: exec(agent, {:odb_object_exists?, odb, oid}, opts)

  @doc """
  Returns an ODB writepack.
  """
  @spec odb_writepack(agent, keyword) :: {:ok, GitWritePack.t()} | {:error, term}
  def odb_writepack(agent, opts \\ []), do: exec(agent, :odb_writepack, opts)

  @doc """
  Appends `data` to the given `writepack`.
  """
  @spec odb_writepack_append(
          agent,
          GitWritePack.t(),
          binary,
          Git.odb_writepack_progress(),
          keyword
        ) :: {:ok, Git.odb_writepack_progress()} | {:error, term}
  def odb_writepack_append(agent, writepack, data, progress, opts \\ []),
    do: exec(agent, {:odb_writepack_append, writepack, data, progress}, opts)

  @doc """
  Commits the given `writepack` to the ODB.
  """
  @spec odb_writepack_commit(agent, GitWritePack.t(), Git.odb_writepack_progress(), keyword) ::
          {:ok, Git.odb_writepack_progress()} | {:error, term}
  def odb_writepack_commit(agent, writepack, progress, opts \\ []),
    do: exec(agent, {:odb_writepack_commit, writepack, progress}, opts)

  @doc """
  Returns the Git reference for `HEAD`.
  """
  @spec head(agent, keyword) :: {:ok, GitRef.t()} | {:error, term}
  def head(agent, opts \\ []), do: exec(agent, :head, opts)

  @doc """
  Returns all Git branches.
  """
  @spec branches(agent, keyword) :: {:ok, Enumerable.t()} | {:error, term}
  def branches(agent, opts \\ []) do
    {exec_opts, opts} = pop_exec_opts(opts)
    {with_target, opts} = Keyword.pop(opts, :with)

    if with_target,
      do: exec(agent, {:references_with, with_target, "refs/heads/*", opts}, exec_opts),
      else: exec(agent, {:references, "refs/heads/*", opts}, exec_opts)
  end

  @doc """
  Returns the Git branch with the given `name`.
  """
  @spec branch(agent, binary, keyword) ::
          {:ok, GitRef.t() | {GitRef.t(), GitCommit.t()}} | {:error, term}
  def branch(agent, name, opts \\ []) do
    {with_target, opts} = Keyword.pop(opts, :with)

    if with_target,
      do: exec(agent, {:reference_with, with_target, "refs/heads/" <> name, :undefined}, opts),
      else: exec(agent, {:reference, "refs/heads/" <> name, :undefined}, opts)
  end

  @doc """
  Returns all Git tags.
  """
  @spec tags(agent, keyword) :: {:ok, Enumerable.t()} | {:error, term}
  def tags(agent, opts \\ []) do
    {exec_opts, opts} = pop_exec_opts(opts)
    {with_target, opts} = Keyword.pop(opts, :with)
    opts = Keyword.put(opts, :target, :tag)

    if with_target,
      do: exec(agent, {:references_with, with_target, "refs/tags/*", opts}, exec_opts),
      else: exec(agent, {:references, "refs/tags/*", opts}, exec_opts)
  end

  @doc """
  Returns the Git tag with the given `name`.
  """
  @spec tag(agent, binary, keyword) ::
          {:ok, GitRef.t() | GitTag.t() | {GitRef.t() | GitTag.t(), GitCommit.t()}}
          | {:error, term}
  def tag(agent, name, opts \\ []) do
    {with_target, opts} = Keyword.pop(opts, :with)

    if with_target,
      do: exec(agent, {:reference_with, with_target, "refs/tags/" <> name, :tag}, opts),
      else: exec(agent, {:reference, "refs/tags/" <> name, :tag}, opts)
  end

  @doc """
  Returns the Git tag author of the given `tag`.
  """
  @spec tag_author(agent, GitTag.t(), keyword) :: {:ok, map} | {:error, term}
  def tag_author(agent, tag, opts \\ []), do: exec(agent, {:tag_author, tag}, opts)

  @doc """
  Returns the Git tag message of the given `tag`.
  """
  @spec tag_message(agent, GitTag.t(), keyword) :: {:ok, binary} | {:error, term}
  def tag_message(agent, tag, opts \\ []), do: exec(agent, {:tag_message, tag}, opts)

  @doc """
  Returns all Git references matching the given `glob`.
  """
  @spec references(agent, keyword) :: {:ok, Enumerable.t()} | {:error, term}
  def references(agent, opts \\ []) do
    {exec_opts, opts} = pop_exec_opts(opts)
    {glob, opts} = Keyword.pop(opts, :glob, :undefined)
    {with_target, opts} = Keyword.pop(opts, :with)

    if with_target,
      do: exec(agent, {:references_with, with_target, glob, opts}, exec_opts),
      else: exec(agent, {:references, glob, opts}, exec_opts)
  end

  @doc """
  Returns the Git reference with the given `name`.
  """
  @spec reference(agent, binary, keyword) ::
          {:ok, GitRef.t() | {GitRef.t(), GitCommit.t()}} | {:error, term}
  def reference(agent, name, opts \\ []) do
    {with_target, opts} = Keyword.pop(opts, :with)

    if with_target,
      do: exec(agent, {:reference_with, with_target, name, :undefined}, opts),
      else: exec(agent, {:reference, name, :undefined}, opts)
  end

  @doc """
  Creates a reference with the given `name` and `target`.
  """
  @spec reference_create(agent, binary, atom, Git.oid() | binary, keyword) :: :ok | {:error, term}
  def reference_create(agent, name, type, target, opts \\ []) do
    {force, opts} = Keyword.pop(opts, :force, false)
    exec(agent, {:reference_create, name, type, target, force}, opts)
  end

  @doc """
  Applies ref updates all or nothing. See `ExGitEngine.Git.reference_transaction/2`.
  """
  @spec reference_transaction(
          agent,
          [{binary, Git.oid() | :undefined, Git.oid() | :undefined}],
          keyword
        ) ::
          :ok | {:error, {:stale_ref, binary}} | {:error, term}
  def reference_transaction(agent, updates, opts \\ []),
    do: exec(agent, {:reference_transaction, updates}, opts)

  @doc """
  Deletes a reference with the given `name`.
  """
  @spec reference_delete(agent, binary, keyword) :: :ok | {:error, term}
  def reference_delete(agent, name, opts \\ []), do: exec(agent, {:reference_delete, name}, opts)

  @doc """
  Returns the number of unique commits between two commit objects.
  """
  @spec graph_ahead_behind(agent, Git.oid(), Git.oid(), keyword) ::
          {:ok, {non_neg_integer, non_neg_integer}} | {:error, term}
  def graph_ahead_behind(agent, local, upstream, opts \\ []),
    do: exec(agent, {:graph_ahead_behind, local, upstream}, opts)

  @doc """
  Returns whether every one of `oids` is a commit that is one of `tips` or an ancestor of one.
  An oid that is missing or is not a commit gives `false`.
  """
  @spec reachable?(agent, [Git.oid()], [Git.oid()], keyword) :: {:ok, boolean} | {:error, term}
  def reachable?(agent, oids, tips, opts \\ []),
    do: exec(agent, {:reachable?, oids, tips}, opts)

  @doc """
  Returns the Git object with the given `oid`.
  """
  @spec object(agent, Git.oid(), keyword) :: {:ok, git_object} | {:error, term}
  def object(agent, oid, opts \\ []), do: exec(agent, {:object, oid}, opts)

  @doc """
  Returns the Git object matching the given `spec`.
  """
  @spec revision(agent, binary, keyword) ::
          {:ok, {GitBlob.t() | GitCommit.t() | GitTree.t() | GitTag.t(), GitRef.t() | nil}}
          | {:error, term}
  def revision(agent, spec, opts \\ []), do: exec(agent, {:revision, spec}, opts)

  @doc """
  Returns the author of the given `commit`.
  """
  @spec commit_author(agent, GitCommit.t(), keyword) :: {:ok, map} | {:error, term}
  def commit_author(agent, commit, opts \\ []), do: exec(agent, {:commit_author, commit}, opts)

  @doc """
  Returns the committer of the given `commit`.
  """
  @spec commit_committer(agent, GitCommit.t(), keyword) :: {:ok, map} | {:error, term}
  def commit_committer(agent, commit, opts \\ []),
    do: exec(agent, {:commit_committer, commit}, opts)

  @doc """
  Returns the message of the given `commit`.
  """
  @spec commit_message(agent, GitCommit.t(), keyword) :: {:ok, binary} | {:error, term}
  def commit_message(agent, commit, opts \\ []), do: exec(agent, {:commit_message, commit}, opts)

  @doc """
  Returns the timestamp of the given `commit`.
  """
  @spec commit_timestamp(agent, GitCommit.t(), keyword) :: {:ok, DateTime.t()} | {:error, term}
  def commit_timestamp(agent, commit, opts \\ []),
    do: exec(agent, {:commit_timestamp, commit}, opts)

  @doc """
  Returns the parent of the given `commit`.
  """
  @spec commit_parents(agent, GitCommit.t(), keyword) :: {:ok, Enumerable.t()} | {:error, term}
  def commit_parents(agent, commit, opts \\ []) do
    {exec_opts, opts} = pop_exec_opts(opts)
    exec(agent, {:commit_parents, commit, opts}, exec_opts)
  end

  @doc """
  Returns the GPG signature of the given `commit`.
  """
  @spec commit_gpg_signature(agent, GitCommit.t(), keyword) :: {:ok, binary} | {:error, term}
  def commit_gpg_signature(agent, commit, opts \\ []),
    do: exec(agent, {:commit_gpg_signature, commit}, opts)

  @doc """
  Returns the signed data of the given `commit` — the commit content with the
  signature header stripped. This is the byte sequence the commit signature
  covers, needed for signature verification.
  """
  @spec commit_raw(agent, GitCommit.t(), keyword) :: {:ok, binary} | {:error, term}
  def commit_raw(agent, commit, opts \\ []),
    do: exec(agent, {:commit_raw, commit}, opts)

  @doc """
  Creates a commit with the given `tree_oid` and `parents_oid`.
  """
  @spec commit_create(agent, map, map, binary, Git.oid(), [Git.oid()], keyword) ::
          {:ok, Git.oid()} | {:error, term}
  def commit_create(agent, author, committer, message, tree_oid, parents_oids, opts \\ []) do
    {update_ref, opts} = Keyword.pop(opts, :update_ref, :undefined)

    exec(
      agent,
      {:commit_create, update_ref, author, committer, message, tree_oid, parents_oids},
      opts
    )
  end

  @doc """
  Returns the content of the given `blob`.
  """
  @spec blob_content(agent, GitBlob.t(), keyword) :: {:ok, binary} | {:error, term}
  def blob_content(agent, blob, opts \\ []), do: exec(agent, {:blob_content, blob}, opts)

  @doc """
  Returns blame hunks for `path` in the repository.

  Each hunk map has: `:oid`, `:start_line` (1-based), `:line_count`, `:author_name`,
  `:author_email`, `:timestamp` (`DateTime`).
  """
  @spec blame(agent, Path.t(), keyword) :: {:ok, [map()]} | {:error, term}
  def blame(agent, path, opts \\ []) do
    {newest_commit, exec_opts} = Keyword.pop(opts, :newest_commit)
    exec(agent, {:blame, path, newest_commit}, exec_opts)
  end

  @doc """
  Returns the size in byte of the given `blob`.
  """
  @spec blob_size(agent, GitBlob.t(), keyword) :: {:ok, non_neg_integer} | {:error, term}
  def blob_size(agent, blob, opts \\ []), do: exec(agent, {:blob_size, blob}, opts)

  @doc """
  Returns the Git tree of the given `revision`.
  """
  @spec tree(agent, git_revision, keyword) :: {:ok, GitTree.t()} | {:error, term}
  def tree(agent, revision, opts \\ []), do: exec(agent, {:tree, revision}, opts)

  @doc """
  Returns the Git tree entry for the given `revision` and `oid`.
  """
  @spec tree_entry_by_id(agent, git_revision | GitTree.t(), Git.oid(), keyword) ::
          {:ok, GitTreeEntry.t()} | {:error, term}
  def tree_entry_by_id(agent, revision, oid, opts \\ []) do
    {with_target, opts} = Keyword.pop(opts, :with)

    if with_target,
      do: exec(agent, {:tree_entry_with, with_target, revision, {:oid, oid}}, opts),
      else: exec(agent, {:tree_entry, revision, {:oid, oid}}, opts)
  end

  @doc """
  Returns the Git tree entry for the given `revision` and `path`.
  """
  @spec tree_entry_by_path(agent, git_revision | GitTree.t(), Path.t(), keyword) ::
          {:ok, GitTreeEntry.t() | {GitTreeEntry.t(), GitCommit.t()}} | {:error, term}
  def tree_entry_by_path(agent, revision, path, opts \\ []) do
    {with_target, opts} = Keyword.pop(opts, :with)

    if with_target,
      do: exec(agent, {:tree_entry_with, with_target, revision, {:path, path}}, opts),
      else: exec(agent, {:tree_entry, revision, {:path, path}}, opts)
  end

  @doc """
  Returns the Git tree entries of the given `tree`.
  """
  @spec tree_entries(agent, git_revision | GitTree.t(), keyword) ::
          {:ok, Enumerable.t()} | {:error, term}
  def tree_entries(agent, revision, opts \\ []) do
    {exec_opts, opts} = pop_exec_opts(opts)
    {path, opts} = Keyword.pop(opts, :path, :root)
    {with_target, opts} = Keyword.pop(opts, :with)

    if with_target,
      do: exec(agent, {:tree_entries_with, with_target, revision, path, opts}, exec_opts),
      else: exec(agent, {:tree_entries, revision, path, opts}, exec_opts)
  end

  @doc """
  Returns the Git index of the repository.
  """
  @spec index(agent, keyword) :: {:ok, GitIndex.t()} | {:error, term}
  def index(agent, opts \\ []), do: exec(agent, :index, opts)

  @doc """
  Adds `index_entry` to the gieven `index`.
  """
  @spec index_add(agent, GitIndex.t(), GitIndexEntry.t(), keyword) :: :ok | {:error, term}
  def index_add(agent, index, index_entry, opts \\ []),
    do: exec(agent, {:index_add, index, index_entry}, opts)

  @doc """
  Adds an index entry to the given `index`.
  """
  @spec index_add(agent, GitIndex.t(), Git.oid(), Path.t(), non_neg_integer, pos_integer, keyword) ::
          :ok | {:error, term}
  def index_add(agent, index, oid, path, file_size, mode, opts \\ []),
    do: exec(agent, {:index_add, index, oid, path, file_size, mode, opts}, opts)

  @doc """
  Removes an index entry from the given `index`.
  """
  @spec index_remove(agent, GitIndex.t(), Path.t(), keyword) :: :ok | {:error, term}
  def index_remove(agent, index, path, opts \\ []),
    do: exec(agent, {:index_remove, index, path}, opts)

  @doc """
  Remove all entries from the given `index` under a given directory `path`.
  """
  @spec index_remove_dir(agent, GitIndex.t(), Path.t(), keyword) :: :ok | {:error, term}
  def index_remove_dir(agent, index, path, opts \\ []),
    do: exec(agent, {:index_remove_dir, index, path}, opts)

  @doc """
  Reads the given `tree` into the given `index`.
  """
  @spec index_read_tree(agent, GitIndex.t(), GitTree.t(), keyword) :: :ok | {:error, term}
  def index_read_tree(agent, index, tree, opts \\ []),
    do: exec(agent, {:index_read_tree, index, tree}, opts)

  @doc """
  Writes the given `index` as a tree.
  """
  @spec index_write_tree(agent, GitIndex.t(), keyword) :: {:ok, Git.oid()} | {:error, term}
  def index_write_tree(agent, index, opts \\ []),
    do: exec(agent, {:index_write_tree, index}, opts)

  @doc """
  Merges two commits and returns the merged index.
  """
  @spec merge_commits(agent, GitCommit.t(), GitCommit.t(), keyword) ::
          {:ok, GitIndex.t()} | {:error, :conflict} | {:error, term}
  def merge_commits(agent, our_commit, their_commit, opts \\ []),
    do: exec(agent, {:merge_commits, our_commit, their_commit}, opts)

  @doc """
  Returns the Git diff of `obj1` and `obj2`.
  """
  @spec diff(agent, git_revision | GitTree.t(), git_revision | GitTree.t(), keyword) ::
          {:ok, GitDiff.t()} | {:error, term}
  def diff(agent, obj1, obj2, opts \\ []), do: exec(agent, {:diff, obj1, obj2, opts}, opts)

  @doc """
  Returns the deltas of the given `diff`.
  """
  @spec diff_deltas(agent, GitDiff.t(), keyword) :: {:ok, map} | {:error, term}
  def diff_deltas(agent, diff, opts \\ []), do: exec(agent, {:diff_deltas, diff}, opts)

  @doc """
  Returns a binary formated representation of the given `diff`.
  """
  @spec diff_format(agent, GitDiff.t(), keyword) :: {:ok, binary} | {:error, term}
  def diff_format(agent, diff, opts \\ []) do
    {format, opts} = Keyword.pop(opts, :patch)
    exec(agent, {:diff_format, diff, format}, opts)
  end

  @doc """
  Returns a page of the files in `diff`, without reading their contents.

  This is the first of three levels for paging through a large diff, following
  libgit2: files are addressed by index, a file's text diff is only computed
  when asked for (`diff_patch/4`), and its hunks are addressed by index
  (`diff_patch_text/4`):

      {:ok, diff} = GitAgent.diff(agent, base, head)
      {:ok, %{total: total, files: files}} = GitAgent.diff_files(agent, diff, offset: 0, limit: 100)
      {:ok, %{patch: patch, hunks: hunks}} = GitAgent.diff_patch(agent, diff, 42)
      {:ok, text} = GitAgent.diff_patch_text(agent, patch, hunks: 0..9)

  Indexes are positions in this `diff`. A diff of the same trees with the same
  options has the same order, so an index stays valid for it.

  Options: `:offset` (default `0`) and `:limit` (default `#{@diff_files_page}`, at
  most `#{@diff_files_max_page}`; larger pages raise `ArgumentError`: the VM
  collects a NIF result that big on a dirty scheduler, where it can wait behind
  long jobs). Returns `%{total: n, files: [%{index:, from:, to:, status:}]}`,
  where `:status` is one of `:added`, `:deleted`, `:modified`, `:renamed`,
  `:copied`, `:typechange`.
  """
  @spec diff_files(agent, GitDiff.t(), keyword) ::
          {:ok, %{total: non_neg_integer, files: [map]}} | {:error, term}
  def diff_files(agent, diff, opts \\ []) do
    {offset, opts} = Keyword.pop(opts, :offset, 0)
    {limit, opts} = Keyword.pop(opts, :limit, @diff_files_page)

    if limit > @diff_files_max_page,
      do:
        raise(ArgumentError, "diff_files limit is at most #{@diff_files_max_page}, got #{limit}")

    exec(agent, {:diff_files, diff, offset, limit}, opts)
  end

  @doc """
  Returns the outline of file `index` in `diff` (see `diff_files/3`): its text
  diff without the line content.

  The map has `:index`, `:from`, `:to`, `:status`, `:binary`, `:additions`,
  `:deletions`, `:hunks` and `:patch`. Each hunk has `:old_start`,
  `:old_lines`, `:new_start`, `:new_lines` and `:origins`: one byte per line
  (`" "`, `"+"`, `"-"`, or `"="`/`">"`/`"<"` for a missing newline at end of
  file), enough to size the rendered file and to choose hunk ranges.
  `:patch` is the computed diff, for `diff_patch_text/3` to read pages of
  hunks from without diffing the file again. Returns `{:error, :not_found}`
  when there is no file `index`.
  """
  @spec diff_patch(agent, GitDiff.t(), non_neg_integer, keyword) ::
          {:ok, map} | {:error, :not_found | term}
  def diff_patch(agent, diff, index, opts \\ []),
    do: exec(agent, {:diff_patch, diff, index}, opts)

  @doc """
  Returns the text of a `patch` from `diff_patch/4`, in `git diff` format: the
  file header and its hunks.

  Option `:hunks` is a range of hunk indexes (0-based) to include, default all.
  The file header is always included, so each page parses as a patch on its
  own. Only the requested hunks are read.
  """
  @spec diff_patch_text(agent, GitPatch.t(), keyword) :: {:ok, binary} | {:error, term}
  def diff_patch_text(agent, %GitPatch{} = patch, opts \\ []) do
    {first..last//1, opts} = Keyword.pop(opts, :hunks, 0..-1//1)
    exec(agent, {:diff_patch_text, patch, first, last}, opts)
  end

  @doc """
  Returns the patch text of a single file `path` between `obj1` and `obj2`.

  For callers that know the path but hold no `diff`. `path` is matched exactly
  (no globbing), so `"a*.txt"` is only that file. The result is the same as
  that file's part of `diff_format/3` on the whole diff, and is empty when the
  file did not change. To page through a large diff, use `diff_files/3`.
  """
  @spec diff_file(
          agent,
          git_revision | GitTree.t(),
          git_revision | GitTree.t(),
          Path.t(),
          keyword
        ) ::
          {:ok, binary} | {:error, term}
  def diff_file(agent, obj1, obj2, path, opts \\ []),
    do: exec(agent, {:diff_file, obj1, obj2, path}, opts)

  @doc """
  Returns the stats of the given `diff`.
  """
  @spec diff_stats(agent, GitDiff.t(), keyword) :: {:ok, map} | {:error, term}
  def diff_stats(agent, diff, opts \\ []), do: exec(agent, {:diff_stats, diff}, opts)

  @doc """
  Returns the Git commit history of the given `revision`.
  """
  @spec history(agent, git_revision, keyword) :: {:ok, Enumerable.t()} | {:error, term}
  def history(agent, revision, opts \\ []) do
    {exec_opts, opts} = pop_exec_opts(opts)
    exec(agent, {:history, revision, opts}, exec_opts)
  end

  @doc """
  Peels the given `obj` until a Git object of the specified type is met.
  """
  @spec peel(agent, git_revision | GitTreeEntry.t(), keyword) ::
          {:ok, git_object} | {:error, term}
  def peel(agent, obj, opts \\ []) do
    {target, opts} = Keyword.pop(opts, :target, :undefined)
    exec(agent, {:peel, obj, target}, opts)
  end

  @doc """
  Returns a Git PACK representation of the given `oids`.
  """
  @spec pack_create(agent, [Git.oid()], keyword) :: {:ok, binary} | {:error, term}
  def pack_create(agent, oids, opts \\ []), do: exec(agent, {:pack, oids}, opts)

  @doc """
  Like `pack_create/3`, but writes the PACK to the existing file at `path` instead of holding it
  in memory.
  """
  @spec pack_file(agent, [Git.oid()], Path.t(), keyword) :: :ok | {:error, term}
  def pack_file(agent, oids, path, opts \\ []), do: exec(agent, {:pack_file, oids, path}, opts)

  @doc """
  Like `pack_commits/3`, but writes the PACK to the existing file at `path` instead of holding it
  in memory.
  """
  @spec pack_commits_file(agent, [Git.oid()], Path.t(), keyword) :: :ok | {:error, term}
  def pack_commits_file(agent, commits, path, opts \\ []),
    do: exec(agent, {:pack_commits_file, commits, path}, opts)

  @doc """
  Returns the commits within `depth` of the given `wants` (the wants are depth 1),
  and the shallow boundary: those of them whose parents lie beyond `depth`.
  """
  @spec shallow_commits(agent, [Git.oid()], pos_integer, keyword) ::
          {:ok, {[Git.oid()], [Git.oid()]}} | {:error, term}
  def shallow_commits(agent, wants, depth, opts \\ []),
    do: exec(agent, {:shallow_commits, wants, depth}, opts)

  @doc """
  Returns a Git PACK holding exactly the given commits and their trees, without
  any of their ancestors.
  """
  @spec pack_commits(agent, [Git.oid()], keyword) :: {:ok, binary} | {:error, term}
  def pack_commits(agent, commits, opts \\ []), do: exec(agent, {:pack_commits, commits}, opts)

  @doc """
  Executes the given `cb` inside a transaction.
  """
  @spec transaction(agent, term, (Git.repo() -> {:ok, term} | {:error, term}), keyword) ::
          {:ok, term} | {:error, term}
  def transaction(agent, name \\ nil, cb, opts \\ []) do
    exec(agent, {:transaction, name, cb}, opts)
  end

  #
  # Callbacks
  #

  @impl true
  def init({path, opts}) do
    case Git.repository_open(path) do
      {:ok, handle} ->
        config = Map.merge(@default_config, Map.new(opts))
        config = config |> Map.put(:mon, %{}) |> Map.put(:path, path)
        config = Map.put_new_lazy(config, :cache, fn -> init_cache(path, []) end)
        {:ok, {handle, config}, config.idle_timeout}

      {:error, reason} ->
        {:stop, reason}
    end
  end

  @impl true
  def init_cache(_path, opts), do: :ets.new(__MODULE__, [:set, :protected] ++ opts)

  @impl true
  def fetch_cache(cache, op) when not is_nil(op) do
    case :ets.lookup(cache, op) do
      [{^op, cache_entry}] ->
        cache_entry

      [] ->
        nil
    end
  end

  @impl true
  def put_cache(cache, op, resp) when not is_nil(op) do
    :ets.insert(cache, {op, resp})
    :ok
  end

  @impl true
  def handle_call(op, {pid, _tag}, {handle, config} = state)
      when elem(op, 0) in [
             :references,
             :references_with,
             :history,
             :tree_entries,
             :tree_entries_with,
             :commit_parents
           ] do
    opts_index = tuple_size(op) - 1

    {chunk_size, opts} =
      Keyword.pop(elem(op, opts_index), :stream_chunk_size, config.stream_chunk_size)

    case call_stream(handle, put_elem(op, opts_index, opts), chunk_size, pid) do
      {:ok, stream} ->
        {:reply, {:ok, stream}, {handle, collect_result_refs(config, stream, pid)},
         config.idle_timeout}

      {:error, reason} ->
        {:reply, {:error, reason}, state, config.idle_timeout}
    end
  end

  def handle_call(op, from, {_handle, config} = state)
      when elem(op, 0) in [
             :pack,
             :pack_file,
             :pack_commits_file,
             :blame,
             :graph_ahead_behind,
             :reachable?,
             :odb_writepack_commit
           ] do
    JobLimiter.submit(from, fn -> call_off_agent(op, config.path) end)
    {:noreply, state, config.idle_timeout}
  end

  def handle_call({:stream_next, op, stream, chunk_size}, {pid, _tag}, {handle, config} = _state) do
    {head, tail} = call_stream_next(op, stream, chunk_size, pid)
    {:reply, {head, tail}, {handle, collect_result_refs(config, head, pid)}, config.idle_timeout}
  end

  def handle_call(op, {pid, _tag}, {handle, %{cache: cache} = config} = state) do
    case call_cache(handle, op, cache, pid) do
      :ok ->
        {:reply, :ok, state, config.idle_timeout}

      {:ok, result} ->
        {:reply, {:ok, result}, {handle, collect_result_refs(config, result, pid)},
         config.idle_timeout}

      {:error, reason} ->
        {:reply, {:error, reason}, state, config.idle_timeout}
    end
  end

  @impl true
  def handle_info({:DOWN, _ref, :process, pid, _reason}, {handle, config} = _state) do
    {:noreply, {handle, Map.update!(config, :mon, &Map.delete(&1, pid))}, config.idle_timeout}
  end

  def handle_info(:timeout, {_handle, %{idle_timeout: :infinity}} = state) do
    {:noreply, state}
  end

  def handle_info(:timeout, state) do
    {:stop, :normal, state}
  end

  @impl true
  def make_cache_key({:transaction, name, _cb} = _op) when not is_nil(name), do: name
  def make_cache_key(_op), do: nil

  #
  # Helpers
  #

  @dialyzer {:no_match, exec: 3}
  defp exec(agent, op, opts) when is_pid(agent),
    do:
      telemetry(
        :call,
        op,
        fn -> GenServer.call(agent, op, Keyword.get(opts, :timeout, @default_config.timeout)) end,
        %{pid: agent}
      )

  defp exec(agent, op, _opts) when is_reference(agent), do: call(agent, op)
  defp exec({agent, cache}, op, _opts) when is_reference(agent), do: call_cache(agent, op, cache)

  defp exec(repo, op, opts) do
    case GitRepo.get_agent(repo) do
      {:ok, agent} ->
        exec(agent, op, opts)

      {:error, reason} ->
        {:error, reason}
    end
  end

  defp pop_exec_opts(opts), do: Enum.split_with(opts, fn {k, _v} -> k in @exec_opts end)

  defp call_off_agent({:odb_writepack_commit, _, _} = op, _path), do: call(nil, op)

  defp call_off_agent(op, path) when elem(op, 0) in [:pack, :pack_file, :pack_commits_file] do
    with {:ok, handle} <- Git.repository_open(path),
         {:ok, config} <- Git.repository_get_config(handle),
         :ok <- Git.config_add_file(config, ExGitEngine.Application.pack_config_path()),
         do: call(handle, op)
  end

  defp call_off_agent(op, path),
    do: with({:ok, handle} <- Git.repository_open(path), do: call(handle, op))

  defp outline_file({status, from, to, binary, hunks}) do
    hunks =
      Enum.map(hunks, fn {old_start, old_lines, new_start, new_lines, origins} ->
        %{
          old_start: old_start,
          old_lines: old_lines,
          new_start: new_start,
          new_lines: new_lines,
          origins: origins
        }
      end)

    origins = Enum.map_join(hunks, & &1.origins)

    %{
      from: from,
      to: to,
      status: diff_status(status),
      binary: binary,
      additions: count_bytes(origins, ?+),
      deletions: count_bytes(origins, ?-),
      hunks: hunks
    }
  end

  defp count_bytes(bin, byte), do: for(<<^byte <- bin>>, reduce: 0, do: (n -> n + 1))

  defp diff_status(?A), do: :added
  defp diff_status(?D), do: :deleted
  defp diff_status(?R), do: :renamed
  defp diff_status(?C), do: :copied
  defp diff_status(?T), do: :typechange
  defp diff_status(_), do: :modified

  defp object_lookup(handle, oid) do
    max = Application.get_env(:ex_git_engine, :normal_scheduler_object_size, 1_000_000)

    case Git.object_size(handle, oid) do
      {:ok, _type, size} when size > max -> Git.object_lookup_dirty(handle, oid)
      _ -> Git.object_lookup(handle, oid)
    end
  end

  defp call(handle, :empty?) do
    {:ok, Git.repository_empty?(handle)}
  end

  defp call(handle, :head) do
    case Git.reference_resolve(handle, "HEAD") do
      {:ok, name, shorthand, oid} ->
        {:ok, resolve_reference({name, shorthand, :oid, oid})}

      {:error, reason} ->
        {:error, reason}
    end
  end

  defp call(handle, {:references, glob, opts}) do
    case Git.reference_stream(handle, glob) do
      {:ok, stream} ->
        {:ok,
         stream
         |> Stream.map(
           &resolve_reference_peel!(&1, Keyword.get(opts, :target, :undefined), handle)
         )
         |> Stream.reject(&is_nil/1)}

      {:error, reason} ->
        {:error, reason}
    end
  end

  defp call(handle, {:references_with, with_target, glob, opts}) do
    case Git.reference_stream(handle, glob) do
      {:ok, stream} ->
        stream =
          stream
          |> Stream.map(
            &resolve_reference_peel!(&1, Keyword.get(opts, :target, :undefined), handle)
          )
          |> Stream.reject(&is_nil/1)

        stream = Stream.map(stream, &{&1, resolve_peel!(&1, with_target, handle)})
        {:ok, stream}

      {:error, reason} ->
        {:error, reason}
    end
  end

  defp call(handle, {:reference, "refs/" <> _suffix = name, target}) do
    case Git.reference_lookup(handle, name) do
      {:ok, shorthand, :oid, oid} ->
        fetch_reference_target({name, shorthand, :oid, oid}, target, handle)

      {:error, reason} ->
        {:error, reason}
    end
  end

  defp call(handle, {:reference, shorthand, target}) do
    case Git.reference_dwim(handle, shorthand) do
      {:ok, name, :oid, oid} ->
        fetch_reference_target({name, shorthand, :oid, oid}, target, handle)

      {:error, reason} ->
        {:error, reason}
    end
  end

  defp call(handle, {:reference_with, with_target, "refs/" <> _suffix = name, target}) do
    with {:ok, shorthand, :oid, oid} <- Git.reference_lookup(handle, name),
         {:ok, ref} <- fetch_reference_target({name, shorthand, :oid, oid}, target, handle),
         {:ok, target} <- fetch_target(ref, with_target, handle),
         do: {:ok, {ref, target}}
  end

  defp call(handle, {:reference_with, with_target, shorthand, target}) do
    with {:ok, name, :oid, oid} <- Git.reference_dwim(handle, shorthand),
         {:ok, ref} <- fetch_reference_target({name, shorthand, :oid, oid}, target, handle),
         {:ok, target} <- fetch_target(ref, with_target, handle),
         do: {:ok, {ref, target}}
  end

  defp call(handle, {:reference_create, name, type, target, force}),
    do: Git.reference_create(handle, name, type, target, force)

  defp call(handle, {:reference_transaction, updates}),
    do: Git.reference_transaction(handle, updates)

  defp call(handle, {:reference_delete, name}), do: Git.reference_delete(handle, name)

  defp call(handle, {:revision, spec}) do
    case Git.revparse_ext(handle, spec) do
      {:ok, obj, obj_type, oid, name} ->
        {:ok, {resolve_object({obj, obj_type, oid}), resolve_reference({name, nil, :oid, oid})}}

      {:error, reason} ->
        {:error, reason}
    end
  end

  # The walk visits what `oids` reach and `tips` do not: nothing, when all are reachable.
  defp call(handle, {:reachable?, oids, tips}) do
    with {:ok, walk} <- Git.revwalk_new(handle),
         :ok <- walk_insert(walk, Enum.map(tips, &{&1, true})) do
      case walk_insert(walk, Enum.map(oids, &{&1, false})) do
        :ok -> {:ok, Git.revwalk_next(walk) == {:error, :iterover}}
        {:error, _missing_or_not_a_commit} -> {:ok, false}
      end
    end
  end

  defp call(handle, {:graph_ahead_behind, local, upstream}) do
    case Git.graph_ahead_behind(handle, local, upstream) do
      {:ok, ahead, behind} ->
        {:ok, {ahead, behind}}

      {:error, reason} ->
        {:error, reason}
    end
  end

  defp call(handle, :odb) do
    case Git.repository_get_odb(handle) do
      {:ok, odb} ->
        {:ok, resolve_odb(odb)}

      {:error, reason} ->
        {:error, reason}
    end
  end

  defp call(_handle, {:odb_read, %GitOdb{__ref__: odb}, oid}) do
    case Git.odb_read(odb, oid) do
      {:ok, obj_type, obj_data} ->
        {:ok, {obj_type, obj_data}}

      {:error, reason} ->
        {:error, reason}
    end
  end

  defp call(_handle, {:odb_write, %GitOdb{__ref__: odb}, data, type}),
    do: Git.odb_write(odb, data, type)

  defp call(_handle, {:odb_object_exists?, %GitOdb{__ref__: odb}, oid}) do
    {:ok, Git.odb_object_exists?(odb, oid)}
  end

  defp call(handle, :odb_writepack) do
    with {:ok, odb} <- Git.repository_get_odb(handle),
         {:ok, writepack} <- Git.odb_get_writepack(odb),
         do: {:ok, resolve_writepack(writepack)}
  end

  defp call(_handle, {:odb_writepack_append, %GitWritePack{__ref__: writepack}, data, progress}) do
    case Git.odb_writepack_append(writepack, data, progress) do
      {:ok, progress} ->
        {:ok, Map.update!(progress, :received_bytes, &(&1 + byte_size(data)))}

      {:error, reason} ->
        {:error, reason}
    end
  end

  defp call(_handle, {:odb_writepack_commit, %GitWritePack{__ref__: writepack}, progress}),
    do: Git.odb_writepack_commit(writepack, progress)

  defp call(handle, {:object, oid}) do
    case object_lookup(handle, oid) do
      {:ok, obj_type, obj} ->
        {:ok, resolve_object({obj, obj_type, oid})}

      {:error, reason} ->
        {:error, reason}
    end
  end

  defp call(_handle, {:tag_author, obj}), do: fetch_author(obj)
  defp call(_handle, {:tag_message, obj}), do: fetch_message(obj)
  defp call(_handle, {:commit_author, obj}), do: fetch_author(obj)
  defp call(_handle, {:commit_committer, obj}), do: fetch_committer(obj)
  defp call(_handle, {:commit_message, obj}), do: fetch_message(obj)

  defp call(_handle, {:commit_parents, %GitCommit{__ref__: commit}, _opts}) do
    case Git.commit_parents(commit) do
      {:ok, stream} ->
        {:ok, Stream.map(stream, &resolve_commit_parent/1)}

      {:error, reason} ->
        {:error, reason}
    end
  end

  defp call(_handle, {:commit_timestamp, %GitCommit{__ref__: commit}}) do
    case Git.commit_time(commit) do
      {:ok, time, _offset} ->
        DateTime.from_unix(time)

      {:error, reason} ->
        {:error, reason}
    end
  end

  defp call(_handle, {:commit_gpg_signature, %GitCommit{__ref__: commit}}),
    do: Git.commit_header(commit, "gpgsig")

  defp call(_handle, {:commit_raw, %GitCommit{__ref__: commit}}),
    do: Git.commit_raw(commit)

  defp call(
         handle,
         {:commit_create, update_ref, author, committer, message, tree_oid, parents_oids}
       ) do
    Git.commit_create(
      handle,
      update_ref,
      signature_tuple(author),
      signature_tuple(committer),
      :undefined,
      message,
      tree_oid,
      List.wrap(parents_oids)
    )
  end

  defp call(handle, {:tree, obj}), do: fetch_tree(obj, handle)
  defp call(handle, {:tree_entry, obj, spec}), do: fetch_tree_entry(obj, spec, handle)

  defp call(handle, {:tree_entry_with, with_target, obj, spec}) do
    with {:ok, tree_entry} <- fetch_tree_entry(obj, spec, handle),
         {:ok, target} <- fetch_tree_entry_target(with_target, obj, spec, handle),
         do: {:ok, {tree_entry, target}}
  end

  defp call(handle, {:tree_entries, tree, _opts}), do: fetch_tree_entries(tree, handle)
  defp call(handle, {:tree_entries, rev, :root, _opts}), do: fetch_tree_entries(rev, handle)
  defp call(handle, {:tree_entries, rev, path, _opts}), do: fetch_tree_entries(rev, path, handle)

  defp call(handle, {:tree_entries_with, with_target, rev, :root, _opts}) do
    with {:ok, tree_entries} <- fetch_tree_entries(rev, handle),
         {:ok, commits} <- walk_history(rev, handle),
         do:
           {:ok,
            Stream.transform(
              commits,
              Map.new(tree_entries, &{&1.name, &1}),
              &zip_tree_entries_target(with_target, &1, &2, handle)
            )}
  end

  defp call(handle, {:tree_entries_with, with_target, rev, path, _opts}) do
    with {:ok, root_tree_entry} <- fetch_tree_entry(rev, {:path, path}, handle),
         {:ok, tree_entries} <- fetch_tree_entries(rev, path, handle),
         {:ok, commits} <- walk_history(rev, handle, pathspec: path),
         do:
           {:ok,
            Stream.transform(
              commits,
              {root_tree_entry, Map.new(tree_entries, &{Path.join(path, &1.name), &1})},
              &zip_tree_entries_target(with_target, &1, &2, handle)
            )}
  end

  defp call(_handle, {:blob_content, %GitBlob{__ref__: blob}}), do: Git.blob_content(blob)

  defp call(handle, {:blame, path, newest_commit}) do
    case Git.blame_file(handle, path, newest_commit) do
      {:ok, hunks} ->
        {:ok,
         Enum.map(hunks, fn {oid, start_line, line_count, name, email, ts} ->
           %{
             oid: oid,
             start_line: start_line,
             line_count: line_count,
             author_name: name,
             author_email: email,
             timestamp: DateTime.from_unix!(ts)
           }
         end)}

      {:error, reason} ->
        {:error, reason}
    end
  end

  defp call(_handle, {:blob_size, %GitBlob{__ref__: blob}}), do: Git.blob_size(blob)

  defp call(handle, {:diff, obj1, obj2, opts}), do: fetch_diff(obj1, obj2, handle, opts)

  defp call(_handle, {:diff_format, %GitDiff{__ref__: diff}, format}),
    do: Git.diff_format(diff, format)

  defp call(_handle, {:diff_files, %GitDiff{__ref__: diff}, offset, limit}) do
    {:ok, total, files} = Git.diff_files(diff, offset, limit)

    {:ok,
     %{
       total: total,
       files:
         Enum.map(files, fn {index, status, from, to} ->
           %{index: index, from: from, to: to, status: diff_status(status)}
         end)
     }}
  end

  defp call(_handle, {:diff_patch, %GitDiff{__ref__: diff}, index}) do
    case Git.diff_patch(diff, index) do
      {:ok, patch, file} ->
        {:ok,
         file |> outline_file() |> Map.merge(%{index: index, patch: %GitPatch{__ref__: patch}})}

      {:error, nil} ->
        {:error, :not_found}

      error ->
        error
    end
  end

  defp call(_handle, {:diff_patch_text, %GitPatch{__ref__: patch}, first, last}) do
    with {:ok, chunks} <- Git.patch_text(patch, first, last),
         do: {:ok, IO.iodata_to_binary(chunks)}
  end

  defp call(handle, {:diff_file, obj1, obj2, path}) do
    with {:ok, %GitDiff{__ref__: diff}} <-
           fetch_diff(obj1, obj2, handle, pathspec: [path], exact_paths: true),
         do: Git.diff_format(diff, :patch)
  end

  defp call(_handle, {:diff_deltas, %GitDiff{__ref__: diff}}) do
    case Git.diff_deltas(diff) do
      {:ok, deltas} ->
        {:ok, Enum.map(deltas, &resolve_diff_delta/1)}

      {:error, reason} ->
        {:error, reason}
    end
  end

  defp call(_handle, {:diff_stats, %GitDiff{__ref__: diff}}) do
    case Git.diff_stats(diff) do
      {:ok, files_changed, insertions, deletions} ->
        {:ok, resolve_diff_stats({files_changed, insertions, deletions})}

      {:error, reason} ->
        {:error, reason}
    end
  end

  defp call(handle, :index) do
    case Git.repository_get_index(handle) do
      {:ok, index} -> {:ok, resolve_index(index)}
      {:error, reason} -> {:error, reason}
    end
  end

  defp call(_handle, {:index_add, %GitIndex{__ref__: index}, %GitIndexEntry{} = entry}) do
    Git.index_add(index, {
      entry.ctime,
      entry.mtime,
      entry.dev,
      entry.ino,
      entry.mode,
      entry.uid,
      entry.gid,
      entry.file_size,
      entry.oid,
      entry.flags,
      entry.flags_extended,
      entry.path
    })
  end

  defp call(_handle, {:index_add, %GitIndex{__ref__: index}, oid, path, file_size, mode, opts}) do
    tree_entry = {
      Keyword.get(opts, :ctime, :undefined),
      Keyword.get(opts, :mtime, :undefined),
      Keyword.get(opts, :dev, :undefined),
      Keyword.get(opts, :ino, :undefined),
      mode,
      Keyword.get(opts, :uid, :undefined),
      Keyword.get(opts, :gid, :undefined),
      file_size,
      oid,
      Keyword.get(opts, :flags, :undefined),
      Keyword.get(opts, :flags_extended, :undefined),
      path
    }

    Git.index_add(index, tree_entry)
  end

  defp call(_handle, {:index_remove, %GitIndex{__ref__: index}, path}),
    do: Git.index_remove(index, path)

  defp call(_handle, {:index_remove_dir, %GitIndex{__ref__: index}, path}),
    do: Git.index_remove_dir(index, path)

  defp call(_handle, {:index_read_tree, %GitIndex{__ref__: index}, %GitTree{__ref__: tree}}),
    do: Git.index_read_tree(index, tree)

  defp call(handle, {:index_write_tree, %GitIndex{__ref__: index}}),
    do: Git.index_write_tree(index, handle)

  defp call(handle, {:merge_commits, %GitCommit{__ref__: our}, %GitCommit{__ref__: their}}) do
    case Git.merge_commits(handle, our, their) do
      {:ok, index} -> {:ok, resolve_index(index)}
      {:error, _} = err -> err
    end
  end

  defp call(handle, {:history, rev, opts}), do: walk_history(rev, handle, opts)
  defp call(handle, {:peel, obj, target}), do: fetch_target(obj, target, handle)

  defp call(handle, {:pack, oids}) do
    with {:ok, walk} <- Git.revwalk_new(handle),
         :ok <- walk_insert(walk, oid_mask(oids)),
         do: Git.revwalk_pack(walk)
  end

  defp call(handle, {:pack_file, oids, path}) do
    with {:ok, walk} <- Git.revwalk_new(handle),
         :ok <- walk_insert(walk, oid_mask(oids)),
         do: Git.revwalk_pack_file(walk, path)
  end

  # git/shallow.c get_shallows_or_depth: breadth first, so each commit gets its
  # minimal depth; wants are depth 1, commits reaching `depth` are the boundary
  defp call(handle, {:shallow_commits, wants, depth}),
    do: shallow_walk(handle, Enum.uniq(wants), depth, 1, MapSet.new(wants), [])

  defp call(handle, {:pack_commits, commits}) do
    with {:ok, pack} <- Git.pack_new(handle),
         :ok <- pack_insert_commits(pack, commits),
         do: Git.pack_data(pack)
  end

  defp call(handle, {:pack_commits_file, commits, path}) do
    with {:ok, pack} <- Git.pack_new(handle),
         :ok <- pack_insert_commits(pack, commits),
         do: Git.pack_write_file(pack, path)
  end

  defp call(handle, {:transaction, _name, cb}) do
    cb.(handle)
  rescue
    e in [RuntimeError, ErlangError, MatchError, CaseClauseError] ->
      {:error, e}
  end

  defp call(_handle, op),
    do: {:error, %GitError{message: "invalid operation #{inspect(op)}", code: -21}}

  defp call_cache(handle, op, cache), do: call_cache(handle, op, cache, self())

  defp call_cache(handle, {:transaction, _name, _cb} = op, cache, pid)
       when not is_tuple(handle) do
    ref = make_ref()
    event_time = :os.system_time(:microsecond)
    telemetry(:transaction_start, op, %{}, %{ref: ref, pid: pid})
    result = call_cache({handle, cache}, op, cache, pid)

    telemetry(:transaction_stop, op, %{duration: :os.system_time(:microsecond) - event_time}, %{
      ref: ref,
      pid: pid
    })

    result
  end

  defp call_cache(handle, op, cache, pid) do
    cache_adapter =
      Keyword.get(Application.get_env(:ex_git_engine, __MODULE__, []), :cache_adapter, __MODULE__)

    case cache_adapter.make_cache_key(op) do
      cache_key when is_binary(cache_key) ->
        call_with_cache(handle, op, cache, cache_key, cache_adapter, pid)

      nil ->
        telemetry(:execute, op, fn -> call(handle, op) end, %{pid: pid})
    end
  end

  defp call_with_cache(handle, op, cache, cache_key, cache_adapter, pid) do
    event_time = :os.system_time(:microsecond)

    case cache_adapter.fetch_cache(cache, cache_key) do
      result when result != nil ->
        telemetry(:execute, op, %{duration: :os.system_time(:microsecond) - event_time}, %{
          cache: cache_key,
          pid: pid
        })

        {:ok, result}

      nil ->
        handle_cache_miss(handle, op, cache, cache_key, cache_adapter, event_time, pid)
    end
  end

  defp handle_cache_miss(handle, op, cache, cache_key, cache_adapter, event_time, pid) do
    case call(handle, op) do
      :ok ->
        telemetry(:execute, op, %{duration: :os.system_time(:microsecond) - event_time}, %{
          pid: pid
        })

        :ok

      {:ok, result} ->
        telemetry(:execute, op, %{duration: :os.system_time(:microsecond) - event_time}, %{
          pid: pid
        })

        cache_adapter.put_cache(cache, cache_key, result)
        {:ok, result}

      {:error, reason} ->
        {:error, reason}
    end
  end

  defp call_stream(handle, op, chunk_size, pid) do
    telemetry(
      :execute,
      op,
      fn -> process_stream_call(call(handle, op), chunk_size, op, pid) end,
      %{stream_chunk_size: chunk_size, pid: pid}
    )
  end

  defp process_stream_call({:ok, stream}, :infinity, _op, _pid),
    do: {:ok, Enum.to_list(stream)}

  defp process_stream_call({:ok, stream}, chunk_size, op, pid),
    do: {:ok, async_stream(op, stream, chunk_size, pid)}

  defp process_stream_call({:error, reason}, _chunk_size, _op, _pid),
    do: {:error, reason}

  defp call_stream_next(op, stream, :infinity, pid) do
    event_time = :os.system_time(:microsecond)
    list = Enum.to_list(stream)
    buffer_size = length(list)

    telemetry(:stream, op, %{duration: :os.system_time(:microsecond) - event_time}, %{
      stream_buffer_size: buffer_size,
      stream_chunk_size: :infinity,
      pid: pid
    })

    {list, :halt}
  end

  defp call_stream_next(op, stream, chunk_size, pid) do
    event_time = :os.system_time(:microsecond)
    {head, tail} = StreamSplit.take_and_drop(stream, chunk_size)
    buffer_size = length(head)

    telemetry(:stream, op, %{duration: :os.system_time(:microsecond) - event_time}, %{
      stream_buffer_size: buffer_size,
      stream_chunk_size: chunk_size,
      pid: pid
    })

    if buffer_size == chunk_size,
      do: {head, tail},
      else: {head, :halt}
  end

  defp telemetry(event_name, op, measurements, meta) when is_map(measurements) do
    {name, args} = map_operation(op)

    :telemetry.execute(
      [:ex_git_engine, :git_agent, event_name],
      measurements,
      Map.merge(%{op: name, args: args}, meta)
    )
  end

  defp telemetry(event_name, op, callback, meta) do
    {duration, result} = :timer.tc(callback)
    telemetry(event_name, op, %{duration: duration}, meta)
    result
  end

  defp collect_result_refs(config, result, pid) when is_map_key(config.mon, pid),
    do: update_in(config, [:mon, pid], &scan_result_refs(result, &1))

  defp collect_result_refs(config, result, pid) do
    Process.monitor(pid)
    Map.update!(config, :mon, &Map.put(&1, pid, scan_result_refs(result)))
  end

  defp scan_result_refs(result), do: scan_result_refs(result, MapSet.new())

  defp scan_result_refs(map, set) when is_map(map) and not is_struct(map),
    do:
      Enum.reduce(map, set, fn {key, val}, set ->
        scan_result_refs(val, scan_result_refs(key, set))
      end)

  defp scan_result_refs(list, set) when is_list(list),
    do: Enum.reduce(list, set, &scan_result_refs/2)

  defp scan_result_refs(tuple, set) when is_tuple(tuple),
    do: scan_result_refs(Tuple.to_list(tuple), set)

  defp scan_result_refs(%GitCommit{__ref__: ref}, set), do: MapSet.put(set, ref)
  defp scan_result_refs(%GitTag{__ref__: ref}, set), do: MapSet.put(set, ref)
  defp scan_result_refs(%GitBlob{__ref__: ref}, set), do: MapSet.put(set, ref)
  defp scan_result_refs(%GitTree{__ref__: ref}, set), do: MapSet.put(set, ref)
  defp scan_result_refs(%GitStream{__ref__: ref}, set), do: MapSet.put(set, ref)

  defp scan_result_refs(%Stream{enum: enum}, set) when is_struct(enum, GitStream),
    do: scan_result_refs(enum, set)

  defp scan_result_refs(_term, set), do: set

  defp resolve_odb(odb), do: %GitOdb{__ref__: odb}

  defp resolve_writepack(writepack), do: %GitWritePack{__ref__: writepack}

  defp resolve_reference({nil, nil, :oid, _oid}), do: nil
  defp resolve_reference({_name, _shorthand, :symbolic, _target}), do: nil

  defp resolve_reference({name, nil, :oid, oid}) do
    {prefix, shorthand} = prettify_ref(name)
    %GitRef{oid: oid, name: shorthand, prefix: prefix, type: resolve_reference_type(name)}
  end

  defp resolve_reference({name, shorthand, :oid, oid}) do
    prefix = String.slice(name, 0, String.length(name) - String.length(shorthand))
    %GitRef{oid: oid, name: shorthand, prefix: prefix, type: resolve_reference_type(name)}
  end

  defp prettify_ref("refs/heads/" <> shorthand), do: {"refs/heads/", shorthand}
  defp prettify_ref("refs/tags/" <> shorthand), do: {"refs/tags/", shorthand}
  defp prettify_ref(name), do: {Path.dirname(name) <> "/", Path.basename(name)}

  defp resolve_reference_type("refs/heads/" <> _), do: :branch
  defp resolve_reference_type("refs/tags/" <> _), do: :tag
  defp resolve_reference_type("refs/remotes/" <> _), do: :remote
  defp resolve_reference_type("refs/notes/" <> _), do: :note
  defp resolve_reference_type("refs/pull/" <> _), do: :pull
  defp resolve_reference_type(_), do: :other

  defp resolve_reference_peel!(ref, target, handle) do
    case fetch_reference_target(resolve_reference(ref), target, handle) do
      {:ok, target} ->
        target

      {:error, error} ->
        raise error
    end
  end

  defp resolve_peel!(obj, target, handle) do
    case fetch_target(obj, target, handle) do
      {:ok, target} ->
        target

      {:error, error} ->
        raise error
    end
  end

  defp resolve_object({blob, :blob, oid}), do: %GitBlob{oid: oid, __ref__: blob}
  defp resolve_object({commit, :commit, oid}), do: %GitCommit{oid: oid, __ref__: commit}
  defp resolve_object({tree, :tree, oid}), do: %GitTree{oid: oid, __ref__: tree}

  defp resolve_object({tag, :tag, oid}) do
    case Git.tag_name(tag) do
      {:ok, name} ->
        %GitTag{oid: oid, name: name, __ref__: tag}

      {:error, _reason} ->
        %GitTag{oid: oid, __ref__: tag}
    end
  end

  defp resolve_commit_parent({oid, commit}), do: %GitCommit{oid: oid, __ref__: commit}

  defp resolve_tree_entry({mode, type, oid, name}),
    do: %GitTreeEntry{oid: oid, name: name, mode: mode, type: type}

  defp resolve_index(index), do: %GitIndex{__ref__: index}

  defp resolve_diff_delta({{old_file, new_file, count, similarity}, hunks}) do
    %{
      old_file: resolve_diff_file(old_file),
      new_file: resolve_diff_file(new_file),
      count: count,
      similarity: similarity,
      hunks: Enum.map(hunks, &resolve_diff_hunk/1)
    }
  end

  defp resolve_diff_file({oid, path, size, mode}) do
    %{oid: oid, path: path, size: size, mode: mode}
  end

  defp resolve_diff_hunk({{header, old_start, old_lines, new_start, new_lines}, lines}) do
    %{
      header: header,
      old_start: old_start,
      old_lines: old_lines,
      new_start: new_start,
      new_lines: new_lines,
      lines: Enum.map(lines, &resolve_diff_line/1)
    }
  end

  defp resolve_diff_line({origin, old_line_no, new_line_no, num_lines, content_offset, content}) do
    %{
      origin: <<origin>>,
      old_line_no: old_line_no,
      new_line_no: new_line_no,
      num_lines: num_lines,
      content_offset: content_offset,
      content: content
    }
  end

  defp resolve_diff_stats({files_changed, insertions, deletions}) do
    %{files_changed: files_changed, insertions: insertions, deletions: deletions}
  end

  defp lookup_object!(oid, handle) do
    case object_lookup(handle, oid) do
      {:ok, obj_type, obj} ->
        resolve_object({obj, obj_type, oid})

      {:error, error} ->
        raise error
    end
  end

  @spec fetch_reference_target(term, term, term) :: {:ok, term} | {:error, term}
  defp fetch_reference_target({_name, _shorthand, _type, _target} = ref, target, handle) do
    fetch_reference_target(resolve_reference(ref), target, handle)
  end

  defp fetch_reference_target(nil, _target, _handle), do: {:ok, nil}
  defp fetch_reference_target(ref, :undefined, _handle), do: {:ok, ref}
  defp fetch_reference_target(%GitRef{type: :branch} = ref, _target, _handle), do: {:ok, ref}

  defp fetch_reference_target(%GitRef{type: :tag} = ref, :tag, handle) do
    case fetch_target(ref, :tag, handle) do
      {:ok, %GitTag{} = tag} ->
        {:ok, tag}

      {:ok, %GitCommit{oid: oid}} ->
        {:ok, struct(ref, oid: oid)}

      {:error, _reason} ->
        case Git.reference_peel(handle, ref.prefix <> ref.name, :commit) do
          {:ok, _obj_type, oid, _obj} -> {:ok, struct(ref, oid: oid)}
          {:error, reason} -> {:error, reason}
        end
    end
  end

  defp fetch_reference_target(%GitRef{type: :tag} = ref, target, handle) do
    case fetch_target(ref, target, handle) do
      {:ok, %GitTag{} = tag} -> {:ok, tag}
      {:ok, %GitCommit{oid: oid}} -> {:ok, struct(ref, oid: oid)}
      {:error, reason} -> {:error, reason}
    end
  end

  defp fetch_reference_target(%GitRef{} = ref, _target, _handle), do: {:ok, ref}

  defp fetch_tree(%GitCommit{__ref__: commit}, _handle) do
    case Git.commit_tree(commit) do
      {:ok, oid, tree} ->
        {:ok, %GitTree{oid: oid, __ref__: tree}}

      {:error, reason} ->
        {:error, reason}
    end
  end

  defp fetch_tree(%GitRef{name: name, prefix: prefix}, handle) do
    case Git.reference_peel(handle, prefix <> name, :commit) do
      {:ok, obj_type, oid, obj} ->
        fetch_tree(resolve_object({obj, obj_type, oid}), handle)

      {:error, reason} ->
        {:error, reason}
    end
  end

  defp fetch_tree(%GitTag{__ref__: tag}, handle) do
    case Git.tag_peel(tag) do
      {:ok, obj_type, oid, obj} ->
        fetch_tree(resolve_object({obj, obj_type, oid}), handle)

      {:error, reason} ->
        {:error, reason}
    end
  end

  defp fetch_tree_entry(%GitTree{__ref__: tree}, {:oid, oid}, _handle) do
    case Git.tree_byid(tree, oid) do
      {:ok, mode, type, oid, name} ->
        {:ok, resolve_tree_entry({mode, type, oid, name})}

      {:error, reason} ->
        {:error, reason}
    end
  end

  defp fetch_tree_entry(%GitTree{__ref__: tree}, {:path, path}, _handle) do
    case Git.tree_bypath(tree, path) do
      {:ok, mode, type, oid, name} ->
        {:ok, resolve_tree_entry({mode, type, oid, name})}

      {:error, reason} ->
        {:error, reason}
    end
  end

  defp fetch_tree_entry(rev, spec, handle) do
    case fetch_tree(rev, handle) do
      {:ok, tree} ->
        fetch_tree_entry(tree, spec, handle)

      {:error, reason} ->
        {:error, reason}
    end
  end

  defp fetch_tree_entry_target(with_target, rev, {:path, path}, handle) do
    case walk_history(rev, handle, pathspec: path) do
      {:ok, stream} ->
        target =
          stream
          |> Stream.map(&resolve_peel!(&1, with_target, handle))
          |> Enum.take(1)
          |> List.first()

        {:ok, target}

      {:error, reason} ->
        {:error, reason}
    end
  end

  defp fetch_tree_entries(%GitTree{__ref__: tree}, _handle) do
    case Git.tree_entries(tree) do
      {:ok, stream} ->
        {:ok, Stream.map(stream, &resolve_tree_entry/1)}

      {:error, reason} ->
        {:error, reason}
    end
  end

  defp fetch_tree_entries(rev, handle) do
    case fetch_tree(rev, handle) do
      {:ok, tree} ->
        fetch_tree_entries(tree, handle)

      {:error, reason} ->
        {:error, reason}
    end
  end

  defp fetch_tree_entries(%GitTree{} = tree, path, handle) do
    with {:ok, tree_entry} <- fetch_tree_entry(tree, {:path, path}, handle),
         {:ok, tree} <- fetch_target(tree_entry, :tree, handle),
         do: fetch_tree_entries(tree, handle)
  end

  defp fetch_tree_entries(rev, path, handle) do
    case fetch_tree(rev, handle) do
      {:ok, tree} ->
        fetch_tree_entries(tree, path, handle)

      {:error, reason} ->
        {:error, reason}
    end
  end

  defp zip_tree_entries_target(with_target, commit, {root_tree_entry, path_map}, handle) do
    {tree_entries_with_commit, path_map} =
      zip_tree_entries_target(with_target, commit, path_map, handle)

    {[{root_tree_entry, resolve_peel!(commit, with_target, handle)} | tree_entries_with_commit],
     path_map}
  end

  defp zip_tree_entries_target(with_target, commit, path_map, handle)
       when map_size(path_map) > 0 do
    path_map
    |> Enum.filter(fn {path, _entry} -> pathspec_match_commit(commit, [path], handle) end)
    |> Enum.reduce({[], path_map}, fn {path, entry}, {acc, path_map} ->
      {[{entry, resolve_peel!(commit, with_target, handle)} | acc], Map.delete(path_map, path)}
    end)
  end

  defp zip_tree_entries_target(_with_target, _commit, path_map, _handle), do: {:halt, path_map}

  defp fetch_diff(%GitTree{__ref__: tree1}, %GitTree{__ref__: tree2}, handle, opts) do
    case Git.diff_tree(handle, tree1, tree2, opts) do
      {:ok, diff} ->
        {:ok, %GitDiff{__ref__: diff}}

      {:error, reason} ->
        {:error, reason}
    end
  end

  defp fetch_diff(nil, %GitTree{__ref__: tree2}, handle, opts) do
    case Git.diff_tree(handle, nil, tree2, opts) do
      {:ok, diff} ->
        {:ok, %GitDiff{__ref__: diff}}

      {:error, reason} ->
        {:error, reason}
    end
  end

  defp fetch_diff(nil, obj2, handle, opts) do
    with {:ok, tree2} <- fetch_tree(obj2, handle),
         do: fetch_diff(nil, tree2, handle, opts)
  end

  defp fetch_diff(obj1, obj2, handle, opts) do
    with {:ok, tree1} <- fetch_tree(obj1, handle),
         {:ok, tree2} <- fetch_tree(obj2, handle),
         do: fetch_diff(tree1, tree2, handle, opts)
  end

  defp fetch_target(%GitRef{oid: oid}, :commit_oid, _handle), do: oid
  defp fetch_target(%GitCommit{oid: oid}, :commit_oid, _handle), do: oid

  defp fetch_target(source, :commit_oid, handle) do
    case fetch_target(source, :commit, handle) do
      {:ok, %GitCommit{oid: oid}} ->
        {:ok, oid}

      {:error, reason} ->
        {:error, reason}
    end
  end

  defp fetch_target(%GitRef{name: name, prefix: prefix}, target, handle) do
    case Git.reference_peel(handle, prefix <> name, target) do
      {:ok, obj_type, oid, obj} ->
        {:ok, resolve_object({obj, obj_type, oid})}

      {:error, reason} ->
        {:error, reason}
    end
  end

  defp fetch_target(%GitTag{} = tag, :tag, _handle), do: {:ok, tag}

  defp fetch_target(%GitTag{__ref__: tag}, target, handle) do
    case Git.tag_peel(tag) do
      {:ok, obj_type, oid, obj} ->
        if target == :undefined,
          do: {:ok, resolve_object({obj, obj_type, oid})},
          else: fetch_target(resolve_object({obj, obj_type, oid}), target, handle)

      {:error, reason} ->
        {:error, reason}
    end
  end

  defp fetch_target(%GitCommit{} = commit, :commit, _handle), do: {:ok, commit}
  defp fetch_target(%GitCommit{} = commit, :tree, handle), do: fetch_tree(commit, handle)

  defp fetch_target(%GitTreeEntry{oid: oid, type: type}, target, handle) do
    case object_lookup(handle, oid) do
      {:ok, ^type, obj} ->
        if target == :undefined,
          do: {:ok, resolve_object({obj, type, oid})},
          else: fetch_target(resolve_object({obj, type, oid}), target, handle)

      {:error, reason} ->
        {:error, reason}
    end
  end

  defp fetch_target(%GitTree{} = tree, :tree, _handle), do: {:ok, tree}
  defp fetch_target(%GitBlob{} = blob, :blob, _handle), do: {:ok, blob}

  defp fetch_target(source, target, _handle) do
    {:error, %GitError{message: "cannot peel #{inspect(source)} to #{target}", code: -3}}
  end

  defp fetch_author(%GitCommit{__ref__: commit}) do
    with {:ok, name, email, time, _offset} <- Git.commit_author(commit),
         {:ok, datetime} <- DateTime.from_unix(time),
         do: {:ok, build_signature(name, email, datetime)}
  end

  defp fetch_author(%GitTag{__ref__: tag}) do
    with {:ok, name, email, time, _offset} <- Git.tag_author(tag),
         {:ok, datetime} <- DateTime.from_unix(time),
         do: {:ok, build_signature(name, email, datetime)}
  end

  defp fetch_committer(%GitCommit{__ref__: commit}) do
    with {:ok, name, email, time, _offset} <- Git.commit_committer(commit),
         {:ok, datetime} <- DateTime.from_unix(time),
         do: {:ok, build_signature(name, email, datetime)}
  end

  defp build_signature(name, email, timestamp) do
    %{name: name, email: email, timestamp: timestamp}
  end

  defp fetch_message(%GitCommit{__ref__: commit}), do: Git.commit_message(commit)
  defp fetch_message(%GitTag{__ref__: tag}), do: Git.tag_message(tag)

  defp walk_history(rev, handle, opts \\ []) do
    {sorting, opts} =
      Enum.split_with(opts, &(is_atom(&1) && String.starts_with?(to_string(&1), "sort")))

    with {:ok, walk} <- Git.revwalk_new(handle),
         :ok <- Git.revwalk_sorting(walk, sorting),
         {:ok, commit} <- fetch_target(rev, :commit, handle),
         :ok <- Git.revwalk_push(walk, commit.oid),
         {:ok, stream} <- Git.revwalk_stream(walk) do
      stream =
        case Keyword.get(opts, :target, :commit) do
          :commit_oid ->
            stream

          :commit ->
            Stream.map(stream, &lookup_object!(&1, handle))
        end

      if pathspec = Keyword.get(opts, :pathspec),
        do: {:ok, Stream.filter(stream, &pathspec_match_commit(&1, List.wrap(pathspec), handle))},
        else: {:ok, stream}
    end
  end

  defp pathspec_match_commit(%GitCommit{__ref__: commit}, pathspec, handle) do
    case Git.commit_tree(commit) do
      {:ok, _oid, tree} ->
        pathspec_match_commit_tree(commit, tree, pathspec, handle)

      {:error, _reason} ->
        false
    end
  end

  defp pathspec_match_commit_tree(commit, tree, pathspec, handle) do
    with {:ok, stream} <- Git.commit_parents(commit),
         {_oid, parent} <- Enum.at(stream, 0, :match_tree),
         {:ok, _oid, parent_tree} <- Git.commit_tree(parent),
         {:ok, delta_count} <- pathspec_match_commit_diff(parent_tree, tree, pathspec, handle) do
      delta_count > 0
    else
      :match_tree ->
        case Git.pathspec_match_tree(tree, pathspec) do
          {:ok, match?} -> match?
          {:error, _reason} -> false
        end

      {:error, _reason} ->
        false
    end
  end

  defp pathspec_match_commit_diff(old_tree, new_tree, pathspec, handle) do
    case Git.diff_tree(handle, old_tree, new_tree, pathspec: pathspec) do
      {:ok, diff} -> Git.diff_delta_count(diff)
      {:error, reason} -> {:error, reason}
    end
  end

  defp oid_mask(oids) do
    Enum.map(oids, fn
      {oid, hidden} when is_binary(oid) -> {oid, hidden}
      oid when is_binary(oid) -> {oid, false}
    end)
  end

  defp signature_tuple(sig) do
    {sig.name, sig.email, DateTime.to_unix(sig.timestamp), sig.timestamp.utc_offset}
  end

  defp shallow_walk(_handle, [], _depth, _level, _seen, within), do: {:ok, {within, []}}

  defp shallow_walk(_handle, level_oids, depth, level, _seen, within) when level >= depth,
    do: {:ok, {within, level_oids}}

  defp shallow_walk(handle, level_oids, depth, level, seen, within) do
    case commit_parent_oids(handle, level_oids) do
      {:ok, parents} ->
        next = parents |> Enum.uniq() |> Enum.reject(&MapSet.member?(seen, &1))
        seen = Enum.into(next, seen)
        shallow_walk(handle, next, depth, level + 1, seen, within ++ level_oids)

      {:error, reason} ->
        {:error, reason}
    end
  end

  defp commit_parent_oids(handle, oids) do
    Enum.reduce_while(oids, {:ok, []}, fn oid, {:ok, acc} ->
      with {:ok, :commit, commit} <- Git.object_lookup(handle, oid),
           {:ok, count} <- Git.commit_parent_count(commit),
           {:ok, parents} <- commit_parent_list(commit, count) do
        {:cont, {:ok, acc ++ parents}}
      else
        {:error, reason} -> {:halt, {:error, reason}}
      end
    end)
  end

  defp commit_parent_list(commit, count) do
    Enum.reduce_while(0..(count - 1)//1, {:ok, []}, fn i, {:ok, acc} ->
      case Git.commit_parent(commit, i) do
        {:ok, oid, _parent} -> {:cont, {:ok, acc ++ [oid]}}
        {:error, reason} -> {:halt, {:error, reason}}
      end
    end)
  end

  defp pack_insert_commits(_pack, []), do: :ok

  defp pack_insert_commits(pack, [oid | oids]) do
    case Git.pack_insert_commit(pack, oid) do
      :ok -> pack_insert_commits(pack, oids)
      {:error, reason} -> {:error, reason}
    end
  end

  defp walk_insert(_walk, []), do: :ok

  defp walk_insert(walk, [{oid, hide} | oids]) do
    case Git.revwalk_push(walk, oid, hide) do
      :ok -> walk_insert(walk, oids)
      {:error, reason} -> {:error, reason}
    end
  end

  defp async_stream(op, stream, chunk_size, pid) do
    agent = self()

    GitStream.transform(stream, fn
      :halt -> {:halt, stream}
      s -> async_stream_next(agent, op, s, stream, chunk_size, pid)
    end)
  end

  defp async_stream_next(agent, op, stream, _original, chunk_size, pid) when agent == self() do
    call_stream_next(op, stream, chunk_size, pid)
  end

  defp async_stream_next(agent, op, stream, _original, chunk_size, _pid) do
    telemetry(
      :call_stream,
      op,
      fn ->
        GenServer.call(agent, {:stream_next, op, stream, chunk_size}, @default_config.timeout)
      end,
      %{stream_chunk_size: chunk_size, pid: agent}
    )
  end

  defp map_operation(op) when is_atom(op), do: {op, []}

  defp map_operation(op) do
    [name | args] = Tuple.to_list(op)
    {name, args}
  end
end

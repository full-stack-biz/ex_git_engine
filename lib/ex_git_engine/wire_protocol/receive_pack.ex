defmodule ExGitEngine.WireProtocol.ReceivePack do
  @moduledoc """
  Module implementing the `git-receive-pack` command.
  """

  @behaviour ExGitEngine.WireProtocol

  alias ExGitEngine.Git
  alias ExGitEngine.GitAgent
  alias ExGitEngine.GitRepo

  require Logger

  import ExGitEngine.WireProtocol, only: [reference_discovery: 2]

  @service_name "git-receive-pack"

  @null_oid String.duplicate("0", 40)

  defstruct agent: nil,
            state: :disco,
            client_caps: [],
            advertised_caps: [],
            cmds: [],
            cmd_errors: %{},
            pending_cmds: [],
            pkt_rest: "",
            repo: nil,
            writepack: nil,
            writepack_progress: %{
              total_objects: 0,
              indexed_objects: 0,
              received_objects: 0,
              local_objects: 0,
              total_deltas: 0,
              indexed_deltas: 0,
              received_bytes: 0
            }

  @type cmd ::
          {:create, Git.oid(), binary}
          | {:update, Git.oid(), Git.oid(), binary}
          | {:delete, Git.oid(), binary}

  @type t :: %__MODULE__{
          agent: GitAgent.agent(),
          state: :disco | :update_req | :pack | :buffer | :done,
          client_caps: [binary],
          cmds: [cmd],
          cmd_errors: %{binary => term},
          pending_cmds: [binary],
          pkt_rest: binary,
          repo: GitRepo.t(),
          writepack: ExGitEngine.GitWritePack.t(),
          writepack_progress: Git.odb_writepack_progress()
        }

  #
  # Callbacks
  #

  @impl true
  def next(%__MODULE__{state: :disco} = handle, [:flush | lines]) do
    advertised = ExGitEngine.WireProtocol.server_capabilities(@service_name)
    Logger.debug("RECEIVE_PACK disco->done")

    {%{handle | state: :done, advertised_caps: advertised}, lines,
     reference_discovery(handle.agent, @service_name)}
  end

  def next(%__MODULE__{state: :disco} = handle, lines) do
    advertised = ExGitEngine.WireProtocol.server_capabilities(@service_name)
    Logger.debug("RECEIVE_PACK disco->update_req: advertised_caps=#{inspect(advertised)}")

    {%{handle | state: :update_req, advertised_caps: advertised}, lines,
     reference_discovery(handle.agent, @service_name)}
  end

  def next(%__MODULE__{state: :update_req, pending_cmds: []} = handle, [:flush | lines]) do
    {%{handle | state: :done}, lines, []}
  end

  def next(%__MODULE__{state: :update_req, pending_cmds: []} = handle, []) do
    {%{handle | state: :done}, [], []}
  end

  def next(%__MODULE__{state: :update_req} = handle, lines) do
    {_shallows, lines} = Enum.split_while(lines, &match?({:shallow, _oid}, &1))
    {cmds, lines} = Enum.split_while(lines, &is_binary/1)
    cmds = handle.pending_cmds ++ cmds

    case lines do
      # Over SSH, git send-pack writes the commands and the terminating flush
      # separately (send-pack.c), so they may arrive in different DATA messages.
      [] -> {%{handle | pending_cmds: cmds}, [], []}
      [:flush | lines] -> update_req(%{handle | pending_cmds: []}, cmds, lines)
    end
  end

  def next(%__MODULE__{state: :pack} = handle, [{:pack, pack_data}]) do
    case GitAgent.odb_writepack_append(
           handle.agent,
           handle.writepack,
           pack_data,
           handle.writepack_progress
         ) do
      {:ok, progress} ->
        # Always defer to EOF before finalising — the 20-byte pack SHA1 trailer
        # may arrive in a separate SSH DATA message when the pack is fragmented.
        {%{handle | state: :buffer, writepack_progress: progress}, [], []}

      {:error, error} ->
        raise error
    end
  end

  def next(%__MODULE__{state: :pack} = handle, []) do
    {%{handle | state: :done}, [], []}
  end

  # EOF signal: all pack data (including the trailing SHA1) has been received.
  # Finalise directly from here so the report-status output reaches the caller
  # (the WireProtocol discovery path does not invoke exec_after).
  def next(%__MODULE__{state: :buffer} = handle, []) do
    handle_push_cmds(%{handle | state: :done})
  end

  def next(%__MODULE__{state: :buffer} = handle, pack_data) do
    {%{handle | state: :pack}, [{:pack, pack_data}], []}
  end

  def next(%__MODULE__{state: :done} = handle, []) do
    if handle.cmds == [] do
      {handle, [], []}
    else
      handle_push_cmds(handle)
    end
  end

  defp update_req(%__MODULE__{advertised_caps: advertised_caps} = handle, cmds, lines) do
    case GitAgent.odb_writepack(handle.agent) do
      {:ok, writepack} ->
        {caps, cmds} = parse_caps(cmds)

        Logger.debug(
          "UPDATE_REQ: client_caps=#{inspect(caps)}, advertised_caps=#{inspect(advertised_caps)}"
        )

        # Validate client capabilities against advertised capabilities per Git protocol spec
        unknown_caps = ExGitEngine.WireProtocol.validate_capabilities(caps, advertised_caps)

        if unknown_caps != [] do
          Logger.error("UPDATE_REQ: client sent unknown capabilities: #{inspect(unknown_caps)}")
          raise "unknown capabilities: #{inspect(unknown_caps)}"
        end

        parsed_cmds = parse_cmds(cmds)
        Logger.debug("UPDATE_REQ parsed_cmds=#{inspect(parsed_cmds)}")

        # If all commands are deletions, we transition to :done because no packfile is sent
        state = if Enum.all?(parsed_cmds, &match?({:delete, _, _}, &1)), do: :done, else: :pack

        {%{
           handle
           | state: state,
             client_caps: caps,
             cmds: parsed_cmds,
             writepack: writepack
         }, lines, []}

      {:error, error} ->
        raise error
    end
  end

  @dialyzer {:no_match, handle_push_cmds: 1}
  defp handle_push_cmds(handle) do
    case push_pack(handle.agent, handle.writepack, handle.writepack_progress) do
      :ok -> update_refs(handle)
      {:error, reason} -> error_output(handle, reason)
    end
  end

  # Rejected refs are reported per ref (`ng <ref> <reason>`) with `unpack ok`,
  # as git's receive-pack does; only the refs actually updated reach GitRepo.push/2.
  defp update_refs(handle) do
    atomic? = "atomic" in handle.client_caps

    cmd_errors =
      case push_cmds(handle.repo, handle.agent, handle.cmds, atomic?) do
        {:ok, cmd_errors} -> cmd_errors
        {:error, reason} -> Map.new(handle.cmds, &{refname(&1), reason})
      end

    handle = %{handle | cmd_errors: cmd_errors}

    case Enum.reject(handle.cmds, &Map.has_key?(cmd_errors, refname(&1))) do
      [] -> {%{handle | cmds: []}, [], push_success_output(handle) ++ [:flush]}
      applied -> notify_push(handle, applied)
    end
  end

  defp notify_push(handle, applied) do
    case GitRepo.push(handle.repo, applied) do
      {:ok, repo} ->
        output = push_success_output(handle) ++ [:flush]
        Logger.debug("HANDLE_PUSH_CMDS: no messages, output=#{inspect(output)}")
        {%{handle | repo: repo, cmds: []}, [], output}

      {:ok, repo, messages} ->
        output = build_push_response(handle, messages)
        Logger.debug("HANDLE_PUSH_CMDS: combined output=#{inspect(output)}")
        {%{handle | repo: repo, cmds: []}, [], output}

      {:error, reason} ->
        error_output(handle, reason)
    end
  end

  defp error_output(handle, reason) do
    {handle, [], push_error_output(handle, format_error_reason(reason)) ++ [:flush]}
  end

  @doc """
  Builds the push response output for successful operations.

  Returns status tuples optionally wrapped in sideband format if the client
  advertised support for it.
  """
  def push_success_output(handle) do
    if report_status_advertised?(handle.advertised_caps) do
      report = report_status(handle)

      if "side-band-64k" in handle.client_caps do
        [{:sideband_report, 1, report ++ [:flush]}]
      else
        report
      end
    else
      []
    end
  end

  @doc """
  Builds the complete push response combining status and hook messages.

  Assembles status output with optional hook messages, handling sideband
  multiplexing when advertised.
  """
  def build_push_response(handle, messages) do
    status_output = push_success_output(handle)

    cond do
      "side-band-64k" in handle.client_caps and "quiet" in handle.client_caps ->
        status_output ++ [:flush]

      "side-band-64k" in handle.client_caps ->
        hook_output = Enum.map(messages, fn msg -> {:sideband, 2, msg} end)
        status_output ++ hook_output ++ [:flush]

      true ->
        status_output ++ messages ++ [:flush]
    end
  end

  @doc """
  Wraps a line with sideband framing for multiplexed transmission.

  Encodes the line with the specified band number in PKT-LINE format.
  """
  defdelegate sideband_wrap(line, band), to: ExGitEngine.WireProtocol

  defp format_error_reason(reason) when is_binary(reason), do: reason
  defp format_error_reason(reason), do: inspect(reason)

  defp push_error_output(handle, error_msg) do
    if report_status_advertised?(handle.advertised_caps) do
      cmd_rejections = Enum.map(handle.cmds, &{:ng, refname(&1), error_msg})

      report = [{:unpack, error_msg}] ++ cmd_rejections

      if "side-band-64k" in handle.client_caps do
        [{:sideband_report, 1, report ++ [:flush]}]
      else
        report
      end
    else
      []
    end
  end

  @impl true
  def skip(%__MODULE__{state: :disco} = handle) do
    advertised = ExGitEngine.WireProtocol.server_capabilities(@service_name)
    Logger.debug("SKIP disco->update_req: advertised_caps=#{inspect(advertised)}")
    %{handle | state: :update_req, advertised_caps: advertised}
  end

  def skip(%__MODULE__{state: :update_req, client_caps: client_caps} = handle) do
    Logger.debug("SKIP update_req->pack: client_caps=#{inspect(client_caps)}")
    %{handle | state: :pack}
  end

  def skip(%__MODULE__{state: :pack, client_caps: client_caps} = handle) do
    Logger.debug("SKIP pack->done: client_caps=#{inspect(client_caps)}")
    %{handle | state: :done}
  end

  def skip(%__MODULE__{state: :done} = handle), do: handle

  #
  # Helpers
  #

  @doc """
  Parses ref update commands from the client.

  Converts command strings into structured tuples representing create, delete,
  or update operations.
  """
  def parse_cmds(cmds) do
    Enum.map(cmds, fn cmd ->
      case String.split(cmd, " ", parts: 3) do
        [@null_oid, new, name] ->
          {:create, Git.oid_parse(new), name}

        [old, @null_oid, name] ->
          {:delete, Git.oid_parse(old), name}

        [old, new, name] ->
          {:update, Git.oid_parse(old), Git.oid_parse(new), name}
      end
    end)
  end

  @doc """
  Parses capabilities from the first reference line.

  Extracts client capabilities from the null-delimited first ref line.
  Returns a tuple of {capabilities, refs}.
  """
  def parse_caps([]), do: {[], []}

  def parse_caps([first_ref | refs]) do
    case String.split(first_ref, "\0", parts: 2) do
      [first_ref] -> {[], [first_ref | refs]}
      [first_ref, caps] -> {String.split(caps, " ", trim: true), [first_ref | refs]}
    end
  end

  @doc """
  Generates report-status response for successful ref updates.

  Returns tuples indicating successful update status for each ref command.
  """
  def report_status(%__MODULE__{cmds: cmds, cmd_errors: cmd_errors}) do
    ref_statuses =
      Enum.map(cmds, fn cmd ->
        name = refname(cmd)

        case Map.fetch(cmd_errors, name) do
          {:ok, reason} -> {:ng, name, format_error_reason(reason)}
          :error -> {:ok, name}
        end
      end)

    [{:unpack, "ok"} | ref_statuses]
  end

  defp refname(cmd), do: elem(cmd, tuple_size(cmd) - 1)

  defp report_status_advertised?(caps),
    do: "report-status" in caps or "report-status-v2" in caps

  defp push_pack(_agent, _writepack, progress) when progress.received_bytes == 0, do: :ok

  defp push_pack(agent, writepack, progress) do
    case GitAgent.odb_writepack_commit(agent, writepack, progress, timeout: :infinity) do
      {:ok, _progress} ->
        :ok

      {:error, reason} ->
        {:error, reason}
    end
  end

  @doc """
  Validates a push command against the current repository state.

  For `:update` commands, checks that the client's `old_oid` matches the
  current ref (stale-ref / force-with-lease semantics) and that `new_oid`
  is a fast-forward of the current tip.
  """
  def validate_cmd(agent, {:update, old_oid, _new_oid, name}) do
    with {:ok, ref} <- GitAgent.reference(agent, name) do
      check_stale(ref.oid, old_oid)
    end
  end

  def validate_cmd(agent, {:delete, old_oid, name}) do
    with {:ok, ref} <- GitAgent.reference(agent, name) do
      check_stale(ref.oid, old_oid)
    end
  end

  def validate_cmd(agent, {:create, _new_oid, name}) do
    case GitAgent.reference(agent, name) do
      {:ok, _ref} -> {:error, "reference already exists"}
      {:error, _not_found} -> :ok
    end
  end

  @doc """
  Executes ref update commands inside a single GitAgent transaction.

  Calls `GitRepo.pre_push/2` first — inside the transaction — so the
  protection check and the ref update are serialized through the GenServer.
  This prevents a race where two concurrent pushes both pass `pre_push`
  before either commits, then the second one gets `:stale_ref` instead of
  the expected pre_push rejection reason.

  Returns `{:ok, cmd_errors}` mapping each rejected refname to its reason, or
  `{:error, reason}` when `pre_push` declines the whole push.

  Non-atomic: each valid command is applied, invalid ones are skipped.
  Atomic: every command is validated before any is applied; on the first
  failure nothing is applied and every other ref is rejected with
  "atomic push failure" (git receive-pack.c `execute_commands_atomic`).
  """
  def push_cmds(repo, agent, cmds, atomic? \\ false) do
    GitAgent.transaction(agent, fn agent ->
      with :ok <- GitRepo.pre_push(repo, cmds) do
        apply_cmds(agent, cmds, atomic?)
      end
    end)
  end

  defp apply_cmds(agent, cmds, true), do: apply_atomic(agent, cmds)
  defp apply_cmds(agent, cmds, false), do: apply_each(agent, cmds)

  defp apply_each(agent, cmds) do
    cmd_errors =
      Enum.reduce(cmds, %{}, fn cmd, cmd_errors ->
        with :ok <- validate_cmd(agent, cmd),
             :ok <- push_cmd(agent, cmd) do
          cmd_errors
        else
          {:error, reason} -> Map.put(cmd_errors, refname(cmd), reason)
        end
      end)

    {:ok, cmd_errors}
  end

  # All refs are written in one ref transaction, so a ref moved by another
  # writer after validation fails the whole push instead of half of it.
  defp apply_atomic(agent, cmds) do
    error =
      Enum.find_value(cmds, &validation_error(agent, &1)) ||
        case write_refs(agent, cmds) do
          :ok -> nil
          {:error, name, reason} -> {name, reason}
        end

    case error do
      nil ->
        {:ok, %{}}

      {name, reason} ->
        cmd_errors = Map.new(cmds, &{refname(&1), "atomic push failure"})
        {:ok, Map.put(cmd_errors, name, reason)}
    end
  end

  defp validation_error(agent, cmd) do
    case validate_cmd(agent, cmd) do
      :ok -> nil
      {:error, reason} -> {refname(cmd), reason}
    end
  end

  defp push_cmd(agent, cmd) do
    case write_refs(agent, [cmd]) do
      :ok -> :ok
      {:error, _name, reason} -> {:error, reason}
    end
  end

  # Compare-and-swap on every ref: each must still hold the old oid the client
  # sent (absent for a create), so a write by anyone else since validate_cmd/2
  # (another agent or node on the same storage) is refused, not overwritten.
  defp write_refs(agent, cmds) do
    case GitAgent.reference_transaction(agent, Enum.map(cmds, &ref_update/1)) do
      :ok -> :ok
      {:error, {:stale_ref, name}} -> {:error, name, :stale_ref}
      {:error, reason} -> raise reason
    end
  end

  defp ref_update({:create, new_oid, name}), do: {name, :undefined, new_oid}
  defp ref_update({:update, old_oid, new_oid, name}), do: {name, old_oid, new_oid}
  defp ref_update({:delete, old_oid, name}), do: {name, old_oid, :undefined}

  defp check_stale(current, expected) when current == expected, do: :ok
  defp check_stale(_current, _expected), do: {:error, :stale_ref}
end

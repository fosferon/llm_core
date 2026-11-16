defmodule LlmCore.TableOwner do
  @moduledoc false

  # Owns llm_core's named, public ETS tables that hold process-independent
  # runtime state (memory backend selection, Hindsight overrides, active CLI
  # ports).
  #
  # An ETS table is destroyed when its owner exits. These tables used to be
  # created lazily by whichever process touched them first, so a short-lived
  # caller (a Task, a mix task, a process that started the application by
  # hand) could become the owner and take the stored state with it when it
  # exited. Readers then silently fell back to defaults.
  #
  # `LlmCore.TableOwner.Heir` and this process are the first two children of
  # `LlmCore.Supervisor`, so the tables exist before the boot-time config
  # reload writes to them. While the application runs:
  #
  #   * every table names the heir, so if this process dies the heir inherits
  #     the tables with their rows, and the restarted owner takes them back
  #     (nothing has to be re-applied, and readers and writers keep working in
  #     between). A restarted heir registers itself on the tables before its
  #     `init/1` returns, so the owner is never left naming a dead heir for
  #     longer than the supervisor takes to restart it;
  #   * if both die at once (the tables are then gone), the restarted owner
  #     recreates them and calls its `:on_tables_lost` callback, which for the
  #     application re-applies the loaded memory configuration. Live CLI port
  #     registrations cannot be recovered;
  #   * `ensure/2` routes any (re)creation through this process. If the owner
  #     is absent while `LlmCore.Supervisor` is alive (a restart), the caller
  #     waits for it, for about two seconds, and then gets an error rather than
  #     creating (and owning) the table itself;
  #   * on start the owner adopts, keeping its rows, any table it does not own:
  #     one created before the application started, or one still held by the
  #     heir for a moment.
  #
  # Without the application running (unit tests, library use) `ensure/2`
  # creates the table in the caller, as before; the owner adopts it if the
  # application starts later.
  #
  # Accesses go through `with_table/3`, which retries the operation once after
  # a fresh `ensure/2` if the table vanished in between. The one remaining
  # window is adoption: a write that lands between the owner copying a table
  # it does not own and replacing it is lost.
  #
  # Neither process may call `ensure/2` on the other: the owner's `init/1`
  # calls the heir, and the heir's `init/1` calls the owner.

  use GenServer

  require Logger

  alias LlmCore.TableOwner.Heir

  @tables [
    :llm_core_memory_config,
    :llm_core_hindsight_config,
    :llm_core_execution_ports
  ]

  @table_opts [:set, :public, :named_table]

  # How long a caller waits for a restarting owner, and how often it looks.
  @owner_wait_ms 2_000
  @retry_interval_ms 10

  # Bound on owner <-> heir calls, so neither can block the other for long.
  @peer_call_timeout_ms 1_000

  defmodule UnavailableError do
    @moduledoc false
    defexception [:table, :reason]

    @impl true
    def message(%{table: table, reason: reason}) do
      "llm_core cannot provide ETS table #{inspect(table)}: #{reason}"
    end
  end

  @doc false
  def child_spec(opts) do
    %{id: Keyword.get(opts, :name, __MODULE__), start: {__MODULE__, :start_link, [opts]}}
  end

  @doc """
  Options (all optional; the defaults are the application's own instance):

    * `:name` — registered name (default `#{inspect(__MODULE__)}`)
    * `:tables` — table names to own
    * `:heir` — registered name of the heir process, or `nil` for none
    * `:on_tables_lost` — `{module, function, args}` or a 0-arity fun, called
      from `init/1` when a table had to be created empty; anything but `:ok`
      (a return value, raise or exit) is logged
    * `:after_adopt_copy` — `fun/1` called with the table name after adoption
      has copied a foreign table's rows (a test seam)
  """
  @spec start_link(keyword()) :: GenServer.on_start()
  def start_link(opts \\ []) do
    name = Keyword.get(opts, :name, __MODULE__)
    GenServer.start_link(__MODULE__, opts, name: name)
  end

  @doc false
  @spec tables() :: [atom()]
  def tables, do: @tables

  @doc """
  Makes sure `table` exists, owned by the owner process when one is running.

  Returns `{:error, reason}` if the owner cannot provide it: it stayed absent
  for about two seconds while the supervisor was alive, or it could not take
  the table over.

  Options: `:owner` (registered name, default `#{inspect(__MODULE__)}`) and
  `:supervisor` (registered name whose liveness means "the application is
  running", default `LlmCore.Supervisor`).
  """
  @spec ensure(atom(), keyword()) :: :ok | {:error, String.t()}
  def ensure(table, opts \\ []) when is_atom(table) do
    owner = Keyword.get(opts, :owner, __MODULE__)
    supervisor = Keyword.get(opts, :supervisor, LlmCore.Supervisor)
    deadline = System.monotonic_time(:millisecond) + @owner_wait_ms
    ensure_loop(table, owner, supervisor, deadline)
  end

  @doc """
  Runs `fun` (a single ETS operation on `table`) after `ensure/2`, retrying it
  once after a fresh `ensure/2` if the table vanished in between. Raises
  `LlmCore.TableOwner.UnavailableError` if `ensure/2` fails.
  """
  @spec with_table(atom(), (-> result), keyword()) :: result when result: term()
  def with_table(table, fun, opts \\ []) when is_function(fun, 0) do
    ensure!(table, opts)

    try do
      fun.()
    rescue
      ArgumentError ->
        ensure!(table, opts)
        fun.()
    end
  end

  defp ensure!(table, opts) do
    case ensure(table, opts) do
      :ok -> :ok
      {:error, reason} -> raise UnavailableError, table: table, reason: reason
    end
  end

  # Server

  @impl true
  def init(opts) do
    heir_name = Keyword.get(opts, :heir, Heir)

    state = %{
      tables: Keyword.get(opts, :tables, @tables),
      heir: heir_name && Process.whereis(heir_name),
      after_adopt_copy: Keyword.get(opts, :after_adopt_copy)
    }

    # Take back anything the heir inherited from a previous owner.
    if state.heir, do: Heir.reclaim(state.heir, self(), @peer_call_timeout_ms)

    outcomes = Enum.map(state.tables, &own(&1, state))

    if :created in outcomes do
      run_tables_lost(Keyword.get(opts, :on_tables_lost))
    end

    {:ok, state}
  end

  @impl true
  def handle_call({:ensure, table}, _from, state) do
    reply =
      if table in state.tables do
        try do
          own(table, state)
          :ok
        rescue
          error in UnavailableError -> {:error, error.reason}
        end
      else
        {:error, "not a table this owner manages"}
      end

    {:reply, reply, state}
  end

  def handle_call({:heir_started, heir}, _from, state) do
    for table <- state.tables, owned_by_self?(table) do
      :ets.setopts(table, {:heir, heir, table})
    end

    {:reply, :ok, %{state | heir: heir}}
  end

  @impl true
  def handle_info({:"ETS-TRANSFER", _tid, _from, _data}, state), do: {:noreply, state}
  def handle_info(_msg, state), do: {:noreply, state}

  # Client internals

  defp ensure_loop(table, owner, supervisor, deadline) do
    if :ets.whereis(table) != :undefined do
      :ok
    else
      case Process.whereis(owner) do
        pid when pid == self() ->
          create_local(table)
          :ok

        pid when is_pid(pid) ->
          try do
            GenServer.call(pid, {:ensure, table})
          catch
            :exit, _reason -> wait_or_create(table, owner, supervisor, deadline)
          end

        nil ->
          wait_or_create(table, owner, supervisor, deadline)
      end
    end
  end

  # The owner is absent or stopping. While the supervisor is alive it is being
  # restarted, so wait for it rather than letting this (possibly short-lived)
  # caller own the table; past the deadline, fail. Without a supervisor the
  # application is not running and the caller creates the table.
  defp wait_or_create(table, owner, supervisor, deadline) do
    cond do
      Process.whereis(supervisor) == nil ->
        create_local(table)
        :ok

      System.monotonic_time(:millisecond) < deadline ->
        Process.sleep(@retry_interval_ms)
        ensure_loop(table, owner, supervisor, deadline)

      true ->
        {:error, "its owner process did not become available"}
    end
  end

  defp create_local(table) do
    :ets.new(table, @table_opts)
  rescue
    # Another process created it between the check and the call.
    ArgumentError -> table
  end

  # Owner internals

  # Returns :created, :kept or :adopted. One retry after a race; then a clear
  # error.
  defp own(table, state, attempts \\ 1) do
    case :ets.whereis(table) do
      :undefined ->
        :ets.new(table, table_opts(table, state))
        :created

      tid ->
        if :ets.info(tid, :owner) == self() do
          set_heir(table, state)
          :kept
        else
          adopt(table, tid, state, attempts)
        end
    end
  rescue
    # Created or removed by someone else between the check and the call.
    ArgumentError ->
      if attempts > 0 do
        own(table, state, attempts - 1)
      else
        raise UnavailableError, table: table, reason: "it kept changing hands while being created"
      end
  end

  # A public table can be deleted by any process. Copy its rows, replace it
  # with one owned here, and put the rows back. The rows survive even if the
  # previous owner exits (taking the table with it) at any point after the copy.
  defp adopt(table, tid, state, attempts) do
    rows =
      try do
        :ets.tab2list(tid)
      rescue
        ArgumentError -> []
      end

    if state.after_adopt_copy, do: state.after_adopt_copy.(table)

    try do
      :ets.delete(tid)
    rescue
      ArgumentError -> :ok
    end

    if :ets.whereis(table) == tid do
      # Could not delete it (not a public table): give up with a clear error.
      raise UnavailableError,
        table: table,
        reason: "it is owned by #{inspect(:ets.info(tid, :owner))} and cannot be taken over"
    end

    if attempts > 0 do
      own(table, state, attempts - 1)
    else
      own_fresh!(table, state)
    end

    :ets.insert(table, rows)
    :adopted
  end

  defp own_fresh!(table, state) do
    :ets.new(table, table_opts(table, state))
  rescue
    ArgumentError ->
      raise UnavailableError, table: table, reason: "it kept changing hands while being adopted"
  end

  defp run_tables_lost(nil), do: :ok

  defp run_tables_lost(callback) do
    result =
      case callback do
        {m, f, a} -> apply(m, f, a)
        fun when is_function(fun, 0) -> fun.()
      end

    unless result == :ok do
      Logger.warning("table owner: re-applying state failed: #{inspect(result)}")
    end
  rescue
    error -> Logger.warning("table owner: re-applying state failed: #{Exception.message(error)}")
  catch
    kind, reason ->
      Logger.warning("table owner: re-applying state failed: #{inspect({kind, reason})}")
  end

  defp set_heir(table, %{heir: heir}) when is_pid(heir),
    do: :ets.setopts(table, {:heir, heir, table})

  defp set_heir(_table, _state), do: true

  defp table_opts(table, %{heir: heir}) when is_pid(heir),
    do: [{:heir, heir, table} | @table_opts]

  defp table_opts(_table, _state), do: @table_opts

  defp owned_by_self?(table) do
    :ets.whereis(table) != :undefined and :ets.info(table, :owner) == self()
  end
end

defmodule LlmCore.TableOwner.Heir do
  @moduledoc false

  # Inherits LlmCore.TableOwner's tables (rows intact) if the owner dies, and
  # hands them back when the owner restarts. It does nothing else and rescues
  # everything it does, because if it dies while holding the tables they are
  # destroyed.

  use GenServer

  @doc false
  def child_spec(opts) do
    %{id: Keyword.get(opts, :name, __MODULE__), start: {__MODULE__, :start_link, [opts]}}
  end

  @spec start_link(keyword()) :: GenServer.on_start()
  def start_link(opts \\ []) do
    GenServer.start_link(__MODULE__, opts, name: Keyword.get(opts, :name, __MODULE__))
  end

  @doc false
  @spec reclaim(pid(), pid(), timeout()) :: :ok
  def reclaim(heir, owner, timeout \\ 5_000) do
    GenServer.call(heir, {:reclaim, owner}, timeout)
  catch
    :exit, _reason -> :ok
  end

  @impl true
  def init(opts) do
    # If the heir itself was restarted, have a running owner name it on its
    # tables before this returns, so there is no window in which the tables
    # name a dead heir.
    owner = Keyword.get(opts, :owner, LlmCore.TableOwner)

    case Process.whereis(owner) do
      pid when is_pid(pid) ->
        try do
          GenServer.call(pid, {:heir_started, self()}, Keyword.get(opts, :timeout, 1_000))
        catch
          :exit, _reason -> :ok
        end

      nil ->
        :ok
    end

    {:ok, %{}}
  end

  @impl true
  def handle_call({:reclaim, owner}, _from, held) do
    {:reply, :ok, give_back(held, owner)}
  end

  def handle_call(_other, _from, held), do: {:reply, {:error, :unknown_call}, held}

  @impl true
  def handle_cast(_msg, held), do: {:noreply, held}

  @impl true
  def handle_info({:"ETS-TRANSFER", tid, _from, table}, held) do
    {:noreply, Map.put(held, table, tid)}
  end

  def handle_info(_msg, held), do: {:noreply, held}

  # Hands each held table to `owner`; keeps (and still protects) any table it
  # cannot hand over, for example because `owner` has already died.
  defp give_back(held, owner) do
    Enum.reduce(held, %{}, fn {table, tid}, kept ->
      cond do
        :ets.info(tid, :owner) != self() ->
          kept

        is_pid(owner) and Process.alive?(owner) ->
          try do
            :ets.give_away(tid, owner, :reclaimed)
            kept
          rescue
            ArgumentError -> Map.put(kept, table, tid)
          end

        true ->
          Map.put(kept, table, tid)
      end
    end)
  end
end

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
  #     between);
  #   * `ensure/2` routes any (re)creation through this process. If the owner
  #     is momentarily absent while `LlmCore.Supervisor` is alive (a restart),
  #     the caller waits for it instead of creating the table itself;
  #   * on start the owner adopts a table another process created while the
  #     application was not running, keeping its rows.
  #
  # Without the application running (unit tests, library use) `ensure/2`
  # creates the table in the caller, as before; the owner adopts it if the
  # application starts later.
  #
  # Accesses go through `with_table/2`, which retries the operation once after
  # a fresh `ensure/2` if the table vanished in between. The one remaining
  # window is adoption of a table created before the application started: a
  # write that lands between the owner copying the rows and replacing the
  # table is lost.

  use GenServer

  alias LlmCore.TableOwner.Heir

  @tables [
    :llm_core_memory_config,
    :llm_core_hindsight_config,
    :llm_core_execution_ports
  ]

  @table_opts [:set, :public, :named_table]

  # How long a caller waits for a restarting owner before falling back.
  @retry_interval_ms 10
  @retry_attempts 200

  @doc false
  def child_spec(opts) do
    %{id: Keyword.get(opts, :name, __MODULE__), start: {__MODULE__, :start_link, [opts]}}
  end

  @doc """
  Options (all optional; the defaults are the application's own instance):

    * `:name` — registered name (default `#{inspect(__MODULE__)}`)
    * `:tables` — table names to own
    * `:heir` — registered name of the heir process, or `nil` for none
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

  Options: `:owner` (registered name, default `#{inspect(__MODULE__)}`) and
  `:supervisor` (registered name whose liveness means "the application is
  running", default `LlmCore.Supervisor`).
  """
  @spec ensure(atom(), keyword()) :: :ok
  def ensure(table, opts \\ []) when is_atom(table) do
    owner = Keyword.get(opts, :owner, __MODULE__)
    supervisor = Keyword.get(opts, :supervisor, LlmCore.Supervisor)
    ensure_loop(table, owner, supervisor, @retry_attempts)
  end

  @doc """
  Runs `fun` (a single ETS operation on `table`) after `ensure/2`, retrying it
  once after a fresh `ensure/2` if the table vanished in between.
  """
  @spec with_table(atom(), (-> result), keyword()) :: result when result: term()
  def with_table(table, fun, opts \\ []) when is_function(fun, 0) do
    ensure(table, opts)

    try do
      fun.()
    rescue
      ArgumentError ->
        ensure(table, opts)
        fun.()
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
    if state.heir, do: Heir.reclaim(state.heir, self())

    Enum.each(state.tables, &own(&1, state))
    {:ok, state}
  end

  @impl true
  def handle_call({:ensure, table}, _from, state) do
    if table in state.tables, do: own(table, state)
    {:reply, :ok, state}
  end

  @impl true
  def handle_cast({:heir_started, heir}, state) do
    state = %{state | heir: heir}

    for table <- state.tables, owned_by_self?(table) do
      :ets.setopts(table, {:heir, heir, table})
    end

    {:noreply, state}
  end

  @impl true
  def handle_info({:"ETS-TRANSFER", _tid, _from, _data}, state), do: {:noreply, state}
  def handle_info(_msg, state), do: {:noreply, state}

  # Client internals

  defp ensure_loop(table, owner, supervisor, attempts) do
    if :ets.whereis(table) == :undefined do
      case Process.whereis(owner) do
        pid when pid == self() ->
          create_local(table)

        pid when is_pid(pid) ->
          try do
            GenServer.call(pid, {:ensure, table})
          catch
            :exit, _reason -> retry_or_create(table, owner, supervisor, attempts)
          end

        nil ->
          retry_or_create(table, owner, supervisor, attempts)
      end
    end

    :ok
  end

  # The owner is absent or stopping. While the supervisor is alive it is being
  # restarted, so wait for it rather than letting this (possibly short-lived)
  # caller own the table. Otherwise the application is not running.
  defp retry_or_create(table, owner, supervisor, attempts) do
    if attempts > 0 and Process.whereis(supervisor) != nil do
      Process.sleep(@retry_interval_ms)
      ensure_loop(table, owner, supervisor, attempts - 1)
    else
      create_local(table)
    end
  end

  defp create_local(table) do
    :ets.new(table, @table_opts)
  rescue
    # Another process created it between the check and the call.
    ArgumentError -> table
  end

  # Owner internals

  defp own(table, state, attempts \\ 3) do
    case :ets.whereis(table) do
      :undefined ->
        :ets.new(table, table_opts(table, state))

      tid ->
        if :ets.info(tid, :owner) == self() do
          set_heir(table, state)
        else
          adopt(table, tid, state, attempts)
        end
    end
  rescue
    # Created or removed by someone else between the check and the call.
    ArgumentError -> if attempts > 0, do: own(table, state, attempts - 1)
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

    own(table, state, attempts - 1)
    :ets.insert(table, rows)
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
  # hands them back when the owner restarts. It does nothing else, so it has
  # no reason to crash.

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
  @spec reclaim(pid(), pid()) :: :ok
  def reclaim(heir, owner), do: GenServer.call(heir, {:reclaim, owner})

  @impl true
  def init(opts) do
    # If the heir itself was restarted, tell a running owner to point its
    # tables at the new heir.
    owner = Keyword.get(opts, :owner, LlmCore.TableOwner)

    case Process.whereis(owner) do
      pid when is_pid(pid) -> GenServer.cast(pid, {:heir_started, self()})
      nil -> :ok
    end

    {:ok, %{}}
  end

  @impl true
  def handle_call({:reclaim, owner}, _from, held) do
    for {_table, tid} <- held, :ets.info(tid, :owner) == self() do
      :ets.give_away(tid, owner, :reclaimed)
    end

    {:reply, :ok, %{}}
  end

  @impl true
  def handle_info({:"ETS-TRANSFER", tid, _from, table}, held) do
    {:noreply, Map.put(held, table, tid)}
  end

  def handle_info(_msg, held), do: {:noreply, held}
end

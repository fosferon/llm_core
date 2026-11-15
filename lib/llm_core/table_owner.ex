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
  # This process is the first child of `LlmCore.Supervisor`, so the tables
  # exist before the boot-time config reload writes to them. While it runs:
  #
  #   * `ensure/1` routes any (re)creation through this process, so a caller
  #     never becomes the owner;
  #   * on start it adopts a table that some other process created while it
  #     was not running (before the application started, or during a restart),
  #     keeping the rows.
  #
  # Without the application running (unit tests, library use) `ensure/1`
  # creates the table in the caller, as before; the owner adopts it if the
  # application starts later.

  use GenServer

  @tables [
    :llm_core_memory_config,
    :llm_core_hindsight_config,
    :llm_core_execution_ports
  ]

  @table_opts [:set, :public, :named_table]

  @spec start_link(keyword()) :: GenServer.on_start()
  def start_link(opts \\ []) do
    GenServer.start_link(__MODULE__, opts, name: __MODULE__)
  end

  @doc false
  @spec tables() :: [atom()]
  def tables, do: @tables

  @doc false
  @spec ensure(atom()) :: :ok
  def ensure(table) when table in @tables do
    if :ets.whereis(table) == :undefined do
      case Process.whereis(__MODULE__) do
        nil -> create_local(table)
        pid when pid == self() -> create_local(table)
        pid -> ensure_via_owner(pid, table)
      end
    end

    :ok
  end

  @impl true
  def init(_opts) do
    Enum.each(@tables, &own/1)
    {:ok, %{}}
  end

  @impl true
  def handle_call({:ensure, table}, _from, state) when table in @tables do
    own(table)
    {:reply, :ok, state}
  end

  defp ensure_via_owner(pid, table) do
    GenServer.call(pid, {:ensure, table})
  catch
    # The owner is stopping or restarting. Its successor adopts whatever
    # table exists when it starts, so creating it here loses nothing.
    :exit, _reason -> create_local(table)
  end

  defp create_local(table) do
    :ets.new(table, @table_opts)
  rescue
    # Another process created it between the check and the call.
    ArgumentError -> table
  end

  defp own(table) do
    case :ets.whereis(table) do
      :undefined ->
        :ets.new(table, @table_opts)

      tid ->
        unless :ets.info(tid, :owner) == self() do
          adopt(table, tid)
        end
    end
  end

  # A public table can be deleted by any process. Copy its rows, replace it
  # with one owned here, and put the rows back.
  defp adopt(table, tid) do
    rows = :ets.tab2list(tid)
    :ets.delete(tid)
    :ets.new(table, @table_opts)
    :ets.insert(table, rows)
  rescue
    # The previous owner exited while we copied: the table is gone, so start
    # an empty one.
    ArgumentError -> create_local(table)
  end
end

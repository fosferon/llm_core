defmodule LlmCore.Test.TableSnapshot do
  @moduledoc false

  # Snapshot the application's owned ETS tables and restore them on exit, so
  # tests that delete or replace them leave the shared state as they found it.
  # Also restores whether the :llm_core application was started.

  import ExUnit.Callbacks, only: [on_exit: 1]

  def preserve do
    app_started? = List.keymember?(Application.started_applications(), :llm_core, 0)

    rows =
      for table <- LlmCore.TableOwner.tables(), into: %{} do
        {table, if(:ets.whereis(table) == :undefined, do: [], else: :ets.tab2list(table))}
      end

    on_exit(fn ->
      running? = List.keymember?(Application.started_applications(), :llm_core, 0)

      cond do
        app_started? and not running? -> {:ok, _} = Application.ensure_all_started(:llm_core)
        running? and not app_started? -> :ok = Application.stop(:llm_core)
        true -> :ok
      end

      for {table, saved} <- rows do
        LlmCore.TableOwner.with_table(table, fn ->
          :ets.delete_all_objects(table)
          :ets.insert(table, saved)
        end)
      end
    end)

    :ok
  end
end

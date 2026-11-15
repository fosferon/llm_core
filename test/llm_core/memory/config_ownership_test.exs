defmodule LlmCore.Memory.ConfigOwnershipTest do
  # Regression: the memory and Hindsight runtime overrides live in named ETS
  # tables. When a short-lived process was the first to touch a table it became
  # its owner, and the table (with the override) vanished when that process
  # exited. Readers then silently fell back to the defaults.
  use ExUnit.Case, async: false

  alias LlmCore.Executor.Control
  alias LlmCore.Memory.Config, as: MemoryConfig
  alias LlmCore.Memory.Hindsight.Config, as: HindsightConfig

  setup do
    on_exit(fn ->
      MemoryConfig.clear_runtime_override()
      HindsightConfig.clear_runtime_override()
    end)

    :ok
  end

  test "memory backend set from a process that exits survives it" do
    # Simulate the table not existing yet, so the short-lived process below
    # is the first to touch it. A public table can be deleted by any process.
    drop_table(:llm_core_memory_config)

    run_and_exit(fn ->
      :ok = MemoryConfig.set_runtime_override(%{"backend" => "foresight_inprocess"})
    end)

    assert MemoryConfig.backend() == :foresight_inprocess
    assert Task.await(Task.async(&MemoryConfig.backend/0)) == :foresight_inprocess
  end

  test "Hindsight runtime override set from a process that exits survives it" do
    drop_table(:llm_core_hindsight_config)

    run_and_exit(fn ->
      :ok = HindsightConfig.set_runtime_override(%{default_bank_id: "survives-exit"})
    end)

    assert HindsightConfig.effective_config().default_bank_id == "survives-exit"

    assert Task.await(Task.async(fn -> HindsightConfig.effective_config().default_bank_id end)) ==
             "survives-exit"
  end

  test "an active port registered by one process survives another's exit" do
    drop_table(:llm_core_execution_ports)
    port = Port.open({:spawn, "cat"}, [:binary])
    on_exit(fn -> if Port.info(port), do: Port.close(port) end)

    # The first execution's process touches the table first; a second
    # execution registers while it runs. When the first one finishes, the
    # second registration must remain visible.
    test_pid = self()

    {first, ref} =
      spawn_monitor(fn ->
        :ok = Control.clear_active(:first_execution)
        send(test_pid, :first_registered)
        receive do: (:finish -> :ok)
      end)

    assert_receive :first_registered, 1_000
    :ok = Control.set_active_port(:second_execution, port)

    send(first, :finish)
    assert_receive {:DOWN, ^ref, :process, ^first, :normal}, 1_000

    assert Control.lookup(:second_execution) == {:ok, port}
    Control.clear_active(:second_execution)
  end

  defp drop_table(table) do
    if :ets.whereis(table) != :undefined, do: :ets.delete(table)
  end

  defp run_and_exit(fun) do
    {pid, ref} = spawn_monitor(fun)
    assert_receive {:DOWN, ^ref, :process, ^pid, :normal}, 1_000
  end
end

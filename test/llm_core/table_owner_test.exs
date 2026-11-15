defmodule LlmCore.TableOwnerTest do
  use ExUnit.Case, async: false

  alias LlmCore.Memory.Config, as: MemoryConfig
  alias LlmCore.Memory.Hindsight.Config, as: HindsightConfig
  alias LlmCore.TableOwner

  test "the application's owner process owns every table" do
    owner = Process.whereis(TableOwner)
    assert is_pid(owner)

    for table <- TableOwner.tables() do
      assert :ets.info(table, :owner) == owner, "#{table} is not owned by #{inspect(TableOwner)}"
    end
  end

  test "a table recreated by a caller while the app runs is owned by the owner" do
    :ets.delete(:llm_core_memory_config)

    {pid, ref} = spawn_monitor(fn -> MemoryConfig.backend() end)
    assert_receive {:DOWN, ^ref, :process, ^pid, :normal}, 1_000

    assert :ets.info(:llm_core_memory_config, :owner) == Process.whereis(TableOwner)
  end

  test "on restart the owner adopts a table another process created, keeping its rows" do
    on_exit(fn ->
      unless Process.whereis(TableOwner) do
        Supervisor.restart_child(LlmCore.Supervisor, TableOwner)
      end

      MemoryConfig.clear_runtime_override()
    end)

    :ok = Supervisor.terminate_child(LlmCore.Supervisor, TableOwner)

    # While the owner is down, another process creates the table and writes
    # to it. (Background memory processes may get there first; either way the
    # table is not owned by the owner, which is what this test needs.)
    test_pid = self()

    stray =
      spawn(fn ->
        :ok = MemoryConfig.set_runtime_override(%{"backend" => "foresight_http"})
        send(test_pid, :written)
        receive do: (:finish -> :ok)
      end)

    assert_receive :written, 1_000

    {:ok, owner} = Supervisor.restart_child(LlmCore.Supervisor, TableOwner)
    assert :ets.info(:llm_core_memory_config, :owner) == owner

    ref = Process.monitor(stray)
    send(stray, :finish)
    assert_receive {:DOWN, ^ref, :process, ^stray, :normal}, 1_000

    assert MemoryConfig.backend() == :foresight_http
  end

  describe "application boot" do
    setup do
      root = Path.join(System.tmp_dir!(), "llm_core_boot-#{System.unique_integer([:positive])}")
      home = Path.join(root, "home")
      config_path = Path.join(root, "llm_core.toml")
      File.mkdir_p!(home)
      File.write!(config_path, "[memory]\nbackend = \"foresight_inprocess\"\n")

      prev = %{
        "LLM_CORE_HOME" => System.get_env("LLM_CORE_HOME"),
        "LLM_CORE_CONFIG" => System.get_env("LLM_CORE_CONFIG")
      }

      # Isolate the operator's home layer; inject the memory layer explicitly.
      System.put_env("LLM_CORE_HOME", home)
      System.put_env("LLM_CORE_CONFIG", config_path)

      on_exit(fn ->
        Enum.each(prev, fn
          {k, nil} -> System.delete_env(k)
          {k, v} -> System.put_env(k, v)
        end)

        restart_app()
        MemoryConfig.clear_runtime_override()
        HindsightConfig.clear_runtime_override()
        File.rm_rf(root)
      end)

      :ok
    end

    test "a configured [memory] backend takes effect after the application starts" do
      restart_app()

      assert MemoryConfig.backend() == :foresight_inprocess
      assert Task.await(Task.async(&MemoryConfig.backend/0)) == :foresight_inprocess
      # The loader turns the REST client off for the in-process backend.
      assert HindsightConfig.effective_config().enabled == false
    end
  end

  defp restart_app do
    :ok = Application.stop(:llm_core)
    {:ok, _} = Application.ensure_all_started(:llm_core)
  end
end

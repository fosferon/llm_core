defmodule LlmCore.TableOwnerTest do
  use ExUnit.Case, async: false

  alias LlmCore.Memory.Config, as: MemoryConfig
  alias LlmCore.Memory.Hindsight.Config, as: HindsightConfig
  alias LlmCore.TableOwner
  alias LlmCore.TableOwner.Heir

  describe "the application's instance" do
    setup do
      LlmCore.Test.TableSnapshot.preserve()
    end

    test "owns every table, each naming the heir" do
      owner = Process.whereis(TableOwner)
      heir = Process.whereis(Heir)
      assert is_pid(owner) and is_pid(heir)

      for table <- TableOwner.tables() do
        assert :ets.info(table, :owner) == owner, "#{table} is not owned by the owner"
        assert :ets.info(table, :heir) == heir, "#{table} does not name the heir"
      end
    end

    test "a table recreated by a caller is owned by the owner" do
      :ets.delete(:llm_core_memory_config)

      {pid, ref} = spawn_monitor(fn -> MemoryConfig.backend() end)
      assert_receive {:DOWN, ^ref, :process, ^pid, :normal}, 1_000

      assert :ets.info(:llm_core_memory_config, :owner) == Process.whereis(TableOwner)
    end

    test "an owner crash keeps the runtime overrides" do
      :ok = MemoryConfig.set_runtime_override(%{"backend" => "foresight_http"})
      :ok = HindsightConfig.set_runtime_override(%{default_bank_id: "kept-on-crash"})

      old = Process.whereis(TableOwner)
      ref = Process.monitor(old)
      Process.exit(old, :kill)
      assert_receive {:DOWN, ^ref, :process, ^old, :killed}, 1_000

      new = wait_for_restart(TableOwner, old)
      assert MemoryConfig.backend() == :foresight_http
      assert HindsightConfig.effective_config().default_bank_id == "kept-on-crash"

      for table <- TableOwner.tables() do
        assert :ets.info(table, :owner) == new
      end
    end
  end

  describe "application boot" do
    setup do
      LlmCore.Test.TableSnapshot.preserve()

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

      # Registered after preserve/0, so this runs first: the environment is
      # back before the application is restarted.
      on_exit(fn ->
        Enum.each(prev, fn
          {k, nil} -> System.delete_env(k)
          {k, v} -> System.put_env(k, v)
        end)

        restart_app()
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

  # The cases below run private instances (own names, own tables), so they
  # leave the application's tables alone.
  describe "a private instance" do
    setup do
      n = System.unique_integer([:positive])

      names = %{
        table: :"table_owner_test_#{n}",
        owner: :"table_owner_test_owner_#{n}",
        heir: :"table_owner_test_heir_#{n}",
        supervisor: :"table_owner_test_sup_#{n}"
      }

      {:ok, names}
    end

    test "adoption keeps the rows when the previous owner exits mid-adoption", names do
      %{table: table, owner: owner} = names
      stray = spawn_table_holder(table, [{:k, :v}])

      kill_stray = fn ^table ->
        ref = Process.monitor(stray)
        Process.exit(stray, :kill)
        receive do: ({:DOWN, ^ref, :process, ^stray, _} -> :ok)
      end

      pid =
        start_supervised!(
          {TableOwner, name: owner, tables: [table], heir: nil, after_adopt_copy: kill_stray}
        )

      refute Process.alive?(stray)
      assert :ets.info(table, :owner) == pid
      assert :ets.lookup(table, :k) == [{:k, :v}]
    end

    test "a write retries once if the table vanished after ensure", names do
      %{table: table, owner: owner, supervisor: supervisor} = names
      pid = start_supervised!({TableOwner, name: owner, tables: [table], heir: nil})
      opts = [owner: owner, supervisor: supervisor]

      first? = :counters.new(1, [])

      TableOwner.with_table(
        table,
        fn ->
          if :counters.get(first?, 1) == 0 do
            :counters.add(first?, 1, 1)
            :ets.delete(table)
          end

          :ets.insert(table, {:k, :written})
        end,
        opts
      )

      assert :ets.info(table, :owner) == pid
      assert :ets.lookup(table, :k) == [{:k, :written}]
    end

    test "while the owner restarts, callers wait for it instead of owning the table", names do
      %{table: table, owner: owner, supervisor: supervisor} = names
      Process.register(self(), supervisor)
      opts = [owner: owner, supervisor: supervisor]

      start_supervised!({TableOwner, name: owner, tables: [table], heir: nil})
      :ok = stop_supervised(owner)
      assert :ets.whereis(table) == :undefined

      # Short-lived callers write while the owner is down, then exit.
      callers =
        for key <- [:a, :b] do
          spawn_monitor(fn ->
            TableOwner.with_table(table, fn -> :ets.insert(table, {key, 1}) end, opts)
          end)
        end

      Process.sleep(50)
      assert :ets.whereis(table) == :undefined
      pid = start_supervised!({TableOwner, name: owner, tables: [table], heir: nil})

      for {caller, ref} <- callers do
        assert_receive {:DOWN, ^ref, :process, ^caller, :normal}, 2_000
      end

      assert :ets.info(table, :owner) == pid
      assert Enum.sort(:ets.tab2list(table)) == [{:a, 1}, {:b, 1}]
    end

    test "without the application, a caller creates the table itself", names do
      %{table: table, owner: owner, supervisor: supervisor} = names

      :ok = TableOwner.ensure(table, owner: owner, supervisor: supervisor)

      assert :ets.info(table, :owner) == self()
    end

    test "the heir keeps the tables across an owner crash", names do
      %{table: table, owner: owner, heir: heir} = names
      heir_pid = start_supervised!({Heir, name: heir, owner: owner})
      old = start_supervised!({TableOwner, name: owner, tables: [table], heir: heir})
      :ets.insert(table, {:k, :kept})

      ref = Process.monitor(old)
      Process.exit(old, :kill)
      assert_receive {:DOWN, ^ref, :process, ^old, :killed}, 1_000

      new = wait_for_restart(owner, old)
      assert :ets.info(table, :owner) == new
      assert :ets.info(table, :heir) == heir_pid
      assert :ets.lookup(table, :k) == [{:k, :kept}]
    end

    test "a restarted heir is named by the owner's tables again", names do
      %{table: table, owner: owner, heir: heir} = names
      old_heir = start_supervised!({Heir, name: heir, owner: owner})
      start_supervised!({TableOwner, name: owner, tables: [table], heir: heir})

      ref = Process.monitor(old_heir)
      Process.exit(old_heir, :kill)
      assert_receive {:DOWN, ^ref, :process, ^old_heir, :killed}, 1_000

      new_heir = wait_for_restart(heir, old_heir)
      assert eventually(fn -> :ets.info(table, :heir) == new_heir end)
    end
  end

  defp spawn_table_holder(table, rows) do
    test_pid = self()

    pid =
      spawn(fn ->
        :ets.new(table, [:set, :public, :named_table])
        :ets.insert(table, rows)
        send(test_pid, :created)
        receive do: (:finish -> :ok)
      end)

    on_exit(fn -> Process.exit(pid, :kill) end)
    assert_receive :created, 1_000
    pid
  end

  defp wait_for_restart(name, old) do
    assert eventually(fn ->
             pid = Process.whereis(name)
             is_pid(pid) and pid != old
           end)

    Process.whereis(name)
  end

  defp eventually(fun, attempts \\ 100) do
    cond do
      fun.() -> true
      attempts == 0 -> false
      true -> Process.sleep(10) && eventually(fun, attempts - 1)
    end
  end

  defp restart_app do
    :ok = Application.stop(:llm_core)
    {:ok, _} = Application.ensure_all_started(:llm_core)
  end
end

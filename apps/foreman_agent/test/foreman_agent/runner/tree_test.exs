defmodule ForemanAgent.Runner.TreeTest do
  use ExUnit.Case, async: true

  alias ForemanAgent.Runner.{Local, Tree}

  # Cancelling an operation stops what its commands started. Commands it
  # runs side by side are started from tasks, which own those ports.
  test "os_pids/1 finds the programs an operation's tasks started, as well as its own" do
    test_pid = self()

    operation =
      spawn(fn ->
        task = Task.async(fn -> Local.run("sleep", ["30"], []) end)
        send(test_pid, {:task, task.pid})
        Local.run("sleep", ["31"], [])
      end)

    assert_receive {:task, _task_pid}

    assert Enum.any?(1..100, fn _ ->
             Process.sleep(20)
             length(Tree.os_pids(operation)) == 2
           end)

    roots = Tree.os_pids(operation)
    Tree.terminate(roots, 1_000)
    Process.exit(operation, :kill)

    # Someone else's commands aren't this operation's.
    assert Tree.os_pids(self()) == []
  end

  # A port another process is still opening has OS pid 0 until its program
  # has been forked. Nothing may be stopped by that pid: every process on
  # the box descends from 0.
  test "os_pids/1 never gives the pid of a program that's still being started" do
    operation =
      spawn_link(fn ->
        true_path = System.find_executable("true")

        for _ <- Stream.cycle([:ok]) do
          port = Port.open({:spawn_executable, true_path}, [:exit_status])
          receive do: ({^port, {:exit_status, _}} -> :ok)
        end
      end)

    seen = Enum.flat_map(1..2_000, fn _ -> Tree.os_pids(operation) end)
    Process.unlink(operation)
    Process.exit(operation, :kill)

    assert seen != []
    assert Enum.filter(seen, &(&1 <= 0)) == []
  end

  test "descendants/2 finds a root's whole tree, and nothing from pid 0" do
    table = %{1 => 0, 2 => 0, 10 => 1, 11 => 10, 12 => 11, 20 => 1}

    assert Enum.sort(Tree.descendants([10], table)) == [11, 12]
    assert Tree.descendants([0], table) == []
    assert Enum.sort(Tree.descendants([0, 10], table)) == [11, 12]
  end

  # A task that hasn't started its command yet when the operation is
  # cancelled would start it after the snapshot of what to stop. It's
  # found by its link to the operation, which it has from the moment it
  # exists: before it has run at all, and whatever kind of process it is.
  test "freeze/2 stops what an operation started where it is, and nothing else" do
    test_pid = self()

    keeper =
      spawn(fn ->
        operation =
          spawn_link(fn ->
            child =
              spawn_link(fn ->
                grandchild = spawn_link(fn -> wait_then(test_pid, :grandchild_ran) end)
                send(test_pid, {:grandchild, grandchild})
                wait_then(test_pid, :child_ran)
              end)

            send(test_pid, {:child, child})
            Process.sleep(:infinity)
          end)

        send(test_pid, {:operation, operation})
        wait_then(test_pid, :keeper_ran)
      end)

    assert_receive {:operation, operation}
    assert_receive {:child, child}
    assert_receive {:grandchild, grandchild}

    assert Enum.sort(Tree.freeze(operation, [keeper])) == Enum.sort([child, grandchild])

    for pid <- [child, grandchild, keeper], do: send(pid, :go)
    assert_receive :keeper_ran
    refute_receive :child_ran, 100
    refute_received :grandchild_ran

    Process.exit(operation, :kill)
  end

  defp wait_then(test_pid, message) do
    receive do
      :go -> send(test_pid, message)
    end
  end
end

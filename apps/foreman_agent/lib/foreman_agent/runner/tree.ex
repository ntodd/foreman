defmodule ForemanAgent.Runner.Tree do
  @moduledoc """
  Kills the processes a command started, all the way down.

  MuonTrap kills its direct child when its port closes, but without cgroups
  that's all: what `docker compose up` starts, or git's
  `git-remote-https`, would keep running after a cancel or a timeout and
  race the next operation. This finds every descendant of the MuonTrap
  processes an Erlang process owns, asks them to stop, and kills whatever
  is left after a grace period.

  A process that left the tree (a daemon that double-forked to init) isn't
  found. Catching those too would take a cgroup per command, which needs
  the agent's VM moved into a leaf cgroup of a delegated subtree.
  """

  require Logger

  @poll 100

  # How often, and how many times, to look for the pid of a program that's
  # still being started.
  @start_poll 5
  @start_tries 200

  @doc """
  OS pids of the external programs (ports) `pid` owns, and of those owned
  by tasks it started: commands an operation runs side by side are each
  run from a task of their own.

  A program still being started has no pid yet, so this waits for it.
  """
  @spec os_pids(pid()) :: [pos_integer()]
  def os_pids(pid) do
    for port <- Port.list(),
        {:connected, owner} <- [Port.info(port, :connected)],
        owner == pid or started_by?(owner, pid),
        os_pid <- os_pid(port, @start_tries),
        do: os_pid
  end

  # Erlang says 0 until the program has been forked. One that never gets a
  # pid is left out: its port closes when its owner is killed.
  defp os_pid(port, tries) do
    case Port.info(port, :os_pid) do
      {:os_pid, 0} when tries > 0 ->
        Process.sleep(@start_poll)
        os_pid(port, tries - 1)

      {:os_pid, os_pid} when is_integer(os_pid) and os_pid > 0 ->
        [os_pid]

      _ ->
        []
    end
  end

  @doc """
  Suspends the processes `pid` started (and theirs), so none of them
  starts a command once `os_pids/1` has been asked what to stop. They're
  found by their links: a process started with a link has it from the
  moment it exists, before it has run at all. `except` are the processes
  `pid` is linked to that it didn't start (whoever started it). `pid`
  itself is the caller's to suspend, first. Returns what was suspended.
  """
  @spec freeze(pid(), [pid()]) :: [pid()]
  def freeze(pid, except), do: freeze([pid], [pid | except], [])

  defp freeze([], _seen, frozen), do: frozen

  defp freeze([pid | rest], seen, frozen) do
    linked =
      case Process.info(pid, :links) do
        {:links, links} ->
          for link <- links, is_pid(link), link not in seen, suspend(link), do: link

        nil ->
          []
      end

    freeze(rest ++ linked, seen ++ linked, frozen ++ linked)
  end

  defp suspend(pid) do
    :erlang.suspend_process(pid)
    true
  catch
    :error, :badarg -> false
  end

  # Task records who started it, and who started them.
  defp started_by?(owner, pid) do
    case Process.info(owner, :dictionary) do
      {:dictionary, dictionary} -> pid in List.wrap(dictionary[:"$callers"])
      nil -> false
    end
  end

  @doc """
  Sends SIGTERM to every descendant of `roots`, waits up to `grace`
  milliseconds for them to exit, then SIGKILLs the rest. The roots
  themselves (MuonTrap) exit once their child has. Returns whether any
  descendant was signalled.
  """
  @spec terminate([non_neg_integer()], non_neg_integer()) :: :empty | :signalled
  def terminate([], _grace), do: :empty

  def terminate(roots, grace) do
    pids = descendants(roots, processes())

    if pids != [] and signal(pids, "TERM") do
      deadline = System.monotonic_time(:millisecond) + grace
      survivors = wait(roots, pids, deadline)
      kill(roots, survivors, 20)
      :signalled
    else
      :empty
    end
  end

  # Waits for the tree to exit; returns what's still alive when time is up.
  defp wait(roots, known, deadline) do
    table = processes()
    alive = alive(roots, known, table)

    cond do
      alive == [] ->
        []

      System.monotonic_time(:millisecond) >= deadline ->
        alive

      true ->
        Process.sleep(@poll)
        wait(roots, Enum.uniq(known ++ alive), deadline)
    end
  end

  # SIGKILLs repeatedly: a process can fork between one scan and the next.
  defp kill(_roots, [], _tries), do: :ok

  defp kill(_roots, pids, 0) do
    Logger.warning("couldn't kill processes #{inspect(pids)}")
    :ok
  end

  defp kill(roots, pids, tries) do
    signal(pids, "KILL")
    Process.sleep(@poll)
    kill(roots, alive(roots, pids, processes()), tries - 1)
  end

  # Known pids still running, plus any new descendants of the roots.
  defp alive(roots, known, table) do
    Enum.uniq(Enum.filter(known, &Map.has_key?(table, &1)) ++ descendants(roots, table))
  end

  @doc false
  # Every descendant of `roots` in `table` (pid => ppid), roots excluded.
  # 0 is no program's pid, but it's init's parent: walking from it would
  # find every process on the box.
  def descendants(roots, table) do
    children = Enum.group_by(table, fn {_pid, ppid} -> ppid end, fn {pid, _} -> pid end)
    walk(Enum.filter(roots, &(&1 > 0)), children, [])
  end

  defp walk([], _children, acc), do: acc

  defp walk([pid | rest], children, acc) do
    kids = Map.get(children, pid, []) -- acc
    walk(kids ++ rest, children, acc ++ kids)
  end

  defp signal(pids, sig) do
    args = Enum.map(pids, &Integer.to_string/1)
    # The shell's kill builtin: there may be no kill binary on the box.
    script = ~S"""
    result=1
    for pid do
      if kill -s "$0" "$pid" 2>/dev/null; then result=0; fi
    done
    exit "$result"
    """

    {_, status} = System.cmd("sh", ["-c", script, sig | args])
    status == 0
  end

  @doc false
  # Running processes as pid => ppid, zombies left out.
  def processes do
    case :os.type() do
      {:unix, :linux} -> proc_processes()
      _ -> ps_processes()
    end
  end

  defp proc_processes do
    "/proc"
    |> File.ls!()
    |> Enum.flat_map(fn name ->
      with {pid, ""} <- Integer.parse(name),
           {:ok, stat} <- File.read("/proc/#{name}/stat"),
           {state, ppid} <- parse_stat(stat),
           true <- state != "Z" do
        [{pid, ppid}]
      else
        _ -> []
      end
    end)
    |> Map.new()
  end

  # "pid (comm) state ppid ...": comm can hold spaces and parentheses.
  defp parse_stat(stat) do
    with [_, rest] <- :binary.split(stat, ")", [:global]) |> split_last(),
         [state, ppid | _] <- String.split(rest),
         {ppid, ""} <- Integer.parse(ppid) do
      {state, ppid}
    else
      _ -> nil
    end
  end

  defp split_last(parts) when length(parts) >= 2,
    do: [Enum.join(Enum.drop(parts, -1), ")"), List.last(parts)]

  defp split_last(_), do: nil

  defp ps_processes do
    case System.cmd("ps", ["-A", "-o", "pid=", "-o", "ppid=", "-o", "stat="]) do
      {output, 0} ->
        for line <- String.split(output, "\n", trim: true),
            [pid, ppid, stat | _] <- [String.split(line)],
            not String.starts_with?(stat, "Z"),
            {pid, ""} <- [Integer.parse(pid)],
            {ppid, ""} <- [Integer.parse(ppid)],
            into: %{},
            do: {pid, ppid}

      _ ->
        %{}
    end
  end
end

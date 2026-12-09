defmodule ForemanAgent.VM.MoveReport do
  @moduledoc """
  What the join says about moving environments (protocol 11): where
  environments moving to this box come in, and what a VM moving with its
  memory would have to match here.

  Moves come in over the tailnet: on the IPv4 address of the tailnet's
  interface (`move_interface`, `tailscale0`), or on `move_address` when
  it's set, at `move_port`. A box with neither reports no address, and
  takes no moves.

  A VM moving with its memory keeps the CPU features it booted with, so
  the boxes have to agree on them: the CPU's model, a digest of its
  feature flags, and the kernel, whose KVM decides which of them a guest
  gets. The guest image and the address pool its slots come from have to
  match too. The control plane groups boxes that agree.

  So does the agent disk (protocol 14), byte for byte: a moving VM keeps
  the filesystem it mounted. The box makes its disk now if it hasn't, so
  it can say which it has.
  """

  alias ForemanAgent.Config
  alias ForemanAgent.VM.{Helper, Image}

  @spec report(Config.t()) :: map()
  def report(%Config{} = config) do
    cpuinfo = read(Path.join(config.proc, "cpuinfo"))

    %{}
    |> put(:cpu, field(cpuinfo, "model name"))
    |> put(:cpu_flags, flags_digest(field(cpuinfo, "flags")))
    |> put(:kernel, read(Path.join(config.proc, "sys/kernel/osrelease")) |> trim())
    |> put(:guest, config.guest_sha256)
    |> put(:pool, pool(config))
    |> put(:agent_disk, agent_disk(config))
    |> put_address(config)
  end

  defp agent_disk(config) do
    case Image.ensure_agent_disk(config, ForemanAgent.Runner, fn _stream, _data -> :ok end) do
      {:ok, %{digest: digest}} -> digest
      {:error, _} -> nil
    end
  end

  defp put_address(report, config) do
    case address(config) do
      nil -> report
      address -> Map.merge(report, %{address: address, port: config.move_port})
    end
  end

  @doc "The address moves come in on, or nil."
  @spec address(Config.t()) :: String.t() | nil
  def address(%Config{move_address: address}) when is_binary(address) and address != "",
    do: address

  def address(%Config{move_interface: interface}) when is_binary(interface) do
    with {:ok, interfaces} <- :inet.getifaddrs(),
         {_, opts} <- List.keyfind(interfaces, String.to_charlist(interface), 0),
         {a, b, c, d} <- Enum.find_value(opts, &ipv4/1) do
      "#{a}.#{b}.#{c}.#{d}"
    else
      _ -> nil
    end
  end

  def address(_config), do: nil

  defp ipv4({:addr, {_, _, _, _} = addr}), do: addr
  defp ipv4(_), do: nil

  defp pool(config) do
    case Helper.pool(config) do
      {:ok, pool} -> pool
      :error -> nil
    end
  end

  # The first processor's value of a /proc/cpuinfo field.
  defp field(nil, _name), do: nil

  defp field(cpuinfo, name) do
    case Regex.run(~r/^#{Regex.escape(name)}\s*:\s*(.*)$/m, cpuinfo) do
      [_, value] -> String.trim(value)
      _ -> nil
    end
  end

  defp flags_digest(nil), do: nil

  defp flags_digest(flags) do
    flags
    |> String.split()
    |> Enum.uniq()
    |> Enum.sort()
    |> Enum.join(" ")
    |> then(&:crypto.hash(:sha256, &1))
    |> Base.encode16(case: :lower)
  end

  defp read(path) do
    case File.read(path) do
      {:ok, content} -> content
      _ -> nil
    end
  end

  defp trim(nil), do: nil
  defp trim(value), do: String.trim(value)

  defp put(map, _key, nil), do: map
  defp put(map, _key, ""), do: map
  defp put(map, key, value), do: Map.put(map, key, value)
end

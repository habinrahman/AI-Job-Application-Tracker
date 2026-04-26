defmodule JobTracker.DotenvExport do
  @moduledoc false

  @doc """
  Writes Dotenvy-merged vars into the OS environment.

  Windows may include synthetic entries (e.g. `=C:`) in `System.get_env/0`; those
  are skipped because `System.put_env/2` rejects keys containing `=`.
  """
  def put_os_env(vars) when is_map(vars) do
    Enum.each(vars, fn {k, v} -> put_one(k, v) end)
  end

  defp put_one(k, v) when is_binary(v) do
    kn = normalize_key(k)

    if valid_os_env_key?(kn) do
      System.put_env(kn, v)
    end
  end

  defp put_one(_, _), do: :ok

  defp normalize_key(k) when is_binary(k), do: k
  defp normalize_key(k) when is_list(k), do: List.to_string(k)
  defp normalize_key(_), do: ""

  defp valid_os_env_key?(""), do: false

  defp valid_os_env_key?(k) do
    is_binary(k) and not String.contains?(k, "=") and
      Regex.match?(~r/^[A-Za-z_][A-Za-z0-9_.()\-]*$/, k)
  end
end

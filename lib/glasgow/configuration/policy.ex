defmodule Glasgow.Configuration.Policy do
  @moduledoc false

  def validate(config) do
    with :ok <- callbacks(config),
         :ok <- storage(config) do
      cond do
        not keys?(config.redact) -> {:error, "redact must contain atom or string keys"}
        not rates?(config.sampling) -> {:error, "sampling must map Logger levels to probabilities between 0 and 1"}
        true -> :ok
      end
    end
  end

  defp callbacks(config) do
    if Enum.all?([config.redactor, config.trace_context, config.transport], &(is_nil(&1) or is_function(&1, 1))),
      do: :ok,
      else: {:error, "redactor, trace_context and transport must be functions of arity one"}
  end

  defp storage(%{spool_dir: nil, dead_letter: false}), do: :ok

  defp storage(%{spool_dir: dir, dead_letter: dl}) do
    if is_binary(dir) and Path.type(dir) == :absolute and is_boolean(dl),
      do: :ok,
      else: {:error, "disk delivery requires an absolute spool_dir and boolean dead_letter"}
  end

  defp keys?(keys), do: is_list(keys) and Enum.all?(keys, &(is_atom(&1) or is_binary(&1)))

  defp rates?(rates) when is_map(rates) do
    Enum.all?(rates, fn {level, p} -> level in Logger.levels() and is_number(p) and p >= 0 and p <= 1 end)
  end

  defp rates?(_), do: false
end

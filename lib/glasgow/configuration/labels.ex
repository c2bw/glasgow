defmodule Glasgow.Configuration.Labels do
  @moduledoc false
  def valid_name?(key), do: is_binary(key) and Regex.match?(~r/\A[a-zA-Z_][a-zA-Z0-9_]*\z/, key)

  defp label_value?({:event, :level}), do: true
  defp label_value?({:metadata, key}), do: is_atom(key)

  defp label_value?({:metadata, key, allowed}) do
    is_atom(key) and is_list(allowed) and allowed != [] and Enum.all?(allowed, &(is_binary(&1) and String.valid?(&1)))
  end

  defp label_value?(value), do: is_binary(value) and String.valid?(value)

  def validate_labels([]), do: {:error, "at least one label is required"}

  def validate_labels(labels) do
    valid =
      is_list(labels) and
        Enum.all?(labels, fn
          {key, value} -> valid_name?(key) and label_value?(value)
          _ -> false
        end)

    cond do
      not valid -> {:error, "labels must be a list of binary {key, value} tuples with valid label names"}
      Enum.uniq_by(labels, &elem(&1, 0)) != labels -> {:error, "duplicate label names"}
      true -> :ok
    end
  end

  def validate_metadata(:all), do: :ok
  def validate_metadata(other) when not is_list(other), do: {:error, "metadata must be a list of atoms or :all"}

  def validate_metadata(metadata) when is_list(metadata) do
    metadata
    |> Enum.all?(fn m -> is_atom(m) end)
    |> case do
      true -> :ok
      false -> {:error, "metadata must be a list of atoms or :all"}
    end
  end
end

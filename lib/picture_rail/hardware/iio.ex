defmodule PictureRail.Hardware.IIO do
  @moduledoc """
  Sensors with a kernel driver (Industrial I/O), read from
  `/sys/bus/iio/devices`. Which number a sensor gets there depends on the
  order they start in, so they're found by name.
  """

  @root "/sys/bus/iio/devices"

  @doc "The directory of the sensor called `name`, or `nil`."
  @spec device(String.t(), Path.t()) :: Path.t() | nil
  def device(name, root \\ @root) do
    Path.join(root, "iio:device*")
    |> Path.wildcard()
    |> Enum.find(&match?({:ok, ^name}, read(Path.join(&1, "name"))))
  end

  @doc "The number in one of a sensor's files."
  @spec number(Path.t()) :: {:ok, number()} | {:error, term()}
  def number(path) do
    with {:ok, text} <- read(path) do
      case Float.parse(text) do
        {value, ""} -> {:ok, value}
        _ -> {:error, {:not_a_number, text}}
      end
    end
  end

  defp read(path) do
    with {:ok, text} <- File.read(path), do: {:ok, String.trim(text)}
  end
end

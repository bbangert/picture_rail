defmodule PictureRail.Faces do
  @moduledoc """
  Finds faces in a small picture, with the YuNet network
  (`priv/yunet`). The work is done by a program of its own
  (`c_src/faces.c`), so that nothing it does can bring the slideshow down.

  It finds faces from about 10 pixels wide. A picture 320 pixels wide takes
  the PF1007L half a second.
  """

  @min_score "0.6"
  @narrowest 32

  @typedoc "Where a face is, as fractions of the picture's width and height."
  @type face :: %{left: float(), top: float(), width: float(), height: float()}

  @doc "The faces in a picture of `w` x `h` RGBA pixels. Raises when it can't look."
  @spec find(binary(), pos_integer(), pos_integer()) :: [face()]
  # Strips too narrow for a face come out of the network as noise.
  def find(_rgba, w, h) when min(w, h) < @narrowest, do: []

  def find(rgba, w, h) when byte_size(rgba) == w * h * 4 do
    priv = :code.priv_dir(:picture_rail)
    file = Path.join(System.tmp_dir!(), "faces-#{System.unique_integer([:positive])}.rgba")

    try do
      File.write!(file, rgba)
      weights = Path.join(priv, "yunet/weights.bin")
      args = [weights, file, "#{w}", "#{h}", @min_score]

      case System.cmd(Path.join(priv, "faces"), args, stderr_to_stdout: true) do
        {lines, 0} -> lines |> String.split("\n", trim: true) |> Enum.map(&face(&1, w, h))
        {output, status} -> raise "finding faces failed (#{status}): #{String.trim(output)}"
      end
    after
      File.rm(file)
    end
  end

  defp face(line, w, h) do
    [_score, left, top, width, height] =
      line |> String.split(" ") |> Enum.map(&String.to_float/1)

    %{left: left / w, top: top / h, width: width / w, height: height / h}
  end
end

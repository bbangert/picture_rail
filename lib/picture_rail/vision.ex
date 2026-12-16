defmodule PictureRail.Vision do
  @moduledoc """
  Looks at a small picture of a photo with two neural networks:

    * `faces/1` finds faces, with YuNet (`priv/yunet`), from about 10 pixels
      wide
    * `scores/2` says how good crops of it look, with GAIC (`priv/gaic`),
      which learned that from people's scores for many crops of many photos

  Each runs in a program of its own (`c_src/`), so that nothing it does can
  bring the slideshow down. For a picture of 341 x 256 pixels the first takes
  the PF1007L half a second, and the second one and a half.
  """

  @typedoc "A picture: RGBA pixels, width and height."
  @type picture :: {binary(), pos_integer(), pos_integer()}

  @typedoc "Where a face is, as fractions of the picture's width and height."
  @type face :: %{left: float(), top: float(), width: float(), height: float()}

  @typedoc "Left, top, right and bottom, as fractions of the picture's width and height."
  @type crop :: {number(), number(), number(), number()}

  @min_face_score "0.6"

  @doc "The faces in a picture. Raises when it can't look."
  @spec faces(picture()) :: [face()]
  def faces({_rgba, w, h} = picture) do
    for line <- run("faces", "yunet", picture, [@min_face_score]) do
      [_score, left, top, width, height] =
        line |> String.split(" ") |> Enum.map(&String.to_float/1)

      %{left: left / w, top: top / h, width: width / w, height: height / h}
    end
  end

  @doc """
  A score for each crop, higher being better. They only compare crops of the
  same photo. Raises when it can't look.
  """
  @spec scores(picture(), [crop()]) :: [float()]
  def scores(_picture, []), do: []

  def scores(picture, crops) do
    args =
      for crop <- crops,
          side <- Tuple.to_list(crop),
          do: :erlang.float_to_binary(side / 1, [:short])

    lines = run("crops", "gaic", picture, args)
    true = length(lines) == length(crops)
    Enum.map(lines, &String.to_float/1)
  end

  defp run(program, weights, {rgba, w, h}, args) when byte_size(rgba) == w * h * 4 do
    priv = :code.priv_dir(:picture_rail)
    file = Path.join(System.tmp_dir!(), "vision-#{System.unique_integer([:positive])}.rgba")
    args = [Path.join([priv, weights, "weights.bin"]), file, "#{w}", "#{h}" | args]

    try do
      File.write!(file, rgba)

      case System.cmd(Path.join(priv, program), args, stderr_to_stdout: true) do
        {lines, 0} -> String.split(lines, "\n", trim: true)
        {output, status} -> raise "#{program} failed (#{status}): #{String.trim(output)}"
      end
    after
      # the program has, unless it failed first
      File.rm(file)
    end
  end
end

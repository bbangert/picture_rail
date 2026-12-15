defmodule PictureRail.TestImages do
  @moduledoc """
  The smallest files `PictureRail.Uploads.Image` takes for a JPEG or a
  PNG: the headers that carry the size, and no picture.
  """

  @doc "A JPEG's start: an APP0 segment, then the frame header. `seed` makes files differ."
  @spec jpeg(pos_integer(), pos_integer(), binary()) :: binary()
  def jpeg(width, height, seed \\ "") do
    app0 = <<0xFF, 0xE0, 16::16, "JFIF", 0, 1, 1, 0, 0, 1, 0, 1, 0, 0>>
    sof0 = <<0xFF, 0xC0, 17::16, 8, height::16, width::16, 3, 1, 0x22, 0, 2, 0x11, 1, 3, 0x11, 1>>
    <<0xFF, 0xD8>> <> app0 <> sof0 <> <<0xFF, 0xD9>> <> seed
  end

  @doc "A PNG's signature and the start of its header chunk."
  @spec png(pos_integer(), pos_integer()) :: binary()
  def png(width, height),
    do:
      <<0x89, "PNG", 0x0D, 0x0A, 0x1A, 0x0A, 13::32, "IHDR", width::32, height::32, 8, 2, 0, 0,
        0>>
end

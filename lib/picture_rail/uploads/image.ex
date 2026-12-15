defmodule PictureRail.Uploads.Image do
  @moduledoc """
  What an uploaded file is, from its own bytes: a JPEG or a PNG, and its
  size in pixels. Nothing a browser says about the file (its name, its
  content type) is believed.
  """

  @type format :: :jpeg | :png
  @type info :: %{format: format(), width: pos_integer(), height: pos_integer()}

  @png <<0x89, "PNG", 0x0D, 0x0A, 0x1A, 0x0A>>

  @doc "The format and size of an image, or `:error` for anything else."
  @spec info(binary()) :: {:ok, info()} | :error
  def info(<<@png, _length::32, "IHDR", width::32, height::32, _rest::binary>>)
      when width > 0 and height > 0,
      do: {:ok, %{format: :png, width: width, height: height}}

  def info(<<0xFF, 0xD8, rest::binary>>), do: jpeg(rest)
  def info(_other), do: :error

  @doc "The file extension stored for a format."
  @spec extension(format()) :: String.t()
  def extension(:jpeg), do: "jpg"
  def extension(:png), do: "png"

  @doc "The content type a stored file is served with, from its extension."
  @spec content_type(String.t()) :: String.t()
  def content_type("png"), do: "image/png"
  def content_type(_jpg), do: "image/jpeg"

  # A JPEG is a run of segments, each `FF <marker> <length> <data>`; the
  # size is in the frame header (SOF0..SOF15, but for the three markers in
  # that range that are tables). Fill bytes (FF) may come before a marker.
  defp jpeg(<<0xFF, 0xFF, rest::binary>>), do: jpeg(<<0xFF, rest::binary>>)

  defp jpeg(<<0xFF, marker, _length::16, _precision, height::16, width::16, _rest::binary>>)
       when marker in 0xC0..0xCF and marker not in [0xC4, 0xC8, 0xCC] and width > 0 and
              height > 0,
       do: {:ok, %{format: :jpeg, width: width, height: height}}

  # markers without a length: restart markers and TEM
  defp jpeg(<<0xFF, marker, rest::binary>>) when marker in 0xD0..0xD7 or marker == 0x01,
    do: jpeg(rest)

  # start of scan or end of image before any frame header
  defp jpeg(<<0xFF, marker, _rest::binary>>) when marker in [0xDA, 0xD9], do: :error

  defp jpeg(<<0xFF, _marker, length::16, rest::binary>>) when length >= 2 do
    skip = length - 2

    case rest do
      <<_data::binary-size(^skip), next::binary>> -> jpeg(next)
      _short -> :error
    end
  end

  defp jpeg(_other), do: :error
end

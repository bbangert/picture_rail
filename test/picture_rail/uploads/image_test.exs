defmodule PictureRail.Uploads.ImageTest do
  use ExUnit.Case, async: true

  import PictureRail.TestImages

  alias PictureRail.Uploads.Image

  test "a JPEG's size comes from its frame header, past the segments before it" do
    assert Image.info(jpeg(1920, 1080)) == {:ok, %{format: :jpeg, width: 1920, height: 1080}}
  end

  test "a progressive JPEG (SOF2) and fill bytes before a marker" do
    <<0xFF, 0xD8, app0::binary-size(18), 0xFF, 0xC0, rest::binary>> = jpeg(800, 1280)
    progressive = <<0xFF, 0xD8, app0::binary, 0xFF, 0xFF, 0xFF, 0xC2, rest::binary>>
    assert Image.info(progressive) == {:ok, %{format: :jpeg, width: 800, height: 1280}}
  end

  test "a PNG's size comes from its header chunk" do
    assert Image.info(png(640, 480)) == {:ok, %{format: :png, width: 640, height: 480}}
  end

  test "anything else is refused" do
    <<cut::binary-size(24), _rest::binary>> = jpeg(10, 10)

    for bytes <- [
          "",
          "GIF89a" <> <<10::16, 10::16>>,
          "<html><script>alert(1)</script></html>",
          # a JPEG cut off inside a segment
          cut,
          # a JPEG with a scan and no frame header
          <<0xFF, 0xD8, 0xFF, 0xDA, 0, 2>>,
          # a table marker in the SOF range isn't a frame header
          <<0xFF, 0xD8, 0xFF, 0xC4, 0, 2>>,
          png(0, 10)
        ] do
      assert Image.info(bytes) == :error
    end
  end

  test "extensions and content types" do
    assert Image.extension(:jpeg) == "jpg"
    assert Image.extension(:png) == "png"
    assert Image.content_type("jpg") == "image/jpeg"
    assert Image.content_type("png") == "image/png"
  end
end

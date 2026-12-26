defmodule PictureRail.View.ConfigTest do
  use ExUnit.Case, async: true

  alias PictureRail.HA.Picture
  alias PictureRail.Immich.Cache
  alias PictureRail.PhotoLook
  alias PictureRail.View.Config

  test "FRAME156 gets DRM output, OpenGL and touch input" do
    config = Config.build(PictureRail.Hardware.Frame156)
    assert %Emerge.Config.DRM{card: "/dev/dri/card0", hotplug_interval_ms: nil} = config.output
    assert %Emerge.Config.Renderer{api: :opengl} = config.renderer
    assert config.input == [events: [:touch]]
  end

  test "the host gets a window" do
    assert %Emerge.Config.Window{size: {1920, 1080}} =
             Config.build(PictureRail.Hardware.Host).output
  end

  test "assets: screen-sized decodes, a small cache, every source's photos readable, the fonts" do
    assets = Config.build(PictureRail.Hardware.Host).assets
    assert assets.decode_at_size
    assert assets.cache.max_entries == 16

    assert assets.runtime_paths.allowlist == [
             PictureRail.Paths.photo_cache_dir(),
             PictureRail.Paths.uploads_dir(),
             PictureRail.Paths.photo_cache_dir("immich"),
             PictureRail.Paths.photo_cache_dir("icloud"),
             PictureRail.Paths.photo_cache_dir("lightroom"),
             PictureRail.Paths.photo_cache_dir("uploads"),
             Picture.dir(),
             PhotoLook.dir()
           ]

    # where each source's process keeps its photos
    for source <- PictureRail.PhotoSource.sources() do
      name = :"config_test_#{System.unique_integer([:positive])}"
      start_supervised!(source.child_spec(name: name, config: %{}, share: 0.5))
      state = :sys.get_state(name)
      assert state.dir in assets.runtime_paths.allowlist

      # and one that keeps them in memory, within the share it was given
      if PictureRail.PhotoSource.cached?(source),
        do: assert(state.opts.max_bytes == Cache.max_bytes(0.5))

      stop_supervised!(source.child_spec(name: name, config: %{}).id)
    end

    for font <- assets.fonts do
      assert File.exists?(Application.app_dir(:picture_rail, Path.join("priv", font.source)))
    end

    assert Enum.map(assets.fonts, &{&1.family, &1.weight}) == [
             {"Antonio", 400},
             {"Antonio", 700},
             {"Noto Sans", 400},
             {"Noto Sans", 700}
           ]
  end
end

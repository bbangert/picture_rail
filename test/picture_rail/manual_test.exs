defmodule PictureRail.ManualTest do
  @moduledoc """
  Keeps the owner's manual (`docs/`) in step with the frame.

  The manual names every setting by the label the frame shows, in bold or
  as a heading, on the page for that setting's section. So a setting that
  is added or renamed here fails until the manual follows. The manual is
  for owners, not developers: it has no code blocks and never names a
  setting by its key in the settings file.
  """
  use ExUnit.Case, async: true

  alias PictureRail.PhotoSource
  alias PictureRail.Settings.Sections

  @pages Path.expand("../../docs/src/content/docs", __DIR__)

  # The page that describes each section's settings.
  @page_of %{
    "home_assistant" => "settings/home-assistant.mdx",
    "screen" => "settings/screen.mdx",
    "slideshow" => "settings/slideshow.mdx",
    "cache" => "settings/slideshow.mdx",
    "panel" => "settings/panel.md",
    "immich" => "photos/immich.mdx",
    "icloud" => "photos/icloud.mdx",
    "lightroom" => "photos/lightroom.mdx",
    "uploads" => "photos/uploads.mdx"
  }

  # Sections whose page isn't written yet. The list goes when they are.
  @pending ~w(home_assistant screen panel immich icloud lightroom uploads)

  # Section names that aren't ordinary words, and so never belong in the
  # manual. `photo_source` is the settings file's older name for them.
  @section_keys ~w(home_assistant live_photo photo_sources photo_source)

  test "every section with settings to show has a page" do
    with_settings = for {section, fields} <- sections(), shown(fields) != [], do: section

    assert with_settings -- Map.keys(@page_of) == []
  end

  test "the manual names every setting the frame shows" do
    missing =
      for {section, fields} <- sections(),
          section not in @pending,
          field <- shown(fields),
          page = Map.fetch!(@page_of, section),
          not named?(read(page), label(field)),
          do: "#{label(field)} (#{section}) in #{page}"

    assert missing == []
  end

  test "a pending section's page isn't written yet" do
    written = for section <- @pending, File.exists?(path(@page_of[section])), do: section

    assert written == [], "take these out of @pending: #{inspect(written)}"
  end

  test "the manual has no code blocks" do
    assert pages() != []

    fenced = for page <- pages(), read(page) =~ ~r/^\s*(```|~~~)/m, do: page

    assert fenced == []
  end

  test "the manual names no setting by its key" do
    keys = keys()

    found =
      for page <- pages(), key <- keys, read(page) =~ whole(key), do: "#{key} in #{page}"

    assert found == []
  end

  # Each section's name in the settings file, and its fields.
  defp sections do
    built_in = for name <- Sections.names(), do: {name, Sections.fields(name)}
    sources = for module <- PhotoSource.sources(), do: {module.type(), PhotoSource.fields(module)}

    built_in ++ sources
  end

  defp shown(fields), do: Enum.filter(fields, & &1.ui?)

  # "Brightness (%)" is "Brightness" in a sentence.
  defp label(field), do: String.replace(field.label, ~r/\s*\([^)]*\)$/, "")

  defp named?(text, label) do
    String.contains?(text, "**#{label}**") or
      text =~ Regex.compile!("^\#{1,6} +#{Regex.escape(label)} *$", "m")
  end

  # Keys that can't be mistaken for ordinary words: those with an
  # underscore, and every key written after its section (`slideshow.zoom`).
  defp keys do
    sections = sections()
    names = for {section, _fields} <- sections, do: section

    plain = for {_section, fields} <- sections, %{key: key} <- fields, key =~ "_", do: key
    dotted = for {section, fields} <- sections, %{key: key} <- fields, do: "#{section}.#{key}"

    Enum.uniq(plain ++ dotted ++ Enum.filter(names ++ @section_keys, &(&1 =~ "_")))
  end

  defp whole(key), do: Regex.compile!("(?<![\\w.])#{Regex.escape(key)}(?!\\w)")

  defp pages do
    @pages
    |> Path.join("**/*.{md,mdx}")
    |> Path.wildcard()
    |> Enum.map(&Path.relative_to(&1, @pages))
  end

  defp path(page), do: Path.join(@pages, page)
  defp read(page), do: File.read!(path(page))
end

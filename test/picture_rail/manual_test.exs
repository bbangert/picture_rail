defmodule PictureRail.ManualTest do
  @moduledoc """
  Keeps the owner's manual (`docs/`) in step with the frame.

  The manual names every setting by the label the frame shows, in bold or
  as a heading, on the page for that setting's section (`@page_of`). So a setting that
  is added or renamed here fails until the manual follows. The manual is
  for owners, not developers: it has no code blocks and never names a
  setting by its key in the settings file.
  """
  use ExUnit.Case, async: true

  alias PictureRail.PhotoSource
  alias PictureRail.Settings.Sections

  @pages Path.expand("../../docs/src/content/docs", __DIR__)

  # The page that describes each section's settings, without its ending:
  # a page is a `.md` or an `.mdx` file.
  @page_of %{
    "home_assistant" => "settings/home-assistant",
    "screen" => "settings/screen",
    "slideshow" => "settings/slideshow",
    "cache" => "settings/slideshow",
    "panel" => "settings/panel",
    "immich" => "photos/immich",
    "icloud" => "photos/icloud",
    "lightroom" => "photos/lightroom",
    "uploads" => "photos/uploads"
  }

  # Sections whose page isn't written yet. The list goes when they are.
  @pending ~w(home_assistant screen panel immich icloud lightroom uploads)

  # Names from the settings file that no section's own name covers.
  # `photo_source` is the file's older name for `photo_sources`.
  @file_keys ~w(photo_sources photo_source)

  # Without the manual every check below would pass with nothing to check.
  setup do
    assert File.dir?(@pages), "the manual's pages aren't at #{@pages}"
    assert pages() != [], "no pages in #{@pages}"
    :ok
  end

  test "every section with settings to show has a page" do
    with_settings = for {section, fields} <- sections(), shown(fields) != [], do: section
    unmapped = with_settings -- Map.keys(@page_of)

    assert unmapped == [],
           "add these sections to @page_of, with the page that describes them: " <>
             inspect(unmapped)
  end

  test "the page map and the pending list name sections that exist" do
    names = for {section, _fields} <- sections(), do: section

    assert Map.keys(@page_of) -- names == []
    assert @pending -- Map.keys(@page_of) == []
  end

  test "every section's page is written, unless it's pending" do
    unwritten =
      for {section, page} <- @page_of, section not in @pending, file(page) == nil, do: page

    assert Enum.uniq(unwritten) == [], "no .md or .mdx file for these pages"
  end

  test "the manual names every setting the frame shows" do
    missing =
      for {section, fields} <- sections(),
          section not in @pending,
          path = file(@page_of[section]),
          text = File.read!(path),
          field <- shown(fields),
          not named?(text, label(field)),
          do: "#{label(field)} (#{section}) in #{Path.relative_to(path, @pages)}"

    assert missing == [],
           "name each of these on its page, in bold or as a heading: " <> inspect(missing)
  end

  test "a pending section's page isn't written yet" do
    written = for section <- @pending, file(@page_of[section]) != nil, do: section

    assert written == [], "take these out of @pending: #{inspect(written)}"
  end

  test "the manual has no code blocks" do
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

  # In bold (which may run over a line's end) or as a heading by itself.
  defp named?(text, label) do
    String.contains?(String.replace(text, ~r/\s+/, " "), "**#{label}**") or
      text =~ Regex.compile!("^\#{1,6} +#{Regex.escape(label)} *$", "m")
  end

  # Keys that can't be mistaken for ordinary words: those with an
  # underscore, and every key written after its section (`slideshow.zoom`).
  defp keys do
    sections = sections()
    names = for {section, _fields} <- sections, do: section

    plain = for {_section, fields} <- sections, %{key: key} <- fields, key =~ "_", do: key
    dotted = for {section, fields} <- sections, %{key: key} <- fields, do: "#{section}.#{key}"

    Enum.uniq(plain ++ dotted ++ Enum.filter(names, &(&1 =~ "_")) ++ @file_keys)
  end

  defp whole(key), do: Regex.compile!("(?<![\\w.])#{Regex.escape(key)}(?!\\w)")

  defp pages do
    @pages
    |> Path.join("**/*.{md,mdx}")
    |> Path.wildcard()
    |> Enum.map(&Path.relative_to(&1, @pages))
  end

  # A page's file, whichever ending it has, or `nil` when it isn't written.
  defp file(page) do
    Enum.find(["#{page}.md", "#{page}.mdx"] |> Enum.map(&Path.join(@pages, &1)), &File.exists?/1)
  end

  defp read(page), do: File.read!(Path.join(@pages, page))
end

defmodule PictureRail.WhatsNewTest do
  use ExUnit.Case, async: true

  alias PictureRail.WhatsNew

  test "the version in mix.exs has an entry" do
    versions = for %{version: version} <- WhatsNew.releases(), version != nil, do: version

    assert WhatsNew.running() in versions,
           "give the version to come in PictureRail.WhatsNew this version " <>
             "(#{WhatsNew.running()}) and the day it is released"
  end

  test "only the first entry may be the version to come; the rest are newest first" do
    released =
      case WhatsNew.releases() do
        [%{version: nil, date: nil} | rest] -> rest
        all -> all
      end

    for %{version: version, date: date} <- released do
      assert {:ok, _} = Version.parse(version)
      assert %Date{} = date
    end

    versions = Enum.map(released, &Version.parse!(&1.version))
    assert versions == versions |> Enum.sort({:desc, Version}) |> Enum.uniq()

    dates = Enum.map(released, & &1.date)
    assert dates == Enum.sort(dates, {:desc, Date})

    # nothing newer than what runs is listed as released
    assert Version.compare(hd(versions), Version.parse!(WhatsNew.running())) != :gt
  end

  test "every version says something, in sentences" do
    for %{items: items} <- WhatsNew.releases() do
      assert items != []

      for item <- items do
        assert item == String.trim(item)
        assert String.ends_with?(item, ".")
        refute item =~ "  "
      end
    end
  end

  test "a version's title" do
    assert WhatsNew.title(%{version: "0.1.4", date: ~D[2026-12-07], items: ["x."]}) ==
             "0.1.4 · 7 December 2026"

    assert WhatsNew.title(%{version: nil, date: nil, items: ["x."]}) == "Next version"
  end

  test "lines break between words" do
    assert WhatsNew.wrap("one two three", 7) == ["one two", "three"]
    assert WhatsNew.wrap("one two three", 100) == ["one two three"]
    assert WhatsNew.wrap("a longerword b", 4) == ["a", "longerword", "b"]
    assert WhatsNew.wrap("", 10) == []
  end
end

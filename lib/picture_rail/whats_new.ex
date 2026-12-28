defmodule PictureRail.WhatsNew do
  @moduledoc """
  What each version of Picture Rail brought, for the frame's owner: Setup's
  "What's new" page lists it (`PictureRail.View.SetupPage`).

  Only what an owner can see or use belongs here, in the words the frame
  and the manual use. A change goes in as it is merged, into the entry for
  the version to come: the first one, with `nil` for its `version` and
  `date`. Add that entry when the first one is a released version. A
  release gives it its version and the day it is published (see
  `release/README.md`), and a test fails until the version in `mix.exs`
  has an entry.
  """

  @typedoc "A version: `version` and `date` are `nil` until it is released."
  @type release :: %{
          version: String.t() | nil,
          date: Date.t() | nil,
          items: [String.t(), ...]
        }

  @releases [
    %{
      version: "0.1.5",
      date: ~D[2026-12-28],
      items: [
        "Switches are saved as you flip them. Turning a photo source, an album or " <>
          "another switch on or off no longer needs SAVE.",
        "Setup shows the version the frame runs, and this list of what each version brought.",
        "An owner's manual on the web."
      ]
    },
    %{
      version: "0.1.4",
      date: ~D[2026-12-27],
      items: [
        "Tap a photo in landscape: the left side goes back, up to three photos; the " <>
          "right side shows the next; the top holds the photo; the bottom opens the panel.",
        "A touch that lights a dark screen does nothing else.",
        "Lightroom shared albums as a photo source.",
        "Photo sources share the frame's memory by how many photos each has."
      ]
    },
    %{
      version: "0.1.3",
      date: ~D[2026-12-26],
      items: [
        "Several photo sources at once, each with its own switch.",
        "iCloud albums have names, and each has its own switch.",
        "The frame says so when every iCloud album is switched off."
      ]
    },
    %{
      version: "0.1.2",
      date: ~D[2026-12-22],
      items: ["Updates reach the 10-inch frame too."]
    },
    %{
      version: "0.1.1",
      date: ~D[2026-12-21],
      items: ["The first version."]
    }
  ]

  @doc "The versions, newest first. The one to come, if any, is first."
  @spec releases() :: [release(), ...]
  def releases, do: @releases

  @doc "The version of Picture Rail that is running, as `\"0.1.4\"`."
  @spec running() :: String.t()
  def running, do: to_string(Application.spec(:picture_rail, :vsn))

  @doc """
  A version's title on the page: its number and the day it was released,
  or "Next version" for the one to come.
  """
  @spec title(release()) :: String.t()
  def title(%{version: nil}), do: "Next version"

  def title(%{version: version, date: %Date{} = date}),
    do: "#{version} · #{Calendar.strftime(date, "%-d %B %Y")}"

  @doc """
  `text` as lines of at most `chars` characters, broken between words. A
  word longer than a line has a line to itself.
  """
  @spec wrap(String.t(), pos_integer()) :: [String.t()]
  def wrap(text, chars) when is_integer(chars) and chars > 0 do
    text
    |> String.split()
    |> Enum.reduce([], fn
      word, [] ->
        [word]

      word, [line | lines] ->
        if String.length(line) + 1 + String.length(word) <= chars,
          do: [line <> " " <> word | lines],
          else: [word, line | lines]
    end)
    |> Enum.reverse()
  end
end

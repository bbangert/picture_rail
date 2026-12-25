defmodule PictureRail.Settings do
  @moduledoc """
  The settings file (`PictureRail.Paths.settings_file/0`), parsed and
  validated.

  Everything but the credentials has a default. A missing `home_assistant`
  section, or a photo source missing from `photo_sources`, means it isn't
  configured (the slideshow or panel says so); a section that is there must
  be complete. Each section is validated against its
  `PictureRail.Setup.Field` declarations: `PictureRail.Settings.Sections`
  for the built-in ones, a photo source's own (`PictureRail.PhotoSource`)
  for its part of `photo_sources`, which has the sources by type. Each has
  `"enabled"`: the slideshow shows the photos of those turned on.

  Files written when the frame had one source at a time have a
  `photo_source` section with a `"type"`, and older ones an `immich`
  section. Either is read as that source, turned on (and moved into
  `photo_sources` when the settings are next saved, see
  `PictureRail.Settings.Watcher.update/2`).

  The credentials are kept in `PictureRail.Settings.PhotoSource` and
  `PictureRail.Settings.HomeAssistant`, whose `inspect/1` leaves them out, so
  they don't end up in logs or crash reports.
  """

  require Logger

  alias PictureRail.PhotoSource, as: Sources
  alias PictureRail.Settings.{Sections, Watcher}
  alias PictureRail.Setup.Field

  defmodule Immich do
    @moduledoc """
    Immich server, API key and the albums to show, as the Immich client and
    cache use them (built from the photo source's settings by
    `PictureRail.Immich.Source.immich/1`).
    """
    @derive {Inspect, except: [:api_key]}
    @enforce_keys [:url, :api_key]
    defstruct [:url, :api_key, album_ids: [], album_names: []]

    @type t :: %__MODULE__{
            url: String.t(),
            api_key: String.t(),
            album_ids: [String.t()],
            album_names: [String.t()]
          }
  end

  defmodule HomeAssistant do
    @moduledoc "Home Assistant URL and long-lived access token."
    @derive {Inspect, except: [:token]}
    @enforce_keys [:url, :token]
    defstruct [:url, :token, ssl_verify: true]

    @type t :: %__MODULE__{url: String.t(), token: String.t(), ssl_verify: boolean()}
  end

  defmodule PhotoSource do
    @moduledoc """
    A photo source that is set up: its module (a `PictureRail.PhotoSource`)
    and its validated settings (string keys, `"enabled"` among them).
    `inspect/1` leaves out the fields the module declares secret or private.
    """
    @enforce_keys [:module, :config]
    defstruct [:module, :config]

    @type t :: %__MODULE__{module: module(), config: map()}

    defimpl Inspect do
      import Inspect.Algebra

      def inspect(%{module: module, config: config}, opts) do
        shown = Map.drop(config, Field.unlogged_keys(module.fields()))

        concat([
          "#PictureRail.Settings.PhotoSource<",
          to_doc(module.type(), opts),
          " ",
          to_doc(shown, opts),
          ">"
        ])
      end
    end
  end

  defstruct photo_sources: %{},
            home_assistant: nil,
            screen: Sections.defaults("screen"),
            slideshow: Sections.defaults("slideshow"),
            cache: Sections.defaults("cache"),
            panel: Sections.defaults("panel"),
            live_photo: Sections.defaults("live_photo")

  @type t :: %__MODULE__{
          photo_sources: %{String.t() => PhotoSource.t()},
          home_assistant: HomeAssistant.t() | nil,
          screen: %{
            brightness: pos_integer(),
            auto_brightness: boolean(),
            schedule: boolean(),
            on_at: String.t(),
            off_at: String.t(),
            time_zone: String.t() | nil
          },
          slideshow: %{
            interval_ms: pos_integer(),
            fade_ms: non_neg_integer(),
            fitting_only: boolean(),
            zoom: boolean(),
            blur: boolean(),
            smart_crop: boolean()
          },
          cache: %{window: pos_integer(), include_live_photos: boolean()},
          panel: %{timeout_ms: pos_integer(), long_press_ms: pos_integer()},
          live_photo: %{pause_ms: non_neg_integer()}
        }

  @timing_sections %{
    "screen" => :screen,
    "slideshow" => :slideshow,
    "cache" => :cache,
    "panel" => :panel,
    "live_photo" => :live_photo
  }

  @doc "The defaults: nothing configured, default timings."
  @spec defaults() :: t()
  def defaults, do: %__MODULE__{}

  @doc """
  Read and validate a settings file. A missing file gives the defaults
  (`{:error, :enoent}` is never returned).
  """
  @spec load(Path.t()) :: {:ok, t()} | {:error, [String.t()]}
  def load(path) do
    case File.read(path) do
      {:ok, json} -> decode(json)
      {:error, :enoent} -> {:ok, defaults()}
      {:error, reason} -> {:error, ["can't read #{path}: #{:file.format_error(reason)}"]}
    end
  end

  @doc "Validate the JSON text of a settings file."
  @spec decode(String.t()) :: {:ok, t()} | {:error, [String.t()]}
  def decode(json) do
    case Jason.decode(json) do
      {:ok, %{} = map} -> parse(map)
      {:ok, _other} -> {:error, ["the settings file must contain a JSON object"]}
      {:error, error} -> {:error, ["not valid JSON: #{Exception.message(error)}"]}
    end
  end

  @doc "Validate a decoded settings map (string keys)."
  @spec parse(map()) :: {:ok, t()} | {:error, [String.t()]}
  def parse(map) when is_map(map) do
    for key <- Map.keys(map) -- ["photo_sources", "photo_source", "immich" | Sections.names()] do
      Logger.warning("Settings: ignoring unknown section #{inspect(key)}")
    end

    timings =
      for name <- Sections.names(), Map.has_key?(@timing_sections, name) do
        {@timing_sections[name], timings(map, name)}
      end

    {fields, errors} =
      [photo_sources: photo_sources(map), home_assistant: home_assistant(map)]
      |> Kernel.++(timings)
      |> Enum.reduce({[], []}, fn
        {key, {:ok, value}}, {fields, errors} -> {[{key, value} | fields], errors}
        {_key, {:error, more}}, {fields, errors} -> {fields, errors ++ more}
      end)

    case errors ++ cross_checks(Map.new(fields)) do
      [] -> {:ok, struct!(__MODULE__, fields)}
      errors -> {:error, errors}
    end
  end

  defp cross_checks(fields), do: fade_check(fields) ++ schedule_check(fields)

  defp fade_check(%{slideshow: %{interval_ms: interval, fade_ms: fade}}) when fade >= interval,
    do: ["slideshow.fade_ms must be shorter than slideshow.interval_ms"]

  defp fade_check(_fields), do: []

  # Display hours need a time zone, and some hours on.
  defp schedule_check(%{screen: %{schedule: true} = screen}) do
    zone = if screen.time_zone == nil, do: ["screen.time_zone is needed for the display hours"]

    same =
      if screen.on_at == screen.off_at,
        do: ["screen.off_at must be another time than screen.on_at"]

    List.wrap(zone) ++ List.wrap(same)
  end

  defp schedule_check(_fields), do: []

  @doc """
  The `photo_sources` section of a decoded settings file, by type: its
  own, or what an older file's `photo_source` or `immich` section stands
  for. `{:error, messages}` when it can't be told what that is.
  """
  @spec source_sections(map()) :: {:ok, %{String.t() => term()}} | {:error, [String.t()]}
  def source_sections(map) do
    case {Map.get(map, "photo_sources"), Map.get(map, "photo_source"), Map.get(map, "immich")} do
      {nil, nil, nil} ->
        {:ok, %{}}

      {nil, nil, legacy} ->
        {:ok, %{"immich" => legacy}}

      {nil, %{"type" => type} = section, _legacy} when is_binary(type) ->
        {:ok, %{type => Map.delete(section, "type")}}

      {nil, %{}, _legacy} ->
        {:error, ["photo_source.type is required"]}

      {nil, _section, _legacy} ->
        {:error, ["photo_source must be an object"]}

      {%{} = sections, _section, _legacy} ->
        {:ok, sections}

      {_sections, _section, _legacy} ->
        {:error, ["photo_sources must be an object"]}
    end
  end

  defp photo_sources(map) do
    older = for key <- ["photo_source", "immich"], map[key] != nil, do: key

    if map["photo_sources"] != nil and older != [],
      do: Logger.warning("Settings: photo_sources is set; ignoring #{Enum.join(older, ", ")}")

    with {:ok, sections} <- source_sections(map) do
      parsed = for {type, section} <- sections, do: {type, typed_source(type, section)}
      errors = for {_type, {:error, errors}} <- parsed, error <- errors, do: error
      sources = for {type, {:ok, source}} <- parsed, into: %{}, do: {type, source}
      if errors == [], do: {:ok, sources}, else: {:error, errors}
    end
  end

  # A source this version doesn't know (one of a newer version's) is left
  # alone, as an unknown section is.
  defp typed_source(type, section) do
    name = "photo_sources.#{type}"

    case Sources.module_for(type) do
      {:ok, _module} when not is_map(section) ->
        {:error, ["#{name} must be an object"]}

      {:ok, module} ->
        with {:ok, values} <- Field.validate(Sources.fields(module), name, section),
             {:ok, config} <- module.validate(values) do
          {:ok, %PhotoSource{module: module, config: config}}
        end

      :error ->
        Logger.warning("Settings: ignoring unknown photo source #{inspect(type)}")
        :unknown
    end
  end

  # A credential section: absent (or null) means not configured.
  defp home_assistant(map) do
    case Map.get(map, "home_assistant") do
      nil -> {:ok, nil}
      %{} = section -> home_assistant_section(section)
      _other -> {:error, ["home_assistant must be an object"]}
    end
  end

  defp home_assistant_section(section) do
    with {:ok, values} <-
           Field.validate(Sections.fields("home_assistant"), "home_assistant", section) do
      {:ok,
       %HomeAssistant{
         url: values["url"],
         token: values["token"],
         ssl_verify: values["ssl_verify"]
       }}
    end
  end

  # A section of timings and flags, each with a default.
  defp timings(map, name) do
    case Map.get(map, name, %{}) do
      %{} = section ->
        with {:ok, values} <- Field.validate(Sections.fields(name), name, section),
             do: {:ok, timing_values(name, values)}

      _other ->
        {:error, ["#{name} must be an object"]}
    end
  end

  # Over the defaults: a field without one is left out when it's unset.
  defp timing_values(name, values) do
    set = Map.new(values, fn {key, value} -> {Sections.atom_key(key), value} end)
    Map.merge(Sections.defaults(name), set)
  end

  @doc """
  The values of one section (`{"photo_source", type}`, `"home_assistant"`
  or a timing section) with string keys, as the settings file has them,
  credentials included; `nil` for a section that isn't configured.
  """
  @spec values(t(), String.t() | {String.t(), String.t()}) :: map() | nil
  def values(%__MODULE__{photo_sources: sources}, {"photo_source", type}) do
    case sources[type] do
      %PhotoSource{config: config} -> config
      nil -> nil
    end
  end

  def values(%__MODULE__{home_assistant: nil}, "home_assistant"), do: nil

  def values(%__MODULE__{home_assistant: %HomeAssistant{} = ha}, "home_assistant"),
    do: %{"url" => ha.url, "token" => ha.token, "ssl_verify" => ha.ssl_verify}

  def values(%__MODULE__{} = settings, name) when is_map_key(@timing_sections, name) do
    settings
    |> Map.fetch!(@timing_sections[name])
    |> Map.new(fn {key, value} -> {Atom.to_string(key), value} end)
  end

  @doc """
  The fields of a section: a photo source's for `{"photo_source", type}`.
  None for a type, or a section, the frame doesn't know.
  """
  @spec fields(String.t() | {String.t(), String.t()}) :: [Field.t()]
  def fields({"photo_source", type}) do
    case Sources.module_for(type) do
      {:ok, module} -> Sources.fields(module)
      :error -> []
    end
  end

  def fields(name), do: if(name in Sections.names(), do: Sections.fields(name), else: [])

  @doc """
  The photo source of `module`, when it is set up and turned on; `nil`
  otherwise.
  """
  @spec enabled(t(), module()) :: PhotoSource.t() | nil
  def enabled(%__MODULE__{photo_sources: sources}, module) do
    case sources[module.type()] do
      %PhotoSource{config: %{"enabled" => true}} = source -> source
      _other -> nil
    end
  end

  @doc "The photo sources that are set up and turned on, in the order of the known ones."
  @spec enabled(t()) :: [PhotoSource.t()]
  def enabled(%__MODULE__{photo_sources: sources}) do
    for {type, %PhotoSource{config: %{"enabled" => true}} = source} <-
          Enum.sort_by(sources, fn {type, _source} -> Sources.place(type) end),
        is_binary(type),
        do: source
  end

  @doc """
  Every credential (the secret fields of the photo sources and Home
  Assistant), so a change to any of them can be noticed.
  """
  @spec credentials(t()) :: %{(String.t() | {String.t(), String.t()}) => map()}
  def credentials(%__MODULE__{} = settings) do
    for name <- source_names(settings) ++ ["home_assistant"], into: %{} do
      values = values(settings, name) || %{}
      {name, Map.take(values, Field.secret_keys(fields(name)))}
    end
  end

  defp source_names(%__MODULE__{photo_sources: sources}),
    do: for(type <- Enum.sort(Map.keys(sources)), do: {"photo_source", type})

  @doc """
  A copy with the credentials replaced by whether they are set
  (`"api_key_set?" => true`), for state that the UI holds. `photo_sources`
  (by type) and `home_assistant` have string keys, as their fields do; the
  timing sections are as in `t:t/0`.
  """
  @spec public(t()) :: map()
  def public(%__MODULE__{} = settings) do
    sources =
      for {"photo_source", type} = name <- source_names(settings), into: %{} do
        {type, public_section(settings, name)}
      end

    settings
    |> Map.from_struct()
    |> Map.put(:photo_sources, sources)
    |> Map.put(:home_assistant, public_section(settings, "home_assistant"))
  end

  defp public_section(settings, name) do
    case values(settings, name) do
      nil -> nil
      values -> Field.public(fields(name), values)
    end
  end

  @doc "The current settings (from `PictureRail.Settings.Watcher`)."
  @spec current() :: t()
  defdelegate current(), to: Watcher

  @doc """
  Re-read the settings file now (also happens within ten seconds of a
  change). Returns `:ok` or the validation errors; on errors the previous
  settings stay in use.
  """
  @spec reload() :: :ok | {:error, [String.t()]}
  defdelegate reload(), to: Watcher

  @doc """
  Change one section of the settings file (`nil` removes it) and load the
  result. `"photo_source"` with a `"type"` changes that photo source. See
  `PictureRail.Settings.Watcher.update/2`.
  """
  @spec update(String.t(), map() | nil) :: :ok | {:error, [String.t()]}
  def update(section, values), do: Watcher.update(%{section => values})
end

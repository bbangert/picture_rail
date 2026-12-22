defmodule PictureRail.MixProject do
  use Mix.Project

  @app :picture_rail
  @version "0.1.2"
  # Devices this app has a Nerves system and a PictureRail.Hardware module
  # for. To support another touch display, add its system below and its
  # hardware module in lib/picture_rail/hardware/ (see README).
  @all_targets [:frame156, :pf1007l]

  def project do
    [
      app: @app,
      version: @version,
      elixir: "~> 1.20",
      archives: [nerves_bootstrap: "~> 1.17"],
      listeners: listeners(Mix.target(), Mix.env()),
      start_permanent: Mix.env() == :prod,
      # the Makefile, for c_src/
      compilers: [:elixir_make | Mix.compilers()],
      make_clean: ["clean"],
      elixirc_paths: elixirc_paths(Mix.env()),
      # One deps directory per target: Emerge downloads its NIF into its
      # priv/, which the host and the device would otherwise share.
      deps_path: "deps/#{Mix.target()}",
      deps: deps(),
      dialyzer: dialyzer(),
      argus: argus(),
      releases: [{@app, release()}]
    ]
  end

  defp elixirc_paths(:test), do: ["lib", "test/support"]
  defp elixirc_paths(_env), do: ["lib"]

  # Run "mix help compile.app" to learn about applications.
  def application do
    [
      extra_applications: [:logger, :runtime_tools, :ssh],
      mod: {PictureRail.Application, []}
    ]
  end

  def cli do
    [preferred_targets: [run: :host, test: :host]]
  end

  # Run "mix help deps" to learn about dependencies.
  defp developer_targets do
    case System.get_env("RAIL_PROFILE", "developer") do
      "developer" -> @all_targets
      profile when profile in ["private", "release"] -> []
      _ -> Mix.raise("Unknown RAIL_PROFILE")
    end
  end

  defp deps do
    [
      # Dependencies for all targets
      {:nerves, "~> 1.13", runtime: false},
      {:shoehorn, "~> 0.9.1"},
      {:logger_backends, "~> 1.0"},
      {:ring_logger, "~> 0.11.0"},
      {:toolshed, "~> 0.5.0"},

      # Allow Nerves.Runtime on host to support development, testing and CI.
      # See config/host.exs for usage.
      {:nerves_runtime, "~> 0.13.12"},
      {:nerves_github_updater, "0.3.2"},

      # UI, state, Home Assistant and Immich
      {:emerge, "~> 0.5.0"},
      {:solve, "~> 0.3.1"},
      {:hassock, "~> 0.4.1"},
      {:req, "~> 0.7.5"},
      {:jason, "~> 1.4"},
      # Time zones, for the display hours. Its data is compiled in: it
      # downloads and writes nothing unless its updater is started.
      {:tz, "~> 0.28.4"},
      {:elixir_make, "~> 0.10", runtime: false},
      {:credo, "~> 1.7", only: [:dev, :test], runtime: false},
      {:dialyxir, "~> 1.4", only: [:dev, :test], runtime: false},
      {:sobelow, "~> 0.14", only: [:dev, :test], runtime: false},
      {:argus_beam, "~> 0.20", only: [:dev, :test], runtime: false},

      # The settings web page (paired from the frame's Setup page)
      {:plug, "~> 1.18"},
      # Held below the newest release until it is two weeks old; 1.14.1
      # clears every advisory `mix hex.audit` reports against 1.12.x.
      {:bandit, "~> 1.14.1"},
      {:thousand_island, "~> 1.6.0"},
      {:eqrcode, "~> 0.2.1"},

      # Dependencies for all targets except :host
      {:nerves_pack, "~> 0.7.2", targets: developer_targets()},
      # The SSH server every build has (PictureRail.SSHAccess). nerves_pack
      # brings it to developer builds anyway.
      {:nerves_ssh, "~> 1.3", targets: @all_targets},
      {:nerves_time, "~> 0.4", targets: @all_targets},
      {:vintage_net, "~> 0.13", targets: @all_targets},
      {:vintage_net_direct, "~> 0.10", targets: @all_targets},
      {:vintage_net_ethernet, "~> 0.11", targets: @all_targets},
      {:vintage_net_wifi, "~> 0.12", targets: @all_targets},
      {:mdns_lite, "~> 0.9", targets: @all_targets},

      # FRAME156 accelerometer (also builds on the host, so the hardware
      # modules compile and test there)
      {:circuits_i2c, "~> 2.1"},

      # Dependencies for specific targets
      frame156_system(),
      pf1007l_system()
    ]
  end

  # Until the system publishes release artifacts, build against a local
  # checkout of it (its compiled artifact is reused). Point
  # FRAME156_SYSTEM_PATH somewhere else if your checkout lives elsewhere.
  defp frame156_system do
    path = System.get_env("FRAME156_SYSTEM_PATH", "../nerves_system_rk3326_frame156")

    {:nerves_system_rk3326_frame156,
     path: path, runtime: false, targets: :frame156, nerves: [compile: true]}
  end

  # The same, for the PF1007L: the system is a directory of the frame's
  # repository (bbangert/nerves_pf1007l_pictureframe).
  defp pf1007l_system do
    path =
      System.get_env(
        "PF1007L_SYSTEM_PATH",
        "../nerves_pf1007l_pictureframe/nerves_system_pf1007l"
      )

    {:nerves_system_pf1007l,
     path: path, runtime: false, targets: :pf1007l, nerves: [compile: true]}
  end

  defp argus do
    [
      ignore: [
        findings: [
          # PictureRail.App's GenServer callbacks come from `use Solve`, and
          # Solve.Runtime.init/2 traps exits, so terminate/2 does run on a
          # supervisor shutdown; argus can't see into the library's init.
          {:shutdown, {PictureRail.App, :terminate, 2}},
          # rest_for_one leaves the source running when the manager restarts
          # alone; Manager.init/1 finds it through the registry and adopts it.
          {:coupling, {PictureRail.PhotoSource.Manager, :start, 3}},
          # The manager monitors the Solve app (to resubscribe), not the
          # sources it terminates, so no :DOWN reaches it for those.
          {:shutdown, {PictureRail.PhotoSource.Manager, :stop, 1}}
        ]
      ]
    ]
  end

  defp dialyzer do
    [
      plt_add_apps: [:mix, :ex_unit],
      # Outside priv/: a release (the firmware) packs the app's priv/.
      plt_local_path: ".plts/project.plt",
      plt_core_path: ".plts/core.plt",
      flags: [:error_handling, :unknown, :extra_return, :missing_return]
    ]
  end

  def release do
    [
      overwrite: true,
      # Erlang distribution is not started automatically.
      # See https://nerves-pack.hexdocs.pm/readme.html#erlang-distribution
      cookie: "#{@app}_cookie",
      include_erts: &Nerves.Release.erts/0,
      steps: [&Nerves.Release.init/1, :assemble],
      strip_beams: Mix.env() == :prod or [keep: ["Docs"]]
    ]
  end

  # Uncomment the following line if using Phoenix > 1.8.
  # defp listeners(:host, :dev), do: [Phoenix.CodeReloader]
  defp listeners(_, _), do: []
end

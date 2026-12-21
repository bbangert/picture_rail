import Config

# Use shoehorn to start the main application. See the shoehorn
# library documentation for more control in ordering how OTP
# applications are started and handling failures.

profile = System.get_env("RAIL_PROFILE", "developer")
developer? = profile == "developer"

config :shoehorn,
  init: if(developer?, do: [:nerves_runtime, :nerves_pack], else: [:nerves_runtime])

unless developer? do
  system =
    System.fetch_env!(
      if Mix.target() == :frame156, do: "FRAME156_SYSTEM_PATH", else: "PF1007L_SYSTEM_PATH"
    )

  unless File.read!(Path.join(system, "rail-profile")) == profile do
    Mix.raise("Prepare a separate system using scripts/ota-build first")
  end

  config :nerves_runtime, init_module: nil
  config :picture_rail, require_storage: true, ota: true

  config :nerves, :firmware,
    rootfs_overlay: List.wrap(System.get_env("RAIL_VERIFIED_OVERLAY")),
    fwup_conf: Path.join(system, "fwup.conf")
end

# New firmware is validated by PictureRail.FirmwareGuard once the viewport
# has run steadily, not by nerves_runtime's startup guard (which validates
# as soon as the applications have started, before anything is drawn).
# Firmware that isn't validated falls back to the previous version on the
# next boot, and the guard reboots if the viewport never settles.
config :nerves_runtime, startup_guard_enabled: false
config :picture_rail, firmware_guard: true

# Emerge's native library with DRM output and OpenGL. It has to be named:
# for a Nerves system Emerge doesn't know, the default is a library that
# can't draw to a screen. After changing it:
# `mix deps.compile emerge --force`.
config :emerge, compiled_backends: [drm: [:opengl]]

# Wi-Fi setup on the frame drives VintageNet; the settings web page is on
# port 80.
config :picture_rail, network_backend: PictureRail.Network.VintageNet, web_port: 80

# Erlinit can be configured without a rootfs_overlay. See
# https://github.com/nerves-project/erlinit/ for more information on
# configuring erlinit.

# Advance the system clock on devices without a real-time clock.
config :nerves, :erlinit, update_clock: true

# NervesTime keeps the time in a file it touches every few minutes. In /tmp,
# as the frames' storage wears out: after a reboot the clock starts at the
# firmware's date, until NTP has set it.
config :nerves_time, time_file: "/tmp/.nerves_time"

# Default to not starting so that the console logger isn't started. See
# runtime.exs for logger configuration.
config :logger, :default_handler, false

if developer? do
  # Configure the device for SSH IEx prompt access and firmware updates
  #
  # * See https://nerves-ssh.hexdocs.pm/readme.html for general SSH configuration
  # * See https://ssh-subsystem-fwup.hexdocs.pm/readme.html for firmware updates

  # Authorized keys: your own (~/.ssh/id_*.pub) plus any *.pub in this
  # project's .ssh/ directory (git-ignored), e.g. a key made just for the
  # device with `ssh-keygen -t ed25519 -N '' -f .ssh/picture_rail_ed25519`.
  keys =
    Path.wildcard(Path.join(System.user_home!(), ".ssh/id_{rsa,ecdsa,ed25519}.pub")) ++
      Path.wildcard(Path.expand("../.ssh/*.pub", __DIR__))

  if keys == [],
    do:
      Mix.raise("""
      No SSH public keys found in ~/.ssh or this project's .ssh/. An ssh
      authorized key is needed to log into the device and update its firmware.
      """)

  config :nerves_ssh,
    authorized_keys: Enum.map(keys, &File.read!/1)
end

# Configure the network using vintage_net
#
# Update regulatory_domain to your 2-letter country code E.g., "US"
#
# See https://github.com/nerves-networking/vintage_net for more information
config :vintage_net,
  regulatory_domain: "00",
  config: [
    {"usb0", %{type: VintageNetDirect}},
    {"eth0",
     %{
       type: VintageNetEthernet,
       ipv4: %{method: :dhcp}
     }},
    {"wlan0", %{type: VintageNetWiFi}}
  ]

config :mdns_lite,
  # The `hosts` key specifies what hostnames mdns_lite advertises.  `:hostname`
  # advertises the device's hostname.local. For the official Nerves systems, this
  # is "nerves-<4 digit serial#>.local".  The `"nerves"` host causes mdns_lite
  # to advertise "nerves.local" for convenience. If more than one Nerves device
  # is on the network, it is recommended to delete "nerves" from the list
  # because otherwise any of the devices may respond to nerves.local leading to
  # unpredictable behavior.

  hosts: [:hostname, "nerves"],
  ttl: 120,

  # Advertise the following services over mDNS.
  services:
    if(developer?,
      do: [
        %{
          protocol: "ssh",
          transport: "tcp",
          port: 22
        },
        %{
          protocol: "sftp-ssh",
          transport: "tcp",
          port: 22
        },
        %{
          protocol: "http",
          transport: "tcp",
          port: 80
        },
        %{
          protocol: "epmd",
          transport: "tcp",
          port: 4369
        }
      ],
      else: [%{protocol: "http", transport: "tcp", port: 80}]
    )

# Import target specific config (the hardware module and anything else
# that differs per device). This must remain at the bottom of this file so
# it overrides the configuration defined above.
import_config "#{Mix.target()}.exs"

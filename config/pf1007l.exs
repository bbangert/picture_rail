import Config

# AEEZO PF1007L (Allwinner A33, 800x1280 touch panel), built with
# nerves_system_pf1007l.
config :picture_rail,
  hardware: PictureRail.Hardware.PF1007L,
  data_dir: "/root"

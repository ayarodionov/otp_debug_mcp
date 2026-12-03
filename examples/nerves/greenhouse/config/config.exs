import Config

# As on a Nerves device: no console log; RingLogger is added in runtime.exs.
config :logger, :default_handler, false
config :logger, level: :info

# nerves_runtime reads firmware metadata from U-Boot's environment on a
# board; off a board, the project generator gives it this (config/host.exs).
config :nerves_runtime,
  kv_backend:
    {Nerves.Runtime.KVBackend.InMemory,
     contents: %{
       "nerves_fw_active" => "a",
       "a.nerves_fw_architecture" => "arm",
       "a.nerves_fw_description" => "greenhouse demo",
       "a.nerves_fw_platform" => "rpi0",
       "a.nerves_fw_product" => "greenhouse",
       "a.nerves_fw_version" => "0.1.0"
     }}

config :nerves_ssh,
  system_dir: "/data/nerves_ssh",
  # ssh -L to the Erlang distribution port, and nothing else
  # (docs/nerves.md, "Through SSH").
  daemon_option_overrides: [tcpip_tunnel_in: {Greenhouse.Tunnel, :allow?, 2}]

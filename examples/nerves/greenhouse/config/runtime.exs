import Config

# The project generator's runtime.exs: log to RingLogger.
Application.ensure_all_started(:logger_backends)
LoggerBackends.add(RingLogger)

# run.sh mounts the key it made, as authorized_keys.
config :nerves_ssh, authorized_keys: [File.read!("/keys/authorized_keys")]

# The greenhouse controller, built and run on a 32-bit ARM VM (as on a
# Raspberry Pi Zero). On Apple Silicon and x86 Docker runs it under
# emulation: the first build takes several minutes, later ones are cached.
# Built with --platform linux/arm/v7 (run.sh passes it).
FROM elixir:1.19-slim

# A C compiler and libmnl for nerves_runtime's dependencies (a Nerves
# system has libmnl too); certificates for Hex.
RUN apt-get update && apt-get install -y --no-install-recommends build-essential libmnl-dev ca-certificates \
 && rm -rf /var/lib/apt/lists/*

WORKDIR /src
ENV MIX_ENV=prod
COPY greenhouse/mix.exs greenhouse/mix.lock ./
RUN mix local.hex --force && mix local.rebar --force && mix deps.get --only prod && mix deps.compile
COPY greenhouse/config ./config
COPY greenhouse/lib ./lib
RUN mix release --path /app

# The release doesn't start distribution: the application does, as on a device.
ENV RELEASE_DISTRIBUTION=none
CMD ["/app/bin/greenhouse", "start"]

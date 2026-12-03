defmodule Greenhouse.Tunnel do
  @moduledoc false

  @doc "Called by the SSH daemon for each ssh -L channel: only the distribution port."
  def allow?(host, port), do: {host, port} == {~c"127.0.0.1", 9100}
end

# Elixir demo targets

Elixir nodes, each with a bug for otp_debug_mcp to find, plus a Mix
release for trying release-specific things. They need Elixir.

Start a demo by its command in the table below, e.g. `shop`, and stop
them all with `stop`:

```sh
examples/elixir/run.sh shop
examples/elixir/run.sh stop
```

`run.sh` starts each node in the background with `elixir --sname` on this
host, using the cookie in `~/.erlang.cookie`, which is also the tool's
default. The billing demo is compiled to `.beam` files in `ebin/` first,
because `module_code` reads a module's `.beam` and the other demos are
compiled in memory, from scripts. The Phoenix demo is a Mix project:
the first `run.sh phoenix` fetches its dependencies from Hex, then it's
built in dev, which keeps debug info. Node names end in `_ex` or start with `ex_`, so they can run
alongside the demos in the other languages.

| Command | Node | The bug | What finds it |
|---|---|---|---|
| `shop` | `shop_ex` | `Shop.PriceCache`, a GenServer that takes 5 ms per update, gets casts far faster than that: its mailbox never drains | `diagnose` (`message_queues`), `process_info`, `trace_calls` |
| `spike` | `spike_ex` | `Orders.Ledger`, a GenServer at about 2 ms per entry, is sent 40,000 entries at once 20 s after the start: its mailbox climbs to about 35,000 and drains over the next minute and a half, then all looks well. Only a recording of those minutes shows it | `record` before it, `history` after |
| `catalog` | `catalog_ex` | None: a price catalog under steady, modest load. It checks that an agent asked about a healthy node says nothing is wrong, instead of inventing a cause | `diagnose` |
| `payments` | `payments_ex` | An application whose `Payments.Gateway` parses a malformed URL a second after each start and raises, just under `Payments.Supervisor`'s restart limit: payments fail now and then | `diagnose` (`supervisor_restarts`, with the exit reason, file and line) |
| `cluster` | `ex_a`, `ex_b`, `ex_c` | Three connected nodes, only `ex_b` running the shop bug | `cluster`, pointed at a healthy node |
| `billing` | `billing_ex` | Routes defined with a macro DSL, `Billing.Router`. Its `timed` macro runs the block it wraps twice, so every charge is recorded twice in the ledger. No route's source shows the bug: it exists only after macro expansion | `module_code` (which functions the macro generated, and their code after expansion), `trace_calls` on `Billing.Ledger.record/2` |
| `phoenix` | `phoenix_ex` | A Phoenix 1.8 JSON API (in `phoenix_shop/`, served by Bandit on port 4040) whose product search always returns 404. `resources "/products", ..., only: [:index, :show]` generates `GET /products/:id`, which matches `/products/search` before the `get "/products/search"` route after it, so search requests reach `show` with `id: "search"`. The source never mentions `:id`, and it compiles without a warning | `module_code` on the router (its `__match_route__/3` clauses, in matching order), `trace_calls` on the controller |
| `cowboy` | `cowboy_ex` | An Erlang API on Cowboy (in `cowboy_shop/`, port 8090) with Ranch's limits at 4 acceptors × 10 connections, and its own clients: 60 accountants asking for sales reports, which one gen_server renders one at a time, 300 ms each, and 10 shoppers browsing products, every request on a new connection. The report requests hold every connection, the acceptors wait for room, and a request for the trivial `/products` waits seconds to be accepted | `cowboy` (acceptors waiting, the requests in flight in `report_handler`), `process_info` on `report_server` |
| `yaws` | `yaws_ex` | An Erlang API on Yaws, embedded (in `yaws_shop/`, port 8095; Yaws is fetched from GitHub and builds a PAM driver, `libpam0g-dev` on Debian and Ubuntu), with its own clients: 10 shoppers looking at their carts through a mobile app that keeps no cookies. The cart appmod starts a new cookie session on every request instead of looking for the shopper's, so the sessions, each holding a cart and recommendations, pile up for an hour and a half: memory grows about 12 MB a minute | `yaws` (sessions used once, growing), `module_code` on `shop_api` |
| `shackle` | `shackle_ex` | An Erlang shop (in `shackle_shop/`) pricing its products through a shackle pool, `prices`, of 4 connections with a backlog of 16, to a pricing backend in the same node (port 8097) that answers each connection's requests in order: a price in 1 ms, an export in 800. 20 shoppers look up prices with a 100 ms timeout; a report job runs an export every second through the same pool. Lookups behind an export time out, and once that connection's backlog is full, calls are refused | `shackle` (one connection full while the others idle, timeouts, refusals, the callers), `module_code` on the backend |
| `live` | `live_ex` | A Phoenix LiveView orders dashboard (in `live_shop/`, on Bandit, port 4050) that the shop's staff keep open all day: 15 browser tabs, simulated in the same node, three of them pressing Refresh every second. Each new order, about 10 a second, is broadcast over PubSub, and the dashboard adds it to its `orders` assign and keeps it, though it shows only the latest ten: every open page grows for as long as it's open. Refresh calls a reporting API that takes 400 ms, inside `handle_event`, so the page handles nothing else meanwhile. Opened in a browser, at http://localhost:4050/, the page carries LiveView's debug annotations: its process's pid, and the template line of each tag | `phoenix` (LiveViews growing, the `orders` assign's size and length, the slow refresh event), `module_code` on `LiveShopWeb.OrdersLive` |
| `holo` | `holo_ex` | A Hologram sale page (in `holo_shop/`, on Bandit, port 4060; Hologram needs OTP 28.1 or later) whose stock counts update live: `HoloShop.Stock` broadcasts the whole list of 60 products, about 6 KB, ten times a second. The shoppers' tabs, simulated in the same node, load the page and open its event stream as Hologram's client does: 40 on fast connections, and 8 on phones reading 8 to 24 KB a second. The phones' streams fall behind, reach the 8 MB heap cap Hologram puts on a stream, and are killed; the tabs reconnect, having lost what was waiting. `run.sh stop` halts it: Hologram's streams don't end on a shutdown | `hologram` (streams behind, their heap against the cap, the socket's send_timeout), `recent_errors` (the kills), `trace_calls` on `Hologram.Realtime`, `module_code` on `HoloShop.Stock` |
| `ranch` | `ranch_ex` | A point-of-sale server (in `ranch_shop/`, port 5555) speaking a line protocol of its own on Ranch, 4 acceptors × 25 connections, which waits for each line with no timeout; and the stores' tills, simulated in the same node: 40 in the main stores, each on one connection; 12 in outlet stores behind a NAT that drops idle connections without telling either end, so every 5 seconds each opens a new connection and leaves the old one, which the server still holds; and a new till every 3 seconds. Within a minute the dead connections fill the listener, and new tills wait to be accepted | `ranch` (acceptors waiting, connections idle through the window in `pos_protocol:loop/2`), `module_code` on `pos_protocol` |
| `telemetry` | `telemetry_ex` | A shop's checkout (in `telemetry_shop/`) that, to hear how long its payment took, attaches a telemetry handler of its own to `[:shop, :payment, :stop]`, under a fresh ref, and never detaches it. 5 shoppers check out ten times a second each, so the handlers pile up by about 50 a second, and every payment runs them all: checkout gets slower, and CPU use creeps up, the longer the shop runs | `telemetry_handlers` (handler ids alike but for a ref, growing; processes inside them), `module_code` on `Shop.Checkout` |
| `postgrex` | `postgrex_ex` | A shop on PostgreSQL through a Postgrex pool of 5 (in `postgrex_shop/`; `run.sh` starts its own PostgreSQL on 127.0.0.1:5544, `initdb` and `pg_ctl` needed). 8 buyers check out: a transaction that updates the product's stock, then calls the payment provider (300 ms) before recording the order, holding its connection and the product's row throughout; 20 shoppers view products, a one-millisecond query. The pages wait for a connection, and some are dropped from the queue | `postgrex` (connections held in `Shop.Checkout.place/1` during the payment, callers waiting in `Shop.Catalog.show/1`; with `server: true`, updates waiting for the row lock), `module_code` |
| `bandit` | `bandit_ex` | A Plug API (in `bandit_shop/`, served by Bandit on port 4050) whose connections were capped at 100 (4 acceptors × 25), with traffic built in: 30 clients asking for recommendations, which wait 3 seconds on a slow upstream inside the request, and 120 browsing products on keep-alive connections. The server is full: the acceptors wait for room, new clients wait unaccepted, and some are refused, which nothing logs | `bandit` (the limit, acceptors waiting, the busy connections by where they wait, refused connections), `module_code` |
| `riak` | `riak_a`, `riak_b`, `riak_c` | A shop on riak_core (in `riak_shop/`, on riak_core_lite from Hex): carts in `shop_vnode`, a 16-partition ring. `run.sh` forms the cluster, waits for its handoffs, then stops `riak_c`, still a member, and starts the traffic on `riak_a`: 20 shoppers, and a flash sale where everyone adds to one cart, whose vnode takes 5 ms an add and falls behind | `riak_core` (the member down, fallbacks, the swamped vnode on `riak_b` near its overload threshold), `trace_calls` on the vnode |
| `wishlist` | `riak_a`, `riak_b` | The same project, with riak_dt: wishlists kept as riak_dt sets in `wishlist_vnode`, merged on handoff. `run.sh` forms a two-node cluster, then 10 shoppers add to 20 wishlists from `riak_a`, each request in a process of its own, which `riak_shop:wish/2` passes as the set's actor: a new actor for every add, so the sets' clocks grow with every request though each holds at most 30 items | `riak_core` with `crdts: true` (sets with thousands of actors), `module_code` on `riak_shop` |
| `release` | `demo_shop` | No bug: a Mix release with its own cookie (printed when it starts) and a nested supervision tree, with a DynamicSupervisor | `connect` with the release's cookie, `supervision_tree`, and reconnects after it's stopped and started again (`bin/demo_shop stop`, then `daemon`, in `demo_shop/_build/prod/rel/demo_shop`) |

To run one in the foreground instead:

```sh
elixir --sname payments_ex --no-halt examples/elixir/src/payments.exs
```

Then point Claude Code at a node, without telling it the bug:

> `payments_ex@yourhost` fails payments now and then. Find out why.

Tested that way, a headless session got the cause and the file and line
from `diagnose` alone; and pointed at the healthy `ex_a`, one ran
`cluster` first and went straight to `ex_b`.

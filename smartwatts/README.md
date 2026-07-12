# SmartWatts stack — no databases, socket transport, CSV output

Two containers only:

`hwpc-sensor` (reads RAPL + perf counters, pushes HWPCReports over a raw TCP
socket) → `smartwatts-formula` (listens on that socket, computes per-process
power estimates, appends each PowerReport as a row to CSV files in
`./data`).

No MongoDB, no InfluxDB — that's the whole point of the socket transport.

## Why smartwatts starts first

For the Formula, `socket` is a **source**, meaning smartwatts binds/listens
on the port. hwpc-sensor is the one that connects out to it as a client
(`-U 127.0.0.1 -P 9876`). `depends_on` plus `restart: unless-stopped` on the
sensor means: if it starts before smartwatts is actually listening, it'll
just retry until the connection succeeds.

## First-time setup

```bash
mkdir -p data reporting
```

That's it — no database init step needed.

## Daily use

```bash
docker compose up -d      # start the whole pipeline
docker compose down       # stop everything
docker compose logs -f    # watch it work
ls data/                  # see the CSV file(s) land
```

`sudo` may be required since `hwpc-sensor` runs `--privileged --pid=host`.

## About the CSV filename

The `csv` destination only takes a `directory` parameter — PowerAPI names
the file(s) itself internally (one per report/target grouping), it isn't
something you can pin to an exact name like `energy.json`. Once the stack
is running, check `ls data/` for the actual filename(s) it produces; from
there you can `tail -f` whichever one holds the PowerReport rows you want,
or point a downstream script at it. If you need a single, exactly-named
JSON snapshot instead, `filedb` (`{"type": "filedb", "filename":
"/data/energy.json"}`) does support a fixed filename, but only ever holds
the latest report (overwritten each cycle, no history) — that's the
trade-off between the two options.

## Notes

- RAPL/perf require real hardware — won't work inside a VM.
- Comet Lake (your i3-10110U) uses `CPU_CLK_UNHALTED:*` core events, not
  the `CPU_CLK_THREAD_UNHALTED:*` ones used by Skylake/Coffee Lake — already
  set correctly in the compose command.
- `cpu-base-freq` is set to 2100 (the i3-10110U's base clock).

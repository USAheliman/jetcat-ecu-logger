# VBar telemetry sniffer (DevKitC)

Listens to the lead between the JetCat telemetry adapter and the Mikado VBar and records
everything on it, so we can work out the protocol. **It only listens on that lead.** The
UART has no transmit pin assigned, so it cannot drive the VBar line.

Flashing this replaces the logger firmware on the DevKitC and wipes its flash storage
(the dev board is retired as a logger, so nothing is lost; the XIAOs are untouched).
To go back, upload the logger project as before.

## Wiring

Keep everything already on the board (ECU lead GPIO18/17/GND, LEDs GPIO4/5/6, RTC 8/9).

Add the VBar tap on **GPIO15**, chosen by the voltage your meter reads on the signal wire
at rest (model powered, turbine off):

| Resting voltage | Fit |
| --- | --- |
| 3.3 V or less | signal → 4.7k → GPIO15 (listening). For the replay test use **1k** instead (2.2k at most) |
| about 5 V | signal → 22k → GPIO15, and 33k from GPIO15 to GND (gives ~3.0 V) |
| anything else | ask Claude for values |

- JR black (−) → DevKitC GND.
- **JR red (+) not connected. Cut it on the dev board's branch of the Y-lead.**
- Power the DevKitC from the laptop (CH340 port, the right-hand USB socket).

### Ground check before using the ECU lead at the same time
With everything switched off, meter for continuity between ECU socket pin 5 and the JR
black wire.
- **Continuity:** grounds already joined. You can leave the ECU lead plugged in and use `ecu on`.
- **No continuity:** never have the ECU lead and the VBar tap connected together. Unplug
  the ECU lead from the dev board for the capture and download the ECU log with the
  logger afterwards.

## Use

1. Open the folder in VS Code / PlatformIO, Upload, then Monitor (921600 baud).
   Every monitor session is saved as `platformio-device-monitor-*.log` in this folder.
2. At start-up it measures the line for 3 s and prints `S` lines: bit rate, polarity,
   burst rhythm and a pulse-width histogram. Then it starts capturing (`F` lines).
   With no signal it retries every 5 s.
3. Press **BOOT** to drop a numbered marker (`M` line) at key moments: throttle up,
   full power, throttle cut, and so on. `m <text>` adds a marker with a note.
4. Everything also goes to a file in flash (`cap_0001.txt`, `cap_0002.txt` and so on, a
   new one each boot, ~13.9 MB in total). The monitor log is the main record; the
   file is a backup.

### Commands (type in the monitor, then Enter)
- `help`, `status`
- `scan [ms]`: measure again and restart capture
- `cap <baud> [8N1|8E1|8N2|8E2|8O1] [norm|inv]`: fixed settings if the scan gets it wrong
- `gap <chars>`: how long a pause ends a message (default 2 characters)
- `edges [ms]`: raw edge timings for ms (default 1000), capture keeps running
- `ecu on|off`: read-only `1,RAC,1` to the ECU every 500 ms on GPIO18/17 (only after the ground check)
- `new`, `files`, `dump <n>`, `del all`

## Sessions to record (send me the monitor logs)

Run `edges 2000` once in each session after the scan.

1. **Power-up:** start the monitor with the VBar off, then power the VBar and adapter.
   Catches any start-up handshake.
2. **Cold:** ECU and VBar on, turbine off, 2–3 minutes. Note the VBar Control readings
   (battery V, status) with a marker.
3. **Ground run (model restrained):** marker at start, idle, each throttle step, full
   power, cut, then let it cool down fully. Video the VBar Control telemetry screen if
   you can.
4. **Adapter unplugged** for 30 s with the VBar on, then plugged back in.

After the run, download the ECU log with the logger as usual, for ground truth.

## Log line types
`I` info · `S` scan result · `F <end time> <length> <gap us> | hex` one message ·
`F+` continuation · `M` marker · `E` ECU RAC reply · `X` UART error counts ·
`R` raw edges as `level:microseconds`.

Times are seconds since the DevKitC booted.

## Replay test (pretend to be the JetCat adapter)

Measured on the BO105 (17 Dec 2026): 3.3 V logic, 38400 baud 8N1. Every 100 ms the VBar sends a
14-byte request (`55 DC ...`) and the adapter answers with two 21-byte replies (`55 FC ... FF`).
After an adapter restart, its replies are the same every time for at least the first ~4.5 s.

`replay on` makes the board answer each VBar request with the next recorded pair of adapter
replies (`src/replay_data.h`: 685 cycles, about 68 s, recorded 17 Dec 15:34 with the turbine cold).
It starts again from the beginning whenever the VBar requests restart after a pause of over 1 s.
`replay off` (or `stop`, or a reset) goes back to listening only. Off at every boot.

- **Unplug the real JetCat adapter first.** Never have both answering.
- Swap the tap resistor to **1k**. The pin only ever pulls the line low (open drain, internal
  pull-up on while replaying), so at most ~3.3 mA can flow.
- Watch VBar Control's telemetry screen: compare adapter unplugged (replay off), then replay on.

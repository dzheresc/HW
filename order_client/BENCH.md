# oec bench prep (phase 5): zlab ↔ KU5P

The first live session runs oec on zlab against `ku5p_exchange` on the KU5P card, over KU5P QSFP lane 2 ↔ zlab ConnectX-3 port A (`ens6`).

This file covers only the client side and log capture. Loading or flashing the KU5P is a separate step with its own gates (architecture.md "Bench"). Nothing here changes the hardware.

**Session name:** pick it **once**, on the VM, and set the same value in every shell you use, including each zlab/oldgamer login:

    export S=2026-11-30-1400        # the session name; the same in every shell
    R=tsim_runs/$S                  # relative to $HOME on each host (ssh starts in $HOME)

Steps that **change state** on a host or the exchange are marked ⚠. Everything else only reads or writes files in `~/tsim_runs/$S`.

Opening a ssh shell on zlab and on oldgamer, and running the session commands there directly, is the simplest way to work.

| | zlab (client) | KU5P (exchange) |
|---|---|---|
| interface | `ens6`, ConnectX-3 Pro, 10G | QSFP lane 2 (breakout end 3) |
| IPv4 | 10.30.0.2/24 (netplan `63-10g-ku5p.yaml`) | 10.30.0.1, MAC 02:4B:55:00:03:01 |
| ports | OE source 9000 + user (9001 manual, 9002 flow); MD listen 9100 | OE 9000; MD to 10.30.0.2:9100 (reset destination for lane 2) |

## 1. Deploy oec to zlab

oec is one static binary (glibc and libstdc++ linked in). Use one of two ways. Both give the **bit-identical** binary, because the same `hw-cxx:1` image builds it on both hosts: for main 5866cf3, `oec` sha256 starts `257515f5e21632f4`. Both were checked on zlab on 2026-11-29 at that commit: `regress.sh` 18/18 PASS with each binary, the zlab build in `~/build/oec-MAFX`.

**A. Build on the VM, copy the binary** (the default: the binary is the one the tests ran):

    cd ~/work/HW/order_client
    docker run --rm --cpuset-cpus=0-13 --cpuset-mems=0 -u $(id -u):$(id -g) -v $PWD:/w -w /w hw-cxx:1 make
    ssh zlab 'mkdir -p ~/oec/bin'
    scp build/oec build/oec-stub zlab:oec/bin/
    scp -r test zlab:oec/        # regress.sh / e2e-exsim.sh, for a check on zlab

**B. Build on zlab** (allowed for C++ since 2026-11-29). First check that nothing else runs there: `uptime`, `ps`, and no tsim/latency job. Build in a private dir with `nice`, using the same `hw-cxx:1` image (loaded on zlab):

    # from the VM: a clean source tree of the commit you want
    J=$(ssh zlab 'mktemp -d ~/build/oec-XXXX'); echo $J
    git -C ~/work/HW archive HEAD order_client | ssh zlab "tar -x -C $J"
    ssh zlab "cd $J/order_client && nice -n 10 docker run --rm -u \$(id -u):\$(id -g) -v \$PWD:/w -w /w hw-cxx:1 make"
    ssh zlab "mkdir -p ~/oec/bin && cp $J/order_client/build/oec $J/order_client/build/oec-stub ~/oec/bin/"

**Check on zlab** before the session (about 1 minute, loopback only). Don't run it while another test runs on zlab:

    ssh zlab 'cd ~/oec && nice -n 10 test/regress.sh ~/oec/bin'     # "0 failed"

`~/oec/bin/oec --help` should print the usage. Every run of a session goes into its own directory, `~/tsim_runs/<date>-<time>/`, not into `~/oec`.

## 2. Check ens6 and the path (zlab)

    ip -br addr show ens6                 # UP, 10.30.0.2/24
    ip link show ens6 | grep -o 'mtu [0-9]*'   # mtu 9000
    ethtool ens6 | grep -E 'Speed|Link'   # 10000Mb/s, Link detected: yes
    ip route get 10.30.0.1                # dev ens6 src 10.30.0.2
    ping -c 3 10.30.0.1                   # the KU5P keeps ARP/ping on every lane
    ping -c 3 -M do -s 1472 10.30.0.1     # 1500-byte frames, DF
    sudo ufw status                       # inactive (2026-11-29). If active: ⚠ allowing udp 9100 from 10.30.0.1
                                          # changes the host firewall: ask the user first

- **MTU:** ens6 is at **MTU 9000**, which is fine. The protocol never sends more than 16 + 40 × 32 = 1296 B of UDP payload, so every datagram fits in a 1500-byte frame both ways, and the exchange needs no jumbo support. Don't change the MTU during a session: on the CX3 (mlx4) a change bounces the link and loses about one packet.
- **No ping reply:** check `ip neigh show dev ens6`, which should show 10.30.0.1 → 02:4b:55:00:03:01, and the KU5P lane-2 block lock (`qsfp10g` / `exlog --stats` lane counters on oldgamer) before going further.

## 3. Logs on oldgamer, in parallel (exlog)

On oldgamer, as root (passwordless sudo). The ssh launch must not hold the channel open; see the lab-remote-testing notes: `cd` first, then `nohup` as a command of its own.

    # once: deploy exlog (static, built on the VM)
    scp ~/work/HW/ku5p_exchange/host/build/exlog oldgamer:exlog/   # mkdir -p ~/exlog first
    # per session
    ssh oldgamer "mkdir -p $R"                 # $R as defined at the top (same $S everywhere)
    ssh oldgamer "sudo ~/exlog/exlog --stats > $R/stats-before.txt"            # counters, read-only
    ssh oldgamer "cd $R || exit 1; sudo nohup ~/exlog/exlog -o ex.log --follow > exlog.out 2>&1 < /dev/null & echo \$! > exlog.pid"; date

- `exlog` refuses anything that isn't ku5p_exchange (ID KUPC, VERSION 0x0010xxxx, MAGIC EXCH). Only one drainer may run per card (lock file `/run/lock/fpgalog-<bdf>.lock`).
- At the end, stop exactly that process by its recorded PID. Never use `pkill`/`killall`, which could hit another session's drainer:

      ssh oldgamer "sudo kill -INT \$(cat $R/exlog.pid)"

  The PID is that of the root `sudo` wrapper, hence `sudo kill`; sudo passes the SIGINT on to exlog. This works because exlog installs its own SIGINT/SIGTERM handlers: a job started with `&` from a non-interactive shell otherwise ignores SIGINT. That was checked on oldgamer on 2026-11-29 with a stand-in that installs handlers; a plain `sleep` really does ignore it. exlog then prints the record count, log_seq gaps and LOG_DROPS to `exlog.out`, and exits 1 if anything was lost. Then run `sudo ~/exlog/exlog --stats > $R/stats-after.txt`.
- The PID file lives in the session directory `$R`, not in `~`, so two sessions can't overwrite each other's.
- ⚠ Don't use `exlog --clear` during a session: its gap is explained, but it throws away the queued records.

## 4. First live session (zlab)

Run everything from the session directory, each process with its **own** `--log`, because processes running at the same time must not share a log file. tmux keeps the windows visible: `tmux new -s bench`.

    mkdir -p ~/$R && cd ~/$R      # $S set as at the top: the same session name as on oldgamer
    OEC=~/oec/bin/oec          # defaults: --host 10.30.0.1 --port 9000 --md-port 9100

1. **Market data first** (window 1). Start it before any order, otherwise its L3 check is off ("joined mid-stream").

       $OEC --log md.log md --top --check

   Expect the epoch and seq at the top and 1 ms snapshots arriving (the `hb` count rising). All four symbols should show an empty book, and there should be no gaps.

2. **Round trip / session heartbeat** (window 2). Every order command first sends a `count = 0` OE heartbeat, which creates the session. A cancel of a ref that doesn't exist is a harmless full round trip:

       $OEC --log cl.log cancel 0 1             # expect: J reason R unknown-ref, a few us + wire time

3. **One DAY order:** a buy of 1 lot at 101.00 on symbol 0 (default band 10000..14095 ticks).

       $OEC --log cl.log buy 0 1@101.00         # expect: A accept ... ref R1; md: A add + Q bid 1@10100

4. **One IOC against it:** self-matching is allowed in the sim.

       $OEC --log cl.log sell 0 1@101.00 --ioc  # expect: A, then E 1@10100 removed leaves 0, no C
                                                 # md: E exec ref R1, Q bid --

5. **Cancel:** rest one more order, then cancel it by the ref printed in its `'A'`.

       $OEC --log cl.log buy 1 2@100.50         # note ref R2
       $OEC --log cl.log cancel 1 R2            # expect: C reason U qty 2; md: X + Q

   A reject check while at it: `$OEC --log cl.log buy 0 1@5` should give J P (price band).

6. **Flow at a conservative rate.** Use one symbol, 50 msg/s, for 60 s with a fixed seed. It rests a 5-level ladder on each side and cleans up at the end:

       $OEC --log flow.log flow --syms 0 --rate 50 --duration 60 --seed 1

   - **Expect:** a status line every second; at the end "cleanup: done, nothing open", 0 timeouts and exit 0. In window 1, the top of symbol 0 should follow the mid.
   - **Next steps** only if this is clean: `--syms 0,1,2,3 --rate 200`, then 1000. The software exchange did 1000 msg/s with 0 gaps; the FPGA's input FIFO holds 512 messages.

7. **Stop:** quit `md` (Ctrl-C; it prints a summary: gaps, mismatches, socket drops). Then stop exlog on oldgamer (section 3).

- **If something goes wrong:**
  - **Timeouts with no response at all:** check `exlog.out` and `exlog --stats`. The lane-2 `drop`/`fcs` counters and `CNT_IN_DROPS` show where the datagrams died.
  - **Orders left resting** after a failed cleanup: `flow` reports them. Don't reuse the same `--seed` until they are gone (the same tokens on the same session would be misattributed).
  - ⚠ **CLEAR** over PCIe (`exctl clear --yes` on oldgamer) removes them, but it acts on the **whole exchange**: every session's resting orders are canceled (including the K7 trader's), the epoch changes, and MD seq, refs and the session table restart. **Warn the lead and R3 before using it**, and note the time in `notes.txt`.
- **Sessions:** each user/source port is one of the exchange's 16 session entries until a CLEAR.

## 5. What to capture

| where | file | what |
|---|---|---|
| zlab `$R` | `md.log`, `cl.log`, `flow.log` | oec records (component 3): every datagram header and message in and out, flow decisions, errors, stats |
| zlab `$R` | terminal output | copy the `md` summary and the flow `final` line into `notes.txt` |
| oldgamer `$R` | `ex.log`, `exlog.out` | exchange records (component 1) and the drain summary (gaps, LOG_DROPS) |
| oldgamer `$R` | `stats-before.txt`, `stats-after.txt` | exchange counters (engine, per-lane rx/tx/drop/fcs, rejects per reason) |
| zlab, optional | `ens6.pcap` | `sudo tcpdump -i ens6 -w ens6.pcap udp and host 10.30.0.1` (wire reference) |

Afterwards, copy both directories to the VM and merge the logs there:

    scp -r zlab:$R ~/tsim/zlab-$S; scp -r oldgamer:$R ~/tsim/oldgamer-$S
    cd ~/tsim && oec log-dump zlab-$S/cl.log zlab-$S/flow.log zlab-$S/md.log --offset $OFF oldgamer-$S/ex.log --rel > merged-$S.txt

- **Clock offset:** the client's ts is CLOCK_REALTIME ns, while the exchange's is ns since the FPGA's reset. `--offset` applies to the next file. Take it from one known pair: the client's `OE-out O enter ... tok T` and the exchange's `OE-in O enter ... tok T`. Then `OFF ≈ ts_client − ts_exchange` (this includes the one-way wire time, a few µs).
- **Gaps:** `log-dump` warns about `log_seq` gaps per file. Together with exlog's summary that tells whether the exchange log is complete. For replay it must be.

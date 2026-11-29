// main.cpp - oec: order entry client for the trading sim (order_client/README.md).
#include "oec.h"
#include <csignal>
#include <cstring>

using namespace oec;

static void on_sig(int) { g_stop = 1; }

static void usage() {
  fprintf(stderr,
          "usage: oec [common options] COMMAND ...\n"
          "  buy|sell SYM QTY@PRICE [--ioc] [--user N] [--token T]   enter one order, print the responses\n"
          "  cancel SYM REF [--user N] [--token T]                   cancel by order ref\n"
          "  batch FILE.csv [--pack N] [--rate R]                    side,symbol,qty,price,tif[,user,token]\n"
          "  flow [options] | flow --replay FILE.csv                 liquidity: random-walk ladder, or replay\n"
          "  md [--top] [--check] [--hb] [--duration S] [--count N]  market data listener\n"
          "  log-dump [--offset NS] FILE... [--kind ..] [--rel]      decode / merge 64-byte log records\n"
          "common options:\n"
          "  --host IP (10.30.0.1)  --port N (9000)  --md-port N (9100)  --bind IP  --src-port N\n"
          "  --user N (1)  --log FILE (oec-<date>.log)  --no-log  --wait MS (200)  --timeout MS (1000)  --quiet\n"
          "PRICE: integer = ticks, with a decimal point = units of 0.01 (12.34 = 1234 ticks).\n");
}

int main(int argc, char** argv) {
  std::vector<std::string> a(argv + 1, argv + argc);
  if (a.empty() || a[0] == "-h" || a[0] == "--help" || a[0] == "help") {
    usage();
    return a.empty() ? 2 : 0;
  }
  // The command is the first word that is not an option or an option's value.
  static const char* with_val[] = {"--host", "--port", "--md-port", "--bind", "--user", "--log",
                                   "--wait", "--timeout", "--src-port"};
  size_t ci = 0;
  while (ci < a.size() && a[ci].size() > 1 && a[ci][0] == '-') {
    bool v = false;
    for (auto w : with_val) v = v || a[ci] == w;
    ci += v ? 2 : 1;
  }
  if (ci >= a.size()) {
    usage();
    return 2;
  }
  std::string cmd = a[ci];
  a.erase(a.begin() + ci);
  if (cmd == "log-dump") return cmd_logdump(a);

  Common c;
  Opts o(a);
  uint32_t v;
  o.str("--host", c.host);
  if (o.u32("--port", v)) c.port = uint16_t(v);
  if (o.u32("--md-port", v)) c.md_port = uint16_t(v);
  o.str("--bind", c.bind_ip);
  if (o.u32("--src-port", v)) c.src_port = int(v);
  if (o.u32("--user", v)) c.user = uint16_t(v);
  o.str("--log", c.log_path);
  c.no_log = o.flag("--no-log");
  if (o.u32("--wait", v)) c.wait_ms = int(v);
  if (o.u32("--timeout", v)) c.timeout_ms = int(v);
  c.quiet = o.flag("--quiet") || o.flag("-q");
  // Fixed default source ports: the exchange keys sessions by (src ip, src port) and its table
  // (16 entries) is only emptied by CLEAR, so ephemeral ports would use up the table.
  if (c.src_port < 0) c.src_port = cmd == "flow" ? 9002 : 9001;

  signal(SIGINT, on_sig);
  signal(SIGTERM, on_sig);
  if (!c.no_log) {
    if (c.log_path.empty()) c.log_path = default_log_path();
    if (!g_log.open(c.log_path)) return 1;
  }
  int rc;
  if (cmd == "buy") rc = cmd_order(c, tp::kBuy, a);
  else if (cmd == "sell") rc = cmd_order(c, tp::kSell, a);
  else if (cmd == "cancel") rc = cmd_cancel(c, a);
  else if (cmd == "batch") rc = cmd_batch(c, a);
  else if (cmd == "flow") rc = cmd_flow(c, a);
  else if (cmd == "md") rc = cmd_md(c, a);
  else {
    fprintf(stderr, "oec: unknown command %s\n", cmd.c_str());
    usage();
    rc = 2;
  }
  if (g_log.enabled()) {
    if (!c.quiet) fprintf(stderr, "log: %u records -> %s\n", g_log.records(), g_log.path().c_str());
    g_log.close();
  }
  return rc;
}

// Manual test tool for the native engine.
//   engine_cli list
//   engine_cli loop [seconds]   loopback-capture default output -> UDP
//                               localhost -> receiver (muted), print stats
#include <stdio.h>
#include <stdlib.h>
#include <string.h>

#include "../src/ave_engine.h"

#ifdef _WIN32
#include <windows.h>
#define msleep(x) Sleep(x)
#else
#include <unistd.h>
#define msleep(x) usleep((x) * 1000)
#endif

int main(int argc, char** argv) {
  if (ave_init() != 0) {
    printf("init failed: %s\n", ave_last_error());
    return 1;
  }
  if (argc < 2 || strcmp(argv[1], "list") == 0) {
    char* p = ave_list_devices(1);
    char* c = ave_list_devices(0);
    printf("playback: %s\n\ncapture: %s\n", p, c);
    ave_free_string(p);
    ave_free_string(c);
    return 0;
  }
  int secs = argc > 2 ? atoi(argv[2]) : 5;
  int rx = ave_start_receiver("", 0, 2, 40, 0);
  if (rx < 0) {
    printf("receiver failed %d: %s\n", rx, ave_last_error());
    return 1;
  }
  ave_set_volume(rx, 0.0f);
  ave_stats st;
  ave_get_stats(rx, &st);
  printf("receiver on port %d\n", st.port);
  int tx = ave_start_sender("", 1, 2, "127.0.0.1", st.port, 0);
  if (tx < 0) {
    printf("sender failed %d: %s\n", tx, ave_last_error());
    return 1;
  }
  int ok = 1;
  for (int i = 0; i < secs * 2; i++) {
    msleep(500);
    ave_stats a, b;
    ave_get_stats(tx, &a);
    ave_get_stats(rx, &b);
    printf("tx pkts=%lld silent=%d lvl=%.2f | rx pkts=%lld buf=%dms target=%dms lost=%lld late=%lld under=%lld dev=%d\n",
           (long long)a.packets, a.silent, a.level, (long long)b.packets, b.buffered_ms, b.target_ms,
           (long long)b.lost, (long long)b.late, (long long)b.underruns, b.device_ok);
    if (i == secs * 2 - 1) ok = b.packets > (long long)(secs * 80) && a.packets > 0;
  }
  ave_stop_all();
  printf(ok ? "engine_cli: OK\n" : "engine_cli: FAILED (too few packets)\n");
  return ok ? 0 : 1;
}

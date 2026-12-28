// Unit tests for the jitter buffer: loss, reordering, underrun, overflow,
// sender restarts. Build via test/CMakeLists.txt and run jitter_test.
#include <stdio.h>
#include <stdlib.h>

#include "../src/jitter.h"

static int failures = 0;
#define CHECK(cond, msg)                                   \
  do {                                                     \
    if (!(cond)) {                                         \
      printf("FAIL %s:%d %s\n", __FILE__, __LINE__, msg); \
      failures++;                                          \
    }                                                      \
  } while (0)

static int16_t pkt[AVE_FRAME];
static int16_t out[AVE_FRAME * 4];
static jitter_t jb;

static void fill(uint32_t seq) {
  for (int i = 0; i < AVE_FRAME; i++) pkt[i] = (int16_t)(seq % 1000 + 1);
}
static void put(uint32_t seq, uint64_t t) {
  fill(seq);
  jb_put(&jb, seq, pkt, t);
}
static int16_t read_pkt(uint64_t t) {
  jb_read(&jb, out, AVE_FRAME, t);
  return out[0];
}

int main(void) {
  // 1. In-order playback starts after target packets and plays them in order.
  jb_init(&jb, 1, 3);
  uint64_t t = 1000;
  CHECK(read_pkt(t) == 0, "silence while buffering");
  put(0, t); put(1, t);
  CHECK(read_pkt(t) == 0, "still buffering with 2/3");
  put(2, t);
  CHECK(read_pkt(t) == 1, "plays seq 0 first");
  put(3, t);
  CHECK(read_pkt(t) == 2, "plays seq 1");

  // 2. Reordering inside the buffer is fine.
  put(5, t); put(4, t);
  CHECK(read_pkt(t) == 3, "seq 2");
  CHECK(read_pkt(t) == 4, "seq 3");
  CHECK(read_pkt(t) == 5, "seq 4 (arrived late but in time)");

  // 3. Loss is concealed and counted.
  put(7, t); put(8, t);
  CHECK(read_pkt(t) == 6, "seq 5");
  int16_t c = read_pkt(t);  // seq 6 missing
  CHECK(c == 6 / 2 || c == 3, "seq 6 concealed with faded repeat");
  CHECK(jb.lost == 1, "one lost packet");
  CHECK(read_pkt(t) == 8, "seq 7 after loss");

  // 4. Late packet is dropped and counted.
  put(6, t);
  CHECK(jb.late == 1, "late packet counted");

  // 5. Underrun -> rebuffer, target grows when packets are still flowing.
  int target_before = jb.target;
  for (int i = 0; i < 10; i++) read_pkt(t);
  CHECK(!jb.playing, "re-buffering after running dry");
  CHECK(jb.underruns == 1, "one underrun");
  CHECK(jb.target == target_before + 2, "target grew after jitter underrun");

  // 6. Overflow: a burst far above target skips ahead.
  jb_init(&jb, 1, 2);
  for (uint32_t s = 100; s < 102; s++) put(s, t);
  read_pkt(t);
  for (uint32_t s = 102; s < 140; s++) put(s, t);
  read_pkt(t);
  int lvl = jb_level_frames(&jb) / AVE_FRAME;
  CHECK(lvl <= jb.target + 1, "skipped ahead to target after burst");
  CHECK(jb.skips == 1, "one skip");

  // 7. Sender restart (sequence jumps back to 0) resets cleanly.
  put(0, t); put(1, t);
  for (int i = 0; i < 3; i++) read_pkt(t);
  CHECK(jb.playing, "playing again after restart");

  // 8. Silence packets play zeros, never underrun.
  jb_init(&jb, 1, 2);
  for (uint32_t s = 0; s < 500; s++) {
    jb_put(&jb, s, NULL, t + s * 10);
    if (s >= 2) CHECK(read_pkt(t + s * 10) == 0, "silence");
  }
  CHECK(jb.underruns == 0, "no underruns while streaming silence");

  // 9. Target shrinks back after a quiet period.
  jb_init(&jb, 1, 2);
  jb.target = 6;
  jb.last_underrun_ms = 0;
  for (uint32_t s = 0; s < 8; s++) put(s, 100000);
  read_pkt(100000);  // starts playing
  read_pkt(100000);  // shrink is evaluated while playing
  CHECK(jb.target == 5, "target shrinks after 20 s without underruns");

  // 10. Stereo partial reads across packet boundaries.
  jb_init(&jb, 2, 1);
  int16_t st[AVE_FRAME * 2];
  for (int i = 0; i < AVE_FRAME * 2; i++) st[i] = (int16_t)i;
  jb_put(&jb, 0, st, t);
  jb_put(&jb, 1, st, t);
  int16_t o2[100 * 2];
  jb_read(&jb, o2, 100, t);
  CHECK(o2[0] == 0 && o2[199] == 199, "first 100 stereo frames");
  jb_read(&jb, o2, 100, t);
  CHECK(o2[0] == 200, "continues mid-packet");

  if (failures == 0) printf("jitter_test: all tests passed\n");
  return failures ? 1 : 0;
}

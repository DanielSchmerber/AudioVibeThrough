// Jitter buffer for 10 ms PCM packets. Header-only so it can be unit-tested
// without audio devices (see test/jitter_test.c).
//
// Not thread-safe by itself; the engine guards it with a mutex.
#ifndef AVE_JITTER_H
#define AVE_JITTER_H

#include <stdint.h>
#include <string.h>

#define AVE_RATE 48000
#define AVE_FRAME 480  // frames per packet (10 ms @ 48 kHz)
#define AVE_MAX_CH 2
#define JB_SLOTS 256
#define JB_OVERFLOW 12         // packets above target before we skip ahead
#define JB_MAX_TARGET 20       // 200 ms
#define JB_CONCEAL_LIMIT 3     // packets of concealment past newest before re-buffering

typedef struct {
  uint32_t seq;
  int32_t valid;
  int32_t silent;
  int16_t pcm[AVE_FRAME * AVE_MAX_CH];
} jb_slot;

typedef struct {
  jb_slot slots[JB_SLOTS];
  int channels;
  int playing;
  int have_max;
  int buf_count;      // packets received since (re)buffering started
  uint32_t max_seq;   // newest sequence received
  uint32_t play_seq;  // sequence currently being played
  int read_off;       // frames consumed of play_seq
  int conceal;        // consecutive concealed packets
  int cur_missing;    // current packet is concealed
  int16_t last[AVE_FRAME * AVE_MAX_CH];
  int16_t conceal_buf[AVE_FRAME * AVE_MAX_CH];
  int target, base_target;
  int64_t packets, lost, late, underruns, skips;
  uint64_t last_packet_ms, last_underrun_ms, last_adjust_ms;
  int last_silent;
} jitter_t;

static const int16_t jb_zeros[AVE_FRAME * AVE_MAX_CH] = {0};

static void jb_restart(jitter_t* jb) {
  for (int i = 0; i < JB_SLOTS; i++) jb->slots[i].valid = 0;
  jb->playing = 0;
  jb->have_max = 0;
  jb->buf_count = 0;
  jb->read_off = 0;
  jb->conceal = 0;
  jb->cur_missing = 0;
  memset(jb->last, 0, sizeof(jb->last));
}

static void jb_init(jitter_t* jb, int channels, int target_packets) {
  memset(jb, 0, sizeof(*jb));
  jb->channels = channels < 1 ? 1 : (channels > AVE_MAX_CH ? AVE_MAX_CH : channels);
  if (target_packets < 1) target_packets = 1;
  if (target_packets > JB_MAX_TARGET) target_packets = JB_MAX_TARGET;
  jb->target = jb->base_target = target_packets;
  jb_restart(jb);
}

// pcm == NULL means a silence packet.
static void jb_put(jitter_t* jb, uint32_t seq, const int16_t* pcm, uint64_t now_ms) {
  jb->packets++;
  jb->last_packet_ms = now_ms;
  jb->last_silent = pcm == NULL;

  if (!jb->have_max) {
    jb->have_max = 1;
    jb->max_seq = seq;
  } else {
    int32_t d = (int32_t)(seq - jb->max_seq);
    if (d > 2000 || d < -2000) {
      // Sender restarted or we were paused a long time: start over.
      jb_restart(jb);
      jb->have_max = 1;
      jb->max_seq = seq;
    }
  }

  if (jb->playing) {
    int32_t ahead = (int32_t)(seq - jb->play_seq);
    if (ahead < 0 || (ahead == 0 && jb->read_off > 0)) {
      jb->late++;
      return;
    }
    if (ahead >= JB_SLOTS) {
      jb_restart(jb);
      jb->have_max = 1;
      jb->max_seq = seq;
    }
  }

  jb_slot* s = &jb->slots[seq % JB_SLOTS];
  s->seq = seq;
  s->valid = 1;
  s->silent = pcm == NULL;
  if (pcm) memcpy(s->pcm, pcm, (size_t)AVE_FRAME * jb->channels * sizeof(int16_t));
  if ((int32_t)(seq - jb->max_seq) > 0) jb->max_seq = seq;
  if (!jb->playing) jb->buf_count++;
}

// Frames buffered ahead of the play head.
static int jb_level_frames(const jitter_t* jb) {
  if (!jb->playing) return 0;
  int32_t lvl = (int32_t)(jb->max_seq - jb->play_seq) + 1;
  if (lvl < 0) lvl = 0;
  int f = lvl * AVE_FRAME - jb->read_off;
  return f < 0 ? 0 : f;
}

static void jb_read(jitter_t* jb, int16_t* out, int frames, uint64_t now_ms) {
  const int ch = jb->channels;
  const size_t pkt_bytes = (size_t)AVE_FRAME * ch * sizeof(int16_t);

  // Slowly shrink the target again after a quiet period without underruns.
  if (jb->playing && jb->target > jb->base_target &&
      now_ms - jb->last_underrun_ms > 20000 && now_ms - jb->last_adjust_ms > 20000) {
    jb->target--;
    jb->last_adjust_ms = now_ms;
  }

  while (frames > 0) {
    if (!jb->playing) {
      if (jb->have_max && jb->buf_count >= jb->target) {
        jb->playing = 1;
        jb->play_seq = jb->max_seq - (uint32_t)jb->target + 1;
        jb->read_off = 0;
        jb->conceal = 0;
        jb->cur_missing = 0;
      } else {
        memset(out, 0, (size_t)frames * ch * sizeof(int16_t));
        return;
      }
    }

    if (jb->read_off == 0) {
      int32_t level = (int32_t)(jb->max_seq - jb->play_seq) + 1;
      if (level > jb->target + JB_OVERFLOW) {
        // Way too much buffered (burst after a stall, or clock drift): skip.
        jb->play_seq = jb->max_seq - (uint32_t)jb->target + 1;
        jb->skips++;
      }
      jb_slot* s = &jb->slots[jb->play_seq % JB_SLOTS];
      if (s->valid && s->seq == jb->play_seq) {
        jb->cur_missing = 0;
        jb->conceal = 0;
      } else {
        int past_newest = (int32_t)(jb->play_seq - jb->max_seq) > 0;
        if (past_newest && jb->conceal >= JB_CONCEAL_LIMIT) {
          // Ran dry: go back to buffering. If packets are still flowing this
          // was network jitter, so grow the target.
          jb->playing = 0;
          jb->buf_count = 0;
          jb->underruns++;
          if (now_ms - jb->last_packet_ms < 300 && jb->target < JB_MAX_TARGET) {
            jb->target += 2;
            if (jb->target > JB_MAX_TARGET) jb->target = JB_MAX_TARGET;
          }
          jb->last_underrun_ms = now_ms;
          jb->last_adjust_ms = now_ms;
          continue;
        }
        if (!past_newest) jb->lost++;
        jb->conceal++;
        jb->cur_missing = 1;
        // Repeat the last packet, fading out quickly.
        int shift = jb->conceal;  // 1/2, 1/4, 1/8 ...
        for (int i = 0; i < AVE_FRAME * ch; i++)
          jb->conceal_buf[i] = shift >= 15 ? 0 : (int16_t)(jb->last[i] >> shift);
      }
    }

    const int16_t* src;
    jb_slot* s = &jb->slots[jb->play_seq % JB_SLOTS];
    if (jb->cur_missing) src = jb->conceal_buf;
    else src = s->silent ? jb_zeros : s->pcm;

    int n = AVE_FRAME - jb->read_off;
    if (n > frames) n = frames;
    memcpy(out, src + (size_t)jb->read_off * ch, (size_t)n * ch * sizeof(int16_t));
    out += (size_t)n * ch;
    frames -= n;
    jb->read_off += n;

    if (jb->read_off >= AVE_FRAME) {
      if (!jb->cur_missing) {
        memcpy(jb->last, src, pkt_bytes);
        s->valid = 0;
      } else {
        memcpy(jb->last, jb->conceal_buf, pkt_bytes);
      }
      jb->play_seq++;
      jb->read_off = 0;
      jb->cur_missing = 0;
    }
  }
}

#endif

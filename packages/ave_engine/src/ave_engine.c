// AudioVibeThrough native engine: miniaudio devices + UDP PCM transport.
//
// Wire format (little endian), one packet = 10 ms:
//   0  'A''V''T''1'
//   4  u32 sequence
//   8  u8  channels
//   9  u8  flags (1 = silence, no payload)
//   10 u16 frames (480)
//   12 s16 interleaved PCM payload (frames * channels)

#ifdef _WIN32
#define WIN32_LEAN_AND_MEAN
#include <winsock2.h>
#include <ws2tcpip.h>
#include <windows.h>
#include <mmsystem.h>
typedef SOCKET sock_t;
#define AVE_BADSOCK INVALID_SOCKET
#define sock_close closesocket
#else
#include <arpa/inet.h>
#include <errno.h>
#include <netinet/in.h>
#include <pthread.h>
#include <sys/socket.h>
#include <sys/time.h>
#include <time.h>
#include <unistd.h>
typedef int sock_t;
#define AVE_BADSOCK (-1)
#define sock_close close
#endif

#ifdef __APPLE__
#include <IOKit/pwr_mgt/IOPMLib.h>
#define MA_NO_RUNTIME_LINKING  // the podspec links the audio frameworks
#endif

#ifdef __ANDROID__
#include <android/log.h>
#define LOGI(...) __android_log_print(ANDROID_LOG_INFO, "ave_engine", __VA_ARGS__)
#else
#define LOGI(...) ((void)0)
#endif

#define MA_NO_ENCODING
#define MA_NO_DECODING
#define MA_NO_RESOURCE_MANAGER
#define MA_NO_NODE_GRAPH
#define MA_NO_ENGINE
#define MINIAUDIO_IMPLEMENTATION
#include "miniaudio.h"

#include <stdio.h>
#include <stdlib.h>
#include <string.h>

#include "ave_engine.h"
#include "jitter.h"

#define AVE_MAX_STREAMS 8
#define HDR_SIZE 12
#define PKT_MAX (HDR_SIZE + AVE_FRAME * AVE_MAX_CH * 2)
#define STAGING_FRAMES 8192

// ---------------------------------------------------------------- platform

static uint64_t now_us(void) {
#ifdef _WIN32
  static LARGE_INTEGER freq;
  LARGE_INTEGER c;
  if (freq.QuadPart == 0) QueryPerformanceFrequency(&freq);
  QueryPerformanceCounter(&c);
  return (uint64_t)(c.QuadPart / freq.QuadPart) * 1000000ull +
         (uint64_t)(c.QuadPart % freq.QuadPart) * 1000000ull / (uint64_t)freq.QuadPart;
#else
  struct timespec ts;
  clock_gettime(CLOCK_MONOTONIC, &ts);
  return (uint64_t)ts.tv_sec * 1000000ull + (uint64_t)ts.tv_nsec / 1000ull;
#endif
}
static uint64_t now_ms(void) { return now_us() / 1000ull; }

static void sleep_ms(int ms) {
#ifdef _WIN32
  Sleep((DWORD)ms);
#else
  usleep((useconds_t)ms * 1000);
#endif
}

#ifdef _WIN32
typedef HANDLE ave_thread_t;
#define THREAD_RET DWORD WINAPI
typedef DWORD(WINAPI* thread_fn)(void*);
#else
typedef pthread_t ave_thread_t;
#define THREAD_RET void*
typedef void* (*thread_fn)(void*);
#endif

static int thread_start(ave_thread_t* t, thread_fn fn, void* arg) {
#ifdef _WIN32
  *t = CreateThread(NULL, 0, (LPTHREAD_START_ROUTINE)fn, arg, 0, NULL);
  if (*t) SetThreadPriority(*t, THREAD_PRIORITY_TIME_CRITICAL);
  return *t != NULL;
#else
  return pthread_create(t, NULL, fn, arg) == 0;
#endif
}

static void thread_join(ave_thread_t t) {
#ifdef _WIN32
  WaitForSingleObject(t, INFINITE);
  CloseHandle(t);
#else
  pthread_join(t, NULL);
#endif
}

// Keep the PC from going to sleep while a stream thread is alive. Called with
// 1 and then 0 on the same thread.
static void keep_awake(int on) {
#ifdef _WIN32
  SetThreadExecutionState(on ? (ES_CONTINUOUS | ES_SYSTEM_REQUIRED) : ES_CONTINUOUS);
#elif defined(__APPLE__)
  static __thread IOPMAssertionID assertion = kIOPMNullAssertionID;
  if (on) {
    IOPMAssertionCreateWithName(kIOPMAssertionTypePreventUserIdleSystemSleep, kIOPMAssertionLevelOn,
                                CFSTR("AudioVibeThrough is streaming audio"), &assertion);
  } else if (assertion != kIOPMNullAssertionID) {
    IOPMAssertionRelease(assertion);
    assertion = kIOPMNullAssertionID;
  }
#else
  (void)on;
#endif
}

static void put_u32(uint8_t* p, uint32_t v) {
  p[0] = (uint8_t)v; p[1] = (uint8_t)(v >> 8); p[2] = (uint8_t)(v >> 16); p[3] = (uint8_t)(v >> 24);
}
static uint32_t get_u32(const uint8_t* p) {
  return (uint32_t)p[0] | ((uint32_t)p[1] << 8) | ((uint32_t)p[2] << 16) | ((uint32_t)p[3] << 24);
}

// ---------------------------------------------------------------- globals

static char g_err[512];
static ma_context g_ctx;
static int g_inited = 0;
static ma_mutex g_lock;

static void set_err(const char* fmt, const char* detail) {
  snprintf(g_err, sizeof(g_err), fmt, detail ? detail : "");
  LOGI("%s", g_err);
}

// ---------------------------------------------------------------- streams

typedef struct stream {
  int is_sender;
  volatile int active;
  volatile int stopping;
  volatile int device_lost;
  int device_inited;
  int device_failures;
  volatile int using_fallback;
  ma_device device;
  ma_device keeper;  // silent playback on the loopback device (keeps it awake)
  int keeper_inited;
  char device_id[512];
  int loopback, channels, preset, usage;
  sock_t sock;
  ave_thread_t thread;
  volatile float volume;
  volatile float peak;

  // stats
  volatile int64_t packets, bytes;
  volatile int silent;
  int port;

  // sender
  ma_mutex dest_lock;
  struct sockaddr_in dest;
  ma_pcm_rb rb;
  int rb_inited;

  // receiver
  ma_mutex jb_lock;
  jitter_t* jb;
  ma_linear_resampler rs;
  int rs_inited;
  int rs_k;
  float level_ema;
  int16_t* staging;
} stream_t;

static stream_t* g_streams[AVE_MAX_STREAMS];

static void track_peak(stream_t* s, const int16_t* p, size_t n) {
  int m = 0;
  for (size_t i = 0; i < n; i++) {
    int v = p[i] < 0 ? -p[i] : p[i];
    if (v > m) m = v;
  }
  float f = (float)m / 32768.0f;
  if (f > s->peak) s->peak = f;
}

static void apply_volume(int16_t* p, size_t n, float vol) {
  if (vol > 0.999f && vol < 1.001f) return;
  for (size_t i = 0; i < n; i++) {
    float v = (float)p[i] * vol;
    if (v > 32767.f) v = 32767.f;
    if (v < -32768.f) v = -32768.f;
    p[i] = (int16_t)v;
  }
}

// Parse a device id string as produced by ave_list_devices / the Android side.
static int str_to_id(const char* str, ma_device_id* id) {
  if (!str || !str[0]) return 0;
  memset(id, 0, sizeof(*id));
#ifdef _WIN32
  if (MultiByteToWideChar(CP_UTF8, 0, str, -1, (wchar_t*)id->wasapi,
                          (int)(sizeof(id->wasapi) / sizeof(id->wasapi[0]))) == 0)
    return 0;
  return 1;
#elif defined(__ANDROID__)
  id->aaudio = (ma_int32)atoi(str);
  return id->aaudio > 0;
#elif defined(__APPLE__)
  snprintf(id->coreaudio, sizeof(id->coreaudio), "%s", str);
  return 1;
#else
  return 0;
#endif
}

static void id_to_str(const ma_device_id* id, char* out, size_t cap) {
  out[0] = 0;
#ifdef _WIN32
  WideCharToMultiByte(CP_UTF8, 0, (const wchar_t*)id->wasapi, -1, out, (int)cap, NULL, NULL);
#elif defined(__ANDROID__)
  snprintf(out, cap, "%d", (int)id->aaudio);
#elif defined(__APPLE__)
  snprintf(out, cap, "%s", id->coreaudio);
#else
  (void)id; (void)cap;
#endif
}

static void notification_cb(const ma_device_notification* n) {
  stream_t* s = (stream_t*)n->pDevice->pUserData;
  if (!s) return;
  if (n->type == ma_device_notification_type_stopped && !s->stopping) {
    s->device_lost = 1;
  }
}

// ---- sender

static void sender_data_cb(ma_device* d, void* out, const void* in, ma_uint32 frames) {
  (void)out;
  stream_t* s = (stream_t*)d->pUserData;
  if (!s || !in) return;
  const int16_t* src = (const int16_t*)in;
  ma_uint32 left = frames;
  while (left > 0) {
    ma_uint32 n = left;
    void* dst;
    if (ma_pcm_rb_acquire_write(&s->rb, &n, &dst) != MA_SUCCESS || n == 0) break;  // full: drop
    memcpy(dst, src, (size_t)n * s->channels * sizeof(int16_t));
    ma_pcm_rb_commit_write(&s->rb, n);
    src += (size_t)n * s->channels;
    left -= n;
  }
}

// ---- receiver

static void receiver_data_cb(ma_device* d, void* out, const void* in, ma_uint32 frames) {
  (void)in;
  stream_t* s = (stream_t*)d->pUserData;
  int16_t* o = (int16_t*)out;
  if (!s || !s->jb) {
    memset(out, 0, (size_t)frames * d->playback.channels * sizeof(int16_t));
    return;
  }
  const int ch = s->channels;

  ma_mutex_lock(&s->jb_lock);
  // Clock drift correction: nudge the playback rate by up to +-0.3 % so the
  // buffer stays near its target instead of slowly over/underflowing.
  if (s->jb->playing) {
    float lvl = (float)jb_level_frames(s->jb);
    s->level_ema = s->level_ema <= 0 ? lvl : s->level_ema * 0.98f + lvl * 0.02f;
    float err = (s->level_ema - (float)(s->jb->target * AVE_FRAME)) / (float)AVE_FRAME;
    int k = 0;
    if (err > 0.5f || err < -0.5f) k = (int)(err * 25.0f);
    if (k > 150) k = 150;
    if (k < -150) k = -150;
    if (k != s->rs_k) {
      s->rs_k = k;
      ma_linear_resampler_set_rate(&s->rs, (ma_uint32)(AVE_RATE + k), AVE_RATE);
    }
  } else {
    s->level_ema = 0;
  }

  ma_uint64 need = 0;
  if (ma_linear_resampler_get_required_input_frame_count(&s->rs, frames, &need) != MA_SUCCESS) need = frames;
  if (need > STAGING_FRAMES) need = STAGING_FRAMES;
  jb_read(s->jb, s->staging, (int)need, now_ms());
  ma_mutex_unlock(&s->jb_lock);

  ma_uint64 fin = need, fout = frames;
  ma_linear_resampler_process_pcm_frames(&s->rs, s->staging, &fin, o, &fout);
  if (fout < frames) memset(o + fout * ch, 0, (size_t)(frames - fout) * ch * sizeof(int16_t));

  apply_volume(o, (size_t)frames * ch, s->volume);
  track_peak(s, o, (size_t)frames * ch);
}

// ---- device open (shared)

static void keeper_cb(ma_device* d, void* out, const void* in, ma_uint32 frames) {
  // Output buffer is pre-silenced by miniaudio: nothing to do.
  (void)d; (void)out; (void)in; (void)frames;
}

// Windows/drivers put an output endpoint to sleep after a while without any
// active stream; loopback capture then stops delivering and audio may be cut
// or delayed when sound resumes. A silent shared-mode stream on the same
// device keeps the endpoint running for as long as we capture it.
static void open_keeper(stream_t* s, const ma_device_id* id) {
  ma_device_config cfg = ma_device_config_init(ma_device_type_playback);
  cfg.playback.format = ma_format_s16;
  cfg.playback.channels = 2;
  cfg.playback.pDeviceID = id;
  cfg.sampleRate = 0;  // device native rate: no resampling work
  cfg.dataCallback = keeper_cb;
  cfg.pUserData = NULL;  // notification_cb ignores it
  cfg.notificationCallback = notification_cb;
  if (ma_device_init(&g_ctx, &cfg, &s->keeper) != MA_SUCCESS) return;
  if (ma_device_start(&s->keeper) != MA_SUCCESS) {
    ma_device_uninit(&s->keeper);
    return;
  }
  s->keeper_inited = 1;
}

// Whether the system default device may stand in for the selected one. On
// macOS system sound comes from a virtual input device, and the default input
// is the real microphone, which must never be sent in its place.
static int default_allowed(const stream_t* s) {
#ifdef __APPLE__
  return !(s->is_sender && s->loopback);
#else
  (void)s;
  return 1;
#endif
}

static int open_device(stream_t* s, int use_selected) {
  ma_device_config cfg;
  ma_device_id id;
  int has_id = use_selected && str_to_id(s->device_id, &id);
  if (!has_id && !default_allowed(s)) {
    set_err("No virtual audio device selected to capture system sound from%s", NULL);
    return 0;
  }
#ifdef __APPLE__
  const int wasapi_loopback = 0;
#else
  const int wasapi_loopback = s->loopback;
#endif

  if (s->is_sender) {
    cfg = ma_device_config_init(wasapi_loopback ? ma_device_type_loopback : ma_device_type_capture);
    cfg.capture.format = ma_format_s16;
    cfg.capture.channels = (ma_uint32)s->channels;
    cfg.capture.pDeviceID = has_id ? &id : NULL;
    cfg.dataCallback = sender_data_cb;
    switch (s->preset) {
      case 1: cfg.aaudio.inputPreset = ma_aaudio_input_preset_voice_communication; break;
      case 2: cfg.aaudio.inputPreset = ma_aaudio_input_preset_unprocessed; break;
      case 3: cfg.aaudio.inputPreset = ma_aaudio_input_preset_voice_recognition; break;
      case 4: cfg.aaudio.inputPreset = ma_aaudio_input_preset_generic; break;
      default: break;
    }
  } else {
    cfg = ma_device_config_init(ma_device_type_playback);
    cfg.playback.format = ma_format_s16;
    cfg.playback.channels = (ma_uint32)s->channels;
    cfg.playback.pDeviceID = has_id ? &id : NULL;
    cfg.dataCallback = receiver_data_cb;
    if (s->usage == 1) {
      cfg.aaudio.usage = ma_aaudio_usage_voice_communication;
      cfg.aaudio.contentType = ma_aaudio_content_type_speech;
    } else {
      cfg.aaudio.usage = ma_aaudio_usage_media;
      cfg.aaudio.contentType = ma_aaudio_content_type_music;
    }
  }
  cfg.sampleRate = AVE_RATE;
  cfg.periodSizeInMilliseconds = 10;
  cfg.performanceProfile = ma_performance_profile_low_latency;
  cfg.notificationCallback = notification_cb;
  cfg.pUserData = s;
  cfg.wasapi.noAutoConvertSRC = MA_FALSE;

  ma_result r = ma_device_init(&g_ctx, &cfg, &s->device);
  if (r != MA_SUCCESS) {
    set_err("Could not open audio device: %s", ma_result_description(r));
    return 0;
  }
  s->device_inited = 1;
  r = ma_device_start(&s->device);
  if (r != MA_SUCCESS) {
    set_err("Could not start audio device: %s", ma_result_description(r));
    s->stopping = 1;
    ma_device_uninit(&s->device);
    s->stopping = 0;
    s->device_inited = 0;
    return 0;
  }
  s->device_lost = 0;
  if (s->is_sender && wasapi_loopback) open_keeper(s, has_id ? &id : NULL);
  return 1;
}

static void close_device(stream_t* s) {
  if (s->keeper_inited) {
    ma_device_uninit(&s->keeper);
    s->keeper_inited = 0;
  }
  if (!s->device_inited) return;
  s->stopping = 1;
  ma_device_uninit(&s->device);
  s->device_inited = 0;
  s->stopping = 0;
}

// Called periodically from the stream thread: re-open a device that died
// (unplugged headset, driver reset, ...). After a few failures fall back to
// the system default device so audio keeps flowing.
static void maybe_reopen(stream_t* s, uint64_t* last_try) {
  if (!s->device_lost) return;
  uint64_t t = now_ms();
  if (t - *last_try < 2000) return;
  *last_try = t;
  close_device(s);
  int use_selected = s->device_failures < 3 || !default_allowed(s);
  if (open_device(s, use_selected)) {
    s->device_failures = 0;
    s->using_fallback = !use_selected && s->device_id[0];
  } else {
    s->device_failures++;
    s->device_lost = 1;
  }
}

static THREAD_RET sender_thread(void* arg) {
  stream_t* s = (stream_t*)arg;
  keep_awake(1);
  uint8_t pkt[PKT_MAX];
  uint32_t seq = 0;
  const int ch = s->channels;
  const size_t payload = (size_t)AVE_FRAME * ch * sizeof(int16_t);
  uint64_t last_data = now_us();
  uint64_t next_silence = 0;
  uint64_t last_reopen = 0;

  while (s->active) {
    maybe_reopen(s, &last_reopen);

    ma_uint32 avail = ma_pcm_rb_available_read(&s->rb);
    // Never let latency pile up on the sending side.
    if (avail > AVE_FRAME * 10) {
      ma_pcm_rb_seek_read(&s->rb, avail - AVE_FRAME * 2);
      avail = AVE_FRAME * 2;
    }

    int send_kind = 0;  // 0 nothing, 1 audio, 2 keep-alive silence
    uint64_t t = now_us();
    if (avail >= AVE_FRAME) {
      int16_t* frame = (int16_t*)(pkt + HDR_SIZE);
      ma_uint32 got = 0;
      while (got < AVE_FRAME) {
        ma_uint32 n = AVE_FRAME - got;
        void* src;
        if (ma_pcm_rb_acquire_read(&s->rb, &n, &src) != MA_SUCCESS || n == 0) break;
        memcpy(frame + (size_t)got * ch, src, (size_t)n * ch * sizeof(int16_t));
        ma_pcm_rb_commit_read(&s->rb, n);
        got += n;
      }
      apply_volume(frame, (size_t)AVE_FRAME * ch, s->volume);
      track_peak(s, frame, (size_t)AVE_FRAME * ch);
      int all_zero = 1;
      for (size_t i = 0; i < (size_t)AVE_FRAME * ch; i++) {
        if (frame[i] != 0) { all_zero = 0; break; }
      }
      send_kind = all_zero ? 2 : 1;
      last_data = t;
      next_silence = 0;
    } else if (t - last_data > 60000) {
      // Capture is idle (WASAPI loopback delivers nothing while no app plays
      // sound). Keep the stream alive with tiny silence packets every 10 ms.
      if (next_silence == 0) next_silence = t;
      if (t >= next_silence) {
        send_kind = 2;
        next_silence += 10000;
        if (t > next_silence + 50000) next_silence = t + 10000;  // fell behind
      }
    }

    if (send_kind) {
      memcpy(pkt, "AVT1", 4);
      put_u32(pkt + 4, seq++);
      pkt[8] = (uint8_t)ch;
      pkt[9] = send_kind == 2 ? 1 : 0;
      pkt[10] = (uint8_t)(AVE_FRAME & 0xff);
      pkt[11] = (uint8_t)(AVE_FRAME >> 8);
      size_t len = HDR_SIZE + (send_kind == 1 ? payload : 0);
      struct sockaddr_in dest;
      ma_mutex_lock(&s->dest_lock);
      dest = s->dest;
      ma_mutex_unlock(&s->dest_lock);
      if (dest.sin_port != 0) {
        sendto(s->sock, (const char*)pkt, (int)len, 0, (struct sockaddr*)&dest, sizeof(dest));
      }
      s->packets++;
      s->bytes += (int64_t)len;
      s->silent = send_kind == 2;
    } else {
      sleep_ms(1);
    }
  }
  keep_awake(0);
  return 0;
}

static THREAD_RET receiver_thread(void* arg) {
  stream_t* s = (stream_t*)arg;
  keep_awake(1);
  uint8_t pkt[PKT_MAX + 64];
  uint64_t last_reopen = 0;
  while (s->active) {
    maybe_reopen(s, &last_reopen);
    struct sockaddr_in from;
    socklen_t fl = sizeof(from);
    int n = (int)recvfrom(s->sock, (char*)pkt, sizeof(pkt), 0, (struct sockaddr*)&from, &fl);
    if (n < HDR_SIZE) continue;  // timeout / error / junk
    if (memcmp(pkt, "AVT1", 4) != 0) continue;
    uint32_t seq = get_u32(pkt + 4);
    int ch = pkt[8];
    int flags = pkt[9];
    int frames = pkt[10] | (pkt[11] << 8);
    if (frames != AVE_FRAME || ch < 1 || ch > AVE_MAX_CH) continue;
    int silent = flags & 1;
    if (!silent && n < HDR_SIZE + frames * ch * 2) continue;

    const int16_t* pcm = NULL;
    int16_t conv[AVE_FRAME * AVE_MAX_CH];
    if (!silent) {
      const int16_t* src = (const int16_t*)(pkt + HDR_SIZE);
      if (ch == s->channels) {
        memcpy(conv, src, (size_t)frames * ch * 2);
      } else if (ch == 2 && s->channels == 1) {
        for (int i = 0; i < frames; i++) conv[i] = (int16_t)(((int)src[2 * i] + src[2 * i + 1]) / 2);
      } else {  // mono -> stereo
        for (int i = 0; i < frames; i++) conv[2 * i] = conv[2 * i + 1] = src[i];
      }
      pcm = conv;
    }
    ma_mutex_lock(&s->jb_lock);
    jb_put(s->jb, seq, pcm, now_ms());
    ma_mutex_unlock(&s->jb_lock);
    s->packets++;
    s->bytes += n;
    s->silent = silent;
  }
  keep_awake(0);
  return 0;
}

// ---------------------------------------------------------------- lifecycle

static void free_stream(stream_t* s) {
  if (!s) return;
  if (s->active) {
    s->active = 0;
    thread_join(s->thread);
  }
  close_device(s);
  if (s->sock != AVE_BADSOCK) sock_close(s->sock);
  if (s->rb_inited) ma_pcm_rb_uninit(&s->rb);
  if (s->rs_inited) ma_linear_resampler_uninit(&s->rs, NULL);
  if (s->is_sender) ma_mutex_uninit(&s->dest_lock);
  else ma_mutex_uninit(&s->jb_lock);
  free(s->jb);
  free(s->staging);
  free(s);
}

static int add_stream(stream_t* s) {
  ma_mutex_lock(&g_lock);
  for (int i = 0; i < AVE_MAX_STREAMS; i++) {
    if (!g_streams[i]) {
      g_streams[i] = s;
      ma_mutex_unlock(&g_lock);
      return i;
    }
  }
  ma_mutex_unlock(&g_lock);
  return -1;
}

static stream_t* get_stream(int32_t h) {
  if (h < 0 || h >= AVE_MAX_STREAMS) return NULL;
  return g_streams[h];
}

static sock_t make_udp(void) {
  sock_t sk = socket(AF_INET, SOCK_DGRAM, IPPROTO_UDP);
  if (sk == AVE_BADSOCK) return sk;
  int buf = 512 * 1024;
  setsockopt(sk, SOL_SOCKET, SO_RCVBUF, (const char*)&buf, sizeof(buf));
  setsockopt(sk, SOL_SOCKET, SO_SNDBUF, (const char*)&buf, sizeof(buf));
  int tos = 0xB8;  // DSCP EF: lets Wi-Fi WMM prioritise the audio
  setsockopt(sk, IPPROTO_IP, IP_TOS, (const char*)&tos, sizeof(tos));
  return sk;
}

static int parse_dest(const char* ip, int port, struct sockaddr_in* out) {
  memset(out, 0, sizeof(*out));
  out->sin_family = AF_INET;
  out->sin_port = htons((uint16_t)port);
  return inet_pton(AF_INET, ip, &out->sin_addr) == 1;
}

FFI_PLUGIN_EXPORT int32_t ave_init(void) {
  if (g_inited) return 0;
#ifdef _WIN32
  WSADATA wsa;
  if (WSAStartup(MAKEWORD(2, 2), &wsa) != 0) {
    set_err("WSAStartup failed%s", NULL);
    return -1;
  }
  timeBeginPeriod(1);
  ma_backend backends[] = {ma_backend_wasapi};
  ma_uint32 nb = 1;
#elif defined(__ANDROID__)
  ma_backend backends[] = {ma_backend_aaudio, ma_backend_opensl};
  ma_uint32 nb = 2;
#else
  ma_backend* backends = NULL;
  ma_uint32 nb = 0;
#endif
  ma_result r = ma_context_init(backends, nb, NULL, &g_ctx);
  if (r != MA_SUCCESS) {
    set_err("Audio context init failed: %s", ma_result_description(r));
    return -2;
  }
  ma_mutex_init(&g_lock);
  g_inited = 1;
  return 0;
}

FFI_PLUGIN_EXPORT const char* ave_last_error(void) { return g_err; }

FFI_PLUGIN_EXPORT void ave_free_string(char* s) { free(s); }

static size_t json_str(char* out, size_t pos, size_t cap, const char* s) {
  if (pos < cap) out[pos] = '"';
  pos++;
  for (; *s; s++) {
    unsigned char c = (unsigned char)*s;
    char esc[8];
    const char* w = NULL;
    if (c == '"') w = "\\\"";
    else if (c == '\\') w = "\\\\";
    else if (c < 0x20) { snprintf(esc, sizeof(esc), "\\u%04x", c); w = esc; }
    if (w) { for (; *w; w++) { if (pos < cap) out[pos] = *w; pos++; } }
    else { if (pos < cap) out[pos] = (char)c; pos++; }
  }
  if (pos < cap) out[pos] = '"';
  pos++;
  return pos;
}

FFI_PLUGIN_EXPORT char* ave_list_devices(int32_t playback) {
  if (!g_inited) ave_init();
  ma_device_info* play;
  ma_device_info* cap;
  ma_uint32 np = 0, nc = 0;
  size_t bufcap = 65536;
  char* out = (char*)malloc(bufcap);
  if (!out) return NULL;
  if (ma_context_get_devices(&g_ctx, &play, &np, &cap, &nc) != MA_SUCCESS) {
    memcpy(out, "[]", 3);
    return out;
  }
  ma_device_info* list = playback ? play : cap;
  ma_uint32 n = playback ? np : nc;
  size_t pos = 0;
  out[pos++] = '[';
  for (ma_uint32 i = 0; i < n; i++) {
    char id[512];
    id_to_str(&list[i].id, id, sizeof(id));
    if (i) out[pos++] = ',';
    pos += (size_t)snprintf(out + pos, bufcap - pos, "{\"id\":");
    pos = json_str(out, pos, bufcap - 64, id);
    pos += (size_t)snprintf(out + pos, bufcap - pos, ",\"name\":");
    pos = json_str(out, pos, bufcap - 64, list[i].name);
    pos += (size_t)snprintf(out + pos, bufcap - pos, ",\"default\":%s}", list[i].isDefault ? "true" : "false");
    if (pos > bufcap - 2048) break;
  }
  out[pos++] = ']';
  out[pos] = 0;
  return out;
}

FFI_PLUGIN_EXPORT int32_t ave_start_sender(const char* device_id, int32_t loopback, int32_t channels,
                                           const char* dest_ip, int32_t dest_port, int32_t input_preset) {
  if (!g_inited && ave_init() != 0) return -10;
  if (channels < 1 || channels > AVE_MAX_CH) channels = 2;
  stream_t* s = (stream_t*)calloc(1, sizeof(stream_t));
  if (!s) return -4;
  s->is_sender = 1;
  s->sock = AVE_BADSOCK;
  s->channels = channels;
  s->loopback = loopback;
  s->preset = input_preset;
  s->volume = 1.0f;
  snprintf(s->device_id, sizeof(s->device_id), "%s", device_id ? device_id : "");
  ma_mutex_init(&s->dest_lock);
  if (!parse_dest(dest_ip ? dest_ip : "", dest_port, &s->dest)) {
    set_err("Invalid destination address %s", dest_ip);
    free_stream(s);
    return -4;
  }
  if (ma_pcm_rb_init(ma_format_s16, (ma_uint32)channels, AVE_RATE, NULL, NULL, &s->rb) != MA_SUCCESS) {
    set_err("Ring buffer allocation failed%s", NULL);
    free_stream(s);
    return -4;
  }
  s->rb_inited = 1;
  s->sock = make_udp();
  if (s->sock == AVE_BADSOCK) {
    set_err("Could not create UDP socket%s", NULL);
    free_stream(s);
    return -2;
  }
  if (!open_device(s, 1)) {
    if (!default_allowed(s) || !open_device(s, 0)) {
      free_stream(s);
      return -3;
    }
    s->using_fallback = s->device_id[0] != 0;
  }
  int h = add_stream(s);
  if (h < 0) {
    set_err("Too many streams%s", NULL);
    free_stream(s);
    return -1;
  }
  s->active = 1;
  if (!thread_start(&s->thread, sender_thread, s)) {
    s->active = 0;
    g_streams[h] = NULL;
    free_stream(s);
    return -5;
  }
  return h;
}

FFI_PLUGIN_EXPORT int32_t ave_start_receiver(const char* device_id, int32_t port, int32_t channels,
                                             int32_t target_ms, int32_t usage) {
  if (!g_inited && ave_init() != 0) return -10;
  if (channels < 1 || channels > AVE_MAX_CH) channels = 2;
  stream_t* s = (stream_t*)calloc(1, sizeof(stream_t));
  if (!s) return -4;
  s->is_sender = 0;
  s->sock = AVE_BADSOCK;
  s->channels = channels;
  s->usage = usage;
  s->volume = 1.0f;
  snprintf(s->device_id, sizeof(s->device_id), "%s", device_id ? device_id : "");
  ma_mutex_init(&s->jb_lock);
  s->jb = (jitter_t*)malloc(sizeof(jitter_t));
  s->staging = (int16_t*)calloc(STAGING_FRAMES * AVE_MAX_CH, sizeof(int16_t));
  if (!s->jb || !s->staging) {
    free_stream(s);
    return -4;
  }
  jb_init(s->jb, channels, (target_ms + 9) / 10);

  ma_linear_resampler_config rc = ma_linear_resampler_config_init(ma_format_s16, (ma_uint32)channels, AVE_RATE, AVE_RATE);
  rc.lpfOrder = 0;
  if (ma_linear_resampler_init(&rc, NULL, &s->rs) != MA_SUCCESS) {
    free_stream(s);
    return -4;
  }
  s->rs_inited = 1;

  s->sock = make_udp();
  if (s->sock == AVE_BADSOCK) {
    set_err("Could not create UDP socket%s", NULL);
    free_stream(s);
    return -2;
  }
  struct sockaddr_in addr;
  memset(&addr, 0, sizeof(addr));
  addr.sin_family = AF_INET;
  addr.sin_addr.s_addr = htonl(INADDR_ANY);
  addr.sin_port = htons((uint16_t)port);
  if (bind(s->sock, (struct sockaddr*)&addr, sizeof(addr)) != 0) {
    set_err("Could not bind UDP port%s", NULL);
    free_stream(s);
    return -2;
  }
  socklen_t al = sizeof(addr);
  getsockname(s->sock, (struct sockaddr*)&addr, &al);
  s->port = ntohs(addr.sin_port);
#ifdef _WIN32
  DWORD tmo = 100;
  setsockopt(s->sock, SOL_SOCKET, SO_RCVTIMEO, (const char*)&tmo, sizeof(tmo));
  // Ignore ICMP "port unreachable" resets that would otherwise make recvfrom fail.
  BOOL no_reset = FALSE;
  DWORD ret = 0;
  WSAIoctl(s->sock, _WSAIOW(IOC_VENDOR, 12), &no_reset, sizeof(no_reset), NULL, 0, &ret, NULL, NULL);
#else
  struct timeval tv = {0, 100000};
  setsockopt(s->sock, SOL_SOCKET, SO_RCVTIMEO, &tv, sizeof(tv));
#endif

  if (!open_device(s, 1)) {
    if (!open_device(s, 0)) {
      free_stream(s);
      return -3;
    }
    s->using_fallback = s->device_id[0] != 0;
  }
  int h = add_stream(s);
  if (h < 0) {
    set_err("Too many streams%s", NULL);
    free_stream(s);
    return -1;
  }
  s->active = 1;
  if (!thread_start(&s->thread, receiver_thread, s)) {
    s->active = 0;
    g_streams[h] = NULL;
    free_stream(s);
    return -5;
  }
  return h;
}

FFI_PLUGIN_EXPORT int32_t ave_set_dest(int32_t h, const char* ip, int32_t port) {
  stream_t* s = get_stream(h);
  if (!s || !s->is_sender) return -1;
  struct sockaddr_in d;
  if (!parse_dest(ip, port, &d)) return -4;
  ma_mutex_lock(&s->dest_lock);
  s->dest = d;
  ma_mutex_unlock(&s->dest_lock);
  return 0;
}

FFI_PLUGIN_EXPORT void ave_set_volume(int32_t h, float v) {
  stream_t* s = get_stream(h);
  if (s) s->volume = v < 0 ? 0 : (v > 4 ? 4 : v);
}

FFI_PLUGIN_EXPORT int32_t ave_get_stats(int32_t h, ave_stats* o) {
  stream_t* s = get_stream(h);
  memset(o, 0, sizeof(*o));
  if (!s) return -1;
  o->running = s->active;
  o->device_ok = s->device_inited && !s->device_lost;
  o->packets = s->packets;
  o->bytes = s->bytes;
  o->level = s->peak;
  s->peak = 0;
  o->silent = s->silent;
  o->port = s->port;
  o->using_fallback = s->using_fallback;
  if (!s->is_sender && s->jb) {
    ma_mutex_lock(&s->jb_lock);
    o->lost = s->jb->lost;
    o->late = s->jb->late;
    o->underruns = s->jb->underruns;
    o->buffered_ms = jb_level_frames(s->jb) * 1000 / AVE_RATE;
    o->target_ms = s->jb->target * AVE_FRAME * 1000 / AVE_RATE;
    o->ms_since_packet = s->jb->packets ? (int32_t)(now_ms() - s->jb->last_packet_ms) : -1;
    ma_mutex_unlock(&s->jb_lock);
  }
  return 0;
}

FFI_PLUGIN_EXPORT void ave_stop(int32_t h) {
  if (h < 0 || h >= AVE_MAX_STREAMS || !g_inited) return;
  ma_mutex_lock(&g_lock);
  stream_t* s = g_streams[h];
  g_streams[h] = NULL;
  ma_mutex_unlock(&g_lock);
  free_stream(s);
}

FFI_PLUGIN_EXPORT void ave_stop_all(void) {
  for (int i = 0; i < AVE_MAX_STREAMS; i++) ave_stop(i);
}

// AudioVibeThrough native audio engine.
//
// All real-time audio (capture, UDP transport, jitter buffering, playback)
// happens in native threads. Dart only starts/stops streams and polls stats.
#ifndef AVE_ENGINE_H
#define AVE_ENGINE_H

#include <stdint.h>

#if _WIN32
#define FFI_PLUGIN_EXPORT __declspec(dllexport)
#else
#define FFI_PLUGIN_EXPORT __attribute__((visibility("default"))) __attribute__((used))
#endif

#ifdef __cplusplus
extern "C" {
#endif

typedef struct {
  int64_t packets;      // packets sent / received
  int64_t lost;         // receiver: packets never arrived (concealed)
  int64_t late;         // receiver: packets arrived after their play time
  int64_t underruns;    // receiver: times the buffer ran dry and re-buffered
  int64_t bytes;        // bytes sent / received
  float level;          // peak level 0..1 since last ave_get_stats call
  int32_t running;      // 1 while the stream exists
  int32_t device_ok;    // 0 while the audio device is lost / being re-opened
  int32_t buffered_ms;  // receiver: current jitter buffer fill
  int32_t target_ms;    // receiver: current (adaptive) jitter buffer target
  int32_t silent;       // 1 if the last packet was silence
  int32_t port;         // receiver: bound UDP port
  int32_t ms_since_packet; // receiver: ms since last packet arrived
  int32_t using_fallback;  // 1 if the chosen device failed and the default is used
} ave_stats;

// Must be called once before anything else. Returns 0 on success.
FFI_PLUGIN_EXPORT int32_t ave_init(void);

// JSON array of {"id","name","default"}. playback=1 lists outputs, 0 inputs.
// Free with ave_free_string.
FFI_PLUGIN_EXPORT char* ave_list_devices(int32_t playback);
FFI_PLUGIN_EXPORT void ave_free_string(char* s);

// Last error message (thread-local-ish, valid until next call).
FFI_PLUGIN_EXPORT const char* ave_last_error(void);

// Capture from a device and stream it to dest_ip:dest_port. device_id "" =
// default device. loopback=1 captures system sound: on Windows device_id is a
// playback device; on macOS, which has no loopback, it must be the input side
// of a virtual device (BlackHole, VB-Cable) and there is no default.
// input_preset (Android only): 0 default, 1 voice communication (AEC/NS),
// 2 unprocessed, 3 voice recognition, 4 generic.
// Returns a handle >= 0 or a negative error.
FFI_PLUGIN_EXPORT int32_t ave_start_sender(const char* device_id, int32_t loopback,
                                           int32_t channels, const char* dest_ip,
                                           int32_t dest_port, int32_t input_preset);

// Listen on UDP port (0 = any free port) and play to a device.
// usage (Android only): 0 media, 1 voice communication.
FFI_PLUGIN_EXPORT int32_t ave_start_receiver(const char* device_id, int32_t port,
                                             int32_t channels, int32_t target_ms,
                                             int32_t usage);

FFI_PLUGIN_EXPORT int32_t ave_set_dest(int32_t handle, const char* dest_ip, int32_t dest_port);
FFI_PLUGIN_EXPORT void ave_set_volume(int32_t handle, float volume);
FFI_PLUGIN_EXPORT int32_t ave_get_stats(int32_t handle, ave_stats* out);
FFI_PLUGIN_EXPORT void ave_stop(int32_t handle);
FFI_PLUGIN_EXPORT void ave_stop_all(void);

#ifdef __cplusplus
}
#endif

#endif

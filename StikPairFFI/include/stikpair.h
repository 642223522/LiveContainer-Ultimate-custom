// Forked from idevice's ffi/src/pairable_host.rs with the mDNS advertising moved
// to the Swift side (NetService) to avoid the iOS multicast entitlement.
#ifndef STIKPAIR_H
#define STIKPAIR_H

#include <stddef.h>
#include <stdint.h>

#ifdef __cplusplus
extern "C" {
#endif

typedef void (*StikPairReadyCb)(void *ctx,
                                const char *service_id,
                                uint16_t port,
                                const char *const *txt_keys,
                                const char *const *txt_vals,
                                size_t txt_count);

typedef void (*StikPairPinCb)(const char *pin, void *ctx);
typedef void (*StikPairAppleTvPinCb)(void *ctx);

typedef struct StikPairAppleTvSession StikPairAppleTvSession;

typedef struct {
    char *error;
    char *device_name;
    char *device_model;
    char *device_udid;
    char *pairing_file_path;
    char *host_alt_irk_hex;
} StikPairResult;

int32_t stikpair_run_host(const char *bind_addr,
                          uint16_t port,
                          const char *name,
                          const char *model,
                          const char *out_path,
                          StikPairReadyCb ready_cb,
                          StikPairPinCb pin_cb,
                          void *ctx,
                          StikPairResult *out);

void stikpair_cancel_host(void);

StikPairAppleTvSession *stikpair_apple_tv_session_new(void);

int32_t stikpair_apple_tv_session_run(StikPairAppleTvSession *session,
                                      const char *host,
                                      uint16_t port,
                                      const char *name,
                                      const char *out_path,
                                      StikPairAppleTvPinCb pin_cb,
                                      void *ctx,
                                      StikPairResult *out);

int32_t stikpair_apple_tv_session_submit_pin(StikPairAppleTvSession *session,
                                             const char *pin);

void stikpair_apple_tv_session_cancel(StikPairAppleTvSession *session);
void stikpair_apple_tv_session_free(StikPairAppleTvSession *session);

void stikpair_result_free(StikPairResult *r);

typedef void (*StikPairProgressCb)(void *ctx, uint64_t percent);

/* Custom V18 classic-pairing direct lockdownd (::ffff:<ipv4>:62078). */
int32_t stikpair_direct_check(const char *host_ipv4,
                              const char *pairing_path,
                              char **out_version,
                              char **out_error);
int32_t stikpair_direct_install(const char *host_ipv4,
                                const char *pairing_path,
                                const char *ipa_path,
                                StikPairProgressCb progress_cb,
                                void *ctx,
                                char **out_error);
void stikpair_string_free(char *s);



/* V28: persistent RSD tunnel session over RemotePairing.
   All calls block; call off the main thread. Strings returned via
   out_* are freed with stikpair_string_free. */
typedef struct StikRsdSession StikRsdSession;

StikRsdSession *stikrsd_connect(const char *host,
                                uint16_t port,
                                const uint8_t *pairing_bytes,
                                size_t pairing_len,
                                const char *hostname,
                                char **out_services,
                                char **out_error);
int32_t stikrsd_status(StikRsdSession *session,
                       char **out_services,
                       char **out_version,
                       char **out_error);
int32_t stikrsd_mount_ddi(StikRsdSession *session,
                          const char *image_path,
                          const char *trustcache_path,
                          const char *manifest_path,
                          char **out_info,
                          char **out_error);
int32_t stikrsd_debug_send(StikRsdSession *session,
                           const char *command,
                           char **out_response,
                           char **out_error);
int32_t stikrsd_prepare_memory(StikRsdSession *session,
                               uint64_t addr,
                               uint64_t size,
                               char **out_response,
                               char **out_error);
void stikrsd_close(StikRsdSession *session);

#ifdef __cplusplus
}
#endif

#endif // STIKPAIR_H

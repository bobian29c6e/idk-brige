#pragma once

#include <stdbool.h>
#include <stddef.h>
#include <stdint.h>

#ifdef __cplusplus
extern "C" {
#endif

#define OTAKULINK_BRIDGE_STALE_MS 10000u
#define OTAKULINK_BRIDGE_SETUP_MS 60000u
// Temporary isolated-AP address experiment; not a production network default.
#define OTAKULINK_SETUP_IP "198.19.0.1"
#define OTAKULINK_SETUP_URL "http://" OTAKULINK_SETUP_IP "/"
#define OTAKULINK_GIF_MAX_BYTES (512u * 1024u)
#define OTAKULINK_GIF_WIDTH 120u
#define OTAKULINK_GIF_HEIGHT 120u
#define OTAKULINK_SPRITE_MAGIC "OTKSPR1\0"
#define OTAKULINK_SPRITE_MAGIC_SIZE 8u
#define OTAKULINK_SPRITE_HEADER_SIZE 16u
#define OTAKULINK_SPRITE_WIDTH 120u
#define OTAKULINK_SPRITE_HEIGHT 120u
#define OTAKULINK_SPRITE_BYTES_PER_PIXEL 2u
#define OTAKULINK_SPRITE_MAX_FRAMES 8u
#define OTAKULINK_SPRITE_MAX_BYTES \
    (OTAKULINK_SPRITE_HEADER_SIZE + OTAKULINK_SPRITE_WIDTH * OTAKULINK_SPRITE_HEIGHT * \
     OTAKULINK_SPRITE_BYTES_PER_PIXEL * OTAKULINK_SPRITE_MAX_FRAMES)
#define OTAKULINK_WIFI_RETRY_LIMIT 8u
#define OTAKULINK_WIFI_CREDENTIAL_RETRY_LIMIT 3u

typedef enum {
    OTAKULINK_WIFI_ACTION_WAIT = 0,
    OTAKULINK_WIFI_ACTION_RETRY,
    OTAKULINK_WIFI_ACTION_START_SETUP,
} otakulink_wifi_action_t;

typedef enum {
    OTAKULINK_MODE_CODEX = 0,
} otakulink_display_mode_t;


typedef enum {
    OTAKULINK_GIF_OK = 0,
    OTAKULINK_GIF_BAD_HEADER,
    OTAKULINK_GIF_BAD_DIMENSIONS,
    OTAKULINK_GIF_TOO_LARGE,
} otakulink_gif_result_t;

typedef struct {
    uint16_t width;
    uint16_t height;
    uint8_t frame_count;
    uint16_t frame_delay_ms;
    size_t frame_bytes;
    const uint8_t *pixel_data;
} otakulink_sprite_frames_info_t;

typedef struct {
    int16_t x1;
    int16_t y1;
    int16_t x2;
    int16_t y2;
} otakulink_rect_t;

bool otakulink_display_mode_parse(const char *value, otakulink_display_mode_t *out);
const char *otakulink_display_mode_name(otakulink_display_mode_t mode);
bool otakulink_bridge_connecting(bool configured, bool has_update, uint32_t failures,
                                 const char *error);
bool otakulink_bridge_is_stale(uint32_t now_ms, uint32_t last_update_ms, bool has_update);
uint32_t otakulink_bridge_setup_remaining(uint32_t now_ms, uint32_t since_ms);
bool otakulink_bridge_host_valid(const char *host);
bool otakulink_url_decode(char *value);
bool otakulink_wifi_credentials_valid(const char *ssid, const char *password);
bool otakulink_wifi_should_provision(unsigned disconnect_count);
otakulink_wifi_action_t otakulink_wifi_disconnect_action(bool provisioning,
                                                          bool applying_credentials,
                                                          unsigned disconnect_count);
double otakulink_effective_quota_pct(double primary_pct, double weekly_pct);
double otakulink_remaining_quota_pct(double used_pct);
bool otakulink_rect_include(otakulink_rect_t *dirty, bool *has_dirty,
                            const otakulink_rect_t *area,
                            int16_t width, int16_t height);
const char *otakulink_format_token_count(char *out, size_t size, int tokens);
size_t otakulink_dns_build_a_reply(const uint8_t *query, size_t query_size,
                                   uint8_t *reply, size_t reply_size,
                                   const uint8_t ipv4[4]);
otakulink_gif_result_t otakulink_gif_validate(const uint8_t *data,
                                               size_t size,
                                               uint16_t *width,
                                               uint16_t *height);
bool otakulink_sprite_frames_validate(const uint8_t *data, size_t size,
                                      otakulink_sprite_frames_info_t *info);
bool otakulink_multipart_gif_extract(const uint8_t *body,
                                     size_t body_size,
                                     const char *boundary,
                                     const uint8_t **payload,
                                     size_t *payload_size);

#ifdef __cplusplus
}
#endif

#pragma once

#include <stdbool.h>
#include <stddef.h>
#include <stdint.h>

#ifdef __cplusplus
extern "C" {
#endif

#define OTAKULINK_BRIDGE_STALE_MS 10000u
#define OTAKULINK_BRIDGE_SETUP_DELAY_MS 60000u
#define OTAKULINK_HTTP_MAX_OPEN_SOCKETS 4u
#define OTAKULINK_WIFI_RECONFIGURE_DELAY_MS 2000u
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

typedef enum {
    OTAKULINK_MODE_CODEX = 0,
    OTAKULINK_MODE_NET,
    OTAKULINK_MODE_MUSIC,
} otakulink_display_mode_t;

typedef struct {
    otakulink_display_mode_t mode;
    char bridge[64];
    uint32_t last_update_ms;
    bool has_update;
    bool has_artwork;
    int artwork_rev;
    int text_rev;
} otakulink_music_asset_state_t;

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

typedef struct {
    unsigned consecutive_failures;
} otakulink_bridge_poll_health_t;

bool otakulink_display_mode_parse(const char *value, otakulink_display_mode_t *out);
const char *otakulink_display_mode_name(otakulink_display_mode_t mode);
bool otakulink_bridge_is_stale(uint32_t now_ms, uint32_t last_update_ms, bool has_update);
unsigned otakulink_bridge_poll_record(otakulink_bridge_poll_health_t *health, bool success);
uint32_t otakulink_bridge_setup_seconds_remaining(uint32_t offline_since_ms,
                                                   uint32_t now_ms);
bool otakulink_bridge_host_valid(const char *host);
bool otakulink_url_decode(char *value);
bool otakulink_wifi_credentials_valid(const char *ssid, const char *password);
bool otakulink_wifi_should_provision(unsigned disconnect_count);
double otakulink_effective_quota_pct(double primary_pct, double weekly_pct);
double otakulink_remaining_quota_pct(double used_pct);
size_t otakulink_net_fresh_sample_count(int64_t previous_seq, int64_t current_seq,
                                        size_t tail_count);
uint32_t otakulink_bridge_poll_delay_ms(otakulink_display_mode_t mode);
bool otakulink_music_prefetch_enabled(bool connected, const char *bridge,
                                      uint32_t now_ms, uint32_t last_update_ms,
                                      bool has_update);
bool otakulink_rect_include(otakulink_rect_t *dirty, bool *has_dirty,
                            const otakulink_rect_t *area,
                            int16_t width, int16_t height);
bool otakulink_rgb565_rle_decode(const uint8_t *encoded, size_t encoded_size,
                                 uint8_t *output, size_t output_size);
const char *otakulink_format_token_count(char *out, size_t size, int tokens);
const char *otakulink_format_media_time(char *out, size_t size, int seconds);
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

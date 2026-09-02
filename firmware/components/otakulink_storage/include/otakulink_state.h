#pragma once

#include "esp_err.h"
#include "otakulink_core.h"

#include <stdbool.h>
#include <stddef.h>
#include <stdint.h>

#ifdef __cplusplus
extern "C" {
#endif

#define OTAKULINK_NET_TAIL_MAX 120

typedef struct {
    char status[16];
    int tokens_today;
    int session_min;
    double primary_pct;
    int primary_reset_min;
    double weekly_pct;
    int weekly_reset_min;
    bool needs_input;
} otakulink_agent_state_t;

typedef struct {
    otakulink_display_mode_t mode;
    int brightness;
    char bridge[64];
    uint32_t last_update_ms;
    bool has_update;
    uint32_t sprite_rev;
    bool claude_custom;
    bool codex_custom;
    otakulink_agent_state_t claude;
    otakulink_agent_state_t codex;
    int64_t net_rx_bps;
    int64_t net_tx_bps;
    int net_cpu_pct;
    int net_mem_pct;
    int64_t net_seq;
    size_t net_sample_count;
    int64_t net_rx_samples[OTAKULINK_NET_TAIL_MAX];
    int64_t net_tx_samples[OTAKULINK_NET_TAIL_MAX];
    char music_title[128];
    char music_artist[128];
    int music_elapsed;
    int music_duration;
    bool music_playing;
    bool music_has_artwork;
    int music_artwork_rev;
    int music_text_rev;
} otakulink_state_snapshot_t;

esp_err_t otakulink_state_init(void);
void otakulink_state_get(otakulink_state_snapshot_t *out);
void otakulink_state_get_music_assets(otakulink_music_asset_state_t *out);
esp_err_t otakulink_state_set_mode(otakulink_display_mode_t mode);
esp_err_t otakulink_state_set_brightness(int brightness);
esp_err_t otakulink_state_set_bridge(const char *host);
void otakulink_state_update_agents(const otakulink_agent_state_t *claude,
                                   const otakulink_agent_state_t *codex,
                                   uint32_t now_ms);
void otakulink_state_update_net(int64_t rx_bps, int64_t tx_bps, int cpu_pct, int mem_pct,
                                int64_t seq, const int64_t *rx_samples,
                                const int64_t *tx_samples, size_t sample_count,
                                uint32_t now_ms);
void otakulink_state_update_music(const char *title, const char *artist,
                                  int elapsed, int duration, bool playing,
                                  bool has_artwork, int artwork_rev, int text_rev,
                                  uint32_t now_ms);
void otakulink_state_set_custom_sprite(bool claude, bool custom);

#ifdef __cplusplus
}
#endif

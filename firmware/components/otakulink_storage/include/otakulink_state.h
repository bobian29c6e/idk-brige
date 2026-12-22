#pragma once

#include "esp_err.h"
#include "otakulink_core.h"

#include <stdbool.h>
#include <stddef.h>
#include <stdint.h>

#ifdef __cplusplus
extern "C" {
#endif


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
    uint32_t bridge_generation;
    char bridge_error[24];
    uint32_t bridge_failures;
    uint32_t bridge_elapsed_ms;
    uint32_t bridge_polls;
    uint32_t bridge_poll_errors;
    uint32_t bridge_wake_late_ms;
    uint32_t bridge_max_wake_late_ms;
    uint32_t last_update_ms;
    bool has_update;
    uint32_t sprite_rev;
    bool codex_custom;
    otakulink_agent_state_t codex;
} otakulink_state_snapshot_t;

esp_err_t otakulink_state_init(void);
void otakulink_state_get(otakulink_state_snapshot_t *out);
esp_err_t otakulink_state_set_mode(otakulink_display_mode_t mode);
esp_err_t otakulink_state_set_brightness(int brightness);
esp_err_t otakulink_state_set_bridge(const char *host);
bool otakulink_state_finish_poll(uint32_t generation, const otakulink_agent_state_t *codex,
                                 const char *error, uint32_t now_ms, uint32_t elapsed_ms,
                                 uint32_t wake_late_ms);
void otakulink_state_set_custom_sprite(bool custom);

#ifdef __cplusplus
}
#endif

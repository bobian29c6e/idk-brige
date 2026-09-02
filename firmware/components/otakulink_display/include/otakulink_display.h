#pragma once

#include "esp_err.h"

#include <stdbool.h>
#include <stddef.h>
#include <stdint.h>

#ifdef __cplusplus
extern "C" {
#endif

#define OTAKULINK_LCD_WIDTH 480
#define OTAKULINK_LCD_HEIGHT 272

esp_err_t otakulink_display_init(void);
esp_err_t otakulink_display_start_scene(void);
void otakulink_display_show_boot(const char *status, const char *detail);
void otakulink_display_set_bridge_setup_deadline(bool visible, uint32_t deadline_ms);
void otakulink_display_set_network(const char *ssid, const char *ip, int rssi);
esp_err_t otakulink_display_set_brightness(int level);
esp_err_t otakulink_display_set_music_cover(const uint8_t *rgb565, size_t size);
esp_err_t otakulink_display_set_music_text(const uint8_t *rgb565, size_t size);

#ifdef __cplusplus
}
#endif

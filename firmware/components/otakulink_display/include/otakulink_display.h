#pragma once

#include "esp_err.h"

#include <stddef.h>
#include <stdint.h>
#include <stdbool.h>

#ifdef __cplusplus
extern "C" {
#endif

#define OTAKULINK_LCD_WIDTH 480
#define OTAKULINK_LCD_HEIGHT 272

esp_err_t otakulink_display_prepare_boot(void);
esp_err_t otakulink_display_init(void);
esp_err_t otakulink_display_start_scene(void);
void otakulink_display_show_boot(const char *status, const char *detail);
void otakulink_display_set_network(const char *ssid, const char *ip, int rssi);
void otakulink_display_set_recovery(uint32_t seconds, bool hotspot_active);
esp_err_t otakulink_display_set_brightness(int level);

#ifdef __cplusplus
}
#endif

#pragma once

#include "esp_err.h"

#include <stdbool.h>
#include <stddef.h>
#include <stdint.h>

#ifdef __cplusplus
extern "C" {
#endif

esp_err_t otakulink_sprite_init(void);
const char *otakulink_sprite_path(void);
const char *otakulink_sprite_frames_path(void);
bool otakulink_sprite_exists(void);
bool otakulink_sprite_frames_exist(void);
esp_err_t otakulink_sprite_save(const uint8_t *data, size_t size);
esp_err_t otakulink_sprite_frames_save(const uint8_t *data, size_t size);
esp_err_t otakulink_sprite_reset(void);

#ifdef __cplusplus
}
#endif

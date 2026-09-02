#pragma once

#include "esp_err.h"

#include <stdbool.h>
#include <stddef.h>
#include <stdint.h>

#ifdef __cplusplus
extern "C" {
#endif

esp_err_t otakulink_sprite_init(void);
const char *otakulink_sprite_path(bool claude);
const char *otakulink_sprite_frames_path(bool claude);
bool otakulink_sprite_exists(bool claude);
bool otakulink_sprite_frames_exist(bool claude);
esp_err_t otakulink_sprite_save(bool claude, const uint8_t *data, size_t size);
esp_err_t otakulink_sprite_frames_save(bool claude, const uint8_t *data, size_t size);
esp_err_t otakulink_sprite_reset(bool claude);

#ifdef __cplusplus
}
#endif

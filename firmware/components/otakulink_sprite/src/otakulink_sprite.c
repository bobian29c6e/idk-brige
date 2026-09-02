#include "otakulink_sprite.h"

#include "esp_littlefs.h"
#include "esp_log.h"
#include "otakulink_core.h"
#include "otakulink_state.h"

#include <errno.h>
#include <stdio.h>
#include <string.h>
#include <unistd.h>

#define LITTLEFS_BASE "/littlefs"

static const char *TAG = "OTAKULINK_SPRITE";
static const char *CODEX_PATH = LITTLEFS_BASE "/codex.gif";
static const char *CODEX_TEMP = LITTLEFS_BASE "/codex.tmp";
static const char *CODEX_FRAMES_PATH = LITTLEFS_BASE "/codex.spr";
static const char *CODEX_FRAMES_TEMP = LITTLEFS_BASE "/codex.spr.tmp";

const char *otakulink_sprite_path(void)
{
    return CODEX_PATH;
}

const char *otakulink_sprite_frames_path(void)
{
    return CODEX_FRAMES_PATH;
}

static bool file_exists(const char *path)
{
    FILE *file = fopen(path, "rb");
    if (file == NULL) {
        return false;
    }
    fclose(file);
    return true;
}

bool otakulink_sprite_exists(void)
{
    return file_exists(otakulink_sprite_path());
}

bool otakulink_sprite_frames_exist(void)
{
    return file_exists(otakulink_sprite_frames_path());
}

esp_err_t otakulink_sprite_init(void)
{
    const esp_vfs_littlefs_conf_t config = {
        .base_path = LITTLEFS_BASE,
        .partition_label = "littlefs",
        .format_if_mount_failed = true,
        .dont_mount = false,
    };
    esp_err_t err = esp_vfs_littlefs_register(&config);
    if (err != ESP_OK) {
        ESP_LOGE(TAG, "LittleFS 挂载失败: %s", esp_err_to_name(err));
        return err;
    }

    size_t total = 0;
    size_t used = 0;
    if (esp_littlefs_info("littlefs", &total, &used) == ESP_OK) {
        ESP_LOGI(TAG, "LittleFS 已挂载 total=%u used=%u", (unsigned)total, (unsigned)used);
    }
    otakulink_state_set_custom_sprite(otakulink_sprite_exists() ||
                                      otakulink_sprite_frames_exist());
    return ESP_OK;
}

esp_err_t otakulink_sprite_frames_save(const uint8_t *data, size_t size)
{
    if (!otakulink_sprite_frames_validate(data, size, NULL)) {
        return ESP_ERR_INVALID_ARG;
    }
    const char *temporary = CODEX_FRAMES_TEMP;
    const char *target = otakulink_sprite_frames_path();
    FILE *file = fopen(temporary, "wb");
    if (file == NULL) {
        return ESP_FAIL;
    }
    bool written = fwrite(data, 1, size, file) == size;
    bool flushed = fflush(file) == 0 && fsync(fileno(file)) == 0;
    fclose(file);
    if (!written || !flushed || rename(temporary, target) != 0) {
        unlink(temporary);
        return ESP_FAIL;
    }
    otakulink_state_set_custom_sprite(true);
    ESP_LOGI(TAG, "Codex RGB565 帧包已保存 size=%u", (unsigned)size);
    return ESP_OK;
}

esp_err_t otakulink_sprite_save(const uint8_t *data, size_t size)
{
    if (otakulink_gif_validate(data, size, NULL, NULL) != OTAKULINK_GIF_OK) {
        return ESP_ERR_INVALID_ARG;
    }

    const char *temporary = CODEX_TEMP;
    const char *target = otakulink_sprite_path();
    FILE *file = fopen(temporary, "wb");
    if (file == NULL) {
        ESP_LOGE(TAG, "无法创建临时桌宠文件 errno=%d", errno);
        return ESP_FAIL;
    }
    bool written = fwrite(data, 1, size, file) == size;
    bool flushed = fflush(file) == 0 && fsync(fileno(file)) == 0;
    fclose(file);
    if (!written || !flushed) {
        unlink(temporary);
        return ESP_FAIL;
    }
    if (rename(temporary, target) != 0) {
        unlink(temporary);
        ESP_LOGE(TAG, "替换桌宠文件失败 errno=%d", errno);
        return ESP_FAIL;
    }
    otakulink_state_set_custom_sprite(true);
    ESP_LOGI(TAG, "Codex 桌宠已保存 size=%u", (unsigned)size);
    return ESP_OK;
}

esp_err_t otakulink_sprite_reset(void)
{
    const char *path = otakulink_sprite_path();
    if (unlink(path) != 0 && errno != ENOENT) {
        return ESP_FAIL;
    }
    path = otakulink_sprite_frames_path();
    if (unlink(path) != 0 && errno != ENOENT) {
        return ESP_FAIL;
    }
    otakulink_state_set_custom_sprite(false);
    ESP_LOGI(TAG, "Codex 桌宠已恢复默认");
    return ESP_OK;
}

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
static const char *CLAUDE_PATH = LITTLEFS_BASE "/claude.gif";
static const char *CODEX_PATH = LITTLEFS_BASE "/codex.gif";
static const char *CLAUDE_TEMP = LITTLEFS_BASE "/claude.tmp";
static const char *CODEX_TEMP = LITTLEFS_BASE "/codex.tmp";
static const char *CLAUDE_FRAMES_PATH = LITTLEFS_BASE "/claude.spr";
static const char *CODEX_FRAMES_PATH = LITTLEFS_BASE "/codex.spr";
static const char *CLAUDE_FRAMES_TEMP = LITTLEFS_BASE "/claude.spr.tmp";
static const char *CODEX_FRAMES_TEMP = LITTLEFS_BASE "/codex.spr.tmp";

const char *otakulink_sprite_path(bool claude)
{
    return claude ? CLAUDE_PATH : CODEX_PATH;
}

const char *otakulink_sprite_frames_path(bool claude)
{
    return claude ? CLAUDE_FRAMES_PATH : CODEX_FRAMES_PATH;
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

bool otakulink_sprite_exists(bool claude)
{
    return file_exists(otakulink_sprite_path(claude));
}

bool otakulink_sprite_frames_exist(bool claude)
{
    return file_exists(otakulink_sprite_frames_path(claude));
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
    otakulink_state_set_custom_sprite(true, otakulink_sprite_exists(true) ||
                                            otakulink_sprite_frames_exist(true));
    otakulink_state_set_custom_sprite(false, otakulink_sprite_exists(false) ||
                                             otakulink_sprite_frames_exist(false));
    return ESP_OK;
}

esp_err_t otakulink_sprite_frames_save(bool claude, const uint8_t *data, size_t size)
{
    if (!otakulink_sprite_frames_validate(data, size, NULL)) {
        return ESP_ERR_INVALID_ARG;
    }
    const char *temporary = claude ? CLAUDE_FRAMES_TEMP : CODEX_FRAMES_TEMP;
    const char *target = otakulink_sprite_frames_path(claude);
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
    otakulink_state_set_custom_sprite(claude, true);
    ESP_LOGI(TAG, "%s RGB565 帧包已保存 size=%u", claude ? "Claude" : "Codex",
             (unsigned)size);
    return ESP_OK;
}

esp_err_t otakulink_sprite_save(bool claude, const uint8_t *data, size_t size)
{
    if (otakulink_gif_validate(data, size, NULL, NULL) != OTAKULINK_GIF_OK) {
        return ESP_ERR_INVALID_ARG;
    }

    const char *temporary = claude ? CLAUDE_TEMP : CODEX_TEMP;
    const char *target = otakulink_sprite_path(claude);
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
    otakulink_state_set_custom_sprite(claude, true);
    ESP_LOGI(TAG, "%s 桌宠已保存 size=%u", claude ? "Claude" : "Codex", (unsigned)size);
    return ESP_OK;
}

esp_err_t otakulink_sprite_reset(bool claude)
{
    const char *path = otakulink_sprite_path(claude);
    if (unlink(path) != 0 && errno != ENOENT) {
        return ESP_FAIL;
    }
    path = otakulink_sprite_frames_path(claude);
    if (unlink(path) != 0 && errno != ENOENT) {
        return ESP_FAIL;
    }
    otakulink_state_set_custom_sprite(claude, false);
    ESP_LOGI(TAG, "%s 桌宠已恢复默认", claude ? "Claude" : "Codex");
    return ESP_OK;
}

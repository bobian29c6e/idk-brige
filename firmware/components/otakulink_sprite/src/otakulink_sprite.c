#include "otakulink_sprite.h"

#include "esp_littlefs.h"
#include "esp_log.h"
#include "otakulink_core.h"
#include "otakulink_state.h"

#include "esp_vfs_fat.h"
#include "nvs.h"
#include <sys/stat.h>
#include <errno.h>
#include <stdio.h>
#include <string.h>
#include <unistd.h>

#define LITTLEFS_BASE "/littlefs"

static const char *TAG = "OTAKULINK_SPRITE";
#define PET_DIR "/sdcard/otakulink-pets"
static const char *const paths[2][3] = {
    {LITTLEFS_BASE "/codex.gif", PET_DIR "/a.gif", PET_DIR "/b.gif"},
    {LITTLEFS_BASE "/codex.spr", PET_DIR "/a.spr", PET_DIR "/b.spr"}
};
static const char *const keys[] = {"gif", "spr"};
static _Atomic uint8_t slot[2];
static nvs_handle_t store;

const char *otakulink_sprite_path(void) { return paths[0][slot[0]]; }
const char *otakulink_sprite_frames_path(void) { return paths[1][slot[1]]; }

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
        .format_if_mount_failed = false,
        .dont_mount = false,
    };
    esp_err_t err = esp_vfs_littlefs_register(&config);
    if (err != ESP_OK) {
        ESP_LOGE(TAG, "LittleFS 挂载失败: %s", esp_err_to_name(err));
        // Keep the built-in robot and SD fallback available.
    }

    ESP_ERROR_CHECK(nvs_open("pet_store", NVS_READWRITE, &store));
    for (int i = 0; i < 2; i++) {
        uint8_t index = 0;
        if (nvs_get_u8(store, keys[i], &index) == ESP_OK && index < 3) slot[i] = index;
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

static esp_err_t select_file(int kind, uint8_t index)
{
    if (nvs_set_u8(store, keys[kind], index) != ESP_OK || nvs_commit(store) != ESP_OK)
        return ESP_FAIL;
    slot[kind] = index;
    return ESP_OK;
}

// Free space already excludes both live assets. Stage exactly one new copy.
static esp_err_t save_file(int kind, const uint8_t *data, size_t size)
{
    size_t total, used;
    uint8_t old = slot[kind], next = 0;
    const char *tmp = LITTLEFS_BASE "/pet.tmp";
    unlink(tmp);
    if (esp_littlefs_info("littlefs", &total, &used) != ESP_OK ||
        total < used + size + 16384) {
        uint64_t capacity, available;
        next = old == 1 ? 2 : 1;
        tmp = paths[kind][next];
        if (mkdir(PET_DIR, 0755) && errno != EEXIST) return ESP_ERR_NO_MEM;
        unlink(tmp);
        if (esp_vfs_fat_info("/sdcard", &capacity, &available) != ESP_OK ||
            available < size + 65536) return ESP_ERR_NO_MEM;
    }

    FILE *file = fopen(tmp, "wb");
    if (!file) return ESP_FAIL;
    bool ok = fwrite(data, 1, size, file) == size && !fflush(file) && !fsync(fileno(file));
    if (fclose(file)) ok = false;
    file = ok ? fopen(tmp, "rb") : NULL;
    if (!file) ok = false;
    uint8_t buf[512];
    for (size_t at = 0; ok && at < size; at += sizeof(buf)) {
        size_t n = size-at < sizeof(buf) ? size-at : sizeof(buf);
        ok = fread(buf, 1, n, file) == n && !memcmp(data+at, buf, n);
    }
    if (file) fclose(file);
    if (!ok || (!next && rename(tmp, paths[kind][0]))) {
        unlink(tmp);
        return ESP_FAIL;
    }
    if (old != next) {
        if (select_file(kind, next) != ESP_OK) return ESP_FAIL;
        unlink(paths[kind][old]);
    }
    otakulink_state_set_custom_sprite(true);
    return ESP_OK;
}

esp_err_t otakulink_sprite_frames_save(const uint8_t *data, size_t size)
{
    if (!otakulink_sprite_frames_validate(data, size, NULL)) return ESP_ERR_INVALID_ARG;
    return save_file(1, data, size);
}

esp_err_t otakulink_sprite_save(const uint8_t *data, size_t size)
{
    if (otakulink_gif_validate(data, size, NULL, NULL) != OTAKULINK_GIF_OK)
        return ESP_ERR_INVALID_ARG;
    return save_file(0, data, size);
}

esp_err_t otakulink_sprite_reset(void)
{
    for (int i = 0; i < 2; i++) {
        for (int j = 0; j < 3; j++)
            if (unlink(paths[i][j]) && errno != ENOENT && j == slot[i]) return ESP_FAIL;
        if (select_file(i, 0) != ESP_OK) return ESP_FAIL;
    }
    otakulink_state_set_custom_sprite(false);
    return ESP_OK;
}

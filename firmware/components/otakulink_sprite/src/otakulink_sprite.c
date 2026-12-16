#include "otakulink_sprite.h"

#include "esp_littlefs.h"
#include "esp_log.h"
#include "otakulink_core.h"
#include "otakulink_state.h"

#include "esp_vfs_fat.h"
#include "nvs.h"
#include <sys/stat.h>
#include "freertos/FreeRTOS.h"
#include "freertos/task.h"
#include <errno.h>
#include <stdio.h>
#include <string.h>
#include <unistd.h>

#define LITTLEFS_BASE "/littlefs"

static const char *TAG = "OTAKULINK_SPRITE";
#define PET_DIR "/sdcard/otakulink-pets"
static const char *const paths[2][4] = {
    {LITTLEFS_BASE "/codex.gif", PET_DIR "/a.gif", PET_DIR "/b.gif", LITTLEFS_BASE "/alt.gif"},
    {LITTLEFS_BASE "/codex.spr", PET_DIR "/a.spr", PET_DIR "/b.spr", LITTLEFS_BASE "/alt.spr"}
};
static _Atomic bool space_error;
bool otakulink_sprite_space_error(void) { return space_error; }
static int staged = -1;
static char transaction[40];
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

static bool on_sd(int index) { return index == 1 || index == 2; }

// The animation is cached in PSRAM, so a removed SD card would otherwise
// keep showing its last frames indefinitely. Never probe the card on the LCD task.
static void check_card(void *arg)
{
    for (;;) {
        vTaskDelay(pdMS_TO_TICKS(5000));
        uint8_t index = slot[1];
        if (!on_sd(index)) continue;
        FILE *file = fopen(paths[1][index], "rb");
        bool readable = file && fgetc(file) != EOF;
        if (file) fclose(file);
        if (!readable && slot[1] == index) {
            otakulink_state_snapshot_t state;
            otakulink_state_get(&state);
            if (state.codex_custom && slot[1] == index) otakulink_state_set_custom_sprite(false);
        }
    }
}

static void monitor_if_needed(void)
{
    static bool started;
    if (on_sd(slot[1]) && !started)
        started = xTaskCreate(check_card, "pet_card", 4096, NULL, 2, NULL) == pdPASS;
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
    uint8_t selected = 0;
    esp_err_t read = nvs_get_u8(store, "selected", &selected);
    if (read != ESP_OK && read != ESP_ERR_NVS_NOT_FOUND) return read;
    slot[0] = selected & 3;
    slot[1] = (selected >> 2) & 3;
    size_t total = 0;
    size_t used = 0;
    if (esp_littlefs_info("littlefs", &total, &used) == ESP_OK) {
        ESP_LOGI(TAG, "LittleFS 已挂载 total=%u used=%u", (unsigned)total, (unsigned)used);
    }
    monitor_if_needed();
    otakulink_state_set_custom_sprite(otakulink_sprite_exists() ||
                                      otakulink_sprite_frames_exist());
    return ESP_OK;
}

// Only HTTP handlers modify files. One NVS value commits both paths together.
static esp_err_t select_files(uint8_t gif, uint8_t frames)
{
    uint8_t old[] = {slot[0], slot[1]};
    if (nvs_set_u8(store, "selected", gif | (frames << 2)) != ESP_OK ||
        nvs_commit(store) != ESP_OK) return ESP_FAIL;
    slot[0] = gif;
    slot[1] = frames;
    for (int i = 0; i < 2; i++)
        if (old[i] != slot[i]) unlink(paths[i][old[i]]);
    monitor_if_needed();
    space_error = false;
    return ESP_OK;
}

// Only inactive paths are staged. Free space already excludes both live assets.
static esp_err_t stage(int kind, const uint8_t *data, size_t size, int *index)
{
    size_t total, used;
    int old = slot[kind], next = old == 0 ? 3 : 0;
    const char *tmp = paths[kind][next];
    unlink(tmp);
    if (esp_littlefs_info("littlefs", &total, &used) != ESP_OK ||
        total < used + size + 16384 || (on_sd(old) && !file_exists(paths[kind][old]))) {
        uint64_t capacity, available;
        next = old == 1 ? 2 : 1;
        tmp = paths[kind][next];
        if (mkdir(PET_DIR, 0755) && errno != EEXIST) return ESP_ERR_NO_MEM;
        unlink(tmp);
        if (esp_vfs_fat_info("/sdcard", &capacity, &available) != ESP_OK ||
            available < size + 65536) return ESP_ERR_NO_MEM;
    }
    *index = next;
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
    if (!ok) {
        unlink(tmp);
        return ESP_FAIL;
    }
    return ESP_OK;
}

static void discard_staged(void)
{
    if (staged >= 0) unlink(paths[0][staged]);
    staged = -1;
    transaction[0] = 0;
}

esp_err_t otakulink_sprite_update(bool frames, const uint8_t *data, size_t size, const char *token)
{
    if (frames && *token && (staged < 0 || strcmp(token, transaction)))
        return ESP_ERR_INVALID_STATE;
    if (!frames || !*token) discard_staged();
    int next = 0;
    esp_err_t err = stage(frames, data, size, &next);
    if (err != ESP_OK) {
        space_error = err == ESP_ERR_NO_MEM;
        discard_staged();
        return err;
    }
    if (!frames && *token) {
        staged = next;
        strlcpy(transaction, token, sizeof(transaction));
        return ESP_OK;
    }
    int gif = frames ? (staged >= 0 ? staged : slot[0]) : next;
    err = select_files(gif, frames ? next : slot[1]);
    if (err != ESP_OK) {
        discard_staged();
        unlink(paths[frames][next]);
        return err;
    }
    staged = -1;
    transaction[0] = 0;
    otakulink_state_set_custom_sprite(true);
    return ESP_OK;
}

esp_err_t otakulink_sprite_reset(void)
{
    discard_staged();
    for (int i = 0; i < 2; i++) {
        for (int j = 0; j < 4; j++)
            if (unlink(paths[i][j]) && errno != ENOENT && j == slot[i]) return ESP_FAIL;
    }
    if (select_files(0,0) != ESP_OK) return ESP_FAIL;
    otakulink_state_set_custom_sprite(false);
    return ESP_OK;
}

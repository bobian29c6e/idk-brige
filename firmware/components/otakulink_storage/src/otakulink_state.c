#include "otakulink_state.h"

#include "freertos/FreeRTOS.h"
#include "freertos/semphr.h"
#include "nvs.h"

#include <string.h>

#define NVS_NAMESPACE "otakulink"

static SemaphoreHandle_t s_lock;
static otakulink_state_snapshot_t s_state;

static void agent_defaults(otakulink_agent_state_t *agent)
{
    strlcpy(agent->status, "offline", sizeof(agent->status));
    agent->primary_pct = -1;
    agent->primary_reset_min = -1;
    agent->weekly_pct = -1;
    agent->weekly_reset_min = -1;
}

static esp_err_t save_string(const char *key, const char *value)
{
    nvs_handle_t handle;
    esp_err_t err = nvs_open(NVS_NAMESPACE, NVS_READWRITE, &handle);
    if (err != ESP_OK) {
        return err;
    }
    err = nvs_set_str(handle, key, value);
    if (err == ESP_OK) {
        err = nvs_commit(handle);
    }
    nvs_close(handle);
    return err;
}

static esp_err_t save_u8(const char *key, uint8_t value)
{
    nvs_handle_t handle;
    esp_err_t err = nvs_open(NVS_NAMESPACE, NVS_READWRITE, &handle);
    if (err != ESP_OK) {
        return err;
    }
    err = nvs_set_u8(handle, key, value);
    if (err == ESP_OK) {
        err = nvs_commit(handle);
    }
    nvs_close(handle);
    return err;
}

esp_err_t otakulink_state_init(void)
{
    s_lock = xSemaphoreCreateMutex();
    if (s_lock == NULL) {
        return ESP_ERR_NO_MEM;
    }
    memset(&s_state, 0, sizeof(s_state));
    s_state.mode = OTAKULINK_MODE_DUAL;
    s_state.brightness = 100;
    s_state.net_cpu_pct = -1;
    s_state.net_mem_pct = -1;
    s_state.net_seq = -1;
    s_state.music_artwork_rev = -1;
    s_state.music_text_rev = -1;
    agent_defaults(&s_state.claude);
    agent_defaults(&s_state.codex);

    nvs_handle_t handle;
    esp_err_t err = nvs_open(NVS_NAMESPACE, NVS_READONLY, &handle);
    if (err == ESP_ERR_NVS_NOT_FOUND) {
        return ESP_OK;
    }
    if (err != ESP_OK) {
        return err;
    }

    char mode[16] = {0};
    size_t mode_size = sizeof(mode);
    if (nvs_get_str(handle, "mode", mode, &mode_size) == ESP_OK) {
        otakulink_display_mode_t parsed;
        if (otakulink_display_mode_parse(mode, &parsed)) {
            s_state.mode = parsed;
        }
    }
    uint8_t brightness;
    if (nvs_get_u8(handle, "brightness", &brightness) == ESP_OK && brightness <= 100) {
        s_state.brightness = brightness;
    }
    size_t bridge_size = sizeof(s_state.bridge);
    nvs_get_str(handle, "bridge", s_state.bridge, &bridge_size);
    nvs_close(handle);
    return ESP_OK;
}

void otakulink_state_get(otakulink_state_snapshot_t *out)
{
    if (out == NULL || s_lock == NULL) {
        return;
    }
    xSemaphoreTake(s_lock, portMAX_DELAY);
    *out = s_state;
    xSemaphoreGive(s_lock);
}

void otakulink_state_get_music_assets(otakulink_music_asset_state_t *out)
{
    if (out == NULL || s_lock == NULL) {
        return;
    }
    xSemaphoreTake(s_lock, portMAX_DELAY);
    out->mode = s_state.mode;
    strlcpy(out->bridge, s_state.bridge, sizeof(out->bridge));
    out->has_artwork = s_state.music_has_artwork;
    out->artwork_rev = s_state.music_artwork_rev;
    out->text_rev = s_state.music_text_rev;
    xSemaphoreGive(s_lock);
}

esp_err_t otakulink_state_set_mode(otakulink_display_mode_t mode)
{
    const char *name = otakulink_display_mode_name(mode);
    esp_err_t err = save_string("mode", name);
    if (err == ESP_OK) {
        xSemaphoreTake(s_lock, portMAX_DELAY);
        s_state.mode = mode;
        xSemaphoreGive(s_lock);
    }
    return err;
}

esp_err_t otakulink_state_set_brightness(int brightness)
{
    if (brightness < 0 || brightness > 100) {
        return ESP_ERR_INVALID_ARG;
    }
    esp_err_t err = save_u8("brightness", (uint8_t)brightness);
    if (err == ESP_OK) {
        xSemaphoreTake(s_lock, portMAX_DELAY);
        s_state.brightness = brightness;
        xSemaphoreGive(s_lock);
    }
    return err;
}

esp_err_t otakulink_state_set_bridge(const char *host)
{
    if (!otakulink_bridge_host_valid(host) || strlen(host) >= sizeof(s_state.bridge)) {
        return ESP_ERR_INVALID_ARG;
    }
    esp_err_t err = save_string("bridge", host);
    if (err == ESP_OK) {
        xSemaphoreTake(s_lock, portMAX_DELAY);
        strlcpy(s_state.bridge, host, sizeof(s_state.bridge));
        xSemaphoreGive(s_lock);
    }
    return err;
}

void otakulink_state_update_agents(const otakulink_agent_state_t *claude,
                                   const otakulink_agent_state_t *codex,
                                   uint32_t now_ms)
{
    xSemaphoreTake(s_lock, portMAX_DELAY);
    if (claude != NULL) {
        s_state.claude = *claude;
    }
    if (codex != NULL) {
        s_state.codex = *codex;
    }
    s_state.last_update_ms = now_ms;
    s_state.has_update = true;
    xSemaphoreGive(s_lock);
}

void otakulink_state_update_net(int64_t rx_bps, int64_t tx_bps, int cpu_pct, int mem_pct,
                                int64_t seq, const int64_t *rx_samples,
                                const int64_t *tx_samples, size_t sample_count,
                                uint32_t now_ms)
{
    if (sample_count > OTAKULINK_NET_TAIL_MAX) {
        sample_count = OTAKULINK_NET_TAIL_MAX;
    }
    xSemaphoreTake(s_lock, portMAX_DELAY);
    s_state.net_rx_bps = rx_bps;
    s_state.net_tx_bps = tx_bps;
    s_state.net_cpu_pct = cpu_pct;
    s_state.net_mem_pct = mem_pct;
    s_state.net_seq = seq;
    s_state.net_sample_count = rx_samples != NULL && tx_samples != NULL ? sample_count : 0;
    if (s_state.net_sample_count > 0) {
        memcpy(s_state.net_rx_samples, rx_samples, sample_count * sizeof(*rx_samples));
        memcpy(s_state.net_tx_samples, tx_samples, sample_count * sizeof(*tx_samples));
    }
    s_state.last_update_ms = now_ms;
    s_state.has_update = true;
    xSemaphoreGive(s_lock);
}

void otakulink_state_update_music(const char *title, const char *artist,
                                  int elapsed, int duration, bool playing,
                                  bool has_artwork, int artwork_rev, int text_rev,
                                  uint32_t now_ms)
{
    xSemaphoreTake(s_lock, portMAX_DELAY);
    strlcpy(s_state.music_title, title != NULL ? title : "", sizeof(s_state.music_title));
    strlcpy(s_state.music_artist, artist != NULL ? artist : "", sizeof(s_state.music_artist));
    s_state.music_elapsed = elapsed;
    s_state.music_duration = duration;
    s_state.music_playing = playing;
    s_state.music_has_artwork = has_artwork;
    s_state.music_artwork_rev = artwork_rev;
    s_state.music_text_rev = text_rev;
    s_state.last_update_ms = now_ms;
    s_state.has_update = true;
    xSemaphoreGive(s_lock);
}

void otakulink_state_set_custom_sprite(bool claude, bool custom)
{
    xSemaphoreTake(s_lock, portMAX_DELAY);
    bool changed = claude ? s_state.claude_custom != custom : s_state.codex_custom != custom;
    if (claude) {
        s_state.claude_custom = custom;
    } else {
        s_state.codex_custom = custom;
    }
    if (changed || custom) {
        ++s_state.sprite_rev;
    }
    xSemaphoreGive(s_lock);
}

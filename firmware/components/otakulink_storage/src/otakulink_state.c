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
    s_state.mode = OTAKULINK_MODE_CODEX;
    s_state.brightness = 100;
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
        } else if (strcmp(mode, "claude") == 0 || strcmp(mode, "dual") == 0) {
            /* Old firmware stored two-agent modes. The replacement is Codex. */
            s_state.mode = OTAKULINK_MODE_CODEX;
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

esp_err_t otakulink_state_set_mode(otakulink_display_mode_t mode)
{
    if (mode != OTAKULINK_MODE_CODEX) return ESP_ERR_INVALID_ARG;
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
        if (strcmp(s_state.bridge, host) != 0) {
            strlcpy(s_state.bridge, host, sizeof(s_state.bridge));
            s_state.bridge_generation++;
            s_state.has_update = false;
            s_state.last_update_ms = 0;
            s_state.bridge_error[0] = 0;
            s_state.bridge_failures = s_state.bridge_elapsed_ms = 0;
        }
        xSemaphoreGive(s_lock);
    }
    return err;
}

bool otakulink_state_finish_poll(uint32_t generation, const otakulink_agent_state_t *codex,
                                 const char *error, uint32_t now_ms, uint32_t elapsed_ms,
                                 uint32_t wake_late_ms)
{
    xSemaphoreTake(s_lock, portMAX_DELAY);
    // Reject late responses, even if the address changed from A to B and back.
    if (s_state.bridge_generation != generation) {
        xSemaphoreGive(s_lock);
        return false;
    }
    s_state.bridge_elapsed_ms = elapsed_ms;
    ++s_state.bridge_polls;
    if (!codex) ++s_state.bridge_poll_errors;
    s_state.bridge_wake_late_ms = wake_late_ms;
    if (wake_late_ms > s_state.bridge_max_wake_late_ms)
        s_state.bridge_max_wake_late_ms = wake_late_ms;
    strlcpy(s_state.bridge_error, error, sizeof(s_state.bridge_error));
    if (codex) {
        s_state.codex = *codex;
        s_state.last_update_ms = now_ms;
        s_state.has_update = true;
        s_state.bridge_failures = 0;
    } else {
        s_state.bridge_failures++;
    }
    xSemaphoreGive(s_lock);
    return true;
}

void otakulink_state_set_custom_sprite(bool custom)
{
    xSemaphoreTake(s_lock, portMAX_DELAY);
    bool changed = s_state.codex_custom != custom;
    s_state.codex_custom = custom;
    if (changed || custom) {
        ++s_state.sprite_rev;
    }
    xSemaphoreGive(s_lock);
}

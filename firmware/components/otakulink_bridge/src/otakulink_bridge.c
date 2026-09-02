#include "otakulink_bridge.h"

#include "otakulink_core.h"
#include "otakulink_display.h"
#include "otakulink_network.h"
#include "otakulink_state.h"

#include "cJSON.h"
#include "esp_http_client.h"
#include "esp_heap_caps.h"
#include "esp_log.h"
#include "esp_timer.h"
#include "jpeg_decoder.h"
#include "freertos/FreeRTOS.h"
#include "freertos/semphr.h"
#include "freertos/task.h"

#include <stdlib.h>
#include <stdio.h>
#include <string.h>

#define RESPONSE_CAPACITY (16 * 1024)
#define MUSIC_COVER_BYTES (128 * 128 * 2)
#define MUSIC_TEXT_BYTES (232 * 84 * 2)
#define MUSIC_COVER_JPEG_MAX_BYTES (64 * 1024)
#define MUSIC_TEXT_RLE_MAX_BYTES 40000

typedef struct {
    char *data;
    size_t length;
    size_t capacity;
    bool overflow;
} response_buffer_t;

static const char *TAG = "OTAKULINK_BRIDGE";
static int s_loaded_artwork_rev = -1;
static int s_loaded_text_rev = -1;
static SemaphoreHandle_t s_http_lock;

static esp_err_t http_event(esp_http_client_event_t *event)
{
    if (event->event_id != HTTP_EVENT_ON_DATA || event->data_len <= 0) {
        return ESP_OK;
    }
    response_buffer_t *response = event->user_data;
    if (response == NULL || response->length + event->data_len >= response->capacity) {
        if (response != NULL) {
            response->overflow = true;
        }
        return ESP_OK;
    }
    memcpy(response->data + response->length, event->data, event->data_len);
    response->length += event->data_len;
    response->data[response->length] = '\0';
    return ESP_OK;
}

static cJSON *fetch_json(const char *bridge, const char *path)
{
    char url[128];
    snprintf(url, sizeof(url), "http://%s%s", bridge, path);
    char *body = malloc(RESPONSE_CAPACITY);
    if (body == NULL) {
        return NULL;
    }
    body[0] = '\0';
    response_buffer_t response = {
        .data = body,
        .capacity = RESPONSE_CAPACITY,
    };
    esp_http_client_config_t config = {
        .url = url,
        .event_handler = http_event,
        .user_data = &response,
        .timeout_ms = 4000,
        .buffer_size = 4096,
    };
    if (s_http_lock == NULL ||
        xSemaphoreTake(s_http_lock, pdMS_TO_TICKS(15000)) != pdTRUE) {
        free(body);
        return NULL;
    }
    esp_http_client_handle_t client = esp_http_client_init(&config);
    if (client == NULL) {
        xSemaphoreGive(s_http_lock);
        free(body);
        return NULL;
    }
    esp_err_t err = esp_http_client_perform(client);
    int status = esp_http_client_get_status_code(client);
    esp_http_client_cleanup(client);
    xSemaphoreGive(s_http_lock);
    if (err != ESP_OK || status != 200 || response.overflow || response.length == 0) {
        ESP_LOGW(TAG, "请求失败 path=%s status=%d err=%s", path, status, esp_err_to_name(err));
        free(body);
        return NULL;
    }
    cJSON *json = cJSON_ParseWithLength(body, response.length);
    free(body);
    if (json == NULL) {
        ESP_LOGW(TAG, "JSON 解析失败 path=%s", path);
    }
    return json;
}

static uint8_t *fetch_binary_up_to(const char *bridge, const char *path,
                                   size_t maximum_size, size_t *actual_size)
{
    char url[128];
    snprintf(url, sizeof(url), "http://%s%s", bridge, path);
    uint8_t *body = malloc(maximum_size + 1);
    if (body == NULL) {
        return NULL;
    }
    response_buffer_t response = {
        .data = (char *)body,
        .capacity = maximum_size + 1,
    };
    esp_http_client_config_t config = {
        .url = url,
        .event_handler = http_event,
        .user_data = &response,
        .timeout_ms = 4000,
        .buffer_size = 4096,
    };
    if (s_http_lock == NULL ||
        xSemaphoreTake(s_http_lock, pdMS_TO_TICKS(15000)) != pdTRUE) {
        free(body);
        return NULL;
    }
    esp_http_client_handle_t client = esp_http_client_init(&config);
    if (client == NULL) {
        xSemaphoreGive(s_http_lock);
        free(body);
        return NULL;
    }
    esp_err_t err = esp_http_client_perform(client);
    int status = esp_http_client_get_status_code(client);
    esp_http_client_cleanup(client);
    xSemaphoreGive(s_http_lock);
    if (err != ESP_OK || status != 200 || response.overflow || response.length == 0) {
        ESP_LOGW(TAG, "资源请求失败 path=%s size=%u/%u status=%d err=%s",
                 path, (unsigned)response.length, (unsigned)maximum_size,
                 status, esp_err_to_name(err));
        free(body);
        return NULL;
    }
    if (actual_size != NULL) {
        *actual_size = response.length;
    }
    return body;
}

static uint8_t *fetch_binary_exact(const char *bridge, const char *path,
                                   size_t expected_size)
{
    size_t actual_size = 0;
    uint8_t *body = fetch_binary_up_to(bridge, path, expected_size, &actual_size);
    if (body != NULL && actual_size != expected_size) {
        ESP_LOGW(TAG, "资源长度错误 path=%s size=%u/%u", path,
                 (unsigned)actual_size, (unsigned)expected_size);
        free(body);
        return NULL;
    }
    return body;
}

static uint8_t *decode_music_cover_jpeg(const uint8_t *jpeg, size_t jpeg_size)
{
    uint8_t *rgb565 = heap_caps_malloc(MUSIC_COVER_BYTES,
                                       MALLOC_CAP_SPIRAM | MALLOC_CAP_8BIT);
    if (rgb565 == NULL) {
        return NULL;
    }
    esp_jpeg_image_cfg_t config = {
        .indata = (uint8_t *)jpeg,
        .indata_size = jpeg_size,
        .outbuf = rgb565,
        .outbuf_size = MUSIC_COVER_BYTES,
        .out_format = JPEG_IMAGE_FORMAT_RGB565,
        .out_scale = JPEG_IMAGE_SCALE_0,
        .flags = {
            .swap_color_bytes = 1,
        },
    };
    esp_jpeg_image_output_t output = {0};
    esp_err_t err = esp_jpeg_decode(&config, &output);
    if (err != ESP_OK || output.width != 128 || output.height != 128) {
        ESP_LOGW(TAG, "JPEG 解码失败 err=%s size=%ux%u", esp_err_to_name(err),
                 (unsigned)output.width, (unsigned)output.height);
        free(rgb565);
        return NULL;
    }
    return rgb565;
}

static int json_int(const cJSON *object, const char *key, int fallback)
{
    const cJSON *item = cJSON_GetObjectItemCaseSensitive(object, key);
    return cJSON_IsNumber(item) ? item->valueint : fallback;
}

static double json_double(const cJSON *object, const char *key, double fallback)
{
    const cJSON *item = cJSON_GetObjectItemCaseSensitive(object, key);
    return cJSON_IsNumber(item) ? item->valuedouble : fallback;
}

static bool json_bool(const cJSON *object, const char *key)
{
    return cJSON_IsTrue(cJSON_GetObjectItemCaseSensitive(object, key));
}

static const char *json_string(const cJSON *object, const char *key, const char *fallback)
{
    const cJSON *item = cJSON_GetObjectItemCaseSensitive(object, key);
    return cJSON_IsString(item) && item->valuestring != NULL ? item->valuestring : fallback;
}

static void parse_agent(const cJSON *object, otakulink_agent_state_t *agent)
{
    memset(agent, 0, sizeof(*agent));
    strlcpy(agent->status, json_string(object, "status", "offline"), sizeof(agent->status));
    agent->tokens_today = json_int(object, "tokens_today", 0);
    agent->session_min = json_int(object, "session_min", 0);
    agent->primary_pct = json_double(object, "primary_pct", -1);
    agent->primary_reset_min = json_int(object, "primary_reset_min", -1);
    agent->weekly_pct = json_double(object, "weekly_pct", -1);
    agent->weekly_reset_min = json_int(object, "weekly_reset_min", -1);
    agent->needs_input = json_bool(object, "needs_input");
}

static bool parse_status(const cJSON *root, uint32_t now_ms)
{
    const cJSON *codex_json = cJSON_GetObjectItemCaseSensitive(root, "codex");
    if (!cJSON_IsObject(codex_json)) {
        return false;
    }
    otakulink_agent_state_t codex;
    parse_agent(codex_json, &codex);
    otakulink_state_update_agents(&codex, now_ms);
    return true;
}

static void parse_net(const cJSON *root, uint32_t now_ms)
{
    if (root != NULL) {
        int64_t rx_samples[OTAKULINK_NET_TAIL_MAX] = {0};
        int64_t tx_samples[OTAKULINK_NET_TAIL_MAX] = {0};
        size_t sample_count = 0;
        const cJSON *rx = cJSON_GetObjectItemCaseSensitive(root, "rx");
        const cJSON *tx = cJSON_GetObjectItemCaseSensitive(root, "tx");
        if (cJSON_IsArray(rx) && cJSON_IsArray(tx)) {
            int count = cJSON_GetArraySize(rx);
            int tx_count = cJSON_GetArraySize(tx);
            if (count > tx_count) {
                count = tx_count;
            }
            int first = count > OTAKULINK_NET_TAIL_MAX ? count - OTAKULINK_NET_TAIL_MAX : 0;
            for (int i = first; i < count; ++i) {
                const cJSON *rx_item = cJSON_GetArrayItem(rx, i);
                const cJSON *tx_item = cJSON_GetArrayItem(tx, i);
                if (!cJSON_IsNumber(rx_item) || !cJSON_IsNumber(tx_item)) {
                    break;
                }
                rx_samples[sample_count] = (int64_t)rx_item->valuedouble;
                tx_samples[sample_count] = (int64_t)tx_item->valuedouble;
                ++sample_count;
            }
        }
        otakulink_state_update_net(
            (int64_t)json_double(root, "rx_bps", 0),
            (int64_t)json_double(root, "tx_bps", 0),
            json_int(root, "cpu_pct", -1),
            json_int(root, "mem_pct", -1),
            (int64_t)json_double(root, "seq", -1),
            rx_samples, tx_samples, sample_count,
            now_ms);
    }
}

static void parse_music(const cJSON *root, uint32_t now_ms)
{
    if (root != NULL) {
        bool has_artwork = json_bool(root, "has_artwork");
        int artwork_rev = json_int(root, "artwork_rev", -1);
        int text_rev = json_int(root, "text_rev", -1);
        otakulink_state_update_music(
            json_string(root, "title", ""),
            json_string(root, "artist", ""),
            json_int(root, "elapsed", 0),
            json_int(root, "duration", 0),
            json_bool(root, "playing"),
            has_artwork, artwork_rev, text_rev,
            now_ms);
    }
}

static bool poll_snapshot(const char *bridge, otakulink_display_mode_t mode, uint32_t now_ms)
{
    const char *path = mode == OTAKULINK_MODE_NET ? "/snapshot/net" : "/snapshot";
    cJSON *root = fetch_json(bridge, path);
    if (root == NULL) {
        return false;
    }
    bool ok = parse_status(root, now_ms);
    if (ok && mode == OTAKULINK_MODE_NET) {
        parse_net(cJSON_GetObjectItemCaseSensitive(root, "net"), now_ms);
    }
    if (ok) {
        parse_music(cJSON_GetObjectItemCaseSensitive(root, "music"), now_ms);
    }
    cJSON_Delete(root);
    return ok;
}

static void music_asset_task(void *argument)
{
    (void)argument;
    while (true) {
        otakulink_network_info_t network;
        otakulink_network_get_info(&network);
        otakulink_music_asset_state_t state;
        otakulink_state_get_music_assets(&state);
        uint32_t now_ms = (uint32_t)(esp_timer_get_time() / 1000);
        if (!otakulink_music_prefetch_enabled(network.connected, state.bridge,
                                              now_ms, state.last_update_ms,
                                              state.has_update)) {
            vTaskDelay(pdMS_TO_TICKS(500));
            continue;
        }
        if (s_loaded_text_rev != state.text_rev) {
            int target_rev = state.text_rev;
            uint8_t *text = NULL;
            size_t encoded_size = 0;
            uint8_t *encoded = fetch_binary_up_to(state.bridge, "/music/text.rle",
                                                   MUSIC_TEXT_RLE_MAX_BYTES, &encoded_size);
            if (encoded != NULL) {
                text = heap_caps_malloc(MUSIC_TEXT_BYTES,
                                        MALLOC_CAP_SPIRAM | MALLOC_CAP_8BIT);
                if (text == NULL ||
                    !otakulink_rgb565_rle_decode(encoded, encoded_size,
                                                 text, MUSIC_TEXT_BYTES)) {
                    ESP_LOGW(TAG, "音乐文字 RLE 解码失败 size=%u", (unsigned)encoded_size);
                    free(text);
                    text = NULL;
                }
                free(encoded);
            }
            if (text == NULL) {
                text = fetch_binary_exact(state.bridge, "/music/text.raw", MUSIC_TEXT_BYTES);
            }
            if (text != NULL) {
                otakulink_music_asset_state_t current;
                otakulink_state_get_music_assets(&current);
                if (current.text_rev == target_rev &&
                    otakulink_display_set_music_text(text, MUSIC_TEXT_BYTES) == ESP_OK) {
                    s_loaded_text_rev = target_rev;
                }
                free(text);
            }
        }
        otakulink_state_get_music_assets(&state);
        if (!state.has_artwork) {
            if (s_loaded_artwork_rev != state.artwork_rev) {
                otakulink_display_set_music_cover(NULL, 0);
                s_loaded_artwork_rev = state.artwork_rev;
            }
        } else if (s_loaded_artwork_rev != state.artwork_rev) {
            int target_rev = state.artwork_rev;
            uint8_t *cover = NULL;
            size_t jpeg_size = 0;
            uint8_t *jpeg = fetch_binary_up_to(state.bridge, "/music/cover.jpg",
                                                MUSIC_COVER_JPEG_MAX_BYTES, &jpeg_size);
            if (jpeg != NULL) {
                cover = decode_music_cover_jpeg(jpeg, jpeg_size);
                free(jpeg);
            }
            if (cover == NULL) {
                cover = fetch_binary_exact(state.bridge, "/music/cover.raw", MUSIC_COVER_BYTES);
            }
            if (cover != NULL) {
                otakulink_music_asset_state_t current;
                otakulink_state_get_music_assets(&current);
                if (current.has_artwork && current.artwork_rev == target_rev &&
                    otakulink_display_set_music_cover(cover, MUSIC_COVER_BYTES) == ESP_OK) {
                    s_loaded_artwork_rev = target_rev;
                }
                free(cover);
            }
        }
        vTaskDelay(pdMS_TO_TICKS(500));
    }
}

static void bridge_task(void *argument)
{
    (void)argument;
    char previous_bridge[64] = {0};
    otakulink_bridge_poll_health_t health = {0};
    uint32_t offline_since_ms = 0;
    bool bridge_offline = false;
    bool setup_started = false;
    while (true) {
        otakulink_network_info_t network;
        otakulink_network_get_info(&network);
        if (!network.connected) {
            vTaskDelay(pdMS_TO_TICKS(500));
            continue;
        }

        otakulink_state_snapshot_t state;
        otakulink_state_get(&state);
        if (state.bridge[0] == '\0') {
            vTaskDelay(pdMS_TO_TICKS(1000));
            continue;
        }
        if (strcmp(previous_bridge, state.bridge) != 0) {
            strlcpy(previous_bridge, state.bridge, sizeof(previous_bridge));
            health.consecutive_failures = 0;
            bridge_offline = false;
            offline_since_ms = 0;
            otakulink_display_set_bridge_setup_deadline(false, 0);
            ESP_LOGI(TAG, "开始轮询桌面桥接 http://%s", previous_bridge);
        }

        uint32_t poll_ms = (uint32_t)(esp_timer_get_time() / 1000);
        bool success = poll_snapshot(previous_bridge, state.mode, poll_ms);
        uint32_t now_ms = (uint32_t)(esp_timer_get_time() / 1000);
        unsigned recovered_failures = otakulink_bridge_poll_record(&health, success);
        if (success && recovered_failures > 0) {
            ESP_LOGI(TAG, "桥接轮询已恢复，此前连续失败=%u", recovered_failures);
        } else if (!success &&
                   (health.consecutive_failures == 1 ||
                    health.consecutive_failures % 5 == 0)) {
            ESP_LOGW(TAG, "桥接轮询连续失败=%u", health.consecutive_failures);
        }
        if (success) {
            bridge_offline = false;
            offline_since_ms = 0;
            otakulink_display_set_bridge_setup_deadline(false, 0);
            if (setup_started && otakulink_network_stop_provisioning() == ESP_OK) {
                setup_started = false;
            }
        } else if (!bridge_offline) {
            bridge_offline = true;
            offline_since_ms = now_ms;
            otakulink_display_set_bridge_setup_deadline(
                true, now_ms + OTAKULINK_BRIDGE_SETUP_DELAY_MS);
        } else if (!setup_started &&
                   otakulink_bridge_setup_seconds_remaining(offline_since_ms, now_ms) == 0) {
            esp_err_t setup_err = otakulink_network_start_provisioning();
            if (setup_err == ESP_OK) {
                setup_started = true;
                ESP_LOGW(TAG, "桥接离线已达 60 秒，配网热点已开启");
            } else {
                ESP_LOGW(TAG, "开启配网热点失败: %s", esp_err_to_name(setup_err));
            }
        }
        vTaskDelay(pdMS_TO_TICKS(otakulink_bridge_poll_delay_ms(state.mode)));
    }
}

esp_err_t otakulink_bridge_start(void)
{
    if (s_http_lock == NULL) {
        s_http_lock = xSemaphoreCreateMutex();
        if (s_http_lock == NULL) {
            return ESP_ERR_NO_MEM;
        }
    }
    if (xTaskCreate(music_asset_task, "music_assets", 4096, NULL, 3, NULL) != pdPASS) {
        return ESP_ERR_NO_MEM;
    }
    return xTaskCreate(bridge_task, "desktop_bridge", 8192, NULL, 4, NULL) == pdPASS
               ? ESP_OK : ESP_ERR_NO_MEM;
}

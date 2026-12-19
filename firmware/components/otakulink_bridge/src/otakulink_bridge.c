#include "ota.h"
#include "otakulink_bridge.h"

#include "otakulink_core.h"
#include "otakulink_network.h"
#include "otakulink_state.h"

#include "cJSON.h"
#include "esp_http_client.h"
#include "esp_log.h"
#include "esp_timer.h"
#include "freertos/FreeRTOS.h"
#include "freertos/task.h"

#include <stdlib.h>
#include <stdio.h>
#include <string.h>

#define RESPONSE_CAPACITY (16 * 1024)
#define FIRST_CONNECT_MS 1800
#define REQUEST_TIMEOUT_MS 4000

typedef struct {
    char *data;
    size_t length;
    size_t capacity;
    bool overflow;
} response_buffer_t;

static const char *TAG = "OTAKULINK_BRIDGE";

static esp_err_t http_event(esp_http_client_event_t *event)
{
    // Only shorten the initial TCP handshake, never the HTTP response deadline.
    if (event->event_id == HTTP_EVENT_ON_CONNECTED)
        return esp_http_client_set_timeout_ms(event->client, REQUEST_TIMEOUT_MS);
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

// Only bridge_task owns the client and its event buffer across requests.
static esp_http_client_handle_t client;
static response_buffer_t response;

static void close_client(void)
{
    if (client) esp_http_client_cleanup(client);
    client = NULL;
    free(response.data);
    response = (response_buffer_t){0};
}

static const char *fetch_json(const char *bridge, bool first, cJSON **root)
{
    if (!client) {
        char url[128];
        snprintf(url, sizeof(url), "http://%s/snapshot", bridge);
        response.data = malloc(RESPONSE_CAPACITY);
        if (!response.data) return "memory";
        response.capacity = RESPONSE_CAPACITY;
        esp_http_client_config_t config = {
            .url = url, .event_handler = http_event, .user_data = &response,
            .timeout_ms = first ? FIRST_CONNECT_MS : REQUEST_TIMEOUT_MS,
            .buffer_size = 4096, .disable_auto_redirect = true,
        };
        client = esp_http_client_init(&config);
        if (!client || esp_http_client_set_header(client, "Connection", "keep-alive") != ESP_OK)
            return "client";
    }
    response.length = 0;
    response.overflow = false;
    esp_err_t err = esp_http_client_perform(client);
    int status = esp_http_client_get_status_code(client);
    bool complete = esp_http_client_is_complete_data_received(client);
    if (err != ESP_OK || status != 200 || !complete || response.overflow || !response.length) {
        ESP_LOGW(TAG, "请求失败 path=/snapshot status=%d err=%s bytes=%u complete=%d",
                 status, esp_err_to_name(err), (unsigned)response.length, complete);
        if (err == ESP_ERR_HTTP_CONNECT) return "connect";
        if (err == ESP_ERR_HTTP_EAGAIN || err == ESP_ERR_TIMEOUT) return "timeout";
        if (err != ESP_OK) return "transport";
        return status != 200 ? "http" : "incomplete";
    }
    *root = cJSON_ParseWithLength(response.data, response.length);
    return *root ? "" : "json";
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

static bool poll_snapshot(const otakulink_state_snapshot_t *state)
{
    int64_t start = esp_timer_get_time();
    cJSON *root = NULL;
    bool first = !state->has_update && state->bridge_failures == 0;
    const char *error = fetch_json(state->bridge, first, &root);
    otakulink_agent_state_t agent;
    if (root) {
        const cJSON *codex = cJSON_GetObjectItemCaseSensitive(root, "codex");
        if (cJSON_IsObject(codex)) parse_agent(codex, &agent);
        else error = "json";
        cJSON_Delete(root);
    }
    int64_t end = esp_timer_get_time();
    uint32_t elapsed = (end - start) / 1000;
    if (*error || elapsed >= 1000)
        ESP_LOGW(TAG, "host=%s result=%s elapsed_ms=%lu", state->bridge,
                 *error ? error : "slow", (unsigned long)elapsed);
    bool accepted = otakulink_state_finish_poll(state->bridge_generation,
                        *error ? NULL : &agent, error, end / 1000, elapsed);
    if (*error || !accepted) close_client();
    return accepted && !*error;
}

static void bridge_task(void *argument)
{
    ota_poll_started();
    (void)argument;
    uint32_t generation = UINT32_MAX;
    bool reported_online = false;
    while (true) {
        if (ota_busy()) { close_client(); vTaskDelay(pdMS_TO_TICKS(250)); continue; }
        otakulink_network_info_t network;
        otakulink_network_get_info(&network);
        if (!network.connected) {
            close_client();
            if (reported_online) ESP_LOGW(TAG, "桥接中断: Wi-Fi 未连接");
            reported_online = false;
            vTaskDelay(pdMS_TO_TICKS(500));
            continue;
        }

        otakulink_state_snapshot_t state;
        otakulink_state_get(&state);
        if (state.bridge[0] == '\0') {
            close_client();
            vTaskDelay(pdMS_TO_TICKS(1000));
            continue;
        }
        if (generation != state.bridge_generation) {
            close_client();
            generation = state.bridge_generation;
            reported_online = false;
            ESP_LOGI(TAG, "开始轮询桌面桥接 http://%s", state.bridge);
        }

        bool online = poll_snapshot(&state);
        if (online != reported_online) {
            if (online) ESP_LOGI(TAG, "桥接数据已恢复 host=%s", state.bridge);
            else ESP_LOGW(TAG, "桥接请求中断 host=%s", state.bridge);
            reported_online = online;
        }
        // Re-enter the loop so an OTA, lost Wi-Fi or a new target wins over retry.
        if (!online && !state.has_update && !state.bridge_failures) {
            otakulink_state_get(&state);
            if (state.bridge_failures == 1 && !strcmp(state.bridge_error, "connect")) {
                vTaskDelay(pdMS_TO_TICKS(150));
                continue;
            }
        }
        vTaskDelay(pdMS_TO_TICKS(1000));
    }
}

esp_err_t otakulink_bridge_start(void)
{
    return xTaskCreate(bridge_task, "desktop_bridge", 8192, NULL, 4, NULL) == pdPASS
               ? ESP_OK : ESP_ERR_NO_MEM;
}

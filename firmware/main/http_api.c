#include "ota.h"
#include "http_api.h"

#include "otakulink_core.h"
#include "otakulink_display.h"
#include "otakulink_network.h"
#include "otakulink_sprite.h"
#include "otakulink_state.h"
#include "otakulink_logs.h"

#include "cJSON.h"
#include "esp_check.h"
#include "esp_http_server.h"
#include "esp_heap_caps.h"
#include "esp_log.h"
#include "esp_system.h"
#include "esp_timer.h"
#include "freertos/FreeRTOS.h"
#include "freertos/task.h"
#include "lwip/sockets.h"
#include "lwip/inet.h"

#include <stdio.h>
#include <stdlib.h>
#include <string.h>

#include "esp_app_desc.h"

static const char *TAG = "OTAKULINK_HTTP";
static httpd_handle_t s_server;

static void peer_address(int fd, char *address, size_t capacity)
{
    struct sockaddr_in peer = {0};
    socklen_t size = sizeof(peer);
    strlcpy(address, "?", capacity);
    if (getpeername(fd, (struct sockaddr *)&peer, &size) == 0 && peer.sin_family == AF_INET)
        inet_ntop(AF_INET, &peer.sin_addr, address, capacity);
}

static void log_setup_request(httpd_req_t *req, const char *stage)
{
    if (!otakulink_network_is_provisioning()) return;
    char peer[INET_ADDRSTRLEN], host[96] = "", agent[160] = "";
    peer_address(httpd_req_to_sockfd(req), peer, sizeof(peer));
    if (httpd_req_get_hdr_value_str(req, "Host", host, sizeof(host)) != ESP_OK)
        strlcpy(host, "<missing-or-too-long>", sizeof(host));
    if (httpd_req_get_hdr_value_str(req, "User-Agent", agent, sizeof(agent)) != ESP_OK)
        strlcpy(agent, "<missing-or-too-long>", sizeof(agent));
    ESP_LOGI(TAG, "[配网HTTP] stage=%s client=%s method=%d path=%.*s host=%s ua=%s bytes=%u",
             stage, peer, req->method, (int)strcspn(req->uri, "?"), req->uri,
             host, agent, (unsigned)req->content_len);
}

static esp_err_t log_setup_socket(httpd_handle_t server, int fd)
{
    (void)server;
    if (otakulink_network_is_provisioning()) {
        char peer[INET_ADDRSTRLEN];
        peer_address(fd, peer, sizeof(peer));
        ESP_LOGI(TAG, "[配网TCP] client=%s fd=%d accepted", peer, fd);
    }
    return ESP_OK;
}

static esp_err_t log_setup_http_error(httpd_req_t *req, httpd_err_code_t error)
{
    if (otakulink_network_is_provisioning()) {
        char peer[INET_ADDRSTRLEN];
        peer_address(httpd_req_to_sockfd(req), peer, sizeof(peer));
        // A parser error may leave the URI and headers incomplete.
        ESP_LOGW(TAG, "[配网HTTP] client=%s error=%d (400=%d 404=%d 405=%d 408=%d)",
                 peer, error, HTTPD_400_BAD_REQUEST, HTTPD_404_NOT_FOUND,
                 HTTPD_405_METHOD_NOT_ALLOWED, HTTPD_408_REQ_TIMEOUT);
    }
    httpd_resp_send_err(req, error, NULL);
    return ESP_FAIL; // Preserve the default error response and socket closure.
}

static esp_err_t send_json(httpd_req_t *req, cJSON *root)
{
    char *body = cJSON_PrintUnformatted(root);
    cJSON_Delete(root);
    if (body == NULL) {
        return httpd_resp_send_err(req, HTTPD_500_INTERNAL_SERVER_ERROR, "JSON encode failed");
    }
    httpd_resp_set_type(req, "application/json; charset=utf-8");
    esp_err_t err = httpd_resp_sendstr(req, body);
    cJSON_free(body);
    return err;
}

static esp_err_t info_handler(httpd_req_t *req)
{
    otakulink_network_info_t network = {0};
    otakulink_network_get_info(&network);
    otakulink_state_snapshot_t *state = calloc(1, sizeof(*state));
    if (state == NULL) {
        return httpd_resp_send_err(req, HTTPD_500_INTERNAL_SERVER_ERROR, "Out of memory");
    }
    otakulink_state_get(state);

    cJSON *root = cJSON_CreateObject();
    if (root == NULL) {
        free(state);
        return httpd_resp_send_err(req, HTTPD_500_INTERNAL_SERVER_ERROR, "Out of memory");
    }
    ota_info(root);
    cJSON_AddStringToObject(root, "firmware", esp_app_get_description()->version);
    cJSON_AddStringToObject(root, "ip", network.ip);
    cJSON_AddStringToObject(root, "ssid", network.ssid);
    cJSON_AddStringToObject(root, "bridge", state->bridge);
    cJSON_AddStringToObject(root, "bridge_error", !network.connected ? "wifi" :
                            !state->bridge[0] ? "unconfigured" : state->bridge_error);
    cJSON_AddNumberToObject(root, "bridge_failures", state->bridge_failures);
    cJSON_AddNumberToObject(root, "bridge_elapsed_ms", state->bridge_elapsed_ms);
    cJSON_AddStringToObject(root, "mode", otakulink_display_mode_name(state->mode));
    cJSON_AddStringToObject(root, "effective", otakulink_display_mode_name(state->mode));
    cJSON_AddNumberToObject(root, "brightness", state->brightness);
    cJSON_AddNumberToObject(root, "last_update_ms", state->last_update_ms);
    cJSON_AddNumberToObject(root, "uptime_ms", esp_timer_get_time() / 1000);
    cJSON_AddNumberToObject(root, "rssi", network.rssi);
    cJSON_AddNumberToObject(root, "wifi_beacon_timeouts", network.beacon_timeouts);
    cJSON_AddNumberToObject(root, "wifi_disconnects", network.disconnects);
    cJSON_AddNumberToObject(root, "bridge_polls", state->bridge_polls);
    cJSON_AddNumberToObject(root, "bridge_poll_errors", state->bridge_poll_errors);
    cJSON_AddNumberToObject(root, "bridge_wake_late_ms", state->bridge_wake_late_ms);
    cJSON_AddNumberToObject(root, "bridge_max_wake_late_ms", state->bridge_max_wake_late_ms);
    cJSON_AddNumberToObject(root, "wifi_disconnect_reason", network.last_disconnect_reason);
    cJSON_AddBoolToObject(root, "wifi_connected", network.connected);
    cJSON_AddBoolToObject(root, "provisioning", network.provisioning);
    cJSON_AddNumberToObject(root, "setup_countdown_s", network.setup_countdown_s);
    cJSON_AddBoolToObject(root, "pet_space_error", otakulink_sprite_space_error());
    cJSON_AddNumberToObject(root, "sprite_rev", state->sprite_rev);

    cJSON *codex = cJSON_AddObjectToObject(root, "codex");
    cJSON_AddBoolToObject(codex, "custom", state->codex_custom);
    cJSON_AddBoolToObject(codex, "custom_sprite", state->codex_custom);
    cJSON_AddBoolToObject(codex, "frames_ready", otakulink_sprite_frames_exist());
    cJSON_AddNumberToObject(codex, "w", OTAKULINK_GIF_WIDTH);
    cJSON_AddNumberToObject(codex, "h", OTAKULINK_GIF_HEIGHT);

    const uint32_t sram_caps = MALLOC_CAP_INTERNAL | MALLOC_CAP_8BIT;
    const uint32_t psram_caps = MALLOC_CAP_SPIRAM | MALLOC_CAP_8BIT;
    const size_t sram_total = heap_caps_get_total_size(sram_caps);
    const size_t sram_free = heap_caps_get_free_size(sram_caps);
    const size_t psram_total = heap_caps_get_total_size(psram_caps);
    const size_t psram_free = heap_caps_get_free_size(psram_caps);
    cJSON *memory = cJSON_AddObjectToObject(root, "memory");
    cJSON_AddNumberToObject(memory, "sram_total_bytes", sram_total);
    cJSON_AddNumberToObject(memory, "sram_used_bytes", sram_total - sram_free);
    cJSON_AddNumberToObject(memory, "sram_free_bytes", sram_free);
    cJSON_AddNumberToObject(memory, "sram_min_free_bytes",
                            heap_caps_get_minimum_free_size(sram_caps));
    cJSON_AddNumberToObject(memory, "sram_largest_free_bytes",
                            heap_caps_get_largest_free_block(sram_caps));
    cJSON_AddNumberToObject(memory, "psram_total_bytes", psram_total);
    cJSON_AddNumberToObject(memory, "psram_used_bytes", psram_total - psram_free);
    cJSON_AddNumberToObject(memory, "psram_free_bytes", psram_free);
    cJSON_AddNumberToObject(memory, "psram_min_free_bytes",
                            heap_caps_get_minimum_free_size(psram_caps));
    cJSON_AddNumberToObject(memory, "psram_largest_free_bytes",
                            heap_caps_get_largest_free_block(psram_caps));
    free(state);
    return send_json(req, root);
}

static esp_err_t read_form_body(httpd_req_t *req, char *body, size_t body_size)
{
    if (req->content_len <= 0 || req->content_len >= body_size) {
        return ESP_ERR_INVALID_SIZE;
    }
    size_t received = 0;
    while (received < req->content_len) {
        int result = httpd_req_recv(req, body + received, req->content_len - received);
        if (result <= 0) {
            return ESP_FAIL;
        }
        received += result;
    }
    body[received] = '\0';
    return ESP_OK;
}

static esp_err_t form_value(const char *body, const char *key, char *out, size_t out_size)
{
    // The longest field is a 63-byte password (189 bytes when percent-encoded).
    char encoded[256];
    esp_err_t err = httpd_query_key_value(body, key, encoded, sizeof(encoded));
    if (err != ESP_OK) {
        return err;
    }
    if (!otakulink_url_decode(encoded)) {
        return ESP_ERR_INVALID_ARG;
    }
    if (strlen(encoded) >= out_size) {
        return ESP_ERR_HTTPD_RESULT_TRUNC;
    }
    strlcpy(out, encoded, out_size);
    return ESP_OK;
}

static esp_err_t read_form_value(httpd_req_t *req, const char *key, char *out, size_t out_size)
{
    char body[256];
    esp_err_t err = read_form_body(req, body, sizeof(body));
    return err == ESP_OK ? form_value(body, key, out, out_size) : err;
}

static esp_err_t send_ok(httpd_req_t *req)
{
    httpd_resp_set_type(req, "application/json; charset=utf-8");
    return httpd_resp_sendstr(req, "{\"ok\":true}");
}

static esp_err_t display_handler(httpd_req_t *req)
{
    char value[16];
    otakulink_display_mode_t mode;
    if (read_form_value(req, "mode", value, sizeof(value)) != ESP_OK ||
        !otakulink_display_mode_parse(value, &mode)) {
        return httpd_resp_send_err(req, HTTPD_400_BAD_REQUEST,
                                   "mode must be codex");
    }
    ESP_RETURN_ON_ERROR(otakulink_state_set_mode(mode), TAG, "保存显示模式失败");
    ESP_LOGI(TAG, "显示模式已设置为 %s", value);
    return send_ok(req);
}

static esp_err_t bridge_handler(httpd_req_t *req)
{
    char host[64];
    if (read_form_value(req, "host", host, sizeof(host)) != ESP_OK ||
        !otakulink_bridge_host_valid(host)) {
        return httpd_resp_send_err(req, HTTPD_400_BAD_REQUEST, "host must be IPv4:port");
    }
    ESP_RETURN_ON_ERROR(otakulink_state_set_bridge(host), TAG, "保存桥接地址失败");
    ESP_LOGI(TAG, "桌面桥接地址已设置为 %s", host);
    return send_ok(req);
}

static esp_err_t brightness_handler(httpd_req_t *req)
{
    char value[8];
    if (read_form_value(req, "level", value, sizeof(value)) != ESP_OK) {
        return httpd_resp_send_err(req, HTTPD_400_BAD_REQUEST, "missing level");
    }
    char *end = NULL;
    long level = strtol(value, &end, 10);
    if (end == value || *end != '\0' || level < 0 || level > 100) {
        return httpd_resp_send_err(req, HTTPD_400_BAD_REQUEST, "level must be 0..100");
    }
    ESP_RETURN_ON_ERROR(otakulink_display_set_brightness((int)level), TAG, "设置亮度失败");
    ESP_RETURN_ON_ERROR(otakulink_state_set_brightness((int)level), TAG, "保存亮度失败");
    ESP_LOGI(TAG, "屏幕亮度已设置为 %ld", level);
    return send_ok(req);
}

static esp_err_t wifi_handler(httpd_req_t *req)
{
    if (ota_busy()) return httpd_resp_send_err(req, HTTPD_400_BAD_REQUEST, "OTA busy");
    log_setup_request(req, "wifi_submit");
    char body[3 * (32 + 63) + sizeof("ssid=&password=")];
    char ssid[33];
    char password[64] = {0};
    if (read_form_body(req, body, sizeof(body)) != ESP_OK ||
        form_value(body, "ssid", ssid, sizeof(ssid)) != ESP_OK) {
        ESP_LOGW(TAG, "[配网表单] 拒绝提交：读取失败或缺少 SSID");
        return httpd_resp_send_err(req, HTTPD_400_BAD_REQUEST, "missing SSID");
    }
    esp_err_t password_err = form_value(body, "password", password, sizeof(password));
    if (password_err == ESP_ERR_NOT_FOUND) {
        password[0] = '\0';
    } else if (password_err != ESP_OK) {
        ESP_LOGW(TAG, "[配网表单] 拒绝提交：密码字段编码无效");
        return httpd_resp_send_err(req, HTTPD_400_BAD_REQUEST, "invalid password encoding");
    }
    esp_err_t err = otakulink_network_set_credentials(ssid, password);
    if (err == ESP_ERR_INVALID_ARG) {
        ESP_LOGW(TAG, "[配网表单] 拒绝提交：SSID 或密码长度无效");
        return httpd_resp_send_err(req, HTTPD_400_BAD_REQUEST,
                                   "SSID must be 1..32 bytes; password must be empty or 8..63 bytes");
    }
    ESP_RETURN_ON_ERROR(err, TAG, "保存 Wi-Fi 失败");
    ESP_LOGI(TAG, "[配网表单] 已接受 SSID=%s，等待连接任务执行", ssid);
    static const char PAGE[] =
        "<!doctype html><meta charset=utf-8><meta name=viewport content='width=device-width'>"
        "<title>OtakuLink</title><style>body{font:16px system-ui;max-width:520px;margin:48px auto;padding:0 20px}</style>"
        "<h1>正在连接</h1><p>设备正在尝试连接新 Wi-Fi。成功后配网热点会自动关闭，"
        "请在路由器或桌面桥接程序中查找设备。</p>";
    httpd_resp_set_type(req, "text/html; charset=utf-8");
    esp_err_t response = httpd_resp_send(req, PAGE, HTTPD_RESP_USE_STRLEN);
    ESP_LOGI(TAG, "[配网HTTP] wifi_submit response=%s", esp_err_to_name(response));
    return response;
}

static esp_err_t wifi_scan_handler(httpd_req_t *req)
{
    log_setup_request(req, "scan_start");
    otakulink_wifi_network_t networks[16];
    size_t count = 0;
    esp_err_t err = otakulink_network_scan(networks, 16, &count);
    ESP_LOGI(TAG, "[配网扫描] result=%s count=%u", esp_err_to_name(err), (unsigned)count);
    if (err != ESP_OK) {
        return httpd_resp_send_err(req, HTTPD_500_INTERNAL_SERVER_ERROR,
                                   "Wi-Fi scan failed");
    }
    cJSON *root = cJSON_CreateArray();
    if (root == NULL) {
        return httpd_resp_send_err(req, HTTPD_500_INTERNAL_SERVER_ERROR,
                                   "Out of memory");
    }
    for (size_t i = 0; i < count; ++i) {
        if (networks[i].ssid[0] == '\0') {
            continue;
        }
        bool duplicate = false;
        for (size_t j = 0; j < i; ++j) {
            if (strcmp(networks[i].ssid, networks[j].ssid) == 0) {
                duplicate = true;
                break;
            }
        }
        if (!duplicate) {
            cJSON *network = cJSON_CreateObject();
            cJSON_AddStringToObject(network, "ssid", networks[i].ssid);
            cJSON_AddNumberToObject(network, "rssi", networks[i].rssi);
            cJSON_AddItemToArray(root, network);
        }
    }
    return send_json(req, root);
}

static void restart_task(void *argument)
{
    (void)argument;
    vTaskDelay(pdMS_TO_TICKS(500));
    esp_restart();
}

static esp_err_t wifi_reset_handler(httpd_req_t *req)
{
    if (ota_busy()) return httpd_resp_send_err(req, HTTPD_400_BAD_REQUEST, "OTA busy");
    ESP_RETURN_ON_ERROR(otakulink_network_reset_credentials(), TAG, "清除 Wi-Fi 失败");
    esp_err_t err = send_ok(req);
    xTaskCreate(restart_task, "wifi_reset", 2048, NULL, 5, NULL);
    return err;
}

static bool request_boundary(httpd_req_t *req, char *out, size_t out_size)
{
    size_t header_size = httpd_req_get_hdr_value_len(req, "Content-Type");
    if (header_size == 0 || header_size >= 128) {
        return false;
    }
    char content_type[128];
    if (httpd_req_get_hdr_value_str(req, "Content-Type", content_type,
                                    sizeof(content_type)) != ESP_OK) {
        return false;
    }
    const char *value = strstr(content_type, "boundary=");
    if (value == NULL) {
        return false;
    }
    value += strlen("boundary=");
    bool quoted = *value == '"';
    if (quoted) {
        ++value;
    }
    size_t length = quoted ? strcspn(value, "\"") : strcspn(value, "; \t");
    if (length == 0 || length >= out_size) {
        return false;
    }
    memcpy(out, value, length);
    out[length] = '\0';
    return true;
}

static esp_err_t sprite_upload_handler(httpd_req_t *req)
{
    if (ota_busy()) return httpd_resp_send_err(req, HTTPD_400_BAD_REQUEST, "OTA busy");
    if (req->content_len <= 0 || req->content_len > OTAKULINK_GIF_MAX_BYTES + 2048) {
        httpd_resp_set_status(req, "413 Payload Too Large");
        return httpd_resp_sendstr(req, "GIF must be 512KB or smaller");
    }
    char boundary[72];
    if (!request_boundary(req, boundary, sizeof(boundary))) {
        return httpd_resp_send_err(req, HTTPD_400_BAD_REQUEST,
                                   "multipart/form-data boundary required");
    }

    uint8_t *body = heap_caps_malloc(req->content_len, MALLOC_CAP_SPIRAM | MALLOC_CAP_8BIT);
    if (body == NULL) {
        return httpd_resp_send_err(req, HTTPD_500_INTERNAL_SERVER_ERROR,
                                   "upload buffer allocation failed");
    }
    size_t received = 0;
    while (received < req->content_len) {
        int result = httpd_req_recv(req, (char *)body + received, req->content_len - received);
        if (result <= 0) {
            free(body);
            return ESP_FAIL;
        }
        received += (size_t)result;
    }

    const uint8_t *gif = NULL;
    size_t gif_size = 0;
    if (!otakulink_multipart_gif_extract(body, received, boundary, &gif, &gif_size)) {
        free(body);
        return httpd_resp_send_err(req, HTTPD_400_BAD_REQUEST, "invalid multipart body");
    }
    otakulink_gif_result_t validation = otakulink_gif_validate(gif, gif_size, NULL, NULL);
    if (validation != OTAKULINK_GIF_OK) {
        free(body);
        const char *message = validation == OTAKULINK_GIF_BAD_DIMENSIONS
                                  ? "GIF canvas must be 120x120"
                              : validation == OTAKULINK_GIF_TOO_LARGE
                                  ? "GIF must be 512KB or smaller"
                                  : "invalid GIF file";
        return httpd_resp_send_err(req, HTTPD_400_BAD_REQUEST, message);
    }
    char token[40] = {0};
    if (httpd_req_get_hdr_value_str(req, "X-Pet-Transaction", token, sizeof(token)) != ESP_OK) token[0] = 0;
    esp_err_t err = otakulink_sprite_update(false, gif, gif_size, token);
    free(body);
    if (err != ESP_OK) {
        return httpd_resp_send_err(req, HTTPD_500_INTERNAL_SERVER_ERROR,
                                   err == ESP_ERR_NO_MEM ? "桌宠空间不足，请插入 SD 卡并重启" : "failed to save sprite");
    }
    return send_ok(req);
}

static esp_err_t sprite_download_handler(httpd_req_t *req)
{
    if (ota_busy()) return httpd_resp_send_err(req, HTTPD_400_BAD_REQUEST, "OTA busy");
    const char *path = otakulink_sprite_path();
    FILE *file = fopen(path, "rb");
    if (file == NULL) {
        return httpd_resp_send_err(req, HTTPD_404_NOT_FOUND, "custom sprite not found");
    }
    httpd_resp_set_type(req, "image/gif");
    httpd_resp_set_hdr(req, "Cache-Control", "no-cache");
    const size_t chunk_size = 2048;
    char *chunk = heap_caps_malloc(chunk_size, MALLOC_CAP_INTERNAL | MALLOC_CAP_8BIT);
    if (chunk == NULL) {
        fclose(file);
        return httpd_resp_send_err(req, HTTPD_500_INTERNAL_SERVER_ERROR,
                                   "download buffer allocation failed");
    }
    size_t count;
    esp_err_t err = ESP_OK;
    while ((count = fread(chunk, 1, chunk_size, file)) > 0) {
        err = httpd_resp_send_chunk(req, chunk, count);
        if (err != ESP_OK) {
            break;
        }
    }
    fclose(file);
    free(chunk);
    if (err == ESP_OK) {
        err = httpd_resp_send_chunk(req, NULL, 0);
    }
    return err;
}

static esp_err_t sprite_frames_upload_handler(httpd_req_t *req)
{
    if (ota_busy()) return httpd_resp_send_err(req, HTTPD_400_BAD_REQUEST, "OTA busy");
    if (req->content_len < OTAKULINK_SPRITE_HEADER_SIZE ||
        req->content_len > OTAKULINK_SPRITE_MAX_BYTES) {
        return httpd_resp_send_err(req, HTTPD_400_BAD_REQUEST, "invalid sprite frame package size");
    }
    uint8_t *body = heap_caps_malloc(req->content_len, MALLOC_CAP_SPIRAM | MALLOC_CAP_8BIT);
    if (body == NULL) {
        return httpd_resp_send_err(req, HTTPD_500_INTERNAL_SERVER_ERROR,
                                   "frame package allocation failed");
    }
    size_t received = 0;
    while (received < req->content_len) {
        int result = httpd_req_recv(req, (char *)body + received, req->content_len - received);
        if (result <= 0) {
            free(body);
            return ESP_FAIL;
        }
        received += (size_t)result;
    }
    if (!otakulink_sprite_frames_validate(body, received, NULL)) {
        free(body);
        return httpd_resp_send_err(req, HTTPD_400_BAD_REQUEST,
                                   "invalid RGB565 sprite frame package");
    }
    char token[40] = {0};
    if (httpd_req_get_hdr_value_str(req, "X-Pet-Transaction", token, sizeof(token)) != ESP_OK) token[0] = 0;
    esp_err_t err = otakulink_sprite_update(true, body, received, token);
    free(body);
    if (err != ESP_OK) {
        return httpd_resp_send_err(req, HTTPD_500_INTERNAL_SERVER_ERROR,
                                   err == ESP_ERR_NO_MEM ? "桌宠空间不足，请插入 SD 卡并重启" : "failed to save sprite frames");
    }
    return send_ok(req);
}

static esp_err_t sprite_reset_handler(httpd_req_t *req)
{
    if (ota_busy()) return httpd_resp_send_err(req, HTTPD_400_BAD_REQUEST, "OTA busy");
    if (otakulink_sprite_reset() != ESP_OK) {
        return httpd_resp_send_err(req, HTTPD_500_INTERNAL_SERVER_ERROR,
                                   "failed to reset sprite");
    }
    return send_ok(req);
}

static esp_err_t captive_redirect_handler(httpd_req_t *req)
{
    if (!otakulink_network_is_provisioning()) {
        return httpd_resp_send_err(req, HTTPD_404_NOT_FOUND, "not found");
    }
    log_setup_request(req, "captive_probe");
    httpd_resp_set_status(req, "302 Found");
    httpd_resp_set_hdr(req, "Location", OTAKULINK_SETUP_URL);
    httpd_resp_set_hdr(req, "Cache-Control", "no-store");
    httpd_resp_set_type(req, "text/html; charset=utf-8");
    // A nonempty body is required by iOS captive portal detection (IDF example).
    esp_err_t err = httpd_resp_sendstr(req,
        "<a href='" OTAKULINK_SETUP_URL "'>Connect to Wi-Fi</a>");
    ESP_LOGI(TAG, "[配网HTTP] probe status=302 location=" OTAKULINK_SETUP_URL " send=%s",
             esp_err_to_name(err));
    return err;
}

static esp_err_t root_handler(httpd_req_t *req)
{
    if (otakulink_network_is_provisioning()) {
        char host[96] = "", station_host[24];
        otakulink_network_info_t network;
        otakulink_network_get_info(&network);
        snprintf(station_host, sizeof(station_host), "%s:80", network.ip);
        if (httpd_req_get_hdr_value_str(req, "Host", host, sizeof(host)) == ESP_OK &&
            strcmp(host, OTAKULINK_SETUP_IP) != 0 && strcmp(host, OTAKULINK_SETUP_IP ":80") != 0 &&
            strcmp(host, network.ip) != 0 && strcmp(host, station_host) != 0) {
            return captive_redirect_handler(req);
        }
        log_setup_request(req, "page");
        httpd_resp_set_hdr(req, "Cache-Control", "no-store");
        static const char SETUP_PAGE[] =
            "<!doctype html><meta charset=utf-8><meta name=viewport content='width=device-width'>"
            "<title>OtakuLink 配网</title><style>body{font:16px system-ui;max-width:520px;margin:36px auto;padding:0 20px;color:#18202a}"
            "label{display:block;margin:18px 0 6px}input{box-sizing:border-box;width:100%;padding:12px;border:1px solid #aab5c2;border-radius:6px}"
            "button{margin-top:22px;padding:12px 18px;border:0;border-radius:6px;background:#1769e0;color:white;font-weight:600}"
            "#status{color:#b42318}</style>"
            "<h1>OtakuLink 配网</h1><form method=post action=/api/wifi>"
            "<label>Wi-Fi 名称</label><input name=ssid list=networks maxlength=32 required>"
            "<datalist id=networks></datalist>"
            "<label>Wi-Fi 密码</label><input name=password type=text maxlength=63>"
            "<button type=submit>连接 Wi-Fi</button></form><p id=status>正在搜索附近网络...</p>"
            "<script>const l=document.getElementById('networks'),s=document.getElementById('status');fetch('/api/wifi/scan').then(r=>r.json()).then(a=>{for(const n of a){const o=document.createElement('option');o.value=n.ssid;o.label=n.rssi+' dBm';l.append(o)}s.textContent=a.length?'请选择网络并输入密码':'未搜索到网络，请手动输入名称'}).catch(()=>s.textContent='搜索失败，请手动输入名称')</script>";
        httpd_resp_set_type(req, "text/html; charset=utf-8");
        esp_err_t err = httpd_resp_send(req, SETUP_PAGE, HTTPD_RESP_USE_STRLEN);
        ESP_LOGI(TAG, "[配网HTTP] page status=200 bytes=%u send=%s",
                 (unsigned)(sizeof(SETUP_PAGE) - 1), esp_err_to_name(err));
        return err;
    }
    static const char PAGE[] =
        "<!doctype html><meta charset=utf-8><meta name=viewport content='width=device-width'>"
        "<title>OtakuLink</title><style>body{font:16px system-ui;max-width:680px;margin:36px auto;padding:0 20px;color:#18202a}"
        "h1{margin-bottom:28px}h2{font-size:18px;margin-top:28px}form{display:inline-block;margin:0 8px 10px 0}"
        "button,input{font:inherit}button{padding:9px 14px;border:1px solid #aab5c2;border-radius:6px;background:#fff}"
        "input[type=range]{width:220px;vertical-align:middle}.danger{color:#b42318;border-color:#e3aaa5}"
        "code{background:#eef1f4;padding:2px 5px}</style><h1>OtakuLink</h1>"
        "<p><a href=/api/info><code>/api/info</code></a> · <a href=/logs>查看设备日志</a></p><h2>显示模式</h2>"
        "<form method=post action=/api/display><input type=hidden name=mode value=codex><button>Codex</button></form>"
        "<h2>屏幕亮度</h2><form method=post action=/api/brightness>"
        "<input name=level type=range min=0 max=100 value=100><button>应用</button></form>"
        "<h2>网络</h2><form method=post action=/api/wifi/reset>"
        "<button class=danger>清除 Wi-Fi 并进入配网</button></form>";
    httpd_resp_set_type(req, "text/html; charset=utf-8");
    return httpd_resp_send(req, PAGE, HTTPD_RESP_USE_STRLEN);
}

esp_err_t otakulink_http_start(void)
{
    httpd_config_t config = HTTPD_DEFAULT_CONFIG();
    config.lru_purge_enable = true;
    config.max_uri_handlers = 32;
    config.stack_size = 8192;
    config.uri_match_fn = httpd_uri_match_wildcard;
    config.open_fn = log_setup_socket;
    ESP_RETURN_ON_ERROR(httpd_start(&s_server, &config), TAG, "HTTP server start failed");
    const httpd_err_code_t errors[] = {HTTPD_400_BAD_REQUEST, HTTPD_404_NOT_FOUND,
                                     HTTPD_405_METHOD_NOT_ALLOWED, HTTPD_408_REQ_TIMEOUT};
    for (size_t i = 0; i < sizeof(errors) / sizeof(errors[0]); ++i)
        ESP_ERROR_CHECK(httpd_register_err_handler(s_server, errors[i], log_setup_http_error));

    const httpd_uri_t root = {.uri = "/", .method = HTTP_GET, .handler = root_handler};
    const httpd_uri_t info = {.uri = "/api/info", .method = HTTP_GET, .handler = info_handler};
    const httpd_uri_t display = {.uri = "/api/display", .method = HTTP_POST, .handler = display_handler};
    const httpd_uri_t bridge = {.uri = "/api/bridge", .method = HTTP_POST, .handler = bridge_handler};
    const httpd_uri_t brightness = {.uri = "/api/brightness", .method = HTTP_POST, .handler = brightness_handler};
    const httpd_uri_t wifi = {.uri = "/api/wifi", .method = HTTP_POST, .handler = wifi_handler};
    const httpd_uri_t wifi_scan = {.uri = "/api/wifi/scan", .method = HTTP_GET,
                                    .handler = wifi_scan_handler};
    const httpd_uri_t wifi_reset = {.uri = "/api/wifi/reset", .method = HTTP_POST,
                                     .handler = wifi_reset_handler};
    const httpd_uri_t codex_upload = {.uri = "/sprite/codex", .method = HTTP_POST,
                                      .handler = sprite_upload_handler};
    const httpd_uri_t codex_frames = {.uri = "/sprite/codex/frames", .method = HTTP_POST,
                                      .handler = sprite_frames_upload_handler};
    const httpd_uri_t codex_download = {.uri = "/sprite/codex", .method = HTTP_GET,
                                        .handler = sprite_download_handler};
    const httpd_uri_t codex_reset = {.uri = "/sprite/codex/reset", .method = HTTP_POST,
                                     .handler = sprite_reset_handler};
    const httpd_uri_t captive_redirect = {.uri = "/*", .method = HTTP_GET,
                                          .handler = captive_redirect_handler};
    ota_register(s_server);
    ESP_ERROR_CHECK(httpd_register_uri_handler(s_server, &root));
    ESP_ERROR_CHECK(httpd_register_uri_handler(s_server, &info));
    ESP_ERROR_CHECK(httpd_register_uri_handler(s_server, &display));
    ESP_ERROR_CHECK(httpd_register_uri_handler(s_server, &bridge));
    ESP_ERROR_CHECK(httpd_register_uri_handler(s_server, &brightness));
    ESP_ERROR_CHECK(httpd_register_uri_handler(s_server, &wifi));
    ESP_ERROR_CHECK(httpd_register_uri_handler(s_server, &wifi_scan));
    ESP_ERROR_CHECK(httpd_register_uri_handler(s_server, &wifi_reset));
    ESP_ERROR_CHECK(httpd_register_uri_handler(s_server, &codex_upload));
    ESP_ERROR_CHECK(httpd_register_uri_handler(s_server, &codex_frames));
    ESP_ERROR_CHECK(httpd_register_uri_handler(s_server, &codex_download));
    ESP_ERROR_CHECK(httpd_register_uri_handler(s_server, &codex_reset));
    ESP_ERROR_CHECK(otakulink_logs_register_http(s_server));
    ESP_ERROR_CHECK(httpd_register_uri_handler(s_server, &captive_redirect));
    ESP_LOGI(TAG, "HTTP 服务已启动，端口=80");
    return ESP_OK;
}

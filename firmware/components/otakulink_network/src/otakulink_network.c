#include "ota.h"
#include "otakulink_network.h"

#include "otakulink_core.h"
#include "otakulink_display.h"
#include "otakulink_state.h"

#include "esp_event.h"
#include "esp_log.h"
#include "esp_netif.h"
#include "esp_wifi.h"
#include "esp_timer.h"
#include "freertos/FreeRTOS.h"
#include "freertos/task.h"
#include "lwip/etharp.h"
#include "lwip/inet.h"
#include "lwip/sockets.h"
#include "nvs.h"

#include <stdio.h>
#include <string.h>

#define WIFI_NAMESPACE "wifi"
#define SETUP_SSID "AI-Clock-Setup"
#define SETUP_IP OTAKULINK_SETUP_IP

static const char *TAG = "OTAKULINK_WIFI";
static portMUX_TYPE s_lock = portMUX_INITIALIZER_UNLOCKED;
static otakulink_network_info_t s_info;
static unsigned s_disconnect_count;
static bool s_reconfigure_pending;
static bool s_applying_credentials;
static bool s_bridge_recovery_ap;
static uint32_t s_bridge_watch_since_ms;
static esp_timer_handle_t s_recovery_timer;
ESP_EVENT_DEFINE_BASE(OTAKULINK_RECOVERY_EVENT);
static char s_pending_ssid[33];
static char s_pending_password[64];
static uint8_t s_dns_query[512];
static uint8_t s_dns_reply[528];

static void dns_question_for_log(const uint8_t *query, size_t size,
                                 char *name, size_t capacity, unsigned *type)
{
    size_t cursor = 12, used = 0;
    *type = 0;
    strlcpy(name, "<invalid>", capacity);
    while (cursor < size && query[cursor] != 0) {
        size_t length = query[cursor++];
        if (length > 63 || length > size - cursor) {
            strlcpy(name, "<invalid>", capacity);
            return;
        }
        if (used && used + 1 < capacity) name[used++] = '.';
        for (size_t i = 0; i < length; ++i) {
            unsigned char c = query[cursor++];
            if (used + 1 < capacity) name[used++] = c >= 33 && c <= 126 ? c : '?';
        }
    }
    if (cursor >= size || size - cursor < 5) {
        strlcpy(name, "<invalid>", capacity);
        return;
    }
    name[used] = '\0';
    *type = ((unsigned)query[cursor + 1] << 8) | query[cursor + 2];
}

static void captive_dns_task(void *argument)
{
    (void)argument;
    int socket_fd = socket(AF_INET, SOCK_DGRAM, IPPROTO_UDP);
    if (socket_fd < 0) {
        ESP_LOGE(TAG, "创建配网 DNS socket 失败 errno=%d", errno);
        vTaskDelete(NULL);
        return;
    }

    struct sockaddr_in address = {
        .sin_family = AF_INET,
        .sin_port = htons(53),
        .sin_addr.s_addr = htonl(INADDR_ANY),
    };
    if (bind(socket_fd, (struct sockaddr *)&address, sizeof(address)) != 0) {
        ESP_LOGE(TAG, "绑定配网 DNS 端口失败 errno=%d", errno);
        close(socket_fd);
        vTaskDelete(NULL);
        return;
    }
    ESP_LOGI(TAG, "配网 DNS 已启动，所有域名指向 %s", SETUP_IP);

    const struct in_addr setup_ip = {.s_addr = inet_addr(SETUP_IP)};
    int64_t log_window = 0;
    unsigned logged = 0, suppressed = 0;
    while (true) {
        struct sockaddr_storage source;
        socklen_t source_size = sizeof(source);
        int received = recvfrom(socket_fd, s_dns_query, sizeof(s_dns_query), 0,
                                (struct sockaddr *)&source, &source_size);
        if (received <= 0 || !otakulink_network_is_provisioning()) {
            continue;
        }
        size_t reply_size = otakulink_dns_build_a_reply(
            s_dns_query, (size_t)received, s_dns_reply, sizeof(s_dns_reply),
            (const uint8_t *)&setup_ip.s_addr);
        int sent = 0, send_error = 0;
        if (reply_size > 0) {
            sent = sendto(socket_fd, s_dns_reply, reply_size, 0,
                          (struct sockaddr *)&source, source_size);
            if (sent < 0) send_error = errno;
        }
        int64_t now = esp_timer_get_time();
        if (now - log_window >= 1000000) {
            if (suppressed) ESP_LOGI(TAG, "[配网DNS] 上一秒省略 %u 条查询日志", suppressed);
            log_window = now;
            logged = suppressed = 0;
        }
        if (logged++ < 10) {
            char name[128], peer[INET_ADDRSTRLEN] = "?";
            unsigned type;
            dns_question_for_log(s_dns_query, (size_t)received, name, sizeof(name), &type);
            struct sockaddr_in *client = (struct sockaddr_in *)&source;
            inet_ntop(AF_INET, &client->sin_addr, peer, sizeof(peer));
            ESP_LOGI(TAG, "[配网DNS] client=%s name=%s type=%u rx=%d tx=%d errno=%d result=%s",
                     peer, name, type, received, sent, send_error,
                     reply_size == 0 ? "ignored" : sent < 0 ? "send_failed" :
                     s_dns_reply[7] == 0 ? "NODATA" : SETUP_IP);
        } else {
            ++suppressed;
        }
    }
}

static esp_err_t save_credentials(const char *ssid, const char *password)
{
    nvs_handle_t handle;
    esp_err_t err = nvs_open(WIFI_NAMESPACE, NVS_READWRITE, &handle);
    if (err != ESP_OK) {
        return err;
    }
    err = nvs_set_str(handle, "ssid", ssid);
    if (err == ESP_OK) {
        err = nvs_set_str(handle, "password", password);
    }
    if (err == ESP_OK) {
        err = nvs_set_u8(handle, "force_setup", 0);
    }
    if (err == ESP_OK) {
        err = nvs_commit(handle);
    }
    nvs_close(handle);
    return err;
}

static bool load_credentials(char *ssid, size_t ssid_size,
                             char *password, size_t password_size,
                             bool *force_setup)
{
    *force_setup = false;
    nvs_handle_t handle;
    if (nvs_open(WIFI_NAMESPACE, NVS_READONLY, &handle) != ESP_OK) {
        return false;
    }
    uint8_t force = 0;
    nvs_get_u8(handle, "force_setup", &force);
    *force_setup = force != 0;
    size_t saved_ssid_size = ssid_size;
    size_t saved_password_size = password_size;
    bool found = nvs_get_str(handle, "ssid", ssid, &saved_ssid_size) == ESP_OK &&
                 nvs_get_str(handle, "password", password, &saved_password_size) == ESP_OK;
    nvs_close(handle);
    return found && otakulink_wifi_credentials_valid(ssid, password);
}

static esp_err_t configure_setup_ap(bool keep_station)
{
    wifi_config_t config = {0};
    strlcpy((char *)config.ap.ssid, SETUP_SSID, sizeof(config.ap.ssid));
    config.ap.ssid_len = strlen(SETUP_SSID);
    config.ap.channel = 1;
    config.ap.max_connection = 4;
    config.ap.authmode = WIFI_AUTH_OPEN;

    esp_err_t err = esp_wifi_set_mode(keep_station ? WIFI_MODE_APSTA : WIFI_MODE_AP);
    if (err != ESP_OK) {
        return err;
    }
    err = esp_wifi_set_config(WIFI_IF_AP, &config);
    if (err != ESP_OK) {
        return err;
    }

    taskENTER_CRITICAL(&s_lock);
    s_info.provisioning = true;
    if (!keep_station) s_bridge_recovery_ap = false;
    if (!s_info.connected) {
        strlcpy(s_info.ip, SETUP_IP, sizeof(s_info.ip));
    }
    taskEXIT_CRITICAL(&s_lock);
    ESP_LOGW(TAG, "已进入配网模式 SSID=%s 地址=http://%s/", SETUP_SSID, SETUP_IP);
    otakulink_display_show_boot(SETUP_SSID, "Open " OTAKULINK_SETUP_URL);
    return ESP_OK;
}

static esp_err_t configure_station(const char *ssid, const char *password, bool keep_ap)
{
    if (!otakulink_wifi_credentials_valid(ssid, password)) {
        return ESP_ERR_INVALID_ARG;
    }
    wifi_config_t config = {0};
    // The SDK accepts all 32 SSID bytes without a trailing NUL.
    memcpy(config.sta.ssid, ssid, strlen(ssid));
    strlcpy((char *)config.sta.password, password, sizeof(config.sta.password));
    config.sta.threshold.authmode = password[0] == '\0' ? WIFI_AUTH_OPEN : WIFI_AUTH_WPA2_PSK;
    config.sta.pmf_cfg.capable = true;
    config.sta.pmf_cfg.required = false;

    esp_err_t err = esp_wifi_set_mode(keep_ap ? WIFI_MODE_APSTA : WIFI_MODE_STA);
    if (err != ESP_OK) {
        return err;
    }
    // Keep the setup AP unchanged and preserve connectivity if the driver rejects HT20.
    err = esp_wifi_set_bandwidth(WIFI_IF_STA, WIFI_BW_HT20);
    if (err != ESP_OK) {
        ESP_LOGW(TAG, "设置 STA HT20 失败: %s", esp_err_to_name(err));
    }
    err = esp_wifi_set_config(WIFI_IF_STA, &config);
    if (err != ESP_OK) {
        return err;
    }
    taskENTER_CRITICAL(&s_lock);
    strlcpy(s_info.ssid, ssid, sizeof(s_info.ssid));
    s_info.connected = false;
    s_info.rssi = 0;
    taskEXIT_CRITICAL(&s_lock);
    return err;
}

// Re-resolve only the previously working, on-link Bridge. Leave other peers,
// the STA association and the setup AP alone, even during a long outage.
typedef struct {
    int index;
    ip4_addr_t peer;
} bridge_probe_t;

static esp_err_t request_bridge_arp(void *ctx)
{
    bridge_probe_t *probe = ctx;
    struct netif *sta = netif_get_by_index(probe->index);
    const ip4_addr_t *peer = &probe->peer;
    if (!sta || !netif_is_up(sta) || !netif_is_link_up(sta) ||
        ip4_addr_isany(netif_ip4_addr(sta)) || ip4_addr_isany(peer) ||
        ip4_addr_ismulticast(peer) || ip4_addr_isbroadcast(peer, sta) ||
        ip4_addr_cmp(peer, netif_ip4_addr(sta)) ||
        !ip4_addr_netcmp(peer, netif_ip4_addr(sta), netif_ip4_netmask(sta)))
        return ESP_ERR_INVALID_STATE;
    return etharp_request(sta, peer) == ERR_OK ? ESP_OK : ESP_FAIL;
}

static void probe_stalled_bridge(const otakulink_state_snapshot_t *state, uint32_t now)
{
    static uint32_t last_probe;
    static bool sent;
    if (!state->has_update || !state->bridge_failures) {
        sent = false;
        return;
    }
    if (state->bridge_failures < 3 || strcmp(state->bridge_error, "connect") ||
        !otakulink_bridge_is_stale(now, state->last_update_ms, true) ||
        (sent && now - last_probe < 30000u))
        return;

    unsigned a, b, c, d;
    if (sscanf(state->bridge, "%u.%u.%u.%u:", &a, &b, &c, &d) != 4) return;
    bridge_probe_t probe = {
        .index = esp_netif_get_netif_impl_index(esp_netif_get_handle_from_ifkey("WIFI_STA_DEF")),
    };
    if (probe.index <= 0) return;
    IP4_ADDR(&probe.peer, a, b, c, d);
    last_probe = now;
    sent = true;
    esp_err_t err = esp_netif_tcpip_exec(request_bridge_arp, &probe);
    ESP_LOGW(TAG, "Bridge ARP host=%s stale_ms=%lu request=%s", state->bridge,
             (unsigned long)(now - state->last_update_ms), esp_err_to_name(err));
}

static void check_bridge_recovery(void)
{
    taskENTER_CRITICAL(&s_lock);
    bool ready = s_info.connected && !s_reconfigure_pending && !s_applying_credentials;
    taskEXIT_CRITICAL(&s_lock);
    if (!ready) return;

    otakulink_state_snapshot_t state;
    otakulink_state_get(&state);
    uint32_t now = (uint32_t)(esp_timer_get_time() / 1000);
    if (state.has_update && (int32_t)(state.last_update_ms - s_bridge_watch_since_ms) > 0)
        s_bridge_watch_since_ms = state.last_update_ms;
    probe_stalled_bridge(&state, now);
    uint32_t seconds = otakulink_bridge_setup_remaining(now, s_bridge_watch_since_ms);
    if (seconds == 0 && !otakulink_network_is_provisioning()) {
        esp_err_t err = configure_setup_ap(true);
        if (err == ESP_OK) {
            s_bridge_recovery_ap = true;
            ESP_LOGW(TAG, "Bridge 连续离线60秒，已开启 AP+STA，保留原 Wi-Fi");
        } else {
            ESP_LOGE(TAG, "开启桥接恢复热点失败: %s", esp_err_to_name(err));
        }
    }
    if (s_bridge_recovery_ap && !otakulink_bridge_is_stale(now, state.last_update_ms, state.has_update)) {
        wifi_sta_list_t phones = {0};
        // Do not disconnect a phone that is already using the setup page.
        if (esp_wifi_ap_get_sta_list(&phones) == ESP_OK && phones.num == 0 &&
            esp_wifi_set_mode(WIFI_MODE_STA) == ESP_OK) {
            taskENTER_CRITICAL(&s_lock);
            s_info.provisioning = false;
            s_bridge_recovery_ap = false;
            taskEXIT_CRITICAL(&s_lock);
            ESP_LOGI(TAG, "Bridge 已恢复，关闭无人使用的配网热点");
        }
    }
    taskENTER_CRITICAL(&s_lock);
    s_info.setup_countdown_s = seconds;
    taskEXIT_CRITICAL(&s_lock);
    otakulink_display_set_recovery(seconds, otakulink_network_is_provisioning());
}

static void recovery_tick(void *argument)
{
    (void)argument;
    // Wi-Fi mode changes run on the same event loop as connection events.
    esp_event_post(OTAKULINK_RECOVERY_EVENT, 0, NULL, 0, 0);
}

static void network_event(void *argument,
                          esp_event_base_t event_base,
                          int32_t event_id,
                          void *event_data)
{
    (void)argument;
    if (event_base == OTAKULINK_RECOVERY_EVENT) {
        if (ota_busy()) s_bridge_watch_since_ms = (uint32_t)(esp_timer_get_time() / 1000);
        else check_bridge_recovery();
        return;
    }
    if (event_base == WIFI_EVENT && event_id == WIFI_EVENT_AP_START) {
        esp_netif_ip_info_t ip = {0};
        if (esp_netif_get_ip_info(esp_netif_get_handle_from_ifkey("WIFI_AP_DEF"), &ip) == ESP_OK) {
            ESP_LOGI(TAG, "[配网AP] ready ip=" IPSTR " gateway=" IPSTR " mask=" IPSTR,
                     IP2STR(&ip.ip), IP2STR(&ip.gw), IP2STR(&ip.netmask));
        }
        return;
    }
    if (event_base == WIFI_EVENT && event_id == WIFI_EVENT_AP_STACONNECTED) {
        const wifi_event_ap_staconnected_t *event = event_data;
        ESP_LOGI(TAG, "手机已连接配网热点 AID=%u", event != NULL ? event->aid : 0);
        return;
    }

    if (event_base == WIFI_EVENT && event_id == WIFI_EVENT_AP_STADISCONNECTED) {
        const wifi_event_ap_stadisconnected_t *event = event_data;
        ESP_LOGI(TAG, "手机已断开配网热点 AID=%u reason=%u",
                 event != NULL ? event->aid : 0, event != NULL ? event->reason : 0);
        return;
    }

    if (event_base == WIFI_EVENT && event_id == WIFI_EVENT_STA_START) {
        if (otakulink_network_is_provisioning()) {
            return;
        }
        ESP_LOGI(TAG, "STA 已启动，正在连接 SSID=%s", s_info.ssid);
        esp_err_t err = esp_wifi_connect();
        if (err != ESP_OK && err != ESP_ERR_WIFI_CONN) {
            ESP_LOGW(TAG, "启动连接失败: %s", esp_err_to_name(err));
        }
        return;
    }

    if (event_base == WIFI_EVENT && event_id == WIFI_EVENT_STA_BEACON_TIMEOUT) {
        taskENTER_CRITICAL(&s_lock);
        ++s_info.beacon_timeouts;
        taskEXIT_CRITICAL(&s_lock);
        ESP_LOGW(TAG, "Wi-Fi beacon timeout");
        return;
    }

    if (event_base == WIFI_EVENT && event_id == WIFI_EVENT_STA_DISCONNECTED) {
        const wifi_event_sta_disconnected_t *event = event_data;
        taskENTER_CRITICAL(&s_lock);
        s_info.connected = false;
        s_info.rssi = 0;
        ++s_info.disconnects;
        s_info.last_disconnect_reason = event != NULL ? event->reason : 0;
        bool provisioning = s_info.provisioning;
        bool applying_credentials = s_applying_credentials;
        if (!provisioning) {
            s_info.ip[0] = '\0';
        }
        taskEXIT_CRITICAL(&s_lock);
        // A committed OTA stops Wi-Fi on purpose. Never count this as a
        // failed connection or replace the reboot screen with a retry prompt.
        if (ota_screen().phase == REBOOTING) return;
        ++s_disconnect_count;
        ESP_LOGW(TAG, "Wi-Fi 已断开，原因=%u，连续失败=%u/%u",
                 event != NULL ? event->reason : 0, s_disconnect_count,
                 OTAKULINK_WIFI_RETRY_LIMIT);
        if (event != NULL) {
            ESP_LOGW(TAG, "[连接诊断] AP=%02x:%02x:%02x:%02x:%02x:%02x RSSI=%d provisioning=%d applying=%d",
                     event->bssid[0], event->bssid[1], event->bssid[2], event->bssid[3],
                     event->bssid[4], event->bssid[5], event->rssi, provisioning, applying_credentials);
        }
        otakulink_wifi_action_t action = otakulink_wifi_disconnect_action(
            provisioning && !s_bridge_recovery_ap, applying_credentials, s_disconnect_count);
        if (action == OTAKULINK_WIFI_ACTION_START_SETUP) {
            taskENTER_CRITICAL(&s_lock);
            s_applying_credentials = false;
            s_reconfigure_pending = false;
            taskEXIT_CRITICAL(&s_lock);
            esp_err_t err = configure_setup_ap(false);
            if (err != ESP_OK) {
                ESP_LOGE(TAG, "启动恢复配网失败: %s", esp_err_to_name(err));
            }
            char detail[48];
            snprintf(detail, sizeof(detail), "Retry setup (reason %u)",
                     event != NULL ? event->reason : 0);
            otakulink_display_show_boot("Wi-Fi connection failed", detail);
            return;
        }
        if (action == OTAKULINK_WIFI_ACTION_WAIT) {
            return;
        }
        if (!provisioning) {
            otakulink_display_show_boot("Wi-Fi disconnected", "Retrying connection...");
        }
        esp_err_t err = esp_wifi_connect();
        if (err != ESP_OK && err != ESP_ERR_WIFI_CONN) {
            ESP_LOGW(TAG, "重连请求失败: %s", esp_err_to_name(err));
        }
        return;
    }

    if (event_base == IP_EVENT && event_id == IP_EVENT_STA_GOT_IP) {
        const ip_event_got_ip_t *event = event_data;
        wifi_ap_record_t access_point = {0};
        esp_wifi_sta_get_ap_info(&access_point);
        char ip[16];
        snprintf(ip, sizeof(ip), IPSTR, IP2STR(&event->ip_info.ip));

        taskENTER_CRITICAL(&s_lock);
        bool keep_ap = s_bridge_recovery_ap && !s_applying_credentials;
        s_info.connected = true;
        s_info.provisioning = keep_ap;
        s_bridge_recovery_ap = keep_ap;
        s_bridge_watch_since_ms = (uint32_t)(esp_timer_get_time() / 1000);
        s_info.setup_countdown_s = 60;
        s_info.last_disconnect_reason = 0;
        s_applying_credentials = false;
        s_reconfigure_pending = false;
        strlcpy(s_info.ip, ip, sizeof(s_info.ip));
        s_info.rssi = access_point.rssi;
        taskEXIT_CRITICAL(&s_lock);
        s_disconnect_count = 0;
        if (!keep_ap) esp_wifi_set_mode(WIFI_MODE_STA);
        esp_err_t ps_err = esp_wifi_set_ps(WIFI_PS_NONE);
        if (ps_err != ESP_OK) {
            ESP_LOGW(TAG, "关闭 Wi-Fi 省电失败: %s", esp_err_to_name(ps_err));
        } else {
            ESP_LOGI(TAG, "Wi-Fi 省电已关闭，使用低延迟局域网模式");
        }

        ESP_LOGI(TAG, "Wi-Fi 已连接 SSID=%s RSSI=%d IP=%s", s_info.ssid, access_point.rssi, ip);
        ESP_LOGI(TAG, "设备管理地址: http://%s/  API: http://%s/api/info", ip, ip);
        otakulink_display_set_network(s_info.ssid, ip, access_point.rssi);
        esp_err_t display_err = otakulink_display_start_scene();
        if (display_err != ESP_OK) {
            ESP_LOGE(TAG, "启动桌宠场景失败: %s", esp_err_to_name(display_err));
        }
    }
}

esp_err_t otakulink_network_start(void)
{
    ESP_ERROR_CHECK(esp_netif_init());
    ESP_ERROR_CHECK(esp_event_loop_create_default());
    esp_netif_create_default_wifi_sta();
    esp_netif_t *ap = esp_netif_create_default_wifi_ap();
    const esp_netif_ip_info_t ap_ip = {
        .ip.addr = inet_addr(SETUP_IP),
        .gw.addr = inet_addr(SETUP_IP),
        .netmask.addr = inet_addr("255.255.255.0"),
    };
    ESP_ERROR_CHECK(esp_netif_dhcps_stop(ap));
    ESP_ERROR_CHECK(esp_netif_set_ip_info(ap, &ap_ip));
    ESP_ERROR_CHECK(esp_netif_dhcps_start(ap));

    wifi_init_config_t init = WIFI_INIT_CONFIG_DEFAULT();
    ESP_ERROR_CHECK(esp_wifi_init(&init));
    ESP_ERROR_CHECK(esp_event_handler_register(WIFI_EVENT, ESP_EVENT_ANY_ID, network_event, NULL));
    ESP_ERROR_CHECK(esp_event_handler_register(IP_EVENT, IP_EVENT_STA_GOT_IP, network_event, NULL));
    ESP_ERROR_CHECK(esp_event_handler_register(OTAKULINK_RECOVERY_EVENT, ESP_EVENT_ANY_ID, network_event, NULL));

    char ssid[33] = {0};
    char password[64] = {0};
    bool force_setup = false;
    bool has_saved = load_credentials(ssid, sizeof(ssid), password, sizeof(password), &force_setup);
    esp_err_t err;
    if (force_setup) {
        err = configure_setup_ap(false);
    } else if (has_saved) {
        ESP_LOGI(TAG, "使用 NVS 中保存的 Wi-Fi SSID=%s", ssid);
        err = configure_station(ssid, password, false);
#if CONFIG_OTAKULINK_TEST_WIFI_ENABLED
    } else if (CONFIG_OTAKULINK_TEST_WIFI_SSID[0] != '\0') {
        ESP_LOGW(TAG, "使用仅限开发环境的本地测试 Wi-Fi SSID=%s",
                 CONFIG_OTAKULINK_TEST_WIFI_SSID);
        err = configure_station(CONFIG_OTAKULINK_TEST_WIFI_SSID,
                                CONFIG_OTAKULINK_TEST_WIFI_PASSWORD, false);
#endif
    } else {
        err = configure_setup_ap(false);
    }
    if (err != ESP_OK) {
        return err;
    }
    err = esp_wifi_start();
    if (err != ESP_OK) {
        return err;
    }
    if (xTaskCreate(captive_dns_task, "captive_dns", 4096, NULL, 4, NULL) != pdPASS) {
        return ESP_ERR_NO_MEM;
    }
    const esp_timer_create_args_t timer_args = {.callback = recovery_tick, .name = "bridge_recovery"};
    ESP_ERROR_CHECK(esp_timer_create(&timer_args, &s_recovery_timer));
    ESP_ERROR_CHECK(esp_timer_start_periodic(s_recovery_timer, 1000000));
    return ESP_OK;
}

void otakulink_network_get_info(otakulink_network_info_t *out)
{
    if (out == NULL) {
        return;
    }
    taskENTER_CRITICAL(&s_lock);
    *out = s_info;
    out->connecting = s_reconfigure_pending;
    taskEXIT_CRITICAL(&s_lock);
    // Use the latest beacon outside the lock. Zero means no valid measurement.
    int rssi;
    out->rssi = out->connected && esp_wifi_sta_get_rssi(&rssi) == ESP_OK ? rssi : 0;
}

bool otakulink_network_is_provisioning(void)
{
    taskENTER_CRITICAL(&s_lock);
    bool provisioning = s_info.provisioning;
    taskEXIT_CRITICAL(&s_lock);
    return provisioning;
}

static void reconfigure_task(void *argument)
{
    (void)argument;
    vTaskDelay(pdMS_TO_TICKS(1500));

    char ssid[sizeof(s_pending_ssid)];
    char password[sizeof(s_pending_password)];
    taskENTER_CRITICAL(&s_lock);
    strlcpy(ssid, s_pending_ssid, sizeof(ssid));
    strlcpy(password, s_pending_password, sizeof(password));
    s_applying_credentials = true;
    s_disconnect_count = 0;
    taskEXIT_CRITICAL(&s_lock);

    ESP_LOGI(TAG, "[配网连接] 开始应用已提交的 SSID=%s", ssid);
    esp_err_t err = configure_setup_ap(true);
    if (err == ESP_OK) {
        err = configure_station(ssid, password, true);
    }
    if (err == ESP_OK) {
        wifi_ap_record_t current = {0};
        err = esp_wifi_sta_get_ap_info(&current) == ESP_OK
                  ? esp_wifi_disconnect()
                  : esp_wifi_connect();
        if (err == ESP_ERR_WIFI_CONN) {
            err = ESP_OK;
        }
    }
    if (err != ESP_OK) {
        ESP_LOGE(TAG, "应用新 Wi-Fi 配置失败: %s", esp_err_to_name(err));
        taskENTER_CRITICAL(&s_lock);
        s_applying_credentials = false;
        s_reconfigure_pending = false;
        taskEXIT_CRITICAL(&s_lock);
        configure_setup_ap(false);
    }
    vTaskDelete(NULL);
}

esp_err_t otakulink_network_scan(otakulink_wifi_network_t *networks,
                                 size_t capacity, size_t *count)
{
    if (networks == NULL || count == NULL || capacity == 0 ||
        !otakulink_network_is_provisioning()) {
        return ESP_ERR_INVALID_ARG;
    }
    *count = 0;
    wifi_mode_t previous_mode;
    esp_err_t err = esp_wifi_get_mode(&previous_mode);
    if (err != ESP_OK) return err;
    err = esp_wifi_set_mode(WIFI_MODE_APSTA);
    if (err != ESP_OK) {
        return err;
    }
    wifi_scan_config_t scan = {.show_hidden = false};
    err = esp_wifi_scan_start(&scan, true);
    uint16_t found = capacity > UINT16_MAX ? UINT16_MAX : (uint16_t)capacity;
    wifi_ap_record_t records[16];
    if (found > 16) {
        found = 16;
    }
    if (err == ESP_OK) {
        err = esp_wifi_scan_get_ap_records(&found, records);
    }
    esp_err_t mode_err = esp_wifi_set_mode(previous_mode);
    if (err != ESP_OK) {
        return err;
    }
    if (mode_err != ESP_OK) {
        return mode_err;
    }
    for (uint16_t i = 0; i < found; ++i) {
        strlcpy(networks[i].ssid, (const char *)records[i].ssid,
                sizeof(networks[i].ssid));
        networks[i].rssi = records[i].rssi;
        networks[i].secured = records[i].authmode != WIFI_AUTH_OPEN;
    }
    *count = found;
    return ESP_OK;
}

esp_err_t otakulink_network_set_credentials(const char *ssid, const char *password)
{
    if (!otakulink_wifi_credentials_valid(ssid, password)) {
        return ESP_ERR_INVALID_ARG;
    }
    esp_err_t err = save_credentials(ssid, password);
    if (err != ESP_OK) {
        return err;
    }
    s_disconnect_count = 0;
    taskENTER_CRITICAL(&s_lock);
    if (s_reconfigure_pending) {
        taskEXIT_CRITICAL(&s_lock);
        return ESP_ERR_INVALID_STATE;
    }
    strlcpy(s_pending_ssid, ssid, sizeof(s_pending_ssid));
    strlcpy(s_pending_password, password, sizeof(s_pending_password));
    s_reconfigure_pending = true;
    taskEXIT_CRITICAL(&s_lock);

    if (xTaskCreate(reconfigure_task, "wifi_reconfigure", 3072, NULL, 6, NULL) != pdPASS) {
        taskENTER_CRITICAL(&s_lock);
        s_reconfigure_pending = false;
        taskEXIT_CRITICAL(&s_lock);
        return ESP_ERR_NO_MEM;
    }
    ESP_LOGI(TAG, "已保存新 Wi-Fi，即将连接 SSID=%s", ssid);
    otakulink_display_show_boot("Connecting Wi-Fi", ssid);
    return ESP_OK;
}

esp_err_t otakulink_network_reset_credentials(void)
{
    nvs_handle_t handle;
    esp_err_t err = nvs_open(WIFI_NAMESPACE, NVS_READWRITE, &handle);
    if (err != ESP_OK) {
        return err;
    }
    nvs_erase_key(handle, "ssid");
    nvs_erase_key(handle, "password");
    err = nvs_set_u8(handle, "force_setup", 1);
    if (err == ESP_OK) {
        err = nvs_commit(handle);
    }
    nvs_close(handle);
    return err;
}

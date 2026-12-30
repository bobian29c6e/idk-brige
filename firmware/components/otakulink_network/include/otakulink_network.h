#pragma once

#include "esp_err.h"

#include <stdbool.h>
#include <stddef.h>
#include <stdint.h>

#ifdef __cplusplus
extern "C" {
#endif

typedef struct {
    bool connected;
    bool provisioning;
    bool connecting;
    uint32_t setup_countdown_s;
    char ssid[33];
    char ip[16];
    int rssi;
    uint32_t beacon_timeouts;
    uint32_t disconnects;
    uint8_t last_disconnect_reason;
} otakulink_network_info_t;

typedef struct {
    char ssid[33];
    int rssi;
    bool secured;
} otakulink_wifi_network_t;

esp_err_t otakulink_network_start(void);
void otakulink_network_get_info(otakulink_network_info_t *out);
bool otakulink_network_is_provisioning(void);
esp_err_t otakulink_network_set_credentials(const char *ssid, const char *password);
esp_err_t otakulink_network_reset_credentials(void);
esp_err_t otakulink_network_scan(otakulink_wifi_network_t *networks,
                                 size_t capacity, size_t *count);

#ifdef __cplusplus
}
#endif

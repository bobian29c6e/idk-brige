#pragma once

#include "esp_err.h"

#include <stdbool.h>

#ifdef __cplusplus
extern "C" {
#endif

typedef struct {
    bool connected;
    bool provisioning;
    char ssid[33];
    char ip[16];
    int rssi;
} otakulink_network_info_t;

esp_err_t otakulink_network_start(void);
void otakulink_network_get_info(otakulink_network_info_t *out);
bool otakulink_network_is_provisioning(void);
esp_err_t otakulink_network_set_credentials(const char *ssid, const char *password);
esp_err_t otakulink_network_reset_credentials(void);
esp_err_t otakulink_network_start_provisioning(void);
esp_err_t otakulink_network_stop_provisioning(void);

#ifdef __cplusplus
}
#endif

#pragma once
#include "esp_err.h"
#include "esp_http_server.h"

esp_err_t otakulink_logs_init(void);
void otakulink_logs_start_clock(void);
esp_err_t otakulink_logs_register_http(httpd_handle_t server);

#pragma once
#include "esp_http_server.h"
#include "cJSON.h"
#include <stdbool.h>

typedef enum {
    IDLE,
    PAIRING,
    RECEIVING,
    VERIFYING,
    REBOOTING,
    TESTING,
    SUCCESS,
    FAILED,
    ROLLBACK
} ota_phase;
typedef struct {
    ota_phase phase;
    int percent;
    unsigned pin;
    int64_t expires;
    char version[32];
} ota_view;
void ota_boot(void);
void ota_first_frame(void);
void ota_poll_started(void);
void ota_ready(void);
bool ota_busy(void);
ota_view ota_screen(void);
void ota_info(cJSON *root);
void ota_register(httpd_handle_t server);

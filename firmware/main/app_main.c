#include "ota.h"
#include "http_api.h"
#include "otakulink_bridge.h"
#include "otakulink_display.h"
#include "otakulink_network.h"
#include "otakulink_sprite.h"
#include "otakulink_state.h"
#include "otakulink_logs.h"

#include "esp_log.h"
#include "nvs_flash.h"
#include "freertos/FreeRTOS.h"
#include "freertos/task.h"

static const char *TAG = "OTAKULINK_APP";

void app_main(void)
{
    ota_boot();
    ESP_ERROR_CHECK(otakulink_display_prepare_boot());
    esp_err_t log_err = otakulink_logs_init();
    if (log_err != ESP_OK) ESP_LOGW(TAG, "日志初始化失败: %s", esp_err_to_name(log_err));
    esp_err_t err = nvs_flash_init();
    ESP_ERROR_CHECK(err);
    ESP_ERROR_CHECK(otakulink_state_init());
    ESP_ERROR_CHECK(otakulink_sprite_init());

    ESP_LOGI(TAG, "OtakuLink Bridge 固件启动");
    ESP_ERROR_CHECK(otakulink_display_init());
    static otakulink_state_snapshot_t state;
    otakulink_state_get(&state);
    // Ramp only at boot, before starting the radio. Never flash at 100%.
    for (int level = 0; level < state.brightness; level += 10) {
        ESP_ERROR_CHECK(otakulink_display_set_brightness(level));
        vTaskDelay(pdMS_TO_TICKS(20));
    }
    ESP_ERROR_CHECK(otakulink_display_set_brightness(state.brightness));
    otakulink_display_show_boot("正在连接 Wi-Fi", "等待获取 IP");

    ESP_ERROR_CHECK(otakulink_network_start());
    otakulink_logs_start_clock();
    ESP_ERROR_CHECK(otakulink_http_start());
    ESP_ERROR_CHECK(otakulink_bridge_start());
    ota_ready();
}

idf_component_register(
    SRCS "src/otakulink_display.c"
    INCLUDE_DIRS "include" "assets"
    REQUIRES otakulink_ota esp_lcd driver esp_timer lvgl otakulink_sprite otakulink_storage
)

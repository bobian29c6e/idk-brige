idf_component_register(
    SRCS "src/otakulink_network.c"
    INCLUDE_DIRS "include"
    REQUIRES otakulink_ota esp_wifi esp_event esp_netif esp_timer lwip nvs_flash otakulink_core otakulink_display otakulink_storage
)

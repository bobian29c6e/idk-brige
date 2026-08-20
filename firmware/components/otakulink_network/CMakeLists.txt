idf_component_register(
    SRCS "src/otakulink_network.c"
    INCLUDE_DIRS "include"
    REQUIRES esp_wifi esp_event esp_netif lwip nvs_flash otakulink_core otakulink_display
)

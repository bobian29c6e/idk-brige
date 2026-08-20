idf_component_register(
    SRCS "src/otakulink_bridge.c"
    INCLUDE_DIRS "include"
    REQUIRES esp_http_client esp_timer esp_jpeg heap json otakulink_core otakulink_display otakulink_network otakulink_storage
)

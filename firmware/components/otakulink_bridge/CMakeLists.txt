idf_component_register(
    SRCS "src/otakulink_bridge.c"
    INCLUDE_DIRS "include"
    REQUIRES esp_http_client esp_timer json otakulink_core otakulink_network otakulink_storage
)

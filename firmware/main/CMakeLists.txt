idf_component_register(
    SRCS "app_main.c" "http_api.c"
    INCLUDE_DIRS "."
    EMBED_TXTFILES "setup.html"
    REQUIRES otakulink_ota esp_app_format nvs_flash esp_http_server json otakulink_bridge otakulink_core otakulink_display otakulink_network otakulink_sprite otakulink_storage otakulink_logs
)

target_compile_options(${COMPONENT_LIB} PRIVATE
    -Werror
    -Wframe-larger-than=2048
)

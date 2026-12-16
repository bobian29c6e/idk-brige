idf_component_register(SRCS "ota.c" INCLUDE_DIRS "."
    REQUIRES lwip bootloader_support esp_http_server json app_update esp_timer nvs_flash esp_system esp_hw_support mbedtls protocomm)

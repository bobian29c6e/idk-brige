idf_component_register(SRCS "otakulink_logs.c" INCLUDE_DIRS "include"
    REQUIRES driver fatfs sdmmc esp_http_server json esp_timer esp_netif lwip)
target_compile_options(${COMPONENT_LIB} PRIVATE -Wall -Wextra -Werror)

idf_component_register(
    SRCS "src/otakulink_sprite.c"
    INCLUDE_DIRS "include"
    REQUIRES fatfs nvs_flash littlefs otakulink_core otakulink_storage
)

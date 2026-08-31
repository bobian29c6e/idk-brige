#include "otakulink_display.h"

#include "claude_sprite.h"
#include "codex_sprite.h"
#include "otakulink_core.h"
#include "otakulink_sprite.h"
#include "otakulink_state.h"

#include "driver/gpio.h"
#include "driver/ledc.h"
#include "driver/spi_master.h"
#include "esp_check.h"
#include "esp_heap_caps.h"
#include "esp_lcd_panel_io.h"
#include "esp_log.h"
#include "esp_timer.h"
#include "freertos/FreeRTOS.h"
#include "freertos/semphr.h"
#include "freertos/task.h"
#include "lvgl.h"

#include <stdio.h>
#include <stdlib.h>
#include <string.h>

#define LCD_QSPI_CS GPIO_NUM_45
#define LCD_QSPI_SCK GPIO_NUM_47
#define LCD_QSPI_D0 GPIO_NUM_21
#define LCD_QSPI_D1 GPIO_NUM_48
#define LCD_QSPI_D2 GPIO_NUM_40
#define LCD_QSPI_D3 GPIO_NUM_39
#define LCD_POWER_EN GPIO_NUM_2
#define LCD_BACKLIGHT GPIO_NUM_1
#define LCD_PIXEL_CLOCK_HZ (40 * 1000 * 1000)
#define LCD_DRAW_ROWS 20
#define NET_CHART_POINTS 120
#define NET_QUEUE_SIZE 24
#define MUSIC_COVER_W 128
#define MUSIC_COVER_H 128
#define MUSIC_TEXT_W 232
#define MUSIC_TEXT_H 84

static const char *TAG = "OTAKULINK_LCD";
static esp_lcd_panel_io_handle_t s_io;
static SemaphoreHandle_t s_lvgl_lock;
static SemaphoreHandle_t s_lcd_tx_done;
static lv_color_t *s_draw_buffer;
static lv_color_t *s_canvas;
static bool s_canvas_dirty;
static otakulink_rect_t s_canvas_dirty_area;
static lv_obj_t *s_status_label;
static lv_obj_t *s_detail_label;
static bool s_backlight_pwm_ready;
static otakulink_display_mode_t s_rendered_mode = (otakulink_display_mode_t)-1;
static lv_obj_t *s_claude_image;
static lv_obj_t *s_codex_image;
static lv_obj_t *s_claude_status;
static lv_obj_t *s_codex_status;
static lv_obj_t *s_claude_quota;
static lv_obj_t *s_codex_quota;
static lv_obj_t *s_claude_quota_text;
static lv_obj_t *s_codex_quota_text;
static lv_obj_t *s_claude_primary_quota;
static lv_obj_t *s_codex_primary_quota;
static lv_obj_t *s_claude_primary_quota_text;
static lv_obj_t *s_codex_primary_quota_text;
static lv_obj_t *s_claude_primary_reset;
static lv_obj_t *s_codex_primary_reset;
static lv_obj_t *s_claude_reset;
static lv_obj_t *s_codex_reset;
static lv_obj_t *s_claude_tokens;
static lv_obj_t *s_codex_tokens;
static lv_obj_t *s_net_down;
static lv_obj_t *s_net_up;
static lv_obj_t *s_net_stats;
static lv_obj_t *s_net_chart;
static lv_chart_series_t *s_net_rx_series;
static lv_chart_series_t *s_net_tx_series;
static lv_coord_t s_net_rx_chart[NET_CHART_POINTS];
static lv_coord_t s_net_tx_chart[NET_CHART_POINTS];
static int64_t s_net_rx_history[NET_CHART_POINTS];
static int64_t s_net_tx_history[NET_CHART_POINTS];
static int64_t s_net_queue_rx[NET_QUEUE_SIZE];
static int64_t s_net_queue_tx[NET_QUEUE_SIZE];
static size_t s_net_queue_head;
static size_t s_net_queue_count;
static int64_t s_net_seq = -1;
static lv_obj_t *s_music_title;
static lv_obj_t *s_music_artist;
static lv_obj_t *s_music_progress;
static lv_obj_t *s_music_elapsed_label;
static lv_obj_t *s_music_duration_label;
static lv_obj_t *s_music_cover_image;
static lv_obj_t *s_music_text_image;
static lv_img_dsc_t s_claude_descriptor;
static lv_img_dsc_t s_codex_descriptor;
static lv_img_dsc_t s_custom_claude_descriptor;
static lv_img_dsc_t s_custom_codex_descriptor;
static lv_img_dsc_t s_music_cover_descriptor;
static lv_img_dsc_t s_music_text_descriptor;
static uint8_t *s_custom_claude_data;
static uint8_t *s_custom_codex_data;
static otakulink_sprite_frames_info_t s_custom_claude_info;
static otakulink_sprite_frames_info_t s_custom_codex_info;
static uint8_t *s_music_cover_data;
static uint8_t *s_music_text_data;
static uint32_t s_loaded_sprite_rev;
static bool s_scene_started;

static esp_err_t lcd_send_command(uint8_t command, const void *parameters, size_t length)
{
    uint32_t qspi_command = 0x02000000u | ((uint32_t)command << 8);
    return esp_lcd_panel_io_tx_param(s_io, qspi_command, parameters, length);
}

#define LCD_COMMAND(command, ...) do { \
    const uint8_t data[] = {__VA_ARGS__}; \
    ESP_ERROR_CHECK(lcd_send_command((command), data, sizeof(data))); \
} while (0)

static void nv3041a_init(void)
{
    ESP_LOGI(TAG, "发送 NV3041A QSPI 初始化序列");
    ESP_ERROR_CHECK(lcd_send_command(0x01, NULL, 0));
    vTaskDelay(pdMS_TO_TICKS(150));
    LCD_COMMAND(0xFF, 0xA5);
    LCD_COMMAND(0x36, 0xC0);
    LCD_COMMAND(0x3A, 0x01);
    LCD_COMMAND(0x41, 0x03);
    LCD_COMMAND(0x44, 0x15);
    LCD_COMMAND(0x45, 0x15);
    LCD_COMMAND(0x7D, 0x03);
    LCD_COMMAND(0xC1, 0xAB);
    LCD_COMMAND(0xC2, 0x17);
    LCD_COMMAND(0xC3, 0x10);
    LCD_COMMAND(0xC6, 0x3A);
    LCD_COMMAND(0xC7, 0x25);
    LCD_COMMAND(0xC8, 0x11);
    LCD_COMMAND(0x7A, 0x49);
    LCD_COMMAND(0x6F, 0x2F);
    LCD_COMMAND(0x78, 0x4B);
    LCD_COMMAND(0xC9, 0x00);
    LCD_COMMAND(0x67, 0x33);
    LCD_COMMAND(0x51, 0x4B);
    LCD_COMMAND(0x52, 0x7C);
    LCD_COMMAND(0x53, 0x1C);
    LCD_COMMAND(0x54, 0x77);
    LCD_COMMAND(0x46, 0x0A);
    LCD_COMMAND(0x47, 0x2A);
    LCD_COMMAND(0x48, 0x0A);
    LCD_COMMAND(0x49, 0x1A);
    LCD_COMMAND(0x56, 0x43);
    LCD_COMMAND(0x57, 0x42);
    LCD_COMMAND(0x58, 0x3C);
    LCD_COMMAND(0x59, 0x64);
    LCD_COMMAND(0x5A, 0x41);
    LCD_COMMAND(0x5B, 0x3C);
    LCD_COMMAND(0x5C, 0x02);
    LCD_COMMAND(0x5D, 0x3C);
    LCD_COMMAND(0x5E, 0x1F);
    LCD_COMMAND(0x60, 0x80);
    LCD_COMMAND(0x61, 0x3F);
    LCD_COMMAND(0x62, 0x21);
    LCD_COMMAND(0x63, 0x07);
    LCD_COMMAND(0x64, 0xE0);
    LCD_COMMAND(0x65, 0x01);
    LCD_COMMAND(0xCA, 0x20);
    LCD_COMMAND(0xCB, 0x52);
    LCD_COMMAND(0xCC, 0x10);
    LCD_COMMAND(0xCD, 0x42);
    LCD_COMMAND(0xD0, 0x20);
    LCD_COMMAND(0xD1, 0x52);
    LCD_COMMAND(0xD2, 0x10);
    LCD_COMMAND(0xD3, 0x42);
    LCD_COMMAND(0xD4, 0x0A);
    LCD_COMMAND(0xD5, 0x32);

    LCD_COMMAND(0x80, 0x04);
    LCD_COMMAND(0xA0, 0x00);
    LCD_COMMAND(0x81, 0x07);
    LCD_COMMAND(0xA1, 0x05);
    LCD_COMMAND(0x82, 0x06);
    LCD_COMMAND(0xA2, 0x04);
    LCD_COMMAND(0x86, 0x2C);
    LCD_COMMAND(0xA6, 0x2A);
    LCD_COMMAND(0x87, 0x46);
    LCD_COMMAND(0xA7, 0x44);
    LCD_COMMAND(0x83, 0x39);
    LCD_COMMAND(0xA3, 0x39);
    LCD_COMMAND(0x84, 0x3A);
    LCD_COMMAND(0xA4, 0x3A);
    LCD_COMMAND(0x85, 0x3F);
    LCD_COMMAND(0xA5, 0x3F);
    LCD_COMMAND(0x88, 0x08);
    LCD_COMMAND(0xA8, 0x08);
    LCD_COMMAND(0x89, 0x0F);
    LCD_COMMAND(0xA9, 0x0F);
    LCD_COMMAND(0x8A, 0x17);
    LCD_COMMAND(0xAA, 0x17);
    LCD_COMMAND(0x8B, 0x10);
    LCD_COMMAND(0xAB, 0x10);
    LCD_COMMAND(0x8C, 0x16);
    LCD_COMMAND(0xAC, 0x16);
    LCD_COMMAND(0x8D, 0x14);
    LCD_COMMAND(0xAD, 0x14);
    LCD_COMMAND(0x8E, 0x11);
    LCD_COMMAND(0xAE, 0x11);
    LCD_COMMAND(0x8F, 0x14);
    LCD_COMMAND(0xAF, 0x14);
    LCD_COMMAND(0x90, 0x06);
    LCD_COMMAND(0xB0, 0x06);
    LCD_COMMAND(0x91, 0x0F);
    LCD_COMMAND(0xB1, 0x0F);
    LCD_COMMAND(0x92, 0x16);
    LCD_COMMAND(0xB2, 0x16);

    LCD_COMMAND(0xFF, 0x00);
    ESP_ERROR_CHECK(lcd_send_command(0x11, NULL, 0));
    vTaskDelay(pdMS_TO_TICKS(120));
    ESP_ERROR_CHECK(lcd_send_command(0x21, NULL, 0));
    ESP_ERROR_CHECK(lcd_send_command(0x29, NULL, 0));
    vTaskDelay(pdMS_TO_TICKS(100));
}

static bool color_tx_done(esp_lcd_panel_io_handle_t io,
                          esp_lcd_panel_io_event_data_t *event,
                          void *user_context)
{
    (void)io;
    (void)event;
    (void)user_context;
    BaseType_t high_priority_task_woken = pdFALSE;
    xSemaphoreGiveFromISR(s_lcd_tx_done, &high_priority_task_woken);
    return high_priority_task_woken == pdTRUE;
}

static void flush(lv_disp_drv_t *driver, const lv_area_t *area, lv_color_t *pixels)
{
    otakulink_rect_t requested = {
        .x1 = area->x1,
        .y1 = area->y1,
        .x2 = area->x2,
        .y2 = area->y2,
    };
    otakulink_rect_t clipped = {0};
    bool has_clipped = false;
    if (s_canvas != NULL &&
        otakulink_rect_include(&clipped, &has_clipped, &requested,
                               OTAKULINK_LCD_WIDTH, OTAKULINK_LCD_HEIGHT)) {
        const size_t source_width = (size_t)(area->x2 - area->x1 + 1);
        const size_t copy_width = (size_t)(clipped.x2 - clipped.x1 + 1);
        const size_t source_x = (size_t)(clipped.x1 - area->x1);
        for (int16_t y = clipped.y1; y <= clipped.y2; ++y) {
            const size_t source_y = (size_t)(y - area->y1);
            memcpy(s_canvas + (size_t)y * OTAKULINK_LCD_WIDTH + clipped.x1,
                   pixels + source_y * source_width + source_x,
                   copy_width * sizeof(lv_color_t));
        }
        otakulink_rect_include(&s_canvas_dirty_area, &s_canvas_dirty, &clipped,
                               OTAKULINK_LCD_WIDTH, OTAKULINK_LCD_HEIGHT);
    }
    lv_disp_flush_ready(driver);
}

static esp_err_t present_canvas(void)
{
    if (!s_canvas_dirty) {
        return ESP_OK;
    }

    const otakulink_rect_t dirty = s_canvas_dirty_area;
    s_canvas_dirty = false;
    const size_t width = (size_t)(dirty.x2 - dirty.x1 + 1);

    for (int16_t y = dirty.y1; y <= dirty.y2; y += LCD_DRAW_ROWS) {
        const int16_t remaining = dirty.y2 - y + 1;
        const int16_t rows = remaining < LCD_DRAW_ROWS ? remaining : LCD_DRAW_ROWS;
        for (int16_t row = 0; row < rows; ++row) {
            memcpy(s_draw_buffer + (size_t)row * width,
                   s_canvas + (size_t)(y + row) * OTAKULINK_LCD_WIDTH + dirty.x1,
                   width * sizeof(lv_color_t));
        }

        const uint16_t x1 = (uint16_t)dirty.x1;
        const uint16_t x2 = (uint16_t)dirty.x2;
        const uint16_t y1 = (uint16_t)y;
        const uint16_t y2 = (uint16_t)(y + rows - 1);
        const uint8_t columns[] = {x1 >> 8, x1 & 0xFF, x2 >> 8, x2 & 0xFF};
        const uint8_t row_window[] = {y1 >> 8, y1 & 0xFF, y2 >> 8, y2 & 0xFF};

        while (xSemaphoreTake(s_lcd_tx_done, 0) == pdTRUE) {
        }
        esp_err_t err = lcd_send_command(0x2A, columns, sizeof(columns));
        if (err == ESP_OK) {
            err = lcd_send_command(0x2B, row_window, sizeof(row_window));
        }
        if (err == ESP_OK) {
            err = esp_lcd_panel_io_tx_color(s_io, 0x32002C00, s_draw_buffer,
                                            width * (size_t)rows * sizeof(lv_color_t));
        }
        if (err == ESP_OK &&
            xSemaphoreTake(s_lcd_tx_done, pdMS_TO_TICKS(1000)) != pdTRUE) {
            err = ESP_ERR_TIMEOUT;
        }
        if (err != ESP_OK) {
            otakulink_rect_include(&s_canvas_dirty_area, &s_canvas_dirty, &dirty,
                                   OTAKULINK_LCD_WIDTH, OTAKULINK_LCD_HEIGHT);
            ESP_LOGE(TAG, "屏幕画布提交失败: %s", esp_err_to_name(err));
            return err;
        }
    }
    return ESP_OK;
}

static void tick(void *argument)
{
    (void)argument;
    lv_tick_inc(2);
}

static void lvgl_task(void *argument)
{
    (void)argument;
    while (true) {
        if (xSemaphoreTakeRecursive(s_lvgl_lock, portMAX_DELAY) == pdTRUE) {
            uint32_t wait_ms = lv_timer_handler();
            present_canvas();
            xSemaphoreGiveRecursive(s_lvgl_lock);
            wait_ms = wait_ms < 5 ? 5 : wait_ms;
            wait_ms = wait_ms > 20 ? 20 : wait_ms;
            vTaskDelay(pdMS_TO_TICKS(wait_ms));
        }
    }
}

static void build_boot_screen(void)
{
    lv_obj_t *screen = lv_scr_act();
    lv_obj_set_style_bg_color(screen, lv_color_black(), 0);
    lv_obj_set_style_bg_opa(screen, LV_OPA_COVER, 0);

    lv_obj_t *brand = lv_label_create(screen);
    lv_label_set_text(brand, "OtakuLink");
    lv_obj_set_style_text_font(brand, &lv_font_montserrat_28, 0);
    lv_obj_set_style_text_color(brand, lv_color_hex(0xF5F7FA), 0);
    lv_obj_align(brand, LV_ALIGN_CENTER, 0, -44);

    s_status_label = lv_label_create(screen);
    lv_obj_set_style_text_font(s_status_label, &lv_font_montserrat_20, 0);
    lv_obj_set_style_text_color(s_status_label, lv_color_hex(0x75D69C), 0);
    lv_obj_align(s_status_label, LV_ALIGN_CENTER, 0, 10);

    s_detail_label = lv_label_create(screen);
    lv_obj_set_width(s_detail_label, 440);
    lv_obj_set_style_text_align(s_detail_label, LV_TEXT_ALIGN_CENTER, 0);
    lv_obj_set_style_text_color(s_detail_label, lv_color_hex(0xAAB5C2), 0);
    lv_obj_align(s_detail_label, LV_ALIGN_CENTER, 0, 44);
}

static lv_obj_t *label(lv_obj_t *parent, const char *text, const lv_font_t *font,
                       lv_color_t color, int x, int y, int width)
{
    lv_obj_t *object = lv_label_create(parent);
    lv_label_set_text(object, text);
    lv_obj_set_pos(object, x, y);
    lv_obj_set_width(object, width);
    lv_obj_set_style_text_font(object, font, 0);
    lv_obj_set_style_text_color(object, color, 0);
    lv_obj_set_style_text_align(object, LV_TEXT_ALIGN_CENTER, 0);
    lv_label_set_long_mode(object, LV_LABEL_LONG_DOT);
    return object;
}

static void reset_scene(void)
{
    lv_obj_clean(lv_scr_act());
    lv_obj_set_style_bg_color(lv_scr_act(), lv_color_black(), 0);
    lv_obj_set_style_bg_opa(lv_scr_act(), LV_OPA_COVER, 0);
    s_claude_image = NULL;
    s_codex_image = NULL;
    s_claude_status = NULL;
    s_codex_status = NULL;
    s_claude_quota = NULL;
    s_codex_quota = NULL;
    s_claude_quota_text = NULL;
    s_codex_quota_text = NULL;
    s_claude_primary_quota = NULL;
    s_codex_primary_quota = NULL;
    s_claude_primary_quota_text = NULL;
    s_codex_primary_quota_text = NULL;
    s_claude_primary_reset = NULL;
    s_codex_primary_reset = NULL;
    s_claude_reset = NULL;
    s_codex_reset = NULL;
    s_claude_tokens = NULL;
    s_codex_tokens = NULL;
    s_net_down = NULL;
    s_net_up = NULL;
    s_net_stats = NULL;
    s_net_chart = NULL;
    s_net_rx_series = NULL;
    s_net_tx_series = NULL;
    s_music_cover_image = NULL;
    s_music_text_image = NULL;
    s_music_title = NULL;
    s_music_artist = NULL;
    s_music_progress = NULL;
    s_music_elapsed_label = NULL;
    s_music_duration_label = NULL;
    s_status_label = NULL;
    s_detail_label = NULL;
}

static void prepare_sprite_descriptors(unsigned frame)
{
    s_claude_descriptor.header.always_zero = 0;
    s_claude_descriptor.header.w = CLAUDE_SPRITE_W;
    s_claude_descriptor.header.h = CLAUDE_SPRITE_H;
    s_claude_descriptor.header.cf = LV_IMG_CF_TRUE_COLOR;
    s_claude_descriptor.data_size = CLAUDE_SPRITE_W * CLAUDE_SPRITE_H * sizeof(uint16_t);
    s_claude_descriptor.data = (const uint8_t *)claude_sprite_frames[frame % CLAUDE_SPRITE_FRAMES];

    s_codex_descriptor.header.always_zero = 0;
    s_codex_descriptor.header.w = CODEX_SPRITE_W;
    s_codex_descriptor.header.h = CODEX_SPRITE_H;
    s_codex_descriptor.header.cf = LV_IMG_CF_TRUE_COLOR;
    s_codex_descriptor.data_size = CODEX_SPRITE_W * CODEX_SPRITE_H * sizeof(uint16_t);
    s_codex_descriptor.data = (const uint8_t *)codex_sprite_frames[frame % CODEX_SPRITE_FRAMES];
}

static lv_obj_t *create_sprite(bool claude, const lv_img_dsc_t *descriptor,
                               int x, int y, int zoom)
{
    const lv_img_dsc_t *custom = claude ? &s_custom_claude_descriptor
                                         : &s_custom_codex_descriptor;
    lv_obj_t *image;
    if (custom->data != NULL) {
        image = lv_img_create(lv_scr_act());
        lv_img_set_src(image, custom);
        ESP_LOGI(TAG, "%s 自定义 RGB565 动画对象已创建", claude ? "Claude" : "Codex");
    } else {
        image = lv_img_create(lv_scr_act());
        lv_img_set_src(image, descriptor);
    }
    lv_img_set_zoom(image, zoom);
    lv_obj_set_pos(image, x, y);
    return image;
}

static void load_custom_sprite(bool claude, bool enabled,
                               uint8_t **data, lv_img_dsc_t *descriptor,
                               otakulink_sprite_frames_info_t *info)
{
    free(*data);
    *data = NULL;
    memset(descriptor, 0, sizeof(*descriptor));
    memset(info, 0, sizeof(*info));
    if (!enabled || !otakulink_sprite_frames_exist(claude)) {
        if (enabled) {
            ESP_LOGW(TAG, "%s 自定义 GIF 尚未同步 RGB565 帧，暂用内置桌宠",
                     claude ? "Claude" : "Codex");
        }
        return;
    }

    FILE *file = fopen(otakulink_sprite_frames_path(claude), "rb");
    if (file == NULL || fseek(file, 0, SEEK_END) != 0) {
        if (file != NULL) {
            fclose(file);
        }
        return;
    }
    long file_size = ftell(file);
    if (file_size <= 0 || file_size > OTAKULINK_SPRITE_MAX_BYTES ||
        fseek(file, 0, SEEK_SET) != 0) {
        fclose(file);
        return;
    }
    uint8_t *buffer = heap_caps_malloc((size_t)file_size,
                                       MALLOC_CAP_SPIRAM | MALLOC_CAP_8BIT);
    if (buffer == NULL || fread(buffer, 1, (size_t)file_size, file) != (size_t)file_size) {
        free(buffer);
        fclose(file);
        return;
    }
    fclose(file);
    if (!otakulink_sprite_frames_validate(buffer, (size_t)file_size, info)) {
        free(buffer);
        memset(info, 0, sizeof(*info));
        return;
    }
    *data = buffer;
    descriptor->header.always_zero = 0;
    descriptor->header.cf = LV_IMG_CF_TRUE_COLOR;
    descriptor->header.w = info->width;
    descriptor->header.h = info->height;
    descriptor->data_size = (uint32_t)info->frame_bytes;
    descriptor->data = info->pixel_data;
    ESP_LOGI(TAG, "%s 自定义 RGB565 帧已载入 PSRAM frames=%u delay=%ums size=%ld",
             claude ? "Claude" : "Codex", info->frame_count,
             info->frame_delay_ms, file_size);
}

static void reload_custom_sprites(const otakulink_state_snapshot_t *state)
{
    reset_scene();
    load_custom_sprite(true, state->claude_custom,
                       &s_custom_claude_data, &s_custom_claude_descriptor,
                       &s_custom_claude_info);
    load_custom_sprite(false, state->codex_custom,
                       &s_custom_codex_data, &s_custom_codex_descriptor,
                       &s_custom_codex_info);
    s_loaded_sprite_rev = state->sprite_rev;
    s_rendered_mode = (otakulink_display_mode_t)-1;
}

static void update_custom_sprite_frame(lv_obj_t *image, lv_img_dsc_t *descriptor,
                                       const otakulink_sprite_frames_info_t *info,
                                       uint32_t now_ms)
{
    if (image == NULL || descriptor->data == NULL || info->frame_count == 0) {
        return;
    }
    size_t frame = (now_ms / info->frame_delay_ms) % info->frame_count;
    descriptor->data = info->pixel_data + frame * info->frame_bytes;
    lv_img_set_src(image, descriptor);
    lv_obj_invalidate(image);
}

static lv_obj_t *create_quota_bar(int x, int y, int width, lv_color_t color)
{
    lv_obj_t *bar = lv_bar_create(lv_scr_act());
    lv_obj_set_pos(bar, x, y);
    lv_obj_set_size(bar, width, 8);
    lv_bar_set_range(bar, 0, 100);
    lv_obj_set_style_bg_color(bar, lv_color_hex(0x303842), LV_PART_MAIN);
    lv_obj_set_style_bg_color(bar, color, LV_PART_INDICATOR);
    lv_obj_set_style_radius(bar, 2, LV_PART_MAIN);
    lv_obj_set_style_radius(bar, 2, LV_PART_INDICATOR);
    return bar;
}

static void build_dual_page(void)
{
    reset_scene();
    prepare_sprite_descriptors(0);
    label(lv_scr_act(), "CLAUDE", &lv_font_montserrat_20, lv_color_hex(0xE69B6C), 18, 10, 204);
    label(lv_scr_act(), "CODEX", &lv_font_montserrat_20, lv_color_hex(0x69D6A5), 258, 10, 204);
    s_claude_image = create_sprite(true, &s_claude_descriptor, 64, 43, 256);
    s_codex_image = create_sprite(false, &s_codex_descriptor, 300, 43, 256);
    s_claude_status = label(lv_scr_act(), "offline", &lv_font_montserrat_14,
                            lv_color_hex(0xB8C0CC), 20, 169, 200);
    s_codex_status = label(lv_scr_act(), "offline", &lv_font_montserrat_14,
                           lv_color_hex(0xB8C0CC), 260, 169, 200);
    s_claude_quota = create_quota_bar(30, 201, 180, lv_color_hex(0xE69B6C));
    s_codex_quota = create_quota_bar(270, 201, 180, lv_color_hex(0x69D6A5));
    s_claude_quota_text = label(lv_scr_act(), "WEEK --", &lv_font_montserrat_14,
                                lv_color_hex(0x7F8A98), 30, 218, 180);
    s_codex_quota_text = label(lv_scr_act(), "WEEK --", &lv_font_montserrat_14,
                               lv_color_hex(0x7F8A98), 270, 218, 180);
}

static void build_agent_page(bool claude)
{
    reset_scene();
    prepare_sprite_descriptors(0);
    lv_color_t accent = lv_color_hex(claude ? 0xE69B6C : 0x69D6A5);
    label(lv_scr_act(), claude ? "CLAUDE" : "CODEX", &lv_font_montserrat_28,
          accent, 245, 24, 210);
    if (claude) {
        s_claude_image = create_sprite(true, &s_claude_descriptor, 42, 56, 320);
        s_claude_status = label(lv_scr_act(), "offline", &lv_font_montserrat_20,
                                lv_color_hex(0xF5F7FA), 245, 72, 210);
        s_claude_quota_text = label(lv_scr_act(), "--%", &lv_font_montserrat_28,
                                    accent, 245, 116, 210);
        s_claude_quota = create_quota_bar(260, 158, 180, accent);
        s_claude_reset = label(lv_scr_act(), "RESET --", &lv_font_montserrat_14,
                               lv_color_hex(0x8E99A7), 245, 180, 210);
        s_claude_primary_quota_text = label(lv_scr_act(), "5H --", &lv_font_montserrat_20,
                                            accent, 245, 98, 210);
        s_claude_primary_quota = create_quota_bar(260, 125, 180, accent);
        s_claude_primary_reset = label(lv_scr_act(), "RESET --", &lv_font_montserrat_14,
                                       lv_color_hex(0x8E99A7), 245, 138, 210);
        s_claude_tokens = label(lv_scr_act(), "TOKENS 0", &lv_font_montserrat_20,
                                lv_color_hex(0xF5F7FA), 245, 229, 210);
    } else {
        s_codex_image = create_sprite(false, &s_codex_descriptor, 38, 56, 320);
        s_codex_status = label(lv_scr_act(), "offline", &lv_font_montserrat_20,
                               lv_color_hex(0xF5F7FA), 245, 72, 210);
        s_codex_quota_text = label(lv_scr_act(), "--%", &lv_font_montserrat_28,
                                   accent, 245, 116, 210);
        s_codex_quota = create_quota_bar(260, 158, 180, accent);
        s_codex_reset = label(lv_scr_act(), "RESET --", &lv_font_montserrat_14,
                              lv_color_hex(0x8E99A7), 245, 180, 210);
        s_codex_primary_quota_text = label(lv_scr_act(), "5H --", &lv_font_montserrat_20,
                                           accent, 245, 98, 210);
        s_codex_primary_quota = create_quota_bar(260, 125, 180, accent);
        s_codex_primary_reset = label(lv_scr_act(), "RESET --", &lv_font_montserrat_14,
                                      lv_color_hex(0x8E99A7), 245, 138, 210);
        s_codex_tokens = label(lv_scr_act(), "TOKENS 0", &lv_font_montserrat_20,
                               lv_color_hex(0xF5F7FA), 245, 229, 210);
    }
}

static void build_net_page(void)
{
    reset_scene();
    label(lv_scr_act(), "DOWNLOAD", &lv_font_montserrat_14, lv_color_hex(0x7F8A98), 12, 8, 180);
    label(lv_scr_act(), "UPLOAD", &lv_font_montserrat_14, lv_color_hex(0x7F8A98), 288, 8, 180);
    s_net_down = label(lv_scr_act(), "0 B/s", &lv_font_montserrat_28,
                       lv_color_hex(0x69D6A5), 12, 25, 210);
    s_net_up = label(lv_scr_act(), "0 B/s", &lv_font_montserrat_28,
                     lv_color_hex(0xFFD166), 258, 25, 210);
    s_net_chart = lv_chart_create(lv_scr_act());
    lv_obj_set_pos(s_net_chart, 0, 68);
    lv_obj_set_size(s_net_chart, 480, 168);
    lv_chart_set_type(s_net_chart, LV_CHART_TYPE_LINE);
    lv_chart_set_point_count(s_net_chart, 120);
    lv_chart_set_range(s_net_chart, LV_CHART_AXIS_PRIMARY_Y, 0, 100);
    lv_obj_set_style_bg_color(s_net_chart, lv_color_black(), 0);
    lv_obj_set_style_border_width(s_net_chart, 0, 0);
    lv_obj_set_style_line_color(s_net_chart, lv_color_hex(0x28313B), LV_PART_MAIN);
    lv_obj_set_style_size(s_net_chart, 0, LV_PART_INDICATOR);
    s_net_rx_series = lv_chart_add_series(s_net_chart, lv_color_hex(0x69D6A5), LV_CHART_AXIS_PRIMARY_Y);
    s_net_tx_series = lv_chart_add_series(s_net_chart, lv_color_hex(0xFFD166), LV_CHART_AXIS_PRIMARY_Y);
    lv_chart_set_ext_y_array(s_net_chart, s_net_rx_series, s_net_rx_chart);
    lv_chart_set_ext_y_array(s_net_chart, s_net_tx_series, s_net_tx_chart);
    s_net_stats = label(lv_scr_act(), "CPU --   MEM --", &lv_font_montserrat_14,
                        lv_color_hex(0xAAB5C2), 0, 244, 480);
}

static void build_music_page(void)
{
    reset_scene();
    lv_obj_t *now_playing = label(lv_scr_act(), "NOW PLAYING", &lv_font_montserrat_14,
                                  lv_color_hex(0x69D6A5), 20, 14, 180);
    lv_obj_set_style_text_align(now_playing, LV_TEXT_ALIGN_LEFT, 0);
    lv_obj_t *cover = lv_obj_create(lv_scr_act());
    lv_obj_set_pos(cover, 20, 45);
    lv_obj_set_size(cover, 184, 184);
    lv_obj_set_style_bg_color(cover, lv_color_black(), 0);
    lv_obj_set_style_border_width(cover, 1, 0);
    lv_obj_set_style_border_color(cover, lv_color_hex(0x303842), 0);
    lv_obj_set_style_radius(cover, 0, 0);
    label(cover, "MUSIC", &lv_font_montserrat_20, lv_color_hex(0x7F8A98), 0, 80, 184);
    s_music_cover_image = lv_img_create(lv_scr_act());
    lv_obj_set_pos(s_music_cover_image, 48, 73);
    lv_img_set_zoom(s_music_cover_image, 368);
    if (s_music_cover_descriptor.data != NULL) {
        lv_img_set_src(s_music_cover_image, &s_music_cover_descriptor);
    } else {
        lv_obj_add_flag(s_music_cover_image, LV_OBJ_FLAG_HIDDEN);
    }
    s_music_title = label(lv_scr_act(), "No music", &lv_font_montserrat_20,
                          lv_color_hex(0xF5F7FA), 224, 45, 232);
    lv_obj_set_style_text_align(s_music_title, LV_TEXT_ALIGN_LEFT, 0);
    s_music_artist = label(lv_scr_act(), "", &lv_font_montserrat_14,
                           lv_color_hex(0xAAB5C2), 224, 126, 232);
    lv_obj_set_style_text_align(s_music_artist, LV_TEXT_ALIGN_LEFT, 0);
    s_music_text_image = lv_img_create(lv_scr_act());
    lv_obj_set_pos(s_music_text_image, 224, 45);
    if (s_music_text_descriptor.data != NULL) {
        lv_img_set_src(s_music_text_image, &s_music_text_descriptor);
        lv_obj_add_flag(s_music_title, LV_OBJ_FLAG_HIDDEN);
        lv_obj_add_flag(s_music_artist, LV_OBJ_FLAG_HIDDEN);
    } else {
        lv_obj_add_flag(s_music_text_image, LV_OBJ_FLAG_HIDDEN);
    }
    s_music_progress = lv_bar_create(lv_scr_act());
    lv_obj_set_pos(s_music_progress, 224, 195);
    lv_obj_set_size(s_music_progress, 232, 8);
    lv_bar_set_range(s_music_progress, 0, 1000);
    lv_obj_set_style_bg_color(s_music_progress, lv_color_hex(0x303842), LV_PART_MAIN);
    lv_obj_set_style_bg_color(s_music_progress, lv_color_hex(0x69D6A5), LV_PART_INDICATOR);
    lv_obj_set_style_radius(s_music_progress, 4, LV_PART_MAIN);
    lv_obj_set_style_radius(s_music_progress, 4, LV_PART_INDICATOR);
    s_music_elapsed_label = label(lv_scr_act(), "0:00", &lv_font_montserrat_14,
                                  lv_color_hex(0xAAB5C2), 224, 212, 90);
    lv_obj_set_style_text_align(s_music_elapsed_label, LV_TEXT_ALIGN_LEFT, 0);
    s_music_duration_label = label(lv_scr_act(), "0:00", &lv_font_montserrat_14,
                                   lv_color_hex(0xAAB5C2), 366, 212, 90);
    lv_obj_set_style_text_align(s_music_duration_label, LV_TEXT_ALIGN_RIGHT, 0);
}

static bool text_is_ascii(const char *text)
{
    if (text == NULL) {
        return true;
    }
    while (*text != '\0') {
        if ((unsigned char)*text >= 0x80) {
            return false;
        }
        ++text;
    }
    return true;
}

static void build_page(otakulink_display_mode_t mode)
{
    if (mode == OTAKULINK_MODE_CLAUDE) {
        build_agent_page(true);
    } else if (mode == OTAKULINK_MODE_CODEX) {
        build_agent_page(false);
    } else if (mode == OTAKULINK_MODE_NET) {
        build_net_page();
    } else if (mode == OTAKULINK_MODE_MUSIC) {
        build_music_page();
    } else {
        build_dual_page();
    }
    s_rendered_mode = mode;
}

static void format_speed(char *out, size_t size, int64_t bps)
{
    if (bps >= 1000000) {
        snprintf(out, size, "%.1f MB/s", (double)bps / 1000000.0);
    } else if (bps >= 1000) {
        snprintf(out, size, "%.0f KB/s", (double)bps / 1000.0);
    } else {
        snprintf(out, size, "%lld B/s", (long long)bps);
    }
}

static void format_reset(char *out, size_t size, int minutes)
{
    if (minutes < 0) {
        snprintf(out, size, "RESET --");
    } else if (minutes >= 1440) {
        snprintf(out, size, "RESET %dd %dh", minutes / 1440, (minutes % 1440) / 60);
    } else if (minutes >= 60) {
        snprintf(out, size, "RESET %dh %dm", minutes / 60, minutes % 60);
    } else {
        snprintf(out, size, "RESET %dm", minutes);
    }
}

static void render_agent(lv_obj_t *status_label, lv_obj_t *primary_quota_bar,
                         lv_obj_t *primary_quota_text, lv_obj_t *primary_reset_label,
                         lv_obj_t *quota_bar, lv_obj_t *quota_text, lv_obj_t *reset_label,
                         lv_obj_t *tokens_label,
                         const otakulink_agent_state_t *agent)
{
    bool show_primary = agent->primary_pct >= 0 && primary_quota_text != NULL;
    double used_pct = otakulink_effective_quota_pct(agent->primary_pct, agent->weekly_pct);
    double quota_pct = otakulink_remaining_quota_pct(used_pct);
    if (status_label != NULL) {
        lv_label_set_text(status_label, agent->status);
        lv_obj_set_style_text_color(status_label,
                                    agent->needs_input ? lv_color_hex(0xFF453A)
                                                       : lv_color_hex(0xF5F7FA), 0);
    }
    if (primary_quota_text != NULL) {
        if (show_primary) {
            double primary_remaining = otakulink_remaining_quota_pct(agent->primary_pct);
            char text[24];
            char reset[32];
            snprintf(text, sizeof(text), "5H %.0f%%", primary_remaining >= 0 ? primary_remaining : 0);
            format_reset(reset, sizeof(reset), agent->primary_reset_min);
            lv_label_set_text(primary_quota_text, primary_remaining >= 0 ? text : "5H --");
            lv_label_set_text(primary_reset_label, reset);
            lv_bar_set_value(primary_quota_bar, primary_remaining >= 0 ? (int)primary_remaining : 0,
                             LV_ANIM_OFF);
            lv_obj_clear_flag(primary_quota_text, LV_OBJ_FLAG_HIDDEN);
            lv_obj_clear_flag(primary_reset_label, LV_OBJ_FLAG_HIDDEN);
            lv_obj_clear_flag(primary_quota_bar, LV_OBJ_FLAG_HIDDEN);
            lv_obj_set_pos(quota_text, 245, 157);
            lv_obj_set_pos(quota_bar, 260, 184);
            lv_obj_set_pos(reset_label, 245, 197);
            lv_obj_set_style_text_font(quota_text, &lv_font_montserrat_20, 0);
        } else {
            lv_obj_add_flag(primary_quota_text, LV_OBJ_FLAG_HIDDEN);
            lv_obj_add_flag(primary_reset_label, LV_OBJ_FLAG_HIDDEN);
            lv_obj_add_flag(primary_quota_bar, LV_OBJ_FLAG_HIDDEN);
            lv_obj_set_pos(quota_text, 245, 116);
            lv_obj_set_pos(quota_bar, 260, 158);
            lv_obj_set_pos(reset_label, 245, 180);
            lv_obj_set_style_text_font(quota_text, &lv_font_montserrat_28, 0);
        }
    }
    if (quota_bar != NULL) {
        double weekly_used = show_primary ? agent->weekly_pct : used_pct;
        quota_pct = otakulink_remaining_quota_pct(weekly_used);
        int value = quota_pct >= 0 ? (int)quota_pct : 0;
        lv_bar_set_value(quota_bar, value < 0 ? 0 : (value > 100 ? 100 : value), LV_ANIM_OFF);
    }
    if (quota_text != NULL) {
        char text[24];
        const char *quota_label = primary_quota_text == NULL && agent->primary_pct >= 0
                                      ? "5H" : "WEEK";
        if (tokens_label != NULL) {
            snprintf(text, sizeof(text), "%.0f%%", quota_pct >= 0 ? quota_pct : 0);
        } else {
            snprintf(text, sizeof(text), "%s %.0f%%", quota_label,
                     quota_pct >= 0 ? quota_pct : 0);
        }
        lv_label_set_text(quota_text, quota_pct >= 0 ? text
                                                    : (tokens_label != NULL ? "--%"
                                                                          : (quota_label[0] == '5' ? "5H --" : "WEEK --")));
    }
    if (reset_label != NULL) {
        char text[32];
        format_reset(text, sizeof(text), show_primary ? agent->weekly_reset_min
                                                       : (agent->primary_pct >= 0
                                                          ? agent->primary_reset_min : agent->weekly_reset_min));
        lv_label_set_text(reset_label, text);
    }
    if (tokens_label != NULL) {
        char compact[24];
        char text[40];
        otakulink_format_token_count(compact, sizeof(compact), agent->tokens_today);
        snprintf(text, sizeof(text), "TOKENS %s", compact);
        lv_label_set_text(tokens_label, text);
    }
}

static void ingest_net_samples(const otakulink_state_snapshot_t *state)
{
    if (state->net_sample_count == NET_CHART_POINTS && state->net_seq != s_net_seq) {
        memcpy(s_net_rx_history, state->net_rx_samples, sizeof(s_net_rx_history));
        memcpy(s_net_tx_history, state->net_tx_samples, sizeof(s_net_tx_history));
        s_net_queue_head = 0;
        s_net_queue_count = 0;
        s_net_seq = state->net_seq;
    } else {
    size_t fresh = otakulink_net_fresh_sample_count(
        s_net_seq, state->net_seq, state->net_sample_count);
    size_t first = state->net_sample_count - fresh;
    for (size_t i = first; i < state->net_sample_count; ++i) {
        if (s_net_queue_count >= NET_QUEUE_SIZE) {
            break;
        }
        size_t tail = (s_net_queue_head + s_net_queue_count) % NET_QUEUE_SIZE;
        s_net_queue_rx[tail] = state->net_rx_samples[i];
        s_net_queue_tx[tail] = state->net_tx_samples[i];
        ++s_net_queue_count;
    }
    if (state->net_seq >= 0) {
        s_net_seq = state->net_seq;
    }
    if (s_net_queue_count == 0) {
        return;
    }
    memmove(s_net_rx_history, s_net_rx_history + 1,
            sizeof(s_net_rx_history[0]) * (NET_CHART_POINTS - 1));
    memmove(s_net_tx_history, s_net_tx_history + 1,
            sizeof(s_net_tx_history[0]) * (NET_CHART_POINTS - 1));
    s_net_rx_history[NET_CHART_POINTS - 1] = s_net_queue_rx[s_net_queue_head];
    s_net_tx_history[NET_CHART_POINTS - 1] = s_net_queue_tx[s_net_queue_head];
    s_net_queue_head = (s_net_queue_head + 1) % NET_QUEUE_SIZE;
    --s_net_queue_count;
    }

    int64_t peak = 10240;
    for (size_t i = 0; i < NET_CHART_POINTS; ++i) {
        if (s_net_rx_history[i] > peak) peak = s_net_rx_history[i];
        if (s_net_tx_history[i] > peak) peak = s_net_tx_history[i];
    }
    for (size_t i = 0; i < NET_CHART_POINTS; ++i) {
        s_net_rx_chart[i] = (lv_coord_t)(s_net_rx_history[i] * 100 / peak);
        s_net_tx_chart[i] = (lv_coord_t)(s_net_tx_history[i] * 100 / peak);
    }
    lv_chart_refresh(s_net_chart);
}

static void render_page(const otakulink_state_snapshot_t *state, uint32_t now_ms, unsigned frame)
{
    if (s_loaded_sprite_rev != state->sprite_rev) {
        reload_custom_sprites(state);
    }
    if (s_rendered_mode != state->mode) {
        build_page(state->mode);
    }
    prepare_sprite_descriptors(frame);
    if (s_custom_claude_data != NULL) {
        update_custom_sprite_frame(s_claude_image, &s_custom_claude_descriptor,
                                   &s_custom_claude_info, now_ms);
    } else if (s_claude_image != NULL) {
        lv_img_set_src(s_claude_image, &s_claude_descriptor);
    }
    if (s_custom_codex_data != NULL) {
        update_custom_sprite_frame(s_codex_image, &s_custom_codex_descriptor,
                                   &s_custom_codex_info, now_ms);
    } else if (s_codex_image != NULL) {
        lv_img_set_src(s_codex_image, &s_codex_descriptor);
    }
    render_agent(s_claude_status, s_claude_primary_quota, s_claude_primary_quota_text,
                 s_claude_primary_reset, s_claude_quota, s_claude_quota_text,
                 s_claude_reset, s_claude_tokens, &state->claude);
    render_agent(s_codex_status, s_codex_primary_quota, s_codex_primary_quota_text,
                 s_codex_primary_reset, s_codex_quota, s_codex_quota_text,
                 s_codex_reset, s_codex_tokens, &state->codex);

    if (state->mode == OTAKULINK_MODE_NET && s_net_chart != NULL) {
        char down[32];
        char up[32];
        char stats[48];
        format_speed(down, sizeof(down), state->net_rx_bps);
        format_speed(up, sizeof(up), state->net_tx_bps);
        snprintf(stats, sizeof(stats), "CPU %s%d%%   MEM %s%d%%",
                 state->net_cpu_pct < 0 ? "-" : "", state->net_cpu_pct < 0 ? 0 : state->net_cpu_pct,
                 state->net_mem_pct < 0 ? "-" : "", state->net_mem_pct < 0 ? 0 : state->net_mem_pct);
        lv_label_set_text(s_net_down, down);
        lv_label_set_text(s_net_up, up);
        lv_label_set_text(s_net_stats, stats);
        ingest_net_samples(state);
    }
    if (state->mode == OTAKULINK_MODE_MUSIC && s_music_title != NULL) {
        bool bitmap_text = s_music_text_descriptor.data != NULL;
        if (bitmap_text) {
            lv_obj_add_flag(s_music_title, LV_OBJ_FLAG_HIDDEN);
            lv_obj_add_flag(s_music_artist, LV_OBJ_FLAG_HIDDEN);
        } else {
            const char *fallback_title = state->music_title[0] == '\0'
                                             ? "No music"
                                             : text_is_ascii(state->music_title)
                                                   ? state->music_title
                                                   : "Loading track...";
            lv_label_set_text(s_music_title, fallback_title);
            lv_label_set_text(s_music_artist,
                              text_is_ascii(state->music_artist) ? state->music_artist : "");
            lv_obj_clear_flag(s_music_title, LV_OBJ_FLAG_HIDDEN);
            lv_obj_clear_flag(s_music_artist, LV_OBJ_FLAG_HIDDEN);
        }
        int progress = state->music_duration > 0
                           ? state->music_elapsed * 1000 / state->music_duration
                           : 0;
        lv_bar_set_value(s_music_progress, progress < 0 ? 0 : (progress > 1000 ? 1000 : progress),
                         LV_ANIM_OFF);
        char elapsed[16];
        char duration[16];
        lv_label_set_text(s_music_elapsed_label,
                          otakulink_format_media_time(elapsed, sizeof(elapsed), state->music_elapsed));
        lv_label_set_text(s_music_duration_label,
                          otakulink_format_media_time(duration, sizeof(duration), state->music_duration));
    }

}

static void scene_task(void *argument)
{
    (void)argument;
    vTaskDelay(pdMS_TO_TICKS(1500));
    while (true) {
        otakulink_state_snapshot_t state;
        otakulink_state_get(&state);
        uint32_t now_ms = (uint32_t)(esp_timer_get_time() / 1000);
        if (xSemaphoreTakeRecursive(s_lvgl_lock, pdMS_TO_TICKS(100)) == pdTRUE) {
            render_page(&state, now_ms, now_ms / 250u);
            xSemaphoreGiveRecursive(s_lvgl_lock);
        }
        vTaskDelay(pdMS_TO_TICKS(50));
    }
}

esp_err_t otakulink_display_init(void)
{
    gpio_config_t outputs = {
        .pin_bit_mask = (1ULL << LCD_POWER_EN) | (1ULL << LCD_BACKLIGHT),
        .mode = GPIO_MODE_OUTPUT,
    };
    ESP_RETURN_ON_ERROR(gpio_config(&outputs), TAG, "配置屏幕电源失败");
    gpio_set_level(LCD_POWER_EN, 1);
    gpio_set_level(LCD_BACKLIGHT, 1);
    ESP_LOGI(TAG, "屏幕供电 GPIO2=1，背光 GPIO1=1");
    vTaskDelay(pdMS_TO_TICKS(50));

    const ledc_timer_config_t backlight_timer = {
        .speed_mode = LEDC_LOW_SPEED_MODE,
        .duty_resolution = LEDC_TIMER_13_BIT,
        .timer_num = LEDC_TIMER_0,
        .freq_hz = 5000,
        .clk_cfg = LEDC_AUTO_CLK,
    };
    const ledc_channel_config_t backlight_channel = {
        .gpio_num = LCD_BACKLIGHT,
        .speed_mode = LEDC_LOW_SPEED_MODE,
        .channel = LEDC_CHANNEL_0,
        .intr_type = LEDC_INTR_DISABLE,
        .timer_sel = LEDC_TIMER_0,
        .duty = 8191,
        .hpoint = 0,
    };
    ESP_RETURN_ON_ERROR(ledc_timer_config(&backlight_timer), TAG, "配置背光 PWM 定时器失败");
    ESP_RETURN_ON_ERROR(ledc_channel_config(&backlight_channel), TAG, "配置背光 PWM 通道失败");
    s_backlight_pwm_ready = true;

    spi_bus_config_t bus = {
        .sclk_io_num = LCD_QSPI_SCK,
        .data0_io_num = LCD_QSPI_D0,
        .data1_io_num = LCD_QSPI_D1,
        .data2_io_num = LCD_QSPI_D2,
        .data3_io_num = LCD_QSPI_D3,
        .max_transfer_sz = OTAKULINK_LCD_WIDTH * 40 * sizeof(lv_color_t) + 128,
        .flags = SPICOMMON_BUSFLAG_MASTER | SPICOMMON_BUSFLAG_QUAD,
    };
    ESP_RETURN_ON_ERROR(spi_bus_initialize(SPI3_HOST, &bus, SPI_DMA_CH_AUTO),
                        TAG, "初始化 LCD QSPI 总线失败");

    lv_init();
    lv_extra_init();
    s_lvgl_lock = xSemaphoreCreateRecursiveMutex();
    if (s_lvgl_lock == NULL) {
        return ESP_ERR_NO_MEM;
    }

    const size_t pixel_count = OTAKULINK_LCD_WIDTH * LCD_DRAW_ROWS;
    const size_t canvas_pixels = OTAKULINK_LCD_WIDTH * OTAKULINK_LCD_HEIGHT;
    s_draw_buffer = heap_caps_malloc(pixel_count * sizeof(lv_color_t),
                                     MALLOC_CAP_INTERNAL | MALLOC_CAP_DMA);
    s_canvas = heap_caps_calloc(canvas_pixels, sizeof(lv_color_t),
                                MALLOC_CAP_SPIRAM | MALLOC_CAP_8BIT);
    s_lcd_tx_done = xSemaphoreCreateBinary();
    if (s_draw_buffer == NULL || s_canvas == NULL || s_lcd_tx_done == NULL) {
        return ESP_ERR_NO_MEM;
    }

    static lv_disp_draw_buf_t draw_buffer;
    static lv_disp_drv_t display_driver;
    lv_disp_draw_buf_init(&draw_buffer, s_draw_buffer, NULL, pixel_count);
    lv_disp_drv_init(&display_driver);

    esp_lcd_panel_io_spi_config_t io_config = {
        .cs_gpio_num = LCD_QSPI_CS,
        .dc_gpio_num = -1,
        .spi_mode = 0,
        .pclk_hz = LCD_PIXEL_CLOCK_HZ,
        .trans_queue_depth = 10,
        .on_color_trans_done = color_tx_done,
        .user_ctx = NULL,
        .lcd_cmd_bits = 32,
        .lcd_param_bits = 8,
        .flags.quad_mode = true,
    };
    ESP_RETURN_ON_ERROR(
        esp_lcd_new_panel_io_spi((esp_lcd_spi_bus_handle_t)SPI3_HOST, &io_config, &s_io),
        TAG, "创建 LCD IO 失败");

    nv3041a_init();
    display_driver.hor_res = OTAKULINK_LCD_WIDTH;
    display_driver.ver_res = OTAKULINK_LCD_HEIGHT;
    display_driver.flush_cb = flush;
    display_driver.draw_buf = &draw_buffer;
    lv_disp_drv_register(&display_driver);
    build_boot_screen();

    const esp_timer_create_args_t tick_args = {
        .callback = tick,
        .name = "lvgl_tick",
    };
    esp_timer_handle_t tick_timer;
    ESP_RETURN_ON_ERROR(esp_timer_create(&tick_args, &tick_timer), TAG, "创建 LVGL tick 失败");
    ESP_RETURN_ON_ERROR(esp_timer_start_periodic(tick_timer, 2000), TAG, "启动 LVGL tick 失败");
    if (xTaskCreate(lvgl_task, "lvgl", 6144, NULL, 5, NULL) != pdPASS) {
        return ESP_ERR_NO_MEM;
    }
    ESP_LOGI(TAG,
             "480x272 NV3041A 显示初始化完成 QSPI=%dMHz 画布=%u字节(PSRAM) DMA条带=%u字节(SRAM)",
             LCD_PIXEL_CLOCK_HZ / 1000000,
             (unsigned)(canvas_pixels * sizeof(lv_color_t)),
             (unsigned)(pixel_count * sizeof(lv_color_t)));
    return ESP_OK;
}

esp_err_t otakulink_display_start_scene(void)
{
    if (s_scene_started) {
        return ESP_OK;
    }
    if (xTaskCreate(scene_task, "scene", 6144, NULL, 4, NULL) != pdPASS) {
        return ESP_ERR_NO_MEM;
    }
    s_scene_started = true;
    ESP_LOGI(TAG, "桌宠场景任务已启动");
    return ESP_OK;
}

esp_err_t otakulink_display_set_brightness(int level)
{
    if (!s_backlight_pwm_ready || level < 0 || level > 100) {
        return ESP_ERR_INVALID_ARG;
    }
    uint32_t duty = (uint32_t)level * 8191u / 100u;
    ESP_RETURN_ON_ERROR(ledc_set_duty(LEDC_LOW_SPEED_MODE, LEDC_CHANNEL_0, duty),
                        TAG, "设置背光占空比失败");
    return ledc_update_duty(LEDC_LOW_SPEED_MODE, LEDC_CHANNEL_0);
}

static esp_err_t set_music_bitmap(const uint8_t *rgb565, size_t size,
                                  size_t expected_size, uint16_t width, uint16_t height,
                                  uint8_t **storage, lv_img_dsc_t *descriptor,
                                  lv_obj_t **image, const char *name)
{
    if ((rgb565 == NULL && size != 0) ||
        (rgb565 != NULL && size != expected_size)) {
        return ESP_ERR_INVALID_SIZE;
    }
    uint8_t *copy = NULL;
    if (rgb565 != NULL) {
        copy = heap_caps_malloc(size, MALLOC_CAP_SPIRAM | MALLOC_CAP_8BIT);
        if (copy == NULL) {
            return ESP_ERR_NO_MEM;
        }
        memcpy(copy, rgb565, size);
    }
    if (s_lvgl_lock == NULL ||
        xSemaphoreTakeRecursive(s_lvgl_lock, pdMS_TO_TICKS(1000)) != pdTRUE) {
        free(copy);
        return ESP_ERR_TIMEOUT;
    }
    lv_img_cache_invalidate_src(descriptor);
    free(*storage);
    *storage = copy;
    memset(descriptor, 0, sizeof(*descriptor));
    if (copy != NULL) {
        descriptor->header.always_zero = 0;
        descriptor->header.cf = LV_IMG_CF_TRUE_COLOR;
        descriptor->header.w = width;
        descriptor->header.h = height;
        descriptor->data_size = (uint32_t)size;
        descriptor->data = copy;
        if (*image != NULL) {
            lv_img_set_src(*image, descriptor);
            lv_obj_clear_flag(*image, LV_OBJ_FLAG_HIDDEN);
        }
    } else if (*image != NULL) {
        lv_obj_add_flag(*image, LV_OBJ_FLAG_HIDDEN);
    }
    if (image == &s_music_text_image && s_music_title != NULL && s_music_artist != NULL) {
        if (copy != NULL) {
            lv_obj_add_flag(s_music_title, LV_OBJ_FLAG_HIDDEN);
            lv_obj_add_flag(s_music_artist, LV_OBJ_FLAG_HIDDEN);
        } else {
            lv_obj_clear_flag(s_music_title, LV_OBJ_FLAG_HIDDEN);
            lv_obj_clear_flag(s_music_artist, LV_OBJ_FLAG_HIDDEN);
        }
    }
    xSemaphoreGiveRecursive(s_lvgl_lock);
    ESP_LOGI(TAG, "%s%s", name, copy != NULL ? "已更新" : "已清除");
    return ESP_OK;
}

esp_err_t otakulink_display_set_music_cover(const uint8_t *rgb565, size_t size)
{
    return set_music_bitmap(rgb565, size, MUSIC_COVER_W * MUSIC_COVER_H * 2,
                            MUSIC_COVER_W, MUSIC_COVER_H,
                            &s_music_cover_data, &s_music_cover_descriptor,
                            &s_music_cover_image, "音乐封面");
}

esp_err_t otakulink_display_set_music_text(const uint8_t *rgb565, size_t size)
{
    return set_music_bitmap(rgb565, size, MUSIC_TEXT_W * MUSIC_TEXT_H * 2,
                            MUSIC_TEXT_W, MUSIC_TEXT_H,
                            &s_music_text_data, &s_music_text_descriptor,
                            &s_music_text_image, "音乐文字");
}

void otakulink_display_show_boot(const char *status, const char *detail)
{
    if (s_lvgl_lock == NULL || s_status_label == NULL || s_detail_label == NULL) {
        return;
    }
    if (xSemaphoreTakeRecursive(s_lvgl_lock, pdMS_TO_TICKS(100)) == pdTRUE) {
        lv_label_set_text(s_status_label, status != NULL ? status : "");
        lv_label_set_text(s_detail_label, detail != NULL ? detail : "");
        xSemaphoreGiveRecursive(s_lvgl_lock);
    }
}

void otakulink_display_set_network(const char *ssid, const char *ip, int rssi)
{
    char status[96];
    char detail[160];
    snprintf(status, sizeof(status), "Wi-Fi connected");
    snprintf(detail, sizeof(detail), "%s  |  %s  |  %d dBm",
             ssid != NULL ? ssid : "", ip != NULL ? ip : "", rssi);
    otakulink_display_show_boot(status, detail);
}

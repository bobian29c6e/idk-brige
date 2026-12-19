#include "otakulink_logs.h"
#include "otakulink_log_policy.h"
#include "driver/gpio.h"
#include "driver/sdspi_host.h"
#include "esp_heap_caps.h"
#include "esp_log.h"
#include "esp_netif_sntp.h"
#include "esp_random.h"
#include "esp_system.h"
#include "esp_timer.h"
#include "esp_vfs_fat.h"
#include "sdmmc_cmd.h"
#include "freertos/FreeRTOS.h"
#include "freertos/message_buffer.h"
#include "freertos/semphr.h"
#include "freertos/task.h"
#include "cJSON.h"
#include "ff.h"
#include "diskio_sdmmc.h"
#include <errno.h>
#include <fcntl.h>
#include <stdarg.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <sys/stat.h>
#include <sys/time.h>
#include <time.h>
#include <unistd.h>
#include <utime.h>

#define LOG_SUBDIR "/otakulink-logs"
#define LOG_DIR "/sdcard" LOG_SUBDIR
#define LINE_SIZE 512
// Keep room for 64 maximum-length messages, including FreeRTOS length
// prefixes and the unused byte. Wi-Fi also emits many tiny fragments.
#define QUEUE_BYTES (64 * (LINE_SIZE + sizeof(size_t)) + 1)
#define RECENT_SIZE (16 * 1024)
#define FILE_LIMIT (1024 * 1024)
#define TOTAL_LIMIT LOG_TOTAL_LIMIT
#define MAX_FILES LOG_MAX_FILES
#define VALID_TIME LOG_VALID_TIME

static const char *TAG = "OTAKULINK_LOGS";
typedef struct { char text[LINE_SIZE]; } log_line_t;
typedef struct { char name[64]; size_t size; time_t modified; } log_file_t;
static MessageBufferHandle_t s_queue;
static StaticMessageBuffer_t s_queue_control;
// Serialize download reservations with deletion. Never hold across a directory scan.
static SemaphoreHandle_t s_lock;
// Protect only in-memory status and the recent ring, never SD I/O.
static SemaphoreHandle_t s_view;
static char s_directory[40];
static uint32_t s_prune_ms;
static SemaphoreHandle_t s_capture_lock;
static StaticSemaphore_t s_first_write_storage;
static SemaphoreHandle_t s_first_write;
static log_line_t s_capture;
static TaskHandle_t s_task;
static vprintf_like_t s_console = vprintf;
static char *s_recent;
static size_t s_recent_size;
static uint32_t s_queue_full, s_capture_busy;
static bool s_mounted, s_writable;
static char s_error[128] = "starting";
static char s_current[64], s_download[64], s_deleting[64];
static FILE *s_file;
static size_t s_file_size;
static uint32_t s_boot, s_sequence;
static int s_day = -1;
static uint64_t s_card_bytes;

static uint32_t dropped_lines(void)
{
    return __atomic_load_n(&s_queue_full, __ATOMIC_RELAXED) +
           __atomic_load_n(&s_capture_busy, __ATOMIC_RELAXED);
}

// FreeRTOS message buffers require one sender at a time. Every producer
// holds s_capture_lock, including the periodic health record.
static void enqueue_locked(const char *text)
{
    size_t bytes = strlen(text) + 1;
    if (xMessageBufferSend(s_queue, text, bytes, 0) != bytes)
        __atomic_fetch_add(&s_queue_full, 1, __ATOMIC_RELAXED);
}

// Only wait for another formatter, never for SD I/O or free queue space.
// Allow a full scheduler tick even if the current tick is about to end.
static bool take_capture_lock(void)
{
    if (xSemaphoreTake(s_capture_lock, 0) == pdTRUE) return true;
    if (xTaskGetSchedulerState() != taskSCHEDULER_RUNNING ||
        xSemaphoreGetMutexHolder(s_capture_lock) == xTaskGetCurrentTaskHandle()) return false;
    return xSemaphoreTake(s_capture_lock, 2) == pdTRUE;
}

static int capture_log(const char *format, va_list args)
{
    va_list copy;
    va_copy(copy, args);
    int result = s_console(format, args);
    if (xTaskGetCurrentTaskHandle() != s_task && take_capture_lock()) {
        vsnprintf(s_capture.text, sizeof(s_capture.text), format, copy);
        if (strcasestr(s_capture.text, "password") || strcasestr(s_capture.text, "authorization") ||
            strcasestr(s_capture.text, "api_key") || strcasestr(s_capture.text, "access_token") ||
            strcasestr(s_capture.text, "refresh_token") || strstr(s_capture.text, "密码"))
            strlcpy(s_capture.text, "[credential-bearing log omitted]\n", sizeof(s_capture.text));
        enqueue_locked(s_capture.text);
        xSemaphoreGive(s_capture_lock);
    } else if (xTaskGetCurrentTaskHandle() != s_task) {
        __atomic_fetch_add(&s_capture_busy, 1, __ATOMIC_RELAXED);
    }
    va_end(copy);
    return result;
}

static int compare_files(const void *a, const void *b)
{
    const log_file_t *fa = a, *fb = b;
    if (fa->modified != fb->modified) return fa->modified < fb->modified ? -1 : 1;
    return strcmp(fa->name, fb->name);
}

// FatFs already supplies size and local timestamp in each directory entry.
// VFS readdir + stat(name) searches the directory again for every file.
static bool list_files(log_file_t *files, size_t *count)
{
    FF_DIR dir;
    if (f_opendir(&dir, s_directory) != FR_OK) return false;
    FILINFO entry;
    FRESULT result = FR_OK;
    *count = 0;
    while (*count < MAX_FILES && (result = f_readdir(&dir, &entry)) == FR_OK && entry.fname[0]) {
        if ((entry.fattrib & AM_DIR) || !log_safe_name(entry.fname)) continue;
        struct tm local = {
            .tm_year = (entry.fdate >> 9) + 80, .tm_mon = ((entry.fdate >> 5) & 15) - 1,
            .tm_mday = entry.fdate & 31, .tm_hour = entry.ftime >> 11,
            .tm_min = (entry.ftime >> 5) & 63, .tm_sec = (entry.ftime & 31) * 2, .tm_isdst = -1,
        };
        log_file_t *file = &files[(*count)++];
        strlcpy(file->name, entry.fname, sizeof(file->name));
        file->size = entry.fsize;
        file->modified = mktime(&local);
    }
    if (f_closedir(&dir) != FR_OK || result != FR_OK) return false;
    qsort(files, *count, sizeof(*files), compare_files);
    return true;
}

static void fail_storage(const char *operation)
{
    xSemaphoreTake(s_view, portMAX_DELAY);
    snprintf(s_error, sizeof(s_error), "%s failed (errno=%d); restart after checking SD card", operation, errno);
    s_writable = false;
    xSemaphoreGive(s_view);
    if (s_file) { fclose(s_file); s_file = NULL; }
    ESP_LOGE(TAG, "%s", s_error);
}

// Only files created by this logger are eligible for deletion.
static bool prune_files(size_t reserve)
{
    log_file_t *files = calloc(MAX_FILES, sizeof(*files));
    if (!files) return false;
    int64_t start = esp_timer_get_time();
    size_t count;
    if (!list_files(files, &count)) { free(files); return false; }
    size_t total = 0, remaining = count;
    time_t now = time(NULL);
    for (size_t i = 0; i < count; ++i) total += files[i].size;
    for (size_t i = 0; i < count; ++i) {
        char path[128];
        snprintf(path, sizeof(path), LOG_DIR "/%s", files[i].name);
        // Logs made without a clock get a conservative retention start at first sync.
        if (now >= VALID_TIME && files[i].modified < VALID_TIME) {
            struct utimbuf times = {.actime = now, .modtime = now};
            utime(path, &times);
            files[i].modified = now;
        }
        bool protected_file = !strcmp(files[i].name, s_current);
        if (!log_should_remove(now, files[i].modified, total, reserve, remaining, protected_file)) continue;
        xSemaphoreTake(s_lock, portMAX_DELAY);
        if (!strcmp(files[i].name, s_download)) {
            xSemaphoreGive(s_lock);
            continue;
        }
        strlcpy(s_deleting, files[i].name, sizeof(s_deleting));
        xSemaphoreGive(s_lock);
        if (unlink(path) == 0) {
            total -= files[i].size;
            --remaining;
        }
        xSemaphoreTake(s_lock, portMAX_DELAY);
        s_deleting[0] = '\0';
        xSemaphoreGive(s_lock);
    }
    free(files);
    __atomic_store_n(&s_prune_ms, (esp_timer_get_time() - start) / 1000, __ATOMIC_RELAXED);
    return total + reserve <= TOTAL_LIMIT && remaining < MAX_FILES - 1;
}

static bool open_log(time_t now)
{
    int day = now >= VALID_TIME ? (int)(now / 86400) : 0;
    if (s_file && s_day == day && s_file_size + LINE_SIZE + 64 <= FILE_LIMIT) return true;
    if (s_file) { fclose(s_file); s_file = NULL; }
    xSemaphoreTake(s_view, portMAX_DELAY);
    s_current[0] = '\0';
    xSemaphoreGive(s_view);
    if (!prune_files(FILE_LIMIT)) { fail_storage("retention/space limit"); return false; }
    char date[16] = "00000000", path[128];
    if (now >= VALID_TIME) {
        struct tm utc;
        gmtime_r(&now, &utc);
        strftime(date, sizeof(date), "%Y%m%d", &utc);
    }
    char name[64];
    snprintf(name, sizeof(name), "log-%s-%08lx-%04lu.txt", date,
             (unsigned long)s_boot, (unsigned long)s_sequence++);
    snprintf(path, sizeof(path), LOG_DIR "/%s", name);
    s_file = fopen(path, "a");
    if (!s_file) { fail_storage("open"); return false; }
    xSemaphoreTake(s_view, portMAX_DELAY);
    strlcpy(s_current, name, sizeof(s_current));
    xSemaphoreGive(s_view);
    s_file_size = ftell(s_file);
    s_day = day;
    return true;
}

static esp_err_t mount_sd(void)
{
    // SPI2 is independent of the display's SPI3 QSPI bus.
    gpio_set_direction(GPIO_NUM_38, GPIO_MODE_OUTPUT);
    gpio_set_level(GPIO_NUM_38, 1); // Deselect the optional resistive touch on this bus.
    gpio_set_pull_mode(GPIO_NUM_11, GPIO_PULLUP_ONLY);
    gpio_set_pull_mode(GPIO_NUM_13, GPIO_PULLUP_ONLY);
    gpio_set_pull_mode(GPIO_NUM_10, GPIO_PULLUP_ONLY);
    spi_bus_config_t bus = {.mosi_io_num = 11, .miso_io_num = 13, .sclk_io_num = 12,
        .quadwp_io_num = -1, .quadhd_io_num = -1, .max_transfer_sz = 4096};
    esp_err_t err = spi_bus_initialize(SPI2_HOST, &bus, SPI_DMA_CH_AUTO);
    if (err != ESP_OK) return err;
    sdmmc_host_t host = SDSPI_HOST_DEFAULT();
    host.slot = SPI2_HOST;
    host.max_freq_khz = 1000;
    sdspi_device_config_t slot = SDSPI_DEVICE_CONFIG_DEFAULT();
    slot.host_id = SPI2_HOST;
    slot.gpio_cs = GPIO_NUM_10;
    esp_vfs_fat_sdmmc_mount_config_t config = {.format_if_mount_failed = false, .max_files = 6,
        .allocation_unit_size = 4096};
    sdmmc_card_t *card = NULL;
    ESP_LOGI(TAG, "SD probe MOSI=11 MISO=13 CLK=12 CS=10 clock=1MHz (no format)");
    err = esp_vfs_fat_sdspi_mount("/sdcard", &host, &slot, &config, &card);
    if (err != ESP_OK) { spi_bus_free(SPI2_HOST); return err; }
    snprintf(s_directory, sizeof(s_directory), "%u:" LOG_SUBDIR, (unsigned)ff_diskio_get_pdrv_card(card));
    s_mounted = true;
    s_card_bytes = (uint64_t)card->csd.capacity * card->csd.sector_size;
    ESP_LOGI(TAG, "SD mounted capacity=%llu bytes name=%.5s", s_card_bytes, card->cid.name);
    // Separate card initialization from the first FAT metadata write.
    vTaskDelay(pdMS_TO_TICKS(150));
    if (mkdir(LOG_DIR, 0755) != 0 && errno != EEXIST) return ESP_FAIL;
    return ESP_OK;
}

// Verify the first real log record instead of creating, syncing and deleting
// a second file on every boot. The writer owns the stream throughout.
static bool verify_record(const char *record, size_t length)
{
    if (fflush(s_file) || fsync(fileno(s_file))) return false;
    char path[128], actual[LINE_SIZE + 64];
    snprintf(path, sizeof(path), LOG_DIR "/%s", s_current);
    int fd = open(path, O_RDONLY);
    if (fd < 0) return false;
    bool ok = length <= sizeof(actual) && lseek(fd, -(off_t)length, SEEK_END) >= 0 &&
              read(fd, actual, length) == (ssize_t)length && !memcmp(actual, record, length);
    close(fd);
    return ok;
}

static void writer_task(void *unused)
{
    (void)unused;
    log_line_t line;
    int64_t flushed = 0, pruned = 0, health = 0;
    bool first = true;
    for (;;) {
        bool received = xMessageBufferReceive(s_queue, line.text, sizeof(line.text), pdMS_TO_TICKS(500)) != 0;
        int64_t uptime = esp_timer_get_time() / 1000;
        time_t now = time(NULL);
        if (received) {
            char record[LINE_SIZE + 64], stamp[32];
            if (now >= VALID_TIME) {
                struct tm utc;
                gmtime_r(&now, &utc);
                strftime(stamp, sizeof(stamp), "%Y-%m-%dT%H:%M:%SZ", &utc);
            } else snprintf(stamp, sizeof(stamp), "boot+%lldms", uptime);
            // Strip terminal color escapes for the browser and SD text files.
            char *src = line.text, *dst = line.text;
            while (*src) {
                if (*src == '\033' && src[1] == '[') {
                    src += 2;
                    while (*src && !(*src >= '@' && *src <= '~')) ++src;
                    if (*src) ++src;
                } else *dst++ = *src++;
            }
            *dst = '\0';
            int n = snprintf(record, sizeof(record), "%s %s%s", stamp, line.text,
                             dst > line.text && dst[-1] == '\n' ? "" : "\n");
            size_t length = (size_t)n;
            xSemaphoreTake(s_view, portMAX_DELAY);
            if (s_recent_size + length > RECENT_SIZE) {
                size_t remove = s_recent_size + length - RECENT_SIZE;
                memmove(s_recent, s_recent + remove, s_recent_size - remove);
                s_recent_size -= remove;
            }
            memcpy(s_recent + s_recent_size, record, length);
            s_recent_size += length;
            xSemaphoreGive(s_view);
            if (s_writable && open_log(now)) {
                if (fwrite(record, 1, length, s_file) != length) fail_storage("write");
                else s_file_size += length;
            }
            if (first) {
                if (s_writable) {
                    if (!verify_record(record, length)) fail_storage("first record verification");
                    else ESP_LOGD(TAG, "SD write/read verification passed");
                }
                first = false;
                xSemaphoreGive(s_first_write);
            }
        }
        if (s_writable && s_file && uptime - flushed >= 5000) {
            if (fflush(s_file) || fsync(fileno(s_file))) fail_storage("flush");
            flushed = uptime;
        }
        if (s_writable && uptime - pruned >= 60000) {
            if (!prune_files(0)) fail_storage("retention");
            pruned = uptime;
        }
        if (uptime - health >= 60000) {
            // Queue a periodic record even if the application is otherwise silent.
            snprintf(line.text, sizeof(line.text), "logger alive uptime_ms=%lld dropped=%lu reset_reason=%d\n",
                     uptime, (unsigned long)dropped_lines(), esp_reset_reason());
            xSemaphoreTake(s_capture_lock, portMAX_DELAY);
            enqueue_locked(line.text);
            xSemaphoreGive(s_capture_lock);
            health = uptime;
        }
    }
}

esp_err_t otakulink_logs_init(void)
{
    s_boot = esp_random();
    s_recent = heap_caps_malloc(RECENT_SIZE, MALLOC_CAP_SPIRAM | MALLOC_CAP_8BIT);
    uint8_t *storage = heap_caps_malloc(QUEUE_BYTES, MALLOC_CAP_SPIRAM | MALLOC_CAP_8BIT);
    s_lock = xSemaphoreCreateMutex();
    s_view = xSemaphoreCreateMutex();
    s_capture_lock = xSemaphoreCreateMutex();
    if (!s_recent || !storage || !s_lock || !s_view || !s_capture_lock) return ESP_ERR_NO_MEM;
    s_queue = xMessageBufferCreateStatic(QUEUE_BYTES, storage, &s_queue_control);
    if (!s_queue) return ESP_ERR_NO_MEM;
    esp_err_t err = mount_sd();
    s_writable = err == ESP_OK;
    snprintf(s_error, sizeof(s_error), "%s", esp_err_to_name(err));
    if (err != ESP_OK) ESP_LOGW(TAG, "SD unavailable: %s; RAM logging remains available", s_error);
    s_first_write = xSemaphoreCreateBinaryStatic(&s_first_write_storage);
    if (xTaskCreate(writer_task, "sd_log", 6144, NULL, 2, &s_task) != pdPASS) return ESP_ERR_NO_MEM;
    s_console = esp_log_set_vprintf(capture_log);
    ESP_LOGI(TAG, "Logging ready SD=%s capacity=%llu pins=MOSI11/MISO13/CLK12/CS10 reset=%d",
             err == ESP_OK ? "mounted" : esp_err_to_name(err), s_card_bytes, esp_reset_reason());
    // Bound startup even when the card fails. Wi-Fi and OTA must remain available.
    if (err == ESP_OK && xSemaphoreTake(s_first_write, pdMS_TO_TICKS(2000)) != pdTRUE)
        ESP_LOGW(TAG, "SD first write still pending; continuing boot");
    return ESP_OK;
}

void otakulink_logs_start_clock(void)
{
    esp_sntp_config_t config = ESP_NETIF_SNTP_DEFAULT_CONFIG("pool.ntp.org");
    config.start = false;
    config.server_from_dhcp = false;
    config.renew_servers_after_new_IP = true;
    config.ip_event_to_renew = IP_EVENT_STA_GOT_IP;
    esp_err_t err = esp_netif_sntp_init(&config);
    if (err == ESP_OK) esp_netif_sntp_start();
    else ESP_LOGW(TAG, "Clock sync init: %s", esp_err_to_name(err));
}

static esp_err_t busy_response(httpd_req_t *req)
{
    httpd_resp_set_status(req, "503 Service Unavailable");
    return httpd_resp_sendstr(req, "SD busy; retry");
}

static esp_err_t logs_handler(httpd_req_t *req)
{
    log_file_t *files = calloc(MAX_FILES, sizeof(*files));
    if (!files) return httpd_resp_send_err(req, HTTPD_500_INTERNAL_SERVER_ERROR, "Out of memory");
    size_t count = 0, total = 0;
    int64_t start = esp_timer_get_time();
    if (s_mounted && !list_files(files, &count)) {
        free(files);
        return httpd_resp_send_err(req, HTTPD_500_INTERNAL_SERVER_ERROR, "Failed to read log directory");
    }
    cJSON *root = cJSON_CreateObject();
    cJSON_AddNumberToObject(root, "scan_ms", (esp_timer_get_time() - start) / 1000);
    cJSON_AddNumberToObject(root, "prune_ms", __atomic_load_n(&s_prune_ms, __ATOMIC_RELAXED));
    xSemaphoreTake(s_view, portMAX_DELAY);
    cJSON_AddBoolToObject(root, "sd_mounted", s_mounted);
    cJSON_AddBoolToObject(root, "sd_writable", s_writable);
    cJSON_AddStringToObject(root, "error", s_error);
    cJSON_AddStringToObject(root, "current", s_current);
    xSemaphoreGive(s_view);
    cJSON_AddNumberToObject(root, "card_bytes", s_card_bytes);
    cJSON_AddNumberToObject(root, "limit_bytes", TOTAL_LIMIT);
    cJSON_AddNumberToObject(root, "keep_days", 7);
    cJSON_AddBoolToObject(root, "clock_synced", time(NULL) >= VALID_TIME);
    uint32_t full = __atomic_load_n(&s_queue_full, __ATOMIC_RELAXED);
    uint32_t busy = __atomic_load_n(&s_capture_busy, __ATOMIC_RELAXED);
    cJSON_AddNumberToObject(root, "dropped_lines", full + busy);
    cJSON_AddNumberToObject(root, "queue_full", full);
    cJSON_AddNumberToObject(root, "capture_busy", busy);
    cJSON *array = cJSON_AddArrayToObject(root, "files");
    for (size_t i = 0; i < count; ++i) {
        cJSON *item = cJSON_CreateObject();
        cJSON_AddStringToObject(item, "name", files[i].name);
        cJSON_AddNumberToObject(item, "bytes", files[i].size);
        cJSON_AddNumberToObject(item, "modified", files[i].modified);
        cJSON_AddItemToArray(array, item);
        total += files[i].size;
    }
    free(files);
    cJSON_AddNumberToObject(root, "used_bytes", total);
    char *body = cJSON_PrintUnformatted(root);
    cJSON_Delete(root);
    if (!body) return httpd_resp_send_err(req, HTTPD_500_INTERNAL_SERVER_ERROR, "Out of memory");
    httpd_resp_set_type(req, "application/json; charset=utf-8");
    httpd_resp_set_hdr(req, "Cache-Control", "no-store");
    esp_err_t err = httpd_resp_sendstr(req, body);
    free(body);
    return err;
}

static esp_err_t recent_handler(httpd_req_t *req)
{
    char *copy = malloc(RECENT_SIZE);
    if (!copy) return httpd_resp_send_err(req, HTTPD_500_INTERNAL_SERVER_ERROR, "Out of memory");
    xSemaphoreTake(s_view, portMAX_DELAY);
    size_t length = s_recent_size;
    memcpy(copy, s_recent, length);
    xSemaphoreGive(s_view);
    httpd_resp_set_type(req, "text/plain; charset=utf-8");
    httpd_resp_set_hdr(req, "Cache-Control", "no-store");
    char query[24];
    if (httpd_req_get_url_query_str(req, query, sizeof(query)) == ESP_OK && !strcmp(query, "download=1"))
        httpd_resp_set_hdr(req, "Content-Disposition", "attachment; filename=otakulink-recent.log");
    esp_err_t err = httpd_resp_send(req, copy, length);
    free(copy);
    return err;
}

static esp_err_t file_handler(httpd_req_t *req)
{
    char query[128], name[64], path[128];
    if (httpd_req_get_url_query_str(req, query, sizeof(query)) != ESP_OK ||
        httpd_query_key_value(query, "name", name, sizeof(name)) != ESP_OK || !log_safe_name(name))
        return httpd_resp_send_err(req, HTTPD_400_BAD_REQUEST, "Invalid log filename");
    if (xSemaphoreTake(s_lock, pdMS_TO_TICKS(200)) != pdTRUE)
        return busy_response(req);
    snprintf(path, sizeof(path), LOG_DIR "/%s", name);
    FILE *file = s_mounted && strcmp(name, s_deleting) ? fopen(path, "r") : NULL;
    if (!file) {
        xSemaphoreGive(s_lock);
        return httpd_resp_send_err(req, HTTPD_404_NOT_FOUND, "Log not found");
    }
    long remaining = fseek(file, 0, SEEK_END) == 0 ? ftell(file) : -1;
    if (remaining < 0 || fseek(file, 0, SEEK_SET) != 0) {
        fclose(file);
        xSemaphoreGive(s_lock);
        return httpd_resp_send_err(req, HTTPD_500_INTERNAL_SERVER_ERROR,
                                   "Failed to seek log file");
    }
    strlcpy(s_download, name, sizeof(s_download));
    xSemaphoreGive(s_lock);
    httpd_resp_set_type(req, "text/plain; charset=utf-8");
    httpd_resp_set_hdr(req, "Cache-Control", "no-store");
    char buffer[1024];
    esp_err_t err = ESP_OK;
    while (remaining > 0) {
        if (xSemaphoreTake(s_lock, pdMS_TO_TICKS(200)) != pdTRUE) { err = ESP_ERR_TIMEOUT; break; }
        size_t wanted = remaining < (long)sizeof(buffer) ? (size_t)remaining : sizeof(buffer);
        size_t n = fread(buffer, 1, wanted, file);
        xSemaphoreGive(s_lock);
        if (!n) { err = ESP_FAIL; break; }
        err = httpd_resp_send_chunk(req, buffer, n);
        if (err != ESP_OK) break;
        remaining -= n;
    }
    xSemaphoreTake(s_lock, portMAX_DELAY);
    fclose(file);
    s_download[0] = '\0';
    xSemaphoreGive(s_lock);
    return err == ESP_OK ? httpd_resp_send_chunk(req, NULL, 0) : err;
}

static esp_err_t clock_handler(httpd_req_t *req)
{
    char body[24];
    if (req->content_len < 10 || req->content_len >= sizeof(body))
        return httpd_resp_send_err(req, HTTPD_400_BAD_REQUEST, "Expected Unix seconds");
    size_t received = 0;
    while (received < req->content_len) {
        int n = httpd_req_recv(req, body + received, req->content_len - received);
        if (n <= 0) return ESP_FAIL;
        received += n;
    }
    body[received] = 0;
    char *end;
    long long seconds = strtoll(body, &end, 10);
    if (*end || seconds < VALID_TIME || seconds > 4102444800LL)
        return httpd_resp_send_err(req, HTTPD_400_BAD_REQUEST, "Invalid clock value");
    struct timeval tv = {.tv_sec = seconds};
    settimeofday(&tv, NULL);
    ESP_LOGI(TAG, "Clock set by local browser");
    return httpd_resp_sendstr(req, "OK");
}

static esp_err_t page_handler(httpd_req_t *req)
{
    static const char page[] =
        "<!doctype html><html lang=zh-CN><meta charset=utf-8><meta name=viewport content='width=device-width,initial-scale=1'>"
        "<title>OtakuLink 日志</title><style>body{font:16px system-ui;margin:24px;max-width:1000px;background:#111;color:#eee}"
        "a{color:#79dcb8}button{padding:8px 16px}pre{white-space:pre-wrap;overflow-wrap:anywhere;background:#222;padding:12px}li{margin:12px 0}</style>"
        "<h1>OtakuLink 日志</h1><p id=status>读取中</p><button onclick=refresh()>刷新</button> <button onclick=clock()>用本机时间校准</button>"
        "<h2>最近日志</h2><pre id=recent></pre><h2>SD 卡日志</h2><ul id=files></ul><script>"
        "async function refresh(){try{let r=await fetch('/api/logs');if(!r.ok)throw Error('设备忙，请稍后刷新');let d=await r.json();"
        "statusEl.textContent=(d.sd_writable?'SD 卡正常':'SD 卡不可写：'+d.error)+' · '+(d.used_bytes/1048576).toFixed(2)+' / 100 MB · 保留 7 天'+(d.clock_synced?'':' · 等待校时')+' · 丢弃日志 '+d.dropped_lines;"
        "files.replaceChildren();for(let f of d.files.reverse()){let li=document.createElement('li'),a=document.createElement('a'),b=document.createElement('a');a.href='/api/logs/file?name='+encodeURIComponent(f.name);a.textContent=f.name+' ('+f.bytes+' 字节)';a.target='_blank';b.href=a.href;b.download=f.name;b.textContent=' 下载';li.append(a,b);files.append(li)}"
        "let t=await fetch('/api/logs/recent');recent.textContent=await t.text()}catch(e){statusEl.textContent=e.message}}"
        "async function clock(){await fetch('/api/logs/time',{method:'POST',body:String(Math.floor(Date.now()/1000))});refresh()}"
        "const statusEl=document.getElementById('status'),files=document.getElementById('files'),recent=document.getElementById('recent');refresh();</script></html>";
    httpd_resp_set_type(req, "text/html; charset=utf-8");
    return httpd_resp_sendstr(req, page);
}

esp_err_t otakulink_logs_register_http(httpd_handle_t server)
{
    if (!s_lock || !s_queue || !s_task) return ESP_OK;
    const httpd_uri_t routes[] = {
        {.uri = "/logs", .method = HTTP_GET, .handler = page_handler},
        {.uri = "/api/logs", .method = HTTP_GET, .handler = logs_handler},
        {.uri = "/api/logs/recent", .method = HTTP_GET, .handler = recent_handler},
        {.uri = "/api/logs/file", .method = HTTP_GET, .handler = file_handler},
        {.uri = "/api/logs/time", .method = HTTP_POST, .handler = clock_handler},
    };
    for (size_t i = 0; i < sizeof(routes) / sizeof(routes[0]); ++i) {
        esp_err_t err = httpd_register_uri_handler(server, &routes[i]);
        if (err != ESP_OK) return err;
    }
    return ESP_OK;
}

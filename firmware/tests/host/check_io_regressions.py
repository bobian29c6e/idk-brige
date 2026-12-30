#!/usr/bin/env python3
"""Host checks of real handlers with fake Wi-Fi/HTTP/SD boundaries; no device I/O.

Uses IDF_PATH (or ~/esp/esp-idf) for the SDK's actual query parser.
--source-root can point to a pre-fix firmware copy to confirm regression failures.
"""
import argparse
import os
from pathlib import Path
import subprocess
import tempfile


def function(path, signature):
    text = path.read_text()
    start = text.index(signature)
    # These top-level C functions end with an unindented closing brace.
    end = text.index("\n}", start) + 2
    return text[start:end]


STUBS = r'''
#include <assert.h>
#include <stdbool.h>
#include <stdint.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <strings.h>
#include "otakulink_core.h"
#include "otakulink_log_policy.h"
typedef int esp_err_t;
#define ESP_OK 0
#define ota_busy() false
#define ESP_FAIL -1
#define ESP_ERR_INVALID_ARG 1
#define ESP_ERR_HTTPD_RESULT_TRUNC 2
#define ESP_ERR_NOT_FOUND 3
#define ESP_ERR_TIMEOUT 4
#define ESP_ERR_INVALID_SIZE 5
#define HTTPD_400_BAD_REQUEST 400
#define HTTPD_404_NOT_FOUND 404
#define HTTPD_500_INTERNAL_SERVER_ERROR 500
#define HTTPD_RESP_USE_STRLEN -1
#define ESP_LOGD(...) ((void)0)
#define ESP_LOGI(...) ((void)0)
#define ESP_LOGW(...) ((void)0)
#define ESP_RETURN_ON_ERROR(expr, ...) do { int e = (expr); if (e != ESP_OK) return e; } while (0)
#define MIN(a,b) ((a)<(b)?(a):(b))
#define taskENTER_CRITICAL(x) ((void)0)
#define taskEXIT_CRITICAL(x) ((void)0)
#define WIFI_AUTH_OPEN 0
#define WIFI_AUTH_WPA2_PSK 2
#define WIFI_MODE_APSTA 3
#define WIFI_MODE_STA 1
#define WIFI_IF_STA 0
#define WIFI_BW_HT20 1
static int bandwidth_calls, bandwidth_error;
static int esp_wifi_set_bandwidth(int iface, int bandwidth) {
    assert(iface == WIFI_IF_STA && bandwidth == WIFI_BW_HT20);
    ++bandwidth_calls;
    return bandwidth_error;
}
/* Match the SDK's fixed-width STA SSID field: no extra terminator byte. */
typedef struct {
    struct {
        uint8_t ssid[32], password[64];
        struct { int authmode; } threshold;
        struct { bool capable, required; } pmf_cfg;
    } sta;
} wifi_config_t;
static wifi_config_t applied;
static int config_calls;
typedef struct { char ssid[33]; bool connected, connecting; int rssi; } otakulink_network_info_t;
static otakulink_network_info_t s_info;
static bool s_reconfigure_pending;
static int beacon, rssi_reads;
static int esp_wifi_sta_get_rssi(int *out) {
    ++rssi_reads;
    if (!beacon) return ESP_FAIL;
    *out = beacon;
    return ESP_OK;
}
static int esp_wifi_set_mode(int mode) { (void)mode; return ESP_OK; }
static int esp_wifi_set_config(int iface, wifi_config_t *config) {
    (void)iface; applied = *config; config_calls++; return ESP_OK;
}
typedef struct { size_t content_len, offset; const char *body; } httpd_req_t;
static int response_status, credentials_calls;
static char saved_ssid[33], saved_password[64];
static void log_setup_request(httpd_req_t *req, const char *stage) { (void)req; (void)stage; }
static int httpd_req_recv(httpd_req_t *req, char *out, size_t size) {
    size_t n = MIN(size, 7); /* Exercise partial receives. */
    memcpy(out, req->body + req->offset, n); req->offset += n; return (int)n;
}
static int otakulink_network_set_credentials(const char *ssid, const char *password) {
    if (!otakulink_wifi_credentials_valid(ssid, password)) return ESP_ERR_INVALID_ARG;
    credentials_calls++; strlcpy(saved_ssid, ssid, sizeof(saved_ssid));
    strlcpy(saved_password, password, sizeof(saved_password)); return ESP_OK;
}
static int httpd_resp_send_err(httpd_req_t *req, int status, const char *message) {
    (void)req; (void)message; response_status = status; return ESP_OK;
}
static void httpd_resp_set_type(httpd_req_t *req, const char *type) { (void)req; (void)type; }
static void httpd_resp_set_hdr(httpd_req_t *req, const char *key, const char *value) {
    (void)req; (void)key; (void)value;
}
static int httpd_resp_send(httpd_req_t *req, const char *body, int size) {
    (void)req; (void)body; (void)size; return ESP_OK;
}
#define pdMS_TO_TICKS(x) (x)
#define pdTRUE 1
#define portMAX_DELAY 99999
#include <fcntl.h>
#include <unistd.h>
#define LOG_DIR "."
static char s_current[64] = "test-first-record.txt";
static FILE *s_file;
static int s_lock, lock_depth;
static uint32_t s_queue_full, s_capture_busy;
static int s_queue;
static size_t occupied;
static size_t xMessageBufferSend(int queue, const char *text, size_t bytes, int wait) {
    assert(queue == s_queue && wait == 0 && bytes == strlen(text) + 1);
    if (occupied + bytes + sizeof(size_t) >= QUEUE_BYTES) return 0;
    occupied += bytes + sizeof(size_t);
    return bytes;
}
static bool s_mounted = true;
static char s_download[64], s_deleting[64];
// A directory scan must obtain metadata in one pass, including on a full card.
#define MAX_FILES LOG_MAX_FILES
#define AM_DIR 16
#define FR_OK 0
typedef int FRESULT;
typedef unsigned FF_DIR;
typedef struct { char fname[64]; unsigned fsize, fdate, ftime, fattrib; } FILINFO;
typedef struct { char name[64]; size_t size; time_t modified; } log_file_t;
static char s_directory[] = "0:/otakulink-logs";
static unsigned reads, read_error, dir_closed;
static int f_opendir(FF_DIR *dir, const char *path) {
    assert(!strcmp(path, s_directory)); *dir = reads = dir_closed = 0; return FR_OK;
}
static int f_readdir(FF_DIR *dir, FILINFO *entry) {
    assert(!lock_depth);
    if (++reads == read_error) return 1;
    unsigned i = (*dir)++;
    *entry = (FILINFO){.fsize=i, .fdate=(46<<9)|(12<<5)|19, .ftime=(9<<11)|(54<<5)|7};
    if (i == 0) entry->fattrib = AM_DIR;
    if (i == 1) strcpy(entry->fname, "unrelated.txt");
    else if (i < 110) snprintf(entry->fname, sizeof(entry->fname), "log-%04u.txt", i);
    return FR_OK;
}
static int f_closedir(FF_DIR *dir) { (void)dir; dir_closed++; return FR_OK; }
static int finished, close_calls, seek_calls, fail_at;
static long file_length;
static size_t bytes_sent;
#define taskSCHEDULER_RUNNING 1
static int s_capture_lock = 1, owner, running = 1, timed_waits, available;
#define xTaskGetSchedulerState() running
#define xSemaphoreGetMutexHolder(lock) owner
#define xTaskGetCurrentTaskHandle() 42
static int xSemaphoreTake(int lock, int wait) {
    if (lock == s_capture_lock) {
        if (!wait) return !owner;
        assert(wait == 2);
        timed_waits++;
        return available;
    }
    (void)lock; (void)wait; assert(lock_depth == 0); lock_depth++; return pdTRUE;
}
static void xSemaphoreGive(int lock) { (void)lock; assert(lock_depth == 1); lock_depth--; }
static int busy_response(httpd_req_t *req) { (void)req; return ESP_FAIL; }
static int httpd_req_get_url_query_str(httpd_req_t *req, char *out, size_t size) {
    (void)req; strlcpy(out, "name=log-20261126-abcdef01-0000.txt", size); return ESP_OK;
}
static int httpd_resp_send_chunk(httpd_req_t *req, const char *body, size_t size) {
    (void)req; assert(lock_depth == 0);
    if (!body && !size) finished++;
    else { assert(s_download[0]); bytes_sent += size; }
    return ESP_OK;
}
static FILE *mock_fopen(const char *path, const char *mode) {
    (void)path; (void)mode; return (FILE *)(uintptr_t)1;
}
static int mock_fseek(FILE *file, long offset, int mode) {
    (void)file; (void)offset; seek_calls++;
    return (fail_at == 1 && mode == SEEK_END) || (fail_at == 3 && mode == SEEK_SET) ? -1 : 0;
}
static long mock_ftell(FILE *file) { (void)file; return fail_at == 2 ? -1 : file_length; }
static void mock_rewind(FILE *file) { (void)mock_fseek(file, 0, SEEK_SET); }
static int mock_fclose(FILE *file) { (void)file; close_calls++; return 0; }
static size_t mock_fread(void *buffer, size_t size, size_t count, FILE *file) {
    (void)file; assert(lock_depth == 1); assert(s_download[0]);
    memset(buffer, 'x', size * count); return count;
}
#define fopen mock_fopen
#define fseek mock_fseek
#define ftell mock_ftell
#define rewind mock_rewind
#define fclose mock_fclose
#define fread mock_fread
'''

CHECKS = r'''
static void check_form(void) {
    char value[64];
    assert(form_value("ssid=%E5%AE%9E%E9%AA%8C%E5%AE%A4%E7%BD%91%E7%BB%9C", "ssid", value, 33) == ESP_OK);
    assert(!strcmp(value, "实验室网络"));
    assert(form_value("password=a%26b%2Bc%25d%3De", "password", value, 64) == ESP_OK);
    assert(!strcmp(value, "a&b+c%d=e"));
    assert(form_value("host=192.168.1.2%3A8765", "host", value, 64) == ESP_OK);
    assert(!strcmp(value, "192.168.1.2:8765"));
    assert(form_value("mode=codex", "mode", value, 16) == ESP_OK);
    assert(form_value("level=100", "level", value, 8) == ESP_OK);
    assert(form_value("ssid=My+WiFi", "ssid", value, 33) == ESP_OK && !strcmp(value, "My WiFi"));
    assert(form_value("ssid=%GG", "ssid", value, 33) != ESP_OK);
    assert(form_value("ssid=%2", "ssid", value, 33) != ESP_OK);
    assert(form_value("ssid=%00", "ssid", value, 33) != ESP_OK);
    assert(form_value("ssid=test", "password", value, 64) == ESP_ERR_NOT_FOUND);
    char body[400] = "ssid=";
    for (int i = 0; i < 32; i++) strcat(body, "%61");
    strcat(body, "&password=");
    for (int i = 0; i < 63; i++) strcat(body, "%62");
    assert(strlen(body) == 300);
    httpd_req_t req = {.content_len = strlen(body), .body = body};
    assert(wifi_handler(&req) == ESP_OK && response_status == 0 && credentials_calls == 1);
    assert(strlen(saved_ssid) == 32 && strlen(saved_password) == 63);
    strcat(body, "%62");
    assert(form_value(body, "password", value, 64) != ESP_OK);
    assert(form_value("ssid=123456789012345678901234567890123", "ssid", value, 33) != ESP_OK);
    puts("PASS form: Unicode, escapes, partial body, 300-byte body, limits, invalid encodings, sibling callers");
}
static void check_ssid(void) {
    const char *ssid = "12345678901234567890123456789012";
    assert(configure_station(ssid, "password123", false) == ESP_OK);
    assert(memcmp(applied.sta.ssid, ssid, 32) == 0);
    assert(!strcmp((char *)applied.sta.password, "password123"));
    assert(!strcmp(s_info.ssid, ssid));
    assert(configure_station("short", "", true) == ESP_OK);
    assert(!strcmp((char *)applied.sta.ssid, "short") && applied.sta.ssid[31] == 0);
    assert(bandwidth_calls == 2);
    bandwidth_error = ESP_FAIL;
    assert(configure_station("fallback", "password123", false) == ESP_OK);
    assert(!strcmp((char *)applied.sta.ssid, "fallback"));
    int calls = config_calls;
    assert(configure_station("123456789012345678901234567890123", "password123", false) == ESP_ERR_INVALID_ARG);
    assert(configure_station(NULL, "password123", false) == ESP_ERR_INVALID_ARG);
    assert(config_calls == calls && bandwidth_calls == 3);
    puts("PASS SSID: all 32 bytes reach driver, short/open SSID works, invalid input never reaches driver");
}
#undef fopen
#undef fclose
static void check_logs(void) {
    s_file = fopen(s_current, "a");
    assert(s_file && fputs("prior record\n", s_file) >= 0);
    const char *record = "new record\n";
    assert(fputs(record, s_file) >= 0 && verify_record(record, strlen(record)));
    assert(!verify_record("bad record\n", strlen(record)));
    assert(!verify_record(record, LINE_SIZE + 65));
    assert(remove(s_current) == 0 && !verify_record(record, strlen(record)));
    fclose(s_file);
    puts("PASS first SD record: append, readback, mismatch, oversized and missing file");
    assert(take_capture_lock() && timed_waits == 0);
    owner = 42;
    assert(!take_capture_lock() && timed_waits == 0);
    owner = 17;
    running = 0;
    assert(!take_capture_lock() && timed_waits == 0);
    running = 1;
    available = 1;
    assert(take_capture_lock() && timed_waits == 1);
    available = 0;
    assert(!take_capture_lock() && timed_waits == 2);
    puts("PASS capture: uncontended, recursive, scheduler suspended, temporary contention, timeout");
    // Stall the consumer for a whole Wi-Fi startup burst.
    for (int i = 0; i < 64; ++i) {
        enqueue_locked("I (2507) wifi:");
        enqueue_locked("Init static rx buffer num: 16");
        enqueue_locked("\n");
    }
    assert(dropped_lines() == 0 && occupied < QUEUE_BYTES / 4);
    occupied = 0;
    char longest[LINE_SIZE];
    memset(longest, 'a', sizeof(longest) - 1);
    longest[LINE_SIZE - 1] = 0;
    for (int i = 0; i < 64; ++i) enqueue_locked(longest);
    assert(dropped_lines() == 0);
    enqueue_locked("overflow");
    assert(s_queue_full == 1 && dropped_lines() == 1);
    ++s_capture_busy;
    assert(dropped_lines() == 2);
    puts("PASS log buffer: 192 fragments, 64 full messages, overflow and busy counters");
    httpd_req_t req = {0};
    log_file_t files[MAX_FILES];
    size_t count;
    assert(list_files(files, &count) && count == 108 && reads == 111 && dir_closed == 1);
    assert(files[0].size == 2 && files[107].size == 109);
    struct tm *stamp = localtime(&files[0].modified);
    assert(stamp && stamp->tm_year == 126 && stamp->tm_mon == 11 && stamp->tm_mday == 19);
    assert(stamp->tm_hour == 9 && stamp->tm_min == 54 && stamp->tm_sec == 14);
    read_error = 88;
    assert(!list_files(files, &count) && dir_closed == 1);
    for (int scenario = 0; scenario < 5; scenario++) {
        fail_at = scenario < 4 ? scenario : 0;
        file_length = scenario == 4 ? 0 : 2050;
        response_status = finished = close_calls = seek_calls = 0; bytes_sent = 0;
        assert(file_handler(&req) == ESP_OK);
        assert(close_calls == 1 && lock_depth == 0 && s_download[0] == 0);
        if (fail_at) assert(response_status == 500 && finished == 0 && bytes_sent == 0);
        else assert(response_status == 0 && finished == 1 && bytes_sent == (size_t)file_length);
    }
    strcpy(s_deleting, "log-20261126-abcdef01-0000.txt");
    assert(file_handler(&req) == ESP_OK && response_status == 404 && lock_depth == 0);
    strcpy(s_deleting, "log-20261126-abcdef01-0001.txt");
    response_status = 0;
    assert(file_handler(&req) == ESP_OK && response_status == 0 && lock_depth == 0);
    /* Retain this fake only to compile the pre-fix handler for the red check. */
    (void)mock_rewind;
    puts("PASS logs: single-pass index, read error, concurrent deletion, seek-end/tell/seek-start failures return 500, all cleanup runs, empty and chunked downloads work");
}
static void check_radio(void) {
    otakulink_network_info_t n;
    s_reconfigure_pending = true;
    otakulink_network_get_info(&n);
    assert(n.connecting);
    s_reconfigure_pending = false;
    s_info.connected = true;
    s_info.rssi = -49;
    for (beacon = -85; beacon <= -40; ++beacon) {
        otakulink_network_get_info(&n);
        assert(n.rssi == beacon && !n.connecting);
    }
    beacon = 0;
    otakulink_network_get_info(&n);
    assert(n.rssi == 0 && n.connected);
    s_info.connected = false;
    int before = rssi_reads;
    otakulink_network_get_info(&n);
    assert(!n.connected && !n.rssi && rssi_reads == before);
    for (requested = 0; requested <= 30; ++requested) {
        lvgl_task(NULL);
        assert(slept == (requested >= 20 ? 2 : 1));
    }
    puts("PASS live RSSI, missing samples, offline and 100 Hz LVGL sleep");
}
int main(int argc, char **argv) {
    assert(argc == 2);
    if (!strcmp(argv[1], "form")) check_form();
    else if (!strcmp(argv[1], "ssid")) check_ssid();
    else if (!strcmp(argv[1], "logs")) check_logs();
    else if (!strcmp(argv[1], "radio")) check_radio();
    else return 2;
}
'''


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("--source-root", type=Path, default=Path(__file__).resolve().parents[2])
    args = parser.parse_args()
    root = args.source_root
    sdk = Path(os.environ.get("IDF_PATH", str(Path.home() / "esp/esp-idf")))
    http = root / "main/http_api.c"
    logs = root / "components/otakulink_logs/otakulink_logs.c"
    pieces = [line for line in logs.read_text().splitlines()
              if line.startswith(("#define LINE_SIZE ", "#define QUEUE_BYTES "))]
    pieces.append(STUBS)
    for path, signature in [
        (logs, "static uint32_t dropped_lines("),
        (logs, "static void enqueue_locked("),
        (logs, "static bool take_capture_lock("),
        (logs, "static bool verify_record("),
        (sdk / "components/esp_http_server/src/httpd_parse.c", "esp_err_t httpd_query_key_value("),
        (http, "static esp_err_t read_form_body("),
        (http, "static esp_err_t form_value("),
        (http, "static esp_err_t wifi_handler("),
        (root / "components/otakulink_network/src/otakulink_network.c", "static esp_err_t configure_station("),
        (root / "components/otakulink_logs/otakulink_logs.c", "static int compare_files("),
        (root / "components/otakulink_logs/otakulink_logs.c", "static bool list_files("),
        (root / "components/otakulink_logs/otakulink_logs.c", "static esp_err_t file_handler("),
    ]:
        pieces.append(function(path, signature))
    pieces.append(function(root / "components/otakulink_network/src/otakulink_network.c",
                           "void otakulink_network_get_info("))
    pieces.append(r"""
// Run exactly one iteration at the production tick rate, after the other stubs.
#undef pdMS_TO_TICKS
#define pdMS_TO_TICKS(ms) ((ms) / 10)
typedef uint32_t TickType_t;
static uint32_t requested, slept;
#define xSemaphoreTakeRecursive(lock, timeout) pdTRUE
#define xSemaphoreGiveRecursive(lock) ((void)0)
#define lv_timer_handler() requested
#define present_canvas() ((void)0)
#define vTaskDelay(ticks) do { slept = (ticks); return; } while (0)
""")
    pieces.append(function(root / "components/otakulink_display/src/otakulink_display.c",
                           "static void lvgl_task("))
    pieces.append("#undef pdMS_TO_TICKS\n#define pdMS_TO_TICKS(ms) (ms)")
    pieces.append(CHECKS)
    with tempfile.TemporaryDirectory(prefix="otakulink-io-") as directory:
        source = Path(directory) / "checks.c"
        binary = Path(directory) / "checks"
        source.write_text("\n".join(pieces))
        subprocess.run([
            "cc", "-std=c11", "-Wall", "-Wextra", "-Werror", "-fsanitize=address,undefined",
            "-I" + str(root / "components/otakulink_core/include"),
            "-I" + str(root / "components/otakulink_logs/include"),
            str(source), str(root / "components/otakulink_core/src/otakulink_core.c"), "-o", str(binary),
        ], check=True)
        failed = [name for name in ("form", "ssid", "logs", "radio")
                  if subprocess.run([str(binary), name], cwd=directory).returncode != 0]
        if failed:
            raise SystemExit("FAILED: " + ", ".join(failed))


if __name__ == "__main__":
    main()

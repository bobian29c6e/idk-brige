#include "esp_app_format.h"
#include "ota.h"
#include "esp_ota_ops.h"
#include "esp_mac.h"
#include "esp_timer.h"
#include "esp_log.h"
#include "esp_random.h"
#include "esp_heap_caps.h"
#include "lwip/sockets.h"
#include "esp_task_wdt.h"
#include "esp_system.h"
#include "mbedtls/sha256.h"
#include "nvs.h"
#include <stdatomic.h>
#include <string.h>
#include <stdlib.h>

#if !CONFIG_BOOTLOADER_APP_ROLLBACK_ENABLE || !CONFIG_SECURE_SIGNED_ON_UPDATE_NO_SECURE_BOOT ||         \
    !CONFIG_SECURE_SIGNED_APPS_RSA_SCHEME || CONFIG_SECURE_BOOT
#error Build with build-signed.sh and a clean OTA configuration
#endif

#define TAG "OTAKULINK_OTA"
#define CHUNK 32768
static const char *const phases[] = {"idle",    "pairing", "receiving", "verifying", "rebooting",
                                     "testing", "success", "failed",    "rollback"};
static portMUX_TYPE mux = portMUX_INITIALIZER_UNLOCKED;
static ota_view view;
static atomic_bool frame, poll_started, active;
static char id[13], reason[48];
static nvs_handle_t nv;
static QueueHandle_t queue;
static atomic_bool pending;
static const esp_partition_t *target;
static esp_ota_handle_t writer;
static int64_t start, last, restart;
static size_t received, total;
static atomic_uint acknowledged;
static mbedtls_sha256_context hash;
static uint8_t expected[32];

static int64_t now(void) { return esp_timer_get_time() / 1000; }
bool ota_busy(void) { return atomic_load(&active); }
void ota_first_frame(void) { frame = true; }
void ota_poll_started(void) { poll_started = true; }
ota_view ota_screen(void)
{
    taskENTER_CRITICAL(&mux);
    ota_view v = view;
    taskEXIT_CRITICAL(&mux);
    return v;
}

static void phase(ota_phase p, const char *why)
{
    taskENTER_CRITICAL(&mux);
    view.phase = p;
    strlcpy(reason, why, sizeof(reason));
    taskEXIT_CRITICAL(&mux);
    active = p >= RECEIVING && p <= TESTING;
    ESP_LOGI(TAG, "%s %s", phases[p], why);
}

static void record(ota_phase p, const char *why)
{
    phase(p, why);
    if (nvs_set_str(nv, "result", phases[p]) || nvs_set_str(nv, "why", why) || nvs_commit(nv))
        ESP_LOGE(TAG, "cannot persist OTA result");
}

static void deadline(void *arg)
{
    ESP_LOGE(TAG, "trial boot timeout");
    esp_restart();
}

static esp_timer_handle_t timer;
static atomic_bool trial;
void ota_boot(void)
{
    esp_ota_img_states_t state;
    trial = esp_ota_get_state_partition(esp_ota_get_running_partition(), &state) == ESP_OK &&
            state == ESP_OTA_IMG_PENDING_VERIFY;
    if (trial) {
        phase(TESTING, "");
        esp_timer_create_args_t args = {.callback = deadline, .name = "ota_trial"};
        ESP_ERROR_CHECK(esp_timer_create(&args, &timer));
        ESP_ERROR_CHECK(esp_timer_start_once(timer, 30000000));
        ESP_ERROR_CHECK(esp_task_wdt_add(NULL));
    }
}

void ota_ready(void)
{
    if (trial) {
        while ((!frame || !poll_started) && now() < 28500) {
            esp_task_wdt_reset();
            vTaskDelay(pdMS_TO_TICKS(50));
        }
        if (!frame || !poll_started || esp_ota_mark_app_valid_cancel_rollback() != ESP_OK) {
            record(FAILED, !frame ? "LCD first frame" : !poll_started ? "poll task" : "confirm image");
            esp_ota_mark_app_invalid_rollback_and_reboot();
            esp_restart();
        }
        esp_timer_stop(timer);
        esp_task_wdt_delete(NULL);
        trial = false;
        record(SUCCESS, "");
    }
}

static unsigned build(const char *v)
{
    unsigned a, b, c, d;
    char extra;
    return sscanf(v, "%3u.%3u.%3u+%9u%c", &a, &b, &c, &d, &extra) == 4 ? d : 0;
}

void ota_info(cJSON *r)
{
    const char *v = esp_app_get_description()->version;
    cJSON_AddStringToObject(r, "device_id", id);
    cJSON_AddStringToObject(r, "model", "JC4827W543");
    cJSON_AddStringToObject(r, "version", v);
    cJSON_AddNumberToObject(r, "build", build(v));
    cJSON_AddNumberToObject(r, "layout", 1);
    cJSON_AddNumberToObject(r, "capacity", target->size);
    cJSON_AddBoolToObject(r, "ota", true);
}

static esp_err_t send_json(httpd_req_t *req, cJSON *obj)
{
    char *s = cJSON_PrintUnformatted(obj);
    cJSON_Delete(obj);
    httpd_resp_set_type(req, "application/json");
    httpd_resp_set_hdr(req, "Cache-Control", "no-store");
    esp_err_t e = s ? httpd_resp_sendstr(req, s) : ESP_FAIL;
    free(s);
    return e;
}

typedef struct {
    uint8_t id[8], key[32];
} client;
static client clients[4];
static bool empty(const uint8_t *key);
static void hex(cJSON *, const char *, const void *, size_t);

static esp_err_t status(httpd_req_t *req)
{
    cJSON *r = cJSON_CreateObject();
    ota_info(r);
    char why[sizeof(reason)];
    taskENTER_CRITICAL(&mux);
    ota_view v = view;
    memcpy(why, reason, sizeof(why));
    taskEXIT_CRITICAL(&mux);
    cJSON_AddStringToObject(r, "state", phases[v.phase]);
    cJSON_AddStringToObject(r, "reason", why);
    cJSON_AddNumberToObject(r, "percent", v.percent);
    cJSON_AddNumberToObject(r, "received", atomic_load(&acknowledged));
    cJSON_AddBoolToObject(r, "retry_upload", true);
    cJSON_AddStringToObject(r, "partition", esp_ota_get_running_partition()->label);
    client snapshot[4] = {0};
    size_t bytes = sizeof(snapshot);
    nvs_get_blob(nv, "clients", snapshot, &bytes);
    cJSON *list = cJSON_AddArrayToObject(r, "clients");
    for (int i = 0; i < 4; i++)
        if (!empty(snapshot[i].key)) {
            cJSON *item = cJSON_CreateObject();
            hex(item, "id", snapshot[i].id, 8);
            cJSON_AddItemToArray(list, item);
        }
    return send_json(req, r);
}

static void stop(const char *why)
{
    if (writer)
        esp_ota_abort(writer);
    writer = 0;
    mbedtls_sha256_free(&hash);
    acknowledged = 0;
    record(FAILED, why);
}

static bool newer(const uint8_t *p, size_t len)
{
    if (len < sizeof(esp_image_header_t) + 8 + sizeof(esp_app_desc_t))
        return false;
    esp_image_header_t h;
    esp_app_desc_t app;
    memcpy(&h, p, sizeof(h));
    memcpy(&app, p + sizeof(h) + 8, sizeof(app));
    const esp_app_desc_t *cur = esp_app_get_description();
    if (h.magic != ESP_IMAGE_HEADER_MAGIC || h.chip_id != CONFIG_IDF_FIRMWARE_CHIP_ID ||
        app.magic_word != ESP_APP_DESC_MAGIC_WORD ||
        memcmp(cur->project_name, app.project_name, sizeof(app.project_name)) ||
        !memchr(app.version, 0, 32) || build(app.version) <= build(cur->version))
        return false;
    unsigned a, b, c, d, e, f;
    sscanf(app.version, "%3u.%3u.%3u", &a, &b, &c);
    sscanf(cur->version, "%3u.%3u.%3u", &d, &e, &f);
    if ((a * 1000 + b) * 1000 + c <= (d * 1000 + e) * 1000 + f)
        return false;
    taskENTER_CRITICAL(&mux);
    memcpy(view.version, app.version, 32);
    view.percent = 0;
    taskEXIT_CRITICAL(&mux);
    return true;
}

// Only the worker touches the OTA handle. Boot selection is a separate authenticated step.
static bool write_chunk(const uint8_t *p, size_t n, size_t offset, size_t size, const uint8_t digest[32])
{
    if (!offset) {
        if (ota_busy() || size > target->size || size < 8192 || size % 4096 || !newer(p, n))
            return false;
        start = last = now();
        total = size;
        received = 0;
        acknowledged = 0;
        memcpy(expected, digest, 32);
        phase(RECEIVING, "");
        mbedtls_sha256_init(&hash);
        if (esp_ota_begin(target, OTA_WITH_SEQUENTIAL_WRITES, &writer) ||
            mbedtls_sha256_starts(&hash, 0)) {
            stop("begin");
            return false;
        }
    }
    if (!writer || offset != received || size != total || n > total - received ||
        memcmp(expected, digest, 32) || !n)
        return false;
    for (size_t i = 0; i < n; i += 4096) {
        size_t len = n - i > 4096 ? 4096 : n - i;
        if (esp_ota_write(writer, p + i, len) || mbedtls_sha256_update(&hash, p + i, len)) {
            stop("flash write");
            return false;
        }
    }
    received += n;
    acknowledged = received;
    last = now();
    taskENTER_CRITICAL(&mux);
    view.percent = received * 100 / total;
    taskEXIT_CRITICAL(&mux);
    if (received == total) {
        phase(VERIFYING, "");
        uint8_t actual[32];
        if (mbedtls_sha256_finish(&hash, actual) || memcmp(actual, expected, 32)) {
            stop("sha256");
            return false;
        }
        mbedtls_sha256_free(&hash);
        esp_err_t err = esp_ota_end(writer);
        writer = 0;
        if (err) {
            stop("image/signature");
            return false;
        }
        last = now();
    }
    return true;
}

static bool commit_image(void)
{
    if (ota_screen().phase != VERIFYING || writer || received != total)
        return false;
    if (nvs_set_str(nv, "attempt", view.version) || nvs_commit(nv) ||
        esp_ota_set_boot_partition(target)) {
        stop("boot partition");
        return false;
    }
    record(REBOOTING, "");
    restart = now() + 1200;
    return true;
}

static void request(httpd_req_t *req);
static void expire_pair(void);
static bool transfer_expired(int64_t t)
{
    return ota_busy() && !restart && !trial && (t - last >= 15000 || t - start >= 300000);
}

static void check_timeout(void)
{
    if (transfer_expired(now()))
        stop("transfer timeout");
}


static void worker(void *arg)
{
    for (;;) {
        httpd_req_t *req;
        if (xQueueReceive(queue, &req, pdMS_TO_TICKS(100))) {
            request(req);
            httpd_req_async_handler_complete(req);
        }
        expire_pair();
        if (restart && now() >= restart)
            esp_restart();
        check_timeout();
    }
}

static esp_err_t dispatch(httpd_req_t *req)
{
    httpd_req_t *copy = NULL;
    bool oversized = req->content_len > CHUNK + 72;
    if (oversized || atomic_exchange(&pending, true)) {
        cJSON *r = cJSON_CreateObject();
        httpd_resp_set_status(req, oversized ? "413 Payload Too Large" : "409 Conflict");
        httpd_resp_set_hdr(req, "Connection", "close");
        cJSON_AddStringToObject(r, "device_id", id);
        cJSON_AddStringToObject(r, "code", oversized ? "size" : "busy");
        cJSON_AddStringToObject(r, "error", oversized ? "请求过大" : "设备忙");
        send_json(req, r);
        return ESP_FAIL; // Close without parsing an unread request body as another command.
    }
    if (httpd_req_async_handler_begin(req, &copy) != ESP_OK || !xQueueSend(queue, &copy, 0)) {
        if (copy)
            httpd_req_async_handler_complete(copy);
        pending = false;
        return ESP_FAIL;
    }
    return ESP_OK;
}

void ota_register(httpd_handle_t server)
{
    uint8_t mac[6];
    ESP_ERROR_CHECK(esp_read_mac(mac, ESP_MAC_WIFI_STA));
    snprintf(id, sizeof(id), "%02x%02x%02x%02x%02x%02x", MAC2STR(mac));
    ESP_ERROR_CHECK(nvs_open("ota", NVS_READWRITE, &nv));
    size_t bytes = sizeof(clients);
    esp_err_t err = nvs_get_blob(nv, "clients", clients, &bytes);
    if (err != ESP_ERR_NVS_NOT_FOUND)
        ESP_ERROR_CHECK(err || bytes != sizeof(clients) ? ESP_FAIL : ESP_OK);
    target = esp_ota_get_next_update_partition(NULL);
    ESP_ERROR_CHECK(target ? ESP_OK : ESP_FAIL);
    if (!trial) {
        char result[24] = {0}, why[48] = {0}, attempt[32] = {0};
        size_t a = sizeof(result), b = sizeof(why), c = sizeof(attempt);
        nvs_get_str(nv, "result", result, &a);
        nvs_get_str(nv, "why", why, &b);
        if (!nvs_get_str(nv, "attempt", attempt, &c) &&
            strcmp(attempt, esp_app_get_description()->version)) {
            record(ROLLBACK, *why ? why : "trial reset");
            nvs_erase_key(nv, "attempt");
            nvs_commit(nv);
        } else if (!strcmp(result, "rebooting") && *attempt && !strcmp(attempt, esp_app_get_description()->version)) {
            esp_ota_img_states_t state;
            if (esp_ota_get_state_partition(esp_ota_get_running_partition(), &state) == ESP_OK &&
                state == ESP_OTA_IMG_VALID) record(SUCCESS, "");
        } else if (!strcmp(result, "success"))
            phase(SUCCESS, "");
        else if (!strcmp(result, "failed"))
            phase(FAILED, why);
        else if (!strcmp(result, "rollback"))
            phase(ROLLBACK, why);
    }
    queue = xQueueCreate(1, sizeof(httpd_req_t *));
    ESP_ERROR_CHECK(queue && xTaskCreate(worker, "ota", 12288, NULL, 4, NULL) == pdPASS ? ESP_OK
                                                                                        : ESP_FAIL);
    const char *paths[] = {"/api/ota/status", "/api/ota/pair",   "/api/ota/challenge",
                           "/api/ota/upload", "/api/ota/cancel", "/api/ota/revoke"};
    for (int i = 0; i < 6; i++) {
        httpd_uri_t uri = {.uri = paths[i],
                           .method = i ? HTTP_POST : HTTP_GET,
                           .handler = i ? dispatch : status,
                           .user_ctx = (void *)(paths[i] + 9)};
        ESP_ERROR_CHECK(httpd_register_uri_handler(server, &uri));
    }
}

#include "esp_srp.h"
#include "mbedtls/md.h"
#include "mbedtls/dhm.h"
#include "mbedtls/constant_time.h"
#include "mbedtls/platform_util.h"

static esp_srp_handle_t *srp;
static int64_t locked, valid_until;
static unsigned failures;
static uint8_t nonce[32], last_packet[32];
static bool can_ack;
static client *owner;
static uint32_t owner_ip;

static void hex(cJSON *out, const char *field, const void *data, size_t n)
{
    const uint8_t *p = data;
    char *buf = malloc(n * 2 + 1);
    if (!buf)
        return;
    for (size_t i = 0; i < n; i++)
        sprintf(buf + 2 * i, "%02x", p[i]);
    cJSON_AddStringToObject(out, field, buf);
    free(buf);
}

static bool empty(const uint8_t *key)
{
    static const uint8_t zero[32];
    return !memcmp(key, zero, 32);
}

static bool persist(client *slot, const client *next)
{
    client old = *slot;
    *slot = *next;
    if (nvs_set_blob(nv, "clients", clients, sizeof(clients)) || nvs_commit(nv)) {
        *slot = old;
        return false;
    }
    return true;
}

static void clear_pair(void)
{
    if (srp)
        esp_srp_free(srp);
    srp = NULL;
    taskENTER_CRITICAL(&mux);
    view.pin = 0;
    view.expires = 0;
    taskEXIT_CRITICAL(&mux);
    phase(IDLE, "");
}

static void expire_pair(void)
{
    if (srp && now() >= view.expires)
        clear_pair();
}

// IDF 5.2's PIN convenience helper serializes salt as a minimal MPI but records
// the requested width. Supply a fixed-width salt and verifier to Security 2.
#include "mbedtls/sha512.h"
#include "mbedtls/bignum.h"
static const uint8_t prime[384] = MBEDTLS_DHM_RFC3526_MODP_3072_P_BIN;
static bool setup_verifier(const char *code, uint8_t salt[16])
{
    uint8_t inner[80], exponent[64], verifier[384];
    char credentials[24];
    esp_fill_random(salt, 16);
    memcpy(inner, salt, 16);
    int n = snprintf(credentials, sizeof(credentials), "%s:%s", id, code);
    mbedtls_mpi g, x, N, v;
    mbedtls_mpi_init(&g);
    mbedtls_mpi_init(&x);
    mbedtls_mpi_init(&N);
    mbedtls_mpi_init(&v);
    bool ok =
        !mbedtls_sha512((uint8_t *)credentials, n, inner + 16, 0) &&
        !mbedtls_sha512(inner, sizeof(inner), exponent, 0) &&
        !mbedtls_mpi_read_binary(&N, prime, sizeof(prime)) && !mbedtls_mpi_lset(&g, 5) &&
        !mbedtls_mpi_read_binary(&x, exponent, sizeof(exponent)) &&
        !mbedtls_mpi_exp_mod(&v, &g, &x, &N, NULL) &&
        !mbedtls_mpi_write_binary(&v, verifier, sizeof(verifier)) &&
        esp_srp_set_salt_verifier(srp, (char *)salt, 16, (char *)verifier, sizeof(verifier)) == ESP_OK;
    mbedtls_mpi_free(&g);
    mbedtls_mpi_free(&x);
    mbedtls_mpi_free(&N);
    mbedtls_mpi_free(&v);
    mbedtls_platform_zeroize(credentials, sizeof(credentials));
    mbedtls_platform_zeroize(inner, sizeof(inner));
    mbedtls_platform_zeroize(exponent, sizeof(exponent));
    return ok;
}

static const char *pair(const uint8_t *data, size_t n, cJSON *out)
{
    if (ota_busy() || now() < locked)
        return "设备忙或配对已锁定，请稍后重试";
    client *slot = NULL;
    for (int i = 0; i < 4; i++)
        if (empty(clients[i].key)) {
            slot = &clients[i];
            break;
        }
    if (!slot)
        return "已授权四台电脑，请先撤销一台";
    if (n == 0) {
        if (srp)
            return "已有配对请求，请等待配对码过期";
        uint8_t salt[16];
        char code[7], *B = NULL;
        int len = 0;
        unsigned pin = 100000 + esp_random() % 900000;
        snprintf(code, sizeof(code), "%06u", pin);
        srp = esp_srp_init(ESP_NG_3072);
        if (!srp || !setup_verifier(code, salt) ||
            esp_srp_srv_pubkey_from_salt_verifier(srp, &B, &len) != ESP_OK || !B || len <= 0 ||
            len > 384) {
            clear_pair();
            return "无法启动配对";
        }
        int64_t end = now() + 120000;
        taskENTER_CRITICAL(&mux);
        view.pin = pin;
        view.expires = end;
        taskEXIT_CRITICAL(&mux);
        phase(PAIRING, "");
        hex(out, "salt", salt, 16);
        hex(out, "B", B, len);
        return NULL;
    }
    if (!srp)
        return "配对码已失效";

    char *K = NULL, proof[64];
    uint16_t len = 0;
    client next = {0};
    uint8_t digest[32];
    // Require canonical non-zero A < N before calling the IDF Security 2 primitives.
    bool ok = n == 448 && data[0] && memcmp(data, prime, 384) < 0 &&
              esp_srp_get_session_key(srp, (char *)data, 384, &K, &len) == ESP_OK && len == 64 &&
              esp_srp_exchange_proofs(srp, id, strlen(id), (char *)data + 384, proof) == ESP_OK &&
              now() < view.expires && !mbedtls_sha256((uint8_t *)K, len, next.key, 0) &&
              !mbedtls_sha256(next.key, 32, digest, 0);
    clear_pair();
    if (!ok) {
        if (++failures >= 5) {
            locked = now() + 300000;
            failures = 0;
        }
        return "配对码错误或过期，请重新配对";
    }
    memcpy(next.id, digest, 8);
    failures = 0;
    if (!persist(slot, &next))
        return "无法保存授权";
    hex(out, "proof", proof, 64);
    return NULL;
}

static const char *command(uint32_t peer, const char *action, uint8_t *body, size_t n, cJSON *out)
{
    if (trial || restart)
        return "设备正在重启或自检";
    expire_pair();
    if (!strcmp(action, "pair"))
        return pair(body, n, out);
    // An exact retransmission can recover a lost ACK, never execute a write twice.
    bool data_packet = !strcmp(action, "upload") && n > 72;
    uint8_t fingerprint[32];
    if (data_packet) {
        if (mbedtls_sha256(body, n, fingerprint, 0)) return "摘要计算失败";
        if (can_ack && owner && peer == owner_ip && now() < valid_until && ota_busy() &&
            !mbedtls_ct_memcmp(fingerprint, last_packet, 32)) {
            // A verified duplicate recovers a lost ACK without a second flash write.
            last = now();
            hex(out, "nonce", nonce, 32);
            cJSON_AddNumberToObject(out, "received", received);
            return NULL;
        }
    }
    if (!strcmp(action, "challenge")) {
        if (ota_busy() || srp || n != 8)
            return "设备忙";
        client *match = NULL;
        for (int i = 0; i < 4; i++)
            if (!empty(clients[i].key) && !memcmp(clients[i].id, body, 8))
                match = &clients[i];
        if (!match)
            return "未授权";
        owner = match;
        owner_ip = peer;
    } else {
        if (!owner || n < 32 || now() >= valid_until)
            return "授权已过期";
        // HMAC over fixed nonce, route name and exact bytes; rotate after every command.
        uint8_t mac[32];
        mbedtls_md_context_t ctx;
        mbedtls_md_init(&ctx);
        bool ok = !mbedtls_md_setup(&ctx, mbedtls_md_info_from_type(MBEDTLS_MD_SHA256), 1) &&
                  !mbedtls_md_hmac_starts(&ctx, owner->key, 32) &&
                  !mbedtls_md_hmac_update(&ctx, nonce, sizeof(nonce)) &&
                  !mbedtls_md_hmac_update(&ctx, (uint8_t *)action, strlen(action)) &&
                  !mbedtls_md_hmac_update(&ctx, body + 32, n - 32) && !mbedtls_md_hmac_finish(&ctx, mac);
        mbedtls_md_free(&ctx);
        if (!ok || mbedtls_ct_memcmp(mac, body, 32))
            return "签名错误或请求重复";
        valid_until = 0;
        if (owner_ip != peer) {
            if (ota_busy()) stop("uploader IP changed");
            return "电脑地址已改变，请重新开始";
        }
        body += 32;
        n -= 32;
        if (!strcmp(action, "upload")) {
            if (n < 40 || srp)
                return "升级请求无效";
            uint32_t offset, size;
            memcpy(&offset, body, 4);
            memcpy(&size, body + 4, 4);
            bool accept = n == 40 ? (offset == total && size == total &&
                                     !memcmp(body + 8, expected, 32) && commit_image())
                                  : write_chunk(body + 40, n - 40, offset, size, body + 8);
            if (!accept) {
                if (ota_busy())
                    stop("invalid upload");
                return "固件型号、版本、容量、写入或签名检查失败";
            }
        } else if (!strcmp(action, "cancel")) {
            if (ota_busy())
                stop("cancelled");
        } else if (!strcmp(action, "revoke")) {
            if (ota_busy() || n != 8)
                return "撤销请求无效";
            client blank = {0};
            for (int i = 0; i < 4; i++)
                if (!memcmp(body, clients[i].id, 8)) {
                    if (!persist(&clients[i], &blank))
                        return "保存失败";
                    if (owner == &clients[i])
                        owner = NULL;
                    return NULL;
                }
            return "未找到授权";
        } else
            return "命令无效";
    }
    can_ack = data_packet;
    if (can_ack) {
        memcpy(last_packet, fingerprint, sizeof(last_packet));
        cJSON_AddNumberToObject(out, "received", received);
    }
    esp_fill_random(nonce, sizeof(nonce));
    valid_until = now() + 30000;
    hex(out, "nonce", nonce, 32);
    return NULL;
}

static void request(httpd_req_t *req)
{
    size_t n = req->content_len, at = 0;
    uint8_t *body = heap_caps_malloc(n + 1, MALLOC_CAP_SPIRAM | MALLOC_CAP_8BIT);
    int64_t since = now();
    struct sockaddr_storage addr = {0};
    socklen_t len = sizeof(addr);
    uint32_t peer = 0;
    if (getpeername(httpd_req_to_sockfd(req), (struct sockaddr *)&addr, &len) == 0) {
        if (addr.ss_family == AF_INET) peer = ((struct sockaddr_in *)&addr)->sin_addr.s_addr;
#if CONFIG_LWIP_IPV6
        else if (addr.ss_family == AF_INET6) {
            struct in6_addr *v6 = &((struct sockaddr_in6 *)&addr)->sin6_addr;
            static const uint8_t mapped[12] = {[10]=255,[11]=255};
            if (!memcmp(v6->s6_addr,mapped,sizeof(mapped))) memcpy(&peer, &v6->s6_addr[12], sizeof(peer));
        }
#endif
    }
    // Count actual receive progress, not time since the preceding flash write.
    // Only the active uploader can extend the idle deadline. The total cap stays fixed.
    const bool uploading = peer && peer == owner_ip && owner && n > 72 &&
                           !strcmp(req->user_ctx, "upload");
    int64_t progress = since;
    while (body && at < n && now() - progress < 15000 && !transfer_expired(now())) {
        int r = httpd_req_recv(req, (char *)body + at, n - at > 4096 ? 4096 : n - at);
        if (r == HTTPD_SOCK_ERR_TIMEOUT)
            continue;
        if (r <= 0 || transfer_expired(now()))
            break;
        at += r;
        if (uploading && now() < valid_until && ota_busy())
            last = progress = now();
    }
    check_timeout();
    cJSON *out = cJSON_CreateObject();
    int64_t read_done = now();
    const char *err = peer && body && at == n ? command(peer, req->user_ctx, body, n, out) : "连接超时";
    free(body);
    if (err) {
        cJSON_AddStringToObject(out, "error", err);
        if (!strcmp(err, "设备忙")) {
            httpd_resp_set_status(req, "409 Conflict");
            cJSON_AddStringToObject(out, "code", "busy");
        } else if (at != n) {
            httpd_resp_set_hdr(req, "Connection", "close");
            cJSON_AddStringToObject(out, "code", "transport");
        }
    }
    cJSON_AddStringToObject(out, "device_id", id);
    // The worker is serial. Let the next request queue before the peer sees the ACK.
    int64_t handled = now();
    pending = false;
    esp_err_t sent = send_json(req, out);
    if (at != n)
        shutdown(httpd_req_to_sockfd(req), SHUT_RDWR);
    if (!strcmp(req->user_ctx, "upload"))
        ESP_LOGI(TAG, "upload bytes=%u/%u offset=%u recv=%lldms process=%lldms send=%lldms result=%s",
                 (unsigned)at, (unsigned)n, (unsigned)received, (long long)(read_done - since),
                 (long long)(handled - read_done), (long long)(now() - handled),
                 err ? err : (sent == ESP_OK ? "ok" : "send failed"));
}

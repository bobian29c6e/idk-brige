"""Run production HTTP polling and state transitions with fake IDF transport/NVS."""
from pathlib import Path
import os
import subprocess
import tempfile

root = Path(__file__).resolve().parents[2] / 'components'
sdk = Path(os.environ.get('IDF_PATH', Path.home() / 'esp/esp-idf'))
json = sdk / 'components/json/cJSON'
state = (root / 'otakulink_storage/src/otakulink_state.c').read_text()
bridge = (root / 'otakulink_bridge/src/otakulink_bridge.c').read_text()
code = r'''
#include <assert.h>
#include <stdlib.h>
#include <stdio.h>
#include <string.h>
#include "otakulink_state.h"
#include "cJSON.h"
#define ESP_OK 0
#define ESP_ERR_INVALID_ARG 1
#define ESP_ERR_HTTP_CONNECT 2
#define ESP_ERR_HTTP_EAGAIN 3
#define ESP_ERR_TIMEOUT 4
#define ESP_LOGW(...) ((void)0)
#define xSemaphoreTake(...) ((void)0)
#define xSemaphoreGive(...) ((void)0)
#define HTTP_EVENT_ON_DATA 1
static otakulink_state_snapshot_t s_state;
static int save_string(const char *key, const char *value) { return 0; }
typedef void *esp_http_client_handle_t;
typedef struct { int event_id, data_len; void *data, *user_data; } esp_http_client_event_t;
typedef struct {
    char *url;
    int (*event_handler)(esp_http_client_event_t *);
    void *user_data;
    int timeout_ms, buffer_size;
    bool disable_auto_redirect;
} esp_http_client_config_t;
static int created, cleaned, failure, status = 200;
static bool complete = true;
static char *body;
static int64_t tick;
static esp_http_client_config_t config;
static int64_t esp_timer_get_time(void) { return tick += 5000; }
static void *esp_http_client_init(esp_http_client_config_t *c) { config = *c; created++; return &config; }
static int esp_http_client_set_header(void *client, const char *key, const char *value) {
    assert(!strcmp(key, "Connection") && !strcmp(value, "keep-alive"));
    return ESP_OK;
}
static void esp_http_client_cleanup(void *client) { cleaned++; }
static int esp_http_client_get_status_code(void *client) { return status; }
static bool esp_http_client_is_complete_data_received(void *client) { return complete; }
static int esp_http_client_perform(void *client) {
    if (failure) return failure;
    int n = strlen(body);
    esp_http_client_event_t e = {1, n/2, body, config.user_data};
    config.event_handler(&e);
    e.data = body + n/2;
    e.data_len = n - n/2;
    config.event_handler(&e);
    return 0;
}
'''
code += state[state.index('esp_err_t otakulink_state_set_bridge'):state.index('void otakulink_state_set_custom_sprite')]
code += bridge[bridge.index('#define RESPONSE_CAPACITY'):bridge.index('static void bridge_task')]
code += r'''
int main(void) {
    const char *a = "192.168.31.105:8765";
    assert(!otakulink_state_set_bridge(a));
    char good[] = "{\"codex\":{\"tokens_today\":42,\"status\":\"idle\"}}";
    body = good;
    for (int i=0;i<1000;i++) assert(poll_snapshot(&s_state));
    assert(created == 1 && cleaned == 0 && s_state.codex.tokens_today == 42);
    uint32_t last = s_state.last_update_ms;
    failure = ESP_ERR_HTTP_CONNECT;
    assert(!poll_snapshot(&s_state) && !strcmp(s_state.bridge_error,"connect"));
    assert(cleaned == 1);
    failure = ESP_ERR_HTTP_EAGAIN;
    assert(!poll_snapshot(&s_state) && !strcmp(s_state.bridge_error,"timeout"));
    failure = 0;
    complete = false;
    assert(!poll_snapshot(&s_state) && !strcmp(s_state.bridge_error,"incomplete"));
    complete = true;
    status = 503;
    assert(!poll_snapshot(&s_state) && !strcmp(s_state.bridge_error,"http"));
    status = 200;
    body = "{}";
    assert(!poll_snapshot(&s_state) && !strcmp(s_state.bridge_error,"json"));
    char big[20000]; memset(big,'x',sizeof(big)); big[sizeof(big)-1]=0;
    body = big;
    assert(!poll_snapshot(&s_state) && !strcmp(s_state.bridge_error,"incomplete"));
    assert(s_state.last_update_ms == last && s_state.bridge_failures == 6);
    body = good;
    assert(poll_snapshot(&s_state) && !s_state.bridge_failures && !s_state.bridge_error[0]);
    otakulink_state_snapshot_t old = s_state;
    assert(!otakulink_state_set_bridge(a) && s_state.has_update);
    assert(!otakulink_state_set_bridge("192.168.31.199:8765"));
    assert(!otakulink_state_set_bridge(a));
    assert(!poll_snapshot(&old) && !s_state.has_update && s_state.last_update_ms == 0);
    assert(created == cleaned);
    puts("PASS bridge: 1000 polls, split/oversize bodies, failure recovery, late A-B-A responses");
}
'''
with tempfile.TemporaryDirectory() as tmp:
    temp = Path(tmp)
    (temp / 'esp_err.h').write_text('typedef int esp_err_t;\n')
    source = temp / 'bridge.c'
    source.write_text(code)
    subprocess.run(['cc', '-std=c11', '-I'+tmp, '-I'+str(json),
                    '-I'+str(root/'otakulink_storage/include'), '-I'+str(root/'otakulink_core/include'),
                    source, root/'otakulink_core/src/otakulink_core.c', json/'cJSON.c',
                    '-o', temp/'bridge'], check=True)
    subprocess.run([temp/'bridge'], check=True)

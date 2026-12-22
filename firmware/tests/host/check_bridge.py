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
typedef struct { int rssi; unsigned beacon_timeouts; } otakulink_network_info_t;
static void otakulink_network_get_info(otakulink_network_info_t *out) { out->rssi = -61; }
#define xSemaphoreTake(...) ((void)0)
#define xSemaphoreGive(...) ((void)0)
#define HTTP_EVENT_ON_DATA 1
#define HTTP_EVENT_ON_CONNECTED 2
static otakulink_state_snapshot_t s_state;
static int save_string(const char *key, const char *value) { return 0; }
typedef void *esp_http_client_handle_t;
typedef struct { int event_id, data_len; void *data, *user_data, *client; } esp_http_client_event_t;
typedef struct {
    char *url;
    int (*event_handler)(esp_http_client_event_t *);
    void *user_data;
    int timeout_ms, buffer_size;
    bool disable_auto_redirect;
} esp_http_client_config_t;
static int created, cleaned, failure, status = 200, connect_ms;
static bool complete = true;
static char *body;
static int64_t tick;
static esp_http_client_config_t config;
static int64_t esp_timer_get_time(void) { return tick += 5000; }
static void *esp_http_client_init(esp_http_client_config_t *c) { config = *c; connect_ms = c->timeout_ms; created++; return &config; }
static int esp_http_client_set_header(void *client, const char *key, const char *value) {
    assert(!strcmp(key, "Connection") && !strcmp(value, "keep-alive"));
    return ESP_OK;
}
static void esp_http_client_cleanup(void *client) { cleaned++; }
static int esp_http_client_get_status_code(void *client) { return status; }
static bool esp_http_client_is_complete_data_received(void *client) { return complete; }
static int esp_http_client_set_timeout_ms(void *client,int ms) {
    assert(client == &config);config.timeout_ms=ms;return ESP_OK;
}
static int esp_http_client_perform(void *client) {
    if (failure) return failure;
    esp_http_client_event_t connected_event = {.event_id=HTTP_EVENT_ON_CONNECTED,.client=client};
    assert(config.event_handler(&connected_event)==ESP_OK && config.timeout_ms==4000);
    int n = strlen(body);
    esp_http_client_event_t e = {1, n/2, body, config.user_data, client};
    config.event_handler(&e);
    e.data = body + n/2;
    e.data_len = n - n/2;
    config.event_handler(&e);
    return 0;
}
'''
code += state[state.index('esp_err_t otakulink_state_set_bridge'):state.index('void otakulink_state_set_custom_sprite')]
code += bridge[bridge.index('#define RESPONSE_CAPACITY'):bridge.index('static void bridge_task')]
network = (root/'otakulink_network/src/otakulink_network.c').read_text()
code += r'''
#define ESP_FAIL -1
#define ESP_ERR_INVALID_STATE 5
#define ERR_OK 0
#define esp_netif_get_handle_from_ifkey(k) k
#define esp_netif_get_netif_impl_index(k) (!strcmp(k,"WIFI_STA_DEF") ? 1 : -1)
#define esp_netif_tcpip_exec(fn,arg) fn(arg)
typedef unsigned ip4_addr_t;
#define IP4_ADDR(p,a,b,c,d) (*(p)=(a)<<24|(b)<<16|(c)<<8|(d))
struct netif { bool up; };
static struct netif wifi = {true};
#define netif_get_by_index(i) ((i)==1 ? &wifi : NULL)
#define netif_is_up(n) ((n)->up)
#define netif_is_link_up(n) ((n)->up)
static const unsigned local=0xc0a81fa8, mask=0xffffff00;
#define netif_ip4_addr(n) (&local)
#define netif_ip4_netmask(n) (&mask)
#define ip4_addr_isany(p) (!*(p))
#define ip4_addr_ismulticast(p) ((*(p)>>28)==14)
#define ip4_addr_isbroadcast(p,n) ((*(p)&255)==255)
#define ip4_addr_cmp(a,b) (*(a)==*(b))
#define ip4_addr_netcmp(a,b,m) (!((*(a)^*(b))&*(m)))
static unsigned probes;
static int etharp_request(struct netif *n,const ip4_addr_t *ip) {
    assert(n==&wifi && *ip==0xc0a81f69);
    probes++;
    return ERR_OK;
}
'''
code += network[network.index('// Re-resolve only'):network.index('static void check_bridge_recovery')]
code += r'''
static void test_stalled_bridge(void) {
    otakulink_state_snapshot_t s={.bridge="192.168.31.105:8765",.has_update=true,
        .last_update_ms=61146299,.bridge_failures=1,.bridge_error="timeout"};
    probe_stalled_bridge(&s,61151319);
    strcpy(s.bridge_error,"connect");
    s.bridge_failures=2;
    probe_stalled_bridge(&s,61156359);
    assert(!probes);
    s.bridge_failures=3;
    probe_stalled_bridge(&s,61161389);
    assert(probes==1);
    for (unsigned t=61162389;t<61445609;t+=1000) probe_stalled_bridge(&s,t);
    assert(probes==10);
    s.bridge_failures=0;
    probe_stalled_bridge(&s,61445609);
    s.bridge_failures=10;
    s.has_update=false;
    probe_stalled_bridge(&s,61500000);
    s.has_update=true;
    strcpy(s.bridge_error,"http");
    probe_stalled_bridge(&s,61600000);
    assert(probes==10);
    bridge_probe_t p={.index=1,.peer=0xc0a82069};
    assert(request_bridge_arp(&p)==ESP_ERR_INVALID_STATE);
    p.peer=local;
    assert(request_bridge_arp(&p)==ESP_ERR_INVALID_STATE);
    p.peer=0xc0a81fff;
    assert(request_bridge_arp(&p)==ESP_ERR_INVALID_STATE);
    wifi.up=false;
    p.peer=0xc0a81f69;
    assert(request_bridge_arp(&p)==ESP_ERR_INVALID_STATE);
    puts("PASS stalled Bridge: 13:53 outage timing, rate limit, recovery, scope");
}
'''
code += r'''
int main(void) {
    test_stalled_bridge();
    const char *a = "192.168.31.105:8765";
    assert(!otakulink_state_set_bridge(a));
    char good[] = "{\"codex\":{\"tokens_today\":42,\"status\":\"idle\"}}";
    body = good;
    for (int i=0;i<1000;i++) assert(poll_snapshot(&s_state, -60, 0) == POLL_ONLINE);
    assert(connect_ms == 1800 && config.timeout_ms == 4000);
    assert(created == 1 && cleaned == 0 && s_state.codex.tokens_today == 42);
    uint32_t last = s_state.last_update_ms;
    failure = ESP_ERR_HTTP_CONNECT;
    assert(poll_snapshot(&s_state, -60, 0) == POLL_FAILED && !strcmp(s_state.bridge_error,"connect"));
    assert(cleaned == 1);
    failure = ESP_ERR_HTTP_EAGAIN;
    assert(poll_snapshot(&s_state, -60, 123) == POLL_FAILED && !strcmp(s_state.bridge_error,"timeout"));
    assert(s_state.bridge_wake_late_ms == 123 && s_state.bridge_poll_errors == 2);
    failure = 0;
    complete = false;
    assert(poll_snapshot(&s_state, -60, 0) == POLL_FAILED && !strcmp(s_state.bridge_error,"incomplete"));
    complete = true;
    status = 503;
    assert(poll_snapshot(&s_state, -60, 0) == POLL_FAILED && !strcmp(s_state.bridge_error,"http"));
    status = 200;
    body = "{}";
    assert(poll_snapshot(&s_state, -60, 0) == POLL_FAILED && !strcmp(s_state.bridge_error,"json"));
    char big[20000]; memset(big,'x',sizeof(big)); big[sizeof(big)-1]=0;
    body = big;
    assert(poll_snapshot(&s_state, -60, 0) == POLL_FAILED && !strcmp(s_state.bridge_error,"incomplete"));
    assert(s_state.last_update_ms == last && s_state.bridge_failures == 6);
    body = good;
    assert(poll_snapshot(&s_state, -60, 0) == POLL_ONLINE && !s_state.bridge_failures && !s_state.bridge_error[0]);
    assert(!s_state.bridge_wake_late_ms && s_state.bridge_max_wake_late_ms == 123);
    assert(s_state.bridge_poll_errors == 6 && s_state.bridge_polls == 1007);
    otakulink_state_snapshot_t old = s_state;
    assert(!otakulink_state_set_bridge(a) && s_state.has_update);
    assert(!otakulink_state_set_bridge("192.168.31.199:8765"));
    assert(!otakulink_state_set_bridge(a));
    assert(poll_snapshot(&old, -60, 0) == POLL_FAILED && !s_state.has_update && s_state.last_update_ms == 0);
    assert(s_state.bridge_polls == 1007 && s_state.bridge_poll_errors == 6);
    assert(created == cleaned);
    failure = ESP_ERR_HTTP_CONNECT;
    old.has_update = false;
    assert(poll_snapshot(&old, -60, 0) == POLL_FAILED && !s_state.bridge_failures);
    assert(poll_snapshot(&s_state, -60, 0) == POLL_RETRY && connect_ms == 1800 && s_state.bridge_failures==1);
    assert(poll_snapshot(&s_state, -60, 0) == POLL_FAILED && connect_ms==4000 && s_state.bridge_failures==2);
    failure = 0;
    assert(poll_snapshot(&s_state, -60, 0) == POLL_ONLINE && connect_ms==4000 && s_state.bridge_failures==0);
    close_client();
    assert(poll_snapshot(&s_state, -60, 0) == POLL_ONLINE && connect_ms==4000);
    close_client();
    assert(created==cleaned);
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

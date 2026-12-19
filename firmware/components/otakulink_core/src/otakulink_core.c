#include "otakulink_core.h"

uint32_t otakulink_bridge_setup_remaining(uint32_t now_ms, uint32_t since_ms)
{
    uint32_t elapsed = now_ms - since_ms;
    return elapsed >= OTAKULINK_BRIDGE_SETUP_MS ? 0 :
        (OTAKULINK_BRIDGE_SETUP_MS - elapsed + 999u) / 1000u;
}

#include <stdio.h>
#include <stdlib.h>
#include <string.h>

typedef struct {
    const char *name;
    otakulink_display_mode_t mode;
} mode_entry_t;

static const mode_entry_t MODES[] = {
    {"codex", OTAKULINK_MODE_CODEX},
};

bool otakulink_display_mode_parse(const char *value, otakulink_display_mode_t *out)
{
    if (value == NULL || out == NULL) {
        return false;
    }

    for (size_t i = 0; i < sizeof(MODES) / sizeof(MODES[0]); ++i) {
        if (strcmp(value, MODES[i].name) == 0) {
            *out = MODES[i].mode;
            return true;
        }
    }
    return false;
}

const char *otakulink_display_mode_name(otakulink_display_mode_t mode)
{
    for (size_t i = 0; i < sizeof(MODES) / sizeof(MODES[0]); ++i) {
        if (mode == MODES[i].mode) {
            return MODES[i].name;
        }
    }
    return "codex";
}

// A new target gets one quick TCP retry before reporting a failed startup.
// Established sessions still use the independent stale-data deadline.
bool otakulink_bridge_connecting(bool configured, bool has_update, uint32_t failures,
                                 const char *error)
{
    return configured && !has_update &&
           (failures == 0 || (failures == 1 && error && !strcmp(error, "connect")));
}

bool otakulink_bridge_is_stale(uint32_t now_ms, uint32_t last_update_ms, bool has_update)
{
    return !has_update || (uint32_t)(now_ms - last_update_ms) > OTAKULINK_BRIDGE_STALE_MS;
}

bool otakulink_bridge_host_valid(const char *host)
{
    if (host == NULL || host[0] == '\0' || strspn(host, "0123456789.:") != strlen(host)) {
        return false;
    }

    unsigned a, b, c, d, port;
    int consumed = 0;
    if (sscanf(host, "%u.%u.%u.%u:%u%n", &a, &b, &c, &d, &port, &consumed) != 5 ||
        consumed != (int)strlen(host)) {
        return false;
    }
    return a <= 255 && b <= 255 && c <= 255 && d <= 255 && port >= 1 && port <= 65535;
}

static int hex_value(char value)
{
    if (value >= '0' && value <= '9') {
        return value - '0';
    }
    if (value >= 'a' && value <= 'f') {
        return value - 'a' + 10;
    }
    if (value >= 'A' && value <= 'F') {
        return value - 'A' + 10;
    }
    return -1;
}

bool otakulink_url_decode(char *value)
{
    if (value == NULL) {
        return false;
    }
    char *read = value;
    char *write = value;
    while (*read != '\0') {
        if (*read == '+') {
            *write++ = ' ';
            ++read;
            continue;
        }
        if (*read != '%') {
            *write++ = *read++;
            continue;
        }
        if (read[1] == '\0' || read[2] == '\0') {
            return false;
        }
        int high = hex_value(read[1]);
        int low = high >= 0 ? hex_value(read[2]) : -1;
        if (high < 0 || low < 0 || (high == 0 && low == 0)) {
            return false;
        }
        *write++ = (char)((high << 4) | low);
        read += 3;
    }
    *write = '\0';
    return true;
}

bool otakulink_wifi_credentials_valid(const char *ssid, const char *password)
{
    if (ssid == NULL || password == NULL) {
        return false;
    }
    size_t ssid_length = strlen(ssid);
    size_t password_length = strlen(password);
    return ssid_length >= 1 && ssid_length <= 32 &&
           (password_length == 0 || (password_length >= 8 && password_length <= 63));
}

bool otakulink_wifi_should_provision(unsigned disconnect_count)
{
    return disconnect_count >= OTAKULINK_WIFI_RETRY_LIMIT;
}

otakulink_wifi_action_t otakulink_wifi_disconnect_action(bool provisioning,
                                                          bool applying_credentials,
                                                          unsigned disconnect_count)
{
    if (provisioning) {
        if (!applying_credentials) {
            return OTAKULINK_WIFI_ACTION_WAIT;
        }
        return disconnect_count >= OTAKULINK_WIFI_CREDENTIAL_RETRY_LIMIT
                   ? OTAKULINK_WIFI_ACTION_START_SETUP
                   : OTAKULINK_WIFI_ACTION_RETRY;
    }
    return otakulink_wifi_should_provision(disconnect_count)
               ? OTAKULINK_WIFI_ACTION_START_SETUP
               : OTAKULINK_WIFI_ACTION_RETRY;
}

double otakulink_effective_quota_pct(double primary_pct, double weekly_pct)
{
    return primary_pct >= 0 ? primary_pct : weekly_pct;
}

double otakulink_remaining_quota_pct(double used_pct)
{
    if (used_pct < 0) {
        return -1;
    }
    if (used_pct > 100) {
        used_pct = 100;
    }
    return 100 - used_pct;
}

bool otakulink_rect_include(otakulink_rect_t *dirty, bool *has_dirty,
                            const otakulink_rect_t *area,
                            int16_t width, int16_t height)
{
    if (dirty == NULL || has_dirty == NULL || area == NULL || width <= 0 || height <= 0) {
        return false;
    }

    otakulink_rect_t clipped = {
        .x1 = area->x1 < 0 ? 0 : area->x1,
        .y1 = area->y1 < 0 ? 0 : area->y1,
        .x2 = area->x2 >= width ? width - 1 : area->x2,
        .y2 = area->y2 >= height ? height - 1 : area->y2,
    };
    if (clipped.x1 > clipped.x2 || clipped.y1 > clipped.y2 ||
        clipped.x1 >= width || clipped.y1 >= height || clipped.x2 < 0 || clipped.y2 < 0) {
        return false;
    }

    if (!*has_dirty) {
        *dirty = clipped;
        *has_dirty = true;
        return true;
    }

    if (clipped.x1 < dirty->x1) dirty->x1 = clipped.x1;
    if (clipped.y1 < dirty->y1) dirty->y1 = clipped.y1;
    if (clipped.x2 > dirty->x2) dirty->x2 = clipped.x2;
    if (clipped.y2 > dirty->y2) dirty->y2 = clipped.y2;
    return true;
}

const char *otakulink_format_token_count(char *out, size_t size, int tokens)
{
    if (out == NULL || size == 0) {
        return "";
    }
    int value = tokens < 0 ? 0 : tokens;
    if (value >= 1000000) {
        snprintf(out, size, "%.1fM", (double)value / 1000000.0);
    } else if (value >= 1000) {
        snprintf(out, size, "%.1fK", (double)value / 1000.0);
    } else {
        snprintf(out, size, "%d", value);
    }
    return out;
}

size_t otakulink_dns_build_a_reply(const uint8_t *query, size_t query_size,
                                   uint8_t *reply, size_t reply_size,
                                   const uint8_t ipv4[4])
{
    if (query == NULL || reply == NULL || ipv4 == NULL || query_size < 17 ||
        query[4] != 0 || query[5] != 1 || (query[2] & 0x80) != 0) {
        return 0;
    }

    size_t cursor = 12;
    while (cursor < query_size && query[cursor] != 0) {
        uint8_t label_size = query[cursor++];
        if (label_size > 63 || cursor + label_size > query_size) {
            return 0;
        }
        cursor += label_size;
    }
    if (cursor >= query_size || cursor + 5 > query_size) {
        return 0;
    }
    ++cursor;
    if (query[cursor + 2] != 0 || query[cursor + 3] != 1) {
        return 0;
    }
    bool is_a = query[cursor] == 0 && query[cursor + 1] == 1;
    size_t question_size = cursor + 4;
    if (reply_size < question_size + (is_a ? 16u : 0u)) {
        return 0;
    }

    memcpy(reply, query, question_size);
    reply[2] = 0x81;
    reply[3] = 0x80;
    reply[6] = 0;
    reply[7] = is_a ? 1 : 0;
    reply[8] = reply[9] = reply[10] = reply[11] = 0;

    // IPv4-only portal: return NOERROR/NODATA instead of timing out other queries.
    if (!is_a) return question_size;

    uint8_t answer[] = {
        0xc0, 0x0c,
        0x00, 0x01,
        0x00, 0x01,
        0x00, 0x00, 0x00, 0x00,
        0x00, 0x04,
        0, 0, 0, 0,
    };
    memcpy(answer + sizeof(answer) - 4, ipv4, 4);
    memcpy(reply + question_size, answer, sizeof(answer));
    return question_size + sizeof(answer);
}

otakulink_gif_result_t otakulink_gif_validate(const uint8_t *data,
                                               size_t size,
                                               uint16_t *width,
                                               uint16_t *height)
{
    if (size > OTAKULINK_GIF_MAX_BYTES) {
        return OTAKULINK_GIF_TOO_LARGE;
    }
    if (data == NULL || size < 10 ||
        (memcmp(data, "GIF87a", 6) != 0 && memcmp(data, "GIF89a", 6) != 0)) {
        return OTAKULINK_GIF_BAD_HEADER;
    }

    uint16_t parsed_width = (uint16_t)data[6] | ((uint16_t)data[7] << 8);
    uint16_t parsed_height = (uint16_t)data[8] | ((uint16_t)data[9] << 8);
    if (parsed_width != OTAKULINK_GIF_WIDTH || parsed_height != OTAKULINK_GIF_HEIGHT) {
        return OTAKULINK_GIF_BAD_DIMENSIONS;
    }

    if (width != NULL) {
        *width = parsed_width;
    }
    if (height != NULL) {
        *height = parsed_height;
    }
    return OTAKULINK_GIF_OK;
}

bool otakulink_sprite_frames_validate(const uint8_t *data, size_t size,
                                      otakulink_sprite_frames_info_t *info)
{
    if (data == NULL || size < OTAKULINK_SPRITE_HEADER_SIZE ||
        size > OTAKULINK_SPRITE_MAX_BYTES ||
        memcmp(data, OTAKULINK_SPRITE_MAGIC, OTAKULINK_SPRITE_MAGIC_SIZE) != 0) {
        return false;
    }
    uint16_t width = (uint16_t)data[8] | ((uint16_t)data[9] << 8);
    uint16_t height = (uint16_t)data[10] | ((uint16_t)data[11] << 8);
    uint8_t frame_count = data[12];
    uint16_t delay_ms = (uint16_t)data[14] | ((uint16_t)data[15] << 8);
    if (width != OTAKULINK_SPRITE_WIDTH || height != OTAKULINK_SPRITE_HEIGHT ||
        frame_count == 0 || frame_count > OTAKULINK_SPRITE_MAX_FRAMES ||
        delay_ms < 50 || delay_ms > 2000) {
        return false;
    }
    size_t frame_bytes = (size_t)width * height * OTAKULINK_SPRITE_BYTES_PER_PIXEL;
    size_t expected_size = OTAKULINK_SPRITE_HEADER_SIZE + frame_bytes * frame_count;
    if (size != expected_size) {
        return false;
    }
    if (info != NULL) {
        info->width = width;
        info->height = height;
        info->frame_count = frame_count;
        info->frame_delay_ms = delay_ms;
        info->frame_bytes = frame_bytes;
        info->pixel_data = data + OTAKULINK_SPRITE_HEADER_SIZE;
    }
    return true;
}

static const uint8_t *find_bytes(const uint8_t *data, size_t data_size,
                                 const uint8_t *needle, size_t needle_size)
{
    if (needle_size == 0 || data_size < needle_size) {
        return NULL;
    }
    for (size_t i = 0; i <= data_size - needle_size; ++i) {
        if (memcmp(data + i, needle, needle_size) == 0) {
            return data + i;
        }
    }
    return NULL;
}

bool otakulink_multipart_gif_extract(const uint8_t *body,
                                     size_t body_size,
                                     const char *boundary,
                                     const uint8_t **payload,
                                     size_t *payload_size)
{
    if (body == NULL || boundary == NULL || payload == NULL || payload_size == NULL) {
        return false;
    }
    size_t boundary_size = strlen(boundary);
    if (boundary_size == 0 || boundary_size > 70) {
        return false;
    }

    char prefix[75];
    int prefix_size = snprintf(prefix, sizeof(prefix), "--%s\r\n", boundary);
    if (prefix_size <= 0 || (size_t)prefix_size >= sizeof(prefix) ||
        body_size < (size_t)prefix_size || memcmp(body, prefix, prefix_size) != 0) {
        return false;
    }

    static const uint8_t HEADER_END[] = "\r\n\r\n";
    const uint8_t *header_end = find_bytes(body, body_size, HEADER_END, sizeof(HEADER_END) - 1);
    if (header_end == NULL) {
        return false;
    }
    const uint8_t *data_start = header_end + sizeof(HEADER_END) - 1;
    size_t remaining = body_size - (size_t)(data_start - body);

    char suffix[78];
    int suffix_size = snprintf(suffix, sizeof(suffix), "\r\n--%s", boundary);
    if (suffix_size <= 0 || (size_t)suffix_size >= sizeof(suffix)) {
        return false;
    }
    const uint8_t *data_end = find_bytes(data_start, remaining,
                                         (const uint8_t *)suffix, (size_t)suffix_size);
    if (data_end == NULL || data_end == data_start) {
        return false;
    }

    *payload = data_start;
    *payload_size = (size_t)(data_end - data_start);
    return true;
}

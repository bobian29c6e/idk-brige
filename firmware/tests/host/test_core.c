#include "otakulink_core.h"

#include <assert.h>
#include <arpa/inet.h>
#include <stdint.h>
#include <stdio.h>
#include <string.h>


static void test_display_mode_rejects_removed_and_unknown_modes(void)
{
    otakulink_display_mode_t mode = OTAKULINK_MODE_CODEX;

    assert(otakulink_display_mode_parse("codex", &mode));
    assert(mode == OTAKULINK_MODE_CODEX);
    assert(!otakulink_display_mode_parse("claude", &mode));
    assert(!otakulink_display_mode_parse("dual", &mode));
    assert(!otakulink_display_mode_parse("net", &mode));
    assert(!otakulink_display_mode_parse("music", &mode));
    assert(!otakulink_display_mode_parse("auto", &mode));
    assert(!otakulink_display_mode_parse("stock", &mode));
    assert(!otakulink_display_mode_parse("", &mode));
    assert(!otakulink_display_mode_parse(NULL, &mode));
}

static void test_bridge_becomes_stale_only_after_ten_seconds(void)
{
    assert(otakulink_bridge_connecting(true, false, 0, ""));
    assert(otakulink_bridge_connecting(true, false, 1, "connect"));
    assert(!otakulink_bridge_connecting(true, false, 2, "connect"));
    assert(!otakulink_bridge_connecting(true, false, 1, "json"));
    assert(!otakulink_bridge_connecting(false, false, 0, ""));
    assert(!otakulink_bridge_connecting(true, true, 1, "connect"));
    assert(!otakulink_bridge_is_stale(20000, 10000, true));
    assert(otakulink_bridge_is_stale(20001, 10000, true));
    assert(otakulink_bridge_is_stale(1, 0, false));
    assert(!otakulink_bridge_is_stale(500, 0xFFFFFF00u, true));
}

static void test_gif_validation_accepts_only_120_square_under_limit(void)
{
    uint8_t valid[10] = {'G', 'I', 'F', '8', '9', 'a', 120, 0, 120, 0};
    uint16_t width = 0;
    uint16_t height = 0;

    assert(otakulink_gif_validate(valid, sizeof(valid), &width, &height) == OTAKULINK_GIF_OK);
    assert(width == 120);
    assert(height == 120);

    valid[6] = 119;
    assert(otakulink_gif_validate(valid, sizeof(valid), NULL, NULL) == OTAKULINK_GIF_BAD_DIMENSIONS);
    valid[6] = 120;
    valid[0] = 'B';
    assert(otakulink_gif_validate(valid, sizeof(valid), NULL, NULL) == OTAKULINK_GIF_BAD_HEADER);
    valid[0] = 'G';
    assert(otakulink_gif_validate(valid, OTAKULINK_GIF_MAX_BYTES + 1, NULL, NULL) == OTAKULINK_GIF_TOO_LARGE);
    assert(otakulink_gif_validate(valid, 9, NULL, NULL) == OTAKULINK_GIF_BAD_HEADER);
}

static void test_sprite_frame_package_validation(void)
{
    const size_t payload_size = OTAKULINK_SPRITE_WIDTH * OTAKULINK_SPRITE_HEIGHT *
                                OTAKULINK_SPRITE_BYTES_PER_PIXEL * 2;
    uint8_t package[OTAKULINK_SPRITE_HEADER_SIZE +
                    OTAKULINK_SPRITE_WIDTH * OTAKULINK_SPRITE_HEIGHT *
                        OTAKULINK_SPRITE_BYTES_PER_PIXEL * 2] = {0};
    memcpy(package, OTAKULINK_SPRITE_MAGIC, OTAKULINK_SPRITE_MAGIC_SIZE);
    package[8] = OTAKULINK_SPRITE_WIDTH;
    package[10] = OTAKULINK_SPRITE_HEIGHT;
    package[12] = 2;
    package[14] = 180;

    otakulink_sprite_frames_info_t info = {0};
    assert(otakulink_sprite_frames_validate(package, sizeof(package), &info));
    assert(info.width == OTAKULINK_SPRITE_WIDTH);
    assert(info.height == OTAKULINK_SPRITE_HEIGHT);
    assert(info.frame_count == 2);
    assert(info.frame_delay_ms == 180);
    assert(info.frame_bytes == payload_size / 2);
    assert(info.pixel_data == package + OTAKULINK_SPRITE_HEADER_SIZE);

    package[0] = 'X';
    assert(!otakulink_sprite_frames_validate(package, sizeof(package), NULL));
    package[0] = 'O';
    package[12] = 0;
    assert(!otakulink_sprite_frames_validate(package, sizeof(package), NULL));
    package[12] = OTAKULINK_SPRITE_MAX_FRAMES + 1;
    assert(!otakulink_sprite_frames_validate(package, sizeof(package), NULL));
    package[12] = 2;
    assert(!otakulink_sprite_frames_validate(package, sizeof(package) - 1, NULL));
}

static void test_bridge_host_requires_ipv4_and_valid_port(void)
{
    assert(otakulink_bridge_host_valid("192.168.1.20:8765"));
    assert(otakulink_bridge_host_valid("10.0.0.2:1"));
    assert(!otakulink_bridge_host_valid("192.168.1.20"));
    assert(!otakulink_bridge_host_valid("bridge.local:8765"));
    assert(!otakulink_bridge_host_valid("256.1.1.1:8765"));
    assert(!otakulink_bridge_host_valid("192.168.1.20:0"));
    assert(!otakulink_bridge_host_valid("192.168.1.20:65536"));
    assert(!otakulink_bridge_host_valid("192.168.1.20:8765/path"));
}

static void test_url_decode_accepts_standard_form_encoding(void)
{
    char host[] = "192.168.1.104%3A8765";
    assert(otakulink_url_decode(host));
    assert(strcmp(host, "192.168.1.104:8765") == 0);

    char text[] = "Codex%20Bridge";
    assert(otakulink_url_decode(text));
    assert(strcmp(text, "Codex Bridge") == 0);

    char invalid_hex[] = "%GG";
    assert(!otakulink_url_decode(invalid_hex));
    char incomplete[] = "%2";
    assert(!otakulink_url_decode(incomplete));
    char nul[] = "%00";
    assert(!otakulink_url_decode(nul));
}

static void test_wifi_credentials_and_retry_policy(void)
{
    assert(otakulink_wifi_credentials_valid("TestNetwork", "testpass123"));
    assert(otakulink_wifi_credentials_valid("OpenWiFi", ""));
    assert(!otakulink_wifi_credentials_valid("", "testpass123"));
    assert(!otakulink_wifi_credentials_valid(NULL, "testpass123"));
    assert(!otakulink_wifi_credentials_valid("TestNetwork", "short"));

    char long_ssid[34];
    memset(long_ssid, 's', sizeof(long_ssid));
    long_ssid[33] = '\0';
    assert(!otakulink_wifi_credentials_valid(long_ssid, "testpass123"));

    assert(!otakulink_wifi_should_provision(OTAKULINK_WIFI_RETRY_LIMIT - 1));
    assert(otakulink_wifi_should_provision(OTAKULINK_WIFI_RETRY_LIMIT));
    assert(otakulink_wifi_should_provision(OTAKULINK_WIFI_RETRY_LIMIT + 1));
}

static void test_wifi_provisioning_stops_old_retries_and_recovers_from_bad_credentials(void)
{
    assert(otakulink_wifi_disconnect_action(false, false, 1) ==
           OTAKULINK_WIFI_ACTION_RETRY);
    assert(otakulink_wifi_disconnect_action(false, false,
                                            OTAKULINK_WIFI_RETRY_LIMIT) ==
           OTAKULINK_WIFI_ACTION_START_SETUP);
    assert(otakulink_wifi_disconnect_action(true, false, 1) ==
           OTAKULINK_WIFI_ACTION_WAIT);
    assert(otakulink_wifi_disconnect_action(true, true, 1) ==
           OTAKULINK_WIFI_ACTION_RETRY);
    assert(otakulink_wifi_disconnect_action(true, true,
                                            OTAKULINK_WIFI_CREDENTIAL_RETRY_LIMIT) ==
           OTAKULINK_WIFI_ACTION_START_SETUP);
}

static void test_captive_dns_reply_points_to_setup_page(void)
{
    const uint8_t query[] = {
        0x12, 0x34, 0x01, 0x00, 0x00, 0x01, 0x00, 0x00,
        0x00, 0x00, 0x00, 0x00,
        0x07, 'e', 'x', 'a', 'm', 'p', 'l', 'e',
        0x03, 'c', 'o', 'm', 0x00,
        0x00, 0x01, 0x00, 0x01,
    };
    uint8_t ip[4];
    assert(inet_pton(AF_INET, OTAKULINK_SETUP_IP, ip) == 1);
    uint8_t reply[64] = {0};
    size_t reply_size = otakulink_dns_build_a_reply(
        query, sizeof(query), reply, sizeof(reply), ip);

    assert(reply_size == sizeof(query) + 16);
    assert(reply[0] == 0x12 && reply[1] == 0x34);
    assert(reply[2] == 0x81 && reply[3] == 0x80);
    assert(reply[6] == 0x00 && reply[7] == 0x01);
    assert(reply[sizeof(query)] == 0xc0 && reply[sizeof(query) + 1] == 0x0c);
    assert(memcmp(reply + reply_size - 4, ip, sizeof(ip)) == 0);

    assert(otakulink_dns_build_a_reply(query, 8, reply, sizeof(reply), ip) == 0);
    assert(otakulink_dns_build_a_reply(query, sizeof(query), reply,
                                       sizeof(query), ip) == 0);

    uint8_t other_query[sizeof(query)];
    memcpy(other_query, query, sizeof(query));
    const uint8_t types[] = {28, 65, 12, 13, 11, 2, 5, 6};
    for (size_t i = 0; i < sizeof(types); ++i) {
        other_query[sizeof(query) - 3] = types[i];
        reply_size = otakulink_dns_build_a_reply(
            other_query, sizeof(other_query), reply, sizeof(other_query), ip);
        assert(reply_size == sizeof(other_query));
        assert(reply[0] == query[0] && reply[1] == query[1]);
        assert(reply[2] == 0x81 && reply[3] == 0x80);
        assert(reply[6] == 0 && reply[7] == 0);
        assert(reply[8] == 0 && reply[9] == 0 && reply[10] == 0 && reply[11] == 0);
        assert(memcmp(reply + 12, other_query + 12, sizeof(query) - 12) == 0);
        assert(otakulink_dns_build_a_reply(other_query, sizeof(other_query), reply,
                                           sizeof(other_query) - 1, ip) == 0);
    }
    other_query[2] = 0x81; // Never answer a DNS response.
    assert(otakulink_dns_build_a_reply(other_query, sizeof(other_query), reply,
                                       sizeof(reply), ip) == 0);
    other_query[2] = 0x01;
    other_query[12] = 0xc0; // Compressed questions are not supported.
    assert(otakulink_dns_build_a_reply(other_query, sizeof(other_query), reply,
                                       sizeof(reply), ip) == 0);
}

static void test_multipart_gif_extracts_only_the_file_payload(void)
{
    static const uint8_t body[] =
        "--AaB03x\r\n"
        "Content-Disposition: form-data; name=\"file\"; filename=\"pet.gif\"\r\n"
        "Content-Type: image/gif\r\n\r\n"
        "GIF89ax\0x\0PAYLOAD"
        "\r\n--AaB03x--\r\n";
    const uint8_t *payload = NULL;
    size_t payload_size = 0;

    assert(otakulink_multipart_gif_extract(body, sizeof(body) - 1, "AaB03x",
                                           &payload, &payload_size));
    assert(payload_size == 17);
    assert(memcmp(payload, "GIF89ax\0x\0PAYLOAD", payload_size) == 0);
    assert(!otakulink_multipart_gif_extract(body, sizeof(body) - 1, "wrong",
                                            &payload, &payload_size));
}

static void test_quota_display_prefers_primary_window(void)
{
    assert(otakulink_effective_quota_pct(25.0, 40.0) == 25.0);
    assert(otakulink_effective_quota_pct(-1.0, 40.0) == 40.0);
    assert(otakulink_effective_quota_pct(25.0, -1.0) == 25.0);
    assert(otakulink_effective_quota_pct(-1.0, -1.0) == -1.0);
}

static void test_remaining_quota_converts_and_clamps_used_percent(void)
{
    assert(otakulink_remaining_quota_pct(17.0) == 83.0);
    assert(otakulink_remaining_quota_pct(0.0) == 100.0);
    assert(otakulink_remaining_quota_pct(120.0) == 0.0);
    assert(otakulink_remaining_quota_pct(-1.0) == -1.0);
}

static void test_token_count_uses_adaptive_units(void)
{
    char text[16];
    assert(strcmp(otakulink_format_token_count(text, sizeof(text), 864), "864") == 0);
    assert(strcmp(otakulink_format_token_count(text, sizeof(text), 17591), "17.6K") == 0);
    assert(strcmp(otakulink_format_token_count(text, sizeof(text), 1240000), "1.2M") == 0);
}

static void test_dirty_rectangle_merges_and_clips_screen_updates(void)
{
    otakulink_rect_t dirty = {0};
    bool has_dirty = false;
    const otakulink_rect_t top = {0, 0, 479, 19};
    const otakulink_rect_t bottom = {0, 20, 479, 271};
    const otakulink_rect_t clipped = {-10, -8, 40, 12};
    const otakulink_rect_t outside = {500, 300, 520, 320};

    assert(otakulink_rect_include(&dirty, &has_dirty, &top, 480, 272));
    assert(has_dirty);
    assert(dirty.x1 == 0 && dirty.y1 == 0 && dirty.x2 == 479 && dirty.y2 == 19);

    assert(otakulink_rect_include(&dirty, &has_dirty, &bottom, 480, 272));
    assert(dirty.x1 == 0 && dirty.y1 == 0 && dirty.x2 == 479 && dirty.y2 == 271);

    has_dirty = false;
    assert(otakulink_rect_include(&dirty, &has_dirty, &clipped, 480, 272));
    assert(dirty.x1 == 0 && dirty.y1 == 0 && dirty.x2 == 40 && dirty.y2 == 12);
    assert(!otakulink_rect_include(&dirty, &has_dirty, &outside, 480, 272));
    assert(dirty.x1 == 0 && dirty.y1 == 0 && dirty.x2 == 40 && dirty.y2 == 12);
}

int main(void)
{
    assert(otakulink_bridge_setup_remaining(1000, 1000) == 60);
    assert(otakulink_bridge_setup_remaining(60999, 1000) == 1);
    assert(otakulink_bridge_setup_remaining(61000, 1000) == 0);
    assert(otakulink_bridge_setup_remaining(70000, 69000) == 59);
    assert(otakulink_bridge_setup_remaining(59744, UINT32_MAX - 255) == 0);
    test_display_mode_rejects_removed_and_unknown_modes();
    test_bridge_becomes_stale_only_after_ten_seconds();
    test_gif_validation_accepts_only_120_square_under_limit();
    test_sprite_frame_package_validation();
    test_bridge_host_requires_ipv4_and_valid_port();
    test_url_decode_accepts_standard_form_encoding();
    test_wifi_credentials_and_retry_policy();
    test_wifi_provisioning_stops_old_retries_and_recovers_from_bad_credentials();
    test_captive_dns_reply_points_to_setup_page();
    test_multipart_gif_extracts_only_the_file_payload();
    test_quota_display_prefers_primary_window();
    test_remaining_quota_converts_and_clamps_used_percent();
    test_token_count_uses_adaptive_units();
    test_dirty_rectangle_merges_and_clips_screen_updates();
    puts("host core tests passed");
    return 0;
}

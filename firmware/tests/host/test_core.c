#include "otakulink_core.h"

#include <assert.h>
#include <stdint.h>
#include <stdio.h>
#include <string.h>

_Static_assert(sizeof(otakulink_music_asset_state_t) <= 96,
               "music asset task state must stay stack-safe");

static void test_display_mode_rejects_removed_and_unknown_modes(void)
{
    otakulink_display_mode_t mode = OTAKULINK_MODE_CODEX;

    assert(otakulink_display_mode_parse("codex", &mode));
    assert(mode == OTAKULINK_MODE_CODEX);
    assert(!otakulink_display_mode_parse("claude", &mode));
    assert(!otakulink_display_mode_parse("dual", &mode));
    assert(otakulink_display_mode_parse("net", &mode));
    assert(mode == OTAKULINK_MODE_NET);
    assert(otakulink_display_mode_parse("music", &mode));
    assert(mode == OTAKULINK_MODE_MUSIC);
    assert(!otakulink_display_mode_parse("auto", &mode));
    assert(!otakulink_display_mode_parse("stock", &mode));
    assert(!otakulink_display_mode_parse("", &mode));
    assert(!otakulink_display_mode_parse(NULL, &mode));
}

static void test_music_mode_uses_fast_bridge_poll(void)
{
    assert(otakulink_bridge_poll_delay_ms(OTAKULINK_MODE_MUSIC) == 500);
    assert(otakulink_bridge_poll_delay_ms(OTAKULINK_MODE_CODEX) == 1000);
}

static void test_music_assets_prefetch_in_every_display_mode(void)
{
    assert(otakulink_music_prefetch_enabled(true, "192.168.1.110:8765",
                                            20000, 10000, true));
    assert(otakulink_music_prefetch_enabled(true, "192.168.1.110:8765",
                                            20000, 19999, true));
    assert(!otakulink_music_prefetch_enabled(false, "192.168.1.110:8765",
                                             20000, 19999, true));
    assert(!otakulink_music_prefetch_enabled(true, "", 20000, 19999, true));
    assert(!otakulink_music_prefetch_enabled(true, "192.168.1.110:8765",
                                             20001, 10000, true));
    assert(!otakulink_music_prefetch_enabled(true, "192.168.1.110:8765",
                                             20000, 10000, false));
}

static void test_bridge_becomes_stale_only_after_ten_seconds(void)
{
    assert(!otakulink_bridge_is_stale(20000, 10000, true));
    assert(otakulink_bridge_is_stale(20001, 10000, true));
    assert(otakulink_bridge_is_stale(1, 0, false));
    assert(!otakulink_bridge_is_stale(500, 0xFFFFFF00u, true));
}

static void test_bridge_poll_health_counts_failures_and_reports_recovery(void)
{
    otakulink_bridge_poll_health_t health = {0};

    assert(otakulink_bridge_poll_record(&health, false) == 0);
    assert(health.consecutive_failures == 1);
    assert(otakulink_bridge_poll_record(&health, false) == 0);
    assert(health.consecutive_failures == 2);
    assert(otakulink_bridge_poll_record(&health, true) == 2);
    assert(health.consecutive_failures == 0);
    assert(otakulink_bridge_poll_record(&health, true) == 0);
}

static void test_bridge_setup_countdown_expires_after_one_minute(void)
{
    assert(otakulink_bridge_setup_seconds_remaining(1000, 1000) == 60);
    assert(otakulink_bridge_setup_seconds_remaining(1000, 1501) == 60);
    assert(otakulink_bridge_setup_seconds_remaining(1000, 2000) == 59);
    assert(otakulink_bridge_setup_seconds_remaining(1000, 60999) == 1);
    assert(otakulink_bridge_setup_seconds_remaining(1000, 61000) == 0);
    assert(otakulink_bridge_setup_seconds_remaining(0xFFFFFF00u, 0x00000000u) == 60);
}

static void test_wifi_reconfiguration_allows_captive_portal_response_time(void)
{
    assert(OTAKULINK_WIFI_RECONFIGURE_DELAY_MS >= 1500u);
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

static void test_captive_dns_reply_points_to_setup_page(void)
{
    const uint8_t query[] = {
        0x12, 0x34, 0x01, 0x00, 0x00, 0x01, 0x00, 0x00,
        0x00, 0x00, 0x00, 0x00,
        0x07, 'e', 'x', 'a', 'm', 'p', 'l', 'e',
        0x03, 'c', 'o', 'm', 0x00,
        0x00, 0x01, 0x00, 0x01,
    };
    const uint8_t ip[] = {192, 168, 4, 1};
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

static void test_net_tail_consumes_only_unseen_samples(void)
{
    assert(otakulink_net_fresh_sample_count(-1, 100, 12) == 8);
    assert(otakulink_net_fresh_sample_count(96, 100, 12) == 4);
    assert(otakulink_net_fresh_sample_count(80, 100, 12) == 12);
    assert(otakulink_net_fresh_sample_count(100, 100, 12) == 0);
    assert(otakulink_net_fresh_sample_count(101, 100, 12) == 0);
}

static void test_token_count_uses_adaptive_units(void)
{
    char text[16];
    assert(strcmp(otakulink_format_token_count(text, sizeof(text), 864), "864") == 0);
    assert(strcmp(otakulink_format_token_count(text, sizeof(text), 17591), "17.6K") == 0);
    assert(strcmp(otakulink_format_token_count(text, sizeof(text), 1240000), "1.2M") == 0);
}

static void test_media_time_uses_minutes_and_seconds(void)
{
    char text[16];
    assert(strcmp(otakulink_format_media_time(text, sizeof(text), 0), "0:00") == 0);
    assert(strcmp(otakulink_format_media_time(text, sizeof(text), 65), "1:05") == 0);
    assert(strcmp(otakulink_format_media_time(text, sizeof(text), -1), "0:00") == 0);
}

static void test_rgb565_rle_decodes_shared_wire_format(void)
{
    static const uint8_t encoded[] = {
        'O', 'T', 'K', 'R', 'L', 'E', '1', '\0',
        8, 0, 0, 0,
        0x81, 0x12, 0x34,
        0x01, 0xAB, 0xCD, 0xEF, 0x01,
    };
    static const uint8_t expected[] = {
        0x12, 0x34, 0x12, 0x34, 0xAB, 0xCD, 0xEF, 0x01,
    };
    uint8_t output[sizeof(expected)] = {0};

    assert(otakulink_rgb565_rle_decode(encoded, sizeof(encoded),
                                       output, sizeof(output)));
    assert(memcmp(output, expected, sizeof(expected)) == 0);
    assert(!otakulink_rgb565_rle_decode(encoded, sizeof(encoded) - 1,
                                        output, sizeof(output)));
    assert(!otakulink_rgb565_rle_decode(encoded, sizeof(encoded),
                                        output, sizeof(output) - 2));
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
    test_music_mode_uses_fast_bridge_poll();
    test_music_assets_prefetch_in_every_display_mode();
    test_display_mode_rejects_removed_and_unknown_modes();
    test_bridge_becomes_stale_only_after_ten_seconds();
    test_bridge_poll_health_counts_failures_and_reports_recovery();
    test_bridge_setup_countdown_expires_after_one_minute();
    test_wifi_reconfiguration_allows_captive_portal_response_time();
    test_gif_validation_accepts_only_120_square_under_limit();
    test_sprite_frame_package_validation();
    test_bridge_host_requires_ipv4_and_valid_port();
    test_url_decode_accepts_standard_form_encoding();
    test_wifi_credentials_and_retry_policy();
    test_captive_dns_reply_points_to_setup_page();
    test_multipart_gif_extracts_only_the_file_payload();
    test_quota_display_prefers_primary_window();
    test_remaining_quota_converts_and_clamps_used_percent();
    test_net_tail_consumes_only_unseen_samples();
    test_token_count_uses_adaptive_units();
    test_media_time_uses_minutes_and_seconds();
    test_rgb565_rle_decodes_shared_wire_format();
    test_dirty_rectangle_merges_and_clips_screen_updates();
    puts("host core tests passed");
    return 0;
}

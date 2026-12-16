#include "otakulink_log_policy.h"
#include <assert.h>
#include <stdio.h>

int main(void)
{
    time_t today = LOG_VALID_TIME + 40 * 86400;
    assert(!log_should_remove(today, today - LOG_KEEP_SECONDS + 1, 1024, 0, 1, false));
    assert(log_should_remove(today, today - LOG_KEEP_SECONDS, 1024, 0, 1, false));
    assert(!log_should_remove(100, 0, 1024, 0, 1, false));
    assert(!log_should_remove(today, 0, 1024, 0, 1, false));
    assert(!log_should_remove(today, today + 86400, 1024, 0, 1, false));
    assert(!log_should_remove(today, today, LOG_TOTAL_LIMIT, 0, 1, false));
    assert(log_should_remove(today, today, LOG_TOTAL_LIMIT, 1, 1, false));
    assert(log_should_remove(today, today, 0, 0, LOG_MAX_FILES - 1, false));
    assert(!log_should_remove(today, today - LOG_KEEP_SECONDS, LOG_TOTAL_LIMIT + 1, 0, 256, true));
    assert(log_safe_name("log-20261125-12abcd34-0000.txt"));
    assert(log_safe_name("log-00000000-12abcd34-0000.txt"));
    assert(!log_safe_name("../secret.txt"));
    assert(!log_safe_name("log-../secret.txt"));
    assert(!log_safe_name("log-%2e%2e.txt"));
    assert(!log_safe_name("family-photo.jpg"));
    puts("log policy: retention, quota, protected files, unsynced clocks, path validation passed");
}

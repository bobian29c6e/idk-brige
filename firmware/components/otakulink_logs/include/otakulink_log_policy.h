#pragma once
#include <stdbool.h>
#include <stddef.h>
#include <string.h>
#include <time.h>

#define LOG_VALID_TIME 1704067200
#define LOG_KEEP_SECONDS (7 * 86400)
#define LOG_TOTAL_LIMIT (100 * 1024 * 1024)
#define LOG_MAX_FILES 256

static inline bool log_safe_name(const char *name)
{
    size_t n = strlen(name);
    if (n < 9 || n >= 64 || strncmp(name, "log-", 4) || strcmp(name + n - 4, ".txt")) return false;
    for (size_t i = 4; i < n - 4; ++i)
        if (!((name[i] >= '0' && name[i] <= '9') || (name[i] >= 'a' && name[i] <= 'f') || name[i] == '-')) return false;
    return true;
}

static inline bool log_should_remove(time_t now, time_t modified, size_t total,
                                     size_t reserve, size_t count, bool protected_file)
{
    if (protected_file) return false;
    bool expired = now >= LOG_VALID_TIME && modified >= LOG_VALID_TIME &&
                   now >= modified && now - modified >= LOG_KEEP_SECONDS;
    return expired || total + reserve > LOG_TOTAL_LIMIT || count >= LOG_MAX_FILES - 1;
}

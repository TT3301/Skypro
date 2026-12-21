// sd_input_filter.h — Sender path filter for macOS Input Methods
//
// Lets synthetic events from macOS Input Methods (e.g., system or third-party IMEs)
// pass through untouched so IME modifier/replacement events do not get relayed
// into the virtual keyboard and trigger stuck-modifier resets.

#ifndef SD_INPUT_FILTER_H
#define SD_INPUT_FILTER_H

#include <string.h>

// Matches canonical executables inside standard macOS Input Methods directories:
//   /Library/Input Methods/...
//   /System/Library/Input Methods/...
//   /Users/<name>/Library/Input Methods/...
static inline int sdIsInputMethodPath(const char *path) {
    if (!path || path[0] == '\0') return 0;
    if (strstr(path, "/../") != NULL) return 0;
    size_t len = strlen(path);
    if (len >= 3 && strcmp(path + len - 3, "/..") == 0) return 0;

    if (strncmp(path, "/Library/Input Methods/", 23) == 0 && path[23] != '\0') return 1;
    if (strncmp(path, "/System/Library/Input Methods/", 30) == 0 && path[30] != '\0') return 1;
    if (strncmp(path, "/Users/", 7) == 0) {
        const char *slash = strchr(path + 7, '/');
        if (slash && slash > path + 7 &&
            strncmp(slash, "/Library/Input Methods/", 23) == 0 &&
            slash[23] != '\0') {
            return 1;
        }
    }
    return 0;
}

#endif // SD_INPUT_FILTER_H

/* Temporary workaround for microsandbox 0.7.16 passthroughfs returning EACCES instead of
 * ENODATA on hidden xattrs (fixed upstream in microsandbox PR #2125, unreleased as of 0.9.0-rc.1).
 * Preloaded only by /usr/local/bin/ls so `ls -l` does not print spurious Permission denied errors. */
#define _GNU_SOURCE
#include <dlfcn.h>
#include <errno.h>
#include <string.h>
#include <sys/xattr.h>

static int is_hidden_xattr(const char *name) {
    return name && (strncmp(name, "system.posix_acl_", 17) == 0 || strncmp(name, "security.", 9) == 0);
}

ssize_t getxattr(const char *path, const char *name, void *value, size_t size) {
    static ssize_t (*real_fn)(const char *, const char *, void *, size_t);
    if (!real_fn) real_fn = dlsym(RTLD_NEXT, "getxattr");
    ssize_t r = real_fn(path, name, value, size);
    if (r < 0 && errno == EACCES && is_hidden_xattr(name)) errno = ENODATA;
    return r;
}

ssize_t lgetxattr(const char *path, const char *name, void *value, size_t size) {
    static ssize_t (*real_fn)(const char *, const char *, void *, size_t);
    if (!real_fn) real_fn = dlsym(RTLD_NEXT, "lgetxattr");
    ssize_t r = real_fn(path, name, value, size);
    if (r < 0 && errno == EACCES && is_hidden_xattr(name)) errno = ENODATA;
    return r;
}

ssize_t fgetxattr(int fd, const char *name, void *value, size_t size) {
    static ssize_t (*real_fn)(int, const char *, void *, size_t);
    if (!real_fn) real_fn = dlsym(RTLD_NEXT, "fgetxattr");
    ssize_t r = real_fn(fd, name, value, size);
    if (r < 0 && errno == EACCES && is_hidden_xattr(name)) errno = ENODATA;
    return r;
}

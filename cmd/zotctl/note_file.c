#include <moonbit.h>
#include <stdint.h>
#include <stdlib.h>
#include <string.h>
#ifdef _WIN32
#include <windows.h>
#else
#include <fcntl.h>
#include <errno.h>
#include <sys/stat.h>
#include <unistd.h>
#endif

// Open the final component without following links. Check and read the same
// handle. Empty result means I/O error; a success starts with one status byte
// so an empty file can still be reported as invalid input by the caller.
MOONBIT_FFI_EXPORT moonbit_bytes_t zotctl_read_note(moonbit_bytes_t path) {
    size_t len = 0, capacity = 0;
    unsigned char *buf = NULL;
    int ok = 0;
#ifdef _WIN32
    int n = MultiByteToWideChar(CP_UTF8, MB_ERR_INVALID_CHARS,
                                (const char *)path, -1, NULL, 0);
    if (!n) return moonbit_make_bytes(0, 0);
    wchar_t *name = calloc(n, sizeof(wchar_t));
    if (!name) return moonbit_make_bytes(0, 0);
    HANDLE file = INVALID_HANDLE_VALUE;
    if (MultiByteToWideChar(CP_UTF8, MB_ERR_INVALID_CHARS,
                            (const char *)path, -1, name, n)) {
        file = CreateFileW(name, GENERIC_READ, FILE_SHARE_READ, NULL,
                           OPEN_EXISTING, FILE_FLAG_OPEN_REPARSE_POINT, NULL);
    }
    free(name);
    if (file == INVALID_HANDLE_VALUE) return moonbit_make_bytes(0, 0);
    BY_HANDLE_FILE_INFORMATION info;
    if (GetFileType(file) != FILE_TYPE_DISK ||
        !GetFileInformationByHandle(file, &info) ||
        (info.dwFileAttributes & (FILE_ATTRIBUTE_REPARSE_POINT | FILE_ATTRIBUTE_DIRECTORY)))
        goto done;
#else
    int file = open((const char *)path, O_RDONLY | O_NOFOLLOW | O_NONBLOCK | O_CLOEXEC);
    if (file < 0) return moonbit_make_bytes(0, 0);
    struct stat info;
    if (fstat(file, &info) != 0 || !S_ISREG(info.st_mode)) goto done;
#endif
    for (;;) {
        if (len == capacity) {
            if (capacity >= INT32_MAX / 2) break;
            size_t next = capacity ? capacity * 2 : 8192;
            void *grown = realloc(buf, next);
            if (!grown) break;
            buf = grown;
            capacity = next;
        }
#ifdef _WIN32
        DWORD count;
        if (!ReadFile(file, buf + len, (DWORD)(capacity - len), &count, NULL)) break;
#else
        ssize_t count = read(file, buf + len, capacity - len);
        if (count < 0 && errno == EINTR) continue;
        if (count < 0) break;
#endif
        if (!count) {
            ok = 1;
            break;
        }
        len += count;
    }
done:
#ifdef _WIN32
    if (!CloseHandle(file)) ok = 0;
#else
    if (close(file) != 0) ok = 0;
#endif
    moonbit_bytes_t result = moonbit_make_bytes((int32_t)(ok ? len + 1 : 0), 0);
    if (ok && len) memcpy(result + 1, buf, len);
    free(buf);
    return result;
}

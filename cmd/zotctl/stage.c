#include <moonbit.h>
#ifdef _WIN32
#include <windows.h>
#include <stdlib.h>
#else
#include <errno.h>
#include <fcntl.h>
#include <unistd.h>
#endif

// Synchronous final output only. Never replace the destination here: the
// caller must distinguish a name collision (0) from our failed write (-1).
MOONBIT_FFI_EXPORT int32_t zotctl_stage_file(moonbit_bytes_t path,
                                            moonbit_bytes_t data) {
    size_t left = Moonbit_array_length(data);
    int ok = 1;
#ifdef _WIN32
    int n = MultiByteToWideChar(CP_UTF8, MB_ERR_INVALID_CHARS,
                                (const char *)path, -1, NULL, 0);
    if (!n) return 0;
    wchar_t *name = calloc(n, sizeof(wchar_t));
    if (!name) return 0;
    if (!MultiByteToWideChar(CP_UTF8, MB_ERR_INVALID_CHARS,
                             (const char *)path, -1, name, n)) {
        free(name);
        return 0;
    }
    HANDLE file = CreateFileW(name, GENERIC_WRITE, 0, NULL, CREATE_NEW,
                              FILE_ATTRIBUTE_NORMAL, NULL);
    free(name);
    if (file == INVALID_HANDLE_VALUE) return 0;
    while (left) {
        DWORD written;
        if (!WriteFile(file, data, (DWORD)left, &written, NULL) || !written) {
            ok = 0;
            break;
        }
        data += written;
        left -= written;
    }
    if (ok && !FlushFileBuffers(file)) ok = 0;
    if (!CloseHandle(file)) ok = 0;
#else
    int fd = open((const char *)path, O_WRONLY | O_CREAT | O_EXCL, 0600);
    if (fd < 0) return 0;
    while (left) {
        ssize_t written = write(fd, data, left);
        if (written < 0 && errno == EINTR) continue;
        if (written <= 0) {
            ok = 0;
            break;
        }
        data += written;
        left -= written;
    }
    if (ok && fsync(fd) != 0) ok = 0;
    // Do not retry close: the descriptor might have been released.
    if (close(fd) != 0) ok = 0;
#endif
    return ok ? 1 : -1;
}

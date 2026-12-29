#include <moonbit.h>
#include <stdint.h>
#include <stdlib.h>
#include <string.h>

#ifdef _WIN32
#include <windows.h>
#include <wchar.h>
#else
#include <errno.h>
#include <fcntl.h>
#include <sys/stat.h>
#include <unistd.h>
#include <spawn.h>
#include <sys/wait.h>
#if defined(__APPLE__)
#include <sys/mount.h>
#elif defined(__linux__)
#include <sys/vfs.h>
#endif
#endif

/* Status byte followed by the vetted UTF-8 path on success only. */
enum attachment_file_status {
    FILE_OK, FILE_MISSING, FILE_NOT_REGULAR, FILE_DENIED, FILE_UNSAFE, FILE_IO, FILE_NOT_PDF
};

static moonbit_bytes_t file_result(enum attachment_file_status status, const char *path) {
    size_t len = path ? strlen(path) : 0;
    moonbit_bytes_t packet = moonbit_make_bytes((int32_t)len + 1, (uint8_t)status);
    if (len) memcpy(packet + 1, path, len);
    return packet;
}

#ifdef _WIN32
static enum attachment_file_status windows_file_error(DWORD error) {
    switch (error) {
    case ERROR_FILE_NOT_FOUND:
    case ERROR_PATH_NOT_FOUND:
    case ERROR_DIRECTORY: return FILE_MISSING;
    case ERROR_ACCESS_DENIED:
    case ERROR_PRIVILEGE_NOT_HELD: return FILE_DENIED;
    case ERROR_CANT_ACCESS_FILE: return FILE_UNSAFE;
    default: return FILE_IO;
    }
}

static wchar_t *wide_path(const char *path) {
    int size = MultiByteToWideChar(CP_UTF8, MB_ERR_INVALID_CHARS, path, -1, NULL, 0);
    if (!size) return NULL;
    wchar_t *name = malloc((size_t)size * sizeof(wchar_t));
    if (name && !MultiByteToWideChar(CP_UTF8, MB_ERR_INVALID_CHARS, path, -1, name, size)) {
        free(name);
        return NULL;
    }
    return name;
}

/* Compare the normalized DOS name with the name whose components were
 * checked. Refuse paths routed through another pathname (e.g. drive aliases).
 */
static enum attachment_file_status check_windows_path(HANDLE file, const wchar_t *name) {
    DWORD size = GetFinalPathNameByHandleW(file, NULL, 0, FILE_NAME_NORMALIZED | VOLUME_NAME_DOS);
    if (!size) return windows_file_error(GetLastError());
    wchar_t *actual = malloc((size_t)size * sizeof(wchar_t));
    if (!actual) return FILE_IO;
    DWORD n = GetFinalPathNameByHandleW(file, actual, size, FILE_NAME_NORMALIZED | VOLUME_NAME_DOS);
    enum attachment_file_status status;
    if (!n) status = windows_file_error(GetLastError());
    else if (n >= size) status = FILE_IO;
    else if (n <= 4 || wcsncmp(actual, L"\\\\?\\", 4) != 0) status = FILE_UNSAFE;
    else {
        int order = CompareStringOrdinal(actual + 4, -1, name, -1, TRUE);
        status = !order ? FILE_IO : order == CSTR_EQUAL ? FILE_OK : FILE_UNSAFE;
    }
    free(actual);
    return status;
}

/* The input has already been checked for drive-absolute syntax and reserved
 * components. Refuse a reparse point before asking Windows for its children. */
static enum attachment_file_status inspect_windows_path(wchar_t *name) {
    wchar_t root[] = {name[0], L':', L'\\', L'\0'};
    UINT type = GetDriveTypeW(root);
    if (type != DRIVE_FIXED && type != DRIVE_RAMDISK) return FILE_UNSAFE;
    for (wchar_t *p = name + 3; ; p++) {
        if (*p != L'\\' && *p != L'\0') continue;
        wchar_t saved = *p;
        *p = L'\0';
        DWORD attrs = GetFileAttributesW(name);
        DWORD error = GetLastError();
        *p = saved;
        if (attrs == INVALID_FILE_ATTRIBUTES) return windows_file_error(error);
        if (attrs & FILE_ATTRIBUTE_REPARSE_POINT) return FILE_UNSAFE;
        if (!saved) return attrs & FILE_ATTRIBUTE_DIRECTORY ? FILE_NOT_REGULAR : FILE_OK;
        if (!(attrs & FILE_ATTRIBUTE_DIRECTORY)) return FILE_MISSING;
    }
}

MOONBIT_FFI_EXPORT moonbit_bytes_t zotctl_probe_attachment(moonbit_bytes_t path, int32_t pdf) {
    wchar_t *name = wide_path((const char *)path);
    if (!name) return file_result(FILE_IO, NULL);
    enum attachment_file_status status = inspect_windows_path(name);
    if (status == FILE_OK) {
        HANDLE file = CreateFileW(name, GENERIC_READ, FILE_SHARE_READ | FILE_SHARE_WRITE |
                                  FILE_SHARE_DELETE, NULL, OPEN_EXISTING,
                                  FILE_FLAG_OPEN_REPARSE_POINT, NULL);
        if (file == INVALID_HANDLE_VALUE) {
            status = windows_file_error(GetLastError());
        } else {
            BY_HANDLE_FILE_INFORMATION info;
            SetLastError(ERROR_SUCCESS);
            DWORD type = GetFileType(file);
            if (type == FILE_TYPE_UNKNOWN && GetLastError() != ERROR_SUCCESS)
                status = windows_file_error(GetLastError());
            else if (type != FILE_TYPE_DISK) status = FILE_NOT_REGULAR;
            else if (!GetFileInformationByHandle(file, &info)) status = windows_file_error(GetLastError());
            else if (info.dwFileAttributes & FILE_ATTRIBUTE_REPARSE_POINT) status = FILE_UNSAFE;
            else if (info.dwFileAttributes & FILE_ATTRIBUTE_DIRECTORY) status = FILE_NOT_REGULAR;
            if (status == FILE_OK) status = check_windows_path(file, name);
            if (pdf && status == FILE_OK) {
                char signature[5];
                DWORD count;
                if (!ReadFile(file, signature, sizeof(signature), &count, NULL))
                    status = windows_file_error(GetLastError());
                else if (count != sizeof(signature) || memcmp(signature, "%PDF-", sizeof(signature)))
                    status = FILE_NOT_PDF;
            }
            if (!CloseHandle(file) && status == FILE_OK) status = FILE_IO;
        }
    }
    free(name);
    return file_result(status, status == FILE_OK ? (const char *)path : NULL);
}

MOONBIT_FFI_EXPORT int32_t zotctl_launch_attachment(moonbit_bytes_t path) {
    wchar_t *name = wide_path((const char *)path);
    if (!name) return 0;
    HMODULE shell = LoadLibraryExW(L"shell32.dll", NULL, LOAD_LIBRARY_SEARCH_SYSTEM32);
    int accepted = 0;
    if (shell) {
        HINSTANCE (WINAPI *launch)(HWND, LPCWSTR, LPCWSTR, LPCWSTR, LPCWSTR, INT) =
            (void *)GetProcAddress(shell, "ShellExecuteW");
        if (launch) accepted = (INT_PTR)launch(NULL, L"open", name, NULL, NULL, SW_SHOWNORMAL) > 32;
        FreeLibrary(shell);
    }
    free(name);
    return accepted;
}
#else
static enum attachment_file_status posix_file_error(int error) {
    switch (error) {
    case ENOENT:
    case ENOTDIR: return FILE_MISSING;
    case EACCES:
    case EPERM: return FILE_DENIED;
    case ELOOP: return FILE_UNSAFE;
    default: return FILE_IO;
    }
}

/* Check the mount behind the canonical name and behind the opened handle.
 * Linux deliberately does not trust unknown types or generic FUSE mounts.
 */
static enum attachment_file_status local_attachment_filesystem(const char *path, int fd) {
#if defined(__APPLE__) || defined(__linux__)
    struct statfs fs;
    int rc = fd < 0 ? statfs(path, &fs) : fstatfs(fd, &fs);
    if (rc != 0) return posix_file_error(errno);
#if defined(__APPLE__)
    return (fs.f_flags & MNT_LOCAL) != 0 ? FILE_OK : FILE_UNSAFE;
#else
    switch ((uint32_t)fs.f_type) {
    case 0x0000EF53: /* ext2/3/4 */
    case 0x58465342: /* XFS */
    case 0x9123683E: /* Btrfs */
    case 0xF2F52010: /* F2FS */
    case 0x2FC12FC1: /* ZFS */
    case 0x01021994: /* tmpfs */
    case 0x858458F6: /* ramfs */
    case 0x794C7630: /* overlayfs */
        return FILE_OK;
    default: return FILE_UNSAFE;
    }
#endif
#else
    (void)path;
    (void)fd;
    return FILE_UNSAFE;
#endif
}

static enum attachment_file_status probe_posix_file(const char *path, int pdf) {
    struct stat info;
    if (lstat(path, &info) != 0) return posix_file_error(errno);
    if (S_ISLNK(info.st_mode)) return FILE_UNSAFE;
    if (!S_ISREG(info.st_mode)) return FILE_NOT_REGULAR;
    if (pdf && (info.st_mode & 0111)) return FILE_UNSAFE;
    enum attachment_file_status mount = local_attachment_filesystem(path, -1);
    if (mount != FILE_OK) return mount;
    int file = open(path, O_RDONLY | O_NOFOLLOW | O_NONBLOCK | O_CLOEXEC);
    if (file < 0) return posix_file_error(errno);
    enum attachment_file_status status = FILE_OK;
    if (fstat(file, &info) != 0) status = posix_file_error(errno);
    else if (!S_ISREG(info.st_mode)) status = FILE_NOT_REGULAR;
    else if (pdf && (info.st_mode & 0111)) status = FILE_UNSAFE;
    else status = local_attachment_filesystem(path, file);
    if (pdf && status == FILE_OK) {
        char signature[5];
        size_t len = 0;
        while (len < sizeof(signature)) {
            ssize_t n = read(file, signature + len, sizeof(signature) - len);
            if (n < 0 && errno == EINTR) continue;
            if (n < 0) status = posix_file_error(errno);
            if (n <= 0) break;
            len += (size_t)n;
        }
        if (status == FILE_OK && (len != sizeof(signature) || memcmp(signature, "%PDF-", len)))
            status = FILE_NOT_PDF;
    }
    if (close(file) != 0 && status == FILE_OK) status = FILE_IO;
    return status;
}

MOONBIT_FFI_EXPORT moonbit_bytes_t zotctl_probe_attachment(moonbit_bytes_t path, int32_t pdf) {
    const char *input = (const char *)path;
    const char *leaf = strrchr(input, '/');
    if (!leaf) return file_result(FILE_UNSAFE, NULL);
    if (!leaf[1]) return file_result(probe_posix_file(input, pdf), NULL);
    char *parent = leaf == input ? strdup("/") : strndup(input, (size_t)(leaf - input));
    if (!parent) return file_result(FILE_IO, NULL);
    char *directory = realpath(parent, NULL);
    int error = errno;
    free(parent);
    if (!directory) return file_result(posix_file_error(error), NULL);
    size_t len = strlen(directory);
    char *canonical = malloc(len + strlen(leaf) + 1);
    if (!canonical) {
        free(directory);
        return file_result(FILE_IO, NULL);
    }
    strcpy(canonical, directory);
    strcpy(canonical + len, len == 1 ? leaf + 1 : leaf);
    free(directory);
    enum attachment_file_status status = probe_posix_file(canonical, pdf);
    moonbit_bytes_t result = file_result(status, status == FILE_OK ? canonical : NULL);
    free(canonical);
    return result;
}

#if defined(__APPLE__) || defined(__linux__)
static char *find_attachment_launcher(const char *name) {
    const char *path = getenv("PATH");
    if (!path) return NULL;
    for (;;) {
        const char *end = strchr(path, ':');
        size_t len = end ? (size_t)(end - path) : strlen(path);
        if (len && *path == '/') {
            char *program = malloc(len + strlen(name) + 2);
            if (!program) return NULL;
            memcpy(program, path, len);
            program[len] = '/';
            strcpy(program + len + 1, name);
            struct stat info;
            if (stat(program, &info) == 0 && S_ISREG(info.st_mode) && access(program, X_OK) == 0)
                return program;
            free(program);
        }
        if (!end) return NULL;
        path = end + 1;
    }
}
#endif

MOONBIT_FFI_EXPORT int32_t zotctl_launch_attachment(moonbit_bytes_t path) {
#if defined(__APPLE__) || defined(__linux__)
#if defined(__APPLE__)
    const char *launcher = "open";
#else
    const char *launcher = "xdg-open";
#endif
    char *program = find_attachment_launcher(launcher);
    if (!program) return 0;
    posix_spawn_file_actions_t actions;
    if (posix_spawn_file_actions_init(&actions) != 0) {
        free(program);
        return 0;
    }
    pid_t pid;
    char *argv[] = {program, (char *)path, NULL};
    extern char **environ;
    int started = posix_spawn_file_actions_addopen(&actions, 0, "/dev/null", O_RDONLY, 0) == 0 &&
        posix_spawn_file_actions_addopen(&actions, 1, "/dev/null", O_WRONLY, 0) == 0 &&
        posix_spawn_file_actions_addopen(&actions, 2, "/dev/null", O_WRONLY, 0) == 0 &&
        posix_spawn(&pid, program, &actions, NULL, argv, environ) == 0;
    posix_spawn_file_actions_destroy(&actions);
    free(program);
    if (!started) return 0;
    int status;
    pid_t waited;
    do { waited = waitpid(pid, &status, 0); } while (waited < 0 && errno == EINTR);
    return waited == pid && WIFEXITED(status) && WEXITSTATUS(status) == 0;
#else
    (void)path;
    return 0;
#endif
}
#endif

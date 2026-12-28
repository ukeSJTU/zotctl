#include <moonbit.h>
#include <stdint.h>
#include <string.h>

// Inspect or forget a single local credential. Never return a payload or a diagnostic
// from the provider. 1 = exists, 0 = explicitly absent, -1 = unavailable.
#if defined(__APPLE__)
#include <dlfcn.h>

static int credential(const char *service, const char *account, int clear) {
    void *security = dlopen("/System/Library/Frameworks/Security.framework/Security",
                            RTLD_NOW | RTLD_LOCAL);
    if (!security) return -1;
    int32_t (*get_ui)(uint8_t *) = dlsym(security, "SecKeychainGetUserInteractionAllowed");
    int32_t (*set_ui)(uint8_t) = dlsym(security, "SecKeychainSetUserInteractionAllowed");
    int32_t (*find)(const void *, uint32_t, const char *, uint32_t, const char *,
                    uint32_t *, void **, void **) =
        dlsym(security, "SecKeychainFindGenericPassword");
    int32_t (*delete_item)(void *) = dlsym(security, "SecKeychainItemDelete");
    void (*release)(const void *) = dlsym(security, "CFRelease");
    if (clear && (!delete_item || !release)) {
        dlclose(security);
        return -1;
    }
    uint8_t previous;
    int result = -1;
    if (get_ui && set_ui && find && !get_ui(&previous) && !set_ui(0)) {
        // Request only an item reference for deletion, never password data.
        void *item = NULL;
        int32_t status = find(NULL, (uint32_t)strlen(service), service,
                              (uint32_t)strlen(account), account, NULL, NULL, clear ? &item : NULL);
        if (clear && !status) {
            // A second keychain could still contain the same logical item.
            if (!item || delete_item(item)) {
                status = -1;
            } else {
                status = find(NULL, (uint32_t)strlen(service), service,
                              (uint32_t)strlen(account), account, NULL, NULL, NULL);
            }
        }
        if (item) release(item);
        if (!set_ui(previous)) {
            if (status == 0) result = 1;
            if (status == -25300) result = 0; // errSecItemNotFound
        }
    }
    dlclose(security);
    return result;
}

#elif defined(_WIN32)
#include <windows.h>
#include <wincred.h>

static int credential(const char *service, const char *account, int clear) {
    // Both components are ASCII and the encoded account contains no slash.
    WCHAR target[600];
    size_t a = strlen(service), b = strlen(account);
    if (a + b + 2 > 600) return -1;
    for (size_t i = 0; i < a; ++i) target[i] = service[i];
    target[a] = '/';
    for (size_t i = 0; i <= b; ++i) target[a+1+i] = account[i];

    HMODULE dll = LoadLibraryExW(L"advapi32.dll", NULL, LOAD_LIBRARY_SEARCH_SYSTEM32);
    if (!dll) return -1;
    if (clear) {
        BOOL (WINAPI *forget)(LPCWSTR, DWORD, DWORD) =
            (void *)GetProcAddress(dll, "CredDeleteW");
        int result = -1;
        if (forget && (forget(target, CRED_TYPE_GENERIC, 0) ||
                       GetLastError() == ERROR_NOT_FOUND)) result = 0;
        FreeLibrary(dll);
        return result;
    }
    BOOL (WINAPI *read_entry)(LPCWSTR, DWORD, DWORD, PCREDENTIALW *) =
        (void *)GetProcAddress(dll, "CredReadW");
    void (WINAPI *release)(PVOID) = (void *)GetProcAddress(dll, "CredFree");
    int result = -1;
    if (read_entry && release) {
        PCREDENTIALW entry = NULL;
        if (read_entry(target, CRED_TYPE_GENERIC, 0, &entry)) {
            // CredReadW always includes the blob. Never copy it out.
            if (entry->CredentialBlob)
                SecureZeroMemory(entry->CredentialBlob, entry->CredentialBlobSize);
            release(entry);
            result = 1;
        } else if (GetLastError() == ERROR_NOT_FOUND) {
            result = 0;
        }
    }
    FreeLibrary(dll);
    return result;
}

#elif defined(__linux__)
#include <dlfcn.h>

static int credential(const char *service, const char *account, int clear) {
    // libsecret is optional. Keep the module loaded for GLib's registered
    // types. Search metadata only: no UNLOCK or LOAD_SECRETS flags.
    static void *lib;
    if (!lib) lib = dlopen("libsecret-1.so.0", RTLD_NOW | RTLD_LOCAL);
    if (!lib) return -1;
    void *(*schema_new)(const char *, int, ...) = dlsym(lib, "secret_schema_new");
    void (*unref)(void *) = dlsym(lib, "secret_schema_unref");
    void *(*search)(const void *, int, void *, void **, ...) =
        dlsym(lib, "secret_password_search_sync");
    void (*free_list)(void *, void (*)(void *)) = dlsym(lib, "g_list_free_full");
    void (*free_object)(void *) = dlsym(lib, "g_object_unref");
    void (*free_error)(void *) = dlsym(lib, "g_error_free");
    if (!schema_new || !unref || !search || !free_list || !free_object || !free_error)
        return -1;
    void *schema = schema_new("org.zotctl.Local", 0, "service", 0, "account", 0, NULL);
    if (!schema) return -1;
    void *error = NULL;
    if (clear) {
        int (*forget)(const void *, void *, void **, ...) =
            dlsym(lib, "secret_password_clear_sync");
        if (!forget) {
            unref(schema);
            return -1;
        }
        // A false return without an error can mean there was no match.
        // Even successful removal can leave locked entries: check metadata.
        forget(schema, NULL, &error, "service", service, "account", account, NULL);
        if (error) {
            free_error(error);
            unref(schema);
            return -1;
        }
    }
    void *matches = search(schema, 0, NULL, &error,
                           "service", service, "account", account, NULL);
    int result = error ? -1 : matches ? 1 : 0;
    if (matches) free_list(matches, free_object);
    if (error) free_error(error);
    unref(schema);
    return result;
}
#else
static int credential(const char *service, const char *account, int clear) { return -1; }
#endif

MOONBIT_FFI_EXPORT int32_t zotctl_credential_status(moonbit_bytes_t service,
                                                  moonbit_bytes_t account) {
    return credential((const char *)service, (const char *)account, 0);
}

MOONBIT_FFI_EXPORT int32_t zotctl_credential_clear(moonbit_bytes_t service,
                                                 moonbit_bytes_t account) {
    return credential((const char *)service, (const char *)account, 1);
}

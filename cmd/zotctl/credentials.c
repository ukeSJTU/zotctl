#include <moonbit.h>
#include <stdint.h>
#include <string.h>

typedef enum { INSPECT_LOCAL, CLEAR_LOCAL, SAVE_LOCAL, CREATE_LOCAL, LOAD_LOCAL } CredentialOp;

// Empty = absent, one byte = unavailable, otherwise a length-prefixed blob.
static int copy_blob(moonbit_bytes_t *out, const void *bytes, size_t n) {
    if (!bytes || !n || n > INT32_MAX - 4) return -1;
    *out = moonbit_make_bytes((int32_t)n + 4, 0);
    for (int i = 0; i < 4; i++) (*out)[i] = (uint8_t)(n >> (8 * i));
    memcpy(*out + 4, bytes, n);
    return 1;
}

// Only LOAD_LOCAL copies a payload; never export provider diagnostics. 1 = exists, 0 = explicitly absent, -1 = unavailable.
#if defined(__APPLE__)
#include <dlfcn.h>
#include <Security/Security.h>

// The caller has disabled Keychain UI. Only update an unambiguous match.
static int access_keychain(int replace, void *lib, const char *service, const char *account,
                         const char *key, void (*release)(const void *), moonbit_bytes_t *out) {
    OSStatus (*search)(CFTypeRef, SecItemClass, const SecKeychainAttributeList *,
                       SecKeychainSearchRef *) = dlsym(lib, "SecKeychainSearchCreateFromAttributes");
    OSStatus (*next)(SecKeychainSearchRef, SecKeychainItemRef *) =
        dlsym(lib, "SecKeychainSearchCopyNext");
    OSStatus (*add)(SecKeychainRef, UInt32, const char *, UInt32, const char *,
                    UInt32, const void *, SecKeychainItemRef *) =
        dlsym(lib, "SecKeychainAddGenericPassword");
    OSStatus (*modify)(SecKeychainItemRef, const SecKeychainAttributeList *,
                       UInt32, const void *) = dlsym(lib, "SecKeychainItemModifyAttributesAndData");
    if (!search || !next || !add || !modify || !release) return -1;
    SecKeychainAttribute fields[] = {
        {kSecServiceItemAttr, (UInt32)strlen(service), (void *)service},
        {kSecAccountItemAttr, (UInt32)strlen(account), (void *)account}
    };
    SecKeychainAttributeList query = {2, fields};
    SecKeychainSearchRef cursor = NULL;
    SecKeychainItemRef item = NULL, duplicate = NULL;
    int result = -1;
    if (search(NULL, kSecGenericPasswordItemClass, &query, &cursor) == 0) {
        OSStatus status = next(cursor, &item);
        if (status == errSecItemNotFound) {
            if (out) result = 0;
            else if (!add(NULL, fields[0].length, service, fields[1].length, account,
                     (UInt32)strlen(key), key, NULL)) result = 1;
        } else if (!status && item && next(cursor, &duplicate) == errSecItemNotFound) {
            if (out) {
                OSStatus (*copy)(SecKeychainItemRef, const SecKeychainAttributeInfo *,
                                 SecItemClass *, SecKeychainAttributeList **, UInt32 *, void **) =
                    dlsym(lib, "SecKeychainItemCopyAttributesAndData");
                OSStatus (*drop)(SecKeychainAttributeList *, void *) =
                    dlsym(lib, "SecKeychainItemFreeAttributesAndData");
                UInt32 size = 0;
                void *data = NULL;
                if (copy && drop && !copy(item, NULL, NULL, NULL, &size, &data)) {
                    result = copy_blob(out, data, size);
                    if (data) {
                        volatile unsigned char *p = data;
                        for (UInt32 i = 0; i < size; i++) p[i] = 0;
                        if (drop(NULL, data)) result = -1;
                    }
                }
            } else if (replace && !modify(item, NULL, (UInt32)strlen(key), key)) result = 1;
        }
    }
    if (duplicate) release(duplicate);
    if (item) release(item);
    if (cursor) release(cursor);
    return result;
}

static int credential(const char *service, const char *account, CredentialOp action, const char *key, moonbit_bytes_t *out) {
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
    if (action == CLEAR_LOCAL && (!delete_item || !release)) {
        dlclose(security);
        return -1;
    }
    uint8_t previous;
    int result = -1;
    if (get_ui && set_ui && find && !get_ui(&previous) && !set_ui(0)) {
        if (action == SAVE_LOCAL || action == CREATE_LOCAL || action == LOAD_LOCAL) {
            result = access_keychain(action == SAVE_LOCAL, security, service, account, key, release, out);
            if (set_ui(previous)) result = -1;
            dlclose(security);
            return result;
        }
        // Request only an item reference for deletion, never password data.
        void *item = NULL;
        int32_t status = find(NULL, (uint32_t)strlen(service), service,
                              (uint32_t)strlen(account), account, NULL, NULL, action == CLEAR_LOCAL ? &item : NULL);
        if (action == CLEAR_LOCAL && !status) {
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

static int credential(const char *service, const char *account, CredentialOp action, const char *key, moonbit_bytes_t *out) {
    // Both components are ASCII and the encoded account contains no slash.
    WCHAR target[600];
    size_t a = strlen(service), b = strlen(account);
    if (a + b + 2 > 600) return -1;
    for (size_t i = 0; i < a; ++i) target[i] = service[i];
    target[a] = '/';
    for (size_t i = 0; i <= b; ++i) target[a+1+i] = account[i];

    HMODULE dll = LoadLibraryExW(L"advapi32.dll", NULL, LOAD_LIBRARY_SEARCH_SYSTEM32);
    if (!dll) return -1;
    if (action == SAVE_LOCAL || action == CREATE_LOCAL) {
        if (action == CREATE_LOCAL && credential(service, account, INSPECT_LOCAL, NULL, NULL) != 0) {
            FreeLibrary(dll);
            return -1;
        }
        BOOL (WINAPI *save)(PCREDENTIALW, DWORD) =
            (void *)GetProcAddress(dll, "CredWriteW");
        CREDENTIALW entry = {0};
        entry.Type = CRED_TYPE_GENERIC;
        entry.TargetName = target;
        entry.CredentialBlobSize = (DWORD)strlen(key);
        entry.CredentialBlob = (LPBYTE)key;
        entry.Persist = CRED_PERSIST_LOCAL_MACHINE;
        int result = save && save(&entry, 0) ? 1 : -1;
        FreeLibrary(dll);
        return result;
    }
    if (action == CLEAR_LOCAL) {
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
            result = 1;
            if (out) {
                result = entry->Type == CRED_TYPE_GENERIC && entry->TargetName &&
                         !wcscmp(entry->TargetName, target)
                    ? copy_blob(out, entry->CredentialBlob, entry->CredentialBlobSize) : -1;
            }
            if (entry->CredentialBlob)
                SecureZeroMemory(entry->CredentialBlob, entry->CredentialBlobSize);
            release(entry);
        } else if (GetLastError() == ERROR_NOT_FOUND) {
            result = 0;
        }
    }
    FreeLibrary(dll);
    return result;
}

#elif defined(__linux__)
#include <dlfcn.h>

// Use the item API rather than a convenience store that may unlock a
// collection or pick a different item. No prompt or unlock flags.
static int access_secret(int replace, void *lib, void *schema, const char *service,
                       const char *account, const char *key,
                       void (*free_list)(void *, void (*)(void *)),
                       void (*release)(void *), void (*free_error)(void *), moonbit_bytes_t *out) {
    typedef struct Node { void *data; struct Node *next, *prev; } Node;
    void *(*attributes)(void *, ...) = dlsym(lib, "secret_attributes_build");
    void (*free_attrs)(void *) = dlsym(lib, "g_hash_table_unref");
    void *(*connect_service)(int, void *, void **) = dlsym(lib, "secret_service_get_sync");
    Node *(*search)(void *, void *, void *, int, void *, void **) =
        dlsym(lib, "secret_service_search_sync");
    void *(*get_default)(void *, const char *, int, void *, void **) =
        dlsym(lib, "secret_collection_for_alias_sync");
    int (*locked)(void *) = dlsym(lib, "secret_collection_get_locked");
    int (*item_locked)(void *) = dlsym(lib, "secret_item_get_locked");
    void *(*value_new)(const char *, intptr_t, const char *) = dlsym(lib, "secret_value_new");
    void (*value_unref)(void *) = dlsym(lib, "secret_value_unref");
    int (*set)(void *, void *, void *, void **) = dlsym(lib, "secret_item_set_secret_sync");
    void *(*create)(void *, void *, void *, const char *, void *, int, void *, void **) =
        dlsym(lib, "secret_item_create_sync");
    const char *(*object_path)(void *) = dlsym(lib, "g_dbus_proxy_get_object_path");
    if (!attributes || !free_attrs || !connect_service || !search || !get_default ||
        !locked || !item_locked || !value_new || !value_unref || !set || !create ||
        !object_path) return -1;

    int result = -1;
    void *err = NULL, *collection = NULL, *item = NULL, *value = NULL;
    Node *matches = NULL;
    void *attrs = attributes(schema, "service", service, "account", account, NULL);
    if (!attrs) return -1;
    void *bus = connect_service(0, NULL, &err);
    if (!bus || err) goto done;
    // SECRET_SEARCH_ALL, without SECRET_SEARCH_UNLOCK or LOAD_SECRETS.
    matches = search(bus, schema, attrs, 1 << 1, NULL, &err);
    if (err || (matches && matches->next)) goto done;
    if (out) {
        if (!matches) { result = 0; goto done; }
        int (*load)(void *, void *, void **) = dlsym(lib, "secret_item_load_secret_sync");
        void *(*get)(void *) = dlsym(lib, "secret_item_get_secret");
        const char *(*bytes)(void *, size_t *) = dlsym(lib, "secret_value_get");
        if (!load || !get || !bytes || item_locked(matches->data) ||
            !load(matches->data, NULL, &err) || err) goto done;
        value = get(matches->data);
        if (value) {
            size_t len = 0;
            const char *data = bytes(value, &len);
            result = copy_blob(out, data, len);
        }
        goto done;
    }
    value = value_new(key, -1, "text/plain");
    if (!value) goto done;
    if (matches) {
        if (replace && !item_locked(matches->data) && set(matches->data, value, NULL, &err) && !err)
            result = 1;
    } else {
        collection = get_default(bus, "default", 0, NULL, &err);
        if (!collection || err || locked(collection)) goto done;
        item = create(collection, schema, attrs, "Zotctl local permission", value,
                      0, NULL, &err);
        if (item && !err) result = 1;
    }
    // Another client may have created a matching record since the first
    // lookup. Verify uniqueness and object identity without loading secrets.
    if (result == 1) {
        result = -1;
        const char *written = object_path(item ? item : matches->data);
        Node *check = search(bus, schema, attrs, 1 << 1, NULL, &err);
        if (!err && check && !check->next && !item_locked(check->data)) {
            const char *found = object_path(check->data);
            if (written && found && !strcmp(written, found)) result = 1;
        }
        if (check) free_list(check, release);
    }
done:
    if (item) release(item);
    if (collection) release(collection);
    if (value) value_unref(value);
    if (matches) free_list(matches, release);
    if (bus) release(bus);
    if (err) free_error(err);
    free_attrs(attrs);
    return result;
}

static int credential(const char *service, const char *account, CredentialOp action, const char *key, moonbit_bytes_t *out) {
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
    if (action == SAVE_LOCAL || action == CREATE_LOCAL || action == LOAD_LOCAL) {
        int result = access_secret(action == SAVE_LOCAL, lib, schema, service, account, key,
                                 free_list, free_object, free_error, out);
        unref(schema);
        return result;
    }
    void *error = NULL;
    if (action == CLEAR_LOCAL) {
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
static int credential(const char *service, const char *account, CredentialOp action, const char *key, moonbit_bytes_t *out) { return -1; }
#endif

#ifndef _WIN32
#include <unistd.h>
#endif

MOONBIT_FFI_EXPORT int32_t zotctl_terminal_pair(void) {
#ifdef _WIN32
    DWORD mode;
    return GetConsoleMode(GetStdHandle(STD_INPUT_HANDLE), &mode) &&
           GetConsoleMode(GetStdHandle(STD_ERROR_HANDLE), &mode);
#else
    return isatty(STDIN_FILENO) == 1 && isatty(STDERR_FILENO) == 1;
#endif
}

MOONBIT_FFI_EXPORT moonbit_bytes_t zotctl_credential_load(moonbit_bytes_t service,
                                                          moonbit_bytes_t account) {
    moonbit_bytes_t out = NULL;
    int result = credential((const char *)service, (const char *)account, LOAD_LOCAL, NULL, &out);
    if (result == 1 && out) return out;
    if (out) moonbit_decref(out);
    return moonbit_make_bytes(result == 0 ? 0 : 1, 0);
}

MOONBIT_FFI_EXPORT int32_t zotctl_credential_status(moonbit_bytes_t service,
                                                  moonbit_bytes_t account) {
    return credential((const char *)service, (const char *)account, INSPECT_LOCAL, NULL, NULL);
}

MOONBIT_FFI_EXPORT int32_t zotctl_credential_clear(moonbit_bytes_t service,
                                                 moonbit_bytes_t account) {
    return credential((const char *)service, (const char *)account, CLEAR_LOCAL, NULL, NULL);
}

MOONBIT_FFI_EXPORT int32_t zotctl_credential_save(moonbit_bytes_t service,
                                                moonbit_bytes_t account,
                                                moonbit_bytes_t key, int32_t replace) {
    return credential((const char *)service, (const char *)account, replace ? SAVE_LOCAL : CREATE_LOCAL, (const char *)key, NULL);
}

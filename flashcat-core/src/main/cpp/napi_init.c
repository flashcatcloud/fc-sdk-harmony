/* ArkTS binding of segment_store (libflashcat_storage.so). */
#ifdef FC_NODE_ADDON
#include <node_api.h> /* the same Node-API, built for the headless unit tests */
#else
#include "napi/native_api.h"
#endif
#include <stdbool.h>
#include <stdlib.h>

#include "segment_store.h"

#define FC_DIR_MAX 512

static napi_value number(napi_env env, double value) {
    napi_value v = NULL;
    napi_create_double(env, value, &v);
    return v;
}

static napi_value boolean(napi_env env, int value) {
    napi_value v = NULL;
    napi_get_boolean(env, value != 0, &v);
    return v;
}

static napi_value undefined(napi_env env) {
    napi_value v = NULL;
    napi_get_undefined(env, &v);
    return v;
}

static int args(napi_env env, napi_callback_info info, size_t want, napi_value *argv) {
    size_t argc = want;
    for (size_t i = 0; i < want; i++) {
        argv[i] = NULL;
    }
    return napi_get_cb_info(env, info, &argc, argv, NULL, NULL) == napi_ok && argc >= want;
}

static fc_store *store_of(napi_env env, napi_value handle) {
    void *data = NULL;
    if (handle == NULL || napi_get_value_external(env, handle, &data) != napi_ok) {
        return NULL;
    }
    return (fc_store *)data;
}

static int read_dir(napi_env env, napi_value value, char *dir) {
    size_t len = 0;
    return napi_get_value_string_utf8(env, value, dir, FC_DIR_MAX, &len) == napi_ok && len > 0 && len < FC_DIR_MAX - 1;
}

/*
 * A store lives as long as its handle: when the handle is collected, the
 * current segment is sealed and the background thread ends.
 */
static void finalize_store(napi_env env, void *data, void *hint) {
    (void)env;
    (void)hint;
    fc_close((fc_store *)data);
}

/* open(dir, capacity, maxAgeMs): a handle, or null. */
static napi_value js_open(napi_env env, napi_callback_info info) {
    napi_value argv[3];
    char dir[FC_DIR_MAX];
    double capacity = 0;
    double max_age_ms = 0;
    napi_value result = NULL;
    napi_get_null(env, &result);
    if (!args(env, info, 3, argv) || !read_dir(env, argv[0], dir) ||
        napi_get_value_double(env, argv[1], &capacity) != napi_ok ||
        napi_get_value_double(env, argv[2], &max_age_ms) != napi_ok || capacity < 2 || capacity > 0x7fffffff ||
        max_age_ms < 0) {
        return result;
    }
    fc_store *store = fc_open(dir, (uint32_t)capacity, (uint64_t)max_age_ms);
    if (store != NULL && napi_create_external(env, store, finalize_store, NULL, &result) != napi_ok) {
        fc_close(store);
        napi_get_null(env, &result);
    }
    return result;
}

/* append(handle, line): copies the line's UTF-8 bytes and a '\n' into the store. An fc_result. */
static napi_value js_append(napi_env env, napi_callback_info info) {
    napi_value argv[2];
    if (!args(env, info, 2, argv)) {
        return number(env, FC_INVALID);
    }
    fc_store *store = store_of(env, argv[0]);
    size_t len = 0;
    if (store == NULL || napi_get_value_string_utf8(env, argv[1], NULL, 0, &len) != napi_ok) {
        return number(env, FC_INVALID);
    }
    fc_result result = FC_OK;
    char *dst = fc_reserve(store, len, &result);
    if (dst == NULL) {
        return number(env, result);
    }
    size_t copied = 0;
    /* Encodes straight into the mapping: len bytes and a terminating NUL, which fc_commit overwrites. */
    napi_get_value_string_utf8(env, argv[1], dst, len + 1, &copied);
    fc_commit(store, copied);
    return number(env, FC_OK);
}

/* seal(handle, expiredOnly): false when a batch file could not be written. */
static napi_value js_seal(napi_env env, napi_callback_info info) {
    napi_value argv[2];
    bool expired_only = false;
    if (!args(env, info, 2, argv) || napi_get_value_bool(env, argv[1], &expired_only) != napi_ok) {
        return boolean(env, 0);
    }
    fc_store *store = store_of(env, argv[0]);
    return boolean(env, store != NULL && fc_seal(store, expired_only ? 1 : 0) == 0);
}

static napi_value js_wipe(napi_env env, napi_callback_info info) {
    napi_value argv[1];
    if (args(env, info, 1, argv)) {
        fc_store *store = store_of(env, argv[0]);
        if (store != NULL) {
            fc_wipe(store);
        }
    }
    return undefined(env);
}

static napi_value js_dropped(napi_env env, napi_callback_info info) {
    napi_value argv[1];
    fc_store *store = args(env, info, 1, argv) ? store_of(env, argv[0]) : NULL;
    return number(env, store != NULL ? (double)fc_dropped(store) : 0);
}

/* recover(dir): the number of batch files written from segments no process owns. */
static napi_value js_recover(napi_env env, napi_callback_info info) {
    napi_value argv[1];
    char dir[FC_DIR_MAX];
    if (!args(env, info, 1, argv) || !read_dir(env, argv[0], dir)) {
        return number(env, 0);
    }
    return number(env, fc_recover(dir));
}

static napi_value init(napi_env env, napi_value exports) {
    napi_property_descriptor props[] = {
        {"open", NULL, js_open, NULL, NULL, NULL, napi_default, NULL},
        {"append", NULL, js_append, NULL, NULL, NULL, napi_default, NULL},
        {"seal", NULL, js_seal, NULL, NULL, NULL, napi_default, NULL},
        {"wipe", NULL, js_wipe, NULL, NULL, NULL, napi_default, NULL},
        {"dropped", NULL, js_dropped, NULL, NULL, NULL, napi_default, NULL},
        {"recover", NULL, js_recover, NULL, NULL, NULL, napi_default, NULL},
    };
    napi_define_properties(env, exports, sizeof(props) / sizeof(props[0]), props);
    return exports;
}

#ifdef FC_NODE_ADDON
NAPI_MODULE_INIT() { return init(env, exports); }
#else
static napi_module storage_module = {
    .nm_version = 1,
    .nm_flags = 0,
    .nm_filename = NULL,
    .nm_register_func = init,
    .nm_modname = "flashcat_storage",
    .nm_priv = NULL,
    .reserved = {0},
};

__attribute__((constructor)) static void register_storage_module(void) { napi_module_register(&storage_module); }
#endif

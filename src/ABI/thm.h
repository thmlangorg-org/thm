/*
 * src/ABI/thm.h - C ABI for Thm native modules (ABI version 2).
 *
 * A native module is a shared library (.so on Linux, .dll on Windows,
 * .dylib on macOS) that implements one entry point:
 *
 *     int thm_module_init(thm_module *module);
 *
 * (defined by the THM_MODULE_INIT() / THM_MODULE_INIT_V() macros below).
 * On import Thm loads the library, checks its ABI version, and calls
 * `thm_module_init` once with a `thm_module` whose `api` field is a table of
 * function pointers supplied by the host. The module calls those functions
 * (directly through the table, or through the inline helpers below) to export
 * Thm functions, classes, type aliases and values. Nothing has to be linked
 * against Thm: the module only needs its normal shared-library build flags.
 *
 * The host also accepts the older bootstrap entry point
 * `const char *thm_init(void)` returning Thm source; see
 * create.native.extension.md. New modules should use `thm_module_init`.
 *
 * ---------------------------------------------------------------------------
 * ABI versioning
 * ---------------------------------------------------------------------------
 *
 * THM_ABI_VERSION (major) and THM_ABI_MINOR (minor) identify this header.
 * THM_MODULE_INIT() exports the two symbols
 *
 *     const int thm_abi_version   (the major version, 2)
 *     const int thm_abi_minor     (the minor version, 0)
 *
 * The host reads them *before* calling `thm_module_init` and before the
 * module touches `module->api`:
 *
 *   - major must equal the host's THM_ABI_VERSION;
 *   - minor must be <= the host's THM_ABI_MINOR;
 *   - otherwise the module is rejected with an error naming the expected
 *     and reported versions, and `thm_module_init` is never called.
 *
 * Legacy policy: a module that exports neither symbol predates versioning
 * (ABI 1). It is accepted only when the runtime supports the legacy ABI
 * (THM_LEGACY_ABI_SUPPORTED, currently true) and is treated as major 1,
 * minor 0. A module that exports `thm_abi_minor` without `thm_abi_version`
 * is malformed and rejected.
 *
 * Compatibility policy:
 *   - ABI-compatible change: appending fields to the end of `thm_api`,
 *     adding THM_STATUS_* codes, adding helper macros. The major version is
 *     unchanged; the minor version is incremented. The host's table is a
 *     superset of the module's, so a module built against an older minor
 *     keeps working. The host's minor is in `module->api->abi_minor`.
 *   - ABI-breaking change: reordering, resizing or reinterpreting any
 *     existing field of `thm_api` or changing the meaning of an existing
 *     function. The major version is incremented and old modules are
 *     rejected.
 *
 * `module->api->abi_version` equals THM_ABI_VERSION (major) and
 * `module->api->abi_minor` the host's minor version; `module->api->size` is
 * `sizeof(thm_api)` as compiled by the host, so a module can check
 * THM_ABI_HAS(api, field) before using a field added in a later minor.
 *
 * ---------------------------------------------------------------------------
 * Handles, errors and threading
 * ---------------------------------------------------------------------------
 *
 * Handles (`thm_value *`, `thm_class *`, `thm_args *`, `thm_module *`) are
 * opaque pointers validated by the host against a registry before use. A
 * null handle is accepted only where documented; an unknown, foreign or
 * released handle is rejected with an error (NULL return, or
 * THM_STATUS_INVALID_ARGUMENT) and never dereferenced.
 *
 * Value handles are reference counted. Every handle returned by the API owns
 * one reference for the calling module (or the host when no module is active,
 * e.g. in thm_module_init). Native code may take extra references with
 * thm_value_retain and drop them with thm_value_release. A handle whose count
 * reaches zero is released and rejected if used afterwards; releasing a null
 * or already-released handle is an error, never a crash.
 *
 * Ownership summary (see also each function below):
 *   - Constructors and accessors (thm_int, thm_string, thm_list, thm_as_list,
 *     thm_list_get, thm_dict_get_item, thm_args_at, thm_args_receiver,
 *     thm_args_keyword_value, thm_class_as_value, thm_exception,
 *     thm_value_data, ...) return an OWNED handle: the caller must release it
 *     with thm_value_release (or return it from the callback).
 *   - A callback that returns a handle TRANSFERS it to the host; the host
 *     consumes the returned handle's reference once the value has been read,
 *     so a callback must not release the returned handle afterwards.
 *   - Storing a value (thm_export, thm_class_attr, thm_list_append, thm_dict_set,
 *     thm_tuple, thm_list_set) COPIES the Thm value into the target; the
 *     handle stays owned by the caller and must still be released.
 *   - thm_value_retain returns a new reference in the same handle (not a new
 *     handle); thm_value_release drops one.
 *   - When a module is fully unloaded, the host drops the references of all
 *     handles that module never released, so extensions that follow the
 *     contract do not leak. A handle explicitly released is removed from that
 *     bookkeeping.
 *   - When the library is unloaded, all callbacks and class methods it
 *     registered become uncallable: invoking them raises a RuntimeError
 *     before any code inside the unloaded library is entered.
 *
 * Error reporting:
 *   - `thm_error(m, "ValueError", "message")` records an error in the
 *     current call context. Every callback invocation has its own context;
 *     nested callbacks do not overwrite each other's errors, and an error
 *     never leaks into a later, unrelated call. During `thm_module_init`
 *     the error belongs to the module initialization (return non-zero from
 *     init after setting it).
 *   - A callback that fails returns NULL (or the documented failure value).
 *     The interpreter raises the recorded exception in the Thm code that
 *     called the callback.
 *   - `thm_clear_error(m)` discards the current context's error.
 *   - `thm_get_error(m, &name, &message)` reads it back (ABI 2). The strings
 *     are owned by the host for the process lifetime (never freed, never
 *     reused); do not free them. A NULL out pointer is left untouched.
 *   - Exceptions never cross the C boundary in either direction: a Nim
 *     exception raised inside a callback is converted to an ABI error by
 *     the host before it reaches C, and an exception raised inside a
 *     void-returning API function is recorded in the module's error context
 *     (readable with thm_get_error) instead of being discarded. Native code
 *     must not throw C++ exceptions through a callback or an API function.
 *   - Void-returning API functions have no return value: they report failure
 *     through the module's current error context (or the module's pending
 *     error during thm_module_init, returned by thm_get_error).
 *   - `thm_module_unload(m)` runs the finalizer and then fully unloads the
 *     module: exports, value handles created by the module and the shared
 *     library itself are released. After a successful unload the module
 *     handle is stale; every API call with it returns the documented failure
 *     value (NULL / THM_STATUS_INVALID_ARGUMENT) without touching memory.
 *
 * Threading: the Thm runtime and this ABI are single-threaded. All ABI
 * calls, callbacks and module loads must happen on the thread that
 * imported the module. Calls from any other thread are rejected: functions
 * returning a handle return NULL, functions returning int return
 * THM_STATUS_ERROR and record a RuntimeError (when a valid handle is
 * available), and the shared state is not touched.
 *
 * This header works from C (C99 or later) and from C++.
 */
#ifndef THM_H
#define THM_H

#include <stddef.h>
#include <stdint.h>

#ifdef __cplusplus
extern "C" {
#endif

/* Current ABI version supported by this header. */
#define THM_ABI_VERSION 2
#define THM_ABI_MINOR 1

/* Whether the runtime still accepts modules that predate ABI versioning. */
#define THM_LEGACY_ABI_SUPPORTED 1

/* Status codes: success is 0, every failure is a positive THM_STATUS_*. */
typedef enum thm_status {
    THM_STATUS_OK = 0,
    THM_STATUS_ERROR = 1,            /* generic failure; see thm_get_error */
    THM_STATUS_INVALID_ARGUMENT = 2, /* null/unknown/released handle, bad index */
    THM_STATUS_TYPE_ERROR = 3,       /* value has the wrong kind */
    THM_STATUS_OVERFLOW = 4,         /* integer does not fit the Thm int width */
    THM_STATUS_INDEX_ERROR = 5,      /* list/tuple index out of range */
    THM_STATUS_KEY_ERROR = 6,        /* dict key not found */
    THM_STATUS_FORBIDDEN = 7         /* call not allowed from this context */
} thm_status;

/*
 * Feature bits reported in `api->features`.
 *
 * Every bit means "the host implements this capability and the matching
 * functions are non-NULL in the table". Bit values are stable once released;
 * the same table is mirrored in src/modules/native_abi.nim and a test
 * compares the two.
 */
#define THM_FEATURE_ERROR_CONTEXT 1u  /* clear_error/get_error */
#define THM_FEATURE_HANDLE_REFS 2u    /* value_retain/value_release */
#define THM_FEATURE_CONTAINERS 4u     /* value_as_list/dict, list_get/set, dict_get/get_item */
#define THM_FEATURE_COMPARE 8u        /* value_compare */
#define THM_FEATURE_EXCEPTIONS 16u    /* make_exception */
#define THM_FEATURE_BINARY_DATA 32u   /* value_data/value_bytes */
#define THM_FEATURE_FINALIZER 64u     /* set_finalizer/module_unload */
#define THM_FEATURE_ALL (THM_FEATURE_ERROR_CONTEXT | THM_FEATURE_HANDLE_REFS | \
    THM_FEATURE_CONTAINERS | THM_FEATURE_COMPARE | THM_FEATURE_EXCEPTIONS | \
    THM_FEATURE_BINARY_DATA | THM_FEATURE_FINALIZER)

/* Value kinds returned by thm_kind(). */
typedef enum thm_kind {
    THM_KIND_NONE = 0,
    THM_KIND_BOOL = 1,
    THM_KIND_INT = 2,
    THM_KIND_FLOAT = 3,
    THM_KIND_STRING = 4,
    THM_KIND_LIST = 5,
    THM_KIND_DICT = 6,
    THM_KIND_TUPLE = 7,
    THM_KIND_SET = 8,
    THM_KIND_CLASS = 9,
    THM_KIND_INSTANCE = 10,
    THM_KIND_FUNCTION = 11,
    THM_KIND_MODULE = 12,
    THM_KIND_OTHER = 13,
    THM_KIND_BYTES = 14
} thm_kind;

typedef struct thm_value thm_value;   /* opaque Thm value handle */
typedef struct thm_class thm_class;   /* class handle (see below) */
typedef struct thm_args thm_args;     /* callback arguments */
typedef struct thm_module thm_module; /* module handle (see below) */

/* Called when the module is unloaded (registered with thm_set_finalizer). */
typedef void (*thm_module_finalizer)(thm_module *module);

/*
 * Native callback signature. `args` holds the call's positional and keyword
 * arguments. A method callback also receives its receiver through
 * `thm_args_receiver(m, args)` (the instance, or the class for a classmethod).
 * Return a `thm_value *` created with thm_none/thm_int/thm_string/..., or an
 * already-owned handle, or NULL after calling `thm_error`. The returned
 * handle is transferred to the host (the callback must not release it).
 * The host consumes that reference once it has read the value; the Thm value
 * itself stays alive as long as Thm code can reach it. Returning NULL after
 * a recursive API call recorded an error reports that error.
 *
 * Positional argument counts are checked by the host before the callback
 * runs (`min_args`/`max_args`, -1 = unbounded). Keyword arguments are never
 * counted; a callback that does not accept keywords must reject them:
 *
 *     if (thm_args_keyword_count(m, args) > 0) {
 *         thm_error(m, "TypeError", "answer() takes no keyword arguments");
 *         return NULL;
 *     }
 */
typedef thm_value *(*thm_cfunc)(thm_module *module, thm_args *args);

/*
 * C++ exception boundary. When thm.h is included from C++ (.cpp), the inline
 * registration helpers wrap every callback in a small static trampoline that
 * catches C++ exceptions and converts them into a recorded RuntimeError (the
 * callback returns NULL), so a C++ exception never unwinds through the host's
 * C frames. C modules get the callback unchanged (C has no exceptions).
 * The pool holds THM_CXX_CALLBACK_SLOTS callbacks. Callback registration
 * beyond the pool is rejected with NULL so a C++ exception can never pass
 * through an unwrapped raw callback. The host is single-threaded.
 */
#define THM_CXX_CALLBACK_SLOTS 32
#if defined(__cplusplus)
static inline thm_cfunc thm_cxx_wrap_callback(thm_cfunc fn);
#else
#define thm_cxx_wrap_callback(fn) (fn)
#endif

/* The API table passed to every module in `module->api`. */
typedef struct thm_api {
    /*
     * ---- ABI 1 prefix (major 1): do not reorder or resize ---------------
     */
    int abi_version;   /* major version of the host (THM_ABI_VERSION) */

    /* module */
    const char *(*module_name)(thm_module *module);
    void (*set_error)(thm_module *module, const char *exception_name,
                      const char *message);

    /* exports */
    void (*export_value)(thm_module *module, const char *name, thm_value *value);
    void (*export_function)(thm_module *module, const char *name, thm_cfunc fn,
                            int min_args, int max_args);
    void (*export_source)(thm_module *module, const char *source);
    void (*export_type)(thm_module *module, const char *name,
                        const char *type_expression);

    /* classes */
    thm_class *(*class_new)(thm_module *module, const char *name,
                            const char *base_name);
    void (*class_method)(thm_class *cls, const char *name, thm_cfunc fn,
                         int min_args, int max_args);
    void (*class_static_method)(thm_class *cls, const char *name, thm_cfunc fn,
                                int min_args, int max_args);
    void (*class_class_method)(thm_class *cls, const char *name, thm_cfunc fn,
                               int min_args, int max_args);
    void (*class_property)(thm_class *cls, const char *name, thm_cfunc getter,
                           thm_cfunc setter);
    void (*class_attribute)(thm_class *cls, const char *name, thm_value *value);
    thm_value *(*class_value)(thm_class *cls);
    void (*export_class)(thm_module *module, const char *name, thm_class *cls);

    /* values */
    thm_value *(*value_none)(void);
    thm_value *(*value_bool)(int value);
    thm_value *(*value_int)(long long value);
    thm_value *(*value_float)(double value);
    thm_value *(*value_string)(const char *value);
    thm_value *(*value_list_new)(void);
    int (*list_append)(thm_value *list, thm_value *item);
    thm_value *(*value_dict_new)(void);
    int (*dict_set)(thm_value *dict, thm_value *key, thm_value *value);
    thm_value *(*value_tuple_new)(int count, const thm_value **items);

    /* value inspection */
    int (*value_kind)(const thm_value *value);
    long long (*value_as_int)(const thm_value *value, int *ok);
    double (*value_as_float)(const thm_value *value, int *ok);
    int (*value_as_bool)(const thm_value *value, int *ok);
    const char *(*value_as_string)(const thm_value *value, int *ok);

    /* callback arguments */
    int (*args_count)(thm_args *args);
    thm_value *(*args_at)(thm_args *args, int index);
    thm_value *(*args_receiver)(thm_args *args);
    int (*args_keyword_count)(thm_args *args);
    /* Borrowed keyword name, valid only during the callback. */
    const char *(*args_keyword_name)(thm_args *args, int index);
    thm_value *(*args_keyword_value)(thm_args *args, int index);

    /*
     * ---- ABI 2 additions: appended only, guarded by THM_ABI_HAS ----------
     */
    int abi_minor;        /* minor version of the host (THM_ABI_MINOR) */
    size_t size;          /* sizeof(thm_api) as compiled by the host */
    unsigned int features;/* THM_FEATURE_* bits implemented by the host */

    /* error context */
    void (*clear_error)(thm_module *module);
    int (*get_error)(thm_module *module, const char **exception_name,
                     const char **message);

    /* containers */
    thm_value *(*value_as_list)(const thm_value *value);
    thm_value *(*value_as_dict)(const thm_value *value);
    thm_value *(*list_get)(thm_value *list, int index);
    int (*list_set)(thm_value *list, int index, thm_value *item);
    thm_value *(*dict_get)(thm_value *dict, thm_value *key);
    thm_value *(*dict_get_item)(thm_value *dict, thm_value *key);

    /* inspection */
    const char *(*value_repr)(const thm_value *value);
    const char *(*value_type_name)(const thm_value *value);
    int (*value_compare)(const thm_value *left, const thm_value *right);

    /* handle lifecycle */
    int (*value_retain)(thm_value *value);
    int (*value_release)(thm_value *value);

    /* exceptions */
    thm_value *(*make_exception)(thm_module *module, const char *exception_name,
                                 const char *message);

    /* binary data (stored in a Thm bytes value) */
    thm_value *(*value_data)(const void *data, size_t length);
    const void *(*value_bytes)(const thm_value *value, size_t *length);

    /*
     * module lifecycle. set_finalizer registers a finalizer (repeated calls
     * replace it). module_unload runs the finalizer (at most once) and then
     * fully unloads the module; it returns THM_STATUS_OK, THM_STATUS_ERROR
     * when the module is already finalizing/unloaded or is invoked
     * recursively, or THM_STATUS_INVALID_ARGUMENT for an unknown handle.
     */
    void (*set_finalizer)(thm_module *module, thm_module_finalizer finalizer);
    int (*module_unload)(thm_module *module);
} thm_api;

/* True when the host table contains `field` (for fields added after ABI 1). */
#define THM_ABI_HAS(api, field) \
    ((api) != NULL && (api)->size >= offsetof(thm_api, field) + sizeof((api)->field))

/* True when the host implements feature bit `bit`. */
#define THM_HAS_FEATURE(api, bit) \
    ((api) != NULL && (THM_ABI_HAS(api, features) && (((api)->features & (bit)) != 0)))

/*
 * Every module receives `module` with `api` filled in by the host. Modules
 * must treat `host` as opaque.
 */
struct thm_module {
    const thm_api *api;
    void *host;
};

/*
 * A class handle. `api` points at the host table and `host` is opaque; the
 * struct is exposed only so the inline helpers can reach the table without
 * needing a `thm_module *`. Modules must not modify it.
 */
struct thm_class {
    const thm_api *api;
    void *host;
};

/* ---- module ------------------------------------------------------------- */

static inline const char *thm_module_name(thm_module *m) {
    if (m == NULL || m->api == NULL) {
        return NULL;
    }
    return m->api->module_name(m);
}

/*
 * Report an error. During `thm_module_init`, set an error and return non-zero
 * from init. Inside a callback, set an error and return NULL; the interpreter
 * raises the named Thm exception (`exception_name`, e.g. "ValueError").
 * The error belongs to the current call context only.
 */
static inline void thm_error(thm_module *m, const char *exception_name,
                             const char *message) {
    if (m == NULL || m->api == NULL) {
        return;
    }
    m->api->set_error(m, exception_name, message);
}

#if defined(__cplusplus)
static thm_cfunc thm_cxx_callback_slots[THM_CXX_CALLBACK_SLOTS];
static unsigned int thm_cxx_callback_used = 0;
#define THM_CXX_TRAMPOLINE_ENTRY(N) \
    static thm_value *thm_cxx_trampoline_##N(thm_module *m, thm_args *args) { \
        try { \
            return thm_cxx_callback_slots[N](m, args); \
        } catch (...) { \
            thm_error(m, "RuntimeError", "uncaught C++ exception in native callback"); \
            return NULL; \
        } \
    } \
    static const thm_cfunc thm_cxx_trampoline_entry_##N = thm_cxx_trampoline_##N;
THM_CXX_TRAMPOLINE_ENTRY(0) THM_CXX_TRAMPOLINE_ENTRY(1) THM_CXX_TRAMPOLINE_ENTRY(2)
THM_CXX_TRAMPOLINE_ENTRY(3) THM_CXX_TRAMPOLINE_ENTRY(4) THM_CXX_TRAMPOLINE_ENTRY(5)
THM_CXX_TRAMPOLINE_ENTRY(6) THM_CXX_TRAMPOLINE_ENTRY(7) THM_CXX_TRAMPOLINE_ENTRY(8)
THM_CXX_TRAMPOLINE_ENTRY(9) THM_CXX_TRAMPOLINE_ENTRY(10) THM_CXX_TRAMPOLINE_ENTRY(11)
THM_CXX_TRAMPOLINE_ENTRY(12) THM_CXX_TRAMPOLINE_ENTRY(13) THM_CXX_TRAMPOLINE_ENTRY(14)
THM_CXX_TRAMPOLINE_ENTRY(15) THM_CXX_TRAMPOLINE_ENTRY(16) THM_CXX_TRAMPOLINE_ENTRY(17)
THM_CXX_TRAMPOLINE_ENTRY(18) THM_CXX_TRAMPOLINE_ENTRY(19) THM_CXX_TRAMPOLINE_ENTRY(20)
THM_CXX_TRAMPOLINE_ENTRY(21) THM_CXX_TRAMPOLINE_ENTRY(22) THM_CXX_TRAMPOLINE_ENTRY(23)
THM_CXX_TRAMPOLINE_ENTRY(24) THM_CXX_TRAMPOLINE_ENTRY(25) THM_CXX_TRAMPOLINE_ENTRY(26)
THM_CXX_TRAMPOLINE_ENTRY(27) THM_CXX_TRAMPOLINE_ENTRY(28) THM_CXX_TRAMPOLINE_ENTRY(29)
THM_CXX_TRAMPOLINE_ENTRY(30) THM_CXX_TRAMPOLINE_ENTRY(31)
static const thm_cfunc thm_cxx_trampolines[THM_CXX_CALLBACK_SLOTS] = {
    thm_cxx_trampoline_entry_0, thm_cxx_trampoline_entry_1, thm_cxx_trampoline_entry_2,
    thm_cxx_trampoline_entry_3, thm_cxx_trampoline_entry_4, thm_cxx_trampoline_entry_5,
    thm_cxx_trampoline_entry_6, thm_cxx_trampoline_entry_7, thm_cxx_trampoline_entry_8,
    thm_cxx_trampoline_entry_9, thm_cxx_trampoline_entry_10, thm_cxx_trampoline_entry_11,
    thm_cxx_trampoline_entry_12, thm_cxx_trampoline_entry_13, thm_cxx_trampoline_entry_14,
    thm_cxx_trampoline_entry_15, thm_cxx_trampoline_entry_16, thm_cxx_trampoline_entry_17,
    thm_cxx_trampoline_entry_18, thm_cxx_trampoline_entry_19, thm_cxx_trampoline_entry_20,
    thm_cxx_trampoline_entry_21, thm_cxx_trampoline_entry_22, thm_cxx_trampoline_entry_23,
    thm_cxx_trampoline_entry_24, thm_cxx_trampoline_entry_25, thm_cxx_trampoline_entry_26,
    thm_cxx_trampoline_entry_27, thm_cxx_trampoline_entry_28, thm_cxx_trampoline_entry_29,
    thm_cxx_trampoline_entry_30, thm_cxx_trampoline_entry_31
};
static inline thm_cfunc thm_cxx_wrap_callback(thm_cfunc fn) {
    if (fn == NULL) {
        return NULL;
    }
    for (unsigned int i = 0; i < thm_cxx_callback_used; i++) {
        if (thm_cxx_callback_slots[i] == fn) {
            return thm_cxx_trampolines[i];
        }
    }
    if (thm_cxx_callback_used < THM_CXX_CALLBACK_SLOTS) {
        unsigned int slot = thm_cxx_callback_used++;
        thm_cxx_callback_slots[slot] = fn;
        return thm_cxx_trampolines[slot];
    }
    return NULL;
}
#endif


/* Clear the error of the current call context. */
static inline void thm_clear_error(thm_module *m) {
    if (m != NULL && m->api != NULL && THM_ABI_HAS(m->api, clear_error) &&
        m->api->clear_error != NULL) {
        m->api->clear_error(m);
    }
}

/*
 * Read the error of the current call context. Returns 1 when an error is
 * set (and writes borrowed strings through any non-NULL out pointers). The
 * returned strings are valid until the callback returns or the next
 * `thm_get_error` call for this module, whichever comes first.
 * 0 when none is set. Returns -1 when the host does not support it.
 */
static inline int thm_get_error(thm_module *m, const char **exception_name,
                                const char **message) {
    if (exception_name != NULL) {
        *exception_name = NULL;
    }
    if (message != NULL) {
        *message = NULL;
    }
    if (m == NULL || m->api == NULL || !THM_ABI_HAS(m->api, get_error) ||
        m->api->get_error == NULL) {
        return -1;
    }
    return m->api->get_error(m, exception_name, message);
}

/*
 * Create a Thm exception value of the named built-in exception class
 * (e.g. "ValueError") with `message`. The result is a normal thm_value
 * handle. Returns NULL when the host does not support it.
 */
static inline thm_value *thm_exception(thm_module *m, const char *exception_name,
                                       const char *message) {
    if (m == NULL || m->api == NULL || !THM_ABI_HAS(m->api, make_exception) ||
        m->api->make_exception == NULL) {
        return NULL;
    }
    return m->api->make_exception(m, exception_name, message);
}

/*
 * Register a finalizer run once when the module is unloaded (either by the
 * host at shutdown or by thm_module_unload). While the finalizer runs the
 * module is FINALIZING: thm_error/thm_get_error/thm_clear_error and the
 * value constructors/inspectors work, but new exports, class definitions and
 * callbacks are rejected and a recursive unload returns THM_STATUS_ERROR.
 * Inside the finalizer every handle the module still owns should be released;
 * remaining owned handles are released by the host afterwards.
 */
static inline void thm_set_finalizer(thm_module *m, thm_module_finalizer finalizer) {
    if (m == NULL || m->api == NULL || !THM_ABI_HAS(m->api, set_finalizer) ||
        m->api->set_finalizer == NULL) {
        return;
    }
    m->api->set_finalizer(m, finalizer);
}

/* ---- exports ------------------------------------------------------------ */

/* Export a value under `name` in the module namespace. */
static inline void thm_export(thm_module *m, const char *name, thm_value *value) {
    if (m == NULL || m->api == NULL) {
        return;
    }
    m->api->export_value(m, name, value);
}

/*
 * Export a native function. `min_args`/`max_args` are the accepted number of
 * positional arguments; pass -1 for `max_args` to accept any number, and
 * `min_args = 0, max_args = 0` for a function that takes none. Keyword
 * arguments are not counted (inspect them with `thm_args_keyword_*`).
 */
static inline void thm_function(thm_module *m, const char *name, thm_cfunc fn,
                                int min_args, int max_args) {
    if (m == NULL || m->api == NULL) {
        return;
    }
    m->api->export_function(m, name, thm_cxx_wrap_callback(fn), min_args, max_args);
}

/* Append extra Thm source executed in the module environment after exports. */
static inline void thm_source(thm_module *m, const char *source) {
    if (m == NULL || m->api == NULL) {
        return;
    }
    m->api->export_source(m, source);
}

/* Declare a type alias: `typedef <name> = <type_expression>`. */
static inline void thm_typedef(thm_module *m, const char *name,
                               const char *type_expression) {
    if (m == NULL || m->api == NULL) {
        return;
    }
    m->api->export_type(m, name, type_expression);
}

/* ---- classes ------------------------------------------------------------ */

/*
 * Create a class. `base_name` is a comma-separated list of base class names
 * or NULL (or "" for no base). Each base is a class exported earlier in the
 * same module or a class visible globally (e.g. "Exception"). The class's
 * method resolution order is computed with the same C3 linearization as Thm
 * source classes; an inconsistent hierarchy fails and returns NULL with a
 * TypeError recorded. The class is not exported yet: call `thm_export_class`
 * or `thm_export(m, name, thm_class_as_value(cls))`.
 */
static inline thm_class *thm_class_new(thm_module *m, const char *name,
                                       const char *base_name) {
    if (m == NULL || m->api == NULL) {
        return NULL;
    }
    return m->api->class_new(m, name, base_name);
}

/*
 * Add an instance method. The callback receives its receiver with
 * `thm_args_receiver(m, args)`; `min_args`/`max_args` count arguments passed
 * by the caller (not the receiver). Use "__init__" for the constructor; its
 * receiver is the new instance.
 */
static inline void thm_class_method(thm_class *cls, const char *name,
                                    thm_cfunc fn, int min_args, int max_args) {
    if (cls == NULL || cls->api == NULL) {
        return;
    }
    cls->api->class_method(cls, name, thm_cxx_wrap_callback(fn), min_args, max_args);
}

/* Add a static method (no receiver). */
static inline void thm_class_static_method(thm_class *cls, const char *name,
                                           thm_cfunc fn, int min_args,
                                           int max_args) {
    if (cls == NULL || cls->api == NULL) {
        return;
    }
    cls->api->class_static_method(cls, name, thm_cxx_wrap_callback(fn), min_args, max_args);
}

/* Add a class method; `thm_args_receiver` is the class itself. */
static inline void thm_class_class_method(thm_class *cls, const char *name,
                                          thm_cfunc fn, int min_args,
                                          int max_args) {
    if (cls == NULL || cls->api == NULL) {
        return;
    }
    cls->api->class_class_method(cls, name, thm_cxx_wrap_callback(fn), min_args, max_args);
}

/*
 * Add a property. Calling convention (enforced by the host before the
 * native callback runs):
 *   getter: receiver only; zero positional arguments, zero keyword arguments.
 *   setter: receiver and exactly one positional value; zero keyword
 *           arguments. `thm_args_receiver` is the instance; the value is
 *           positional argument 0.
 * Unexpected positional or keyword arguments raise TypeError before the
 * callback runs. Either callback may be NULL (a missing setter makes
 * assignment raise AttributeError).
 */
static inline void thm_class_property(thm_class *cls, const char *name,
                                      thm_cfunc getter, thm_cfunc setter) {
    if (cls == NULL || cls->api == NULL) {
        return;
    }
    cls->api->class_property(cls, name, thm_cxx_wrap_callback(getter),
                             thm_cxx_wrap_callback(setter));
}

/* Add an attribute on the class object. */
static inline void thm_class_attr(thm_class *cls, const char *name,
                                  thm_value *value) {
    if (cls == NULL || cls->api == NULL) {
        return;
    }
    cls->api->class_attribute(cls, name, value);
}

/* A value handle for the class (to export or pass around as a value). */
static inline thm_value *thm_class_as_value(thm_class *cls) {
    if (cls == NULL || cls->api == NULL) {
        return NULL;
    }
    return cls->api->class_value(cls);
}

/* Export a class under `name` (NULL exports it under its own name). */
static inline void thm_export_class(thm_module *m, const char *name,
                                    thm_class *cls) {
    if (m == NULL || m->api == NULL) {
        return;
    }
    m->api->export_class(m, name, cls);
}

/* ---- values ------------------------------------------------------------- */

/*
 * Value constructors. They return NULL only when the module handle is
 * invalid (or, for thm_int, when the value does not fit the Thm integer
 * width on this platform; see thm_int).
 */

static inline thm_value *thm_none(thm_module *m) {
    if (m == NULL || m->api == NULL) {
        return NULL;
    }
    return m->api->value_none();
}

static inline thm_value *thm_bool(thm_module *m, int value) {
    if (m == NULL || m->api == NULL) {
        return NULL;
    }
    return m->api->value_bool(value ? 1 : 0);
}

/*
 * Thm integers are platform-sized signed integers (32-bit on 32-bit hosts,
 * 64-bit on 64-bit hosts). A `value` outside that range is rejected with an
 * OverflowError recorded in the current context and NULL returned; the value
 * is never silently truncated.
 */
static inline thm_value *thm_int(thm_module *m, long long value) {
    if (m == NULL || m->api == NULL) {
        return NULL;
    }
    return m->api->value_int(value);
}

static inline thm_value *thm_float(thm_module *m, double value) {
    if (m == NULL || m->api == NULL) {
        return NULL;
    }
    return m->api->value_float(value);
}

/*
 * Copies the NUL-terminated C string `value` into a Thm string value. NULL is
 * treated as "". The bytes are expected to be UTF-8; invalid UTF-8 is
 * preserved as-is (it is not validated or replaced). A C string cannot carry
 * embedded NUL bytes: use thm_data for arbitrary binary data.
 * Returns an owned handle, or NULL when the call is rejected (wrong thread).
 */
static inline thm_value *thm_string(thm_module *m, const char *value) {
    if (m == NULL || m->api == NULL) {
        return NULL;
    }
    return m->api->value_string(value);
}

/*
 * Create a bytes value from arbitrary bytes (may contain NUL bytes). `data`
 * must be non-NULL when `length > 0`; `data == NULL && length == 0` creates the
 * empty bytes value. The bytes are copied. A length that does not fit the host's
 * addressable memory / integer type is rejected (NULL, OverflowError recorded).
 * Returns an owned handle.
 */
static inline thm_value *thm_data(thm_module *m, const void *data, size_t length) {
    if (m == NULL || m->api == NULL || !THM_ABI_HAS(m->api, value_data) ||
        m->api->value_data == NULL) {
        return NULL;
    }
    return m->api->value_data(data, length);
}

/*
 * Bytes of a bytes or string value and its length; NULL for other kinds.
 * The returned pointer is borrowed from the host and valid while the handle
 * is alive and the value is not mutated. *length is set to 0 on failure; an
 * empty value returns a valid non-NULL pointer with length 0.
 */
static inline const void *thm_bytes(thm_module *m, const thm_value *value,
                                    size_t *length) {
    if (length != NULL) {
        *length = 0;
    }
    if (m == NULL || m->api == NULL || !THM_ABI_HAS(m->api, value_bytes) ||
        m->api->value_bytes == NULL) {
        return NULL;
    }
    return m->api->value_bytes(value, length);
}

static inline thm_value *thm_list(thm_module *m) {
    if (m == NULL || m->api == NULL) {
        return NULL;
    }
    return m->api->value_list_new();
}

/* Append `item` to `list`. Returns THM_STATUS_OK or THM_STATUS_*. */
static inline int thm_list_append(thm_module *m, thm_value *list,
                                  thm_value *item) {
    if (m == NULL || m->api == NULL) {
        return THM_STATUS_INVALID_ARGUMENT;
    }
    return m->api->list_append(list, item);
}

/* `list[index]`; NULL with IndexError/TypeError recorded on failure. */
static inline thm_value *thm_list_get(thm_module *m, thm_value *list, int index) {
    if (m == NULL || m->api == NULL || !THM_ABI_HAS(m->api, list_get) ||
        m->api->list_get == NULL) {
        return NULL;
    }
    return m->api->list_get(list, index);
}

/* `list[index] = item`; returns THM_STATUS_OK or THM_STATUS_*. */
static inline int thm_list_set(thm_module *m, thm_value *list, int index,
                               thm_value *item) {
    if (m == NULL || m->api == NULL || !THM_ABI_HAS(m->api, list_set) ||
        m->api->list_set == NULL) {
        return THM_STATUS_INVALID_ARGUMENT;
    }
    return m->api->list_set(list, index, item);
}

static inline thm_value *thm_dict(thm_module *m) {
    if (m == NULL || m->api == NULL) {
        return NULL;
    }
    return m->api->value_dict_new();
}

/* Set `dict[key] = value`. Returns THM_STATUS_OK or THM_STATUS_*. */
static inline int thm_dict_set(thm_module *m, thm_value *dict, thm_value *key,
                               thm_value *value) {
    if (m == NULL || m->api == NULL) {
        return THM_STATUS_INVALID_ARGUMENT;
    }
    return m->api->dict_set(dict, key, value);
}

/* `dict[key]` or NULL when the key is missing (no error recorded). */
static inline thm_value *thm_dict_get(thm_module *m, thm_value *dict,
                                      thm_value *key) {
    if (m == NULL || m->api == NULL || !THM_ABI_HAS(m->api, dict_get) ||
        m->api->dict_get == NULL) {
        return NULL;
    }
    return m->api->dict_get(dict, key);
}

/* `dict[key]`; NULL with KeyError/TypeError recorded when missing. */
static inline thm_value *thm_dict_get_item(thm_module *m, thm_value *dict,
                                           thm_value *key) {
    if (m == NULL || m->api == NULL || !THM_ABI_HAS(m->api, dict_get_item) ||
        m->api->dict_get_item == NULL) {
        return NULL;
    }
    return m->api->dict_get_item(dict, key);
}

/*
 * Build a tuple from `count` handles (NULL elements become none). `items`
 * may be NULL when `count == 0`; an invalid or released element fails the
 * call (NULL, no error recorded). Elements are copied; the handles stay owned
 * by the caller.
 */
static inline thm_value *thm_tuple(thm_module *m, int count,
                                   const thm_value **items) {
    if (m == NULL || m->api == NULL) {
        return NULL;
    }
    return m->api->value_tuple_new(count, items);
}

/* ---- value inspection --------------------------------------------------- */

/* Kind of a value; THM_KIND_NONE for NULL, THM_KIND_OTHER for a bad handle. */
static inline int thm_kind_of(thm_module *m, const thm_value *value) {
    if (m == NULL || m->api == NULL) {
        return THM_KIND_NONE;
    }
    return m->api->value_kind(value);
}

/*
 * Type queries. The `ok` out-parameter (may be NULL) is set to 1 on success
 * and 0 on a type mismatch, invalid handle or wrong thread; the returned
 * value is then the zero value (0, 0.0, NULL).
 */

static inline long long thm_as_int(thm_module *m, const thm_value *value,
                                   int *ok) {
    if (m == NULL || m->api == NULL) {
        if (ok != NULL) {
            *ok = 0;
        }
        return 0;
    }
    return m->api->value_as_int(value, ok);
}

static inline double thm_as_float(thm_module *m, const thm_value *value,
                                  int *ok) {
    if (m == NULL || m->api == NULL) {
        if (ok != NULL) {
            *ok = 0;
        }
        return 0.0;
    }
    return m->api->value_as_float(value, ok);
}

static inline int thm_as_bool(thm_module *m, const thm_value *value,
                              int *ok) {
    if (m == NULL || m->api == NULL) {
        if (ok != NULL) {
            *ok = 0;
        }
        return 0;
    }
    return m->api->value_as_bool(value, ok);
}

/*
 * Borrowed pointer to a string's/bytes' contents (NUL terminated, UTF-8 for
 * text strings; binary data from thm_data is returned verbatim and may contain NUL
 * bytes - use thm_bytes to get its length). Valid while the handle is alive and
 * the value is not mutated; do not free. Returns NULL when `value` is not a
 * string/bytes value or on a wrong thread; *ok is then 0.
 */
static inline const char *thm_as_string(thm_module *m,
                                        const thm_value *value, int *ok) {
    if (m == NULL || m->api == NULL) {
        if (ok != NULL) {
            *ok = 0;
        }
        return NULL;
    }
    return m->api->value_as_string(value, ok);
}

/* Textual representation (`repr`), borrowed from the host (valid for the
 * lifetime of the value handle). The host keeps its own copy; do not free it.
 * Returns NULL for an invalid/released handle or on a wrong thread. */
static inline const char *thm_repr(thm_module *m, const thm_value *value) {
    if (m == NULL || m->api == NULL || !THM_ABI_HAS(m->api, value_repr) ||
        m->api->value_repr == NULL) {
        return NULL;
    }
    return m->api->value_repr(value);
}

/* Thm type name ("int", "str", class name for instances, ...), borrowed from
 * the host (valid for the lifetime of the value handle). Do not free it. */
static inline const char *thm_type_name(thm_module *m, const thm_value *value) {
    if (m == NULL || m->api == NULL || !THM_ABI_HAS(m->api, value_type_name) ||
        m->api->value_type_name == NULL) {
        return NULL;
    }
    return m->api->value_type_name(value);
}

/*
 * Compare two values and return <0, 0 or >0 (total order: kind first in
 * THM_KIND_* order, then natural value order; see value_compare). Returns 0
 * when the host does not support comparison or either handle is invalid.
 */
static inline int thm_compare(thm_module *m, const thm_value *left,
                              const thm_value *right) {
    if (m == NULL || m->api == NULL || left == NULL || right == NULL ||
        !THM_ABI_HAS(m->api, value_compare) || m->api->value_compare == NULL) {
        return 0;
    }
    return m->api->value_compare(left, right);
}

/* Owned value handle for a list value (may be the same value), or NULL when
 * not a list or on a wrong thread. Release it like any other handle. */
static inline thm_value *thm_as_list(thm_module *m, const thm_value *value) {
    if (m == NULL || m->api == NULL || !THM_ABI_HAS(m->api, value_as_list) ||
        m->api->value_as_list == NULL) {
        return NULL;
    }
    return m->api->value_as_list(value);
}

/* Owned value handle for a dict value, or NULL when not a dict. */
static inline thm_value *thm_as_dict(thm_module *m, const thm_value *value) {
    if (m == NULL || m->api == NULL || !THM_ABI_HAS(m->api, value_as_dict) ||
        m->api->value_as_dict == NULL) {
        return NULL;
    }
    return m->api->value_as_dict(value);
}

/*
 * Take an additional reference to a value handle (reference-counted; see
 * the handle notes at the top). A null or released handle is an error.
 * Retained handles are not released when their module is unloaded and must
 * be released by the caller with thm_value_release.
 */
static inline int thm_value_retain(thm_module *m, thm_value *value) {
    if (m == NULL || m->api == NULL || value == NULL ||
        !THM_ABI_HAS(m->api, value_retain) || m->api->value_retain == NULL) {
        return THM_STATUS_INVALID_ARGUMENT;
    }
    return m->api->value_retain(value);
}

/*
 * Drop a reference to a value handle. The handle must still be valid; the
 * handle is released when its last reference is dropped. Double release is
 * rejected safely (THM_STATUS_INVALID_ARGUMENT).
 */
static inline int thm_value_release(thm_module *m, thm_value *value) {
    if (m == NULL || m->api == NULL || value == NULL ||
        !THM_ABI_HAS(m->api, value_release) || m->api->value_release == NULL) {
        return THM_STATUS_INVALID_ARGUMENT;
    }
    return m->api->value_release(value);
}

/* ---- callback arguments ------------------------------------------------- */

/*
 * Argument accessors, available inside any callback (the callback receives
 * `thm_module *m`):
 *
 *   thm_args_count(m, args)        number of positional arguments
 *   thm_args_at(m, args, i)        positional argument i (0-based), or NULL
 *   thm_args_receiver(m, args)     method receiver or NULL
 *   thm_args_keyword_count(m, args)
 *   thm_args_keyword_name(m, args, i)
 *   thm_args_keyword_value(m, args, i)
 */

static inline int thm_args_count(thm_module *m, thm_args *args) {
    if (m == NULL || m->api == NULL) {
        return 0;
    }
    return m->api->args_count(args);
}

static inline thm_value *thm_args_at(thm_module *m, thm_args *args, int index) {
    if (m == NULL || m->api == NULL) {
        return NULL;
    }
    return m->api->args_at(args, index);
}

/* The instance (or class for a classmethod) for method callbacks, else NULL. */
static inline thm_value *thm_args_receiver(thm_module *m, thm_args *args) {
    if (m == NULL || m->api == NULL) {
        return NULL;
    }
    return m->api->args_receiver(args);
}

static inline int thm_args_keyword_count(thm_module *m, thm_args *args) {
    if (m == NULL || m->api == NULL) {
        return 0;
    }
    return m->api->args_keyword_count(args);
}

static inline const char *thm_args_keyword_name(thm_module *m, thm_args *args,
                                                int index) {
    if (m == NULL || m->api == NULL) {
        return NULL;
    }
    return m->api->args_keyword_name(args, index);
}

static inline thm_value *thm_args_keyword_value(thm_module *m, thm_args *args,
                                                int index) {
    if (m == NULL || m->api == NULL) {
        return NULL;
    }
    return m->api->args_keyword_value(args, index);
}

/* ---- convenience accessors for common argument types -------------------- */

static inline long long thm_arg_int(thm_module *m, thm_args *args, int index,
                                    int *ok) {
    int local_ok = 0;
    long long value = 0;
    if (m != NULL && m->api != NULL) {
        value = m->api->value_as_int(m->api->args_at(args, index), &local_ok);
    }
    if (ok != NULL) {
        *ok = local_ok;
    }
    return local_ok ? value : 0;
}

static inline double thm_arg_float(thm_module *m, thm_args *args, int index,
                                   int *ok) {
    int local_ok = 0;
    double value = 0.0;
    if (m != NULL && m->api != NULL) {
        value = m->api->value_as_float(m->api->args_at(args, index), &local_ok);
    }
    if (ok != NULL) {
        *ok = local_ok;
    }
    return local_ok ? value : 0.0;
}

static inline const char *thm_arg_string(thm_module *m, thm_args *args,
                                         int index, int *ok) {
    int local_ok = 0;
    const char *value = NULL;
    if (m != NULL && m->api != NULL) {
        value = m->api->value_as_string(m->api->args_at(args, index), &local_ok);
    }
    if (ok != NULL) {
        *ok = local_ok;
    }
    return local_ok ? value : NULL;
}

/*
 * Run the finalizer (at most once) and fully unload the module: its exports are
 * dropped, value handles it still owns are released, and the shared library is
 * closed. Returns THM_STATUS_OK, THM_STATUS_ERROR for a recursive call from
 * the finalizer, THM_STATUS_INVALID_ARGUMENT for an unknown, already-unloaded
 * or stale handle.
 */
static inline int thm_module_unload(thm_module *m) {
    if (m == NULL || m->api == NULL || !THM_ABI_HAS(m->api, module_unload) ||
        m->api->module_unload == NULL) {
        return THM_STATUS_INVALID_ARGUMENT;
    }
    return m->api->module_unload(m);
}

/* ---- entry point macros -------------------------------------------------- */

#if defined(_WIN32)
#  define THM_EXPORT __declspec(dllexport)
#elif defined(__GNUC__) || defined(__clang__)
#  define THM_EXPORT __attribute__((visibility("default")))
#else
#  define THM_EXPORT
#endif

#ifdef __cplusplus
#  define THM_EXTERN extern "C"
#  define THM_VERSION_SYMBOL(name, value) \
    extern "C" THM_EXPORT const int name = (value)
#else
#  define THM_EXTERN extern
#  define THM_VERSION_SYMBOL(name, value) \
    THM_EXPORT const int name = (value)
#endif

/*
 * Define the module entry point with an explicit ABI version:
 *
 *     THM_MODULE_INIT_V(2, 0) {
 *         thm_function(m, "answer", answer, 0, 0);
 *         return 0;   // non-zero fails the import
 *     }
 *
 * exports `thm_module_init`, `thm_abi_version` and `thm_abi_minor`.
 */
/* ABI version table: index 0 = major (THM_ABI_VERSION), 1 = minor. */
#define THM_MODULE_INIT_V(major, minor) \
    THM_VERSION_SYMBOL(thm_abi_version, major); \
    THM_VERSION_SYMBOL(thm_abi_minor, minor); \
    THM_EXTERN THM_EXPORT int thm_module_init(thm_module *m)

/* Define the module entry point for the ABI version of this header. */
#define THM_MODULE_INIT() THM_MODULE_INIT_V(THM_ABI_VERSION, THM_ABI_MINOR)

#ifdef __cplusplus
}
#endif

#endif /* THM_H */

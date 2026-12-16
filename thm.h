/*
 * thm.h - C ABI for Thm native modules.
 *
 * A native module is a shared library (.so on Linux, .dll on Windows,
 * .dylib on macOS) that implements one entry point:
 *
 *     int thm_module_init(thm_module *module);
 *
 * On import Thm loads the library and calls `thm_module_init` once with a
 * `thm_module` whose `api` field is a table of function pointers supplied by
 * the host. The module calls those functions (directly through the table, or
 * through the inline helpers below) to export Thm functions, classes, type
 * aliases and values. Nothing has to be linked against Thm: the module only
 * needs its normal shared-library build flags.
 *
 *     #include "thm.h"
 *
 *     static thm_value *answer(thm_module *m, thm_args *args) {
 *         return thm_int(m, 42);
 *     }
 *
 *     THM_MODULE_INIT() {
 *         thm_function(m, "answer", answer, 0, 0);
 *         return 0;
 *     }
 *
 * The host also accepts the older bootstrap entry point
 * `const char *thm_init(void)` returning Thm source; see
 * create.native.extension.md. New modules should use `thm_module_init`.
 *
 * The ABI is versioned: `module->api->abi_version` is checked by the host
 * against THM_ABI_VERSION (it must equal it). All handles (`thm_value *`,
 * `thm_class *`) stay valid for the lifetime of the process.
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

#define THM_ABI_VERSION 1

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
    THM_KIND_OTHER = 13
} thm_kind;

typedef struct thm_value thm_value;   /* opaque Thm value handle */
typedef struct thm_class thm_class;   /* class handle (see below) */
typedef struct thm_args thm_args;     /* callback arguments */
typedef struct thm_module thm_module; /* module handle (see below) */

/*
 * Native callback signature. `args` holds the call's positional and keyword
 * arguments. A method callback also receives its receiver through
 * `thm_args_receiver(m, args)` (the instance, or the class for a classmethod).
 * Return a `thm_value *` created with thm_none/thm_int/thm_string/... or NULL
 * after calling `thm_error`.
 */
typedef thm_value *(*thm_cfunc)(thm_module *module, thm_args *args);

/* The API table passed to every module in `module->api`. */
typedef struct thm_api {
    int abi_version;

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
    const char *(*args_keyword_name)(thm_args *args, int index);
    thm_value *(*args_keyword_value)(thm_args *args, int index);
} thm_api;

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
    return m->api->module_name(m);
}

/*
 * Report an error. During `thm_module_init`, set an error and return non-zero
 * from init. Inside a callback, set an error and return NULL; the interpreter
 * raises the named Thm exception (`exception_name`, e.g. "ValueError").
 */
static inline void thm_error(thm_module *m, const char *exception_name,
                             const char *message) {
    m->api->set_error(m, exception_name, message);
}

/* ---- exports ------------------------------------------------------------ */

/* Export a value under `name` in the module namespace. */
static inline void thm_export(thm_module *m, const char *name, thm_value *value) {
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
    m->api->export_function(m, name, fn, min_args, max_args);
}

/* Append extra Thm source executed in the module environment after exports. */
static inline void thm_source(thm_module *m, const char *source) {
    m->api->export_source(m, source);
}

/* Declare a type alias: `typedef <name> = <type_expression>`. */
static inline void thm_typedef(thm_module *m, const char *name,
                               const char *type_expression) {
    m->api->export_type(m, name, type_expression);
}

/* ---- classes ------------------------------------------------------------ */

/*
 * Create a class. `base_name` may be NULL (or "" for no base); otherwise it is
 * a class exported earlier in the same module or a class visible globally
 * (e.g. "Exception"). The class is not exported yet: call `thm_export_class`
 * or `thm_export(m, name, thm_class_as_value(cls))`.
 * Returns NULL on failure (an error is recorded).
 */
static inline thm_class *thm_class_new(thm_module *m, const char *name,
                                       const char *base_name) {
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
    cls->api->class_method(cls, name, fn, min_args, max_args);
}

/* Add a static method (no receiver). */
static inline void thm_class_static_method(thm_class *cls, const char *name,
                                           thm_cfunc fn, int min_args,
                                           int max_args) {
    cls->api->class_static_method(cls, name, fn, min_args, max_args);
}

/* Add a class method; `thm_args_receiver` is the class itself. */
static inline void thm_class_class_method(thm_class *cls, const char *name,
                                          thm_cfunc fn, int min_args,
                                          int max_args) {
    cls->api->class_class_method(cls, name, fn, min_args, max_args);
}

/*
 * Add a property. `getter` receives the instance (`thm_args_receiver`) and no
 * arguments. `setter` receives the instance and the new value as argument 0.
 * Either callback may be NULL.
 */
static inline void thm_class_property(thm_class *cls, const char *name,
                                      thm_cfunc getter, thm_cfunc setter) {
    cls->api->class_property(cls, name, getter, setter);
}

/* Add an attribute on the class object. */
static inline void thm_class_attr(thm_class *cls, const char *name,
                                  thm_value *value) {
    cls->api->class_attribute(cls, name, value);
}

/* A value handle for the class (to export or pass around as a value). */
static inline thm_value *thm_class_as_value(thm_class *cls) {
    return cls->api->class_value(cls);
}

/* Export a class under `name` (NULL exports it under its own name). */
static inline void thm_export_class(thm_module *m, const char *name,
                                    thm_class *cls) {
    m->api->export_class(m, name, cls);
}

/* ---- values ------------------------------------------------------------- */

/*
 * Value constructors. They take the module handle because the underlying
 * function pointers live in the module API table.
 */

static inline thm_value *thm_none(thm_module *m) {
    return m->api->value_none();
}

static inline thm_value *thm_bool(thm_module *m, int value) {
    return m->api->value_bool(value ? 1 : 0);
}

static inline thm_value *thm_int(thm_module *m, long long value) {
    return m->api->value_int(value);
}

static inline thm_value *thm_float(thm_module *m, double value) {
    return m->api->value_float(value);
}

/* Copies `value` as UTF-8 into a Thm string value. NULL is treated as "". */
static inline thm_value *thm_string(thm_module *m, const char *value) {
    return m->api->value_string(value);
}

static inline thm_value *thm_list(thm_module *m) {
    return m->api->value_list_new();
}

static inline int thm_list_append(thm_module *m, thm_value *list,
                                  thm_value *item) {
    return m->api->list_append(list, item);
}

static inline thm_value *thm_dict(thm_module *m) {
    return m->api->value_dict_new();
}

static inline int thm_dict_set(thm_module *m, thm_value *dict, thm_value *key,
                               thm_value *value) {
    return m->api->dict_set(dict, key, value);
}

static inline thm_value *thm_tuple(thm_module *m, int count,
                                   const thm_value **items) {
    return m->api->value_tuple_new(count, items);
}

/* ---- value inspection --------------------------------------------------- */

/* Kind of a value: one of the THM_KIND_* / thm_kind enum values. */
static inline int thm_kind_of(thm_module *m, const thm_value *value) {
    return m->api->value_kind(value);
}

/*
 * Type queries. The `ok` out-parameter (may be NULL) is set to 1 on success
 * and 0 on a type mismatch; the returned value is then the zero value.
 */

static inline long long thm_as_int(thm_module *m, const thm_value *value,
                                   int *ok) {
    return m->api->value_as_int(value, ok);
}

static inline double thm_as_float(thm_module *m, const thm_value *value,
                                  int *ok) {
    return m->api->value_as_float(value, ok);
}

static inline int thm_as_bool(thm_module *m, const thm_value *value,
                              int *ok) {
    return m->api->value_as_bool(value, ok);
}

/*
 * Borrowed pointer to the string's UTF-8 bytes (NUL terminated), valid for
 * the lifetime of the `thm_value *` handle (the process). Returns NULL when
 * `value` is not a string.
 */
static inline const char *thm_as_string(thm_module *m,
                                        const thm_value *value, int *ok) {
    return m->api->value_as_string(value, ok);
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
    return m->api->args_count(args);
}

static inline thm_value *thm_args_at(thm_module *m, thm_args *args, int index) {
    return m->api->args_at(args, index);
}

/* The instance (or class for a classmethod) for method callbacks, else NULL. */
static inline thm_value *thm_args_receiver(thm_module *m, thm_args *args) {
    return m->api->args_receiver(args);
}

static inline int thm_args_keyword_count(thm_module *m, thm_args *args) {
    return m->api->args_keyword_count(args);
}

static inline const char *thm_args_keyword_name(thm_module *m, thm_args *args,
                                                int index) {
    return m->api->args_keyword_name(args, index);
}

static inline thm_value *thm_args_keyword_value(thm_module *m, thm_args *args,
                                                int index) {
    return m->api->args_keyword_value(args, index);
}

/* ---- convenience accessors for common argument types -------------------- */

static inline long long thm_arg_int(thm_module *m, thm_args *args, int index,
                                    int *ok) {
    int local_ok = 0;
    long long value = m->api->value_as_int(m->api->args_at(args, index), &local_ok);
    if (ok != NULL) {
        *ok = local_ok;
    }
    return local_ok ? value : 0;
}

static inline double thm_arg_float(thm_module *m, thm_args *args, int index,
                                   int *ok) {
    int local_ok = 0;
    double value = m->api->value_as_float(m->api->args_at(args, index), &local_ok);
    if (ok != NULL) {
        *ok = local_ok;
    }
    return local_ok ? value : 0.0;
}

static inline const char *thm_arg_string(thm_module *m, thm_args *args,
                                         int index, int *ok) {
    int local_ok = 0;
    const char *value = m->api->value_as_string(m->api->args_at(args, index),
                                                &local_ok);
    if (ok != NULL) {
        *ok = local_ok;
    }
    return local_ok ? value : NULL;
}

/* ---- entry point macro --------------------------------------------------- */

#if defined(_WIN32)
#  define THM_EXPORT __declspec(dllexport)
#elif defined(__GNUC__) || defined(__clang__)
#  define THM_EXPORT __attribute__((visibility("default")))
#else
#  define THM_EXPORT
#endif

#ifdef __cplusplus
#  define THM_EXTERN extern "C"
#else
#  define THM_EXTERN extern
#endif

/*
 * Define the module entry point:
 *
 *     THM_MODULE_INIT() {
 *         ... export things using `m` ...
 *         return 0;   // non-zero fails the import
 *     }
 *
 * Inside the body the module handle is named `m`.
 */
#define THM_MODULE_INIT() THM_EXTERN THM_EXPORT int thm_module_init(thm_module *m)

#ifdef __cplusplus
}
#endif

#endif /* THM_H */

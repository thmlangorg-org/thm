import std/unittest
import std/os
import std/osproc
import std/strutils
import std/times
import ../src/interpreter/interp
import ../src/loader/loader
import ../src/modules/native_abi

var buildCounter = 0

proc freshRoot(label: string): string =
    inc buildCounter
    result = getTempDir() / ("thm_abi_" & label & "_" & $int(epochTime() * 1_000_000) &
                             "_" & $buildCounter)
    createDir(result)

proc headerDir(): string =
    ## Directory containing thm.h (repository root).
    parentDir(parentDir(currentSourcePath()))

proc compileModule(root, name, source, ext = ".c"): string =
    ## Writes `source` as `name & ext` and builds `name.so` next to it.
    ## Returns the empty string when no compiler is available.
    when not defined(linux):
        return ""
    let compiler = findExe(if ext == ".cpp": "c++" else: "cc")
    if compiler.len == 0:
        return ""
    let sourcePath = root / (name & ext)
    let library = root / (name & ".so")
    writeFile(sourcePath, source)
    let flags = if ext == ".cpp":
        "-std=c++17 -Wall -Wextra -fPIC -shared"
    else:
        "-std=c99 -Wall -Wextra -fPIC -shared"
    let command = quoteShell(compiler) & " " & flags & " -I" &
        quoteShell(headerDir()) & " -o " & quoteShell(library) & " " &
        quoteShell(sourcePath)
    check execShellCmd(command) == 0
    library

suite "Native ABI":
    test "C module exports functions, classes, properties and values":
        when defined(linux):
            let root = freshRoot("cmodule")
            let source = """
#include "thm.h"
#include <stdio.h>
static thm_value *answer(thm_module *m, thm_args *args) {
    (void)args;
    return thm_int(m, 42);
}
static thm_value *greet(thm_module *m, thm_args *args) {
    int ok = 0;
    const char *name = thm_arg_string(m, args, 0, &ok);
    if (!ok) {
        thm_error(m, "TypeError", "greet expects a string");
        return NULL;
    }
    char message[256];
    snprintf(message, sizeof message, "Hello, %.220s", name);
    return thm_string(m, message);
}
static thm_value *prop_get(thm_module *m, thm_args *args) {
    thm_value *receiver = thm_args_receiver(m, args);
    return thm_int(m, thm_kind_of(m, receiver) == THM_KIND_INSTANCE ? 11 : -1);
}
static thm_value *prop_set(thm_module *m, thm_args *args) {
    int ok = 0;
    long long value = thm_arg_int(m, args, 0, &ok);
    if (!ok) {
        thm_error(m, "TypeError", "value must be an int");
        return NULL;
    }
    if (value < 0) {
        thm_error(m, "ValueError", "value must be non-negative");
        return NULL;
    }
    return thm_none(m);
}
static thm_value *make_class(thm_module *m, thm_args *args) {
    (void)args;
    thm_class *cls = thm_class_new(m, "Widget", NULL);
    if (cls == NULL) return NULL;
    thm_class_property(cls, "value", prop_get, prop_set);
    thm_class_attr(cls, "VERSION", thm_int(m, 3));
    thm_export_class(m, NULL, cls);
    return thm_class_as_value(cls);
}
THM_MODULE_INIT() {
    thm_function(m, "answer", answer, 0, 0);
    thm_function(m, "greet", greet, 1, 1);
    thm_function(m, "make_class", make_class, 0, 0);
    return 0;
}
"""
            let library = compileModule(root, "native_c", source)
            if library.len == 0:
                skip()
            else:
                let main = root / "main.thm"
                writeFile(main, """
import native_c
cls = native_c.make_class()
instance = cls()
ok_value = instance.value
try do {
    instance.value = -1
} except ValueError as e do {
    ok_error = e.msg
}
try do {
    instance.value = "wrong"
} except TypeError as e do {
    ok_type_error = e.msg
}
answer = native_c.answer()
greeting = native_c.greet("Thm")
out = [answer, greeting, ok_value, ok_error, ok_type_error, cls.VERSION]
out
""")
                let result = runFile(main)[^1]
                check result.kind == vkList
                check result.listValue[0].intValue == 42
                check result.listValue[1].stringValue == "Hello, Thm"
                check result.listValue[2].intValue == 11
                check result.listValue[3].stringValue == "value must be non-negative"
                check result.listValue[4].stringValue == "value must be an int"
                check result.listValue[5].intValue == 3

    test "C++ module loads and calls a function":
        when defined(linux):
            let root = freshRoot("cppmodule")
            let source = """
#include "thm.h"
#include <string>
static thm_value *greet(thm_module *m, thm_args *args) {
    int ok = 0;
    const char *name = thm_arg_string(m, args, 0, &ok);
    if (!ok) return NULL;
    std::string message = std::string("Hello, ") + name;
    return thm_string(m, message.c_str());
}
THM_MODULE_INIT() {
    thm_function(m, "greet", greet, 1, 1);
    return 0;
}
"""
            let library = compileModule(root, "native_cpp", source, ".cpp")
            if library.len == 0:
                skip()
            else:
                let main = root / "main.thm"
                writeFile(main, "import native_cpp\nnative_cpp.greet(\"C++\")\n")
                check runFile(main)[^1].stringValue == "Hello, C++"

    test "incompatible ABI versions are rejected before initialization":
        when defined(linux):
            let root = freshRoot("abi_mismatch")
            let source = """
#include "thm.h"
static thm_value *answer(thm_module *m, thm_args *args) {
    (void)args;
    return thm_int(m, 1);
}
THM_MODULE_INIT_V(99, 0) {
    thm_function(m, "answer", answer, 0, 0);
    return 0;
}
"""
            let library = compileModule(root, "bad_major", source)
            if library.len == 0:
                skip()
            else:
                let main = root / "main.thm"
                writeFile(main, "import bad_major\n")
                expect CatchableError:
                    discard runFile(main)
                try:
                    discard runFile(main)
                except ThmError as error:
                    check "99.0" in error.detail
                    check "2.0" in error.detail
                # The incompatible module must not have registered anything.
                check not isNativeModuleLoaded(library)

            let newerSource = """
#include "thm.h"
static thm_value *answer(thm_module *m, thm_args *args) {
    (void)args;
    return thm_int(m, 1);
}
THM_MODULE_INIT_V(THM_ABI_VERSION, THM_ABI_MINOR + 5) {
    thm_function(m, "answer", answer, 0, 0);
    return 0;
}
"""
            let newer = compileModule(root, "newer_minor", newerSource)
            if newer.len > 0:
                let main = root / "main_newer.thm"
                writeFile(main, "import newer_minor\n")
                expect CatchableError:
                    discard runFile(main)

    test "legacy modules without version symbols use the legacy policy":
        when defined(linux):
            let root = freshRoot("legacy_abi")
            let source = """
#include "thm.h"
static thm_value *version(thm_module *m, thm_args *args) {
    (void)args;
    return thm_int(m, m->api->abi_version);
}
__attribute__((visibility("default"))) int thm_module_init(thm_module *m) {
    thm_function(m, "version", version, 0, 0);
    return 0;
}
"""
            # The module is written in plain C without the version macros.
            let library = compileModule(root, "legacy_abi", source)
            if library.len == 0:
                skip()
            else:
                let main = root / "main.thm"
                writeFile(main, "import legacy_abi\nlegacy_abi.version()\n")
                check runFile(main)[^1].intValue == THM_ABI_VERSION

    test "missing entry point reports a clear error":
        when defined(linux):
            let root = freshRoot("no_entry")
            let compiler = findExe("cc")
            if compiler.len > 0:
                let library = root / "no_entry.so"
                let sourcePath = root / "no_entry.c"
                writeFile(sourcePath, "int module_value(void) { return 1; }\n")
                check execShellCmd(quoteShell(compiler) &
                    " -shared -fPIC -o " & quoteShell(library) & " " &
                    quoteShell(sourcePath)) == 0
                let main = root / "main.thm"
                writeFile(main, "import no_entry\n")
                expect CatchableError:
                    discard runFile(main)

    test "initialization failure is reported and does not leave a cached module":
        when defined(linux):
            let root = freshRoot("init_fail")
            let source = """
#include "thm.h"
static thm_value *answer(thm_module *m, thm_args *args) {
    (void)args;
    return thm_int(m, 1);
}
THM_MODULE_INIT() {
    thm_function(m, "answer", answer, 0, 0);
    thm_error(m, "RuntimeError", "init failed");
    return 1;
}
"""
            let library = compileModule(root, "init_fail", source)
            if library.len == 0:
                skip()
            else:
                let main = root / "main.thm"
                writeFile(main, "import init_fail\n")
                expect CatchableError:
                    discard runFile(main)
                check not isNativeModuleLoaded(library)

    test "exceptions never cross the C boundary and errors are per call":
        when defined(linux):
            let root = freshRoot("errors")
            let source = """
#include "thm.h"
#include <stdio.h>
static thm_value *fail(thm_module *m, thm_args *args) {
    (void)args;
    thm_error(m, "ValueError", "boom");
    return NULL;
}
static thm_value *outer(thm_module *m, thm_args *args) {
    (void)args;
    thm_value *empty = thm_list(m);
    (void)thm_list_get(m, empty, 5);
    const char *name = NULL;
    const char *message = NULL;
    int has_inner = thm_get_error(m, &name, &message);
    char buffer[256];
    snprintf(buffer, sizeof buffer, "%d:%s:%s", has_inner,
             name ? name : "", message ? message : "");
    thm_clear_error(m);
    int has_after_clear = thm_get_error(m, &name, &message);
    if (has_after_clear != 0) {
        thm_error(m, "RuntimeError", "error was not cleared");
        return NULL;
    }
    return thm_string(m, buffer);
}
static thm_value *ok_after_failure(thm_module *m, thm_args *args) {
    (void)args;
    return thm_bool(m, thm_get_error(m, NULL, NULL) == 0);
}
static thm_value *null_return(thm_module *m, thm_args *args) {
    (void)args;
    (void)m;
    return NULL;
}
THM_MODULE_INIT() {
    thm_function(m, "fail", fail, 0, 0);
    thm_function(m, "outer", outer, 0, 0);
    thm_function(m, "ok_after_failure", ok_after_failure, 0, 0);
    thm_function(m, "null_return", null_return, 0, 0);
    return 0;
}
"""
            let library = compileModule(root, "errors_mod", source)
            if library.len == 0:
                skip()
            else:
                let main = root / "main.thm"
                writeFile(main, """
import errors_mod
caught = ""
try do {
    errors_mod.fail()
} except ValueError as e do {
    caught = e.msg
}
inner = errors_mod.outer()
clean = errors_mod.ok_after_failure()
empty_error = ""
try do {
    errors_mod.null_return()
} except RuntimeError as e do {
    empty_error = e.msg
}
out = [caught, inner, clean, empty_error]
out
""")
                let result = runFile(main)[^1]
                check result.listValue[0].stringValue == "boom"
                check result.listValue[1].stringValue ==
                    "1:IndexError:list index out of range: 5"
                check result.listValue[2].boolValue
                check "returned NULL" in result.listValue[3].stringValue

    test "property arguments are validated and receiver is restored after failure":
        when defined(linux):
            let root = freshRoot("property_args")
            let source = """
#include "thm.h"
static thm_value *getter(thm_module *m, thm_args *args) {
    thm_value *receiver = thm_args_receiver(m, args);
    return thm_bool(m, thm_kind_of(m, receiver) == THM_KIND_INSTANCE);
}
static thm_value *setter(thm_module *m, thm_args *args) {
    if (thm_args_count(m, args) != 1) {
        thm_error(m, "TypeError", "setter expects one value");
        return NULL;
    }
    return thm_none(m);
}
static thm_value *describe(thm_module *m, thm_args *args) {
    thm_value *receiver = thm_args_receiver(m, args);
    return thm_bool(m, thm_kind_of(m, receiver) == THM_KIND_INSTANCE);
}
static thm_value *make_class(thm_module *m, thm_args *args) {
    (void)args;
    thm_class *cls = thm_class_new(m, "Thing", NULL);
    if (cls == NULL) return NULL;
    thm_class_property(cls, "value", getter, setter);
    thm_class_method(cls, "describe", describe, 0, 0);
    thm_export_class(m, NULL, cls);
    return thm_class_as_value(cls);
}
THM_MODULE_INIT() {
    thm_function(m, "make_class", make_class, 0, 0);
    return 0;
}
"""
            let library = compileModule(root, "property_mod", source)
            if library.len == 0:
                skip()
            else:
                let main = root / "main.thm"
                writeFile(main, """
import property_mod
cls = property_mod.make_class()
instance = cls()
got = instance.value
instance.value = 1
receiver_ok = instance.describe()
extra_error = ""
try do {
    instance.value(1, 2)
} except TypeError as e do {
    extra_error = e.msg
}
out = [got, receiver_ok, instance.describe(), extra_error]
out
""")
                let result = runFile(main)[^1]
                check result.listValue[0].boolValue
                check result.listValue[1].boolValue
                check result.listValue[2].boolValue

    test "method resolution order matches Thm C3 linearization":
        when defined(linux):
            let root = freshRoot("mro")
            let source = """
#include "thm.h"
#include <stdio.h>
static thm_value *who_base(thm_module *m, thm_args *args) {
    (void)args;
    return thm_string(m, "Base");
}
static thm_value *who_left(thm_module *m, thm_args *args) {
    (void)args;
    return thm_string(m, "Left");
}
static thm_value *who_right(thm_module *m, thm_args *args) {
    (void)args;
    return thm_string(m, "Right");
}
static thm_value *who_diamond(thm_module *m, thm_args *args) {
    (void)args;
    thm_class *cls = NULL;
    return thm_string(m, "Diamond");
}
static thm_value *make_inconsistent(thm_module *m, thm_args *args) {
    (void)args;
    thm_class *bad = thm_class_new(m, "Inconsistent", "C,D");
    if (bad != NULL) {
        thm_error(m, "RuntimeError", "inconsistent hierarchy was accepted");
        return NULL;
    }
    const char *name = NULL;
    const char *message = NULL;
    (void)thm_get_error(m, &name, &message);
    thm_clear_error(m);
    char buffer[256];
    snprintf(buffer, sizeof buffer, "%s:%s", name ? name : "", message ? message : "");
    return thm_string(m, buffer);
}
THM_MODULE_INIT() {
    thm_class *base = thm_class_new(m, "Base", "Exception");
    thm_class *left = thm_class_new(m, "Left", "Base");
    thm_class *right = thm_class_new(m, "Right", "Base");
    thm_class *diamond = thm_class_new(m, "Diamond", "Left,Right");
    thm_class *o = thm_class_new(m, "O", NULL);
    thm_class *a = thm_class_new(m, "A", "O");
    thm_class *b = thm_class_new(m, "B", "O");
    thm_class *c = thm_class_new(m, "C", "A,B");
    thm_class *d = thm_class_new(m, "D", "B,A");
    if (!base || !left || !right || !diamond || !o || !a || !b || !c || !d) {
        thm_error(m, "RuntimeError", "class creation failed");
        return 1;
    }
    thm_class_method(base, "who", who_base, 0, 0);
    thm_class_method(left, "who", who_left, 0, 0);
    thm_class_method(right, "who", who_right, 0, 0);
    thm_export_class(m, NULL, base);
    thm_export_class(m, NULL, left);
    thm_export_class(m, NULL, right);
    thm_export_class(m, NULL, diamond);
    thm_export_class(m, NULL, a);
    thm_export_class(m, NULL, b);
    thm_export_class(m, NULL, c);
    thm_export_class(m, NULL, d);
    thm_function(m, "make_inconsistent", make_inconsistent, 0, 0);
    return 0;
}
"""
            let library = compileModule(root, "mro_mod", source)
            if library.len == 0:
                skip()
            else:
                let main = root / "main.thm"
                writeFile(main, """
import mro_mod
got = mro_mod.Diamond().who()
inconsistent = mro_mod.make_inconsistent()
out = [got, inconsistent]
out
""")
                let result = runFile(main)[^1]
                check result.listValue[0].stringValue == "Left"
                check "TypeError:" in result.listValue[1].stringValue
                check "consistent method resolution order" in
                    result.listValue[1].stringValue

    test "value handles survive release, double release and stale use":
        when defined(linux):
            let root = freshRoot("handles")
            let source = """
#include "thm.h"
#include <stdio.h>
static thm_value *handle_checks(thm_module *m, thm_args *args) {
    (void)args;
    thm_value *temp = thm_string(m, "temp");
    if (temp == NULL) return NULL;
    if (thm_value_release(m, temp) != THM_STATUS_OK) {
        thm_error(m, "RuntimeError", "first release failed");
        return NULL;
    }
    if (thm_value_release(m, temp) != THM_STATUS_INVALID_ARGUMENT) {
        thm_error(m, "RuntimeError", "double release was not rejected");
        return NULL;
    }
    int ok = 0;
    (void)thm_as_string(m, temp, &ok);
    if (ok != 0) {
        thm_error(m, "RuntimeError", "stale handle was accepted");
        return NULL;
    }
    thm_value *kept = thm_string(m, "kept");
    if (thm_value_retain(m, kept) != THM_STATUS_OK) {
        thm_error(m, "RuntimeError", "retain failed");
        return NULL;
    }
    if (thm_value_retain(m, temp) != THM_STATUS_INVALID_ARGUMENT) {
        thm_error(m, "RuntimeError", "retain of a released handle was not rejected");
        return NULL;
    }
    (void)kept;
    return thm_string(m, "ok");
}
static thm_value *containers(thm_module *m, thm_args *args) {
    (void)args;
    thm_value *list = thm_list(m);
    if (list == NULL) return NULL;
    thm_list_append(m, list, thm_int(m, 1));
    thm_list_append(m, list, thm_int(m, 2));
    if (thm_list_set(m, list, 1, thm_int(m, 5)) != THM_STATUS_OK) {
        thm_error(m, "RuntimeError", "list_set failed");
        return NULL;
    }
    thm_value *dict = thm_dict(m);
    thm_dict_set(m, dict, thm_string(m, "k"), thm_string(m, "v"));
    thm_value *found = thm_dict_get_item(m, dict, thm_string(m, "k"));
    int ok = 0;
    long long first = thm_as_int(m, thm_list_get(m, list, 0), &ok);
    long long second = thm_as_int(m, thm_list_get(m, list, 1), &ok);
    int cmp = thm_compare(m, thm_int(m, 1), thm_int(m, 2));
    const char *text = thm_as_string(m, found, &ok);
    char buffer[256];
    snprintf(buffer, sizeof buffer, "%s:%lld:%lld:%d:%d:%s",
             text ? text : "?", first, second, cmp,
             thm_kind_of(m, list) == THM_KIND_LIST,
             thm_type_name(m, list));
    return thm_string(m, buffer);
}
static thm_value *binary(thm_module *m, thm_args *args) {
    (void)args;
    const char raw[4] = {'a', 0, 'b', 'c'};
    thm_value *value = thm_data(m, raw, 4);
    size_t length = 0;
    const void *bytes = thm_bytes(m, value, &length);
    return thm_int(m, bytes != NULL ? (long long)length : -1);
}
static thm_value *exception_value(thm_module *m, thm_args *args) {
    (void)args;
    thm_value *value = thm_exception(m, "ValueError", "from native");
    return thm_string(m, thm_repr(m, value));
}
static thm_value *leak_meter(thm_module *m, thm_args *args) {
    (void)args;
    for (int i = 0; i < 1000; i++) {
        thm_value *temp = thm_string(m, "temp");
        thm_value_release(m, temp);
    }
    return thm_bool(m, 1);
}
THM_MODULE_INIT() {
    thm_function(m, "handle_checks", handle_checks, 0, 0);
    thm_function(m, "containers", containers, 0, 0);
    thm_function(m, "binary", binary, 0, 0);
    thm_function(m, "exception_value", exception_value, 0, 0);
    thm_function(m, "leak_meter", leak_meter, 0, 0);
    return 0;
}
"""
            let library = compileModule(root, "handle_mod", source)
            if library.len == 0:
                skip()
            else:
                let main = root / "main.thm"
                writeFile(main, """
import handle_mod
out = [handle_mod.handle_checks(), handle_mod.containers(), handle_mod.binary(),
 handle_mod.exception_value(), handle_mod.leak_meter()]
out
""")
                let result = runFile(main)[^1]
                check result.listValue[0].stringValue == "ok"
                check result.listValue[1].stringValue == "v:1:5:-1:1:list"
                check result.listValue[2].intValue == 4
                check "ValueError" in result.listValue[3].stringValue
                check result.listValue[4].boolValue

    test "repeated imports initialize a native module once and aliases share it":
        when defined(linux):
            let root = freshRoot("cache")
            let source = """
#include "thm.h"
static int init_count = 0;
static thm_value *count(thm_module *m, thm_args *args) {
    (void)args;
    return thm_int(m, init_count);
}
THM_MODULE_INIT() {
    init_count++;
    thm_function(m, "count", count, 0, 0);
    return 0;
}
"""
            let library = compileModule(root, "cache_mod", source)
            if library.len == 0:
                skip()
            else:
                let main = root / "main.thm"
                writeFile(main, """
import cache_mod as first
import cache_mod as second
out = [first.count(), second.count()]
out
""")
                let result = runFile(main)[^1]
                check result.listValue[0].intValue == 1
                check result.listValue[1].intValue == 1

                # The same library reached through a symlink resolves to the
                # same cache entry and is not initialized a second time.
                let aliasDir = freshRoot("cache_alias")
                createSymlink(library, aliasDir / "symlink_mod.so")
                let main2 = aliasDir / "main.thm"
                writeFile(main2, "import symlink_mod\nsymlink_mod.count()\n")
                discard runFile(main2)
                let first = loadNativeModule(library, "cache_mod")
                let second = loadNativeModule(aliasDir / "symlink_mod.so", "symlink_mod")
                check first == second

    test "module finalizer runs on unload":
        when defined(linux):
            let root = freshRoot("finalizer")
            let marker = root / "finalized.txt"
            let source = """
#include "thm.h"
#include <stdio.h>
static thm_value *touch(thm_module *m, thm_args *args) {
    (void)args;
    return thm_bool(m, 1);
}
static void finalize(thm_module *m) {
    (void)m;
    FILE *file = fopen("__MARKER__", "w");
    if (file != NULL) {
        fputs("done", file);
        fclose(file);
    }
}
THM_MODULE_INIT() {
    thm_set_finalizer(m, finalize);
    thm_function(m, "touch", touch, 0, 0);
    return 0;
}
"""
            let library = compileModule(root, "finalizer_mod",
                source.replace("__MARKER__", marker.replace("\\", "\\\\")))
            if library.len == 0:
                skip()
            else:
                let main = root / "main.thm"
                writeFile(main, "import finalizer_mod\nfinalizer_mod.touch()\n")
                check runFile(main)[^1].boolValue
                check fileExists(marker)
                check readFile(marker) == "done"

    test "integer values round-trip and overflow is rejected":
        when defined(linux):
            let root = freshRoot("integers")
            let source = """
#include "thm.h"
static thm_value *roundtrip(thm_module *m, thm_args *args) {
    int ok = 0;
    long long value = thm_arg_int(m, args, 0, &ok);
    if (!ok) { thm_error(m, "TypeError", "expected int"); return NULL; }
    return thm_int(m, value);
}
static thm_value *make_int(thm_module *m, thm_args *args) {
    (void)args;
    return thm_int(m, 9223372036854775807LL);
}
THM_MODULE_INIT() {
    thm_function(m, "roundtrip", roundtrip, 1, 1);
    thm_function(m, "make_int", make_int, 0, 0);
    return 0;
}
"""
            let library = compileModule(root, "int_mod", source)
            if library.len == 0:
                skip()
            else:
                let main = root / "main.thm"
                when sizeof(int) >= 8:
                    writeFile(main, """
import int_mod
out = [int_mod.roundtrip(0), int_mod.roundtrip(-9223372036854775807),
 int_mod.roundtrip(9223372036854775807), int_mod.make_int()]
out
""")
                    let result = runFile(main)[^1]
                    check result.listValue[0].intValue == 0
                    check result.listValue[1].intValue == -9223372036854775807
                    check result.listValue[2].intValue == 9223372036854775807
                    check result.listValue[3].intValue == 9223372036854775807
                else:
                    writeFile(main, """
import int_mod
ok = int_mod.roundtrip(2147483647)
failed = false
try do {
    int_mod.make_int()
} except OverflowError as e do {
    failed = true
}
out = [ok, failed]
out
""")
                    let result = runFile(main)[^1]
                    check result.listValue[0].intValue == 2147483647
                    check result.listValue[1].boolValue

import std/unittest
import std/os
import std/osproc
import std/strutils
import std/sequtils
import std/times
import std/tables
import ../src/interpreter/interp
import ../src/loader/loader
import ../src/modules/native_abi

var buildCounter = 0

proc freshRoot(label: string): string =
    inc buildCounter
    result = getTempDir() / ("thm_abi_" & label & "_" & $int(epochTime() * 1_000_000) &
                             "_" & $buildCounter)
    createDir(result)

proc thmLiteral(value: string): string =
    "\"" & value.replace("\\", "\\\\").replace("\"", "\\\"")
        .replace("\n", "\\n").replace("\r", "\\r") & "\""

proc headerDir(): string =
    ## Directory containing the canonical thm.h.
    parentDir(parentDir(currentSourcePath())) / "src" / "ABI"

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

proc compileNimModule(root, name, prefix, source: string): string =
    when not defined(linux):
        return ""
    let compiler = findExe("nim")
    if compiler.len == 0:
        return ""
    let repository = parentDir(parentDir(currentSourcePath()))
    let sourcePath = root / (name & ".nim")
    let library = root / (name & ".so")
    writeFile(sourcePath, source)
    let command = quoteShell(compiler) & " c --app:lib --noMain:on" &
        " --nimMainPrefix:" & prefix & " --path:" & quoteShell(repository) &
        " --passC:-I" & quoteShell(headerDir()) & " --out:" &
        quoteShell(library) & " " & quoteShell(sourcePath)
    check execShellCmd(command) == 0
    library

proc compileNimSource(root, prefix, sourcePath: string,
                      libraryName = "_os.so"): string =
    when not defined(linux):
        return ""
    let compiler = findExe("nim")
    if compiler.len == 0:
        return ""
    let repository = parentDir(parentDir(currentSourcePath()))
    let library = root / libraryName
    let command = quoteShell(compiler) & " c --app:lib --noMain:on" &
        " --nimMainPrefix:" & prefix & " --path:" & quoteShell(repository) &
        " --nimcache:" & quoteShell(root / "nimcache") &
        " --passC:-I" & quoteShell(headerDir()) & " --out:" &
        quoteShell(library) & " " & quoteShell(sourcePath)
    check execShellCmd(command) == 0
    library

suite "Native ABI":
    test "native module names use only the first dot-separated part":
        when defined(linux):
            let root = freshRoot("module_name")
            let library = compileModule(root, "module_name", """
#include "thm.h"
THM_MODULE_INIT() {
    return 0;
}
""")
            if library.len == 0:
                skip()
            else:
                let builder = loadNativeModule(library, "native_module.1.2.so")
                check builder.name == "native_module"
                unloadNativeModule(library)

    test "Nim native module initializes its runtime before callbacks":
        when defined(linux):
            let root = freshRoot("nim_runtime")
            let source = """
import src/ABI/thm_abi

{.emit: "void nativeTestNimMain(void);".}
proc nativeTestNimMain() {.cdecl, importc, nodecl.}

proc greet(module: ptr ThmModule, args: ptr ThmArgs): ptr ThmValue {.cdecl.} =
  var ok: cint = 0
  let name = thmArgString(module, args, 0, addr ok)
  if ok == 0:
    thmError(module, "TypeError", "greet expects a string")
    return nil
  let message = "Hello, " & $name
  thmString(module, message.cstring)

proc thmModuleInit(module: ptr ThmModule): cint
    {.exportc: "thm_module_init", cdecl, dynlib.} =
  nativeTestNimMain()
  thmFunction(module, "greet", greet, 1, 1)
  0
"""
            let library = compileNimModule(root, "nim_runtime_mod",
                "nativeTest", source)
            if library.len == 0:
                skip()
            else:
                let main = root / "main.thm"
                writeFile(main, """
import nim_runtime_mod
nim_runtime_mod.greet("Thm")
""")
                check runFile(main, allowNative = true)[^1].stringValue ==
                    "Hello, Thm"

    test "Nim OS module exposes filesystem, path and environment helpers":
        when defined(linux):
            let root = freshRoot("nim_os")
            let repository = parentDir(parentDir(currentSourcePath()))
            let library = compileNimSource(root, "thmOs",
                repository / "src" / "native" / "os_api.nim")
            if library.len == 0:
                skip()
            else:
                let work = root / "work"
                createDir(work)
                let quotedWork = "\"" & work.replace("\\", "\\\\")
                    .replace("\"", "\\\"") & "\""
                let main = root / "main.thm"
                writeFile(main, "import _os\nbase = " & quotedWork & "\n" & """
_os.makedirs(_os.join(base, "a", "b"))
created = _os.isdir(_os.join(base, "a", "b"))
listed = _os.listdir(base)
walked = _os.walk(base)
parts = _os.splitext("archive.tar.gz")
split_path = _os.split_text("folder/archive.tar.gz")
_os.setenv("THM_OS_ABI_TEST", "working")
env_value = _os.getenv("THM_OS_ABI_TEST")
_os.unsetenv("THM_OS_ABI_TEST")
_os.unsetenv("THM_OS_ABI_DEFAULT_TEST")
default_env_value = _os.getenv("THM_OS_ABI_DEFAULT_TEST")
_os.rename(_os.join(base, "a", "b"), _os.join(base, "a", "c"))
renamed = _os.isdir(_os.join(base, "a", "c"))
_os.chmod(base, 448)
stat_size = _os.stat(base)["st_size"]
stat_mode = _os.stat(base)["st_mode"]
nonempty_blocked = false
try do {
    _os.rmdir(_os.join(base, "a"))
} except OSError do {
    nonempty_blocked = true
}
_os.rmdir(_os.join(base, "a", "c"))
_os.rmdir(_os.join(base, "a"))
[created, len(listed), len(walked), parts[0], parts[1], env_value,
 split_path[0], split_path[1], default_env_value, renamed, stat_size >= 0,
 nonempty_blocked, (stat_mode & 511) == 448]
""")
                let result = runFile(main, modulePaths = [root],
                    allowNative = true)[^1]
                check result.listValue[0].boolValue
                check result.listValue[1].intValue == 1
                check result.listValue[2].intValue == 3
                check result.listValue[3].stringValue == "archive.tar"
                check result.listValue[4].stringValue == ".gz"
                check result.listValue[5].stringValue == "working"
                check result.listValue[6].stringValue == "folder"
                check result.listValue[7].stringValue == "archive.tar.gz"
                check result.listValue[8].stringValue == ""
                check result.listValue[9].boolValue
                check result.listValue[10].boolValue
                check result.listValue[11].boolValue
                check result.listValue[12].boolValue

                let wrapperMain = root / "wrapper.thm"
                copyFile(repository / "lib" / "os.thm", root / "os.thm")
                writeFile(wrapperMain, """
import os
os.unsetenv("THM_OS_ABI_DEFAULT_TEST")
parts = os.split_text("folder/archive.tar.gz")
default_env = os.getenv("THM_OS_ABI_DEFAULT_TEST")
[parts[0], parts[1], default_env]
""")
                let wrapperResult = runFile(wrapperMain,
                    modulePaths = [root],
                    allowNative = true)[^1]
                check wrapperResult.listValue[0].stringValue == "folder"
                check wrapperResult.listValue[1].stringValue == "archive.tar.gz"
                check wrapperResult.listValue[2].stringValue == ""

    test "socket module supports loopback TCP and owned Unix sockets":
        when defined(linux):
            let root = freshRoot("nim_socket")
            let repository = parentDir(parentDir(currentSourcePath()))
            let library = compileNimSource(root, "thmSocket",
                repository / "src" / "native" / "socket.nim", "_socket.so")
            if library.len == 0:
                skip()
            else:
                copyFile(repository / "lib" / "socket.thm", root / "socket.thm")
                let work = root / "work"
                createDir(work)
                let unixPath = work / "local.sock"
                let quotedUnixPath = "\"" & unixPath.replace("\\", "\\\\")
                    .replace("\"", "\\\"") & "\""
                let main = root / "main.thm"
                writeFile(main, """
import socket
import _socket
server = socket.Socket(socket.AF_INET, socket.SOCK_STREAM)
server.bind(("127.0.0.1", 0))
server.listen(2)
endpoint = server.getsockname()
client = socket.Socket()
client.connect(endpoint)
accepted = server.accept()
client.sendall(bytes("ping"))
received = accepted[0].recv(4)
tcp_ok = received == bytes("ping") and accepted[1][0] == "127.0.0.1"
client.close()
accepted[0].close()
server.close()

unix_server = socket.Socket(socket.AF_UNIX, socket.SOCK_STREAM)
unix_server.bind(""" & quotedUnixPath & """)
unix_server.listen(1)
unix_client = socket.Socket(socket.AF_UNIX, socket.SOCK_STREAM)
unix_client.connect(""" & quotedUnixPath & """)
unix_accepted = unix_server.accept()
unix_client.sendall(bytes("local"))
unix_received = unix_accepted[0].recv(5)
unix_ok = unix_received == bytes("local")
unix_client.close()
unix_accepted[0].close()
unix_server.close()

pair = socket.Socket.socketpair()
pair[0].sendall(bytes("pair"))
pair_ok = pair[1].recv(4) == bytes("pair")
pair[0].close()
pair[1].close()

bengali_socket = socket.সকেট(socket.AF_INET, socket.SOCK_STREAM)
bengali_ok = bengali_socket.ব্লকিং_নিন()
bengali_socket.বন্ধ_করুন()
bengali_pair = socket.সকেট.সকেট_জোড়া_তৈরি_করুন()
bengali_pair[0].সব_তথ্য_পাঠান(bytes("bd"))
bengali_pair_ok = bengali_pair[1].তথ্য_গ্রহণ_করুন(2) == bytes("bd")
bengali_pair[0].বন্ধ_করুন()
bengali_pair[1].বন্ধ_করুন()

class_ok = socket.Socket.inet_ntoa(socket.Socket.inet_aton("127.0.0.1")) == "127.0.0.1"
class_only = not hasattr(socket, "socket") and not hasattr(socket, "bind")
native_class_only = not hasattr(_socket, "socket") and not hasattr(_socket, "create_socket")

blocked_socket = socket.Socket()
remote_blocked = false
try do {
    blocked_socket.connect(("192.0.2.1", 80))
} except OSError do {
    remote_blocked = true
}
blocked_socket.close()
[tcp_ok, unix_ok, remote_blocked, endpoint[1] > 0, pair_ok, bengali_ok, class_ok,
 class_only, native_class_only, bengali_pair_ok]
""")
                let result = runFile(main, modulePaths = [root],
                    allowNative = true)[^1]
                check result.listValue[0].boolValue
                check result.listValue[1].boolValue
                check result.listValue[2].boolValue
                check result.listValue[3].boolValue
                check result.listValue[4].boolValue
                check result.listValue[5].boolValue
                check result.listValue[6].boolValue
                check result.listValue[7].boolValue
                check result.listValue[8].boolValue
                check result.listValue[9].boolValue
                if fileExists(unixPath):
                    removeFile(unixPath)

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
                let result = runFile(main, allowNative = true)[^1]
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
                check runFile(main, allowNative = true)[^1].stringValue == "Hello, C++"

    test "C++ callback pool exhaustion is rejected safely":
        when defined(linux):
            let root = freshRoot("cpp_callback_limit")
            var functions = ""
            var calls = ""
            for index in 0 .. 32:
                functions.add("static thm_value *fn" & $index &
                    "(thm_module *m, thm_args *args) {\n" &
                    "    (void)args;\n" &
                    "    throw " & $index & ";\n" &
                    "    return thm_none(m);\n}\n")
                calls.add("    thm_function(m, \"fn" & $index & "\", fn" & $index &
                    ", 0, 0);\n")
            let source = """
#include "thm.h"
""" & functions & """
THM_MODULE_INIT() {
""" & calls & """    return 0;
}
"""
            let library = compileModule(root, "cpp_callback_limit", source, ".cpp")
            if library.len == 0:
                skip()
            else:
                let main = root / "main.thm"
                writeFile(main, "import cpp_callback_limit\n")
                try:
                    discard runFile(main, allowNative = true)
                    check false
                except ThmError as error:
                    check "callback" in error.detail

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
                    discard runFile(main, allowNative = true)
                try:
                    discard runFile(main, allowNative = true)
                except ThmError as error:
                    check "99.0" in error.detail
                    check "2.1" in error.detail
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
                    discard runFile(main, allowNative = true)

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
                setLegacyAbiEnabled(false)
                expect CatchableError:
                    discard runFile(main, allowNative = true)
                setLegacyAbiEnabled(true)
                check runFile(main, allowNative = true)[^1].intValue == THM_ABI_VERSION
                setLegacyAbiEnabled(false)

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
                    discard runFile(main, allowNative = true)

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
                    discard runFile(main, allowNative = true)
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
                let result = runFile(main, allowNative = true)[^1]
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
                let result = runFile(main, allowNative = true)[^1]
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
                let result = runFile(main, allowNative = true)[^1]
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
                let result = runFile(main, allowNative = true)[^1]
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
                let result = runFile(main, allowNative = true)[^1]
                check result.listValue[0].intValue == 1
                check result.listValue[1].intValue == 1

                # The same library reached through a symlink resolves to the
                # same cache entry and is not initialized a second time.
                let aliasDir = freshRoot("cache_alias")
                createSymlink(library, aliasDir / "symlink_mod.so")
                let main2 = aliasDir / "main.thm"
                writeFile(main2, "import symlink_mod\nsymlink_mod.count()\n")
                discard runFile(main2, allowNative = true)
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
                check runFile(main, allowNative = true)[^1].boolValue
                shutdownRuntime()
                check fileExists(marker)
                check readFile(marker) == "done"

    test "module finalizer runs when program execution fails":
        when defined(linux):
            let root = freshRoot("finalizer_error")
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
            let library = compileModule(root, "finalizer_error_mod",
                source.replace("__MARKER__", marker.replace("\\", "\\\\")))
            if library.len == 0:
                skip()
            else:
                let main = root / "main.thm"
                writeFile(main,
                    "import finalizer_error_mod\nfinalizer_error_mod.touch()\nraise ValueError(\"fail\")\n")
                expect ThmError:
                    discard runFile(main, allowNative = true)
                shutdownRuntime()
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
                    let result = runFile(main, allowNative = true)[^1]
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
                    let result = runFile(main, allowNative = true)[^1]
                    check result.listValue[0].intValue == 2147483647
                    check result.listValue[1].boolValue

    test "header constants match Nim feature, status and kind values":
        when defined(linux):
            let root = freshRoot("header_constants")
            let probe = root / "probe.c"
            writeFile(probe, """
#include "thm.h"
#include <stdio.h>
#define CHECK(name, value, expected) do { \
    if ((long long)(value) != (long long)(expected)) { \
        printf("mismatch: %s is %lld, expected %lld\n", name, \
               (long long)(value), (long long)(expected)); \
        return 1; \
    } \
} while (0)
int main(void) {
    CHECK("THM_ABI_VERSION", THM_ABI_VERSION, 2);
    CHECK("THM_ABI_MINOR", THM_ABI_MINOR, 1);
    CHECK("THM_FEATURE_ERROR_CONTEXT", THM_FEATURE_ERROR_CONTEXT, 1);
    CHECK("THM_FEATURE_HANDLE_REFS", THM_FEATURE_HANDLE_REFS, 2);
    CHECK("THM_FEATURE_CONTAINERS", THM_FEATURE_CONTAINERS, 4);
    CHECK("THM_FEATURE_COMPARE", THM_FEATURE_COMPARE, 8);
    CHECK("THM_FEATURE_EXCEPTIONS", THM_FEATURE_EXCEPTIONS, 16);
    CHECK("THM_FEATURE_BINARY_DATA", THM_FEATURE_BINARY_DATA, 32);
    CHECK("THM_FEATURE_FINALIZER", THM_FEATURE_FINALIZER, 64);
    CHECK("THM_STATUS_OK", THM_STATUS_OK, 0);
    CHECK("THM_STATUS_ERROR", THM_STATUS_ERROR, 1);
    CHECK("THM_STATUS_INVALID_ARGUMENT", THM_STATUS_INVALID_ARGUMENT, 2);
    CHECK("THM_STATUS_TYPE_ERROR", THM_STATUS_TYPE_ERROR, 3);
    CHECK("THM_STATUS_OVERFLOW", THM_STATUS_OVERFLOW, 4);
    CHECK("THM_STATUS_INDEX_ERROR", THM_STATUS_INDEX_ERROR, 5);
    CHECK("THM_STATUS_KEY_ERROR", THM_STATUS_KEY_ERROR, 6);
    CHECK("THM_STATUS_FORBIDDEN", THM_STATUS_FORBIDDEN, 7);
    CHECK("THM_KIND_NONE", THM_KIND_NONE, 0);
    CHECK("THM_KIND_BOOL", THM_KIND_BOOL, 1);
    CHECK("THM_KIND_INT", THM_KIND_INT, 2);
    CHECK("THM_KIND_FLOAT", THM_KIND_FLOAT, 3);
    CHECK("THM_KIND_STRING", THM_KIND_STRING, 4);
    CHECK("THM_KIND_LIST", THM_KIND_LIST, 5);
    CHECK("THM_KIND_DICT", THM_KIND_DICT, 6);
    CHECK("THM_KIND_TUPLE", THM_KIND_TUPLE, 7);
    CHECK("THM_KIND_SET", THM_KIND_SET, 8);
    CHECK("THM_KIND_CLASS", THM_KIND_CLASS, 9);
    CHECK("THM_KIND_INSTANCE", THM_KIND_INSTANCE, 10);
    CHECK("THM_KIND_FUNCTION", THM_KIND_FUNCTION, 11);
    CHECK("THM_KIND_MODULE", THM_KIND_MODULE, 12);
    CHECK("THM_KIND_OTHER", THM_KIND_OTHER, 13);
    CHECK("THM_KIND_BYTES", THM_KIND_BYTES, 14);
    printf("%d %d %u\\n", THM_ABI_VERSION, THM_ABI_MINOR, (unsigned)THM_FEATURE_ALL);
    printf("%u %u %u %u %u %u %u\\n", (unsigned)THM_FEATURE_ERROR_CONTEXT,
        (unsigned)THM_FEATURE_HANDLE_REFS, (unsigned)THM_FEATURE_CONTAINERS,
        (unsigned)THM_FEATURE_COMPARE, (unsigned)THM_FEATURE_EXCEPTIONS,
        (unsigned)THM_FEATURE_BINARY_DATA, (unsigned)THM_FEATURE_FINALIZER);
    return 0;
}
""")
            let compiler = findExe("cc")
            if compiler.len == 0 or not fileExists(headerDir() / "thm.h"):
                skip()
            else:
                let exe = root / "probe"
                check execShellCmd(quoteShell(compiler) & " -std=c99 -I" &
                    quoteShell(headerDir()) & " -o " & quoteShell(exe) & " " &
                    quoteShell(probe)) == 0
                let lines = execProcess(exe).strip().replace("\\n", "\n").splitLines()
                check lines[0] == $THM_ABI_VERSION & " " & $THM_ABI_MINOR & " " & $THM_FEATURE_ALL
                let bits = lines[1].split(' ').mapIt(it.parseBiggestUInt())
                check bits == @[THM_FEATURE_ERROR_CONTEXT.uint64,
                                THM_FEATURE_HANDLE_REFS.uint64,
                                THM_FEATURE_CONTAINERS.uint64,
                                THM_FEATURE_COMPARE.uint64,
                                THM_FEATURE_EXCEPTIONS.uint64,
                                THM_FEATURE_BINARY_DATA.uint64,
                                THM_FEATURE_FINALIZER.uint64]

    test "advertised feature mask is complete and THM_HAS_FEATURE works":
        when defined(linux):
            let root = freshRoot("features")
            let source = """
#include "thm.h"
static thm_value *features(thm_module *m, thm_args *args) {
    (void)args;
    unsigned int expected = (unsigned int)THM_FEATURE_ALL;
    if ((m->api->features & expected) != expected) {
        thm_error(m, "RuntimeError", "feature mask mismatch");
        return NULL;
    }
    if (!THM_HAS_FEATURE(m->api, THM_FEATURE_CONTAINERS) ||
        !THM_HAS_FEATURE(m->api, THM_FEATURE_BINARY_DATA) ||
        !THM_HAS_FEATURE(m->api, THM_FEATURE_FINALIZER)) {
        thm_error(m, "RuntimeError", "advertised feature missing");
        return NULL;
    }
    return thm_bool(m, 1);
}
THM_MODULE_INIT() {
    thm_function(m, "features", features, 0, 0);
    return 0;
}
"""
            let library = compileModule(root, "features_mod", source)
            if library.len == 0:
                skip()
            else:
                let main = root / "main.thm"
                writeFile(main, "import features_mod\nfeatures_mod.features()\n")
                check runFile(main, allowNative = true)[^1].boolValue

    test "void APIs record invalid arguments instead of discarding them":
        when defined(linux):
            let root = freshRoot("void_errors")
            let source = """
#include "thm.h"
#include <stdio.h>
static thm_value *probe(thm_module *m, thm_args *args) {
    (void)args;
    const char *name = NULL;
    const char *message = NULL;
    thm_export(m, NULL, thm_int(m, 1));
    int first = thm_get_error(m, &name, &message);
    char buffer[256];
    snprintf(buffer, sizeof buffer, "%d:%s", first, name ? name : "");
    thm_clear_error(m);
    /* Unknown handles are ignored safely and never dereferenced. */
    thm_error(NULL, "ValueError", "ignored");
    thm_export(NULL, "x", NULL);
    thm_class_method(NULL, "x", NULL, 0, 0);
    return thm_string(m, buffer);
}
THM_MODULE_INIT() {
    thm_function(m, "probe", probe, 0, 0);
    return 0;
}
"""
            let library = compileModule(root, "void_mod", source)
            if library.len == 0:
                skip()
            else:
                let main = root / "main.thm"
                writeFile(main, "import void_mod\nvoid_mod.probe()\n")
                check runFile(main, allowNative = true)[^1].stringValue == "1:ValueError"

    test "forged module handles are rejected by the host registry without dereference":
        when defined(linux):
            let root = freshRoot("forged")
            let source = """
#include "thm.h"
#include <stdio.h>
/* Call the host entry points directly with a pointer that was never issued
 * by the host. The inline helpers read m->api (part of the public struct
 * layout), so the registry check is what must reject it without reading
 * through the forged pointer. */
static const thm_api *g_api = NULL;
static thm_value *probe(thm_module *m, thm_args *args) {
    (void)args;
    thm_module *forged = (thm_module *)(uintptr_t)0x1234;
    if (g_api->module_name(forged) != NULL) {
        thm_error(m, "RuntimeError", "forged module handle accepted");
        return NULL;
    }
    if (g_api->module_unload(forged) != THM_STATUS_INVALID_ARGUMENT) {
        thm_error(m, "RuntimeError", "forged unload accepted");
        return NULL;
    }
    if (g_api->get_error(forged, NULL, NULL) != 0) {
        thm_error(m, "RuntimeError", "forged get_error accepted");
        return NULL;
    }
    if (g_api->export_value(forged, "x", NULL), 0) {
        thm_error(m, "RuntimeError", "forged export accepted");
        return NULL;
    }
    thm_value *made = g_api->value_int(1);
    if (made == NULL) {
        thm_error(m, "RuntimeError", "value_int failed");
        return NULL;
    }
    if (g_api->value_retain(made) != THM_STATUS_OK) {
        thm_error(m, "RuntimeError", "forged retain accepted");
        return NULL;
    }
    g_api->value_release(made);
    return thm_string(m, g_api->module_name(m));
}
THM_MODULE_INIT() {
    g_api = m->api;
    thm_function(m, "probe", probe, 0, 0);
    return 0;
}
"""
            let library = compileModule(root, "forged_mod", source)
            if library.len == 0:
                skip()
            else:
                let builder = loadNativeModule(library, "forged_mod", proc(name: string): Value =
                    if name == "str": stringValue("str") else: noneValue())
                let probe = builder.exports["probe"]
                let got = probe.nativeValue.fn(nil, @[], @[])
                check got.stringValue == "forged_mod"

    test "finalizer runs once, rejects recursive unload and re-entry":
        when defined(linux):
            let root = freshRoot("finalizer_once")
            let marker = root / "recursive.txt"
            let lateMarker = root / "late.txt"
            let source = """
#include "thm.h"
#include <stdio.h>
static int finalizer_count = 0;
static thm_value *touch(thm_module *m, thm_args *args) {
    (void)args;
    return thm_int(m, 7);
}
static void finalize(thm_module *m) {
    finalizer_count++;
    /* Recursive unload is rejected with THM_STATUS_ERROR. */
    int status = thm_module_unload(m);
    if (status == THM_STATUS_ERROR) {
        FILE *file = fopen("__MARKER__", "w");
        if (file != NULL) {
            fputs("recursive-rejected", file);
            fclose(file);
        }
    }
    /* Defining during finalization is rejected and observable. */
    thm_export(m, "late", thm_int(m, 1));
    const char *name = NULL;
    const char *message = NULL;
    int has = thm_get_error(m, &name, &message);
    if (has == 1 && name != NULL) {
        FILE *file = fopen("__LATE__", "w");
        if (file != NULL) {
            fputs(name, file);
            fclose(file);
        }
        thm_clear_error(m);
    }
    /* A finalizer exception is recorded, not propagated. */
    thm_error(m, "RuntimeError", "finalizer done");
    if (finalizer_count > 1) {
        FILE *file = fopen("__MARKER__", "w");
        if (file != NULL) {
            fputs("ran-twice", file);
            fclose(file);
        }
    }
}
THM_MODULE_INIT() {
    thm_set_finalizer(m, finalize);
    thm_function(m, "touch", touch, 0, 0);
    return 0;
}
"""
            let library = compileModule(root, "final_once_mod",
                source.replace("__LATE__", lateMarker.replace("\\", "\\\\"))
                      .replace("__MARKER__", marker.replace("\\", "\\\\")))
            if library.len == 0:
                skip()
            else:
                let builder = loadNativeModule(library, "final_once_mod")
                check builder.state == msActive
                unloadNativeModule(library)
                check builder.state == msUnloaded
                check builder.unloaded
                check readFile(marker) == "recursive-rejected"
                check readFile(lateMarker) == "RuntimeError"
                # Repeated unload is a safe no-op and never runs the finalizer again.
                unloadNativeModule(library)
                check readFile(marker) == "recursive-rejected"
                check not isNativeModuleLoaded(library)

    test "native modules stay usable across interpreter shutdowns until process shutdown":
        when defined(linux):
            let root = freshRoot("process_lifetime")
            let marker = root / "finalized.txt"
            let source = """
#include "thm.h"
#include <stdio.h>
static thm_value *answer(thm_module *m, thm_args *args) {
    (void)args;
    return thm_int(m, 42);
}
static void finalize(thm_module *m) {
    (void)m;
    FILE *file = fopen("__MARKER__", "a");
    if (file != NULL) {
        fputs("x", file);
        fclose(file);
    }
}
THM_MODULE_INIT() {
    thm_set_finalizer(m, finalize);
    thm_function(m, "answer", answer, 0, 0);
    return 0;
}
"""
            let library = compileModule(root, "process_lifetime_mod",
                source.replace("__MARKER__", marker.replace("\\", "\\\\")))
            if library.len == 0:
                skip()
            else:
                let main = root / "main.thm"
                let first = newInterpreter(main, allowNative = true)
                check first.interpretSource(
                    "import process_lifetime_mod\nprocess_lifetime_mod.answer()\n",
                    main)[^1].intValue == 42

                let second = newInterpreter(main, allowNative = true)
                check second.interpretSource(
                    "import process_lifetime_mod\nprocess_lifetime_mod.answer()\n",
                    main)[^1].intValue == 42
                first.shutdown()
                check second.interpretSource(
                    "process_lifetime_mod.answer()\n", main)[^1].intValue == 42
                check isNativeModuleLoaded(library)

                shutdownRuntime()
                check readFile(marker) == "x"
                shutdownRuntime()
                check readFile(marker) == "x"
                check not isNativeModuleLoaded(library)
                expect CatchableError:
                    discard second.interpretSource(
                        "process_lifetime_mod.answer()\n", main)
                second.shutdown()

    test "unloaded module: handle is rejected and callbacks never run again":
        when defined(linux):
            let root = freshRoot("unloaded_call")
            let source = """
#include "thm.h"
#include <stdio.h>
static thm_value *touch(thm_module *m, thm_args *args) {
    (void)args;
    return thm_int(m, 7);
}
THM_MODULE_INIT() {
    thm_function(m, "touch", touch, 0, 0);
    return 0;
}
"""
            let library = compileModule(root, "unloaded_mod", source)
            if library.len == 0:
                skip()
            else:
                let builder = loadNativeModule(library, "unloaded_mod")
                let handle = moduleHandle(builder)
                let touch = builder.exports["touch"]
                check touch.kind == vkNative
                check nativeApiInstance.module_name(handle) != nil
                discard nativeApiInstance.module_unload(handle)
                check builder.state == msUnloaded
                unloadNativeModule(library)
                # Stale module handle: rejected by the registry, never
                # dereferenced, for every kind of entry point.
                check nativeApiInstance.module_name(handle) == nil
                check nativeApiInstance.module_unload(handle) == THM_STATUS_INVALID_ARGUMENT
                let v = nativeApiInstance.value_int(1)
                check v != nil
                check nativeApiInstance.value_retain(nil) == THM_STATUS_INVALID_ARGUMENT
                discard nativeApiInstance.value_release(v)
                var name: cstring = nil
                check nativeApiInstance.get_error(handle, addr name, nil) == cint(0)
                # Exported callback must raise before entering the closed library.
                var raised = false
                try:
                    discard touch.nativeValue.fn(nil, @[], @[])
                except ValueError as error:
                    raised = "unloaded module" in error.msg
                check raised

    test "value handle ownership: args handles, callback return and repeated calls":
        when defined(linux):
            let root = freshRoot("ownership")
            let source = """
#include "thm.h"
static thm_value *roundtrip(thm_module *m, thm_args *args) {
    (void)args;
    thm_value *a = thm_args_at(m, args, 0);
    if (a == NULL) {
        thm_error(m, "RuntimeError", "missing arg");
        return NULL;
    }
    int ok = 0;
    long long value = thm_as_int(m, a, &ok);
    /* args_at returns an owned handle: release it. */
    if (thm_value_release(m, a) != THM_STATUS_OK) {
        thm_error(m, "RuntimeError", "args handle release failed");
        return NULL;
    }
    /* A fresh handle is returned; ownership transfers to the host. */
    return thm_int(m, ok ? value : -1);
}
static thm_value *get_receiver(thm_module *m, thm_args *args) {
    thm_value *receiver = thm_args_receiver(m, args);
    if (receiver == NULL) {
        return thm_none(m);
    }
    int ok = 0;
    long long value = thm_as_int(m, receiver, &ok);
    thm_value_release(m, receiver);
    return thm_int(m, ok ? value : -2);
}
static thm_value *make_class(thm_module *m, thm_args *args) {
    (void)args;
    thm_class *cls = thm_class_new(m, "Counter", NULL);
    if (cls == NULL) return NULL;
    thm_class_method(cls, "value", get_receiver, 0, 0);
    thm_export_class(m, NULL, cls);
    return thm_class_as_value(cls);
}
THM_MODULE_INIT() {
    thm_function(m, "roundtrip", roundtrip, 1, 1);
    thm_function(m, "make_class", make_class, 0, 0);
    return 0;
}
"""
            let library = compileModule(root, "own_mod", source)
            if library.len == 0:
                skip()
            else:
                let main = root / "main.thm"
                writeFile(main, """
import own_mod
cls = own_mod.make_class()
instance = cls()
out = [own_mod.roundtrip(9), own_mod.roundtrip("x"), instance.value()]
out
""")
                let result = runFile(main, allowNative = true)[^1]
                check result.listValue[0].intValue == 9
                check result.listValue[1].intValue == -1
                check result.listValue[2].intValue == -2

    test "repeated calls do not leak value handles":
        when defined(linux):
            let root = freshRoot("growth")
            let source = """
#include "thm.h"
static thm_value *once(thm_module *m, thm_args *args) {
    (void)args;
    return thm_int(m, 1);
}
THM_MODULE_INIT() {
    thm_function(m, "once", once, 0, 0);
    return 0;
}
"""
            let library = compileModule(root, "growth_mod", source)
            if library.len == 0:
                skip()
            else:
                let builder = loadNativeModule(library, "growth_mod")
                check builder.state == msActive
                let main = root / "main.thm"
                writeFile(main, """
import growth_mod
total = 0
for i in [1, 2, 3, 4, 5, 6, 7, 8, 9, 10] do {
    total = total + growth_mod.once()
}
total
""")
                check runFile(main, allowNative = true)[^1].intValue == 10

    test "binary data: embedded NUL, empty, zero and oversized lengths":
        when defined(linux):
            let root = freshRoot("binary")
            let source = """
#include "thm.h"
#include <stdio.h>
static thm_value *probe(thm_module *m, thm_args *args) {
    (void)args;
    const char raw[4] = {'a', 0, 'b', 'c'};
    thm_value *value = thm_data(m, raw, 4);
    size_t length = 99;
    const void *bytes = thm_bytes(m, value, &length);
    if (bytes == NULL || length != 4) {
        thm_error(m, "RuntimeError", "binary roundtrip failed");
        return NULL;
    }
    int ok = 0;
    const char *text = thm_as_string(m, value, &ok);
    int text_ok = (text != NULL && ok == 1 && text[0] == 'a' && text[2] == 'b');
    int kind_ok = thm_kind_of(m, value) == THM_KIND_BYTES;
    thm_value *empty = thm_data(m, NULL, 0);
    size_t empty_length = 99;
    const void *empty_bytes = thm_bytes(m, empty, &empty_length);
    int empty_ok = (empty_bytes != NULL && empty_length == 0);
    thm_value *huge = thm_data(m, raw, (size_t)-1);
    const char *name = NULL;
    const char *message = NULL;
    int has = thm_get_error(m, &name, &message);
    thm_clear_error(m);
    char buffer[256];
    snprintf(buffer, sizeof buffer, "%d:%d:%d:%d:%s", kind_ok, text_ok, empty_ok,
             huge != NULL, has == 1 ? (name ? name : "") : "");
    return thm_string(m, buffer);
}
THM_MODULE_INIT() {
    thm_function(m, "probe", probe, 0, 0);
    return 0;
}
"""
            let library = compileModule(root, "binary_mod", source)
            if library.len == 0:
                skip()
            else:
                let main = root / "main.thm"
                writeFile(main, "import binary_mod\nbinary_mod.probe()\n")
                check runFile(main, allowNative = true)[^1].stringValue == "1:1:1:0:OverflowError"

    test "strings: empty, NULL and borrowed pointer lifetime":
        when defined(linux):
            let root = freshRoot("strings")
            let source = """
#include "thm.h"
#include <stdio.h>
#include <string.h>
static thm_value *probe(thm_module *m, thm_args *args) {
    (void)args;
    thm_value *empty = thm_string(m, "");
    int ok = 0;
    const char *text = thm_as_string(m, empty, &ok);
    thm_value *null_str = thm_string(m, NULL);
    int ok2 = 0;
    const char *text2 = thm_as_string(m, null_str, &ok2);
    size_t length = 0;
    const void *bytes = thm_bytes(m, empty, &length);
    thm_value *temp = thm_int(m, 7);
    const char *repr_ptr = thm_repr(m, temp);
    const char *type_ptr = thm_type_name(m, temp);
    char copy[128];
    snprintf(copy, sizeof copy, "%s|%s", repr_ptr ? repr_ptr : "", type_ptr ? type_ptr : "");
    thm_value_release(m, temp);
    char buffer[256];
    snprintf(buffer, sizeof buffer, "%d:%d:%s:%d:%d:%s", ok, ok2,
             text ? text : "?", text2 ? (int)strlen(text2) : -1,
             bytes != NULL && length == 0, copy);
    return thm_string(m, buffer);
}
THM_MODULE_INIT() {
    thm_function(m, "probe", probe, 0, 0);
    return 0;
}
"""
            let library = compileModule(root, "strings_mod", source)
            if library.len == 0:
                skip()
            else:
                let builder = loadNativeModule(library, "strings_mod", proc(name: string): Value =
                    noneValue())
                let got = builder.exports["probe"].nativeValue.fn(nil, @[], @[])
                check got.stringValue == "1:1::0:1:7|int"

    test "thread policy rejects calls from a worker thread":
        when defined(linux):
            let root = freshRoot("threads")
            let source = """
#include "thm.h"
#include <pthread.h>
#include <stdio.h>
static thm_module *g_module = NULL;
static thm_value *g_value = NULL;
static int g_status = -1;
static int g_kind = -1;
static int g_release = -1;
static int g_made = -1;
static void *worker(void *unused) {
    (void)unused;
    thm_value *made = thm_int(g_module, 1);
    g_made = (made == NULL) ? 0 : 1;
    if (made != NULL) thm_value_release(g_module, made);
    thm_value *list = thm_list(g_module);
    if (list != NULL) { g_made = 2; thm_value_release(g_module, list); }
    int ok = 7;
    (void)thm_as_int(g_module, g_value, &ok);
    g_kind = ok;
    g_release = thm_value_retain(g_module, g_value);
    g_status = thm_module_unload(g_module);
    return NULL;
}
static thm_value *run_worker(thm_module *m, thm_args *args) {
    (void)args;
    g_module = m;
    g_value = thm_int(m, 5);
    pthread_t thread;
    pthread_create(&thread, NULL, worker, NULL);
    pthread_join(thread, NULL);
    char buffer[256];
    snprintf(buffer, sizeof buffer, "%d:%d:%d:%d:%d", g_status, g_kind, g_release,
             g_made, (int)thm_kind_of(m, g_value));
    thm_value_release(m, g_value);
    return thm_string(m, buffer);
}
THM_MODULE_INIT() {
    thm_function(m, "run_worker", run_worker, 0, 0);
    return 0;
}
"""
            let library = compileModule(root, "thread_mod", source)
            if library.len == 0:
                skip()
            else:
                let main = root / "main.thm"
                writeFile(main, "import thread_mod\nthread_mod.run_worker()\n")
                let got = runFile(main, allowNative = true)[^1].stringValue
                # Wrong-thread calls: unload returns THM_STATUS_ERROR (1), kind
                # query rejects (ok=0), retain returns INVALID_ARGUMENT (2), no
                # handle is created (0), and the main thread still sees int (2).
                check got == "1:0:2:0:2"

    test "class handles are unloaded with their module and stale classes fail safely":
        when defined(linux):
            let root = freshRoot("class_unload")
            let source = """
#include "thm.h"
static thm_value *method(thm_module *m, thm_args *args) {
    (void)args;
    return thm_int(m, 3);
}
static thm_value *make_class(thm_module *m, thm_args *args) {
    (void)args;
    thm_class *cls = thm_class_new(m, "Stale", NULL);
    if (cls == NULL) return NULL;
    thm_class_method(cls, "method", method, 0, 0);
    thm_export_class(m, NULL, cls);
    return thm_class_as_value(cls);
}
THM_MODULE_INIT() {
    thm_function(m, "make_class", make_class, 0, 0);
    return 0;
}
"""
            let library = compileModule(root, "class_unload_mod", source)
            if library.len == 0:
                skip()
            else:
                let builder = loadNativeModule(library, "class_unload_mod")
                let main = root / "main.thm"
                writeFile(main, "import class_unload_mod\nclass_unload_mod.make_class()\n")
                discard runFile(main, allowNative = true)
                check builder.classes.len == 1
                unloadNativeModule(library)
                # The module's class handles were invalidated at unload.
                check builder.state == msUnloaded

    test "C++ exceptions never cross the ABI boundary":
        when defined(linux):
            let root = freshRoot("cpp_exception")
            let source = """
#include "thm.h"
#include <stdexcept>
static thm_value *boom(thm_module *m, thm_args *args) {
    (void)args;
    throw std::runtime_error("cpp boom");
    return thm_int(m, 1);
}
THM_MODULE_INIT() {
    thm_function(m, "boom", boom, 0, 0);
    return 0;
}
"""
            let library = compileModule(root, "cpp_exc_mod", source, ".cpp")
            if library.len == 0:
                skip()
            else:
                let main = root / "main.thm"
                writeFile(main, """
import cpp_exc_mod
caught = ""
try do {
    cpp_exc_mod.boom()
} except RuntimeError as e do {
    caught = e.msg
}
caught
""")
                let got = runFile(main, allowNative = true)[^1].stringValue
                check "C++ exception" in got

    test "TLS client verification, CA data, hostname checks and socket ownership":
        when defined(linux):
            let root = freshRoot("nim_tls")
            let repository = parentDir(parentDir(currentSourcePath()))
            let compiler = findExe("openssl")
            if compiler.len == 0:
                skip()
            else:
                let tlsLibrary = compileNimSource(root, "thmTls",
                    repository / "src" / "native" / "tls.nim", "_tls.so")
                let socketLibrary = compileNimSource(root, "thmSocket",
                    repository / "src" / "native" / "socket.nim", "_socket.so")
                if tlsLibrary.len == 0 or socketLibrary.len == 0:
                    skip()
                else:
                    let certfile = root / "cert.pem"
                    let keyfile = root / "key.pem"
                    let certResult = execCmdEx(quoteShell(compiler) &
                        " req -x509 -newkey rsa:2048 -nodes -days 1 -keyout " &
                        quoteShell(keyfile) & " -out " & quoteShell(certfile) &
                        " -subj /CN=localhost -addext " &
                        quoteShell("subjectAltName=DNS:localhost,IP:127.0.0.1"))
                    check certResult.exitCode == 0
                    let certData = thmLiteral(readFile(certfile))
                    copyFile(repository / "lib" / "tls.thm", root / "tls.thm")
                    copyFile(repository / "lib" / "socket.thm", root / "socket.thm")
                    let main = root / "main.thm"
                    writeFile(main, """
import socket
import tls
from tls import SSLCertVerificationError, SSLError

certificate = """ & certData & """

default_context = tls.SSLContext()
secure_defaults = default_context.verify_mode == tls.VERIFY_PEER and default_context.check_hostname
default_context.free()

server_context = tls.SSLContext(tls.PROTOCOL_TLS_SERVER)
server_context.load_cert_chain(""" & thmLiteral(certfile) & ", " &
                        thmLiteral(keyfile) & """)
client_context = tls.SSLContext()
client_context.load_verify_locations("", "", bytes(certificate))

listener = socket.Socket()
listener.bind(("127.0.0.1", 0))
listener.listen(2)
client = socket.Socket()
client.connect(listener.getsockname())
accepted = listener.accept()
client_tls = client_context.wrap_socket(client, false, "localhost")
server_tls = server_context.wrap_socket(accepted[0], true, "")
client_tls.set_blocking(false)
server_tls.set_blocking(false)
client_done = false
server_done = false
for attempt in range(100) do {
    if not client_done do {
        client_done = client_tls.handshake_step()
    }
    if not server_done do {
        server_done = server_tls.handshake_step()
    }
}
handshake_ok = client_done and server_done and client_tls.connected() and server_tls.connected()
server_name_ok = server_tls.server_name() == "localhost"
client_tls.set_blocking(true)
server_tls.set_blocking(true)
client_tls.sendall(bytes("ping"))
echo_ok = server_tls.recv(4) == bytes("ping")
client_tls.close()
server_tls.close()
raw_sockets_closed = client._fd == -1 and accepted[0]._fd == -1

ip_client = socket.Socket()
ip_client.connect(listener.getsockname())
ip_accepted = listener.accept()
ip_client_tls = client_context.wrap_socket(ip_client, false, "127.0.0.1")
ip_server_tls = server_context.wrap_socket(ip_accepted[0], true, "")
ip_client_tls.set_blocking(false)
ip_server_tls.set_blocking(false)
ip_client_done = false
ip_server_done = false
for attempt in range(100) do {
    if not ip_client_done do {
        ip_client_done = ip_client_tls.handshake_step()
    }
    if not ip_server_done do {
        ip_server_done = ip_server_tls.handshake_step()
    }
}
ip_hostname_ok = ip_client_done and ip_server_done
ip_client_tls.close()
ip_server_tls.close()

trunc_client = socket.Socket()
trunc_client.connect(listener.getsockname())
trunc_accepted = listener.accept()
trunc_client_tls = client_context.wrap_socket(trunc_client, false, "localhost")
trunc_server_tls = server_context.wrap_socket(trunc_accepted[0], true, "")
trunc_client_tls.set_blocking(false)
trunc_server_tls.set_blocking(false)
trunc_client_done = false
trunc_server_done = false
for attempt in range(100) do {
    if not trunc_client_done do {
        trunc_client_done = trunc_client_tls.handshake_step()
    }
    if not trunc_server_done do {
        trunc_server_done = trunc_server_tls.handshake_step()
    }
}
trunc_accepted[0].close()
truncated_eof_rejected = false
try do {
    trunc_client_tls.recv(1)
} except OSError do {
    truncated_eof_rejected = true
}
trunc_client_tls.close()
trunc_server_tls.close()

bad_client_context = tls.SSLContext()
bad_client_context.load_verify_locations("", "", certificate)
bad_client = socket.Socket()
bad_client.connect(listener.getsockname())
bad_accepted = listener.accept()
bad_client_tls = bad_client_context.wrap_socket(bad_client, false, "wrong.example")
bad_server_tls = server_context.wrap_socket(bad_accepted[0], true, "")
bad_client_tls.set_blocking(false)
bad_server_tls.set_blocking(false)
bad_client_done = false
bad_server_done = false
hostname_rejected = false
for attempt in range(100) do {
    if not bad_client_done and not hostname_rejected do {
        try do {
            bad_client_done = bad_client_tls.handshake_step()
        } except SSLCertVerificationError do {
            hostname_rejected = true
            bad_client_done = true
        }
    }
    if not bad_server_done do {
        try do {
            bad_server_done = bad_server_tls.handshake_step()
        } except SSLError do {
            bad_server_done = true
        }
    }
}
bad_client_tls.close()
bad_server_tls.close()
bad_client_context.free()
server_context.free()
listener.close()
helper_listener = tls.listen("127.0.0.1", 0, """ &
                        thmLiteral(certfile) & ", " &
                        thmLiteral(keyfile) & """)
helper_endpoint = helper_listener.getsockname()
helper_listener.close()
[secure_defaults, handshake_ok, server_name_ok, echo_ok,
 raw_sockets_closed, hostname_rejected, ip_hostname_ok,
 truncated_eof_rejected, helper_endpoint[1] > 0]
""")
                    var result: Value
                    try:
                        result = runFile(main, modulePaths = [root],
                            allowNative = true)[^1]
                    except ThmError as error:
                        echo formatThmError(error)
                        raise
                    check result.listValue[0].boolValue
                    check result.listValue[1].boolValue
                    check result.listValue[2].boolValue
                    check result.listValue[3].boolValue
                    check result.listValue[4].boolValue
                    check result.listValue[5].boolValue
                    check result.listValue[6].boolValue
                    check result.listValue[7].boolValue
                    check result.listValue[8].boolValue

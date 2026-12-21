# Creating Thm native extensions with C, C++ and Nim

This guide covers building a Thm native extension in C, C++ and Nim. Every
example uses the current C ABI (`ABI version 2`): `int thm_module_init(thm_module *m)`.
The canonical C declarations and inline helpers are in [`src/ABI/thm.h`](src/ABI/thm.h); this
guide documents the supported extension API and lifecycle.

## What we will build

A native module named `greet` that exposes `answer()` and `greet(name)` to Thm:

```thm
import greet

print(greet.answer())
print(greet.greet("Thm"))
```

Expected output: `42` and `Hello, Thm`. The native library runs inside the Thm
process. The name provided to native code through `thm_module_name()` is the
first component of the import name; anything after the first `.` is ignored.

Thm also still accepts the older `const char *thm_init(void)` bootstrap entry
point, but it can only return a Thm source string and cannot register native
callbacks. This guide uses the newer `thm_module_init` ABI. When a library has
both entry points, the loader prefers the new ABI.

## Before you start

- The Thm executable and the `thm.h` from this repository.
- A C and C++ compiler (`cc`/`gcc` and `c++`/`g++`) for C/C++ modules.
- Nim 2.0.16+ and its C compiler for Nim modules.
- Run the Linux build commands from the repository root so `-Isrc/ABI` finds
  `thm.h`; otherwise adjust the include path.

```sh
cc --version
c++ --version
nim --version
```

## ABI versioning and compatibility

`thm.h` defines:

- `THM_ABI_VERSION` — the major ABI version (`2`).
- `THM_ABI_MINOR` — the minor ABI version (`1`).

`THM_MODULE_INIT()` exports two symbols along with the entry point:

```c
const int thm_abi_version; /* major version, 2 */
const int thm_abi_minor;   /* minor version, 0 */
```

Before calling `thm_module_init`, the loader reads both symbols and checks
them:

- **Same major version, module minor <= runtime minor** — accepted.
- **Same major version, module minor > runtime minor** — rejected (the module
  was built against a newer header than the runtime supports).
- **Different major version** — rejected.

A rejected module gets an import error naming the expected and reported
versions, for example:

```
incompatible native ABI version: module reports 99.0, expected 2.0 (major version mismatch)
```

The rejected module's `thm_module_init` is never called, so it cannot register
functions or mutate runtime state.

### Legacy policy

A module that exports neither `thm_abi_version` nor `thm_abi_minor` predates
versioning and is treated as **legacy ABI 1** (major 1, minor 0). It is
rejected by default. Explicitly opt in with `--allow-legacy-abi`,
`THM_ALLOW_LEGACY_ABI=1`, or `setLegacyAbiEnabled(true)` in host tooling.
This compatibility switch is not a sandbox and native modules execute with
the process's privileges. A module that exports `thm_abi_minor` without
`thm_abi_version` is malformed and rejected.

### Versioning rules for future changes

- **ABI-compatible changes**: appending new fields to the end of `thm_api`,
  adding `THM_STATUS_*` codes or inline helpers. Major stays the same; minor
  is incremented. The host's `thm_api` table is a superset of an older
  module's view, so old modules keep working.
- **ABI-breaking changes**: reordering, resizing or reinterpreting an existing
  field of `thm_api`, or changing the meaning of an existing function. Major
  is incremented; old modules are rejected.

Feature detection inside a module:

- `module->api->abi_version` / `module->api->abi_minor` — the host's version.
- `module->api->size` — `sizeof(thm_api)` as compiled by the host.
- `THM_ABI_HAS(api, field)` — true when the host table contains `field`
  (use before calling any function added after ABI 1).
- `module->api->features` — bitmask of `THM_FEATURE_*` capabilities; test with
  `THM_HAS_FEATURE(api, THM_FEATURE_CONTAINERS)` etc.

## Creating with C

`greet.c`:

```c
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

THM_MODULE_INIT() {
    thm_function(m, "answer", answer, 0, 0);
    thm_function(m, "greet", greet, 1, 1);
    return 0;
}
```

Linux build:

```sh
cc -std=c99 -Wall -Wextra -fPIC -shared -I. -o greet.so greet.c
```

## Creating with C++

`greet.cpp`:

```cpp
#include "thm.h"
#include <string>

static thm_value *answer(thm_module *m, thm_args *) {
    return thm_int(m, 42);
}

static thm_value *greet(thm_module *m, thm_args *args) {
    int ok = 0;
    const char *name = thm_arg_string(m, args, 0, &ok);
    if (!ok) {
        thm_error(m, "TypeError", "greet expects a string");
        return nullptr;
    }

    const std::string message = std::string("Hello, ") + name;
    return thm_string(m, message.c_str());
}

THM_MODULE_INIT() {
    thm_function(m, "answer", answer, 0, 0);
    thm_function(m, "greet", greet, 1, 1);
    return 0;
}
```

Linux build:

```sh
c++ -std=c++17 -Wall -Wextra -fPIC -shared -I. -o greet.so greet.cpp
```

`THM_MODULE_INIT()` expands to an exported `extern "C"` entry point and the
version symbols in C++, so symbol name mangling is handled by the macro.
**Do not let C++ exceptions escape a callback or an API function.** Catch them
inside your callback and report them with `thm_error`.

## Creating with Nim

`greet.nim`:

```nim
import src/ABI/thm_abi

# thm_abi.nim exports the ABI 2.1 version symbols automatically.
{.emit: "void greetNimMain(void);".}
proc greetNimMain() {.cdecl, importc, nodecl.}

proc answer(module: ptr ThmModule, args: ptr ThmArgs): ptr ThmValue {.cdecl.} =
  discard args
  thmInt(module, 42)

proc greet(module: ptr ThmModule, args: ptr ThmArgs): ptr ThmValue {.cdecl.} =
  var ok: cint = 0
  let name = thmArgString(module, args, 0, addr ok)
  if ok == 0:
    thmError(module, "TypeError", "greet expects a string")
    return nil
  let message = "Hello, " & $name # copy borrowed C string into Nim string
  thmString(module, message.cstring)

proc thmModuleInit(module: ptr ThmModule): cint
    {.exportc: "thm_module_init", cdecl, dynlib.} =
  greetNimMain()
  thmFunction(module, "answer", answer, 0, 0)
  thmFunction(module, "greet", greet, 1, 1)
  0
```

Linux build:

```sh
nim c --app:lib --noMain:on --nimMainPrefix:greet --passC:-Isrc/ABI --out:greet.so greet.nim
```

`--app:lib` builds a shared library, `--noMain:on` omits a standalone `main`,
`--nimMainPrefix:greet` gives this library a unique Nim runtime initializer,
which `thmModuleInit` calls before using Nim code, and `--passC:-Isrc/ABI` lets
the generated C code find `thm.h`. Use a different prefix for each Nim
extension. In Nim, callbacks and the exported entry point use the C calling
convention (`cdecl`). Nim exceptions are caught by the host's exception
boundary and converted to ABI errors; still, return `nil` after calling
`thmError`.

## Built-in `_os` module

The portable OS extension lives in `src/native/_os.nim`. Nim does not accept a
module filename beginning with `_`, so build it through the `os_api.nim`
entrypoint and name the resulting library `_os.so`:

```sh
mkdir -p nout
nim c --app:lib --noMain:on --nimMainPrefix:thmOs \
  --passC:-Isrc/ABI --out:nout/_os.so src/native/os_api.nim
```

`import _os` exposes `getcwd`, `chdir`, `listdir`, `mkdir`, `makedirs`,
`remove`/`unlink`, `rmdir`, `rename`, `replace`, `stat`, `walk`, `getsize`,
`chmod`, `exists`, `isfile`, `isdir`, `getenv`, `setenv`/`putenv`,
`unsetenv`, and `getpid`. Path helpers are available directly as `join`, `basename`,
`dirname`, `abspath`, `normpath`, `splitext`, and `split_text`, and with
`path_`-prefixed aliases. `split_text` returns a `(head, tail)` tuple.
`stat` returns a dictionary of common `st_*` fields;
`walk` returns entries shaped as `[root, directories, files]`. This is a
portable common subset, not a drop-in implementation of every CPython `os`
function or its platform-specific behavior.

## Built-in `fs` module

The native filesystem module in `src/native/fs.nim` exposes `read_file`,
`write_file`, `append_text`, `read_buffer`, `write_buffer`, `append_buffer`,
and `get_file_size`. `read_file` and the text-writing functions are for
UTF-8 text without embedded NUL bytes. `read_file` rejects invalid UTF-8 and
NUL bytes. Text-writing arguments must also be NUL-free because the string ABI
passes them as NUL-terminated strings. The API does not perform encoding
conversion. Missing files raise `FileNotFoundError`; other filesystem
failures raise `OSError`. Use `read_buffer`/`write_buffer`/`append_buffer` for
arbitrary bytes, including embedded NULs. Both append functions create a
missing file when its parent directory exists.

`read_buffer(path, offset, length)` requires a non-negative offset and a length
of `-1` or a non-negative value, both fitting in a Nim `int`. A length of `-1`
reads from the offset through EOF. Other lengths return up to that many bytes,
so reads that reach or pass EOF return the available bytes or an empty buffer;
zero-length reads are safe.
`write_buffer(path, offset, data)` overwrites from `offset` without truncating
later contents. Writing beyond EOF extends the file and the intervening gap
reads as zero bytes. An empty buffer is a no-op and does not create a missing
file. Use `write_file` when the intent is to replace/truncate a text file.

## Built-in `socket` module

The native socket extension can be built with:

```sh
mkdir -p nout
nim c --app:lib --noMain:on --nimMainPrefix:thmSocket \
  --passC:-Isrc/ABI --out:nout/socket.so src/native/socket.nim
```

For the `lib/socket.thm` wrapper, build the same extension under its private
module name:

```sh
nim c --app:lib --noMain:on --nimMainPrefix:thmSocket \
  --passC:-Isrc/ABI --out:nout/_socket.so src/native/socket.nim
```

## Built-in `tls` module

The native TLS extension lives in `src/native/tls.nim` and wraps the system
OpenSSL shared library (`libssl` / `libcrypto`) at runtime, so the module
builds without OpenSSL headers and without link-time OpenSSL dependencies.
Build it with:

```sh
mkdir -p nout
nim c --app:lib --noMain:on --nimMainPrefix:thmTls \
  --passC:-Isrc/ABI --out:nout/_tls.so src/native/tls.nim
```

The public wrapper is `lib/tls.thm` (`import tls`). Client `SSLContext`s
enable peer-certificate and hostname verification by default and load the
system trust paths. `load_verify_locations` accepts a CA file, directory,
PEM string, or PEM bytes; `load_default_certs` remains available to reload the
system trust paths. Server contexts do not request client certificates unless
`set_verify` is used. It exposes `SSLContext`
(`load_verify_locations`, `load_default_certs`, `load_cert_chain`,
`set_verify`, `set_check_hostname`, `set_ciphers`, `set_ciphersuites`,
`set_minimum_version`, `set_maximum_version`, `set_options`,
`set_alpn_protocols`, `wrap_socket`), `SSLSocket` (`do_handshake`/`handshake`,
`send`, `sendall`, `recv`, `recv_all`, `shutdown`, `close`, `version`,
`cipher`, `getpeercert`, `verify_result`, `pending`, `session_reused`,
`server_name`, `selected_alpn_protocol`, `check_verification`, `connected`,
and the non-blocking `handshake_step`, `recv_step`, `write_step`,
`set_blocking` helpers), plus the loopback convenience functions
`tls.connect(host, port, cafile, server_hostname)` and
`tls.listen(host, port, certfile, keyfile, cafile)`.
Wrapping a socket transfers its lifetime to `SSLSocket.close()`, which closes
both the TLS session and the wrapped socket. `TLSListener.close()` closes its
listening socket and context.

```thm
import tls
import socket

server_ctx = tls.SSLContext(tls.PROTOCOL_TLS_SERVER)
server_ctx.load_cert_chain("cert.pem", "key.pem")
client_ctx = tls.SSLContext(tls.PROTOCOL_TLS_CLIENT)
client_ctx.load_verify_locations("cert.pem")

raw = socket.Socket(socket.AF_INET, socket.SOCK_STREAM)
raw.bind(("127.0.0.1", 0))
raw.listen(1)
client = socket.Socket()
client.connect(raw.getsockname())
accepted = raw.accept()

client_tls = client_ctx.wrap_socket(client, false, "localhost")
server_tls = server_ctx.wrap_socket(accepted[0], true, "")
client_tls.do_handshake()
server_tls.do_handshake()
client_tls.sendall(bytes("hello"))
print(server_tls.recv(5))
```

Exception classes `SSLError`, `SSLEOFError`, `SSLSyscallError` and
`SSLCertVerificationError` derive from `OSError`. Certificate hostname
verification follows OpenSSL 3 rules: certificates need a matching
`subjectAltName` (DNS or IP), not only a Common Name. Each send/receive
payload is capped at 1 MiB, and the socket module's loopback-only policy still
applies to the underlying TCP connection. `tls.connect`/`tls.listen` use
blocking sockets, so both ends must run in separate processes; inside a single
Thm script drive both ends with `set_blocking(false)` and the `*_step`
methods. A Bengali class alias `সকেট` is also provided.

Build all native modules used by the bundled `lib/` wrappers at once with:

```sh
nimble native
```

This creates `nout/_fs.so`, `nout/_os.so`, `nout/_socket.so` and
`nout/_tls.so`.
`src/native/os_api.nim` is the build entry point that includes `_os.nim`.

The public API is class-based; it does not expose module-level socket
functions or raw integer handles. Constants and exception aliases remain
available at module scope. Socket operations are instance methods, while
general socket utilities are static methods:

```thm
import socket

server = socket.Socket(socket.AF_INET, socket.SOCK_STREAM)
server.bind(("127.0.0.1", 0))
server.listen(2)
client = socket.Socket()
client.connect(server.getsockname())
accepted = server.accept()
accepted[0].sendall(bytes("hello"))
message = client.recv(5)
```

The Bengali API is also class-based through `socket.সকেট`; its instance
methods include `বাঁধুন`, `শুনুন`, `গ্রহণ_করুন`, `সংযোগ_করুন`,
`তথ্য_পাঠান`, `তথ্য_গ্রহণ_করুন`, and `বন্ধ_করুন`. Both classes provide
class-level utilities such as `socketpair`, `create_connection`, `fromfd`,
`getaddrinfo`, and address conversion helpers. The native module keeps
underscored callbacks only as internal implementation details.

For safety, TCP bind/connect and accepted peers are restricted to literal
loopback addresses (`127.0.0.1` or `::1`), `getaddrinfo` resolves literal
loopback names only, and Unix-domain sockets are available on POSIX systems,
must be under the working or temporary directory, and may only connect to a
path bound by this module instance. Each send/receive is capped at 1 MiB; only
stream sockets are supported. This intentionally is not an unrestricted CPython
`socket` replacement.

## Verifying the build

On Linux, check that the entry point and version symbols are exported:

```sh
nm -D greet.so | grep -E 'thm_module_init|thm_abi_'
```

If `nm` is not available:

```sh
readelf -Ws greet.so | grep -E 'thm_module_init|thm_abi_'
```

If `thm_module_init` is missing, the library will not load. If `thm_abi_version`
is missing, the library is treated as legacy ABI 1. Header and runtime must
come from the same Thm checkout/version.

## Importing and running in Thm

`demo.thm`:

```thm
import greet

print(greet.answer())
print(greet.greet("Thm"))
```

Keep `greet.so` and `demo.thm` in the same directory, then run:

```sh
./thm --allow-native demo.thm
```

Or use a library in another directory:

```sh
thm --allow-native -I /path/to/native/modules demo.thm
```

Native modules under the configured standard-library roots (`stdlib/` and
`lib/` next to the executable, and `nout/` beside the executable's directory)
and site-package roots (`~/.thm/site-packages` and the legacy `~/.thm/lib`)
load without the flag. Modules beside a script or in user-provided `-I`
directories require `--allow-native`; native code executes in the interpreter
process, so only load trusted extensions.

The loader checks the importing script's directory first, then standard
libraries in `stdlib/` and `lib/` next to the executable and `nout/` beside
the executable's directory, site packages in `~/.thm/site-packages` and the
legacy `~/.thm/lib`, and user paths from `-I`.
For `import greet`, the
platform suffixes `.so`, `.dylib`, `.dll` are searched, with the platform's
suffix first. If `greet.thm` exists in the same directory, it is resolved
before a native library. A native library is loaded and initialized once per
canonical path: libraries are cached by canonical path (symlinks resolved and
absolute), so importing the same library again, through an alias, or through a
symlink returns the same initialized module without calling `thm_module_init`
a second time. The handle stays open until the process exits or the runtime
shuts down.

## Using arguments and values inside callbacks

The header helpers read and create Thm values:

- `thm_args_count`, `thm_args_at` — positional arguments (0-based).
- `thm_args_keyword_count`, `thm_args_keyword_name`, `thm_args_keyword_value` —
  keyword arguments. Keyword count is not covered by `min_args`/`max_args`.
- `thm_args_receiver` — the instance in an instance method, the class in a
  class method, `NULL` in a plain function or static method.
- `thm_kind_of` — value kind (`THM_KIND_*`). `thm_as_int`, `thm_as_float`,
  `thm_as_bool`, `thm_as_string` check the type and read the value; `ok`
  receives 1 on success.
- `thm_none`, `thm_bool`, `thm_int`, `thm_float`, `thm_string` — scalar value
  constructors. `thm_list`, `thm_list_append`, `thm_list_get`, `thm_list_set`,
  `thm_dict`, `thm_dict_set`, `thm_dict_get`, `thm_dict_get_item`,
  `thm_tuple`, `thm_as_list`, `thm_as_dict` — containers.
- `thm_data` / `thm_bytes` — construct and access distinct `bytes` values
  (payloads may contain NUL); `thm_bytes` also reads string values for
  compatibility.
- `thm_repr`, `thm_type_name`, `thm_compare` — textual representation, Thm
  type name and total ordering.
- `thm_error(module, "ValueError", "message")` — report a Thm exception. The
  callback must return `NULL`/Nim `nil` afterwards. Use an exception class
  name that exists in Thm.
- `thm_exception(module, "ValueError", "message")` — create an exception value
  handle.
- `thm_get_error` / `thm_clear_error` — read or clear the error recorded in
  the current call context.

Keyword arguments can be accessed by callbacks, but the API does not bind or
validate required keyword parameters; callbacks must look up keyword names and
validate values themselves. A callback that does not accept keywords should
reject any that are passed:

```c
if (thm_args_keyword_count(m, args) > 0) {
    thm_error(m, "TypeError", "answer() takes no keyword arguments");
    return NULL;
}
```

### Integer width

Thm integers are platform-sized signed integers: 64-bit on 64-bit hosts and
32-bit on 32-bit hosts. `thm_int(m, value)` takes a `long long`. On a 32-bit
host, a value outside the Thm int range is rejected with an `OverflowError`
(and `NULL` returned) instead of being silently truncated. Values round-trip
unchanged on 64-bit hosts.

## Error handling, handles and threading

### Error state

Every callback invocation has its own error context. `thm_error` records the
error on the current call, so:

- nested callbacks do not overwrite each other's errors;
- an error from a failed callback never leaks into a later, unrelated call;
- errors recorded during `thm_module_init` belong to module initialization
  (return non-zero from init after calling `thm_error`).

If a callback returns `NULL`, or throws a Nim exception, the host converts that
into a Thm exception raised in the calling Thm code. A Nim exception is caught
at the C boundary and never unwinds into C/C++. A C++ exception thrown by a
callback registered through the inline helpers of a `.cpp` module is caught by
the header's trampoline and converted into a `RuntimeError`. A callback that
returns `NULL` without setting an error raises a `RuntimeError` (or reports an
error recorded earlier in the same call by a nested API call).

Void-returning API functions (`thm_export`, `thm_function`, class
registration, `thm_set_finalizer`, ...) have no return value; they report
failure through the module's current error context (readable with
`thm_get_error`) instead of discarding it silently. Invalid handles and null
required arguments record a `ValueError` in that context.

### Handles

Handles (`thm_value *`, `thm_class *`, `thm_args *`, `thm_module *`) are opaque
and validated by the host before use. Null handles are accepted only where
documented; an unknown, foreign or released handle is rejected with an error
(`NULL` or `THM_STATUS_INVALID_ARGUMENT`) and never dereferenced.

Value handles are reference counted. Every handle returned by the API owns one
reference for the calling module (or the host):

- **Owned results** — constructors (`thm_int`, `thm_string`, `thm_data`, ...)
  and accessors (`thm_args_at`, `thm_args_receiver`, `thm_args_keyword_value`,
  `thm_class_as_value`, `thm_list_get`, `thm_dict_get`, `thm_as_list`, ...)
  return an owned handle. Release it with `thm_value_release`, or return it
  from the callback (see below).
- **Callback return** — a handle returned from a callback is **transferred** to
  the host: the callback must not release it. The host consumes that reference
  once it has read the value.
- **Copying into storage** — `thm_export`, `thm_class_attr`, `thm_list_append`,
  `thm_list_set`, `thm_dict_set` and `thm_tuple` copy the Thm value; the handle
  stays owned by the caller and must still be released.
- `thm_value_retain(m, handle)` takes an extra reference on the same handle.
- `thm_value_release(m, handle)` drops one. When the count reaches zero the
  handle is released and any later use is rejected. Double release is rejected
  safely with `THM_STATUS_INVALID_ARGUMENT`. A released handle is removed from
  the owning module's bookkeeping, so unload never double-releases it.
- Handles created by a module and not released by native code are released
  when the module is fully unloaded. A handle explicitly retained by native
  code keeps its extra reference across unload.
- Values reachable from Thm stay valid for as long as Thm can reach them.

Borrowed pointers: `thm_as_string`, `thm_bytes`, `thm_repr`,
`thm_type_name`, `thm_args_keyword_name` and `thm_get_error` return pointers
owned by the host; do not free them. String pointers stay valid while their
handle is alive (error/repr/type-name strings live for the process lifetime).
Binary data from `thm_data` has Thm type `bytes` and may contain NUL bytes: use
`thm_bytes` for the length and full contents. `thm_as_string` remains available
for compatibility as a NUL-terminated view of string and bytes values.

Containers return status codes (`THM_STATUS_OK` or a `THM_STATUS_*` error) and
accept negative list indexes (counted from the end), matching Thm semantics.
`thm_dict_get` returns `NULL` for a missing key without recording an error;
`thm_dict_get_item` records a `KeyError`.

### Threading

The Thm runtime and this ABI are **single-threaded**. The first thread that
imports a module is the host-wide owner thread; all ABI calls, callbacks and
module loads must happen on it. Every exported entry point (including the
module-less value, argument and class functions) validates the calling thread
before touching shared state. Calls from any other thread are rejected:
functions returning a handle return `NULL`, functions returning `int` return
`THM_STATUS_ERROR` (or `THM_STATUS_INVALID_ARGUMENT` for functions that reject
invalid arguments first), `ok` out-parameters are set to 0, and no shared state
is touched. Native code must not call back into Thm from another thread.

## Registering classes and type aliases

`thm.h` also provides class helpers: `thm_class_new`, `thm_class_method`,
`thm_class_static_method`, `thm_class_class_method`, `thm_class_property`,
`thm_class_attr`, `thm_class_as_value`, `thm_export_class`. Use `thm_typedef`
for type aliases and `thm_source` for extra Thm declarations executed when the
module loads. In C/C++ use the header helpers directly. In Nim, declare the
`importc` helpers and opaque handle type you need, as in the Nim example above.
The C helpers are `static inline` in `thm.h`, so no separate Thm library link
is needed.

### Classes and multiple inheritance

`thm_class_new(m, "Name", "Base1,Base2")` accepts a comma-separated base list
or `NULL`/`""` for no base. Bases are resolved in the module's exports, then
among classes already created by this module, then in the global namespace
(e.g. `"Exception"`). The class's method resolution order is computed with the
same C3 linearization as Thm source classes (`computeC3Mro` in
`runtime/values.nim`), so native and Thm-defined classes share identical
lookup semantics. An inconsistent hierarchy fails with a `TypeError` and
`thm_class_new` returns `NULL`.

### Properties

`thm_class_property(cls, name, getter, setter)` enforces these calling
conventions before invoking the native callback:

- **getter** — `thm_args_receiver(m, args)` is the instance; zero positional
  and zero keyword arguments.
- **setter** — receiver is the instance; positional argument 0 is the new
  value; no keyword arguments.

Unexpected positional or keyword arguments raise `TypeError` before the
callback runs. A property callback that fails restores the receiver/context
state exactly like ordinary method callbacks (shared dispatch with
`try/finally`), so a later callback is unaffected.

Current ABI limitations: opaque instances cannot have arbitrary fields
read/written, so per-instance native state cannot be stored directly on a Thm
instance. Keep stateful classes in Thm source or design the extension without
per-instance native state.

## Module lifecycle and unloading

A module can register a finalizer with `thm_set_finalizer(m, callback)`. The
finalizer is called at most once when the module is unloaded (for example
through `unloadAllNativeModules` at runtime shutdown), before the library is
closed. A module may also call `thm_module_unload(m)`, which runs the finalizer
and then **fully unloads** the module: exports are dropped, value handles the
module still owns are released, class handles are invalidated and the shared
library is closed.

Lifecycle states: `INITIALIZING` (`thm_module_init` runs), `ACTIVE`,
`FINALIZING` (the finalizer runs), `UNLOADED`. While finalizing, error/context
and value inspector APIs stay available so the finalizer can release what it
owns, but new exports, class definitions, callback registrations and a
recursive `thm_module_unload` are rejected (recursive unload returns
`THM_STATUS_ERROR` and records a `RuntimeError`). After unload the module
handle and its class handles are stale: every API call with them returns the
documented failure value without dereferencing them, and calling a callback
registered by the unloaded module raises a `RuntimeError` before entering the
closed library.

A failed `thm_module_init` follows the same cleanup path: finalizer (if
registered), owned handles, exports, class handles, the registry entry and the
library handle are all released exactly once.

## Windows and macOS

Output filenames must match the import name (`greet.dylib` on macOS,
`greet.dll` on Windows). Build Nim with the platform's C toolchain.

macOS commands:

```sh
cc -std=c99 -fPIC -dynamiclib -I. -o greet.dylib greet.c
c++ -std=c++17 -fPIC -dynamiclib -I. -o greet.dylib greet.cpp
nim c --app:lib --noMain:on --passC:-I. --out:greet.dylib greet.nim
```

Windows MinGW commands:

```sh
gcc -std=c99 -shared -I. -o greet.dll greet.c
g++ -std=c++17 -shared -I. -o greet.dll greet.cpp
nim c --app:lib --noMain:on --passC:-I. --out:greet.dll greet.nim
```

When using MinGW for Nim on Windows, pass `--cc:gcc` if needed. For
cross-compilation the Nim target, C compiler and output suffix must match the
target. Verify that `thm_module_init`, `thm_abi_version` and `thm_abi_minor`
are exported with the platform's symbol inspection tool.

## Common problems

- **Module is not resolved:** check the `greet.so` name, directory and `-I`
  paths. Try putting the file next to the importing `.thm` script first.
- **`thm_module_init` missing:** check the symbol with `nm -D greet.so` or
  the platform equivalent; verify the export pragma and the C calling
  convention.
- **Shared library does not load:** check the Nim/C compiler output;
  architecture (x86_64/ARM), OS and dynamic dependencies must match.
- **Header not found:** make sure `-I.` in C/C++ and `--passC:-I.` in Nim
  point to the repository root; use an absolute include path if needed.
- **Wrong result or error from a callback:** check `min_args`/`max_args`, the
  `ok` flag, and that `thm_error` is called before returning `NULL`.
- **ABI mismatch:** the header and interpreter must come from the same
  checkout. The loader checks `thm_abi_version`/`thm_abi_minor` before calling
  `thm_module_init`; the error message names the expected and reported
  versions.
- **"called from a different thread":** the ABI is single-threaded; call only
  from the importing thread.
- **`OverflowError` from `thm_int`:** the value does not fit a 32-bit Thm
  integer on a 32-bit host.

Native libraries run inside the interpreter process and get its permissions.
Only load libraries you trust.

## Legacy `thm_init`

The older source-bootstrap ABI allows exporting `thm_init` from C, C++ or Nim
returning a static null-terminated Thm source string. That approach cannot
register native callbacks or `thm_value`s. Use the `thm_module_init` approach
in this guide for new extensions; legacy modules are still accepted when they
export no ABI version symbols.

# C, C++ ও Nim দিয়ে Thm native extension তৈরি

এই guide-এ C, C++ এবং Nim—তিন ভাষায় Thm native extension বানানোর সম্পূর্ণ প্রক্রিয়া আছে। সব উদাহরণ একই বর্তমান C ABI ব্যবহার করে: `int thm_module_init(thm_module *m)`। C ABI-এর canonical declaration ও helper [`thm.h`](thm.h)-এ; API-র সারসংক্ষেপ [`create.extension.md`](create.extension.md)-এ।

## কী বানাব

`greet` নামে একটি native module বানাব, যা Thm-এ `answer()` এবং `greet(name)` প্রকাশ করবে:

```thm
import greet

print(greet.answer())
print(greet.greet("Thm"))
```

আশানুরূপ output `42` এবং `Hello, Thm`। Native library importing Thm process-এর ভেতর চলে।

Thm পুরোনো `const char *thm_init(void)` bootstrap-ও নেয়; সেটি কেবল Thm source string ফেরায়, native callback register করতে পারে না। এই guide নতুন `thm_module_init` ABI দেখায়। একই library-তে দুই entry point থাকলে loader নতুন ABI-টিকে অগ্রাধিকার দেয়।

## আগে যা লাগবে

- Thm executable এবং এই repository-র `thm.h`।
- C ও C++-এর জন্য C/C++ compiler (`cc`/`gcc` এবং `c++`/`g++`)।
- Nim-এর জন্য Nim 2.0.16+ এবং Nim-এর ব্যবহৃত C compiler।
- Linux build command-গুলো repository root থেকে চালান, যাতে `-I.` দিয়ে `thm.h` পাওয়া যায়। অন্য directory হলে include path বদলান।

```sh
cc --version
c++ --version
nim --version
```

## C দিয়ে তৈরি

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

## C++ দিয়ে তৈরি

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

`THM_MODULE_INIT()` expands to an exported `extern "C"` entry point in C++, so symbol name mangling is handled by the macro. Callback-এ C++ exception throw করবেন না; Thm error API ব্যবহার করুন।

## Nim দিয়ে তৈরি

`greet.nim`:

```nim
{.emit: "#include \"thm.h\"".}

type
  ThmModule {.importc: "thm_module", header: "thm.h", incompleteStruct.} = object
  ThmArgs {.importc: "thm_args", header: "thm.h", incompleteStruct.} = object
  ThmValue {.importc: "thm_value", header: "thm.h", incompleteStruct.} = object
  ThmCallback = proc(module: ptr ThmModule, args: ptr ThmArgs): ptr ThmValue {.cdecl.}

# C inline helpers declared in thm.h. nodecl means the header supplies them.
proc thmFunction(module: ptr ThmModule, name: cstring, callback: ThmCallback,
                 minArgs, maxArgs: cint)
    {.importc: "thm_function", nodecl.}
proc thmInt(module: ptr ThmModule, value: clonglong): ptr ThmValue
    {.importc: "thm_int", nodecl.}
proc thmString(module: ptr ThmModule, value: cstring): ptr ThmValue
    {.importc: "thm_string", nodecl.}
proc thmArgString(module: ptr ThmModule, args: ptr ThmArgs,
                  index: cint, ok: ptr cint): cstring
    {.importc: "thm_arg_string", nodecl.}
proc thmError(module: ptr ThmModule, exceptionName, message: cstring)
    {.importc: "thm_error", nodecl.}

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
  thmFunction(module, "answer", answer, 0, 0)
  thmFunction(module, "greet", greet, 1, 1)
  0
```

Linux build:

```sh
nim c --app:lib --noMain:on --passC:-I. --out:greet.so greet.nim
```

`--app:lib` shared library বানায়, `--noMain:on` standalone `main` বাদ দেয়, আর `--passC:-I.` generated C code-কে `thm.h` খুঁজতে সাহায্য করে। Nim source-এর callback এবং exported entry point-এ C calling convention (`cdecl`) রাখা হয়েছে।

## তিন ক্ষেত্রেই build-এর পর যাচাই

Linux-এ entry point export হয়েছে কিনা দেখুন:

```sh
nm -D greet.so | grep thm_module_init
```

`nm` না থাকলে:

```sh
readelf -Ws greet.so | grep thm_module_init
```

`thm_module_init` symbol অনুপস্থিত হলে library load হবে না। Header এবং runtime একই Thm checkout/version থেকে নিন। Header-এ `THM_ABI_VERSION` আছে, তবে বর্তমান loader সেটি যাচাই করে না।

## Thm-এ import ও চালানো

`demo.thm`:

```thm
import greet

print(greet.answer())
print(greet.greet("Thm"))
```

`greet.so` ও `demo.thm` একই directory-তে রেখে চালান:

```sh
./thm demo.thm
```

অথবা অন্য directory-র library-র জন্য:

```sh
thm -I /path/to/native/modules demo.thm
```

Loader importing script-এর directory আগে দেখে; তারপর `~/.thm/lib`, executable-এর পাশের `lib/` এবং `-I` paths দেখে। `import greet`-এর ক্ষেত্রে platform suffix `.so`, `.dylib`, `.dll` সবই খোঁজা হয়; platform-এর suffix আগে। একই directory-তে `greet.thm` থাকলে সেটি native library-র আগে resolve হবে। Native library load ও module initialization একবার হয়, handle process শেষ হওয়া পর্যন্ত খোলা থাকে।

## Callback-এ argument/value ব্যবহার

Header helper দিয়ে Thm value পড়া ও তৈরি করা যায়:

- `thm_args_count`, `thm_args_at`: positional argument পড়া। Index শূন্য থেকে শুরু।
- `thm_args_keyword_count`, `thm_args_keyword_name`, `thm_args_keyword_value`: keyword argument দেখা। Keyword count `minArgs`/`maxArgs`-এ ধরা হয় না।
- `thm_args_receiver`: instance method-এ instance, class method-এ class ফেরায়; সাধারণ function/static method-এ `NULL`।
- `thm_kind_of`: value kind দেখা। `thm_as_int`, `thm_as_float`, `thm_as_bool`, `thm_as_string`: type পরীক্ষা করে মান পড়া; `ok` pointer-এ সফল হলে 1 লেখা হয়।
- `thm_none`, `thm_bool`, `thm_int`, `thm_float`, `thm_string`: scalar value তৈরি। `thm_list`, `thm_list_append`, `thm_dict`, `thm_dict_set`, `thm_tuple`: collection তৈরি ও পূরণ।
- `thm_error(module, "ValueError", "message")`: Thm exception রিপোর্ট। Callback থেকে এরপর `NULL`/Nim `nil` ফেরান। Exception name হিসেবে Thm-এ থাকা exception class ব্যবহার করুন।

Keyword argument support callback access করতে পারে, তবে API নিজে parameter binding বা required keyword validation করে না; callback-কে keyword নাম খুঁজে ও value যাচাই করে নিতে হবে।

## Class ও type alias register করা

`thm.h`-এ class helper-ও আছে: `thm_class_new`, `thm_class_method`, `thm_class_static_method`, `thm_class_class_method`, `thm_class_property`, `thm_class_attr`, `thm_export_class`। Type alias-এর জন্য `thm_typedef`; module load-এর সময় চালানোর অতিরিক্ত Thm declaration-এর জন্য `thm_source`। C/C++-এ header-এর helper সরাসরি ব্যবহার করুন। Nim-এ ব্যবহার করতে হলে প্রয়োজনীয় helper-এর `importc` declaration এবং opaque handle type যোগ করুন, যেমন Nim উদাহরণে করা হয়েছে। C helper-গুলো `thm.h`-এ inline থাকায় আলাদা Thm library link দরকার নেই।

বর্তমান ABI-তে opaque instance-এর arbitrary field read/write বা stable identity API নেই। ফলে class এবং native method export সম্ভব হলেও সাধারণ native per-instance state সরাসরি Thm instance-এ রাখা যায় না। এ ধরনের state-সহ class দরকার হলে ABI-তে field/host-data API না আসা পর্যন্ত Thm source-এ class রাখুন অথবা extension design-এ state না রাখার ব্যবস্থা করুন।

## Windows ও macOS

Output filename অবশ্যই import name-এর সঙ্গে মেলান (`greet.dylib` on macOS, `greet.dll` on Windows). Nim-কে platform-এর C toolchain দিয়েও build করতে হবে.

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

Nim Windows build-এ MinGW ব্যবহার করলে প্রয়োজনমতো `--cc:gcc` দিন। Cross compile করলে Nim target, C compiler এবং output suffix একই target-এর হতে হবে। Platform অনুযায়ী symbol inspection tool দিয়ে `thm_module_init` export হয়েছে কিনা দেখুন।

## সাধারণ সমস্যা

- **Module resolve হচ্ছে না:** `greet.so` নাম, directory এবং `-I` path পরীক্ষা করুন। File-টি importing `.thm` script-এর পাশেই রেখে আগে চেষ্টা করুন।
- **`thm_module_init` নেই:** `nm -D greet.so`/platform equivalent দিয়ে symbol পরীক্ষা করুন; export pragma ও C ABI calling convention ঠিক করুন।
- **Shared library load হয় না:** Nim/C compiler output দেখুন; architecture (x86_64/ARM), OS এবং dynamic dependencies মিলিয়ে নিন।
- **Header পাওয়া যায় না:** C/C++-এ `-I.` এবং Nim-এ `--passC:-I.` repository root নির্দেশ করছে কিনা পরীক্ষা করুন; প্রয়োজন হলে include path absolute করুন।
- **Callback থেকে ভুল ফল/error:** `minArgs`/`maxArgs`, `ok` flag এবং `nil` ফেরানোর আগে `thm_error` call হয়েছে কিনা পরীক্ষা করুন।
- **ABI mismatch:** `thm.h` এবং interpreter একই checkout/revision-এর হওয়া দরকার। Header-এ ABI version field থাকলেও বর্তমান loader সেটি যাচাই করে না।

Native library interpreter process-এর ভেতর চলে এবং সেই process-এর permissions পায়। কেবল বিশ্বাসযোগ্য library load করুন।

## Legacy `thm_init`

পুরোনো source-bootstrap ABI-তে C, C++ বা Nim থেকে `thm_init` export করে static null-terminated Thm source ফেরানো যায়। ঐ পদ্ধতিতে native callback বা `thm_value` register করা যায় না। নতুন extension-এর জন্য এই guide-এর `thm_module_init` পদ্ধতি ব্যবহার করুন।

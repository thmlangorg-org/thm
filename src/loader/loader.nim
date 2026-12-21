#
# Module resolution for Thm.
#
# The loader only answers "where is the source of this module?". It does not
# execute anything: the interpreter owns execution, caching and namespaces.
#
# Search order for `import a.b`:
#   1. `<dir of the importing file>/a/b.thm`, then native library suffixes,
#      then `<dir>/a/b/__init__.thm`
#   2. every `-I` search path in order, with the same candidates
#   3. `<dir>/a.thm` for a dotted import fallback (without running `__init__`)
#
# Relative imports (`from .a import b`) resolve against the directory passed
# by the interpreter, one level up per additional leading dot.
#

import std/os
import std/strutils
import std/dynlib
import std/tables

import ../parser/value
import ../modules/native_abi

when defined(windows):
    const NativeLibrarySuffix* = ".dll"
elif defined(macosx):
    const NativeLibrarySuffix* = ".dylib"
else:
    const NativeLibrarySuffix* = ".so"

type
    LegacyNativeSourceProc = proc(): cstring {.cdecl.}
    NativeModuleInitProc = proc(module: ThmModuleHandle): cint {.cdecl.}
    ## Status of a module's reported ABI version.
    AbiStatus* = object
        ok*: bool
        legacy*: bool
        reportedMajor*: int
        reportedMinor*: int
        message*: string

var nativeHandles = initTable[string, LibHandle]()
var legacyAbiEnabled = false

proc setLegacyAbiEnabled*(enabled: bool) =
    ## Legacy ABI 1 modules are opt-in. This is a compatibility switch, not a
    ## security boundary: native modules execute with the process privileges.
    legacyAbiEnabled = enabled

proc legacyAbiAllowed(): bool =
    legacyAbiEnabled or getEnv("THM_ALLOW_LEGACY_ABI") == "1"
## Native modules are cached by canonical absolute path (see
## `canonicalPath`), so importing the same library through an alias, a
## relative path or a symlink initializes it once.
var loadedNativeModules = initTable[string, ThmModuleBuilder]()

proc canonicalPath*(path: string): string =
    ## Stable cache key for a library path: absolute, symlinks resolved and
    ## case-normalized where the platform allows it.
    var absolute = absolutePath(path)
    try:
        absolute = expandSymlink(absolute)
    except CatchableError:
        discard
    when defined(windows):
        absolute = absolute.toLowerAscii
    absolute

proc isNativeLibrary*(path: string): bool =
    ## True when a resolved path is one of the supported shared-library formats
    ## for the current platform.
    splitFile(path).ext.toLowerAscii in [NativeLibrarySuffix]

proc readNativeAbiVersion(handle: LibHandle, path: string): AbiStatus =
    ## ABI version negotiation. The module reports the ABI version it was
    ## compiled against through the `thm_abi_version` (major) and
    ## `thm_abi_minor` (minor) symbols exported by THM_MODULE_INIT().
    ##
    ## Policy (documented in src/ABI/thm.h and create.native.extension.md):
    ##  - module major must equal the host's THM_ABI_VERSION;
    ##  - module minor must be <= the host's THM_ABI_MINOR;
    ##  - a module exporting neither symbol is a legacy ABI 1 module and is
    ##    accepted; a module exporting only `thm_abi_minor` is rejected.
    result = AbiStatus(ok: true, legacy: true, reportedMajor: 1, reportedMinor: 0)
    let majorSym = symAddr(handle, "thm_abi_version")
    let minorSym = symAddr(handle, "thm_abi_minor")
    if majorSym == nil and minorSym == nil:
        ## Legacy modules are accepted only under an explicit compatibility mode.
        if not legacyAbiAllowed():
            result = AbiStatus(ok: false, legacy: true, reportedMajor: 1,
                reportedMinor: 0,
                message: "unversioned native module is legacy ABI 1 and was rejected by default; rebuild it with THM_MODULE_INIT() and ABI 2.1 symbols, or explicitly enable compatibility with --allow-legacy-abi or THM_ALLOW_LEGACY_ABI=1: " & path)
            return
        return
    if majorSym == nil:
        result.ok = false
        result.message = "native module reports thm_abi_minor without thm_abi_version: " & path
        return
    let reportedMajor = cast[ptr cint](majorSym)[]
    let reportedMinor =
        if minorSym != nil: cast[ptr cint](minorSym)[]
        else: 0
    result.legacy = false
    result.reportedMajor = int(reportedMajor)
    result.reportedMinor = int(reportedMinor)
    if reportedMajor != cint(THM_ABI_VERSION):
        result.ok = false
        result.message = "incompatible native ABI version: module reports " &
            $reportedMajor & "." & $reportedMinor & ", expected " &
            $THM_ABI_VERSION & "." & $THM_ABI_MINOR & " (major version mismatch)"
        return
    if reportedMinor > cint(THM_ABI_MINOR):
        result.ok = false
        result.message = "incompatible native ABI version: module reports " &
            $reportedMajor & "." & $reportedMinor & ", runtime supports up to " &
            $THM_ABI_VERSION & "." & $THM_ABI_MINOR & " (module minor version is newer)"
        return
    result.ok = true

proc closeNativeHandle(key: string) =
    ## Closes a library handle exactly once. A handle may be shared with a
    ## live module (or a legacy source module); it is only closed when no
    ## module still uses it.
    if key in loadedNativeModules:
        return
    if key in nativeHandles:
        let handle = nativeHandles[key]
        nativeHandles.del(key)
        if handle != nil:
            try:
                unloadLib(handle)
            except CatchableError:
                discard

proc openNativeLibrary(path: string): LibHandle =
    ## Loads (once) and caches a native library until its module is unloaded.
    let key = canonicalPath(path)
    if key in nativeHandles:
        return nativeHandles[key]
    let handle = loadLib(absolutePath(path))
    if handle == nil:
        raise newException(IOError, "cannot load native module: " & absolutePath(path))
    nativeHandles[key] = handle
    handle

proc loadNativeSource*(path: string): string =
    ## Legacy bootstrap ABI: native modules may export
    ## `const char *thm_init(void)` returning the module body as Thm source.
    ## The returned UTF-8 text is executed as the module body by the regular
    ## Thm interpreter. Handles stay open for the process lifetime because the
    ## returned string may refer to storage owned by the library.
    let absolute = absolutePath(path)
    let handle = openNativeLibrary(absolute)
    let entry = cast[LegacyNativeSourceProc](symAddr(handle, "thm_init"))
    if entry == nil:
        raise newException(IOError, "native module has no thm_init entry point: " & absolute)
    let source = entry()
    if source == nil:
        raise newException(IOError, "native module thm_init returned null: " & absolute)
    $source

proc loadNativeModule*(path, moduleName: string,
                       lookup: proc(name: string): Value = nil): ThmModuleBuilder =
    ## Loads a native module that implements the current C ABI
    ## (`int thm_module_init(thm_module *)`). Returns the builder holding the
    ## module's exports, type aliases and any extra Thm source. If the library
    ## only provides the legacy `thm_init` source bootstrap, the returned
    ## builder carries that source in `sources`.
    ##
    ## Modules are cached by canonical path: loading the same library again
    ## returns the existing builder without calling `thm_module_init` twice.
    ##
    ## Before `thm_module_init` runs, the library's reported ABI version is
    ## checked (see `readNativeAbiVersion`). Incompatible modules are rejected
    ## without being initialized, so they cannot register functions or mutate
    ## runtime state.
    let key = canonicalPath(path)
    if key in loadedNativeModules:
        return loadedNativeModules[key]
    ## Bind the host-wide owner thread to the importing thread before any
    ## module (or its callbacks) can call into the ABI.
    initHostThread()
    let handle = openNativeLibrary(path)
    let initEntry = cast[NativeModuleInitProc](symAddr(handle, "thm_module_init"))
    let nativeModuleName = moduleName.split('.', maxsplit = 1)[0]
    let builder = newModuleBuilder(nativeModuleName, absolutePath(path), lookup)
    ## The library handle is owned by `nativeHandles[key]` and closed exactly
    ## once by `closeNativeHandle` when the module is unloaded.
    if initEntry != nil:
        let abi = readNativeAbiVersion(handle, absolutePath(path))
        if not abi.ok:
            closeNativeHandle(key)
            raise newException(IOError, "native module '" & moduleName &
                "' rejected: " & abi.message)
        let status = callModuleInit(builder, initEntry)
        let (errorName, errorMessage) = builder.pendingError()
        if status != 0 or errorMessage.len > 0 or builder.failed:
            let detail =
                if errorMessage.len > 0: errorMessage
                else: "thm_module_init returned " & $status
            let exceptionName =
                if errorName.len > 0: errorName
                else: "ImportError"
            ## Failed initialization follows the same cleanup path as a normal
            ## unload: finalizer (if registered), owned handles, exports,
            ## class handles, registry entry and the library handle.
            unloadModule(builder)
            closeNativeHandle(key)
            raise newException(IOError, "native module '" & moduleName &
                "' failed to initialize (" & exceptionName & "): " & detail)
        loadedNativeModules[key] = builder
        return builder
    let legacyEntry = cast[LegacyNativeSourceProc](symAddr(handle, "thm_init"))
    if legacyEntry == nil:
        unloadModule(builder)
        closeNativeHandle(key)
        raise newException(IOError, "native module has no thm_module_init or thm_init entry point: " &
                            absolutePath(path))
    if not legacyAbiAllowed():
        unloadModule(builder)
        closeNativeHandle(key)
        raise newException(IOError, "legacy thm_init source module '" & moduleName &
            "' was rejected by default; rebuild it with THM_MODULE_INIT() and ABI 2.1 symbols, or explicitly enable compatibility with --allow-legacy-abi or THM_ALLOW_LEGACY_ABI=1")
    let source = legacyEntry()
    if source == nil:
        unloadModule(builder)
        closeNativeHandle(key)
        raise newException(IOError, "native module thm_init returned null: " & absolutePath(path))
    ## Legacy modules keep the library loaded (their source string may point
    ## into library storage) until the module is unloaded.
    builder.sources.add($source)
    builder.state = msActive
    loadedNativeModules[key] = builder
    builder

proc isNativeModuleLoaded*(path: string): bool =
    ## True when the library at `path` (canonical path) is in the module cache.
    canonicalPath(path) in loadedNativeModules

proc unloadNativeModule*(path: string) =
    ## Unloads a cached native module: runs its finalizer, releases the value
    ## handles it created that native code did not retain, drops the cache
    ## entry and closes the library. Libraries are never unloaded while they
    ## are still imported by running code; this is meant for shutdown.
    let key = canonicalPath(path)
    if key in loadedNativeModules:
        let builder = loadedNativeModules[key]
        loadedNativeModules.del(key)
        unloadModule(builder)
        closeNativeHandle(key)

proc unloadAllNativeModules*() =
    ## Runs finalizers and releases module-owned handles for every loaded
    ## native module. This is process-level teardown, not per-interpreter
    ## cleanup.
    var keys: seq[string] = @[]
    for key in loadedNativeModules.keys:
        keys.add(key)
    for key in keys:
        unloadNativeModule(key)

const NativeLibrarySuffixes* = [NativeLibrarySuffix]

type
    ModulePathKind* = enum
        mpkStdlib, mpkSitePkg, mpkUser
    ModuleSearchPath* = object
        kind*: ModulePathKind
        path*: string
    ModuleLoader* = object
        paths*: seq[ModuleSearchPath]
        ## directory of the script being run; used as the first search root
        baseDirectory*: string

proc addPath(loader: var ModuleLoader, kind: ModulePathKind, path: string) =
    if path.len == 0:
        return
    let absolute = absolutePath(path)
    for existing in loader.paths:
        if existing.path == absolute:
            return
    loader.paths.add(ModuleSearchPath(kind: kind, path: absolute))

proc defaultModuleSearchPaths*(): seq[ModuleSearchPath] =
    ## Search roots are grouped by purpose. Standard library roots take
    ## precedence over installed site packages and caller-provided paths.
    let homeThm = getHomeDir() / ".thm"
    let appDir = getAppDir()
    for path in [appDir / "stdlib", appDir / "lib",
                 parentDir(appDir) / "nout"]:
        result.add(ModuleSearchPath(kind: mpkStdlib, path: absolutePath(path)))
    for path in [homeThm / "site-packages", homeThm / "lib"]:
        result.add(ModuleSearchPath(kind: mpkSitePkg, path: absolutePath(path)))
    for path in [homeThm / "thm-native-modules"]:
        result.add(ModuleSearchPath(kind: mpkStdlib, path: absolutePath(path)))

proc newModuleLoader*(searchPaths: openArray[string] = []): ModuleLoader =
    result.baseDirectory = getCurrentDir()
    for entry in defaultModuleSearchPaths():
        result.addPath(entry.kind, entry.path)
    for path in searchPaths:
        result.addPath(mpkUser, if path.len > 0: path else: getCurrentDir())

proc addSearchPath*(loader: var ModuleLoader, path: string) =
    loader.addPath(mpkUser, path)

proc searchPaths*(loader: ModuleLoader): seq[string] =
    ## Flattened paths for consumers that need to enumerate search roots.
    for entry in loader.paths:
        result.add(entry.path)

proc moduleCandidates(directory, moduleName: string): seq[string] =
    ## Probes `<dir>/a/b.thm`, platform-native libraries, other supported
    ## library suffixes, `<dir>/a/b/__init__.thm` and the native package
    ## initializers, then `<dir>/a.thm` for a dotted import fallback.
    if moduleName.len == 0:
        return @[]
    let relative = moduleName.replace(".", $DirSep)
    var candidates: seq[string] = @[]
    candidates.add(directory / relative & ".thm")
    for suffix in NativeLibrarySuffixes:
        candidates.add(directory / relative & suffix)
    candidates.add(directory / relative / "__init__.thm")
    for suffix in NativeLibrarySuffixes:
        candidates.add(directory / relative / ("__init__" & suffix))
    let head = splitFile(moduleName).name
    if head != moduleName:
        candidates.add(directory / head & ".thm")
    candidates

proc isInside*(path, directory: string): bool =
    ## Guards against `../` escapes from configured search paths.
    let absolute = absolutePath(path)
    let root = absolutePath(directory)
    absolute == root or absolute.startsWith(root & $DirSep)

proc allowsNativePath*(loader: ModuleLoader, path: string): bool =
    ## Native modules under configured standard-library and site-package
    ## roots are trusted runtime components; user roots remain gated.
    let absolute = canonicalPath(path)
    for entry in loader.paths:
        if entry.kind in {mpkStdlib, mpkSitePkg} and
                isInside(absolute, canonicalPath(entry.path)):
            return true

proc resolveFrom*(loader: ModuleLoader, moduleName, directory: string): string =
    for candidate in moduleCandidates(directory, moduleName):
        if fileExists(candidate):
            return absolutePath(candidate)

    ## A directory without an initializer is an empty namespace package; its
    ## child modules can still be resolved by a subsequent import.
    let namespaceDirectory = directory / moduleName.replace(".", $DirSep)
    if dirExists(namespaceDirectory):
        return absolutePath(namespaceDirectory)


proc resolve*(loader: ModuleLoader, moduleName: string,
        directory = ""): string =
    ## Resolves a dotted module name. `directory` (normally the importing
    ## file's directory) comes first, then the configured search paths.
    var roots: seq[string] = @[]
    if directory.len > 0:
        roots.add(directory)
    for searchPath in loader.paths:
        roots.add(searchPath.path)
    for root in roots:
        let found = loader.resolveFrom(moduleName, root)
        if found.len > 0:
            return found
    ""

proc resolveRelative*(loader: ModuleLoader, moduleName: string,
                      directory: string): string =
    ## `from . import y` resolves the package initializer (`__init__.thm` or
    ## a native `__init__.so` / `.dll` / `.dylib`); `from .x` resolves x.thm,
    ## a native library, or x/__init__.thm inside the package directory.
    if moduleName.len == 0:
        let initPath = directory / "__init__.thm"
        if fileExists(initPath):
            return absolutePath(initPath)
        for suffix in NativeLibrarySuffixes:
            let nativeInit = directory / ("__init__" & suffix)
            if fileExists(nativeInit):
                return absolutePath(nativeInit)
        return ""
    for candidate in moduleCandidates(directory, moduleName):
        if fileExists(candidate):
            return absolutePath(candidate)
    ""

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

type
    LegacyNativeSourceProc = proc(): cstring {.cdecl.}
    NativeModuleInitProc = proc(module: ThmModuleHandle): cint {.cdecl.}

var nativeHandles = initTable[string, LibHandle]()
var loadedNativeModules = initTable[string, ThmModuleBuilder]()

proc isNativeLibrary*(path: string): bool =
    ## True when a resolved path is one of the supported shared-library formats.
    splitFile(path).ext.toLowerAscii in [".so", ".dll", ".dylib"]

proc openNativeLibrary(path: string): LibHandle =
    ## Loads (once) and caches a native library for the process lifetime.
    let absolute = absolutePath(path)
    if absolute in nativeHandles:
        return nativeHandles[absolute]
    let handle = loadLib(absolute)
    if handle == nil:
        raise newException(IOError, "cannot load native module: " & absolute)
    nativeHandles[absolute] = handle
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
    let absolute = absolutePath(path)
    let handle = openNativeLibrary(absolute)
    let initEntry = cast[NativeModuleInitProc](symAddr(handle, "thm_module_init"))
    let builder = newModuleBuilder(moduleName, absolute, lookup)
    if initEntry != nil:
        let status = callModuleInit(builder, initEntry)
        if status != 0 or builder.pendingErrorMessage.len > 0:
            let detail =
                if builder.pendingErrorMessage.len > 0:
                    builder.pendingErrorMessage
                else:
                    "thm_module_init returned " & $status
            let exceptionName =
                if builder.pendingErrorName.len > 0: builder.pendingErrorName
                else: "ImportError"
            raise newException(IOError, "native module '" & moduleName &
                "' failed to initialize (" & exceptionName & "): " & detail)
        return builder
    let legacyEntry = cast[LegacyNativeSourceProc](symAddr(handle, "thm_init"))
    if legacyEntry == nil:
        raise newException(IOError, "native module has no thm_module_init or thm_init entry point: " &
                            absolute)
    let source = legacyEntry()
    if source == nil:
        raise newException(IOError, "native module thm_init returned null: " & absolute)
    builder.sources.add($source)
    builder

when defined(windows):
    const NativeLibrarySuffix* = ".dll"
elif defined(macosx):
    const NativeLibrarySuffix* = ".dylib"
else:
    const NativeLibrarySuffix* = ".so"

const NativeLibrarySuffixes* = [NativeLibrarySuffix, ".so", ".dll", ".dylib"]

type
    ModuleLoader* = object
        searchPaths*: seq[string]
        ## directory of the script being run; used as the first search root
        baseDirectory*: string

proc defaultModuleSearchPaths*(): seq[string] =
    ## Shared libraries available to every Thm program, followed by libraries
    ## shipped next to the executable. The importing file's directory is
    ## checked separately and takes precedence over these paths.
    let homeLibrary = getHomeDir() / ".thm" / "lib"
    let executableLibrary = getAppDir() / "lib"
    for path in [homeLibrary, executableLibrary]:
        let absolute = absolutePath(path)
        if absolute notin result:
            result.add(absolute)

proc newModuleLoader*(searchPaths: openArray[string] = []): ModuleLoader =
    var paths: seq[string] = @[]
    for path in defaultModuleSearchPaths():
        let absolute = absolutePath(path)
        if absolute notin paths:
            paths.add(absolute)
    for path in searchPaths:
        let absolute = if path.len > 0: absolutePath(path) else: getCurrentDir()
        if absolute notin paths:
            paths.add(absolute)
    ModuleLoader(searchPaths: paths, baseDirectory: getCurrentDir())

proc addSearchPath*(loader: var ModuleLoader, path: string) =
    if path.len == 0:
        return
    let absolute = absolutePath(path)
    if absolute notin loader.searchPaths:
        loader.searchPaths.add(absolute)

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

proc resolveFrom*(loader: ModuleLoader, moduleName, directory: string): string =
    for candidate in moduleCandidates(directory, moduleName):
        if fileExists(candidate):
            return absolutePath(candidate)
    ""

proc resolve*(loader: ModuleLoader, moduleName: string,
        directory = ""): string =
    ## Resolves a dotted module name. `directory` (normally the importing
    ## file's directory) comes first, then the configured search paths.
    var roots: seq[string] = @[]
    if directory.len > 0:
        roots.add(directory)
    for searchPath in loader.searchPaths:
        roots.add(searchPath)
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

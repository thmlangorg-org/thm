#
# Module resolution for Thm.
#
# The loader only answers "where is the source of this module?". It does not
# execute anything: the interpreter owns execution, caching and namespaces.
#
# Search order for `import a.b`:
#   1. `<dir of the importing file>/a/b.thm`, then `<dir>/a/b/__init__.thm`
#   2. every `-I` search path in order, with the same two candidates
#   3. `<dir>/a.thm` (importing a package without executing its `__init__`)
#
# Relative imports (`from .a import b`) resolve against the directory passed
# by the interpreter, one level up per additional leading dot.
#

import std/os
import std/strutils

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
    ## Probes `<dir>/a/b.thm`, `<dir>/a/b/__init__.thm` and `<dir>/a.thm`.
    if moduleName.len == 0:
        return @[]
    let relative = moduleName.replace(".", $DirSep)
    var candidates: seq[string] = @[]
    candidates.add(directory / relative & ".thm")
    candidates.add(directory / relative / "__init__.thm")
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
    ## `from . import y` resolves the package `__init__.thm`; `from .x` resolves
    ## x.thm or x/__init__.thm inside the package directory.
    if moduleName.len == 0:
        let initPath = directory / "__init__.thm"
        if fileExists(initPath):
            return absolutePath(initPath)
        return ""
    for candidate in moduleCandidates(directory, moduleName):
        if fileExists(candidate):
            return absolutePath(candidate)
    ""

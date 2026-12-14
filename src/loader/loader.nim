import std/os
import std/strutils

type
    ModuleLoader* = object
        searchPaths*: seq[string]

proc newModuleLoader*(searchPaths: openArray[string] = []): ModuleLoader =
    var paths: seq[string] = @[]
    for path in searchPaths:
        paths.add(path)
    ModuleLoader(searchPaths: paths)

proc addSearchPath*(loader: var ModuleLoader, path: string) =
    let absolutePath = absolutePath(path)
    if absolutePath notin loader.searchPaths:
        loader.searchPaths.add(absolutePath)

proc resolveModule*(loader: ModuleLoader, moduleName: string): string =
    let relativePath = moduleName.replace(".", $DirSep) & ".thm"
    for searchPath in loader.searchPaths:
        let candidate = searchPath / relativePath
        if fileExists(candidate):
            return candidate
    ""

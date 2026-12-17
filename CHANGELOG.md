# Changelog

## Unreleased

- Native ABI version 2: modules report `thm_abi_version`/`thm_abi_minor`
  through `THM_MODULE_INIT()`; the loader rejects incompatible versions before
  `thm_module_init` runs and keeps accepting legacy ABI 1 modules.
- Native ABI errors are per call, Nim exceptions never cross the C boundary,
  property callbacks share the method dispatch path, native classes use the
  interpreter's C3 linearization, handles are reference counted and validated,
  integer conversion is range checked on 32-bit hosts, and the ABI is
  documented as single-threaded.
- New ABI helpers: error get/clear, container accessors, repr/type/compare,
  retain/release, exception values, binary data, finalizers and module unload.
- Native modules are cached by canonical path and finalized at runtime shutdown.

## 0.1.0

- Initial public version of the Thm interpreter, language server, and VS Code
  syntax support.
- Requires Nim 2.0.16 or later to build from source.
- The LSP's navigation and completion features are lexical heuristics; they do
  not provide scope-aware symbol resolution or type inference.

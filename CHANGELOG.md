# Changelog

## Unreleased

- Added explicit opt-in compatibility mode for legacy ABI 1 native modules.
- Made native module build suffixes platform-specific and cleaned stale formats.
- Added Windows Winsock constants and paired Windows OpenSSL DLL discovery.

- Fixed local and global variable resolution, keyword-only argument binding,
  default/return annotation enforcement, and left-shift overflow handling.
- Fixed Unicode `lower`/`upper`, dictionary copy original-key preservation,
  replacement count behavior, statement-position list literals, and starred
  assignment target validation.
- Fixed LSP UTF-16 range conversion and ensured Native ABI shutdown runs even
  when a source or runtime validation exception occurs.
- Removed the orphaned socket/ABI placeholder module and rejected C++ Native
  ABI callbacks that exceed the documented trampoline pool safely.
- Expanded parser, interpreter, function, and Native ABI regression coverage.
- Fixed the tagged `test.thm` example to use implemented language features.
- Removed obsolete, unregistered filesystem and module-registration
  implementations that contained fake or incomplete behavior.
- Moved the canonical public ABI header to `src/ABI/thm.h` and added
  `src/ABI/thm_abi.nim` as the Nim declarations wrapper.
- Completed `src/ABI/thm_abi.nim` with constants and declarations for every
  public C ABI helper, automatic ABI 2.0 version symbols, and Nim native-
  module callback and entry-point types.
- Added analyzer, Native ABI, CLI smoke, and version checks to `nimble test`.
- Added the `nimble release` task and updated CI to package Linux release
  artifacts in `build/`.
- Fixed VS Code lifecycle tests to use the repository's `vscode-thm` source.
- Added LSP protocol, semantic feature, and VS Code lifecycle tests to
  `nimble test`.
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
- Native module finalizers also run when source execution exits with a runtime error.

## 0.1.0

- Initial public version of the Thm interpreter, language server, and VS Code
  syntax support.
- Requires Nim 2.0.16 or later to build from source.
- The LSP provides AST-based symbol navigation and completion with limited
  type inference; it is not a full static type checker.

# Thm

Thm is an interpreted, dynamically typed language with English and Bangla
syntax. Blocks use `do { ... }` or Bangla `কর { ... }`.

## Build and test

```sh
nimble test -y
nim c -r src/thm.nim examples/production_demo.thm
```

## Run a program

```sh
thm examples/production_demo.thm
thm -I /path/to/modules program.thm
```

Additional syntax and status notes are in [about.txt](about.txt) and
[docs/syntax.md](docs/syntax.md).

# Kind

A self-hosted, strict-by-default systems language. Compiles straight to static Linux x86-64 ELF executables — no assembler, linker, or libc.

## Usage

```bash
./kind -o app program.kd           # compile
./kind --explain -o app program.kd # show proven-away checks
./kind --test -o t file.kd && ./t  # run `test` blocks
./kind -o kind compiler/kind.kd    # rebuild the compiler
./test.sh                          # tests + bootstrap check
```

## Example

```kind
fn safe_div(a: byte in 0..100, b: pos byte) -> byte in 0..100 {
    ret a / b; // no div-by-zero check: `pos` proves b > 0
}

fn copy(dst: mut [byte; ..], src: [byte; ..]) requires len(dst) >= len(src) {
    for i in 0..len(src) {
        dst[i] = src[i]; // no bounds check: proven at compile time
    }
}

test "div" {
    assert safe_div(84, 2) == 42;
}
```

## Philosophy

**Tell the compiler everything you know; it proves the rest and removes the checks.**

Every fact you state — a range (`byte in 0..100`), a sign (`pos`, `nonzero`), a precondition (`requires`), ownership (`own`), exclusivity (`mut`) — does three things:

1. **Stricter compile-time checks**: more facts mean more bugs rejected before the program runs.
2. **Better optimization**: the compiler can use the facts to generate faster code.
3. **No runtime checks**: whatever is proven needs no check at runtime.

- **Byte order in the type**: `[be int; ..]` stores big-endian in memory and reads back native. View bytes with `buf as [be int; ..]`.
- **Strict by default**: integers are non-negative and floats are finite. Anything wider is an explicit opt-in (`signed`, `wrap`, `inf`, `nan`), so the compiler never has to assume the worst.
- **Proofs, not checks**: bounds, overflow, divide-by-zero, and `requires` are verified at compile time. If it can't be proven, it doesn't compile.
- **Memory safety is static**: `alloc`, `own`, `free`, and exclusive `mut` rule out use-after-free, double-free, and aliasing.
- **Facts drive optimization**: proven ranges and inferred purity feed the HIR → LIR optimizer. `--explain` shows what was proven away.

## Layout

`compiler/` compiler · `std/` library · `tests/` test suites · `test.sh` tests + bootstrap check · `kind` bootstrapped binary

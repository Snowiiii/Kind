#!/usr/bin/env bash
set -euo pipefail

KIND="${KIND:-./kind}"
TMP=$(mktemp -d)
trap 'rm -rf "$TMP"' EXIT

PASS=0
FAIL=0

ok_run() {
    local name="$1"
    local src="$2"
    local want_code="$3"
    local want_out="${4:-}"
    local f="$TMP/${name}.kd"
    local b="$TMP/${name}"
    printf '%s\n' "$src" > "$f"
    if ! "$KIND" -o "$b" "$f" 2>"$TMP/err"; then
        echo "FAIL [$name]: expected compile success, got: $(cat "$TMP/err")"
        FAIL=$((FAIL + 1))
        return
    fi
    set +e
    out=$("$b" 2>"$TMP/run_err")
    code=$?
    set -e
    if [ "$code" -ne "$want_code" ]; then
        echo "FAIL [$name]: expected exit $want_code, got $code"
        FAIL=$((FAIL + 1))
        return
    fi
    if [ -n "$want_out" ] && [ "$out" != "$want_out" ]; then
        echo "FAIL [$name]: expected stdout '$want_out', got '$out'"
        FAIL=$((FAIL + 1))
        return
    fi
    PASS=$((PASS + 1))
}

err_compile() {
    local name="$1"
    local src="$2"
    local needle="$3"
    local f="$TMP/${name}.kd"
    local b="$TMP/${name}"
    printf '%s\n' "$src" > "$f"
    if "$KIND" -o "$b" "$f" 2>"$TMP/err"; then
        echo "FAIL [$name]: expected compile error containing '$needle', but compiled!"
        FAIL=$((FAIL + 1))
        return
    fi
    if ! grep -qi "$needle" "$TMP/err"; then
        echo "FAIL [$name]: error '$(cat "$TMP/err")' does not contain '$needle'"
        FAIL=$((FAIL + 1))
        return
    fi
    PASS=$((PASS + 1))
}

echo "=== 1. Self-Hosting Fixed-Point Bootstrap ==="
"$KIND" -o "$TMP/stage_a" compiler/kind.kd
"$TMP/stage_a" -o "$TMP/stage_b" compiler/kind.kd
if cmp -s "$KIND" "$TMP/stage_a" && cmp -s "$TMP/stage_a" "$TMP/stage_b"; then
    echo "PASS [self_host_fixed_point]: kind == stage_a == stage_b ($(wc -c < "$KIND") bytes)"
    PASS=$((PASS + 1))
else
    echo "FAIL [self_host_fixed_point]: bootstrap binaries differ!"
    FAIL=$((FAIL + 1))
fi

echo "=== 2. Strict Integer Ranges, Nonzero & Overflow ==="
ok_run "int_ranges" 'fn add(a: byte in 0..100, b: byte in 0..100) -> byte in 0..200 { ret a + b; } exit add(40, 2);' 42
err_compile "int_overflow" 'fn add(a: byte, b: byte) -> byte { ret a + b; } exit 0;' "does not fit"
err_compile "div_by_zero" 'fn d(a: byte, b: byte) -> byte { ret a / b; } exit 0;' "nonzero"
ok_run "div_nonzero" 'fn d(a: byte, b: nonzero byte) -> byte { ret a / b; } exit d(84, 2);' 42
err_compile "exit_byte" 'fn f(x: short) { exit x; } exit 0;' "0..256"

echo "=== 3. Strict Always-Finite Floats & inf / nan Opt-In ==="
ok_run "float_finite" 'fn scale(a: signed float in -10.0..10.0, b: signed float in -10.0..10.0) -> signed float in -100.0..100.0 { ret a * b; } save x: signed float in -100.0..100.0 = scale(2.5, 4.0); if x == 10.0 { exit 10; } exit 1;' 10
err_compile "float_unbounded" 'fn mul(a: float, b: float) -> float { ret a * b; } exit 0;' "finite"
err_compile "float_div_zero" 'fn d(a: signed float in -1.0..1.0, b: signed float in -1.0..1.0) -> signed float { ret a / b; } exit 0;' "nonzero"
err_compile "inf_to_finite" 'fn f(x: inf float) -> float { ret x; } exit 0;' "inf"
err_compile "nan_to_finite" 'fn f(x: nan float) -> float { ret x; } exit 0;' "nan"
err_compile "nan_to_inf" 'fn f(x: nan float) -> inf float { ret x; } exit 0;' "nan"
err_compile "inf_to_nan" 'fn f(x: inf float) -> nan float { ret x; } exit 0;' "inf"
ok_run "inf_overflow_no_nan" 'fn d(a: pos float, b: float) -> inf float { ret a / b; } save r: inf float = d(9.0, 3.0); if r == 3.0 { exit 3; } exit 1;' 3
ok_run "inf_add_nonneg" 'fn add(a: inf float, b: inf float) -> inf float { ret a + b; } save r: inf float = add(2.0, 5.0); if r == 7.0 { exit 7; } exit 1;' 7
err_compile "inf_rejects_inf_sub_inf" 'fn bad(a: inf float, b: inf float) -> inf float { ret a - b; } exit 0;' "NaN"
err_compile "inf_rejects_zero_mul_inf" 'fn bad(a: inf float, b: float) -> inf float { ret a * b; } exit 0;' "NaN"
err_compile "inf_rejects_zero_div_zero" 'fn bad(a: float, b: float) -> inf float { ret a / b; } exit 0;' "NaN"
err_compile "inf_rejects_inf_div_inf" 'fn bad(a: inf float, b: inf float) -> inf float { ret a / b; } exit 0;' "NaN"
ok_run "inf_nan_opt_in" 'fn d(a: inf nan double, b: inf nan double) -> inf nan double { ret a / b; } save r: inf nan double = d(9.0, 3.0); if r == 3.0 { exit 3; } exit 1;' 3
err_compile "legacy_ieee_removed" 'save x: ieee float = 1.0; exit 0;' "expected"

echo "=== 4. Bitwise, Shifts, Lossless Casts & bits() ==="
ok_run "bitwise_native" 'fn pack(a: byte, b: byte) -> short { ret ((a as short) << 8) | (b as short); } save v: short = pack(0x12, 0x34); save hi: byte = ((v >> 8) & 0xFF) as byte; save lo: byte = (v & 0xFF) as byte; exit ((hi as short + lo as short) & 0xFF) as byte;' $((0x12 + 0x34))
err_compile "shift_oob" 'fn s(x: byte, k: byte) -> byte { ret x << k; } exit 0;' "shift count"
err_compile "signed_bit" 'fn b(x: signed int) -> signed int { ret x & 1; } exit 0;' "non-negative"
err_compile "lossy_cast" 'fn c(x: long) -> byte { ret x as byte; } exit 0;' "does not fit"
ok_run "bits_signed" 'save x: signed byte = -1; save u: byte = bits(x); exit ~u;' 0

echo "=== 5. Strings (ascii / utf8) ==="
ok_run "strings_native" 'save a: ascii = "hi"; save u: utf8 = a; print(u); exit len(u);' 2 "hi"
err_compile "utf8_to_ascii" 'save u: utf8 = "hé"; save a: ascii[3] = u; exit 0;' "ascii"
err_compile "ascii_non_ascii" 'save a: ascii = "hé"; exit 0;' "ascii"

echo "=== 6. Mutable Slices, alloc, Zero-Validity & Sub-slicing ==="
err_compile "immut_array" 'save a: [byte; 2] = [1, 2]; a[0] = 3; exit 0;' "immutable"
err_compile "immut_slice" 'fn f(xs: [byte; 1..]) { xs[0] = 1; } exit 0;' "immutable"
err_compile "mut_invariant" 'fn f(xs: mut [byte; 1..]) { xs[0] = 200; } save mut a: [byte in 0..10; 2] = [1, 2]; f(a); exit 0;' "does not fit"
err_compile "alloc_nonzero" 'save b: mut [nonzero byte; ..] = alloc(nonzero byte, 4); exit 0;' "zero-initialize"
err_compile "slice_oob" 'save a: [byte; 3] = [1, 2, 3]; exit a[3];' "bounds"
err_compile "utf8_subslice" 'save u: utf8 = "héllo"; save s: utf8[..] = u[0..2]; exit 0;' "text"
ok_run "alloc_subslice" 'save b: mut [byte in 0..100; 4..5] = alloc(byte in 0..100, 4); b[1] = 10; b[2] = 20; save s: [byte in 0..100; ..] = b[1..3]; exit s[0] + s[1];' 30

echo "=== 7. Structs, Control Flow, CLI Args & >6 Params ==="
err_compile "struct_immut" 'struct P { x: byte } save p: P = P { x: 1 }; p.x = 2; exit 0;' "immutable"
err_compile "struct_missing" 'struct P { x: byte, y: byte } save p: P = P { x: 1 }; exit 0;' "missing"
err_compile "struct_alloc_nz" 'struct B { x: nonzero byte } save a: mut [B; ..] = alloc(B, 2); exit 0;' "zero-initialize"
ok_run "structs_native" 'struct T { k: byte in 0..50, v: byte in 0..100 } fn mk(k: byte in 0..50, v: byte in 0..100) -> T { ret T { k: k, v: v }; } fn bump(t: mut T) { save v: byte in 0..100 = t.v; if v < 90 { t.v = v + 10; } } save ts: mut [T; 4..5] = alloc(T, 4); save mut t: T = mk(5, 20); bump(t); ts[2] = t; exit ts[2].k + ts[2].v;' 35
err_compile "arg_unchecked" 'save a: [byte; ..] = arg(0); exit 0;' "argc()"
ok_run "params_8" 'fn s8(a: byte in 0..20, b: byte in 0..20, c: byte in 0..20, d: byte in 0..20, e: byte in 0..20, f: byte in 0..20, g: byte in 0..20, h: byte in 0..20) -> byte in 0..160 { ret a + b + c + d + e + f + g + h; } exit s8(1,2,3,4,5,6,7,8);' 36

echo "=== 8. --explain Flag ==="
printf '%s\n' 'save a: [byte; 3] = [1, 2, 3]; save i: long in 0..3 = 1; exit a[i];' > "$TMP/exp.kd"
if "$KIND" --explain -o "$TMP/exp" "$TMP/exp.kd" | grep -q "bounds check removed"; then
    PASS=$((PASS + 1))
else
    echo "FAIL [explain_flag]: expected explain output"
    FAIL=$((FAIL + 1))
fi

echo "=== 9. Optimizer & Register Allocation ==="
ok_run "opt_pow2_strength" 'fn f(x: byte in 0..20) -> byte in 0..256 { save a = x * 8; save b = a / 4; save c = x % 8; ret b + c; } exit f(13);' 31
ok_run "opt_identities" 'fn f(x: byte in 0..100) -> byte in 0..100 { save a = x + 0 - 0; save b = a * 1 / 1; save c = x * 0 + (x & 0) + (x % 1); ret b + c; } exit f(42);' 42
ok_run "opt_range_dead_branch" 'fn f(x: byte in 0..10) -> byte in 0..100 { if x < 20 { ret x + 5; } else { ret 99; } } exit f(7);' 12
ok_run "opt_callee_regs_nested" 'fn leaf(a: byte in 0..30, b: byte in 0..30, c: byte in 0..30, d: byte in 0..30) -> byte in 0..120 { ret a + b + c + d; } fn mid(x: byte in 0..20, y: byte in 0..20) -> byte in 0..200 { save p: byte in 0..25 = x + 3; save q: byte in 0..25 = y + 5; save r = leaf(p, q, x, y); ret p + q + r; } exit mid(4, 6);' 46

printf '%s\n' 'fn f(x: byte in 0..20) -> byte in 0..256 { save a = x * 8; save b = a / 4; save c = x % 8; if x < 50 { ret b + c; } else { ret 0; } } exit f(13);' > "$TMP/opt_exp.kd"
OPT_EXP=$("$KIND" --explain -o "$TMP/opt_exp" "$TMP/opt_exp.kd")
if echo "$OPT_EXP" | grep -q "power-of-2 multiply replaced with shl" \
   && echo "$OPT_EXP" | grep -q "power-of-2 division replaced with shr" \
   && echo "$OPT_EXP" | grep -q "power-of-2 modulo replaced with and" \
   && echo "$OPT_EXP" | grep -q "dead else branch"; then
    PASS=$((PASS + 1))
else
    echo "FAIL [opt_explain]: missing optimizer notes: $OPT_EXP"
    FAIL=$((FAIL + 1))
fi

echo "=== 10. Minimal Defaults & Sign Qualifiers (pos / neg / signed) ==="
err_compile "default_int_nonneg" 'save x: int = -1; exit 0;' "lower bound"
err_compile "default_float_nonneg" 'save x: float = -1.0; exit 0;' "float range"
err_compile "pos_rejects_zero" 'save x: pos int = 0; exit 0;' "nonzero"
ok_run "pos_div_safe" 'fn d(a: byte, b: pos byte) -> byte { ret a / b; } exit d(90, 3);' 30
err_compile "neg_rejects_pos" 'save x: neg int = 5; exit 0;' "upper bound"
ok_run "neg_and_signed" 'save n: neg int in -10..-1 = -4; save s: signed int in -20..20 = n + 10; if s >= 0 && s < 256 { exit s; } exit 0;' 6
err_compile "neg_float_rejects_pos" 'save x: neg float = 1.5; exit 0;' "float range"
ok_run "pos_neg_float" 'save p: pos float in 1.0..10.0 = 4.0; save n: neg float in -10.0..-1.0 = -2.0; save r: signed float in -100.0..100.0 = p * n; if r == -8.0 { exit 8; } exit 1;' 8
err_compile "legacy_u8_removed" 'save x: u8 = 1; exit 0;' "type"
err_compile "legacy_f32_removed" 'save x: f32 = 1.0; exit 0;' "type"

echo "=== 11. Enums, Tagged Unions & Exhaustive Match ==="
ok_run "enum_unit_cmp" 'enum Color { Red, Green, Blue } save c: Color = Color::Green; if c == Color::Green && c != Color::Red { exit 7; } exit 1;' 7
ok_run "enum_unit_match" 'enum Dir { Up, Down, Left, Right } fn code(d: Dir) -> byte in 0..10 { match d { Dir::Up => { ret 1; } Dir::Down => { ret 2; } _ => { ret 9; } } } exit code(Dir::Left) + code(Dir::Down);' 11
ok_run "enum_tagged_union" 'enum Opt { None, Some(byte in 0..100) } fn unwrap_or(o: Opt, d: byte in 0..100) -> byte in 0..100 { match o { Opt::None => { ret d; } Opt::Some(v) => { ret v; } } } fn maybe(flag: bool) -> Opt { if flag { ret Opt::Some(42); } ret Opt::None; } exit unwrap_or(maybe(true), 5) + unwrap_or(maybe(false), 8);' 50
ok_run "enum_alloc_zero_valid" 'enum Opt { None, Some(pos byte) } save xs: mut [Opt; 4..5] = alloc(Opt, 4); xs[1] = Opt::Some(33); match xs[0] { Opt::None => { match xs[1] { Opt::None => { exit 1; } Opt::Some(v) => { exit v; } } } Opt::Some(v) => { exit 2; } }' 33
err_compile "enum_non_exhaustive" 'enum E { A, B, C } save e: E = E::A; match e { E::A => { exit 1; } E::B => { exit 2; } } exit 0;' "non-exhaustive"
err_compile "enum_duplicate_arm" 'enum E { A, B } save e: E = E::A; match e { E::A => { exit 1; } E::A => { exit 2; } E::B => { exit 3; } } exit 0;' "duplicate"
err_compile "enum_unreachable_wild" 'enum E { A, B } save e: E = E::A; match e { E::A => { exit 1; } E::B => { exit 2; } _ => { exit 3; } } exit 0;' "unreachable wildcard"
err_compile "enum_alloc_invalid_zero" 'enum Bad { First(pos byte), Second } save xs: mut [Bad; ..] = alloc(Bad, 2); exit 0;' "zero-initialize"

echo "=== 12. Multi-File Error Diagnostics ==="
printf 'fn bad(x: int) -> int {\n    save y: int = -5;\n    ret y;\n}\n' > "$TMP/mod_err.kd"
printf 'import "mod_err.kd";\nexit 0;\n' > "$TMP/main_err.kd"
DIAG_OUT=$("$KIND" -o "$TMP/main_err" "$TMP/main_err.kd" 2>&1 || true)
if echo "$DIAG_OUT" | grep -q "mod_err.kd:2:" && echo "$DIAG_OUT" | grep -q "save y: int = -5;" && echo "$DIAG_OUT" | grep -q '\^'; then
    PASS=$((PASS + 1))
else
    echo "FAIL [multi_file_diag]: unexpected diagnostic output: $DIAG_OUT"
    FAIL=$((FAIL + 1))
fi

echo "=== 13. Relational Preconditions (requires) ==="
ok_run "req_idx_lt_len" 'fn get_at(xs: [byte; ..], i: long) -> byte requires i < len(xs) { ret xs[i]; } save a: [byte; 3] = [10, 20, 30]; exit get_at(a, 2);' 30
err_compile "req_idx_unproven" 'fn get_at(xs: [byte; ..], i: long) -> byte requires i < len(xs) { ret xs[i]; } save a: [byte; 3] = [10, 20, 30]; exit get_at(a, 3);' "precondition"
ok_run "req_slice_copy" 'fn copy_into(dst: mut [byte; ..], src: [byte; ..]) requires len(dst) >= len(src) { save mut i: long = 0; while i < len(src) { dst[i] = src[i]; i = i + 1; } } save src: [byte; 3] = [5, 10, 15]; save dst: mut [byte; 4..5] = alloc(byte, 4); copy_into(dst, src); save s: byte = dst[2]; free(dst); exit s;' 15
err_compile "req_slice_copy_fail" 'fn copy_into(dst: mut [byte; ..], src: [byte; ..]) requires len(dst) >= len(src) { save mut i: long = 0; while i < len(src) { dst[i] = src[i]; i = i + 1; } } save src: [byte; 4] = [1, 2, 3, 4]; save dst: mut [byte; 2..3] = alloc(byte, 2); copy_into(dst, src); exit 0;' "precondition"
ok_run "req_subslice_range" 'fn sub_sum(xs: [byte in 0..100; ..], a: long, b: long) -> byte in 0..200 requires a <= b && b <= len(xs) { save s: [byte in 0..100; ..] = xs[a..b]; save mut t: byte in 0..200 = 0; save mut i: long = 0; while i < len(s) { if t < 100 { t = t + s[i]; } i = i + 1; } ret t; } save arr: [byte in 0..100; 4] = [1, 12, 13, 2]; exit sub_sum(arr, 1, 3);' 25

echo "=== 14. Compile-Time Memory Safety (free / UAF / Double-Free) ==="
ok_run "free_valid" 'save b: mut [byte in 0..100; 4..5] = alloc(byte in 0..100, 4); b[0] = 21; b[1] = 21; save res: byte in 0..200 = b[0] + b[1]; free(b); exit res;' 42
err_compile "free_use_after_free" 'save b: mut [byte; 4..5] = alloc(byte, 4); free(b); exit b[0];' "use after free"
err_compile "free_double_free" 'save b: mut [byte; 4..5] = alloc(byte, 4); free(b); free(b); exit 0;' "double free"
err_compile "free_non_owned" 'save a: [byte; 3] = [1, 2, 3]; free(a); exit 0;' "non-owned"
err_compile "free_in_loop" 'save b: mut [byte; 4..5] = alloc(byte, 4); save mut i: byte in 0..5 = 0; while i < 2 { free(b); i = i + 1; } exit 0;' "inside a loop"
err_compile "free_cond_uaf" 'save b: mut [byte; 4..5] = alloc(byte, 4); save c: bool = true; if c { free(b); } exit b[0];' "use after free"

echo "=== 15. Standard Library (std/) ==="
ROOT="$(pwd)"
ok_run "std_fmt" "import \"$ROOT/std/fmt.kd\";
print_long(42); print(\" \"); print_signed(-7); print(\" \"); print_hex(255); print(\" \"); print_bool(true); exit 0;" 0 "42 -7 0xff true"
ok_run "std_ascii_parse" "import \"$ROOT/std/ascii.kd\";
save s: [byte; 3] = ['1', '2', '3']; save r: ParseLongResult = parse_long(s); match r { ParseLongResult::Err => { exit 1; } ParseLongResult::Ok(v) => { if v < 256 { exit v; } exit 2; } }" 123
ok_run "std_mem" "import \"$ROOT/std/mem.kd\";
save src: [byte; 4] = ['k', 'i', 'n', 'd']; save dst: mut [byte; 4..5] = alloc(byte, 4); mem_copy(dst, src); if !mem_eq(dst, src) { free(dst); exit 1; } save idx: ByteIndex = mem_find_byte(dst, 'n'); free(dst); match idx { ByteIndex::NotFound => { exit 2; } ByteIndex::At(p) => { if p < 256 { exit p; } exit 3; } }" 2
ok_run "std_math" "import \"$ROOT/std/math.kd\";
save g: pos long = gcd(48, 18); save c: long = clamp_long(99, 10, 50); save a: long = abs_signed(-12); if g < 80 && c < 80 && a < 80 { exit g + c + a; } exit 1;" 68

echo "=== 16. Bounded For Loops ==="
ok_run "for_const_range" 'save a: [byte in 0..50; 4] = [10, 20, 30, 40]; save mut s: byte in 0..200 = 0; for i in 0..4 { if s < 150 { s = s + a[i]; } } exit s;' 100
ok_run "for_len_bounds" 'fn sum(xs: [byte in 0..50; ..]) -> byte in 0..200 { save mut s: byte in 0..200 = 0; for i in 0..len(xs) { if s < 150 { s = s + xs[i]; } } ret s; } save a: [byte in 0..50; 3] = [11, 22, 33]; exit sum(a);' 66
ok_run "for_step_and_continue" 'save mut s: byte in 0..200 = 0; for i in 0..10 step 2 { if i == 4 { continue; } if s < 150 { s = s + (i as byte); } } exit s;' 16
ok_run "for_break" 'save mut s: byte in 0..200 = 0; for i in 0..10 { if i == 5 { break; } if s < 150 { s = s + (i as byte); } } exit s;' 10
err_compile "for_immut_var" 'for i in 0..5 { i = 2; } exit 0;' "immutable"

echo "=== 17. Nested Structs, Arrays in Structs & Struct Enum Payloads ==="
ok_run "nested_struct_and_arr" 'struct Pos { x: byte in 0..50, y: byte in 0..50 } struct Ent { pos: Pos, inv: [byte in 0..50; 3] } save mut e: Ent = Ent { pos: Pos { x: 10, y: 20 }, inv: [1, 2, 3] }; e.pos.x = 15; e.inv[2] = 9; exit e.pos.x + e.pos.y + e.inv[2];' 44
ok_run "enum_struct_payload" 'struct Move { dx: byte in 0..50, dy: byte in 0..50 } enum Pkt { Ping, Step(Move) } fn handle(p: Pkt) -> byte in 0..100 { match p { Pkt::Ping => { ret 1; } Pkt::Step(m) => { ret m.dx + m.dy; } } } exit handle(Pkt::Step(Move { dx: 12, dy: 30 }));' 42

echo "=== 18. Wrap Integers, own Ownership Transfer & realloc ==="
ok_run "wrap_byte" 'save a: wrap byte = 250; save b: wrap byte = 10; save c: byte = a + b; exit c;' 4
ok_run "own_transfer" 'fn drop_buf(b: own mut [byte; ..]) { free(b); } save b: mut [byte; 4..5] = alloc(byte, 4); b[0] = 7; save v: byte = b[0]; drop_buf(b); exit v;' 7
err_compile "own_use_after_move" 'fn drop_buf(b: own mut [byte; ..]) { free(b); } save b: mut [byte; 4..5] = alloc(byte, 4); drop_buf(b); exit b[0];' "use after free"
ok_run "realloc_grow" 'save b1: mut [byte in 0..50; 4..5] = alloc(byte in 0..50, 4); b1[0] = 11; b1[3] = 22; save b2: mut [byte in 0..50; 8..9] = realloc(b1, 8); b2[7] = 33; save s: byte in 0..200 = b2[0] + b2[3] + b2[7]; free(b2); exit s;' 66
err_compile "realloc_use_old" 'save b1: mut [byte; 4..5] = alloc(byte, 4); save b2: mut [byte; 8..9] = realloc(b1, 8); exit b1[0];' "use after free"

echo "=== 19. TCP Networking, Epoll, Clock, Sleep & Random Syscalls ==="
ok_run "net_tcp_epoll_loopback" 'save lfd: signed int = tcp_listen(19876); if lfd < 0 { exit 1; } save ep: signed int = epoll_create(); if ep < 0 { fd_close(lfd); exit 2; } save cr: signed int = epoll_ctl(ep, 1, lfd, 1); if cr < 0 { exit 3; } save cfd: signed int = tcp_connect(0x0100007F, 19876); if cfd < 0 { exit 4; } save mut ready: [int; 4] = [0, 0, 0, 0]; save n: signed int = epoll_wait(ep, ready, 1000); if n < 1 { exit 5; } save sfd: signed int = tcp_accept(lfd); if sfd < 0 { exit 6; } save msg: [byte; 2] = [65, 66]; save wn: signed long = fd_write(cfd, msg); if wn != 2 { exit 7; } save mut rbuf: [byte; 4] = [0, 0, 0, 0]; save rn: signed long = fd_read(sfd, rbuf); fd_close(sfd); fd_close(cfd); fd_close(ep); fd_close(lfd); if rn == 2 && rbuf[0] == 65 && rbuf[1] == 66 { exit 42; } exit 8;' 42
ok_run "sys_clock_sleep_random" 'save t1: long = clock_ns(); sleep_ms(2); save t2: long = clock_ns(); save mut rnd: [byte; 8] = [0,0,0,0,0,0,0,0]; save rn: signed long = random_bytes(rnd); if t2 > t1 && rn == 8 { exit 0; } exit 1;' 0

echo "=== 20. 2-Tier Structured HIR -> LIR Optimizer (Inlining, SROA, Linear-Scan) ==="
ok_run "hir_inline_sroa_loop" 'struct Vec2 { x: byte in 0..50, y: byte in 0..50 } fn add_x(a: Vec2, b: Vec2) -> byte in 0..100 { ret a.x + b.x; } fn run(n: byte in 0..20) -> byte in 0..200 { save p: Vec2 = Vec2 { x: n, y: 5 }; save mut res: byte in 0..200 = 0; for i in 0..6 { save q: Vec2 = Vec2 { x: i as byte, y: 9 }; save v: byte in 0..100 = add_x(p, q); res = v + v; } ret res; } exit run(10);' 30
ok_run "hir_linear_scan_many_vars" 'fn calc(a: byte in 0..20, b: byte in 0..20, c: byte in 0..20, d: byte in 0..20) -> byte in 0..200 { save v1: byte in 0..40 = a + b; save v2: byte in 0..40 = c + d; save v3: byte in 0..40 = a + c; save v4: byte in 0..40 = b + d; save v5: byte in 0..80 = v1 + v2; save v6: byte in 0..80 = v3 + v4; ret v5 + v6; } exit calc(3, 5, 7, 11);' 52
ok_run "hir_while_logic_break" 'fn scan(n: byte in 0..50) -> byte in 0..100 { save mut i: byte in 0..50 = 0; save mut acc: byte in 0..100 = 0; while i < n && acc < 40 { if i == 2 { i = i + 1; continue; } if i == 6 || i == 7 { break; } if acc < 50 { acc = acc + i; } i = i + 1; } ret acc; } exit scan(20);' 13
ok_run "hir_mut_struct_and_slice" 'struct Buf { xs: mut [byte in 0..50; 4..5], cnt: long in 0..5 } fn push(b: mut Buf, v: byte in 0..50) { save p = b.cnt; if p < 4 { b.xs[p] = v; b.cnt = p + 1; } } fn sum_s(s: [byte in 0..50; ..]) -> byte in 0..200 { save mut acc: byte in 0..200 = 0; for i in 0..len(s) { if acc < 150 { acc = acc + s[i]; } } ret acc; } save mut b: Buf = Buf { xs: alloc(byte in 0..50, 4), cnt: 0 }; push(b, 10); push(b, 12); push(b, 20); exit sum_s(b.xs);' 42

printf '%s\n' 'struct Vec2 { x: byte in 0..50, y: byte in 0..50 } fn add_x(a: Vec2, b: Vec2) -> byte in 0..100 { ret a.x + b.x; } fn run(n: byte in 0..20) -> byte in 0..200 { save p: Vec2 = Vec2 { x: n, y: 5 }; save mut res: byte in 0..200 = 0; for i in 0..6 { save q: Vec2 = Vec2 { x: i as byte, y: 9 }; save v: byte in 0..100 = add_x(p, q); res = v + v; } ret res; } exit run(10);' > "$TMP/hir_exp.kd"
HIR_EXP=$("$KIND" --explain -o "$TMP/hir_exp" "$TMP/hir_exp.kd")
if echo "$HIR_EXP" | grep -q "hir-opt: inlined function call" \
   && echo "$HIR_EXP" | grep -q "hir-opt: SROA" \
   && echo "$HIR_EXP" | grep -q "lir: compiled via 2-tier HIR->LIR linear-scan pipeline"; then
    PASS=$((PASS + 1))
else
    echo "FAIL [hir_lir_explain]: missing HIR/LIR notes: $HIR_EXP"
    FAIL=$((FAIL + 1))
fi

echo "=== 21. Exclusive mut (noalias by default) & alias mut Opt-In ==="
err_compile "noalias_direct_dup" 'fn copy(dst: mut [byte; ..], src: [byte; ..]) requires len(dst) >= len(src) { for i in 0..len(src) { dst[i] = src[i]; } } save mut b: [byte; 4] = [1, 2, 3, 4]; copy(b, b); exit 0;' "cannot alias exclusive mut"
err_compile "noalias_local_binding" 'fn copy(dst: mut [byte; ..], src: [byte; ..]) requires len(dst) >= len(src) { for i in 0..len(src) { dst[i] = src[i]; } } save mut a: [byte; 4] = [1, 2, 3, 4]; save b: [byte; ..] = a; copy(a, b); exit 0;' "cannot alias exclusive mut"
err_compile "noalias_overlap_subslice" 'fn copy(dst: mut [byte; ..], src: [byte; ..]) requires len(dst) >= len(src) { for i in 0..len(src) { dst[i] = src[i]; } } save mut b: [byte; 8] = [1,2,3,4,5,6,7,8]; copy(b[0..5], b[4..8]); exit 0;' "cannot alias exclusive mut"
ok_run "noalias_disjoint_subslice" 'fn copy(dst: mut [byte in 0..100; ..], src: [byte in 0..100; ..]) requires len(dst) >= len(src) { for i in 0..len(src) { dst[i] = src[i]; } } save mut b: [byte in 0..100; 8] = [0,0,0,0,10,20,30,40]; copy(b[0..4], b[4..8]); exit b[0] + b[3];' 50
ok_run "noalias_distinct_struct_fields" 'struct Pair { a: [byte in 0..100; 2], b: [byte in 0..100; 2] } fn copy(dst: mut [byte in 0..100; ..], src: [byte in 0..100; ..]) requires len(dst) >= len(src) { for i in 0..len(src) { dst[i] = src[i]; } } save mut p: Pair = Pair { a: [0, 0], b: [15, 27] }; copy(p.a, p.b); exit p.a[0] + p.a[1];' 42
err_compile "noalias_struct_and_field" 'struct Box { arr: [byte; 2] } fn f(b: mut Box, s: [byte; ..]) {} save mut x: Box = Box { arr: [1, 2] }; f(x, x.arr); exit 0;' "cannot alias exclusive mut"
ok_run "alias_mut_opt_in" 'fn shift_left(dst: alias mut [byte in 0..100; ..], src: [byte in 0..100; ..]) requires len(dst) >= len(src) { for i in 0..len(src) { dst[i] = src[i]; } } save mut b: [byte in 0..100; 5] = [1, 10, 20, 30, 40]; shift_left(b[0..4], b[1..5]); exit b[0] + b[3];' 50
err_compile "alias_mut_to_excl_mut" 'fn copy(dst: mut [byte; ..], src: [byte; ..]) requires len(dst) >= len(src) { for i in 0..len(src) { dst[i] = src[i]; } } fn bad(d: alias mut [byte; ..], s: [byte; ..]) requires len(d) >= len(s) { copy(d, s); } exit 0;' "cannot pass alias mut"
err_compile "alias_without_mut" 'fn bad(s: alias [byte; ..]) {} exit 0;' "alias"

printf '%s\n' 'fn copy(dst: mut [byte; ..], src: [byte; ..]) requires len(dst) >= len(src) { for i in 0..len(src) { dst[i] = src[i]; } } save mut a: [byte; 4] = [0,0,0,0]; save b: [byte; 4] = [1,2,3,4]; copy(a, b); exit a[3];' > "$TMP/noalias_vec.kd"
NA_EXP=$("$KIND" --explain -o "$TMP/noalias_vec" "$TMP/noalias_vec.kd")
if echo "$NA_EXP" | grep -q "noalias loop vectorized to rep movsb"; then
    PASS=$((PASS + 1))
else
    echo "FAIL [noalias_rep_movsb_explain]: expected rep movsb note, got: $NA_EXP"
    FAIL=$((FAIL + 1))
fi

echo "=== 22. Effect Inference ==="
printf '%s\n' 'fn sumto(n: byte in 0..100) -> int { save mut s: int in 0..10000 = 0; for i in 0..n { s = (s + 1) % 10000; } ret s; } fn fill(d: mut [byte; 1..]) { d[0] = 1; } fn run(a: byte in 0..100) { sumto(a); } run(3); exit 7;' > "$TMP/eff.kd"
EFF_EXP=$("$KIND" --explain -o "$TMP/eff" "$TMP/eff.kd")
if echo "$EFF_EXP" | grep -q "fn sumto is pure" && echo "$EFF_EXP" | grep -q "fn fill is impure" && echo "$EFF_EXP" | grep -q "dropped call to pure function"; then
    PASS=$((PASS + 1))
else
    echo "FAIL [effect_inference]: unexpected explain output: $EFF_EXP"
    FAIL=$((FAIL + 1))
fi

echo "=== 23. HIR Coverage Report ==="
printf '%s\n' 'fn add(a: byte in 0..100, b: byte in 0..100) -> int { ret a + b; } fn big(a: byte in 0..100, b: byte in 0..100, c: byte in 0..100, d: byte in 0..100, e: byte in 0..100, f: byte in 0..100, g: byte in 0..100) -> int { ret a; } exit 0;' > "$TMP/cov.kd"
COV_EXP=$("$KIND" --explain -o "$TMP/cov" "$TMP/cov.kd")
if echo "$COV_EXP" | grep -q "fn big not lowered: too many parameters" && echo "$COV_EXP" | grep -q "hir: coverage 1/2 functions lowered"; then
    PASS=$((PASS + 1))
else
    echo "FAIL [hir_coverage]: unexpected explain output: $COV_EXP"
    FAIL=$((FAIL + 1))
fi

echo "=== 23b. HIR Guard-Clause Narrowing ==="
ok_run "hir_guard_clause" 'fn at(s: [byte in 0..10; ..], i: long) -> byte in 0..10 { if i >= len(s) { ret 0; } ret s[i]; } fn at2(s: [byte in 0..10; ..], i: long, j: long) -> byte in 0..20 { if i >= len(s) || j >= len(s) { ret 0; } ret s[i] + s[j]; } save a: [byte in 0..10; 3] = [1, 2, 3]; exit at(a, 1) + at2(a, 0, 2) + at(a, 9);' 6
printf '%s\n' 'fn at(s: [byte; ..], i: long) -> byte { if i >= len(s) { ret 0; } ret s[i]; } exit 0;' > "$TMP/guard.kd"
if "$KIND" --explain -o "$TMP/guard" "$TMP/guard.kd" | grep -q "fn at not lowered"; then
    echo "FAIL [hir_guard_lowered]: guard-clause function fell back to the direct emitter"
    FAIL=$((FAIL + 1))
else
    PASS=$((PASS + 1))
fi

echo "=== 24. test blocks & assert ==="
for tf in tests/*.kd; do
    tn=$(basename "$tf" .kd)
    if "$KIND" --test -o "$TMP/t_$tn" "$tf" 2>"$TMP/err" && "$TMP/t_$tn" >"$TMP/t_out" && grep -q "all tests passed" "$TMP/t_out"; then
        PASS=$((PASS + 1))
    else
        echo "FAIL [tests/$tn]: $(cat "$TMP/err" "$TMP/t_out" 2>/dev/null)"
        FAIL=$((FAIL + 1))
    fi
done
printf '%s\n' 'test "t" { assert 1 + 1 == 2; } exit 5;' > "$TMP/tb.kd"
"$KIND" -o "$TMP/tb" "$TMP/tb.kd"
set +e; "$TMP/tb"; tb_code=$?; set -e
if [ "$tb_code" -eq 5 ]; then PASS=$((PASS + 1)); else echo "FAIL [test_skipped_without_flag]: exit $tb_code"; FAIL=$((FAIL + 1)); fi
printf '%s\n' 'fn f(x: long) { assert x > 3; } test "bad" { f(2); }' > "$TMP/tf.kd"
"$KIND" --test -o "$TMP/tf" "$TMP/tf.kd"
set +e; tf_out=$("$TMP/tf"); tf_code=$?; set -e
if [ "$tf_code" -eq 1 ] && echo "$tf_out" | grep -q "test bad ... assertion failed at line 1"; then PASS=$((PASS + 1)); else echo "FAIL [assert_failure]: exit $tf_code: $tf_out"; FAIL=$((FAIL + 1)); fi
err_compile "test_in_fn" 'fn f() { test "x" { } } exit 0;' "only allowed at top level"

err_compile "be_on_local" 'save x: be int = 1; exit 0;' "only valid on array/slice element types"
err_compile "be_on_byte" 'fn f(a: [be byte; ..]) { } exit 0;' "16, 32 or 64-bit"
err_compile "be_mismatch" 'fn f(a: [int; ..]) { } fn g(a: [be int; ..]) { f(a); } exit 0;' "byte order mismatch"

echo ""
echo "Results: $PASS passed, $FAIL failed"
[ "$FAIL" -eq 0 ]
